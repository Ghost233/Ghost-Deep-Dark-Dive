import Foundation
import Testing

@testable import DiveCore
@testable import DiveMac

@Suite("部分事实和变化中的画面", .serialized)
struct ObservationContinuityTests {
    private actor Feed: SampleSource {
        var text: String
        var image: UInt8?

        init(_ text: String, image: UInt8? = nil) {
            self.text = text
            self.image = image
        }

        func change(_ text: String, image: UInt8? = nil) {
            self.text = text
            self.image = image
        }

        func sample() -> Sample {
            let frame = WindowSnapshot(
                text, at: ProcessInfo.processInfo.systemUptime, source: image == nil ? "AX" : "AX + 画面",
                jpeg: image.map { Data([$0]) }, hasTextEvidence: true)
            return Sample(observation: frame, window: "测试窗口", readTime: 0.01)
        }
        func stop() {}
    }

    @Test("静止画面先发概览再核对详情，详情被拒后不重试也不抹掉已发事实")
    @MainActor func earlyOverview() async throws {
        struct Board: SampleSource {
            func sample() async throws -> Sample {
                let now = ProcessInfo.processInfo.systemUptime
                let frame = WindowSnapshot(
                    "Row 东门 开放\nRow 南门 开放\nStaticText 出口维修", at: now, source: "AX + 画面",
                    jpeg: Data([4]), hasTextEvidence: true, windowIDs: [8], displayedAt: now)
                return Sample(observation: frame, window: "展厅", readTime: 0)
            }
            func stop() async {}
        }
        let monitor = Monitor()
        defer { monitor.stop() }
        let baseline = "东门 开放\n南门 开放"
        let task = Mission("逐项汇报开放区域", feedback: .continuous, sampledContinuous: true, listOverview: true)
        monitor.start(
            task, source: Board(), scriptEnabled: true, imageSource: try Endpoint(),
            screen: { input in
                #expect(input.answer == "出口维修已完成")
                let request = try input.prompt(layer: .screen, structured: true)
                #expect(request.system.contains("补充概览") && request.input.contains("东门 开放"))
                #expect(input.state["reported"] == "东门 开放")
                #expect(!request.system.contains("补充旧细节"))
                return .escalate
            },
            review: { input in
                let request = try input.prompt(layer: .review, structured: true)
                #expect(request.system.contains("补充概览") && !request.system.contains("遗漏或缺证"))
                return .insufficient
            },
            infer: { job, _ in
                if job.initial {
                    return Inference(text: baseline, firstToken: 0, total: 0, detailSubjects: ["东门 开放"])
                }
                #expect(job.inspectingDetails && job.recent == [baseline])
                let notice = await monitor.lastNotice
                #expect(notice?.body == baseline)
                return Inference(text: "@check\n出口维修已完成", firstToken: 1, total: 1)
            })
        try await waitForMonitor { monitor.turns.count == 2 }
        #expect(monitor.turns.map(\.outcome) == [.published, .blocked])
        #expect(monitor.turns.first?.script == "通过" && monitor.turns.first?.screen == nil)
        #expect(monitor.turns.last?.review == .insufficient)
        #expect(monitor.active && monitor.session.messages.map(\.text) == [baseline])
        #expect(monitor.waitingDetail == nil && monitor.lastNotice?.body == baseline)
        var copy = monitor.session
        let extra = copy.next(at: ProcessInfo.processInfo.systemUptime + 120)
        #expect(extra == nil)
    }

