import Foundation
import Darwin

enum FolderJobState: String, Codable { case queued, running, retrying, failed, complete }

struct ReleaseRoot: Codable, Equatable {
    let path: String
    let device: UInt64
    let inode: UInt64

    init(_ folder: URL) throws {
        let (device, inode) = try FolderJob.identity(folder)
        self.path = folder.path
        self.device = device
        self.inode = inode
    }

    var cloudSource: (name: String, subpath: [String]) {
        let locations: [(FileManager.SearchPathDirectory, String)] = [
            (.desktopDirectory, "桌面"), (.documentDirectory, "文档"), (.downloadsDirectory, "下载"),
            (.picturesDirectory, "图片"), (.musicDirectory, "音乐"), (.moviesDirectory, "影片")
        ]
        let root = URL(fileURLWithPath: path).standardizedFileURL
        for (location, name) in locations {
            if let directory = FileManager.default.urls(for: location, in: .userDomainMask).first {
                let components = directory.standardizedFileURL.pathComponents
                if root.pathComponents.starts(with: components) {
                    return (name, Array(root.pathComponents.dropFirst(components.count)))
                }
            }
        }
        if root.path == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path {
            return ("个人文件夹", [])
        }
        return (root.lastPathComponent, [])
    }
}

struct FolderJob: Codable {
    let id: UUID
    let path: String
    let libraryID: String
    let device: UInt64
    let inode: UInt64
    // Older queue files omit this field. Only an explicitly confirmed job has a release root.
    let releaseRoot: ReleaseRoot?
    let copyRoot: ReleaseRoot?
    let layoutVersion: Int?
    let sourceRootName: String?
    let sourceRootSubpath: [String]?
    // Repeated checks and releases keep using the original job's journal and tickets.
    var rearchiveOf: UUID? = nil
    var state: FolderJobState
    var attempts: Int
    var nextAttempt: Date?
    var detail: String

    static func cloudPath(libraryID: String, relative: String) -> String {
        return "我的应用数据/bdpan/MacArchiveLab/我的文件夹/" + libraryID + "/原件/" + relative
    }

    var cloudRelativePath: String {
        let source = URL(fileURLWithPath: path)
        if layoutVersion == 3, let name = sourceRootName, let root = releaseRoot ?? copyRoot {
            let count = URL(fileURLWithPath: root.path).pathComponents.count
            let relative = source.pathComponents.dropFirst(count).joined(separator: "/")
            return ([name] + (sourceRootSubpath ?? []) + [relative]).joined(separator: "/")
        }
        return source.lastPathComponent
    }

    var cloudPath: String {
        return FolderJob.cloudPath(libraryID: libraryID, relative: cloudRelativePath)
    }

    static func identity(_ folder: URL) throws -> (UInt64, UInt64) {
        let values = try FileManager.default.attributesOfItem(atPath: folder.path)
        guard values[.type] as? FileAttributeType == .typeDirectory,
              let dev = values[.systemNumber] as? NSNumber, let ino = values[.systemFileNumber] as? NSNumber else {
            throw queueError("请选择本机的原文件夹。")
        }
        return (dev.uint64Value, ino.uint64Value)
    }
}

