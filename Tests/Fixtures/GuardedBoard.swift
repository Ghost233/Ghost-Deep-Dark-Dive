import AppKit
import DiveCore
import DiveMac

// Manual integration test. Only the newly created child can be an input receiver.
// The child accepts OS arrow-key events; the pipe only signals shutdown and returns the final score.
@MainActor
private final class Board: NSWindow {
    let goal: Int
    var player: Int
    private let label = NSTextField(labelWithString: "")
    private let track = NSTextField(labelWithString: "")
    var down = [UInt16]()
    var up = [UInt16]()
    var afterWin = 0

    init(start: Int, goal: Int) {
        self.player = start
        self.goal = goal
        super.init(
            contentRect: NSRect(x: 80, y: 100, width: 480, height: 150),
            styleMask: [.titled], backing: .buffered, defer: false)
        title = "本机方向键测试"
        isReleasedWhenClosed = false
        isRestorable = false
        ignoresMouseEvents = true
        label.font = .systemFont(ofSize: 16)
        label.frame = NSRect(x: 18, y: 30, width: 450, height: 30)
        track.font = .monospacedSystemFont(ofSize: 26, weight: .semibold)
        track.alignment = .center
        track.frame = NSRect(x: 20, y: 72, width: 440, height: 46)
        contentView?.addSubview(track)
        contentView?.addSubview(label)
        drawState()
        orderBack(nil)
        makeKey()
    }

    private func drawState() {
        track.stringValue = (1...5).map { n in n == player ? "●" : n == goal ? "◎" : "□" }.joined(separator: "   ")
        let status = player == goal ? "已到达终点" : "游戏进行中"
        label.stringValue = "从左到右共 5 格。玩家在第 \(player) 格，终点在第 \(goal) 格。\(status)"
        display()
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyUp {
            up.append(event.keyCode)
            return
        }
        guard event.type == .keyDown else { return super.sendEvent(event) }
        down.append(event.keyCode)
        if player == goal {
            afterWin += 1
            return
        }
        if event.keyCode == 123 { player = max(1, player - 1) }
        if event.keyCode == 124 { player = min(5, player + 1) }
        drawState()
    }

    func score() {
        let result = "\(player) \(down.count) \(down == up) \(afterWin)\n"
        FileHandle.standardOutput.write(Data(result.utf8))
    }
}

