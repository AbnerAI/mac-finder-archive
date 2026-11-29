"""Return byte-for-byte unchanged local copies to their existing cloud archive."""
import argparse
import json
import os
from pathlib import Path
import stat
import subprocess
import sys

import file_entries as entries
import release_local as tx
from fetch_original import checked_file, local_parent
from folder_archive import ArchiveError, ArchivePaused, SF_DATALESS, check_pause, is_ignored_item, read_pairing
from folder_backend import is_directory
from folder_restore import ArchiveReader, checked_root, decode_origin, entry_record, inspect_entry, stage_stamp, swap_entries


def candidates(selected, expected, tree, pairing, *, pause_file=None):
    """Find real copies of archived files while leaving other local entries alone."""
    contents = {}
    for node in tree.rows.values():
        if 'parentID' in node:
            contents.setdefault(node['parentID'], {})[node['name']] = node
    pending = [(tree.root, ())]
    files = []
    preserved = 0
    while pending:
        directory, parts = pending.pop()
        known = contents.get(directory['id'], {})
        with local_parent(selected, expected, parts) as (fd, chain):
            for name in os.listdir(fd):
                check_pause(pause_file)
                if is_ignored_item(name, fd) or (not parts and name == entries.ROOT_ENTRY):
                    continue
                info = tx._stat(fd, name)
                if info is None:
                    continue
                node = known.get(name)
                if node is None:
                    preserved += 1
                elif is_directory(node) and stat.S_ISDIR(info.st_mode) and not info.st_flags & SF_DATALESS and info.st_dev == expected[0]:
                    pending.append((node, (*parts, name)))
                elif 'symlinkTarget' in node and stat.S_ISLNK(info.st_mode) and os.readlink(name, dir_fd=fd) == node['symlinkTarget']:
                    continue
                elif 'sha256' in node and stat.S_ISREG(info.st_mode) and not info.st_flags & SF_DATALESS:
                    try:
                        if entries.approved_leaf(fd, name, node, pairing, tree.root['id']) is not None:
                            continue
                        stamp = checked_file(fd, node, ignore_last_used=True)
                    except (ArchiveError, OSError, ValueError):
                        preserved += 1
                    else:
                        files.append((parts, node, chain, stamp, info.st_blocks * 512))
                else:
                    preserved += 1
    return files, preserved


def verified_alias(stage, node, pairing, root_id, job_id, digest):
    entries.seal_alias(stage, node, pairing, root_id, digest, job_id)
    alias = entries.approved_leaf(stage, node['id'], node, pairing, root_id)
    if alias is None:
        raise ArchiveError('替换用的文件入口未通过校验。')
    return alias


def replace_copy(selected, expected, root, anchor, work, stage, candidate, pairing, root_id, job_id, digest):
    parts, node, chain, initial, _ = candidate
    name, key = node['name'], node['id']
    alias = verified_alias(stage, node, pairing, root_id, job_id, digest)
    swapped = False
    try:
        with local_parent(selected, expected, parts, chain) as (parent, _):
            if (entry_record(root, entries.ROOT_ENTRY) != anchor or
                    stage_stamp(os.stat(name, dir_fd=parent, follow_symlinks=False)) != initial):
                return False
            swap_entries(stage, key, parent, name)
            swapped = True
            try:
                if checked_file(stage, dict(node, name=key), ignore_last_used=True)[:5] != initial[:5]:
                    raise ArchiveError('重新释放前，本地文件已变化。')
                tx._check_open_users(work)
                with local_parent(selected, expected, parts, chain) as (latest, _):
                    if (entry_record(root, entries.ROOT_ENTRY) != anchor or
                            entries.approved_leaf(latest, name, node, pairing, root_id) != alias):
                        raise ArchiveError('重新释放期间文件入口已变化。')
                    held = checked_file(stage, dict(node, name=key), ignore_last_used=True)
                    if held[:5] != initial[:5]:
                        raise ArchiveError('暂存本地文件已变化。')
                    os.fsync(latest)
                    os.fsync(stage)
                    # Only the original inode already isolated in this private directory can be discarded.
                    if stage_stamp(os.stat(key, dir_fd=stage, follow_symlinks=False)) != held:
                        raise ArchiveError('暂存本地文件已变化。')
                    os.unlink(key, dir_fd=stage)
                    os.fsync(stage)
            except (ArchiveError, OSError, ValueError):
                # Put the actual displaced object back, including a competing writer's
                # replacement. An independently changed public entry blocks rollback.
                if (tx._stat(stage, key) is None or
                        entries.approved_leaf(parent, name, node, pairing, root_id) != alias):
                    raise
                swap_entries(stage, key, parent, name)
                os.fsync(parent)
                os.fsync(stage)
                swapped = False
                return False
        return True
    finally:
        if not swapped and entries.approved_leaf(stage, key, node, pairing, root_id) == alias:
            os.unlink(key, dir_fd=stage)
            os.fsync(stage)


