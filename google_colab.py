"""Write immutable named files through Colab and read them from an independent Drive Desktop client."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import base64
import hashlib
import inspect
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import tempfile
import time
import uuid
import zipfile

from folder_backend import BLOCK, MAX_ITEMS, RequestError, folded, valid_components


ROOT = 'Mac Finder Archive'
PART = 8 * 1024 * 1024
SHARD = 16 * 1024 * 1024
WORKERS = 4
INLINE_PLAN_BYTES = 32 * 1024
READ_DIR = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
READ_FILE = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK


def _remote_publish(job_id, scratch, archive_root):
    """Self-contained standard-library function executed inside the selected Colab runtime."""
    import concurrent.futures
    import ctypes
    import errno
    import hashlib
    import json
    import os
    from pathlib import Path
    import re
    import shutil
    import stat
    import zipfile
    from contextlib import contextmanager

    scratch = Path(scratch)
    if not re.fullmatch('[0-9a-f]{32}', job_id):
        raise ValueError('invalid_job')
    prefix = 'mfa-' + job_id
    plan_path = scratch / (prefix + '.json')
    plan = json.loads(plan_path.read_text('utf-8'))
    if plan['job'] != job_id:
        raise ValueError('invalid_job')
    directory = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    regular = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    root_fd = os.open(archive_root, directory)
    bundles = set()
    stage_fd = None
    stage_name = '.' + prefix
    stage_created = False

    def checked(parts):
        if (not isinstance(parts, list) or not parts or
                any(not isinstance(p, str) or not p or p in ('.', '..') or '/' in p or '\x00' in p for p in parts)):
            raise ValueError('invalid_remote_path')
        return parts

    @contextmanager
    def dir_fd(parts, create=False):
        fd = os.dup(root_fd)
        try:
            for name in parts:
                if create:
                    try:
                        os.mkdir(name, 0o700, dir_fd=fd)
                    except FileExistsError:
                        pass
                try:
                    child = os.open(name, directory, dir_fd=fd)
                except FileNotFoundError:
                    if create:
                        raise
                    raise ValueError('remote_file_missing') from None
                os.close(fd)
                fd = child
            yield fd
        finally:
            os.close(fd)

    def verify_file(fd, leaf, size, expected):
        try:
            source = os.open(leaf, regular, dir_fd=fd)
        except FileNotFoundError:
            return False
        with os.fdopen(source, 'rb') as reader:
            info = os.fstat(source)
            if not stat.S_ISREG(info.st_mode) or info.st_size != size:
                raise ValueError('remote_name_conflict')
            digest = hashlib.sha256()
            for data in iter(lambda: reader.read(1024 * 1024), b''):
                digest.update(data)
            if digest.hexdigest() != expected:
                raise ValueError('remote_name_conflict')
        return True

    def publish(index_row):
        i, row = index_row
        parts = checked(row['parts'])
        size, expected = row['size'], row['sha256']
        writing = 'chunks' in row
        with dir_fd(parts[:-1], create=writing) as parent:
            leaf = parts[-1]
            if verify_file(parent, leaf, size, expected):
                return 'unchanged'
            if not writing:
                raise ValueError('remote_file_missing')
            staged = 'file-' + str(i)
            out_fd = os.open(staged, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600, dir_fd=stage_fd)
            try:
                written = 0
                digest = hashlib.sha256()
                with os.fdopen(out_fd, 'wb') as dest:
                    for bundle, entry, length in row['chunks']:
                        if bundle not in bundles or not re.fullmatch(r'f[0-9]+p[0-9]+', entry):
                            raise ValueError('invalid_bundle')
                        with zipfile.ZipFile(scratch / bundle) as archive:
                            member = archive.getinfo(entry)
                            if member.file_size != length or not 0 <= length <= 8 * 1024 * 1024:
                                raise ValueError('invalid_bundle')
                            with archive.open(member) as reader:
                                for data in iter(lambda: reader.read(1024 * 1024), b''):
                                    dest.write(data)
                                    digest.update(data)
                                    written += len(data)
                    if written != size or digest.hexdigest() != expected:
                        raise ValueError('source_changed')
                    dest.flush()
                    os.fsync(dest.fileno())
                # Linux RENAME_NOREPLACE publishes a complete file atomically on
                # supporting mounts. Some DriveFS versions only support O_EXCL.
                libc = ctypes.CDLL(None, use_errno=True)
                rename = getattr(libc, 'renameat2', None)
                if rename is not None:
                    if rename(stage_fd, os.fsencode(staged), parent, os.fsencode(leaf), 1) == 0:
                        return 'created'
                    code = ctypes.get_errno()
                    if code == errno.EEXIST and verify_file(parent, leaf, size, expected):
                        return 'unchanged'
                    if code not in (errno.ENOSYS, errno.ENOTSUP, errno.EINVAL, errno.EXDEV, errno.EPERM):
                        raise OSError(code, 'publish_failed')
                try:
                    target_fd = os.open(leaf, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW,
                                        0o600, dir_fd=parent)
                except FileExistsError:
                    if verify_file(parent, leaf, size, expected):
                        return 'unchanged'
                    raise ValueError('remote_name_conflict')
                # An interrupted fallback can leave a partial object. It must
                # fail verification on retry; never remove a user's destination.
                with os.fdopen(target_fd, 'wb') as dest, os.fdopen(os.open(staged, regular, dir_fd=stage_fd), 'rb') as reader:
                    shutil.copyfileobj(reader, dest, length=1024 * 1024)
                    dest.flush()
                    os.fsync(dest.fileno())
                return 'created'
            finally:
                try:
                    os.unlink(staged, dir_fd=stage_fd)
                except FileNotFoundError:
                    pass

    try:
        for name in plan['bundles']:
            if not re.fullmatch(prefix + r'-[0-9]+\.zip', name):
                raise ValueError('invalid_bundle')
            bundles.add(name)
        if any('chunks' in row for row in plan['files']):
            os.mkdir(stage_name, 0o700, dir_fd=root_fd)
            stage_created = True
            stage_fd = os.open(stage_name, directory, dir_fd=root_fd)
        for parts in plan.get('mkdir', []):
            with dir_fd(checked(parts), create=True):
                pass
        for parts in plan.get('check_dirs', []):
            with dir_fd(checked(parts)):
                pass
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
            return list(pool.map(publish, enumerate(plan['files'])))
    finally:
        if stage_fd is not None:
            os.close(stage_fd)
        if stage_created:
            os.rmdir(stage_name, dir_fd=root_fd)
        os.close(root_fd)
        for name in bundles:
            (scratch / name).unlink(missing_ok=True)
        plan_path.unlink(missing_ok=True)


class GoogleColab:
    base_prefix = ROOT

    def __init__(self, binary, temp, archive_id, session, mirror, config=None):
        self.binary, self.temp = Path(binary), Path(temp)
        self.archive_id = str(uuid.UUID(archive_id))
        self.session, self.mirror = session, Path(mirror)
        self.config = Path(config) if config else None
        if (not isinstance(session, str) or not re.fullmatch(r'[A-Za-z0-9_.-]{1,128}', session)
                or session.startswith('-') or not self.binary.is_absolute()):
            raise RequestError(400, 'invalid_colab_connection')
        self._validate_mirror()
        self.mirror_timeout = 120
        self.native_verifier = None

    def _validate_mirror(self):
        location = Path.home() / 'Library/CloudStorage'
        try:
            parts = self.mirror.relative_to(location).parts
            if (len(parts) != 3 or not parts[0].startswith('GoogleDrive-') or parts[1] != 'My Drive'
                    or parts[2] != ROOT or self.mirror.resolve() != self.mirror):
                raise ValueError
        except (ValueError, OSError):
            raise RequestError(400, 'invalid_google_mirror') from None

    def _parts(self, path):
        if not isinstance(path, str):
            raise RequestError(422, 'invalid_archive_path')
        parts = path.split('/')
        prefix = [ROOT, '我的文件夹', self.archive_id]
        common = min(len(parts), len(prefix))
        if parts[:common] != prefix[:common] or not valid_components(parts):
            raise RequestError(422, 'invalid_archive_path')
        return parts[1:]

    @contextmanager
    def _dir(self, parts):
        try:
            fd = os.open(self.mirror, READ_DIR)
        except OSError:
            raise RequestError(503, 'google_mirror_unavailable') from None
        try:
            for part in parts:
                child = os.open(part, READ_DIR, dir_fd=fd)
                os.close(fd)
                fd = child
            yield fd
        finally:
            os.close(fd)

    @contextmanager
    def _file(self, parts):
        if not parts:
            raise RequestError(409, 'remote_name_conflict')
        with self._dir(parts[:-1]) as fd:
            with os.fdopen(os.open(parts[-1], READ_FILE, dir_fd=fd), 'rb') as reader:
                if not stat.S_ISREG(os.fstat(reader.fileno()).st_mode):
                    raise RequestError(409, 'remote_name_conflict')
                yield reader

    def _listing(self, path, start, limit):
        with self._dir(self._parts(path)) as folder:
            names = sorted(name for name in os.listdir(folder) if name != '.DS_Store')
            if len(names) > MAX_ITEMS:
                raise RequestError(413, 'directory_listing_too_large')
            rows = []
            for name in names[start:start + limit]:
                info = os.stat(name, dir_fd=folder, follow_symlinks=False)
                isdir = stat.S_ISDIR(info.st_mode)
                if not isdir and not stat.S_ISREG(info.st_mode):
                    raise RequestError(409, 'remote_name_conflict')
                rows.append({'path': path + '/' + name, 'isdir': isdir, 'size': 0 if isdir else info.st_size})
            return rows

    @staticmethod
    def _digest(source):
        value = hashlib.sha256()
        for data in iter(lambda: source.read(BLOCK), b''):
            value.update(data)
        return value.hexdigest()

    def _cli(self, args, *, timeout):
        command = [str(self.binary)]
        if self.config is not None:
            command += ['--config', str(self.config)]
        command.extend(args)
        try:
            result = subprocess.run(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                    stderr=subprocess.DEVNULL, timeout=timeout, check=False)
        except (OSError, subprocess.TimeoutExpired):
            raise RequestError(503, 'colab_session_unavailable') from None
        if result.returncode:
            raise RequestError(503, 'colab_session_unavailable')
        return result.stdout

    def _upload(self, local, remote):
        self._cli(['upload', '-s', self.session, str(local), 'content/' + remote], timeout=600)

    def _execute(self, plan, local_dir):
        job = plan['job']
        name = 'mfa-' + job + '.json'
        payload = json.dumps(plan, ensure_ascii=False, separators=(',', ':')).encode('utf-8')
        inline_setup = ''
        if len(payload) <= INLINE_PLAN_BYTES:
            encoded = base64.b64encode(payload).decode('ascii')
            inline_setup = (
                f"    plan_path = os.path.join('/content', {name!r})\n"
                "    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW\n"
                "    with os.fdopen(os.open(plan_path, flags, 0o600), 'wb') as manifest:\n"
                f"        manifest.write(base64.b64decode({encoded!r}))\n"
            )
        else:
            manifest = local_dir / name
            manifest.write_bytes(payload)
            self._upload(manifest, manifest.name)
        script = local_dir / 'publish.py'
        source = inspect.getsource(_remote_publish)
        source += """
