"""Restore an immutable archive below a user-confirmed local sync root."""
import argparse
import contextlib
import ctypes
import errno
import hashlib
import http.client
import io
import json
import os
from pathlib import Path
import re
import secrets
import socket
import stat
import subprocess
import sys

import file_metadata
from folder_archive import (ArchiveError, BridgeClient, CHUNK, FolderSnapshot, READ_DIR, READ_FILE,
                            SF_DATALESS, TransferError, file_chunks, open_at, read_pairing, validate_name)
from folder_backend import (HEX, MAX_CATALOG, RequestError, Tree, canonical, fingerprint,
                            is_directory, unique_keys)


def identity(fd):
    st = os.fstat(fd)
    return st.st_dev, st.st_ino


@contextlib.contextmanager
def directory_at(fd, components):
    with contextlib.ExitStack() as stack:
        for part in components:
            fd = stack.enter_context(open_at(part, READ_DIR, fd))
        yield fd


@contextlib.contextmanager
def checked_root(path, expected):
    if not path.is_absolute() or '..' in path.parts or path == Path('/'):
        raise ArchiveError('请选择一个本地同步根目录。')
    with open_at('/', READ_DIR) as base, directory_at(base, path.parts[1:]) as root:
        if identity(root) != expected:
            raise ArchiveError('同步根目录已更换，请重新选择并确认。')
        yield root


def valid_relative(parts):
    if (not isinstance(parts, list) or not 1 <= len(parts) <= 128
            or not all(isinstance(x, str) for x in parts)):
        raise ArchiveError('归档缺少有效的根目录相对路径。')
    for part in parts:
        validate_name(part)
    if len('/'.join(parts).encode()) > 2048:
        raise ArchiveError('归档的恢复路径太长。')


def decode_origin(item, archive_id, root_id=None):
    if (not isinstance(item, dict) or item.get('archiveID') != archive_id or
            type(item.get('version')) is not int or item['version'] not in (1, 2)):
        raise ArchiveError('恢复路径所属的归档库有误。')
    parts = item.get('relativePath')
    valid_relative(parts)
    if item['version'] == 2:
        prefix = item.get('sourceRootSubpath', [])
        if not isinstance(prefix, list):
            raise ArchiveError('归档的来源目录无效。')
        physical = [item.get('sourceRootName')] + prefix + parts
        valid_relative(physical)
        expected_id = fingerprint('/'.join(physical))
    else:
        expected_id = fingerprint(parts[-1])
    if item.get('rootID') != expected_id or (root_id is not None and item['rootID'] != root_id):
        raise ArchiveError('云端路径与所选的归档文件夹不一致。')
    return parts


class ArchiveReader(BridgeClient):
    def get(self, resource, maximum, destination):
        conn = http.client.HTTPConnection('127.0.0.1', self.pairing['port'], timeout=15)
        try:
            self.verify_listener(conn)
            conn.sock.settimeout(3600)
            conn.request('GET', '/v2/' + resource, headers={
                'Authorization': 'Bearer ' + self.read_token, 'Connection': 'close'})
            reply = conn.getresponse()
            if reply.status != 200:
                reason = reply.read(256).decode('utf-8', 'replace')
                raise TransferError(reply.status, reason, None)
            header = reply.getheader('Content-Length', '')
            if not re.fullmatch(r'[0-9]{1,19}', header) or int(header) > maximum:
                raise ArchiveError('云端返回的文件长度不符合归档清单。')
            length = int(header)
            remaining = length
            digest = hashlib.sha256()
            while remaining:
                part = reply.read(min(CHUNK, remaining))
                if not part:
                    raise ArchiveError('下载中断，请重新恢复。')
                destination.write(part)
                digest.update(part)
                remaining -= len(part)
            return length, digest.hexdigest()
        except (http.client.HTTPException, ConnectionError, socket.timeout) as exc:
            raise ArchiveError('归档连接中断，请检查网络和百度授权后重试。') from exc
        finally:
            conn.close()

    def metadata(self, resource):
        buf = io.BytesIO()
        self.get(resource, MAX_CATALOG, buf)
        return buf.getvalue()