def rearchive(selected, expected, journal, pairing_path, helper, *, keep_local=False, save_changes=False,
              private_permissions=True, progress=None, pause_file=None):
    check_pause(pause_file)
    result = dict(name=selected.name, checked=0, released=0, releasedBytes=0, preserved=0, absent=False)
    pairing = read_pairing(pairing_path)
    with tx._lock(journal), checked_root(selected, expected) as root:
        if tx._stat(root, entries.ROOT_ENTRY) is None:
            result['absent'] = True
            return result
        record, tree = entries.load_release_tree(selected, expected, journal, pairing)
        if tx.identity(selected.parent.stat()) != record.get('parentID'):
            raise ArchiveError('原文件夹的父目录身份已变化。')
        root_id = tree.root['id']
        job_id = entries.job_identifier(journal)
        anchor = entry_record(root, entries.ROOT_ENTRY)
        old_anchor = record['alias']
        if list(anchor['id']) != old_anchor['id'] or anchor['sha256'] != old_anchor['sha256']:
            raise ArchiveError('夹内「百度归档」入口与原任务记录不符，已保留所有文件。')
        certified = inspect_entry(helper, pairing_path, root_id, selected / entries.ROOT_ENTRY)
        if certified['sha256'] != anchor['sha256'] or entry_record(root, entries.ROOT_ENTRY) != anchor:
            raise ArchiveError('夹内「百度归档」入口在校验期间发生变化。')
        result['checked'] = sum('sha256' in node for node in tree.rows.values())
        if progress:
            progress('正在核对原归档清单' if save_changes else '正在核验原有百度归档', 0, result['checked'])
        def check_remote(route):
            check_pause(pause_file)
            proof = json.loads(ArchiveReader(pairing).metadata(route))
            if (proof['catalogSHA256'] != record['treeDigest'] or
                    decode_origin(proof['origin'], pairing['archiveID'], root_id) != record['mapping']):
                raise ArchiveError('云端文件清单或恢复路径已变化，已保留所有文件。')
            check_pause(pause_file)

        if save_changes:
            from resident_original import disable_materialization
            from supplement_archive import save_changes as upload_changes
            if not disable_materialization():
                raise ArchiveError('无法启用本机占位文件保护，已保留原文件。')
            check_remote('restore-info/' + root_id)
        else:
            check_remote('verified/' + root_id)

        files, result['preserved'] = candidates(selected, expected, tree, pairing, pause_file=pause_file)
        if not keep_local and not private_permissions and any('permissions' in item[1] for item in files):
            raise ArchiveError('请先更新配套「百度归档」扩展，再继续处理需要保留原有读写权限的文件。')
        if save_changes:
            if not keep_local:
                for offset in range(0, len(files), entries.BATCH_SIZE):
                    keys = ','.join(candidate[1]['id'] for candidate in files[offset:offset + entries.BATCH_SIZE])
                    check_remote('verified-files/' + root_id + '/' + keys)
            supplement = upload_changes(selected, expected, journal, tree, pairing, progress=progress,
                                        private_permissions=private_permissions, pause_file=pause_file)
            result.update(saved=supplement['files'], supplementPath=supplement['cloudRelativePath'])
        if keep_local or not files:
            return result
        base = tx._stage_parent(selected, journal)
        ticket_root = pairing_path.parent / 'FetchTickets' / job_id
        for offset in range(0, len(files), entries.BATCH_SIZE):
            check_pause(pause_file)
            batch = files[offset:offset + entries.BATCH_SIZE]
            with entries.staging_area(base) as (work, stage):
                if os.fstat(stage).st_dev != expected[0]:
                    raise ArchiveError('没有可用于安全释放的同卷暂存目录。')
                with entries.ticket_directory(pairing_path, job_id) as tickets:
                    requests = [dict(id=node['id'], parts=[entries.ensure_ticket(tickets, pairing, job_id, node['id'])])
                                for _, node, _, _, _ in batch]
                    bookmarks = entries.native_batch(helper, ticket_root, work, requests)
                for index, candidate in enumerate(batch, 1):
                    if progress:
                        progress('正在重新释放已核验的本地文件', offset + index - 1, len(files))
                    try:
                        check_pause(pause_file)
                    except ArchivePaused:
                        # The native helper prepared the entire batch. Dispose only of
                        # its proven, still-unchanged bookmarks, leaving originals alone.
                        for _, remaining, _, _, _ in batch[index - 1:]:
                            key = remaining['id']
                            record = verified_alias(stage, remaining, pairing, root_id, job_id, bookmarks[key])
                            if entries.approved_leaf(stage, key, remaining, pairing, root_id) != record:
                                raise ArchiveError('未使用的暂存替身已改变，已保留。')
                            os.unlink(key, dir_fd=stage)
                        os.fsync(stage)
                        raise
                    node = candidate[1]
                    if replace_copy(selected, expected, root, anchor, work, stage, candidate, pairing, root_id,
                                    job_id, bookmarks[node['id']]):
                        result['released'] += 1
                        result['releasedBytes'] += candidate[-1]
                    else:
                        result['preserved'] += 1
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for field in ('folder', 'journal', 'pairing', 'alias-helper'):
        parser.add_argument('--' + field, type=Path, required=True)
    parser.add_argument('--device', type=int, required=True)
    parser.add_argument('--inode', type=int, required=True)
    parser.add_argument('--keep-local', action='store_true')
    parser.add_argument('--save-changes', action='store_true')
    parser.add_argument('--parallel-colab', action='store_true')
    parser.add_argument('--private-permissions', action='store_true')
    parser.add_argument('--progress-file', type=Path)
    parser.add_argument('--pause-file', type=Path)
    args = parser.parse_args()

    def report(stage, verified, total):
        tx._save(args.progress_file, dict(stage=stage, verified=verified, total=total))

    try:
        if args.parallel_colab and read_pairing(args.pairing).get('provider') != 'googleDrive':
            raise ArchiveError('选定的归档库未连接 Google Drive。')
        result = rearchive(args.folder, (args.device, args.inode), args.journal, args.pairing,
                           args.alias_helper, keep_local=args.keep_local, save_changes=args.save_changes,
                           private_permissions=args.private_permissions,
                           progress=report if args.progress_file else None, pause_file=args.pause_file)
    except ArchivePaused:
        return 76
    except (ArchiveError, OSError, ValueError, KeyError, subprocess.SubprocessError) as exc:
        print(str(exc), file=sys.stderr)
        return 75 if getattr(exc, 'retryable', False) else 1
    print(json.dumps(result, ensure_ascii=False))
    return 0


if __name__ == '__main__':
    sys.exit(main())
