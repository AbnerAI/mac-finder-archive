"""Place original-name Finder aliases in an already released, verified source folder."""
import argparse
import contextlib
import hashlib
import hmac
import json
import os
import re
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import uuid

import file_metadata
import release_local as tx
from folder_archive import ArchiveError, READ_DIR, READ_FILE, open_at, read_pairing
from folder_backend import Tree, is_directory
from folder_restore import (ArchiveReader, checked_root, directory_at, entry_record,
                            inspect_entry, publish_over_entry, rename_exclusive, stage_stamp)


ROOT_ENTRY = '百度归档'
MARK = file_metadata.FILE_ENTRY_MARKER
BATCH_SIZE = 128


def signature(record, node, pairing, root_id, prefix=b''):
    # Include the exact bookmark body and every attribute except the seal itself.
    attrs = {os.fsdecode(k): v.hex() for k, v in record['attributes'].items() if k != MARK}
    fields = dict(record, attributes=attrs, archiveID=pairing['archiveID'],
                  rootID=root_id, nodeID=node['id'], content=node['sha256'])
    data = json.dumps(fields, sort_keys=True, separators=(',', ':')).encode()
    namespace = b'finder-file-entry-v2\0' + prefix if prefix else b'finder-file-entry-v1\0'
    return hmac.digest(bytes.fromhex(pairing['token']), namespace + data, 'sha256')


def approved_leaf(parent, name, node, pairing, root_id):
    if 'sha256' not in node:
        return None
    info = tx._stat(parent, name)
    if info is None or not stat.S_ISREG(info.st_mode) or info.st_flags & 0x40000000:
        return None
    with open_at(name, READ_FILE, parent) as fd:
        if MARK not in file_metadata.attribute_names(fd):
            return None
    record = entry_record(parent, name)
    seal = record['attributes'].get(MARK, b'')
    if len(seal) == 49 and seal[0] == 2:
        prefix, mac = seal[:17], seal[17:]
    elif len(seal) == 32:
        prefix, mac = b'', seal
    else:
        return None
    return record if hmac.compare_digest(mac, signature(record, node, pairing, root_id, prefix)) else None


def seal_alias(stage, node, pairing, root_id, bookmark_hash, job_id):
    name = node['id']
    record = entry_record(stage, name)
    finder_info = record['attributes'].get(b'com.apple.FinderInfo', b'')
    if (record['sha256'] != bookmark_hash or len(finder_info) != 32 or not finder_info[8] & 0x80
            or set(record['attributes']) - file_metadata.DEVICE_ATTRIBUTES - {b'com.apple.FinderInfo'}):
        raise ArchiveError('生成的项目不是 Finder 文件替身。')
    prefix = ticket_prefix(job_id)
    tag = prefix + signature(record, node, pairing, root_id, prefix)
    with open_at(name, READ_FILE, stage) as fd:
        if file_metadata.LIB.fsetxattr(fd, MARK, tag, len(tag), 0, 2) != 0:
            raise ArchiveError('无法为文件替身保存归档身份。')
        os.fsync(fd)
    if approved_leaf(stage, name, node, pairing, root_id) is None:
        raise ArchiveError('生成的文件替身未通过身份核验。')


def native_batch(helper, ticket_root, stage_path, items):
    if not items:
        return {}
    request = dict(version=2, ticketRoot=str(ticket_root), staging=str(stage_path), items=items)
    process = subprocess.run([str(helper), '--make-file-entries'], input=json.dumps(request).encode(),
                             capture_output=True, timeout=600)
    if process.returncode:
        raise ArchiveError('无法创建文件替身。' + process.stderr.decode('utf-8', 'replace')[:500])
    reply = json.loads(process.stdout)
    if (not isinstance(reply, dict) or reply.get('version') != 2 or reply.get('count') != len(items)
            or not isinstance(reply.get('bookmarks'), dict)
            or set(reply['bookmarks']) != {item['id'] for item in items}):
        raise ArchiveError('Finder 未确认文件替身清单。')
    return reply['bookmarks']


@contextlib.contextmanager
def staging_area(base):
    path = Path(tempfile.mkdtemp(prefix='.baidu-file-entries-', dir=base))
    with open_at(base, READ_DIR) as parent, open_at(path.name, READ_DIR, parent) as stage:
        try:
            yield path, stage
        finally:
            observed = tx._stat(parent, path.name)
            if (observed is not None and tx.identity(observed) == tx.identity(os.fstat(stage))
                    and not os.listdir(stage)):
                os.rmdir(path.name, dir_fd=parent)
            else:
                raise ArchiveError('暂存目录中有尚待确认的项目，已保留在 ' + str(path))


