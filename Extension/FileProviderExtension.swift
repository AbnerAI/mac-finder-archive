import CryptoKit
import FileProvider
import Foundation
import UniformTypeIdentifiers

final class ArchiveItem: NSObject, NSFileProviderItem {
    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let contentType: UTType
    let symlinkTargetPath: String?
    let capabilities: NSFileProviderItemCapabilities
    let documentSize: NSNumber?
    let itemVersion: NSFileProviderItemVersion
    let extendedAttributes: [String: Data]
    let tagData: Data?
    let lastUsedDate: Date?
    let typeAndCreator: NSFileProviderTypeAndCreator
    var contentPolicy: NSFileProviderContentPolicy { .downloadLazily }

    init(rootName: String) {
        itemIdentifier = .rootContainer
        parentItemIdentifier = .rootContainer
        filename = rootName
        contentType = .folder
        symlinkTargetPath = nil
        capabilities = .allowsContentEnumerating
        documentSize = nil
        extendedAttributes = [:]
        tagData = nil
        lastUsedDate = nil
        typeAndCreator = NSFileProviderTypeAndCreator()
        let version = Data("tree-root-v1".utf8)
        itemVersion = NSFileProviderItemVersion(contentVersion: version, metadataVersion: version)
        super.init()
    }

    init(node: TreeNode) {
        itemIdentifier = NSFileProviderItemIdentifier(node.id)
        if let parent = node.parentID {
            parentItemIdentifier = NSFileProviderItemIdentifier(parent)
        } else {
            parentItemIdentifier = .rootContainer
        }
        filename = node.name
        symlinkTargetPath = node.symlinkTarget
        if node.symlinkTarget != nil {
            contentType = .symbolicLink
            capabilities = .allowsReading
            documentSize = NSNumber(value: node.size)
        } else if node.isFolder {
            contentType = .folder
            capabilities = .allowsContentEnumerating
            documentSize = nil
        } else {
            contentType = UTType(filenameExtension: (node.name as NSString).pathExtension) ?? .data
            capabilities = .allowsReading
            documentSize = NSNumber(value: node.size)
        }
        let encoded = node.extendedAttributes ?? [:]
        var attributes = encoded.compactMapValues { Data(base64Encoded: $0) }
        // File Provider handles these three properties separately from ordinary xattrs.
        tagData = attributes.removeValue(forKey: "com.apple.metadata:_kMDItemUserTags")
        lastUsedDate = Self.decodeLastUsedDate(attributes.removeValue(forKey: "com.apple.lastuseddate#PS"))
        typeAndCreator = Self.decodeTypeAndCreator(attributes.removeValue(forKey: "com.apple.FinderInfo"))
        extendedAttributes = attributes

        // Files are immutable within each archive. Folder children are
        // reported by their enumerators, independently of the folder's version.
        let identity = node.sha256 ?? node.symlinkTarget.map { "link:" + $0 } ?? "folder"
        let metadata = [node.id, node.parentID ?? "", node.name, String(node.size), identity]
        var versionInput = Data(metadata.joined(separator: "\0").utf8)
        if !encoded.isEmpty {
            // The validated attribute names are ASCII identifiers and the values are
            // canonical base64. Neither alphabet contains quotes, backslashes or controls.
            let members = encoded.sorted { $0.key < $1.key }.map { "\"" + $0.key + "\":\"" + $0.value + "\"" }
            versionInput.append(contentsOf: "\0file-metadata-v2\0".utf8)
            versionInput.append(contentsOf: ("{" + members.joined(separator: ",") + "}").utf8)
        }
        let version = Data(SHA256.hash(data: versionInput))
        let contentVersion = node.sha256.map { Data($0.utf8) } ?? version
        itemVersion = NSFileProviderItemVersion(contentVersion: contentVersion,
                                                metadataVersion: version)
        super.init()
    }

    private static func decodeLastUsedDate(_ bytes: Data?) -> Date? {
        guard let bytes = bytes, bytes.count == 16 else { return nil }
        return bytes.withUnsafeBytes { buffer in
            let seconds = Int64(littleEndian: buffer.loadUnaligned(as: Int64.self))
            let nanoseconds = Int64(littleEndian: buffer.loadUnaligned(fromByteOffset: 8, as: Int64.self))
            guard (0..<1_000_000_000).contains(nanoseconds) else { return nil }
            return Date(timeIntervalSince1970: Double(seconds) + Double(nanoseconds) / 1_000_000_000)
        }
    }

