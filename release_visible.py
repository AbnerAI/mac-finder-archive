"""Release verified visible leaves while keeping every source directory in place."""
import hashlib
import os
import stat

from folder_archive import ArchiveError, ArchivePaused, READ_DIR, is_ignored_item, open_at, source_prefix
from folder_backend import canonical, RequestError
import file_metadata
import release_local as tx


ENTRY = '百度归档'


def ensure_entry_vacant(root):
    if tx._stat(root, ENTRY) is not None:
        raise ArchiveError('文件夹内已有同名项目「百度归档」。请先核对或移走该项目，再创建新的归档任务。')


def _slot(path):
    return hashlib.sha256(path.encode('utf-8')).hexdigest()


def _leaves(value):
    return [p for p, rec in value['records'].items() if not stat.S_ISDIR(rec['mode'])]


def validate_plan(selected, value):
    """Reconstruct the cloud catalog from the exact leaves this journal can unlink."""
    try:
        records = value['records']
        layout = value['layout']
        relative, label, subpath = (layout[key] for key in ('relativePath', 'sourceRootName', 'sourceRootSubpath'))
        if relative is None:
            if label is not None or subpath:
                raise ValueError
            prefix = ()
        else:
            if relative != value['mapping'] or not relative or relative[-1] != selected.name:
                raise ValueError
            prefix = (*source_prefix(label, subpath), *relative[:-1])
        base = '/'.join((*prefix, selected.name))
        visible = value['version'] == 3
        if ((visible and ENTRY in records) or records['']['id'] != value['sourceID'] or
                _slot(base) != value['receipt']['rootID'] or not stat.S_ISDIR(records['']['mode'])):
            raise ValueError
        items = []
        leaves = set()
        for path, rec in records.items():
            relative_parts = path.split('/') if path else []
            if visible and relative_parts and (relative_parts[0] == ENTRY or any(p.startswith('.') for p in relative_parts)):
                raise ValueError
            cloud_path = '/'.join([base, *relative_parts])
            row = {'id': _slot(cloud_path), 'name': relative_parts[-1] if path else selected.name, 'size': rec['size']}
            if 'extendedAttributes' in rec:
                if not stat.S_ISREG(rec['mode']):
                    raise ValueError
                file_metadata.validate(rec['extendedAttributes'])
                row['extendedAttributes'] = rec['extendedAttributes']
            if 'permissions' in rec:
                if (not stat.S_ISREG(rec['mode']) or not file_metadata.supported_permissions(rec['permissions']) or
                        stat.S_IMODE(rec['mode']) != rec['permissions']):
                    raise ValueError
                row['permissions'] = rec['permissions']
            if path:
                parent = path.rpartition('/')[0]
                if not stat.S_ISDIR(records[parent]['mode']):
                    raise ValueError
                row['parentID'] = _slot(cloud_path.rpartition('/')[0])
            if stat.S_ISREG(rec['mode']):
                if 'symlinkTarget' in rec:
                    raise ValueError
                row['sha256'] = rec['sha256']
                leaves.add(path)
            elif stat.S_ISLNK(rec['mode']):
                if 'sha256' in rec:
                    raise ValueError
                row['symlinkTarget'] = rec['symlinkTarget']
                leaves.add(path)
            elif not stat.S_ISDIR(rec['mode']) or 'sha256' in rec or 'symlinkTarget' in rec:
                raise ValueError
            items.append(row)
        if 'remaining' in value:
            subset = value['remaining']
            if not isinstance(subset, list) or len(set(subset)) != len(subset) or not set(subset) <= leaves:
                raise ValueError
        catalog = canonical(items, value['archiveID'], relative, label, subpath)
        if hashlib.sha256(catalog).hexdigest() != value['treeDigest']:
            raise ValueError
    except (TypeError, KeyError, IndexError, ValueError, RequestError):
        raise ArchiveError('释放记录的可见清单与已校验的云端目录不一致，已保留原件及暂存内容。') from None


def _visible_members(root, records, leaves):
    # Preserve the recorded inventory when resuming an older transaction.
    expected = {p: set() for p, rec in records.items() if stat.S_ISDIR(rec['mode'])}
    for path in set(expected).union(leaves) - {''}:
        parent, _, name = path.rpartition('/')
        expected[parent].add(name)
    expected[''].add(ENTRY)
    for path, names in expected.items():
        with tx._parent(root, path.split('/') if path else [], records) as parent:
            prefix = path + '/' if path else ''
            actual = {
                name for name in os.listdir(parent)
                if name in names or prefix + name in records or not is_ignored_item(name, parent)
            }
            if actual != names:
                raise ArchiveError('可见目录内容已有变化，已停止释放：' + (path or '所选文件夹'))


