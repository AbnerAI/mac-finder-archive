import Foundation
import Darwin

enum FolderJobState: String, Codable {
    case queued, running, retrying, failed, complete

    var isWaiting: Bool { self == .queued || self == .retrying }
}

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
    // Older persisted rows predate provider choice and always use Baidu.
    var archiveProvider: ArchiveProvider? = nil
    var sourceBinding: ArchiveSourceBinding? = nil
    var provider: ArchiveProvider { return archiveProvider ?? .baidu }

    static func cloudPath(libraryID: String, relative: String, provider: ArchiveProvider = .baidu) -> String {
        let base = provider == .baidu ? "我的应用数据/bdpan/MacArchiveLab" : "Google Drive/我的云端硬盘/Mac Finder Archive"
        return base + "/我的文件夹/" + libraryID + "/原件/" + relative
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
        return FolderJob.cloudPath(libraryID: libraryID, relative: cloudRelativePath, provider: provider)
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

// Version 3 requires independent pause markers. Older apps must reject these queues
// rather than dispatch jobs using only the legacy global marker.
private struct ProviderQueueFile: Codable {
    static let currentVersion = 3
    let version: Int
    let jobs: [FolderJob]
    let restores: [ArchiveRestoreReservation]?
}

// The app's main thread owns the store. Commit the new list before exposing it or starting work.
final class FolderQueue {
    private let file: URL
    private var lock: Int32 = -1
    private var restores: [ArchiveRestoreReservation] = []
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
        let fm = FileManager.default
        var version = 1
        var saved: [FolderJob] = []
        if fm.fileExists(atPath: file.path) {
            let data = try Data(contentsOf: file), decoder = JSONDecoder()
            if let snapshot = try? decoder.decode(ProviderQueueFile.self, from: data) {
                guard snapshot.version == 2 || snapshot.version == ProviderQueueFile.currentVersion else {
                    throw queueError("队列由更新版本创建，请更新归档应用。")
                }
                version = snapshot.version
                saved = snapshot.jobs
                restores = snapshot.restores ?? []
            } else {
                saved = try decoder.decode([FolderJob].self, from: data)
            }
        }

        let needsUpgrade = version != ProviderQueueFile.currentVersion
        if needsUpgrade && fm.fileExists(atPath: directory.appendingPathComponent("folder-queue.paused").path) {
            // Keep the old marker for rollback. If either write is interrupted, the
            // old format still triggers this migration on the next launch.
            try setPaused(true, for: .baidu)
            try setPaused(true, for: .google)
        }
        var restored = saved
        for index in restored.indices where restored[index].state == .running {
            restored[index].state = .queued
            if isPaused(for: restored[index].provider) {
                restored[index].attempts = max(0, restored[index].attempts - 1)
            }
            restored[index].detail = "将重新核验上次已上传的内容。"
        }
        if needsUpgrade || saved.contains(where: { $0.state == .running }) {
            try save(restored)
        } else { jobs = saved }
    }

    deinit { if lock >= 0 { close(lock) } }

    func pauseFile(for provider: ArchiveProvider) -> URL {
        return file.deletingLastPathComponent().appendingPathComponent("folder-queue.\(provider.rawValue).paused")
    }

    func isPaused(for provider: ArchiveProvider) -> Bool {
        return FileManager.default.fileExists(atPath: pauseFile(for: provider).path)
    }

    func setPaused(_ paused: Bool, for provider: ArchiveProvider) throws {
        guard paused != isPaused(for: provider) else { return }
        let marker = pauseFile(for: provider)
        if paused {
            // The worker checks this marker before starting new work.
            try Data().write(to: marker, options: .atomic)
        } else if unlink(marker.path) != 0 && errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func save(_ updated: [FolderJob], reserving reservations: [ArchiveRestoreReservation]? = nil) throws {
        let restored = reservations ?? restores
        let snapshot = ProviderQueueFile(version: ProviderQueueFile.currentVersion, jobs: updated, restores: restored)
        let data = try JSONEncoder().encode(snapshot)
        try data.write(to: file, options: .atomic)
        restores = restored
        jobs = updated
    }

    func completedRelease(path: String, libraryID: String, identity: (UInt64, UInt64),
                          provider: ArchiveProvider = .baidu) -> FolderJob? {
        // A full restore can retire the anchor and later create another one
        // at the same inode. The backend checks the latest job against the
        // actual anchor before authorizing any replacement.
        return jobs.last { $0.provider == provider && $0.libraryID == libraryID && $0.path == path &&
            ($0.device, $0.inode) == identity && $0.state == .complete &&
            $0.releaseRoot != nil && $0.rearchiveOf == nil }
    }

    func submit(_ folder: URL, libraryID: String, releaseRoot: ReleaseRoot? = nil,
                confirmedIdentity: (UInt64, UInt64)? = nil, copyRoot: ReleaseRoot? = nil,
                priorArchive: FolderJob? = nil, provider: ArchiveProvider = .baidu) throws -> UUID {
        guard releaseRoot == nil || confirmedIdentity != nil else { throw queueError("请先确认要释放的文件夹。") }
        guard releaseRoot == nil || copyRoot == nil else { throw queueError("归档任务只可使用一个根目录。") }
        let binding = try ArchiveSourceBinding.capture(folder)
        guard let (dev, ino) = binding.identity else { throw queueError("无法核对所选文件夹的身份。") }
        try ProviderAllocation.requireAvailable(binding, provider: provider, jobs: jobs, restores: restores)
        if let expected = confirmedIdentity, (dev, ino) != expected {
            throw queueError("所选文件夹在确认期间发生变化，请重新选择。")
        }
        if let prior = priorArchive {
            guard prior.provider == provider,
                  completedRelease(path: folder.path, libraryID: libraryID, identity: (dev, ino), provider: provider)?.id == prior.id,
                  (releaseRoot ?? copyRoot) == prior.releaseRoot else {
                throw queueError("原归档记录已改变，请在 Finder 中重新选择。")
            }
        }
        if let old = jobs.first(where: { [.queued, .running, .retrying].contains($0.state) &&
            ProviderAllocation.sameSource(binding, as: $0) }) {
            guard old.provider == provider && old.libraryID == libraryID && old.path == folder.path &&
                  old.device == dev && old.inode == ino && old.releaseRoot == releaseRoot && old.copyRoot == copyRoot,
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
                            state: .queued, attempts: 0, nextAttempt: nil, detail: "",
                            archiveProvider: provider, sourceBinding: binding)
        try save(jobs + [job])
        return job.id
    }

    func update(_ id: UUID, _ change: (inout FolderJob) -> Void) throws {
        var updated = jobs
        guard let position = updated.firstIndex(where: { $0.id == id }) else { throw queueError("找不到该归档任务。") }
        change(&updated[position])
        let old = jobs[position], new = updated[position]
        guard old.archiveProvider == new.archiveProvider && old.sourceBinding == new.sourceBinding else {
            throw queueError("任务已分配到指定网盘，不能更改。")
        }
        if old.state != new.state && (new.state == .running || (old.state == .failed && new.state == .queued)) {
            try validateForExecution(new)
        }
        try save(updated)
    }

    func boundProvider(for folder: URL) throws -> ArchiveProvider? {
        return try ProviderAllocation.boundProvider(for: ArchiveSourceBinding.capture(folder), jobs: jobs, restores: restores)
    }

    func reserveRestoredFolder(_ target: URL, provider: ArchiveProvider) throws {
        let source = try ArchiveSourceBinding.restoreTarget(target)
        try ProviderAllocation.requireAvailable(source, provider: provider, jobs: jobs, restores: restores)
        let reservation = ArchiveRestoreReservation(provider: provider, source: source)
        guard !restores.contains(reservation) else { return }
        try save(jobs, reserving: restores + [reservation])
    }

    func validateForExecution(_ job: FolderJob) throws {
        let source = try ArchiveSourceBinding.capture(URL(fileURLWithPath: job.path, isDirectory: true))
        guard let identity = source.identity, identity == (job.device, job.inode) else {
            throw queueError("任务原来的文件夹已移动或替换，请在 Finder 中重新选择。")
        }
        try ProviderAllocation.requireAvailable(source, provider: job.provider, jobs: jobs, restores: restores)
        if let parent = job.rearchiveOf {
            guard jobs.contains(where: { $0.id == parent && $0.provider == job.provider &&
                $0.libraryID == job.libraryID && $0.path == job.path && $0.device == job.device && $0.inode == job.inode &&
                $0.state == .complete && $0.rearchiveOf == nil && $0.releaseRoot != nil }) else {
                throw queueError("找不到属于该网盘的原归档记录。")
            }
        }
    }

    func next(provider: ArchiveProvider, libraryID: String, now: Date = Date()) -> FolderJob? {
        guard !isPaused(for: provider) else { return nil }
        return jobs.first { $0.provider == provider && $0.libraryID == libraryID && ($0.state == .queued ||
            ($0.state == .retrying && ($0.nextAttempt ?? .distantPast) <= now)) }
    }

    func existingRestoreRoot(libraryID: String, relative: [String], sourceName: String?, sourceSubpath: [String],
                             provider: ArchiveProvider = .baidu) -> URL? {
        var matches = Set<URL>()
        for job in jobs where job.provider == provider && job.libraryID == libraryID && job.sourceRootName == sourceName &&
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
