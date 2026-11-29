import Foundation
import CryptoKit
import Darwin

let fetchTicketExtension = "baidufetch"
let fetchApplicationID = "com.localtest.BaiduSelectedFolders"

struct FetchTicket: Decodable {
    let version: Int
    let archiveID: String
    let jobID: String
    let itemID: String
    let mac: String
}
struct FetchOriginalResult: Decodable {
    let version: Int
    let itemID: String
    let path: String
    let device: UInt64
    let inode: UInt64
    let reused: Bool
}
private struct FetchPairing: Decodable { let archiveID: String; let token: String }

private func fetchTicketError(_ text: String) -> NSError {
    return NSError(domain: "BaiduArchiveFetchTicket", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
}

// The production app has one fixed identity. QA builds are made from a separate
// temporary source copy, never by accepting a runtime support-path override.
func ticketApplicationSupportRoot() throws -> URL {
    guard Bundle.main.bundleIdentifier == fetchApplicationID,
          let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
        throw fetchTicketError("无法确认归档应用身份。")
    }
    return base.appendingPathComponent(fetchApplicationID, isDirectory: true)
}

func fetchPathParts(_ path: String) throws -> [String] {
    guard path.hasPrefix("/"), path.utf8.count <= 16384, !path.utf8.contains(0) else {
        throw fetchTicketError("文件入口路径无效。")
    }
    let parts = path.components(separatedBy: "/")
    guard parts.count > 1, parts.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
        throw fetchTicketError("文件入口路径含无效组件。")
    }
    return Array(parts.dropFirst())
}

private func fetchOpenDirectory(_ parts: [String]) throws -> Int32 {
    var current = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard current >= 0 else { throw fetchTicketError("无法核对文件入口目录。") }
    for part in parts {
        let next = openat(current, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        close(current)
        guard next >= 0 else { throw fetchTicketError("文件入口目录已改变或包含符号链接。") }
        current = next
    }
    return current
}

private func fetchPrivateDirectory(_ url: URL) throws {
    let fd = try fetchOpenDirectory(fetchPathParts(url.path)); defer { close(fd) }
    var value = stat()
    guard fstat(fd, &value) == 0, value.st_uid == getuid(), value.st_mode & 0o7777 == 0o700 else {
        throw fetchTicketError("文件入口目录不符合私有权限要求。")
    }
}

private func fetchReadFile(_ url: URL, exactMode: mode_t?) throws -> Data {
    let parts = try fetchPathParts(url.path)
    let parent = try fetchOpenDirectory(Array(parts.dropLast())); defer { close(parent) }
    let fd = openat(parent, parts.last!, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw fetchTicketError("无法读取本机文件入口。") }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true); defer { handle.closeFile() }
    var before = stat(), after = stat(), named = stat()
    guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
          before.st_uid == getuid(), before.st_nlink == 1,
          before.st_flags & 0x40000000 == 0, before.st_size > 0, before.st_size <= 16384,
          exactMode == nil || before.st_mode & 0o7777 == exactMode! else {
        throw fetchTicketError("本机文件入口类型或权限无效。")
    }
    let data = handle.readData(ofLength: Int(before.st_size) + 1)
    guard data.count == Int(before.st_size), fstat(fd, &after) == 0,
          fstatat(parent, parts.last!, &named, AT_SYMLINK_NOFOLLOW) == 0,
          before.st_dev == after.st_dev, before.st_ino == after.st_ino,
          before.st_dev == named.st_dev, before.st_ino == named.st_ino,
          before.st_size == after.st_size, before.st_mode == after.st_mode,
          before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
          before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
          before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
          before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
        throw fetchTicketError("本机文件入口在读取期间发生变化。")
    }
    return data
}

func fetchTicketLibraryID(_ url: URL) throws -> String {
    let support = try ticketApplicationSupportRoot()
    try fetchPrivateDirectory(support)
    let prefix = try fetchPathParts(support.path)
    let parts = try fetchPathParts(url.path)
    guard parts.count == prefix.count + 4, Array(parts.prefix(prefix.count)) == prefix,
          parts[prefix.count + 1] == "FetchTickets" else {
        throw fetchTicketError("这个文件入口不属于当前归档应用。")
    }
    let id = parts[prefix.count]
    guard UUID(uuidString: id)?.uuidString.lowercased() == id else {
        throw fetchTicketError("请先连接这个文件原来的归档库。")
    }
    return id
}

func verifyConfiguredFetchLibrary(_ id: String) throws {
    let support = try ticketApplicationSupportRoot()
    try fetchPrivateDirectory(support)
    let matches = ["settings.json", "google-settings.json"].filter { name in
        guard let raw = try? fetchReadFile(support.appendingPathComponent(name), exactMode: nil),
              let object = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else { return false }
        return object["archiveID"] as? String == id
    }
    guard UUID(uuidString: id)?.uuidString.lowercased() == id, matches.count == 1 else {
        throw fetchTicketError("请先连接这个文件原来的归档库。")
    }
}

