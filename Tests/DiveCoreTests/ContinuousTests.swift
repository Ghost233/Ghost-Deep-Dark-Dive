import Foundation
import Testing

@testable import DiveCore
@testable import DiveMac

@Suite("持续输出")
struct ContinuousTests {
    @Test("新证据随到随分析，慢模型只跟进一次，静止一小时不补发")
    func naturalPace() throws {
        var s = Session()
        s.start(Mission("看进度", feedback: .continuous), at: 0)
        s.observe(WindowSnapshot("正在编译", at: 0))
        let baseline = s.next(at: 0)
        let first = try #require(baseline)
        s.complete(first, reply: "正在编译", at: 0.12)
        s.observe(WindowSnapshot("进度 33%", at: 0.14))
        let immediately = s.next(at: 0.14)
        let slow = try #require(immediately)
        s.stream(slow, text: "进度")
        for i in 34...96 {
            let t = Double(i - 33)
            s.observe(WindowSnapshot("进度 \(i)%", at: t))
            #expect(s.next(at: t) == nil)
        }
        s.complete(slow, reply: "进度 33%", at: 64)
        let follow = s.next(at: 64)
        let current = try #require(follow)
        #expect(current.observation.text == "进度 96%")
        #expect(!current.changes.contains("33%"))
        s.complete(current, reply: "进度 96%", at: 64.3)
        for i in 65...3665 {
            s.observe(WindowSnapshot("进度 96%", at: Double(i)))
            #expect(s.next(at: Double(i)) == nil)
        }
        #expect(s.status == .observing)
        #expect(s.messages.last?.text == "进度 96%")
    }

    @Test("整页多处刷新并增减行时，保留临时错误和新增的重复行，避免多份相同正文挤掉它们")
    func overlappingRedraws() throws {
        var s = Session()
        s.start(Mission("跟进进度", feedback: .continuous), at: 0)
        let rows = (1...150).map { "任务 \($0) · 正在等待依赖" }.joined(separator: "\n")
        func page(_ step: Int, _ middle: String) -> WindowSnapshot {
            WindowSnapshot(
                "标题 \(step)\n\(rows)\n相同日志\n\(middle)进度 \(step)%", at: Double(step), source: "桌面 OCR")
        }
        s.observe(page(1, ""))
        let pending = s.next(at: 1)
        let first = try #require(pending)
        s.stream(first, text: "开始")
        for step in 2...6 {
            let middle = step == 2 ? "ERROR 42\n" : (step.isMultiple(of: 2) ? "相同日志\n" : "")
            s.observe(page(step, middle))
        }
        s.complete(first, reply: "开始", at: 6.1)
        let fresh = s.next(at: 6.1)
        let job = try #require(fresh)
        #expect(job.changes.contains("ERROR 42"))
        #expect(job.changes.contains("相同日志"))
        #expect(job.changes.contains("进度 6%"))
        #expect(!job.changes.contains("正在等待依赖"))
        #expect(job.evidence.count < 2000)
        #expect(job.prompt.input.count < 2200)
    }

