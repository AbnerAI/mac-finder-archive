"""Archive one user-selected directory via its paired, local Mac Archive service."""
import argparse
import contextlib
import ctypes
import errno
import hashlib
import hmac
import http.client
import json
import os
from pathlib import Path
import re
import secrets
import socket
import stat
import subprocess
import sys
import unicodedata
import uuid

import colab_batch
import file_metadata
from link_targets import validate_links


CHUNK = 1024 * 1024
MAX_ITEMS = 50000
MAX_MANIFEST = 16 * 1024 * 1024
READ_FILE = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
READ_DIR = READ_FILE | os.O_DIRECTORY
SF_DATALESS = 0x40000000  # Darwin sys/stat.h
FORBIDDEN = frozenset('/\\:*?"<>|')
SYSTEM_ARTIFACTS = {'thumbs.db', 'desktop.ini'}
TEMPORARY_EXTENSIONS = {'tmp', 'temp', 'swp', 'swo', 'crdownload', 'part', 'partial', 'download'}
OFFICE_EXTENSIONS = {
    'doc', 'docx', 'docm', 'dot', 'dotx', 'dotm',
    'xls', 'xlsx', 'xlsm', 'xlsb', 'xlt', 'xltx', 'xltm',
    'ppt', 'pptx', 'pptm', 'pps', 'ppsx', 'ppsm', 'pot', 'potx', 'potm',
}


class ArchiveError(Exception):
    """A failure that can be displayed to the person who selected the folder."""
    retryable = False


class ArchivePaused(Exception):
    """An explicit user pause acknowledged outside a local release transaction."""


def check_pause(path):
    if path is not None:
        if not path.is_absolute():
            raise ArchiveError('暂停标记需要使用绝对路径。')
        try:
            os.lstat(path)
        except FileNotFoundError:
            return
        raise ArchivePaused()


class TransferError(ArchiveError):
    upload_stages = {
        'baidu_upload_precreate': '预上传',
        'baidu_upload_slice': '分片传输',
        'baidu_upload_create': '提交云端文件',
    }

    def __init__(self, status, reason, item_id, detail=None):
        self.item_id = item_id
        self.retryable = reason != "bdpan_authorization_required" and (status in (429, 503, 504) or
                          (status == 502 and re.fullmatch(r'bdpan_[a-z_]+_20013', reason) is not None))
        if detail == 'baidu_root_initialization' and re.fullmatch(r'bdpan_[a-z_]+_20013', reason):
            super().__init__('百度工具初始化网盘应用根目录失败（百度错误码 20013）。'
                             '请稍后重试；如果持续出现，请检查 bdpan 的账号授权和应用目录是否可访问。')
        elif detail in self.upload_stages and re.fullmatch(r'bdpan_[a-z_]+_upload_20013', reason):
            super().__init__('百度网盘在' + self.upload_stages[detail] + '阶段拒绝了上传（百度错误码 20013）。'
                             '再次归档同一文件夹时，程序会核验云端已有副本。')
        else:
            super().__init__(self.describe(status, reason))

    @staticmethod
    def describe(status, reason):
        if reason == 'bdpan_authorization_required':
            return '请重新登录百度网盘，再归档这个文件夹。'
        if reason.startswith(('colab_', 'google_')):
            if 'authoriz' in reason or 'login' in reason:
                return '请检查 Colab CLI 和本机 Google Drive 的登录后重试。'
            if 'mirror' in reason:
                return 'Google Drive 本机视图尚未确认云端副本，请检查 Drive 同步后重试。'
            if status == 409:
                return 'Google Drive 已有同名项目或内容发生变化，已保留原件。'
            return 'Google Drive 归档操作未完成（' + reason + '），请检查 Colab 会话和网盘连接。'
        if reason == 'origin_conflict':
            return '该归档已绑定另一条恢复路径。原有绑定和本地文件已保留。'
        if reason == 'origin_missing':
            return '此归档没有记录同步根目录关系，可从 Finder 归档位置按需取回。'
        if status == 401:
            return '本机连接已过期，请重新连接归档库。'
        if status == 409:
            return '归档冲突：网盘已有同名内容、文件已变化或另一次归档正在进行。'
        vendor = re.fullmatch(r'bdpan_(?:(?:draft|files|commit|catalog|origins|trees)_)?'
                              r'(failure|ls|download|upload|mkdir)_(-?[0-9]{1,10})', reason)
        if vendor:
            operation = {'ls': '列出云端目录', 'download': '回读云端文件',
                         'upload': '上传文件', 'mkdir': '创建云端目录', 'failure': '请求'}[vendor[1]]
            return ('百度网盘未能完成' + operation + '（百度错误码 ' + vendor[2] +
                    '）。请稍后再次归档同一文件夹，程序会核验已有副本。')
        if status == 413:
            return '目录清单超出容量限制，请选择较小的子目录分别归档。'
        if status == 422:
            return '文件内容或归档清单未通过校验，请确认源文件稳定后重试。'
        if status == 504:
            return '等待百度网盘响应超时，请稍后再次归档同一文件夹。'
        if status == 403:
            return '本机连接缺少写入权限，请在归档应用中重新连接归档库。'
        if status == 404:
            return '未找到所需的云端项目，请检查归档库连接后重试。'
        return '归档服务未确认这一步操作（HTTP ' + str(status) + '），请检查连接后重试。'