private func queueError(_ message: String) -> NSError {
    return NSError(domain: "FolderArchiveQueue", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

// The app's main thread owns the store. Commit the new list before exposing it or starting work.
final class FolderQueue {
    private let file: URL
    private var lock: Int32 = -1
    private(set) var jobs: [FolderJob] = []

    init(directory: URL) throws {
        file = directory.appendingPathComponent("folder-queue.json")
        let fd = open(directory.appendingPathComponent("folder-queue.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw queueError("无法打开本机归档队列。") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw queueError("另一个归档窗口正在管理队列。")
        }
        lock = fd
        if FileManager.default.fileExists(atPath: file.path) {
            let saved = try JSONDecoder().decode([FolderJob].self, from: Data(contentsOf: file))
            var restored = saved
            for index in restored.indices where restored[index].state == .running {
                restored[index].state = .queued
                restored[index].detail = "将重新核验上次已上传的内容。"
            }
            if restored.contains(where: { $0.state == .queued }) && saved.contains(where: { $0.state == .running }) {
                try save(restored)
            } else { jobs = saved }
        }
    }

    deinit { if lock >= 0 { close(lock) } }

    private func save(_ updated: [FolderJob]) throws {
        try JSONEncoder().encode(updated).write(to: file, options: .atomic)
        jobs = updated
    }

    func completedRelease(path: String, libraryID: String, identity: (UInt64, UInt64)) -> FolderJob? {
        // A full restore can retire the anchor and later create another one
        // at the same inode. The backend checks the latest job against the
        // actual anchor before authorizing any replacement.
        return jobs.last { $0.libraryID == libraryID && $0.path == path &&
            ($0.device, $0.inode) == identity && $0.state == .complete &&
            $0.releaseRoot != nil && $0.rearchiveOf == nil }
    }

    func submit(_ folder: URL, libraryID: String, releaseRoot: ReleaseRoot? = nil,
                confirmedIdentity: (UInt64, UInt64)? = nil, copyRoot: ReleaseRoot? = nil,
                priorArchive: FolderJob? = nil) throws -> UUID {
        guard releaseRoot == nil || confirmedIdentity != nil else { throw queueError("请先确认要释放的文件夹。") }
        guard releaseRoot == nil || copyRoot == nil else { throw queueError("归档任务只可使用一个根目录。") }
        let (dev, ino) = try FolderJob.identity(folder)
        if let expected = confirmedIdentity, (dev, ino) != expected {
            throw queueError("所选文件夹在确认期间发生变化，请重新选择。")
        }
        if let prior = priorArchive {
            guard completedRelease(path: folder.path, libraryID: libraryID, identity: (dev, ino))?.id == prior.id,
                  (releaseRoot ?? copyRoot) == prior.releaseRoot else {
                throw queueError("原归档记录已改变，请在 Finder 中重新选择。")
            }
        }
        if let old = jobs.first(where: { $0.libraryID == libraryID && $0.path == folder.path &&
            $0.device == dev && $0.inode == ino && [.queued, .running, .retrying].contains($0.state) }) {
            guard old.releaseRoot == releaseRoot && old.copyRoot == copyRoot,
                  old.rearchiveOf == nil || old.rearchiveOf == priorArchive?.id else {
                throw queueError("这个文件夹已有不同归档方式或根目录的任务，请先等该任务结束。")
            }
            return old.id
        }
        let source = (releaseRoot ?? copyRoot)?.cloudSource
        let layoutVersion = priorArchive == nil ? (source == nil ? nil : 3) : priorArchive?.layoutVersion
        let sourceRootName = priorArchive == nil ? source?.name : priorArchive?.sourceRootName
        let sourceRootSubpath = priorArchive == nil ? source?.subpath : priorArchive?.sourceRootSubpath
        let job = FolderJob(id: UUID(), path: folder.path, libraryID: libraryID, device: dev, inode: ino,
                            releaseRoot: releaseRoot, copyRoot: copyRoot, layoutVersion: layoutVersion,
                            sourceRootName: sourceRootName, sourceRootSubpath: sourceRootSubpath, rearchiveOf: priorArchive?.id,
                            state: .queued, attempts: 0, nextAttempt: nil, detail: "")
        try save(jobs + [job])
        return job.id
    }

    func update(_ id: UUID, _ change: (inout FolderJob) -> Void) throws {
        var updated = jobs
        guard let position = updated.firstIndex(where: { $0.id == id }) else { throw queueError("找不到该归档任务。") }
        change(&updated[position])
        try save(updated)
    }

    func next(libraryID: String, now: Date = Date()) -> FolderJob? {
        return jobs.first { $0.libraryID == libraryID && ($0.state == .queued ||
            ($0.state == .retrying && ($0.nextAttempt ?? .distantPast) <= now)) }
    }

    func existingRestoreRoot(libraryID: String, relative: [String], sourceName: String?, sourceSubpath: [String]) -> URL? {
        var matches = Set<URL>()
        for job in jobs where job.libraryID == libraryID && job.sourceRootName == sourceName &&
                (job.sourceRootSubpath ?? []) == sourceSubpath {
            guard let root = job.releaseRoot ?? job.copyRoot else { continue }
            let url = URL(fileURLWithPath: root.path, isDirectory: true)
            let path = URL(fileURLWithPath: job.path).pathComponents
            guard path.starts(with: url.pathComponents),
                  Array(path.dropFirst(url.pathComponents.count)) == relative,
                  (try? ReleaseRoot(url)) == root else { continue }
            matches.insert(url)
        }
        return matches.count == 1 ? matches.first : nil
    }
}
