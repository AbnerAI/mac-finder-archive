"""Resolve relative links against archive metadata without consulting the local filesystem."""
import unicodedata


def validate_links(entries_by_relative_path):
    """Accept links that resolve to existing items inside their own archived root."""
    links = [path for path, row in entries_by_relative_path.items() if 'symlinkTarget' in row]
    if not links:
        return

    def folded(name):
        return unicodedata.normalize('NFC', name).casefold()

    children = {(path.rpartition('/')[0], folded(row['name'])): path
                for path, row in entries_by_relative_path.items()}
    destinations = {}
    active = set()

    def resolve(link):
        if link in destinations:
            return destinations[link]
        if link in active:
            raise ValueError('符号链接指向循环：' + link)
        # Darwin follows at most a bounded number of links for one pathname.
        if len(active) >= 32:
            raise ValueError('符号链接的连续跳转超过 32 层：' + link)
        target = entries_by_relative_path[link]['symlinkTarget']
        if not isinstance(target, str) or not target or '\x00' in target or len(target.encode('utf-8')) > 4096:
            raise ValueError('符号链接的目标路径无效：' + link)
        if target.startswith('/'):
            raise ValueError('符号链接使用绝对路径，换机后无法按原样定位：' + link)
        active.add(link)
        current = link.rpartition('/')[0]
        hops = 1
        for component in target.split('/'):
            if 'sha256' in entries_by_relative_path[current]:
                raise ValueError('符号链接经过普通文件继续访问子路径：' + link)
            if component in ('', '.'):
                continue
            if component == '..':
                current = current.rpartition('/')[0]
                if not current:
                    raise ValueError('符号链接指向所选文件夹以外：' + link)
                continue
            child = children.get((current, folded(component)))
            if child is None:
                raise ValueError('符号链接的目标在所选文件夹中不存在：' + link)
            if 'symlinkTarget' in entries_by_relative_path[child]:
                # Resolve the link before handling later components, notably '..'.
                current, extra = resolve(child)
                hops += extra
                if hops > 32:
                    raise ValueError('符号链接的连续跳转超过 32 层：' + link)
            else:
                current = child
        active.remove(link)
        destinations[link] = (current, hops)
        return destinations[link]

    for link in links:
        resolve(link)