def job_identifier(journal):
    stem = journal.name.removesuffix('.release.json')
    job_id = str(uuid.UUID(stem)).upper()
    if journal.name != job_id + '.release.json':
        raise ArchiveError('无法确认归档任务编号。')
    return job_id


def ticket_prefix(job_id):
    return b'\x02' + uuid.UUID(job_id).bytes


@contextlib.contextmanager
def ticket_directory(pairing_path, job_id):
    # Both directory creation and subsequent ticket operations are relative to
    # already opened descriptors. Never follow a redirected ticket location.
    with contextlib.ExitStack() as stack:
        current = stack.enter_context(open_at('/', READ_DIR))
        current = stack.enter_context(directory_at(current, pairing_path.parent.parts[1:]))
        for component in ('FetchTickets', job_id):
            info = os.fstat(current)
            if info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700:
                raise ArchiveError('按需取回配置目录的权限不正确。')
            try:
                os.mkdir(component, 0o700, dir_fd=current)
                os.fsync(current)
            except FileExistsError:
                pass
            current = stack.enter_context(open_at(component, READ_DIR, current))
        info = os.fstat(current)
        if info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700:
            raise ArchiveError('按需取回票据目录的权限不正确。')
        yield current


def ensure_ticket(directory, pairing, job_id, item_id):
    if not re.fullmatch('[0-9a-f]{64}', item_id):
        raise ArchiveError('归档文件编号有误。')
    archive_id = pairing['archiveID']
    message = '\n'.join(('baidu-fetch-ticket-v1', archive_id, job_id, item_id)).encode()
    mac = hmac.new(bytes.fromhex(pairing['token']), message, hashlib.sha256).hexdigest()
    data = json.dumps(dict(version=1, archiveID=archive_id, jobID=job_id,
                           itemID=item_id, mac=mac), separators=(',', ':')).encode()
    name = item_id + '.baidufetch'
    if tx._stat(directory, name) is None:
        # The alias must never target a partially written receipt after a crash.
        temp = '.ticket-' + uuid.uuid4().hex
        fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=directory)
        with os.fdopen(fd, 'wb') as out:
            out.write(data)
            out.flush()
            os.fsync(out.fileno())
        rename_exclusive(directory, temp, directory, name)
        os.fsync(directory)
    with open_at(name, READ_FILE, directory) as fd:
        info = os.fstat(fd)
        if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.geteuid()
                or stat.S_IMODE(info.st_mode) != 0o600 or info.st_size != len(data)
                or os.read(fd, len(data) + 1) != data):
            raise ArchiveError('已有取回票据无法核验。')
    return name


def load_release_tree(selected, expected, journal, pairing):
    with open_at(journal, READ_FILE) as fd:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o600 or info.st_size > 80 * 1024 * 1024:
            raise ArchiveError('本机释放记录不符合要求。')
        with os.fdopen(os.dup(fd), 'rb') as stream:
            record = json.load(stream)
    if (record.get('version') != 3 or record.get('state') != 'complete' or record.get('source') != str(selected)
            or record.get('sourceID') != list(expected) or record.get('archiveID') != pairing['archiveID']
            or not record.get('receipt', {}).get('keptFolder')):
        raise ArchiveError('请先选择已完成释放、仍在原位置的归档文件夹。')
    receipt = record['receipt']
    root_id = receipt.get('rootID')
    if (not isinstance(root_id, str) or not re.fullmatch('[0-9a-f]{64}', root_id)
            or receipt.get('keptAlias') is not True or receipt.get('entryName') != ROOT_ENTRY):
        raise ArchiveError('无法确认原位置与归档目录的对应关系。')
    tree = Tree(ArchiveReader(pairing).metadata('trees/' + root_id), pairing['archiveID'], root_id)
    if hashlib.sha256(tree.raw).hexdigest() != record['treeDigest']:
        raise ArchiveError('云端文件清单与原释放记录不同。')
    return record, tree


