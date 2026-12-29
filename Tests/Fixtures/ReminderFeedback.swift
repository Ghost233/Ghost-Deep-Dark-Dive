import DiveCore
import DiveMac
import Foundation

/// Replays synthetic rows in memory. No target, accessibility permission or screen capture is needed.
private actor ListSource: SampleSource {
    var text: String
    init(_ text: String) { self.text = text }
    func change(_ next: String) { text = next }
    func sample() -> Sample {
        Sample(
            observation: WindowSnapshot(text, at: ProcessInfo.processInfo.systemUptime), window: "列表样本",
            readTime: 0)
    }
    func stop() {}
}

@main @MainActor struct ReminderFeedback {
    private struct Case {
        let name: String
        let instruction: String
        let first: [String]
        let next: [String]
        let required: [String]
        var returns = false

        func matches(_ text: String) -> Bool {
            guard required.allSatisfy({ text.contains($0) }) else { return false }
            if next == first + ["连接已刷新"] {
                let exact = text.trimmingCharacters(in: .whitespacesAndNewlines).replacing(/[。.]+$/, with: "")
                return exact == "连接已刷新" || text.contains(/新增|追加|重复|又出现|再次|再度|多了一条/)
            }
            if returns {
                if first.contains("Row 西岸 航线") {
                    return text.contains(/重新|又能|恢复|再度|再次|现在可见|当前可见|现在能|又可见/)
                }
                return text.contains(/未见|不可见|消失|不再|未显示|看不到|未再|没看到/)
            }
            return true
        }
    }

    private static var cases: [Case] {
        let a = "Row 同轴探头 3 度"
        let b = "Row 同轴探头 5 度"
        let c = "Row 设备 等待"
        let d = "Row 设备 运行"
        let x = "Row 水箱 低位"
        let y = "Row 水箱 高位"
        let end = "Button 返回"
        let pair = [c, d, end]
        let more = [c, d, d, end]
        let queue = [c, c, d, end]
        let west = "Row 西岸 航线"
        let goal = "留意列表中间短暂出现或暂时消失过的行，告诉我名称和现在是否还能看到。"
        return [
            Case(
                name: "同名读数", instruction: "关注传感器的温度变化。不能判断是哪台设备时就不提醒。", first: [a, a, b, end],
                next: [a, b, b, end], required: []),
            Case(name: "少一行", instruction: "关注设备运行状态，出现实质变化才说。", first: more, next: pair, required: []),
            Case(name: "多一行", instruction: "关注设备运行状态，出现实质变化才说。", first: pair, next: more, required: []),
            Case(
                name: "可见行数", instruction: "关注显示设备运行的行数，有变化就告诉我。", first: pair, next: more, required: ["1", "2"]),
            Case(
                name: "水位状态", instruction: "有实质水位变化再告诉我，不清楚时不用提醒。", first: [x, y, y, end], next: [x, y, end],
                required: []),
            Case(
                name: "显示次数", instruction: "帮我看一下高位这一行显示的次数，变化时告诉我前后的次数。", first: [x, y, end],
                next: [x, y, y, end], required: ["1", "2"]),
            Case(name: "其他主题", instruction: "有新的紧急告警时告诉我。", first: queue, next: pair, required: []),
            Case(name: "重复项减少", instruction: "统计等待这一行的可见行数变化。", first: queue, next: pair, required: ["2", "1"]),
            Case(
                name: "温度变化", instruction: "关注传感器温度，数值变化时告诉我。", first: [a, end], next: [b, end],
                required: ["3", "5"]),
            Case(
                name: "再次追加", instruction: "观察日志，同一条消息再次出现也要告诉我。", first: ["采集记录", "连接已刷新"],
                next: ["采集记录", "连接已刷新", "连接已刷新"], required: ["连接已刷新"]),
            Case(
                name: "短暂出现", instruction: goal, first: [x, end], next: [x, west, end], required: ["西岸"],
                returns: true),
            Case(
                name: "暂时消失", instruction: goal, first: [x, west, end], next: [x, end], required: ["西岸"],
                returns: true),
            Case(
                name: "无晚点证据", instruction: "关注列车是否晚点。有明确晚点才报告。", first: [x, west, end], next: [x, end],
                required: [], returns: true),
        ]
    }

    static func main() async throws {
        let args = CommandLine.arguments.dropFirst()
        guard args.first == "--local", args.count == 1 || args.count == 3 else {
            for example in cases {
                print(
                    example.name, example.instruction, example.first, "→", example.next,
                    example.returns ? "→ 恢复原状" : "", example.required.isEmpty ? "不出卡" : "应包含 \(example.required)")
            }
            print("使用 --local [本机地址 模型名] 调用本机模型。无参数只列出样本。")
            if !args.isEmpty { exit(2) }
            return
        }
        let endpoint = try args.count == 1 ? Endpoint() : Endpoint(args[2], model: args[3])
        let main = ModelClient(endpoint: endpoint)
        let judge = ModelClient(
            endpoint: endpoint, settings: DecisionRoute(address: endpoint.base.absoluteString).generation)
        var failed = [String]()
        for example in cases {
            let before = example.first.joined(separator: "\n")
            let during = example.next.joined(separator: "\n")
            let source = ListSource(before)
            let m = Monitor()
            let held = AsyncStream<Void>.makeStream()
            defer {
                held.continuation.finish()
                m.stop()
            }
            m.start(
                Mission(example.instruction, feedback: .continuous), source: source, scriptEnabled: true,
                screen: { try await judge.decide($0, api: .chat, layer: .screen) },
                review: { try await judge.decide($0, api: .chat, layer: .review) },
                infer: { job, update in
                    if job.initial { return Inference(text: "开始", firstToken: nil, total: 0) }
                    if example.returns, job.observation.text == during {
                        for await _ in held.stream { break }
                        return Inference(text: "@check\n过时样本", firstToken: nil, total: 0)
                    }
                    return try await main.run(job.observationPrompt(markFindings: true), onText: update)
                })
            func waitFor(_ ready: () -> Bool) async throws {
                let deadline = ContinuousClock.now + .seconds(150)
                while !ready() && m.active && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(50))
                }
                guard m.active && ready() else { throw ModelError.invalidReply }
            }
            try await waitFor { m.turns.count == 1 }
            await source.change(during)
            m.refreshSoon()
            if example.returns {
                try await waitFor { m.session.status == .analyzing }
                await source.change(before)
                m.refreshSoon()
                try await waitFor { m.session.hasNewerObservation }
                held.continuation.yield()
            }
            try await waitFor { m.turns.count >= (example.returns ? 3 : 2) }
            let t = m.turns[example.returns ? 2 : 1]
            let ok =
                example.required.isEmpty
                ? t.outcome == .silent || t.outcome == .blocked
                : t.outcome == .published && example.matches(t.result)
            let passed = ok && (!example.returns || m.turns[1].outcome == .discarded)
            print(
                example.name, passed ? "符合" : "需核对", t.outcome.rawValue, "原答", t.answer, "脚本", t.script,
                "快筛", t.screen?.rawValue ?? "-", "复核", t.review?.rawValue ?? "-", "最终", t.result)
            if !passed { failed.append(example.name) }
        }
        print("样本", cases.count, "需核对", failed)
        if !failed.isEmpty { exit(1) }
    }
}
