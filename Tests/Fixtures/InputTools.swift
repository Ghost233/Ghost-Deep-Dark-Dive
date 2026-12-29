// Manual smoke test on an isolated AppKit child. The test owns the target, accepts only tagged
// events, and intercepts Cmd+C/X/V on a private pasteboard so the user's clipboard is untouched.
import AppKit

@testable import DiveCore
@testable import DiveMac

@MainActor final class Pad: NSObject {
    let panel = NSPanel(
        contentRect: NSRect(x: 47, y: 186, width: 525, height: 250), styleMask: [.titled], backing: .buffered,
        defer: false)
    let first = NSTextView(frame: NSRect(x: 18, y: 151, width: 480, height: 65))
    let second = NSTextView(frame: NSRect(x: 18, y: 79, width: 480, height: 65))
    let log = NSTextField(labelWithString: "Ready")
    let board = NSPasteboard.withUniqueName()
    var token: Any?
    var undoClicks = 0
    @objc func tapped(_ sender: Any) {
        undoClicks += 1
        log.stringValue = "Clicked \(undoClicks)"
    }
    func show() {
        panel.ignoresMouseEvents = true
        panel.title = "临时测试 · 收件框"
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = false
        panel.level = .normal
        let button = NSButton(title: "绘制海浪", target: self, action: #selector(tapped(_:)))
        button.frame = NSRect(x: 10, y: 10, width: 140, height: 40)
        panel.contentView?.addSubview(button)
        log.frame = NSRect(x: 160, y: 12, width: 355, height: 40)
        panel.contentView?.addSubview(log)
        first.setAccessibilityLabel("第一栏")
        second.setAccessibilityLabel("第二栏")
        for view in [first, second] {
            view.isRichText = false
            view.font = .systemFont(ofSize: 15)
            panel.contentView?.addSubview(view)
        }
        panel.orderBack(nil)
        panel.makeFirstResponder(first)
        panel.display()
        token = NSEvent.addLocalMonitorForEvents(matching: [
            .keyDown, .keyUp, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .scrollWheel,
        ]) { [self] event in
            guard event.cgEvent?.getIntegerValueField(.eventSourceUserData) == NativeInput.eventTag else {
                return nil
            }
            switch event.type {
            case .keyDown:
                if event.modifierFlags.contains(.command) {
                    guard let text = panel.firstResponder as? NSTextView else { return nil }
                    let command = event.charactersIgnoringModifiers?.lowercased()
                    if command == "c" || command == "x" {
                        let copied = text.writeSelection(to: board, types: text.writablePasteboardTypes)
                        guard copied && board.string(forType: .string) == "蓝鲸与海风 🌊" else {
                            log.stringValue =
                                "failed copy \(copied) \(text.selectedRange()) \(board.string(forType:.string)?.count ?? -1)"
                            return nil
                        }
                        if command == "x" { text.delete(nil) }
                        log.stringValue = command == "x" ? "cut OK" : "copy OK"
                    }
                    if command == "v" {
                        let ok = text.readSelection(from: board)
                        log.stringValue = ok ? "paste OK" : "failed to paste"
                    }
                    return nil
                }
                if event.keyCode == 124 {
                    log.stringValue = "right down"
                    return nil
                }
            case .keyUp:
                if event.keyCode == 124 {
                    log.stringValue = "right released"
                    return nil
                }
            case .leftMouseDown:
                log.stringValue = "pointer down"
                return nil
            case .leftMouseUp:
                log.stringValue = "pointer up"
                return nil
            case .scrollWheel:
                log.stringValue = "scrolled"
                return nil
            case .leftMouseDragged:
                log.stringValue = "dragging"
                return nil
            default: break
            }
            return event
        }
        FileHandle.standardOutput.write(Data("READY".utf8))
        Task.detached {
            _ = readLine()
            await MainActor.run { self.board.releaseGlobally() }
            exit(0)
        }
    }
}

@main @MainActor struct Test {
    static let pad = Pad()
    static func main() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        if CommandLine.arguments.contains("--pad") {
            pad.show()
            app.run()
            return
        }
        var failed = false
        let before = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--pad"]
        let input = Pipe()
        let pipe = Pipe()
        child.standardInput = input
        child.standardOutput = pipe
        try child.run()
        defer {
            try? input.fileHandleForWriting.close()
            child.waitUntilExit()
        }
        guard pipe.fileHandleForReading.availableData == Data("READY".utf8) else { throw ActionError.changed }
        try await Task.sleep(for: .milliseconds(700))
        guard
            let target = Target.windows(includingFixture: child.processIdentifier).first(where: {
                $0.pid == child.processIdentifier
            }), target.pid == child.processIdentifier
        else { throw ActionError.changed }
        let engine = NativeInput()
        do {
            let view = try await engine.inspect(target)
            guard before == NSWorkspace.shared.frontmostApplication?.processIdentifier else {
                throw ActionError.interrupted
            }
            try ControlGate.validate(target, mode: .background)
            let fields = view.items.filter(\.input).sorted { $0.bounds.minY < $1.bounds.minY }
            guard fields.count == 2, let button = view.items.first(where: { $0.label.contains("绘制海浪") }) else {
                throw ActionError.unsupported
            }
            func expect(_ value: Bool, _ msg: String) {
                print(msg, value)
                failed = failed || !value
            }
            func run(_ call: MacCall) async throws -> ControlView {
                guard child.isRunning && target.pid == child.processIdentifier else { throw ActionError.changed }
                let result = try await engine.perform(call, target: target, mode: .background, board: nil)
                print(result.message.prefix(75))
                try await Task.sleep(for: .milliseconds(200))
                return try await engine.inspect(target)
            }
            if CommandLine.arguments.contains("--agent") {
                let monitor = Monitor(keepTurnsAfterStop: true)
                let endpoint = try Endpoint()
                let client = ModelClient(endpoint: endpoint) { [weak monitor] in monitor?.received($0) }
                let goal = "在第一栏输入「明月照松间」，然后点击绘制海浪。不要提交其他东西。核对结果，汇报本轮。"
                let plan = try await client.plan(goal, applications: nil, control: true)
                print("plan", plan.route.mode, plan.interaction, "stop", plan.mission(goal).stopText)
                guard plan.controls && plan.interaction == .control else { throw ActionError.denied }
                var settings = ModelSettings()
                settings.maxTokens = 128
                let judge = ModelClient(endpoint: endpoint, settings: settings) { [weak monitor] in
                    monitor?.received($0)
                }
                let screen: Reviewer = { try await judge.decide($0, api: .chat, layer: .screen) }
                let review: Reviewer = { input in
                    if input.kind == .action
                        && !["type_text ", "press_button ", "focus_element "].contains(
                            where: input.answer.hasPrefix)
                    {
                        throw ActionError.denied
                    }
                    return try await judge.decide(input, api: .chat, layer: .review)
                }
                monitor.onTurn = {
                    print(
                        $0.answer.prefix(116), $0.outcome.rawValue, $0.script, $0.screen?.rawValue ?? "-",
                        $0.review?.rawValue ?? "-", $0.result.prefix(95))
                }
                try monitor.startControl(
                    plan.mission(goal), scope: .window(target), mode: .background, reading: .ax, client: client,
                    scriptEnabled: true, screen: screen, review: review, interaction: plan.interaction)
                let start = Date()
                while monitor.active && monitor.confirmation == nil && monitor.session.messages.isEmpty
                    && -start.timeIntervalSinceNow < 65
                { try await Task.sleep(for: .milliseconds(150)) }
                let confirmed = monitor.turns.contains { $0.outcome == .published }
                monitor.stop()
                await monitor.finishCancelledRequest()
                let last = try await engine.inspect(target)
                expect(
                    last.text.components(separatedBy: "明月照松间").count == 2 && last.text.contains("Clicked 1"),
                    "wrote once, clicked once")
                expect(confirmed, "reported checked result")
            } else {
                try await engine.send(
                    .init(kind: .press, target: button.id, reason: "验证"), to: target, mode: .background)
                try await Task.sleep(for: .milliseconds(280))
                var v = try await engine.inspect(target)
                expect(v.text.contains("Clicked 1"), "AX activated arbitrary button")
                v = try await run(.init(.focus, .object(["id": .string(fields[0].id)])))
                let text = "蓝鲸与海风 🌊"
                v = try await run(.init(.type, .object(["id": "focused", "text": .string(text)])))
                expect(v.text.contains(text), "AX input")
                v = try await run(.init(.clipboard, .object(["operation": "select_all"])))
                v = try await run(.init(.clipboard, .object(["operation": "copy"])))
                expect(v.text.contains("copy OK"), "copy shortcut to private board")
                v = try await run(.init(.clipboard, .object(["operation": "cut"])))
                expect(v.text.contains("cut OK") && !v.text.contains(text), "cut shortcut to private board")
                v = try await run(.init(.focus, .object(["id": .string(fields[1].id)])))
                v = try await run(.init(.clipboard, .object(["operation": "paste"])))
                expect(v.text.contains("paste OK") && v.text.contains(text), "paste shortcut from private board")
                v = try await run(.init(.holdKey, .object(["key": "right"])))
                expect(v.text.contains("right down"), "key down")
                await engine.releaseAll()
                try await Task.sleep(for: .milliseconds(220))
                v = try await engine.inspect(target)
                expect(v.text.contains("right released"), "abort released key")
                v = try await run(.init(.click, .object(["x": 290, "y": 220, "count": 2, "button": "left"])))
                expect(v.text.contains("pointer up"), "double click delivered")
                v = try await run(.init(.holdMouse, .object(["x": 290, "y": 220, "button": "left"])))
                expect(v.text.contains("pointer down"), "mouse down")
                v = try await run(.init(.move, .object(["x": 330, "y": 221])))
                expect(v.text.contains("dragging"), "dragged")
                v = try await run(.init(.releaseMouse, .object([:])))
                expect(v.text.contains("pointer up"), "mouse up")
                v = try await run(.init(.scroll, .object(["x": 360, "y": 222, "dx": 100, "dy": 160])))
                expect(v.text.contains("scrolled"), "scrolled")
                let png = try await WindowReader(target: target, mode: .visual).region(
                    CGRect(x: 10, y: 25, width: 220, height: 94), lossless: true)
                expect(png.starts(with: [137, 80, 78, 71]), "region image")
            }
            expect(before == NSWorkspace.shared.frontmostApplication?.processIdentifier, "same front")
        } catch {
            print("FAILED", error, error.localizedDescription)
            failed = true
        }
        await engine.releaseAll()
        if failed {
            try? input.fileHandleForWriting.close()
            child.waitUntilExit()
            exit(2)
        }
    }
}
