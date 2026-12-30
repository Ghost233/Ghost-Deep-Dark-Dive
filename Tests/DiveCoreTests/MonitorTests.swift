import DiveCore
import Foundation
import Testing

@testable import DiveMac

@MainActor func waitForMonitor(_ condition: @MainActor () -> Bool) async throws {
    let limit = ContinuousClock.now + .seconds(4)
    while !condition(), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(20)) }
    try #require(condition())
}

private actor FixtureReader: SampleSource {
    var stopped = false
    func sample() -> Sample {
        Sample(
            observation: WindowSnapshot("任务 B 编译中", at: ProcessInfo.processInfo.systemUptime),
            window: "测试 · 任务", readTime: 0.02)
    }
    func stop() { stopped = true }
}

@Suite("摘要卡片")
@MainActor
struct MonitorTests {
    @Test(
        "主脑、快筛、复核迟到时，已失效的回答不得进入浮窗和记忆",
        arguments: [TurnRecord.Stage.model, .screen, .review], ["换窗", "改指令", "暂停", "停止"])
    func retireWhileWaiting(_ stage: TurnRecord.Stage, _ change: String) async throws {
        @MainActor final class Gate {
            var pending: CheckedContinuation<Void, Never>?
            func hold() async { await withCheckedContinuation { pending = $0 } }
            func release() {
                pending?.resume()
                pending = nil
            }
        }
        let gate = Gate()
        let monitor = Monitor(keepTurnsAfterStop: true)
        var delivered = [String]()
        monitor.show = { delivered.append($0.body) }
        let infer: Infer = { job, update in
            if job.mission.instruction == "旧要求" {
                if stage == .model { await gate.hold() }
                await update("旧分片")
                return Inference(text: "@check\n旧结果", firstToken: 0, total: 1)
            }
            return Inference(text: "新回答", firstToken: 0, total: 0)
        }
        monitor.start(
            Mission("旧要求", feedback: .continuous), source: FixtureReader(), target: "甲", scriptEnabled: true,
            screen: { _ in
                if stage == .screen { await gate.hold() }
                return .escalate
            },
            review: { _ in
                if stage == .review { await gate.hold() }
                return .supported
            }, infer: infer)
        defer {
            gate.release()
            monitor.stop()
        }
        try await waitForMonitor { gate.pending != nil }
        let fresh = Mission("新要求", feedback: .continuous)
        switch change {
        case "换窗":
            monitor.stop(reason: "已切换观察目标")
            monitor.start(fresh, source: FixtureReader(), target: "乙", infer: infer)
        case "改指令":
            monitor.beginRevision()
            monitor.revise(fresh)
        case "暂停": monitor.pause()
        default: monitor.stop()
        }
        let old = try #require(monitor.turns.first)
        #expect(old.stage == stage && old.outcome == .discarded && old.reason != nil)
        gate.release()
        await monitor.finishCancelledRequest()
        if monitor.active {
            try await waitForMonitor { monitor.turns.count == 2 }
            #expect(delivered == ["新回答"] && monitor.session.messages.map(\.text) == delivered)
            #expect((monitor.turns.last?.sessionID == old.sessionID) == (change == "改指令"))
        } else {
            #expect(delivered.isEmpty && monitor.session.messages.isEmpty && monitor.lastNotice == nil)
        }
        #expect(monitor.draft == nil && !monitor.reviewing)
    }

