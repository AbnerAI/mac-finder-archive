import AppKit
import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.count == 3 && arguments[0] == "--library-folder-url" && arguments[2] == "-" {
    runLibraryRegistration("-", archiveFolderID: arguments[1])
}
if arguments.count == 2 && arguments[0] == "--register-library" {
    runLibraryRegistration(arguments[1])
}
if arguments.count == 2 && arguments[0] == "--rename-existing-library" {
    runLibraryRegistration(arguments[1], mode: .existing)
}
if arguments == ["--hide-google-legacy", "-"] {
    runLibraryRegistration("-", mode: .hideLegacyGoogle)
}
if arguments.count == 3 && arguments[0] == "--legacy-google-folder-url" && arguments[2] == "-" {
    runLibraryRegistration("-", mode: .legacyGoogleURL, archiveFolderID: arguments[1])
}
guard arguments.isEmpty else {
    fputs("无法识别参数。请通过「百度文件夹归档」连接归档库。\n", stderr)
    exit(2)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
app.activate(ignoringOtherApps: true)
let message = NSAlert()
message.messageText = (FinderArchiveProvider.packaged?.displayName ?? "文件夹归档") + " Finder 扩展"
message.informativeText = "在「百度文件夹归档」主程序中连接归档库，再选择「在 Finder 中打开归档」。"
message.addButton(withTitle: "好")
message.runModal()
