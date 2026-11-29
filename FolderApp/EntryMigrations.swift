import Foundation
import Darwin

// Local entry formats evolve independently from immutable cloud archives and
// the historical work queue. A success is bound to one original directory.
let currentEntryFormat = 2

private struct EntryBinding: Codable, Equatable {
    let libraryID: String
    let jobID: String
    let path: String
    let device: UInt64
    let inode: UInt64
    init(_ job: FolderJob) {
        libraryID = job.libraryID; jobID = job.id.uuidString; path = job.path
        device = job.device; inode = job.inode
    }
}
private struct EntryMigration: Codable {
    let binding: EntryBinding
    var format: Int
    var failures: Int
    var nextAttempt: Date?
    var lastError: String?
}
private struct EntryMigrationFile: Codable {
    let version: Int
    var entries: [String: EntryMigration]
}
private func entryMigrationError(_ message: String) -> NSError {
    return NSError(domain: "BaiduEntryMigrations", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

// Main-thread owned. Candidate selection consults only this small in-memory
// record and queue metadata, never the archived tree or original directory.
final class EntryMigrations {
    private let directory: URL
    private let filename = "entry-migrations-v1.json"
    private var records: [String: EntryMigration] = [:]
    private var rootIdentity: (dev_t, ino_t)?

    init(directory: URL) throws {
        self.directory = directory
        let fd = try openDirectory(); defer { close(fd) }
        var root = stat()
        guard fstat(fd, &root) == 0 else { throw entryMigrationError("无法确认入口记录目录身份。") }
        rootIdentity = (root.st_dev, root.st_ino)
        let file = openat(fd, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if file < 0 {
            guard errno == ENOENT else { throw entryMigrationError("无法读取本机入口升级记录。") }
            return
        }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true); defer { handle.closeFile() }
        var before = stat(), after = stat()
        guard fstat(file, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_uid == getuid(), before.st_nlink == 1, before.st_mode & 0o7777 == 0o600,
              before.st_size > 0, before.st_size <= 16 * 1024 * 1024 else {
            throw entryMigrationError("入口升级记录类型或权限无效，未自动修改原位置。")
        }
        let raw = handle.readData(ofLength: Int(before.st_size) + 1)
        guard raw.count == Int(before.st_size), fstat(file, &after) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              before.st_size == after.st_size, before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else {
            throw entryMigrationError("入口升级记录在读取期间发生变化。")
        }
        let saved = try JSONDecoder().decode(EntryMigrationFile.self, from: raw)
        guard saved.version == 1, saved.entries.values.allSatisfy({ $0.format >= 0 && $0.failures >= 0 }) else {
            throw entryMigrationError("入口升级记录版本无法识别。")
        }
        records = saved.entries
    }

    private func key(_ job: FolderJob) -> String { return job.libraryID + "/" + job.id.uuidString }

    func needsUpgrade(_ job: FolderJob, now: Date = Date()) -> Bool {
        guard job.state == .complete, job.releaseRoot != nil, job.rearchiveOf == nil else { return false }
        guard let record = records[key(job)], record.binding == EntryBinding(job) else { return true }
        return record.format < currentEntryFormat && (record.nextAttempt ?? .distantPast) <= now
    }

    func next(in jobs: [FolderJob], libraryID: String, now: Date = Date()) -> FolderJob? {
        return jobs.first { $0.libraryID == libraryID && needsUpgrade($0, now: now) }
    }

    func latestIssue(libraryID: String) -> String? {
        return records.values.filter { $0.binding.libraryID == libraryID && $0.lastError != nil }
            .sorted { ($0.nextAttempt ?? .distantPast) > ($1.nextAttempt ?? .distantPast) }.first?.lastError
    }

    func requireSupportedFormat(_ job: FolderJob) throws {
        if let record = records[key(job)], record.binding == EntryBinding(job), record.format > currentEntryFormat {
            throw entryMigrationError("这个归档入口由更新版本创建，请使用更新版「百度归档」修复。现有入口未改动。")
        }
    }

    func succeeded(_ job: FolderJob) throws {
        try requireSupportedFormat(job)
        var updated = records
        updated[key(job)] = EntryMigration(binding: EntryBinding(job), format: currentEntryFormat,
                                           failures: 0, nextAttempt: nil, lastError: nil)
        try save(updated)
    }

    func failed(_ job: FolderJob, message: String, now: Date = Date()) throws {
        try requireSupportedFormat(job)
        let previous = records[key(job)]
        let count = min((previous?.binding == EntryBinding(job) ? previous?.failures ?? 0 : 0) + 1, 16)
        let delay = min(300.0 * pow(2.0, Double(count - 1)), 24 * 60 * 60)
        var updated = records
        updated[key(job)] = EntryMigration(binding: EntryBinding(job), format: 0, failures: count,
            nextAttempt: now.addingTimeInterval(delay), lastError: String(message.prefix(1200)))
        try save(updated)
    }

    private func openDirectory() throws -> Int32 {
        let parts = directory.path.components(separatedBy: "/")
        guard parts.first == "", parts.count > 1,
              parts.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.utf8.contains(0) }) else {
            throw entryMigrationError("入口记录目录路径无效。")
        }
        var fd = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw entryMigrationError("无法核对入口记录目录。") }
        for part in parts.dropFirst() {
            let next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(fd)
            guard next >= 0 else { throw entryMigrationError("入口记录目录已移动或包含符号链接。") }
            fd = next
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o7777 == 0o700 else {
            close(fd); throw entryMigrationError("入口记录目录不符合私有权限要求。")
        }
        if let expected = rootIdentity, expected != (info.st_dev, info.st_ino) {
            close(fd); throw entryMigrationError("入口记录目录已被替换，未写入。")
        }
        return fd
    }

    private func save(_ updated: [String: EntryMigration]) throws {
        let raw = try JSONEncoder().encode(EntryMigrationFile(version: 1, entries: updated))
        guard raw.count <= 16 * 1024 * 1024 else { throw entryMigrationError("本机入口记录过大，已停止自动升级。") }
        let directoryFD = try openDirectory(); defer { close(directoryFD) }
        var current = stat()
        if fstatat(directoryFD, filename, &current, AT_SYMLINK_NOFOLLOW) == 0 {
            guard current.st_mode & S_IFMT == S_IFREG, current.st_uid == getuid(), current.st_nlink == 1,
                  current.st_mode & 0o7777 == 0o600 else { throw entryMigrationError("入口记录已被替换，未覆盖。") }
        } else if errno != ENOENT { throw entryMigrationError("无法核对原入口记录。") }
        let temporary = ".entry-migration-" + UUID().uuidString
        let fd = openat(directoryFD, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw entryMigrationError("无法保存本机入口升级记录。") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true); defer { handle.closeFile() }
        let written = raw.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Bool in
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), raw.count - offset)
                if count < 0 && errno == EINTR { continue }
                if count <= 0 { return false }
                offset += count
            }
            return true
        }
        guard written else { throw entryMigrationError("未能写完入口升级记录，已暂停自动升级。") }
        guard fsync(fd) == 0, renameat(directoryFD, temporary, directoryFD, filename) == 0 else {
            throw entryMigrationError("未能完整保存入口升级结果，原位置已保留。")
        }
        guard fsync(directoryFD) == 0 else { throw entryMigrationError("入口升级记录尚未确认写入，请稍后重试。") }
        records = updated
    }
}
