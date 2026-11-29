import CryptoKit
import Darwin
import FileProvider
import Foundation

private final class LocalReaderSession: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

/// The containing app never shares its Baidu credentials or a write capability with the provider.
struct LibraryConnection {
    let access: TreeConnection

    private func fetch<T>(_ path: String, authorization: String? = nil, consume: @escaping (URL, HTTPURLResponse) throws -> T) throws -> T {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config, delegate: LocalReaderSession(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let endpoint = URL(string: "http://127.0.0.1:" + String(access.port) + "/v2/" + path)!
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 600)
        if let header = authorization { request.setValue(header, forHTTPHeaderField: "Authorization") }
        let done = DispatchSemaphore(value: 0)
        var result: Result<T, Error> = .failure(NSFileProviderError(.serverUnreachable))
        let task = session.downloadTask(with: request) { body, response, error in
            defer { done.signal() }
            guard error == nil, let http = response as? HTTPURLResponse, let body = body else { return }
            guard http.statusCode == 200 else {
                let info = try? body.resourceValues(forKeys: [.fileSizeKey])
                let reason = (info?.fileSize ?? 1024) < 256 ? (try? String(contentsOf: body, encoding: .utf8)) : nil
                if reason == "bdpan_authorization_required" {
                    result = .failure(NSFileProviderError(.notAuthenticated))
                } else if http.statusCode == 404 {
                    result = .failure(NSFileProviderError(.noSuchItem))
                } else if http.statusCode == 409 || http.statusCode == 422 {
                    result = .failure(NSFileProviderError(.versionNoLongerAvailable))
                }
                return
            }
            result = Result { try consume(body, http) }
        }
        task.resume()
        done.wait()
        return try result.get()
    }