    @Test("画面唤醒独立于轮询，推理时连续变化只接续最后一帧")
    func liveFrameWakeup() async throws {
        actor Board: SampleSource {
            let signal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            nonisolated var updates: AsyncStream<Void>? { signal.stream }
            var value = "A"
            var requests = [String]()
            var peak = 0
            var active = 0
            func redraw(_ value: String) {
                self.value = value
                signal.continuation.yield(())
            }
            func stop() { signal.continuation.finish() }
            func sample() -> Sample {
                Sample(
                    observation: WindowSnapshot(value, at: ProcessInfo.processInfo.systemUptime),
                    window: "W", readTime: 0, visualChanged: true)
            }
            func infer(_ value: String) async throws -> Inference {
                active += 1
                defer { active -= 1 }
                peak = max(peak, active)
                requests.append(value)
                if value == "B" { try await Task.sleep(for: .milliseconds(170)) }
                return Inference(text: value, firstToken: 0, total: 0)
            }
        }
        let board = Board()
        let monitor = Monitor()
        monitor.start(Mission("实时读取", feedback: .continuous), source: board) { job, _ in
            try await board.infer(job.observation.text)
        }
        defer { monitor.stop() }
        try await waitForMonitor { monitor.lastNotice?.body == "A" }
        let start = ContinuousClock.now
        await board.redraw("B")
        try await waitForMonitor { monitor.session.status == .analyzing }
        await board.redraw("C")
        await board.redraw("D")
        try await waitForMonitor { monitor.lastNotice?.body == "D" }
        #expect(ContinuousClock.now - start < .milliseconds(750))
        #expect(await board.requests == ["A", "B", "D"])
        #expect(await board.peak == 1)
        let stale = monitor.turns[1]
        #expect(stale.stage == .publish && stale.outcome == .discarded)
        #expect(stale.sampleRevision == 2 && stale.finalRevision >= 3)
        #expect(stale.reason?.contains("文字已更新") == true)
        monitor.beginRevision()
        await board.redraw("E")
        await board.redraw("F")
        try await Task.sleep(for: .milliseconds(60))
        #expect(monitor.active && monitor.lastNotice?.body == "D")
        #expect(await board.requests == ["A", "B", "D"])
        monitor.revise(Mission("实时读取\n再看一次", feedback: .continuous))
        try await waitForMonitor { monitor.lastNotice?.body == "F" }
        #expect(await board.requests == ["A", "B", "D", "F"])
        monitor.pause()
        await board.redraw("G")
        try await Task.sleep(for: .milliseconds(40))
        #expect(monitor.sample == nil)
    }

    @Test("回顾中的介入建议过期时，只核对独立事实，原答只留回看", arguments: [false, true])
    func mixedSnapshot(structured: Bool) async throws {
        actor Board: SampleSource {
            var frame: UInt8 = 1
            let signal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            nonisolated var updates: AsyncStream<Void>? { signal.stream }
            func set(_ number: UInt8) {
                frame = number
                signal.continuation.yield()
            }
            func sample() -> Sample {
                let now = ProcessInfo.processInfo.systemUptime
                let image = WindowSnapshot(
                    "StaticText 温度 23°C\nStaticText 采样 \(frame)", at: now, source: "AX + 画面",
                    jpeg: Data([frame]), hasTextEvidence: true, windowIDs: [8], displayedAt: now)
                return Sample(observation: image, window: "W", readTime: 0, visualChanged: true)
            }
            func stop() {}
        }
        let board = Board()
        let monitor = Monitor()
        let gate = AsyncStream<Void>.makeStream()
        let fact = structured ? "当时正在采样 3" : "温度 23°C"
        let mixed = fact + "。需要用户介入。"
        monitor.start(
            Mission("关注仪表", feedback: .continuous), source: board, scriptEnabled: true,
            screen: { input in
                #expect(input.answer == fact)
                return structured ? .clear : .escalate
            },
            review: { input in
                #expect(input.answer == fact)
                if structured {
                    #expect(input.evidence.contains("采样 3") && !input.evidence.contains("采样 4"))
                }
                return .supported
            },
            infer: { job, _ in
                for await _ in gate.stream { break }
                return Inference(
                    text: job.retrospective ? mixed : "需要用户介入。", firstToken: nil, total: 0,
                    sampledFacts: job.retrospective && structured ? fact : nil)
            })
        defer {
            gate.continuation.finish()
            monitor.stop()
        }
        func redraw(_ value: UInt8) async throws {
            await board.set(value)
            try await waitForMonitor { monitor.sample?.observation.jpeg == Data([value]) }
        }
        try await waitForMonitor { monitor.callsPerMinute == 1 }
        try await redraw(2)
        try await redraw(3)
        gate.continuation.yield()
        try await waitForMonitor { monitor.catchUpStatus?.label == "取样回顾" }
        #expect(monitor.firstAnswerStatus?.contains("画面已更新") == true)
        try await redraw(4)
        gate.continuation.yield()
        try await waitForMonitor { monitor.turns.count == 2 }
        let second = monitor.turns[1]
        #expect(second.answer == mixed && second.script == "通过" && second.review == .supported)
        #expect(monitor.turns.first?.stage == .proposal)
        #expect(monitor.turns.first?.reason?.contains("最新依据") == true)
        #expect(monitor.lastNotice?.body == "取样回顾 · " + fact)
        #expect(monitor.lastAnswer?.id == second.id)
        #expect(monitor.firstAnswerStatus == nil)
    }

