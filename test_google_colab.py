"""Exercise the real worker and CLI protocol against independent private fixtures."""
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch
import uuid

import google_colab as g
from folder_backend import RequestError


class SimulatedColab(g.GoogleColab):
    def _validate_mirror(self):
        pass

    def _cli(self, args, *, timeout):
        if not self.running:
            raise RequestError(503, 'colab_session_unavailable')
        self.assertion(args[1:3] == ['-s', self.session])
        if args[0] == 'upload':
            self.assertion(args[4].startswith('content/mfa-'))
            with self.lock:
                self.active += 1
                self.peak = max(self.peak, self.active)
            try:
                if args[4].endswith('.zip'):
                    time.sleep(0.02)
                    self.payload_sizes.append(Path(args[3]).stat().st_size)
                elif args[4].endswith('.json'):
                    self.manifest_uploads += 1
                shutil.copyfile(args[3], self.scratch / args[4].split('/')[1])
            finally:
                with self.lock:
                    self.active -= 1
            return b'uploaded'
        self.assertion(args[0] == 'exec' and '-f' in args)
        self.jobs += 1
        script = Path(args[-1]).read_text().replace("not os.path.ismount('/content/drive')", 'False')
        script = script.replace("'/content/drive/MyDrive/Mac Finder Archive'", repr(str(self.cloud)))
        script = script.replace("'/content'", repr(str(self.scratch)))
        proc = subprocess.run([sys.executable, '-B', '-c', script], capture_output=True, check=True)
        if self.propagate:
            shutil.copytree(self.cloud, self.mirror, dirs_exist_ok=True)
        return proc.stdout


