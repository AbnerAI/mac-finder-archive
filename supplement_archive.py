"""Publish changed or added local files as a separate immutable archive."""
import contextlib
from datetime import datetime
import hashlib
import json
import os
import stat
from pathlib import Path
import tempfile

import file_metadata
from file_entries import ROOT_ENTRY
import folder_archive as archive
import release_local as tx
from folder_restore import checked_root, stage_stamp


COLLECTION = '补充归档'
ENTRY_MARKERS = {file_metadata.ARCHIVE_ENTRY_MARKER, file_metadata.FILE_ENTRY_MARKER}


def saved_attributes(fd, display):
    """Keep user attributes and reject data the archive cannot represent."""
    archive.check_fork(fd, display)
    try:
        attributes = file_metadata._capture(fd, display, strict=True)
    except ValueError as exc:
        raise archive.ArchiveError(str(exc)) from None
    # Opening the same document should not produce another cloud version.
    attributes.pop(file_metadata.LAST_USED, None)
    return attributes


def make_copy(parent, path, info, old, destination, *, private_permissions, pause_file=None):
    name = path[-1]
    display = '/'.join(path)
    original = stage_stamp(info)
    with archive.open_at(name, archive.READ_FILE, parent) as fd:
        opened = os.fstat(fd)
        if stage_stamp(opened) != original or opened.st_flags & archive.SF_DATALESS:
            raise archive.ArchiveError('核对期间本地文件已变化：' + display)
        if ENTRY_MARKERS.intersection(file_metadata.attribute_names(fd)):
            return None
        mode = stat.S_IMODE(opened.st_mode)
        permissions = mode if file_metadata.supported_permissions(mode) else file_metadata.DEFAULT_PERMISSIONS
        preserve_permissions = permissions != file_metadata.DEFAULT_PERMISSIONS
        attributes = saved_attributes(fd, display)
        old_attributes = {key: value for key, value in (old or {}).get('extendedAttributes', {}).items()
                          if key != file_metadata.LAST_USED}
        expected_digest = None
        if (old and old.get('size') == info.st_size and 'sha256' in old and attributes == old_attributes
                and permissions == old.get('permissions', file_metadata.DEFAULT_PERMISSIONS)):
            digest = hashlib.sha256()
            for _ in archive.file_chunks(fd, info.st_size, digest):
                archive.check_pause(pause_file)
            expected_digest = digest.hexdigest()
            if expected_digest == old['sha256']:
                if (stage_stamp(os.fstat(fd)) != original or
                        stage_stamp(os.stat(name, dir_fd=parent, follow_symlinks=False)) != original):
                    raise archive.ArchiveError('核对期间本地文件已变化：' + display)
                return None
            os.lseek(fd, 0, os.SEEK_SET)
        if preserve_permissions and not private_permissions:
            raise archive.ArchiveError('请先更新支持保留文件读写权限的百度归档应用和 Finder 扩展：' + display)
        archive.validate_name(name)
        destination.parent.mkdir(parents=True, exist_ok=True)
        digest = hashlib.sha256()
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
        with os.fdopen(os.open(destination, flags, file_metadata.PRIVATE_PERMISSIONS), 'wb') as out:
            for block in archive.file_chunks(fd, info.st_size, digest):
                archive.check_pause(pause_file)
                out.write(block)
            out.flush()
            file_metadata.apply(out.fileno(), attributes)
            os.fchmod(out.fileno(), permissions)
            if stat.S_IMODE(os.fstat(out.fileno()).st_mode) != permissions:
                raise archive.ArchiveError('补充归档暂存位置无法保留文件权限：' + display)
            os.fsync(out.fileno())
        value = digest.hexdigest()
        if ((expected_digest is not None and expected_digest != value) or
                stage_stamp(os.fstat(fd)) != original or
                stage_stamp(os.stat(name, dir_fd=parent, follow_symlinks=False)) != original):
            raise archive.ArchiveError('读取期间本地文件已变化：' + display)
        row = dict(path=list(path), bytes=info.st_size, sha256=value, attributes=attributes)
        # Keep the identity of existing versions when only default modes occur.
        if preserve_permissions:
            row['permissions'] = permissions
        return row, original


