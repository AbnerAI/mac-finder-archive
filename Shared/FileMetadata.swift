import Darwin
import Foundation

/// The portable regular-file metadata contract shared with file_metadata.py.
/// Device-local provenance and security bookmarks are deliberately not copied.
enum FileMetadata {
    static let maximumBytes = 30 * 1024
    static let maximumCount = 64
    static let finderInfo = "com.apple.FinderInfo"

    static func supported(_ name: String) -> Bool {
        guard name.utf8.count <= 127 else { return false }
        if ["com.apple.quarantine", finderInfo, "com.apple.lastuseddate#PS"].contains(name) { return true }
        let prefix = "com.apple.metadata:"
        guard name.hasPrefix(prefix) else { return false }
        let suffix = Array(name.dropFirst(prefix.count).utf8)
        func initial(_ value: UInt8) -> Bool {
            return (65...90).contains(value) || (97...122).contains(value) || (48...57).contains(value) || value == 95
        }
        guard let first = suffix.first, initial(first) else { return false }
        return suffix.allSatisfy { initial($0) || $0 == 46 || $0 == 45 }
    }

    static func decode(_ attributes: [String: String]?) throws -> [String: Data] {
        guard let attributes = attributes else { return [:] }
        let invalid = treeError("归档文件的扩展属性清单无效。")
        guard !attributes.isEmpty, attributes.count <= maximumCount else { throw invalid }
        var result = [String: Data](), used = 0
        for (name, encoded) in attributes {
            guard supported(name), encoded.utf8.count <= ((maximumBytes + 2) / 3) * 4,
                  let raw = Data(base64Encoded: encoded), raw.base64EncodedString() == encoded,
                  name != finderInfo || raw.count == 32 else { throw invalid }
            used += name.utf8.count + raw.count
            guard used <= maximumBytes else { throw invalid }
            result[name] = raw
        }
        return result
    }

    private static func read(_ name: String, from fd: Int32) throws -> Data? {
        let size = fgetxattr(fd, name, nil, 0, 0, 0)
        if size < 0 && errno == ENOATTR { return nil }
        guard size >= 0, size <= maximumBytes else { throw treeError("无法核对还原文件的扩展属性。") }
        var bytes = Data(count: max(1, size))
        let count = bytes.withUnsafeMutableBytes { buffer in
            fgetxattr(fd, name, buffer.baseAddress, size, 0, 0)
        }
        guard count == size else { throw treeError("还原文件的扩展属性在读取时发生变化。") }
        bytes.count = size
        return bytes
    }

    /// Additional verification on a private download temp, before File Provider
    /// receives it. NSFileProviderItem's fields remain the system's authority.
    /// Never overwrite or remove a value, including the quarantine attribute.
    static func apply(_ attributes: [String: String]?, to fd: Int32) throws {
        let values = try decode(attributes)
        guard !values.isEmpty else { return }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw treeError("还原暂存项目不是普通文件。")
        }
        for name in values.keys.sorted() {
            let raw = values[name]!
            if let existing = try read(name, from: fd) {
                guard existing == raw else {
                    NSLog("归档还原扩展属性冲突：%@", name)
                    throw treeError("还原暂存文件已有不同的扩展属性：" + name + "。")
                }
            } else {
                let result = raw.withUnsafeBytes { bytes in
                    fsetxattr(fd, name, bytes.baseAddress, raw.count, 0, XATTR_CREATE)
                }
                guard result == 0 else {
                    let number = errno
                    NSLog("归档还原扩展属性写入失败：%@，errno %d", name, number)
                    throw treeError("无法写入还原文件的扩展属性：" + name + "（errno " + String(number) + "）。")
                }
            }
        }
        for (name, raw) in values {
            guard try read(name, from: fd) == raw else { throw treeError("还原文件的扩展属性校验失败。") }
        }
    }

    /// Only for a newly created File Provider download output. App Sandbox may
    /// attach its own quarantine even to O_EXCL-created files. That local safety
    /// decision takes precedence on this copy; the archived raw value remains in
    /// the cloud catalog and the ordinary whole-folder restore stays exact.
    static func applyToFreshProviderOutput(_ attributes: [String: String]?, to fd: Int32) throws {
        _ = try decode(attributes)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw treeError("还原暂存项目不是普通文件。")
        }
        let name = "com.apple.quarantine"
        let systemQuarantine = try read(name, from: fd)
        var effective = attributes ?? [:]
        if let current = systemQuarantine {
            guard !current.isEmpty else { throw treeError("系统隔离属性为空，无法确认还原副本的安全属性。") }
            // Remove only from the pending write dictionary, never from disk.
            // The local OS attribute must not consume the archived 64-key/30KiB
            // budget, nor cause a valid boundary-sized archive to be rejected.
            effective.removeValue(forKey: name)
        }
        try apply(effective.isEmpty ? nil : effective, to: fd)
        if let original = systemQuarantine {
            guard try read(name, from: fd) == original else {
                throw treeError("系统隔离属性在还原过程中发生变化。")
            }
        }
    }
}