def list_origins(reader):
    data = json.loads(reader.metadata('origins.json'), object_pairs_hook=unique_keys)
    if not isinstance(data, list):
        raise ArchiveError('云端恢复路径列表有误。')
    seen = set()
    result = []
    for item in data:
        parts = decode_origin(item, reader.pairing['archiveID'])
        key = item['rootID']
        if key in seen:
            raise ArchiveError('云端恢复路径存在重复。')
        seen.add(key)
        entry = {'rootID': key, 'relativePath': parts}
        if item['version'] == 2:
            entry['sourceRootName'] = item['sourceRootName']
            entry['sourceRootSubpath'] = item.get('sourceRootSubpath', [])
        result.append(entry)
    return sorted(result, key=lambda entry: (entry.get('sourceRootName', ''), entry.get('sourceRootSubpath', []), entry['relativePath']))


def rename_exclusive(source_fd, source, target_fd, destination):
    # macOS renameatx_np(RENAME_EXCL) publishes the entire new subtree atomically.
    lib = ctypes.CDLL(None, use_errno=True)
    native = lib.renameatx_np
    native.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    native.restype = ctypes.c_int
    if native(source_fd, os.fsencode(source), target_fd, os.fsencode(destination), 4) != 0:
        number = ctypes.get_errno()
        if number in (errno.EEXIST, errno.ENOTEMPTY):
            raise ArchiveError('目标已存在，未覆盖。请另选同步根目录。')
        raise OSError(number, os.strerror(number))


def stage_stamp(info):
    return info.st_dev, info.st_ino, info.st_mode, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def primary_group(fd):
    if os.fstat(fd).st_gid != os.getegid():
        os.fchown(fd, -1, os.getegid())


def discard_partial(stage, created):
    for parts in sorted(created, key=len, reverse=True):
        try:
            with directory_at(stage, parts[:-1]) as parent:
                info = os.stat(parts[-1], dir_fd=parent, follow_symlinks=False)
                stamp, is_dir = created[parts]
                if is_dir and stage_stamp(info)[:3] == stamp[:3]:
                    os.rmdir(parts[-1], dir_fd=parent)  # Only if still empty.
                elif not is_dir and stage_stamp(info) == stamp:
                    os.unlink(parts[-1], dir_fd=parent)
        except OSError:
            continue


def make_tree(reader, tree, node, parent, prefix, created):
    name = node['name']
    path = prefix + (name,)
    if is_directory(node):
        os.mkdir(name, 0o700, dir_fd=parent)
        with open_at(name, READ_DIR, parent) as fd:
            created[path] = (stage_stamp(os.fstat(fd)), True)
            for child in tree.children.get(node['id'], []):
                make_tree(reader, tree, child, fd, path, created)
            primary_group(fd)
            os.fchmod(fd, 0o755)
            created[path] = (stage_stamp(os.fstat(fd)), True)
            os.fsync(fd)
    elif 'symlinkTarget' in node:
        os.symlink(node['symlinkTarget'], name, dir_fd=parent)
        if os.stat(name, dir_fd=parent, follow_symlinks=False).st_gid != os.getegid():
            os.chown(name, -1, os.getegid(), dir_fd=parent, follow_symlinks=False)
        created[path] = (stage_stamp(os.stat(name, dir_fd=parent, follow_symlinks=False)), False)
    else:
        flags = os.O_EXCL | os.O_CREAT | os.O_WRONLY | os.O_NOFOLLOW
        with os.fdopen(os.open(name, flags, 0o600, dir_fd=parent), 'wb') as out:
            try:
                observed = reader.get('files/' + node['id'], node['size'], out)
                if observed != (node['size'], node['sha256']):
                    raise ArchiveError('云端文件校验失败：' + tree.paths[node['id']])
                out.flush()
                primary_group(out.fileno())
                file_metadata.apply(out.fileno(), node.get('extendedAttributes', {}))
                permissions = node.get('permissions', file_metadata.DEFAULT_PERMISSIONS)
                os.fchmod(out.fileno(), permissions)
                if stat.S_IMODE(os.fstat(out.fileno()).st_mode) != permissions:
                    raise ArchiveError('目标位置无法保留归档文件权限：' + tree.paths[node['id']])
                os.fsync(out.fileno())
            finally:
                out.flush()
                created[path] = (stage_stamp(os.fstat(out.fileno())), False)


