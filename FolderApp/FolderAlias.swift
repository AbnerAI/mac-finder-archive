import Foundation
import Darwin
import CryptoKit

private let aliasMarkerName = "com.localtest.BaiduSelectedFolders.archiveEntry"

private struct AliasRequest: Decodable {
    let version: Int
    let pairingPath: String
    let rootID: String
    let destination: String
}

struct FinderPairing: Decodable {
    let archiveID: String
    let provider: ArchiveProvider

    private enum CodingKeys: String, CodingKey { case archiveID, provider }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        archiveID = try fields.decode(String.self, forKey: .archiveID)
        if fields.contains(.provider) {
            switch try fields.decode(String.self, forKey: .provider) {
            case "baidu": provider = .baidu
            case "googleDrive": provider = .google
            default: throw aliasError("此归档连接的网盘类型无法识别。")
            }
        } else {
            // Baidu pairings from earlier releases do not have a provider field.
            provider = .baidu
        }
    }
}

extension ArchiveProvider {
    var finderName: String { self == .baidu ? "百度归档" : "Google归档" }

    func finderHosts(in applications: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Applications")) -> [Bundle] {
        let names = self == .baidu ? ["百度归档.app", "访达文件夹归档试用.app"] : ["Google归档.app"]
        let identity = self == .baidu ? "com.localtest.MacArchiveLab.Finder.LocalTrial"
                                      : "com.localtest.MacArchiveLab.Finder.GoogleTrial"
        return names.compactMap { name in
            guard let host = Bundle(url: applications.appendingPathComponent(name)),
                  host.bundleIdentifier == identity,
                  (host.object(forInfoDictionaryKey: "BaiduFolderProtocolVersion") as? Int) == 2,
                  let executable = host.executableURL,
                  FileManager.default.isExecutableFile(atPath: executable.path) else { return nil }
            let marker = host.object(forInfoDictionaryKey: "ArchiveFinderProvider")
            if marker == nil && self == .baidu { return host }
            guard marker as? String == (self == .baidu ? "baidu" : "googleDrive"),
                  (host.object(forInfoDictionaryKey: "ArchiveFinderHostVersion") as? Int ?? 0) >= 2 else { return nil }
            return host
        }
    }
}
private struct AliasMarker: Codable { let version: Int; let archiveID: String; let rootID: String }
private struct AliasResult: Encodable {
    let version: Int
    let created: Bool
    let bytes: Int64
    let fileMetadataVersion: Int
}
private struct AliasInspection: Encodable {
    let version: Int; let valid: Bool; let sha256: String; let bytes: Int64
    let folderPath: String; let folderDevice: UInt64; let folderInode: UInt64
}

