import AppKit

final class FolderProgressWindow: NSPanel {
    private let folder = NSTextField(labelWithString: "")
    private let phase = NSTextField(labelWithString: "")
    private let bar = NSProgressIndicator()
    private let count = NSTextField(labelWithString: "")
    private let details = NSTextView()
    private let backgroundNote = NSTextField(labelWithString: "")
    private let pauseButton = NSButton()

    init(target: AnyObject, showManager: Selector, togglePause: Selector) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 470, height: 275),
                   styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        title = "归档进度"
        isReleasedWhenClosed = false
        isRestorable = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        level = .floating
        folder.font = .boldSystemFont(ofSize: 15)
        folder.lineBreakMode = .byTruncatingMiddle
        phase.font = .systemFont(ofSize: 13)
        phase.lineBreakMode = .byTruncatingMiddle
        bar.style = .bar
        bar.minValue = 0
        count.textColor = .secondaryLabelColor
        count.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        details.isEditable = false
        details.isSelectable = true
        details.drawsBackground = false
        details.font = .systemFont(ofSize: 12)
        details.textColor = .labelColor
        details.isHorizontallyResizable = false
        details.textContainer?.widthTracksTextView = true
        details.textContainerInset = NSSize(width: 0, height: 4)
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.documentView = details
        backgroundNote.font = .systemFont(ofSize: 11)
        backgroundNote.textColor = .secondaryLabelColor
        pauseButton.target = target
        pauseButton.action = togglePause
        pauseButton.bezelStyle = .rounded
        let button = NSButton(title: "查看全部任务", target: target, action: showManager)
        let actions = NSStackView(views: [pauseButton, button])
        let footer = NSStackView(views: [backgroundNote, actions])
        footer.distribution = .equalSpacing
        let stack = NSStackView(views: [folder, phase, bar, count, scroll, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView!.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView!.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: contentView!.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: contentView!.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: contentView!.bottomAnchor, constant: -16),
            folder.widthAnchor.constraint(equalTo: stack.widthAnchor),
            phase.widthAnchor.constraint(equalTo: stack.widthAnchor),
            bar.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        center()
    }

    override var canBecomeKey: Bool { return false }
    override var canBecomeMain: Bool { return false }

    func updatePauseButton(title: String, enabled: Bool) {
        pauseButton.title = title
        pauseButton.isEnabled = enabled
    }

    func showIssue(_ message: String) {
        title = "归档进度"
        folder.stringValue = "归档未能开始"
        folder.toolTip = nil
        phase.stringValue = "请查看原因"
        phase.toolTip = nil
        bar.isIndeterminate = false
        bar.stopAnimation(nil)
        bar.doubleValue = 0
        count.stringValue = ""
        details.string = message
        backgroundNote.stringValue = "请处理后重新提交"
    }

    func update(job: FolderJob, stage: String, verified: Int, total: Int, queuePaused: Bool) {
        title = job.provider.finderName + "进度"
        folder.stringValue = job.cloudRelativePath
        folder.toolTip = job.path
        let waitingPaused = queuePaused && job.state.isWaiting
        let busy = job.state == .running || (job.state.isWaiting && !waitingPaused)
        if waitingPaused {
            backgroundNote.stringValue = "继续后会核验已上传内容"
        } else {
            backgroundNote.stringValue = busy ? "关闭窗口后继续在后台处理" : "任务结果已保存"
        }
        let progressKnown = total > 0 && verified < total && (job.state == .running || waitingPaused)
        bar.isIndeterminate = busy && !progressKnown
        bar.maxValue = Double(max(total, 1))
        bar.doubleValue = job.state == .complete ? bar.maxValue : Double(min(max(verified, 0), max(total, 0)))
        if bar.isIndeterminate { bar.startAnimation(nil) } else { bar.stopAnimation(nil) }
        count.stringValue = (job.state == .running || waitingPaused) && total > 0 ? "已处理文件 \(verified) / \(total)" : ""
        switch job.state {
        case .queued:
            phase.stringValue = waitingPaused ? "已暂停" : "已加入队列"
        case .running:
            let currentStage = stage.isEmpty ? "正在准备归档" : stage
            phase.stringValue = queuePaused ? "正在暂停 · " + currentStage : currentStage
        case .retrying:
            phase.stringValue = waitingPaused ? "已暂停" : "等待自动重试"
        case .failed:
            phase.stringValue = "归档未完成"
            bar.doubleValue = 0
        case .complete:
            phase.stringValue = job.releaseRoot == nil ? "归档已完成" : "归档完成，原目录已保留"
        }
        phase.toolTip = phase.stringValue
        let text = busy && job.detail.isEmpty ? job.path : job.detail
        if details.string != text { details.string = text }
    }
}