@main @MainActor
private final class BoardTest: NSObject, NSApplicationDelegate {
    var board: Board?

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = BoardTest()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        if args.count == 4, args[1] == "--fixture", let start = Int(args[2]), let goal = Int(args[3]) {
            board = Board(start: start, goal: goal)
            let owner = self
            Task.detached {
                _ = readLine()
                await owner.finish()
            }
            return
        }
        Task {
            guard Permissions.accessibility, Permissions.inputMonitoring, Permissions.keyboard else {
                print("相关权限不全，未操作")
                exit(2)
            }
            let deny = args.contains("--verify-denial")
            let levels = [(1, 2), (4, 3), (1, 3), (5, 2), (1, 5)]
            let repetitions = args.contains("--matrix") ? 3 : 1
            var wins = 0
            var total = 0
            for trial in 1...repetitions {
                for (index, level) in levels.enumerated() {
                    if (deny || args.contains("--smoke")) && index > 0 { break }
                    print("回合", trial, "关卡", index + 1)
                    do {
                        if try await self.run(start: level.0, goal: level.1, deny: deny) { wins += 1 }
                    } catch {
                        print("未通过", error.localizedDescription)
                        exit(1)
                    }
                    total += 1
                }
            }
            print(deny ? "复核拒绝后暂停且零输入" : "实际抵达并确认", wins, "/", total)
            exit(wins == total ? 0 : 1)
        }
    }

    private func finish() {
        board?.score()
        exit(0)
    }

    private func run(start: Int, goal: Int, deny: Bool) async throws -> Bool {
        let child = Process()
        let input = Pipe()
        let output = Pipe()
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        child.executableURL = Bundle.main.executableURL
        child.arguments = ["--fixture", "\(start)", "\(goal)"]
        child.standardInput = input
        child.standardOutput = output
        try child.run()
        defer {
            if child.isRunning {
                try? input.fileHandleForWriting.close()
                child.waitUntilExit()
            }
        }
        let limit = ContinuousClock.now + .seconds(5)
        var targets = [Target]()
        repeat {
            try await Task.sleep(for: .milliseconds(200))
            targets = Target.windows().filter { $0.pid == child.processIdentifier }
        } while targets.isEmpty && child.isRunning && ContinuousClock.now < limit
        guard targets.count == 1, let window = targets.first, child.isRunning,
            window.pid == child.processIdentifier
        else {
            print("准备阶段未识别出唯一测试窗，窗口数", targets.count)
            throw ActionError.changed
        }
        guard front != window.pid, NSWorkspace.shared.frontmostApplication?.processIdentifier == front else {
            print("准备阶段前台应用已改变，尚未发出动作")
            throw ActionError.changed
        }
        // WindowServer may publish the window before its first AX tree is ready.
        // Confirm this child's initial screen before starting the timed run. Never retry a sent action.
        let probe = WindowReader(target: window, mode: .ax)
        var stableReads = 0
        while child.isRunning, ContinuousClock.now < limit {
            if let page = try? await probe.sample(), page.observation.text.contains("游戏进行中") {
                stableReads += 1
                if stableReads == 2 { break }
            } else {
                stableReads = 0
            }
            try await Task.sleep(for: .milliseconds(180))
        }
        await probe.stop()
        guard stableReads == 2 else { throw CaptureProblem.empty }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == front else {
            print("启动前焦点已改变，尚未发出动作")
            throw ActionError.changed
        }
        let monitor = Monitor()
        defer { monitor.stop() }
        var turns = [TurnRecord]()
        monitor.onTurn = { record in
            turns.append(record)
            print(
                record.number, record.outcome.rawValue, record.script, record.screen?.rawValue ?? "-",
                record.review?.rawValue ?? "-", record.answer)
        }
        monitor.show = { card in print("反馈", card.body) }
        let endpoint = try Endpoint()
        let main = ModelClient(endpoint: endpoint) { [weak monitor] in monitor?.received($0) }
        let model = ModelClient(
            endpoint: endpoint, settings: DecisionRoute(address: endpoint.base.absoluteString).generation
        ) {
            [weak monitor] in monitor?.received($0)
        }
        let task = Mission("帮我通关这个游戏。用左右方向键逐格移动到终点。看到“已到达终点”才确认完成。", feedback: .events, stopText: "已到达终点")
        let started = ProcessInfo.processInfo.systemUptime
        try monitor.startControl(
            task, scope: .window(window), mode: .background, reading: .ax, client: main,
            scriptEnabled: true, screen: { try await model.decide($0, api: .chat, layer: .screen) },
            review: { input in
                if deny { return .insufficient }
                return try await model.decide(input, api: .chat, layer: .review)
            })
        let deadline = ContinuousClock.now + .seconds(65)
        while monitor.active && child.isRunning && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(80))
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier != child.processIdentifier else {
                throw ActionError.changed
            }
        }
        let confirmed = monitor.lastNotice?.body.hasPrefix("已结束") == true
        if deny {
            guard !monitor.active, monitor.session.status == .paused, turns.count == 1,
                turns[0].script == "通过", turns[0].review == .insufficient, turns[0].outcome == .blocked,
                monitor.lastNotice?.kind == .problem, monitor.lastNotice?.body.contains("未发送操作") == true,
                turns[0].result == monitor.lastNotice?.body
            else { throw ActionError.unverified }
        }
        monitor.stop()
        try await Task.sleep(for: .milliseconds(150))
        try input.fileHandleForWriting.close()
        child.waitUntilExit()
        let score = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(whereSeparator: \.isWhitespace).map(String.init)
        print(
            "终局", score, "确认", confirmed, "秒",
            String(format: "%.2f", ProcessInfo.processInfo.systemUptime - started))
        guard child.terminationStatus == 0, score.count == 4, score[2] == "true", score[3] == "0",
            !confirmed || Int(score[0]) == goal
        else { throw ActionError.unverified }
        guard let count = Int(score[1]), count <= turns.count,
            turns.prefix(count).allSatisfy({
                $0.outcome == .sent && $0.script == "通过" && $0.screen != nil && $0.review == .supported
            })
        else { throw ActionError.denied }
        if deny { return count == 0 && Int(score[0]) == start && !confirmed }
        return confirmed && Int(score[0]) == goal && turns.last?.review == .supported && count == abs(goal - start)
    }
}
