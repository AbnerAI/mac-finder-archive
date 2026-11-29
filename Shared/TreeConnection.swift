import Foundation

func treeError(_ message: String) -> NSError {
    return NSError(domain: "MacArchiveLab.Tree", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

struct TreeConnection: Codable {
    let port: Int
    let token: String
    let archiveID: String

    static func read(_ bytes: Data) throws -> TreeConnection {
        guard bytes.count < 4096 else { throw treeError("配对文件无效。") }
        let value = try JSONDecoder().decode(Self.self, from: bytes)
        guard (1...65535).contains(value.port), value.token.utf8.count == 64,
              value.token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              UUID(uuidString: value.archiveID)?.uuidString.lowercased() == value.archiveID else {
            throw treeError("配对参数无效。")
        }
        return value
    }
}
