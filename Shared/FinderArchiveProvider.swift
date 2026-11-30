import Foundation

enum FinderArchiveProvider: String, Decodable {
    case baidu, googleDrive

    static var packaged: Self? {
        switch Bundle.main.bundleIdentifier {
        case "com.localtest.MacArchiveLab.Finder.LocalTrial",
             "com.localtest.MacArchiveLab.Finder.LocalTrial.Provider": return .baidu
        case "com.localtest.MacArchiveLab.Finder.GoogleTrial",
             "com.localtest.MacArchiveLab.Finder.GoogleTrial.Provider": return .googleDrive
        default: return nil
        }
    }

    var displayName: String { self == .baidu ? "百度归档" : "Google归档" }
}