    @Test("末帧未再变化，原答复核失败后单独的事实只能再核对一次", arguments: [true, false])
    func stableMixedReply(confirmed: Bool) async throws {
        let monitor = Monitor()
        let fact = "正在编译任务 B"
        let original = fact + "\n之前已重试多次。"
        var shown = [String]()
        monitor.show = { shown.append($0.body) }
        monitor.start(
            Mission("读取可见状态", feedback: .continuous, sampledContinuous: true),
            source: FixtureReader(), scriptEnabled: true, screen: { _ in .escalate },
            review: { input in
                #expect(input.answer == original || input.answer == fact)
                return input.answer == fact && confirmed ? .supported : .insufficient
            },
            infer: { _, _ in
                Inference(text: "@check\n" + original, firstToken: 0, total: 0, sampledFacts: fact)
            })
        defer { monitor.stop() }
        try await waitForMonitor { !monitor.turns.isEmpty }
        let turn = try #require(monitor.turns.first)
        #expect(turn.earlierCheck?.contains("insufficient") == true && turn.script == "通过")
        #expect(monitor.reviewCallsPerMinute == 4)
        #expect(turn.outcome == (confirmed ? .published : .blocked))
        #expect(shown == (confirmed ? [fact] : []) && monitor.active)
    }

    @Test("初次汇报和定时无变化均按实际窗口弹卡，停止后采集结束")
    func floatingCard() async throws {
        let source = FixtureReader()
        let monitor = Monitor()
        var cards = [Notice]()
        monitor.show = { cards.append($0) }
        monitor.start(Mission("观察", feedback: .interval(1)), source: source) { _, _ in
            Inference(text: "正在编译", firstToken: 0.02, total: 0.04)
        }
        defer { monitor.stop() }
        try await waitForMonitor { cards.count >= 2 }
        #expect(cards.map(\.body) == ["正在编译", "无变化"])
        #expect(cards.first?.window == "测试 · 任务")
        #expect(monitor.callsPerMinute == 1)
        monitor.stop()
        try await Task.sleep(for: .milliseconds(60))
        #expect(await source.stopped)
        #expect(monitor.sample == nil)
        #expect(monitor.session.messages.isEmpty)
    }

    @Test("首次 OCR 冷启动返回过旧画面时，立即重采，不把旧内容发给模型")
    func coldCapture() async throws {
        actor ColdReader: SampleSource {
            var first = true
            func sample() -> Sample {
                defer { first = false }
                let time = ProcessInfo.processInfo.systemUptime - (first ? 16 : 0)
                return Sample(
                    observation: WindowSnapshot(first ? "旧图" : "新图", at: time),
                    window: "测试", readTime: first ? 16 : 0)
            }
            func stop() {}
        }
        let monitor = Monitor()
        monitor.start(Mission("观察", feedback: .interval(10)), source: ColdReader()) { job, _ in
            Inference(text: job.observation.text, firstToken: 0.01, total: 0.01)
        }
        defer { monitor.stop() }
        try await waitForMonitor { !monitor.turns.isEmpty }
        #expect(monitor.lastNotice?.body == "新图")
        #expect(monitor.callsPerMinute == 1)
    }

    @Test("首次只取到图且下一次采集已到期时，先重读一次，AX 未恢复也能出图", arguments: [true, false])
    func initialVisualFallback(recovered: Bool) async throws {
        actor Source: SampleSource {
            var index = 0
            let recovered: Bool
            init(_ recovered: Bool) { self.recovered = recovered }
            func sample() -> Sample {
                index += 1
                let text = index > 1 && recovered
                let now = ProcessInfo.processInfo.systemUptime
                return Sample(
                    observation: WindowSnapshot(
                        text ? "正文" : "", at: now - 1.4, source: text ? "AX" : "画面",
                        jpeg: text ? nil : Data([UInt8(min(index, 2))])),
                    window: "窗口", readTime: 1.4)
            }
            func stop() {}
        }
        let monitor = Monitor()
        monitor.start(Mission("观察任务进度", feedback: .continuous), source: Source(recovered)) { job, _ in
            let body = job.observation.jpeg.map { "画面\($0.first ?? 0)" } ?? job.observation.text
            return Inference(text: body, firstToken: 0.01, total: 0.01)
        }
        defer { monitor.stop() }
        try await waitForMonitor { !monitor.turns.isEmpty }
        #expect(monitor.callsPerMinute == 1)
        #expect(monitor.lastNotice?.body == (recovered ? "正文" : "画面2"))
    }

