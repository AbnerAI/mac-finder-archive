import Foundation
import Darwin
import CryptoKit

private struct FileEntryItem: Decodable { let id: String; let parts: [String] }
private struct FileEntryRequest: Decodable {
    let version: Int
    let ticketRoot: String
    let staging: String
    let items: [FileEntryItem]
}
private struct FileEntryResult: Encodable { let version: Int; let count: Int; let bookmarks: [String: String] }

private func fileEntryError(_ text: String) -> NSError {
    return NSError(domain: "BaiduArchiveFileEntries", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
}

private func entrySameObject(_ first: stat, _ second: stat) -> Bool {
    return first.st_dev == second.st_dev && first.st_ino == second.st_ino &&
        first.st_mode & S_IFMT == second.st_mode & S_IFMT
}

private func entryComponents(_ path: String) throws -> [String] {
    guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw fileEntryError("目录路径无效。") }
    let parts = path.components(separatedBy: "/")
    guard parts.count > 1, parts.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
        throw fileEntryError("目录路径含无效组件。")
    }
    return Array(parts.dropFirst())
}

private func entryOpenDirectory(_ parts: [String]) throws -> Int32 {
    var fd = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw fileEntryError("无法打开目录。") }
    for part in parts {
        let next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        close(fd)
        guard next >= 0 else { throw fileEntryError("目录包含符号链接或已发生变化。") }
        fd = next
    }
    return fd
}

private func entryStatAt(_ fd: Int32, _ name: String) throws -> stat {
    var value = stat()
    guard fstatat(fd, name, &value, AT_SYMLINK_NOFOLLOW) == 0 else {
        throw fileEntryError("无法核对目录项目。")
    }
    return value
}

private func entryPathMatches(_ path: String, _ expected: stat) -> Bool {
    guard let parts = try? entryComponents(path), let fd = try? entryOpenDirectory(parts) else { return false }
    defer { close(fd) }
    var current = stat()
    return fstat(fd, &current) == 0 && entrySameObject(expected, current)
}

