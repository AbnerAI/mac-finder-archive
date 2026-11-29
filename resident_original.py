"""Reuse verified resident bytes from the File Provider without requesting materialization."""
import contextlib
import ctypes
import errno
import hashlib
import json
import os
from pathlib import Path
import secrets
import shutil
import stat
import subprocess
import sys

import file_metadata
from folder_archive import ArchiveError, READ_DIR, READ_FILE, SF_DATALESS, file_chunks, open_at
from folder_backend import HEX
from folder_restore import checked_root, identity, primary_group, rename_exclusive, stage_stamp, valid_relative


def disable_materialization():
    # Darwin sys/resource.h, and Apple TN3150. Only the dedicated worker changes its process policy.
    if sys.platform != 'darwin':
        return False
    lib = ctypes.CDLL(None, use_errno=True)
    return lib.setiopolicy_np(3, 0, 1) == 0 and lib.getiopolicy_np(3, 0) == 1


@contextlib.contextmanager
def cloud_parent(root, expected, parts):
    with contextlib.ExitStack() as stack:
        fd = stack.enter_context(checked_root(root, expected))
        chain = [identity(fd)]
        for part in parts:
            fd = stack.enter_context(open_at(part, READ_DIR, fd))
            chain.append(identity(fd))
            if chain[-1][0] != expected[0]:
                raise ArchiveError('归档缓存目录跨卷。')
        yield fd, chain


def copy_resident(request, output_fd):
    if not disable_materialization():
        return False
    output = os.fstat(output_fd)
    if (not stat.S_ISREG(output.st_mode) or output.st_nlink != 0 or output.st_size != 0
            or output.st_uid != os.getuid() or stat.S_IMODE(output.st_mode) != 0o600):
        return False
    root = Path(request['root'])
    expected = tuple(request['identity'])
    parts = request['parts']
    valid_relative(parts)
    name = parts[-1]
    with cloud_parent(root, expected, parts[:-1]) as (parent, chain):
        info = os.stat(name, dir_fd=parent, follow_symlinks=False)
        if not stat.S_ISREG(info.st_mode) or info.st_flags & SF_DATALESS or info.st_size != request['size']:
            return False
        stamp = stage_stamp(info)
        with open_at(name, READ_FILE, parent) as source, os.fdopen(os.dup(output_fd), 'wb') as out:
            if stage_stamp(os.fstat(source)) != stamp:
                return False
            digest = hashlib.sha256()
            for block in file_chunks(source, info.st_size, digest):
                out.write(block)
            after = os.fstat(source)
            if digest.hexdigest() != request['sha256'] or after.st_flags & SF_DATALESS or stage_stamp(after) != stamp:
                return False
        with cloud_parent(root, expected, parts[:-1]) as (attached, current):
            final = os.stat(name, dir_fd=attached, follow_symlinks=False)
            return current == chain and not (final.st_flags & SF_DATALESS) and stage_stamp(final) == stamp


@contextlib.contextmanager
def anonymous_file(stage):
    name = '.resident-' + secrets.token_hex(16)
    flags = os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
    fd = os.open(name, flags, 0o600, dir_fd=stage)
    try:
        if (os.stat(name, dir_fd=stage, follow_symlinks=False).st_ino != os.fstat(fd).st_ino):
            raise ArchiveError('取回暂存文件已被替换。')
        os.unlink(name, dir_fd=stage)
        yield fd
    finally:
        os.close(fd)


def discard_known_copy(stage, name, dest, source, node):
    """Do not discard an independently modified or replaced staging occupant."""
    try:
        named = os.stat(name, dir_fd=stage, follow_symlinks=False)
    except FileNotFoundError:
        return
    stamp = stage_stamp(os.fstat(dest))
    if (stage_stamp(named) != stamp or named.st_nlink != 1 or named.st_flags
            or named.st_size > node['size'] or named.st_uid != os.getuid()):
        return
    from release_local import _require_no_acl
    try:
        _require_no_acl(dest, name)
        actual = file_metadata.capture(dest)
        file_metadata.check_release_attributes(dest, name, actual)
    except (OSError, ValueError, ArchiveError):
        return
    expected = node.get('extendedAttributes', {})
    if any(expected.get(key) != value for key, value in actual.items()):
        return
    os.lseek(dest, 0, os.SEEK_SET)
    os.lseek(source, 0, os.SEEK_SET)
    remaining = named.st_size
    while remaining:
        chunk = os.read(dest, min(remaining, 1024 * 1024))
        if not chunk or chunk != os.read(source, len(chunk)):
            return
        remaining -= len(chunk)
    if (stage_stamp(os.fstat(dest)) == stamp
            and stage_stamp(os.stat(name, dir_fd=stage, follow_symlinks=False)) == stamp):
        os.unlink(name, dir_fd=stage)


