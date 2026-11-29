import AppKit
import CryptoKit
import Foundation
import Network

private let fm = FileManager.default
private let appID = "com.localtest.BaiduSelectedFolders"
private let providerID = "com.localtest.MacArchiveLab.Finder.LocalTrial"

private func failure(_ message: String) -> NSError {
    return NSError(domain: appID, code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

private struct Library: Codable {
    let binary: String
    let archiveID: String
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

private func library() throws -> Library {
    let path = try support().appendingPathComponent("settings.json")
    guard fm.fileExists(atPath: path.path) else {
        throw failure("请在「连接归档库」选择本机已授权的百度工具。")
    }
    return try JSONDecoder().decode(Library.self, from: Data(contentsOf: path))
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
            throw failure("请重新登录并授权百度网盘，再重试。")
        }
        throw NSError(domain: "FolderArchiveCommand", code: Int(task.terminationStatus), userInfo:
            [NSLocalizedDescriptionKey: output.isEmpty ? "操作未完成，请检查百度授权和网络连接。" : String(output.suffix(1200))])
    }
    return output
}

private final class FolderApp: NSObject, NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate, NSWindowDelegate {
    private let queue = DispatchQueue(label: appID + ".work")
    private let connection = DispatchQueue(label: appID + ".connection")
    private let status = NSTextField(wrappingLabelWithString: "")
    private let libraryLabel = NSTextField(wrappingLabelWithString: "")
    private var window: NSWindow?
    private var presentingRelease = false
    private var pendingReleaseFolders = [URL]()
    private var bridge: Process?
    private var pair: URL?
    private let table = NSTableView()
    private var store: FolderQueue?
    private var active: UUID?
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
    private var activeProgress = ""
    private var activeReport: FolderProgress?
    private var progressPanel: FolderProgressWindow?
    private var displayedProgressID: UUID?
    private var progressDirectory: URL?
    private var timer: Timer?
    private var menuBarItem: NSStatusItem?
    private var managerClickMonitor: Any?
    private let queueSummary = NSMenuItem()
    private var submissionIssue: String?

    private func buildManagerWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSMakeRect(0, 0, 690, 490), styleMask: [.titled, .closable, .miniaturizable],
                          backing: .buffered, defer: false)
        window.title = "百度归档"
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.delegate = self
        let intro = NSTextField(wrappingLabelWithString: "在 Finder 中右键文件夹，从 Services 选择归档方式。可在侧栏「百度归档」按需打开归档文件。隐藏项和常见临时文件会留在本机。")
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
        column.title = "本机文件夹归档队列"
        column.width = 585
        table.addTableColumn(column)
        table.usesAlternatingRowBackgroundColors = true
        let scroll = NSScrollView()
        scroll.documentView = table; scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let retry = NSButton(title: "重试选中的任务", target: self, action: #selector(retrySelected))
        let showEntries = NSButton(title: "修复原位置", target: self, action: #selector(showSelectedEntries))
        let jobActions = NSStackView(views: [retry, showEntries, NSButton(title: "复制百度网盘路径", target: self,
                                                            action: #selector(copyCloudPath))])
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
        menu.addItem(withTitle: "退出百度归档", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        NSApp.mainMenu = bar
        let actions = NSMenu()
        actions.delegate = self
        actions.addItem(queueSummary)
        actions.addItem(.separator())
        actions.addItem(withTitle: "查看当前进度", action: #selector(showCurrentProgress), keyEquivalent: "").target = self
        actions.addItem(withTitle: "在 Finder 中打开归档", action: #selector(openLibrary), keyEquivalent: "").target = self
        actions.addItem(withTitle: "打开归档管理窗口", action: #selector(showManager), keyEquivalent: "").target = self
        actions.addItem(withTitle: "退出百度归档", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "").target = NSApp
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "归档"
        item.button?.toolTip = "百度归档"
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
            let config = try library()
            display(config)
            migrationIssue = entryMigrations?.latestIssue(libraryID: config.archiveID)
            connection.async {
                do { _ = try self.start(config) }
                catch { self.recordIssue(error.localizedDescription) }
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
        guard launchFinished, active == nil, !restoring, !configuring, !presentingRelease,
              !pendingFetchTickets.isEmpty else { return }
        let url = pendingFetchTickets.removeFirst()
        restoring = true
        fetchingTicket = true
        activeFetchTicket = url.path
        do {
            let libraryID = try fetchCurrentLibraryID()
            let ticket = try readFetchTicket(url, libraryID: libraryID)
            guard let jobs = store?.jobs, let directory = progressDirectory else {
                throw failure("本机归档队列未能打开，现有文件入口已保留。")
            }
            let matches = jobs.filter { $0.id.uuidString == ticket.jobID && $0.libraryID == ticket.archiveID &&
                                        $0.state == .complete && $0.releaseRoot != nil }
            guard matches.count == 1 else { throw failure("没有找到这个入口对应的已完成归档任务，请从「百度归档」核对。") }
            let job = matches[0], config = try library()
            guard config.archiveID == libraryID else { throw failure("当前归档库已改变，请重新打开文件入口。") }
            let journal = directory.appendingPathComponent(job.id.uuidString + ".release.json")
            status.stringValue = "正在取回文件到原位置…"
            refreshProgress()
            queue.async {
                do {
                    let pairing = try self.connection.sync { try self.start(config) }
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

    private func refreshProgress() {
        let jobs = store?.jobs ?? []
        let current = jobs.first { $0.id == active }
        var title = "归档"
        if submissionIssue != nil {
            queueSummary.title = "有操作需要处理，请打开管理窗口"
            title = "归档 · 需处理"
        } else if let job = current {
            queueSummary.title = job.cloudRelativePath + " · " + activeProgress
            if let value = activeReport, value.total > 0, value.verified < value.total {
                title = "归档 \(value.verified)/\(value.total)"
            } else { title = "归档 · 处理中" }
        } else if restoring {
            queueSummary.title = migratingEntries ? "正在更新旧归档的本机入口" :
                (fetchingTicket ? "正在取回文件到原位置" : "正在恢复文件夹")
            title = fetchingTicket ? "归档 · 取回中" : "归档 · 恢复中"
        } else if jobs.contains(where: { $0.state == .queued || $0.state == .retrying }) {
            queueSummary.title = "有任务正在等候或稍后重试"
            title = "归档 · 等待中"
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
            let report = id == active ? activeReport : nil
            progressPanel?.update(job: job, stage: id == active ? (report?.stage ?? activeProgress) : "",
                                  verified: report?.verified ?? 0, total: report?.total ?? 0)
        }
    }

    private func showProgress(_ id: UUID) {
        displayedProgressID = id
        if progressPanel == nil {
            progressPanel = FolderProgressWindow(target: self, action: #selector(showManager))
        }
        refreshProgress()
        progressPanel?.orderFrontRegardless()
    }

    @objc func showCurrentProgress() {
        if let issue = submissionIssue { showProgressIssue(issue); return }
        guard let jobs = store?.jobs, let id = active ?? jobs.last?.id else { showManager(); return }
        showProgress(id)
    }

    private func showProgressIssue(_ issue: String) {
        displayedProgressID = nil
        if progressPanel == nil {
            progressPanel = FolderProgressWindow(target: self, action: #selector(showManager))
        }
        progressPanel?.showIssue(issue)
        progressPanel?.orderFrontRegardless()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showManager()
        return false
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { return false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if active != nil || restoring { message("文件操作正在进行，完成后可以退出。"); return .terminateCancel }
        return .terminateNow
    }
    func applicationWillTerminate(_ note: Notification) {
        if let monitor = managerClickMonitor { NSEvent.removeMonitor(monitor) }
        timer?.invalidate()
        networkMonitor.cancel()
        connection.sync { if let task = bridge, task.isRunning { task.terminate() } }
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
        if let issue = submissionIssue {
            status.stringValue = issue
        } else if table.selectedRow < 0, let jobs = store?.jobs,
                  let row = jobs.firstIndex(where: { $0.id == active }) ?? jobs.indices.last {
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
    private func display(_ config: Library) { libraryLabel.stringValue = "归档库编号（换机用）  " + config.archiveID }

    @objc func configure() {
        guard active == nil, !restoring, !configuring else { message("请等待当前操作完成。"); return }
        configuring = true
        defer { configuring = false; resumeBackgroundPresentation() }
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
            try JSONEncoder().encode(config).write(to: support().appendingPathComponent("settings.json"), options: .atomic)
            display(config)
            submissionIssue = nil
            connection.async {
                if let previous = self.bridge, previous.isRunning { previous.terminate(); previous.waitUntilExit() }
                self.bridge = nil; self.pair = nil
                do { _ = try self.start(config); self.message("连接已保存。可打开归档位置。") }
                catch { self.recordIssue(error.localizedDescription) }
            }
        } catch { message(error.localizedDescription) }
    }

    private func start(_ config: Library) throws -> URL {
        if let running = bridge, running.isRunning, let p = pair { return p }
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
        task.arguments = ["-B", "-u", try script("bridge"), "--bdpan", config.binary, "--archive-id", config.archiveID,
                          "--pairing", pairing.path, "--reuse-pairing", "--ready-file", ready.path]
        task.standardInput = FileHandle.nullDevice; task.standardOutput = output; task.standardError = output
        try task.run()
        let deadline = ProcessInfo.processInfo.systemUptime + 45
        while !fm.fileExists(atPath: ready.path) {
            guard task.isRunning, ProcessInfo.processInfo.systemUptime < deadline else {
                if task.isRunning { task.terminate() }
                throw failure("本机连接未能启动。请检查 bdpan 版本，以及此归档库是否已在另一进程使用。")
            }
            Thread.sleep(forTimeInterval: 0.12)
        }
        bridge = task; pair = pairing
        return pairing
    }

    private func native(_ pairing: URL, needsSymlinks: Bool = false) throws -> URL? {
        let applications = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        let hosts = ["百度归档.app", "访达文件夹归档试用.app"].compactMap { Bundle(url: applications.appendingPathComponent($0)) }
        guard let host = hosts.first(where: { candidate in
            guard candidate.bundleIdentifier == providerID,
                  (candidate.object(forInfoDictionaryKey: "BaiduFolderProtocolVersion") as? Int) == 2,
                  let tool = candidate.executableURL else { return false }
            return fm.isExecutableFile(atPath: tool.path)
        }), let executable = host.executableURL else {
            throw failure("请先安装配套的「百度归档.app」访达扩展。")
        }
        if needsSymlinks && host.object(forInfoDictionaryKey: "BaiduFolderSymlinks") as? Bool != true {
            throw failure("请更新配套的访达扩展，以便 Finder 正确打开归档里的符号链接。")
        }
        let handle = try FileHandle(forReadingFrom: pairing)
        defer { handle.closeFile() }
        let result = try command(executable, ["--register-library", "-"], input: handle)
        guard !result.contains("userEnabled=0") else {
            let name = host.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "百度归档"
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
        connection.async {
            do {
                let url = try self.native(self.start(library()))
                DispatchQueue.main.async {
                    if let location = url, NSWorkspace.shared.open(location) { self.message("已打开归档位置。") }
                    else { self.message("请从 Finder 的 Locations 打开「百度归档」。") }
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
            do { try enqueue(url) } catch { recordIssue(error.localizedDescription) }
        }
    }

    @objc func chooseRelease() {
        if let url = chooseDirectory(prompt: "选择文件夹", message: "选择待归档的文件夹，下一步核对目录和释放操作。") {
            prepareRelease(url)
        }
    }

    @objc(releaseSelectedFolder:userData:error:)
    func releaseSelectedFolder(_ board: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              urls.count == 1, urls[0].isFileURL else { error.pointee = "请选择一个文件夹。"; return }
        let selected = urls[0]
        // Return to Finder before showing panels, so the service timeout does not limit the user's choice.
        DispatchQueue.main.async { self.prepareRelease(selected) }
    }

    private func prepareRelease(_ url: URL) {
        pendingReleaseFolders.append(url)
        guard !presentingRelease else { return }
        presentingRelease = true
        defer {
            presentingRelease = false
            resumeBackgroundPresentation()
        }
        while !pendingReleaseFolders.isEmpty {
            confirmSelectedFolder(pendingReleaseFolders.removeFirst())
        }
    }

    private func confirmSelectedFolder(_ url: URL) {
        let front = NSWorkspace.shared.frontmostApplication
        defer {
            if let previous = front, previous.processIdentifier != ProcessInfo.processInfo.processIdentifier, NSApp.isActive {
                _ = previous.activate(options: [])
            }
        }
        do {
            let identity = try FolderJob.identity(url)
            let config = try library()
            if let original = try priorArchive(for: url, libraryID: config.archiveID, identity: identity),
               let binding = original.releaseRoot {
                let root = URL(fileURLWithPath: binding.path)
                let relative = url.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
                NSApp.setActivationPolicy(.accessory)
                guard case .release = confirmRelease(source: url, root: root, relative: relative,
                    cloudPath: original.cloudPath, preferenceNote: nil, existingArchive: true) else { return }
                guard try library().archiveID == config.archiveID,
                      try FolderJob.identity(url) == identity else {
                    throw failure("归档库或源文件夹已改变，请在 Finder 中重新选择。")
                }
                let id = try enqueue(url, releaseRoot: binding, confirmedIdentity: identity, original: original)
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
                    job.libraryID == config.archiveID && job.path == url.path &&
                    (job.device, job.inode) == identity && job.releaseRoot == binding &&
                    [.queued, .running, .retrying].contains(job.state)
                }
                let source = binding.cloudSource
                let cloudRelative = ([source.name] + source.subpath + [relative]).joined(separator: "/")
                let cloud = pending?.cloudPath ?? FolderJob.cloudPath(libraryID: config.archiveID, relative: cloudRelative)
                var preferenceNote: String? = nil
                if remember && settings.isRemembered(defaultRoot) &&
                    root.pathComponents.count < URL(fileURLWithPath: defaultRoot.path).pathComponents.count {
                    preferenceNote = "将记住这个根目录。此文件夹下次归档时仍优先采用更近的「" + defaultRoot.path +
                        "」。如需替换它，可在「同步盘根目录…」中更改。"
                }
                switch confirmRelease(source: url, root: root, relative: relative, cloudPath: cloud,
                                      preferenceNote: preferenceNote) {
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
                    guard try library().archiveID == config.archiveID, checked == binding,
                          try FolderJob.identity(url) == identity else {
                        throw failure("归档库、源文件夹或所选根目录已改变，请重新选择。")
                    }
                    if remember { try current.remember(root) }
                    let id = try enqueue(url, releaseRoot: binding, confirmedIdentity: identity)
                    showProgress(id)
                    return
                }
            }
        } catch {
            recordIssue(error.localizedDescription)
            showProgressIssue(error.localizedDescription)
        }
    }

    @objc(archiveSelectedFolder:userData:error:)
    func archiveSelectedFolder(_ board: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              urls.count == 1, urls[0].isFileURL else { error.pointee = "请选择一个文件夹。"; return }
        do { try enqueue(urls[0]) }
        catch let issue {
            error.pointee = issue.localizedDescription as NSString
            recordIssue(issue.localizedDescription)
        }
    }

    private func priorArchive(for url: URL, libraryID: String, identity: (UInt64, UInt64),
                              boundTo previousID: UUID? = nil) throws -> FolderJob? {
        let original = store?.completedRelease(path: url.path, libraryID: libraryID, identity: identity)
        if let expected = previousID {
            guard original?.id == expected else {
                throw failure("没有找到本次操作绑定的原归档，请在 Finder 的「百度归档」中核对。")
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
                         original: FolderJob? = nil) throws -> UUID {
        var directory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &directory), directory.boolValue else {
            throw failure("请选择一个文件夹。")
        }
        guard let store = store else { throw failure("本机队列未能打开，请检查应用提示后重试。") }
        let libraryID = try library().archiveID
        let prior: FolderJob?
        let copyRoot: ReleaseRoot?
        if releaseRoot != nil {
            prior = original
            copyRoot = nil
        } else {
            prior = try priorArchive(for: url, libraryID: libraryID, identity: FolderJob.identity(url))
            copyRoot = try prior?.releaseRoot ?? SyncRoots(directory: support()).resolve(folder: url, releasing: false)
        }
        let id = try store.submit(url, libraryID: libraryID, releaseRoot: releaseRoot,
                                  confirmedIdentity: confirmedIdentity, copyRoot: copyRoot, priorArchive: prior)
        submissionIssue = nil
        table.reloadData()
        if let index = store.jobs.firstIndex(where: { $0.id == id }) {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            table.scrollRowToVisible(index)
        }
        tick()
        return id
    }

    func numberOfRows(in tableView: NSTableView) -> Int { return store?.jobs.count ?? 0 }

    func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int) -> Any? {
        guard let jobs = store?.jobs, jobs.indices.contains(row) else { return nil }
        let job = jobs[row]
        let label: String
        switch job.state {
        case .queued: label = "等候中"
        case .running: label = activeProgress.isEmpty ? "处理中" : activeProgress
        case .retrying: label = "稍后自动重试"
        case .failed: label = "需处理"
        case .complete: label = job.releaseRoot == nil ? "已校验" : "已释放"
        }
        let operation = job.releaseRoot == nil ? "保留原件" : "归档并释放"
        return job.cloudRelativePath + "    ·    " + operation + "    ·    " + label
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
        status.stringValue = "已复制百度网盘路径：" + path
    }

    private func displaySelection() {
        let row = table.selectedRow
        guard let jobs = store?.jobs, jobs.indices.contains(row) else { return }
        let job = jobs[row]
        status.stringValue = job.state == .running && !activeProgress.isEmpty ? activeProgress :
            (job.detail.isEmpty ? job.path : job.detail)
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
        guard active == nil, !restoring, !configuring else { message("请等待当前操作完成。"); return }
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
            let config = try library()
            guard config.archiveID == job.libraryID else { throw failure("请先连接该任务原来的归档库。") }
            restoring = true
            status.stringValue = "正在修复原位置：核验本机已有正文，其余显示文件替身…"
            queue.async {
                do {
                    let pairing = try self.connection.sync { try self.start(config) }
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
            guard try library().archiveID == job.libraryID else { throw failure("请先连接该任务原来的归档库。") }
            try store.update(job.id) { $0.state = .queued; $0.attempts = 0; $0.nextAttempt = nil; $0.detail = "" }
            table.reloadData()
            tick()
        } catch { message(error.localizedDescription) }
    }

    @objc func restoreFolder() {
        guard active == nil, !restoring, !configuring else { message("请等待当前操作完成。"); return }
        do {
            let config = try library()
            restoring = true
            status.stringValue = "正在从百度读取可恢复目录…"
            queue.async {
                do {
                    let pairing = try self.connection.sync { try self.start(config) }
                    let output = try command(python(), ["-B", try script("folder_restore"), "--pairing", pairing.path, "--list"])
                    let options = try JSONDecoder().decode([RestoreOption].self, from: Data(output.utf8))
                    guard options.allSatisfy({ $0.valid }) else { throw failure("云端恢复清单包含无效的相对路径。") }
                    DispatchQueue.main.async { self.chooseRestoreTarget(options, pairing: pairing, libraryID: config.archiveID) }
                } catch { self.endRestore(error.localizedDescription) }
            }
        } catch { message(error.localizedDescription) }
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
        guard launchFinished, Date() >= migrationNotBefore, networkAvailable, active == nil,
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
                let pairing = try self.connection.sync { try self.start(config) }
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

    private func chooseRestoreTarget(_ options: [RestoreOption], pairing: URL, libraryID: String) {
        guard !options.isEmpty else {
            endRestore("这个库还没有带原根目录记录的归档。早期归档可以从 Finder 的百度归档位置复制到指定目录。")
            return
        }
        guard let option = selectRestoreOption(options) else { endRestore("已取消恢复。"); return }
        let original = store?.existingRestoreRoot(libraryID: libraryID, relative: option.relativePath,
                                                  sourceName: option.sourceRootName, sourceSubpath: option.sourceRootSubpath ?? [])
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
            let relative = String(decoding: try JSONEncoder().encode(option.relativePath), as: UTF8.self)
            status.stringValue = "正在从百度恢复至 " + target.path
            queue.async {
                do {
                    _ = try command(python(), ["-B", try script("folder_restore"), "--pairing", pairing.path,
                        "--root-id", option.rootID, "--sync-root", root.path, "--expected-relative", relative,
                        "--root-device", String(binding.device), "--root-inode", String(binding.inode),
                        "--alias-helper", Bundle.main.executableURL!.path])
                    self.endRestore("已恢复并校验：" + target.path)
                } catch { self.endRestore("恢复未完成：" + error.localizedDescription) }
            }
        } catch { endRestore(error.localizedDescription) }
    }

    private func rearchiveSummary(_ job: FolderJob, original: FolderJob, directory: URL,
                                  progress: URL, config: Library) throws -> String {
        let pairing = try connection.sync { try start(config) }
        let journal = directory.appendingPathComponent(original.id.uuidString + ".release.json")
        let releasesSpace = job.releaseRoot != nil
        var arguments = ["-B", try script("rearchive"), "--folder", job.path,
                         "--device", String(job.device), "--inode", String(job.inode),
                         "--journal", journal.path, "--pairing", pairing.path,
                         "--alias-helper", Bundle.main.executableURL!.path, "--progress-file", progress.path,
                         "--save-changes"]
        if !releasesSpace { arguments.append("--keep-local") }
        if fileMetadataProviderAvailable(requirePrivatePermissions: true) { arguments.append("--private-permissions") }
        let output = try command(python(), arguments)
        let receipt = try JSONDecoder().decode(RearchiveReceipt.self, from: Data(output.utf8))
        guard !receipt.absent else {
            throw failure("原归档入口已不在。可从 Finder 侧栏的「百度归档」查看或恢复文件。")
        }
        guard let name = receipt.name, name == URL(fileURLWithPath: job.path).lastPathComponent,
              let checked = receipt.checked, let released = receipt.released,
              let releasedBytes = receipt.releasedBytes, let preserved = receipt.preserved,
              checked >= 0, released >= 0, released <= checked, releasedBytes >= 0, preserved >= 0,
              releasesSpace || (released == 0 && releasedBytes == 0) else {
            throw failure("再次归档的回执未能核对，请查看原文件夹和百度归档。")
        }
        let saved = receipt.saved ?? 0
        let path = receipt.supplementPath?.components(separatedBy: "/") ?? []
        guard saved >= 0, (saved == 0 && receipt.supplementPath == nil) ||
                (saved > 0 && path.count >= 2 && path.first == "补充归档" &&
                 path.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })) else {
            throw failure("补充归档的回执未能核对，请查看原文件夹和百度归档。")
        }
        var result = "已核对「" + name + "」的百度原归档，共 " + String(checked) + " 份文件。"
        if saved > 0 {
            result += "已补充归档 " + String(saved) + " 份编辑或新增的文件，本机文件保留。可在 Finder 侧栏查看「" +
                (["百度归档"] + path).joined(separator: " / ") + "」。"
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
        if active == nil && !pendingFetchTickets.isEmpty { drainFetchTickets() }
        guard !restoring, !configuring, let store = store, let directory = progressDirectory else { return }
        if let id = active {
            let file = directory.appendingPathComponent(id.uuidString + ".json")
            if let bytes = try? Data(contentsOf: file),
               let value = try? JSONDecoder().decode(FolderProgress.self, from: bytes) {
                activeReport = value
                let count = value.total == 0 ? "" : "（已处理 " + String(value.verified) + "/" + String(value.total) + "）"
                let current = value.stage + count
                if current != activeProgress { activeProgress = current; table.reloadData(); displaySelection() }
            }
            return
        }
        guard let config = try? library() else { return }
        guard let job = store.next(libraryID: config.archiveID) else {
            upgradeOldEntries(config, jobs: store.jobs, directory: directory)
            return
        }
        let original: FolderJob?
        do {
            original = try priorArchive(for: URL(fileURLWithPath: job.path), libraryID: job.libraryID,
                                        identity: (job.device, job.inode), boundTo: job.rearchiveOf)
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
        active = job.id
        activeProgress = "正在核对原文件夹"
        activeReport = nil
        let progress = directory.appendingPathComponent(job.id.uuidString + ".json")
        try? fm.removeItem(at: progress)
        table.reloadData()
        queue.async {
            let url = URL(fileURLWithPath: job.path)
            var verified = false
            var entriesCurrent = false
            var transient = false
            var summary = ""
            do {
                if let original = original {
                    summary = try self.rearchiveSummary(job, original: original, directory: directory,
                                                        progress: progress, config: config)
                    verified = true
                } else {
                    var arguments = ["-B", try script("folder_archive"), "--folder", url.path,
                                     "--skip-hidden", "--progress-file", progress.path]
                    if fileMetadataProviderAvailable(requirePrivatePermissions: true) { arguments.append("--private-permissions") }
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
                        guard fileMetadataProviderAvailable() else {
                            throw failure("请更新配套的「百度归档」扩展，以保留文件的下载来源、隔离标记和标签。原件已保留。")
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
                    let pairing = try self.connection.sync { try self.start(config) }
                    arguments += ["--pairing", pairing.path]
                    let response = try command(python(), arguments)
                    let record = try JSONDecoder().decode(Receipt.self, from: Data(response.utf8))
                    guard (record.released == true) == (job.releaseRoot != nil) else {
                        throw failure("操作回执与所选归档方式不一致，请核对任务、源位置和百度归档。")
                    }
                    guard let skipped = record.skippedHidden, skipped >= 0 else {
                        throw failure("归档回执未确认隐藏项的处理结果，请保留源文件夹并核对。")
                    }
                    guard record.released != true ||
                        (record.keptAlias == true && record.keptFolder == true && record.entryName == "百度归档") else {
                        throw failure("本地释放回执未确认已保留原目录和归档入口。请从 Finder 的「百度归档」核对。")
                    }
                    verified = true
                    let links = record.links ?? 0
                    let linkCount = links == 0 ? "" : "、" + String(links) + " 个符号链接"
                    summary = "「" + record.name + "」已在百度校验，共 " + String(record.files) + " 个文件" + linkCount + "。"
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
                    _ = try self.connection.sync { try self.native(pairing, needsSymlinks: links > 0) }
                }
            } catch {
                let cause = error as NSError
                transient = cause.domain == "FolderArchiveCommand" && cause.code == 75
                summary += (verified ? " 连接 Finder 时遇到问题：" : "归档未完成：") + error.localizedDescription
            }
            if let file = try? support().appendingPathComponent("最近归档.txt") {
                try? Data(summary.utf8).write(to: file, options: .atomic)
            }
            DispatchQueue.main.async {
                do {
                    try store.update(job.id) { entry in
                        entry.detail = summary
                        if transient && entry.attempts < 3 {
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
                self.active = nil
                self.activeProgress = ""
                self.activeReport = nil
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