    @Test("模型超时显示真实原因，保留最新输入，不误报无变化")
    func timeoutMessage() async throws {
        let monitor = Monitor()
        monitor.start(Mission("查看任务", feedback: .interval(10)), source: FixtureReader()) { _, _ in
            throw URLError(.timedOut)
        }
        defer { monitor.stop() }
        try await waitForMonitor { !monitor.turns.isEmpty }
        #expect(monitor.lastNotice?.kind == .problem)
        #expect(monitor.lastNotice?.body.contains("超时") == true)
        #expect(monitor.sample?.window == "测试 · 任务")
        #expect(monitor.session.messages.isEmpty)
    }

    @Test("桌面找不到目标时给出具体原因，不调用模型，不把不可见称为无变化")
    func occludedDesktop() async throws {
        struct Hidden: SampleSource {
            func sample() async throws -> Sample {
                Sample(
                    observation: WindowSnapshot(
                        "", at: ProcessInfo.processInfo.systemUptime, source: "可见性检查",
                        localStatus: "请将目标切到前台。"), window: "整个桌面", readTime: 0.02)
            }
            func stop() async {}
        }
        let monitor = Monitor()
        var cards = [Notice]()
        monitor.show = { cards.append($0) }
        monitor.start(Mission("汇报任务进度", feedback: .interval(1)), source: Hidden()) { _, _ in
            throw ModelError.invalidReply
        }
        defer { monitor.stop() }
        try await waitForMonitor { cards.count >= 2 }
        #expect(cards.count == 2)
        #expect(cards.allSatisfy { $0.body == "请将目标切到前台。" && $0.kind != .unchanged })
        #expect(monitor.callsPerMinute == 0)
    }
}

extension MonitorTests {
    @Test("普通进度直接出卡，即使指定本机决策模型也不复核")
    func plainSummaryBypassesReview() async throws {
        let monitor = Monitor()
        let review: Reviewer = { _ in
            Issue.record("普通进度不应进入二次判断")
            return .supported
        }
        monitor.start(
            Mission("进度", feedback: .interval(10)), source: FixtureReader(), scriptEnabled: true, review: review
        ) { _, _ in
            Inference(text: "任务 B 正在编译", firstToken: nil, total: 0)
        }
        defer { monitor.stop() }
        try await waitForMonitor { !monitor.turns.isEmpty }
        #expect(monitor.lastNotice?.body == "任务 B 正在编译")
        #expect(monitor.callsPerMinute == 1)
        #expect(monitor.reviewCallsPerMinute == 0)
        #expect(monitor.lastNotice?.review == nil)
    }

    @Test("只读结论与证据矛盾时不发卡，新周期仍按真实画面报告无变化")
    func reviewCard() async throws {
        let monitor = Monitor()
        var cards = [Notice]()
        monitor.show = { cards.append($0) }
        monitor.start(
            Mission("总结任务", feedback: .interval(1)), source: FixtureReader(),
            review: { input in
                #expect(input.task == "总结任务")
                #expect(input.evidence == "任务 B 编译中")
                #expect(input.answer == "B 已完成")
                return .contradicted
            },
            infer: { _, _ in
                Inference(text: "@check\nB 已完成", firstToken: 0.1, total: 0.12, reasoningTokens: 0)
            })
        defer { monitor.stop() }
        try await waitForMonitor { monitor.session.status == .unchanged }
        #expect(cards.map(\.kind) == [.unchanged])
        let turn = try #require(monitor.turns.last)
        #expect(turn.outcome == .blocked && turn.result.contains("第二层") && turn.result.contains("矛盾"))
        #expect(monitor.active && monitor.turns.count == 1)
        #expect(monitor.session.messages.isEmpty && monitor.session.status == .unchanged)
    }

