import AppKit

struct RestoreOption: Decodable {
    let rootID: String
    let relativePath: [String]
    let sourceRootName: String?
    let sourceRootSubpath: [String]?

    private var browseComponents: [String] {
        var components = [String]()
        if let name = sourceRootName { components.append(name) }
        components.append(contentsOf: sourceRootSubpath ?? [])
        components.append(contentsOf: relativePath)
        return components
    }

    var browsePath: String { return browseComponents.joined(separator: "/") }

    var valid: Bool {
        guard rootID.utf8.count == 64, !relativePath.isEmpty,
              rootID.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return false }
        return browseComponents.allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && !$0.contains("\\") &&
                $0.rangeOfCharacter(from: .controlCharacters) == nil
        }
    }
}

func chooseDirectory(prompt: String, message: String, initial: URL? = nil) -> URL? {
    let panel = NSOpenPanel()
    panel.prompt = prompt
    panel.message = message
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.resolvesAliases = false
    if let initial = initial { panel.directoryURL = initial }
    return panel.runModal() == .OK ? panel.url : nil
}

private var paneWidth: CGFloat { return min(468, max(300, (NSScreen.main?.visibleFrame.width ?? 800) - 120)) }

private final class TopDownView: NSView {
    override var isFlipped: Bool { return true }
}

private func textLabel(_ text: String, font: NSFont, color: NSColor = .labelColor,
                       selectable: Bool = false) -> NSTextField {
    let field = NSTextField(wrappingLabelWithString: text)
    field.font = font
    field.textColor = color
    field.alignment = .left
    field.lineBreakMode = .byCharWrapping
    field.isSelectable = selectable
    field.maximumNumberOfLines = 0
    return field
}

@discardableResult
private func place(_ label: NSTextField, in view: NSView, x: CGFloat, y: CGFloat, width: CGFloat) -> CGFloat {
    let bounds = NSRect(x: 0, y: 0, width: width, height: 10000)
    label.preferredMaxLayoutWidth = width
    let height = ceil(label.cell?.cellSize(forBounds: bounds).height ?? 17) + 2
    label.frame = NSRect(x: x, y: y, width: width, height: height)
    view.addSubview(label)
    return height
}

private func addPreferenceNote(_ note: String, to pane: NSView, at y: CGFloat) -> CGFloat {
    let content = TopDownView()
    let label = textLabel(note, font: .systemFont(ofSize: 12), color: .secondaryLabelColor, selectable: true)
    let height = place(label, in: content, x: 2, y: 0, width: paneWidth - 16)
    content.frame.size = NSSize(width: paneWidth, height: height)
    if height <= 56 {
        content.frame.origin.y = y
        pane.addSubview(content)
        return height
    }
    let scroll = NSScrollView(frame: NSRect(x: 0, y: y, width: paneWidth, height: 56))
    scroll.hasVerticalScroller = true
    scroll.scrollerStyle = .overlay
    scroll.autohidesScrollers = true
    scroll.drawsBackground = false
    scroll.documentView = content
    pane.addSubview(scroll)
    scroll.contentView.scroll(to: .zero)
    return 56
}

private func box(width: CGFloat, height: CGFloat, fill: NSColor) -> NSBox {
    let box = NSBox(frame: NSRect(x: 0, y: 0, width: width, height: height))
    box.boxType = .custom
    box.titlePosition = .noTitle
    box.contentViewMargins = .zero
    box.borderWidth = 1
    box.cornerRadius = 8
    box.borderColor = .separatorColor
    box.fillColor = fill
    return box
}

private final class ModalActionButton: NSButton {
    let response: NSApplication.ModalResponse

    init(title: String, response: NSApplication.ModalResponse) {
        self.response = response
        super.init(frame: .zero)
        self.title = title
        setButtonType(.momentaryPushIn)
        bezelStyle = .rounded
        controlSize = .small
        font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        target = self
        action = #selector(finish)
        sizeToFit()
    }

    required init?(coder: NSCoder) { return nil }

