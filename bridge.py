"""Private loopback transport for Finder archives."""
import argparse
from collections import OrderedDict
import fcntl
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import secrets
import signal
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import bdpan_queue
import colab_batch
from folder_backend import FolderLibrary, MAX_CATALOG, MAX_ORIGIN, RequestError, origin_bytes, unique_keys


MAX_BODY = 1024 * 1024
CLI_SIZE = 17996720
CLI_DIGEST = "470092e8eeae2cf232348c28b2e4da043510d7134fa41b6fdf521ab6d0917a8f"


def digest(data):
    return hashlib.sha256(data).hexdigest()


def read_token(token):
    return digest(("read:" + token).encode("utf-8"))


class Baidu:
    def __init__(self, binary, private_dir, archive_id):
        self.archive_id = str(uuid.UUID(archive_id))
        self.temp = private_dir
        self.queue = bdpan_queue.queue_directory()
        original = Path(binary).resolve(strict=True)
        if not original.is_file() or original.stat().st_size != CLI_SIZE:
            raise ValueError("需要与已验证版本一致的 Intel bdpan 3.9.0。")
        data = original.read_bytes()
        if digest(data) != CLI_DIGEST:
            raise ValueError("bdpan 3.9.0 的 SHA-256 校验失败。")
        self.binary = private_dir / "bdpan"
        self.binary.write_bytes(data)
        self.binary.chmod(0o700)
        self.session = str(int(time.time())) + "-" + archive_id[:6]

    def request(self, op, operands, *, download_limit=MAX_BODY):
        try:
            return self._request_with_retries(op, operands, download_limit)
        except RequestError as error:
            error.operation = op
            error.remote = str(operands[1] if op == "upload" else operands[0])
            raise

    def _request_with_retries(self, op, operands, download_limit):
        if op not in ("ls", "download"):
            return self._request_once(op, operands, download_limit=download_limit)
        delays = (1.0, 3.0, 8.0)
        for attempt in range(len(delays) + 1):
            try:
                if op == "ls":
                    return self._request_once(op, operands, download_limit=download_limit)
                # A failed CLI invocation may leave a partial output. Every
                # attempt gets its own private filename. Publish only a complete
                # successful result, without replacing anything at the destination.
                target = Path(operands[1])
                if os.path.lexists(target):
                    raise RequestError(409, "local_destination_exists")
                with tempfile.TemporaryDirectory(dir=self.temp) as scratch:
                    fresh = Path(scratch) / "download"
                    receipt = self._request_once(op, [operands[0], fresh], download_limit=download_limit)
                    info = fresh.lstat()
                    if not stat.S_ISREG(info.st_mode) or info.st_size > download_limit:
                        raise RequestError(409, "remote_file_changed")
                    os.link(fresh, target, follow_symlinks=False)
                    return receipt
            except RequestError as error:
                if str(error) != "bdpan_failure_20013" or attempt == len(delays):
                    raise
                time.sleep(delays[attempt])

    def _request_once(self, op, operands, *, download_limit):
        args = [str(self.binary), op, *map(str, operands), "--json", "--no-check-update",
                "--auth-flow", "cli", "--skill-name", "baidu-drive", "--skill-version", "v1.7.8",
                "--agentname", "mac-archive-lab", "--session-id", self.session,
                "--session-input", "在访达归档或读取所选文件夹"]
        limit = max(4096, download_limit)
        # Apply the bound in a small exec wrapper, not in a post-fork Python
        # callback in the threaded HTTP server. The CLI inherits its limit.
        if op == "download":
            wrapper = ("import os,resource,sys; n=int(sys.argv[1]); "
                       "resource.setrlimit(resource.RLIMIT_FSIZE,(n,n)); os.execv(sys.argv[2],sys.argv[2:])")
            args = [sys.executable, "-I", "-c", wrapper, str(limit), *args]
        expected_size = Path(operands[0]).stat().st_size if op == "upload" else download_limit
        timeout = min(86400, max(180, 120 + expected_size // 65536))
        try:
            with tempfile.TemporaryFile(dir=self.temp) as capture:
                # Queue waiting precedes the vendor's execution timeout. The
                # inheritable descriptor also keeps the ticket live if the GUI
                # or bridge exits while its child is still transferring.
                try:
                    ticket = bdpan_queue.acquire(self.queue)
                except (OSError, ValueError) as error:
                    raise RequestError(503, "bdpan_queue_unavailable") from error
                try:
                    result = subprocess.run(args, stdin=subprocess.DEVNULL, stdout=capture,
                                            stderr=subprocess.DEVNULL, timeout=timeout, pass_fds=(ticket,))
                finally:
                    os.close(ticket)
                if op == "ls":
                    capture.seek(0)
                    raw = capture.read(64 * 1024 * 1024 + 1)
                    if len(raw) > 64 * 1024 * 1024:
                        raise RequestError(413, "directory_listing_too_large")
                else:
                    capture.seek(max(0, capture.tell() - 262144))
                    raw = capture.read(262144)
        except subprocess.TimeoutExpired:
            raise RequestError(504, "bdpan_timeout") from None
        try:
            response = json.loads(raw)
        except (ValueError, RecursionError):
            start = re.search(rb'\{\s*"code"\s*:', raw)
            try:
                response = json.loads(raw[start.start():]) if start else None
            except (ValueError, RecursionError):
                response = None
        # bdpan 3.9.0 returns bare arrays from ls and a bare status/path from
        # mkdir. Transfers use a code/data envelope even when the process exits 0.
        if op == "ls" and not result.returncode and isinstance(response, list):
            return response
        if (op == "mkdir" and not result.returncode and isinstance(response, dict)
                and response.get("status") == "ok" and "code" not in response):
            return response
        if not isinstance(response, dict):
            raise RequestError(502, "invalid_bdpan_reply")
        payload = response.get("data")
        if isinstance(payload, dict) and payload.get("status") in ("confirmation_required", "authorization_required"):
            raise RequestError(503, "bdpan_authorization_required")
        if (result.returncode or type(response.get("code")) is not int or response["code"] != 0
                or not isinstance(payload, dict)):
            reason = str(response.get("error", ""))
            number = re.search(r"(?:\berrno\s*[=:]|错误码[：:]?)\s*(-?\d{1,10})\b", reason, re.I)
            code = number.group(1) if number else ""
            if op in ("download", "ls"):
                # bdpan emits error -9 for a missing parent, but a different
                # response when the parent exists and the named file is absent.
                missing = re.fullmatch(r"文件不存在[：:]\s*(.+)", reason.strip())
                target = str(operands[0])
                spellings = (target, "/apps/bdpan/" + target, "我的应用数据/bdpan/" + target)
                if code in ("-9", "31066") or (missing and missing.group(1) in spellings):
                    raise RequestError(404, "remote_file_missing")
            error = RequestError(502, "bdpan_failure" + ("_" + code if code else ""))
            if "初始化" in reason and "根目录" in reason:
                error.detail = "baidu_root_initialization"
            elif op == "upload" and code == "20013":
                stages = (
                    ("baidu_upload_precreate", r"scene: precreate:|upload precreate:"),
                    ("baidu_upload_slice", r"scene: slice upload part [0-9]+:|upload slice:"),
                    ("baidu_upload_create", r"scene: create file:|upload create:"),
                )
                for detail, marker in stages:
                    if re.search(r"(?:^|:\s*)(?:" + marker + r")", reason):
                        error.detail = detail
                        break
            raise error
        return payload

class Handler(BaseHTTPRequestHandler):
    server_version = "MacArchiveLab"
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass  # Never log request headers, URLs supplied by callers, or Baidu replies.

    def setup(self):
        super().setup()
        self.connection.settimeout(15)

    def check_host(self):
        if self.headers.get_all("Host") != ["127.0.0.1:" + str(self.server.server_port)] or "Origin" in self.headers:
            raise RequestError(403, "local_requests_only")

    def authorize(self, writing):
        authorization = self.headers.get_all("Authorization", [])
        if len(authorization) != 1:
            raise RequestError(401, "pairing_required")
        supplied = authorization[0].encode("latin-1")
        if supplied.startswith(b"HMAC "):
            signed = re.fullmatch(rb"HMAC ([0-9a-f]{64}):([0-9a-f]{64})", supplied)
            if (writing or not signed or
                    not re.fullmatch(r"/v2/(manifest\.json|origins\.json|(?:files|trees|origins|verified|restore-info)/[0-9a-f]{64})", self.path)):
                raise RequestError(403, "invalid_read_scope")
            nonce, signature = signed.groups()
            if not self.server.accept_read(nonce, signature, self.path):
                raise RequestError(401, "invalid_read_proof")
            return
        if not hmac.compare_digest(supplied, self.server.authorization):
            read_authorization = getattr(self.server, "read_authorization", None)
            if read_authorization is None or not hmac.compare_digest(supplied, read_authorization):
                raise RequestError(401, "pairing_required")
            if writing:
                raise RequestError(403, "read_only")

    def send_payload(self, status, body=b"", content_type="text/plain", keep=False, read_nonce=None,
                     item_id=None, error_detail=None):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        if read_nonce is not None:
            self.send_header("X-Archive-Read-Nonce", read_nonce)
        if item_id is not None:
            self.send_header("X-Archive-Item-ID", item_id)
        if error_detail is not None:
            self.send_header("X-Archive-Error-Detail", error_detail)
        if not keep:
            self.send_header("Connection", "close")
            self.close_connection = True
        self.end_headers()
        self.wfile.write(body)

    def handle_v2(self, writing):
        self.check_host()
        challenge = re.fullmatch(r"/v2/proof/([0-9a-f]{64})", self.path)
        if challenge and not writing:
            key = self.server.read_authorization[len(b"Bearer "):]
            response = hmac.new(key, challenge.group(1).encode("ascii"), hashlib.sha256).hexdigest().encode()
            self.send_payload(200, response, keep=True, read_nonce=self.server.issue_read_nonce())
            return
        self.authorize(writing)
        endpoint = re.fullmatch(r"/v2/(draft|files|batch|commit|origins|copy-origin|trees|verified|restore-info)/([0-9a-f]{64})", self.path)
        library = self.server.folders if writing else self.server.reader
        if not writing:
            subset = re.fullmatch(r"/v2/verified-files/([0-9a-f]{64})/([0-9a-f]{64}(?:,[0-9a-f]{64}){0,127})", self.path)
            if subset:
                root, keys = subset.groups()
                file_ids = keys.split(",")
                if len(set(file_ids)) != len(file_ids):
                    raise RequestError(422, "invalid_archive_file")
                with self.server.reader_lock:
                    self.send_payload(200, origin_bytes(library.recovery_info(root, file_ids=file_ids)), "application/json")
                return
        if not writing and self.path == "/v2/manifest.json":
            with self.server.reader_lock:
                self.send_payload(200, library.catalog(), "application/json")
            print("GET v2/manifest.json", flush=True)
            return
        if not writing and self.path == "/v2/origins.json":
            with self.server.reader_lock:
                self.send_payload(200, library.list_origins(), "application/json")
            return
        if not endpoint:
            raise RequestError(404, "unknown_resource")
        route, key = endpoint.groups()
        if not writing:
            if route in ("origins", "trees", "verified", "restore-info"):
                with self.server.reader_lock:
                    if route == "trees":
                        raw = library.recovery_catalog(key)
                    elif route == "origins":
                        raw = origin_bytes(library.origin(key))
                    else:
                        raw = origin_bytes(library.recovery_info(key, verify_files=route == "verified"))
                    self.send_payload(200, raw, "application/json")
                return
            if route != "files":
                raise RequestError(405, "unsupported_method")
            with tempfile.TemporaryDirectory(dir=self.server.backend.temp) as temp:
                file = Path(temp) / "verified"
                with self.server.reader_lock:
                    size = library.open_file(key, file)
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(size))
                self.send_header("Cache-Control", "no-store")
                self.send_header("Connection", "close")
                self.close_connection = True
                self.end_headers()
                with file.open("rb") as content:
                    shutil.copyfileobj(content, self.wfile, length=1024 * 1024)
            print("GET v2/files/" + key, flush=True)
            return
        if route in ("trees", "verified", "restore-info"):
            raise RequestError(405, "unsupported_method")
        lengths = self.headers.get_all("Content-Length", [])
        if ("Transfer-Encoding" in self.headers or len(lengths) != 1
                or not re.fullmatch("[0-9]{1,19}", lengths[0])):
            raise RequestError(411, "length_required")
        length = int(lengths[0])
        with self.server.io_lock:
            if route == "draft":
                if not 0 < length <= MAX_CATALOG:
                    raise RequestError(413, "catalog_too_large")
                data = self.rfile.read(length)
                if len(data) != length:
                    raise RequestError(400, "short_request")
                library.start(key, data)
            else:
                header = self.headers.get_all("X-Archive-Draft", [])
                if len(header) != 1 or not re.fullmatch(r"[0-9a-f]{64}", header[0]):
                    raise RequestError(409, "stale_archive_draft")
                if route == "batch":
                    if not colab_batch.HEADER.size < length <= colab_batch.MAX_REQUEST:
                        raise RequestError(413, "invalid_batch_length")
                    library.put_batch(key, header[0], self.rfile, length)
                elif route == "commit":
                    if length:
                        raise RequestError(400, "unexpected_body")
                    library.commit(key, header[0])
                elif route in ("origins", "copy-origin"):
                    if not 0 < length <= MAX_ORIGIN:
                        raise RequestError(413, "origin_too_large")
                    data = self.rfile.read(length)
                    if len(data) != length:
                        raise RequestError(400, "short_request")
                    library.bind_origin(key, header[0], data, verify_contents=route == "origins")
                else:
                    library.put_file(key, header[0], self.rfile, length)
        self.send_payload(204)
        print("PUT v2/" + route + "/" + key, flush=True)

    def handle_transfer(self, writing):
        try:
            if not self.path.startswith("/v2/"):
                raise RequestError(404, "unknown_resource")
            self.handle_v2(writing)
            return
        except RequestError as exc:
            status, body, content_type = exc.status, str(exc).encode(), "text/plain"
            vendor = re.fullmatch(r"bdpan_failure_(-?\d{1,10})", str(exc))
            endpoint = re.fullmatch(r"/v2/(draft|files|batch|commit|origins|copy-origin|trees|verified|restore-info)/[0-9a-f]{64}|/v2/(?:manifest|origins)\.json", self.path)
            if vendor and endpoint and exc.operation in ("ls", "download", "mkdir", "upload"):
                stage = endpoint.group(1) or "catalog"
                reason = "bdpan_" + ("origins" if stage == "copy-origin" else stage) + "_" + exc.operation + "_" + vendor.group(1)
                # Never expose the remote path or provider reply. The sender
                # can resolve this ID against its own selection on this Mac.
                prefix = self.server.folders.originals + "/"
                item_id = None
                if exc.remote and exc.remote.startswith(prefix):
                    item_id = digest(exc.remote[len(prefix):].encode("utf-8"))
                print("ERROR", reason, exc.detail or "", flush=True)
                self.send_payload(status, reason.encode(), item_id=item_id, error_detail=exc.detail)
                return
        except (OSError, ValueError):
            status, body, content_type = 500, b"bridge_io_error", "text/plain"
        self.send_payload(status, body, content_type)

    def do_GET(self):
        self.handle_transfer(False)

    def do_PUT(self):
        self.handle_transfer(True)


class Bridge(ThreadingHTTPServer):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.io_lock = threading.Lock()
        self.reader_lock = threading.Lock()
        self.read_lock = threading.Lock()
        self.read_nonces = OrderedDict()

    def issue_read_nonce(self):
        now = time.monotonic()
        nonce = secrets.token_hex(32)
        with self.read_lock:
            while self.read_nonces:
                oldest = next(iter(self.read_nonces.values()))
                if oldest > now and len(self.read_nonces) < 512:
                    break
                self.read_nonces.popitem(last=False)
            self.read_nonces[nonce.encode("ascii")] = now + 30
        return nonce

    def accept_read(self, nonce, signature, path):
        secret = self.read_authorization[len(b"Bearer "):]
        expected = hmac.new(secret, nonce + b" " + path.encode("ascii"), hashlib.sha256).hexdigest().encode()
        if not hmac.compare_digest(signature, expected):
            return False
        with self.read_lock:
            expiry = self.read_nonces.pop(nonce, 0)
        return expiry > time.monotonic()

    def handle_error(self, request, client_address):
        pass  # A disconnected local client should not disclose request contents.


def stable_pair(path, archive_id):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return None
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(fd)
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
                or stat.S_IMODE(info.st_mode) != 0o600 or info.st_nlink != 1 or info.st_size > 4096):
            raise ValueError("已有配对文件权限不正确。")
        value = json.load(stream, object_pairs_hook=unique_keys)
    if (not isinstance(value, dict) or value.get("archiveID") != archive_id
            or type(value.get("port")) is not int or not 1 <= value["port"] <= 65535
            or not isinstance(value.get("token"), str) or not re.fullmatch(r"[0-9a-f]{64}", value["token"])):
        raise ValueError("已有配对文件的归档库或端口无效。")
    return value


