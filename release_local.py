"""Release only an independently verified folder; recover an interrupted local transaction."""
import contextlib
import ctypes
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import uuid

from folder_archive import ArchiveError, FolderSnapshot, READ_DIR, READ_FILE, check_pause, file_chunks, open_at, validate_name
from folder_backend import canonical
import file_metadata


LIB = ctypes.CDLL(None, use_errno=True)
if sys.platform == 'darwin':
    LIB.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    LIB.fgetxattr.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_size_t,
                              ctypes.c_uint32, ctypes.c_int]
    LIB.fgetxattr.restype = ctypes.c_ssize_t
    LIB.acl_get_fd_np.argtypes = [ctypes.c_int, ctypes.c_int]
    LIB.acl_get_fd_np.restype = ctypes.c_void_p
    LIB.acl_free.argtypes = [ctypes.c_void_p]

ALIAS_MARKER = file_metadata.ARCHIVE_ENTRY_MARKER
STAGE_PREFIX = '.baidu-archive-release-'
UF_TRACKED = 0x00000040  # Darwin document-ID tracking, local to this filesystem.


def identity(info):
    return [info.st_dev, info.st_ino]


def _stat(fd, name):
    try:
        return os.stat(name, dir_fd=fd, follow_symlinks=False)
    except FileNotFoundError:
        return None


def _oserror():
    n = ctypes.get_errno()
    return OSError(n, os.strerror(n))


def _rename(source_dir, name, dest_dir, dest):
    if sys.platform != 'darwin':
        raise ArchiveError('安全释放需要 macOS 的独占重命名支持。')
    if LIB.renameatx_np(source_dir, os.fsencode(name), dest_dir, os.fsencode(dest), 4):
        raise _oserror()
    os.fsync(dest_dir)
    if dest_dir != source_dir:
        os.fsync(source_dir)


def _metadata(fd, display, expected_attributes=None, *, ignore_last_used=False,
              expected_permissions=file_metadata.DEFAULT_PERMISSIONS):
    info = os.fstat(fd)
    mode = stat.S_IMODE(info.st_mode)
    # Use the verified inventory name even when this fd is in a hashed holding slot.
    regular = stat.S_ISREG(info.st_mode)
    allowed_flags = UF_TRACKED if regular else 0
    if regular and display.rsplit('/', 1)[-1] == '.DS_Store':
        allowed_flags |= stat.UF_HIDDEN
    if stat.S_ISLNK(info.st_mode):
        supported = mode in (0o755, 0o777)
    elif regular:
        supported = mode == expected_permissions and file_metadata.supported_permissions(mode)
    else:
        supported = stat.S_ISDIR(info.st_mode) and mode == 0o755
    if not supported:
        raise ArchiveError(f'无法还原权限 {mode:04o}，请选择保留原件归档：' + display)
    if info.st_uid != os.geteuid() or info.st_gid != os.getegid():
        raise ArchiveError(f'无法还原所有者 UID {info.st_uid} 或群组 GID {info.st_gid}：' + display)
    unsupported_flags = getattr(info, 'st_flags', 0) & ~allowed_flags
    if unsupported_flags:
        raise ArchiveError(f'无法还原文件标志 0x{unsupported_flags:x}：' + display)
    if not stat.S_ISDIR(info.st_mode) and info.st_nlink != 1:
        raise ArchiveError(f'文件有 {info.st_nlink} 个硬链接，已保留：' + display)
    _require_no_acl(fd, display)
    try:
        if stat.S_ISREG(info.st_mode):
            file_metadata.check_release_attributes(fd, display, expected_attributes or {}, ignore_last_used=ignore_last_used)
        else:
            extra = file_metadata.attribute_names(fd) - file_metadata.DEVICE_ATTRIBUTES
            if extra:
                raise ValueError('无法还原扩展属性 ' + repr(sorted(extra)[0].decode('utf-8', 'backslashreplace')) +
                                 '，已保留：' + display)
    except ValueError as exc:
        raise ArchiveError(str(exc)) from None