    @objc private func finish() {
        guard let window = window else { return }
        if let parent = window.sheetParent {
            parent.endSheet(window, returnCode: response)
        } else if NSApp.modalWindow === window {
            NSApp.stopModal(withCode: response)
        }
    }
}

// Only an unusually tall path block scrolls. The confirmation buttons and safety notes stay visible.
private func pathBlock(_ rows: [(String, String)], changeRootRow: Int? = nil) -> NSView {
    let width = paneWidth
    let content = TopDownView()
    let labelWidth: CGFloat = 88
    let valueX: CGFloat = 106
    var y: CGFloat = 9
    for (index, row) in rows.enumerated() {
        let label = textLabel(row.0, font: .systemFont(ofSize: 12, weight: .medium), color: .secondaryLabelColor)
        let labelHeight = place(label, in: content, x: 12, y: y + 1, width: labelWidth)
        var valueWidth = width - valueX - 18
        var buttonHeight: CGFloat = 0
        if index == changeRootRow {
            let edit = ModalActionButton(title: "更改…", response: .alertThirdButtonReturn)
            edit.toolTip = "更改本次归档的根目录"
            edit.setAccessibilityLabel("更改本次根目录")
            edit.frame.origin = NSPoint(x: width - edit.frame.width - 12, y: y - 1)
            content.addSubview(edit)
            valueWidth -= edit.frame.width + 6
            buttonHeight = edit.frame.height
        }
        let value = textLabel(row.1, font: .systemFont(ofSize: 13), selectable: true)
        value.setAccessibilityLabel(row.0)
        let valueHeight = place(value, in: content, x: valueX, y: y, width: valueWidth)
        y += max(valueHeight, labelHeight, buttonHeight) + 8
        if index < rows.count - 1 {
            let line = NSBox(frame: NSRect(x: 12, y: y, width: width - 26, height: 1))
            line.boxType = .separator
            content.addSubview(line)
            y += 8
        }
    }
    content.frame = NSRect(x: 1, y: 1, width: width - 2, height: y)
    let height = min(y, min(222, max(128, (NSScreen.main?.visibleFrame.height ?? 800) * 0.29)))
    let surface = box(width: width, height: height + 2, fill: .controlBackgroundColor)
    if y > height {
        let scroll = NSScrollView(frame: NSRect(x: 1, y: 1, width: width - 2, height: height))
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = content
        surface.addSubview(scroll)
        scroll.contentView.scroll(to: .zero)
    } else {
        surface.addSubview(content)
    }
    return surface
}

private func addNotice(to pane: NSView, y: CGFloat, title: String, body: String, warning: Bool) -> CGFloat {
    let inner = TopDownView()
    let width = paneWidth
    let left: CGFloat = warning ? 16 : 12
    let titleHeight = place(textLabel(title, font: .systemFont(ofSize: 12.5, weight: .semibold)),
                            in: inner, x: left, y: 8, width: width - 26)
    let bodyHeight = place(textLabel(body, font: .systemFont(ofSize: 12), color: .secondaryLabelColor),
                           in: inner, x: left, y: titleHeight + 10, width: width - 26)
    let height = titleHeight + bodyHeight + 19
    let card = box(width: width, height: height, fill: .controlBackgroundColor)
    card.frame.origin.y = y
    inner.frame = NSRect(x: 0, y: 0, width: width, height: height)
    card.addSubview(inner)
    if warning {
        let accent = NSBox(frame: NSRect(x: 6, y: 9, width: 3, height: height - 18))
        accent.boxType = .custom
        accent.titlePosition = .noTitle
        accent.borderWidth = 0
        accent.cornerRadius = 1.5
        accent.fillColor = .systemOrange
        inner.addSubview(accent)
    }
    pane.addSubview(card)
    return height
}

private func prompt(_ title: String, _ detail: String) -> NSAlert {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = detail
    alert.icon = NSImage(named: NSImage.folderName)
    return alert
}

