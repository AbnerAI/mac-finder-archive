import AppKit
import CryptoKit
import Foundation
import Network

private let fm = FileManager.default
private let appID = "com.localtest.BaiduSelectedFolders"

private func failure(_ message: String) -> NSError {
    return NSError(domain: appID, code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

private struct GoogleLibrary: Codable, Equatable {
    let session: String
    let mirror: String
    var rclone: String? = nil
    var remote: String? = nil
}

private struct Library: Codable, Equatable {
    let binary: String
    let archiveID: String
    var google: GoogleLibrary? = nil

    var provider: ArchiveProvider { google == nil ? .baidu : .google }

    var settingsFile: String { provider == .baidu ? "settings.json" : "google-settings.json" }
}

private struct RunningBridge {
    let library: Library
    let process: Process
    let pairing: URL
}

private final class ArchiveConnection {
    let queue: DispatchQueue
    // Only this connection's dispatch queue accesses its running bridges.
    var bridges: [String: RunningBridge] = [:]

    init(_ provider: ArchiveProvider) {
        queue = DispatchQueue(label: appID + ".connection." + provider.rawValue)
    }
}

private struct Receipt: Decodable {
    let name: String
    let files: Int
    let folders: Int
    let bytes: Int64
    let links: Int?
    let released: Bool?
    let releasedBytes: Int64?
    let keptAlias: Bool?
    let keptFolder: Bool?
    let entryName: String?
    let skippedHidden: Int?
}

private struct FolderProgress: Decodable {
    let stage: String
    let verified: Int
    let total: Int
}

private struct ActiveArchive {
    let id: UUID
    var stage: String
    var report: FolderProgress?
}

private struct FileEntriesReceipt: Decodable { let created: Int; let restored: Int? }

private struct RearchiveReceipt: Decodable {
    let absent: Bool
    let name: String?
    let checked: Int?
    let released: Int?
    let releasedBytes: Int64?
    let preserved: Int?
    let saved: Int?
    let supplementPath: String?
}

private func support() throws -> URL {
    let base = try ticketApplicationSupportRoot()
    try fm.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return base
}

// Keep the user-supplied tool available after a Finder selection grant expires.
// The bridge verifies the same official binary before every launch.
private func privateTool(_ source: URL) throws -> String {
    let expected = "470092e8eeae2cf232348c28b2e4da043510d7134fa41b6fdf521ab6d0917a8f"
    let root = try support().appendingPathComponent("百度工具/" + expected)
    let destination = root.appendingPathComponent("bdpan")
    func verified(_ url: URL) throws -> Data {
        let metadata = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard metadata.isRegularFile == true, metadata.fileSize == 17996720 else {
            throw failure("请选择百度官方 Intel 版 bdpan 3.9.0。")
        }
        let bytes = try Data(contentsOf: url)
        guard SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == expected
            else { throw failure("百度工具校验失败，请重新选择官方 bdpan。") }
        return bytes
    }
    if fm.fileExists(atPath: destination.path) { _ = try verified(destination); return destination.path }
    let bytes = try verified(source)
    try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try bytes.write(to: destination, options: .withoutOverwriting)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: destination.path)
    return destination.path
}

private func library(_ provider: ArchiveProvider = .baidu) throws -> Library {
    let name = provider == .baidu ? "settings.json" : "google-settings.json"
    let path = try support().appendingPathComponent(name)
    guard fm.fileExists(atPath: path.path) else {
        throw failure(provider == .baidu ? "请先连接百度归档库。" : "请先连接 Google Drive 归档库。")
    }
    let value = try JSONDecoder().decode(Library.self, from: Data(contentsOf: path))
    guard value.provider == provider, UUID(uuidString: value.archiveID)?.uuidString.lowercased() == value.archiveID else {
        throw failure("归档库配置无效，请重新连接。")
    }
    return value
}

private func library(for job: FolderJob) throws -> Library {
    let current = try library(job.provider)
    guard current.archiveID == job.libraryID else { throw failure("请先连接这项任务原来的归档库。") }
    return current
}

private func connectedLibraries() -> [Library] {
    let known: [ArchiveProvider] = [.baidu, .google]
    let connected = known.compactMap { try? library($0) }
    if connected.count == 2 && connected[0].archiveID == connected[1].archiveID {
        // Keep old Baidu pairing routable even if a manually edited Google setting collides.
        return Array(connected.prefix(1))
    }
    return connected
}

private func python() throws -> URL {
    guard let path = ["/usr/local/bin/python3", "/opt/homebrew/bin/python3", "/usr/bin/python3"].first(where: fm.isExecutableFile(atPath:))
        else { throw failure("需要 Python 3.9 或更新版本。") }
    return URL(fileURLWithPath: path)
}

private func script(_ name: String) throws -> String {
    guard let path = Bundle.main.path(forResource: name, ofType: "py") else { throw failure("应用缺少程序文件 " + name) }
    return path
}

private func command(_ executable: URL, _ arguments: [String], input: FileHandle? = nil) throws -> String {
    let task = Process(), pipe = Pipe()
    task.executableURL = executable
    task.arguments = arguments
    task.standardInput = input ?? FileHandle.nullDevice
    task.standardOutput = pipe
    task.standardError = pipe
    try task.run()
    let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    task.waitUntilExit()
    guard task.terminationStatus == 0 else {
        if output.contains("authorization_required") || output.contains("notAuthenticated") {
            throw failure("请重新登录并授权所选网盘，再重试。")
        }
        throw NSError(domain: "FolderArchiveCommand", code: Int(task.terminationStatus), userInfo:
            [NSLocalizedDescriptionKey: output.isEmpty ? "操作未完成，请检查网盘授权和网络连接。" : String(output.suffix(1200))])
    }
    return output
}

private final class FolderApp: NSObject, NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate, NSWindowDelegate {
    private let queue = DispatchQueue(label: appID + ".work", attributes: .concurrent)
    private let baiduConnection = ArchiveConnection(.baidu)
    private let googleConnection = ArchiveConnection(.google)
    private let status = NSTextField(wrappingLabelWithString: "")
    private let libraryLabel = NSTextField(wrappingLabelWithString: "")
    private var window: NSWindow?
    private var presentingRelease = false
    private var pendingReleaseFolders: [(URL, ArchiveProvider?)] = []
    private let table = NSTableView()
    private var store: FolderQueue?
    private var activeArchives: [ArchiveProvider: ActiveArchive] = [:]
    private var restoring = false
    private var fetchingTicket = false
    private var launchFinished = false
    private var receivedDocumentOpen = false
    private var pendingFetchTickets = [URL]()
    private var activeFetchTicket: String?
    private var entryMigrations: EntryMigrations?
    private var migratingEntries = false
    private var migrationIssue: String?
    private var migrationNotBefore = Date.distantFuture
    private let networkMonitor = NWPathMonitor()
    private var networkAvailable = false
    private var configuring = false
    private var progressPanel: FolderProgressWindow?
    private var displayedProgressID: UUID?
    private var progressDirectory: URL?
    private var timer: Timer?
    private var menuBarItem: NSStatusItem?
    private var managerClickMonitor: Any?
    private let queueSummary = NSMenuItem()
    private let managedProviders: [ArchiveProvider] = [.baidu, .google]
    private let pauseMenuItems: [ArchiveProvider: NSMenuItem] = [.baidu: NSMenuItem(), .google: NSMenuItem()]
    private let pauseManagerButtons: [ArchiveProvider: NSButton] = [.baidu: NSButton(), .google: NSButton()]
    private var submissionIssue: String?

    private func buildManagerWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSMakeRect(0, 0, 690, 490), styleMask: [.titled, .closable, .miniaturizable],
                          backing: .buffered, defer: false)
        window.title = "归档"
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.delegate = self
        let intro = NSTextField(wrappingLabelWithString: "在 Finder 中右键文件夹，从 Services 选择「百度归档」或「Google归档」，再确认释放本地空间。每个文件夹只绑定一个网盘。隐藏项和常见临时文件留在本机。")
        status.isSelectable = true
        libraryLabel.isSelectable = true
        for text in [intro, status, libraryLabel] { text.preferredMaxLayoutWidth = 610 }
        let buttons = NSStackView(views: [
            NSButton(title: "归档并保留原件…", target: self, action: #selector(choose)),
            NSButton(title: "归档并释放本地空间…", target: self, action: #selector(chooseRelease))])
        let libraryButtons = NSStackView(views: [
            NSButton(title: "在 Finder 中打开归档", target: self, action: #selector(openLibrary)),
            NSButton(title: "恢复文件夹…", target: self, action: #selector(restoreFolder)),
            NSButton(title: "同步盘根目录…", target: self, action: #selector(manageSyncRoots)),
            NSButton(title: "连接归档库…", target: self, action: #selector(configure))])
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("jobs"))
        column.title = "本机文件夹归档任务"
        column.width = 585
        table.addTableColumn(column)
        table.usesAlternatingRowBackgroundColors = true
        let scroll = NSScrollView()
        scroll.documentView = table; scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let retry = NSButton(title: "重试选中的任务", target: self, action: #selector(retrySelected))
        let showEntries = NSButton(title: "修复原位置", target: self, action: #selector(showSelectedEntries))
        let pauseButtons = managedProviders.compactMap { provider -> NSButton? in
            guard let button = pauseManagerButtons[provider] else { return nil }
            button.target = self
            button.action = pauseAction(for: provider)
            button.bezelStyle = .rounded
            return button
        }
        let jobActions = NSStackView(views: pauseButtons + [
            retry, showEntries, NSButton(title: "复制网盘路径", target: self, action: #selector(copyCloudPath))
        ])
        let stack = NSStackView(views: [intro, buttons, libraryButtons, libraryLabel, scroll, jobActions, status])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        let view = window.contentView!
        view.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.heightAnchor.constraint(equalToConstant: 145),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 20)])
        window.center()
        return window
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        table.delegate = self
        table.dataSource = self
        // Only an actual click on our manager should raise a window left behind Finder.
        managerClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            if let manager = self?.window, event.window === manager, NSApp.activationPolicy() == .prohibited {
                NSApp.setActivationPolicy(.accessory)
                manager.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
            return event
        }
        let bar = NSMenu(), section = NSMenuItem(), menu = NSMenu()
        bar.addItem(section); section.submenu = menu
        menu.addItem(withTitle: "退出归档", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        NSApp.mainMenu = bar
        let actions = NSMenu()
        actions.delegate = self
        actions.autoenablesItems = false
        queueSummary.isEnabled = false
        actions.addItem(queueSummary)
        actions.addItem(.separator())
        actions.addItem(withTitle: "查看百度归档进度", action: #selector(showBaiduProgress), keyEquivalent: "").target = self
        actions.addItem(withTitle: "查看Google归档进度", action: #selector(showGoogleProgress), keyEquivalent: "").target = self
        for provider in managedProviders {
            guard let item = pauseMenuItems[provider] else { continue }
            item.target = self
            item.action = pauseAction(for: provider)
            actions.addItem(item)
        }
        actions.addItem(withTitle: "在 Finder 中打开归档", action: #selector(openLibrary), keyEquivalent: "").target = self
        actions.addItem(withTitle: "打开归档管理窗口", action: #selector(showManager), keyEquivalent: "").target = self
        actions.addItem(withTitle: "退出归档", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "").target = NSApp
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "归档"
        item.button?.toolTip = "归档"
        item.menu = actions
        menuBarItem = item
        do {
            let root = try support()
            store = try FolderQueue(directory: root)
            do { entryMigrations = try EntryMigrations(directory: root) }
            catch { recordIssue(error.localizedDescription) }
            let dir = root.appendingPathComponent("任务进度", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            progressDirectory = dir
            let updateTimer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
            timer = updateTimer
            RunLoop.main.add(updateTimer, forMode: .common)
            table.reloadData()
            let libraries = connectedLibraries()
            displayLibraries()
            if let baidu = libraries.first(where: { $0.provider == .baidu }) {
                migrationIssue = entryMigrations?.latestIssue(libraryID: baidu.archiveID)
            }
            for config in libraries {
                connection(for: config.provider).queue.async {
                    do { _ = try self.start(config) }
                    catch { self.recordIssue(error.localizedDescription) }
                }
            }
        } catch { recordIssue(error.localizedDescription) }
        // Registration can synchronously deliver the first pending Finder request.
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        networkMonitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async { self?.networkAvailable = path.status == .satisfied }
        }
        networkMonitor.start(queue: DispatchQueue(label: appID + ".network-status"))
        launchFinished = true
        migrationNotBefore = Date().addingTimeInterval(3)
        drainFetchTickets()
        // AppKit distinguishes an ordinary user launch from launch to perform a Service.
        if !receivedDocumentOpen, !CommandLine.arguments.contains("--background"),
           (note.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? NSNumber)?.boolValue == true {
            showManager()
        }
    }

    // Finder aliases point to this app's signed private document tickets. Merely
    // enumerating an alias never runs this handler or fetches the archived body.
    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        receivedDocumentOpen = true
        let urls = filenames.map { URL(fileURLWithPath: $0) }
        guard !urls.isEmpty, urls.count <= 256,
              urls.allSatisfy({ $0.pathExtension == fetchTicketExtension }),
              pendingFetchTickets.count + urls.count <= 256 else {
            sender.reply(toOpenOrPrint: .failure)
            return
        }
        for url in urls where activeFetchTicket != url.path && !pendingFetchTickets.contains(url) {
            pendingFetchTickets.append(url)
        }
        sender.reply(toOpenOrPrint: .success)
        drainFetchTickets()
    }

    private func fetchAlert(_ description: String) {
        status.stringValue = description
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "文件暂未打开"
        alert.informativeText = description
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    private func finishFetchTicket(_ issue: String? = nil) {
        if let description = issue { fetchAlert(description) }
        fetchingTicket = false
        restoring = false
        activeFetchTicket = nil
        resumeBackgroundPresentation()
        tick()
    }

    private func drainFetchTickets() {
        guard launchFinished, activeArchives.isEmpty, !restoring, !configuring, !presentingRelease,
              !pendingFetchTickets.isEmpty else { return }
        let url = pendingFetchTickets.removeFirst()
        restoring = true
        fetchingTicket = true
        activeFetchTicket = url.path
        do {
            let libraryID = try fetchTicketLibraryID(url)
            let ticket = try readFetchTicket(url, libraryID: libraryID)
            guard let jobs = store?.jobs, let directory = progressDirectory else {
                throw failure("本机归档队列未能打开，现有文件入口已保留。")
            }
            let matches = jobs.filter { $0.id.uuidString == ticket.jobID && $0.libraryID == ticket.archiveID &&
                                        $0.state == .complete && $0.releaseRoot != nil }
            guard matches.count == 1 else { throw failure("没有找到这个入口对应的已完成归档任务，请从对应的 Finder 归档库核对。") }
            let job = matches[0], config = try library(for: job)
            let journal = directory.appendingPathComponent(job.id.uuidString + ".release.json")
            status.stringValue = "正在取回文件到原位置…"
            refreshProgress()
            queue.async {
                do {
                    let pairing = try self.pairing(for: config)
                    // A reconnect must retain the ticket's original authentication key.
                    _ = try readFetchTicket(url, libraryID: libraryID)
                    let output = try command(python(), ["-B", try script("fetch_original"),
                        "--folder", job.path, "--device", String(job.device), "--inode", String(job.inode),
                        "--journal", journal.path, "--pairing", pairing.path, "--item", ticket.itemID])
                    let result = try JSONDecoder().decode(FetchOriginalResult.self, from: Data(output.utf8))
                    DispatchQueue.main.async {
                        do {
                            let original = try checkedFetchedFile(result, ticket: ticket, job: job)
                            guard NSWorkspace.shared.open(original) else {
                                throw failure("文件已取回并校验，请从原位置打开：" + original.path)
                            }
                            self.status.stringValue = "已取回并打开：" + original.path
                            self.finishFetchTicket()
                        } catch { self.finishFetchTicket(error.localizedDescription) }
                    }
                } catch { DispatchQueue.main.async { self.finishFetchTicket(error.localizedDescription) } }
            }
        } catch { finishFetchTicket(error.localizedDescription) }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshProgress()
    }

    private func pauseAction(for provider: ArchiveProvider) -> Selector {
        return provider == .baidu ? #selector(toggleBaiduPause) : #selector(toggleGooglePause)
    }

    @objc private func toggleBaiduPause() { toggleArchivePause(.baidu) }
    @objc private func toggleGooglePause() { toggleArchivePause(.google) }

    @objc private func toggleDisplayedArchivePause() {
        guard let id = displayedProgressID,
              let job = store?.jobs.first(where: { $0.id == id }) else { return }
        toggleArchivePause(job.provider)
    }

    private func toggleArchivePause(_ provider: ArchiveProvider) {
        guard let store = store else { return }
        let paused = store.isPaused(for: provider)
        let running = activeArchives[provider] != nil
        guard !paused || !running else { return }
        do {
            try store.setPaused(!paused, for: provider)
            table.reloadData()
            tick()
            let name = provider.finderName
            status.stringValue = paused ? "已继续" + name + "队列。" :
                (running ? name + "正在暂停，当前步骤会先安全完成。" : name + "队列已暂停。")
        } catch { message(error.localizedDescription) }
    }

    private func pauseControl(for provider: ArchiveProvider) -> (title: String, enabled: Bool) {
        let paused = store?.isPaused(for: provider) == true
        let pausing = paused && activeArchives[provider] != nil
        let title = pausing ? provider.finderName + "正在暂停…" : (paused ? "继续" : "暂停") + provider.finderName
        return (title, store != nil && !pausing)
    }

    private func runningArchive(for job: FolderJob) -> ActiveArchive? {
        guard let archive = activeArchives[job.provider], archive.id == job.id else { return nil }
        return archive
    }

    private func refreshProgress() {
        let jobs = store?.jobs ?? []
        for provider in managedProviders {
            let control = pauseControl(for: provider)
            pauseMenuItems[provider]?.title = control.title
            pauseMenuItems[provider]?.isEnabled = control.enabled
            pauseManagerButtons[provider]?.title = control.title
            pauseManagerButtons[provider]?.isEnabled = control.enabled
        }

        let running = jobs.compactMap { job -> (FolderJob, ActiveArchive)? in
            guard let archive = runningArchive(for: job) else { return nil }
            return (job, archive)
        }
        let pausedProviders = managedProviders.filter { store?.isPaused(for: $0) == true }
        var title = "归档"
        if let (job, archive) = running.first {
            queueSummary.title = running.map { entry in
                let provider = entry.0.provider
                let phase = pausedProviders.contains(provider) ? "正在暂停" : entry.1.stage
                return provider.finderName + " · " + phase
            }.joined(separator: "　")
            if running.count > 1 {
                title = "归档 · 2 项处理中"
            } else if pausedProviders.contains(job.provider) {
                title = "归档 · 正在暂停"
            } else if let value = archive.report, value.total > 0, value.verified < value.total {
                title = "归档 \(value.verified)/\(value.total)"
            } else { title = "归档 · 处理中" }
        } else if restoring {
            queueSummary.title = migratingEntries ? "正在更新旧归档的本机入口" :
                (fetchingTicket ? "正在取回文件到原位置" : "正在恢复文件夹")
            title = fetchingTicket ? "归档 · 取回中" : "归档 · 恢复中"
        } else if submissionIssue != nil {
            queueSummary.title = "有操作需要处理，请打开管理窗口"
            title = "归档 · 需处理"
        } else if jobs.contains(where: { $0.state.isWaiting && !pausedProviders.contains($0.provider) }) {
            queueSummary.title = "有任务正在等候或稍后重试"
            title = "归档 · 等待中"
        } else if !pausedProviders.isEmpty {
            queueSummary.title = pausedProviders.map { $0.finderName }.joined(separator: "、") + "队列已暂停"
            title = "归档 · 已暂停"
        } else if jobs.contains(where: { $0.state == .failed }) {
            queueSummary.title = "队列中有需要处理的任务"
            title = "归档 · 需处理"
        } else if let issue = migrationIssue {
            queueSummary.title = "旧归档入口待更新：" + issue
            title = "归档 · 待更新"
        } else if jobs.last?.state == .complete {
            queueSummary.title = "最近的归档任务已完成"
            title = "归档 · 已完成"
        } else {
            queueSummary.title = "归档队列空闲"
        }
        menuBarItem?.button?.title = title
        menuBarItem?.button?.toolTip = queueSummary.title
        if let id = displayedProgressID, let job = jobs.first(where: { $0.id == id }) {
            let archive = runningArchive(for: job)
            let paused = pausedProviders.contains(job.provider)
            let control = pauseControl(for: job.provider)
            progressPanel?.updatePauseButton(title: control.title, enabled: control.enabled)
            var report = archive?.report
            if paused && job.state.isWaiting, let directory = progressDirectory,
               let data = try? Data(contentsOf: directory.appendingPathComponent(id.uuidString + ".json")) {
                report = try? JSONDecoder().decode(FolderProgress.self, from: data)
            }
            progressPanel?.update(job: job, stage: report?.stage ?? archive?.stage ?? "",
                                  verified: report?.verified ?? 0, total: report?.total ?? 0, queuePaused: paused)
        } else {
            progressPanel?.updatePauseButton(title: "暂停归档", enabled: false)
        }
    }

    private func progressWindow() -> FolderProgressWindow {
        if let panel = progressPanel { return panel }
        let panel = FolderProgressWindow(target: self, showManager: #selector(showManager),
                                         togglePause: #selector(toggleDisplayedArchivePause))
        progressPanel = panel
        return panel
    }

    private func showProgress(_ id: UUID) {
        displayedProgressID = id
        let panel = progressWindow()
        refreshProgress()
        panel.orderFrontRegardless()
    }

    @objc private func showBaiduProgress() { showCurrentProgress(for: .baidu) }
    @objc private func showGoogleProgress() { showCurrentProgress(for: .google) }

    private func showCurrentProgress(for provider: ArchiveProvider) {
        guard let store = store else { showManager(); return }
        let waiting = store.jobs.first { $0.provider == provider && $0.state.isWaiting }
        let last = store.jobs.last { $0.provider == provider }
        guard let id = activeArchives[provider]?.id ?? waiting?.id ?? last?.id else { showManager(); return }
        showProgress(id)
    }

    private func showProgressIssue(_ issue: String) {
        displayedProgressID = nil
        let panel = progressWindow()
        refreshProgress()
        panel.showIssue(issue)
        panel.orderFrontRegardless()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showManager()
        return false
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { return false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if !activeArchives.isEmpty || restoring { message("文件操作正在进行，完成后可以退出。"); return .terminateCancel }
        return .terminateNow
    }
    func applicationWillTerminate(_ note: Notification) {
        if let monitor = managerClickMonitor { NSEvent.removeMonitor(monitor) }
        timer?.invalidate()
        networkMonitor.cancel()
        for connection in [baiduConnection, googleConnection] {
            connection.queue.sync {
                for endpoint in connection.bridges.values where endpoint.process.isRunning { endpoint.process.terminate() }
            }
        }
    }
    private var managerIsShowing: Bool {
        guard let manager = window else { return false }
        return manager.isVisible && !manager.isMiniaturized
    }

    private func resumeBackgroundPresentation(afterResigningActive: Bool = false) {
        guard !presentingRelease, !configuring, !restoring, NSApp.modalWindow == nil,
              afterResigningActive || !managerIsShowing || !NSApp.isActive else { return }
        NSApp.setActivationPolicy(.prohibited)
    }

    func applicationDidResignActive(_ notification: Notification) {
        if managerIsShowing { resumeBackgroundPresentation(afterResigningActive: true) }
    }

    func windowWillClose(_ notification: Notification) {
        DispatchQueue.main.async { self.resumeBackgroundPresentation() }
    }

    func windowDidMiniaturize(_ notification: Notification) {
        resumeBackgroundPresentation()
    }

    @objc func showManager() {
        NSApp.setActivationPolicy(.accessory)
        if let modal = NSApp.modalWindow {
            modal.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let manager = window ?? buildManagerWindow()
        window = manager
        if manager.isMiniaturized { manager.deminiaturize(nil) }
        manager.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        refreshProgress()
        if let issue = submissionIssue {
            status.stringValue = issue
        } else if table.selectedRow < 0, let jobs = store?.jobs,
                  let row = jobs.firstIndex(where: { runningArchive(for: $0) != nil }) ?? jobs.indices.last {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            table.scrollRowToVisible(row)
        }
    }
    private func message(_ value: String) { DispatchQueue.main.async { self.status.stringValue = value } }
    private func recordIssue(_ value: String) {
        let update = {
            self.submissionIssue = value
            self.status.stringValue = value
        }
        if Thread.isMainThread { update() } else { DispatchQueue.main.async(execute: update) }
    }
    private func displayLibraries() {
        let libraries = connectedLibraries()
        libraryLabel.stringValue = libraries.isEmpty ? "请连接归档库" : libraries.map {
            $0.provider.displayName + " · 归档库编号（换机用） " + $0.archiveID
        }.joined(separator: "\n")
    }

    private func chooseProvider(_ title: String, options: [ArchiveProvider]) -> ArchiveProvider? {
        if options.count == 1 { return options[0] }
        guard !options.isEmpty else { return nil }
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
        let dialog = NSAlert()
        dialog.messageText = title
        for provider in options { dialog.addButton(withTitle: provider.displayName) }
        dialog.addButton(withTitle: "取消")
        let offset = dialog.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return options.indices.contains(offset) ? options[offset] : nil
    }

    private func archiveProvider(for folder: URL, requested: ArchiveProvider? = nil) throws -> ArchiveProvider? {
        guard let store = store else { throw failure("本机归档队列未能打开。") }
        let bound = try store.boundProvider(for: folder)
        if let requested = requested {
            if let bound = bound, bound != requested {
                throw failure("此文件夹或其子目录已绑定" + bound.displayName + "。请从 Services 选择「" + bound.finderName + "」。")
            }
            _ = try library(requested)
            return requested
        }
        if let provider = bound {
            _ = try library(provider)
            return provider
        }
        let options = connectedLibraries().map { $0.provider }
        guard !options.isEmpty else { throw failure("请先在归档管理窗口连接一个归档库。") }
        return chooseProvider("选择此文件夹的归档网盘", options: options)
    }

    private func saveConnection(_ config: Library) throws {
        let other: ArchiveProvider = config.provider == .baidu ? .google : .baidu
        guard (try? library(other).archiveID) != config.archiveID else {
            throw failure("两个网盘需要使用不同的归档库编号。")
        }
        try JSONEncoder().encode(config).write(to: support().appendingPathComponent(config.settingsFile), options: .atomic)
        displayLibraries()
        submissionIssue = nil
        connection(for: config.provider).queue.async {
            do { _ = try self.start(config); self.message("已连接" + config.provider.displayName + "归档库。") }
            catch { self.recordIssue(error.localizedDescription) }
        }
    }

    @objc func configure() {
        guard activeArchives.isEmpty, !restoring, !configuring else { message("请等待当前操作完成。"); return }
        configuring = true
        defer { configuring = false; resumeBackgroundPresentation() }
        guard let provider = chooseProvider("连接归档库", options: [.baidu, .google]) else { return }
        if provider == .google {
            do {
                if let config = try googleConfiguration() { try saveConnection(config) }
            } catch { message(error.localizedDescription) }
            return
        }
        let panel = NSOpenPanel()
        panel.message = "先在这台 Mac 上登录并授权原来的百度账号，再选择已授权的 bdpan 工具。"
        guard panel.runModal() == .OK, let tool = panel.url else { return }
        let alert = NSAlert()
        alert.messageText = "归档库编号"
        alert.informativeText = "在新 Mac 上填入原归档库的编号。新建归档库时留空。"
        let field = NSTextField(frame: NSMakeRect(0, 0, 360, 24))
        field.stringValue = (try? library().archiveID) ?? ""
        alert.accessoryView = field
        alert.addButton(withTitle: "连接"); alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let entered = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let id = entered.isEmpty ? UUID() : UUID(uuidString: entered), fm.isExecutableFile(atPath: tool.path)
            else { message("请选择可执行的百度工具，并填写有效的归档库编号。"); return }
        do {
            let config = Library(binary: try privateTool(tool), archiveID: id.uuidString.lowercased())
            try saveConnection(config)
        } catch { message(error.localizedDescription) }
    }

    private func googleConfiguration() throws -> Library? {
        let home = fm.homeDirectoryForCurrentUser
        let prior = try? library(.google)
        let colabPaths = [prior?.binary ?? "", home.appendingPathComponent(".local/bin/colab").path,
                          "/usr/local/bin/colab", "/opt/homebrew/bin/colab"]
        let cli: String
        if let found = colabPaths.first(where: { fm.isExecutableFile(atPath: $0) }) {
            cli = found
        } else {
            let picker = NSOpenPanel()
            picker.message = "选择已安装的 Google Colab CLI 可执行文件。"
            guard picker.runModal() == .OK, let tool = picker.url else { return nil }
            guard fm.isExecutableFile(atPath: tool.path) else { throw failure("请选择可执行的 colab 工具。") }
            cli = tool.path
        }
        let storage = home.appendingPathComponent("Library/CloudStorage")
        let candidates = (try? fm.contentsOfDirectory(at: storage, includingPropertiesForKeys: [.isDirectoryKey],
                                                       options: .skipsHiddenFiles)) ?? []
        let mirrors = candidates.filter { $0.lastPathComponent.hasPrefix("GoogleDrive-") }
            .map { $0.appendingPathComponent("My Drive/Mac Finder Archive") }
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        let mirror: URL
        if let previous = prior?.google?.mirror, let found = mirrors.first(where: { $0.path == previous }) {
            mirror = found
        } else if mirrors.count == 1 {
            mirror = mirrors[0]
        } else {
            guard let chosen = chooseDirectory(prompt: "使用此归档目录", message:
                "选择 Google Drive 桌面客户端「My Drive」中的「Mac Finder Archive」。") else { return nil }
            guard mirrors.contains(where: { $0.standardizedFileURL == chosen.standardizedFileURL }) else {
                throw failure("请先登录 Google Drive 桌面客户端，再选择 My Drive 下的 Mac Finder Archive。")
            }
            mirror = chosen
        }
        let dialogue = NSAlert()
        dialogue.messageText = "连接 Google Drive"
        dialogue.informativeText = "Colab 会话用于并行上传。请先在终端运行 colab new -s 会话名 和 colab drivemount -s 会话名。换机时填原归档库编号。rclone 远程名留空时用独立回读校验。"
        let session = NSTextField(string: prior?.google?.session ?? "mac-finder-archive")
        let identifier = NSTextField(string: prior?.archiveID ?? "")
        let remote = NSTextField(string: prior?.google?.remote ?? "")
        session.placeholderString = "Colab 会话名"
        identifier.placeholderString = "归档库编号 · 新建可留空"
        remote.placeholderString = "rclone 远程名 · 可选，例如 gdrive"
        let fields = NSStackView(views: [session, identifier, remote])
        fields.orientation = .vertical
        fields.alignment = .leading
        fields.spacing = 8
        fields.frame = NSRect(x: 0, y: 0, width: 360, height: 92)
        for field in [session, identifier, remote] { field.widthAnchor.constraint(equalToConstant: 360).isActive = true }
        dialogue.accessoryView = fields
        dialogue.addButton(withTitle: "连接")
        dialogue.addButton(withTitle: "取消")
        guard dialogue.runModal() == .alertFirstButtonReturn else { return nil }
        let sessionName = session.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let requested = identifier.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let remoteName = remote.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard sessionName.range(of: "^[A-Za-z0-9][A-Za-z0-9_.-]{0,79}$", options: .regularExpression) != nil,
              let id = requested.isEmpty ? UUID() : UUID(uuidString: requested) else {
            throw failure("请填写有效的 Colab 会话名和归档库编号。")
        }
        var options = GoogleLibrary(session: sessionName, mirror: mirror.path)
        if !remoteName.isEmpty {
            guard remoteName.range(of: "^[A-Za-z0-9][A-Za-z0-9_.-]{0,79}$", options: .regularExpression) != nil,
                  let rclone = ["/usr/local/bin/rclone", "/opt/homebrew/bin/rclone",
                                home.appendingPathComponent(".local/bin/rclone").path]
                    .first(where: { fm.isExecutableFile(atPath: $0) }) else {
                throw failure("请安装 rclone 并填入已授权的远程名，或留空使用回读校验。")
            }
            options.rclone = rclone
            options.remote = remoteName
        }
        return Library(binary: cli, archiveID: id.uuidString.lowercased(), google: options)
    }

    private func connection(for provider: ArchiveProvider) -> ArchiveConnection {
        return provider == .baidu ? baiduConnection : googleConnection
    }

    private func pairing(for config: Library) throws -> URL {
        return try connection(for: config.provider).queue.sync { try start(config) }
    }

    private func start(_ config: Library) throws -> URL {
        let connection = self.connection(for: config.provider)
        if let current = connection.bridges[config.archiveID] {
            if current.process.isRunning && current.library == config { return current.pairing }
            if current.process.isRunning { current.process.terminate(); current.process.waitUntilExit() }
            connection.bridges.removeValue(forKey: config.archiveID)
        }
        guard UUID(uuidString: config.archiveID) != nil else { throw failure("归档库 ID 无效。") }
        let root = try support().appendingPathComponent(config.archiveID)
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let pairing = root.appendingPathComponent("pairing.json")
        let ready = root.appendingPathComponent("ready-" + UUID().uuidString)
        defer { try? fm.removeItem(at: ready) }
        let log = root.appendingPathComponent("连接.log")
        if !fm.fileExists(atPath: log.path) { fm.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        let output = try FileHandle(forWritingTo: log)
        defer { output.closeFile() }
        output.seekToEndOfFile()
        let task = Process()
        task.executableURL = try python()
        var arguments = ["-B", "-u", try script("bridge"), "--archive-id", config.archiveID,
                         "--pairing", pairing.path, "--reuse-pairing", "--ready-file", ready.path]
        if let google = config.google {
            arguments += ["--colab", config.binary, "--colab-session", google.session, "--google-mirror", google.mirror]
            if let rclone = google.rclone, let remote = google.remote {
                arguments += ["--google-rclone", rclone, "--google-remote", remote]
            }
        } else {
            arguments += ["--bdpan", config.binary]
        }
        task.arguments = arguments
        task.standardInput = FileHandle.nullDevice; task.standardOutput = output; task.standardError = output
        try task.run()
        let deadline = ProcessInfo.processInfo.systemUptime + 45
        while !fm.fileExists(atPath: ready.path) {
            guard task.isRunning, ProcessInfo.processInfo.systemUptime < deadline else {
                if task.isRunning { task.terminate() }
                throw failure(config.provider.displayName + "归档连接未能启动，请核对归档工具和连接配置。")
            }
            Thread.sleep(forTimeInterval: 0.12)
        }
        connection.bridges[config.archiveID] = RunningBridge(library: config, process: task, pairing: pairing)
        return pairing
    }

    private func native(_ pairing: URL, for library: Library, needsSymlinks: Bool = false) throws -> URL? {
        let (data, pair) = try readFinderPairing(pairing.path)
        guard pair.provider == library.provider, pair.archiveID == library.archiveID else {
            throw failure("本机连接与所选网盘的归档库不一致，请重新连接。")
        }
        guard let host = pair.provider.finderHosts().first, let executable = host.executableURL else {
            throw failure("请先安装配套的「" + pair.provider.finderName + ".app」访达扩展。")
        }
        if needsSymlinks && host.object(forInfoDictionaryKey: "BaiduFolderSymlinks") as? Bool != true {
            throw failure("请更新配套的访达扩展，以便 Finder 正确打开归档里的符号链接。")
        }
        let input = Pipe()
        input.fileHandleForWriting.write(data)
        input.fileHandleForWriting.closeFile()
        let result = try command(executable, ["--register-library", "-"], input: input.fileHandleForReading)
        guard !result.contains("userEnabled=0") else {
            let name = host.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? pair.provider.finderName
            throw failure("请打开 System Settings → General → Login Items & Extensions → File Providers，启用「" + name + "」。")
        }
        for line in result.components(separatedBy: .newlines) where line.hasPrefix("OPEN_URL=") {
            let raw = String(line.dropFirst(9))
            let url = raw.hasPrefix("/") ? URL(fileURLWithPath: raw) : URL(string: raw)
            if let local = url, local.isFileURL { return local }
        }
        return nil
    }

    @objc func openLibrary() {
        let available = connectedLibraries()
        guard !available.isEmpty else { message("请先连接归档库。"); return }
        guard let provider = chooseProvider("打开 Finder 归档位置", options: available.map({ $0.provider })),
              let config = available.first(where: { $0.provider == provider }) else { return }
        connection(for: provider).queue.async {
            do {
                let url = try self.native(self.start(config), for: config)
                DispatchQueue.main.async {
                    if let location = url, NSWorkspace.shared.open(location) { self.message("已打开归档位置。") }
                    else { self.message("请从 Finder 的 Locations 打开已连接的归档库。") }
                }
            } catch { self.message(error.localizedDescription) }
        }
    }

    @objc func manageSyncRoots() {
        do {
            var settings = try SyncRoots(directory: support())
            while true {
                switch chooseSyncRootEdit(settings.roots) {
                case .done: return
                case .add:
                    if let root = chooseDirectory(prompt: "添加根目录", message: "选择同步盘在本机使用的根目录。") {
                        try settings.remember(root)
                    }
                case .replace(let old):
                    if let root = chooseDirectory(prompt: "更改根目录", message: "为所选同步盘指定新的根目录。",
                                                  initial: URL(fileURLWithPath: old.path).deletingLastPathComponent()) {
                        try settings.replace(old: old, with: root)
                    }
                case .forget(let root):
                    try settings.forget(root)
                }
            }
        } catch { message(error.localizedDescription) }
    }

    @objc func choose() {
        if let url = chooseDirectory(prompt: "归档文件夹", message: "选择要归档并保留原件的文件夹。隐藏项和常见临时文件会留在本机。") {
            prepareCopy(url)
        }
    }

    private func prepareCopy(_ folder: URL) {
        guard !presentingRelease, !restoring, !configuring else { message("请等待当前操作完成。"); return }
        presentingRelease = true
        defer { presentingRelease = false; resumeBackgroundPresentation() }
        do {
            guard let provider = try archiveProvider(for: folder) else { return }
            let id = try enqueue(folder, provider: provider)
            showProgress(id)
        } catch {
            recordIssue(error.localizedDescription)
            showProgressIssue(error.localizedDescription)
        }
    }

    @objc func chooseRelease() {
        if let url = chooseDirectory(prompt: "选择文件夹", message: "选择待归档的文件夹，下一步核对目录和释放操作。") {
            prepareRelease(url)
        }
    }

    @objc(archiveSelectedFolderToBaidu:userData:error:)
    func archiveSelectedFolderToBaidu(_ board: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        serviceRelease(board, provider: .baidu, error: error)
    }

    @objc(archiveSelectedFolderToGoogle:userData:error:)
    func archiveSelectedFolderToGoogle(_ board: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        serviceRelease(board, provider: .google, error: error)
    }

    private func serviceRelease(_ board: NSPasteboard, provider: ArchiveProvider, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              urls.count == 1, urls[0].isFileURL else { error.pointee = "请选择一个文件夹。"; return }
        let selected = urls[0]
        // Return to Finder first so its Services timeout cannot interrupt confirmation.
        DispatchQueue.main.async { self.prepareRelease(selected, requested: provider) }
    }

    private func prepareRelease(_ url: URL, requested: ArchiveProvider? = nil) {
        guard !restoring, !configuring else { message("请等待当前操作完成。"); return }
        pendingReleaseFolders.append((url, requested))
        guard !presentingRelease else { return }
        presentingRelease = true
        defer {
            presentingRelease = false
            resumeBackgroundPresentation()
        }
        while !pendingReleaseFolders.isEmpty {
            let (folder, provider) = pendingReleaseFolders.removeFirst()
            confirmSelectedFolder(folder, requested: provider)
        }
    }

    private func confirmSelectedFolder(_ url: URL, requested: ArchiveProvider?) {
        let front = NSWorkspace.shared.frontmostApplication
        defer {
            if let previous = front, previous.processIdentifier != ProcessInfo.processInfo.processIdentifier, NSApp.isActive {
                _ = previous.activate(options: [])
            }
        }
        do {
            let identity = try FolderJob.identity(url)
            guard let provider = try archiveProvider(for: url, requested: requested) else { return }
            let config = try library(provider)
            try checkSource(url, library: config)
            if let original = try priorArchive(for: url, libraryID: config.archiveID, identity: identity, provider: provider),
               let binding = original.releaseRoot {
                let root = URL(fileURLWithPath: binding.path)
                let relative = url.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
                NSApp.setActivationPolicy(.accessory)
                guard case .release = confirmRelease(source: url, root: root, relative: relative,
                    cloudPath: original.cloudPath, preferenceNote: nil, existingArchive: true,
                    providerName: provider.displayName) else { return }
                guard try library(provider) == config,
                      try FolderJob.identity(url) == identity else {
                    throw failure("归档库或源文件夹已改变，请在 Finder 中重新选择。")
                }
                let id = try enqueue(url, releaseRoot: binding, confirmedIdentity: identity, original: original, provider: provider)
                showProgress(id)
                return
            }
            let directory = try support()
            let settings = try SyncRoots(directory: directory)
            let defaultRoot = try settings.resolve(folder: url)
            var binding = defaultRoot
            var hasExplicitRoot = false
            var remember = false
            NSApp.setActivationPolicy(.accessory)
            while true {
                let root = URL(fileURLWithPath: binding.path)
                let relative = url.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
                let pending = store?.jobs.first { job in
                    job.provider == provider && job.libraryID == config.archiveID && job.path == url.path &&
                    (job.device, job.inode) == identity && job.releaseRoot == binding &&
                    [.queued, .running, .retrying].contains(job.state)
                }
                let source = binding.cloudSource
                let cloudRelative = ([source.name] + source.subpath + [relative]).joined(separator: "/")
                let cloud = pending?.cloudPath ?? FolderJob.cloudPath(libraryID: config.archiveID, relative: cloudRelative, provider: provider)
                var preferenceNote: String? = nil
                if remember && settings.isRemembered(defaultRoot) &&
                    root.pathComponents.count < URL(fileURLWithPath: defaultRoot.path).pathComponents.count {
                    preferenceNote = "将记住这个根目录。此文件夹下次归档时仍优先采用更近的「" + defaultRoot.path +
                        "」。如需替换它，可在「同步盘根目录…」中更改。"
                }
                switch confirmRelease(source: url, root: root, relative: relative, cloudPath: cloud,
                                      preferenceNote: preferenceNote, providerName: provider.displayName) {
                case .cancel: return
                case .changeRoot:
                    if let choice = chooseSourceRoot(initial: root) {
                        binding = try settings.explicitRoot(choice.root, for: url)
                        hasExplicitRoot = true
                        remember = choice.remember
                    }
                case .release:
                    var current = try SyncRoots(directory: directory)
                    let automatic = try current.resolve(folder: url)
                    let checked = hasExplicitRoot ? try current.explicitRoot(root, for: url) : automatic
                    guard try library(provider) == config, checked == binding,
                          try FolderJob.identity(url) == identity else {
                        throw failure("归档库、源文件夹或所选根目录已改变，请重新选择。")
                    }
                    if remember { try current.remember(root) }
                    let id = try enqueue(url, releaseRoot: binding, confirmedIdentity: identity, provider: provider)
                    showProgress(id)
                    return
                }
            }
        } catch {
            recordIssue(error.localizedDescription)
            showProgressIssue(error.localizedDescription)
        }
    }

    private func priorArchive(for url: URL, libraryID: String, identity: (UInt64, UInt64),
                              provider: ArchiveProvider, boundTo previousID: UUID? = nil) throws -> FolderJob? {
        let original = store?.completedRelease(path: url.path, libraryID: libraryID, identity: identity, provider: provider)
        if let expected = previousID {
            guard original?.id == expected else {
                throw failure("没有找到本次操作绑定的原归档，请在 Finder 中核对。")
            }
        } else if original != nil {
            var info = stat()
            let entry = url.appendingPathComponent("百度归档", isDirectory: false)
            if lstat(entry.path, &info) != 0 {
                guard errno == ENOENT else { throw failure("无法核对原文件夹里的归档入口。") }
                return nil
            }
        }
        if let original = original { try entryMigrations?.requireSupportedFormat(original) }
        return original
    }

    @discardableResult
    private func enqueue(_ url: URL, releaseRoot: ReleaseRoot? = nil, confirmedIdentity: (UInt64, UInt64)? = nil,
                         original: FolderJob? = nil, provider: ArchiveProvider) throws -> UUID {
        var directory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &directory), directory.boolValue else {
            throw failure("请选择一个文件夹。")
        }
        guard let store = store else { throw failure("本机队列未能打开，请检查应用提示后重试。") }
        let config = try library(provider)
        try checkSource(url, library: config)
        let libraryID = config.archiveID
        let prior: FolderJob?
        let copyRoot: ReleaseRoot?
        if releaseRoot != nil {
            prior = original
            copyRoot = nil
        } else {
            prior = try priorArchive(for: url, libraryID: libraryID, identity: FolderJob.identity(url), provider: provider)
            copyRoot = try prior?.releaseRoot ?? SyncRoots(directory: support()).resolve(folder: url, releasing: false)
        }
        let id = try store.submit(url, libraryID: libraryID, releaseRoot: releaseRoot,
                                  confirmedIdentity: confirmedIdentity, copyRoot: copyRoot, priorArchive: prior, provider: provider)
        submissionIssue = nil
        table.reloadData()
        if let index = store.jobs.firstIndex(where: { $0.id == id }) {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            table.scrollRowToVisible(index)
        }
        tick()
        return id
    }

    private func checkSource(_ folder: URL, library config: Library) throws {
        guard let google = config.google ?? (try? library(.google))?.google else { return }
        let source = folder.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let mirror = URL(fileURLWithPath: google.mirror).standardizedFileURL.resolvingSymlinksInPath().pathComponents
        guard !source.starts(with: mirror), !mirror.starts(with: source) else {
            throw failure("源文件夹与 Google Drive 归档目录重叠。请选择其外部的文件夹。")
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { return store?.jobs.count ?? 0 }

    func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int) -> Any? {
        guard let jobs = store?.jobs, jobs.indices.contains(row) else { return nil }
        let job = jobs[row]
        let label: String
        let paused = store?.isPaused(for: job.provider) == true
        switch job.state {
        case .queued: label = paused ? "已暂停" : "等候中"
        case .running: label = paused ? "正在暂停" : (runningArchive(for: job)?.stage ?? "处理中")
        case .retrying: label = paused ? "已暂停" : "稍后自动重试"
        case .failed: label = "需处理"
        case .complete: label = job.releaseRoot == nil ? "已校验" : "已释放"
        }
        let operation = job.releaseRoot == nil ? "保留原件" : "归档并释放"
        return job.cloudRelativePath + "    ·    " + job.provider.displayName + "    ·    " + operation + "    ·    " + label
    }

    func tableViewSelectionDidChange(_ notification: Notification) { displaySelection() }

    @objc func copyCloudPath() {
        guard let jobs = store?.jobs, jobs.indices.contains(table.selectedRow) else {
            message("请先在队列中选择文件夹。")
            return
        }
        let path = jobs[table.selectedRow].cloudPath
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
        status.stringValue = "已复制网盘路径：" + path
    }

    private func displaySelection() {
        let row = table.selectedRow
        guard let jobs = store?.jobs, jobs.indices.contains(row) else { return }
        let job = jobs[row]
        status.stringValue = runningArchive(for: job)?.stage ?? (job.detail.isEmpty ? job.path : job.detail)
    }

    @discardableResult
    private func showEntries(for job: FolderJob, journal: URL, pairing: URL,
                             repairExisting: Bool = false, automatic: Bool = false) throws -> FileEntriesReceipt {
        var arguments = ["-B", try script("file_entries"), "--folder", job.path,
                                   "--device", String(job.device), "--inode", String(job.inode),
                                   "--journal", journal.path, "--pairing", pairing.path,
                                   "--alias-helper", Bundle.main.executableURL!.path]
        if repairExisting { arguments.append("--repair-existing") }
        if automatic { arguments.append("--auto-upgrade") }
        let output = try command(python(), arguments)
        let receipt = try JSONDecoder().decode(FileEntriesReceipt.self, from: Data(output.utf8))
        guard receipt.created >= 0, (receipt.restored ?? 0) >= 0 else { throw failure("文件入口回执无效，请核对原位置。") }
        return receipt
    }

    @objc func showSelectedEntries() {
        guard activeArchives.isEmpty, !restoring, !configuring else { message("请等待当前操作完成。"); return }
        guard let jobs = store?.jobs, jobs.indices.contains(table.selectedRow),
              let directory = progressDirectory else { message("请先选中一个已释放的归档任务。"); return }
        let selected = jobs[table.selectedRow]
        let job: FolderJob
        if let id = selected.rearchiveOf {
            guard let original = jobs.first(where: { $0.id == id && $0.libraryID == selected.libraryID &&
                $0.path == selected.path && $0.device == selected.device && $0.inode == selected.inode &&
                $0.rearchiveOf == nil }) else { message("找不到本次任务对应的原归档。"); return }
            job = original
        } else {
            job = selected
        }
        guard job.state == .complete, job.releaseRoot != nil else { message("请选中已完成释放的任务。"); return }
        do {
            try entryMigrations?.requireSupportedFormat(job)
            let config = try library(for: job)
            restoring = true
            status.stringValue = "正在修复原位置：核验本机已有正文，其余显示文件替身…"
            queue.async {
                do {
                    let pairing = try self.pairing(for: config)
                    let journal = directory.appendingPathComponent(job.id.uuidString + ".release.json")
                    let result = try self.showEntries(for: job, journal: journal, pairing: pairing, repairExisting: true)
                    DispatchQueue.main.async {
                        self.rememberEntryFormat(job)
                        self.endRestore("已将本机已有正文取回原位置 " + String(result.restored ?? 0) +
                            " 份，其余显示文件替身，双击即可取回：" + job.path)
                    }
                } catch { self.endRestore("原位置修复未完成。" + error.localizedDescription) }
            }
        } catch { message(error.localizedDescription) }
    }

    @objc func retrySelected() {
        guard let store = store, store.jobs.indices.contains(table.selectedRow) else { return }
        let job = store.jobs[table.selectedRow]
        guard job.state == .failed || job.state == .retrying else { return }
        do {
            _ = try library(for: job)
            try store.validateForExecution(job)
            try store.update(job.id) { $0.state = .queued; $0.attempts = 0; $0.nextAttempt = nil; $0.detail = "" }
            table.reloadData()
            tick()
        } catch { message(error.localizedDescription) }
    }

    @objc func restoreFolder() {
        guard activeArchives.isEmpty, !restoring, !configuring, !presentingRelease else { message("请等待当前操作完成。"); return }
        let available = connectedLibraries()
        guard !available.isEmpty else { message("请先连接归档库。"); return }
        restoring = true
        guard let provider = chooseProvider("从哪个网盘恢复", options: available.map({ $0.provider })),
              let config = available.first(where: { $0.provider == provider }) else { restoring = false; return }
        status.stringValue = "正在读取" + provider.displayName + "的可恢复目录…"
        queue.async {
            do {
                let pairing = try self.pairing(for: config)
                let output = try command(python(), ["-B", try script("folder_restore"), "--pairing", pairing.path, "--list"])
                let options = try JSONDecoder().decode([RestoreOption].self, from: Data(output.utf8))
                guard options.allSatisfy({ $0.valid }) else { throw failure("云端恢复清单包含无效的相对路径。") }
                DispatchQueue.main.async { self.chooseRestoreTarget(options, pairing: pairing, config: config) }
            } catch { self.endRestore(error.localizedDescription) }
        }
    }

    private func endRestore(_ description: String) {
        DispatchQueue.main.async {
            self.restoring = false
            self.resumeBackgroundPresentation()
            self.status.stringValue = description
            self.tick()
        }
    }

    private func rememberEntryFormat(_ job: FolderJob) {
        do {
            try entryMigrations?.succeeded(job)
            migrationIssue = entryMigrations?.latestIssue(libraryID: job.libraryID)
        } catch {
            // Stop automatic work if its durable success cannot be recorded.
            entryMigrations = nil
            recordIssue("入口已处理，但升级记录未保存。自动升级已暂停。" + error.localizedDescription)
        }
    }

    private func upgradeOldEntries(_ config: Library, jobs: [FolderJob], directory: URL) {
        guard launchFinished, Date() >= migrationNotBefore, networkAvailable, activeArchives.isEmpty,
              !restoring, !configuring, !presentingRelease, pendingFetchTickets.isEmpty,
              let migrations = entryMigrations,
              let job = migrations.next(in: jobs, libraryID: config.archiveID) else { return }
        restoring = true
        migratingEntries = true
        status.stringValue = "正在更新旧归档入口：" + job.path
        let journal = directory.appendingPathComponent(job.id.uuidString + ".release.json")
        queue.async {
            var issue: String?
            do {
                let pairing = try self.pairing(for: config)
                _ = try self.showEntries(for: job, journal: journal, pairing: pairing,
                                         repairExisting: true, automatic: true)
            } catch { issue = error.localizedDescription }
            DispatchQueue.main.async {
                if let error = issue {
                    do {
                        try migrations.failed(job, message: error)
                        self.migrationIssue = error
                        self.status.stringValue = "入口更新暂未完成，原位置已保留；稍后会重试，也可选中任务点「修复原位置」。" + error
                    } catch {
                        self.entryMigrations = nil
                        self.recordIssue("自动入口升级已暂停：" + error.localizedDescription)
                    }
                } else {
                    self.rememberEntryFormat(job)
                    self.status.stringValue = "已更新归档入口，可从原位置打开文件：" + job.path
                }
                self.migratingEntries = false
                self.restoring = false
                self.resumeBackgroundPresentation()
                self.tick()
            }
        }
    }

    private func chooseRestoreTarget(_ options: [RestoreOption], pairing: URL, config: Library) {
        guard !options.isEmpty else {
            endRestore("这个库还没有可按原路径恢复的归档。可从 Finder 的归档位置复制到指定目录。")
            return
        }
        guard let option = selectRestoreOption(options) else { endRestore("已取消恢复。"); return }
        let original = store?.existingRestoreRoot(libraryID: config.archiveID, relative: option.relativePath,
                                                  sourceName: option.sourceRootName, sourceSubpath: option.sourceRootSubpath ?? [],
                                                  provider: config.provider)
        let relativeName = option.relativePath.joined(separator: "/")
        let explanation = original == nil ? "选择本机的恢复位置。" : "已定位到归档时使用的位置，也可以另选目录。"
        guard let root = chooseDirectory(prompt: "使用此位置", message: explanation + "将在所选位置内恢复「" +
                                            relativeName + "」。", initial: original) else {
            endRestore("已取消恢复。"); return
        }
        do {
            let binding = try ReleaseRoot(root)
            let target = option.relativePath.reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }
            guard confirmRestore(destination: target) else { endRestore("已取消恢复。"); return }
            guard let store = store else { throw failure("本机归档队列未能打开。") }
            try checkSource(target, library: config)
            try store.reserveRestoredFolder(target, provider: config.provider)
            let relative = String(decoding: try JSONEncoder().encode(option.relativePath), as: UTF8.self)
            status.stringValue = "正在从" + config.provider.displayName + "恢复至 " + target.path
            queue.async {
                do {
                    _ = try command(python(), ["-B", try script("folder_restore"), "--pairing", pairing.path,
                        "--root-id", option.rootID, "--sync-root", root.path, "--expected-relative", relative,
                        "--root-device", String(binding.device), "--root-inode", String(binding.inode),
                        "--alias-helper", Bundle.main.executableURL!.path])
                    DispatchQueue.main.async {
                        do {
                            try store.reserveRestoredFolder(target, provider: config.provider)
                            self.endRestore("已恢复并校验：" + target.path)
                        } catch { self.endRestore("文件已恢复并校验，但未能更新本机归档绑定：" + error.localizedDescription) }
                    }
                } catch { self.endRestore("恢复未完成：" + error.localizedDescription) }
            }
        } catch { endRestore(error.localizedDescription) }
    }

    private func rearchiveSummary(_ job: FolderJob, original: FolderJob, directory: URL,
                                  progress: URL, pauseFile: URL, config: Library) throws -> String {
        let pairing = try self.pairing(for: config)
        let journal = directory.appendingPathComponent(original.id.uuidString + ".release.json")
        let releasesSpace = job.releaseRoot != nil
        var arguments = ["-B", try script("rearchive"), "--folder", job.path,
                         "--device", String(job.device), "--inode", String(job.inode),
                         "--journal", journal.path, "--pairing", pairing.path,
                         "--alias-helper", Bundle.main.executableURL!.path, "--progress-file", progress.path,
                         "--pause-file", pauseFile.path,
                         "--save-changes"]
        if !releasesSpace { arguments.append("--keep-local") }
        if job.provider == .google { arguments.append("--parallel-colab") }
        if fileMetadataProviderAvailable(job.provider, requirePrivatePermissions: true) { arguments.append("--private-permissions") }
        let output = try command(python(), arguments)
        let receipt = try JSONDecoder().decode(RearchiveReceipt.self, from: Data(output.utf8))
        guard !receipt.absent else {
            throw failure("原归档入口已不在。可从 Finder 侧栏的归档位置查看或恢复文件。")
        }
        guard let name = receipt.name, name == URL(fileURLWithPath: job.path).lastPathComponent,
              let checked = receipt.checked, let released = receipt.released,
              let releasedBytes = receipt.releasedBytes, let preserved = receipt.preserved,
              checked >= 0, released >= 0, released <= checked, releasedBytes >= 0, preserved >= 0,
              releasesSpace || (released == 0 && releasedBytes == 0) else {
            throw failure("再次归档的回执未能核对，请查看原文件夹和所选归档库。")
        }
        let saved = receipt.saved ?? 0
        let path = receipt.supplementPath?.components(separatedBy: "/") ?? []
        guard saved >= 0, (saved == 0 && receipt.supplementPath == nil) ||
                (saved > 0 && path.count >= 2 && path.first == "补充归档" &&
                 path.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })) else {
            throw failure("补充归档的回执未能核对，请查看原文件夹和所选归档库。")
        }
        var result = "已核对「" + name + "」的" + job.provider.displayName + "原归档，共 " + String(checked) + " 份文件。"
        if saved > 0 {
            result += "已补充归档 " + String(saved) + " 份编辑或新增的文件，本机文件保留。可在 Finder 侧栏查看「" +
                ([job.provider.displayName] + path).joined(separator: " / ") + "」。"
        }
        if releasesSpace {
            if released == 0 {
                result += "本次没有释放文件。"
            } else {
                result += "已重新释放 " + String(released) + " 份文件，释放本地分配空间 " +
                    ByteCountFormatter.string(fromByteCount: releasedBytes, countStyle: .file) + "。"
            }
        }
        if preserved > 0 {
            result += "新增、已修改或正在使用的本地项目共保留 " + String(preserved) + " 项。"
        }
        return result
    }

    private func tick() {
        defer { refreshProgress() }
        if activeArchives.isEmpty && !pendingFetchTickets.isEmpty { drainFetchTickets() }
        guard !restoring, !configuring, let store = store, let directory = progressDirectory else { return }
        var stageChanged = false
        for (provider, var archive) in activeArchives {
            let file = directory.appendingPathComponent(archive.id.uuidString + ".json")
            if let bytes = try? Data(contentsOf: file),
               let value = try? JSONDecoder().decode(FolderProgress.self, from: bytes) {
                archive.report = value
                let count = value.total == 0 ? "" : "（已处理 " + String(value.verified) + "/" + String(value.total) + "）"
                let current = value.stage + count
                stageChanged = stageChanged || current != archive.stage
                archive.stage = current
                activeArchives[provider] = archive
            }
        }
        if stageChanged { table.reloadData(); displaySelection() }
        // Allow already running archives to finish before fetching a file back
        // to its source location. Avoid starving the fetch with new jobs.
        guard pendingFetchTickets.isEmpty else { return }
        let connected = connectedLibraries()
        for config in connected {
            guard self.store != nil else { return }
            let provider = config.provider
            if activeArchives[provider] == nil, let job = store.next(provider: provider, libraryID: config.archiveID) {
                startArchive(job, config: config, store: store, directory: directory)
            }
        }
        if self.store != nil, activeArchives.isEmpty, !store.isPaused(for: .baidu),
           let baidu = connected.first(where: { $0.provider == .baidu }) {
            upgradeOldEntries(baidu, jobs: store.jobs, directory: directory)
        }
    }

    private func startArchive(_ job: FolderJob, config: Library, store: FolderQueue, directory: URL) {
        let original: FolderJob?
        do {
            try store.validateForExecution(job)
            try checkSource(URL(fileURLWithPath: job.path), library: config)
            original = try priorArchive(for: URL(fileURLWithPath: job.path), libraryID: job.libraryID,
                                        identity: (job.device, job.inode), provider: job.provider, boundTo: job.rearchiveOf)
            if let original = original, original.cloudRelativePath != job.cloudRelativePath {
                throw failure("此任务的云端路径与原归档不同。请在 Finder 中重新选择并看到正确的归档位置后确认。")
            }
        } catch {
            let description = error.localizedDescription
            do { try store.update(job.id) { $0.state = .failed; $0.nextAttempt = nil; $0.detail = description } }
            catch { self.store = nil; recordIssue(error.localizedDescription) }
            table.reloadData()
            displaySelection()
            recordIssue(description)
            return
        }
        do {
            try store.update(job.id) {
                $0.state = .running; $0.attempts += 1; $0.detail = ""
                if let original = original { $0.rearchiveOf = original.id }
            }
        } catch { recordIssue(error.localizedDescription); return }
        activeArchives[job.provider] = ActiveArchive(id: job.id, stage: "正在核对原文件夹", report: nil)
        let progress = directory.appendingPathComponent(job.id.uuidString + ".json")
        let pauseFile = store.pauseFile(for: job.provider)
        try? fm.removeItem(at: progress)
        table.reloadData()
        queue.async {
            let url = URL(fileURLWithPath: job.path)
            var verified = false
            var entriesCurrent = false
            var transient = false
            var paused = false
            var summary = ""
            do {
                if let original = original {
                    summary = try self.rearchiveSummary(job, original: original, directory: directory,
                                                        progress: progress, pauseFile: pauseFile, config: config)
                    verified = true
                } else {
                    var arguments = ["-B", try script("folder_archive"), "--folder", url.path,
                                     "--skip-hidden", "--progress-file", progress.path, "--pause-file", pauseFile.path]
                    if job.provider == .google { arguments.append("--parallel-colab") }
                    if fileMetadataProviderAvailable(job.provider, requirePrivatePermissions: true) { arguments.append("--private-permissions") }
                    if let version = job.layoutVersion {
                        guard version == 3, let name = job.sourceRootName, (job.releaseRoot ?? job.copyRoot) != nil else {
                            throw failure("任务的云端目录格式无法识别。请更新应用后重试。")
                        }
                        arguments += ["--relative-layout", "--source-root-name", name]
                        if let prefix = job.sourceRootSubpath, !prefix.isEmpty {
                            let encoded = try JSONEncoder().encode(prefix)
                            arguments += ["--source-root-subpath", String(decoding: encoded, as: UTF8.self)]
                        }
                    }
                    if let root = job.releaseRoot {
                        guard fileMetadataProviderAvailable(job.provider) else {
                            throw failure("请更新配套的「" + job.provider.finderName + "」扩展，以保留文件的下载来源、隔离标记和标签。原件已保留。")
                        }
                        let journal = directory.appendingPathComponent(job.id.uuidString + ".release.json")
                        arguments += ["--release", "--sync-root", root.path, "--expected-device", String(job.device),
                            "--expected-inode", String(job.inode), "--root-device", String(root.device),
                            "--root-inode", String(root.inode), "--release-journal", journal.path,
                            "--alias-helper", Bundle.main.executableURL!.path]
                    } else {
                        let (dev, ino) = try FolderJob.identity(url)
                        guard dev == job.device && ino == job.inode else { throw failure("源文件夹已移动或替换，请在 Finder 中重新选择。") }
                        if let root = job.copyRoot {
                            arguments += ["--origin-root", root.path, "--expected-device", String(dev),
                                          "--expected-inode", String(ino), "--root-device", String(root.device),
                                          "--root-inode", String(root.inode)]
                        }
                    }
                    let pairing = try self.pairing(for: config)
                    arguments += ["--pairing", pairing.path]
                    let response = try command(python(), arguments)
                    let record = try JSONDecoder().decode(Receipt.self, from: Data(response.utf8))
                    guard (record.released == true) == (job.releaseRoot != nil) else {
                        throw failure("操作回执与所选归档方式不一致，请核对任务、源位置和所选归档库。")
                    }
                    guard let skipped = record.skippedHidden, skipped >= 0 else {
                        throw failure("归档回执未确认隐藏项的处理结果，请保留源文件夹并核对。")
                    }
                    guard record.released != true ||
                        (record.keptAlias == true && record.keptFolder == true && record.entryName == "百度归档") else {
                        throw failure("本地释放回执未确认已保留原目录和归档入口。请从 Finder 的归档库核对。")
                    }
                    verified = true
                    let links = record.links ?? 0
                    let linkCount = links == 0 ? "" : "、" + String(links) + " 个符号链接"
                    summary = "「" + record.name + "」已在" + job.provider.displayName + "校验，共 " + String(record.files) + " 个文件" + linkCount + "。"
                    if record.released == true {
                        summary += record.files + links == 0 ? "本次没有需释放的可见文件。" : "已释放校验通过的可见文件。"
                        do {
                            if let data = try? JSONSerialization.data(withJSONObject: [
                                "stage": "正在原位置创建文件替身", "verified": record.files, "total": record.files]) {
                                try? data.write(to: progress, options: .atomic)
                            }
                            let journal = directory.appendingPathComponent(job.id.uuidString + ".release.json")
                            try self.showEntries(for: job, journal: journal, pairing: pairing)
                            entriesCurrent = true
                            summary += "打开原文件夹，双击同名文件替身即可取回。"
                        } catch {
                            summary += "归档已保存。原位置的文件替身未能全部显示，可在管理窗口选中本任务并点「修复原位置」。"
                            summary += error.localizedDescription
                        }
                        if let bytes = record.releasedBytes {
                            summary += "已移除的本地分配空间：" + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) + "。"
                        }
                    } else { summary += "原文件夹已保留。" }
                    if skipped > 0 {
                        summary += "已跳过 " + String(skipped) + " 个隐藏项或临时文件，均留在原位置。"
                    }
                    _ = try self.connection(for: job.provider).queue.sync {
                        try self.native(pairing, for: config, needsSymlinks: links > 0)
                    }
                }
            } catch {
                let cause = error as NSError
                paused = !verified && cause.domain == "FolderArchiveCommand" && cause.code == 76
                if paused {
                    summary = "已暂停。继续后会重新核验云端已有内容。"
                } else {
                    transient = cause.domain == "FolderArchiveCommand" && cause.code == 75
                    summary += (verified ? " 连接 Finder 时遇到问题：" : "归档未完成：") + error.localizedDescription
                }
            }
            DispatchQueue.main.async {
                if let file = try? support().appendingPathComponent("最近归档.txt") {
                    try? Data(summary.utf8).write(to: file, options: .atomic)
                }
                do {
                    try store.update(job.id) { entry in
                        entry.detail = summary
                        if paused {
                            entry.state = .queued
                            entry.attempts = max(0, entry.attempts - 1)
                            entry.nextAttempt = nil
                        } else if transient && entry.attempts < 3 {
                            let delay: Double = entry.attempts == 1 ? 30 : 120
                            entry.state = .retrying
                            entry.nextAttempt = Date().addingTimeInterval(delay)
                            entry.detail += " 将在 " + String(Int(delay)) + " 秒后重新核验。"
                        } else {
                            entry.state = verified ? .complete : .failed
                            entry.nextAttempt = nil
                        }
                    }
                } catch {
                    self.store = nil
                    self.recordIssue("未能保存任务结果，请重启应用以重新核验。" + error.localizedDescription)
                }
                if entriesCurrent { self.rememberEntryFormat(job) }
                self.activeArchives.removeValue(forKey: job.provider)
                self.table.reloadData()
                self.displaySelection()
                self.tick()
            }
        }
    }
}

runFolderAliasCommandIfRequested()

let application = NSApplication.shared
private let delegate = FolderApp()
application.delegate = delegate
application.setActivationPolicy(.prohibited)
withExtendedLifetime(delegate) { application.run() }