def project(selected, expected, journal, pairing_path, helper, *, repair_existing=False,
            automatic_migration=False, stats=None):
    if automatic_migration and not repair_existing:
        raise ArchiveError('自动升级需要使用修复模式。')
    pairing = read_pairing(pairing_path)
    with tx._lock(journal), checked_root(selected, expected) as root:
        record, tree = load_release_tree(selected, expected, journal, pairing)
        root_id = record['receipt']['rootID']
        job_id = job_identifier(journal)
        anchor = entry_record(root, ROOT_ENTRY)
        certified = inspect_entry(helper, pairing_path, root_id, selected / ROOT_ENTRY)
        if (certified['sha256'] != anchor['sha256'] or anchor['sha256'] != record['alias']['sha256']
                or list(anchor['id']) != record['alias']['id'] or entry_record(root, ROOT_ENTRY) != anchor):
            raise ArchiveError('文件夹入口已被替换，请从 Finder 归档位置打开。')
        ticket_root = pairing_path.parent / 'FetchTickets' / job_id
        prior_aliases = {}
        current_tickets = set()
        restored_files = {}
        absent_files = set()
        resident_root = None
        if repair_existing:
            from resident_original import stage_resident
            root_path = certified.get('folderPath')
            root_identity = (certified.get('folderDevice'), certified.get('folderInode'))
            if (not isinstance(root_path, str) or not Path(root_path).is_absolute()
                    or not all(type(v) is int and v > 0 for v in root_identity)):
                raise ArchiveError('无法核实旧替身指向的本机归档目录，请检查 Finder 归档连接。')
            resident_root = Path(root_path)
        created_count = restored_count = 0
        prefix = tree.paths[root_id] + '/'
        pending = []
        parents = {(): expected}

        def check_parent(fd, parts):
            if tuple(tx.identity(os.fstat(fd))) != parents[parts]:
                raise ArchiveError('原位置的目录已更换。')
            with checked_root(selected, expected) as attached_root:
                with contextlib.ExitStack() as stack:
                    current = attached_root
                    for depth, component in enumerate(parts, 1):
                        current = stack.enter_context(open_at(component, READ_DIR, current))
                        if tuple(tx.identity(os.fstat(current))) != parents[parts[:depth]]:
                            raise ArchiveError('原目录关系已变化。')

        for item_id, remote_path in sorted(tree.paths.items(), key=lambda pair: pair[1].count('/')):
            if item_id == root_id:
                continue
            if not remote_path.startswith(prefix):
                raise ArchiveError('归档内路径无效。')
            parts = tuple(remote_path[len(prefix):].split('/'))
            if any(p.startswith('.') for p in parts) or parts[0] == ROOT_ENTRY:
                raise ArchiveError('此归档不适用于原位置文件替身。')
            node = tree.rows[item_id]
            with directory_at(root, parts[:-1]) as parent:
                check_parent(parent, parts[:-1])
                name = parts[-1]
                current = tx._stat(parent, name)
                if is_directory(node):
                    if current is None or not stat.S_ISDIR(current.st_mode) or current.st_dev != expected[0]:
                        raise ArchiveError('归档子目录已移动：' + '/'.join(parts))
                    parents[parts] = (current.st_dev, current.st_ino)
                elif current is None:
                    if automatic_migration and anchor['flags'] & stat.UF_HIDDEN:
                        absent_files.add(parts)
                    else:
                        pending.append((parts, node))
                elif ('symlinkTarget' in node and stat.S_ISLNK(current.st_mode)
                      and os.readlink(name, dir_fd=parent) == node['symlinkTarget']):
                    continue
                else:
                    alias = approved_leaf(parent, name, node, pairing, root_id)
                    if alias is None:
                        # A prior individual fetch may have placed the real file here.
                        # Never replace it. A conflicting item in a folder that has
                        # not yet been projected still blocks the initial conversion.
                        if (stat.S_ISREG(current.st_mode) and anchor['flags'] & stat.UF_HIDDEN
                                and 'sha256' in node and not current.st_flags & 0x40000000):
                            with open_at(name, READ_FILE, parent) as local:
                                if MARK not in file_metadata.attribute_names(local):
                                    restored_files[parts] = stage_stamp(os.fstat(local))
                                    continue
                        raise ArchiveError('同名项目已存在，已保留：' + '/'.join(parts))
                    mark = alias['attributes'][MARK]
                    if len(mark) == 49 and mark[:17] == ticket_prefix(job_id):
                        current_tickets.add(parts)
                        with ticket_directory(pairing_path, job_id) as receipts:
                            ensure_ticket(receipts, pairing, job_id, node['id'])
                        if not repair_existing or automatic_migration:
                            continue
                    prior_aliases[parts] = alias
                    pending.append((parts, node))

        for offset in range(0, len(pending), BATCH_SIZE):
            batch = pending[offset:offset + BATCH_SIZE]
            with staging_area(tx._stage_parent(selected, journal)) as (work, stage):
                candidates = []
                for parts, node in batch:
                    stamp = None
                    if resident_root is not None and 'sha256' in node:
                        stamp = stage_resident(resident_root, root_identity, parts, node, stage)
                    if stamp is None:
                        if parts not in current_tickets:
                            candidates.append((parts, node))
                        continue
                    item_id = node['id']
                    with directory_at(root, parts[:-1]) as parent:
                        check_parent(parent, parts[:-1])
                        if parts in prior_aliases:
                            publish_over_entry(stage, item_id, parent, parts[-1], prior_aliases[parts], leaf_stamp=stamp)
                        else:
                            if stage_stamp(os.stat(item_id, dir_fd=stage, follow_symlinks=False)) != stamp:
                                raise ArchiveError('已核验的本机副本发生变化。')
                            rename_exclusive(stage, item_id, parent, parts[-1])
                        os.fsync(parent)
                        check_parent(parent, parts[:-1])
                        visible = stage_stamp(os.stat(parts[-1], dir_fd=parent, follow_symlinks=False))
                        if visible[:5] != stamp[:5]:
                            raise ArchiveError('原位置文件已变化，已保留现有内容。')
                        restored_files[parts] = visible
                        restored_count += 1
                with ticket_directory(pairing_path, job_id) as receipts:
                    requested = [dict(id=n['id'], parts=[ensure_ticket(receipts, pairing, job_id, n['id'])])
                                 for _, n in candidates if 'sha256' in n]
                    bookmarks = native_batch(helper, ticket_root, work, requested)
                for parts, node in candidates:
                    item_id = node['id']
                    if 'sha256' in node:
                        seal_alias(stage, node, pairing, root_id, bookmarks[item_id], job_id)
                    else:
                        os.symlink(node['symlinkTarget'], item_id, dir_fd=stage)
                    with directory_at(root, parts[:-1]) as parent:
                        check_parent(parent, parts[:-1])
                        if parts in prior_aliases:
                            fresh = stage_stamp(os.stat(item_id, dir_fd=stage, follow_symlinks=False))
                            publish_over_entry(stage, item_id, parent, parts[-1], prior_aliases[parts], leaf_stamp=fresh)
                        else:
                            rename_exclusive(stage, item_id, parent, parts[-1])
                        os.fsync(parent)
                        check_parent(parent, parts[:-1])
                        created_count += 1

        # Only the verified fallback gets the hidden flag. Its stable name still
        # serves restoration of existing archives and recovery after interruption.
        check_parent(root, ())
        with open_at(ROOT_ENTRY, READ_FILE, root) as fd:
            before = os.fstat(fd)
            if (before.st_dev, before.st_ino) != anchor['id'] or entry_record(root, ROOT_ENTRY) != anchor:
                raise ArchiveError('原目录入口在创建替身期间发生变化。')
            for item_id, remote_path in tree.paths.items():
                node = tree.rows[item_id]
                if is_directory(node):
                    continue
                parts = tuple(remote_path[len(prefix):].split('/'))
                with directory_at(root, parts[:-1]) as parent:
                    check_parent(parent, parts[:-1])
                    if parts in absent_files:
                        if tx._stat(parent, parts[-1]) is not None:
                            raise ArchiveError('升级期间原位置出现同名文件，已保留。')
                    elif parts in restored_files:
                        if stage_stamp(os.stat(parts[-1], dir_fd=parent, follow_symlinks=False)) != restored_files[parts]:
                            raise ArchiveError('原位置文件发生变化。')
                    elif 'sha256' in node:
                        verified = approved_leaf(parent, parts[-1], node, pairing, root_id)
                        tag = verified['attributes'][MARK] if verified is not None else b''
                        if len(tag) != 49 or tag[:17] != ticket_prefix(job_id):
                            raise ArchiveError('原位置文件替身发生变化。')
                    elif os.readlink(parts[-1], dir_fd=parent) != node['symlinkTarget']:
                        raise ArchiveError('原位置链接发生变化。')
            check_parent(root, ())
            if entry_record(root, ROOT_ENTRY) != anchor:
                raise ArchiveError('文件夹备用入口在最终核对时发生变化。')
            if not before.st_flags & stat.UF_HIDDEN:
                if file_metadata.LIB.fchflags(fd, before.st_flags | stat.UF_HIDDEN) or not os.fstat(fd).st_flags & stat.UF_HIDDEN:
                    raise ArchiveError('无法隐藏文件夹内的备用归档入口。')
            os.fsync(fd)
    if stats is not None:
        stats.update(created=created_count, restored=restored_count)
    return created_count


def main():
    parser = argparse.ArgumentParser()
    for key in ('folder', 'journal', 'pairing', 'alias-helper'):
        parser.add_argument('--' + key, type=Path, required=True)
    parser.add_argument('--device', type=int, required=True)
    parser.add_argument('--inode', type=int, required=True)
    parser.add_argument('--repair-existing', action='store_true')
    parser.add_argument('--auto-upgrade', action='store_true')
    args = parser.parse_args()
    stats = {}
    project(args.folder, (args.device, args.inode), args.journal, args.pairing, args.alias_helper,
            repair_existing=args.repair_existing, automatic_migration=args.auto_upgrade, stats=stats)
    print(json.dumps(stats, ensure_ascii=False))


if __name__ == '__main__':
    try:
        main()
    except (ArchiveError, OSError, ValueError, KeyError, subprocess.SubprocessError) as exc:
        sys.exit(str(exc))