def _require_no_acl(fd, display):
    acl = LIB.acl_get_fd_np(fd, 0x100)
    if acl:
        LIB.acl_free(acl)
        raise ArchiveError('包含扩展访问控制权限，请选择保留原件归档：' + display)
    if ctypes.get_errno() not in (errno.ENOENT, errno.ENOATTR, errno.ENOTSUP):
        raise _oserror()


def _flags(mode):
    if stat.S_ISLNK(mode):
        return 0x200000 | os.O_NONBLOCK  # O_SYMLINK: descriptor to the link itself
    return READ_DIR if stat.S_ISDIR(mode) else READ_FILE


def _same(info, record):
    return info is not None and identity(info) == record['id'] and info.st_mode == record['mode']


def _plan(snapshot):
    records = {}
    for parts, stamp in snapshot.stamps.items():
        node = snapshot.nodes['/'.join(parts)]
        rec = {'id': list(stamp[:2]), 'mode': stamp[2]}
        for key in ('sha256', 'symlinkTarget', 'size', 'extendedAttributes', 'permissions'):
            if key in node:
                rec[key] = node[key]
        records['/'.join(parts[1:])] = rec
    return records


@contextlib.contextmanager
def _parent(root, parts, records):
    with contextlib.ExitStack() as stack:
        fd = root
        path = []
        for part in parts:
            path.append(part)
            fd = stack.enter_context(open_at(part, READ_DIR, fd))
            if not _same(os.fstat(fd), records['/'.join(path)]):
                raise ArchiveError('目录在释放过程中被替换：' + '/'.join(path))
        yield fd


def _check_metadata(root, records, *, keep_directories=False):
    if sys.platform != 'darwin':
        raise ArchiveError('安全释放功能目前支持 macOS。')
    blocks = 0
    if not keep_directories:
        _metadata(root, '所选文件夹')
    for path, rec in records.items():
        if path:
            *parents, name = path.split('/')
            with _parent(root, parents, records) as parent, open_at(name, _flags(rec['mode']), parent) as fd:
                info = os.fstat(fd)
                if not _same(info, rec):
                    raise ArchiveError('项目在释放前被替换：' + path)
                if not keep_directories or not stat.S_ISDIR(info.st_mode):
                    _metadata(fd, path, rec.get('extendedAttributes'),
                              expected_permissions=rec.get('permissions', file_metadata.DEFAULT_PERMISSIONS))
                if stat.S_ISREG(rec['mode']):
                    blocks += info.st_blocks * 512
    return blocks


def check_releasable(snapshot):
    """Reject data or metadata that the restore operation cannot reproduce."""
    snapshot.verify()
    _check_metadata(snapshot.root, _plan(snapshot), keep_directories=snapshot.skip_hidden)


def _save(path, value):
    fd, temp = tempfile.mkstemp(prefix='.release-receipt-', dir=path.parent)
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as out:
            json.dump(value, out, ensure_ascii=False, separators=(',', ':'))
            out.flush()
            os.fsync(out.fileno())
        os.replace(temp, path)
        with open_at(path.parent, READ_DIR) as parent:
            os.fsync(parent)
    finally:
        if os.path.exists(temp):
            os.unlink(temp)