def _isolate(root, hold, value, paths):
    records = value['records']
    for path in paths:
        *parents, name = path.split('/')
        rec = records[path]
        with tx._parent(root, parents, records) as parent:
            if not tx._same(tx._stat(parent, name), rec):
                raise ArchiveError('可见文件已被替换：' + path)
            slot = _slot(path)
            tx._rename(parent, name, hold, slot)
            if not tx._same(tx._stat(hold, slot), rec):
                raise ArchiveError('隔离期间项目已改变，未删除：' + path)


def _verify_held(hold, records, path):
    slot = _slot(path)
    rec = records[path]
    with open_at(slot, tx._flags(rec['mode']), hold) as fd:
        tx._verify_leaf(fd, hold, slot, rec, path)
        if not tx._same(tx._stat(hold, slot), rec):
            raise ArchiveError('暂存项目已改变，未删除：' + path)


def _return_held(root, hold, value, paths):
    """Restore only proven objects and only to vacant, verified parents."""
    problems = []
    for path in paths:
        rec = value['records'][path]
        slot = _slot(path)
        if tx._stat(hold, slot) is None:
            continue  # never isolated, or already returned during an interrupted rollback
        try:
            *parents, name = path.split('/')
            with tx._parent(root, parents, value['records']) as parent:
                if not tx._same(tx._stat(hold, slot), rec) or tx._stat(parent, name) is not None:
                    raise ArchiveError('原位被占用或暂存内容身份改变')
                tx._rename(hold, slot, parent, name)
        except (ArchiveError, OSError) as err:
            problems.append(path + '（' + str(err) + '）')
    if problems or os.listdir(hold):
        raise ArchiveError('已将可恢复的文件放回；其余内容保存在 ' + str(tx._dir_path(hold)) +
                           ' 。' + '、'.join(problems[:3]))


def _withdraw_entry(root, stage, value):
    record = value.get('alias')
    if not record:
        return
    if tx._matches_alias(root, ENTRY, record):
        tx._rename(root, ENTRY, stage, 'alias')
        if not tx._matches_alias(stage, 'alias', record):
            tx._rename(stage, 'alias', root, ENTRY)
            raise ArchiveError('原位归档入口已被替换，已保留。')
    if tx._matches_alias(stage, 'alias', record):
        os.unlink('alias', dir_fd=stage)
        os.fsync(stage)


def _rollback(root, stage, hold, journal, value):
    """Before the first unlink restore everything. After it, restore surviving leaves."""
    if value['state'] not in ('returning', 'returningPartial'):
        paths = value.get('remaining', _leaves(value))
        if value['state'] == 'purging':
            # At commit every candidate was isolated. Save the survivors before
            # moving any of them back; a later run must never clean a replacement.
            paths = [p for p in paths if tx._stat(hold, _slot(p)) is not None]
        partial = 'remaining' in value or len(paths) != len(_leaves(value))
        value['state'] = 'returningPartial' if partial else 'returning'
        if partial:
            value['remaining'] = paths
        tx._save(journal, value)
    paths = value.get('remaining', _leaves(value))
    _return_held(root, hold, value, paths)
    if value['state'] == 'returningPartial':
        # Some original bytes were already released. Keep their verified Finder
        # entry and retain a precise list of leaves a fresh proof may authorize.
        value['state'] = 'partial'
    else:
        _withdraw_entry(root, stage, value)
        value['state'] = 'rolledBack'
    tx._save(journal, value)


def _check_binding(parent, root, selected, value):
    if (tx.identity(os.fstat(parent)) != value['parentID'] or
            not tx._same(tx._stat(parent, selected.name), value['records']['']) or
            not tx._same(os.fstat(root), value['records']['']) or
            tx.identity(selected.parent.stat()) != value['parentID']):
        raise ArchiveError('原文件夹或其父目录被替换，暂存数据已保留。')