import base64,os,json
try:
    if not os.path.ismount('/content/drive'):
        raise ValueError('google_drive_unmounted')
"""
        source += inline_setup
        source += """    result = {'actions': _remote_publish(JOB, '/content', '/content/drive/MyDrive/Mac Finder Archive')}
except (ValueError,OSError,RuntimeError,KeyError) as e:
    known = {'invalid_bundle','source_changed','invalid_remote_path','remote_name_conflict',
             'google_drive_unmounted','remote_file_missing'}
    result = {'error': str(e) if str(e) in known else 'colab_write_unconfirmed'}
print('MFA_RESULT_'+JOB+' '+json.dumps(result))
""".replace('JOB', repr(job))
        script.write_text(source, encoding='utf-8')
        raw = self._cli(['exec', '-s', self.session, '--timeout', '3600', '-f', str(script)], timeout=3660)
        marker = ('MFA_RESULT_' + job + ' ').encode()
        lines = [line[len(marker):] for line in raw.splitlines() if line.startswith(marker)]
        try:
            report = json.loads(lines[0]) if len(lines) == 1 else {}
        except (ValueError, TypeError):
            report = {}
        if not isinstance(report, dict):
            raise RequestError(503, 'colab_write_unconfirmed')
        if 'error' in report:
            reason = report['error']
            if reason in ('source_changed', 'remote_name_conflict', 'remote_file_missing'):
                raise RequestError(409, reason)
            raise RequestError(503, 'colab_write_unconfirmed')
        actions = report.get('actions')
        if (not isinstance(actions, list) or len(actions) != len(plan['files'])
                or not all(a in ('created','unchanged') for a in actions)):
            raise RequestError(503, 'colab_write_unconfirmed')
        return actions

    def _plan(self):
        return {'job': uuid.uuid4().hex, 'files': [], 'mkdir': [], 'check_dirs': [], 'bundles': []}

    def _transport(self, entries):
        plan = self._plan()
        groups = []
        current = []
        volume = 0
        # Spread even one batch of tiny files across four invocations of the actual CLI.
        # Bound each base64-bearing Jupyter upload and its local compressed spool.
        total = sum(Path(local).stat().st_size for _, local, _ in entries)
        target = min(SHARD, max(1, (total + WORKERS - 1) // WORKERS))
        for index, (remote, local, digest) in enumerate(entries):
            parts = self._parts(remote)
            if not parts or not re.fullmatch('[0-9a-f]{64}', digest):
                raise RequestError(422, 'invalid_archive_file')
            local = Path(local)
            info = local.lstat()
            if not stat.S_ISREG(info.st_mode):
                raise RequestError(409, 'source_changed')
            row = {'parts': parts, 'size': info.st_size, 'sha256': digest, 'chunks': []}
            plan['files'].append(row)
            for seq, offset in enumerate(range(0, info.st_size, PART)):
                length = min(PART, info.st_size - offset)
                if current and volume + length > target:
                    groups.append(current)
                    current, volume = [], 0
                bundle = 'mfa-' + plan['job'] + '-' + str(len(groups)) + '.zip'
                member = f'f{index}p{seq}'
                row['chunks'].append([bundle, member, length])
                current.append((local, offset, length, member))
                volume += length
        if current:
            groups.append(current)
        if len({tuple(r['parts']) for r in plan['files']}) != len(plan['files']):
            raise RequestError(409, 'remote_name_conflict')
        with tempfile.TemporaryDirectory(dir=self.temp) as area:
            local_dir = Path(area)
            plan['bundles'] = ['mfa-' + plan['job'] + '-' + str(i) + '.zip' for i in range(len(groups))]
            def ship(pair):
                index, segments = pair
                package = local_dir / plan['bundles'][index]
                with zipfile.ZipFile(package, 'x', compression=zipfile.ZIP_STORED) as archive:
                    for local, offset, length, member in segments:
                        with os.fdopen(os.open(local, READ_FILE), 'rb') as src, archive.open(member, 'w') as dest:
                            src.seek(offset)
                            remaining = length
                            while remaining:
                                data = src.read(min(remaining, BLOCK))
                                if not data:
                                    raise RequestError(409, 'source_changed')
                                dest.write(data)
                                remaining -= len(data)
                self._upload(package, package.name)
                package.unlink()
            with ThreadPoolExecutor(max_workers=WORKERS) as pool:
                list(pool.map(ship, enumerate(groups)))
            return self._execute(plan, local_dir)

    def _official(self, files, directories):
        if self.native_verifier is None:
            return set()
        try:
            verified = self.native_verifier(tuple(files), tuple(directories))
        except RequestError as error:
            if error.status == 409:
                raise
            return set()
        if not isinstance(verified, (set, frozenset)) or not verified.issubset({f[0] for f in files} | set(directories)):
            raise RequestError(502, 'invalid_drive_verification')
        return set(verified)

    def wait_for_verified(self, files, *, verified=None):
        if verified is None:
            verified = self._official(files, ())
        def readback(item):
            remote, expected, size = item
            parts = self._parts(remote)
            deadline = time.monotonic() + self.mirror_timeout
            mismatch = False
            while True:
                try:
                    if remote in verified:
                        # A native SHA proof avoids materializing the Desktop
                        # placeholder. Finder still needs a visible entry.
                        with self._dir(parts[:-1]) as parent:
                            info = os.stat(parts[-1], dir_fd=parent, follow_symlinks=False)
                        if stat.S_ISREG(info.st_mode) and info.st_size == size:
                            return
                        mismatch = True
                    else:
                        with self._file(parts) as src:
                            if os.fstat(src.fileno()).st_size == size and self._digest(src) == expected:
                                return
                            mismatch = True
                except FileNotFoundError:
                    pass
                if time.monotonic() >= deadline:
                    raise RequestError(409 if mismatch else 503,
                                       'remote_file_changed' if mismatch else 'google_mirror_pending')
                time.sleep(1)
        with ThreadPoolExecutor(max_workers=WORKERS) as pool:
            list(pool.map(readback, files))

    def verify_cloud(self, files, directories=()):
        files, directories = list(files), list(directories)
        verified = self._official(files, directories)
        plan = self._plan()
        for path, digest, size in files:
            if path not in verified:
                plan['files'].append({'parts': self._parts(path), 'size': size, 'sha256': digest})
        plan['check_dirs'] = [self._parts(path) for path in directories if path not in verified]
        if plan['files'] or plan['check_dirs']:
            with tempfile.TemporaryDirectory(dir=self.temp) as work:
                self._execute(plan, Path(work))
        return verified.intersection(f[0] for f in files)

    def upload_batch(self, entries):
        entries = list(entries)
        if not entries:
            return []
        expected = [(remote, digest, Path(local).stat().st_size) for remote, local, digest in entries]
        existing = []
        for i, (path, _, _) in enumerate(expected):
            parts = self._parts(path)
            if not parts:
                raise RequestError(422, 'invalid_archive_file')
            try:
                with self._dir(parts[:-1]) as parent:
                    info = os.stat(parts[-1], dir_fd=parent, follow_symlinks=False)
                if not stat.S_ISREG(info.st_mode):
                    raise RequestError(409, 'remote_name_conflict')
                existing.append(i)
            except FileNotFoundError:
                pass
        if len({path for path, _, _ in expected}) != len(entries):
            raise RequestError(409, 'remote_name_conflict')
        if existing:
            prior = [expected[i] for i in existing]
            try:
                # A cached Desktop entry alone never authorizes a resume. Check the
                # actual Drive remote or live runtime before skipping payload transfer.
                proven = self.verify_cloud(prior)
                self.wait_for_verified(prior, verified=proven)
            except RequestError as error:
                if str(error) != 'remote_file_missing':
                    raise
                existing = []  # Reconcile using exclusive, digest-checked creation.
        already = set(existing)
        remaining = [i for i in range(len(entries)) if i not in already]
        actions = ['unchanged'] * len(entries)
        if remaining:
            uploaded = self._transport([entries[i] for i in remaining])
            for i, action in zip(remaining, uploaded):
                actions[i] = action
            self.wait_for_verified([expected[i] for i in remaining])
        return actions

    def mkdir_many(self, paths):
        paths = list(dict.fromkeys(paths))
        if not paths:
            return
        plan = self._plan()
        plan['mkdir'] = [p for path in paths if (p := self._parts(path))]
        if plan['mkdir']:
            with tempfile.TemporaryDirectory(dir=self.temp) as work:
                self._execute(plan, Path(work))
        for path in paths:
            deadline = time.monotonic() + self.mirror_timeout
            while True:
                try:
                    with self._dir(self._parts(path)):
                        break
                except FileNotFoundError:
                    if time.monotonic() >= deadline:
                        raise RequestError(503, 'google_mirror_pending') from None
                    time.sleep(1)

    def request(self, op, operands, *, download_limit=16 * 1024 * 1024):
        try:
            if op == 'ls':
                start = int(operands[operands.index('--start') + 1]) if '--start' in operands else 0
                limit = int(operands[operands.index('--limit') + 1]) if '--limit' in operands else MAX_ITEMS
                return self._listing(str(operands[0]), start, limit)
            if op == 'mkdir':
                path = str(operands[0])
                self.mkdir_many([path])
                return {'status': 'ok', 'path': path}
            if op == 'upload':
                local, remote = Path(operands[0]), str(operands[1])
                with os.fdopen(os.open(local, READ_FILE), 'rb') as src:
                    sha = self._digest(src)
                actions = self.upload_batch([(remote, local, sha)])
                return {'remote_path': remote, 'action': actions[0]}
            if op == 'download':
                path, target = str(operands[0]), Path(operands[1])
                with self._file(self._parts(path)) as src:
                    size = os.fstat(src.fileno()).st_size
                    if size > download_limit:
                        raise RequestError(409, 'remote_file_changed')
                    with tempfile.NamedTemporaryFile(dir=target.parent) as dest:
                        remaining = size
                        while remaining:
                            data = src.read(min(BLOCK, remaining))
                            if not data:
                                raise RequestError(409, 'remote_file_changed')
                            dest.write(data)
                            remaining -= len(data)
                        if src.read(1):
                            raise RequestError(409, 'remote_file_changed')
                        dest.flush()
                        os.link(dest.name, target)
                return {'remote_path': path}
            raise RequestError(400, 'unsupported_google_operation')
        except FileNotFoundError:
            raise RequestError(404, 'remote_file_missing') from None
        except (NotADirectoryError, IsADirectoryError, FileExistsError):
            raise RequestError(409, 'remote_name_conflict') from None
        except OSError:
            raise RequestError(503, 'google_mirror_unavailable') from None


class GoogleRcloneVerifier:
    """Fresh metadata from an explicitly selected native Drive remote; no config secrets are read."""
    def __init__(self, binary, remote, archive_id):
        self.binary = Path(binary)
        self.remote = remote[:-1] if isinstance(remote, str) and remote.endswith(':') else remote
        if (not self.binary.is_absolute() or not isinstance(self.remote, str)
                or not re.fullmatch(r'[A-Za-z0-9_][A-Za-z0-9_. -]{0,100}', self.remote)):
            raise RequestError(400, 'invalid_google_remote')
        self.prefix = ROOT + '/我的文件夹/' + str(uuid.UUID(archive_id))

    def _json(self, args):
        # listremotes exposes type/name. Never run 'config show' or consume OAuth tokens.
        try:
            with tempfile.TemporaryFile() as result:
                proc = subprocess.run([str(self.binary), *args, '--ask-password=false'], stdin=subprocess.DEVNULL,
                                      stdout=result, stderr=subprocess.DEVNULL, timeout=90)
                if proc.returncode or result.tell() > 64 * 1024 * 1024:
                    return None
                result.seek(0)
                return json.load(result)
        except (OSError, ValueError, subprocess.TimeoutExpired):
            return None

    def __call__(self, files, directories=()):
        groups = {}
        for path, digest, size in [*files, *((path, None, None) for path in directories)]:
            if not isinstance(path, str) or not valid_components(path.split('/')):
                raise RequestError(422, 'invalid_archive_path')
            # A direct folder-stat on the library root would inspect its siblings;
            # let the VM verify that exceptional path without an extra listing.
            if path == self.prefix and digest is None:
                continue
            if not path.startswith(self.prefix + '/'):
                raise RequestError(422, 'invalid_archive_path')
            if digest is not None and (not re.fullmatch('[0-9a-f]{64}', digest) or type(size) is not int or size < 0):
                raise RequestError(422, 'invalid_archive_file')
            parent, _, leaf = path.rpartition('/')
            groups.setdefault(parent, {})[leaf] = (path, digest, size)
        if not groups:
            return set()
        config = self._json(['listremotes', '--name', self.remote, '--type', 'drive', '--exact', '--json'])
        if (not isinstance(config, list) or len(config) != 1 or not isinstance(config[0], dict)
                or config[0].get('type') != 'drive' or config[0].get('name') != self.remote):
            return set()

        def verify_group(group):
            parent, expected = group
            rows = self._json(['lsjson', self.remote + ':' + parent, '--hash', '--hash-type', 'SHA-256',
                               '--drive-skip-shortcuts', '--drive-skip-gdocs', '--no-modtime', '--retries', '1'])
            if not isinstance(rows, list):
                return set()
            by_name = {}
            relevant = {folded(name) for name in expected}
            for row in rows:
                if not isinstance(row, dict) or not isinstance(row.get('Name'), str):
                    return set()
                name = folded(row['Name'])
                if name not in relevant:
                    continue
                if name in by_name or row.get('Path') != row['Name']:
                    raise RequestError(409, 'remote_name_conflict')
                by_name[name] = row
            matched = set()
            for name, (path, digest, size) in expected.items():
                row = by_name.get(folded(name))
                if row is None:
                    # The write on DriveFS may still be propagating. A missing
                    # API row cannot authorize skipping the independent read.
                    continue
                if row['Name'] != name or type(row.get('IsDir')) is not bool or row['IsDir'] != (digest is None):
                    raise RequestError(409, 'remote_name_conflict')
                if not isinstance(row.get('ID'), str) or not re.fullmatch(r'[A-Za-z0-9_-]{1,256}',row['ID']):
                    continue
                if digest is None:
                    matched.add(path)
                    continue
                if type(row.get('Size')) is not int or row['Size'] != size:
                    raise RequestError(409, 'remote_file_changed')
                hashes = row.get('Hashes')
                if not isinstance(hashes, dict):
                    continue
                sha = next((v for k, v in hashes.items() if k.lower().replace('-', '') == 'sha256'), None)
                if not isinstance(sha, str) or not re.fullmatch('[0-9a-fA-F]{64}', sha):
                    continue
                if sha.lower() != digest:
                    raise RequestError(409, 'remote_file_changed')
                matched.add(path)
            return matched

        matched = set()
        with ThreadPoolExecutor(max_workers=WORKERS) as pool:
            for batch in pool.map(verify_group, groups.items()):
                matched.update(batch)
        return matched
