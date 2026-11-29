import Foundation

enum ArchiveLocation {
    static func storeRoot() throws -> URL {
        return try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                           appropriateFor: nil, create: true)
            // Keep the provider's existing sandbox cache path across updates.
            .appendingPathComponent("com.localtest.MacArchiveLab.demo", isDirectory: true)
            .appendingPathComponent("Archive", isDirectory: true)
    }
}