def entry_record(parent, name):
    """Snapshot an ordinary, unmodified Finder entry without following it."""
    from release_local import _require_no_acl
    with open_at(name, READ_FILE, parent) as fd:
        before = os.fstat(fd)
        if (not stat.S_ISREG(before.st_mode) or before.st_uid != os.geteuid()
                or before.st_nlink != 1 or not 1 <= before.st_size <= 4 * 1024 * 1024):
            raise ArchiveError('目标不是可替换的归档入口，已保留。')
        _require_no_acl(fd, name)
        digest = hashlib.sha256()
        count = 0
        while True:
            block = os.read(fd, CHUNK)
            if not block:
                break
            count += len(block)
            if count > before.st_size:
                raise ArchiveError('归档入口在读取时变化，已保留。')
            digest.update(block)
        lib = ctypes.CDLL(None, use_errno=True)
        names_fn = lib.flistxattr
        names_fn.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int]
        names_fn.restype = ctypes.c_ssize_t
        value_fn = lib.fgetxattr
        value_fn.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_void_p,
                            ctypes.c_size_t, ctypes.c_uint32, ctypes.c_int]
        value_fn.restype = ctypes.c_ssize_t
        size = names_fn(fd, None, 0, 0)
        if not 0 <= size <= 1024 * 1024:
            raise ArchiveError('无法核对归档入口的属性，已保留。')
        names = ctypes.create_string_buffer(max(1, size))
        if names_fn(fd, names, size, 0) != size:
            raise ArchiveError('归档入口的属性发生变化，已保留。')
        attrs = {}
        for key in names.raw[:size].split(b'\0'):
            if not key:
                continue
            amount = value_fn(fd, key, None, 0, 0, 0)
            if not 0 <= amount <= 4 * 1024 * 1024:
                raise ArchiveError('无法核对归档入口的属性，已保留。')
            value = ctypes.create_string_buffer(max(1, amount))
            if value_fn(fd, key, value, amount, 0, 0) != amount:
                raise ArchiveError('归档入口的属性发生变化，已保留。')
            attrs[key] = value.raw[:amount]
        after = os.fstat(fd)
        if count != before.st_size or stage_stamp(before) != stage_stamp(after):
            raise ArchiveError('归档入口在读取时变化，已保留。')
        return {'id': (after.st_dev, after.st_ino), 'mode': after.st_mode,
                'uid': after.st_uid, 'gid': after.st_gid, 'flags': after.st_flags,
                'mtime': after.st_mtime_ns, 'bytes': count,
                'sha256': digest.hexdigest(), 'attributes': attrs}


def inspect_entry(helper, pairing_path, root_id, path):
    if not helper.is_absolute() or not os.access(helper, os.X_OK):
        raise ArchiveError('缺少已安装的归档入口检查程序。')
    request = {'version': 1, 'pairingPath': str(pairing_path),
               'rootID': root_id, 'destination': str(path)}
    try:
        result = subprocess.run([str(helper), '--inspect-folder-alias'],
                                input=json.dumps(request).encode(), capture_output=True, timeout=180)
    except (OSError, subprocess.SubprocessError) as exc:
        raise ArchiveError('未能确认原位置的归档入口，已保留。') from exc
    if result.returncode:
        raise ArchiveError('原位置已有项目，未覆盖。' + result.stderr.decode('utf-8', 'replace')[:800])
    try:
        answer = json.loads(result.stdout)
    except (ValueError, TypeError):
        raise ArchiveError('归档入口检查没有返回有效回执。') from None
    if not isinstance(answer, dict) or answer.get('version') != 1 or answer.get('valid') is not True:
        raise ArchiveError('原位置不是此归档对应的入口，未覆盖。')
    return answer