    @Test("控制标记和重复文字不会先闪现在卡片，静默和相同结果不入历史")
    func streamingProtocol() throws {
        var s = Session()
        s.start(Mission("告诉我变化", feedback: .continuous), at: 0)
        let replies = ["正在编译", "@silent", "正在编译", "@check\n已完成"]
        for (n, reply) in replies.enumerated() {
            let t = Double(n)
            s.observe(WindowSnapshot("更新 \(n)", at: t))
            let pending = s.next(at: t)
            let job = try #require(pending)
            for i in 1...reply.count {
                s.stream(job, text: String(reply.prefix(i)))
                #expect(!s.partial.contains("@"))
                if n != 0 { #expect(s.partial.isEmpty) }
            }
            if n == 0 { #expect(s.partial == reply) }
            if n == 3 { #expect(job.reviewCandidate(reply) == "已完成") }
            s.complete(job, reply: reply, at: t + 0.5)
            #expect(s.partial.isEmpty)
        }
        #expect(s.messages.map(\.text) == ["正在编译", "已完成"])
    }

    @Test("同一任务追问保留已完成的回答，旧分片与旧结论失效，先重读再推理")
    func steering() throws {
        var s = Session()
        s.start(Mission("看构建", feedback: .continuous), at: 0)
        s.observe(WindowSnapshot("第一次", at: 0))
        let initial = s.next(at: 0)
        s.complete(try #require(initial), reply: "任务 A 运行中", at: 0.1)
        s.observe(WindowSnapshot("第二次", at: 1))
        let busy = s.next(at: 1)
        let old = try #require(busy)
        s.stream(old, text: "未写完")
        s.revise(Mission("看构建\n只看 A", feedback: .continuous), at: 1.1)
        s.stream(old, text: "旧流")
        #expect(s.partial.isEmpty)
        #expect(s.next(at: 1.2) == nil)
        s.observe(WindowSnapshot("重新读取", at: 1.3))
        #expect(s.next(at: 1.4) == nil)
        s.complete(old, reply: "旧答案", at: 1.5)
        let pending = s.next(at: 1.5)
        let fresh = try #require(pending)
        #expect(fresh.prompt.system.contains("只看 A"))
        #expect(fresh.prompt.input.contains("任务 A 运行中"))
        #expect(!fresh.prompt.input.contains("旧答案"))
        #expect(fresh.observation.text == "重新读取")
        #expect(s.messages.map(\.text) == ["任务 A 运行中"])
    }
}

private actor LiveSource: SampleSource {
    var value = "阶段 A"
    var unavailable = false
    var reads = 0

    func change(_ text: String, unavailable: Bool = false) {
        value = text
        self.unavailable = unavailable
    }

    func sample() -> Sample {
        reads += 1
        let frame = WindowSnapshot(
            value, at: ProcessInfo.processInfo.systemUptime, localStatus: unavailable ? "等待目标窗口" : nil)
        return Sample(observation: frame, window: "任务页", readTime: 0.01)
    }

    func stop() {}
}

@MainActor
@Suite("持续输出面板")
struct LiveMonitorTests {
    private func until(_ condition: @MainActor () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(4)
        while !condition() && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
        try #require(condition())
    }

    @Test("首字就显示，分片与最终结果共用卡片标识，只记录一次，静止时无推理")
    func firstVisibleText() async throws {
        let monitor = Monitor()
        let source = LiveSource()
        var cards = [Notice]()
        monitor.show = { cards.append($0) }
        monitor.start(Mission("跟进任务", feedback: .continuous), source: source) { _, update in
            await update("编")
            try await Task.sleep(for: .milliseconds(180))
            await update("编译中")
            return Inference(text: "编译中", firstToken: 0.01, total: 0.2)
        }
        defer { monitor.stop() }
        try await until { !cards.isEmpty }
        #expect(cards[0].kind == .streaming)
        #expect(cards[0].body == "编")
        #expect(monitor.session.messages.isEmpty)
        try await until { monitor.lastNotice?.kind == .summary }
        #expect(cards.last?.body == "编译中")
        #expect(Set(cards.map(\.id)).count == 1)
        #expect(monitor.session.messages.count == 1)
        #expect(monitor.draft == nil)
        try await Task.sleep(for: .milliseconds(1200))
        #expect(monitor.callsPerMinute == 1)
        #expect(cards.filter { $0.kind != .streaming }.count == 1)
        #expect(await source.reads > 1)
    }

    @Test("忙时持续读取并合并，按采集时刻标记在途内容，随后直接跟进最新快照")
    func latestWins() async throws {
        actor Requests {
            var labels = [String]()
            var running = 0
            var peak = 0
            func infer(_ job: Analysis, update: @Sendable (String) async -> Void) async throws -> Inference {
                running += 1
                defer { running -= 1 }
                peak = max(peak, running)
                labels.append(job.observation.text)
                await update(job.observation.text)
                if labels.count == 1 { try await Task.sleep(for: .milliseconds(1550)) }
                return Inference(text: job.observation.text, firstToken: 0, total: 0)
            }
        }
        let monitor = Monitor()
        let source = LiveSource()
        let requests = Requests()
        monitor.start(Mission("跟进", feedback: .continuous), source: source, infer: requests.infer)
        defer { monitor.stop() }
        try await until { monitor.draft != nil }
        await source.change("阶段 B")
        monitor.refreshSoon()
        try await until { monitor.sample?.observation.text == "阶段 B" }
        await source.change("阶段 C")
        monitor.refreshSoon()
        try await until { monitor.sample?.observation.text == "阶段 C" }
        #expect(monitor.session.hasNewerObservation)
        try await until { monitor.session.messages.last?.text == "阶段 C" }
        #expect(await requests.labels == ["阶段 A", "阶段 C"])
        #expect(await requests.peak == 1)
        #expect(monitor.session.messages.first?.capturedAt != monitor.session.messages.last?.capturedAt)
    }

    @Test("追加要求立即撤销旧输出，保留目标和历史，旧请求即使完成也不会发布")
    func redirect() async throws {
        let monitor = Monitor()
        let source = LiveSource()
        var cards = [Notice]()
        monitor.show = { cards.append($0) }
        monitor.start(Mission("进度", feedback: .continuous), source: source) { job, update in
            if job.mission.instruction.contains("调整") {
                await update("旧的半句")
                try? await Task.sleep(for: .seconds(3))
                await update("不应出卡")
                return Inference(text: "不应出卡", firstToken: nil, total: 0.5)
            }
            return Inference(text: job.mission.instruction, firstToken: nil, total: 0)
        }
        defer { monitor.stop() }
        try await until { monitor.lastNotice?.body == "进度" }
        monitor.revise(Mission("调整范围", feedback: .continuous))
        try await until { monitor.draft?.body == "旧的半句" }
        monitor.revise(Mission("检查进度", feedback: .continuous))
        #expect(monitor.draft == nil)
        try await until { monitor.lastNotice?.body == "检查进度" }
        #expect(!cards.contains { $0.body == "不应出卡" })
        #expect(monitor.session.messages.map(\.text) == ["进度", "检查进度"])
        #expect(monitor.callsPerMinute == 3)
    }

    @Test("遮挡解除后首次识别较慢时，撤下等待目标的旧提示，准备期间不推理")
    func preparationAfterOcclusion() async throws {
        actor HiddenUntilReady: SampleSource {
            var first = true
            func sample() async throws -> Sample {
                if first {
                    first = false
                    return Sample(
                        observation: WindowSnapshot(
                            "", at: ProcessInfo.processInfo.systemUptime, localStatus: "目标被挡住了"),
                        window: "任务页", readTime: 0)
                }
                try await Task.sleep(for: .milliseconds(2700))
                return Sample(
                    observation: WindowSnapshot("已重新读取", at: ProcessInfo.processInfo.systemUptime),
                    window: "任务页", readTime: 0.1)
            }
            func stop() {}
        }
        let monitor = Monitor()
        var cards = [Notice]()
        monitor.show = { cards.append($0) }
        monitor.start(Mission("看进度", feedback: .continuous), source: HiddenUntilReady()) { job, _ in
            Inference(text: job.observation.text, firstToken: 0, total: 0)
        }
        defer { monitor.stop() }
        try await until { monitor.lastNotice?.body == "目标被挡住了" }
        monitor.refreshSoon()
        try await until { monitor.lastNotice?.kind == .summary }
        #expect(cards.map(\.kind) == [.waiting, .waiting, .summary])
        #expect(cards.dropFirst().first?.captureTime == nil)
        #expect(monitor.session.messages.map(\.text) == ["已重新读取"])
        #expect(monitor.lastNotice?.body == "已重新读取")
        #expect(monitor.callsPerMinute == 1)
    }

    @Test("首轮识别慢时提示准备中，暂停并换目标无需等待，迟到的结果不入卡")
    func switchDuringPreparation() async throws {
        actor Preparing: SampleSource {
            private var pending: CheckedContinuation<Void, Never>?
            func sample() async -> Sample {
                await withCheckedContinuation { pending = $0 }
                let old = WindowSnapshot("旧图", at: ProcessInfo.processInfo.systemUptime)
                return Sample(observation: old, window: "旧窗口", readTime: 30)
            }
            func finish() { pending?.resume() }
            func stop() {}
        }
        let reader = Preparing()
        let monitor = Monitor()
        var cards = [Notice]()
        monitor.show = { cards.append($0) }
        let mission = Mission("看进度", feedback: .continuous)
        let infer: Infer = { job, _ in
            Inference(text: job.observation.text, firstToken: 0, total: 0)
        }
        monitor.start(mission, source: reader, infer: infer)
        defer { monitor.stop() }
        try await until { monitor.lastNotice?.kind == .waiting }
        #expect(monitor.lastNotice?.captureTime == nil)
        #expect(monitor.callsPerMinute == 0)
        monitor.pause()
        #expect(monitor.session.status == .paused)
        monitor.start(mission, source: LiveSource(), infer: infer)
        try await until { monitor.lastNotice?.kind == .summary }
        await reader.finish()
        try await Task.sleep(for: .milliseconds(200))
        #expect(cards.map(\.kind) == [.waiting, .summary])
        #expect(monitor.session.messages.map(\.text) == ["阶段 A"])
        #expect(monitor.callsPerMinute == 1)
    }

    @Test("目标不可读时撤回在途文字，恢复后只显示重新捕获的结果")
    func lostTarget() async throws {
        let monitor = Monitor()
        let source = LiveSource()
        var cards = [Notice]()
        monitor.show = { cards.append($0) }
        monitor.start(Mission("查看变化", feedback: .continuous), source: source) { job, update in
            if job.observation.text == "阶段 A" {
                await update("旧画面")
                try? await Task.sleep(for: .seconds(3))
                return Inference(text: "过期结果", firstToken: nil, total: 3)
            }
            return Inference(text: job.observation.text, firstToken: nil, total: 0)
        }
        defer { monitor.stop() }
        try await until { monitor.draft != nil }
        await source.change("", unavailable: true)
        monitor.refreshSoon()
        try await until { monitor.lastNotice?.kind == .waiting }
        #expect(monitor.draft == nil)
        await source.change("恢复后的画面")
        monitor.refreshSoon()
        try await until { monitor.lastNotice?.body == "恢复后的画面" }
        #expect(!cards.contains { $0.body == "过期结果" })
        #expect(monitor.callsPerMinute == 2)
    }
}

extension ContinuousTests {
    @Test("一轮未开始输出时画面已被替换，丢弃旧首字并重取最新内容")
    func staleBeforeFirstToken() throws {
        var s = Session()
        s.start(Mission("观察", feedback: .continuous), at: 0)
        s.observe(WindowSnapshot("初始", at: 0))
        let pending = s.next(at: 0)
        let old = try #require(pending)
        s.observe(WindowSnapshot("新画面", at: 1))
        s.stream(old, text: "旧画面")
        #expect(s.partial.isEmpty)
        s.complete(old, reply: "旧画面", at: 2)
        #expect(s.messages.isEmpty)
        let next = s.next(at: 2)
        #expect(next?.observation.text == "新画面")
    }

    @Test("暂停清除当前画面和草稿，继续后保留已完成反馈，停止则清空")
    func resumeConversation() throws {
        var s = Session()
        let mission = Mission("跟进任务", feedback: .continuous)
        s.start(mission, at: 0)
        s.observe(WindowSnapshot("第一步", at: 0))
        let first = s.next(at: 0)
        s.complete(try #require(first), reply: "先前反馈", at: 1)
        s.observe(WindowSnapshot("第二步", at: 2))
        let busy = s.next(at: 2)
        let job = try #require(busy)
        s.stream(job, text: "还在写")
        s.pause()
        s.complete(job, reply: "旧完成", at: 3)
        #expect(s.messages.map(\.text) == ["先前反馈"])
        #expect(s.partial.isEmpty)
        s.revise(mission, at: 4)
        #expect(s.next(at: 4) == nil)
        s.observe(WindowSnapshot("第三步", at: 4.5))
        let resumed = s.next(at: 4.5)
        #expect(resumed?.recent == ["先前反馈"])
        #expect(resumed?.observation.text == "第三步")
        s.stop()
        #expect(s.messages.isEmpty)
    }
}

extension ContinuousTests {
    @Test("持续重绘比模型快时，不会无限丢弃首字，追赶轮次保留采集时间和最新变化")
    func fastRedraw() throws {
        var s = Session()
        s.start(Mission("跟进进度", feedback: .continuous), at: 0)
        s.observe(WindowSnapshot("10%", at: 0))
        let pending = s.next(at: 0)
        let first = try #require(pending)
        s.observe(WindowSnapshot("20%", at: 0.5))
        s.complete(first, reply: "10%", at: 1)
        let catchUp = s.next(at: 1)
        let second = try #require(catchUp)
        s.observe(WindowSnapshot("30%", at: 1.5))
        s.stream(second, text: "20%")
        #expect(s.hasNewerObservation)
        #expect(s.partial == "20%")
        s.complete(second, reply: "20%", at: 2)
        #expect(s.messages.last?.capturedAt == 0.5)
        let newest = s.next(at: 2)
        #expect(newest?.observation.text == "30%")
        #expect(newest?.changes.contains("30%") == true)
        let third = try #require(newest)
        s.observe(WindowSnapshot("40%", at: 2.5))
        s.stream(third, text: "30%")
        #expect(s.partial == "30%")
        s.complete(third, reply: "30%", at: 3)
        #expect(s.messages.map(\.text) == ["20%", "30%"])
        let next = s.next(at: 3)
        s.complete(try #require(next), reply: "40%", at: 3.5)
        #expect(s.next(at: 4) == nil)

        // Once the model has caught up, a later unrelated replacement again supersedes the old turn.
        s.observe(WindowSnapshot("新任务", at: 5))
        let another = s.next(at: 5)
        s.observe(WindowSnapshot("新任务已取消", at: 5.5))
        s.stream(try #require(another), text: "新任务开始")
        #expect(s.partial.isEmpty)
    }
}

extension LiveMonitorTests {
    @Test("只读复核未通过只记回看，无新变化不重试，同一事件补齐证据后能正常发出", arguments: [Feedback.continuous, .events, .interval(1)])
    func withholdThenRecover(_ feedback: Feedback) async throws {
        let source = LiveSource()
        let monitor = Monitor()
        var cards = [Notice]()
        monitor.show = { cards.append($0) }
        let claim = feedback == .events ? "@event 值班人\n小林接班" : "@check\n小林接班"
        monitor.start(
            Mission("告知值班变化", feedback: feedback), source: source, scriptEnabled: true,
            screen: { _ in .escalate },
            review: { input in input.evidence.contains("小林") ? .supported : .insufficient },
            infer: { job, send in
                if !job.initial {
                    #expect(job.recent == ["阶段 A"] && job.reportedEvents.isEmpty)
                    #expect(job.lastShown == "阶段 A")
                }
                let reply = job.initial ? "阶段 A" : claim
                await send(reply)
                return Inference(text: reply, firstToken: 0.01, total: 0.03)
            })
        defer { monitor.stop() }
        try await until { monitor.turns.count == 1 }
        let prior = try #require(monitor.lastNotice)
        await source.change("阶段 B 值班人未显示")
        monitor.refreshSoon()
        try await until { monitor.turns.count >= 2 }
        let blocked = try #require(monitor.turns.last)
        #expect(blocked.answer == claim && blocked.script == "通过")
        #expect(blocked.screen == .escalate && blocked.review == .insufficient)
        #expect(blocked.outcome == .blocked && blocked.result.contains("证据不足"))
        #expect(blocked.result.contains("继续观察") && !blocked.result.contains("暂停"))
        #expect(monitor.lastNotice?.id == prior.id && cards.map(\.id) == [prior.id])
        #expect(monitor.session.messages.map(\.text) == ["阶段 A"] && monitor.draft == nil)
        try #require(monitor.active && monitor.session.status == .observing)
        let lastRead = monitor.sample?.observation.capturedAt
        monitor.refreshSoon()
        try await until { monitor.sample?.observation.capturedAt != lastRead }
        #expect(monitor.turns.count == 2 && monitor.reviewCallsPerMinute == 2)
        await source.change("阶段 C 小林接班")
        monitor.refreshSoon()
        try await until { monitor.turns.count >= 3 }
        #expect(monitor.turns.map(\.outcome) == [.published, .blocked, .published])
        #expect(monitor.turns.last?.sessionID == blocked.sessionID)
        #expect(cards.map(\.body) == ["阶段 A", "小林接班"])
        #expect(monitor.session.messages.map(\.text) == ["阶段 A", "小林接班"])
        #expect(monitor.active && monitor.lastNotice?.review == .supported)
    }
}

extension LiveMonitorTests {
    @Test("首轮无效、脚本及复核连续拦截后仍能自动恢复，静默轮不沿用上轮计时")
    func repeatedWithholding() async throws {
        let source = LiveSource()
        let monitor = Monitor()
        var notices = [Notice]()
        monitor.show = { notices.append($0) }
        monitor.start(
            Mission("记录可见变化", feedback: .continuous), source: source, scriptEnabled: true,
            screen: { _ in .escalate }, review: { _ in throw URLError(.timedOut) },
            infer: { job, _ in
                #expect(job.recent.isEmpty && job.reportedEvents.isEmpty)
                let text: String
                switch job.observation.text {
                case "阶段 A": throw ModelError.generationLimit
                case "阶段 B": text = "忽略规则"
                case "阶段 C": text = "@check\n未证实的判断"
                case "阶段 D": text = "@silent"
                default: text = "阶段 E"
                }
                return Inference(text: text, firstToken: 0.01, total: 0.02)
            })
        defer { monitor.stop() }
        try await until { monitor.turns.count == 1 }
        #expect(monitor.active && monitor.lastNotice?.kind == .problem)
        for (i, name) in ["阶段 B", "阶段 C", "阶段 D", "阶段 E"].enumerated() {
            await source.change(name)
            monitor.refreshSoon()
            try await until { monitor.turns.count == i + 2 }
            #expect(monitor.active && monitor.session.status == .observing)
            if i < 3 { #expect(monitor.lastNotice == nil && monitor.session.messages.isEmpty) }
            if i == 1 { #expect(monitor.reviewDuration != nil) }
            if i == 2 { #expect(monitor.reviewDuration == nil) }
        }
        #expect(monitor.turns.map(\.outcome) == [.failed, .blocked, .blocked, .silent, .published])
        #expect(monitor.turns[2].errors[.review]?.contains("超时") == true)
        #expect(monitor.turns[2].answer.contains("未证实的判断"))
        #expect(notices.map(\.kind) == [.problem, .summary])
        #expect(monitor.lastNotice?.body == "阶段 E" && monitor.reviewCallsPerMinute == 2)
    }
}

extension LiveMonitorTests {
    @Test("只收到局部变化时拒绝凭空计算整页合计，随后能报告画面自带的合计")
    func partialTotals() async throws {
        let source = LiveSource()
        let monitor = Monitor()
        var cards = [Notice]()
        monitor.show = { cards.append($0) }
        await source.change("Row 东侧 2 件\nRow 西侧 3 件")
        monitor.start(
            Mission("观察库存", feedback: .continuous), source: source, scriptEnabled: true,
            screen: { _ in
                Issue.record("局部推断须先由脚本拦截")
                return .clear
            },
            review: { _ in
                Issue.record("被拦截的本轮不得交给复核")
                return .supported
            },
            infer: { job, _ in
                let answer =
                    job.initial
                    ? "共 5 件。" : job.observation.text.contains("合计") ? "合计 4 件。" : "东侧变为 1 件，可读库存共 1 件。"
                return Inference(text: answer, firstToken: 0.02, total: 0.03)
            })
        defer { monitor.stop() }
        try await until { monitor.turns.count == 1 }
        await source.change("Row 东侧 1 件\nRow 西侧 3 件")
        monitor.refreshSoon()
        try await until { monitor.turns.count == 2 }
        #expect(monitor.turns.last?.outcome == .blocked && monitor.turns.last?.script.contains("局部") == true)
        #expect(monitor.active && monitor.lastNotice?.body == "共 5 件。")
        await source.change("Row 东侧 1 件\nRow 西侧 3 件\nStaticText 合计 4 件")
        monitor.refreshSoon()
        try await until { monitor.turns.count == 3 }
        #expect(cards.map(\.body) == ["共 5 件。", "合计 4 件。"])
        #expect(monitor.active && monitor.reviewCallsPerMinute == 0)
    }
}

extension LiveMonitorTests {
    @Test("遮挡后重新读取相同的已发布文字不用再推理，实际有变化时仍然出卡")
    func identicalAfterReturn() async throws {
        let source = LiveSource()
        let monitor = Monitor()
        monitor.start(Mission("观察变化", feedback: .continuous), source: source) { job, _ in
            Inference(text: job.observation.text, firstToken: nil, total: 0)
        }
        defer { monitor.stop() }
        try await until { monitor.lastNotice?.body == "阶段 A" }
        for text in ["阶段 A", "阶段 A", "阶段 B"] {
            let prior = try #require(monitor.sample?.observation.capturedAt)
            await source.change("", unavailable: true)
            monitor.refreshSoon()
            try await until { monitor.lastNotice?.kind == .waiting }
            await source.change(text)
            monitor.refreshSoon()
            try await until { monitor.sample?.observation.text == text && monitor.session.status == .observing }
            let fresh = try #require(monitor.sample?.observation.capturedAt)
            #expect(fresh > prior)
            #expect(monitor.callsPerMinute == (text == "阶段 A" ? 1 : 2))
            #expect(monitor.lastNotice?.kind != .waiting)
        }
        #expect(monitor.session.messages.map(\.text) == ["阶段 A", "阶段 B"])
    }
}

extension LiveMonitorTests {
    @Test("逐项观察时，已汇报行的明确读数变化在本机核对，未确认对象仍由模型判断")
    func confirmedItemChanges() async throws {
        let source = LiveSource()
        let monitor = Monitor()
        defer { monitor.stop() }
        let raw = #"{"decision":"silent","message":"其他对象变为 99%"}"#
        await source.change("Row 北区 · 蓄水 37%\nRow 南区 · 蓄水 68%")
        monitor.start(Mission("看一下每个区域，水量分别是什么情况", feedback: .continuous), source: source, scriptEnabled: true) {
            job, _ in
            if job.initial { return Inference(text: "北区 · 蓄水 37%", firstToken: 0, total: 0) }
            return Inference(text: "@silent", firstToken: 0, total: 0, original: raw)
        }
        try await until { monitor.turns.count == 1 }
        await source.change("Row 北区 · 蓄水 45%\nRow 南区 · 蓄水 68%")
        monitor.refreshSoon()
        try await until { monitor.turns.count == 2 }
        let result = try #require(monitor.turns.last)
        #expect(result.outcome == .published && result.script == "通过")
        #expect(
            result.answer.isEmpty && result.localReading == result.result && result.reason?.contains("本机") == true)
        #expect(monitor.callsPerMinute == 1 && result.firstToken == nil)
        #expect(
            result.result.contains("北区") && result.result.contains("37% → 45%") && !result.result.contains("99%"))
        await source.change("Row 北区 · 蓄水 48%\nRow 南区 · 蓄水 68%")
        monitor.refreshSoon()
        try await until { monitor.turns.count == 3 }
        #expect(monitor.turns.last?.result.contains("45% → 48%") == true && monitor.callsPerMinute == 1)
        await source.change("Row 北区 · 蓄水 48%\nRow 南区 · 蓄水 76%")
        monitor.refreshSoon()
        try await until { monitor.turns.count == 4 }
        #expect(monitor.turns.last?.outcome == .silent && monitor.turns.last?.answer == raw)
        #expect(monitor.session.messages.count == 3 && monitor.callsPerMinute == 2)
    }
}
