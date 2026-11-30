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
    fputs("无法识别参数。请打开「百度归档」连接归档库。\n", stderr)
    exit(2)
}

openArchiveManager()
