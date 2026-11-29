"""Bounded macOS regular-file xattrs carried in the authenticated folder catalog."""
import base64
import binascii
import ctypes
import os
import re
import stat
import sys


MAX_BYTES = 30 * 1024  # leave room below File Provider's per-item 32 KiB limit
MAX_COUNT = 64
DEVICE_ATTRIBUTES = {b'com.apple.provenance', b'com.apple.macl'}
ARCHIVE_ENTRY_MARKER = b'com.localtest.BaiduSelectedFolders.archiveEntry'
FILE_ENTRY_MARKER = b'com.localtest.BaiduSelectedFolders.fileEntry'
DEFAULT_PERMISSIONS = 0o644
PRIVATE_PERMISSIONS = 0o600
LAST_USED = 'com.apple.lastuseddate#PS'
EXACT = {'com.apple.quarantine', 'com.apple.FinderInfo', LAST_USED}
METADATA = re.compile(r'com\.apple\.metadata:[A-Za-z0-9_][A-Za-z0-9_.-]*\Z')
if sys.platform == 'darwin':
    LIB = ctypes.CDLL(None, use_errno=True)
    LIB.flistxattr.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int]
    LIB.flistxattr.restype = ctypes.c_ssize_t
    LIB.fgetxattr.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_size_t,
                              ctypes.c_uint32, ctypes.c_int]
    LIB.fgetxattr.restype = ctypes.c_ssize_t
    LIB.fsetxattr.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_size_t,
                              ctypes.c_uint32, ctypes.c_int]
    LIB.fsetxattr.restype = ctypes.c_int


def supported_permissions(mode):
    """The owner can read, and only ordinary read/write bits are set."""
    return type(mode) is int and (mode & ~0o666) == 0 and bool(mode & 0o400)


def _supported(name):
    return (isinstance(name, str) and len(name) <= 127 and
            (name in EXACT or METADATA.fullmatch(name) is not None))


def validate(attributes):
    """Validate the nonempty wire field. Absent extendedAttributes means an empty set."""
    if not isinstance(attributes, dict) or not 1 <= len(attributes) <= MAX_COUNT:
        raise ValueError('文件扩展属性清单的数量不符合要求。')
    used = 0
    for name, encoded in attributes.items():
        if not _supported(name) or not isinstance(encoded, str):
            raise ValueError('含有不支持的扩展属性名称或类型。')
        if len(encoded) > ((MAX_BYTES + 2) // 3) * 4:
            raise ValueError('扩展属性过大。')
        try:
            raw = base64.b64decode(encoded, validate=True)
        except (ValueError, binascii.Error):
            raise ValueError('扩展属性编码无效。') from None
        if base64.b64encode(raw).decode('ascii') != encoded:
            raise ValueError('扩展属性编码不规范。')
        if name == 'com.apple.FinderInfo' and len(raw) != 32:
            raise ValueError('FinderInfo 属性必须是 32 字节。')
        used += len(name) + len(raw)  # all allowed names are ASCII
        if used > MAX_BYTES:
            raise ValueError('单个文件的扩展属性名称和值合计超过 30 KiB。')


def _checked(count):
    if count < 0:
        number = ctypes.get_errno()
        raise OSError(number, os.strerror(number))
    return count


def attribute_names(fd):
    """Return raw names; a non-UTF8 vendor attribute is still detected at release."""
    if sys.platform != 'darwin':
        return set()
    size = _checked(LIB.flistxattr(fd, None, 0, 0))
    if size > 256 * 1024:
        raise ValueError('文件的扩展属性名称清单过大。')
    buf = ctypes.create_string_buffer(max(1, size))
    count = _checked(LIB.flistxattr(fd, buf, size, 0))
    if count != size:
        raise ValueError('读取期间文件的扩展属性清单发生变化。')
    return set(buf.raw[:count].split(b'\0')) - {b''}


def _capture(fd, display, strict):
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        raise ValueError('只能保存普通文件的扩展属性：' + display)
    before = os.fstat(fd)
    names = attribute_names(fd)
    supported = []
    for raw in sorted(names - DEVICE_ATTRIBUTES):
        name = os.fsdecode(raw)
        if _supported(name):
            supported.append((raw, name))
        elif strict:
            raise ValueError('含未保存的扩展属性 ' + repr(raw.decode('utf-8', 'backslashreplace')) +
                             '，原件已保留：' + display)
    if len(supported) > MAX_COUNT:
        raise ValueError('文件扩展属性超过 64 项：' + display)
    result = {}
    used = 0
    for key, name in supported:
        size = _checked(LIB.fgetxattr(fd, key, None, 0, 0, 0))
        used += len(key) + size
        if used > MAX_BYTES:
            raise ValueError('单个文件的扩展属性名称和值合计超过 30 KiB：' + display)
        data = ctypes.create_string_buffer(max(1, size))
        count = _checked(LIB.fgetxattr(fd, key, data, size, 0, 0))
        if count != size:
            raise ValueError('读取期间文件的扩展属性发生变化：' + display)
        result[name] = base64.b64encode(data.raw[:count]).decode('ascii')
    after = os.fstat(fd)
    if after.st_ctime_ns != before.st_ctime_ns or attribute_names(fd) != names:
        raise ValueError('读取期间文件的扩展属性发生变化：' + display)
    if result:
        validate(result)
    return result


def capture(fd, display='文件'):
    return _capture(fd, display, strict=False)


def check_release_attributes(fd, display, expected, *, ignore_last_used=False):
    recorded = _capture(fd, display, strict=True)
    if ignore_last_used:
        recorded.pop(LAST_USED, None)
        expected = {name: value for name, value in expected.items() if name != LAST_USED}
    if recorded != expected:
        raise ValueError('文件的扩展属性与已校验归档清单不同，原件已保留：' + display)


def apply(fd, attributes):
    """Restore into a freshly created private regular file; never replace/remove an existing value."""
    if isinstance(attributes, dict) and not attributes:
        check_release_attributes(fd, '还原暂存文件', attributes)
        return
    validate(attributes)
    if sys.platform != 'darwin':
        raise ValueError('还原 macOS 文件扩展属性需要 macOS。')
    existing = _capture(fd, '还原暂存文件', strict=True)
    if any(attributes.get(name) != value for name, value in existing.items()):
        raise ValueError('还原暂存文件已有不同的扩展属性，已保留。')
    for name, value in attributes.items():
        if name not in existing:
            raw = base64.b64decode(value, validate=True)
            _checked(LIB.fsetxattr(fd, name.encode('ascii'), raw, len(raw), 0, 0x0002))  # XATTR_CREATE
    check_release_attributes(fd, '还原暂存文件', attributes)