private func confirmButtons(_ alert: NSAlert, action: String) {
    let cancel = alert.addButton(withTitle: "取消")
    cancel.keyEquivalent = "\r"
    alert.addButton(withTitle: action).keyEquivalent = ""
}

enum ReleaseAction { case cancel, changeRoot, release }

func buildReleaseAlert(source: URL, root: URL, relative: String, cloudPath: String,
                       preferenceNote: String?, existingArchive: Bool = false, providerName: String = "百度网盘") -> NSAlert {
    let title = existingArchive ? "再次归档并释放本地空间？" : "归档并释放本地空间？"
    let explanation = existingArchive
        ? "编辑和新增的文件会保存到" + providerName + "的「补充归档」，并保留在本机。原样且已关闭的文件通过校验后换回替身。"
        : "整夹在" + providerName + "校验通过后释放本地文件，并在原位置显示同名文件替身。子目录保留在原处。"
    let alert = prompt(title, explanation)
    let pane = TopDownView()
    let paths = pathBlock([("本地文件夹", source.path), (existingArchive ? "原归档根目录" : "本次根目录", root.path),
                           ("恢复到", "所选的恢复位置 / " + relative), ("独立归档", cloudPath)],
                          changeRootRow: existingArchive ? nil : 1)
    pane.addSubview(paths)
    var y = paths.frame.height + 10
    if let note = preferenceNote {
        y += addPreferenceNote(note, to: pane, at: y) + 10
    }
    y += addNotice(to: pane, y: y, title: "同步盘可能将这次删除同步到云端",
                   body: "请确认上方的独立归档位置在原同步盘的删除范围之外。", warning: true) + 7
    y += addNotice(to: pane, y: y, title: "隐藏项和临时文件留在本机",
                   body: "以点开头或被 Finder 隐藏的项目、Office 锁文件、未完成的下载和系统缓存都会跳过。", warning: false) + 7
    y += addNotice(to: pane, y: y, title: "双击替身，把文件取回原位置",
                   body: "打开原文件夹，双击需要的文件。下载校验后，原位置会显示文件的真实大小。也可以从 Finder 的归档库恢复。", warning: false) + 7
    y += place(textLabel("恢复后的文件时间按恢复时间重建。含无法还原的权限、标签或资源叉时会保留原件。",
                         font: .systemFont(ofSize: 11.5), color: .secondaryLabelColor),
               in: pane, x: 2, y: y, width: paneWidth - 4)
    pane.frame = NSRect(x: 0, y: 0, width: paneWidth, height: y)
    alert.accessoryView = pane
    confirmButtons(alert, action: "归档并释放")
    return alert
}

func confirmRelease(source: URL, root: URL, relative: String, cloudPath: String,
                    preferenceNote: String?, existingArchive: Bool = false, providerName: String = "百度网盘") -> ReleaseAction {
    let alert = buildReleaseAlert(source: source, root: root, relative: relative, cloudPath: cloudPath,
                                  preferenceNote: preferenceNote, existingArchive: existingArchive, providerName: providerName)
    alert.window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    switch alert.runModal() {
    case .alertSecondButtonReturn: return .release
    case .alertThirdButtonReturn: return .changeRoot
    default: return .cancel
    }
}

func chooseSourceRoot(initial: URL) -> (root: URL, remember: Bool)? {
    let panel = NSOpenPanel()
    panel.prompt = "使用此根目录"
    panel.message = "选择包含本次归档文件夹的上级目录。"
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.resolvesAliases = false
    panel.directoryURL = initial
    let remember = NSButton(checkboxWithTitle: "记为同步盘根目录，下次归档子文件夹时自动使用", target: nil, action: nil)
    remember.state = .off
    remember.sizeToFit()
    panel.accessoryView = remember
    panel.isAccessoryViewDisclosed = true
    guard panel.runModal() == .OK, let root = panel.url else { return nil }
    return (root, remember.state == .on)
}

enum SyncRootEdit { case done, add, replace(ReleaseRoot), forget(ReleaseRoot) }

private let removeResponse = NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + 3)