def portable_key(name):
    return unicodedata.normalize('NFC', name).casefold()


def validate_name(name):
    try:
        encoded = name.encode('utf-8')
    except UnicodeEncodeError:
        raise ArchiveError('文件名无法用 UTF-8 表示。') from None
    if (not name or name in ('.', '..') or name.endswith((' ', '.')) or len(encoded) > 255
            or any(c in FORBIDDEN or ord(c) < 32 or 127 <= ord(c) <= 159 for c in name)):
        raise ArchiveError('百度网盘无法原样保存此名称：' + repr(name))


def source_prefix(name, subpath):
    if not isinstance(name, str):
        raise ArchiveError('归档来源根目录名称无效。')
    validate_name(name)
    if subpath is None:
        return (name,)
    if not isinstance(subpath, (list, tuple)) or not all(isinstance(part, str) for part in subpath):
        raise ArchiveError('归档来源根目录以下的层级必须是目录名称数组。')
    for part in subpath:
        validate_name(part)
    return (name, *subpath)


def fingerprint(info):
    if stat.S_ISDIR(info.st_mode):
        # Finder may write com.apple.macl to a selected directory when it grants
        # access. Directory membership is checked separately on each traversal.
        return (info.st_dev, info.st_ino, info.st_mode, info.st_mtime_ns)
    return (info.st_dev, info.st_ino, info.st_mode, info.st_nlink, info.st_size,
            info.st_mtime_ns, info.st_ctime_ns, getattr(info, 'st_flags', 0))


@contextlib.contextmanager
def open_at(name, flags, parent=None):
    fd = os.open(name, flags, dir_fd=parent)
    try:
        yield fd
    finally:
        os.close(fd)


if sys.platform == 'darwin':
    _get_attr = ctypes.CDLL(None, use_errno=True).fgetxattr
    _get_attr.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_size_t,
                          ctypes.c_uint32, ctypes.c_int]
    _get_attr.restype = ctypes.c_ssize_t


def check_fork(fd, display):
    # The resource fork may itself contain user data (in particular Finder aliases).
    # Query its size without reading either the data fork or the resource fork.
    if sys.platform != 'darwin':
        return
    size = _get_attr(fd, b'com.apple.ResourceFork', None, 0, 0, 0)
    if size > 0:
        raise ArchiveError('此文件含 macOS 资源叉，当前无法完整归档：' + display)
    if size < 0:
        number = ctypes.get_errno()
        if number not in (errno.ENOATTR, errno.ENOTSUP):
            raise OSError(number, os.strerror(number), display)


def file_chunks(fd, expected_size, digest):
    remaining = expected_size
    while remaining:
        block = os.read(fd, min(CHUNK, remaining))
        if not block:
            raise ArchiveError('文件在归档过程中缩短，请在修改结束后重试。')
        digest.update(block)
        remaining -= len(block)
        yield block


def is_ignored_item(name, parent):
    """Classify hidden items and recognized temporary artifacts without opening them."""
    if name.startswith('.'):
        return True
    folded_name = name.casefold()
    _, dot, suffix = folded_name.rpartition('.')
    temporary = (folded_name in SYSTEM_ARTIFACTS
                 or bool(dot and suffix in TEMPORARY_EXTENSIONS)
                 or (name.startswith('~$') and suffix in OFFICE_EXTENSIONS))
    try:
        entry = os.stat(name, dir_fd=parent, follow_symlinks=False)
    except FileNotFoundError:
        return temporary  # A temporary entry may disappear immediately after listdir.
    if getattr(entry, 'st_flags', 0) & stat.UF_HIDDEN:
        return True
    if suffix == 'download' and dot and stat.S_ISDIR(entry.st_mode):
        return True
    return temporary and stat.S_ISREG(entry.st_mode)