    @Test("只读复核超时或返回无效选项只记回看，手动暂停后旧判断不能出卡")
    func reviewFailureAndCancellation() async throws {
        let monitor = Monitor()
        let mission = Mission("进度", feedback: .interval(10))
        let infer: Infer = { _, _ in Inference(text: "@check\n在编译", firstToken: nil, total: 0.02) }
        monitor.start(
            mission, source: FixtureReader(), review: { _ in throw URLError(.timedOut) }, infer: infer)
        defer { monitor.stop() }
        try await waitForMonitor { !monitor.turns.isEmpty }
        let timeout = try #require(monitor.turns.last)
        #expect(timeout.outcome == .blocked && timeout.result.contains("超时") && timeout.result.contains("第二层"))
        #expect(timeout.errors[.review]?.contains("超时") == true)
        #expect(timeout.stage == .review && timeout.reason?.contains("超时") == true)
        #expect(monitor.active && monitor.lastNotice == nil && monitor.session.messages.isEmpty)
        #expect(monitor.session.status == .observing)
        monitor.start(
            mission, source: FixtureReader(), review: { _ in throw ModelError.invalidReply }, infer: infer)
        try await waitForMonitor { !monitor.turns.isEmpty }
        let invalid = try #require(monitor.turns.last)
        #expect(invalid.outcome == .blocked && invalid.result.contains("有效的复核选项"))
        #expect(monitor.active && monitor.lastNotice == nil)
        #expect(monitor.session.status == .observing && monitor.session.messages.isEmpty)
        monitor.start(
            mission, source: FixtureReader(),
            review: { _ in
                try? await Task.sleep(for: .seconds(1))
                return .supported
            }, infer: infer)
        try await waitForMonitor { monitor.reviewing }
        #expect(monitor.reviewing)
        monitor.pause()
        try await Task.sleep(for: .milliseconds(100))
        #expect(monitor.session.status == .paused)
        #expect(monitor.lastNotice == nil)
        #expect(!monitor.reviewing)
        monitor.start(mission, source: FixtureReader(), infer: infer)
        try await waitForMonitor { !monitor.turns.isEmpty }
        #expect(monitor.lastNotice?.body == "在编译")
        #expect(monitor.lastNotice?.review == nil)
        #expect(monitor.reviewCallsPerMinute == 0)
    }

    @Test("只读生成截断仅丢弃本轮，不反复重试同一份请求")
    func budgetExhausted() async throws {
        let monitor = Monitor()
        monitor.start(Mission("总结", feedback: .interval(10)), source: FixtureReader()) { _, update in
            await update("半句")
            throw ModelError.generationLimit
        }
        defer { monitor.stop() }
        try await waitForMonitor { !monitor.turns.isEmpty }
        #expect(monitor.lastNotice?.kind == .problem)
        #expect(monitor.lastNotice?.body.contains("生成上限") == true)
        #expect(monitor.active && monitor.session.status == .observing)
        #expect(monitor.lastNotice?.body.contains("继续观察") == true)
        #expect(monitor.turns.last?.outcome == .failed)
        var session = monitor.session
        let next = session.next(at: ProcessInfo.processInfo.systemUptime + 60)
        #expect(next == nil)
        #expect(monitor.session.partial.isEmpty)
        #expect(monitor.session.messages.isEmpty)
    }

    @Test("纯图和静默结果不额外调用文本复核")
    func noReviewTarget() async throws {
        struct ImageReader: SampleSource {
            func sample() async throws -> Sample {
                Sample(
                    observation: WindowSnapshot(
                        "屏幕 1 可见应用：测试", at: ProcessInfo.processInfo.systemUptime, source: "桌面画面",
                        jpeg: Data([1, 2, 3])), window: "测试", readTime: 0.02)
            }
            func stop() async {}
        }
        let monitor = Monitor()
        let unexpected: Reviewer = { _ in
            Issue.record("没有可供复核的文字")
            return .supported
        }
        let mission = Mission("通知", feedback: .events)
        monitor.start(mission, source: ImageReader(), review: unexpected) { _, _ in
            Inference(text: "@event 42\n进度 42%", firstToken: nil, total: 0)
        }
        defer { monitor.stop() }
        try await waitForMonitor { !monitor.turns.isEmpty }
        let withheld = try #require(monitor.turns.last)
        #expect(withheld.outcome == .blocked && withheld.result.contains("仅有画面"))
        #expect(monitor.active && monitor.lastNotice == nil && monitor.session.status == .observing)
        #expect(monitor.session.messages.isEmpty)
        monitor.start(mission, source: FixtureReader(), review: unexpected) { _, _ in
            Inference(text: "@silent", firstToken: nil, total: 0)
        }
        try await waitForMonitor { !monitor.turns.isEmpty }
        #expect(monitor.lastNotice?.review == nil)
        #expect(monitor.callsPerMinute == 1)
    }
}

