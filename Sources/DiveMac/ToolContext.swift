import AppKit
import DiveCore
import FreefallInput

/// One disposable task notebook. Page content can be remembered, never used as authority.
struct ToolNotes {
    private var notes = [String]()
    private var tasks = [(title: String, status: String)]()
    private var recent = [String]()

    var text: String {
        (tasks.map { $0.status + " " + $0.title } + notes + recent).joined(separator: "\n")
    }

    mutating func remember(_ text: String) {
        recent.append(String(text.prefix(680)))
        recent = Array(recent.suffix(6))
    }

    mutating func update(_ call: MacCall) throws -> String {
        let text = call["text"]
        guard !text.isEmpty, text.count <= 600 else { throw ActionError.invalid }
        if call.tool == .note {
            if !notes.contains(text) { notes.append(text) }
            notes = Array(notes.suffix(8))
            return "已记下本次任务的笔记。"
        }
        switch call["operation"] {
        case "add":
            guard !tasks.contains(where: { $0.title == text }) else { return "子任务已存在。" }
            tasks.append((text, "待处理"))
        case "activate", "done":
            guard let i = tasks.firstIndex(where: { $0.title == text }) else { return "找不到该子任务，请核对名称。" }
            if call["operation"] == "activate" {
                for j in tasks.indices where tasks[j].status == "进行中" { tasks[j].status = "待处理" }
            }
            tasks[i].status = call["operation"] == "done" ? "已记录完成" : "进行中"
        default: throw ActionError.invalid
        }
        return "子任务已更新。"
    }
}

extension MacTool {
    static func available(mode: RunMode, browsing: Bool, view: ControlView, visual: Bool) -> Set<MacTool> {
        guard mode.acts else { return [] }
        var tools: Set<MacTool> = [.list, .read, .wait, .report, .ask, .task, .note]
        if mode == .drive { tools.formUnion([.mark, .clear]) }
        if visual { tools.insert(.inspect) }
        if view.items.contains(where: { $0.tool == .press }) { tools.insert(.press) }
        if view.items.contains(where: { $0.tool == .select }) {
            tools.insert(browsing ? .choose : .select)
        }
        if Permissions.keyboard { tools.insert(.scroll) }
        if browsing { return tools }
        tools.insert(.done)
        if view.items.contains(where: { $0.input && !$0.focused }) { tools.insert(.focus) }
        if view.keyboard || view.items.contains(where: \.input) { tools.insert(.type) }
        if view.keyboard { tools.formUnion([.key, .clipboard, .holdKey, .releaseKey]) }
        if Permissions.keyboard { tools.formUnion([.move, .click, .drag, .holdMouse, .releaseMouse]) }
        if visual { tools.insert(.copyRegion) }
        if mode == .drive { tools.formUnion([.openApp, .openFolder, .openURL]) }
        return tools
    }
}

extension MacCall {
    var explanation: String {
        switch tool {
        case .holdKey: "将按住键 \(value)，直到松开或超时。"
        case .openApp: "将切换到应用「\(value)」并读取其窗口。"
        case .openFolder: "将打开文件夹并读取新窗口\n\(value)"
        case .openURL: "将使用默认浏览器打开并读取网页\n\(value)"
        case .copyRegion: "将替换系统剪贴板中的内容\n\(raw)"
        default: isPaste ? "将把系统剪贴板中的内容粘贴到当前窗口。" : "将向这个窗口发送 \(combo.joined(separator: "+"))。"
        }
    }

