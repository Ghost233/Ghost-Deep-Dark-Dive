#if DEBUG
import AppKit
import DiveCore
import DiveMac

/// Two overlapping windows belonging to an isolated child, never a user-selected process.
/// The parent accepts only window IDs reported by its own child, and never enables TCC.
@MainActor
enum WindowTest {
    private static var panels: [NSPanel] = []
    private static let label = NSTextField(labelWithString: "Build 42%")
    private static var position = 0
    private static let fixtureController = PageCounter()

    @MainActor private final class PageCounter: NSObject {
        var page = 1
        @objc func next() {
            page += 1
            label.stringValue = "Page \(page)"
        }
    }

    static func createFixture() {
        for (i, title) in ["Fixture A", "Fixture B"].enumerated() {
            let panel = NSPanel(
                contentRect: NSRect(x: 100, y: 120, width: 440, height: 152),
                styleMask: CommandLine.arguments.contains("--page") ? [.titled] : [.titled, .nonactivatingPanel],
                backing: .buffered, defer: false)
            panel.title = title
            panel.level = .normal
            panel.isFloatingPanel = false
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.ignoresMouseEvents = true
            panel.backgroundColor = .white
            let text = i == 0 ? label : NSTextField(labelWithString: "Other 88%")
            text.font = NSFont.systemFont(ofSize: 42, weight: .bold)
            text.textColor = .black
            text.frame = NSRect(x: 48, y: 46, width: 365, height: 62)
            panel.contentView?.addSubview(text)
            panel.orderBack(nil)
            panel.display()
            panels.append(panel)
        }
        panels[0].order(.below, relativeTo: panels[1].windowNumber)
        if CommandLine.arguments.contains("--grid") { drawBoard() }
        if CommandLine.arguments.contains("--page") {
            label.stringValue = "Page 1"
            let button = NSButton(title: "下一页", target: fixtureController, action: #selector(PageCounter.next))
            button.frame = NSRect(x: 260, y: 55, width: 110, height: 40)
            panels[0].contentView?.addSubview(button)
            panels[1].orderOut(nil)
            panels[0].ignoresMouseEvents = false
            panels[0].display()
        }
        FileHandle.standardOutput.write(Data("\(panels[0].windowNumber) \(panels[1].windowNumber)\n".utf8))
        Task.detached {
            while let line = readLine() {
                if line == "quit" { exit(0) }
                await change(line)
            }
            exit(0)
        }
    }

    private static func change(_ action: String) {
        if CommandLine.arguments.contains("--page") {
            if action == "read" {
                FileHandle.standardOutput.write(Data("\(fixtureController.page)".utf8))
            } else if action == "front" {
                // The child starts as a background accessory. Only the drive test should take focus.
                NSApp.setActivationPolicy(.regular)
                panels[0].makeKeyAndOrderFront(nil)
                NSApp.activate()
                FileHandle.standardOutput.write(Data("ready".utf8))
            }
            return
        }
        if CommandLine.arguments.contains("--grid") {
            if action == "verify" {
                FileHandle.standardOutput.write(Data((position == 3 ? "won" : "not won").utf8))
            } else if let move = Move(rawValue: action) {
                if move == .left { position = max(0, position - 1) }
                if move == .right { position = min(3, position + 1) }
                drawBoard()
            }
            return
        }
        if action == "update" {
            label.stringValue = "Build 75%"
            panels[0].display()
        } else if action == "hide" {
            panels[0].orderOut(nil)
        } else if action == "restore" {
            label.stringValue = "Build 81%"
            panels[0].orderBack(nil)
            panels[0].display()
        } else if action == "long-list" {
            let content = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: 152))
            for index in 0...700 {
                let field = NSTextField(labelWithString: index == 700 ? "明细已就绪" : "·")
                field.frame = NSRect(
                    x: index % 35 * 12, y: 144 - index / 35 * 7, width: index == 700 ? 150 : 12, height: 10)
                content.addSubview(field)
            }
            let scroll = NSScrollView(frame: NSRect(x: 160, y: 20, width: 180, height: 36))
            let page = NSView(frame: NSRect(x: 0, y: 0, width: 180, height: 108))
            let outside = NSTextField(labelWithString: "滚动区外的文字")
            outside.frame = NSRect(x: 0, y: 44, width: 140, height: 20)
            page.addSubview(outside)
            scroll.documentView = page
            content.addSubview(scroll)
            panels[0].contentView = content
            panels[0].display()
        } else if action == "close" {
            panels[0].close()
        }
    }

    private static func drawBoard() {
        let board = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: 152))
        for index in 0..<4 {
            let text = index == position ? (index == 3 ? "WON" : "YOU") : (index == 3 ? "GOAL" : "·")
            let cell = NSTextField(labelWithString: text)
            cell.alignment = .center
            cell.font = .boldSystemFont(ofSize: 24)
            cell.drawsBackground = true
            cell.backgroundColor = index == 3 ? .systemGreen : (index == position ? .systemBlue : .darkGray)
            cell.textColor = .white
            cell.frame = NSRect(x: 12 + index * 106, y: 58, width: 98, height: 36)
            board.addSubview(cell)
        }
        panels[0].contentView = board
        panels[0].display()
    }

    static func verify(play: Bool) async {
        let inputTest = CommandLine.arguments.contains("--verify-input")
        if inputTest && (!Permissions.accessibility || !Permissions.inputMonitoring) {
            print(
                "尚未授权。辅助功能", Permissions.accessibility, "输入监控", Permissions.inputMonitoring,
                "方向键", Permissions.keyboard, "未派发任何输入")
            exit(2)
        }
        guard inputTest || Permissions.screen else {
            print("未授权调试进程录屏，跳过真实截图测试")
            exit(2)
        }
        let child = Process()
        let input = Pipe()
        let output = Pipe()
        child.executableURL = Bundle.main.executableURL
        child.arguments = ["--fixture-windows"] + (play ? ["--grid"] : inputTest ? ["--page"] : [])
        child.standardInput = input
        child.standardOutput = output
        let original = NSWorkspace.shared.frontmostApplication
        var code: Int32 = 1
        do {
            try child.run()
            let ids = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
                .split(whereSeparator: \.isWhitespace).compactMap { CGWindowID($0) }
            try await Task.sleep(for: .milliseconds(500))
            let targets = Target.windows(includingFixture: child.processIdentifier).filter {
                $0.pid == child.processIdentifier && ids.contains($0.id)
            }
            if inputTest {
                guard let window = targets.first, window.id == ids.first, targets.count == 1 else {
                    throw CaptureProblem.changed
                }
                guard let original, original == NSWorkspace.shared.frontmostApplication,
                    original.processIdentifier != child.processIdentifier
                else { throw ActionError.changed }
                defer {
                    if NSWorkspace.shared.frontmostApplication?.processIdentifier == child.processIdentifier {
                        original.activate()
                    }
                }
                for mode in [RunMode.background, .drive] {
                    if mode == .drive {
                        try input.fileHandleForWriting.write(contentsOf: Data("front\n".utf8))
                        guard output.fileHandleForReading.availableData == Data("ready".utf8),
                            child.isRunning
                        else { throw ActionError.changed }
                        // Bringing this process's own fixture forward is setup, never a production operation.
                        let fixture = AXUIElementCreateApplication(child.processIdentifier)
                        AXUIElementSetAttributeValue(fixture, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                        let deadline = ContinuousClock.now + .seconds(3)
                        while NSWorkspace.shared.frontmostApplication?.processIdentifier != child.processIdentifier
                            || Target.windows(includingFixture: child.processIdentifier).first != window
                        {
                            guard child.isRunning, ContinuousClock.now < deadline else {
                                throw ActionError.question("测试窗口未取得前台焦点，未发送前台操作。")
                            }
                            try await Task.sleep(for: .milliseconds(80))
                        }
                    }
                    try await exerciseButton(in: window, mode: mode)
                    try await Task.sleep(for: .milliseconds(300))
                    try input.fileHandleForWriting.write(contentsOf: Data("read\n".utf8))
                    let page = output.fileHandleForReading.availableData
                    guard page == Data((mode.isBackground ? "2" : "3").utf8),
                        !mode.isBackground || original == NSWorkspace.shared.frontmostApplication
                    else { throw ActionError.noEffect }
                    print(mode.rawValue, "下一页验证通过")
                }
            } else {
                guard ids.count == 2, targets.count == 2,
                    let selected = targets.first(where: { $0.id == ids[0] }),
                    let upper = targets.first(where: { $0.id == ids[1] }),
                    selected.bounds.intersects(upper.bounds),
                    targets.first?.id == upper.id
                else {
                    print("测试窗口未就绪", ids.count, targets.count)
                    throw CaptureProblem.gone
                }
                if play {
                    try await playGrid(selected, input: input, output: output)
                } else {
                    try await checkCapture(selected, input: input)
                }
            }
            code = 0
        } catch {
            print("窗口测试未通过：", error.localizedDescription)
        }
        try? input.fileHandleForWriting.close()
        if child.isRunning { child.waitUntilExit() }
        exit(code)
    }

    /// Only the fixture consumes a direction. No OS mouse/keyboard events are generated.
    private static func playGrid(_ selected: Target, input: Pipe, output: Pipe) async throws {
        let reader = WindowReader(target: selected, mode: .visual)
        let client = try ModelClient(endpoint: Endpoint())
        for turn in 1...7 {
            let frame = try await reader.sample()
            guard let picture = frame.observation.jpeg else { throw CaptureProblem.failed }
            let prompt = Prompt(
                system: """
                    请先读图中的英文。若看到 WON，游戏已结束，必须调用 next_step 返回 wait。
                    只有同时看到 YOU 和 GOAL 时，才可以选择从 YOU 向 GOAL 移动一格的方向。
                    """,
                input: "帮我通关这个游戏。", jpeg: picture, format: .tool)
            let result = try await client.run(prompt)
            let move = try Move.parse(result.text)
            let fresh = try await reader.sample()
            guard picture == fresh.observation.jpeg else { throw CaptureProblem.changed }
            print("第 \(turn) 轮", move.rawValue)
            let command = move == .wait ? "verify" : move.rawValue
            try input.fileHandleForWriting.write(contentsOf: Data("\(command)\n".utf8))
            if move == .wait {
                let verdict = output.fileHandleForReading.availableData
                guard verdict == Data("won".utf8) else { throw ModelError.invalidTool }
                await reader.stop()
                print("测试窗确认到达终点。")
                return
            }
            try await Task.sleep(for: .milliseconds(300))
        }
        throw ModelError.invalidTool
    }

    private static func checkCapture(_ selected: Target, input: Pipe) async throws {
        let visual = WindowReader(target: selected, mode: .visual)
        let shot = try await visual.sample()
        await visual.stop()
        guard let data = shot.observation.jpeg else { throw CaptureProblem.failed }
        let client = try ModelClient(endpoint: Endpoint())
        let response = try await client.run(
            Prompt(
                system: "仅报告图像里的百分比。",
                input: "窗口中显示的进度是多少？", jpeg: data))
        guard response.text.contains("42"), !response.text.contains("88") else { throw ModelError.invalidReply }
        print(String(format: "遮挡窗口图文通过 · 捕获 %.3f s · 推理 %.3f s", shot.readTime, response.total))

        let reader = WindowReader(target: selected, mode: .automatic)
        let base = try await reader.sample()
        guard base.observation.text.contains("42"), !base.observation.text.contains("88") else {
            throw CaptureProblem.empty
        }
        let repeated = try await reader.sample()
        guard !repeated.visualChanged else { throw CaptureProblem.failed }
        print(base.observation.source, "基线与静止复查通过")
        try input.fileHandleForWriting.write(contentsOf: Data("update\n".utf8))
        try await Task.sleep(for: .milliseconds(400))
        let updated = try await reader.sample()
        guard updated.observation.text.contains("75"), !updated.observation.text.contains("88") else {
            throw CaptureProblem.empty
        }
        print(String(format: "实际文字更新识别通过 · %.3f s", updated.readTime))
        let scope = ScopeReader(.window(selected), mode: .follow, reading: .automatic)
        let before = try await scope.sample().observation
        guard before.text.contains("75") else { throw CaptureProblem.empty }
        try input.fileHandleForWriting.write(contentsOf: Data("hide\n".utf8))
        try await Task.sleep(for: .milliseconds(400))
        let hidden = try await scope.sample().observation
        guard hidden.localStatus != nil, hidden.text.isEmpty, hidden.images.isEmpty else {
            throw CaptureProblem.changed
        }
        try input.fileHandleForWriting.write(contentsOf: Data("restore\n".utf8))
        try await Task.sleep(for: .milliseconds(400))
        let restored = try await scope.sample().observation
        guard restored.localStatus == nil, restored.text.contains("81"), !restored.text.contains("75"),
            !restored.text.contains("88"), restored.windowIDs == [selected.id],
            restored.capturedAt > hidden.capturedAt
        else { throw CaptureProblem.changed }
        await scope.stop()
        print("隐藏期间不返回旧内容，恢复后重新读取原窗口通过")
        if Permissions.permitsAX(selected) {
            try input.fileHandleForWriting.write(contentsOf: Data("long-list\n".utf8))
            try await Task.sleep(for: .milliseconds(600))
            let longList = WindowReader(target: selected, mode: .ax)
            let result = try await longList.sample()
            await longList.stop()
            print("长列表 AX 读取", result.nodes, "行，已读到末尾详情", result.observation.text.contains("明细已就绪"))
            guard result.observation.text.contains("明细已就绪"),
                !result.observation.text.contains("滚动区外的文字"), result.observation.images.isEmpty
            else {
                throw CaptureProblem.empty
            }
        }
        try input.fileHandleForWriting.write(contentsOf: Data("close\n".utf8))
        try await Task.sleep(for: .milliseconds(500))
        do {
            _ = try await reader.sample()
            throw CaptureProblem.changed
        } catch CaptureProblem.gone {} catch CaptureProblem.offScreen {}
        await reader.stop()
        print("关闭目标后未自动改读同进程的其他窗口")
    }
}
#endif
