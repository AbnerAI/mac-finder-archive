import AppKit

private func showLaunchError(_ detail: String) -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    app.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "无法打开归档管理窗口"
    alert.informativeText = detail
    alert.addButton(withTitle: "好")
    alert.runModal()
    exit(1)
}

func openArchiveManager() {
    let managerID = "com.localtest.BaiduSelectedFolders"
    let workspace = NSWorkspace.shared
    let sibling = Bundle.main.bundleURL.deletingLastPathComponent()
        .appendingPathComponent("百度文件夹归档.app", isDirectory: true)
    let candidate = Bundle(url: sibling)?.bundleIdentifier == managerID
        ? sibling : workspace.urlForApplication(withBundleIdentifier: managerID)
    guard let managerURL = candidate else {
        showLaunchError("请将发行包中的后台程序和归档应用一起安装到「应用程序」文件夹，再重试。")
    }

    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let config = NSWorkspace.OpenConfiguration()
    config.activates = true
    config.createsNewApplicationInstance = false
    // An ordinary open lets the current manager receive its reopen event.
    workspace.openApplication(at: managerURL, configuration: config) { _, error in
        DispatchQueue.main.async {
            if let error = error { showLaunchError(error.localizedDescription) }
            exit(0)
        }
    }
    app.run()
}