def publish_private(path, data):
    # Publish atomically without overwriting a pairing or an existing run's marker.
    with tempfile.NamedTemporaryFile(dir=path.parent) as temp:
        temp.write(data)
        temp.flush()
        os.fsync(temp.fileno())
        os.link(temp.name, path)


def start_bridge(backend, archive_id, args):
    directory = os.open(args.pairing.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    server = None
    try:
        old = None
        if args.reuse_pairing:
            mode = os.fstat(directory)
            if mode.st_uid != os.getuid() or stat.S_IMODE(mode.st_mode) != 0o700:
                raise ValueError("持久配对目录需要由当前用户拥有且权限为 0700。")
            fcntl.flock(directory, fcntl.LOCK_EX)
            old = stable_pair(args.pairing, archive_id)
        provider = "googleDrive" if hasattr(backend, "upload_batch") else "baidu"
        if old and old.get("provider", "baidu") != provider:
            raise ValueError("此归档库已配对到另一个网盘，请为新网盘使用独立归档库。")
        server = Bridge(("127.0.0.1", old["port"] if old else 0), Handler)
        pair = old or {"port": server.server_port, "archiveID": archive_id, "token": secrets.token_hex(32)}
        if provider == "googleDrive":
            mirror = str(args.google_mirror.resolve())
            if old and old.get("googleMirror") != mirror:
                raise ValueError("本机配对使用另一处 Google Drive 镜像，请核对所选帐号和目录。")
            pair.update(provider=provider, googleMirror=mirror)
        server.backend = backend
        proof_args = {}
        if args.reuse_pairing:
            proof_args = {"proof_directory": args.pairing.parent / "readback-proofs-v1",
                          "proof_key": bytes.fromhex(pair["token"])}
        server.folders = FolderLibrary(backend, **proof_args)
        # Only published, immutable catalogs are visible here. A file opened
        # in Finder can join the CLI queue between individual commit checks.
        server.reader = FolderLibrary(backend, **proof_args)
        server.archive_id = archive_id
        server.authorization = ("Bearer " + pair["token"]).encode("ascii")
        server.read_authorization = ("Bearer " + read_token(pair["token"])).encode("ascii")
        if not old:
            publish_private(args.pairing, json.dumps(pair).encode("utf-8"))
        if args.ready_file:
            publish_private(args.ready_file, b"ready\n")
        return server
    except BaseException:
        if server is not None:
            server.server_close()
        raise
    finally:
        os.close(directory)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    providers = parser.add_mutually_exclusive_group(required=True)
    providers.add_argument("--bdpan", type=Path)
    providers.add_argument("--colab", type=Path)
    parser.add_argument("--colab-session")
    parser.add_argument("--colab-config", type=Path)
    parser.add_argument("--google-mirror", type=Path)
    parser.add_argument("--google-rclone", type=Path)
    parser.add_argument("--google-remote")
    parser.add_argument("--pairing", required=True, type=Path, help="新的本机配对文件")
    parser.add_argument("--reuse-pairing", action="store_true", help="复用此库的本机私有配对与端口")
    parser.add_argument("--ready-file", type=Path, help="本次启动后新建的就绪标记")
    parser.add_argument("--archive-id", type=uuid.UUID, help="在另一台 Mac 取回时复用同一归档 ID")
    args = parser.parse_args()
    if args.colab and (not args.colab_session or not args.google_mirror):
        parser.error("--colab 需要 --colab-session 和 --google-mirror。")
    if bool(args.google_rclone) != bool(args.google_remote):
        parser.error("--google-rclone 和 --google-remote 需要一起指定。")
    if args.bdpan and any((args.colab_session, args.colab_config, args.google_mirror, args.google_rclone, args.google_remote)):
        parser.error("Google Drive 连接参数只能与 --colab 一起使用。")
    archive_id = str(args.archive_id or uuid.uuid4())
    with tempfile.TemporaryDirectory(prefix="mac-archive-bridge-") as temp:
        if args.colab:
            from google_colab import GoogleColab
            backend = GoogleColab(args.colab, Path(temp), archive_id, args.colab_session,
                                  args.google_mirror, config=args.colab_config)
            if args.google_rclone:
                from google_colab import GoogleRcloneVerifier
                backend.native_verifier = GoogleRcloneVerifier(args.google_rclone, args.google_remote, archive_id)
        else:
            backend = Baidu(args.bdpan, Path(temp), archive_id)
        with start_bridge(backend, archive_id, args) as server:
            print("ready", archive_id, flush=True)
            server.serve_forever()


if __name__ == "__main__":
    # Let context managers remove the temporary verified executable on service stop.
    def stop_service(_signum, _frame):
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, stop_service)
    try:
        main()
    except KeyboardInterrupt:
        pass
    except (OSError, ValueError, RequestError) as exc:
        sys.exit("启动失败：" + str(exc))