class FolderSnapshot:
    """Directory-descriptor-relative traversal never follows a replaced child symlink."""

    def __init__(self, selected, directory_fd, archive_id, *, relative_path=None, source_root_name=None,
                 source_root_subpath=None, skip_hidden=False, pause_file=None):
        if skip_hidden and (selected.name.startswith('.') or getattr(os.fstat(directory_fd), 'st_flags', 0) & stat.UF_HIDDEN
                            or selected.suffix.casefold() == '.download'):
            raise ArchiveError('请选择正常的文件夹。隐藏文件夹及未下载完成的目录会跳过。')
        self.skip_hidden = skip_hidden
        self.skipped_hidden = 0
        self.attribute_bytes = 0
        self.selected = selected
        self.root = directory_fd
        self.archive_id = archive_id
        self.relative_path = None
        self.source_root_name = source_root_name
        self.source_root_subpath = []
        self.cloud_parents = ()
        if (relative_path is None) != (source_root_name is None) or (relative_path is None and source_root_subpath):
            raise ArchiveError('按来源归档需要根目录名称和相对路径。')
        if relative_path is not None:
            from folder_restore import valid_relative
            components = list(relative_path)
            valid_relative(components)
            prefix = source_prefix(source_root_name, source_root_subpath)
            if components[-1] != selected.name:
                raise ArchiveError('归档相对路径与所选文件夹名称不一致。')
            self.relative_path = components
            self.source_root_subpath = list(prefix[1:])
            self.cloud_parents = (*prefix, *components[:-1])
        self.stamps = {}
        self.members = {}
        self.nodes = {}
        self.files = []
        self.links = {}
        self.device = os.fstat(directory_fd).st_dev
        self.visit(directory_fd, (selected.name,), None, True, pause_file)
        try:
            validate_links(self.nodes)
        except ValueError as exc:
            raise ArchiveError(str(exc)) from None

    def stamp(self, info):
        # Omitted entries may change a directory's mtime. Its identity, mode
        # and complete visible membership are checked on each traversal.
        if self.skip_hidden and stat.S_ISDIR(info.st_mode):
            return (info.st_dev, info.st_ino, info.st_mode)
        return fingerprint(info)

    def names(self, fd, initial=False):
        names = os.listdir(fd)
        if self.skip_hidden:
            visible = [name for name in names if not is_ignored_item(name, fd)]
            if initial:
                self.skipped_hidden += len(names) - len(visible)
            names = visible
        return sorted(names)

    def record(self, info, parts, parent_id, initial):
        display = '/'.join(parts)
        cloud_parts = self.cloud_parents + parts
        cloud_path = '/'.join(cloud_parts)
        if len(cloud_parts) > 128 or len(cloud_path.encode('utf-8')) > 2048:
            raise ArchiveError('子目录层级或路径长度超出百度归档范围：' + display)
        if initial and len(self.stamps) >= MAX_ITEMS:
            raise ArchiveError('一次最多归档 50000 个文件和目录。')
        stamp = self.stamp(info)
        is_dir = stat.S_ISDIR(info.st_mode)
        if info.st_dev != self.device:
            raise ArchiveError('目录内包含另一个挂载卷，请单独归档该卷：' + display)
        if stat.S_ISREG(info.st_mode) and getattr(info, 'st_flags', 0) & SF_DATALESS:
            raise ArchiveError('请先将此占位文件下载到本机：' + display)
        if not initial and self.stamps.get(parts) != stamp:
            raise ArchiveError('文件或目录在归档期间有变化：' + display)
        if initial:
            self.stamps[parts] = stamp
            node_id = hashlib.sha256(cloud_path.encode('utf-8')).hexdigest()
            node = {'id': node_id, 'name': parts[-1], 'size': 0 if is_dir else info.st_size}
            mode = stat.S_IMODE(info.st_mode)
            if (stat.S_ISREG(info.st_mode) and mode != file_metadata.DEFAULT_PERMISSIONS
                    and file_metadata.supported_permissions(mode)):
                node['permissions'] = mode
            if parent_id is not None:
                node['parentID'] = parent_id
            self.nodes[display] = node
            return node
        return None

    def visit_link(self, directory_fd, parts, parent_id, entry, initial):
        node = self.record(entry, parts, parent_id, initial)
        name = parts[-1]
        target = os.readlink(name, dir_fd=directory_fd)
        after = os.stat(name, dir_fd=directory_fd, follow_symlinks=False)
        if fingerprint(after) != fingerprint(entry):
            raise ArchiveError('符号链接在读取时发生变化：' + '/'.join(parts))
        if initial:
            try:
                target_bytes = target.encode('utf-8')
            except UnicodeEncodeError:
                raise ArchiveError('符号链接的路径无法用 UTF-8 表示：' + '/'.join(parts)) from None
            node['symlinkTarget'] = target
            node['size'] = len(target_bytes)
            self.links[parts] = target
        elif self.links.get(parts) != target:
            raise ArchiveError('符号链接在归档过程中改变了目标：' + '/'.join(parts))

    def visit(self, fd, parts, parent_id, initial, pause_file=None):
        check_pause(pause_file)
        display = '/'.join(parts)
        info = os.fstat(fd)
        stamp = self.stamp(info)
        node = self.record(info, parts, parent_id, initial)
        node_id = node['id'] if initial else None
        if stat.S_ISDIR(info.st_mode):
            names = self.names(fd, initial)
            if initial:
                self.members[parts] = names
            elif self.members[parts] != names:
                raise ArchiveError('目录成员在归档期间有变化：' + display)
            keys = set()
            for name in names:
                check_pause(pause_file)
                validate_name(name)
                key = portable_key(name)
                if key in keys:
                    raise ArchiveError('目录中存在仅大小写或 Unicode 拼写不同的同名项：' + display)
                keys.add(key)
                child_parts = parts + (name,)
                entry = os.stat(name, dir_fd=fd, follow_symlinks=False)
                if stat.S_ISLNK(entry.st_mode):
                    self.visit_link(fd, child_parts, node_id, entry, initial)
                    continue
                if stat.S_ISDIR(entry.st_mode):
                    flags = READ_DIR
                elif stat.S_ISREG(entry.st_mode):
                    flags = READ_FILE
                else:
                    kind = {stat.S_IFIFO: '命名管道', stat.S_IFSOCK: '套接字',
                            stat.S_IFCHR: '字符设备', stat.S_IFBLK: '块设备'}.get(stat.S_IFMT(entry.st_mode), '未知类型')
                    raise ArchiveError('无法归档特殊文件（' + kind + '）：' + '/'.join(child_parts))
                # Check before open as well. An open on a cloud-only file could start
                # fetching bytes even if our code never calls read().
                if stat.S_ISREG(entry.st_mode) and getattr(entry, 'st_flags', 0) & SF_DATALESS:
                    raise ArchiveError('请先将此占位文件下载到本机：' + '/'.join(child_parts))
                with open_at(name, flags, fd) as child:
                    if fingerprint(os.fstat(child)) != fingerprint(entry):
                        raise ArchiveError('目录项在读取前发生变化：' + '/'.join(child_parts))
                    self.visit(child, child_parts, node_id, initial, pause_file)
            if names != self.names(fd):
                raise ArchiveError('目录成员在读取时发生变化：' + display)
        elif stat.S_ISREG(info.st_mode):
            try:
                archive_markers = {file_metadata.ARCHIVE_ENTRY_MARKER, file_metadata.FILE_ENTRY_MARKER}
                if archive_markers.intersection(file_metadata.attribute_names(fd)):
                    raise ArchiveError('目录里还有百度归档替身。请从 Finder 的「百度归档」核对或恢复原文件：' + display)
                attributes = file_metadata.capture(fd, display)
            except ValueError as exc:
                raise ArchiveError(str(exc)) from None
            check_fork(fd, display)
            if initial:
                if attributes:
                    self.attribute_bytes += sum(len(key) + len(value) for key, value in attributes.items())
                    if self.attribute_bytes > MAX_MANIFEST:
                        raise ArchiveError('文件扩展属性使目录清单超过 16 MiB，请分开归档。')
                    node['extendedAttributes'] = attributes
                digest = hashlib.sha256()
                for _ in file_chunks(fd, info.st_size, digest):
                    check_pause(pause_file)
                node['sha256'] = digest.hexdigest()
                self.files.append((parts, node))
            elif attributes != self.nodes[display].get('extendedAttributes', {}):
                raise ArchiveError('文件扩展属性在归档期间发生变化：' + display)
        if self.stamp(os.fstat(fd)) != stamp:
            raise ArchiveError('文件或目录在读取时发生变化：' + display)

    @contextlib.contextmanager
    def open_file(self, parts):
        with contextlib.ExitStack() as stack:
            parent = self.root
            for index, name in enumerate(parts[1:-1], 2):
                parent = stack.enter_context(open_at(name, READ_DIR, parent))
                if self.stamp(os.fstat(parent)) != self.stamps[parts[:index]]:
                    raise ArchiveError('源目录在上传前发生变化：' + '/'.join(parts[:index]))
            entry = os.stat(parts[-1], dir_fd=parent, follow_symlinks=False)
            if fingerprint(entry) != self.stamps[parts]:
                raise ArchiveError('源文件在上传前发生变化：' + '/'.join(parts))
            fd = stack.enter_context(open_at(parts[-1], READ_FILE, parent))
            if fingerprint(os.fstat(fd)) != self.stamps[parts]:
                raise ArchiveError('源文件在上传前发生变化：' + '/'.join(parts))
            yield fd

    def verify(self, *, pause_file=None):
        if self.stamp(self.selected.lstat()) != self.stamps[(self.selected.name,)]:
            raise ArchiveError('所选文件夹位置或内容有变动，请重新选择。')
        self.visit(self.root, (self.selected.name,), None, False, pause_file)

    def upload(self, client, progress=None, relative_path=None, *, keep_original=False, private_permissions=True,
               pause_file=None):
        if not private_permissions and any('permissions' in node for _, node in self.files):
            raise ArchiveError('有文件需要保留原有读写权限，请更新配套「百度归档」扩展后重试。')
        record = {'version': 2, 'archiveID': self.archive_id, 'items': list(self.nodes.values())}
        if self.relative_path:
            if relative_path is not None and list(relative_path) != self.relative_path:
                raise ArchiveError('恢复路径与本次归档的来源路径不一致。')
            record.update(version=3, relativePath=self.relative_path, sourceRootName=self.source_root_name)
            if self.source_root_subpath:
                record['sourceRootSubpath'] = self.source_root_subpath
        encoded = json.dumps(record, sort_keys=True, ensure_ascii=False,
                             separators=(',', ':')).encode('utf-8')
        if len(encoded) > MAX_MANIFEST:
            raise ArchiveError('目录清单超过 16 MiB，请分开归档。')
        self.verify(pause_file=pause_file)
        root_id = self.nodes[self.selected.name]['id']
        draft = hashlib.sha256(encoded).hexdigest()

        def send(kind, node_id, display, body, length):
            check_pause(pause_file)
            try:
                client.put(kind + '/' + node_id, body, length, draft)
            except ArchiveError as exc:
                if isinstance(exc, TransferError) and exc.item_id:
                    display = next((path for path, node in self.nodes.items()
                                    if node['id'] == exc.item_id), display)
                stage = {'draft': '核对归档目录', 'files': '传送并校验文件',
                         'batch': '批量传送并校验文件', 'commit': '核验并发布归档'}[kind]
                error = ArchiveError(stage + '「' + display + '」时出错。' + str(exc))
                error.retryable = exc.retryable
                raise error from None

        total = len(self.files)
        if progress:
            progress('正在核对云端目录', 0, total)
        send('draft', root_id, self.selected.name, encoded, len(encoded))
        def checked_body(parts, node):
            check_pause(pause_file)
            with self.open_file(parts) as fd:
                digest = hashlib.sha256()
                for block in file_chunks(fd, node['size'], digest):
                    check_pause(pause_file)
                    yield block
                if digest.hexdigest() != node['sha256'] or fingerprint(os.fstat(fd)) != self.stamps[parts]:
                    raise ArchiveError('源文件在上传时发生变化：' + '/'.join(parts))

        def batch_body(group):
            yield colab_batch.HEADER.pack(colab_batch.MAGIC, len(group))
            for parts, node in group:
                yield colab_batch.ENTRY.pack(node['id'].encode('ascii'), node['size'])
                yield from checked_body(parts, node)

        if getattr(client, 'parallel_colab', False):
            uploaded = 0
            for group in colab_batch.groups(self.files):
                first_parts, first = group[0]
                if progress:
                    progress('正在通过 Colab 上传 ' + '/'.join(first_parts) +
                             (' 等 ' + str(len(group)) + ' 个文件' if len(group) > 1 else ''), uploaded, total)
                if first['size'] > colab_batch.MAX_DATA:
                    send('files', first['id'], '/'.join(first_parts), checked_body(first_parts, first), first['size'])
                else:
                    length = colab_batch.HEADER.size + sum(colab_batch.ENTRY.size + row['size'] for _, row in group)
                    send('batch', root_id, '/'.join(first_parts), batch_body(group), length)
                uploaded += len(group)
                check_pause(pause_file)
        else:
            for index, (parts, node) in enumerate(self.files):
                if progress:
                    progress('正在传送或核验 ' + '/'.join(parts), index, total)
                with self.open_file(parts) as fd:
                    digest = hashlib.sha256()
                    body = file_chunks(fd, node['size'], digest)
                    send('files', node['id'], '/'.join(parts), body, node['size'])
                    if digest.hexdigest() != node['sha256'] or fingerprint(os.fstat(fd)) != self.stamps[parts]:
                        raise ArchiveError('源文件在上传时发生变化：' + '/'.join(parts))
                check_pause(pause_file)
        if progress:
            progress('正在复核全部内容并发布目录', total, total)
        self.verify(pause_file=pause_file)
        send('commit', root_id, self.selected.name, b'', 0)
        if relative_path is not None:
            if progress:
                provider = 'Google Drive' if getattr(client, 'parallel_colab', False) else '百度'
                progress('正在核对恢复路径' if keep_original else '正在核对' + provider + '文件版本和恢复路径', total, total)
            origin = {'version': 1, 'archiveID': self.archive_id, 'rootID': root_id,
                      'relativePath': list(relative_path)}
            if self.relative_path:
                origin.update(version=2, sourceRootName=self.source_root_name)
                if self.source_root_subpath:
                    origin['sourceRootSubpath'] = self.source_root_subpath
            payload = json.dumps(origin, ensure_ascii=False, separators=(',', ':')).encode('utf-8')
            route = 'copy-origin/' if keep_original else 'origins/'
            check_pause(pause_file)
            client.put(route + root_id, payload, len(payload), draft)
        receipt = {'rootID': root_id, 'name': self.selected.name, 'files': len(self.files),
                   'folders': len(self.members), 'bytes': sum(node['size'] for _, node in self.files)}
        if self.links:
            receipt['links'] = len(self.links)
        if self.skip_hidden:
            receipt['skippedHidden'] = self.skipped_hidden
        return receipt


