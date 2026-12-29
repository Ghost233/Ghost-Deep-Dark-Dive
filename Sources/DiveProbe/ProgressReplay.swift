import DiveCore
import DiveMac
import Foundation

/// Test-only inputs. The product receives exactly these ordinary AX strings.
enum ProgressReplay {
    // Values and visibility only. Neither window titles nor private task text are part of the fixture.
    static let sequence: [(Double, Int?, Int, Int?, Bool)] = [
        (0.22, 2, 6, 1, true), (9.72, 2, 6, nil, true), (117.91, 2, 5, nil, true),
        (132.80, 2, 5, nil, false), (133.44, 2, 5, nil, true), (144.54, 2, 6, nil, true),
        (198.80, 1, 6, nil, true), (304.69, 1, 5, nil, true), (368.82, 1, 4, nil, true),
        (409.64, nil, 4, nil, true), (457.56, 1, 4, nil, true), (459.11, 2, 4, nil, true),
        (593.99, 1, 4, nil, true),
    ]

    static func labels(_ index: Int) -> [String] {
        let (_, one, three, four, present) = sequence[index]
        func row(_ name: String, _ count: Int?) -> String {
            "进行中 " + (count.map { "\($0) 个子代理运行中 " } ?? "") + name
        }
        return [row("任务甲", one), "进行中 任务乙", row("任务丙", three)] + (present ? [row("任务丁", four)] : [])
    }

    private actor ReplayedRows: SampleSource {
        var index = 0
        func advance(to value: Int) { index = value }
        func stop() {}
        func sample() -> Sample {
            let rows = labels(index).map { "Row " + $0 }
            let current = WindowSnapshot(
                rows.joined(separator: "\n"), at: ProcessInfo.processInfo.systemUptime)
            return Sample(observation: current, window: "合成列表", readTime: 0.01)
        }
    }

    /// The oracle uses the fixture's values directly, not the product's correction rules.
    static func correct(_ text: String, at index: Int) -> Bool {
        let compact = text.filter { !$0.isWhitespace }
        if index == 0 {
            guard compact.contains(/[4四](?:条|项|个)(?:(?:可读|可见|进行中|正在运行)的?)?任务/) else { return false }
            if let total = compact.firstMatch(of: /(?:合计|总计)([0-9]+)个/) { return Int(total.1) == 9 }
            return !compact.contains(/(?:所有|全部)任务均?未显示/)
        }
        if let total = compact.firstMatch(of: /(?:任务共|任务总数(?:为|是)?)([0-9]+)项?/),
            Int(total.1) != labels(index).count
        {
            return false
        }
        let old = sequence[index - 1]
        let new = sequence[index]
        let deltas: [(String, Int?, Int?)] = [
            ("任务甲", old.1, new.1), ("任务丙", old.2, new.2), ("任务丁", old.3, new.3),
        ]
        guard let (name, before, after) = deltas.first(where: { $0.1 != $0.2 }),
            let mention = compact.range(of: name),
            !["任务甲", "任务乙", "任务丙", "任务丁"].contains(where: { $0 != name && compact.contains($0) }),
            !compact.contains(/首次变得可见|归零|降(?:为|到|至)0|(?:其余|其他).{0,12}未显示运行数量/)
        else { return false }
        let clause = compact[mention.upperBound...]
        let numbers = clause.matches(of: /[0-9]+/).compactMap { Int($0.output) }
        var expected = [before, after].compactMap { $0 }
        if let delta = clause.firstMatch(of: /(减少|增加|下降|增长)了?[0-9]+个?[（(]/) {
            guard let before, let after, (delta.1 == "减少" || delta.1 == "下降") == (before > after)
            else { return false }
            expected.insert(abs(after - before), at: 0)
        }
        if !numbers.starts(with: expected) { return false }
        return after != nil || compact.contains(/未显示|不再显示|暂不可见|不再可读/)
    }

    static func finalSummary(_ notices: ArraySlice<Notice>, for id: UUID) -> String? {
        guard let last = notices.last, last.kind == .summary, last.id == id,
            notices.dropLast().allSatisfy({ $0.kind == .streaming && $0.id == id })
        else { return nil }
        return last.body
    }

    /// Keep the real HTTP and publication path. Accelerate the quiet periods between transitions.
    @MainActor static func run(_ client: ModelClient, guarded: Bool) async throws -> Bool {
        let source = ReplayedRows()
        let monitor = Monitor()
        let goal = "帮我盯着执行任务的情况。首次用“共 N 项任务”说明可读任务总数。此后只说哪项任务的子代理数量变了、变化前后的值，以及有无等待我处理的阻塞。只依据当前可读列表，区分任务总数和子代理数。"
        let judge = ModelClient(
            endpoint: client.endpoint,
            settings: DecisionRoute(address: client.endpoint.base.absoluteString).generation)
        var cards = [Notice]()
        monitor.onTurn = { turn in
            print(
                "轮次", turn.number, "原答", turn.answer, "脚本", turn.script, "快筛", turn.screen?.rawValue ?? "-",
                "复核", turn.review?.rawValue ?? "-", turn.outcome.rawValue, turn.reason ?? "")
        }
        monitor.show = { notice in
            if notice.kind != .streaming { print(notice.kind, notice.body) }
            cards.append(notice)
        }
        func route(_ layer: DecisionLayer) -> Reviewer? {
            guard guarded else { return nil }
            return { try await judge.decide($0, api: .chat, layer: layer) }
        }
        monitor.start(
            Mission(goal, feedback: .continuous), source: source, scriptEnabled: guarded,
            screen: route(.screen), review: route(.review),
            infer: { job, update in
                try await client.run(job.observationPrompt(markFindings: guarded), onText: update)
            })
        defer { monitor.stop() }
        // Run every transition even after a wrong answer, without reusing a previous card.
        var failures = [Int]()
        for (n, index) in sequence.indices.filter({ $0 != 3 && $0 != 4 }).enumerated() {
            let start = cards.endIndex
            await source.advance(to: index)
            monitor.refreshSoon()
            let deadline = ContinuousClock.now + .seconds(65)
            while monitor.active, monitor.turns.count <= n, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(40))
            }
            guard monitor.active, monitor.turns.count == n + 1 else {
                print("回放中断或超时，状态序号", index)
                return false
            }
            if let id = monitor.turns.last?.id, let text = finalSummary(cards[start...], for: id),
                correct(text, at: index)
            {
                continue
            }
            print("回放未通过，状态序号", index)
            failures.append(index)
        }
        let checks = monitor.turns.reduce(0) {
            $0 + ($1.durations[.screen] == nil ? 0 : 1) + ($1.durations[.review] == nil ? 0 : 1)
        }
        let delivered = cards.filter { $0.kind == .summary }.count
        let fragments = cards.filter { $0.kind == .streaming }.count
        print(
            "检查完成，主脑", monitor.turns.count, "最终反馈", delivered, "流式片段", fragments, "防护请求", checks, "未通过", failures)
        return failures.isEmpty && delivered == monitor.turns.count && (!guarded || fragments == 0)
    }
}