def stage_resident(cloud_root, cloud_identity, parts, node, stage_fd):
    """Return a verified stamp at stage_fd/node['id'], or None on a cache miss."""
    if sys.platform != 'darwin' or not cloud_identity:
        return None
    stage = os.fstat(stage_fd)
    if not stat.S_ISDIR(stage.st_mode) or stage.st_uid != os.getuid() or stat.S_IMODE(stage.st_mode) != 0o700:
        raise ArchiveError('缓存副本需要保存在本机私有暂存目录。')
    key = node['id']
    if not HEX.fullmatch(key) or 'sha256' not in node or not parts or parts[-1] != node['name']:
        raise ArchiveError('无法核对原文件缓存的归档位置。')
    permissions = node.get('permissions', file_metadata.DEFAULT_PERMISSIONS)
    valid_relative(list(parts))
    request = dict(root=str(cloud_root), identity=cloud_identity, parts=list(parts),
                   size=node['size'], sha256=node['sha256'])
    with anonymous_file(stage_fd) as data:
        # The worker only receives an unlinked private file. A miss, timeout or
        # killed worker therefore cannot leave a named partial file in the stage.
        try:
            worker = subprocess.run([sys.executable, '-E', '-s', '-B', __file__, str(data)],
                                    input=json.dumps(request).encode(), stdout=subprocess.DEVNULL,
                                    stderr=subprocess.DEVNULL, pass_fds=(data,),
                                    timeout=max(60, 30 + node['size'] // 1048576))
        except (OSError, subprocess.TimeoutExpired):
            return None
        if worker.returncode or os.fstat(data).st_size != node['size']:
            return None
        primary_group(data)
        file_metadata.apply(data, node.get('extendedAttributes', {}))
        os.fchmod(data, permissions)
        os.fsync(data)
        lib = ctypes.CDLL(None, use_errno=True)
        # APFS can clone this verified anonymous file into the stage without a second allocation.
        # The public staging slot is populated only after a complete local re-read.
        temp = '.resident-ready-' + secrets.token_hex(16)
        cloned = lib.fclonefileat(data, stage_fd, os.fsencode(temp), 2) == 0
        if cloned:
            dest = os.open(temp, READ_FILE, dir_fd=stage_fd)
        else:
            number = ctypes.get_errno()
            if number not in (errno.ENOTSUP, errno.EXDEV, errno.EINVAL, errno.ENOSYS):
                raise OSError(number, os.strerror(number))
            dest = os.open(temp, os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=stage_fd)
        try:
            # A filesystem without cloning gets a normal exclusive local copy.
            if not cloned:
                os.lseek(data, 0, os.SEEK_SET)
                with os.fdopen(os.dup(data), 'rb') as src, os.fdopen(os.dup(dest), 'wb') as out:
                    shutil.copyfileobj(src, out, 1024 * 1024)
                file_metadata.apply(dest, node.get('extendedAttributes', {}))
            primary_group(dest)  # CLONE_NOOWNERCOPY can inherit the private directory's group.
            if not cloned:
                os.fchmod(dest, permissions)
            os.fsync(dest)
            from fetch_original import checked_file
            final = checked_file(stage_fd, dict(node, name=temp))
            if stage_stamp(os.fstat(dest)) != final:
                raise ArchiveError('暂存的缓存副本已被替换。')
            rename_exclusive(stage_fd, temp, stage_fd, key)
            os.fsync(stage_fd)
            final = stage_stamp(os.fstat(dest))
            if stage_stamp(os.stat(key, dir_fd=stage_fd, follow_symlinks=False)) != final:
                raise ArchiveError('发布的暂存缓存副本已变化。')
            return final
        finally:
            try:
                discard_known_copy(stage_fd, temp, dest, data, node)
            finally:
                os.close(dest)


if __name__ == '__main__':
    try:
        request = json.loads(sys.stdin.buffer.read(65537))
        status = 0 if len(sys.argv) == 2 and copy_resident(request, int(sys.argv[1])) else 3
    except (OSError, ArchiveError, ValueError, TypeError, KeyError):
        status = 3
    sys.exit(status)