ENTRY_NAME = '百度归档'


def approved_entry(fd, name, inspect, inside):
    before = entry_record(fd, name)
    approved = inspect(inside)
    if (approved.get('sha256'), approved.get('bytes')) != (before['sha256'], before['bytes']):
        raise ArchiveError('归档入口与检查回执不一致，已保留。')
    if entry_record(fd, name) != before:
        raise ArchiveError('归档入口在检查期间变化，已保留。')
    return before


def destination_parent(stack, root, parts, inspect=None):
    """Find the longest existing prefix, rejecting linked/replaced ancestors."""
    fd = root
    for i, name in enumerate(parts):
        try:
            child = stack.enter_context(open_at(name, READ_DIR, fd))
        except FileNotFoundError:
            return fd, i, None, None
        except OSError as exc:
            if exc.errno == errno.ENOTDIR and i == len(parts) - 1 and inspect is not None:
                return fd, i, approved_entry(fd, name, inspect, False), None
            if exc.errno in (errno.ELOOP, errno.ENOTDIR):
                raise ArchiveError('恢复路径已经被文件或符号链接占用：' + name) from exc
            raise
        if i == len(parts) - 1 and inspect is not None:
            try:
                entry = approved_entry(child, ENTRY_NAME, inspect, True)
            except FileNotFoundError:
                break
            return fd, i, entry, child
        fd = child
    raise ArchiveError('目标文件夹已存在，未覆盖。请另选同步根目录。')


def plan_merge(tree, destination, validate_leaf=None):
    """Identify absent subtrees, unchanged local items and retained directories; never traverse extras."""
    if any(row['name'].startswith('.') for row in tree.rows.values()):
        raise ArchiveError('此归档包含点开头的隐藏项目。请另选空的恢复位置。')
    if any(row['name'] == ENTRY_NAME for row in tree.children.get(tree.root['id'], [])):
        raise ArchiveError('归档中已有与本地归档入口同名的项目。请另选空的恢复位置。')
    directories = {(): identity(destination)}
    present = {}
    missing = []
    aliases = {}

    def visit(node, fd, prefix):
        for child in tree.children.get(node['id'], []):
            name = child['name']
            path = (*prefix, name)
            try:
                info = os.stat(name, dir_fd=fd, follow_symlinks=False)
            except FileNotFoundError:
                missing.append(path)
                continue
            if stat.S_ISDIR(info.st_mode) and is_directory(child):
                with open_at(name, READ_DIR, fd) as sub:
                    directories[path] = identity(sub)
                    if directories[path] != (info.st_dev, info.st_ino) or info.st_dev != directories[()][0]:
                        raise ArchiveError('恢复位置的子目录已变化或跨卷：' + '/'.join(path))
                    visit(child, sub, path)
                continue
            stamp = stage_stamp(info)
            if (validate_leaf is not None and 'sha256' in child and stat.S_ISREG(info.st_mode)
                    and info.st_nlink == 1 and not info.st_flags & SF_DATALESS):
                record = validate_leaf(fd, name, child)
                if record is not None:
                    if (record['id'] != stamp[:2] or
                            stage_stamp(os.stat(name, dir_fd=fd, follow_symlinks=False)) != stamp):
                        raise ArchiveError('文件归档入口在核对时已更换：' + '/'.join(path))
                    aliases[path] = record
                    continue
            if stat.S_ISLNK(info.st_mode) and 'symlinkTarget' in child:
                same = os.readlink(name, dir_fd=fd) == child['symlinkTarget']
            elif ('sha256' in child and stat.S_ISREG(info.st_mode) and info.st_size == child['size']
                  and info.st_nlink == 1 and not info.st_flags & SF_DATALESS):
                if 'permissions' in child and stat.S_IMODE(info.st_mode) != child['permissions']:
                    raise ArchiveError('同名文件的权限与归档不一致，已保留原文件：' + '/'.join(path))
                with open_at(name, READ_FILE, fd) as file:
                    if stage_stamp(os.fstat(file)) != stamp:
                        raise ArchiveError('恢复位置的文件发生变化：' + '/'.join(path))
                    digest = hashlib.sha256()
                    for _ in file_chunks(file, child['size'], digest):
                        pass
                    same = digest.hexdigest() == child['sha256']
                    if same and file_metadata.capture(file, '/'.join(path)) != child.get('extendedAttributes', {}):
                        raise ArchiveError('同名文件的扩展属性与归档不一致，已保留原文件：' + '/'.join(path))
                    same = same and stage_stamp(os.fstat(file)) == stamp
            else:
                same = False
            if not same or stage_stamp(os.stat(name, dir_fd=fd, follow_symlinks=False)) != stamp:
                raise ArchiveError('原位置已有不同的同名项目，已保留：' + '/'.join(path))
            present[path] = stamp

    visit(tree.root, destination, ())
    return directories, present, missing, aliases


