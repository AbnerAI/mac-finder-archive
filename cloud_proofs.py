"""Private receipts for a SHA-256 readback of one independently observed Baidu object."""
import contextlib
import datetime
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import secrets
import stat


def _server_time(value):
    if not isinstance(value, str) or not re.fullmatch(
            r'[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,9})?(?:Z|[+-][0-9]{2}:[0-9]{2})', value):
        return None
    try:
        # Keep the exact server string for comparisons, including nanoseconds.
        checked = re.sub(r'\.[0-9]+', '', value).replace('Z', '+00:00')
        datetime.datetime.fromisoformat(checked)
    except ValueError:
        return None
    return value


def observation(row):
    # Never derive these fields from a submitted body or upload receipt.
    fsid = row.get('fsid')
    if type(fsid) is int:
        fsid = str(fsid)
    if not isinstance(fsid, str) or not re.fullmatch(r'[1-9][0-9]{0,31}', fsid):
        fsid = None
    opaque = row.get('md5')
    if not isinstance(opaque, str) or not re.fullmatch(r'[a-zA-Z0-9]{32}', opaque):
        opaque = None
    size = row.get('size')
    if type(size) is not int or not 0 <= size < 2**63:
        size = None
    return fsid, opaque, size, _server_time(row.get('server_ctime')), _server_time(row.get('server_mtime'))


class ReadbackProofs:
    """One atomic 32-byte MAC per library/path. Missing or unreadable receipts are always misses."""
    def __init__(self, library, directory=None, key=None):
        self.library = library
        self.directory = Path(directory) if directory is not None else None
        self.key = key if isinstance(key, bytes) and len(key) == 32 else secrets.token_bytes(32)
        if key != self.key or self.directory is None or not self.directory.is_absolute():
            self.directory = None
        self.memory = {}

    def _name(self, path):
        return hashlib.sha256((self.library + '\0' + path).encode()).hexdigest() + '.proof'

    def tag(self, path, size, digest, version):
        payload = json.dumps(['bdpan-sha256-readback-v1', self.library, path, size, digest, version],
                             ensure_ascii=False, separators=(',', ':')).encode()
        return hmac.digest(self.key, payload, 'sha256')

    @contextlib.contextmanager
    def _directory_fd(self, create):
        directory = self.directory
        flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
        if directory.resolve() != directory or directory.name in ('', '.', '..'):
            raise OSError('Unsafe proof directory')
        parent = os.open(directory.parent, flags)
        try:
            self._private(os.fstat(parent), is_dir=True)
            if create:
                try:
                    os.mkdir(directory.name, 0o700, dir_fd=parent)
                except FileExistsError:
                    pass
            fd = os.open(directory.name, flags, dir_fd=parent)
            try:
                self._private(os.fstat(fd), is_dir=True)
                yield fd
            finally:
                os.close(fd)
        finally:
            os.close(parent)

    @staticmethod
    def _private(info, is_dir=False):
        if is_dir:
            ok = stat.S_ISDIR(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o700
        else:
            ok = stat.S_ISREG(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o600 and info.st_nlink == 1
        if not ok or info.st_uid != os.getuid():
            raise OSError('Untrusted proof storage')

    def matches(self, path, tag):
        name = self._name(path)
        if self.directory is None:
            return hmac.compare_digest(self.memory.get(name, b''), tag)
        try:
            with self._directory_fd(False) as directory:
                flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
                with os.fdopen(os.open(name, flags, dir_fd=directory), 'rb') as receipt:
                    info = os.fstat(receipt.fileno())
                    self._private(info)
                    return info.st_size == len(tag) and hmac.compare_digest(receipt.read(len(tag) + 1), tag)
        except (OSError, RuntimeError):
            return False

    def remember(self, path, tag):
        name = self._name(path)
        if self.directory is None:
            self.memory[name] = tag
            return
        try:
            with self._directory_fd(True) as folder:
                temp = '.receipt-' + secrets.token_hex(16)
                fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=folder)
                try:
                    with os.fdopen(fd, 'wb') as out:
                        out.write(tag)
                        out.flush()
                        os.fsync(out.fileno())
                    os.replace(temp, name, src_dir_fd=folder, dst_dir_fd=folder)
                    os.fsync(folder)
                finally:
                    try:
                        os.unlink(temp, dir_fd=folder)
                    except FileNotFoundError:
                        pass
        except (OSError, RuntimeError):
            pass  # A cache failure cannot establish a proof and need not fail a verified upload.

    def forget(self, path):
        name = self._name(path)
        if self.directory is None:
            self.memory.pop(name, None)
            return
        try:
            with self._directory_fd(False) as folder:
                os.unlink(name, dir_fd=folder)
                os.fsync(folder)
        except (OSError, RuntimeError):
            pass