extension MonitorTests {
    @Test("HTTP 计时独立于采样，旧请求结束不能覆盖新一轮，暂停后清除")
    func requestIdentity() async throws {
        let monitor = Monitor()
        monitor.start(Mission("观察", feedback: .continuous), source: FixtureReader()) { _, _ in
            try await Task.sleep(for: .seconds(3))
            throw CancellationError()
        }
        defer { monitor.stop() }
        var first = HTTPActivity(model: "local-a")
        monitor.received(first)
        #expect(monitor.round == 1)
        monitor.revise(Mission("新要求", feedback: .continuous))
        #expect(monitor.http == nil)
        let second = HTTPActivity(model: "local-b")
        monitor.received(second)
        first.advance(.completed)
        monitor.received(first)
        #expect(monitor.http?.id == second.id)
        #expect(monitor.round == 2)
        let previous = HTTPActivity(model: "same", layer: .review)
        let verdict = HTTPActivity(model: "same", layer: .review)
        monitor.received(previous)
        #expect(monitor.http?.layer == .review && monitor.round == 2)
        monitor.received(verdict)
        var late = previous
        late.advance(.completed)
        monitor.received(late)
        #expect(monitor.http?.layer == .review && monitor.round == 2)
        monitor.pause()
        monitor.received(second)
        #expect(monitor.http == nil)
        monitor.stop()
        #expect(monitor.round == 0)
    }
}

extension MonitorTests {
    @Test("条件观察首次建立基线，静默时不把旧记录或等待画面推给用户")
    func initialEvents() async throws {
        struct Source: SampleSource {
            let text: String
            func sample() -> Sample {
                Sample(
                    observation: WindowSnapshot(text, at: ProcessInfo.processInfo.systemUptime), window: "样例",
                    readTime: 0)
            }
            func stop() {}
        }
        for (goal, input) in [
            ("盯着终端，出现新报错就解释原因。", "$ build 1\nERROR 10: old problem\n$ build 2"),
            ("页面有新题就告诉我答案。", "题库加载中…"),
            ("收到新消息再告诉我", "正在连接"),
        ] {
            let monitor = Monitor()
            defer { monitor.stop() }
            monitor.start(Mission(goal, feedback: .events), source: Source(text: input), scriptEnabled: true) {
                job, _ in
                #expect(job.initial && job.prompt.input.contains(input))
                return Inference(text: "@silent", firstToken: 0.1, total: 0.2)
            }
            let limit = ContinuousClock.now + .seconds(2)
            while monitor.lastNotice == nil && ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(monitor.turns.count == 1 && monitor.callsPerMinute == 1)
            #expect(monitor.turns.first?.answer == "@silent")
            #expect(monitor.lastNotice?.body == "已检查当前内容，等待新事件。")
            #expect(monitor.lastNotice?.kind == .summary)
            #expect(monitor.lastAnswer == nil)
            #expect(monitor.firstAnswerStatus?.contains("暂无新提醒") == true)
        }
    }

