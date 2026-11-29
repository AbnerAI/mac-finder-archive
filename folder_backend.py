"""Immutable, human-readable folder archives within one Baidu application library."""
import hashlib
import json
from pathlib import Path
import re
import tempfile
import time
import unicodedata

import colab_batch
import file_metadata
from cloud_proofs import ReadbackProofs, observation
from link_targets import validate_links


MAX_CATALOG = 16 * 1024 * 1024
MAX_ORIGIN = 16 * 1024
MAX_ITEMS = 50000
LIST_PAGE = 1000
BLOCK = 1024 * 1024
EMPTY_SHA256 = hashlib.sha256(b"").hexdigest()
HEX = re.compile(r"[0-9a-f]{64}\Z")


class RequestError(Exception):
    def __init__(self, status, reason):
        super().__init__(reason)
        self.status = status
        self.operation = None
        self.remote = None
        self.detail = None

    @property
    def uncertain_write(self):
        return str(self) in ("bdpan_failure_20013", "bdpan_timeout", "invalid_bdpan_reply")


def unique_keys(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate key")
        result[key] = value
    return result


def fingerprint(value):
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def folded(name):
    return unicodedata.normalize("NFC", name).casefold()


def canonical(items, archive_id, relative_path=None, source_root_name=None, source_root_subpath=None):
    value = {"version": 2, "archiveID": archive_id, "items": sorted(items, key=lambda r: r["id"])}
    if relative_path is not None:
        value.update(version=3, relativePath=list(relative_path), sourceRootName=source_root_name)
        if source_root_subpath:
            value["sourceRootSubpath"] = list(source_root_subpath)
    raw = json.dumps(value, sort_keys=True, ensure_ascii=False, separators=(",", ":")).encode()
    if len(raw) > MAX_CATALOG or len(value["items"]) > MAX_ITEMS:
        raise RequestError(413, "catalog_too_large")
    return raw


def valid_name(name):
    return (isinstance(name, str) and 0 < len(name.encode()) <= 255
            and name not in (".", "..") and not name.endswith((" ", "."))
            and not any(c in '/\\:*?"<>|' or unicodedata.category(c) in ("Cc", "Cs") for c in name))


def valid_components(parts):
    return (isinstance(parts, list) and 1 <= len(parts) <= 128 and
            all(valid_name(part) for part in parts) and
            len("/".join(parts).encode()) <= 2048)


def origin_bytes(record):
    return json.dumps(record, sort_keys=True, ensure_ascii=False, separators=(",", ":")).encode()


def parse_origin(raw, archive_id, root_id, root_name, catalog_hash=None):
    if len(raw) > MAX_ORIGIN:
        raise RequestError(413, "origin_too_large")
    try:
        doc = json.loads(raw.decode("utf-8"), object_pairs_hook=unique_keys)
        if not isinstance(doc, dict):
            raise ValueError("origin must be an object")
        if catalog_hash is not None and doc.pop("catalogSHA256", None) != catalog_hash:
            raise RequestError(409, "origin_catalog_changed")
        if (type(doc.get("version")) is not int or doc["version"] not in (1, 2)
                or doc["archiveID"] != archive_id or doc["rootID"] != root_id):
            raise ValueError("invalid origin envelope")
        fields = {"version", "archiveID", "rootID", "relativePath"}
        if doc["version"] == 2:
            fields.add("sourceRootName")
            if not valid_name(doc.get("sourceRootName")):
                raise ValueError("invalid source root")
            if "sourceRootSubpath" in doc:
                fields.add("sourceRootSubpath")
                if not valid_components(doc["sourceRootSubpath"]):
                    raise ValueError("invalid source subpath")
        if set(doc) != fields:
            raise ValueError("invalid origin envelope")
        parts = doc["relativePath"]
        if not valid_components(parts) or parts[-1] != root_name:
            raise ValueError("invalid relative path")
        return doc
    except (KeyError, RecursionError, ValueError, TypeError) as error:
        raise RequestError(422, "invalid_archive_origin") from error


def is_directory(item):
    return "sha256" not in item and "symlinkTarget" not in item


class Tree:
    def __init__(self, raw, archive_id, root_id):
        if len(raw) > MAX_CATALOG:
            raise RequestError(413, "catalog_too_large")
        try:
            self._parse(raw, archive_id, root_id)
        except (KeyError, ValueError, RecursionError, TypeError) as error:
            raise RequestError(422, "invalid_folder_catalog") from error

    def _parse(self, raw, archive_id, root_id):
        doc = json.loads(raw.decode("utf-8"), object_pairs_hook=unique_keys)
        if (not isinstance(doc, dict) or type(doc.get("version")) is not int or doc["version"] not in (2, 3)
                or doc["archiveID"] != archive_id
                or not isinstance(doc["items"], list) or not 1 <= len(doc["items"]) <= MAX_ITEMS):
            raise ValueError("invalid envelope")
        self.version = doc["version"]
        fields = {"version", "archiveID", "items"}
        if self.version == 3:
            fields.update(("relativePath", "sourceRootName"))
            if "sourceRootSubpath" in doc:
                fields.add("sourceRootSubpath")
                if not valid_components(doc["sourceRootSubpath"]):
                    raise ValueError("invalid source subpath")
        if set(doc) != fields:
            raise ValueError("invalid envelope")
        self.rows = {}
        self.children = {}
        siblings = set()
        for item in doc["items"]:
            if (not isinstance(item, dict) or not {"id", "name", "size"} <= set(item)
                    or set(item) - {"id", "parentID", "name", "size", "sha256", "symlinkTarget", "extendedAttributes", "permissions"}
                    or not HEX.fullmatch(item["id"]) or item["id"] in self.rows
                    or type(item["size"]) is not int or not 0 <= item["size"] < 2**63
                    or not valid_name(item["name"])):
                raise ValueError("invalid node")
            if "extendedAttributes" in item:
                if "sha256" not in item:
                    raise ValueError("only regular files carry extended attributes")
                file_metadata.validate(item["extendedAttributes"])
            if "permissions" in item and ("sha256" not in item or not file_metadata.supported_permissions(item["permissions"])):
                raise ValueError("invalid file permissions")
            if "sha256" in item:
                if "symlinkTarget" in item or not HEX.fullmatch(item["sha256"]):
                    raise ValueError("invalid sha256")
            elif "symlinkTarget" in item:
                target = item["symlinkTarget"]
                if not isinstance(target, str) or item["size"] != len(target.encode("utf-8")):
                    raise ValueError("invalid symlink target")
            elif item["size"] != 0:
                raise ValueError("directory size")
            parent = item.get("parentID")
            if "parentID" in item and not HEX.fullmatch(parent):
                raise ValueError("invalid parent")
            sibling = (parent, folded(item["name"]))
            if sibling in siblings:
                raise ValueError("ambiguous sibling")
            siblings.add(sibling)
            self.rows[item["id"]] = item
            self.children.setdefault(parent, []).append(item)
        if (len(self.children.get(None, [])) != 1 or self.children[None][0]["id"] != root_id
                or not is_directory(self.rows[root_id])):
            raise ValueError("invalid root")
        self.root = self.rows[root_id]
        self.relative_path = doc.get("relativePath", [self.root["name"]])
        if not valid_components(self.relative_path) or self.relative_path[-1] != self.root["name"]:
            raise ValueError("invalid relative path")
        self.source_root_name = doc.get("sourceRootName")
        self.source_root_subpath = doc.get("sourceRootSubpath", [])
        self.cloud_path = self.relative_path
        if self.version == 3:
            if not valid_name(self.source_root_name):
                raise ValueError("invalid source root")
            self.cloud_path = [self.source_root_name, *self.source_root_subpath, *self.relative_path]
        self.paths = {}
        root_path = "/".join(self.cloud_path)
        pending = [(self.root, root_path, len(self.cloud_path))]
        while pending:
            row, path, depth = pending.pop()
            node_id = row["id"]
            if len(path.encode()) > 2048 or depth > 128 or fingerprint(path) != node_id:
                raise ValueError("invalid path")
            self.paths[node_id] = path
            for child in self.children.get(node_id, []):
                if not is_directory(row):
                    raise ValueError("invalid parent")
                pending.append((child, path + "/" + child["name"], depth + 1))
        if len(self.paths) != len(self.rows):
            raise ValueError("unreachable nodes")
        # Link resolution is confined to the selected folder, even if it is
        # nested several levels below the restore root on Baidu.
        prefix_length = len(root_path) - len(self.root["name"])
        validate_links({path[prefix_length:]: self.rows[key] for key, path in self.paths.items()})
        self.raw = canonical(self.rows.values(), archive_id, doc.get("relativePath"), self.source_root_name,
                             self.source_root_subpath)

    def check_origin(self, doc):
        if self.version == 3:
            if (doc.get("sourceRootName") != self.source_root_name or doc["version"] != 2
                    or doc.get("sourceRootSubpath", []) != self.source_root_subpath
                    or doc["relativePath"] != self.relative_path):
                raise RequestError(409, "origin_conflict")
        elif doc["version"] != 1:
            raise RequestError(409, "origin_conflict")


def copy_body(source, target, length):
    total = 0
    digest = hashlib.sha256()
    while total < length:
        block = source.read(min(BLOCK, length - total))
        if not block:
            raise RequestError(400, "short_request")
        if target is not None:
            target.write(block)
        digest.update(block)
        total += len(block)
    return digest.hexdigest()


class FolderLibrary:
    """Committed catalogs are per-root immutable objects. Uncommitted names are reserved across sessions."""
    def __init__(self, backend, *, proof_directory=None, proof_key=None):
        self.backend = backend
        self.id = backend.archive_id
        self.readbacks = ReadbackProofs(self.id, proof_directory, proof_key)
        self.prefix = getattr(backend, "base_prefix", "MacArchiveLab")
        self.base = self.prefix + "/我的文件夹/" + self.id
        self.originals = self.base + "/原件"
        self.committed = self.base + "/归档信息/已归档"
        self.reserved = self.base + "/归档信息/准备"
        self.origins = self.base + "/归档信息/恢复路径"
        by_source = self.base + "/归档信息/按来源"
        # Older installations scan every document in each legacy index and
        # reject newer schemas. Keep their two indexes exclusively v2.
        self.catalog_dirs = {2: self.committed, 3: by_source + "/已归档"}
        self.origin_dirs = {2: self.origins, 3: by_source + "/恢复路径"}
        self.draft = None
        self.proof = None
        self.cache = {}
        self.recovery_tree = None
        self.published = {}
        self.index_loaded = False
        self.prepared_dirs = set()

    def download(self, path, target, limit):
        receipt = self.backend.request("download", [path, target], download_limit=limit)
        if (isinstance(receipt, dict) and "remote_path" in receipt
                and receipt["remote_path"] not in (path, "/apps/bdpan/" + path, "我的应用数据/bdpan/" + path)):
            raise RequestError(409, "unexpected_download_receipt")
        if target.is_symlink() or not target.is_file() or target.stat().st_size > limit:
            raise RequestError(409, "remote_file_changed")

    def metadata(self, path, limit=MAX_CATALOG):
        with tempfile.TemporaryDirectory(dir=self.backend.temp) as temp:
            target = Path(temp) / "metadata"
            self.download(path, target, limit)
            return target.read_bytes()

    def optional_metadata(self, path):
        try:
            return self.metadata(path)
        except RequestError as error:
            if error.status != 404:
                raise
            return None

    def listing(self, path, optional=False, *, versions=None):
        children = {}
        offset = 0
        while True:
            try:
                rows = self.backend.request("ls", [path, "--start", str(offset), "--limit", str(LIST_PAGE),
                                                   "--order", "name"])
            except RequestError as error:
                if optional and offset == 0 and error.status == 404:
                    return {}
                raise
            if not isinstance(rows, list) or len(rows) > LIST_PAGE:
                raise RequestError(502, "invalid_directory_listing")
            for row in rows:
                if not isinstance(row, dict):
                    raise RequestError(502, "invalid_directory_entry")
                name = row.get("path")
                if isinstance(name, str) and name.startswith("/apps/bdpan/"):
                    name = name[len("/apps/bdpan/"):]
                # bdpan may represent an empty result with the requested directory itself.
                kind = row.get("isdir")
                if type(kind) not in (int, bool) or kind not in (0, 1):
                    raise RequestError(502, "invalid_directory_entry")
                if name == path and kind and len(rows) == 1:
                    continue
                if not isinstance(name, str) or name.rpartition("/")[0] != path:
                    raise RequestError(502, "unexpected_directory_entry")
                leaf = name.rpartition("/")[2]
                if not leaf or leaf in children:
                    raise RequestError(502, "invalid_directory_entry")
                children[leaf] = bool(kind)
                if versions is not None and not kind:
                    versions[leaf] = observation(row)
                if len(children) > MAX_ITEMS:
                    raise RequestError(413, "directory_listing_too_large")
            if len(rows) < LIST_PAGE:
                return children
            offset += len(rows)

    def ensure_parent(self, path):
        # Check the exact spelling and type of each existing ancestor.
        # Keep the account root out of directory listings on first use.
        if not path.startswith(self.base + "/"):
            raise RequestError(422, "invalid_archive_path")
        parent = self.prefix
        if parent not in self.prepared_dirs:
            try:
                self.listing(parent)
            except RequestError as error:
                if error.status != 404:
                    raise
                self.make_dir(parent)
            self.prepared_dirs.add(parent)
        for name in path.split("/")[1:-1]:
            child = parent + "/" + name
            if child not in self.prepared_dirs:
                entries = self.listing(parent)
                if any(folded(other) == folded(name) and (other != name or not kind)
                       for other, kind in entries.items()):
                    raise RequestError(409, "remote_name_conflict")
                if name not in entries:
                    # Colab's exclusive upload creates any missing parents inside
                    # the same VM operation. This also allows the reservation to
                    # be durable before creating the user's visible root.
                    if hasattr(self.backend, "mkdir_many"):
                        return
                    self.make_dir(child)
                self.prepared_dirs.add(child)
            parent = child

    def upload(self, path, local, *, file_row=None):
        self.ensure_parent(path)
        for attempt, delay in enumerate((2, 6, 15, None)):
            try:
                result = self.backend.request("upload", [local, path])
            except RequestError as error:
                if not error.uncertain_write:
                    raise
                retry = (delay is not None and error.status == 502 and str(error) == "bdpan_failure_20013"
                         and (attempt == 0 or error.detail == "baidu_root_initialization"))
                if retry:
                    time.sleep(delay)
                # A successful parent listing must show no matching destination
                # before either the single 20013 retry or a later root-init retry.
                try:
                    saved = self.verify_attempted_upload(path, local, file_row)
                except RequestError as check:
                    if check.status == 409 or str(check) == "bdpan_authorization_required":
                        raise
                    raise error from check
                if saved:
                    return True if file_row is not None else None
                if not retry:
                    raise
            else:
                receipt = result.get("remote_path") or result.get("saved_path")
                if (receipt not in (path, "/apps/bdpan/" + path, "我的应用数据/bdpan/" + path)
                        or result.get("action") not in ("created", "unchanged")):
                    raise RequestError(409, "remote_name_conflict")
                return

    def verify_attempted_upload(self, path, local, file_row):
        parent, _, name = path.rpartition("/")
        versions = {}
        entries = self.listing(parent, versions=versions)
        if any(folded(other) == folded(name) and (other != name or directory)
               for other, directory in entries.items()):
            raise RequestError(409, "remote_name_conflict")
        if name not in entries:
            return False
        if file_row is not None:
            self.check_file_versions(parent, [file_row], versions)
            return True
        with tempfile.TemporaryDirectory(dir=self.backend.temp) as scratch:
            observed = Path(scratch) / "after-upload"
            self.download(path, observed, local.stat().st_size)
            with local.open("rb") as expected, observed.open("rb") as got:
                while True:
                    chunk = expected.read(BLOCK)
                    if chunk != got.read(BLOCK):
                        raise RequestError(409, "remote_file_changed")
                    if not chunk:
                        return True

    def publish_metadata(self, path, expected, old, conflict="folder_already_exists"):
        if old is None:
            with tempfile.TemporaryDirectory(dir=self.backend.temp) as temp:
                file = Path(temp) / "metadata.json"
                file.write_bytes(expected)
                self.upload(path, file)
            old = self.metadata(path)
        # Metadata written by this implementation is canonical, independent of
        # incoming JSON member order. A different reservation can belong to a
        # case/normalization equivalent root whose id is deliberately different.
        if old != expected:
            raise RequestError(409, conflict)

    def merged_catalog(self, trees, conflict):
        """Add common ancestors for Finder without changing the immutable per-folder catalogs."""
        published = {}
        virtual = set()
        siblings = set()

        def add(row, path):
            sibling = (row.get("parentID"), folded(row["name"]))
            if row["id"] in published or sibling in siblings:
                raise RequestError(409, conflict)
            published[row["id"]] = row, path
            siblings.add(sibling)
            if len(published) > MAX_ITEMS:
                raise RequestError(413, "catalog_too_large")

        for tree in trees:
            parent = None
            prefix = []
            for name in tree.cloud_path[:-1]:
                prefix.append(name)
                path = "/".join(prefix)
                key = fingerprint(path)
                if key not in virtual:
                    row = {"id": key, "name": name, "size": 0}
                    if parent is not None:
                        row["parentID"] = parent
                    add(row, path)
                    virtual.add(key)
                parent = key
            for key, row in tree.rows.items():
                if row is tree.root and parent is not None:
                    row = dict(row, parentID=parent)
                add(row, tree.paths[key])
        return canonical((row for row, _ in published.values()), self.id), published

    def metadata_roots(self, directories, error):
        seen = set()
        for version, directory in directories.items():
            for name, is_dir in sorted(self.listing(directory, optional=True).items()):
                if is_dir or not re.fullmatch(r"[0-9a-f]{64}\.json", name) or name in seen:
                    raise RequestError(409, error)
                seen.add(name)
                if len(seen) > MAX_ITEMS:
                    raise RequestError(413, "catalog_too_large")
                yield version, name[:-5]

    def catalog(self):
        loaded = {}
        count = 0
        for version, root_id in self.metadata_roots(self.catalog_dirs, "unexpected_published_catalog"):
            tree = self.cache.get(root_id)
            if tree is None or tree.version != version:
                tree = self.published_tree(root_id, version)
            count += len(tree.rows)
            if count > MAX_ITEMS:
                raise RequestError(413, "catalog_too_large")
            loaded[root_id] = tree
        result, published = self.merged_catalog(loaded.values(), "ambiguous_published_name")
        self.cache = loaded
        self.published = published
        self.index_loaded = True
        return result

    def start(self, root_id, raw):
        tree = Tree(raw, self.id, root_id)
        self.prepared_dirs.clear()
        self.catalog()
        former = self.cache.get(root_id)
        if former and former.raw != tree.raw:
            raise RequestError(409, "folder_already_exists")
        if former is None:
            self.merged_catalog([*self.cache.values(), tree], "folder_already_exists")
        # Reserve the role and exact spelling of each prefix before writing any
        # originals. Sibling archives may share containers, but no archive may
        # claim an ancestor or descendant of another, including unfinished jobs.
        claims = []
        prefix = []
        parent = self.originals
        for name in tree.cloud_path:
            prefix.append(name)
            path = "/".join(prefix)
            reservation = self.reserved + "/" + fingerprint(folded(path)) + ".json"
            claim = tree.raw if len(prefix) == len(tree.cloud_path) else origin_bytes({"container": path})
            old = self.optional_metadata(reservation)
            if old is not None and old != claim:
                raise RequestError(409, "folder_already_exists")
            names = self.listing(parent, optional=True)
            for existing, directory in names.items():
                if folded(existing) == folded(name) and (
                        existing != name or not directory or old is None and former is None):
                    raise RequestError(409, "folder_already_exists")
            claims.append((reservation, claim, old))
            parent += "/" + name
        for reservation, claim, old in claims:
            self.publish_metadata(reservation, claim, old)
        if hasattr(self.backend, "mkdir_many"):
            # The runtime checks and creates all ancestors of each directory. Only
            # create the visible tree after every immutable path claim succeeds.
            directories = {self.reserved, self.catalog_dirs[tree.version], self.origin_dirs[tree.version],
                           self.originals}
            directories.update(self.originals + "/" + tree.paths[key]
                               for key, row in tree.rows.items() if is_directory(row))
            self.backend.mkdir_many(sorted(directories, key=lambda path: (path.count("/"), path)))
        self.draft = tree
        self.proof = hashlib.sha256(raw).hexdigest()

    def active(self, proof):
        if self.draft is None or self.proof != proof:
            raise RequestError(409, "stale_archive_draft")
        return self.draft

    def verify_file(self, row, path, target):
        try:
            self.download(path, target, row["size"])
            if target.stat().st_size != row["size"]:
                raise RequestError(409, "remote_file_changed")
            expected = self.file_digest(row)
            with target.open("rb") as source:
                if copy_body(source, None, row["size"]) != expected:
                    raise RequestError(409, "remote_file_changed")
        except RequestError:
            self.readbacks.forget(path)
            raise

    @staticmethod
    def file_digest(row):
        if "sha256" in row:
            return row["sha256"]
        return hashlib.sha256(row["symlinkTarget"].encode("utf-8")).hexdigest()

    def cloud_verification(self, files, directories=()):
        if not hasattr(self.backend, "upload_batch"):
            return set()
        # A cached desktop mirror alone cannot authorize publication or release.
        verifier = getattr(self.backend, "verify_cloud", None)
        if verifier is None:
            raise RequestError(503, "google_verification_unavailable")
        verified = verifier(files, directories)
        allowed = {path for path, _, _ in files}
        if not isinstance(verified, set) or not verified <= allowed:
            raise RequestError(502, "google_invalid_verification_receipt")
        return verified

    def check_file_versions(self, parent, rows, versions, expected_members=None, cloud_hashes=()):
        """Bracket body reads and receipt hits with independent online listings."""
        scanned = {}
        baidu_receipts = not hasattr(self.backend, "upload_batch")
        for row in rows:
            name, size = row["name"], row["size"]
            path = parent + "/" + name
            version = versions.get(name)
            if version is None or (version[2] is not None and version[2] != size):
                self.readbacks.forget(path)
                raise RequestError(409, "remote_file_changed")
            digest = self.file_digest(row)
            tag = (self.readbacks.tag(path, size, digest, version)
                   if baidu_receipts and None not in version else None)
            known = tag is not None and self.readbacks.matches(path, tag)
            empty = (baidu_receipts and "sha256" in row and size == 0 and digest == EMPTY_SHA256
                     and version[2] == 0 and version[0] is not None)
            if not known and not empty and path not in cloud_hashes:
                with tempfile.TemporaryDirectory(dir=self.backend.temp) as temp:
                    self.verify_file(row, path, Path(temp) / "check")
            scanned[name] = None if known else tag
        if not scanned:
            return
        observed = {}
        members = self.listing(parent, versions=observed)
        if expected_members is not None and members != expected_members:
            raise RequestError(409, "remote_directory_changed")
        for name in scanned:
            if observed.get(name) != versions[name]:
                self.readbacks.forget(parent + "/" + name)
                raise RequestError(409, "remote_file_changed")
        for name, tag in scanned.items():
            if tag is not None:
                self.readbacks.remember(parent + "/" + name, tag)

    def put_file(self, node_id, proof, source, length):
        tree = self.active(proof)
        item = tree.rows.get(node_id)
        if not item or "sha256" not in item or item["size"] != length:
            raise RequestError(422, "invalid_archive_file")
        path = self.originals + "/" + tree.paths[node_id]
        with tempfile.TemporaryDirectory(dir=self.backend.temp) as temp:
            file = Path(temp) / "body"
            with file.open("xb") as dest:
                if copy_body(source, dest, length) != item["sha256"]:
                    raise RequestError(422, "source_changed")
            if hasattr(self.backend, "upload_batch"):
                self.backend.upload_batch([(path, file, item["sha256"])])
                return
            # Reuse identical contents on retry; never opt into overwriting.
            parent, _, name = path.rpartition("/")
            versions = {}
            existing = self.listing(parent, optional=True, versions=versions)
            if any(folded(other) == folded(name) and (other != name or directory)
                   for other, directory in existing.items()):
                raise RequestError(409, "remote_name_conflict")
            if name in existing:
                self.check_file_versions(parent, [item], versions)
                return
            if self.upload(path, file, file_row=item):
                return  # An ambiguous write acknowledgement was already checked.
            versions = {}
            self.listing(parent, versions=versions)
            version = versions.get(name)
            if version is None:
                raise RequestError(409, "archive_file_missing")
            # A weak response cannot yield a reusable receipt. commit still
            # performs the complete readback before publishing the catalog.
            if None not in version or (length == 0 and version[2] == 0 and version[0] is not None):
                self.check_file_versions(parent, [item], versions)

    def put_batch(self, root_id, proof, source, length):
        tree = self.active(proof)
        if tree.root["id"] != root_id:
            raise RequestError(409, "stale_archive_draft")
        if not hasattr(self.backend, "upload_batch"):
            raise RequestError(405, "batch_unsupported")
        header = source.read(colab_batch.HEADER.size)
        if len(header) != colab_batch.HEADER.size:
            raise RequestError(400, "short_request")
        magic, count = colab_batch.HEADER.unpack(header)
        overhead = colab_batch.HEADER.size + colab_batch.ENTRY.size * count
        if (magic != colab_batch.MAGIC or not 1 <= count <= colab_batch.MAX_COUNT
                or not 0 <= length - overhead <= colab_batch.MAX_DATA):
            raise RequestError(422, "invalid_batch_length")
        remaining = length - overhead
        seen = set()
        entries = []
        with tempfile.TemporaryDirectory(dir=self.backend.temp) as scratch:
            for _ in range(count):
                frame = source.read(colab_batch.ENTRY.size)
                if len(frame) != colab_batch.ENTRY.size:
                    raise RequestError(400, "short_request")
                encoded_id, size = colab_batch.ENTRY.unpack(frame)
                if not re.fullmatch(rb"[0-9a-f]{64}", encoded_id):
                    raise RequestError(422, "invalid_archive_file")
                node_id = encoded_id.decode("ascii")
                item = tree.rows.get(node_id)
                if (node_id in seen or not item or "sha256" not in item
                        or size != item["size"] or size > remaining):
                    raise RequestError(422, "invalid_archive_file")
                seen.add(node_id)
                remaining -= size
                local = Path(scratch) / node_id
                with local.open("xb") as target:
                    if copy_body(source, target, size) != item["sha256"]:
                        raise RequestError(422, "source_changed")
                entries.append((self.originals + "/" + tree.paths[node_id], local, item["sha256"]))
            if remaining:
                raise RequestError(422, "invalid_batch_length")
            # The adapter creates new files exclusively, and independently reads
            # the Mac Drive replica before accepting new or previously existing data.
            self.backend.upload_batch(entries)

    def directory_exists(self, path):
        parent, _, name = path.rpartition("/")
        if not parent:
            try:
                self.listing(path)
                return True
            except RequestError as error:
                if error.status == 404:
                    return False
                raise
        # A missing or unreadable parent does not establish that the child is absent.
        children = self.listing(parent)
        if any(folded(actual) == folded(name) and (actual != name or not is_dir)
               for actual, is_dir in children.items()):
            raise RequestError(409, "remote_name_conflict")
        return name in children

    def check_root_path(self, tree, *, create=False):
        path = self.base
        for name in ["原件", *tree.cloud_path]:
            path += "/" + name
            if not self.directory_exists(path):
                if not create:
                    raise RequestError(409, "remote_directory_changed")
                self.make_dir(path)

    def make_dir(self, path):
        last_error = None
        for delay in (0, 2, 6, 15):
            if last_error is not None:
                time.sleep(delay)
                try:
                    if self.directory_exists(path):
                        return
                except RequestError as check:
                    if check.status == 409:
                        raise
                    # Recheck after the next delay. No new write without a confirmed parent.
                    continue
                if str(last_error) != "bdpan_failure_20013":
                    break
            try:
                result = self.backend.request("mkdir", [path])
            except RequestError as error:
                if not error.uncertain_write:
                    raise
                last_error = error
                continue
            if result.get("path") not in (path, "/apps/bdpan/" + path, "我的应用数据/bdpan/" + path):
                raise RequestError(502, "unexpected_mkdir_receipt")
            return
        try:
            if self.directory_exists(path):
                return
        except RequestError as check:
            if check.status == 409:
                raise
            raise last_error from check
        raise last_error

    def commit(self, root_id, proof):
        tree = self.active(proof)
        if tree.root["id"] != root_id:
            raise RequestError(409, "stale_archive_draft")
        # Check membership in the parent to distinguish a nonexistent empty
        # directory from a provider that returns an empty listing for it.
        self.check_root_path(tree, create=True)
        for node_id, path in sorted(tree.paths.items(), key=lambda pair: (pair[1].count("/"), pair[1])):
            row = tree.rows[node_id]
            if not is_directory(row):
                continue
            full = self.originals + "/" + path
            contents = self.listing(full)
            children = tree.children.get(node_id, [])
            desired = {r["name"]: is_directory(r) for r in children}
            if any(name not in desired or desired[name] != kind for name, kind in contents.items()):
                raise RequestError(409, "remote_directory_changed")
            for child in children:
                name = child["name"]
                if name not in contents:
                    if is_directory(child):
                        self.make_dir(full + "/" + name)
                    elif "symlinkTarget" in child:
                        # Baidu stores plain files. Keep the human-readable target
                        # under the original name; Finder uses the typed manifest.
                        with tempfile.TemporaryDirectory(dir=self.backend.temp) as temp:
                            text = Path(temp) / "link-target"
                            text.write_bytes(child["symlinkTarget"].encode("utf-8"))
                            self.upload(full + "/" + name, text, file_row=child)
                    else:
                        raise RequestError(409, "archive_file_missing")
        self.verify_published_contents(tree)
        path = self.catalog_dirs[tree.version] + "/" + root_id + ".json"
        self.publish_metadata(path, tree.raw, self.optional_metadata(path))
        self.cache[root_id] = tree
        self.index_loaded = False

    def published_tree(self, root_id, version=None):
        # Bypass the Finder browse cache when authorizing recovery or local release.
        if version is None:
            for known in (self.cache.get(root_id), self.draft, self.recovery_tree):
                if known is not None and known.root["id"] == root_id:
                    version = known.version
                    break
        for candidate in ([version] if version is not None else self.catalog_dirs):
            path = self.catalog_dirs[candidate] + "/" + root_id + ".json"
            try:
                tree = Tree(self.metadata(path), self.id, root_id)
            except RequestError as error:
                if error.status == 404 and version is None and candidate == 2:
                    continue
                raise
            if tree.version != candidate:
                raise RequestError(409, "unexpected_published_catalog")
            return tree

    def recovery_catalog(self, root_id):
        # A restoring client already selected a root. Its immediately following
        # file requests need no metadata from other archives in this library.
        self.recovery_tree = self.published_tree(root_id)
        return self.recovery_tree.raw

    def origin(self, root_id, expected_tree=None, *, version=None):
        if expected_tree is not None:
            version = expected_tree.version
        for candidate in ([version] if version is not None else self.origin_dirs):
            try:
                raw = self.metadata(self.origin_dirs[candidate] + "/" + root_id + ".json", MAX_ORIGIN)
                break
            except RequestError as error:
                if error.status != 404:
                    raise
        else:
            raise RequestError(404, "origin_missing")
        # Re-read the immutable catalog after fetching the origin, including
        # when this pair of reads authorizes cleanup of a local source.
        tree = self.published_tree(root_id, candidate)
        if expected_tree is not None and tree.raw != expected_tree.raw:
            raise RequestError(409, "published_catalog_changed")
        doc = parse_origin(raw, self.id, root_id, tree.root["name"], hashlib.sha256(tree.raw).hexdigest())
        tree.check_origin(doc)
        return doc

    def list_origins(self):
        # Bound the aggregate while reading, rather than materializing every
        # mapping in a large library before checking the response limit.
        raw = bytearray(b"[")
        for version, root_id in self.metadata_roots(self.origin_dirs, "unexpected_archive_origin"):
            if len(raw) > 1:
                raw.extend(b",")
            raw.extend(origin_bytes(self.origin(root_id, version=version)))
            if len(raw) + 1 > MAX_CATALOG:
                raise RequestError(413, "catalog_too_large")
        raw.extend(b"]")
        return bytes(raw)

    def verify_recovery_metadata(self, tree, origin):
        if not hasattr(self.backend, "upload_batch"):
            return
        root_id = tree.root["id"]
        digest = hashlib.sha256(tree.raw).hexdigest()
        saved = origin_bytes(dict(origin, catalogSHA256=digest))
        catalog_path = self.catalog_dirs[tree.version] + "/" + root_id + ".json"
        origin_path = self.origin_dirs[tree.version] + "/" + root_id + ".json"
        # Both byte strings have already been read through the independent Mac replica.
        self.cloud_verification([(catalog_path, digest, len(tree.raw)),
                                 (origin_path, hashlib.sha256(saved).hexdigest(), len(saved))])

    def recovery_info(self, root_id, *, verify_files=False, file_ids=None):
        tree = self.published_tree(root_id)
        if verify_files:
            self.verify_published_contents(tree)
        if file_ids is not None:
            self.check_root_path(tree)
            by_parent = {}
            for item in file_ids:
                row = tree.rows.get(item)
                if row is None or "sha256" not in row:
                    raise RequestError(404, "unknown_archive_file")
                parent = (self.originals + "/" + tree.paths[item]).rpartition("/")[0]
                by_parent.setdefault(parent, []).append(row)
            live = self.cloud_verification([(parent + "/" + row["name"], self.file_digest(row), row["size"])
                                            for parent, rows in by_parent.items() for row in rows], list(by_parent))
            for parent, rows in by_parent.items():
                versions = {}
                members = self.listing(parent, versions=versions)
                if any(members.get(row["name"]) is not False for row in rows):
                    raise RequestError(409, "remote_file_changed")
                self.check_file_versions(parent, rows, versions, cloud_hashes=live)
        origin = self.origin(root_id, expected_tree=tree)
        if verify_files or file_ids is not None:
            self.verify_recovery_metadata(tree, origin)
        return {"origin": origin,
                "catalogSHA256": hashlib.sha256(tree.raw).hexdigest()}

    def bind_origin(self, root_id, proof, raw, *, verify_contents=True):
        tree = self.active(proof)
        if tree.root["id"] != root_id:
            raise RequestError(409, "stale_archive_draft")
        doc = parse_origin(raw, self.id, root_id, tree.root["name"])
        tree.check_origin(doc)
        if self.published_tree(root_id).raw != tree.raw:
            raise RequestError(409, "published_catalog_changed")
        # The content digest also binds this restore path to the immutable tree.
        path = self.origin_dirs[tree.version] + "/" + root_id + ".json"
        saved = origin_bytes(dict(doc, catalogSHA256=hashlib.sha256(tree.raw).hexdigest()))
        self.publish_metadata(path, saved, self.optional_metadata(path), "origin_conflict")
        if verify_contents:
            self.verify_published_contents(tree)
        if self.origin(root_id, expected_tree=tree) != doc:
            raise RequestError(409, "origin_conflict")
        self.verify_recovery_metadata(tree, doc)

    def verify_published_contents(self, tree):
        # This pass is strictly read-only. An acknowledged mkdir or upload does
        # not prove an empty directory or the bytes still exist in the published tree.
        self.check_root_path(tree)
        live = set()
        if hasattr(self.backend, "upload_batch"):
            files, directories = [], []
            for key, row in tree.rows.items():
                path = self.originals + "/" + tree.paths[key]
                if is_directory(row):
                    directories.append(path)
                else:
                    files.append((path, self.file_digest(row), row["size"]))
            live = self.cloud_verification(files, directories)
        for node_id, row in tree.rows.items():
            if not is_directory(row):
                continue
            path = self.originals + "/" + tree.paths[node_id]
            children = tree.children.get(node_id, [])
            expected = {child["name"]: is_directory(child) for child in children}
            versions = {}
            if self.listing(path, versions=versions) != expected:
                raise RequestError(409, "remote_directory_changed")
            self.check_file_versions(path, (c for c in children if not is_directory(c)),
                                     versions, expected, cloud_hashes=live)

    def open_file(self, node_id, target):
        if self.recovery_tree is not None and node_id in self.recovery_tree.rows:
            stored = (self.recovery_tree.rows[node_id], self.recovery_tree.paths[node_id])
        else:
            if not self.index_loaded or node_id not in self.published:
                self.catalog()
            stored = self.published.get(node_id)
        if not stored or "sha256" not in stored[0]:
            raise RequestError(404, "unknown_archive_file")
        row, path = stored
        self.verify_file(row, self.originals + "/" + path, target)
        return row["size"]
