"""Exercise the batch wire format and release verification without a Drive account."""
import hashlib
import http.client
import io
import json
from pathlib import Path
import shutil
import sys
import tempfile
import threading
from types import SimpleNamespace
import unittest
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import colab_batch
import bridge
import folder_archive as writer
from folder_backend import FolderLibrary, RequestError
from folder_restore import ArchiveReader


class Storage:
    base_prefix = 'Mac Finder Archive'

    def __init__(self, directory):
        self.temp = directory
        self.archive_id = str(uuid.uuid4())
        self.mirror = directory / self.base_prefix
        self.mirror.mkdir()
        self.batches = []
        self.online = True
        self.native = False
        self.original_reads = []

    def request(self, op, args, **opts):
        name = args[1] if op == 'upload' else args[0]
        path = self.temp / name
        if op == 'upload':
            path.parent.mkdir(exist_ok=True, parents=True)
            if path.exists() and path.read_bytes() != Path(args[0]).read_bytes():
                raise RequestError(409, 'conflict')
            shutil.copyfile(args[0], path)
            return {'action': 'created', 'remote_path': name}
        if op == 'mkdir':
            path.mkdir(exist_ok=True, parents=True)
            return {'path': name}
        if not path.exists():
            raise RequestError(404, 'remote_file_missing')
        if op == 'ls':
            return [{'path': str(p.relative_to(self.temp)), 'isdir': p.is_dir(), 'size': p.stat().st_size}
                    for p in path.iterdir()]
        if op == 'download':
            if '/原件/' in name:
                self.original_reads.append(name)
            assert path.stat().st_size <= opts['download_limit']
            shutil.copyfile(path, args[1])
            return {}
        raise AssertionError(op)

    def mkdir_many(self, paths):
        for path in paths:
            self.request('mkdir', [path])

    def upload_batch(self, entries):
        paths = []
        for path, local, digest in entries:
            assert hashlib.sha256(local.read_bytes()).hexdigest() == digest
            self.request('upload', [local, path])
            paths.append(path)
        self.batches.append(paths)

    def verify_cloud(self, files, directories=()):
        if not self.online:
            raise RequestError(503, 'google_verification_unavailable')
        for path, sha, size in files:
            body = (self.temp / path).read_bytes()
            assert len(body) == size and hashlib.sha256(body).hexdigest() == sha
        assert all((self.temp / path).is_dir() for path in directories)
        return {path for path, _, _ in files} if self.native else set()


class Client:
    parallel_colab = True

    def __init__(self, lib):
        self.lib = lib
        self.body = None
        self.pause = None

    def put(self, resource, body, length, proof):
        route, key = resource.split('/')
        if route == 'draft':
            self.lib.start(key, body)
        elif route == 'batch':
            raw = b''.join(body)
            self.body = (key, proof, raw)
            self.lib.put_batch(key, proof, io.BytesIO(raw), length)
            if self.pause:
                self.pause.touch()
        elif route == 'commit':
            self.lib.commit(key, proof)
        elif route in ('origins', 'copy-origin'):
            self.lib.bind_origin(key, proof, body, verify_contents=route == 'origins')
        else:
            raise AssertionError(route)


class BatchTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.temp = Path(tmp.name)
        self.store = Storage(self.temp)
        self.lib = FolderLibrary(self.store)
        self.client = Client(self.lib)
        self.src = self.temp / '选择A'
        self.src.mkdir()
        (self.src / '文档').mkdir()
        (self.src / '文档' / '空目录').mkdir()
        (self.src / '文档' / '同名.txt').write_text('a')
        (self.src / '同名.txt').write_text('b')
        (self.src / '空白').touch()

    def archive(self, pause=None):
        with writer.open_at(self.src, writer.READ_DIR) as fd:
            snap = writer.FolderSnapshot(self.src, fd, self.store.archive_id)
            return snap.upload(self.client, relative_path=[self.src.name], keep_original=False, pause_file=pause)

    def test_pause_retry_verified_batch_single_fetch_and_offline_release(self):
        pause = self.temp / 'paused'
        self.client.pause = pause
        with self.assertRaises(writer.ArchivePaused):
            self.archive(pause)
        self.assertFalse(any((self.temp / self.lib.committed).glob('*.json')))
        pause.unlink()
        self.client.pause = None
        receipt = self.archive(pause)
        self.assertEqual([len(items) for items in self.store.batches], [3, 3])
        self.assertTrue((self.temp / self.lib.originals / self.src.name / '文档/空目录').is_dir())
        self.store.original_reads.clear()
        self.lib.recovery_info(receipt['rootID'], verify_files=True)
        self.assertEqual(len(self.store.original_reads), 3)
        self.store.native = True
        self.store.original_reads.clear()
        self.lib.recovery_info(receipt['rootID'], verify_files=True)
        self.assertEqual(self.store.original_reads, [])
        node = hashlib.sha256((self.src.name + '/文档/同名.txt').encode()).hexdigest()
        self.lib.open_file(node, self.temp / 'out')
        self.assertEqual((self.temp / 'out').read_text(), 'a')
        self.assertEqual(len(self.store.original_reads), 1)
        self.store.online = False
        with self.assertRaisesRegex(RequestError, 'verification_unavailable'):
            self.lib.recovery_info(receipt['rootID'], file_ids=[node])

    def test_bad_frames_do_not_write_even_first_file(self):
        self.archive()
        key, proof, frame = self.client.body
        before = len(self.store.batches)
        header, entry = colab_batch.HEADER, colab_batch.ENTRY
        first, size = entry.unpack_from(frame, header.size)
        repeated = (header.pack(colab_batch.MAGIC, 2) +
                    (frame[header.size:header.size + entry.size + size]) * 2)
        for raw in (b'bad', repeated, frame + b'x', frame[:-1], b'FAKE' + frame[4:]):
            with self.assertRaises(RequestError):
                self.lib.put_batch(key, proof, io.BytesIO(raw), len(raw))
        with self.assertRaisesRegex(RequestError, 'stale_archive_draft'):
            self.lib.put_batch('0' * 64, proof, io.BytesIO(frame), len(frame))
        self.assertEqual(len(self.store.batches), before)

    def test_batch_bounds_and_default_route(self):
        files = [(str(i), {'size': s}) for i, s in enumerate([0]*67+[colab_batch.MAX_DATA+1, 2])]
        self.assertEqual([len(group) for group in colab_batch.groups(files)], [64, 3, 1, 1])
        pair = {'port': 1, 'archiveID': self.store.archive_id, 'token': '0'*64}
        self.assertFalse(writer.BridgeClient(pair).parallel_colab)
        self.assertTrue(writer.BridgeClient(dict(pair, provider='googleDrive')).parallel_colab)

    def test_local_bridge_archive_reader_and_writer_scope(self):
        private = self.temp / 'private'
        private.mkdir(mode=0o700)
        args = SimpleNamespace(pairing=private / 'pairing.json', reuse_pairing=True,
                               google_mirror=self.store.mirror, ready_file=None)
        server = bridge.start_bridge(self.store, self.store.archive_id, args)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            pair = writer.read_pairing(args.pairing)
            writer.archive_folder(self.src, pair)
            self.assertEqual(pair['provider'], 'googleDrive')
            self.assertEqual(pair['googleMirror'], str(self.store.mirror.resolve()))
            self.assertEqual([len(group) for group in self.store.batches], [3])
            manifest = json.loads(ArchiveReader(pair).metadata('manifest.json'))
            self.assertEqual(len(manifest['items']), 6)
            root = hashlib.sha256(self.src.name.encode()).hexdigest()
            conn = http.client.HTTPConnection('127.0.0.1', pair['port'], timeout=5)
            try:
                conn.request('PUT', '/v2/batch/' + root, body=b'',
                             headers={'Authorization': 'Bearer ' + bridge.read_token(pair['token'])})
                response = conn.getresponse()
                self.assertEqual((response.status, response.read()), (403, b'read_only'))
            finally:
                conn.close()
        finally:
            server.shutdown()
            server.server_close()
            thread.join()
        with self.assertRaisesRegex(ValueError, '已配对到另一个网盘'):
            bridge.start_bridge(SimpleNamespace(), self.store.archive_id, args)


if __name__ == '__main__':
    unittest.main()