    /// A model cannot supply an executable, URL scheme handler, or a folder disguised as an app.
    func destination() throws -> URL {
        if tool == .openURL {
            guard let u = URL(string: value, encodingInvalidCharacters: false),
                ["https", "http"].contains(u.scheme?.lowercased()), u.host?.isEmpty == false,
                u.user == nil, u.password == nil
            else { throw ActionError.denied }
            return u
        }
        guard tool == .openFolder, value.hasPrefix("/") || value.hasPrefix("~/") else { throw ActionError.invalid }
        let u = URL(fileURLWithPath: (value as NSString).expandingTildeInPath, isDirectory: true)
            .resolvingSymlinksInPath()
        let status = try u.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .volumeIsLocalKey])
        guard status.isDirectory == true, status.isPackage != true, status.volumeIsLocal == true else {
            throw ActionError.question("只能打开本机已存在的普通文件夹。")
        }
        return u
    }

    @MainActor func openTarget() async throws -> Target {
        if tool == .openApp {
            let catalog = try await ApplicationCatalog.snapshot(includeInstalled: true)
            let choices = try catalog.choices(for: value, allowLaunch: true)
            guard choices.count == 1, let choice = choices.first else {
                throw ActionError.question("无法唯一确认要打开的应用，请手动选择。")
            }
            guard let target = try await choice.connect(for: .drive, activate: true, needsWindow: true) else {
                throw ActionError.changed
            }
            return target
        }
        let url = try destination()
        guard let handler = NSWorkspace.shared.urlForApplication(toOpen: url) else {
            throw ActionError.unsupported
        }
        let config = NSWorkspace.OpenConfiguration()
        config.addsToRecentItems = false
        config.promptsUserIfNeeded = false
        config.activates = true
        try Task.checkCancellation()
        guard !Permissions.locked else { throw CaptureProblem.locked }
        let app = try await NSWorkspace.shared.open([url], withApplicationAt: handler, configuration: config)
        guard app.bundleURL?.resolvingSymlinksInPath() == handler.resolvingSymlinksInPath() else {
            throw ActionError.changed
        }
        for _ in 0..<60 {
            try await Task.sleep(for: .milliseconds(120))
            guard !Permissions.locked else { throw CaptureProblem.locked }
            if let front = Target.windows().first, front.instance?.isEqual(app) == true, app.isActive {
                return front
            }
        }
        throw ActionError.question("已请求打开，但未确认接收窗口。不会向其他应用派发输入。")
    }
}

@MainActor final class WindowMark {
    private var panel: NSPanel?
    private var timer: Task<Void, Never>?
    func clear() {
        timer?.cancel()
        timer = nil
        panel?.orderOut(nil)
        panel = nil
    }
    func show(_ call: MacCall, target: Target) throws {
        let rect = try call.region(in: target.bounds.size)
        clear()
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        let frame = CGRect(
            x: target.bounds.minX + rect.minX, y: mainHeight - target.bounds.minY - rect.maxY,
            width: rect.width, height: rect.height)
        let panel = NSPanel(
            contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .floating
        panel.sharingType = .none
        let view = NSView(frame: CGRect(origin: .zero, size: frame.size))
        view.wantsLayer = true
        let shape = call["shape"]
        let outline = CAShapeLayer()
        let box = view.bounds.insetBy(dx: 2, dy: 2)
        let round = shape == "circle" || shape == "point"
        outline.path = round ? CGPath(ellipseIn: box, transform: nil) : CGPath(rect: box, transform: nil)
        outline.lineWidth = 3
        outline.strokeColor = NSColor.systemBlue.cgColor
        outline.fillColor = NSColor.systemBlue.withAlphaComponent(shape == "highlight" ? 0.28 : 0.08).cgColor
        view.layer?.addSublayer(outline)
        if !call["label"].isEmpty {
            let label = NSTextField(labelWithString: String(call["label"].prefix(60)))
            label.textColor = .white
            label.drawsBackground = true
            label.backgroundColor = .systemBlue
            label.frame = CGRect(x: 3, y: max(0, box.height - 20), width: max(0, box.width - 2), height: 20)
            view.addSubview(label)
        }
        panel.contentView = view
        panel.orderFrontRegardless()
        self.panel = panel
        timer = Task { [weak self] in
            for _ in 0..<40 {
                do {
                    try await Task.sleep(for: .milliseconds(100))
                    guard try target.refresh() == target,
                        NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid
                    else { break }
                } catch { break }
            }
            if !Task.isCancelled { self?.clear() }
        }
    }
}