private func makeFileEntries() throws -> Data {
    let data = FileHandle.standardInput.readData(ofLength: 16 * 1024 * 1024 + 1)
    guard data.count <= 16 * 1024 * 1024 else { throw fileEntryError("文件替身参数过长。") }
    let request = try JSONDecoder().decode(FileEntryRequest.self, from: data)
    guard request.version == 2, request.items.count <= 50000 else { throw fileEntryError("文件替身参数无效。") }
    let cloudParts = try entryComponents(request.ticketRoot)
    let stageParts = try entryComponents(request.staging)
    let storage = try ticketApplicationSupportRoot()
    let storageParts = try entryComponents(storage.path)
    guard cloudParts.count == storageParts.count + 3,
          Array(cloudParts.prefix(storageParts.count)) == storageParts,
          cloudParts[storageParts.count + 1] == "FetchTickets",
          UUID(uuidString: cloudParts.last!)?.uuidString == cloudParts.last!,
          !(stageParts.count >= cloudParts.count && Array(stageParts.prefix(cloudParts.count)) == cloudParts) else {
        throw fileEntryError("目标必须是已连接归档库的私有文件取回入口。")
    }
    let libraryID = cloudParts[storageParts.count]
    try verifyConfiguredFetchLibrary(libraryID)
    var ids = Set<String>(), paths = Set<[String]>()
    for item in request.items {
        guard item.id.utf8.count == 64, item.id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              ids.insert(item.id).inserted, paths.insert(item.parts).inserted,
              item.parts == [item.id + "." + fetchTicketExtension],
              item.parts.joined(separator: "/").utf8.count <= 4096,
              item.parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") &&
                  !$0.utf8.contains(0) && $0.utf8.count <= 255 }) else {
            throw fileEntryError("文件替身名称或相对路径无效。")
        }
    }
    let cloudFD = try entryOpenDirectory(cloudParts)
    defer { close(cloudFD) }
    let stageFD = try entryOpenDirectory(stageParts)
    defer { close(stageFD) }
    var cloudInfo = stat(), stageInfo = stat()
    guard fstat(cloudFD, &cloudInfo) == 0, cloudInfo.st_uid == getuid(),
          fstat(stageFD, &stageInfo) == 0, stageInfo.st_uid == getuid(),
          stageInfo.st_mode & 0o7777 == 0o700,
          !entrySameObject(cloudInfo, stageInfo) else {
        throw fileEntryError("文件替身需要当前用户拥有的私有暂存目录。")
    }
    // Foundation serializes native Finder bookmark files differently from raw
    // bookmarkData. Generate that format in an exclusively created private
    // scratch directory, then copy only its alias body and FinderInfo into an
    // O_EXCL-created output. No existing output is ever opened for writing.
    let scratchName = ".native-file-alias-" + UUID().uuidString
    guard mkdirat(stageFD, scratchName, 0o700) == 0 else { throw fileEntryError("无法创建私有替身暂存目录。") }
    let scratchFD = openat(stageFD, scratchName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard scratchFD >= 0 else { throw fileEntryError("无法打开替身暂存目录。") }
    defer { close(scratchFD) }
    var scratchInfo = stat()
    guard fstat(scratchFD, &scratchInfo) == 0, scratchInfo.st_uid == getuid(),
          scratchInfo.st_mode & 0o7777 == 0o700 else { throw fileEntryError("替身暂存目录身份无效。") }
    let scratchURL = URL(fileURLWithPath: request.staging, isDirectory: true).appendingPathComponent(scratchName)
    let cloudURL = URL(fileURLWithPath: request.ticketRoot, isDirectory: true)
    let stageURL = URL(fileURLWithPath: request.staging, isDirectory: true)
    var receipts = [String: String]()

    for item in request.items {
        guard entryPathMatches(request.ticketRoot, cloudInfo), entryPathMatches(request.staging, stageInfo) else {
            throw fileEntryError("归档目录或暂存目录已更换。")
        }
        var parentFD = dup(cloudFD)
        guard parentFD >= 0 else { throw fileEntryError("无法核对云端文件目录。") }
        defer { close(parentFD) }
        for part in item.parts.dropLast() {
            let next = openat(parentFD, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw fileEntryError("云端文件父目录含符号链接或已改变。") }
            close(parentFD); parentFD = next
        }
        let leaf = item.parts.last!
        let targetBefore = try entryStatAt(parentFD, leaf)
        guard targetBefore.st_mode & S_IFMT == S_IFREG else { throw fileEntryError("只可为普通文件创建文件替身。") }
        let target = item.parts.reduce(cloudURL) { $0.appendingPathComponent($1) }
        let ticket = try readFetchTicket(target, libraryID: libraryID)
        guard ticket.itemID == item.id else { throw fileEntryError("文件取回入口与待创建替身不一致。") }
        var targetPathInfo = stat()
        guard lstat(target.path, &targetPathInfo) == 0, entrySameObject(targetBefore, targetPathInfo) else {
            throw fileEntryError("云端文件路径发生变化。")
        }
        let bookmark = try target.bookmarkData(options: .suitableForBookmarkFile,
                                               includingResourceValuesForKeys: nil, relativeTo: nil)
        let native = scratchURL.appendingPathComponent(item.id)
        var occupied = stat()
        guard entrySameObject(scratchInfo, try entryStatAt(stageFD, scratchName)),
              fstatat(scratchFD, item.id, &occupied, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
            throw fileEntryError("原生替身暂存位置已改变或被占用。")
        }
        try URL.writeBookmarkData(bookmark, to: native)
        let inputFD = openat(scratchFD, item.id, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard inputFD >= 0 else { throw fileEntryError("无法读取新生成的 Finder 替身。") }
        let input = FileHandle(fileDescriptor: inputFD, closeOnDealloc: true)
        defer { input.closeFile() }
        var nativeInfo = stat()
        guard fstat(inputFD, &nativeInfo) == 0, nativeInfo.st_mode & S_IFMT == S_IFREG,
              nativeInfo.st_uid == getuid(), nativeInfo.st_nlink == 1,
              nativeInfo.st_size > 0, nativeInfo.st_size <= 1024 * 1024 else {
            throw fileEntryError("新生成的 Finder 替身无效。")
        }
        let bytes = input.readData(ofLength: Int(nativeInfo.st_size) + 1)
        var finderInfo = Data(count: 32)
        let count = finderInfo.withUnsafeMutableBytes { fgetxattr(inputFD, "com.apple.FinderInfo", $0.baseAddress, 32, 0, 0) }
        guard bytes.count == Int(nativeInfo.st_size), count == 32, finderInfo[8] & 0x80 != 0 else {
            throw fileEntryError("Finder 未生成有效的原生文件替身。")
        }
        let outputFD = openat(stageFD, item.id, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard outputFD >= 0 else { throw fileEntryError("文件替身暂存位置已被占用。") }
        let output = FileHandle(fileDescriptor: outputFD, closeOnDealloc: true)
        defer { output.closeFile() }
        output.write(bytes)
        let tagged = finderInfo.withUnsafeBytes { fsetxattr(outputFD, "com.apple.FinderInfo", $0.baseAddress, 32, 0, XATTR_CREATE) }
        guard tagged == 0, fchown(outputFD, getuid(), getgid()) == 0, fchmod(outputFD, 0o644) == 0,
              fsync(outputFD) == 0 else { throw fileEntryError("无法安全保存文件替身。") }
        let destination = stageURL.appendingPathComponent(item.id)
        guard (try destination.resourceValues(forKeys: [.isAliasFileKey])).isAliasFile == true else {
            throw fileEntryError("生成的项目不是 Finder 文件替身。")
        }
        output.seek(toFileOffset: 0)
        let saved = try URL.bookmarkData(withContentsOf: URL(fileURLWithPath: "/dev/fd/" + String(outputFD)))
        var stale = false
        let resolved = try URL(resolvingBookmarkData: saved, options: [.withoutUI, .withoutMounting],
                               relativeTo: nil, bookmarkDataIsStale: &stale)
        var resolvedInfo = stat(), outputInfo = stat()
        let targetAfter = try entryStatAt(parentFD, leaf)
        guard lstat(resolved.path, &resolvedInfo) == 0, entrySameObject(targetBefore, resolvedInfo),
              entrySameObject(targetBefore, targetAfter), targetBefore.st_size == targetAfter.st_size,
              targetBefore.st_flags & 0x40000000 == targetAfter.st_flags & 0x40000000,
              fstat(outputFD, &outputInfo) == 0, outputInfo.st_size == nativeInfo.st_size,
              entrySameObject(outputInfo, try entryStatAt(stageFD, item.id)),
              entryPathMatches(request.ticketRoot, cloudInfo), entryPathMatches(request.staging, stageInfo) else {
            throw fileEntryError("云端目标或替身在生成期间发生变化。")
        }
        output.seek(toFileOffset: 0)
        let verifiedBytes = output.readData(ofLength: Int(nativeInfo.st_size) + 1)
        guard verifiedBytes == bytes else { throw fileEntryError("文件替身书签在核对期间发生变化。") }
        receipts[item.id] = SHA256.hash(data: verifiedBytes).map { String(format: "%02x", $0) }.joined()
        guard entrySameObject(nativeInfo, try entryStatAt(scratchFD, item.id)),
              unlinkat(scratchFD, item.id, 0) == 0 else {
            throw fileEntryError("原生替身暂存文件发生变化，已保留待核对。")
        }
    }
    // Only remove our still-identical empty scratch directory. A foreign entry
    // makes rmdir fail and is retained; no recursive cleanup is performed.
    guard entrySameObject(scratchInfo, try entryStatAt(stageFD, scratchName)),
          unlinkat(stageFD, scratchName, AT_REMOVEDIR) == 0 else {
        throw fileEntryError("替身暂存目录含其他项目，已保留待核对。")
    }
    guard fsync(stageFD) == 0 else { throw fileEntryError("文件替身暂存目录尚未安全保存。") }
    return try JSONEncoder().encode(FileEntryResult(version: 2, count: request.items.count, bookmarks: receipts))
}

func runFileEntriesCommandIfRequested() {
    guard Array(CommandLine.arguments.dropFirst()) == ["--make-file-entries"] else { return }
    do {
        FileHandle.standardOutput.write(try makeFileEntries())
        FileHandle.standardOutput.write(Data("\n".utf8))
        exit(0)
    } catch {
        FileHandle.standardError.write(Data(("创建文件替身失败：" + error.localizedDescription + "\n").utf8))
        exit(1)
    }
}