private final class PathTable: NSTableView {
    var paths: [String] = []

    @objc func copy(_ sender: Any?) {
        guard paths.indices.contains(selectedRow) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths[selectedRow], forType: .string)
    }
}

private final class LocationList: NSView, NSTableViewDataSource, NSTableViewDelegate {
    let table = PathTable()
    let paths: [String]
    private let fullPath: NSTextField
    override var isFlipped: Bool { return true }
    var selection: Int? { return paths.indices.contains(table.selectedRow) ? table.selectedRow : nil }

    init(paths: [String], editing: Bool) {
        self.paths = paths
        fullPath = textLabel("", font: .systemFont(ofSize: 12), color: .secondaryLabelColor, selectable: true)
        let width = paneWidth
        let height: CGFloat = paths.isEmpty ? 68 : min(CGFloat(paths.count) * 43 + 24, 184)
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: height))
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("location"))
        column.width = width - 12
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 41
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.usesAlternatingRowBackgroundColors = false
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .regular
        table.allowsEmptySelection = false
        table.dataSource = self
        table.delegate = self
        table.paths = paths
        table.setAccessibilityLabel(editing ? "已保存的同步盘根目录" : "可恢复的归档文件夹")
        let scroll = NSScrollView(frame: NSRect(x: 4, y: 3, width: width - 8, height: height - 6))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = table
        let surface = box(width: width, height: height, fill: .controlBackgroundColor)
        surface.addSubview(scroll)
        addSubview(surface)
        if paths.isEmpty {
            let empty = textLabel(editing ? "尚未添加同步盘根目录" : "此归档库中暂无可恢复的目录",
                                  font: .systemFont(ofSize: 13), color: .secondaryLabelColor)
            empty.alignment = .center
            empty.frame = NSRect(x: 8, y: (height - 20) / 2, width: width - 16, height: 20)
            surface.addSubview(empty)
        }
        var y = height + 6
        if editing {
            let add = ModalActionButton(title: "添加…", response: .alertSecondButtonReturn)
            let remove = ModalActionButton(title: "移除", response: removeResponse)
            let edit = ModalActionButton(title: "更改路径…", response: .alertThirdButtonReturn)
            add.frame.origin = NSPoint(x: 0, y: y)
            remove.frame.origin = NSPoint(x: add.frame.maxX + 3, y: y)
            edit.frame.origin = NSPoint(x: width - edit.frame.width, y: y)
            remove.isEnabled = !paths.isEmpty
            edit.isEnabled = !paths.isEmpty
            for button in [add, remove, edit] { addSubview(button) }
            y += add.frame.height + 6
        }
        let font = NSFont.systemFont(ofSize: 11.5)
        let needsDetails = paths.contains { ($0 as NSString).size(withAttributes: [.font: font]).width > column.width - 62 }
        if needsDetails {
            // Selection remains copyable at any length. The table displays a compact, middle-truncated path.
            let detail = NSScrollView(frame: NSRect(x: 0, y: y, width: width, height: 42))
            detail.drawsBackground = false
            detail.hasVerticalScroller = true
            detail.autohidesScrollers = true
            detail.scrollerStyle = .overlay
            detail.documentView = fullPath
            fullPath.setAccessibilityLabel("所选路径")
            addSubview(detail)
            y += detail.frame.height
        }
        if !paths.isEmpty {
            table.reloadData()
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            updatePath()
        }
        frame.size.height = y
    }

    required init?(coder: NSCoder) { return nil }

    func numberOfRows(in tableView: NSTableView) -> Int { return paths.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard paths.indices.contains(row) else { return nil }
        let path = paths[row]
        let cell = NSTableCellView(frame: NSRect(x: 0, y: 0, width: tableColumn?.width ?? paneWidth, height: 41))
        let icon = NSImageView(frame: NSRect(x: 9, y: 9, width: 23, height: 23))
        icon.image = NSImage(named: NSImage.folderName)
        cell.addSubview(icon)
        cell.imageView = icon
        let name = NSTextField(labelWithString: (path as NSString).lastPathComponent)
        name.font = .systemFont(ofSize: 13, weight: .medium)
        name.lineBreakMode = .byTruncatingMiddle
        name.frame = NSRect(x: 41, y: 19, width: cell.frame.width - 51, height: 18)
        name.autoresizingMask = .width
        cell.addSubview(name)
        cell.textField = name
        let detail = NSTextField(labelWithString: path)
        detail.font = .systemFont(ofSize: 11.5)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingMiddle
        detail.frame = NSRect(x: 41, y: 4, width: cell.frame.width - 51, height: 16)
        detail.autoresizingMask = .width
        cell.addSubview(detail)
        cell.toolTip = path
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updatePath() }

    private func updatePath() {
        guard let selected = selection, let scroll = fullPath.enclosingScrollView else { return }
        fullPath.stringValue = paths[selected]
        let width = scroll.frame.width - 12
        fullPath.preferredMaxLayoutWidth = width
        let bounds = NSRect(x: 0, y: 0, width: width, height: 10000)
        let height = ceil(fullPath.cell?.cellSize(forBounds: bounds).height ?? 18) + 3
        fullPath.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let top: CGFloat = fullPath.isFlipped ? 0 : max(0, height - scroll.contentSize.height)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: top))
    }
}