def read_pairing(path):
    with open_at(path, READ_FILE) as fd:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_size > 4096:
            raise ArchiveError('本机配对无效，请重新连接百度归档。')
        try:
            value = json.loads(os.read(fd, 4097))
            if (type(value['port']) is not int or not 1 <= value['port'] <= 65535
                    or not re.fullmatch('[0-9a-f]{64}', value['token'])
                    or str(uuid.UUID(value['archiveID'])) != value['archiveID']):
                raise ValueError
        except (ValueError, TypeError, KeyError, AttributeError):
            raise ArchiveError('本机配对无效，请重新连接百度归档。') from None
        return value


class BridgeClient:
    def __init__(self, pairing):
        self.pairing = pairing
        self.parallel_colab = pairing.get('provider') == 'googleDrive'
        self.read_token = hashlib.sha256(('read:' + pairing['token']).encode('ascii')).hexdigest()

    def verify_listener(self, conn):
        challenge = secrets.token_hex(32)
        conn.request('GET', '/v2/proof/' + challenge)
        response = conn.getresponse()
        proof = response.read(65)
        expected = hmac.new(self.read_token.encode('ascii'), challenge.encode('ascii'),
                            hashlib.sha256).hexdigest().encode('ascii')
        if (response.status != 200 or not hmac.compare_digest(proof, expected)
                or response.will_close or conn.sock is None):
            raise ArchiveError('无法验证本机归档连接，请重新连接归档库。')

    def put(self, resource, body, size, draft):
        conn = http.client.HTTPConnection('127.0.0.1', self.pairing['port'], timeout=15)
        try:
            self.verify_listener(conn)
            conn.sock.settimeout(3600)
            headers = {'Authorization': 'Bearer ' + self.pairing['token'],
                       'Content-Length': str(size), 'X-Archive-Draft': draft, 'Connection': 'close'}
            conn.request('PUT', '/v2/' + resource, body=body, headers=headers)
            response = conn.getresponse()
            if response.status == 204:
                return
            reason = response.read(256).decode('utf-8', 'replace')
            raise TransferError(response.status, reason, response.getheader('X-Archive-Item-ID'),
                                response.getheader('X-Archive-Error-Detail'))
        except (http.client.HTTPException, ConnectionError, socket.timeout):
            error = ArchiveError('本机归档连接中断，请检查应用和 Google Drive 连接后重试。' if self.parallel_colab
                                 else '本机归档连接中断，请检查应用和百度连接后重试。')
            error.retryable = True
            raise error from None
        finally:
            conn.close()


