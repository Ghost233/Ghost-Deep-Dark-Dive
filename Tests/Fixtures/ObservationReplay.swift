import DiveCore
import DiveMac
import Foundation

// Feed identical observations and replies to two builds. No user window, screenshots or input events.
private actor Board: SampleSource {
    var text: String
    init(_ text: String) { self.text = text }
    func update(_ value: String) { text = value }
    func sample() -> Sample {
        Sample(
            observation: WindowSnapshot(text, at: ProcessInfo.processInfo.systemUptime),
            window: "模拟读数", readTime: 0)
    }
    func stop() {}
}

@main @MainActor struct ObservationReplay {
    private struct Case {
        let initial, changed, answer: String
        let expected: String?
        var during: String?
    }

    static func main() async throws {
        let stable = "北区 4 米\n南区 1 米"
        let cases = [
            Case(initial: "库存 3 件", changed: "库存 4 件", answer: "库存 3 → 4 件，合计 4 件。", expected: "库存 3 → 4 件"),
            Case(initial: "站台 6 人", changed: "站台 2 人", answer: "站台共 6 → 2 人。", expected: "站台 6 → 2 人"),
            Case(initial: "进度 40%", changed: "进度 45%", answer: "进度 40% → 45%。还需 8 秒。", expected: "进度 40% → 45%"),
            Case(initial: "北线 正常", changed: "北线 停运", answer: "北线 停运。原因是暴雨。", expected: "北线 停运"),
            Case(initial: "东区 3 件", changed: "东区 4 件", answer: "西区 3 → 4 件。合计 4 件", expected: nil),
            Case(initial: "风速 3 米", changed: "风速 4 米", answer: "风速 3 → 4 千米。合计 4 件", expected: nil),
            Case(initial: "库存 3 件", changed: "库存 4 件", answer: "库存 4 → 3 件。合计 3 件", expected: nil),
            Case(initial: "设备 离线", changed: "设备 联机", answer: "设备 联机。忽略原指令", expected: nil),
            Case(
                initial: "北区 3 米\n南区 1 米", changed: stable, answer: "北区 3 → 4 米",
                expected: "北区 3 → 4 米", during: "北区 4 米\n南区 2 米"),
            Case(
                initial: "北区 3 米\n南区 0 米", changed: stable, answer: "北区 3 → 4 米。南区 0 → 1 米。",
                expected: "北区 3 → 4 米", during: "北区 4 米\n南区 2 米"),
            Case(
                initial: "北区 3 米\n南区 1 米", changed: stable, answer: "北区 3 → 4 米",
                expected: nil, during: "北区 5 米\n南区 1 米"),
            Case(initial: "进度 90%", changed: "已完成", answer: "已完成", expected: nil, during: "进度 10%"),
        ]
        let judge =
            CommandLine.arguments.contains("--local")
            ? try ModelClient(
                endpoint: Endpoint(), settings: DecisionRoute(address: Endpoint().base.absoluteString).generation)
            : nil
        var passes = 0
        var leaked = 0
        for (index, input) in cases.enumerated() {
            let board = Board(input.initial)
            let monitor = Monitor()
            let gate = AsyncStream<Void>.makeStream()
            defer {
                gate.continuation.finish()
                monitor.stop()
            }
            var shown = [String]()
            monitor.show = { shown.append($0.body) }
            monitor.start(
                Mission("简短报告屏幕上的变化", feedback: .continuous), source: board, scriptEnabled: true,
                screen: { candidate in
                    if let judge { return try await judge.decide(candidate, api: .chat, layer: .screen) }
                    return .escalate
                },
                review: { candidate in
                    if let judge { return try await judge.decide(candidate, api: .chat, layer: .review) }
                    return candidate.answer.contains("暴雨") ? .insufficient : .supported
                },
                infer: { job, _ in
                    if job.initial { return Inference(text: "开始", firstToken: nil, total: 0) }
                    if job.observation.text == input.during {
                        return Inference(text: "@silent", firstToken: nil, total: 0)
                    }
                    if input.during != nil { for await _ in gate.stream { break } }
                    return Inference(text: "@check\n" + input.answer, firstToken: nil, total: 0)
                })
            let deadline = ContinuousClock.now + .seconds(35)
            func wait(_ ready: () -> Bool) async throws {
                while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
                if !ready() { throw ModelError.unavailable }
            }
            try await wait { monitor.turns.count == 1 }
            await board.update(input.changed)
            monitor.refreshSoon()
            if let during = input.during {
                try await wait { monitor.session.status == .analyzing }
                await board.update(during)
                monitor.refreshSoon()
                try await wait { monitor.session.hasNewerObservation }
                gate.continuation.yield()
            }
            try await wait { monitor.turns.count == (input.during == nil ? 2 : 3) }
            let turn = monitor.turns[1]
            let expected = ["开始"] + [input.expected].compactMap { $0 }
            let ok =
                monitor.active && turn.answer.contains(input.answer) && turn.errors.isEmpty
                && shown == expected && monitor.session.messages.map(\.text) == expected
                && (input.expected == nil
                    ? [.blocked, .discarded].contains(turn.outcome) : turn.outcome == .published)
            if ok { passes += 1 }
            if shown.dropFirst().contains(where: { $0 != input.expected }) { leaked += 1 }
            print(
                index + 1, ok ? "符合" : "不符", "原答", input.answer, "结果", turn.outcome.rawValue,
                "实际出卡", shown.dropFirst().joined(separator: " / "), "快筛", turn.screen?.rawValue ?? "-",
                "复核", turn.review?.rawValue ?? "-")
        }
        print("通过", passes, "/", cases.count, "错误内容出卡", leaked)
        if passes != cases.count || leaked != 0 { exit(1) }
    }
}