def merge_verified(stage, name, sync_root, expected_root, parts, plan, entry, created, nodes):
    directories, present, missing, aliases = plan

    @contextlib.contextmanager
    def checked_parent(relative):
        with contextlib.ExitStack() as stack:
            base = stack.enter_context(checked_root(sync_root, expected_root))
            fd = stack.enter_context(directory_at(base, parts))
            if identity(fd) != directories[()]:
                raise ArchiveError('恢复期间保留的原文件夹已更换。')
            marker = os.stat(ENTRY_NAME, dir_fd=fd, follow_symlinks=False)
            if stage_stamp(marker) != alias_stamp:
                raise ArchiveError('恢复期间原文件夹内的归档入口已改变。')
            for i, component in enumerate(relative, 1):
                fd = stack.enter_context(open_at(component, READ_DIR, fd))
                if identity(fd) != directories[relative[:i]]:
                    raise ArchiveError('恢复期间原有子目录已更换：' + '/'.join(relative[:i]))
            yield fd

    with checked_root(sync_root, expected_root) as base, directory_at(base, parts) as kept:
        info = os.stat(ENTRY_NAME, dir_fd=kept, follow_symlinks=False)
        if identity(kept) != directories[()] or entry_record(kept, ENTRY_NAME) != entry:
            raise ArchiveError('恢复期间原文件夹或其中的归档入口已改变。')
        alias_stamp = stage_stamp(info)

    def verify_existing():
        for path in directories:
            with checked_parent(path):
                pass
        for path, stamp in present.items():
            with checked_parent(path[:-1]) as parent:
                if stage_stamp(os.stat(path[-1], dir_fd=parent, follow_symlinks=False)) != stamp:
                    raise ArchiveError('恢复期间同名文件已被更换：' + '/'.join(path))

    verify_existing()
    for path, record in aliases.items():
        with checked_parent(path[:-1]) as parent:
            if entry_record(parent, path[-1]) != record:
                raise ArchiveError('恢复期间文件归档入口已改变：' + '/'.join(path))
    for path in missing:
        with checked_parent(path[:-1]) as parent, directory_at(stage, (name, *path[:-1])) as source:
            leaf = path[-1]
            stamp, _ = created[(name, *path)]
            if stage_stamp(os.stat(leaf, dir_fd=source, follow_symlinks=False)) != stamp:
                raise ArchiveError('已校验的暂存项目发生变化：' + '/'.join(path))
            rename_exclusive(source, leaf, parent, leaf)
            os.fsync(parent)
            os.fsync(source)
    for path, record in aliases.items():
        leaf = path[-1]
        with checked_parent(path[:-1]) as parent, directory_at(stage, (name, *path[:-1])) as source:
            stamp, _ = created[(name, *path)]
            publish_over_entry(source, leaf, parent, leaf, record, leaf_stamp=stamp)
    # Every published item originated in the verified stage. macOS changes ctime on rename;
    # its identity, mode and (for leaf items) size and mtime must still match.
    for staged, (stamp, is_dir) in created.items():
        path = staged[1:]
        if is_dir:
            directories.setdefault(path, stamp[:2])
        elif path not in present:
            with checked_parent(path[:-1]) as parent:
                actual = stage_stamp(os.stat(path[-1], dir_fd=parent, follow_symlinks=False))
                if actual[:5] != stamp[:5]:
                    raise ArchiveError('恢复后的文件已变化，请核对：' + '/'.join(path))
                node = nodes['/'.join(staged)]
                if 'sha256' in node:
                    with open_at(path[-1], READ_FILE, parent) as fd:
                        if (stage_stamp(os.fstat(fd)) != actual or
                                file_metadata.capture(fd, '/'.join(path)) != node.get('extendedAttributes', {}) or
                                stage_stamp(os.fstat(fd)) != actual):
                            raise ArchiveError('恢复后的文件或扩展属性已变化，请核对：' + '/'.join(path))
                present[path] = actual
    verify_existing()

    # The fully restored real directory supersedes its generated bookmark. A
    # competing writer can replace the public name; isolate and verify it again
    # before unlinking anything. Unknown objects stay intact for the user.
    with checked_parent(()) as kept:
        if entry_record(kept, ENTRY_NAME) != entry:
            raise ArchiveError('归档文件已恢复，原目录内的入口发生变化，已保留。')
        isolated = '.verified-archive-entry'
        rename_exclusive(kept, ENTRY_NAME, stage, isolated)
        try:
            if entry_record(stage, isolated) != entry:
                raise ArchiveError('归档文件已恢复，原入口被另一个项目替换，已保留。')
            os.fsync(kept)
            os.fsync(stage)
        except (OSError, ArchiveError):
            rename_exclusive(stage, isolated, kept, ENTRY_NAME)
            os.fsync(kept)
            raise
        os.unlink(isolated, dir_fd=stage)
        os.fsync(stage)


