import Foundation
import Darwin

enum ArchiveProvider: String, Codable, Hashable {
    case baidu, google

    var displayName: String { return self == .baidu ? "百度网盘" : "Google Drive" }
}

private func allocationError(_ message: String) -> NSError {
    return NSError(domain: "FolderArchiveAllocation", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

// Recording directory ancestors also identifies a source under a renamed parent,
// even if the source itself was recreated. Siblings keep separate allocations.
private struct ArchiveDirectoryAnchor: Codable, Equatable {
    let depth: Int
    let device: UInt64
    let inode: UInt64
    let volume: UUID?

    func refersTo(_ other: ArchiveDirectoryAnchor) -> Bool {
        guard inode == other.inode else { return false }
        if let a = volume, let b = other.volume { return a == b }
        return device == other.device
    }
}

struct ArchiveSourceBinding: Codable, Equatable {
    let path: String
    private let physicalPath: String
    private let caseSensitive: Bool
    private let anchors: [ArchiveDirectoryAnchor]

    static func capture(_ url: URL) throws -> ArchiveSourceBinding {
        let chain = try SyncRoots.ancestry(url)
        guard let selected = chain.last, let resolved = realpath(url.path, nil) else {
            throw allocationError("无法确认所选文件夹的实际位置。")
        }
        defer { free(resolved) }
        let physical = String(cString: resolved)
        let identity = try FolderJob.identity(URL(fileURLWithPath: physical))
        guard identity == (selected.device, selected.inode) else {
            throw allocationError("所选文件夹在核对期间发生变化，请重新选择。")
        }

        var anchors: [ArchiveDirectoryAnchor] = []
        var volumes: [UInt64: UUID] = [:]
        var checked = Set<UInt64>()
        var sensitive = false
        for (index, root) in chain.enumerated() {
            if checked.insert(root.device).inserted {
                let location = URL(fileURLWithPath: root.path, isDirectory: true)
                let info = try? location.resourceValues(forKeys: [.volumeSupportsPersistentIDsKey, .volumeUUIDStringKey,
                                                                  .volumeSupportsCaseSensitiveNamesKey])
                if info?.volumeSupportsPersistentIDs == true, let value = info?.volumeUUIDString,
                   value != "00000000-0000-0000-0000-000000000000" {
                    volumes[root.device] = UUID(uuidString: value)
                }
                if root.device == selected.device {
                    sensitive = info?.volumeSupportsCaseSensitiveNames == true
                }
            }
            anchors.append(ArchiveDirectoryAnchor(depth: index + 1, device: root.device, inode: root.inode,
                                                   volume: volumes[root.device]))
        }
        return ArchiveSourceBinding(path: url.path, physicalPath: physical, caseSensitive: sensitive, anchors: anchors)
    }

    var identity: (UInt64, UInt64)? {
        guard let last = anchors.last, last.depth == Self.parts(path).count else { return nil }
        return (last.device, last.inode)
    }

    static func restoreTarget(_ url: URL) throws -> ArchiveSourceBinding {
        let parts = url.pathComponents
        guard url.isFileURL, parts.first == "/", parts.count > 1,
              !parts.contains("."), !parts.contains("..") else { throw allocationError("请选择有效的本机恢复位置。") }
        var prefix = url
        var suffix: [String] = []
        while prefix.pathComponents.count > 1 {
            var info = stat()
            if lstat(prefix.path, &info) == 0 {
                if info.st_mode & S_IFMT == S_IFDIR {
                    let existing = try capture(prefix)
                    if suffix.isEmpty { return existing }
                    let physical = ([existing.physicalPath] + suffix.reversed()).joined(separator: "/")
                    return ArchiveSourceBinding(path: url.path, physicalPath: physical,
                                                caseSensitive: existing.caseSensitive, anchors: existing.anchors)
                }
                // Earlier versions can leave an authenticated Finder alias at
                // the exact destination. Its target is never traversed here;
                // the restore worker verifies the alias before replacing it.
                let aliasAtLeaf = suffix.isEmpty && info.st_mode & S_IFMT == S_IFREG &&
                    (try? prefix.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile) == true
                guard aliasAtLeaf else { throw allocationError("恢复位置含有文件或符号链接，请选择实际目录。") }
            } else if errno != ENOENT {
                throw allocationError("无法核对恢复位置，请检查目录权限。")
            }
            suffix.append(prefix.lastPathComponent)
            prefix.deleteLastPathComponent()
        }
        throw allocationError("没有找到可核对的本机恢复父目录。")
    }

    fileprivate static func recorded(for job: FolderJob) -> ArchiveSourceBinding {
        if let captured = job.sourceBinding { return captured }
        let components = parts(job.path)
        var known: [ArchiveDirectoryAnchor] = []
        if let root = job.releaseRoot ?? job.copyRoot {
            let prefix = parts(root.path)
            if prefix.count < components.count && components.starts(with: prefix) {
                known.append(ArchiveDirectoryAnchor(depth: prefix.count, device: root.device, inode: root.inode, volume: nil))
            }
        }
        known.append(ArchiveDirectoryAnchor(depth: components.count, device: job.device, inode: job.inode, volume: nil))
        // Historical records have no volume case policy. The live source's
        // policy still distinguishes genuinely different names on sensitive volumes.
        return ArchiveSourceBinding(path: job.path, physicalPath: job.path, caseSensitive: true, anchors: known)
    }

    private static func parts(_ path: String) -> [String] {
        return path.split(separator: "/").map(String.init)
    }

    fileprivate func matches(_ other: ArchiveSourceBinding, includeDescendants: Bool) -> Bool {
        let left = Self.parts(path), right = Self.parts(other.path)
        func related(_ a: ArraySlice<String>, _ b: ArraySlice<String>) -> Bool {
            if !includeDescendants && a.count != b.count { return false }
            let count = min(a.count, b.count)
            return zip(a.prefix(count), b.prefix(count)).allSatisfy { l, r in
                return l == r || (!(caseSensitive && other.caseSensitive) && l.caseInsensitiveCompare(r) == .orderedSame)
            }
        }
        if related(left[...], right[...]) || related(Self.parts(physicalPath)[...], Self.parts(other.physicalPath)[...]) {
            return true
        }
        for a in anchors where a.depth > 0 && a.depth <= left.count {
            for b in other.anchors where b.depth > 0 && b.depth <= right.count && a.refersTo(b) {
                if related(left.dropFirst(a.depth), right.dropFirst(b.depth)) { return true }
            }
        }
        return false
    }
}

enum ProviderAllocation {
    static func boundProvider(for source: ArchiveSourceBinding, jobs: [FolderJob],
                              restores: [ArchiveRestoreReservation]) throws -> ArchiveProvider? {
        var owners = Set<ArchiveProvider>()
        for job in jobs where !owners.contains(job.provider) && source.matches(.recorded(for: job), includeDescendants: true) {
            owners.insert(job.provider)
        }
        for allocation in restores where !owners.contains(allocation.provider) && source.matches(allocation.source, includeDescendants: true) {
            owners.insert(allocation.provider)
        }
        guard owners.count <= 1 else {
            throw allocationError("所选范围包含已分别分配给百度网盘和 Google Drive 的文件夹。请分别选择各自的归档目录。")
        }
        return owners.first
    }

    static func requireAvailable(_ source: ArchiveSourceBinding, provider: ArchiveProvider, jobs: [FolderJob],
                                 restores: [ArchiveRestoreReservation]) throws {
        if let owner = try boundProvider(for: source, jobs: jobs, restores: restores), owner != provider {
            throw allocationError("所选文件夹或其中一部分已分配给" + owner.displayName + "。请在原网盘继续归档。")
        }
    }

    static func sameSource(_ source: ArchiveSourceBinding, as job: FolderJob) -> Bool {
        return source.matches(.recorded(for: job), includeDescendants: false)
    }
}

struct ArchiveRestoreReservation: Codable, Equatable {
    let provider: ArchiveProvider
    let source: ArchiveSourceBinding
}