class GoogleTest(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        root = Path(self.scratch.name)
        archive_id = str(uuid.uuid4())
        self.root, self.prefix = root, g.ROOT + '/我的文件夹/' + archive_id
        self.google = SimulatedColab(root / 'colab', root, archive_id, 'archive-test', root / 'Mirror')
        for field in ('cloud','scratch'):
            setattr(self.google, field, root / field)
            getattr(self.google, field).mkdir()
        self.google.mirror.mkdir()
        self.google.running = self.google.propagate = True
        self.google.active = self.google.peak = self.google.jobs = 0
        self.google.manifest_uploads = 0
        self.google.lock = threading.Lock()
        self.google.payload_sizes = []
        self.google.assertion = self.assertTrue
        self.google.mirror_timeout = 0

    def entry(self, name, data, filename=None):
        local = self.root / (filename or uuid.uuid4().hex)
        local.write_bytes(data)
        return self.prefix + '/' + name, local, hashlib.sha256(data).hexdigest()

    def test_small_plans_use_one_exec_and_large_plans_use_upload(self):
        directory = self.prefix + "/原件/O'Brien 的文件夹"
        self.google.mkdir_many([directory])
        self.assertEqual((self.google.jobs, self.google.manifest_uploads), (1, 0))
        self.google.verify_cloud([], [directory])
        self.assertEqual((self.google.jobs, self.google.manifest_uploads), (2, 0))
        with patch.object(g, 'INLINE_PLAN_BYTES', 1):
            self.google.verify_cloud([], [directory])
        self.assertEqual((self.google.jobs, self.google.manifest_uploads), (3, 1))
        self.assertFalse(list(self.google.scratch.iterdir()))
        plan = self.google._plan()
        occupied = self.google.scratch / ('mfa-' + plan['job'] + '.json')
        occupied.write_bytes(b'pre-existing VM content')
        with self.assertRaisesRegex(RequestError, 'colab_write_unconfirmed'):
            self.google._execute(plan, self.root)
        self.assertEqual(occupied.read_bytes(), b'pre-existing VM content')

    def test_parallel_named_folder_and_idle_session_reads(self):
        entries = [self.entry(f'原件/{i}/同名 ☁.txt', bytes([i])*700) for i in range(8)]
        entries.append(self.entry('原件/空文件', b''))
        self.google.mkdir_many([self.prefix + '/原件/空文件夹'])
        self.assertEqual(self.google.upload_batch(entries), ['created'] * len(entries))
        self.assertGreaterEqual(self.google.peak, 2)
        payloads = len(self.google.payload_sizes)
        self.assertEqual(self.google.upload_batch(entries), ['unchanged'] * len(entries))
        self.assertEqual(len(self.google.payload_sizes), payloads)
        self.assertFalse(list(self.google.scratch.iterdir()))
        self.assertFalse(list(self.google.cloud.glob('.mfa-*')))
        expected = [(p, sha, f.stat().st_size) for p, f, sha in entries]
        self.assertEqual(self.google.verify_cloud(expected, [self.prefix + '/原件/空文件夹']), set())
        self.google.running = False
        listings = self.google.request('ls', [self.prefix + '/原件','--start','0','--limit','100'])
        self.assertEqual(len(listings), 10)
        self.assertFalse(any('fsid' in r or 'md5' in r for r in listings))
        chosen = entries[4]
        out = self.root / 'read-one'
        self.google.request('download', [chosen[0],out], download_limit=700)
        self.assertEqual(out.read_bytes(), chosen[1].read_bytes())
        with self.assertRaisesRegex(RequestError, 'colab_session_unavailable'):
            self.google.verify_cloud(expected)

    def test_over_64m_split_and_exact_readback(self):
        data = bytes(range(251)) * ((65 * 1024 * 1024) // 251 + 1)
        item = self.entry('原件/大文件', data)
        self.google.upload_batch([item])
        self.assertGreater(len(self.google.payload_sizes), 4)
        self.assertLessEqual(max(self.google.payload_sizes), g.SHARD + 1024)
        self.assertGreaterEqual(self.google.peak, 2)
        self.assertEqual((self.google.cloud / item[0][len(g.ROOT)+1:]).stat().st_size,len(data))

    def test_conflict_and_unpropagated_content_cannot_authorize(self):
        item = self.entry('原件/合同.txt', b'original')
        self.google.upload_batch([item])
        with self.assertRaisesRegex(RequestError, 'remote_name_conflict'):
            self.google.upload_batch([self.entry('原件/合同.txt', b'changed')])
        self.assertEqual((self.google.cloud / item[0][len(g.ROOT)+1:]).read_bytes(), b'original')
        self.google.propagate = False
        with self.assertRaisesRegex(RequestError,'google_mirror_pending'):
            self.google.upload_batch([self.entry('原件/新文件', b'new')])
        # A stale cached Desktop file is insufficient when the authoritative
        # runtime is reachable and says its stored content has been replaced.
        (self.google.cloud / item[0][len(g.ROOT)+1:]).write_bytes(b'replaced')
        with self.assertRaisesRegex(RequestError, 'remote_name_conflict'):
            self.google.verify_cloud([(item[0],item[2],8)])

    def test_never_follow_remote_link_or_escape_library(self):
        self.google.mkdir_many([self.prefix+'/原件'])
        outside = self.root/'outside'
        outside.mkdir()
        (self.google.cloud / '我的文件夹' / self.google.archive_id / '原件' / 'link').symlink_to(outside)
        with self.assertRaises(RequestError):
            self.google.upload_batch([self.entry('原件/link/secret.txt',b'no')])
        self.assertFalse(list(outside.iterdir()))
        for path in (g.ROOT + '/../x', g.ROOT + '/其他目录/x',self.prefix + '/a//b'):
            with self.assertRaisesRegex(RequestError, 'invalid_archive_path'):
                self.google.request('download',[path,self.root/'never'])
        with self.assertRaisesRegex(RequestError,'invalid_google_mirror'):
            g.GoogleColab('/x/bin/colab',self.root,self.google.archive_id,'s',self.root/'unknown')

    def test_official_hash_is_typed_unique_and_limited_to_one_library(self):
        row = self.entry('原件/报告.txt',b'body')
        path, _, sha = row
        verifier = g.GoogleRcloneVerifier('/bin/rclone', 'test-drive:', self.google.archive_id)
        args = []
        listing = [{'Name':'报告.txt','Path':'报告.txt','ID':'abc123','IsDir':False,
                    'Size':4,'Hashes':{'SHA-256':sha}}]
        def response(command):
            args.append(command)
            if command[0]=='listremotes':
                return [{'name':'test-drive','type':'drive'}]
            self.assertEqual(command[1], 'test-drive:'+self.prefix+'/原件')
            return listing
        with patch.object(verifier, '_json', side_effect=response):
            self.assertEqual(verifier([(path,sha,4)]),{path})
            listing[0]['Hashes']={}
            self.assertEqual(verifier([(path,sha,4)]),set())
            listing[0]['Hashes']={'SHA-256':'1'*64}
            with self.assertRaisesRegex(RequestError,'remote_file_changed'):
                verifier([(path,sha,4)])
            listing.append(dict(listing[0]))
            with self.assertRaisesRegex(RequestError,'remote_name_conflict'):
                verifier([(path,sha,4)])
            before=len(args)
            with self.assertRaisesRegex(RequestError,'invalid_archive_path'):
                verifier([(g.ROOT+'/别的项目/报告.txt',sha,4)])
            self.assertEqual(len(args),before)
        with patch.object(verifier, '_json', return_value=[{'name':'test-drive','type':'local'}]) as check:
            self.assertEqual(verifier([(path,sha,4)]), set())
            self.assertEqual(check.call_count,1)

    def test_native_hash_avoids_local_body_pass_and_verify_only_falls_back_selectively(self):
        item = self.entry('原件/normal',b'body')
        self.google.upload_batch([item])
        self.google.native_verifier=lambda files,directories: {p for p,_,_ in files}
        self.google.running=False
        with patch.object(self.google, '_file', side_effect=AssertionError('must not read content')):
            self.google.wait_for_verified([(item[0],item[2],4)])
            self.assertEqual(self.google.verify_cloud([(item[0],item[2],4)]),{item[0]})
        self.google.native_verifier=lambda files,directories: set()
        with self.assertRaisesRegex(RequestError,'colab_session_unavailable'):
            self.google.verify_cloud([(item[0],item[2],4)])


if __name__ == '__main__':
    unittest.main()