    private static func decodeTypeAndCreator(_ bytes: Data?) -> NSFileProviderTypeAndCreator {
        guard let bytes = bytes, bytes.count == 32 else { return NSFileProviderTypeAndCreator() }
        return bytes.withUnsafeBytes { buffer in
            let type = UInt32(bigEndian: buffer.loadUnaligned(as: UInt32.self))
            let creator = UInt32(bigEndian: buffer.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
            return NSFileProviderTypeAndCreator(type: type, creator: creator)
        }
    }
}

private func findNode(_ id: NSFileProviderItemIdentifier, in tree: [TreeNode]) throws -> TreeNode {
    guard let node = tree.first(where: { $0.id == id.rawValue }) else {
        throw NSFileProviderError(.noSuchItem)
    }
    return node
}

private final class ArchiveEnumerator: NSObject, NSFileProviderEnumerator {
    private let store: ProviderLibrary
    private let container: NSFileProviderItemIdentifier

    init(store: ProviderLibrary, container: NSFileProviderItemIdentifier) {
        self.store = store
        self.container = container
    }

    func invalidate() {}

    private func members(includeObservedDocument: Bool = false, refresh: Bool = false) throws -> [TreeNode] {
        let tree = try store.items(refresh: refresh)
        if container == .workingSet { return tree }
        if container == .rootContainer { return tree.filter { $0.parentID == nil } }
        let node = try findNode(container, in: tree)
        // Document enumerators observe changes to the document rather than children.
        if !node.isFolder { return includeObservedDocument ? [node] : [] }
        return tree.filter { $0.parentID == node.id }
    }

    private func anchor(for items: [ArchiveItem]) -> NSFileProviderSyncAnchor {
        var hash = SHA256()
        for item in items.sorted(by: { $0.itemIdentifier.rawValue < $1.itemIdentifier.rawValue }) {
            hash.update(data: item.itemVersion.metadataVersion)
        }
        return NSFileProviderSyncAnchor(Data(hash.finalize()))
    }

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        do {
            // A page continuation is an item identifier from the preceding snapshot.
            let marker = String(data: page.rawValue, encoding: .utf8) ?? ""
            let isContinuation = marker.hasPrefix("after-")
            let refresh = !isContinuation && (container == .rootContainer || container == .workingSet)
            let sorted = try members(refresh: refresh).sorted { $0.id < $1.id }
            var start = 0
            if isContinuation {
                let id = String(marker.dropFirst(6))
                guard let prior = sorted.firstIndex(where: { $0.id == id }) else { throw NSFileProviderError(.syncAnchorExpired) }
                start = prior + 1
            }
            let end = min(start + 256, sorted.count)
            observer.didEnumerate(sorted[start..<end].map(ArchiveItem.init(node:)))
            let next = end < sorted.count ? NSFileProviderPage(Data(("after-" + sorted[end - 1].id).utf8)) : nil
            observer.finishEnumerating(upTo: next)
        } catch {
            observer.finishEnumeratingWithError(error)
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler(try? anchor(for: members(includeObservedDocument: true).map(ArchiveItem.init(node:))))
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from oldAnchor: NSFileProviderSyncAnchor) {
        do {
            let current = try members(includeObservedDocument: true, refresh: container == .rootContainer || container == .workingSet).map(ArchiveItem.init(node:))
            let newAnchor = anchor(for: current)
            if oldAnchor != newAnchor {
                // First archive after registering an empty domain. If an existing
                // tree changes, request a fresh enumeration to cover removals too.
                guard oldAnchor == anchor(for: []) else { throw NSFileProviderError(.syncAnchorExpired) }
                // Limit the number of items sent in a single XPC message.
                for start in stride(from: 0, to: current.count, by: 256) {
                    observer.didUpdate(Array(current[start..<min(start + 256, current.count)]))
                }
            }
            observer.finishEnumeratingChanges(upTo: newAnchor, moreComing: false)
        } catch {
            observer.finishEnumeratingWithError(error)
        }
    }
}

@objc(MacArchiveProvider)
final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension {
    private let domain: NSFileProviderDomain
    private let downloads = DispatchQueue(label: "com.localtest.MacArchiveLab.downloads",
                                          qos: .userInitiated)
    private let readerLock = NSLock()
    private var reader: ProviderLibrary?

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        super.init()
    }

    func invalidate() {}

    private func store() throws -> ProviderLibrary {
        readerLock.lock()
        defer { readerLock.unlock() }
        if let ready = reader { return ready }
        guard let raw = domain.userInfo?["libraryReader"] as? Data else {
            throw NSFileProviderError(.providerNotFound)
        }
        guard let host = FinderArchiveProvider.packaged else { throw NSFileProviderError(.providerNotFound) }
        let recorded = domain.userInfo?["archiveProvider"] as? String
        // The original Baidu extension also serves its pre-migration Google
        // domains so previously created Finder aliases keep their identity.
        if host == .googleDrive && recorded != host.rawValue { throw NSFileProviderError(.providerNotFound) }
        let access = try TreeConnection.read(raw)
        guard domain.identifier.rawValue == "com.localtest.MacArchiveLab.library." + access.archiveID
            else { throw NSFileProviderError(.providerNotFound) }
        let local = try ArchiveLocation.storeRoot().appendingPathComponent("Library-" + access.archiveID)
        let library = try ProviderLibrary(connection: access, directory: local)
        reader = library
        return library
    }

