"""Materialize one signed Finder file entry at its original local path."""
import argparse
import contextlib
import hashlib
import json
import os
from pathlib import Path
import stat
import sys

import file_entries as entries
import file_metadata
import release_local as tx
from folder_archive import (ArchiveError, READ_DIR, READ_FILE, SF_DATALESS, file_chunks,
                            open_at, read_pairing)
from folder_backend import HEX, RequestError
from folder_restore import (ArchiveReader, checked_root, discard_partial, identity, make_tree,
                            publish_over_entry, stage_stamp)


@contextlib.contextmanager
def local_parent(selected, root_identity, parts, chain=None):
    """Reopen the complete path without following a link, checking every observed directory."""
    with contextlib.ExitStack() as stack:
        fd = stack.enter_context(checked_root(selected, root_identity))
        observed = [identity(fd)]
        for part in parts:
            fd = stack.enter_context(open_at(part, READ_DIR, fd))
            observed.append(identity(fd))
            if observed[-1][0] != root_identity[0]:
                raise ArchiveError('原文件夹的子目录跨卷，已停止取回。')
        if chain is not None and observed != chain:
            raise ArchiveError('取回期间原文件夹的目录关系已更换。')
        yield fd, observed


def checked_file(parent, node, *, ignore_last_used=False):
    """Hash the actual local data fork and compare the complete restorable metadata."""
    name = node['name']
    info = tx._stat(parent, name)
    if (info is None or not stat.S_ISREG(info.st_mode) or info.st_flags & SF_DATALESS
            or info.st_nlink != 1 or info.st_size != node['size']):
        raise ArchiveError('原位置文件缺失或不是已核验的原件：' + name)
    stamp = stage_stamp(info)
    with open_at(name, READ_FILE, parent) as fd:
        if stage_stamp(os.fstat(fd)) != stamp:
            raise ArchiveError('核对期间文件已更换：' + name)
        tx._metadata(fd, name, node.get('extendedAttributes', {}),
                     expected_permissions=node.get('permissions', file_metadata.DEFAULT_PERMISSIONS),
                     ignore_last_used=ignore_last_used)
        digest = hashlib.sha256()
        for _ in file_chunks(fd, node['size'], digest):
            pass
        if (digest.hexdigest() != node['sha256'] or stage_stamp(os.fstat(fd)) != stamp
                or stage_stamp(os.stat(name, dir_fd=parent, follow_symlinks=False)) != stamp):
            raise ArchiveError('原位置文件已修改或与云端校验不符，已保留：' + name)
    return stamp


def fetch(selected, expected, journal, pairing_path, item):
    if not isinstance(item, str) or not HEX.fullmatch(item):
        raise ArchiveError('文件取回标识无效。')
    pairing = read_pairing(pairing_path)
    with tx._lock(journal), checked_root(selected, expected):
        job = entries.job_identifier(journal)
        release, tree = entries.load_release_tree(selected, expected, journal, pairing)
        if tx.identity(selected.parent.stat()) != release.get('parentID'):
            raise ArchiveError('归档文件夹的父目录已更换。')
        root_id = tree.root['id']
        node = tree.rows.get(item)
        if node is None or 'sha256' not in node:
            raise ArchiveError('此归档中没有对应的普通文件。')
        prefix = tree.paths[root_id] + '/'
        path = tree.paths[item]
        if not path.startswith(prefix):
            raise ArchiveError('云端文件不在所选归档内。')
        parts = tuple(path[len(prefix):].split('/'))
        if parts[0] == entries.ROOT_ENTRY or any(part.startswith('.') for part in parts):
            raise ArchiveError('此归档项目不支持从原位置取回。')
        selected_path = selected.joinpath(*parts)
        with local_parent(selected, expected, parts[:-1]) as (parent, chain):
            alias = entries.approved_leaf(parent, parts[-1], node, pairing, root_id)
            if alias is None:
                stamp = checked_file(parent, node)
            elif (len(alias['attributes'][entries.MARK]) != 49 or
                  alias['attributes'][entries.MARK][:17] != entries.ticket_prefix(job)):
                raise ArchiveError('此文件入口与打开它的归档任务不一致。')
        if alias is not None:
            base = tx._stage_parent(selected, journal)
            with entries.staging_area(base) as (_, stage):
                if os.fstat(stage).st_dev != expected[0]:
                    raise ArchiveError('没有可用于原子还原的同卷暂存目录。')
                created = {}
                try:
                    make_tree(ArchiveReader(pairing), tree, node, stage, (), created)
                    prepared = checked_file(stage, node)
                    if prepared != created[(node['name'],)][0]:
                        raise ArchiveError('取回的暂存文件已更换。')
                    os.fsync(stage)
                    with local_parent(selected, expected, parts[:-1], chain) as (parent, _):
                        publish_over_entry(stage, node['name'], parent, parts[-1], alias, leaf_stamp=prepared)
                    with local_parent(selected, expected, parts[:-1], chain) as (parent, _):
                        stamp = checked_file(parent, node)
                        if stamp[:5] != prepared[:5]:
                            raise ArchiveError('原位置的文件已更换，请重新打开。')
                finally:
                    # After a swap this name can hold the prior alias or another
                    # writer's item. Only remove our exact private partial file.
                    discard_partial(stage, created)
        with local_parent(selected, expected, parts[:-1], chain) as (parent, _):
            if stage_stamp(os.stat(parts[-1], dir_fd=parent, follow_symlinks=False)) != stamp:
                raise ArchiveError('文件已更换，请重新打开。')
            return dict(version=1, itemID=item, path=str(selected_path), device=stamp[0],
                        inode=stamp[1], reused=alias is None)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ('folder', 'journal', 'pairing'):
        parser.add_argument('--' + key, type=Path, required=True)
    parser.add_argument('--device', type=int, required=True)
    parser.add_argument('--inode', type=int, required=True)
    parser.add_argument('--item', required=True)
    args = parser.parse_args()
    result = fetch(args.folder, (args.device, args.inode), args.journal, args.pairing, args.item)
    print(json.dumps(result, ensure_ascii=False))


if __name__ == '__main__':
    try:
        main()
    except (ArchiveError, OSError, ValueError, KeyError, RequestError) as exc:
        sys.exit(str(exc))
