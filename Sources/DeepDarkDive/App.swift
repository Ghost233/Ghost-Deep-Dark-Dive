import AppKit
import DiveCore
import DiveMac
import SwiftUI

@main
struct DeepDarkDive {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let desk = Desk()
    private var status: NSStatusItem!
    private let command = FloatingPanel(.focus)
    private let live = FloatingPanel(.live)
    private var screen: NSScreen? {
        if command.isVisible { return command.screen }
        if live.isVisible { return live.screen }
        return status.button?.window?.screen ?? NSScreen.main
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let background = CommandLine.arguments.dropFirst().first == "--observe-app"
        if background, CommandLine.arguments.count != 3 || CommandLine.arguments[2].hasPrefix("-") {
            print("请指定一个已打开的应用名，并从标准输入提供本次观察指令。")
            exit(2)
        }
        if CommandLine.arguments.contains("--permission-status") {
            print(
                "屏幕录制", Permissions.screen, "辅助功能", Permissions.accessibility,
                "输入监控", Permissions.inputMonitoring, "方向键投递", Permissions.keyboard)
            exit(0)
        }
        #if DEBUG
        if CommandLine.arguments.contains("--verify-input") {
            Task { await WindowTest.verify(play: false) }
            return
        }
        if CommandLine.arguments.contains("--fixture-windows") {
            WindowTest.createFixture()
            return
        }
        let play = CommandLine.arguments.contains("--verify-play")
        if play || CommandLine.arguments.contains("--verify-capture") {
            Task { await WindowTest.verify(play: play) }
            return
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--render-previews" {
            Task {
                do {
                    try await Preview.render(to: URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true))
                    exit(0)
                } catch {
                    print("预览渲染失败", error)
                    exit(1)
                }
            }
            return
        }
        #endif
        setupEditing()
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = status.button {
            updateMenuStatus()
            button.target = self
            button.action = #selector(toggle)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        command.mount(CommandView(desk: desk))
        live.mount(LiveView(desk: desk))
        desk.hide = { [weak self] in self?.collapse() }
        desk.showLive = { [weak self] in self?.showLive() }
        desk.resetPosition = { [weak self] in self?.resetPosition() }
        desk.reveal = { [weak self] in self?.open() }
        desk.quit = { NSApp.terminate(nil) }
        desk.didStart = { [weak self] in
            guard let self, !self.command.isVisible else { return }
            self.showLive()
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(changed), name: windowContentChanged, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(fit),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification,
        ] {
            workspace.addObserver(self, selector: #selector(locked), name: name, object: nil)
        }
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(locked),
            name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        #if DEBUG
        if let index = CommandLine.arguments.firstIndex(of: "--check-observation") {
            let arguments = Array(CommandLine.arguments.dropFirst(index + 1))
            guard arguments.count == 3 else { exit(2) }
            Task { await verifyObservation(arguments[0], app: arguments[1], prompt: arguments[2]) }
            return
        }
        if CommandLine.arguments.contains("--verify-layout") {
            Task { await verifyLayout() }
            return
        }
        if CommandLine.arguments.contains("--verify-warning") {
            Task { await verifyWarning() }
            return
        }
        let delayed = CommandLine.arguments.contains("--verify-slow-panels")
        if delayed || CommandLine.arguments.contains("--verify-panels") {
            Task { await verifyPanels(delayed: delayed) }
            return
        }
        #endif
        if background {
            let name = CommandLine.arguments[2]
            Task { await observeApplication(named: name) }
        } else {
            desk.showWelcomeIfNeeded()
            open()
        }
    }

    /// A one-shot launch can start only a visibly indicated, read-only, single-app session.
    private func observeApplication(named name: String) async {
        if let identifier = Bundle.main.bundleIdentifier,
            NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
                .contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier })
        {
            print("已有助手实例，本次未启动。")
            exit(2)
        }
        let input = await Task.detached { try? FileHandle.standardInput.readToEnd() }.value
        guard desk.prompt.isEmpty, !desk.monitor.active else { return }
        guard let input, let prompt = String(data: input, encoding: .utf8),
            !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            print("缺少本次观察指令，未读取窗口。")
            exit(2)
        }
        desk.refresh()
        guard let target = Target.uniqueApplication(name, in: desk.targets) else {
            print("未找到唯一的目标应用实例，未启动观察。")
            exit(2)
        }
        desk.mode = .follow
        desk.select(.application(target))
        desk.prompt = prompt
        // A withheld first answer must be distinguishable from an in-flight request without showing a card.
        desk.monitor.onTurn = { [weak self] turn in
            guard let self else { return }
            self.desk.monitor.onTurn = nil
            print(
                "首轮判定", turn.outcome.rawValue, "观察中", self.desk.monitor.active,
                "原答可回看", !turn.answer.isEmpty, "脚本检查数", turn.scriptChecks.count,
                "快筛", turn.screen?.rawValue ?? "-", "复核", turn.review?.rawValue ?? "-")
            fflush(nil)
        }
        let display = desk.monitor.show
        desk.monitor.show = { [weak self] notice in
            display(notice)
            guard let self, notice.kind != .streaming, notice.kind != .analyzing else { return }
            let result = self.desk.monitor.turns.last
            print(
                "首次反馈", notice.kind, "卡片可见", self.live.isVisible,
                "主脑轮数", self.desk.monitor.turns.count, "原答可回看", result?.answer.isEmpty == false,
                "脚本检查数", result?.scriptChecks.count ?? 0, "快筛", result?.screen?.rawValue ?? "-",
                "复核", result?.review?.rawValue ?? "-")
            fflush(nil)
            self.desk.monitor.show = display
        }
        desk.start()
        await desk.waitForStart()
        guard desk.monitor.active else {
            print("后台观察启动失败，请检查权限和本机模型设置。")
            open()
            return
        }
        print("后台只读观察已启动，状态栏可见", status.isVisible, "实时浮窗可见", live.isVisible)
        fflush(nil)
    }

    private func setupEditing() {
        let menu = NSMenu()
        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: "退出 Deep Dark Dive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(withTitle: "Deep Dark Dive", action: nil, keyEquivalent: "").submenu = appMenu
        let edit = NSMenu(title: "编辑")
        for (label, selector, key) in [
            ("剪切", #selector(NSText.cut(_:)), "x"), ("复制", #selector(NSText.copy(_:)), "c"),
            ("粘贴", #selector(NSText.paste(_:)), "v"), ("全选", #selector(NSText.selectAll(_:)), "a"),
        ] { edit.addItem(withTitle: label, action: selector, keyEquivalent: key) }
        menu.addItem(withTitle: "编辑", action: nil, keyEquivalent: "").submenu = edit
        NSApp.mainMenu = menu
    }

    /// An explicit hide lasts until the user opens a panel. Problems remain discoverable in the menu bar.
    private func updateMenuStatus() {
        guard let button = status.button else { return }
        let (symbol, label, tint): (String, String, NSColor?) = withObservationTracking {
            let monitor = desk.monitor
            if desk.opening { return ("hourglass", desk.openingText, .systemOrange) }
            if let notice = monitor.lastNotice, notice.kind == .problem {
                let layer = [DecisionLayer.script, .screen, .review].first {
                    notice.body.hasPrefix($0.rawValue + "拦截")
                }
                let reason = layer.map { $0.rawValue + "拦截，已暂停" } ?? (monitor.active ? "暂不可用" : "已暂停，请检查")
                return ("exclamationmark.triangle.fill", reason, .systemOrange)
            }
            if monitor.active {
                return desk.mode.acts ? ("hand.tap.fill", "实验性操作中", .systemOrange) : ("eye.fill", "观察中", nil)
            }
            if monitor.session.status == .paused { return ("pause.circle", "已暂停", .systemOrange) }
            if case .unreadable = monitor.session.status { return ("eye.slash", "读取暂停", .systemOrange) }
            return ("chevron.down.2", desk.status.0, nil)
        } onChange: { [weak self] in
            Task { @MainActor in self?.updateMenuStatus() }
        }
        let title = "Deep Dark Dive · " + label
        if button.toolTip == title { return }
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        button.contentTintColor = tint
        button.toolTip = title
        button.setAccessibilityLabel(title)
        if CommandLine.arguments.dropFirst().first == "--observe-app" {
            print("菜单栏状态", label)
            fflush(nil)
        }
    }

    @objc private func toggle() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            let menu = NSMenu()
            menu.addItem(withTitle: status.button?.toolTip ?? "Deep Dark Dive", action: nil, keyEquivalent: "")
            menu.addItem(.separator())
            menu.addItem(withTitle: "专注模式", action: #selector(open), keyEquivalent: "").target = self
            menu.addItem(withTitle: "实时浮窗", action: #selector(showLive), keyEquivalent: "").target = self
            menu.addItem(withTitle: "重置当前窗口位置和大小", action: #selector(resetPosition), keyEquivalent: "").target =
                self
            menu.addItem(withTitle: "停止任务", action: #selector(stop), keyEquivalent: "").target = self
            menu.addItem(.separator())
            menu.addItem(
                withTitle: "退出 Deep Dark Dive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            status.menu = menu
            status.button?.performClick(nil)
            status.menu = nil
        } else if command.isVisible {
            collapse()
        } else {
            open()
        }
    }

    @objc private func open() {
        guard !Permissions.locked, let screen = screen ?? NSScreen.main else { return }
        live.orderOut(nil)
        if !desk.showsWelcome {
            desk.refresh()
            if desk.reading == .automatic && desk.canReadPixels { VisionReader.prepare() }
        }
        command.present(on: screen)
    }

    @objc private func showLive() {
        guard !Permissions.locked, let screen = screen ?? NSScreen.main else { return }
        command.orderOut(nil)
        live.present(on: screen)
    }

    @objc private func resetPosition() { (live.isVisible ? live : command).resetFrame() }
    @objc private func stop() { desk.stop() }
    @objc private func changed() { desk.monitor.refreshSoon() }

    @objc private func locked() {
        command.orderOut(nil)
        live.orderOut(nil)
        if desk.opening { desk.stop() }
        desk.monitor.unavailable("已锁屏或休眠，恢复后请重新开始观察。", notify: false)
    }

    @objc private func fit() {
        for panel in [command, live] where panel.isVisible { panel.fit() }
    }

    private func collapse() {
        command.orderOut(nil)
        live.orderOut(nil)
    }

    // The system can hide a menu bar item. Opening the app again must still reveal the existing session.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        open()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) { desk.stop() }
}

#if DEBUG
/// Exercise the same panels and model as an actual run, with no screen or keyboard access.
extension AppDelegate {
    private struct SampleWindow: SampleSource {
        func sample() async throws -> Sample {
            Sample(
                observation: WindowSnapshot(
                    "本地测试：正在编译 42%，等待检查。", at: ProcessInfo.processInfo.systemUptime,
                    source: "合成文字"), window: "测试 · 进度", readTime: 0)
        }
        func stop() async {}
    }

    private func verifyWarning() async {
        command.alphaValue = 0
        live.alphaValue = 0
        var shown = [Notice.Kind]()
        desk.monitor.show = { shown.append($0.kind) }
        showLive()
        desk.hide()
        guard !live.isVisible, !command.isVisible else { exit(1) }
        desk.monitor.start(
            Mission("检查当前数字", feedback: .continuous), source: SampleWindow(),
            scriptEnabled: true, screen: { _ in exit(1) }, review: { _ in exit(1) },
            infer: { _, stream in
                await stream("进度 85%")
                return Inference(text: "进度 85%", firstToken: 0.01, total: 0.02)
            })
        let deadline = ContinuousClock.now + .seconds(3)
        while desk.monitor.turns.isEmpty && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(30))
        }
        guard shown.isEmpty, desk.monitor.lastNotice == nil, desk.monitor.active,
            let turn = desk.monitor.turns.last, turn.outcome == .blocked,
            turn.result.contains("百分比不一致"), turn.result.contains("继续观察"),
            desk.monitor.session.status == .observing, desk.monitor.session.messages.isEmpty,
            !live.isVisible, !command.isVisible
        else { exit(1) }
        try? await Task.sleep(for: .milliseconds(150))
        guard status.button?.toolTip?.contains("观察中") == true else { exit(1) }
        showLive()
        guard live.isVisible else { exit(1) }
        let host = live.contentView
        fit()
        try? await Task.sleep(for: .seconds(8))
        guard live.isVisible, !live.isKeyWindow, live.contentView === host,
            shown.isEmpty, desk.monitor.lastNotice == nil, desk.monitor.active,
            desk.monitor.turns.count == 1, desk.monitor.turns.last?.id == turn.id,
            desk.monitor.callsPerMinute == 1, desk.monitor.reviewCallsPerMinute == 0
        else { exit(1) }
        desk.stop()
        guard desk.monitor.turns.last?.answer == "进度 85%" else { exit(1) }
        desk.showsTurns = true
        collapse()
        guard !applicationShouldHandleReopen(NSApp, hasVisibleWindows: false) else { exit(1) }
        let history = command.contentView
        fit()
        guard !live.isVisible, command.isVisible, command.contentView === history, desk.showsTurns else { exit(1) }
        print("只读拦截未弹卡，菜单栏保持观察中，8 秒静止未重试，重开可查看原答与依据。")
        exit(0)
    }

    private func verifyPanels(delayed: Bool) async {
        command.alphaValue = 0
        live.alphaValue = 0
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard
            let client = try? ModelClient(
                endpoint: Endpoint(), onHTTP: { [weak self] in self?.desk.monitor.received($0) })
        else { exit(1) }
        showLive()
        let host = live.contentView
        let original = live.frame
        var fragments = 0
        var ids = Set<UUID>()
        var summaries = 0
        desk.monitor.show = { [weak self] note in
            guard let self, self.live.isVisible, !self.command.isVisible, !self.live.isKeyWindow,
                self.live.contentView === host, self.live.frame == original
            else { exit(1) }
            ids.insert(note.id)
            if note.kind == .streaming { fragments += 1 }
            if note.kind == .summary { summaries += 1 }
        }
        desk.monitor.start(Mission("汇报当前进度", feedback: .continuous), source: SampleWindow()) { job, update in
            if delayed {
                await update("正在编译")
                try await Task.sleep(for: .seconds(8))
                await update("正在编译，进度 42%。")
                return Inference(text: "正在编译，进度 42%。", firstToken: 0, total: 8)
            }
            return try await client.run(job.prompt, onText: update)
        }
        var checkedDraft = false
        let limit = ContinuousClock.now + .seconds(45)
        while summaries == 0 && ContinuousClock.now < limit && desk.monitor.active {
            try? await Task.sleep(for: .milliseconds(80))
            if delayed, fragments > 0, !checkedDraft {
                desk.followUp = "未发送的测试草稿"
                open()
                guard command.isVisible, !live.isVisible, desk.monitor.active,
                    desk.monitor.session.status == .analyzing, desk.monitor.callsPerMinute == 1
                else { exit(1) }
                showLive()
                guard !command.isVisible, live.isVisible, desk.followUp == "未发送的测试草稿",
                    desk.monitor.callsPerMinute == 1, desk.monitor.active
                else { exit(1) }
                checkedDraft = true
            }
            if fragments > 0 { fit() }
        }
        guard !delayed || checkedDraft, fragments > 0, summaries == 1, ids.count == 1,
            desk.monitor.session.messages.first?.text.contains("42") == true,
            desk.monitor.callsPerMinute == 1, !live.isKeyWindow, live.isVisible,
            NSWorkspace.shared.frontmostApplication?.processIdentifier == front
        else {
            print(
                "面板或模型检查失败，分片", fragments, "摘要", summaries, "通知数", ids.count,
                "读数正确", desk.monitor.session.messages.first?.text.contains("42") == true,
                "请求数", desk.monitor.callsPerMinute, "保持非焦点", !live.isKeyWindow,
                "可见", live.isVisible, "前台已就绪", front != nil,
                "前台不变", NSWorkspace.shared.frontmostApplication?.processIdentifier == front)
            exit(1)
        }
        let before = desk.monitor.turns.count
        open()
        guard desk.monitor.active, command.isVisible, !live.isVisible else { exit(1) }
        showLive()
        guard live.frame == original, desk.monitor.turns.count == before, desk.monitor.active else { exit(1) }
        if delayed { print("生成中切换模式，草稿保持未发送，主脑仍只调用一次。") }
        print("流式分片", fragments, "同一浮窗，切换后仍在观察，前台未改变。")
        desk.stop()
        exit(0)
    }

    private func verifyLayout() async {
        guard let screen = NSScreen.main else { exit(1) }
        let suite = "test.panels." + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        func mouse(_ panel: FloatingPanel, _ type: NSEvent.EventType, _ point: CGPoint) -> NSEvent {
            NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        }
        for mode in PanelLayout.allCases {
            let panel = FloatingPanel(mode, preferences: preferences)
            panel.alphaValue = 0
            if mode == .focus { panel.mount(CommandView(desk: desk)) } else { panel.mount(LiveView(desk: desk)) }
            panel.present(on: screen)
            try? await Task.sleep(for: .milliseconds(100))
            let start = panel.frame
            let title = CGPoint(x: 45, y: start.height - 24)
            panel.sendEvent(mouse(panel, .leftMouseDown, title))
            guard panel.outline?.isVisible == true else {
                print("标题栏未开始拖动", mode)
                exit(1)
            }
            panel.sendEvent(mouse(panel, .leftMouseDragged, CGPoint(x: 10, y: title.y + 18)))
            guard panel.frame == start, let moved = panel.outline?.frame, moved != start else { exit(1) }
            panel.sendEvent(mouse(panel, .leftMouseUp, CGPoint(x: 10, y: title.y + 18)))
            guard panel.frame == moved, panel.outline == nil else { exit(1) }
            let corner = CGPoint(x: 3, y: 3)
            let change = CGPoint(x: -49, y: 34)
            panel.sendEvent(mouse(panel, .leftMouseDown, corner))
            panel.sendEvent(mouse(panel, .leftMouseDragged, change))
            guard let resized = panel.outline?.frame, resized.size != moved.size, panel.frame == moved else {
                exit(1)
            }
            let escape = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, characters: "\u{1b}",
                charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
            panel.sendEvent(escape)
            guard panel.frame == moved, panel.outline == nil else { exit(1) }
            panel.sendEvent(mouse(panel, .leftMouseDown, corner))
            panel.sendEvent(mouse(panel, .leftMouseUp, change))
            guard panel.frame == resized else { exit(1) }
            panel.orderOut(nil)
            let reopened = FloatingPanel(mode, preferences: preferences)
            reopened.alphaValue = 0
            reopened.present(on: screen)
            guard reopened.frame == resized, reopened.screen?.visibleFrame.contains(resized) == true else {
                exit(1)
            }
            print(mode, "移动、虚线预览、Esc 取消、缩放和重新打开均通过", resized.size)
            reopened.orderOut(nil)
        }
        preferences.removePersistentDomain(forName: suite)
        exit(0)
    }

    /// Exercises Desk.start → native capture → local HTTP → actual card. Only reports dimensions, timing
    /// and redacted checks. Never print the user's title, desktop text or model response.
    private func verifyObservation(_ kind: String, app: String, prompt: String) async {
        desk.refresh()
        guard let target = desk.targets.first(where: { $0.app == app }) else {
            print("未找到测试应用的普通窗口")
            exit(2)
        }
        guard ["desktop", "app", "front"].contains(kind) else { exit(2) }
        desk.address = Endpoint.defaultAddress
        desk.model = Endpoint.defaultModel
        desk.prompt = prompt
        desk.scope = kind == "desktop" ? .desktop : .application(target)
        desk.mode = kind == "app" ? .follow : .watch
        let began = ProcessInfo.processInfo.systemUptime
        let display = desk.monitor.show
        let monitor = desk.monitor
        var cards = 0
        var summaries = 0
        var hidden = 0
        var wrong = false
        var streams = Set<UUID>()
        var firstComplete: TimeInterval?
        monitor.onTurn = { turn in
            print(
                "turn", turn.number, turn.outcome.rawValue, "silent-token", turn.answer.hasPrefix("@silent"),
                "script-checks", turn.scriptChecks.count, "fast", turn.screen?.rawValue ?? "-",
                "final", turn.review?.rawValue ?? "-", "protocol-error", !turn.errors.isEmpty)
        }
        desk.monitor.show = { [weak self] notice in
            guard let self else { return }
            let before = NSWorkspace.shared.frontmostApplication?.processIdentifier
            display(notice)
            let ok =
                self.live.isVisible && !self.live.isKeyWindow && !self.command.isVisible
                && self.live.screen?.visibleFrame.contains(self.live.frame) == true
                && before == NSWorkspace.shared.frontmostApplication?.processIdentifier
            if notice.kind == .streaming {
                if streams.insert(notice.id).inserted {
                    print(String(format: "+%.2fs 首字", ProcessInfo.processInfo.systemUptime - began), "layout", ok)
                }
                if !ok { wrong = true }
                return
            }
            let current = monitor.sample?.observation
            let input = current?.text ?? ""
            let unavailable = current?.localStatus != nil
            let taskTerms = ["执行中", "运行中", "正在", "等待", "完成", "阻塞", "失败", "进行中", "处理中", "暂停", "待确认"]
            let evidence = taskTerms.filter { input.contains($0) }
            let claims = taskTerms.filter { notice.body.contains($0) }
            let caution = ["未显示", "看不到", "不明确", "未见", "无法", "不确定", "不清", "未提供", "看不", "不可见", "不详", "缺少"].contains {
                notice.body.contains($0)
            }
            let hasSelf = input.contains("Deep Dark Dive") && input.contains("最近反馈")
            if notice.kind == .summary && !unavailable { summaries += 1 }
            if unavailable { hidden += 1 }
            if !ok || notice.kind == .problem { wrong = true }
            if notice.kind == .problem, let turn = monitor.turns.last {
                let layer = [DecisionLayer.script, .screen, .review].first { notice.body.hasPrefix($0.rawValue) }
                print("problem", turn.outcome.rawValue, "layer", layer?.rawValue ?? "-")
            }
            if notice.kind != .analyzing && (notice.kind != .waiting || unavailable) {
                cards += 1
                if firstComplete == nil { firstComplete = ProcessInfo.processInfo.systemUptime }
            }
            print(
                String(format: "+%.2fs", ProcessInfo.processInfo.systemUptime - began), notice.kind, "layout", ok,
                "local-status", unavailable, "chars", input.count, "summary-length", notice.body.count,
                "images", current?.images.count ?? 0, "self", hasSelf, "status-in", evidence, "status-out", claims,
                "caution", caution, "model-calls", monitor.callsPerMinute,
                "review-calls", monitor.reviewCallsPerMinute, "review", notice.review?.rawValue ?? "-")
            if notice.kind == .summary || notice.kind == .event {
                if let capture = notice.captureTime, monitor.turns.last?.id == notice.id,
                    let http = monitor.http, http.layer == nil, let first = http.firstText
                {
                    // The fixture's own redraw timestamp uses the same clock. No window or reply text.
                    let times = [capture, http.startedAt, http.startedAt.addingTimeInterval(first), Date()]
                    print(
                        "TIMING",
                        times.map { String(Int64($0.timeIntervalSince1970 * 1000)) }.joined(separator: " "))
                    fflush(nil)
                } else if let capture = notice.captureTime, monitor.http == nil {
                    print(
                        "DIRECT", Int64(capture.timeIntervalSince1970 * 1000),
                        Int64(Date().timeIntervalSince1970 * 1000))
                    fflush(nil)
                }
                print(
                    "reasoning-tokens", monitor.session.messages.last?.reasoningTokens.map(String.init) ?? "-",
                    "first", monitor.firstToken ?? -1, "main", monitor.duration ?? -1, "jev",
                    monitor.reviewDuration ?? -1)
            }
        }
        desk.start()
        await desk.waitForStart()
        guard monitor.active else {
            print("未启动", desk.canReadAX, desk.canReadPixels)
            exit(2)
        }
        Task {
            for _ in 0..<175 {
                try? await Task.sleep(for: .milliseconds(500))
                if !monitor.active { break }
                if let firstComplete, ProcessInfo.processInfo.systemUptime - firstComplete >= 4,
                    monitor.session.status == .observing || summaries > 1
                {
                    break
                }
            }
            let pass = monitor.active && !wrong && cards > 0 && (summaries > 0 || hidden > 0)
            print("cards", cards, "summaries", summaries, "hidden", hidden, "layout-or-service-error", wrong)
            self.desk.stop()
            exit(pass ? 0 : 1)
        }
    }
}
#endif