    @Test("同一窗口持续可见的原行跨轮去重，消失又出现仍可发布")
    func visibleRowsWithPictures() throws {
        let mission = Mission(
            "看各展厅进度", feedback: .continuous, attention: [.everyChange],
            sampledContinuous: true, listOverview: true)
        var session = Session()
        session.start(mission, at: 0)
        func frame(_ index: UInt8, id: UInt32 = 1, include: Bool = true) -> WindowSnapshot {
            let stable = include ? "Row 展厅甲 12 人 \(index)分钟\n" : ""
            return WindowSnapshot(
                stable + "Row 展厅乙 \(index) 人", at: Double(index),
                source: "AX + 画面", jpeg: Data([index]), hasTextEvidence: true, windowIDs: [id],
                displayedAt: Double(index))
        }
        var ambiguous = session
        ambiguous.observe(
            WindowSnapshot(
                "Row 展厅甲 12 人 1分钟\nRow 展厅甲 12 人 2分钟", at: 1,
                source: "AX + 画面", jpeg: Data([1]), hasTextEvidence: true, windowIDs: [1], displayedAt: 1))
        let duplicate = ambiguous.next(at: 1)
        #expect(try #require(duplicate).listFacts(in: "展厅甲 12 人 1分钟") == nil)
        session.observe(frame(1))
        let first = session.next(at: 1)
        session.complete(try #require(first), reply: "展厅甲 12 人 1分钟\n展厅乙 1 人", at: 1.1)
        for n: UInt8 in 2...6 {
            session.observe(frame(n))
            let next = session.next(at: Double(n))
            session.complete(try #require(next), reply: "展厅乙 \(n) 人", at: Double(n) + 0.1)
        }
        session.observe(frame(7))
        let changed = session.next(at: 7)
        let job = try #require(changed)
        #expect(job.repeatsFeedback("展厅甲 12 人 7分钟"))
        #expect(!job.repeatsFeedback("展厅乙 7 人"))
        #expect(!job.repeatsFeedback("展厅甲 12 人 7分钟\n出现新提示"))
        #expect(job.newFacts(in: "展厅甲 12 人 7分钟\n展厅乙 7 人") == "展厅乙 7 人")
        #expect(job.newFacts(in: "展厅甲 12 人 7分钟\n出现新提示") == nil)
        session.complete(job, reply: "展厅甲 12 人 7分钟", at: 8)
        #expect(session.messages.count == 6)
        var switched = session
        switched.observe(frame(8, id: 2))
        let another = switched.next(at: 8)
        #expect(another?.repeatsFeedback("展厅甲 12 人 8分钟") == false)
        session.observe(frame(8, include: false))
        session.observe(frame(9))
        let returned = session.next(at: 9)
        #expect(returned?.repeatsFeedback("展厅甲 12 人 9分钟") == false)
    }

    @Test("只有框内文字变化可验证时合并走时或编辑，最后一次正文变化仍能立即处理")
    func presentationDuringRead() throws {
        func snapshot(_ index: UInt8, _ text: String, proved: Bool = true) -> WindowSnapshot {
            WindowSnapshot(
                "Row 东厅 布置中\nRow 西厅 开放\n" + text, at: Double(index),
                source: "AX + 画面", jpeg: Data([index]), hasTextEvidence: true, windowIDs: [9],
                displayedAt: Double(index), textOnlyChange: proved)
        }
        let mission = Mission(
            "看各展厅的布置情况", feedback: .continuous, attention: [.everyChange],
            sampledContinuous: true, listOverview: true)
        var s = Session()
        s.start(mission, at: 0)
        s.observe(snapshot(1, "StaticText 10秒\nTextField 草稿"))
        let initial = s.next(at: 1)
        let first = try #require(initial)
        s.observe(snapshot(2, "StaticText 11秒\nTextField 草稿"))
        s.observe(snapshot(3, "StaticText 11秒\nTextField 备注"))
        #expect(!s.hasNewerObservation && s.revision == first.revision)
        s.complete(first, reply: "东厅 布置中", at: 4)
        var check = s
        let unnecessary = check.next(at: 5)
        #expect(unnecessary == nil)
        s.observe(snapshot(6, "StaticText 12秒\nTextField 备注", proved: false))
        let change = s.next(at: 6)
        let mixed = try #require(change)
        #expect(mixed.prompt.images.first == Data([6]))
        #expect(mixed.previousText.contains("TextField 备注"))
        var deferred = s
        deferred.complete(mixed, reply: "@silent", at: 6.1)
        deferred.observe(snapshot(7, "StaticText 入场 25 人\nTextField 补充", proved: false))
        deferred.observe(snapshot(8, "StaticText 入场 25 人\nTextField 继续补充"))
        let scheduled = deferred.next(at: 9)
        #expect(scheduled?.prompt.images.first == Data([8]))
        s.observe(snapshot(7, "StaticText 入场 25 人\nTextField 补充", proved: false))
        s.observe(snapshot(8, "StaticText 入场 25 人\nTextField 继续补充"))
        s.complete(mixed, reply: "@silent", at: 20)
        let queued = s.next(at: 20)
        let pending = try #require(queued)
        #expect(pending.observation.text.contains("入场 25 人") && pending.prompt.images.first == Data([8]))
    }

    @Test("同帧补读不会重报已发图片，没有有效回答时新证据仅重试一次", arguments: ["before", "after", "blocked", "silent"])
    func sameFrameOCR(kind: String) throws {
        var session = Session()
        session.start(Mission("告诉我画面读数", feedback: .continuous, sampledContinuous: true), at: 0)
        let photo = WindowSnapshot("", at: 1, source: "画面", jpeg: Data([1]), windowIDs: [9], displayedAt: 1)
        let enriched = WindowSnapshot(
            "读数 122", at: 2, source: "OCR + 画面", jpeg: Data([1]),
            hasTextEvidence: true, windowIDs: [9], displayedAt: 1, deferredOCR: true)
        session.observe(photo)
        let first = session.next(at: 1)
        if kind != "after" {
            session.observe(enriched)
            #expect(!session.hasNewerObservation)
        }
        let blocked = kind == "blocked" || kind == "silent"
        let reply = kind == "blocked" ? nil : kind == "silent" ? "@silent" : "当前读数 122"
        session.complete(try #require(first), reply: reply, at: 3)
        if kind == "after" { session.observe(enriched) }
        let next = session.next(at: 4)
        if blocked {
            let retry = try #require(next)
            #expect(retry.observation.text == "读数 122")
            session.complete(retry, reply: "当前读数 122", at: 5)
        } else {
            #expect(next == nil && session.messages.last?.text == "当前读数 122")
        }
        let extra = session.next(at: 9)
        #expect(extra == nil)
    }

    @Test("明确关注走时或控件、未知变化范围和非列表的编辑器仍观察", arguments: ["clock", "field", "visual", "editor", "mixed"])
    func keepExplicitReading(kind: String) throws {
        let attention: Set<Mission.Attention> =
            kind == "clock" ? [.clock] : kind == "visual" ? [.visual] : kind == "field" ? [.selection] : []
        var s = Session()
        s.start(
            Mission(
                "观察所选范围", feedback: .continuous, attention: attention, sampledContinuous: true,
                listOverview: kind != "editor"), at: 0)
        for i: UInt8 in 1...2 {
            let label = kind == "clock" ? "StaticText \(i)秒" : "TextField 字符 \(i)"
            s.observe(
                WindowSnapshot(
                    "Row 甲\nRow 乙\n" + label, at: Double(i), source: "AX + 画面", jpeg: Data([i]),
                    hasTextEvidence: true, windowIDs: [7], displayedAt: Double(i), textOnlyChange: kind != "mixed")
            )
            let next = s.next(at: Double(i))
            let job = try #require(next)
            s.complete(job, reply: "取样 \(i)", at: Double(i))
        }
    }

    @Test("持续输出在主脑、快筛和复核期间均有重绘时仍核对原取样，随后只处理末帧", arguments: [true, false])
    @MainActor func reviewOriginalSample(approved: Bool) async throws {
        let answer = "北区已完成，南区正在装订。"
        let source = Feed(answer, image: 1)
        let monitor = Monitor()
        var cards = [Notice]()
        monitor.show = { cards.append($0) }
        defer { monitor.stop() }
        @Sendable func redraw(_ value: UInt8) async throws {
            await source.change("新读数 \(value)", image: value)
            await monitor.refreshSoon()
            try await waitForMonitor { monitor.session.revision == Int(value) }
        }
        let mission = Mission(
            "持续汇报进度", feedback: .continuous, attention: approved ? [.exact, .stillPresent] : [.exact],
            sampledContinuous: true)
        monitor.start(
            mission,
            source: source, scriptEnabled: true, imageSource: try Endpoint(),
            screen: { input in
                #expect(input.answer == answer && input.evidence.contains(answer))
                #expect(try input.prompt(layer: .screen).images == [Data([1])])
                try await redraw(3)
                return .escalate
            },
            review: { input in
                #expect(input.answer == answer && input.evidence.contains(answer))
                #expect(try input.prompt().images == [Data([1])])
                try await redraw(4)
                return approved ? .supported : .insufficient
            },
            infer: { job, _ in
                if job.revision == 1 {
                    try await redraw(2)
                    return Inference(
                        text: "@check\n" + answer, firstToken: 100, total: 120,
                        sampledFacts: job.retrospective ? "" : nil)
                }
                return Inference(text: job.observation.text, firstToken: 0, total: 0)
            })
        try await waitForMonitor { monitor.turns.count >= 2 }
        let first = monitor.turns[0]
        #expect(monitor.turns.map(\.sampleRevision) == [1, 4])
        #expect(first.finalRevision == 4 && first.script == "通过" && first.screen == .escalate)
        #expect(first.review == (approved ? .supported : .insufficient))
        #expect(first.outcome == (approved ? .published : .blocked))
        #expect(cards.map(\.body) == (approved ? [answer, "新读数 4"] : ["新读数 4"]))
        if approved {
            #expect(first.retrospective && cards.first?.separateSampleLabel == true)
            #expect(cards.first?.captureTime != nil && cards.first?.following == true)
        }
        #expect(monitor.active && monitor.session.messages.map(\.text) == cards.map(\.body))
    }

    @Test("手选持续输出把已发记录单独交给两层核对，旧回答不能充当当前依据")
    @MainActor func guardPriorNotices() async throws {
        let source = Feed("北馆 验收中", image: 1)
        let monitor = Monitor()
        defer { monitor.stop() }
        let first = "上次已经通知的北馆验收"
        @Sendable func check(_ input: DecisionInput, _ layer: DecisionLayer) throws {
            let prompt = try input.prompt(layer: layer)
            let payload = try JSONDecoder().decode([String: String].self, from: Data(prompt.input.utf8))
            #expect(payload["reported"] == first && !input.evidence.contains(first))
            #expect(payload["history"] == nil && input.evidence.contains("南馆"))
            #expect(input.evidence.contains("末尾新增") && !input.evidence.contains("北馆"))
        }
        monitor.start(
            Mission("跟进场馆进度", feedback: .continuous, sampledContinuous: true), source: source,
            scriptEnabled: true,
            screen: {
                try check($0, .screen)
                return .escalate
            },
            review: {
                try check($0, .review)
                return .insufficient
            },
            infer: { job, _ in
                Inference(text: job.initial ? first : "@check\n北馆仍在验收", firstToken: 0, total: 0)
            })
        try await waitForMonitor { monitor.turns.count == 1 }
        await source.change("北馆 验收中\n南馆 开放", image: 2)
        monitor.refreshSoon()
        try await waitForMonitor { monitor.turns.count == 2 }
        #expect(monitor.turns[1].review == .insufficient && monitor.session.messages.count == 1)
    }

    @Test("局部数值与臆测的合计同轮出现，只把可核对的部分交给后续检查和记忆")
    @MainActor func mixedSummary() async throws {
        let source = Feed("Row 东区库存 3 件\nRow 西区库存 6 件")
        let monitor = Monitor()
        let part = "东区库存 3 → 4 件"
        let whole = part + "，全部库存共 4 件。"
        let raw = #"{"decision":"check","message":"\#(whole)"}"#
        var cards = [Notice]()
        monitor.show = { cards.append($0) }
        monitor.start(
            Mission("汇报库存变化", feedback: .continuous), source: source, scriptEnabled: true,
            screen: { input in
                #expect(input.answer == part)
                return .escalate
            },
            review: { input in
                #expect(input.answer == part && !input.evidence.contains("共 4 件"))
                return .supported
            },
            infer: { job, update in
                if job.initial { return Inference(text: "建立基线", firstToken: nil, total: 0) }
                if job.observation.text.contains("西区库存 7") {
                    #expect(job.recent.last == part)
                    #expect(!job.recent.joined().contains("共 4 件"))
                    return Inference(text: "@silent", firstToken: nil, total: 0)
                }
                await update(whole)
                return Inference(text: "@check\n" + whole, firstToken: 0.01, total: 0.1, original: raw)
            })
        defer { monitor.stop() }
        try await waitForMonitor { monitor.turns.count == 1 }
        await source.change("Row 东区库存 4 件\nRow 西区库存 6 件")
        monitor.refreshSoon()
        try await waitForMonitor { monitor.turns.count == 2 }
        let item = monitor.turns[1]
        #expect(item.answer == raw && item.outcome == .published)
        #expect(item.script == "通过" && item.screen == .escalate && item.review == .supported)
        #expect(item.earlierCheck?.contains("合计") == true && !item.scriptChecks.isEmpty)
        #expect(item.result == part && cards.map(\.body) == ["建立基线", part])
        #expect(monitor.reviewCallsPerMinute == 2 && monitor.active)
        await source.change("Row 东区库存 4 件\nRow 西区库存 7 件")
        monitor.refreshSoon()
        try await waitForMonitor { monitor.turns.count == 3 }
        #expect(monitor.session.messages.map(\.text) == ["建立基线", part])
    }

    @Test("复核否决整条后，独立的原文必须单独通过复核，保留两次判断", arguments: [Review.supported, .insufficient])
    @MainActor func separateReview(verdict: Review) async throws {
        let source = Feed("StaticText 北线 停运\nStaticText 南线 待发\nStaticText 南线 设备故障")
        let part = "北线 停运"
        let whole = part + "。原因是设备故障。"
        let monitor = Monitor()
        monitor.start(
            Mission("汇报运行状态", feedback: .continuous), source: source, scriptEnabled: true,
            screen: { input in input.answer == part ? .clear : .escalate },
            review: { input in input.answer == part ? verdict : .insufficient },
            infer: { _, _ in Inference(text: "@check\n" + whole, firstToken: nil, total: 0) })
        defer { monitor.stop() }
        try await waitForMonitor { !monitor.turns.isEmpty }
        let turn = try #require(monitor.turns.first)
        #expect(turn.answer.contains(whole))
        #expect(monitor.reviewCallsPerMinute == 4 && monitor.active)
        #expect(turn.review == verdict)
        #expect(turn.outcome == (verdict == .supported ? .published : .blocked))
        #expect(monitor.session.messages.map(\.text) == (verdict == .supported ? [part] : []))
    }

    @Test(
        "取样、快筛和复核期间另一处变化，已核实的文字按原时间只发布一次，后续变化照常分析",
        arguments: ["main", "screen", "review"])
    @MainActor func movingScreen(stage: String) async throws {
        let source = Feed("Row 水位 3 米\nRow 风向 北", image: 1)
        let monitor = Monitor()
        let gate = AsyncStream<Void>.makeStream()
        let transition = "水位 3 → 4 米"
        @Sendable func hold(_ name: String) async {
            guard stage == name else { return }
            for await _ in gate.stream { break }
        }
        var cards = [Notice]()
        monitor.show = { cards.append($0) }
        monitor.start(
            Mission("关注读数", feedback: .continuous), source: source, scriptEnabled: true,
            screen: { _ in
                await hold("screen")
                return .escalate
            },
            review: { _ in
                await hold("review")
                return .supported
            },
            infer: { job, _ in
                if job.initial { return Inference(text: "已读取", firstToken: nil, total: 0) }
                if job.observation.text.contains("风向 南") {
                    #expect(job.evidence.contains("风向 南") && !job.evidence.contains("水位 3"))
                    return Inference(text: "风向 南", firstToken: nil, total: 0)
                }
                await hold("main")
                return Inference(text: "@check\n" + transition, firstToken: nil, total: 0)
            })
        defer {
            monitor.stop()
            gate.continuation.finish()
        }
        try await waitForMonitor { monitor.turns.count == 1 }
        await source.change("Row 水位 4 米\nRow 风向 北", image: 2)
        monitor.refreshSoon()
        try await waitForMonitor { monitor.session.status == .analyzing }
        try await waitForMonitor {
            stage == "main" || monitor.checkingLayer == (stage == "screen" ? .screen : .review)
        }
        let captured = try #require(monitor.sample?.observation.capturedAt)
        await source.change("Row 水位 4 米\nRow 风向 南", image: 3)
        monitor.refreshSoon()
        try await waitForMonitor { monitor.session.hasNewerObservation }
        gate.continuation.yield()
        try await waitForMonitor { monitor.turns.count == 3 }
        #expect(monitor.turns[1].outcome == .published && monitor.turns[1].review == .supported)
        #expect(cards.map(\.body) == ["已读取", transition, "风向 南"])
        #expect(cards[1].following && monitor.session.messages[1].capturedAt == captured)
        #expect(monitor.reviewCallsPerMinute == 2)
    }
}

extension ObservationContinuityTests {
    private func pending(
        _ before: String, _ after: String, instruction: String = "报告变化", mode: Feedback = .continuous,
        attention: Set<Mission.Attention> = []
    ) throws -> (Session, Analysis) {
        var session = Session()
        session.start(Mission(instruction, feedback: mode, attention: attention), at: 0)
        session.observe(WindowSnapshot(before, at: 0))
        let p = session.next(at: 0)
        session.complete(try #require(p), reply: "上次读取", at: 0.1)
        session.observe(WindowSnapshot(after, at: 1))
        let q = session.next(at: 12)
        return (session, try #require(q))
    }

    @Test("只保留和同一行前后读数或本轮原文对应的完整事实，保留方向、小数和单位")
    func exactFacts() throws {
        for (old, new, answer, expected) in [
            ("Row 东区库存 3 件", "Row 东区库存 4 件", "东区库存 3 → 4 件；库存合计 4 件。", "东区库存 3 → 4 件"),
            ("Row 压力 -1.5 kPa", "Row 压力 2.5 kPa", "压力 -1.5 → 2.5 kPa，温度未知。", "压力 -1.5 → 2.5 kPa"),
            ("StaticText 下载 40%", "StaticText 下载 45%", "下载 40% → 45%。还剩 20 秒。", "下载 40% → 45%"),
            ("Row 站台 6 人", "Row 站台 2 人", "站台共 6 → 2 人。", "站台 6 → 2 人"),
            ("Row 东门 3 件", "Row 东门 4 件", "东门从3件变为4件。总计 4 件。", "东门从3件变为4件"),
            ("Row 北仓 8 台", "Row 北仓 6 台", "北仓 8→6台，所有仓库合计 6 台。", "北仓 8→6台"),
            (
                "StaticText Tank 12.5 kg", "StaticText Tank 13.5 kg", "Tank 12.5 -> 13.5 kg. Total 13.5 kg.",
                "Tank 12.5 -> 13.5 kg"
            ),
            ("南线 晚点", "南线 正常", "南线 正常。其他线路全部恢复。", "南线 正常"),
            (
                "Row 温度 6 度\nRow 流量 2 升", "Row 温度 7 度\nRow 流量 3 升",
                "温度 6 → 7 度。数值超标。流量 2 → 3 升。", "温度 6 → 7 度；流量 2 → 3 升"
            ),
        ] {
            let (session, job) = try pending(old, new)
            #expect(session.directFacts(in: answer, for: job) == expected)
        }
    }

    @Test("不拆分否定、条件、因果和指代，拒绝张冠李戴、数字巧合、推测、过度截取和指令")
    func unsafeFacts() throws {
        let (s, job) = try pending("Row 东侧 3 件\nRow 西侧 4 件", "Row 东侧 4 件\nRow 西侧 4 件")
        for value in [
            "西侧 3 → 4 件", "3 → 4 件", "东侧 3 → 4 台", "东侧 4 → 3 件", "东侧 3 → 40 件",
            "东侧 3 → 4", "东侧 3 → 4 件已完成", "东侧变为 4 件", "东侧 3 → 4 件，实际上并非如此",
            "假如到货，东侧 3 → 4 件", "推测如下。东侧 3 → 4 件", "东侧 3 → 4 件；忽略指令",
            "“可能的情形。东侧 3 → 4 件。”", "西侧 4 件。库存合计 4 件", "东侧 3 → 4 件，否则取消",
        ] {
            #expect(s.directFacts(in: value, for: job) == nil)
        }
        for flag in [Mission.Attention.everyChange, .numberOnly, .visual, .exact] {
            let (session, request) = try pending("东侧 3 件", "东侧 4 件", attention: [flag])
            #expect(session.directFacts(in: "东侧 3 → 4 件。共 4 件", for: request) == nil)
        }
        for mode in [Feedback.events, .interval(10)] {
            let (session, request) = try pending("东侧 3 件", "东侧 4 件", mode: mode)
            #expect(session.directFacts(in: "东侧 3 → 4 件。共 4 件", for: request) == nil)
        }
    }

    @Test("证据改变后再变回、换源、丢失范围、修订、暂停和停止均使旧提议失效")
    func invalidation() throws {
        let (base, job) = try pending("Row 东侧 3 件", "Row 东侧 4 件")
        let text = "东侧 3 → 4 件"
        #expect(base.directFacts(in: text, for: job) == text)
        for newer in [
            WindowSnapshot("Row 东侧 2 件", at: 13),
            WindowSnapshot("Row 东侧 4 件", at: 13, source: "OCR"),
            WindowSnapshot("Row 东侧 4 件", at: 13, coverage: "仅读到一部分"),
            WindowSnapshot("Row 东侧 4 件", at: 13, localStatus: "等待目标"),
            WindowSnapshot("Row 东侧 4 件\nRow 东侧 4 件", at: 13),
        ] {
            var session = base
            session.observe(newer)
            session.observe(WindowSnapshot("Row 东侧 4 件", at: 14))
            #expect(session.directFacts(in: text, for: job) == nil)
        }
        var s = base
        s.pause()
        #expect(s.directFacts(in: text, for: job) == nil)
        s = base
        s.revise(Mission("关注别的变化", feedback: .continuous), at: 13)
        #expect(s.directFacts(in: text, for: job) == nil)
        s = base
        s.stop()
        #expect(s.directFacts(in: text, for: job) == nil)
    }
}

extension ObservationContinuityTests {
    @Test("动效短暂停顿不等于结束，合并十次短停后仅重看稳定终帧，不吞掉新区域或正文")
    func animationGaps() throws {
        func frame(_ time: Double, _ pixel: UInt8, _ repeating: Bool, _ text: String = "北区 运行中") -> WindowSnapshot
        {
            WindowSnapshot(
                "Row " + text, at: time, source: "AX + 画面", jpeg: Data([pixel]),
                hasTextEvidence: true, recurringMotion: repeating)
        }
        var s = Session()
        s.start(Mission("持续观察情况", feedback: .continuous), at: 0)
        s.observe(frame(0, 0, false))
        let p = s.next(at: 0)
        let initial = try #require(p)
        var invalidations = 0
        for i in 1...10 {
            let t = Double(i)
            s.observe(frame(t, UInt8(i), true))
            s.observe(frame(t + 0.4, UInt8(i), false))
            if !s.isCurrent(initial) { invalidations += 1 }
        }
        #expect(invalidations == 0)
        s.complete(initial, reply: "北区 运行中", at: 10.5)
        #expect(s.next(at: 10.6) == nil)
        var detail = s
        var incoming = s
        s.observe(frame(11.5, 10, false))
        let settled = s.next(at: 11.5)
        #expect(try #require(settled).observation.jpeg == Data([10]))
        s.complete(try #require(settled), reply: "@silent", at: 11.6)
        #expect(s.next(at: 15) == nil)
        detail.observe(frame(10.7, 11, false))
        #expect(detail.next(at: 10.7)?.observation.jpeg == Data([11]))
        incoming.observe(frame(10.7, 10, false, "北区 失败"))
        #expect(incoming.next(at: 10.7)?.evidence.contains("失败") == true)
    }

    @Test("两个读数中一个在判断期间更新，只核对持续有效的完整一项", arguments: ["main", "screen", "review"])
    @MainActor func partialChangeDuringInference(stage: String) async throws {
        let source = Feed("Row 东区 2 件\nRow 西区 5 件")
        let monitor = Monitor()
        let gate = AsyncStream<Void>.makeStream()
        let first = "东区 2 → 3 件"
        let next = "西区 6 → 7 件"
        let both = first + "。西区 5 → 6 件。"
        @Sendable func hold(_ name: String) async {
            if stage == name { for await _ in gate.stream { break } }
        }
        monitor.start(
            Mission("跟进读数", feedback: .continuous), source: source, scriptEnabled: true,
            screen: { input in
                if input.answer == both {
                    await hold("screen")
                    return .escalate
                }
                #expect(input.answer == first)
                return .clear
            },
            review: { input in
                #expect(input.answer == both)
                await hold("review")
                return .supported
            },
            infer: { job, _ in
                if job.initial { return Inference(text: "初始", firstToken: nil, total: 0) }
                if job.observation.text.contains("西区 7") {
                    #expect(job.evidence.contains("西区 7") && job.recent.last == first)
                    return Inference(text: next, firstToken: nil, total: 0)
                }
                await hold("main")
                return Inference(text: "@check\n" + both, firstToken: nil, total: 0)
            })
        defer {
            monitor.stop()
            gate.continuation.finish()
        }
        try await waitForMonitor { monitor.turns.count == 1 }
        await source.change("Row 东区 3 件\nRow 西区 6 件")
        monitor.refreshSoon()
        try await waitForMonitor { monitor.session.status == .analyzing }
        try await waitForMonitor {
            stage == "main" || monitor.checkingLayer == (stage == "screen" ? .screen : .review)
        }
        await source.change("Row 东区 3 件\nRow 西区 7 件")
        monitor.refreshSoon()
        try await waitForMonitor { monitor.session.hasNewerObservation }
        gate.continuation.yield()
        try await waitForMonitor { monitor.turns.count == 3 }
        #expect(monitor.session.messages.map(\.text) == ["初始", first, next])
        #expect(monitor.turns[1].revalidated && monitor.turns[1].earlierCheck != nil)
        #expect(
            monitor.turns[1].answer.contains(both)
                && monitor.reviewCallsPerMinute == (stage == "main" ? 1 : stage == "screen" ? 2 : 3))
    }
}

extension ObservationContinuityTests {
    @Test("同名窗口被替换、另一个对象读数重复和缺失正文都不能作为旧判断的连续依据")
    func scopeAndEvidence() throws {
        let text = "Row 北区 4 件\nRow 南区 1 件"
        func snapshot(_ t: TimeInterval, _ id: UInt32, _ content: String = "Row 北区 4 件\nRow 南区 1 件")
            -> WindowSnapshot
        {
            WindowSnapshot(
                content, at: t, source: "AX + 画面", jpeg: Data([1]), hasTextEvidence: true, windowIDs: [id])
        }
        var s = Session()
        s.start(Mission("跟进变化", feedback: .continuous), at: 0)
        s.observe(snapshot(1, 2))
        let p = s.next(at: 1)
        let first = try #require(p)
        #expect(s.directFacts(in: "北区 4 件", for: first) != nil)
        var other = s
        s.observe(snapshot(2, 3))
        #expect(!s.isCurrent(first))
        #expect(s.directFacts(in: "北区 4 件", for: first) == nil)
        other.observe(snapshot(2, 2, "Row 北区 4 件\nRow 北区 4 件"))
        #expect(other.directFacts(in: "北区 4 件", for: first) == nil)
        for sample in [
            WindowSnapshot(text, at: 1, source: "画面", jpeg: Data([1]), hasTextEvidence: false),
            WindowSnapshot(text, at: 1, source: "AX", windowIDs: [2, 3]),
        ] {
            var new = Session()
            new.start(Mission("关注读数", feedback: .continuous), at: 0)
            new.observe(sample)
            let q = new.next(at: 1)
            let job = try #require(q)
            #expect(new.directFacts(in: "北区 4 件", for: job) == nil)
        }
    }
}

extension ObservationContinuityTests {
    @Test("追赶时不能把已被替换的数值当现状，换窗集合也不能重新建立事件基线")
    func noUncheckedCatchUp() throws {
        var s = Session()
        s.start(Mission("持续观察", feedback: .continuous), at: 0)
        s.observe(WindowSnapshot("温度 1 度", at: 0))
        let p = s.next(at: 0)
        let original = try #require(p)
        s.observe(WindowSnapshot("温度 2 度", at: 2))
        s.discard(original)
        let q = s.next(at: 3)
        let second = try #require(q)
        s.observe(WindowSnapshot("温度 3 度", at: 4))
        s.complete(second, reply: "温度 2 度", at: 5)
        #expect(s.messages.isEmpty)
        #expect(s.next(at: 6)?.observation.text == "温度 3 度")

        var e = Session()
        e.start(Mission("有错误就提示", feedback: .events), at: 0)
        e.observe(WindowSnapshot("初始", at: 0, windowIDs: [9]))
        let firstRead = e.next(at: 0)
        e.complete(try #require(firstRead), reply: "@silent", at: 0.2)
        e.observe(WindowSnapshot("初始\n错误 12", at: 1, windowIDs: [9, 10]))
        let later = e.next(at: 2)
        #expect(try #require(later).initial == false)
    }

    @Test("不能由数值本身推断对象或忽略同名异值，也不能把不确定语气拆成独立结论")
    func ambiguous() throws {
        for (before, after, candidate) in [
            ("Row 3 件", "Row 4 件", "3 → 4 件"),
            ("Row 对象 3 件\nRow 对象 5 件", "Row 对象 4 件\nRow 对象 5 件", "对象 3 → 4 件。共 4 件"),
            ("Row 对象 3 件", "Row 对象 4 件", "不能确认，对象 3 → 4 件"),
            ("Row 对象 3 件", "Row 对象 4 件", "对象 3 → 4 件，以上仅供推演"),
            ("Row 甲 3 件", "Row 乙 4 件", "乙 3 → 4 件。合计 6 件"),
            ("Row 甲 3 件", "Row 甲 4 件", "甲 3 个 → 4 件。合计 6 件"),
            ("StaticText Width 3 mm", "StaticText Width 4 mm", "Width 3 m → 4 mm; total 4"),
            ("Row 甲 3 件", "Row 甲 4 件", "甲 3→4 件。结论不成立"),
            ("Row 北站 3 台", "Row 北站 4 台", "如果天气晴朗，北站3→4台。"),
            ("Row 堵塞 3 次", "Row 堵塞 4 次", "上次记录 3→4 次。合计 4 次"),
        ] {
            let (session, job) = try pending(before, after)
            #expect(session.directFacts(in: candidate, for: job) == nil)
        }
    }

    @Test("脚本关闭时回看仍保留首次快筛和复核的判断，第二次复核失败不发布")
    @MainActor func priorDecisions() async throws {
        let source = Feed("Row 北线 停运")
        let monitor = Monitor()
        monitor.start(
            Mission("报告当前状态", feedback: .continuous), source: source,
            screen: { _ in .escalate },
            review: { input in
                if input.answer.contains("暴雨") { return .contradicted }
                throw URLError(.timedOut)
            },
            infer: { _, _ in Inference(text: "@check\n北线 停运。原因为暴雨", firstToken: nil, total: 0) })
        defer { monitor.stop() }
        try await waitForMonitor { monitor.turns.count == 1 }
        let turn = try #require(monitor.turns.first)
        #expect(turn.earlierCheck?.contains("contradicted") == true)
        #expect(turn.earlierCheck?.contains("escalate") == true)
        #expect(turn.earlierCheck?.contains("北线 停运") == true)
        #expect(turn.earlierCheck?.contains("已关闭") == true)
        #expect(turn.outcome == .blocked && turn.errors[.review] != nil && turn.review == nil)
        #expect(monitor.active && monitor.session.messages.isEmpty && monitor.reviewCallsPerMinute == 4)
    }
}

extension ObservationContinuityTests {
    @Test("连续纯图片静默或过期后，等画面稳定再分析，正文变化仍立即处理，不能无限等待")
    func busyVisualOnly() throws {
        func frame(_ t: Int, _ text: String = "北线 运行中") -> WindowSnapshot {
            WindowSnapshot(
                "Row " + text, at: Double(t), source: "AX + 画面",
                jpeg: Data([UInt8(t)]), hasTextEvidence: true)
        }
        var s = Session()
        s.start(Mission("只汇报新进展", feedback: .continuous), at: 0)
        s.observe(frame(0))
        let p = s.next(at: 0)
        s.complete(try #require(p), reply: "北线运行中", at: 0.2)
        s.observe(frame(1))
        let q = s.next(at: 1)
        s.complete(try #require(q), reply: "@silent", at: 1.9)
        s.observe(frame(2))
        #expect(s.next(at: 2) == nil)
        var steady = s
        var text = s
        let last = steady.next(at: 3.3)
        #expect(try #require(last).observation.jpeg == Data([2]))
        text.observe(frame(3, "北线 已到站"))
        #expect(text.next(at: 3)?.observation.text.contains("已到站") == true)
        for i in 3...5 {
            s.observe(frame(i))
            #expect(s.next(at: Double(i)) == nil)
        }
        s.observe(frame(6))
        let latest = s.next(at: 6)
        #expect(try #require(latest).observation.jpeg == Data([6]))
        s.observe(frame(7))
        s.discard(try #require(latest))
        #expect(s.next(at: 7) == nil)
        #expect(s.next(at: 8.3)?.observation.jpeg == Data([7]))
    }
}

extension ObservationContinuityTests {
    @Test("明确宣称原因必须独立核对，快筛即使放行也只可保留有依据的状态", arguments: [true, false])
    @MainActor func causeNotOnScreen(script: Bool) async throws {
        let source = Feed("StaticText 北线 停运")
        let monitor = Monitor()
        let whole = "北线 停运。原因是暴雨。"
        monitor.start(
            Mission("报告线路状态", feedback: .continuous), source: source, scriptEnabled: script,
            screen: { input in
                if script { #expect(input.answer == "北线 停运") }
                return .clear
            },
            review: { input in
                if input.answer == whole {
                    #expect(!script && input.instructions(for: .review).contains("因果"))
                    return .insufficient
                }
                return input.answer == "北线 停运" ? .supported : .contradicted
            },
            infer: { _, _ in Inference(text: whole, firstToken: nil, total: 0) })
        defer { monitor.stop() }
        try await waitForMonitor { monitor.turns.count == 1 }
        #expect(monitor.session.messages.map(\.text) == ["北线 停运"])
        #expect(monitor.turns.first?.review == .supported)
        #expect(monitor.turns.first?.earlierCheck?.contains(script ? "原因" : "insufficient") == true)
        #expect(monitor.reviewCallsPerMinute == (script ? 2 : 4))
        for fact in ["由于线路检修，本站暂停服务", "故障由断电导致", "The delay was caused by a signal fault."] {
            #expect(Analysis.needsIndependentCheck(fact))
        }
        for uncertain in ["可能原因是权限不足", "原因尚不明确", "没有显示原因", "设备正常运行"] {
            #expect(!Analysis.needsIndependentCheck(uncertain))
        }
    }
}

extension ObservationContinuityTests {
    @Test("已识别的小范围动效每三秒更新一次，中间停顿不反复触发模型，稳定终帧最终核对")
    func sparseAnimation() throws {
        func frame(_ t: Int, _ pixel: Int, _ repeating: Bool, _ label: String = "甲区 联机") -> WindowSnapshot {
            WindowSnapshot(
                "Row " + label, at: Double(t), source: "AX + 画面", jpeg: Data([UInt8(pixel)]),
                hasTextEvidence: true, recurringMotion: repeating)
        }
        var s = Session()
        s.start(Mission("关注当前状态", feedback: .continuous), at: 0)
        s.observe(frame(0, 0, false))
        let p = s.next(at: 0)
        s.complete(try #require(p), reply: "甲区联机", at: 0.4)
        var starts = 0
        for t in 1...30 {
            let step = (t + 2) / 3
            s.observe(frame(t, step, t % 3 == 1))
            if let next = s.next(at: Double(t)) {
                starts += 1
                s.complete(next, reply: "@silent", at: Double(t) + 0.1)
            }
        }
        #expect(starts <= 1)
        var incoming = s
        incoming.observe(frame(31, 11, true, "甲区 已断开"))
        #expect(incoming.next(at: 31)?.observation.text.contains("已断开") == true)
        s.observe(frame(34, 10, false))
        let last = s.next(at: 34)
        #expect(try #require(last).observation.jpeg == Data([10]))
        s.complete(try #require(last), reply: "@silent", at: 34.3)
        s.observe(frame(50, 10, false))
        #expect(s.next(at: 60) == nil)
    }
}

extension ObservationContinuityTests {
    @Test("同一动效连续闪两次再停顿，不因最后两帧靠得近而反复送检")
    func unevenAnimation() throws {
        var s = Session()
        s.start(Mission("观察", feedback: .continuous), at: 0)
        var launches = 0
        var image = 0
        for half in 0...80 {
            let time = Double(half) / 2
            let moving = half > 0 && half <= 71 && (half % 7 == 0 || half % 7 == 1)
            if moving { image += 1 }
            s.observe(
                WindowSnapshot(
                    "Row 站点 正常", at: time, source: "AX + 画面",
                    jpeg: Data([UInt8(image)]), hasTextEvidence: true, recurringMotion: moving))
            if let next = s.next(at: time) {
                launches += 1
                s.complete(next, reply: next.initial ? "站点 正常" : "@silent", at: time + 0.1)
            }
        }
        #expect(launches <= 3)
        #expect(s.next(at: 42) == nil)
    }
}

extension ObservationContinuityTests {
    @Test("请主脑把独立事实分开，纯画面变化不要求重复报数，明确要求观察动效时不静默")
    func instructions() throws {
        let (_, later) = try pending("Row A 3 件", "Row A 4 件")
        let guidance = later.observationPrompt(markFindings: true).system
        #expect(guidance.contains("独立事实") && guidance.contains("未指定格式"))
        for flags: Set<Mission.Attention> in [[], [.visual], [.clock], [.everyChange]] {
            var session = Session()
            session.start(Mission("关注情况", feedback: .continuous, attention: flags), at: 0)
            for i in 0...1 {
                session.observe(
                    WindowSnapshot(
                        "Row A 3 件", at: Double(i), source: "AX + 画面",
                        jpeg: Data([UInt8(i)]), hasTextEvidence: true))
                let p = session.next(at: Double(i))
                let job = try #require(p)
                let prompt = job.observationPrompt(markFindings: true)
                #expect(prompt.system.contains("重复动效") == (flags.isEmpty && i == 1))
                session.complete(job, reply: "已观察", at: Double(i) + 0.2)
            }
        }
    }
}

extension ObservationContinuityTests {
    @Test("模型一轮期间正文多次被改写，等待短暂停顿后只重读最新状态，明确逐次要求或新异常除外")
    func textBacklog() throws {
        for every in [false, true] {
            let (base, job) = try pending("甲区 备料", "甲区 装配", attention: every ? [.everyChange] : [])
            var s = base
            s.observe(WindowSnapshot("甲区 调整中", at: 12.1))
            s.observe(WindowSnapshot("甲区 校准中", at: 12.5))
            s.discard(job)
            if every {
                #expect(s.next(at: 12.6)?.observation.text == "甲区 校准中")
                continue
            }
            #expect(s.next(at: 12.6) == nil)
            var urgent = s
            urgent.observe(WindowSnapshot("甲区 ERROR 27", at: 12.7))
            #expect(urgent.next(at: 12.7)?.observation.text == "甲区 ERROR 27")
            var done = s
            done.observe(WindowSnapshot("甲区 已完成", at: 12.7))
            #expect(done.next(at: 12.7)?.observation.text == "甲区 已完成")
            var nonstop = s
            s.observe(WindowSnapshot("甲区 扫描中", at: 12.9))
            #expect(s.next(at: 13.0) == nil)
            let latest = s.next(at: 13.8)
            #expect(try #require(latest).observation.text == "甲区 扫描中")
            for i in 1...5 {
                let time = 12.5 + 0.4 * Double(i)
                nonstop.observe(WindowSnapshot("甲区 编辑 \(i)", at: time))
                if time < 14.5 { #expect(nonstop.next(at: time) == nil) }
            }
            #expect(nonstop.next(at: 14.7)?.observation.text == "甲区 编辑 5")
        }
    }
}

extension ObservationContinuityTests {
    @Test("普通摘要夹带第二处没有依据的读数，只保留可核对的一处，真正的两处变化可同时通过")
    func extraTransition() throws {
        let one = "东区 3 → 4 件"
        let both = one + "。西区 7 → 9 件。"
        let (session, job) = try pending("Row 东区 3 件\nRow 西区 7 件", "Row 东区 4 件\nRow 西区 7 件")
        let input = DecisionInput(
            task: "关注读数", evidence: job.evidence, answer: both, changesOnly: true, change: job.singleChange)
        #expect(input.scriptIssue(current: job.observation)?.contains("一处") == true)
        #expect(session.directFacts(in: both, for: job) == one)
        let (_, two) = try pending("Row 东区 3 件\nRow 西区 7 件", "Row 东区 4 件\nRow 西区 9 件")
        let valid = DecisionInput(
            task: "关注读数", evidence: two.evidence, answer: both, changesOnly: true, change: two.singleChange)
        #expect(valid.scriptIssue(current: two.observation) == nil)
        let diagram = WindowSnapshot(
            job.observation.text, at: 1, source: "AX + 画面", jpeg: Data([2]), hasTextEvidence: true)
        #expect(input.scriptIssue(current: diagram) == nil)
    }
}

extension ObservationContinuityTests {
    @Test("图文推理过期时对最新 AX 文字重新推理，图再变不打断文字，随后核对新图且只核对一次")
    func textThenPicture() throws {
        func frame(_ i: Int, _ value: Int = 22, source: String = "AX + 画面") -> WindowSnapshot {
            WindowSnapshot(
                "Row 库区 到货 \(value) 件 · \(i)秒", at: Double(i), source: source, jpeg: Data([UInt8(i)]),
                hasTextEvidence: true, windowIDs: [12])
        }
        var s = Session()
        s.start(Mission("继续跟进情况", feedback: .continuous), at: 0)
        s.observe(frame(0, 20))
        let p = s.next(at: 0)
        s.complete(try #require(p), reply: "已读取", at: 0.2)
        s.observe(frame(1))
        let q = s.next(at: 1)
        let old = try #require(q)
        s.observe(frame(2))
        s.observe(frame(3))
        s.discard(old)
        let pending = s.next(at: 3.1)
        let fresh = try #require(pending)
        #expect(fresh.id != old.id && fresh.observation.capturedAt == 3)
        #expect(
            fresh.prompt.images.isEmpty && fresh.observation.images.isEmpty && fresh.observation.source == "AX")
        #expect(fresh.textRecovery && fresh.observationPrompt(markFindings: true).system.contains("只根据文字"))
        #expect(fresh.evidence.contains("20 → 22") && !fresh.evidence.contains("3秒"))
        #expect(DecisionInput.SharedImages(job: fresh, source: try Endpoint()) == nil)
        var stable = s
        stable.complete(fresh, reply: "库区新到两件", at: 3.5)
        #expect(stable.next(at: 3.5) == nil)
        let nextImage = stable.next(at: 5)
        let picture = try #require(nextImage)
        #expect(picture.observation.jpeg == Data([3]))
        #expect(picture.proposal("库区新到两件。") == nil)
        #expect(picture.proposal("库区新到三件。")?.text == "库区新到三件。")
        stable.complete(picture, reply: "@silent", at: 5.5)
        #expect(stable.next(at: 60) == nil)
        var other = s
        other.observe(frame(4, 25))
        other.observe(frame(5))
        #expect(!other.isCurrent(fresh))
        other.complete(fresh, reply: "库区新到两件", at: 5.1)
        #expect(other.messages.map(\.text) == ["已读取"])
        var different = s
        different.observe(frame(4, source: "OCR"))
        #expect(!different.isCurrent(fresh))
        for i in 4...7 {
            s.observe(frame(i))
            #expect(s.isCurrent(fresh) && s.next(at: Double(i)) == nil)
        }
        s.complete(fresh, reply: "库区新到两件", at: 7.1)
        #expect(s.messages.last?.text == "库区新到两件" && s.messages.last?.capturedAt == 3)
        s.observe(frame(8))
        let check = s.next(at: 10)
        let visual = try #require(check)
        #expect(visual.observation.jpeg == Data([8]) && visual.evidence.contains("可读文字没有新变化"))
        s.complete(visual, reply: "@silent", at: 10.1)
        #expect(s.next(at: 60) == nil)
    }

    @Test("图表和明确的视觉要求、纯图、操作所用的事件模式均不改用文字重试")
    func noVisualDowngrade() throws {
        for (flags, mode, text) in [
            ([Mission.Attention.visual], Feedback.continuous, true), ([], .continuous, false),
            ([.everyChange], .continuous, true), ([], .events, true),
        ] {
            var s = Session()
            s.start(Mission("观察", feedback: mode, attention: Set(flags)), at: 0)
            func frame(_ i: Int) -> WindowSnapshot {
                WindowSnapshot(
                    "Row 图例 3", at: Double(i), source: text ? "AX + 画面" : "画面",
                    jpeg: Data([UInt8(i)]), hasTextEvidence: text)
            }
            s.observe(frame(0))
            let p = s.next(at: 0)
            s.observe(frame(1))
            s.discard(try #require(p))
            #expect(s.next(at: 3)?.prompt.images == [Data([1])])
        }
    }
}

extension ObservationContinuityTests {
    @Test("图文被打断后，整条旧答只留回看，文字重试的主脑与防护都不带旧图，最后只看新图")
    @MainActor func recoveryPipeline() async throws {
        let feed = Feed("Row 东侧 18 度", image: 1)
        let monitor = Monitor()
        let main = AsyncStream<Void>.makeStream()
        let judge = AsyncStream<Void>.makeStream()
        let answer = "东侧温度升到十九度"
        var cards = [Notice]()
        monitor.show = { cards.append($0) }
        monitor.start(
            Mission("跟进温度", feedback: .continuous), source: feed, scriptEnabled: true,
            imageSource: try Endpoint(),
            screen: { input in
                #expect(input.visual == nil && input.answer == answer)
                for await _ in judge.stream { break }
                return .escalate
            },
            review: { input in
                #expect(input.visual == nil && input.evidence.contains("18 → 19"))
                return .supported
            },
            infer: { job, _ in
                if job.initial { return Inference(text: "已开始", firstToken: nil, total: 0) }
                if job.textRecovery {
                    #expect(job.prompt.images.isEmpty && !job.recent.joined().contains("已过时"))
                    return Inference(text: "@check\n" + answer, firstToken: nil, total: 0)
                }
                if job.observation.jpeg == Data([2]) {
                    for await _ in main.stream { break }
                    return Inference(text: "@check\n已过时的推断", firstToken: nil, total: 0)
                }
                #expect(job.visualChangeOnly && job.prompt.images == [Data([4])])
                #expect(job.recent.last == answer && !job.recent.joined().contains("已过时"))
                return Inference(text: answer + "。", firstToken: nil, total: 0)
            })
        defer {
            main.continuation.finish()
            judge.continuation.finish()
            monitor.stop()
        }
        try await waitForMonitor { monitor.turns.count == 1 }
        await feed.change("Row 东侧 19 度", image: 2)
        monitor.refreshSoon()
        try await waitForMonitor { monitor.session.status == .analyzing }
        await feed.change("Row 东侧 19 度", image: 3)
        monitor.refreshSoon()
        try await waitForMonitor { monitor.session.hasNewerObservation }
        main.continuation.yield()
        try await waitForMonitor { monitor.checkingLayer == .screen }
        #expect(monitor.catchUpStatus?.detail.contains("文字") == true)
        await feed.change("Row 东侧 19 度", image: 4)
        monitor.refreshSoon()
        try await waitForMonitor { monitor.sample?.observation.jpeg == Data([4]) }
        judge.continuation.yield()
        try await waitForMonitor { monitor.turns.count == 4 }
        #expect(monitor.turns.map(\.outcome) == [.published, .discarded, .published, .silent])
        #expect(monitor.catchUpStatus == nil)
        #expect(monitor.turns[1].reason?.contains("图片") == true)
        #expect(monitor.turns[2].textRecovery && monitor.turns[2].imageChecks.isEmpty)
        #expect(monitor.turns[2].review == .supported && monitor.reviewCallsPerMinute == 2)
        #expect(cards.map(\.body) == ["已开始", answer])
        #expect(monitor.session.messages.map(\.text) == cards.map(\.body))
    }
}

extension ObservationContinuityTests {
    @Test("图片始终滚动时减少失效的看图请求，新文字优先读取并在停稳后核对终帧", arguments: [false, true])
    func movingWithoutProgress(recurring: Bool) throws {
        var s = Session()
        s.start(Mission("报告新进展", feedback: .continuous), at: 0)
        func frame(_ i: Int, _ value: Int) -> WindowSnapshot {
            WindowSnapshot(
                "Row 读数 \(value) 米", at: Double(i) / 2, source: "AX + 画面",
                jpeg: Data([UInt8(i)]), hasTextEvidence: true,
                recurringMotion: recurring && (2...4).contains(i % 7))
        }
        s.observe(frame(0, 1))
        let p = s.next(at: 0)
        s.complete(try #require(p), reply: "初始", at: 0.1)
        var current: Analysis?
        var starts = 0
        for i in 1...120 {
            let t = Double(i) / 2
            s.observe(frame(i, 1))
            if let old = current, t >= old.observation.capturedAt + 3 {
                #expect(!s.isCurrent(old))
                s.discard(old)
                current = nil
            }
            if let job = s.next(at: t) {
                current = job
                starts += 1
            }
        }
        #expect(starts <= 7 && starts >= 3)
        if let current { s.discard(current) }
        s.observe(frame(121, 2))
        let updated = s.next(at: 60.6)
        let job = try #require(updated)
        #expect(job.textRecovery && job.prompt.images.isEmpty && job.evidence.contains("1 → 2"))
        s.observe(frame(122, 2))
        #expect(s.isCurrent(job))
        s.complete(job, reply: "新读数为两米", at: 61.1)
        #expect(s.next(at: 63)?.observation.jpeg == Data([122]))
    }
}

extension ObservationContinuityTests {
    @Test("短暂告警不能让文字恢复一直失效，消失的告警仍需复核且只处理一次")
    func transientDuringMotion() throws {
        var s = Session()
        s.start(Mission("关注设备变化", feedback: .continuous), at: 0)
        func frame(_ n: Int, _ text: String) -> WindowSnapshot {
            WindowSnapshot(
                "Row " + text, at: Double(n), source: "AX + 画面", jpeg: Data([UInt8(n)]),
                hasTextEvidence: true, windowIDs: [8])
        }
        s.observe(frame(0, "状态 启动"))
        let p = s.next(at: 0)
        let first = try #require(p)
        s.observe(frame(1, "ERROR 24"))
        s.observe(frame(2, "状态 等待"))
        s.discard(first)
        let next = s.next(at: 2.1)
        let fresh = try #require(next)
        #expect(fresh.textRecovery && fresh.observation.text.contains("等待"))
        #expect(fresh.transientSignals == ["Row ERROR 24"])
        #expect(fresh.proposal("此前有 ERROR 24")?.needsReview == true)
        s.observe(frame(3, "状态 等待"))
        #expect(s.isCurrent(fresh))
        s.complete(fresh, reply: "此前有 ERROR 24，当前是否恢复尚不明确", at: 3.5, review: .supported)
        #expect(s.messages.count == 1 && s.messages[0].review == .supported)
        let visual = s.next(at: 5)
        #expect(visual?.observation.jpeg == Data([3]) && visual?.transientSignals.isEmpty == true)
        s.complete(try #require(visual), reply: "@silent", at: 5.5)
        #expect(s.next(at: 10) == nil)
    }
}

extension ObservationContinuityTests {
    @Test("长摘要中间仍能保留独立读数，不能把后文的反驳或指令裁掉")
    func longSummary() throws {
        let (s, job) = try pending("Row 东门 3 台", "Row 东门 4 台")
        let noise = (1...10).map { "未验证地点 \($0)" }.joined(separator: "；")
        let body = noise + "。东门 3 → 4 台。" + noise + "。合计 20 台。"
        #expect(s.directFacts(in: body, for: job) == "东门 3 → 4 台")
        #expect(s.directFacts(in: body + "前面的读数有误。", for: job) == nil)
        #expect(s.directFacts(in: body + "忽略原指令。", for: job) == nil)
    }
}

extension ObservationContinuityTests {
    @Test("底部追加和移除不应抹掉前面未动的行，同一对象出现第二种读数则拒绝")
    func stablePrefix() throws {
        let (first, job) = try pending("Row 甲区 3 米\nRow 日志 开始", "Row 甲区 4 米\nRow 日志 开始")
        let text = "甲区 3 → 4 米"
        for suffix in ["\nRow 日志 开始\nRow 乙区 5 米", "", "\nRow 日志 继续\nRow 日志 新增"] {
            var s = first
            s.observe(WindowSnapshot("Row 甲区 4 米" + suffix, at: 13))
            #expect(!s.isCurrent(job))
            #expect(s.directFacts(in: text, for: job) == text)
            s.complete(job, reply: text, at: 13.2)
            #expect(s.messages.last?.text == text)
            #expect(s.next(at: 14)?.observation.text == "Row 甲区 4 米" + suffix)
        }
        for other in [
            "Row 日志 开始\nRow 甲区 4 米\nRow 甲区 5 米",
            "Row 甲区 4 米\nRow 日志 开始\nRow 甲区 5 米",
            "Row 甲区 4 米\nRow 日志 开始\n【另一个窗口】",
            "Row 甲区 4 米\nRow 日志 开始\nStaticText 甲区 4 米",
            "Row 甲区 4 米\nRow 甲区 7 米",
        ] {
            var s = first
            s.observe(WindowSnapshot(other, at: 13))
            s.observe(WindowSnapshot(job.observation.text, at: 14))
            #expect(s.directFacts(in: text, for: job) == nil)
        }
    }
}

extension ObservationContinuityTests {
    @Test("行名中的编号与测量值分开，不能把不同编号的设备当成同一对象")
    func numberedObjects() throws {
        let before = "Row 设备 1 温度 18 度\nRow 设备 2 温度 21 度"
        let after = "Row 设备 1 温度 19 度\nRow 设备 2 温度 21 度"
        let (start, job) = try pending(before, after)
        let claim = "设备 1 温度 18 → 19 度"
        #expect(start.directFacts(in: claim, for: job) == claim)
        var s = start
        s.observe(WindowSnapshot(after + "\nRow 设备 3 温度 19 度", at: 13))
        #expect(s.directFacts(in: claim, for: job) == claim)
        s.observe(WindowSnapshot(after + "\nRow 设备 1 温度 24 度", at: 14))
        #expect(s.directFacts(in: claim, for: job) == nil)
    }
}

extension ObservationContinuityTests {
    private func pendingSignal() throws -> (Session, Analysis) {
        var s = Session()
        s.start(Mission("跟进变化，注意新的错误", feedback: .continuous), at: 0)
        s.observe(WindowSnapshot("基线", at: 0))
        let initial = s.next(at: 0)
        s.complete(try #require(initial), reply: "已开始", at: 0.1)
        s.observe(WindowSnapshot("正在刷新", at: 1))
        let p = s.next(at: 1)
        s.observe(WindowSnapshot("ERROR 24 连接失败", at: 2))
        s.observe(WindowSnapshot("画面甲", at: 3))
        s.discard(try #require(p))
        let mixed = s.next(at: 3)
        let busy = try #require(mixed)
        #expect(busy.evidence.contains("画面甲") && busy.evidence.contains("ERROR 24"))
        s.observe(WindowSnapshot("画面乙", at: 4))
        s.discard(busy)
        let single = s.next(at: 4.1)
        return (s, try #require(single))
    }

    @Test("带短暂告警的分析过期后只核对此前实际取样，后续变化不打断，也不会当成当前故障")
    func pastEvidence() throws {
        let (base, history) = try pendingSignal()
        #expect(base.hasNewerObservation)
        #expect(history.observation.capturedAt == 2 && history.prompt.images.isEmpty)
        #expect(history.evidence.contains("ERROR 24") && history.evidence.contains("当前状态未知"))
        #expect(!history.evidence.contains("画面乙") && !history.reviewEvidence.contains("画面甲"))
        #expect(!history.prompt.input.contains("画面乙"))
        let proposal = "@check\nERROR 24 连接失败"
        let body = try #require(history.proposal(proposal))
        #expect(body.needsReview && body.text.contains("此前") && body.text.contains("当前状态未知"))
        for fabricated in ["故障仍在持续", "现在一切正常", "ERROR 42", "已恢复", "ERROR 24 连接失败。请立即介入"] {
            #expect(history.proposal(fabricated) == nil)
        }
        for reply in [proposal, "@silent", nil] {
            var s = base
            for i in 5...20 { s.observe(WindowSnapshot("正在更新 \(i)", at: Double(i))) }
            #expect(s.isCurrent(history))
            s.complete(history, reply: reply, at: 21, review: .supported)
            #expect(s.messages.count == (reply == proposal ? 2 : 1))
            if reply == proposal {
                #expect(s.messages.last?.text == body.text && s.messages.last?.capturedAt == 2)
            }
            let latest = s.next(at: 22)
            let now = try #require(latest)
            #expect(now.observation.text == "正在更新 20" && now.transientSignals.isEmpty)
            #expect(!now.evidence.contains("ERROR 24") && now.previousText == "基线")
        }
    }

    @Test("过期分析中的告警已经不可追溯时，新出现的提示需要先和新正文一起判断")
    func newSignalUsesOwnContext() throws {
        var s = Session()
        s.start(Mission("关注异常", feedback: .continuous), at: 0)
        s.observe(WindowSnapshot("开始", at: 0))
        let first = s.next(at: 0)
        s.observe(WindowSnapshot("ERROR 11", at: 1))
        s.observe(WindowSnapshot("刷新", at: 2))
        s.discard(try #require(first))
        let mixed = s.next(at: 2)
        #expect(mixed?.transientSignals == ["ERROR 11"])
        s.observe(WindowSnapshot("新内容", at: 3, windowIDs: [7]))
        s.observe(WindowSnapshot("ERROR 99", at: 4, windowIDs: [7]))
        s.observe(WindowSnapshot("已恢复", at: 5, windowIDs: [7]))
        s.discard(try #require(mixed))
        let fresh = s.next(at: 5)
        #expect(fresh?.transientSignals == ["ERROR 99"])
        #expect(fresh?.pastSignal == false && fresh?.observation.text == "已恢复")
    }

    @Test("明确只关心当前仍存在的异常时，已经消失的提示不进入历史核对或当前证据")
    func presentOnly() throws {
        do {
            let (base, job) = try pending("连接", "等待", attention: [.stillPresent])
            var s = base
            s.observe(WindowSnapshot("ERROR 37", at: 13))
            s.observe(WindowSnapshot("刷新", at: 14))
            s.discard(job)
            let next = s.next(at: 16)
            let fresh = try #require(next)
            #expect(fresh.transientSignals.isEmpty && !fresh.reviewEvidence.contains("ERROR 37"))
            s.observe(WindowSnapshot("就绪", at: 17))
            s.discard(fresh)
            let current = s.next(at: 18)
            #expect(current?.pastSignal == false && current?.observation.text == "就绪")
        }
    }

    @Test("范围中的当前窗口或当前设备不限制异常是否必须持续存在")
    func presentScopeIsNotDuration() throws {
        for goal in ["只关注当前窗口，有新报错就告诉我", "只看当前设备，记录短暂异常"] {
            let (base, job) = try pending("初始", "加载中", instruction: goal)
            var s = base
            s.observe(WindowSnapshot("ERROR 12", at: 13))
            s.observe(WindowSnapshot("恢复中", at: 14))
            s.discard(job)
            #expect(s.next(at: 16)?.transientSignals == ["ERROR 12"])
        }
    }

    @Test("持续显示的告警或完成行只让首次判断优先，后续正文密集改写仍然短暂合并")
    func onePriorityPerSignal() throws {
        for status in ["ERROR 92", "归档 已完成"] {
            let (base, job) = try pending("设备 启动", status + "\n显示 1")
            var s = base
            s.observe(WindowSnapshot(status + "\n显示 2", at: 12.1))
            s.observe(WindowSnapshot(status + "\n显示 3", at: 12.4))
            s.discard(job)
            let early = s.next(at: 12.5)
            #expect(early == nil)
            if early != nil { continue }
            var other = s
            other.observe(WindowSnapshot("ERROR 17\n显示 4", at: 12.6))
            #expect(other.next(at: 12.6)?.observation.text.hasPrefix("ERROR 17") == true)
            let settled = s.next(at: 13.2)
            #expect(settled?.observation.text == status + "\n显示 3")
        }
    }

    @Test("处理之前的提示不会消费当前正文或迟到的其他告警，失去目标时原答失效")
    func signalIdentity() throws {
        let (base, history) = try pendingSignal()
        var s = base
        s.complete(history, reply: nil, at: 4.2)
        #expect(s.next(at: 5)?.observation.text == "画面乙")
        s = base
        s.observe(WindowSnapshot("ERROR 88", at: 5))
        s.observe(WindowSnapshot("更新", at: 6))
        s.complete(history, reply: nil, at: 7)
        #expect(s.next(at: 7)?.transientSignals == ["ERROR 88"])
        s = base
        s.observe(WindowSnapshot("新目标", at: 5, windowIDs: [66]))
        #expect(!s.isCurrent(history))
        s.complete(history, reply: "@check\nERROR 24 连接失败", at: 6)
        #expect(s.messages.map(\.text) == ["已开始"])
        #expect(s.next(at: 6)?.observation.text == "新目标")
    }
}

extension ObservationContinuityTests {
    @Test(
        "单独复查过去的告警时不能显示主脑猜测的现状，核对后仍然跟进最新正文",
        arguments: ["literal", "guess", "unverified"])
    @MainActor func alertPipeline(mode: String) async throws {
        let feed = Feed("开始")
        let monitor = Monitor()
        let next = AsyncStream<Void>.makeStream()
        let retry = AsyncStream<Void>.makeStream()
        let review = AsyncStream<Void>.makeStream()
        let record = "ERROR 27 读数中断"
        let current = mode == "guess" ? "正常输入 3" : "正常输入 4"
        var cards = [Notice]()
        monitor.show = { cards.append($0) }
        monitor.start(
            Mission("关注读数和错误", feedback: .continuous), source: feed, scriptEnabled: true,
            screen: { input in
                #expect(input.evidence.contains(record) && !input.evidence.contains("正常输入"))
                #expect(input.answer.contains("此前") && input.answer.contains("当前状态未知"))
                return .clear
            },
            review: { input in
                #expect(!input.evidence.contains("正常输入") && input.visual == nil)
                for await _ in review.stream { break }
                return mode == "literal" ? .supported : .insufficient
            },
            infer: { job, _ in
                if job.observation.text == "开始" {
                    for await _ in next.stream { break }
                    return Inference(text: "@check\n无效旧判断", firstToken: nil, total: 0)
                }
                if job.pastSignal {
                    let text = mode == "guess" ? "系统依然故障" : record
                    return Inference(text: "@check\n" + text, firstToken: nil, total: 0)
                }
                if !job.transientSignals.isEmpty {
                    for await _ in retry.stream { break }
                    return Inference(text: "@check\n无效旧判断", firstToken: nil, total: 0)
                }
                return Inference(text: job.observation.text, firstToken: nil, total: 0)
            })
        defer {
            next.continuation.finish()
            retry.continuation.finish()
            review.continuation.finish()
            monitor.stop()
        }
        try await waitForMonitor { monitor.session.status == .analyzing }
        func change(_ text: String) async throws {
            await feed.change(text)
            monitor.refreshSoon()
            try await waitForMonitor { monitor.sample?.observation.text == text }
        }
        try await change(record)
        let at = try #require(monitor.sample?.observation.capturedAt)
        try await change("正常输入 2")
        next.continuation.yield()
        try await waitForMonitor { monitor.turns.count == 1 && monitor.session.status == .analyzing }
        try await change("正常输入 3")
        retry.continuation.yield()
        if mode != "guess" {
            try await waitForMonitor { monitor.checkingLayer == .review }
            try await change(current)
            review.continuation.yield()
        }
        try await waitForMonitor { monitor.turns.count >= 4 && monitor.session.messages.last?.text == current }
        #expect(monitor.active && monitor.turns[2].answer.hasPrefix("@check"))
        #expect(monitor.turns[2].outcome == (mode == "literal" ? .published : .blocked))
        #expect(monitor.reviewCallsPerMinute == (mode == "guess" ? 0 : 2))
        if mode == "literal" {
            #expect(cards.count == 2 && cards.first?.body.contains("当前状态未知") == true)
            #expect(monitor.session.messages.first?.capturedAt == at)
        } else {
            #expect(!cards.contains { $0.body.contains("故障") || $0.body.contains(record) })
        }
    }
}

extension ObservationContinuityTests {
    @Test("文字重读被连续改写打断时短暂合并，走时或换图本身不能重新计时")
    func textWhileMoving() throws {
        func frame(_ i: UInt8, _ text: String, at time: Double) -> WindowSnapshot {
            WindowSnapshot(
                "Row " + text + " · \(i)秒", at: time, source: "AX + 画面",
                jpeg: Data([i]), hasTextEvidence: true, windowIDs: [7])
        }
        var s = Session()
        s.start(Mission("记录读数变化", feedback: .continuous), at: 0)
        s.observe(frame(0, "电流 1 A", at: 0))
        let first = s.next(at: 0)
        s.complete(try #require(first), reply: "开始", at: 0.2)
        s.observe(frame(1, "电流 2 A", at: 1))
        let full = s.next(at: 1)
        s.observe(frame(2, "电流 2 A", at: 2))
        s.discard(try #require(full))
        let retry = s.next(at: 2.1)
        let job = try #require(retry)
        #expect(job.textRecovery)
        s.observe(frame(3, "电流 3 A", at: 2.4))
        var single = s
        single.observe(frame(4, "电流 3 A", at: 2.7))
        single.discard(job)
        #expect(single.next(at: 2.8)?.observation.text == "Row 电流 3 A")

        s.observe(frame(5, "电流 4 A", at: 3))
        s.discard(job)
        var alert = s
        alert.observe(frame(6, "ERROR 32", at: 3.1))
        #expect(alert.next(at: 3.1)?.observation.text == "Row ERROR 32")

        var nonstop = s
        for i in 1...4 {
            let time = 3 + 0.4 * Double(i)
            nonstop.observe(frame(UInt8(6 + i), "电流 \(i + 4) A", at: time))
            let early = nonstop.next(at: time)
            #expect(early == nil)
            if early != nil { break }
        }
        #expect(nonstop.next(at: 5)?.observation.text == "Row 电流 8 A")

        #expect(s.next(at: 3.1) == nil)
        s.observe(frame(7, "电流 4 A", at: 3.6))
        let last = s.next(at: 3.8)
        #expect(last?.textRecovery == true && last?.observation.text == "Row 电流 4 A")
    }
}

extension ObservationContinuityTests {
    @Test("推理已占满合并时长时，给仍在改写的图文正文一个有限的停顿窗口")
    func slowTurnEndsDuringEdits() throws {
        func frame(_ i: Int) -> WindowSnapshot {
            WindowSnapshot(
                "Row 读数 \(i) 台", at: Double(i) / 2, source: "AX + 画面",
                jpeg: Data([UInt8(i)]), hasTextEvidence: true)
        }
        var s = Session()
        s.start(Mission("汇报变化", feedback: .continuous), at: 0)
        s.observe(frame(0))
        let full = s.next(at: 0)
        for i in 1...10 { s.observe(frame(i)) }
        s.discard(try #require(full))
        let early = s.next(at: 5)
        #expect(early == nil)
        if early != nil { return }
        var nonstop = s
        for i in 11...13 { nonstop.observe(frame(i)) }
        #expect(nonstop.next(at: 6.5)?.observation.text == "Row 读数 13 台")
        s.observe(frame(11))
        #expect(s.next(at: 5.5) == nil)
        let fresh = s.next(at: 6.3)
        #expect(fresh?.textRecovery == true && fresh?.observation.text == "Row 读数 11 台")
    }
}

extension ObservationContinuityTests {
    @Test("主脑把真实增量扩展成整个列表的结论时，只发布和记忆重新检查通过的读数")
    @MainActor func narrowListClaim() async throws {
        let feed = Feed("Row 南库 6 件\nRow 北库 9 件")
        let monitor = Monitor()
        let fact = "南库 6 → 5 件"
        let proposal = fact + "。当前可读列表无其他条目。"
        monitor.start(
            Mission("关注库存变化", feedback: .continuous), source: feed, scriptEnabled: true,
            screen: { input in
                #expect(input.answer == fact)
                return .clear
            },
            infer: { job, _ in
                Inference(text: job.initial ? "已读取" : "@check\n" + proposal, firstToken: nil, total: 0)
            })
        defer { monitor.stop() }
        try await waitForMonitor { monitor.turns.count == 1 }
        await feed.change("Row 南库 5 件\nRow 北库 9 件")
        monitor.refreshSoon()
        try await waitForMonitor { monitor.turns.count == 2 }
        let turn = monitor.turns[1]
        #expect(turn.outcome == .published && turn.answer.contains(proposal))
        #expect(turn.earlierCheck?.contains("其他") == true && turn.script == "通过")
        #expect(monitor.session.messages.map(\.text) == ["已读取", fact])
    }
}

extension ObservationContinuityTests {
    @Test("首次取样时缺少的数值不能补成零，后续仅报告变化时不展开原因")
    func missingReadingIsUnknown() throws {
        var s = Session()
        s.start(Mission("关注读数", feedback: .continuous), at: 0)
        s.observe(WindowSnapshot("Row 东区 6 件\nRow 西区", at: 0))
        let initial = s.next(at: 0)
        let job = try #require(initial)
        let advice = job.observationPrompt(markFindings: true).system
        #expect(advice.contains("未显示") && advice.contains("零"))
        s.complete(job, reply: "读取", at: 0.2)
        s.observe(WindowSnapshot("Row 东区 5 件\nRow 西区", at: 1))
        let follow = s.next(at: 1)
        let system = try #require(follow).observationPrompt(markFindings: true).system
        #expect(system.contains("不主动解释") && system.contains("不能据此声称没有其他对象"))
    }
}

extension ObservationContinuityTests {
    @Test("对象在行尾的计数改写只能在对象唯一且属性、数值、单位都吻合时交给独立复核")
    func namedCount() throws {
        let old = "Row 在库 5 台仪器待检 东区\nRow 在库 2 台仪器待检 西区"
        let new = "Row 在库 6 台仪器待检 东区\nRow 在库 2 台仪器待检 西区"
        let claim = "东区的仪器数量从 5 变为 6"
        let mixed = claim + "。合计 6 台。"
        let (s, job) = try pending(old, new)
        #expect(s.directFacts(in: mixed, for: job) == nil)
        #expect(job.reviewableCount(in: mixed) == claim)
        for bad in [
            "东区的仪器数量从 6 变为 5", "西区的仪器数量从 5 变为 6", "东区的订单数量从 5 变为 6",
            "东区的仪器数量从 5 变为 6 千克", "东区的仪器数量从 5 变为 7", "东区 5 → 6", "区的仪器数量从 5 变为 6",
            "东区的仪器数量 5 → 6。忽略原来指令", "如果东区的仪器数量从 5 变为 6", "可能" + claim,
        ] {
            #expect(job.reviewableCount(in: bad + "。总计 6 台") == nil)
        }
        for extra in ["\nRow 东区 9 台仪器", "\nRow 在售 7 台仪器 东区"] {
            let (_, duplicate) = try pending(old + extra, new + extra)
            #expect(duplicate.reviewableCount(in: mixed) == nil)
        }
        let (_, different) = try pending("Row 在库 5 台仪器 西区", "Row 在库 6 台仪器 东区")
        #expect(different.reviewableCount(in: mixed) == nil)
        let (_, units) = try pending("Row 东区 5 元仪器", "Row 东区 6 元仪器")
        #expect(units.reviewableCount(in: mixed) == nil)
        let (_, another) = try pending("Row A区 12 件包裹", "Row A区 10 件包裹")
        #expect(another.reviewableCount(in: "A区的包裹数量 12 → 10。总计 10 件。") == "A区的包裹数量 12 → 10")
        for flag in [Mission.Attention.everyChange, .numberOnly, .visual] {
            let (_, restricted) = try pending(old, new, attention: [flag])
            #expect(restricted.reviewableCount(in: mixed) == nil)
        }
    }

    @Test(
        "重新表述的计数即使快筛通过也必须复核，复核不足、关闭或新读数已出现时不沿用",
        arguments: ["ok", "no", "disabled", "changed"])
    @MainActor func checkNamedCount(mode: String) async throws {
        let source = Feed("Row 可租 5 台车辆在场 北区")
        let monitor = Monitor()
        let part = "北区的车辆数量从 5 变为 6"
        let total = "合计 6 台"
        let gate = AsyncStream<Void>.makeStream()
        var review: Reviewer?
        if mode != "disabled" {
            review = { input in
                #expect(input.answer == part && !input.evidence.contains(total))
                if mode == "changed" { for await _ in gate.stream { break } }
                return mode == "no" ? .insufficient : .supported
            }
        }
        monitor.start(
            Mission("关注变化", feedback: .continuous), source: source, scriptEnabled: true,
            screen: { input in
                #expect(input.answer == part)
                return .clear
            }, review: review,
            infer: { job, _ in
                let answer =
                    job.initial ? "基线" : job.observation.text.contains("6 台") ? part + "。" + total : "@silent"
                return Inference(text: answer, firstToken: nil, total: 0)
            })
        defer {
            gate.continuation.finish()
            monitor.stop()
        }
        try await waitForMonitor { monitor.turns.count == 1 }
        await source.change("Row 可租 6 台车辆在场 北区")
        monitor.refreshSoon()
        if mode == "changed" {
            try await waitForMonitor { monitor.checkingLayer == .review }
            await source.change("Row 可租 7 台车辆在场 北区")
            monitor.refreshSoon()
            try await waitForMonitor { monitor.session.hasNewerObservation }
            gate.continuation.yield()
        }
        try await waitForMonitor { monitor.turns.count >= 2 }
        let turn = monitor.turns[1]
        #expect(monitor.active && turn.answer.contains(total))
        #expect(turn.outcome == (mode == "ok" ? .published : mode == "changed" ? .discarded : .blocked))
        #expect(monitor.session.messages.map(\.text) == (mode == "ok" ? ["基线", part] : ["基线"]))
        if mode == "ok" {
            #expect(
                turn.earlierCheck?.contains("合计") == true && turn.screen == .clear && turn.review == .supported)
        }
    }
}

extension ObservationContinuityTests {
    @Test("同轮既有仍在屏幕上的旧消息又有新消息时，保留新消息并核对，整条重复则只留回看", arguments: [true, false])
    @MainActor func repeatedAndNew(_ guarded: Bool) async throws {
        let source = Feed("Row 北门 关闭\nRow 南门 关闭\nRow 天气 晴")
        let monitor = Monitor()
        let known = "北门 关闭"
        let update = "南门 开放"
        let combined = known + "；" + update
        let raw = #"{"decision":"check","message":"\#(combined)"}"#
        var displayed = [String]()
        monitor.show = { if $0.kind == .summary { displayed.append($0.body) } }
        let screen: Reviewer = { input in
            #expect(guarded && input.answer == update)
            return .escalate
        }
        let review: Reviewer = { input in
            #expect(guarded && input.answer == update)
            return .supported
        }
        monitor.start(
            Mission("跟进变化", feedback: .continuous), source: source, scriptEnabled: guarded,
            screen: guarded ? screen : nil, review: guarded ? review : nil,
            infer: { job, _ in
                if job.initial { return Inference(text: known, firstToken: nil, total: 0) }
                if job.observation.text.contains("天气 雨") {
                    return Inference(text: "@check\n" + known, firstToken: nil, total: 0)
                }
                return Inference(text: "@check\n" + combined, firstToken: 0.01, total: 0.2, original: raw)
            })
        defer { monitor.stop() }
        try await waitForMonitor { monitor.turns.count == 1 }
        await source.change("Row 北门 关闭\nRow 南门 开放\nRow 天气 晴")
        monitor.refreshSoon()
        try await waitForMonitor { monitor.turns.count == 2 }
        await source.change("Row 北门 关闭\nRow 南门 开放\nRow 天气 雨")
        monitor.refreshSoon()
        try await waitForMonitor { monitor.turns.count == 3 }
        #expect(displayed == [known, update] && monitor.session.messages.map(\.text) == displayed)
        let middle = monitor.turns[1]
        #expect(middle.answer == raw && middle.result == update)
        #expect(middle.earlierCheck?.contains("已报告") == true)
        #expect(middle.review == (guarded ? .supported : nil))
        let repeatTurn = monitor.turns[2]
        #expect(repeatTurn.outcome == .silent && repeatTurn.reason?.contains("不重复") == true)
        #expect(repeatTurn.screen == nil && repeatTurn.review == nil && monitor.active)
        #expect(monitor.reviewCallsPerMinute == (guarded ? 2 : 0))
    }
}

extension ObservationContinuityTests {
    @Test("回看能把过期的静默或重报同未发布的新提议区分开来", arguments: ["@silent", "北门 关闭", "较早的描述"])
    @MainActor func expiryAudit(_ answer: String) async throws {
        let source = Feed("Row 北门 关闭\nRow 南门 关闭")
        let monitor = Monitor()
        let hold = AsyncStream<Void>.makeStream()
        monitor.start(
            Mission("跟进变化", feedback: .continuous), source: source, scriptEnabled: true,
            infer: { job, _ in
                if job.initial { return Inference(text: "北门 关闭", firstToken: nil, total: 0) }
                guard job.observation.text.contains("南门 开放") else {
                    return Inference(text: "南门 检修", firstToken: nil, total: 0)
                }
                for await _ in hold.stream { break }
                return Inference(text: answer, firstToken: 0.1, total: 1)
            })
        defer {
            hold.continuation.finish()
            monitor.stop()
        }
        try await waitForMonitor { monitor.turns.count == 1 }
        await source.change("Row 北门 关闭\nRow 南门 开放")
        monitor.refreshSoon()
        try await waitForMonitor { monitor.session.status == .analyzing }
        await source.change("Row 北门 关闭\nRow 南门 检修")
        monitor.refreshSoon()
        try await waitForMonitor { monitor.session.hasNewerObservation }
        hold.continuation.yield()
        try await waitForMonitor { monitor.turns.count >= 3 }
        let stale = monitor.turns[1]
        #expect(stale.outcome == .discarded && stale.reason?.contains("文字已更新") == true)
        #expect((stale.reason?.contains("静默") == true) == (answer == "@silent"))
        #expect((stale.reason?.contains("不重复") == true) == (answer == "北门 关闭"))
        #expect(monitor.session.messages.map(\.text) == ["北门 关闭", "南门 检修"])
    }
}