def _purge(root, parent, selected, stage, hold, value, paths):
    # Readback of *all* staged candidates and lsof precedes the very first
    # unlink. On resumption absent slots are the prior run's committed unlinks.
    present = [p for p in paths if tx._stat(hold, _slot(p)) is not None]
    if set(os.listdir(hold)) != {_slot(p) for p in present} or set(os.listdir(stage)) != {'hold'}:
        raise ArchiveError('私有暂存区内有额外项目，已保留。')
    tx._check_open_users(tx._dir_path(hold))
    for path in present:
        _verify_held(hold, value['records'], path)
    _visible_members(root, value['records'], [])
    if not tx._matches_alias(root, ENTRY, value['alias']):
        raise ArchiveError('文件夹内的归档入口已移动或更改。')
    entry_stamp = tx._stat(root, ENTRY)
    for path in present:
        *parents, name = path.split('/')
        _check_binding(parent, root, selected, value)
        entry = tx._stat(root, ENTRY)
        if (entry is None or tx.identity(entry) != tx.identity(entry_stamp) or
                entry.st_ctime_ns != entry_stamp.st_ctime_ns):
            raise ArchiveError('文件夹内的归档入口已移动或更改。')
        with tx._parent(root, parents, value['records']) as directory:
            if tx._stat(directory, name) is not None:
                raise ArchiveError('原文件名已被占用，暂存原件已保留：' + path)
            _verify_held(hold, value['records'], path)
            os.unlink(_slot(path), dir_fd=hold)
            os.fsync(hold)


def finish(selected, journal, value, *, snapshot=None, authorize_resume=None, prepare_alias=None):
    if value['state'] == 'complete':
        return value['receipt']
    validate_plan(selected, value)
    base = tx._stage_parent(selected, journal)
    with open_at(selected.parent, READ_DIR) as parent, open_at(selected.name, READ_DIR, parent) as root, \
         open_at(base, READ_DIR) as base_fd:
        _check_binding(parent, root, selected, value)
        if tx.identity(os.fstat(base_fd)) != value['baseID'] or not tx._same_stage(base_fd, value):
            raise ArchiveError('可见文件暂存位置已被替换。')
        with open_at(value['stageName'], READ_DIR, base_fd) as stage, open_at('hold', READ_DIR, stage) as hold:
            if (tx.identity(os.fstat(stage)) != value['stageID'] or tx.identity(os.fstat(hold)) != value['holdID'] or
                    any(os.fstat(fd).st_uid != os.geteuid() or stat.S_IMODE(os.fstat(fd).st_mode) != 0o700
                        for fd in (stage, hold))):
                raise ArchiveError('可见文件暂存区的身份或权限不匹配。')
            state = value['state']
            if state in ('returning', 'returningPartial') or (state == 'prepared' and snapshot is None):
                _rollback(root, stage, hold, journal, value)
                if value['state'] == 'rolledBack':
                    tx._cleanup_empty(base_fd, stage, value)
                    return None
            if value['state'] not in ('prepared', 'purging', 'partial'):
                raise ArchiveError('无法识别保留目录释放记录的阶段。')
            paths = value.get('remaining', _leaves(value))
            try:
                if snapshot is None:
                    tx._authorize_resume(value, authorize_resume, tx._dir_path(hold))
                if value['state'] != 'purging':
                    if snapshot is not None:
                        ensure_entry_vacant(root)
                        tx._prepare_alias(stage, base_fd, value, journal, prepare_alias)
                        snapshot.verify()
                        tx._publish_alias(stage, root, ENTRY, value['alias'])
                    if not tx._matches_alias(root, ENTRY, value['alias']):
                        raise ArchiveError('原文件夹内的归档入口未能核验。')
                    _visible_members(root, value['records'], paths)
                    _check_binding(parent, root, selected, value)
                    _isolate(root, hold, value, paths)
                    if set(os.listdir(hold)) != {_slot(p) for p in paths}:
                        raise ArchiveError('可见文件隔离不完整，已停止释放。')
                    value['state'] = 'purging'
                    tx._save(journal, value)
                _purge(root, parent, selected, stage, hold, value, paths)
                result = tx._complete(journal, dict(value))
            except ArchivePaused:
                # Only the read-only resume authorization above can acknowledge a pause.
                # Preserve the prior journal and hold for fresh authorization on resume.
                raise
            except Exception:
                _check_binding(parent, root, selected, value)
                _rollback(root, stage, hold, journal, value)
                if value['state'] == 'rolledBack':
                    tx._cleanup_empty(base_fd, stage, value)
                raise
            tx._cleanup_empty(base_fd, stage, value)
            return result