    private func lookup(_ id: NSFileProviderItemIdentifier, in store: ProviderLibrary) throws -> ArchiveItem {
        if id == .rootContainer {
            let rootName = FinderArchiveProvider.packaged?.displayName ?? "文件夹归档"
            return ArchiveItem(rootName: domain.displayName.isEmpty ? rootName : domain.displayName)
        }
        if id == .trashContainer || id == .workingSet { throw NSFileProviderError(.noSuchItem) }
        let cached = try store.items(refresh: false)
        if let node = cached.first(where: { $0.id == id.rawValue }) { return ArchiveItem(node: node) }
        // A URL request can arrive before the asynchronous working-set signal has been enumerated.
        // Refresh the catalog once on a miss; this reads metadata only.
        return ArchiveItem(node: try findNode(id, in: store.items(refresh: true)))
    }

    func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier,
                    request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        if containerItemIdentifier == .trashContainer { throw CocoaError(.featureUnsupported) }
        let archive = try store()
        if containerItemIdentifier != .rootContainer && containerItemIdentifier != .workingSet {
            _ = try lookup(containerItemIdentifier, in: archive)
        }
        return ArchiveEnumerator(store: archive, container: containerItemIdentifier)
    }

    func item(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest,
              completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        do {
            completionHandler(try lookup(identifier, in: store()), nil)
        } catch {
            completionHandler(nil, error)
        }
        return Progress()
    }

    func fetchContents(for identifier: NSFileProviderItemIdentifier, version: NSFileProviderItemVersion?,
                       request: NSFileProviderRequest,
                       completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        downloads.async {
            do {
                if progress.isCancelled { throw CocoaError(.userCancelled) }
                guard identifier != .rootContainer else { throw CocoaError(.featureUnsupported) }
                let archive = try self.store()
                let node = try findNode(identifier, in: archive.items(refresh: false))
                guard node.sha256 != nil else { throw CocoaError(.featureUnsupported) }
                let item = ArchiveItem(node: node)
                if let expected = version, expected.contentVersion != item.itemVersion.contentVersion {
                    throw NSFileProviderError(.versionNoLongerAvailable)
                }
                guard let manager = NSFileProviderManager(for: self.domain) else {
                    throw NSFileProviderError(.providerNotFound)
                }
                let destination = try manager.temporaryDirectoryURL().appendingPathComponent(UUID().uuidString)
                try archive.connection.restore(node, to: destination)
                if progress.isCancelled {
                    // Leave the private temporary copy for system cleanup;
                    // cancellation must not recursively remove a replaced path.
                    throw CocoaError(.userCancelled)
                }
                progress.completedUnitCount = 1
                // File Provider takes ownership of this disposable, verified copy.
                completionHandler(destination, item, nil)
            } catch {
                let cause = error as NSError
                if cause.domain == NSFileProviderErrorDomain ||
                    (cause.domain == NSCocoaErrorDomain && cause.code == CocoaError.Code.userCancelled.rawValue) {
                    completionHandler(nil, nil, error)
                } else {
                    // userInfo and localized descriptions can contain paths or attribute values.
                    NSLog("Archive content fetch failed (%@ %ld)", cause.domain, cause.code)
                    completionHandler(nil, nil, NSFileProviderError(.cannotSynchronize))
                }
            }
        }
        return progress
    }

    func createItem(basedOn template: NSFileProviderItem, fields: NSFileProviderItemFields,
                    contents: URL?, options: NSFileProviderCreateItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        completionHandler(nil, [], false, CocoaError(.fileWriteNoPermission))
        return Progress()
    }

    func modifyItem(_ item: NSFileProviderItem, baseVersion: NSFileProviderItemVersion,
                    changedFields: NSFileProviderItemFields, contents: URL?,
                    options: NSFileProviderModifyItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        completionHandler(nil, [], false, CocoaError(.fileWriteNoPermission))
        return Progress()
    }

    func deleteItem(identifier: NSFileProviderItemIdentifier, baseVersion: NSFileProviderItemVersion,
                    options: NSFileProviderDeleteItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (Error?) -> Void) -> Progress {
        completionHandler(CocoaError(.fileWriteNoPermission))
        return Progress()
    }
}