def swap_entries(source_fd, source, target_fd, destination):
    lib = ctypes.CDLL(None, use_errno=True)
    native = lib.renameatx_np
    native.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    native.restype = ctypes.c_int
    if native(source_fd, os.fsencode(source), target_fd, os.fsencode(destination), 2) != 0:
        number = ctypes.get_errno()
        raise ArchiveError('此位置无法原子替换归档入口，原项目已保留：' + os.strerror(number))


def publish_over_entry(stage, source, parent, name, record, *, leaf_stamp=None):
    """Swap a verified staged file or directory with its approved Finder entry."""
    if entry_record(parent, name) != record:
        raise ArchiveError('恢复期间原位置的归档入口已改变，未覆盖。')
    prepared = os.stat(source, dir_fd=stage, follow_symlinks=False)
    if leaf_stamp is None:
        if not stat.S_ISDIR(prepared.st_mode):
            raise ArchiveError('已校验的恢复目录发生变化，原入口已保留。')
    elif not stat.S_ISREG(prepared.st_mode) or stage_stamp(prepared) != leaf_stamp:
        raise ArchiveError('已校验的恢复文件发生变化，原入口已保留。')
    swap_entries(stage, source, parent, name)
    held = os.stat(source, dir_fd=stage, follow_symlinks=False)
    try:
        if entry_record(stage, source) != record:
            raise ArchiveError('恢复期间原位置被替换，已保留原项目。')
        visible = os.stat(name, dir_fd=parent, follow_symlinks=False)
        if stage_stamp(visible)[:3] != stage_stamp(prepared)[:3]:
            raise ArchiveError('恢复期间发布位置已改变，已保留暂存项目。')
        os.fsync(parent)
        os.fsync(stage)
    except Exception:
        try:
            visible = os.stat(name, dir_fd=parent, follow_symlinks=False)
            isolated = os.stat(source, dir_fd=stage, follow_symlinks=False)
            if stage_stamp(visible)[:5] == stage_stamp(prepared)[:5] and \
                    (isolated.st_dev, isolated.st_ino, isolated.st_mode) == (held.st_dev, held.st_ino, held.st_mode):
                swap_entries(stage, source, parent, name)
                os.fsync(parent)
                os.fsync(stage)
        except (OSError, ArchiveError):
            pass  # Keep both objects if either pathname was independently replaced.
        raise
    # The restored directory is now complete. Only our unchanged, proven alias is disposable.
    try:
        if entry_record(stage, source) == record:
            os.unlink(source, dir_fd=stage)
            os.fsync(stage)
    except (OSError, ArchiveError):
        pass