func buildSyncRootsAlert(_ roots: [ReleaseRoot]) -> NSAlert {
    let alert = prompt("同步盘根目录", "归档子文件夹时自动使用最接近的已保存根目录。普通文件夹使用上一级。")
    alert.accessoryView = LocationList(paths: roots.map { $0.path }, editing: true)
    alert.addButton(withTitle: "完成")
    return alert
}

func chooseSyncRootEdit(_ roots: [ReleaseRoot]) -> SyncRootEdit {
    let alert = buildSyncRootsAlert(roots)
    let response = alert.runModal()
    if response == .alertSecondButtonReturn { return .add }
    guard let index = (alert.accessoryView as? LocationList)?.selection else { return .done }
    if response == .alertThirdButtonReturn { return .replace(roots[index]) }
    if response == removeResponse { return .forget(roots[index]) }
    return .done
}

func buildRestoreAlert(destination: URL) -> NSAlert {
    let alert = prompt("恢复整个文件夹？", "将从所选归档库下载并校验文件，然后在目标位置重建文件和目录。")
    let pane = TopDownView()
    let paths = pathBlock([("恢复位置", destination.path)])
    pane.addSubview(paths)
    let y = paths.frame.height + 10
    let notice = addNotice(to: pane, y: y, title: "已有内容和隐藏项会保留",
                           body: "凭本程序对应的归档入口，可在原目录补回文件。已有同名文件或目录结构冲突时停止，不覆盖现有内容。恢复到同步盘的文件可能由该客户端同步。", warning: false)
    pane.frame = NSRect(x: 0, y: 0, width: paneWidth, height: y + notice)
    alert.accessoryView = pane
    confirmButtons(alert, action: "开始恢复")
    return alert
}

func confirmRestore(destination: URL) -> Bool {
    return buildRestoreAlert(destination: destination).runModal() == .alertSecondButtonReturn
}

func buildRestoreListAlert(_ options: [RestoreOption]) -> NSAlert {
    let alert = prompt("选择要恢复的文件夹", "选中归档后，可恢复到本机原位置，也可在新 Mac 上指定位置。")
    alert.accessoryView = LocationList(paths: options.map { $0.browsePath }, editing: false)
    let next = alert.addButton(withTitle: "选择恢复位置…")
    next.isEnabled = !options.isEmpty
    alert.addButton(withTitle: "取消")
    return alert
}

func selectRestoreOption(_ options: [RestoreOption]) -> RestoreOption? {
    let alert = buildRestoreListAlert(options)
    guard alert.runModal() == .alertFirstButtonReturn,
          let index = (alert.accessoryView as? LocationList)?.selection else { return nil }
    return options[index]
}