private func aliasError(_ message: String) -> NSError {
    return NSError(domain: "BaiduArchiveAlias", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

private func aliasStat(_ url: URL) throws -> stat {
    var value = stat()
    guard lstat(url.path, &value) == 0 else { throw aliasError("无法核对归档入口的位置。") }
    return value
}

private func sameAliasObject(_ a: stat, _ b: stat) -> Bool {
    return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_mode == b.st_mode
}

private func openAliasDirectory(_ url: URL) throws -> Int32 {
    // Foundation may spell /private/tmp as /tmp when resolving URLs. Use POSIX
    // paths and a descriptor walk so that spelling changes do not weaken the
    // no-symlink boundary for a caller's private stage or restore destination.
    guard let canonical = realpath(url.path, nil) else { throw aliasError("无法核对归档入口目录。") }
    defer { free(canonical) }
    let canonicalPath = String(cString: canonical)
    var current = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard current >= 0 else { throw aliasError("无法打开归档入口目录。") }
    for part in url.pathComponents.dropFirst() {
        guard !part.isEmpty, part != ".", part != "..", !part.contains("/") else {
            close(current)
            throw aliasError("归档入口目录路径无效。")
        }
        let next = openat(current, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        close(current)
        guard next >= 0 else { throw aliasError("归档入口目录已改变或包含符号链接。") }
        current = next
    }
    var opened = stat(), resolved = stat()
    guard fstat(current, &opened) == 0, lstat(canonicalPath, &resolved) == 0,
          sameAliasObject(opened, resolved) else {
        close(current)
        throw aliasError("归档入口目录在路径核对期间发生变化。")
    }
    return current
}

func fileMetadataProviderAvailable(_ provider: ArchiveProvider, requirePrivatePermissions: Bool = false) -> Bool {
    return provider.finderHosts().contains { host in
        guard (host.object(forInfoDictionaryKey: "BaiduFileMetadata") as? Int ?? 0) >= 1 else { return false }
        // Build 8 added the owner-only Finder view for private files.
        let version = host.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        return !requirePrivatePermissions || (Int(version) ?? 0) >= 8
    }
}

private func aliasFolderURL(pairing: Data, pair: FinderPairing, rootID: String,
                            inspectLegacyGoogle: Bool = false) throws -> URL {
    guard !inspectLegacyGoogle || pair.provider == .google else { throw aliasError("旧域与当前网盘不一致。") }
    let hostProvider: ArchiveProvider = inspectLegacyGoogle ? .baidu : pair.provider
    guard let host = hostProvider.finderHosts().first(where: {
        ($0.object(forInfoDictionaryKey: "BaiduFolderAliases") as? Bool) == true &&
        ($0.object(forInfoDictionaryKey: "BaiduFileMetadata") as? Int ?? 0) >= 1 &&
        (!inspectLegacyGoogle || ($0.object(forInfoDictionaryKey: "ArchiveFinderHostVersion") as? Int ?? 0) >= 2)
    }), let executable = host.executableURL else {
        throw aliasError("请更新配套的「" + pair.provider.finderName + "」扩展，以保留文件的下载来源、隔离标记和标签。原件已保留。")
    }
    let task = Process(), input = Pipe(), output = Pipe()
    task.executableURL = executable
    task.arguments = [inspectLegacyGoogle ? "--legacy-google-folder-url" : "--library-folder-url", rootID, "-"]
    task.standardInput = input; task.standardOutput = output; task.standardError = output
    try task.run()
    input.fileHandleForWriting.write(pairing)
    input.fileHandleForWriting.closeFile()
    let bytes = output.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    let text = String(decoding: bytes, as: UTF8.self)
    guard task.terminationStatus == 0 else {
        throw aliasError("尚未准备好 Finder 归档入口。" + String(text.suffix(700)))
    }
    let lines = text.components(separatedBy: .newlines)
    guard lines.contains("registered=1 userEnabled=1"), lines.contains("LIBRARY_ID=" + pair.archiveID),
          lines.contains("ITEM_ID=" + rootID),
          let line = lines.first(where: { $0.hasPrefix("OPEN_URL=") }),
          let url = URL(string: String(line.dropFirst(9))), url.isFileURL,
          url.host == nil || url.host == "" || url.host == "localhost" else {
        throw aliasError("系统返回的归档入口与本次文件夹不一致。")
    }
    let target = url
    let directory = try openAliasDirectory(target)
    defer { close(directory) }
    var metadata = stat()
    guard fstat(directory, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR,
          sameAliasObject(metadata, try aliasStat(target)) else {
        throw aliasError("归档入口不是可验证的云端文件夹。")
    }
    return target
}

private func readAliasRequest() throws -> AliasRequest {
    let input = FileHandle.standardInput.readData(ofLength: 16385)
    guard input.count <= 16384 else { throw aliasError("归档入口参数过长。") }
    let request = try JSONDecoder().decode(AliasRequest.self, from: input)
    guard request.version == 1, request.rootID.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
          request.pairingPath.hasPrefix("/"), request.destination.hasPrefix("/") else {
        throw aliasError("归档入口参数无效。")
    }
    guard request.destination.split(separator: "/", omittingEmptySubsequences: false).dropFirst().allSatisfy({
        !$0.isEmpty && $0 != "." && $0 != ".."
    }) else { throw aliasError("归档入口目的地路径无效。") }
    return request
}

func readFinderPairing(_ path: String) throws -> (Data, FinderPairing) {
    let pairURL = URL(fileURLWithPath: path, isDirectory: false)
    let fd = open(pairURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw aliasError("无法读取本机归档连接。") }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { handle.closeFile() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_uid == getuid(), info.st_mode & 0o777 == 0o600,
          info.st_size > 0, info.st_size < 4096 else { throw aliasError("本机归档连接文件不符合要求。") }
    let data = handle.readData(ofLength: 4096)
    let pair = try JSONDecoder().decode(FinderPairing.self, from: data)
    guard let id = UUID(uuidString: pair.archiveID), id.uuidString.lowercased() == pair.archiveID else {
        throw aliasError("归档库标识无效。")
    }
    return (data, pair)
}

private func prepareFolderAlias() throws -> Data {
    let request = try readAliasRequest()
    let destination = URL(fileURLWithPath: request.destination, isDirectory: false)
    let parent = destination.deletingLastPathComponent()
    guard destination.path == request.destination,
          !destination.lastPathComponent.isEmpty else { throw aliasError("归档入口暂存路径无效。") }
    let parentBefore = try aliasStat(parent)
    guard parentBefore.st_mode & S_IFMT == S_IFDIR, parentBefore.st_uid == getuid(),
          parentBefore.st_mode & 0o777 == 0o700 else { throw aliasError("归档入口需要私有暂存目录。") }
    let parentFD = try openAliasDirectory(parent)
    defer { close(parentFD) }
    var openedParent = stat()
    guard fstat(parentFD, &openedParent) == 0, sameAliasObject(parentBefore, openedParent) else {
        throw aliasError("归档入口暂存目录发生变化。")
    }
    var occupied = stat()
    guard lstat(destination.path, &occupied) != 0, errno == ENOENT else {
        throw aliasError("归档入口暂存位置已被占用。")
    }
    let (pairing, pair) = try readFinderPairing(request.pairingPath)
    let target = try aliasFolderURL(pairing: pairing, pair: pair, rootID: request.rootID)
    let targetBefore = try aliasStat(target)
    let bookmark = try target.bookmarkData(options: .suitableForBookmarkFile,
                                           includingResourceValuesForKeys: nil, relativeTo: nil)
    let temporaryName = ".entry-" + UUID().uuidString + ".alias"
    let temporary = parent.appendingPathComponent(temporaryName)
    var temporaryIdentity: stat?
    defer {
        var current = stat()
        if let identity = temporaryIdentity,
           fstatat(parentFD, temporaryName, &current, AT_SYMLINK_NOFOLLOW) == 0,
           current.st_mode & S_IFMT == S_IFREG, sameAliasObject(identity, current) {
            // Never recursively remove an unknown replacement at this path.
            _ = unlinkat(parentFD, temporaryName, 0)
        }
    }
    try URL.writeBookmarkData(bookmark, to: temporary)
    let written = openat(parentFD, temporaryName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard written >= 0 else { throw aliasError("无法核对已生成的归档入口。") }
    defer { close(written) }
    var created = stat()
    guard fstat(written, &created) == 0, created.st_mode & S_IFMT == S_IFREG,
          created.st_nlink == 1, created.st_uid == getuid() else {
        throw aliasError("未能生成有效的 Finder 文件夹替身。")
    }
    temporaryIdentity = created
    guard fchown(written, getuid(), getgid()) == 0, fchmod(written, 0o644) == 0,
          fstat(written, &created) == 0 else { throw aliasError("无法保存归档入口的本机权限。") }
    temporaryIdentity = created
    guard created.st_mode & S_IFMT == S_IFREG, created.st_nlink == 1, created.st_uid == getuid(),
          (try temporary.resourceValues(forKeys: [.isAliasFileKey])).isAliasFile == true else {
        throw aliasError("未能生成有效的 Finder 文件夹替身。")
    }
    let resolved = try URL(resolvingAliasFileAt: temporary, options: [.withoutUI, .withoutMounting])
    guard sameAliasObject(targetBefore, try aliasStat(target)),
          sameAliasObject(targetBefore, try aliasStat(resolved)),
          sameAliasObject(parentBefore, try aliasStat(parent)) else {
        throw aliasError("归档文件夹或入口暂存位置发生变化。")
    }
    let marker = try JSONEncoder().encode(AliasMarker(version: 1, archiveID: pair.archiveID, rootID: request.rootID))
    let tagged = marker.withUnsafeBytes { buffer in
        fsetxattr(written, aliasMarkerName, buffer.baseAddress, marker.count, 0, XATTR_CREATE)
    }
    guard tagged == 0 else { throw aliasError("无法保存归档入口标识。") }
    guard fsync(written) == 0 else { throw aliasError("归档入口尚未安全保存。") }
    guard renameatx_np(parentFD, temporaryName, parentFD, destination.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else {
        throw aliasError("归档入口暂存位置已改变或被占用。")
    }
    let result = try aliasStat(destination)
    guard sameAliasObject(created, result), sameAliasObject(parentBefore, try aliasStat(parent)) else {
        throw aliasError("归档入口在保存期间发生变化。")
    }
    return try JSONEncoder().encode(AliasResult(version: 1, created: true, bytes: Int64(result.st_size),
                                               fileMetadataVersion: 1))
}

private func inspectFolderAlias() throws -> Data {
    let request = try readAliasRequest()
    let destination = URL(fileURLWithPath: request.destination, isDirectory: false)
    guard destination.path == request.destination else { throw aliasError("恢复入口路径无效。") }
    let parentFD = try openAliasDirectory(destination.deletingLastPathComponent())
    defer { close(parentFD) }
    let (pairing, pair) = try readFinderPairing(request.pairingPath)
    let fd = openat(parentFD, destination.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else { throw aliasError("不能读取已有归档入口。") }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { handle.closeFile() }
    var before = stat()
    guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
          before.st_uid == getuid(), before.st_gid == getgid(), before.st_nlink == 1,
          before.st_mode & 0o7777 == 0o644, before.st_flags & ~UInt32(UF_HIDDEN) == 0,
          before.st_size > 0, before.st_size <= 1024 * 1024,
          (try destination.resourceValues(forKeys: [.isAliasFileKey])).isAliasFile == true else {
        throw aliasError("已有项目不是可安全替换的本程序文件夹入口。")
    }
    if let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) {
        acl_free(UnsafeMutableRawPointer(acl))
        throw aliasError("归档入口含扩展访问权限，已保留。")
    }
    guard errno == ENOENT || errno == ENOATTR || errno == ENOTSUP else {
        throw aliasError("无法核对归档入口的访问权限。")
    }
    let size = flistxattr(fd, nil, 0, 0)
    guard size >= 0, size <= 65536 else { throw aliasError("归档入口属性无效。") }
    var names = [UInt8](repeating: 0, count: max(size, 1))
    let count = names.withUnsafeMutableBytes { flistxattr(fd, $0.baseAddress?.assumingMemoryBound(to: Int8.self), size, 0) }
    guard count >= 0, count <= size else { throw aliasError("归档入口属性发生变化。") }
    let allowed: Set<String> = [aliasMarkerName, "com.apple.FinderInfo", "com.apple.macl", "com.apple.provenance"]
    for raw in names.prefix(count).split(separator: 0) {
        guard let name = String(bytes: raw, encoding: .utf8), allowed.contains(name) else {
            throw aliasError("已有入口带有标签、资源叉或其他属性，已保留。")
        }
        if name == "com.apple.FinderInfo" && fgetxattr(fd, name, nil, 0, 0, 0) != 32 {
            throw aliasError("已有入口的 Finder 属性无效。")
        }
    }
    let markerSize = fgetxattr(fd, aliasMarkerName, nil, 0, 0, 0)
    guard markerSize > 0, markerSize < 2048 else { throw aliasError("已有入口缺少归档标识。") }
    var markerData = Data(count: markerSize)
    let read = markerData.withUnsafeMutableBytes { fgetxattr(fd, aliasMarkerName, $0.baseAddress, markerSize, 0, 0) }
    guard read == markerSize,
          let fields = try JSONSerialization.jsonObject(with: markerData) as? [String: Any],
          Set(fields.keys) == Set(["version", "archiveID", "rootID"]) else {
        throw aliasError("已有入口的归档标识无效。")
    }
    let marker = try JSONDecoder().decode(AliasMarker.self, from: markerData)
    guard marker.version == 1, marker.archiveID == pair.archiveID, marker.rootID == request.rootID else {
        throw aliasError("已有入口属于其他归档，已保留。")
    }
    // Reading bookmark data through our descriptor avoids path replacement and
    // never saves the refreshed bookmark, even when its former URL is stale.
    let bookmark = try URL.bookmarkData(withContentsOf: URL(fileURLWithPath: "/dev/fd/" + String(fd)))
    var stale = false
    let resolved = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                           relativeTo: nil, bookmarkDataIsStale: &stale)
    let resolvedStat = try aliasStat(resolved)
    func verifiedTarget(legacy: Bool) throws -> (URL, stat) {
        let url = try aliasFolderURL(pairing: pairing, pair: pair, rootID: request.rootID, inspectLegacyGoogle: legacy)
        let info = try aliasStat(url)
        guard sameAliasObject(info, resolvedStat) else { throw aliasError("已有入口指向另一位置，已保留。") }
        return (url, info)
    }
    let target: URL, targetStat: stat
    do {
        (target, targetStat) = try verifiedTarget(legacy: false)
    } catch {
        // Only inspection of an existing, marked Google bookmark can consult
        // the historical host. That command cannot register or change a domain.
        guard pair.provider == .google,
              let legacy = try? verifiedTarget(legacy: true) else { throw error }
        (target, targetStat) = legacy
    }
    handle.seek(toFileOffset: 0)
    let raw = handle.readData(ofLength: Int(before.st_size) + 1)
    var after = stat()
    guard raw.count == Int(before.st_size), fstat(fd, &after) == 0,
          sameAliasObject(before, after), sameAliasObject(before, try aliasStat(destination)),
          before.st_size == after.st_size, before.st_flags == after.st_flags,
          before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
          before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
          before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
          before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
        throw aliasError("已有入口在核对期间发生变化，已保留。")
    }
    let hash = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
    return try JSONEncoder().encode(AliasInspection(version: 1, valid: true, sha256: hash,
                                                   bytes: Int64(raw.count), folderPath: target.path,
                                                   folderDevice: UInt64(targetStat.st_dev), folderInode: UInt64(targetStat.st_ino)))
}

// This mode has no NSApplication, windows, services, or writes outside its private stage.
func runFolderAliasCommandIfRequested() {
    runFileEntriesCommandIfRequested()
    let arguments = Array(CommandLine.arguments.dropFirst())
    guard arguments == ["--prepare-folder-alias"] || arguments == ["--inspect-folder-alias"] else { return }
    do {
        let result = try (arguments[0] == "--prepare-folder-alias" ? prepareFolderAlias() : inspectFolderAlias())
        FileHandle.standardOutput.write(result)
        FileHandle.standardOutput.write(Data("\n".utf8))
        exit(0)
    } catch {
        FileHandle.standardError.write(Data(("准备本地归档入口失败：" + error.localizedDescription + "\n").utf8))
        exit(1)
    }
}