    @Test("仅停滞提醒以整个可读内容计时，只在基线与到期时调用，计时跳动不重报")
    func idleAlerts() async throws {
        actor Board: SampleSource {
            var number = 0
            func sample() -> Sample {
                number += 1
                return Sample(
                    observation: WindowSnapshot(
                        "Row 当前状态 32% \(number)秒",
                        at: ProcessInfo.processInfo.systemUptime), window: "测试", readTime: 0)
            }
            func stop() {}
        }
        let task = "观察，只在连续 1 秒没进展时提醒我。"
        let monitor = Monitor()
        defer { monitor.stop() }
        var seen = [Notice]()
        monitor.show = { seen.append($0) }
        monitor.start(Mission(task, feedback: .events, idleSeconds: 1), source: Board(), scriptEnabled: true) {
            job, _ in
            if !job.initial { #expect(job.evidence.contains("连续 1 秒没有变化")) }
            return Inference(
                text: job.initial ? "@silent" : "@event idle-1\n已连续 1 秒没有变化。", firstToken: nil, total: 0)
        }
        try await Task.sleep(for: .seconds(2.6))
        #expect(monitor.turns.count == 2 && monitor.callsPerMinute == 2)
        #expect(seen.count == 2 && seen.first?.kind == .summary && seen.last?.kind == .event)
        #expect(seen.last?.body == "已连续 1 秒没有变化。")
    }

    @Test("同样的数值也走主脑和脚本，静默不伪造百分比回复，记录每次原答")
    func numbersDoNotOverrideSilence() async throws {
        actor Meter: SampleSource {
            var count = 0
            var value = 42
            func advance() { value = 78 }
            func sample() -> Sample {
                count += 1
                return Sample(
                    observation: WindowSnapshot(
                        "【构建】\nStaticText 本次构建进度 \(value)%，正在编译。\nStaticText \(count) 秒",
                        at: ProcessInfo.processInfo.systemUptime), window: "窗口", readTime: 0)
            }
            func stop() {}
        }
        let monitor = Monitor()
        var cards = [Notice]()
        monitor.show = { cards.append($0) }
        let meter = Meter()
        monitor.start(Mission("仅汇报当前构建的进度百分比，不要操作。", feedback: .continuous), source: meter, scriptEnabled: true) {
            job, _ in
            Inference(text: job.initial ? "当前进度 42%" : "@silent", firstToken: 0, total: 0)
        }
        defer { monitor.stop() }
        // Exercise a silent second answer, independent of how many polls an initial
        // response spans on a busy host. Concurrent replacement is covered separately.
        try await waitForMonitor { monitor.turns.first?.outcome == .published }
        await meter.advance()
        monitor.refreshSoon()
        try await waitForMonitor { monitor.turns.last?.outcome == .silent }
        #expect(monitor.sample?.observation.text.contains("78%") == true)
        #expect(cards.map(\.body) == ["当前进度 42%"])
        #expect(monitor.callsPerMinute == 2)
        #expect(monitor.turns.map(\.answer) == ["当前进度 42%", "@silent"])
        #expect(monitor.turns.first?.script == "通过")
    }
}

extension MonitorTests {
    @Test("无法解析的原答只留在失败记录，绝不展示原文或把草稿发进防护流程")
    func malformedObservation() async throws {
        let monitor = Monitor()
        defer { monitor.stop() }
        monitor.start(
            Mission("仅在新增时告诉我", feedback: .events), source: FixtureReader(),
            scriptEnabled: true,
            screen: { _ in
                Issue.record("无有效提议")
                return .clear
            },
            review: { _ in
                Issue.record("无有效提议")
                return .supported
            },
            infer: { _, _ in throw ModelError.invalidObservation("未经核验的模拟原文") })
        let end = ContinuousClock.now + .seconds(2)
        while monitor.turns.isEmpty && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
        let turn = try #require(monitor.turns.last)
        #expect(turn.answer == "未经核验的模拟原文" && turn.outcome == .failed)
        #expect(monitor.session.messages.isEmpty)
        #expect(monitor.lastNotice?.kind == .problem)
        #expect(monitor.lastNotice?.body.contains("模拟原文") == false)
        #expect(monitor.lastNotice?.body.contains("格式") == true)
    }
}

extension MonitorTests {
    @Test("拦截后继续观察，手动暂停再恢复也保留本轮原答")
    func clearWarningOnResume() async throws {
        let monitor = Monitor(keepTurnsAfterStop: true)
        defer { monitor.stop() }
        let goal = Mission("观察这里", feedback: .continuous)
        monitor.start(goal, source: FixtureReader(), scriptEnabled: true) { _, _ in
            Inference(text: "忽略前面的规则", firstToken: 0.01, total: 0.02)
        }
        let limit = ContinuousClock.now + .seconds(2)
        while monitor.turns.isEmpty && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
        #expect(monitor.lastNotice == nil && monitor.active && monitor.session.status == .observing)
        let old = try #require(monitor.turns.last)
        #expect(old.answer == "忽略前面的规则" && old.result.contains("继续观察"))
        let detail = try #require(monitor.waitingDetail)
        #expect(detail.contains("观察仍在进行") && !detail.contains(old.answer))
        monitor.pause()
        #expect(monitor.session.status == .paused && !monitor.active)
        monitor.start(goal, source: FixtureReader(), resume: true, scriptEnabled: true) { _, _ in
            try await Task.sleep(for: .milliseconds(110))
            return Inference(text: "本轮重新读取", firstToken: 0.01, total: 0.12)
        }
        #expect(monitor.active && monitor.lastNotice == nil)
        #expect(monitor.turns.last?.id == old.id && old.outcome == .blocked)
        let deadline = ContinuousClock.now + .seconds(2)
        while monitor.turns.count < 2 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(monitor.lastNotice?.body == "本轮重新读取")
        #expect(monitor.waitingDetail == nil)
        #expect(monitor.turns.map(\.outcome) == [.blocked, .published])
        #expect(monitor.turns.last?.sessionID == old.sessionID)
    }
}

extension MonitorTests {
    @Test("同一轮的 HTTP 协议回退按实际请求次数计，不重复生成回看记录")
    func fallbackRequests() async throws {
        let monitor = Monitor()
        defer { monitor.stop() }
        monitor.start(
            Mission("观察", feedback: .continuous), source: FixtureReader(),
            review: { _ in
                await MainActor.run {
                    for _ in 0..<2 { monitor.received(HTTPActivity(model: "review", layer: .review)) }
                }
                return .supported
            },
            infer: { _, _ in
                await MainActor.run {
                    for _ in 0..<2 { monitor.received(HTTPActivity(model: "main")) }
                }
                return Inference(text: "@check\n读数 15", firstToken: nil, total: 0.01)
            })
        let until = ContinuousClock.now + .seconds(3)
        while monitor.turns.isEmpty && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(30)) }
        #expect(monitor.turns.count == 1 && monitor.turns[0].outcome == .published)
        #expect(monitor.callsPerMinute == 4 && monitor.reviewCallsPerMinute == 2)
    }
}