@contextlib.contextmanager
def _lock(path):
    if not path.is_absolute() or not path.name or '..' in path.parts:
        raise ArchiveError('释放记录路径无效。')
    fd = os.open(str(path) + '.lock', os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        if os.fstat(fd).st_uid != os.geteuid() or not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ArchiveError('释放记录锁无效。')
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield
    finally:
        os.close(fd)


def _check_open_users(tree):
    # The private stage closes the original pathname to new opens. This scan
    # catches visible existing file handles and memory mappings before unlink.
    # Require a positive control: this process holds an fd to the staged root.
    try:
        result = subprocess.run(['/usr/sbin/lsof', '-nP', '-Fp', '+D', str(tree)],
                                capture_output=True, timeout=60)
    except (subprocess.SubprocessError, OSError):
        raise ArchiveError('无法确认文件已关闭，请关闭正在使用该目录的应用后重试。') from None
    pids = {int(line[1:]) for line in result.stdout.splitlines() if line.startswith(b'p') and line[1:].isdigit()}
    if result.returncode not in (0, 1) or result.stderr or os.getpid() not in pids or pids != {os.getpid()}:
        raise ArchiveError('文件仍可能被其他程序打开，请关闭后重试释放。')


def _verify_leaf(fd, parent, name, rec, display):
    before = os.fstat(fd)
    if not _same(before, rec):
        raise ArchiveError('隔离期间项目被替换：' + display)
    _metadata(fd, display, rec.get('extendedAttributes'),
              expected_permissions=rec.get('permissions', file_metadata.DEFAULT_PERMISSIONS))
    if stat.S_ISREG(before.st_mode):
        digest = hashlib.sha256()
        for _ in file_chunks(fd, before.st_size, digest):
            pass
        if before.st_size != rec['size'] or digest.hexdigest() != rec['sha256']:
            raise ArchiveError('隔离期间文件内容被修改：' + display)
    elif stat.S_ISLNK(before.st_mode):
        if os.readlink(name, dir_fd=parent) != rec['symlinkTarget']:
            raise ArchiveError('隔离期间符号链接发生变化：' + display)
    after = os.fstat(fd)
    if (after.st_mtime_ns, after.st_ctime_ns) != (before.st_mtime_ns, before.st_ctime_ns):
        raise ArchiveError('隔离期间项目发生变化：' + display)


def _remove_known(parent, name, hold, key, rec, display):
    # Move one candidate into a private single-purpose slot first. A last-moment
    # rename at its former pathname therefore cannot redirect our unlink.
    slot = hashlib.sha256(key.encode()).hexdigest()
    moved = _stat(hold, slot)
    if moved is None:
        original = _stat(parent, name)
        if original is None:  # a previous cleanup pass finished this entry
            return
        if not _same(original, rec):
            raise ArchiveError('清理过程中项目被替换：' + display)
        _rename(parent, name, hold, slot)
    try:
        with open_at(slot, _flags(rec['mode']), hold) as fd:
            _verify_leaf(fd, hold, slot, rec, display)
            if not _same(_stat(hold, slot), rec):
                raise ArchiveError('清理过程中项目被替换：' + display)
            if stat.S_ISDIR(rec['mode']):
                os.rmdir(slot, dir_fd=hold)  # refuses newly introduced children
            else:
                os.unlink(slot, dir_fd=hold)
        os.fsync(hold)
    except Exception:
        if _stat(hold, slot) is not None and _stat(parent, name) is None:
            _rename(hold, slot, parent, name)
        raise


def _purge(stage, hold, records):
    # Work from the verified inventory. Newly created entries can never become
    # deletion candidates. Missing parents are expected only on crash recovery.
    # Include held objects left between rename and unlink by an earlier process.
    _check_open_users(_dir_path(stage))
    if _stat(stage, 'tree') is not None:
        with open_at('tree', READ_DIR, stage) as root:
            if not _same(os.fstat(root), records['']):
                raise ArchiveError('暂存根目录已被替换。')
            order = sorted((p for p in records if p), key=lambda p: p.count('/'), reverse=True)
            for path in order:
                *parents, name = path.split('/')
                try:
                    with _parent(root, parents, records) as parent:
                        _remove_known(parent, name, hold, path, records[path], path)
                except FileNotFoundError:
                    # If a held entry exists its parent is still necessary to
                    # put it back in the event of a digest mismatch.
                    if _stat(hold, hashlib.sha256(path.encode()).hexdigest()) is not None:
                        raise
            _remove_known(stage, 'tree', hold, '', records[''], '所选文件夹')
    elif _stat(hold, hashlib.sha256(b'').hexdigest()) is not None:
        _remove_known(stage, 'tree', hold, '', records[''], '所选文件夹')
    if os.listdir(hold):
        raise ArchiveError('释放暂存目录内有保留项目。')


def _dir_path(fd):
    # F_GETPATH works for a detached tree and never traverses original ancestors.
    return Path(os.fsdecode(fcntl.fcntl(fd, 50, bytes(1024)).split(b'\0', 1)[0]))


def _stage_parent(selected, journal):
    if journal.parent.resolve() == selected.resolve() or selected.resolve() in journal.parent.resolve().parents:
        raise ArchiveError('所选文件夹包含归档程序的运行资料，请选择子目录。')
    return journal.parent if journal.parent.stat().st_dev == selected.parent.stat().st_dev else selected.parent


def _load(journal, selected, expected_identity, archive_id, mapping, expected_root_id):
    try:
        fd = os.open(journal, READ_FILE)
    except FileNotFoundError:
        return None
    with os.fdopen(fd, 'r', encoding='utf-8') as source:
        info = os.fstat(source.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o600:
            raise ArchiveError('释放记录权限无效。')
        if info.st_size > 80 * 1024 * 1024:
            raise ArchiveError('释放记录超出容量限制。')
        value = json.load(source)
    if (value['version'] not in (1, 2, 3) or value['source'] != str(selected) or value['sourceID'] != list(expected_identity)
            or value['archiveID'] != archive_id or value['mapping'] != mapping
            or (expected_root_id is not None and value['receipt']['rootID'] != expected_root_id)
            or value['stageName'] != STAGE_PREFIX + str(uuid.UUID(value['stageName'][len(STAGE_PREFIX):]))):
        raise ArchiveError('释放记录与本次选择不一致，请检查任务。')
    records = value.get('records', {})
    for path in records:
        if path:
            for part in path.split('/'):
                validate_name(part)
                if value['version'] == 3 and part.startswith('.'):
                    raise ArchiveError('保留文件夹的释放记录包含点命名项目。')
    return value


def _alias_record(parent, name):
    """Fingerprint the small bookmark file itself without following its target."""
    with open_at(name, READ_FILE, parent) as fd:
        info = os.fstat(fd)
        if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.geteuid() or
                not 0 < info.st_size <= 8 * 1024 * 1024):
            raise ArchiveError('原位置的归档替身不是经过验证的本机文件。')
        _require_no_acl(fd, '归档替身')
        if file_metadata.attribute_names(fd) - file_metadata.DEVICE_ATTRIBUTES - {b'com.apple.FinderInfo', ALIAS_MARKER}:
            raise ArchiveError('归档替身包含额外扩展属性，已保留。')
        finder_info = ctypes.create_string_buffer(32)
        if (LIB.fgetxattr(fd, b'com.apple.FinderInfo', finder_info, 32, 0, 0) != 32 or
                not finder_info.raw[8] & 0x80):
            raise ArchiveError('文件缺少 macOS 的 Finder 替身标记。')
        marker = ctypes.create_string_buffer(1024)
        length = LIB.fgetxattr(fd, ALIAS_MARKER, marker, 1024, 0, 0)
        try:
            entry = json.loads(marker.raw[:length]) if length > 0 else None
            if (not isinstance(entry, dict) or entry.get('version') != 1 or
                    not isinstance(entry.get('archiveID'), str) or not isinstance(entry.get('rootID'), str)):
                raise ValueError
        except ValueError:
            raise ArchiveError('替身缺少可核验的归档库和文件夹标记。') from None
        digest = hashlib.sha256()
        for _ in file_chunks(fd, info.st_size, digest):
            pass
        end = os.fstat(fd)
        at_name = _stat(parent, name)
        if (end.st_size != info.st_size or end.st_ctime_ns != info.st_ctime_ns or
                at_name is None or identity(at_name) != identity(info)):
            raise ArchiveError('验证期间归档替身发生变化。')
        return {'id': identity(info), 'bytes': info.st_size, 'sha256': digest.hexdigest(),
                'mode': info.st_mode, 'gid': info.st_gid, 'flags': info.st_flags, 'mtime': info.st_mtime_ns,
                'finderInfo': finder_info.raw.hex(), 'markerSHA256': hashlib.sha256(marker.raw[:length]).hexdigest(),
                'archiveID': entry['archiveID'], 'rootID': entry['rootID']}


def _matches_alias(parent, name, record):
    info = _stat(parent, name)
    if info is None or not stat.S_ISREG(info.st_mode) or identity(info) != record['id']:
        return False
    try:
        return _alias_record(parent, name) == record
    except (ArchiveError, OSError):
        return False


def _prepare_alias(stage, base, value, journal, prepare):
    if value.get('alias'):
        return
    if prepare is None:
        raise ArchiveError('需要本机归档应用验证 Finder 替身。')
    # A killed native helper may leave its private working file. Its scratch
    # directory is separate so no unknown file can block rollback or be purged.
    scratch = '.baidu-archive-entry-' + str(uuid.uuid4())
    os.mkdir(scratch, 0o700, dir_fd=base)
    with open_at(scratch, READ_DIR, base) as work:
        try:
            if _stat(stage, 'alias') is not None:
                _rename(stage, 'alias', work, 'unverified')
            size = prepare(_dir_path(work) / 'alias', value['receipt']['rootID'])
            record = _alias_record(work, 'alias')
            if type(size) is not int or record['bytes'] != size:
                raise ArchiveError('本机应用回报的替身大小与暂存文件不一致。')
            if record['archiveID'] != value['archiveID'] or record['rootID'] != value['receipt']['rootID']:
                raise ArchiveError('替身指向的归档库或文件夹不匹配。')
            with open_at('alias', READ_FILE, work) as fd:
                os.fsync(fd)
            _rename(work, 'alias', stage, 'alias')
            value['alias'] = record
            value['version'] = max(2, value['version'])
            _save(journal, value)
        finally:
            info = _stat(base, scratch)
            if info is not None and identity(info) == identity(os.fstat(work)) and not os.listdir(work):
                os.rmdir(scratch, dir_fd=base)


def _publish_alias(stage, source_parent, name, record):
    if _matches_alias(source_parent, name, record):
        return
    if _stat(source_parent, name) is not None:
        raise ArchiveError('原位置已有同名项目，已保留该项目及暂存内容。')
    if not _matches_alias(stage, 'alias', record):
        raise ArchiveError('经过核验的归档替身已移动或被替换，已暂停清理。')
    _rename(stage, 'alias', source_parent, name)
    if not _matches_alias(source_parent, name, record):
        raise ArchiveError('原位置归档替身的身份发生变化，已暂停清理。')


def _complete(journal, value):
    value['state'] = 'complete'
    if value.get('alias'):
        value['receipt']['keptAlias'] = True
    value.pop('records', None)
    _save(journal, value)
    return value['receipt']


def _whole_tree_present(stage, value):
    """A crash after committing the journal can still precede the first unlink."""
    if not _same(_stat(stage, 'tree'), value['records']['']):
        return False
    with open_at('hold', READ_DIR, stage) as hold:
        if os.listdir(hold):
            return False
    with open_at('tree', READ_DIR, stage) as root:
        for path, rec in value['records'].items():
            if path:
                *parents, name = path.split('/')
                try:
                    with _parent(root, parents, value['records']) as parent:
                        if not _same(_stat(parent, name), rec):
                            return False
                except (FileNotFoundError, NotADirectoryError, ArchiveError):
                    return False
    return True


def _rollback(selected, journal, value, source_parent, stage, *, just_moved=False):
    at_source = _stat(source_parent, selected.name)
    at_stage = _stat(stage, 'tree')
    alias = value.get('alias')
    if at_stage is not None and at_source is not None and alias and _matches_alias(source_parent, selected.name, alias):
        _rename(source_parent, selected.name, stage, 'alias')
        if not _matches_alias(stage, 'alias', alias):
            _rename(stage, 'alias', source_parent, selected.name)
            raise ArchiveError('原位置替身被替换，暂存原件已保留。')
        at_source = _stat(source_parent, selected.name)
    if at_stage is not None:
        if at_source is not None:
            raise ArchiveError('原位置已有同名项目，已完整保留暂存目录：' + str(_dir_path(stage)))
        if not just_moved and identity(at_stage) != value['sourceID']:
            raise ArchiveError('暂存内容的身份发生变化，请检查：' + str(_dir_path(stage)))
        _rename(stage, 'tree', source_parent, selected.name)
    elif at_source is None or identity(at_source) != value['sourceID']:
        raise ArchiveError('释放期间源文件夹已移动，请核对暂存目录：' + str(_dir_path(stage)))
    if _stat(stage, 'hold') is not None:
        os.rmdir('hold', dir_fd=stage)
    if alias and _matches_alias(stage, 'alias', alias):
        os.unlink('alias', dir_fd=stage)
        os.fsync(stage)
    # A failed helper's unverified file stays in its private directory. The
    # source has been restored and a later attempt uses a fresh stage.
    leftover = set(os.listdir(stage))
    if leftover and not (value['version'] == 2 and leftover == {'alias'}):
        raise ArchiveError('暂存目录内有额外文件，请检查：' + str(_dir_path(stage)))
    value['state'] = 'rolledBack'
    _save(journal, value)


def _cleanup_empty(base, stage, value):
    # The result is durable. Failure to remove an empty private directory does
    # not turn a completed release into a request to delete the source again.
    try:
        if _stat(stage, 'hold') is not None:
            os.rmdir('hold', dir_fd=stage)
        if _same_stage(base, value):
            os.rmdir(value['stageName'], dir_fd=base)
            os.fsync(base)
    except OSError:
        pass


def _same_stage(base, value):
    item = _stat(base, value['stageName'])
    return item is not None and identity(item) == value['stageID']


def _authorize_resume(value, authorize, location):
    try:
        authorized = authorize is not None and authorize(
            value['treeDigest'], value['receipt']['rootID'], value['mapping']) is True
    except (ArchiveError, OSError) as cause:
        err = ArchiveError('继续前未能重新校验云端，暂存位置：' + str(location) + ' 。' + str(cause))
        err.retryable = getattr(cause, 'retryable', False)
        raise err from None
    if not authorized:
        raise ArchiveError('继续前需重新联网校验整夹归档。暂存位置：' + str(location))


def _new_stage(dest, value):
    name = STAGE_PREFIX + str(uuid.uuid4())
    os.mkdir(name, 0o700, dir_fd=dest)
    with open_at(name, READ_DIR, dest) as stage:
        os.mkdir('hold', 0o700, dir_fd=stage)
        if value['version'] == 3:
            value['holdID'] = identity(_stat(stage, 'hold'))
        os.fsync(stage)
        value.update(stageName=name, stageID=identity(os.fstat(stage)))
    os.fsync(dest)


def _finish(selected, journal, value, snap=None, authorize_resume=None, prepare_alias=None):
    if value['state'] == 'complete' and (prepare_alias is None or value['receipt'].get('keptAlias')):
        return value['receipt']
    if value['state'] == 'rolledBack':
        return None
    if value.get('records') and ('layout' in value or any('extendedAttributes' in rec for rec in value['records'].values())):
        # Older releases never stored attributes. A newly authored legacy-mode
        # transaction must bind them to its remote catalog before any unlink.
        from release_visible import validate_plan
        validate_plan(selected, value)
    base = _stage_parent(selected, journal)
    with open_at(selected.parent, READ_DIR) as source_parent, open_at(base, READ_DIR) as base_fd:
        if identity(os.fstat(source_parent)) != value['parentID'] or identity(os.fstat(base_fd)) != value['baseID']:
            raise ArchiveError('源目录或暂存位置已移动，请核对任务。')
        if value['state'] == 'complete':
            # A legacy receipt may have no local tree and no bookmark. An
            # explicit retry can supply the new helper. Never replace anything
            # that has since been created/restored at the old folder location.
            if _stat(source_parent, selected.name) is not None:
                raise ArchiveError('原位置已有同名项目，未补建归档替身。')
            value.update(state='linkOnly', version=2)
            _new_stage(base_fd, value)
            _save(journal, value)
        with open_at(value['stageName'], READ_DIR, base_fd) as stage:
            if identity(os.fstat(stage)) != value['stageID'] or stat.S_IMODE(os.fstat(stage).st_mode) != 0o700:
                raise ArchiveError('暂存目录已被替换。')
            if value['state'] == 'prepared':
                if snap is None:
                    _rollback(selected, journal, value, source_parent, stage)
                else:
                    just_moved = False
                    try:
                        if value['version'] == 2:
                            _prepare_alias(stage, base_fd, value, journal, prepare_alias)
                        snap.verify()
                        _rename(source_parent, selected.name, stage, 'tree')
                        just_moved = True
                        if not _same(_stat(stage, 'tree'), value['records']['']):
                            raise ArchiveError('源文件夹在释放前发生替换。')
                        live = FolderSnapshot(selected, snap.root, snap.archive_id, relative_path=snap.relative_path,
                                              source_root_name=snap.source_root_name,
                                              source_root_subpath=snap.source_root_subpath)
                        if live.stamps != snap.stamps or live.nodes != snap.nodes:
                            raise ArchiveError('源文件夹在云端校验后已被修改。')
                        _check_metadata(snap.root, value['records'])
                        _check_open_users(_dir_path(snap.root))
                        if value.get('alias'):
                            _publish_alias(stage, source_parent, selected.name, value['alias'])
                        value['state'] = 'purging'
                        _save(journal, value)
                    except Exception:
                        _rollback(selected, journal, value, source_parent, stage, just_moved=just_moved)
                        _cleanup_empty(base_fd, stage, value)
                        raise
            if value['state'] == 'purging' and snap is None and _whole_tree_present(stage, value):
                _rollback(selected, journal, value, source_parent, stage)
            if value['state'] in ('purging', 'linkOnly'):
                if snap is None:
                    # Before resuming even a single unlink, re-read the complete
                    # cloud tree and recovery route. Network failure keeps all
                    # surviving local entries exactly where they are.
                    _authorize_resume(value, authorize_resume, _dir_path(stage))
                if value['version'] == 2 or prepare_alias is not None:
                    # During an interrupted, unfinished cleanup the entry can
                    # have been removed as well. With fresh cloud proof, stage
                    # a new bookmark only when both names are free. A complete
                    # journal returns above and never recreates a deleted alias.
                    if (snap is None and prepare_alias is not None and value.get('alias') and
                            _stat(source_parent, selected.name) is None and _stat(stage, 'alias') is None):
                        value.pop('alias')
                    if not value.get('alias') and _stat(source_parent, selected.name) is not None:
                        raise ArchiveError('原位置已有同名项目，未补建归档替身。')
                    _prepare_alias(stage, base_fd, value, journal, prepare_alias)
                    _publish_alias(stage, source_parent, selected.name, value['alias'])
                try:
                    if value['state'] == 'purging':
                        with open_at('hold', READ_DIR, stage) as hold:
                            _purge(stage, hold, value['records'])
                    if set(os.listdir(stage)) != {'hold'}:
                        raise ArchiveError('暂存区内有额外项目。')
                    result = _complete(journal, value)
                except Exception as exc:
                    raise ArchiveError('百度副本已校验，清理中断。未清理内容保存在 ' +
                                       str(_dir_path(stage)) + ' 。' + str(exc)) from None
            elif value['state'] == 'rolledBack':
                result = None
            else:
                raise ArchiveError('释放记录的阶段无法识别。')
            _cleanup_empty(base_fd, stage, value)
        return result


def recover_release(selected, journal_path, *, expected_identity, archive_id, mapping=None, authorize_resume=None,
                    expected_root_id=None, prepare_alias=None, skip_hidden=False, private_permissions=True):
    """Restore a pre-commit isolated tree or complete a verified, committed purge."""
    with _lock(journal_path):
        value = _load(journal_path, selected, expected_identity, archive_id, mapping, expected_root_id)
        if value is None or value['state'] == 'rolledBack':
            return None
        if not private_permissions and any('permissions' in rec for rec in value.get('records', {}).values()):
            raise ArchiveError('请先更新配套「百度归档」扩展，再继续处理需要保留原有读写权限的文件。')
        if value['version'] == 3:
            from release_visible import finish
            return finish(selected, journal_path, value, authorize_resume=authorize_resume, prepare_alias=prepare_alias)
        if skip_hidden:
            if value['state'] == 'complete':
                raise ArchiveError('此旧任务已按原规则完成。可从 Finder 的百度归档位置查看；不会再次释放。')
            # A complete legacy tree can be put back without purging any leaf.
            # Partially consumed legacy transactions stay isolated.
            return _finish(selected, journal_path, value)
        return _finish(selected, journal_path, value, authorize_resume=authorize_resume, prepare_alias=prepare_alias)


def release_verified(snapshot, journal_path, *, mapping=None, prepare_alias=None, pause_file=None):
    """Call only AFTER complete remote readback, catalog and recovery-route verification."""
    selected = snapshot.selected
    source_id = identity(os.fstat(snapshot.root))
    with _lock(journal_path):
        check_pause(pause_file)
        root_id = snapshot.nodes[selected.name]['id']
        value = _load(journal_path, selected, source_id, snapshot.archive_id, mapping, root_id)
        if value and value['state'] != 'rolledBack':
            if value['version'] == 3:
                from release_visible import finish
                return finish(selected, journal_path, value, prepare_alias=prepare_alias)
            if snapshot.skip_hidden:
                raise ArchiveError('保留原文件夹模式不能接管尚未核对的旧释放任务。')
            return _finish(selected, journal_path, value, prepare_alias=prepare_alias)
        snapshot.verify(pause_file=pause_file)
        records = _plan(snapshot)
        catalog = canonical(snapshot.nodes.values(), snapshot.archive_id,
                            snapshot.relative_path, snapshot.source_root_name, snapshot.source_root_subpath)
        tree_digest = hashlib.sha256(catalog).hexdigest()
        blocks = _check_metadata(snapshot.root, records, keep_directories=snapshot.skip_hidden)
        base = _stage_parent(selected, journal_path)
        with open_at(base, READ_DIR) as dest:
            value = {'version': 2 if prepare_alias else 1, 'state': 'prepared', 'source': str(selected),
                     'sourceID': source_id, 'parentID': identity(selected.parent.stat()),
                     'baseID': identity(os.fstat(dest)), 'archiveID': snapshot.archive_id,
                     'mapping': mapping, 'records': records, 'treeDigest': tree_digest,
                     'receipt': {'name': selected.name, 'rootID': root_id,
                                 'files': len(snapshot.files), 'folders': len(snapshot.members),
                                 'links': len(snapshot.links), 'bytes': sum(n['size'] for _, n in snapshot.files),
                                 'released': True, 'releasedBytes': blocks}}
            value['layout'] = {'relativePath': snapshot.relative_path, 'sourceRootName': snapshot.source_root_name,
                               'sourceRootSubpath': snapshot.source_root_subpath}
            if snapshot.skip_hidden:
                from release_visible import ENTRY, ensure_entry_vacant
                if prepare_alias is None:
                    raise ArchiveError('保留原目录的释放任务需要可验证的本机 Finder 入口。')
                ensure_entry_vacant(snapshot.root)
                value['version'] = 3
                value['receipt'].update(keptFolder=True, entryName=ENTRY, skippedHidden=snapshot.skipped_hidden)
            # From this point on, finish (or roll back) the journaled local transaction.
            check_pause(pause_file)
            _new_stage(dest, value)
        _save(journal_path, value)
        if snapshot.skip_hidden:
            from release_visible import finish
            return finish(selected, journal_path, value, snapshot=snapshot, prepare_alias=prepare_alias)
        return _finish(selected, journal_path, value, snapshot, prepare_alias=prepare_alias)