def restore(reader, root_id, sync_root, expected_root, expected_parts, *, alias_helper=None,
            pairing_path=None, inspect_alias=None, validate_leaf=None):
    if not isinstance(root_id, str) or not HEX.fullmatch(root_id):
        raise ArchiveError('所选归档标识无效。')
    valid_relative(expected_parts)
    archive_id = reader.pairing['archiveID']
    bound = json.loads(reader.metadata('restore-info/' + root_id), object_pairs_hook=unique_keys)
    if not isinstance(bound, dict):
        raise ArchiveError('云端恢复记录无效。')
    parts = decode_origin(bound.get('origin'), archive_id, root_id)
    if parts != expected_parts:
        raise ArchiveError('云端恢复路径与已确认的预览不同，请重新选择。')
    tree = Tree(reader.metadata('trees/' + root_id), archive_id, root_id)
    if hashlib.sha256(tree.raw).hexdigest() != bound.get('catalogSHA256'):
        raise ArchiveError('云端目录清单与绑定的恢复记录不一致。')
    origin = bound['origin']
    if (tree.version == 3) != (origin['version'] == 2) or (tree.version == 3 and
            (tree.relative_path != parts or tree.source_root_name != origin['sourceRootName'] or
             tree.source_root_subpath != origin.get('sourceRootSubpath', []))):
        raise ArchiveError('百度原件路径与已确认的恢复路径不一致。')
    with contextlib.ExitStack() as stack:
        root = stack.enter_context(checked_root(sync_root, expected_root))
        inspect = None
        if inspect_alias is not None:
            inspect = lambda inside: inspect_alias()
        elif alias_helper is not None:
            if pairing_path is None:
                raise ArchiveError('缺少用于核对归档入口的本机连接。')
            def inspect(inside):
                target_path = sync_root.joinpath(*parts)
                return inspect_entry(alias_helper, pairing_path, root_id,
                                     target_path / ENTRY_NAME if inside else target_path)
        target, i, existing_entry, retained = destination_parent(stack, root, parts, inspect)
        if retained is not None and validate_leaf is None and alias_helper is not None:
            from file_entries import approved_leaf
            def validate_leaf(parent, name, node):
                return approved_leaf(parent, name, node, reader.pairing, root_id)
        merge = plan_merge(tree, retained, validate_leaf) if retained is not None else None
        # Create a private, same-volume staging directory at the checked destination.
        stage = '.baidu-restore-' + secrets.token_hex(12)
        os.mkdir(stage, 0o700, dir_fd=target)
        stagefd = stack.enter_context(open_at(stage, READ_DIR, target))
        suffix = parts[i:]
        created = {}
        work = stagefd
        staged_path = sync_root.joinpath(*parts[:i], stage, *suffix)
        try:
            for depth, component in enumerate(suffix[:-1], 1):
                os.mkdir(component, 0o755, dir_fd=work)
                work = stack.enter_context(open_at(component, READ_DIR, work))
                created[tuple(suffix[:depth])] = (stage_stamp(os.fstat(work)), True)
            make_tree(reader, tree, tree.root, work, tuple(suffix[:-1]), created)
            with open_at(tree.root['name'], READ_DIR, work) as completed:
                cloud_parts = tree.relative_path if tree.version == 3 else None
                snap = FolderSnapshot(staged_path, completed, archive_id, relative_path=cloud_parts,
                                      source_root_name=tree.source_root_name, source_root_subpath=tree.source_root_subpath)
                if canonical(snap.nodes.values(), archive_id, snap.relative_path,
                             snap.source_root_name, snap.source_root_subpath) != tree.raw:
                    raise ArchiveError('下载后的整夹内容与归档清单不一致。')
                snap.verify()
            with checked_root(sync_root, expected_root) as current, directory_at(current, parts[:i]) as parent:
                if identity(target) != identity(parent):
                    raise ArchiveError('恢复过程中目标目录被更换，请重新选择。')
                with contextlib.ExitStack() as chain:
                    ancestor = stagefd
                    for component in suffix[:-1]:
                        if os.listdir(ancestor) != [component]:
                            raise ArchiveError('恢复过程中暂存目录出现其他项目。')
                        ancestor = chain.enter_context(open_at(component, READ_DIR, ancestor))
                    if os.listdir(ancestor) != [suffix[-1]]:
                        raise ArchiveError('恢复过程中暂存目录出现其他项目。')
                with open_at(stage, READ_DIR, parent) as checked:
                    if identity(checked) != identity(stagefd):
                        raise ArchiveError('恢复暂存目录已移动。')
                if merge is not None:
                    merge_verified(stagefd, suffix[0], sync_root, expected_root, parts, merge, existing_entry,
                                   created, snap.nodes)
                    discard_partial(stagefd, created)
                elif existing_entry is None:
                    rename_exclusive(stagefd, suffix[0], parent, suffix[0])
                else:
                    publish_over_entry(stagefd, suffix[0], parent, suffix[0], existing_entry)
                os.fsync(parent)
        except Exception as exc:
            discard_partial(stagefd, created)
            try:
                with open_at(stage, READ_DIR, target) as checked:
                    if identity(checked) != identity(stagefd):
                        raise ArchiveError('恢复暂存位置已变化。') from exc
                os.rmdir(stage, dir_fd=target)
            except OSError:
                raise ArchiveError(str(exc) + ' 剩余暂存项目位于：' + str(staged_path.parents[len(suffix)-1])) from exc
            raise
        try:
            with open_at(stage, READ_DIR, target) as checked:
                if identity(checked) == identity(stagefd):
                    os.rmdir(stage, dir_fd=target)
        except OSError:
            pass  # Preserve unexpected objects in the private stage.
    return {'restored': True, 'relativePath': parts, 'replacedAlias': existing_entry is not None and merge is None,
            'mergedIntoExistingFolder': merge is not None, 'removedArchiveEntry': merge is not None}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--pairing', type=Path, required=True)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument('--list', action='store_true')
    group.add_argument('--root-id')
    parser.add_argument('--sync-root', type=Path)
    parser.add_argument('--root-device', type=int)
    parser.add_argument('--root-inode', type=int)
    parser.add_argument('--expected-relative')
    parser.add_argument('--alias-helper', type=Path)
    args = parser.parse_args()
    try:
        reader = ArchiveReader(read_pairing(args.pairing))
        if args.list:
            result = list_origins(reader)
        else:
            if None in (args.sync_root, args.root_device, args.root_inode, args.expected_relative):
                parser.error('恢复需要已确认的同步根目录及目标路径。')
            result = restore(reader, args.root_id, args.sync_root, (args.root_device, args.root_inode),
                             json.loads(args.expected_relative), alias_helper=args.alias_helper,
                             pairing_path=args.pairing)
        print(json.dumps(result, ensure_ascii=False))
    except (ArchiveError, RequestError, OSError, ValueError, TypeError) as exc:
        print(str(exc), file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
