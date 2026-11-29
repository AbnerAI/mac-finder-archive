import Foundation
import Darwin

private func rootError(_ text: String) -> NSError {
    return NSError(domain: "FolderArchiveSyncRoots", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
}

private extension ReleaseRoot {
    init(path: String, device: UInt64, inode: UInt64) {
        self.path = path
        self.device = device
        self.inode = inode
    }

    func sameDirectory(as other: ReleaseRoot) -> Bool {
        return device == other.device && inode == other.inode
    }
}

private struct SavedSyncRoot: Codable {
    let path: String
    let device: UInt64
    let inode: UInt64
    let volumeUUID: UUID?

    init(_ root: ReleaseRoot) {
        path = root.path
        device = root.device
        inode = root.inode
        volumeUUID = Self.volumeID(path)
    }

    var binding: ReleaseRoot { return ReleaseRoot(path: path, device: device, inode: inode) }

    private static func volumeID(_ path: String) -> UUID? {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        guard let info = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeSupportsPersistentIDsKey]),
              info.volumeSupportsPersistentIDs == true, let uuid = info.volumeUUIDString,
              uuid != "00000000-0000-0000-0000-000000000000" else { return nil }
        return UUID(uuidString: uuid)
    }

    func identifies(_ current: ReleaseRoot) -> Bool {
        guard inode == current.inode else { return false }
        if let uuid = volumeUUID { return Self.volumeID(current.path) == uuid }
        return device == current.device
    }
}

struct SyncRoots {
    private let file: URL
    private var records: [SavedSyncRoot]
    var roots: [ReleaseRoot] { return records.map { $0.binding } }

    init(directory: URL) throws {
        file = directory.appendingPathComponent("sync-roots.json")
        records = try Self.read(file)
    }

    private static func read(_ file: URL) throws -> [SavedSyncRoot] {
        let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 {
            if errno == ENOENT { return [] }
            throw rootError("无法读取已保存的同步盘根目录。")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw rootError("同步盘根目录设置文件无效。")
        }
        let saved = try JSONDecoder().decode([SavedSyncRoot].self, from: handle.readDataToEndOfFile())
        var paths = Set<String>()
        for root in saved {
            let parts = root.path.split(separator: "/")
            guard root.path.hasPrefix("/"), !parts.isEmpty, !parts.contains(".."), !parts.contains("."),
                  paths.insert(root.path).inserted else {
                throw rootError("已保存的同步盘根目录无效。")
            }
        }
        return saved
    }

    private mutating func change(_ edit: (inout [SavedSyncRoot]) throws -> Void) throws {
        let fd = open(file.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw rootError("无法保存同步盘根目录。") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw rootError("无法锁定同步盘根目录设置。") }
        var updated = try Self.read(file)
        try edit(&updated)
        try JSONEncoder().encode(updated).write(to: file, options: .atomic)
        records = updated
    }

    // Open each component relative to its checked parent. Keep the user's spelling
    // on every returned prefix for the archive worker's relative path calculation.
    private static func ancestry(_ folder: URL) throws -> [ReleaseRoot] {
        let components = folder.pathComponents
        guard folder.isFileURL, components.first == "/", components.count > 1,
              !components.contains(".."), !components.contains(".") else {
            throw rootError("请选择磁盘上的文件夹，不能选择整个系统的根目录。")
        }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = open("/", flags)
        guard fd >= 0 else { throw rootError("无法检查所选目录。") }
        defer { close(fd) }
        var path = ""
        var result: [ReleaseRoot] = []
        for part in components.dropFirst() {
            let next = openat(fd, part, flags)
            guard next >= 0 else { throw rootError("无法访问目录或路径经过符号链接，请重新选择实际目录。") }
            close(fd)
            fd = next
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw rootError("无法确认所选目录的身份。") }
            path += "/" + part
            result.append(ReleaseRoot(path: path, device: UInt64(UInt32(bitPattern: info.st_dev)), inode: UInt64(info.st_ino)))
        }
        return result
    }

    private static func selected(_ url: URL) throws -> ReleaseRoot {
        guard let result = try ancestry(url).last else { throw rootError("请选择本机文件夹。") }
        return result
    }

    // Same spelling, or two spellings proved to name the same directory on this volume.
    private static func matchesPath(_ path: String, _ current: ReleaseRoot) -> Bool {
        if path == current.path { return true }
        guard path.caseInsensitiveCompare(current.path) == .orderedSame,
              let actual = try? selected(URL(fileURLWithPath: path)) else { return false }
        return actual.sameDirectory(as: current)
    }

    func isRemembered(_ binding: ReleaseRoot) -> Bool {
        return records.contains { Self.matchesPath($0.path, binding) && $0.identifies(binding) }
    }

    func explicitRoot(_ candidate: URL, for folder: URL) throws -> ReleaseRoot {
        let choice = try Self.selected(candidate)
        let ancestors = try Self.ancestry(folder).dropLast()
        guard let binding = ancestors.last(where: { $0.sameDirectory(as: choice) }) else {
            throw rootError("请选择所归档文件夹的上级目录作为根目录。")
        }
        return binding
    }

    func resolve(folder: URL, releasing: Bool = true) throws -> ReleaseRoot {
        let ancestors = try Self.ancestry(folder)
        if releasing, let source = ancestors.last {
            for record in records {
                let components = record.path.split(separator: "/")
                if components.count > ancestors.count {
                    let prefix = "/" + components.prefix(ancestors.count).joined(separator: "/")
                    if Self.matchesPath(prefix, source) {
                        throw rootError("所选文件夹包含已保存的同步盘根目录。请选择其中要释放的子文件夹。")
                    }
                }
            }
        }
        for (index, current) in ancestors.enumerated().reversed() {
            for saved in records {
                guard Self.matchesPath(saved.path, current) else {
                    if saved.identifies(current) {
                        throw rootError("已保存的同步盘根目录可能已移动。请在「同步盘根目录」中重新指定：" + saved.path)
                    }
                    continue
                }
                guard saved.identifies(current) else {
                    throw rootError("已保存的同步盘根目录已被替换。请在「同步盘根目录」中重新指定：" + saved.path)
                }
                if index == ancestors.count - 1 {
                    if releasing { throw rootError("所选文件夹本身是已保存的同步盘根目录。请选择其下需要释放的文件夹。") }
                    continue
                }
                return current
            }
        }
        guard ancestors.count >= 2 else {
            throw rootError("该文件夹的上一级是系统根目录，请选择需要归档的子文件夹。")
        }
        return ancestors[ancestors.count - 2]
    }

    mutating func remember(_ folder: URL) throws {
        let choice = try Self.selected(folder)
        try change { entries in
            entries.removeAll { Self.matchesPath($0.path, choice) || $0.identifies(choice) }
            entries.append(SavedSyncRoot(choice))
        }
    }

    mutating func replace(old: ReleaseRoot, with folder: URL) throws {
        let choice = try Self.selected(folder)
        try change { entries in
            guard entries.contains(where: { $0.binding == old }) else {
                throw rootError("这个根目录的设置已改变，请重新打开根目录列表。")
            }
            entries.removeAll { $0.binding == old || Self.matchesPath($0.path, choice) || $0.identifies(choice) }
            entries.append(SavedSyncRoot(choice))
        }
    }

    mutating func forget(_ root: ReleaseRoot) throws {
        try change { entries in
            guard entries.contains(where: { $0.binding == root }) else {
                throw rootError("这个根目录的设置已改变，请重新打开根目录列表。")
            }
            entries.removeAll { $0.binding == root }
        }
    }
}