func readFetchTicket(_ url: URL, libraryID: String) throws -> FetchTicket {
    let support = try ticketApplicationSupportRoot()
    let supportParts = try fetchPathParts(support.path), parts = try fetchPathParts(url.path)
    guard parts.count == supportParts.count + 4, Array(parts.prefix(supportParts.count)) == supportParts,
          parts[supportParts.count] == libraryID, parts[supportParts.count + 1] == "FetchTickets" else {
        throw fetchTicketError("这个文件入口不属于当前归档应用。")
    }
    let jobID = parts[supportParts.count + 2]
    guard UUID(uuidString: libraryID)?.uuidString.lowercased() == libraryID,
          UUID(uuidString: jobID)?.uuidString == jobID else { throw fetchTicketError("文件入口标识无效。") }
    let libraryRoot = support.appendingPathComponent(libraryID)
    for directory in [support, libraryRoot, libraryRoot.appendingPathComponent("FetchTickets"), url.deletingLastPathComponent()] {
        try fetchPrivateDirectory(directory)
    }
    let raw = try fetchReadFile(url, exactMode: 0o600)
    guard let object = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
          Set(object.keys) == Set(["version", "archiveID", "jobID", "itemID", "mac"]) else {
        throw fetchTicketError("文件入口内容无效。")
    }
    let ticket = try JSONDecoder().decode(FetchTicket.self, from: raw)
    func hex(_ value: String) -> Data? {
        guard value.utf8.count == 64, value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        let bytes = Array(value.utf8)
        func nibble(_ v: UInt8) -> UInt8 { return v <= 57 ? v - 48 : v - 87 }
        return Data(stride(from: 0, to: bytes.count, by: 2).map { nibble(bytes[$0]) * 16 + nibble(bytes[$0 + 1]) })
    }
    guard ticket.version == 1, ticket.archiveID == libraryID, ticket.jobID == jobID,
          hex(ticket.itemID) != nil, url.lastPathComponent == ticket.itemID + "." + fetchTicketExtension,
          let mac = hex(ticket.mac) else { throw fetchTicketError("文件入口内容与本机位置不一致。") }
    let pairing = try JSONDecoder().decode(FetchPairing.self,
        from: fetchReadFile(libraryRoot.appendingPathComponent("pairing.json"), exactMode: 0o600))
    guard pairing.archiveID == libraryID, let key = hex(pairing.token) else { throw fetchTicketError("本机归档连接无效。") }
    let message = Data(("baidu-fetch-ticket-v1\n" + libraryID + "\n" + jobID + "\n" + ticket.itemID).utf8)
    guard HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: message, using: SymmetricKey(data: key)) else {
        throw fetchTicketError("文件入口身份校验失败，已保留原位置项目。")
    }
    return ticket
}

func checkedFetchedFile(_ result: FetchOriginalResult, ticket: FetchTicket, job: FolderJob) throws -> URL {
    let rootParts = try fetchPathParts(job.path), parts = try fetchPathParts(result.path)
    guard result.version == 1, result.itemID == ticket.itemID, parts.count > rootParts.count,
          Array(parts.prefix(rootParts.count)) == rootParts else { throw fetchTicketError("取回结果不属于这个原文件夹。") }
    let relative = Array(parts.dropFirst(rootParts.count))
    let logical = job.cloudRelativePath + "/" + relative.joined(separator: "/")
    let id = SHA256.hash(data: Data(logical.utf8)).map { String(format: "%02x", $0) }.joined()
    guard id == ticket.itemID else { throw fetchTicketError("取回文件的目录关系与归档标识不同。") }
    let root = try fetchOpenDirectory(rootParts); defer { close(root) }
    var rootInfo = stat()
    guard fstat(root, &rootInfo) == 0, UInt64(rootInfo.st_dev) == job.device, UInt64(rootInfo.st_ino) == job.inode else {
        throw fetchTicketError("原文件夹已经移动或被替换。")
    }
    let parent = try fetchOpenDirectory(Array(parts.dropLast())); defer { close(parent) }
    var value = stat()
    guard fstatat(parent, parts.last!, &value, AT_SYMLINK_NOFOLLOW) == 0,
          value.st_mode & S_IFMT == S_IFREG, value.st_flags & 0x40000000 == 0,
          UInt64(value.st_dev) == result.device, UInt64(value.st_ino) == result.inode else {
        throw fetchTicketError("取回后的文件已经改变，未自动打开。")
    }
    let url = URL(fileURLWithPath: result.path)
    guard (try url.resourceValues(forKeys: [.isAliasFileKey])).isAliasFile != true else {
        throw fetchTicketError("取回结果仍是替身，未再次跳转。")
    }
    return url
}
