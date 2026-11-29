import CryptoKit
import Foundation

struct TreeNode: Codable, Equatable {
    let id: String
    let parentID: String?
    let name: String
    let size: Int64
    let sha256: String?
    let symlinkTarget: String?
    let extendedAttributes: [String: String]?
    var isFolder: Bool { return sha256 == nil && symlinkTarget == nil }

    init(id: String, parentID: String?, name: String, size: Int64, sha256: String?,
         symlinkTarget: String?, extendedAttributes: [String: String]? = nil) {
        self.id = id; self.parentID = parentID; self.name = name; self.size = size
        self.sha256 = sha256; self.symlinkTarget = symlinkTarget
        self.extendedAttributes = extendedAttributes
    }

    private enum CodingKeys: String, CodingKey {
        case id, parentID, name, size, sha256, symlinkTarget, extendedAttributes
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        parentID = try values.decodeIfPresent(String.self, forKey: .parentID)
        name = try values.decode(String.self, forKey: .name)
        size = try values.decode(Int64.self, forKey: .size)
        sha256 = try values.decodeIfPresent(String.self, forKey: .sha256)
        symlinkTarget = try values.decodeIfPresent(String.self, forKey: .symlinkTarget)
        // An absent field is the older empty-set format. A present null, array,
        // number, or mixed dictionary is malformed rather than absent metadata.
        extendedAttributes = try values.contains(.extendedAttributes)
            ? values.decode([String: String].self, forKey: .extendedAttributes) : nil
    }
}

struct TreeManifest: Codable {
    let version: Int
    let archiveID: String
    let items: [TreeNode]
}

enum TreeArchive {
    static func digest(_ data: Data) -> String {
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