    private func authorization(for path: String) throws -> String {
        let nonce = TreeArchive.digest(Data((UUID().uuidString + UUID().uuidString).utf8))
        let key = SymmetricKey(data: Data(access.token.utf8))
        let expected = HMAC<SHA256>.authenticationCode(for: Data(nonce.utf8), using: key)
            .map { String(format: "%02x", $0) }.joined()
        let ticket: String = try fetch("proof/" + nonce) { file, http in
            guard try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == 64,
                  try String(contentsOf: file, encoding: .utf8) == expected,
                  let issued = http.value(forHTTPHeaderField: "X-Archive-Read-Nonce"),
                  issued.utf8.count == 64,
                  issued.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw NSFileProviderError(.serverUnreachable)
            }
            return issued
        }
        // Scope authorization to this one request. The reusable read token never goes on the wire.
        let message = Data((ticket + " /v2/" + path).utf8)
        let signature = HMAC<SHA256>.authenticationCode(for: message, using: key)
            .map { String(format: "%02x", $0) }.joined()
        return "HMAC " + ticket + ":" + signature
    }

    private func metadata(_ path: String) throws -> Data {
        return try fetch(path, authorization: authorization(for: path)) { file, _ in
            guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size <= 64 * 1024 * 1024 else { throw treeError("归档目录清单过大。") }
            return try Data(contentsOf: file)
        }
    }

    func catalog() throws -> Data { try metadata("manifest.json") }

    func validateArchiveRoot(_ id: String) throws {
        guard id.utf8.count == 64, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw treeError("文件夹归档标识无效。")
        }
        // Only committed archive roots have a per-folder catalog. The merged
        // Finder manifest also contains ordinary folders and virtual ancestors.
        let tree = try JSONDecoder().decode(TreeManifest.self, from: metadata("trees/" + id))
        let roots = tree.items.filter { $0.parentID == nil }
        guard (tree.version == 2 || tree.version == 3), tree.archiveID == access.archiveID,
              roots.count == 1, roots[0].id == id, roots[0].isFolder else {
            throw treeError("未找到属于这个归档库的已归档文件夹。")
        }
    }

    func restore(_ node: TreeNode, to target: URL) throws {
        guard node.sha256 != nil else { throw NSFileProviderError(.noSuchItem) }
        let path = "files/" + node.id
        try fetch(path, authorization: authorization(for: path)) { file, _ in
            try Self.writeRestoredFile(from: file, node: node, to: target)
        }
    }

    /// URLSession may mark its own temporary download with quarantine metadata.
    /// Leave that file untouched. Reconstruct the archived file in an exclusive
    /// private output, as a normal backup restore, before giving it to the OS.
    static func writeRestoredFile(from file: URL, node: TreeNode, to target: URL) throws {
        guard let expected = node.sha256 else { throw NSFileProviderError(.noSuchItem) }
        let source = try FileHandle(forReadingFrom: file)
        defer { source.closeFile() }
        func verified(_ handle: FileHandle) throws -> Bool {
            var info = stat()
            guard fstat(handle.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_size == node.size else { return false }
            try handle.seek(toOffset: 0)
            var hash = SHA256()
            while let block = try handle.read(upToCount: 1024 * 1024), !block.isEmpty { hash.update(data: block) }
            return hash.finalize().map({ String(format: "%02x", $0) }).joined() == expected
        }
        guard try verified(source) else { throw NSFileProviderError(.versionNoLongerAvailable) }
        let fd = open(target.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw NSFileProviderError(.cannotSynchronize) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        var created = stat()
        guard fstat(fd, &created) == 0 else { close(fd); throw NSFileProviderError(.cannotSynchronize) }
        // On error, leave this disposable file in File Provider's private temp
        // directory for system cleanup. Never delete a path which may have been
        // replaced after its final identity check.
        defer { output.closeFile() }
        try source.seek(toOffset: 0)
        while let block = try source.read(upToCount: 1024 * 1024), !block.isEmpty {
            try output.write(contentsOf: block)
        }
        guard try verified(output) else { throw NSFileProviderError(.versionNoLongerAvailable) }
        try FileMetadata.applyToFreshProviderOutput(node.extendedAttributes, to: fd)
        var current = stat()
        guard fsync(fd) == 0, lstat(target.path, &current) == 0,
              current.st_mode & S_IFMT == S_IFREG,
              current.st_dev == created.st_dev, current.st_ino == created.st_ino else {
            throw NSFileProviderError(.cannotSynchronize)
        }
    }
}

final class ProviderLibrary {
    let connection: LibraryConnection
    private let cached: URL
    private let lock = NSLock()
    private var current: [TreeNode]?

    init(connection: TreeConnection, directory: URL) throws {
        self.connection = LibraryConnection(access: connection)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        self.cached = directory.appendingPathComponent("catalog-v2.json")
    }

    /// Validate cloud metadata before passing names or identifiers to Finder.
    static func decode(_ data: Data, archiveID: String) throws -> TreeManifest {
        let invalid = treeError("归档清单中的文件名或目录关系无效。")
        let tree = try JSONDecoder().decode(TreeManifest.self, from: data)
        guard tree.version == 2, tree.archiveID == archiveID else { throw invalid }
        func digest(_ s: String) -> Bool {
            s.utf8.count == 64 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        var indices = [String: TreeNode]()
        for node in tree.items {
            guard digest(node.id), indices[node.id] == nil, !node.name.isEmpty, node.name.utf8.count <= 255,
                  node.name != ".", node.name != "..", !node.name.contains("/"), !node.name.utf8.contains(0),
                  node.size >= 0 else { throw invalid }
            if node.extendedAttributes != nil {
                guard node.sha256 != nil, node.symlinkTarget == nil else { throw invalid }
                _ = try FileMetadata.decode(node.extendedAttributes)
            }
            if let target = node.symlinkTarget {
                guard node.parentID != nil, node.sha256 == nil, !target.isEmpty,
                      !target.hasPrefix("/"), !target.utf8.contains(0), target.utf8.count <= 4096,
                      Int64(target.utf8.count) == node.size else { throw invalid }
            } else if !(node.sha256.map(digest) ?? (node.size == 0)) { throw invalid }
            indices[node.id] = node
        }
        var paths = [String: String]()
        var children = [String: [String: TreeNode]]()
        func folded(_ name: String) -> String {
            return name.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .precomposedStringWithCanonicalMapping
        }
        for node in tree.items {
            guard children[node.parentID ?? "", default: [:]].updateValue(node, forKey: folded(node.name)) == nil
                else { throw invalid }
            var chain = [TreeNode](), seen = Set<String>(), cursor = node
            while paths[cursor.id] == nil {
                guard seen.insert(cursor.id).inserted else { throw invalid }
                chain.append(cursor)
                guard let parent = cursor.parentID else { break }
                guard let next = indices[parent], next.isFolder else { throw invalid }
                cursor = next
            }
            var base = paths[cursor.id] ?? ""
            for next in chain.reversed() {
                base = base.isEmpty ? next.name : base + "/" + next.name
                guard base.utf8.count <= 4096, TreeArchive.digest(Data(base.utf8)) == next.id else { throw invalid }
                paths[next.id] = base
            }
        }
        // Interpret each component after resolving any preceding symlink. Lexical
        // normalization alone could conceal an escape through a linked directory.
        typealias Resolved = (node: TreeNode, hops: Int)
        var resolved = [String: Resolved]()
        var active = Set<String>()
        func resolve(_ link: TreeNode) throws -> Resolved {
            if let known = resolved[link.id] { return known }
            guard active.count < 32, active.insert(link.id).inserted,
                  let target = link.symlinkTarget, let parent = link.parentID, var current = indices[parent]
                else { throw invalid }
            defer { active.remove(link.id) }
            var hops = 1
            for component in target.components(separatedBy: "/") {
                guard current.isFolder else { throw invalid }
                if component.isEmpty || component == "." { continue }
                if component == ".." {
                    guard let up = current.parentID, let dir = indices[up] else { throw invalid }
                    current = dir
                    continue
                }
                guard let child = children[current.id]?[folded(component)] else { throw invalid }
                if child.symlinkTarget == nil { current = child; continue }
                let next = try resolve(child)
                hops += next.hops
                guard hops <= 32 else { throw invalid }
                current = next.node
            }
            let result = (node: current, hops: hops)
            resolved[link.id] = result
            return result
        }
        for link in tree.items where link.symlinkTarget != nil { _ = try resolve(link) }
        return tree
    }

    func items(refresh: Bool) throws -> [TreeNode] {
        lock.lock()
        defer { lock.unlock() }
        if !refresh, let items = current { return items }
        if !refresh, let data = try? Data(contentsOf: cached),
           let parsed = try? Self.decode(data, archiveID: connection.access.archiveID) {
            current = parsed.items
            return parsed.items
        }
        do {
            let data = try connection.catalog()
            let tree = try Self.decode(data, archiveID: connection.access.archiveID)
            try data.write(to: cached, options: .atomic)
            current = tree.items
            return tree.items
        } catch {
            let cause = error as NSError
            guard cause.domain == NSFileProviderErrorDomain,
                  [NSFileProviderError.Code.serverUnreachable.rawValue, NSFileProviderError.Code.notAuthenticated.rawValue].contains(cause.code)
                else { throw error }
            if let items = current { return items }
            if let data = try? Data(contentsOf: cached), let tree = try? Self.decode(data, archiveID: connection.access.archiveID) {
                current = tree.items
                return tree.items
            }
            throw error
        }
    }
}
