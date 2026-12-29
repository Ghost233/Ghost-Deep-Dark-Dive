import Foundation
import Testing

@testable import DiveCore
@testable import DiveMac

@Suite("连续观察的调度与证据", .serialized)
struct EngineContinuityTests {
    @Test("背景不断重绘时，已经单独取到且一直成立的正文变化不应整轮失效")
    func unrelatedRewrite() throws {
        var s = Session()
        s.start(Mission("持续汇报变化", feedback: .continuous), at: 0)
        s.observe(WindowSnapshot("Row 东门 开放\nRow 序列 A", at: 0))
        let initial = s.next(at: 0)
        s.complete(try #require(initial), reply: "观察开始", at: 0.1)
        s.observe(WindowSnapshot("Row 东门 关闭\nRow 序列 A", at: 1))
        let job = s.next(at: 1)
        let change = try #require(job)
        #expect(!change.evidence.contains("序列 A"))
        s.observe(WindowSnapshot("Row 东门 关闭\nRow 序列 B", at: 1.2))
        s.complete(change, reply: "东门已从开放切换为关闭。", at: 2)
        #expect(s.messages.last?.text == "东门已从开放切换为关闭。")
        let latest = s.next(at: 3)
        #expect(latest?.evidence.contains("序列 B") == true)
        #expect(latest?.evidence.contains("东门 开放") == false)
    }

    @Test("模型忙时出现又回落的读数，不能在下一次判断前消失")
    func missedPeak() throws {
        var s = Session()
        s.start(Mission("持续关注温度，记录中途的读数变化", feedback: .continuous), at: 0)
        s.observe(WindowSnapshot("温度 20 度", at: 0))
        let initial = s.next(at: 0)
        s.complete(try #require(initial), reply: "温度 20 度", at: 0.1)
        s.observe(WindowSnapshot("温度 21 度", at: 1))
        let job = s.next(at: 1)
        s.observe(WindowSnapshot("温度 34 度", at: 2))
        s.observe(WindowSnapshot("温度 22 度", at: 3))
        s.discard(try #require(job))
        let retry = s.next(at: 5)
        let current = try #require(retry)
        #expect(current.observation.text == "温度 22 度")
        #expect(current.evidence.contains("34"))
        #expect(current.reviewEvidence.contains("34"))
    }

    @Test("一个持续变化的读数不能令全部推理无限失效，哪怕每次判断都比画面慢")
    func neverStill() throws {
        var s = Session()
        s.start(Mission("关注每次采集的变化", feedback: .continuous), at: 0)
        s.observe(WindowSnapshot("流量 0 升", at: 0))
        let p = s.next(at: 0)
        s.complete(try #require(p), reply: "开始", at: 0.1)
        var pending: (Analysis, Int)?
        for i in 1...16 {
            let time = Double(i)
            s.observe(WindowSnapshot("流量 \(i) 升", at: time))
            if let (job, start) = pending, i - start >= 3 {
                if s.isCurrent(job) {
                    s.complete(job, reply: job.observation.text, at: time, review: .supported)
                } else {
                    s.discard(job)
                }
                pending = nil
            }
            if let job = s.next(at: time) { pending = (job, i) }
        }
        #expect(s.messages.count > 1)
    }
}

extension EngineContinuityTests {
    @Test("同一条变化的依据在判断期间变过、换源、重名或被遮蔽，不能复用原答")
    func unrelatedControls() throws {
        var base = Session()
        base.start(Mission("报告变化", feedback: .continuous), at: 0)
        base.observe(WindowSnapshot("Row 东门 开放\nRow 序列 A", at: 0))
        let seed = base.next(at: 0)
        base.complete(try #require(seed), reply: "开始", at: 0.1)
        let text = "Row 东门 关闭\nRow 序列 A"
        base.observe(WindowSnapshot(text, at: 1))
        let start = base.next(at: 1)
        let job = try #require(start)
        let answer = "东门已从开放切换为关闭。"
        for update in [
            WindowSnapshot("Row 东门 停用\nRow 序列 B", at: 2),
            WindowSnapshot("Row 东门 关闭\nRow 东门 开放", at: 2),
            WindowSnapshot(text, at: 2, source: "OCR"),
            WindowSnapshot(text, at: 2, coverage: "只能读取部分"),
            WindowSnapshot(text, at: 2, windowIDs: [72]),
        ] {
            var s = base
            s.observe(update)
            s.observe(WindowSnapshot(text, at: 2.2))
            s.complete(job, reply: answer, at: 3)
            #expect(s.messages.map(\.text) == ["开始"])
        }
        for unsafe in [
            "西门已关闭。", "东门已完成。", "东门关闭，因为故障。", "@check\n东门关闭。", "西门从开放变为关闭而东门未变。", "东门没有从开放切换为关闭。",
            "东门从开放变成关闭后又恢复了。",
        ] {
            var s = base
            s.observe(WindowSnapshot("Row 东门 关闭\nRow 序列 B", at: 2))
            s.complete(job, reply: unsafe, at: 3)
            #expect(s.messages.map(\.text) == ["开始"])
        }
    }
}

extension EngineContinuityTests {
    @Test("记录取样中的升降转折，后续不重放，隐藏范围、当前限定和时间标记不进入读数")
    func peakContext() throws {
        for latestOnly in [false, true] {
            var s = Session()
            s.start(Mission("记录变化", feedback: .continuous, attention: latestOnly ? [.currentOnly] : []), at: 0)
            func input(_ t: Int, _ n: Int) -> WindowSnapshot {
                WindowSnapshot("Row 水位 \(n) 米 · \(t)秒", at: Double(t))
            }
            s.observe(input(0, 12))
            let a = s.next(at: 0)
            s.complete(try #require(a), reply: "开始", at: 0.1)
            s.observe(input(1, 13))
            let busy = s.next(at: 1)
            s.observe(input(2, 29))
            s.observe(input(3, -3))
            s.observe(input(4, 14))
            s.discard(try #require(busy))
            let candidate = s.next(at: 8)
            let job = try #require(candidate)
            if latestOnly {
                #expect(!job.evidence.contains("29") && !job.evidence.contains("-3"))
            } else {
                #expect(job.evidence.contains("29 米") && job.evidence.contains("-3 米"))
                #expect(job.evidence.contains("此前") && !job.evidence.contains("2秒"))
            }
            s.complete(job, reply: "水位 14 米", at: 8.1)
            s.observe(input(9, 15))
            let later = s.next(at: 10)
            #expect(later?.evidence.contains("29 米") == false)
        }
    }

    @Test("忙时读数换对象或读取范围时不交叉拼接，不从模型旧答中恢复原始取样")
    func readingBoundary() throws {
        for boundary in ["scope", "other", "steady", "same"] {
            var s = Session()
            s.start(Mission("报告读数", feedback: .continuous), at: 0)
            s.observe(WindowSnapshot("东区 9 米", at: 0))
            let base = s.next(at: 0)
            s.complete(try #require(base), reply: "已知 50 米", at: 0.2)
            s.observe(WindowSnapshot("东区 10 米", at: 1))
            let first = s.next(at: 1)
            s.observe(WindowSnapshot(boundary == "other" ? "西区 17 米" : "东区 17 米", at: 2))
            let value = boundary == "steady" ? 20 : 11
            s.observe(WindowSnapshot("东区 \(value) 米", at: 3, coverage: boundary == "scope" ? "部分" : ""))
            s.discard(try #require(first))
            let pending = s.next(at: 5)
            let job = try #require(pending)
            #expect(job.evidence.contains("17 米") == (boundary == "same"))
            #expect(!job.evidence.contains("50 米"))
        }
    }

    @Test("较久前已发布的普通进展在长会话追问仍有少量代表记录，自动判断只引用本轮证据")
    func checkpoints() throws {
        var s = Session()
        let goal = "关注状态"
        s.start(Mission(goal, feedback: .continuous), at: 0)
        for i in 0...95 {
            let t = Double(i * 30)
            s.observe(WindowSnapshot("样本 \(i)", at: t))
            let p = s.next(at: t)
            let job = try #require(p)
            #expect(!job.evidence.contains("已记录"))
            s.complete(job, reply: i == 31 ? nil : "已记录第 \(i) 段", at: t + 1)
        }
        s.pause()  // A follow-up suspends observation while the model interprets the new request.
        s.observe(WindowSnapshot("暂停期间", at: 2950))
        #expect(s.next(at: 2950) == nil)
        s.revise(Mission(goal + "\n回顾此前进展", feedback: .continuous), at: 3000)
        s.observe(WindowSnapshot("实时样本", at: 3001))
        let p = s.next(at: 3001)
        let recalled = try #require(p)
        let history = try #require(recalled.followUpHistory)
        #expect(history.contains("第 0 段") && history.contains("第 95 段"))
        #expect((15...73).contains { history.contains("第 \($0) 段") })
        #expect(!history.contains("第 31 段"))
        #expect(!recalled.reviewEvidence.contains("已记录") && history.count < 2600)
    }
}

extension EngineContinuityTests {
    private func behind(_ attention: Set<Mission.Attention> = []) throws -> (Session, Analysis) {
        var s = Session()
        s.start(Mission("关注变化", feedback: .continuous, attention: attention), at: 0)
        s.observe(WindowSnapshot("Row 负载 0%", at: 0, windowIDs: [8]))
        let p = s.next(at: 0)
        s.complete(try #require(p), reply: "初始反馈", at: 0.1)
        for n in 1...3 {
            let t = Double(n * 3)
            s.observe(WindowSnapshot("Row 负载 \(n)%", at: t, windowIDs: [8]))
            let pending = s.next(at: t + 0.8)
            let job = try #require(pending)
            if n == 3 { return (s, job) }
            s.observe(WindowSnapshot("Row 负载 \(n+5)%", at: t + 1, windowIDs: [8]))
            #expect(!s.isCurrent(job))
            s.discard(job)
        }
        throw ModelError.invalidReply
    }

    @Test("连续失效后下一轮只针对已取样时段，后续改写不妨碍回顾，恢复静止后按最新状态收尾")
    func boundedWindow() throws {
        let (base, job) = try behind()
        var s = base
        #expect(job.evidence.contains("截至取样") && job.reviewEvidence.contains("截至取样"))
        #expect(job.observationPrompt(markFindings: true).system.contains("过去"))
        s.observe(WindowSnapshot("Row 负载 8%", at: 10, windowIDs: [8]))
        s.stream(job, text: "旧的部分文字")
        #expect(s.partial.isEmpty && s.isCurrent(job))
        s.complete(job, reply: "负载升至 3%", at: 11)
        #expect(s.messages.last?.text.hasPrefix("取样回顾") == true)
        #expect(s.messages.last?.capturedAt == 9)
        let next = s.next(at: 12)
        let latest = try #require(next)
        #expect(latest.observation.text == "Row 负载 8%" && latest.previousText == "Row 负载 3%")
        #expect(!latest.evidence.contains("截至取样"))
        s.complete(latest, reply: "负载 8%", at: 13)
        #expect(s.next(at: 60) == nil && s.messages.last?.text == "负载 8%")
    }

    @Test("取样回顾不能延续到新窗口或丢失权限之后，也不能用来宣布当前完成或要求操作")
    func batchSafety() throws {
        let (base, job) = try behind()
        let latest = WindowSnapshot("Row 负载 8%", at: 12, windowIDs: [8])
        for message in ["已经完成", "请立即处理", "需要人工确认"] {
            var s = base
            s.observe(latest)
            s.complete(job, reply: message, at: 13, review: .supported)
            #expect(s.messages.map(\.text) == ["初始反馈"])
        }
        for event in ["scope", "window", "source", "lock", "reset", "pause", "unreadable", "revise"] {
            var s = base
            switch event {
            case "scope": s.observe(WindowSnapshot("范围", at: 10, coverage: "变少", windowIDs: [8]))
            case "window": s.observe(WindowSnapshot("另一个窗口", at: 10, windowIDs: [9]))
            case "source": s.observe(WindowSnapshot("切换来源", at: 10, source: "OCR", windowIDs: [8]))
            case "lock": s.observe(WindowSnapshot("", at: 10, localStatus: "不可用", windowIDs: [8]))
            case "reset": s.stop()
            case "pause": s.pause()
            case "unreadable": s.unavailable("撤权")
            default: s.revise(Mission("改问题", feedback: .continuous), at: 11)
            }
            s.observe(latest)
            #expect(!s.isCurrent(job))
            s.complete(job, reply: "负载升至 3%", at: 12)
            #expect(!s.messages.contains { $0.text.contains("3%") })
        }
        for flag in [Mission.Attention.currentOnly, .visual, .numberOnly] {
            let (start, request) = try behind([flag])
            var s = start
            s.observe(latest)
            #expect(!s.isCurrent(request) && !request.evidence.contains("截至取样"))
        }
    }
}

extension EngineContinuityTests {
    @Test("模型返回时新样本仍证实同一文字，保留原采集时间，不能让最后一条有效读数只剩回顾")
    func caughtUpAgain() throws {
        let (base, job) = try behind()
        var s = base
        s.observe(WindowSnapshot(job.observation.text, at: 10, windowIDs: [8]))
        s.complete(job, reply: "负载升至 3%", at: 11)
        #expect(s.messages.last?.text == "负载升至 3%" && s.messages.last?.capturedAt == 9)
        #expect(s.next(at: 12) == nil)
        s.observe(WindowSnapshot("Row 负载 11%", at: 15, windowIDs: [8]))
        #expect(s.next(at: 15)?.retrospective == false)
    }

    @Test("仍在合并期限内的连续滚动要继续合并，新的警告立即打破等待")
    func coalesceAfterWindow() throws {
        let (start, job) = try behind()
        var s = start
        for i in 12...14 { s.observe(WindowSnapshot("Row 负载 \(i)%", at: Double(i), windowIDs: [8])) }
        s.complete(job, reply: "负载升至 3%", at: 14.1)
        var alarm = s
        alarm.observe(WindowSnapshot("ERROR 12", at: 14.2, windowIDs: [8]))
        #expect(alarm.next(at: 14.2)?.observation.text == "ERROR 12")
        #expect(s.next(at: 14.1) == nil)
        let later = s.next(at: 14.9)
        #expect(later?.observation.text == "Row 负载 14%")
    }
}

extension EngineContinuityTests {
    @Test("取样回顾向两层检查提供同一时段的证据，不沿用实时指令、历史答复或旧图")
    func reviewMaterial() throws {
        let (_, job) = try behind()
        let prompt = job.observationPrompt(markFindings: true)
        #expect(prompt.system.contains("过去") && !prompt.system.contains("首轮已结束"))
        #expect(prompt.input == job.evidence && prompt.images.isEmpty)
        #expect(!prompt.input.contains("初始反馈"))
        #expect(job.reviewEvidence.contains("截至取样"))
    }

    private actor Input: SampleSource {
        var text = "初始"
        func change(_ value: String) { text = value }
        func sample() -> Sample {
            Sample(
                observation: WindowSnapshot(text, at: ProcessInfo.processInfo.systemUptime, windowIDs: [18]),
                window: "样本", readTime: 0)
        }
        func stop() {}
    }

    @Test(
        "连续刷新时，回顾与当前卡片分开，过时的完成声明不再占用后续检查",
        arguments: ["ordinary", "lateMain", "lateScreen", "lateReview"])
    @MainActor func pressureDuringCheck(_ mode: String) async throws {
        let monitor = Monitor()
        let source = Input()
        let finish = AsyncStream<Void>.makeStream()
        let judge = AsyncStream<Void>.makeStream()
        var shown = [Notice]()
        monitor.show = { shown.append($0) }
        monitor.start(
            Mission("关注变化", feedback: .continuous), source: source, scriptEnabled: true,
            screen: { _ in
                if mode == "lateScreen" { for await _ in judge.stream { break } }
                return .escalate
            },
            review: { input in
                #expect(input.evidence.contains("截至取样") && !input.evidence.contains("末态"))
                if mode == "ordinary" || mode == "lateReview" { for await _ in judge.stream { break } }
                return .supported
            },
            infer: { job, update in
                if job.initial { return Inference(text: "基线", firstToken: nil, total: 0) }
                if job.observation.text == "末态" {
                    #expect(!job.retrospective)
                    return Inference(text: "进入末态", firstToken: nil, total: 0)
                }
                if job.retrospective {
                    await update("不应提前显示")
                    if mode == "lateMain" { for await _ in judge.stream { break } }
                    let proposal = mode == "ordinary" ? "取样时正在校准" : "校准已经完成"
                    return Inference(text: "@check\n" + proposal, firstToken: nil, total: 0)
                }
                for await _ in finish.stream { break }
                return Inference(text: "@check\n旧的回答", firstToken: nil, total: 0)
            })
        defer {
            finish.continuation.finish()
            judge.continuation.finish()
            monitor.stop()
        }
        try await waitForMonitor { monitor.turns.count == 1 }
        func change(_ label: String) async throws {
            await source.change(label)
            monitor.refreshSoon()
            try await waitForMonitor { monitor.sample?.observation.text == label }
        }
        try await change("测量")
        try await change("清理")
        finish.continuation.yield()
        try await waitForMonitor { monitor.turns.count == 2 && monitor.session.status == .analyzing }
        try await change("校准")
        let stamp = try #require(monitor.sample?.observation.capturedAt)
        finish.continuation.yield()
        let before = mode == "lateMain" ? 4 : mode == "lateScreen" ? 5 : 6
        try await waitForMonitor { monitor.callsPerMinute == before && monitor.catchUpStatus?.label == "取样回顾" }
        #expect(shown.map(\.body) == ["基线"] && monitor.session.partial.isEmpty)
        try await change("末态")
        #expect(monitor.callsPerMinute == before && monitor.turns.count == 3)
        judge.continuation.yield()
        try await waitForMonitor { monitor.turns.count >= 5 }
        if mode != "ordinary" {
            let old = monitor.turns[3]
            let stage: TurnRecord.Stage = mode == "lateMain" ? .proposal : mode == "lateScreen" ? .screen : .review
            #expect(old.review == (mode == "lateReview" ? .supported : nil))
            #expect(old.outcome == .discarded && old.stage == stage)
            #expect(old.reason?.contains("最新") == true)
            #expect(monitor.callsPerMinute == before + 1)
            #expect(shown.map(\.body) == ["基线", "进入末态"])
            return
        }
        #expect(monitor.turns.map(\.outcome) == [.published, .discarded, .discarded, .published, .published])
        #expect(monitor.turns[3].retrospective && monitor.turns[3].review == .supported)
        #expect(shown.map(\.body) == ["基线", "取样回顾 · 取样时正在校准", "进入末态"])
        #expect(monitor.session.messages[1].capturedAt == stamp && shown[1].following)
        #expect(monitor.callsPerMinute == 7)
    }
}

extension EngineContinuityTests {
    @Test("有据可查的中间读数即使回到起点或增量截断也不会丢失，只送一次", arguments: ["roundTrip", "overflow", "pictures"])
    func keepTurningPoints(_ kind: String) throws {
        var s = Session()
        let goal = Mission("关注读数变化", feedback: .continuous)
        s.start(goal, at: 0)
        let prefix = kind == "overflow" ? String(repeating: "蓝", count: 110) : "站点"
        func sample(_ t: Int, _ n: Int) -> WindowSnapshot {
            WindowSnapshot(
                "Row \(prefix) \(n) 米", at: Double(t), source: kind == "pictures" ? "AX + 画面" : "AX",
                jpeg: kind == "pictures" ? Data(String(t).utf8) : nil, hasTextEvidence: true)
        }
        s.observe(sample(0, 20))
        let first = s.next(at: 0)
        s.complete(try #require(first), reply: "开始", at: 0.2)
        s.observe(sample(1, 21))
        let p = s.next(at: 1)
        s.observe(sample(2, 965))
        if kind == "overflow" {
            for i in 3...100 { s.observe(sample(i, 20 + i)) }
        }
        if kind == "pictures" { s.observe(sample(3, 965)) }
        s.observe(sample(101, kind == "overflow" ? 125 : 20))
        s.discard(try #require(p))
        let late = s.next(at: 105)
        let current = try #require(late)
        if kind == "overflow" { #expect(current.changes.contains("省略")) }
        #expect(current.evidence.contains("965 米") && current.evidence.contains("此前"))
        #expect(!current.visualChangeOnly)
        s.complete(current, reply: "此前一度升至 965 米。", at: 106)
        s.observe(sample(110, 30))
        let last = s.next(at: 112)
        #expect(last?.evidence.contains("965 米") == false)
    }

    @Test("同一行名出现两次时，不能把别处同名读数当成中间峰值")
    func competingReadings() throws {
        var s = Session()
        s.start(Mission("观察读数", feedback: .continuous), at: 0)
        s.observe(WindowSnapshot("Row 高度 9 米\nRow 高度 13 米", at: 0))
        let first = s.next(at: 0)
        s.complete(try #require(first), reply: "继续", at: 0.2)
        s.observe(WindowSnapshot("Row 高度 10 米\nRow 高度 13 米", at: 1))
        let p = s.next(at: 1)
        s.observe(WindowSnapshot("Row 高度 10 米\nRow 高度 23 米", at: 2))
        s.observe(WindowSnapshot("Row 高度 11 米\nRow 高度 13 米", at: 3))
        s.discard(try #require(p))
        let latest = s.next(at: 5)
        #expect(latest?.evidence.contains("23 米") == false)
    }
}

extension EngineContinuityTests {
    private actor SlowRead: SampleSource {
        let reading = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let unchanged: Bool
        var count = 0

        init(_ unchanged: Bool) { self.unchanged = unchanged }

        func sample() async throws -> Sample {
            count += 1
            let t = ProcessInfo.processInfo.systemUptime
            if count == 2 {
                reading.continuation.yield()
                // Simulate a capture service which cannot cancel a native call already in progress.
                await Task { for await _ in release.stream { break } }.value
            }
            try Task.checkCancellation()
            let reading = count == 1 || unchanged ? "位置甲" : "位置乙"
            return Sample(observation: WindowSnapshot(reading, at: t), window: "试验", readTime: 0)
        }
        func stop() {}
    }

    @Test(
        "主脑、快筛或复核完成时已有更新的读取在途，等这一次取样，不让旧答抢先登卡",
        arguments: ["main", "screen", "review", "unchanged"])
    @MainActor func concurrentRead(_ stage: String) async throws {
        let monitor = Monitor()
        let source = SlowRead(stage == "unchanged")
        let gate = AsyncStream<Void>.makeStream()
        var cards = [String]()
        monitor.show = { cards.append($0.body) }
        monitor.start(
            Mission("关注位置", feedback: .continuous), source: source, scriptEnabled: true,
            screen: { _ in
                if stage == "screen" { for await _ in gate.stream { break } }
                return .escalate
            },
            review: { _ in
                if stage == "review" { for await _ in gate.stream { break } }
                return .supported
            },
            infer: { job, _ in
                if job.observation.text == "位置乙" { return Inference(text: "到达乙", firstToken: nil, total: 0) }
                if stage == "main" || stage == "unchanged" { for await _ in gate.stream { break } }
                return Inference(text: "@check\n到达甲", firstToken: nil, total: 0)
            })
        defer {
            gate.continuation.finish()
            source.release.continuation.finish()
            monitor.stop()
        }
        try await waitForMonitor { monitor.session.status == .analyzing }
        monitor.refreshSoon()
        for await _ in source.reading.stream { break }
        gate.continuation.yield()
        try await Task.sleep(for: .milliseconds(140))
        #expect(cards.isEmpty && monitor.turns.isEmpty)
        source.release.continuation.yield()
        try await waitForMonitor {
            !cards.isEmpty && monitor.sample?.observation.text == (stage == "unchanged" ? "位置甲" : "位置乙")
        }
        if stage == "unchanged" {
            #expect(cards == ["到达甲"] && monitor.turns.count == 1)
        } else {
            #expect(cards == ["到达乙"] && monitor.turns.map(\.outcome) == [.discarded, .published])
            #expect(monitor.turns.first?.review == (stage == "review" ? .supported : nil))
            #expect(monitor.turns.first?.screen == (stage == "main" ? nil : .escalate))
        }
    }
}

extension EngineContinuityTests {
    @Test("换目标不被无法取消的旧读取占住，旧推理即使已返回也不会显示")
    @MainActor func leaveSlowCapture() async throws {
        let source = SlowRead(false)
        let gate = AsyncStream<Void>.makeStream()
        let monitor = Monitor()
        var cards = [String]()
        monitor.show = { cards.append($0.body) }
        let goal = Mission("观察", feedback: .continuous)
        monitor.start(
            goal, source: source, scriptEnabled: true,
            infer: { _, _ in
                for await _ in gate.stream { break }
                return Inference(text: "旧答案", firstToken: nil, total: 0.5)
            })
        defer {
            gate.continuation.finish()
            source.release.continuation.finish()
            monitor.stop()
        }
        try await waitForMonitor { monitor.session.status == .analyzing }
        monitor.refreshSoon()
        for await _ in source.reading.stream { break }
        gate.continuation.yield()
        try await waitForMonitor { monitor.duration != nil }
        monitor.start(
            goal, source: Input(), scriptEnabled: true,
            infer: { _, _ in
                Inference(text: "新答案", firstToken: nil, total: 0)
            })
        try await waitForMonitor { monitor.sample?.observation.text == "初始" }
        try await Task.sleep(for: .milliseconds(380))
        #expect(cards == ["新答案"])
        source.release.continuation.finish()
        try await waitForMonitor { !cards.isEmpty }
        #expect(monitor.session.messages.map(\.text) == ["新答案"])
    }

    @Test("定时反馈即使还在同一个时间段，窗口改变或读取范围中途变化也不能放行")
    func intervalCrossing() throws {
        for alternate in [
            WindowSnapshot("新窗口", at: 1, windowIDs: [2]),
            WindowSnapshot("可见一部分", at: 1, coverage: "部分", windowIDs: [1]),
        ] {
            var s = Session()
            s.start(Mission("汇报最新情况", feedback: .interval(10)), at: 0)
            s.observe(WindowSnapshot("刚才的内容", at: 0, windowIDs: [1]))
            let p = s.next(at: 0)
            let request = try #require(p)
            s.observe(alternate)
            s.observe(WindowSnapshot("重新出现", at: 2, windowIDs: [1]))
            s.complete(request, reply: "旧结论", at: 3)
            #expect(s.messages.isEmpty)
            #expect(s.next(at: 3.2)?.observation.text == "重新出现")
        }
    }
}

extension EngineContinuityTests {
    @Test("纯文字回顾和普通过期共用原来的合并期限，不能为了回顾延后下一次实时判断")
    func fixedCoalescingBudget() throws {
        let (start, job) = try behind()
        var s = start
        for i in 10...14 {
            s.observe(WindowSnapshot("Row 负载 \(i)%", at: Double(i), windowIDs: [8]))
        }
        s.complete(job, reply: "负载升至 3%", at: 14.1)
        let pending = s.next(at: 14.1)
        #expect(pending?.observation.text == "Row 负载 14%")
        #expect(s.next(at: 14.2) == nil)
    }
}

extension EngineContinuityTests {
    @Test("跨几个小时只有少量反馈时，也能追问中间进展，不必等到列表滚满")
    func sparseHistory() throws {
        var s = Session()
        let goal = "观察变化"
        s.start(Mission(goal, feedback: .continuous), at: 0)
        for i in 0..<8 {
            let t = Double(i * 1800)
            s.observe(WindowSnapshot("源内容 \(i)", at: t))
            let p = s.next(at: t)
            let job = try #require(p)
            s.complete(job, reply: "在第 \(i) 段", at: t + 1)
        }
        #expect(s.messages.count == 8)
        let query = Mission(goal + "\n回顾最初到现在的变化", feedback: .continuous)
        s.revise(query, at: 15000)
        s.observe(WindowSnapshot("最新", at: 15001))
        let next = s.next(at: 15001)
        let job = try #require(next)
        let history = try #require(job.followUpHistory)
        #expect(history.split(separator: "\n").map(String.init) == (0..<8).map { "在第 \($0) 段" })
        #expect(!history.contains("源内容") && !job.reviewEvidence.contains("在第"))
        s.complete(job, reply: nil, at: 15001.5)
        s.stop()
        s.start(query, at: 15002)
        s.observe(WindowSnapshot("别的窗口", at: 15003))
        let changed = s.next(at: 15003)
        #expect(changed?.followUpHistory == nil && changed?.recent.isEmpty == true)
    }
}

extension EngineContinuityTests {
    @Test("同一 AX 列表插行或删行时仍可按完整行核对；重名、改值、换表头、消失重现均失效")
    func stableRowAfterInsertion() throws {
        var session = Session()
        session.start(Mission("关注读数", feedback: .continuous), at: 0)
        let baseline = "Row 北区 7 米\nRow 南区 3 米\nRow 东区 15 米"
        let updated = baseline.replacingOccurrences(of: "南区 3", with: "南区 4")
        session.observe(WindowSnapshot(baseline, at: 0))
        let initial = session.next(at: 0)
        session.complete(try #require(initial), reply: "开始", at: 0.2)
        session.observe(WindowSnapshot(updated, at: 1))
        let pending = session.next(at: 1)
        let job = try #require(pending)
        let value = "南区 3 → 4 米"
        let shifted = "Row 西区 6 米\n" + updated
        for text in [
            shifted, updated.replacingOccurrences(of: "Row 北区 7 米\n", with: ""),
            updated.replacingOccurrences(of: "Row 南区", with: "Row 西区 12 米\nRow 南区"),
        ] {
            var s = session
            s.observe(WindowSnapshot(text, at: 2))
            #expect(!s.isCurrent(job))
            #expect(s.directFacts(in: value + "，总计 99 米。", for: job) == value)
            s.complete(job, reply: value, at: 2.1)
            #expect(s.messages.last?.text == value && s.messages.last?.capturedAt == 1)
            #expect(s.next(at: 3)?.observation.text == text)
        }
        for altered in [
            "Row 南区 11 米\n" + shifted, "Row 南区 4 米\n" + shifted,
            shifted.replacingOccurrences(of: "南区 4", with: "南区 19"),
            shifted.replacingOccurrences(of: "Row 南区 4 米\n", with: ""),
            "【另一组】\n" + shifted, "Heading 西部\n" + shifted,
            shifted.replacingOccurrences(of: "Row 南区 4 米", with: "StaticText 南区 4 米"),
        ] {
            var s = session
            for (i, text) in [shifted, altered, updated].enumerated() {
                s.observe(WindowSnapshot(text, at: 2 + Double(i)))
            }
            #expect(s.directFacts(in: value, for: job) == nil)
            s.complete(job, reply: value, at: 5)
            #expect(s.messages.map(\.text) == ["开始"])
        }
    }
}

extension EngineContinuityTests {
    @Test("文字固定而图片持续更新时，降低连续失效的看图频率，画面停稳或正文变化后及时处理")
    func animationPressure() throws {
        func sample(_ i: Int, text: String = "运行") -> WindowSnapshot {
            WindowSnapshot(
                "Row 甲区 " + text, at: Double(i), source: "AX + 画面",
                jpeg: Data(String(i).utf8), hasTextEvidence: true, windowIDs: [5])
        }
        var s = Session()
        s.start(Mission("说明变化", feedback: .continuous), at: 0)
        s.observe(sample(0))
        let first = s.next(at: 0)
        s.complete(try #require(first), reply: "开始", at: 0.1)
        var pending: (Analysis, Int)?
        var starts = [Int]()
        for i in 1...180 {
            s.observe(sample(i))
            if let (job, at) = pending, i - at >= 3 {
                #expect(!s.isCurrent(job))
                s.discard(job)
                pending = nil
            }
            if let job = s.next(at: Double(i)) {
                #expect(pending == nil && !job.retrospective && job.visualChangeOnly)
                starts.append(i)
                pending = (job, i)
            }
        }
        #expect(starts.count <= 11 && starts.count >= 6)
        #expect(zip(starts, starts.dropFirst()).allSatisfy { $1 - $0 <= 33 })
        #expect(s.messages.map(\.text) == ["开始"])
        if let (job, _) = pending {
            s.observe(sample(181))
            s.discard(job)
        }
        var changed = s
        changed.observe(sample(182, text: "数值 7"))
        let live = changed.next(at: 182)
        #expect(live?.observation.text == "Row 甲区 数值 7" && live?.retrospective == false)
        let settled = s.next(at: 183)
        let last = try #require(settled)
        #expect(last.observation.jpeg == sample(pending == nil ? 180 : 181).jpeg)
        s.complete(last, reply: "@silent", at: 184)
        #expect(s.next(at: 300) == nil)
    }
}

extension EngineContinuityTests {
    @Test("画面重试已经成功且模型选择静默，新正文仍应收到完整的图文取样")
    func silentFrameAcknowledged() throws {
        func frame(_ stamp: Int, _ text: String = "甲") -> WindowSnapshot {
            WindowSnapshot(
                "Row " + text, at: Double(stamp), source: "AX + 画面", jpeg: Data([UInt8(stamp)]),
                hasTextEvidence: true)
        }
        var s = Session()
        s.start(Mission("关注变化", feedback: .continuous), at: 0)
        s.observe(frame(0))
        let first = s.next(at: 0)
        s.complete(try #require(first), reply: "已开始", at: 0.2)
        s.observe(frame(1))
        let p = s.next(at: 1)
        s.observe(frame(2))
        s.discard(try #require(p))
        let retry = s.next(at: 3.4)
        s.complete(try #require(retry), reply: "@silent", at: 3.6)
        s.observe(frame(4, "乙"))
        let next = s.next(at: 4)
        #expect(next?.observation.jpeg == Data([4]) && next?.textRecovery == false)
        #expect(next?.observation.text == "Row 乙")
    }
}

extension EngineContinuityTests {
    @Test("已显示的结束状态改走时、换顺序或离开画面，不会把普通刷新升级为新完成")
    func priorityRequiresNewEvidence() throws {
        let done = "Row 原件 已完成 · 1秒"
        let base = "Row 甲 观察中\nRow 乙 等待\n" + done
        var start = Session()
        start.start(Mission("报告相关变化", feedback: .continuous), at: 0)
        start.observe(WindowSnapshot(base, at: 0))
        let p = start.next(at: 0)
        start.complete(try #require(p), reply: "开始", at: 0.1)
        start.observe(WindowSnapshot(base.replacing("观察中", with: "预热"), at: 1))
        let pending = start.next(at: 1)
        let job = try #require(pending)
        start.observe(WindowSnapshot(base.replacing("观察中", with: "运行"), at: 2))
        for text in [
            "Row 甲 处理中\nRow 乙 等待\nRow 原件 已完成 · 2秒",
            "Row 甲 运行\nRow 乙 等待",
            "Row 甲 运行\n" + done + "\nRow 乙 等待",
        ] {
            var s = start
            s.observe(WindowSnapshot(text, at: 2.2))
            s.discard(job)
            let premature = s.next(at: 2.3)
            #expect(premature == nil)
            if premature == nil { #expect(s.next(at: 3.1)?.observation.text == text) }
        }
        for line in ["Row 审核 已完成", "Row 新反馈 ERROR 11"] {
            var s = start
            s.observe(WindowSnapshot("Row 甲 处理中\n" + line + "\n" + done, at: 2.2))
            s.discard(job)
            let urgent = s.next(at: 2.3)
            #expect(urgent?.observation.text.contains(line) == true)
        }
    }
}

extension EngineContinuityTests {
    @Test("开启或关闭保护都能区分首轮与后续局部变化，并明确读数消失不代表归零")
    func changeScopeInPlainText() throws {
        var s = Session()
        s.start(Mission("首次汇总所有标签，之后只报有变化的字段", feedback: .continuous), at: 0)
        s.observe(WindowSnapshot("Row 流速 15 升\nRow 水压 23", at: 0))
        let f = s.next(at: 0)
        let first = try #require(f)
        #expect(!first.prompt.system.contains("首轮已结束"))
        s.complete(first, reply: "初次已读", at: 0.2)
        s.observe(WindowSnapshot("Row 流速\nRow 水压 23", at: 1))
        let p = s.next(at: 1.2)
        let job = try #require(p)
        for checked in [false, true] {
            let prompt = job.observationPrompt(markFindings: checked)
            #expect(prompt.system.contains("首轮已结束") && prompt.system.contains("局部材料不能统计总数"))
            #expect(prompt.system.contains("未显示") && prompt.input.contains("未显示"))
            #expect(prompt.format == (checked ? .checkedReply : .streamedReply))
            #expect(prompt.system == job.observationPrompt(markFindings: true).system)
            #expect(!prompt.system.hasSuffix("@silent。"))
        }
    }
}

extension EngineContinuityTests {
    @Test("图文分开处理时，主脑断开后只重试未完成的一步，不重发旧画面", arguments: ["文字", "图片"])
    func reconnectStage(_ stage: String) throws {
        func frame(_ t: Int, image: UInt8, window: UInt32 = 7) -> WindowSnapshot {
            WindowSnapshot(
                t == 0 ? "Row 温度 18 度" : "Row 温度 20 度", at: Double(t),
                source: "AX + 画面", jpeg: Data([image]), hasTextEvidence: true, windowIDs: [window])
        }
        var s = Session()
        s.start(Mission("报告变化", feedback: .continuous), at: 0)
        s.observe(frame(0, image: 0))
        let first = s.next(at: 0)
        s.complete(try #require(first), reply: "开始", at: 0.2)
        s.observe(frame(1, image: 1))
        let mixed = s.next(at: 1)
        s.observe(frame(2, image: 2))
        s.discard(try #require(mixed))
        let textJob = s.next(at: 2.1)
        let text = try #require(textJob)
        #expect(text.textRecovery)
        if stage == "文字" {
            var changed = s
            changed.observe(frame(3, image: 3, window: 8))
            changed.fail(text, reason: "断开", at: 3.2)
            let newWindow = changed.next(at: 8.3)
            #expect(newWindow?.observation.jpeg == Data([3]) && newWindow?.textRecovery == false)

            s.observe(frame(3, image: 3))
            s.fail(text, reason: "断开", at: 3.2)
            for n in 4...8 { s.observe(frame(n, image: UInt8(n))) }
            #expect(s.next(at: 8.1) == nil)
            let retry = s.next(at: 8.3)
            let latest = try #require(retry)
            #expect(latest.textRecovery && latest.observation.images.isEmpty)
            #expect(latest.observation.capturedAt == 8 && latest.evidence.contains("18 → 20"))
            #expect(s.next(at: 8.4) == nil)
            s.complete(latest, reply: "温度 20 度", at: 8.5)
            let photo = s.next(at: 10)
            #expect(photo?.observation.jpeg == Data([8]) && photo?.textRecovery == false)
        } else {
            s.complete(text, reply: "温度 20 度", at: 2.5)
            let photo = s.next(at: 4)
            let image = try #require(photo)
            #expect(image.observation.jpeg == Data([2]))
            s.fail(image, reason: "断开", at: 4.2)
            s.observe(frame(9, image: 2))
            #expect(s.next(at: 9.1) == nil && s.status == .offline("断开"))
            let retry = s.next(at: 9.3)
            let latest = try #require(retry)
            #expect(latest.observation.jpeg == Data([2]) && latest.observation.capturedAt == 9)
            #expect(latest.id != image.id && latest.visualChangeOnly)
            s.complete(latest, reply: "@silent", at: 9.5)
            #expect(s.next(at: 12) == nil && s.status == .observing)
        }
        #expect(s.messages.map(\.text) == ["开始", "温度 20 度"])
    }
}

extension EngineContinuityTests {
    @Test("旁边一行在变时，可按完整名称、单位和增减方向核对仍在的读数")
    func stableNumericWording() throws {
        for (first, second, reply) in [
            ("北区 3 米", "北区 5 米", "北区从 3 米升至 5 米"),
            ("北区 3 米", "北区 5 米", "「北区」3 → 5 米"),
            ("北区 3 米", "北区 5 米", "北区 3 增加到 5 米"),
            ("东岸 -3.5 度", "东岸 -4.5 度", "东岸 -3.5 度降低到 -4.5 度"),
            ("Tank 4.5 kg", "Tank 3.5 kg", "Tank 4.5 kg 减少到 3.5 kg"),
            ("Tank 4 kg", "Tank 5 kg", "「Tank」4 → 5 kg"),
        ] {
            var s = Session()
            s.start(Mission("跟进变化", feedback: .continuous), at: 0)
            s.observe(WindowSnapshot("Row \(first)\nRow 门 开", at: 0))
            let initial = s.next(at: 0)
            s.complete(try #require(initial), reply: "开始", at: 0.1)
            s.observe(WindowSnapshot("Row \(second)\nRow 门 开", at: 1))
            let p = s.next(at: 1)
            let job = try #require(p)
            s.observe(WindowSnapshot("Row \(second)\nRow 门 关", at: 2))
            #expect(s.directFacts(in: reply + "，总计 21 项", for: job) == reply)
            s.complete(job, reply: reply, at: 2.1)
            #expect(s.messages.last?.text == reply && s.messages.last?.capturedAt == 1)
            #expect(s.next(at: 3)?.observation.text.contains("门 关") == true)
        }
    }

    @Test("同一列表插行不应受不变的页脚影响，变更标题、单位、方向和同名对象必须使旧答失效")
    func stableSection() throws {
        var pending = Session()
        pending.start(Mission("汇报读数", feedback: .continuous), at: 0)
        let screen = "Heading A\nRow 东区 3 米\nRow 南区 4 米\nButton 返回"
        pending.observe(WindowSnapshot(screen, at: 0))
        let first = pending.next(at: 0)
        pending.complete(try #require(first), reply: "已读", at: 0.1)
        let update = screen.replacing("东区 3", with: "东区 5")
        pending.observe(WindowSnapshot(update, at: 1))
        let second = pending.next(at: 1)
        let job = try #require(second)
        let inserted = update.replacing("Row 东区", with: "Row 西区 2 米\nRow 东区")
        let fact = "东区 3 → 5 米"
        var live = pending
        live.observe(WindowSnapshot(inserted, at: 2))
        #expect(live.directFacts(in: fact, for: job) == fact)
        for claim in [
            "东区 3 降至 5 米", "东区 3 米升至 5 吨", "东区 3 千米升至 5 米", "东区 3 增至 5",
            "北区 3 升至 5 米", "「东区」3 → 5 米。实际有误", "「东区 3 升至 5 米", "东区未显示 → 5 米",
        ] {
            #expect(live.directFacts(in: claim, for: job) == nil)
        }
        for conflict in [
            update.replacing("Heading A", with: "Heading B"),
            update.replacing("东区 5", with: "东区 2"),
            inserted.replacing("西区", with: "东区"),
            update.replacing("Row 东区", with: "Heading B\nRow 东区"),
        ] {
            var changed = pending
            changed.observe(WindowSnapshot(conflict, at: 2))
            changed.observe(WindowSnapshot(update, at: 3))
            #expect(changed.directFacts(in: fact, for: job) == nil)
            changed.complete(job, reply: fact, at: 4)
            #expect(changed.messages.map(\.text) == ["已读"])
        }
    }
}

extension EngineContinuityTests {
    @Test("异地刷新和中间卡片不会把已报告的同一读数当新变化；先回落后再上涨仍可提醒")
    func visibleReminder() throws {
        var s = Session()
        s.start(Mission("跟进变化", feedback: .continuous), at: 0)
        func tick(_ index: Int, _ value: Int, _ extra: String, reply: String) throws {
            let time = Double(index * 3)
            s.observe(WindowSnapshot("Row 水塔 \(value) 米\nRow \(extra)", at: time, windowIDs: [9]))
            let next = s.next(at: time + 0.5)
            let job = try #require(next)
            if index == 3 || index == 4 {
                #expect(job.proposal(reply) == nil)
            }
            s.complete(job, reply: reply, at: time + 1)
        }
        try tick(0, 3, "南门 开放", reply: "开始")
        try tick(1, 4, "南门 开放", reply: "水塔 3 → 4 米。")
        try tick(2, 4, "南门 关闭", reply: "南门 关闭")
        try tick(3, 4, "南门 开放", reply: "水塔从 3 米增至 4 米")
        try tick(4, 4, "南门 关闭", reply: "水塔 4 米")
        #expect(s.messages.map(\.text) == ["开始", "水塔 3 → 4 米。", "南门 关闭"])
        try tick(5, 3, "南门 关闭", reply: "@silent")
        try tick(6, 4, "南门 关闭", reply: "水塔 3 → 4 米。")
        try tick(7, 3, "南门 关闭", reply: "@silent")
        try tick(8, 4, "南门 关闭", reply: "水塔 3 → 4 米。")
        #expect(s.messages.suffix(2).allSatisfy { $0.text == "水塔 3 → 4 米。" })
        #expect(s.messages.suffix(2).map(\.capturedAt) == [18, 24])
    }

    @Test("相同的数值不跨对象、单位、位置范围或追问去重，未发布的内容不占用提醒")
    func reminderBoundaries() throws {
        var s = Session()
        s.start(Mission("汇报变化", feedback: .continuous), at: 0)
        func read(_ i: Int, _ rows: String, _ answer: String?, _ window: UInt32 = 7) throws {
            let t = Double(i * 3)
            s.observe(WindowSnapshot(rows, at: t, windowIDs: [window]))
            let job = s.next(at: t + 0.5)
            s.complete(try #require(job), reply: answer, at: t + 1)
        }
        try read(0, "Row 甲 3 件\nRow 乙 3 件", "已读")
        try read(1, "Row 甲 4 件\nRow 乙 3 件", "甲 3 → 4 件")
        try read(2, "Row 甲 4 件\nRow 乙 4 件", "乙 3 → 4 件")
        try read(3, "Row 甲 4 米\nRow 乙 4 件", "甲 4 米")
        try read(4, "Row 甲 4 米\nRow 乙 4 件\nRow 出口 关闭", nil)
        try read(5, "Row 甲 4 米\nRow 乙 6 件\nRow 出口 关闭", "出口 关闭")
        try read(6, "Row 甲 4 件\nRow 出口 关闭", "甲 4 件", 8)
        s.revise(Mission("汇报变化\n再告诉我甲的读数", feedback: .continuous), at: 20)
        try read(7, "Row 甲 4 件\nRow 出口 关闭", "甲 4 件", 8)
        #expect(s.messages.map(\.text) == ["已读", "甲 3 → 4 件", "乙 3 → 4 件", "甲 4 米", "出口 关闭", "甲 4 件", "甲 4 件"])
    }

    @Test("普通连续观察的相邻回复仅末尾标点有差异时不再出卡，不吞 ASCII 名称中的有效空格")
    func repeatedFormatting() throws {
        var s = Session()
        s.start(Mission("报告进度", feedback: .continuous), at: 0)
        for (i, value) in ["AB 仍在处理", "AB 仍在处理。", "A B 仍在处理"].enumerated() {
            s.observe(WindowSnapshot("第 \(i) 条", at: Double(i)))
            let next = s.next(at: Double(i))
            let job = try #require(next)
            if i == 1 {
                s.stream(job, text: value)
                #expect(s.partial.isEmpty)
            }
            s.complete(job, reply: value, at: Double(i) + 0.5)
        }
        #expect(s.messages.map(\.text) == ["AB 仍在处理", "A B 仍在处理"])
    }
}

extension EngineContinuityTests {
    @Test("推理过期后，多行交替变化也保留实测转折。旧回答不进入下一轮")
    func interleavedPeaks() throws {
        var s = Session()
        s.start(Mission("跟进仪表变化", feedback: .continuous), at: 0)
        func accept(_ t: Int, _ a: Int, _ b: Int, _ state: String) {
            let rows = "Row 水位 \(a) 米\nRow 压力 \(b) 千帕\nRow 灯 \(state)"
            s.observe(WindowSnapshot(rows, at: Double(t), windowIDs: [12]))
        }
        accept(0, 20, 50, "开")
        let start = s.next(at: 0)
        s.complete(try #require(start), reply: "初始", at: 0.2)
        accept(1, 26, 50, "开")
        let pending = s.next(at: 1)
        accept(2, 26, 31, "关")
        accept(3, 20, 51, "关")
        accept(4, 20, 51, "开")
        s.complete(try #require(pending), reply: "水位肯定达到了 999 米", at: 5)
        #expect(s.messages.map(\.text) == ["初始"])
        let refreshed = s.next(at: 7)
        let job = try #require(refreshed)
        #expect(job.intermediateReadings.map(\.earlier) == ["Row 水位 26 米", "Row 压力 31 千帕"])
        #expect(job.evidence.contains("此前") && job.evidence.contains("水位 26 米"))
        #expect(job.evidence.contains("水位 20 米") && job.evidence.contains("压力 51 千帕"))
        #expect(!job.evidence.contains("999") && !job.recent.contains(where: { $0.contains("999") }))
        s.complete(job, reply: "水位先升后回落，压力目前 51 千帕", at: 7.2)
        accept(9, 20, 52, "开")
        let following = s.next(at: 10)
        #expect(following?.intermediateReadings.isEmpty == true)
    }

    @Test("中间读数不跨标题、对象、字段、范围或当前限定，也不能拼接同名行")
    func interleavedBoundaries() throws {
        for boundary in ["title", "replacement", "coverage", "column", "duplicate", "current", "picture"] {
            let goal = boundary == "current" ? "只关注当前状态" : boundary == "picture" ? "看图表颜色" : "报告变化"
            var s = Session()
            s.start(
                Mission(
                    goal, feedback: .continuous,
                    attention: boundary == "current" ? [.currentOnly] : boundary == "picture" ? [.visual] : []),
                at: 0)
            func frame(
                _ i: Int, _ measure: String, _ title: String = "东", _ other: String = "雨量 3",
                coverage: String = ""
            ) -> WindowSnapshot {
                WindowSnapshot("Heading \(title)\nRow \(measure)\nRow \(other)", at: Double(i), coverage: coverage)
            }
            s.observe(frame(0, "温度 20 湿度 10"))
            let p = s.next(at: 0)
            s.complete(try #require(p), reply: "开始", at: 0.1)
            s.observe(frame(1, "温度 68 湿度 10"))
            let old = s.next(at: 1)
            s.observe(
                frame(
                    2,
                    boundary == "replacement"
                        ? "室外 68 湿度 10" : boundary == "column" ? "温度 68 湿度 30" : "温度 68 湿度 10",
                    boundary == "title" ? "西" : "东",
                    boundary == "duplicate" ? "温度 19 湿度 10" : "雨量 7",
                    coverage: boundary == "coverage" ? "局部" : ""))
            s.observe(frame(3, "温度 20 湿度 10"))
            s.discard(try #require(old))
            let retry = s.next(at: 6)
            let job = try #require(retry)
            // The second, independently named field really did return from 7 to 3.
            if boundary == "replacement" || boundary == "column" {
                #expect(job.intermediateReadings.map(\.earlier) == ["Row 雨量 7"])
                #expect(job.intermediateReadings.first?.restored == "Row 雨量 3")
            } else {
                #expect(job.intermediateReadings.isEmpty, "\(boundary)")
            }
        }
    }
}

extension EngineContinuityTests {
    @Test("流式前缀与仍在画面上的旧卡相同时暂缓预览，新的独立内容可以正常显示")
    func delayedRepeatPreview() throws {
        var s = Session()
        s.start(Mission("跟进变化", feedback: .continuous), at: 0)
        func read(_ t: Int, _ side: String) throws -> Analysis {
            let time = Double(t)
            s.observe(WindowSnapshot("Row 西区 关闭\nRow 东区 \(side)", at: time))
            let request = s.next(at: time + 0.2)
            return try #require(request)
        }
        let a = try read(0, "空闲")
        s.complete(a, reply: "西区 关闭", at: 0.5)
        let b = try read(1, "忙碌")
        s.complete(b, reply: "东区 忙碌", at: 1.5)
        let c = try read(2, "检修")
        for text in ["西", "西区", "西区 关", "西区 关闭", "西区 关闭。", "西区 关闭；东区 检修"] {
            var preview = s
            preview.stream(c, text: text)
            #expect(preview.partial.isEmpty)
        }
        s.stream(c, text: "东区 检")
        #expect(s.partial == "东区 检")
        #expect(c.newFacts(in: "西区 关闭；东区 检修") == "东区 检修")
        for unsafe in ["西区 关闭；东区 可能检修", "西区 关闭；东区 检修；所以上报故障", "西区 关闭；东区 检修；消息有误"] {
            #expect(c.newFacts(in: unsafe) == nil)
        }
    }
}

extension EngineContinuityTests {
    @Test("画面间歇更新比模型略快，不能因为每次返回前都静止了几秒而无限过期")
    func intermittentDeadlock() throws {
        var s = Session()
        s.start(Mission("跟进变化", feedback: .continuous), at: 0)
        func frame(_ t: Int, _ reading: Int) -> WindowSnapshot {
            WindowSnapshot("Row 潮位 \(reading) 米", at: Double(t), windowIDs: [3])
        }
        s.observe(frame(0, 0))
        let start = s.next(at: 0)
        s.complete(try #require(start), reply: "已开始", at: 0.1)
        s.observe(frame(1, 1))
        for i in 1...4 {
            let t = 1 + 8 * (i - 1)
            let pending = s.next(at: Double(t))
            let job = try #require(pending)
            #expect(job.retrospective == (i == 4))
            s.observe(frame(t + 5, i + 1))
            s.observe(frame(t + 8, i + 1))
            if i < 4 {
                s.discard(job)
            } else {
                #expect(s.isCurrent(job) && s.requiresHistoricalLabel(job))
                s.complete(job, reply: "当时潮位为 4 米", at: Double(t + 8))
            }
        }
        #expect(s.messages.map(\.text) == ["已开始", "取样回顾 · 当时潮位为 4 米"])
        let next = s.next(at: 33)
        let latest = try #require(next)
        #expect(!latest.retrospective && latest.observation.text == "Row 潮位 5 米")
        s.complete(latest, reply: "潮位 5 米", at: 34)
        #expect(s.next(at: 6500) == nil)
    }
}

extension EngineContinuityTests {
    @Test("峰值回落后只发送转折和对应的当前行，不重发大段不变的界面和旧卡", arguments: [true, false])
    func focusedRoundTrip(_ clock: Bool) throws {
        var s = Session()
        s.start(Mission("关注读数变化", feedback: .continuous), at: 0)
        let fixed = (1...120).map { "Row 未改动的字段 \($0) · 保持正常" }.joined(separator: "\n")
        func frame(_ t: Int, _ value: Int) -> WindowSnapshot {
            let stamp = clock ? " · \(t + 1)分钟前" : ""
            return WindowSnapshot(fixed + "\nRow 液位 \(value) 米" + stamp, at: Double(t))
        }
        s.observe(frame(0, 4))
        let first = s.next(at: 0)
        s.complete(try #require(first), reply: "上次发出的提示", at: 0.2)
        s.observe(frame(1, 6))
        let pending = s.next(at: 1)
        s.observe(frame(2, 12))
        s.observe(frame(3, 4))
        s.discard(try #require(pending))
        let fresh = s.next(at: 6)
        let job = try #require(fresh)
        #expect(job.observation.text.contains("未改动的字段"))
        for text in [job.prompt.input, job.observationPrompt(markFindings: true).input, job.reviewEvidence] {
            #expect(text.contains("液位 12 米") && text.contains("液位 4 米"))
            #expect(!text.contains("未改动的字段") && !text.contains("上次发出的提示"))
            #expect(!text.contains("顺序变化") && !text.contains("分钟前"))
            #expect(text.count < 200)
        }
    }
}

extension EngineContinuityTests {
    @Test("过期时列表恢复原样，下一轮只交代中间那一行的可见性，不把它说成排序或对象状态改变", arguments: ["gain", "loss"])
    func returnedRow(_ direction: String) throws {
        let clock = direction == "loss"
        let rows = (1...70).map { "Row 无关行 \($0)" }.joined(separator: "\n")
        let line = "Row 西岸 航线"
        func view(_ t: Int, _ listed: Bool) -> WindowSnapshot {
            let age = clock ? " · \(t + 1)分钟前" : ""
            let middle = listed ? "\n" + line + age : ""
            return WindowSnapshot(rows + middle + "\nButton 返回" + age, at: Double(t), windowIDs: [18])
        }
        var s = Session()
        s.start(Mission("留意可见条目的变化", feedback: .continuous), at: 0)
        s.observe(view(0, clock))
        let first = s.next(at: 0)
        s.complete(try #require(first), reply: "早先的卡片", at: 0.3)
        s.observe(view(1, !clock))
        let pending = s.next(at: 1)
        s.observe(view(3, clock))
        s.complete(try #require(pending), reply: "无依据的过期输出", at: 3.1)
        let next = s.next(at: 4)
        let job = try #require(next)
        for value in [job.evidence, job.reviewEvidence, job.observationPrompt(markFindings: true).input] {
            #expect(value.contains("西岸 航线") && value.contains("可见性"))
            #expect(value.contains(clock ? "中间未见，当前又能读到" : "中间曾读到，当前未见"))
            #expect(!value.contains("无关行") && !value.contains("顺序变化") && !value.contains("分钟前"))
            #expect(!value.contains("早先的卡片") && !value.contains("无依据的过期输出") && value.count < 240)
        }
        s.complete(job, reply: "@silent", at: 4.2)
        #expect(s.next(at: 9) == nil)
        s.observe(view(10, !clock))
        let after = s.next(at: 10)
        #expect(after?.evidence.contains("中间曾读到") == false && after?.evidence.contains("中间未见") == false)
        #expect(s.messages.map(\.text) == ["早先的卡片"])
    }

    @Test("过期取样不把跨范围、重复行、非行控件或无法对齐的变化当成单独的可见性事件")
    func returnedRowBoundaries() throws {
        for kind in ["switch", "newer", "duplicate", "order", "title", "cover", "current", "image"] {
            let goal = kind == "current" ? "只看当前状态" : "关注变化"
            var s = Session()
            s.start(
                Mission(goal, feedback: .continuous, attention: kind == "current" ? [.currentOnly] : []), at: 0)
            let old = "Row 西区 路口\nRow 北区 地铁\nButton 返回"
            let added = kind == "duplicate" ? "Row 西区 路口" : kind == "title" ? "Heading 站点" : "Row 东区 大桥"
            let body = kind == "order" ? "Row 北区 地铁\nRow 西区 路口\nButton 返回" : old
            let jpeg: Data? = kind == "image" ? Data([7]) : nil
            s.observe(WindowSnapshot(old, at: 0, jpeg: jpeg, hasTextEvidence: true, windowIDs: [7]))
            let first = s.next(at: 0)
            s.complete(try #require(first), reply: "开始", at: 0.3)
            s.observe(
                WindowSnapshot(added + "\n" + body, at: 1, jpeg: jpeg, hasTextEvidence: true, windowIDs: [7]))
            let pending = s.next(at: 1)
            s.observe(
                WindowSnapshot(
                    old, at: 4, jpeg: jpeg, coverage: kind == "cover" ? "不完整" : "",
                    hasTextEvidence: true, windowIDs: kind == "switch" ? [9] : [7]))
            s.discard(try #require(pending))
            if kind == "newer" { s.observe(WindowSnapshot(old + "\nRow 西区 新增", at: 5, windowIDs: [7])) }
            let p = s.next(at: 8)
            let retry = try #require(p)
            #expect(!retry.evidence.contains("中间曾读到") && !retry.evidence.contains("中间未见"))
            if kind == "newer" { #expect(retry.evidence.contains("西区 新增")) }
        }
    }
}

extension EngineContinuityTests {
    @Test("两端可比较文字完全一致，中间多行改变无法归属时，不能虚构排序或删除提示")
    func noInventedReorder() throws {
        var s = Session()
        s.start(Mission("关注状态", feedback: .continuous), at: 0)
        func page(_ t: Int, _ name: String) -> WindowSnapshot {
            WindowSnapshot("Row 北岸 \(name) · \(1 + t)分钟前\nRow 东门 \(name) · 已读", at: Double(t))
        }
        s.observe(page(0, "开放"))
        let first = s.next(at: 0)
        s.complete(try #require(first), reply: "已经开放", at: 0.1)
        s.observe(page(1, "调整"))
        let pending = s.next(at: 1)
        s.observe(page(2, "开放"))
        s.discard(try #require(pending))
        let next = s.next(at: 4)
        let job = try #require(next)
        #expect(job.evidence.contains("文字一致"))
        #expect(!job.evidence.contains("顺序变化") && !job.evidence.contains("已从窗口消失"))
        #expect(!job.evidence.contains("分钟前") && !job.evidence.contains("中间曾读到"))
        #expect(job.reviewEvidence == job.evidence && job.prompt.input == job.evidence)
    }
}

extension EngineContinuityTests {
    private func mirrored(
        _ stamp: Int, _ letters: String, value: String = "待机", id: UInt32 = 9, extra: String = "",
        coverage: String = "", image: Bool = false
    ) -> WindowSnapshot {
        let names = letters.map { $0 == "A" ? "东岸风速" : $0 == "B" ? "北区水量" : "其他区域" }
        return WindowSnapshot(
            "【示例 · \(names[0])】\nGroup \(names[1])\nWebArea \(names[2])\nRow 设备 \(value) · \(stamp)分钟前" + extra,
            at: Double(stamp), source: image ? "AX + 画面" : "AX", jpeg: image ? Data([1]) : nil,
            coverage: coverage, hasTextEvidence: true, windowIDs: [id])
    }

    @Test("同一个标题分三处先后更新，已发布过才合并后续副本，反向切换和再次返回正常提醒")
    func titleCopies() throws {
        for (one, two) in [
            ("BAA", "BBA"), ("BAA", "BAB"), ("ABA", "BBA"),
            ("ABA", "ABB"), ("AAB", "BAB"), ("AAB", "ABB"),
        ] {
            var s = Session()
            s.start(Mission("关注变化", feedback: .continuous), at: 0)
            s.observe(mirrored(0, "AAA"))
            let p = s.next(at: 0)
            s.complete(try #require(p), reply: "当前是东岸风速", at: 0.2)
            s.observe(mirrored(1, one))
            let q = s.next(at: 1)
            let forward = "标题从「东岸风速」变为「北区水量」。"
            s.complete(try #require(q), reply: forward, at: 1.5)
            s.observe(mirrored(2, two))
            #expect(s.next(at: 2.1) == nil)
            s.observe(mirrored(3, "BBB"))
            #expect(s.next(at: 3.1) == nil)
            s.observe(mirrored(4, "AAB"))
            let back = s.next(at: 4)
            let reverse = try #require(back)
            #expect(reverse.previousText == mirrored(3, "BBB").text)
            s.complete(reverse, reply: "标题从北区水量切回东岸风速", at: 4.3)
            s.observe(mirrored(5, "AAA"))
            #expect(s.next(at: 5.1) == nil)
            s.observe(mirrored(6, "BBB"))
            let again = s.next(at: 6)
            s.complete(try #require(again), reply: forward, at: 6.2)
            #expect(s.messages.map(\.capturedAt) == [0, 1, 4, 6])
        }
    }

    @Test("正文也有更新、首次未发布、没有提到新标题、呈现方式或目标变化，均不能合并")
    func titleCopyBoundaries() throws {
        for variant in [
            "ignored", "unrelated", "body", "rewind", "third", "window", "coverage", "all", "image", "row",
            "restart",
        ] {
            var s = Session()
            let mission = Mission("关注变化", feedback: .continuous, attention: variant == "all" ? [.everyChange] : [])
            let extra = variant == "row" ? "\nRow 东岸风速" : ""
            let image = variant == "image"
            s.start(mission, at: 0)
            s.observe(mirrored(0, "AAA", extra: extra, image: image))
            let p = s.next(at: 0)
            s.complete(try #require(p), reply: "已读取", at: 0.2)
            s.observe(mirrored(1, "ABB", extra: extra, image: image))
            let q = s.next(at: 1)
            let result = variant == "ignored" ? "@silent" : variant == "unrelated" ? "正在观察" : "切换到北区水量"
            s.complete(try #require(q), reply: result, at: 1.5)
            if variant == "restart" { s.revise(mission, at: 1.7) }
            s.observe(
                mirrored(
                    2, variant == "third" ? "CBB" : variant == "rewind" ? "AAA" : "BBB",
                    value: variant == "body" ? "运行" : "待机", id: variant == "window" ? 22 : 9,
                    extra: variant == "row" ? "\nRow 北区水量" : "", coverage: variant == "coverage" ? "部分" : "",
                    image: image))
            #expect(s.next(at: 3) != nil, "\(variant)")
        }
    }
}

extension EngineContinuityTests {
    @Test("AppKit 标题栏可能同步暴露末尾的静态文字，独立改变正文时仍要读")
    func nativeTitleBar() throws {
        for state in ["BAA", "ABB"] {
            var session = Session()
            session.start(Mission("跟进变化", feedback: .continuous), at: 0)
            session.observe(mirrored(0, "AAA", extra: "\nStaticText 东岸风速"))
            let baseline = session.next(at: 0)
            session.complete(try #require(baseline), reply: "开始", at: 0.2)
            let mirror = state == "BAA" ? "北区水量" : "东岸风速"
            session.observe(mirrored(1, state, extra: "\nStaticText " + mirror))
            let job = session.next(at: 1)
            session.complete(try #require(job), reply: "标题切换到北区水量", at: 1.2)
            var independent = session
            session.observe(mirrored(2, "BBB", extra: "\nStaticText 北区水量"))
            #expect(session.next(at: 2.1) == nil)
            independent.observe(mirrored(2, "BBB", extra: "\nStaticText 其他区域"))
            #expect(independent.next(at: 2.1) != nil)
        }
    }
}

extension EngineContinuityTests {
    @Test("标题在同一帧中出现多份时，主脑和复核都只收到一组对照，独立变化的正文照常提供")
    func oneTitlePair() throws {
        for (from, to, mixed) in [("AAA", "ABB", false), ("AAA", "BBB", false), ("BAA", "BBB", true)] {
            var s = Session()
            s.start(Mission("关注变化", feedback: .continuous), at: 0)
            let first = from.hasPrefix("B") ? "北区水量" : "东岸风速"
            let last = to.hasPrefix("B") ? "北区水量" : "东岸风速"
            s.observe(mirrored(0, from, extra: "\nStaticText " + first))
            let p = s.next(at: 0)
            s.complete(try #require(p), reply: "开始", at: 0.2)
            s.observe(mirrored(1, to, value: mixed ? "运转" : "待机", extra: "\nStaticText " + last))
            let q = s.next(at: 1)
            let job = try #require(q)
            for text in [job.evidence, job.reviewEvidence, job.prompt.input] {
                #expect(text.components(separatedBy: "东岸风速").count == 2)
                #expect(text.components(separatedBy: "北区水量").count == 2)
                #expect(!text.contains("Group ") && !text.contains("WebArea "))
                #expect(text.contains("标题") && text.contains("设备 运转") == mixed)
            }
        }
    }
}

extension EngineContinuityTests {
    @Test("已报告的标题副本与正文一起刷新时，只把新的正文送去判断。未发布则两部分都保留", arguments: [false, true])
    func titleWithNewContent(_ published: Bool) throws {
        var s = Session()
        s.start(Mission("跟进变化", feedback: .continuous), at: 0)
        s.observe(mirrored(0, "AAA"))
        let first = s.next(at: 0)
        s.complete(try #require(first), reply: "开始", at: 0.2)
        s.observe(mirrored(1, "BAA"))
        let next = s.next(at: 1)
        s.complete(try #require(next), reply: published ? "标题切换到北区水量" : "@silent", at: 1.2)
        s.observe(mirrored(2, "BBB", value: "运转"))
        let p = s.next(at: 2)
        let job = try #require(p)
        #expect(job.observation.text.contains("北区水量"))
        for text in [job.evidence, job.reviewEvidence, job.prompt.input] {
            #expect(text.contains("设备 运转") && text.contains("设备 待机"))
            #expect(text.contains("北区水量") == !published && text.contains("东岸风速") == !published)
        }
    }
}