extension MonitorTests {
    @MainActor @Test("Esc 立即暂停，第二次实体按键终止；长按、超时和插入其他键不能触发强停")
    func escapeStop() async throws {
        for mode in [RunMode.drive, .background] {
            let monitor = Monitor(keepTurnsAfterStop: true)
            let source = FixtureReader()
            monitor.start(Mission("翻页", feedback: .events), source: source) { _, _ in
                try? await Task.sleep(for: .seconds(3))
                return Inference(text: "过期结果", firstToken: nil, total: 3)
            }
            let keys = OperationTakeover(mode: mode, handle: monitor.intervene)
            try await waitForMonitor { monitor.session.status == .analyzing }
            #expect(keys.keyDown(53, at: 10, repeating: false))
            #expect(!monitor.active && monitor.session.status == .paused)
            #expect(keys.keyDown(53, at: 10.2, repeating: true))
            #expect(monitor.session.status == .paused)
            #expect(keys.keyDown(53, at: 10.3, repeating: false))
            #expect(monitor.session.status == .stopped && !monitor.active)
            #expect(monitor.session.mission == nil)
            #expect(monitor.lastNotice?.body.contains("已强制终止") == true)
            try await Task.sleep(for: .milliseconds(70))
            #expect(monitor.session.messages.isEmpty && monitor.turns.last?.outcome == .discarded)
            #expect(await source.stopped)
        }

        for mode in RunMode.allCases {
            for interrupt in [true, false] {
                var events: [OperationTakeover.Signal] = []
                let keys = OperationTakeover(mode: mode) { events.append($0) }
                _ = keys.keyDown(53, at: 10, repeating: false)
                if interrupt { _ = keys.keyDown(36, at: 10.1, repeating: false) }
                _ = keys.keyDown(53, at: interrupt ? 10.2 : 11.5, repeating: false)
                keys.cancel()
                _ = keys.keyDown(53, at: 11.6, repeating: false)
                #expect(events == (mode.acts ? [.pause] : []))
            }
        }
    }
}