def native_alias_preparer(helper, pairing_path):
    def prepare(destination, root_id):
        payload = {'version': 1, 'pairingPath': str(pairing_path), 'rootID': root_id, 'destination': str(destination)}
        try:
            done = subprocess.run([str(helper), '--prepare-folder-alias'], input=json.dumps(payload).encode(),
                                  capture_output=True, timeout=120)
            if done.returncode:
                detail = done.stderr.decode('utf-8', errors='replace').strip()[:600]
                raise ArchiveError('未能准备归档文件夹替身。' + detail)
            result = json.loads(done.stdout)
            if (result.get('version') != 1 or result.get('created') is not True or
                    type(result.get('bytes')) is not int or result['bytes'] <= 0):
                raise ValueError
            if type(result.get('fileMetadataVersion')) is not int or result['fileMetadataVersion'] != 1:
                raise ArchiveError('请更新支持文件扩展属性的百度归档应用和 Finder 扩展；原件已保留。')
            return result['bytes']
        except (AttributeError, ValueError, OSError, subprocess.SubprocessError) as exc:
            raise ArchiveError('未能验证归档文件夹替身。') from exc
    return prepare


def archive_folder(selected, pairing, progress=None, *, sync_root=None, origin_root=None, expected_identity=None,
                   root_identity=None, journal=None, relative_layout=False, source_root_name=None,
                   source_root_subpath=None, prepare_alias=None, skip_hidden=False, private_permissions=True,
                   pause_file=None):
    check_pause(pause_file)
    if pairing.get('provider') == 'googleDrive' and pairing.get('googleMirror'):
        mirror = Path(pairing['googleMirror']).resolve()
        source = selected.resolve()
        if source == mirror or mirror in source.parents or source in mirror.parents:
            raise ArchiveError('所选文件夹与正在使用的 Google Drive 归档镜像重叠，请选择其他文件夹。')
    if not selected.is_absolute() or not selected.name or any(p == '..' for p in selected.parts):
        raise ArchiveError('请在 Finder 中选择一个文件夹。')
    validate_name(selected.name)
    if skip_hidden and selected.name.startswith('.'):
        raise ArchiveError('已设置跳过隐藏文件夹，请选择一个可见文件夹。')
    if relative_layout != (source_root_name is not None) or (not relative_layout and source_root_subpath is not None):
        raise ArchiveError('按来源归档需要根目录名称。')
    prefix = source_prefix(source_root_name, source_root_subpath) if relative_layout else ()
    if sync_root is not None and origin_root is not None:
        raise ArchiveError('一次任务只可使用一种归档方式。')
    if prepare_alias is not None and sync_root is None:
        raise ArchiveError('只有释放空间的任务可以在原位置保留替身。')
    root_path = sync_root if sync_root is not None else origin_root
    if root_path is None:
        if relative_layout:
            raise ArchiveError('按根目录相对路径归档需要已确认的根目录。')
        with open_at(selected, READ_DIR) as fd:
            snapshot = FolderSnapshot(selected, fd, pairing['archiveID'], skip_hidden=skip_hidden, pause_file=pause_file)
            return snapshot.upload(BridgeClient(pairing), progress, private_permissions=private_permissions,
                                   pause_file=pause_file)

    from folder_restore import ArchiveReader, checked_root, decode_origin, directory_at, identity, valid_relative
    try:
        relative = list(selected.relative_to(root_path).parts)
    except ValueError:
        raise ArchiveError('所选文件夹不在指定的同步根目录内。') from None
    valid_relative(relative)
    layout = relative if relative_layout else None
    if expected_identity is None or root_identity is None:
        raise ArchiveError('任务缺少源文件夹或根目录身份，请重新选择。')
    if origin_root is not None:
        with checked_root(origin_root, root_identity) as root, directory_at(root, relative) as fd:
            if identity(fd) != expected_identity:
                raise ArchiveError('所选文件夹已被替换，请重新选择。')
            snap = FolderSnapshot(selected, fd, pairing['archiveID'], relative_path=layout,
                                  source_root_name=source_root_name, source_root_subpath=source_root_subpath,
                                  skip_hidden=skip_hidden, pause_file=pause_file)
            return snap.upload(BridgeClient(pairing), progress, relative_path=relative, keep_original=True,
                               private_permissions=private_permissions, pause_file=pause_file)

    from release_local import check_releasable, recover_release, release_verified
    if journal is None:
        raise ArchiveError('释放任务缺少已确认的恢复日志。')
    protected = (Path.home(), Path(__file__).resolve(), journal.resolve(),
                 Path.home() / 'Library/Application Support/com.localtest.BaiduSelectedFolders')
    if (not journal.is_absolute() or selected.is_mount() or
            any(selected == path or selected in path.parents for path in protected)):
        raise ArchiveError('该目录包含系统、归档程序或任务记录，请选择要归档的子文件夹。')
    def confirm_cleanup(catalog_digest, root_id, saved_path):
        check_pause(pause_file)
        data = ArchiveReader(pairing).metadata('verified/' + root_id)
        try:
            from folder_backend import unique_keys
            proof = json.loads(data, object_pairs_hook=unique_keys)
            matches = (proof['catalogSHA256'] == catalog_digest and
                       decode_origin(proof['origin'], pairing['archiveID'], root_id) == saved_path)
        except (KeyError, TypeError, ValueError) as exc:
            raise ArchiveError('百度校验回执无效，已暂停清理。') from exc
        if matches:
            check_pause(pause_file)
        return matches

    with checked_root(sync_root, root_identity) as root:
        remote_path = '/'.join((*prefix, *relative)) if relative_layout else selected.name
        check_pause(pause_file)
        recovered = recover_release(selected, journal, expected_identity=expected_identity,
                                    archive_id=pairing['archiveID'], mapping=relative, authorize_resume=confirm_cleanup,
                                    expected_root_id=hashlib.sha256(remote_path.encode('utf-8')).hexdigest(),
                                    prepare_alias=prepare_alias, skip_hidden=skip_hidden,
                                    private_permissions=private_permissions)
        if recovered is not None:
            return recovered
        with directory_at(root, relative) as fd:
            if identity(fd) != expected_identity:
                raise ArchiveError('所选文件夹已被替换，请重新选择。')
            if skip_hidden:
                from release_visible import ensure_entry_vacant
                if prepare_alias is None:
                    raise ArchiveError('保留目录释放需要本机 Finder 替身工具。')
                ensure_entry_vacant(fd)
            snap = FolderSnapshot(selected, fd, pairing['archiveID'], relative_path=layout,
                                  source_root_name=source_root_name, source_root_subpath=source_root_subpath,
                                  skip_hidden=skip_hidden, pause_file=pause_file)
            marker = '/macarchivelab/我的文件夹/' + pairing['archiveID'] + '/'
            if (marker in portable_key(str(selected) + '/') or any(
                    node['name'].casefold() == pairing['archiveID'] and
                    marker in portable_key(str(selected.parent / path) + '/')
                    for path, node in snap.nodes.items())):
                raise ArchiveError('所选位置与当前百度归档库重叠，已取消释放。')
            check_releasable(snap)
            snap.upload(BridgeClient(pairing), progress, relative_path=relative, private_permissions=private_permissions,
                        pause_file=pause_file)
            with checked_root(sync_root, root_identity) as current_root, directory_at(current_root, relative) as current:
                if identity(current) != expected_identity:
                    raise ArchiveError('来源目录关系已经变化，已取消释放。')
                if progress:
                    progress('云端整夹已校验，正在复核并释放本地副本', len(snap.files), len(snap.files))
                check_pause(pause_file)
                return release_verified(snap, journal, mapping=relative, prepare_alias=prepare_alias, pause_file=pause_file)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--pairing', type=Path, required=True)
    parser.add_argument('--folder', type=Path, required=True)
    parser.add_argument('--progress-file', type=Path)
    parser.add_argument('--parallel-colab', action='store_true')
    parser.add_argument('--pause-file', type=Path)
    parser.add_argument('--release', action='store_true')
    parser.add_argument('--private-permissions', action='store_true')
    parser.add_argument('--skip-hidden', action='store_true', help='跳过隐藏项和常见临时文件；释放时保留目录和归档入口。')
    parser.add_argument('--relative-layout', action='store_true',
                        help='在云端保留所选文件夹相对于已确认根目录的层级。')
    parser.add_argument('--source-root-name', help='云端原件下的来源根目录名称。')
    parser.add_argument('--source-root-subpath', help='云端来源根目录与恢复根目录之间的 JSON 目录名称数组。')
    roots = parser.add_mutually_exclusive_group()
    roots.add_argument('--sync-root', type=Path)
    roots.add_argument('--origin-root', type=Path)
    parser.add_argument('--expected-device', type=int)
    parser.add_argument('--expected-inode', type=int)
    parser.add_argument('--root-device', type=int)
    parser.add_argument('--root-inode', type=int)
    parser.add_argument('--release-journal', type=Path)
    parser.add_argument('--alias-helper', type=Path, help='创建并核验原位置 Finder 替身的本机应用可执行文件。')
    args = parser.parse_args()
    identities = (args.expected_device, args.expected_inode, args.root_device, args.root_inode)
    if args.release != (args.sync_root is not None) or args.release != (args.release_journal is not None):
        parser.error('仅释放模式需要 --release、--sync-root 和 --release-journal 三项参数。')
    if args.alias_helper is not None and (not args.release or not args.alias_helper.is_absolute()):
        parser.error('--alias-helper 需要 --release 和绝对可执行文件路径。')
    if args.relative_layout and args.sync_root is None and args.origin_root is None:
        parser.error('--relative-layout 需要 --sync-root 或 --origin-root。')
    if args.relative_layout != (args.source_root_name is not None):
        parser.error('--relative-layout 与 --source-root-name 必须同时使用。')
    if args.source_root_subpath is not None:
        try:
            args.source_root_subpath = json.loads(args.source_root_subpath)
        except ValueError:
            parser.error('--source-root-subpath 需要 JSON 目录名称数组。')
        if not args.relative_layout or not isinstance(args.source_root_subpath, list):
            parser.error('--source-root-subpath 需要 --relative-layout 和 JSON 目录名称数组。')
    if args.release or args.origin_root is not None:
        if any(x is None for x in identities):
            parser.error('记录恢复路径需要源文件夹和根目录身份。')
    elif any(x is not None for x in identities):
        parser.error('请提供来源的根目录。')
    def report(stage, verified, total):
        info = {'stage': stage, 'verified': verified, 'total': total}
        path = args.progress_file
        temp = path.with_suffix('.tmp')
        temp.write_text(json.dumps(info, ensure_ascii=False), encoding='utf-8')
        os.replace(temp, path)
    try:
        check_pause(args.pause_file)
        if args.progress_file:
            report('正在扫描源文件夹', 0, 0)
        pairing = read_pairing(args.pairing)
        if args.parallel_colab and pairing.get('provider') != 'googleDrive':
            raise ArchiveError('选定的归档库未连接 Google Drive。')
        result = archive_folder(args.folder, pairing, report if args.progress_file else None,
                                sync_root=args.sync_root, origin_root=args.origin_root,
                                expected_identity=(args.expected_device, args.expected_inode),
                                root_identity=(args.root_device, args.root_inode), journal=args.release_journal,
                                relative_layout=args.relative_layout, source_root_name=args.source_root_name,
                                source_root_subpath=args.source_root_subpath, skip_hidden=args.skip_hidden,
                                private_permissions=args.private_permissions, pause_file=args.pause_file,
                                prepare_alias=native_alias_preparer(args.alias_helper, args.pairing)
                                if args.alias_helper is not None else None)
    except ArchivePaused:
        return 76
    except (ArchiveError, OSError) as exc:
        print(str(exc) + ('' if args.release else ' 原文件夹已保留。'), file=sys.stderr)
        return 75 if getattr(exc, 'retryable', False) else 1
    print(json.dumps(result, ensure_ascii=False))
    return 0


if __name__ == '__main__':
    sys.modules.setdefault('folder_archive', sys.modules[__name__])
    sys.exit(main())