def collect_changes(root, tree, destination, *, private_permissions=True, pause_file=None):
    prefix = tree.paths[tree.root['id']] + '/'
    old = {tuple(path[len(prefix):].split('/')): tree.rows[key]
           for key, path in tree.paths.items() if path.startswith(prefix)}
    files = []
    stamps = {}
    directories = {}
    volume = os.fstat(root).st_dev

    def visit(fd, parts):
        info = os.fstat(fd)
        directories[parts] = (info.st_dev, info.st_ino)
        for name in sorted(os.listdir(fd)):
            archive.check_pause(pause_file)
            if archive.is_ignored_item(name, fd) or (not parts and name == ROOT_ENTRY):
                continue
            path = (*parts, name)
            entry = os.stat(name, dir_fd=fd, follow_symlinks=False)
            if entry.st_flags & archive.SF_DATALESS:
                continue
            if stat.S_ISDIR(entry.st_mode):
                if entry.st_dev != volume or len(path) >= 128:
                    raise archive.ArchiveError('目录跨卷或层级过深，请单独归档：' + '/'.join(path))
                with archive.open_at(name, archive.READ_DIR, fd) as child:
                    current = os.fstat(child)
                    if (current.st_dev, current.st_ino) != (entry.st_dev, entry.st_ino):
                        raise archive.ArchiveError('核对期间本地目录已变化：' + '/'.join(path))
                    visit(child, path)
            elif stat.S_ISREG(entry.st_mode):
                if entry.st_dev != volume:
                    raise archive.ArchiveError('文件位于另一卷，请单独归档：' + '/'.join(path))
                copied = make_copy(fd, path, entry, old.get(path), destination.joinpath(*path),
                                   private_permissions=private_permissions, pause_file=pause_file)
                if copied is not None:
                    row, stamp = copied
                    files.append(row)
                    stamps[path] = stamp
    visit(root, ())
    return files, stamps, directories


def save_changes(selected, expected, journal, tree, pairing, *, progress=None, private_permissions=True, pause_file=None):
    """Archive the current local delta. The original cloud archive is read-only."""
    if progress:
        progress('正在扫描本地新增与改动', 0, 0)
    archive.check_pause(pause_file)
    base = tx._stage_parent(selected, journal)
    with tempfile.TemporaryDirectory(prefix='.baidu-supplement-', dir=base) as work:
        destination = Path(work) / selected.name
        destination.mkdir(mode=0o700)
        with checked_root(selected, expected) as root:
            files, stamps, directories = collect_changes(root, tree, destination,
                                                         private_permissions=private_permissions, pause_file=pause_file)
        if not files:
            return dict(files=0, cloudRelativePath=None)
        with checked_root(selected, expected) as root:
            for path, stamp in stamps.items():
                archive.check_pause(pause_file)
                with contextlib.ExitStack() as stack:
                    parent = root
                    for depth, component in enumerate(path[:-1], 1):
                        parent = stack.enter_context(archive.open_at(component, archive.READ_DIR, parent))
                        info = os.fstat(parent)
                        if (info.st_dev, info.st_ino) != directories[path[:depth]]:
                            raise archive.ArchiveError('上传前本地目录已变化：' + '/'.join(path))
                    if stage_stamp(os.stat(path[-1], dir_fd=parent, follow_symlinks=False)) != stamp:
                        raise archive.ArchiveError('上传前本地文件已变化：' + '/'.join(path))
        # The most recent edit date and content digest keep an ordinary retry
        # on the same draft. The server still checks the complete claimed tree.
        version = dict(archiveID=pairing['archiveID'], rootID=tree.root['id'], files=files)
        raw = json.dumps(version, sort_keys=True, ensure_ascii=False, separators=(',', ':')).encode()
        last_modified = max(stamp[4] for stamp in stamps.values()) // 1_000_000_000
        edit_date = datetime.fromtimestamp(last_modified).date().isoformat()
        revision = edit_date + '-' + hashlib.sha256(raw).hexdigest()[:12]
        source_subpath = [*tree.cloud_path[:-1], revision]
        relative = [selected.name]
        with archive.open_at(destination, archive.READ_DIR) as fd:
            snapshot = archive.FolderSnapshot(destination, fd, pairing['archiveID'], relative_path=relative,
                                              source_root_name=COLLECTION, source_root_subpath=source_subpath,
                                              skip_hidden=True, pause_file=pause_file)
            report = snapshot.upload(archive.BridgeClient(pairing), progress, relative_path=relative,
                                     keep_original=True, pause_file=pause_file)
        return dict(files=report['files'], cloudRelativePath='/'.join([COLLECTION, *source_subpath, *relative]))
