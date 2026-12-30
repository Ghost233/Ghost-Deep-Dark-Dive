import Foundation
import Testing

@testable import DiveCore

@Suite("持续观察")
struct SessionTests {
    @Test("手选持续输出按取样汇报，模型耗时、重绘次数和规划标记不让整轮过期")
    func continuousSampleLifetime() throws {
        for flags: Set<Mission.Attention> in [[], [.stillPresent, .exact], [.currentOnly]] {
            var session = Session()
            session.start(
                Mission("持续报告读数", feedback: .continuous, attention: flags, sampledContinuous: true), at: 0)
            func read(_ i: Int, window: UInt32 = 8) {
                session.observe(
                    WindowSnapshot(
                        "读数 \(i)", at: Double(i) * 180, source: "AX + 画面", jpeg: Data("\(i)".utf8),
                        hasTextEvidence: true, windowIDs: [window], displayedAt: Double(i) * 180))
            }
            read(0)
            for i in 0..<3 {
                let index = i * 20
                let pending = session.next(at: Double(index) * 180)
                let job = try #require(pending)
                #expect(job.observation.text == "读数 \(index)")
                for j in 1...20 { read(index + j) }
                let time = Double(index + 20) * 180
                #expect(session.next(at: time) == nil)
                session.complete(job, reply: "读数 \(index)", at: time)
                let message = try #require(session.messages.last)
                #expect(message.text.hasSuffix("读数 \(index)") && message.capturedAt == Double(index) * 180)
                #expect(message.separateSampleLabel || message.text.hasPrefix("取样回顾"))
                #expect(session.pendingLatest)
            }
            let last = session.next(at: 10800)
            let job = try #require(last)
            #expect(job.observation.text == "读数 60")
            read(61, window: 9)
            read(62)
            session.complete(job, reply: "不应跨窗口发布", at: 12000)
            #expect(session.messages.count == 3 && session.status == .waiting)
        }
    }

    @Test("连续回顾可对照首份概览和近期反馈，撤销后迟到的原答不进入记忆")
    func sampledHistory() throws {
        var s = Session()
        s.start(Mission("持续观察", feedback: .continuous, sampledContinuous: true), at: 0)
        func frame(_ i: UInt8) -> WindowSnapshot {
            WindowSnapshot("画布", at: Double(i), jpeg: Data([i]), windowIDs: [4], displayedAt: Double(i))
        }
        for i: UInt8 in 1...6 {
            s.observe(frame(i))
            let pending = s.next(at: Double(i))
            let job = try #require(pending)
            if i == 6 {
                s.observe(frame(7))
                s.discard(job)
                s.complete(job, reply: "未核实的任务已完成", at: 7)
                #expect(s.messages.count == 5)
            } else {
                s.complete(job, reply: "有效记录第\(i)条", at: Double(i) + 0.1)
            }
        }
        let pending = s.next(at: 7)
        let job = try #require(pending)
        #expect(job.retrospective && job.recent.count == 3)
        #expect(job.prompt.input.contains("有效记录第1条") && job.prompt.input.contains("有效记录第5条"))
        #expect(!job.prompt.input.contains("未核实的任务已完成"))
        #expect(!job.reviewEvidence.contains("有效记录"))
    }

    @Test("明确要求看图时只允许用同一张实际取样回顾，不靠文字补画面")
    func manualCanvas() throws {
        for flags: Set<Mission.Attention> in [
            [.visual], [.visual, .currentOnly], [.visual, .exact], [.visual, .numberOnly],
        ] {
            var s = Session()
            s.start(Mission("观察图形", feedback: .continuous, attention: flags, sampledContinuous: true), at: 0)
            let hasTitle = flags.contains(.currentOnly)
            func frame(_ i: UInt8) -> WindowSnapshot {
                WindowSnapshot(
                    hasTitle ? "画布" : "", at: Double(i), source: hasTitle ? "OCR + 画面" : "画面",
                    jpeg: Data([i]), hasTextEvidence: hasTitle, windowIDs: [4], displayedAt: Double(i))
            }
            s.observe(frame(1))
            let next = s.next(at: 1)
            let start = try #require(next)
            #expect(start.retrospective == !flags.contains(.currentOnly))
            #expect(!start.mission.allowsRetrospective)
            #expect(start.prompt.images == [Data([1])])
            if flags.contains(.exact) || flags.contains(.numberOnly) {
                s.observe(frame(2))
                s.complete(start, reply: "37", at: 2.1)
                #expect(s.messages.last?.text == "37" && s.messages.last?.capturedAt == 1)
                #expect(s.messages.last?.separateSampleLabel == true)
                continue
            }
            s.complete(start, reply: "蓝色", at: 1.2)
            s.observe(frame(2))
            let updated = s.next(at: 2)
            let current = try #require(updated)
            #expect(current.visualChangeOnly && !current.prompt.input.contains("蓝色"))
            #expect(current.prompt.input.contains("单张图") && !current.prompt.input.contains("没有新变化"))
            #expect(current.prompt.images == [Data([2])])
        }
    }

    @Test("模型选定列表概览，首份被拦后下一次变化补概览，成功后只汇报新增")
    func retryListOverview() throws {
        let prefs = try JSONDecoder().decode(
            TaskPlan.Preferences.self,
            from: Data(
                #"{"listOverview":true,"delivery":"continuous","interval":0,"idle":0,"attention":["visual"],"stopText":""}"#
                    .utf8))
        let plan = TaskPlan(route: .init(apps: ["current"], mode: .observe), preferences: prefs)
        let mission = plan.mission("逐项汇报在展作品", override: .continuous)
        var s = Session()
        s.start(mission, at: 0)
        for i: UInt8 in 1...5 {
            let rows = "Row 海浪 在展\nRow 轻舟 在展 \(min(i, 3))\nStaticText 选中作品「远山」已撤展 \(i == 4 ? 3 : i)"
            s.observe(
                WindowSnapshot(
                    rows, at: Double(i), source: "AX + 画面", jpeg: Data([i]), hasTextEvidence: true,
                    windowIDs: [1], displayedAt: Double(i)))
            let pending = s.next(at: Double(i))
            let job = try #require(pending)
            let prompt = job.observationPrompt(markFindings: true)
            #expect(job.initial == (i <= 2))
            let expected = i >= 4 ? [Data([i]), Data([i - 1])] : [Data([i])]
            #expect(prompt.images == expected)
            if i <= 2 {
                #expect(prompt.format == .sampledReply)
                #expect(prompt.input.contains("海浪") && prompt.input.contains("轻舟 在展 \(i)"))
                #expect(!prompt.input.contains("远山") && prompt.input.contains(mission.instruction))
                #expect(job.reviewCandidate("海浪 在展\n轻舟 在展") == nil)
                #expect(job.reviewCandidate("@check\n海浪 在展\n轻舟 在展\n已全部完成") != nil)
                #expect(job.retryingOverview == (i == 2))
                #expect(prompt.input.contains(job.reviewEvidence))
                let one = try prompt.sample(
                    #"{"groups":[{"evidence":"在展","ids":[1]}],"details":[],"visual":""}"#)
                let single = try #require(one)
                #expect(job.reviewCandidate(single.text) != nil)
                let both = try prompt.sample(
                    #"{"groups":[{"evidence":"在展","ids":[1,2]}],"details":[],"visual":""}"#)
                let multiple = try #require(both)
                #expect(job.reviewCandidate(multiple.text) == nil)
                #expect(job.reviewEvidence.contains("海浪") && job.reviewEvidence.contains("轻舟"))
                #expect(!job.reviewEvidence.contains("远山"))
                let baseline = DecisionInput(
                    task: mission.instruction, evidence: job.reviewEvidence, answer: "海浪和轻舟在展",
                    checksOverview: job.checksOverview)
                for layer: DecisionLayer in [.screen, .review] {
                    let request = try baseline.prompt(layer: layer, structured: true)
                    #expect(request.system.contains("无须证明新变化"))
                    #expect(!request.system.contains("满足通知条件"))
                }
            } else if i == 4 {
                #expect(job.visualChangeOnly && job.reported == "两件在展")
                #expect(prompt.input.contains("两件在展") && !job.reviewEvidence.contains("两件在展"))
                #expect(prompt.input.contains("第二张") && !prompt.input.contains("identifier"))
                let shared = DecisionInput.SharedImages(job: job, source: try Endpoint())
                #expect(shared?.images == expected)
                #expect(job.reviewCandidate("@silent") == nil)
                #expect(job.reviewCandidate("轻舟仍在展，已展示 8 分钟") != nil)
                let check = DecisionInput(
                    task: mission.instruction, evidence: job.evidence, answer: "轻舟仍在展，已展示 8 分钟",
                    reported: job.reported, visual: shared)
                for layer: DecisionLayer in [.screen, .review] {
                    let request = try check.prompt(layer: layer, structured: true)
                    #expect(request.images == expected && request.system.contains("走时"))
                }
            } else if i == 5 {
                #expect(!job.visualChangeOnly && prompt.input.contains("远山"))
                #expect(prompt.system.contains("可对照的列表行没有变化"))
                #expect(job.reviewCandidate("轻舟刚刚变为在展") != nil)
                let raw = #"{"facts":["轻舟布展 0/3 项已完成"],"assessment":"刚从准备阶段转为布展"}"#
                let parsed = try prompt.sample(raw)
                let readings = try #require(parsed)
                #expect(readings.facts == "轻舟布展 0/3 项已完成")
                #expect(job.reviewCandidate(readings.text)?.contains("准备阶段") == true)
                #expect(job.reviewCandidate(readings.facts) != nil)
            } else {
                #expect(!job.evidence.contains("海浪") && prompt.input.contains("已汇报"))
                #expect(job.evidence.contains("列表行") && job.evidence.contains("轻舟 在展 3"))
                #expect(!prompt.input.contains("远山") && prompt.input.contains("轻舟 在展 2"))
                #expect(job.reviewCandidate("轻舟 在展 3") == nil)
            }
            s.complete(job, reply: i == 1 ? nil : "两件在展", at: Double(i) + 0.2)
            #expect(s.next(at: Double(i) + 0.3) == nil)
        }
        s.observe(WindowSnapshot("新范围", at: 6, jpeg: Data([6]), windowIDs: [2], displayedAt: 6))
        let next = s.next(at: 6)
        #expect(next?.prompt.images == [Data([6])])
    }

    @Test("行名中带有操作入口时，同时保留控件角色，不把无关按钮送进列表对照")
    func actionInRow() throws {
        let task = Mission("有新展品到场时告诉我", feedback: .continuous, sampledContinuous: true, listOverview: true)
        var s = Session()
        s.start(task, at: 0)
        func frame(_ rows: String, _ n: UInt8) -> WindowSnapshot {
            WindowSnapshot(
                rows, at: Double(n), source: "AX + 画面", jpeg: Data([n]),
                hasTextEvidence: true, windowIDs: [5], displayedAt: Double(n))
        }
        s.observe(frame("Row 东厅\nRow 西厅", 1))
        let first = s.next(at: 1)
        s.complete(try #require(first), reply: "东厅和西厅", at: 1)
        s.observe(frame("Row 东厅 新增展品\nButton 新增展品\nRow 西厅\nButton 打印目录", 2))
        let next = s.next(at: 2)
        let job = try #require(next)
        #expect(job.prompt.input.contains("Button 新增展品") && !job.prompt.input.contains("打印目录"))
        let input = DecisionInput(
            task: task.instruction, evidence: job.reviewEvidence, answer: "东厅新增了展品",
            reported: job.reported)
        for layer: DecisionLayer in [.screen, .review] {
            let check = try input.prompt(layer: layer, structured: true)
            #expect(check.system.contains("控件名称"))
        }
    }

    @Test("详情只使用同一窗口最新取样，不会在暂停或切换窗口后沿用")
    func overviewDetails() throws {
        var s = Session()
        let mission = Mission("看看各展台", feedback: .continuous, sampledContinuous: true, listOverview: true)
        s.start(mission, at: 0)
        func image(_ i: UInt8, id: UInt32 = 1) -> WindowSnapshot {
            WindowSnapshot(
                "Row A 开放\nRow B 开放\nStaticText 票数 \(i)", at: Double(i), source: "AX + 画面",
                jpeg: Data([i]), hasTextEvidence: true, windowIDs: [id], displayedAt: Double(i))
        }
        s.observe(image(1))
        let pending = s.next(at: 1)
        let first = try #require(pending)
        s.observe(image(2))
        s.observe(image(3))
        s.complete(first, reply: "A 开放\nB 开放", at: 5, detailSubjects: ["A 开放"])
        var updated = s
        updated.observe(
            WindowSnapshot(
                "Row A 开放\nRow B 关闭", at: 4, source: "AX + 画面",
                jpeg: Data([4]), hasTextEvidence: true, windowIDs: [1], displayedAt: 4))
        let update = updated.next(at: 5)
        #expect(update?.inspectingDetails == false && update?.prompt.input.contains("B 关闭") == true)
        var other = s
        other.observe(image(4, id: 2))
        let changed = other.next(at: 5)
        #expect(changed?.inspectingDetails == false && changed?.prompt.images == [Data([4])])
        var paused = s
        paused.pause()
        let cancelled = paused.next(at: 5)
        #expect(cancelled == nil)
        let next = s.next(at: 5)
        let detail = try #require(next)
        #expect(detail.reported == "A 开放")
        #expect(detail.proposal("@check\nA 开放") == nil)
        #expect(detail.reviewCandidate("@check\nA 开放，还有 3 张票") != nil)
        #expect(detail.inspectingDetails && detail.prompt.images == [Data([3])])
        var offline = s
        offline.fail(detail, reason: "服务断开", at: 6)
        #expect(offline.next(at: 8) == nil)
        let retry = offline.next(at: 12)
        #expect(retry?.inspectingDetails == true && retry?.prompt.images == [Data([3])])
        s.complete(detail, reply: "@silent", at: 8)
        let finished = s.next(at: 10)
        #expect(finished == nil)
    }

    @Test("逐项跟进每次变化也保留已发记录，单独关注时间才把走时当作行变化", arguments: [false, true])
    func listClockMemory(trackClock: Bool) throws {
        var session = Session()
        let mission = Mission(
            "逐项汇报每次变化", feedback: .continuous,
            attention: trackClock ? [.everyChange, .clock] : [.everyChange, .stillPresent],
            sampledContinuous: true, listOverview: true)
        session.start(mission, at: 0)
        for i: UInt8 in 1...2 {
            session.observe(
                WindowSnapshot(
                    "Row 音乐厅 排练 \(i)分钟", at: Double(i), source: "AX + 画面",
                    jpeg: Data([i]), hasTextEvidence: true, windowIDs: [1], displayedAt: Double(i)))
            let pending = session.next(at: Double(i))
            let job = try #require(pending)
            if i == 2 {
                #expect(job.reported == "音乐厅正在排练")
                #expect(job.visualChangeOnly == !trackClock)
                #expect(job.prompt.images.count == (trackClock ? 1 : 2))
                #expect(job.prompt.input.contains("2分钟") == trackClock)
            }
            session.complete(job, reply: "音乐厅正在排练", at: Double(i) + 0.1)
        }
    }

    @Test("手选或自动规划的持续输出都按取样汇报，最后一次变化无需下一帧唤醒", arguments: [true, false])
    func manualOverview(automatic: Bool) throws {
        let prefs = try JSONDecoder().decode(
            TaskPlan.Preferences.self,
            from: Data(
                #"{"listOverview":false,"delivery":"\#(automatic ? "continuous" : "events")","interval":0,"idle":0,"attention":[],"stopText":""}"#
                    .utf8))
        let plan = TaskPlan(route: .init(apps: ["current"], mode: .observe), preferences: prefs)
        let mission = plan.mission("持续观察", override: automatic ? nil : .continuous)
        #expect(plan.mission("持续观察").feedback == (automatic ? .continuous : .events))
        var s = Session()
        s.start(mission, at: 0)
        func frame(_ i: UInt8, _ t: Double) -> WindowSnapshot {
            WindowSnapshot(
                "StaticText 风速 \(i)", at: t, source: "AX + 画面", jpeg: Data([i]),
                hasTextEvidence: true, windowIDs: [10], displayedAt: t)
        }
        s.observe(frame(1, 1))
        let pending = s.next(at: 1)
        let first = try #require(pending)
        #expect(first.retrospective)
        for i: UInt8 in 2...21 { s.observe(frame(i, Double(i))) }
        s.complete(first, reply: "取样时风速 1", at: 21.01)
        #expect(s.messages.last?.text == "取样回顾 · 取样时风速 1")
        #expect(s.messages.last?.capturedAt == 1)
        let final = s.next(at: 21.01)
        let next = try #require(final)
        #expect(!next.retrospective && next.observation.images == [Data([21])])
        s.complete(next, reply: "风速 21", at: 35)
        #expect(s.next(at: 90) == nil && s.messages.count == 2)
        s.observe(frame(22, 91))
        let pendingQuiet = s.next(at: 91)
        let quiet = try #require(pendingQuiet)
        s.observe(frame(23, 92))
        s.complete(quiet, reply: "@silent", at: 93)
        #expect(s.status == .observing && s.messages.count == 2)
        #expect(s.next(at: 93)?.revision == 23)
    }

    @Test("连续画面追过模型时仅允许带取样时间的普通回顾，不放过期的完成或介入结论")
    func liveSnapshotRecovery() throws {
        func sample(_ i: UInt8) -> WindowSnapshot {
            WindowSnapshot(
                "StaticText 读数 \(i)", at: Double(i), source: "AX + 画面", jpeg: Data([i]),
                hasTextEvidence: true, windowIDs: [3], displayedAt: Double(i))
        }
        for currentOnly in [false, true] {
            var session = Session()
            session.start(
                Mission("观察", feedback: .continuous, attention: currentOnly ? [.currentOnly] : []), at: 0)
            session.observe(sample(1))
            let pending = session.next(at: 1)
            let first = try #require(pending)
            for i in 2...4 { session.observe(sample(UInt8(i))) }
            session.discard(first)
            let next = session.next(at: 7)
            let fresh = try #require(next)
            #expect(fresh.retrospective == !currentOnly)
            #expect(fresh.prompt.images == [Data([4])])
            session.observe(sample(8))
            if currentOnly {
                #expect(!session.isCurrent(fresh))
                continue
            }
            #expect(session.requiresLiveEvidence(fresh, for: "任务已完成"))
            #expect(session.requiresLiveEvidence(fresh, for: "需要用户介入"))
            #expect(session.requiresLiveEvidence(fresh, for: "上传失败，存在阻塞"))
            #expect(session.requiresLiveEvidence(fresh, for: "网络已断开，出现错误"))
            var rejected = session
            rejected.discard(fresh)
            let retry = rejected.next(at: 10)
            #expect(retry?.retrospective == false)
            var quiet = session
            quiet.complete(fresh, reply: "@silent", at: 9)
            let follow = quiet.next(at: 10)
            let present = try #require(follow)
            quiet.observe(sample(11))
            quiet.observe(sample(12))
            quiet.discard(present)
            let catchUp = quiet.next(at: 14)
            #expect(catchUp?.retrospective == true && catchUp?.initial == true)
            #expect(catchUp?.previousText.isEmpty == true)
            session.complete(fresh, reply: "当时的读数为 4", at: 9)
            #expect(session.messages.last?.text.hasPrefix(Analysis.retrospectiveLabel) == true)
            #expect(session.messages.last?.capturedAt == 4)
            let latest = session.next(at: 10)
            let live = try #require(latest)
            #expect(!live.retrospective && live.observation.text == "StaticText 读数 8")
        }
    }

    @Test("只有完整解释本次像素变化的文字能省图，视觉问题和混合积压仍发图")
    func liveTextProof() throws {
        func frame(_ i: Int, textOnly: Bool) -> WindowSnapshot {
            WindowSnapshot(
                "StaticText \(i)", at: Double(i), source: "AX + 画面", jpeg: Data([UInt8(i)]),
                hasTextEvidence: true, windowIDs: [7], displayedAt: Double(i), textOnlyChange: textOnly)
        }
        for kind in ["label", "mixed", "visual", "backlog"] {
            var session = Session()
            session.start(
                Mission("观察", feedback: .continuous, attention: kind == "visual" ? [.visual] : []), at: 0)
            session.observe(frame(1, textOnly: false))
            let initial = session.next(at: 1)
            let first = try #require(initial)
            #expect(!first.prompt.images.isEmpty)
            session.complete(first, reply: "1", at: 1.1)
            if kind == "backlog" { session.observe(frame(2, textOnly: false)) }
            session.observe(frame(3, textOnly: kind != "mixed"))
            let follow = session.next(at: 6)
            let next = try #require(follow)
            #expect(next.prompt.images.isEmpty == (kind == "label"))
        }
    }

    @Test("AX 不变的视觉事件保留前图，首个新画面可立即判断")
    func liveImageEvent() throws {
        var session = Session()
        session.start(Mission("只关注新内容", feedback: .events), at: 0)
        for n in 1...2 {
            let now = Double(n)
            session.observe(
                WindowSnapshot(
                    "StaticText 画布", at: now, source: "AX + 画面", jpeg: Data([UInt8(n)]),
                    hasTextEvidence: true, windowIDs: [2], displayedAt: now))
            let pending = session.next(at: now, liveFrame: true)
            let job = try #require(pending)
            #expect(job.prompt.images == (n == 1 ? [Data([1])] : [Data([2]), Data([1])]))
            session.complete(job, reply: "@silent", at: now + 0.1)
        }
    }

    @Test("新画面先到时，静默只确认已经判过的那一帧，下一帧仍需处理")
    func liveQuietBaseline() throws {
        var session = Session()
        session.start(Mission("出现新内容再提醒", feedback: .events), at: 0)
        func frame(_ value: UInt8) -> WindowSnapshot {
            WindowSnapshot(
                "", at: Double(value), source: "画面", jpeg: Data([value]), windowIDs: [3],
                displayedAt: Double(value))
        }
        session.observe(frame(1))
        let pending = session.next(at: 1, liveFrame: true)
        let job = try #require(pending)
        session.observe(frame(2))
        session.complete(job, reply: "@silent", at: 3)
        #expect(session.messages.isEmpty && session.status == .observing)
        let next = session.next(at: 3, liveFrame: true)
        #expect(next?.initial == false && next?.prompt.images == [Data([2]), Data([1])])
    }

    @Test("定时点不决定过期，快速返回也不能把旧结论当作现在")
    func intervalEvidence() throws {
        for end in [3.0, 24.0] {
            var session = Session()
            session.start(Mission("检查当前状态", feedback: .interval(10)), at: 0)
            session.observe(WindowSnapshot("归档完成", at: 1))
            let pending = session.next(at: 1)
            let job = try #require(pending)
            session.observe(WindowSnapshot("归档重试", at: 2))
            session.complete(job, reply: "归档已完成", at: end)
            #expect(session.messages.isEmpty)
            let next = session.next(at: end)
            #expect(next?.observation.text == "归档重试")
        }
    }

    @Test("首次立即分析，10 秒定时点在忙时不重复请求，静止不再次推理")
    func periodic() throws {
        var session = Session()
        session.start(Mission("总结进度", feedback: .interval(10)), at: 0)
        session.observe(WindowSnapshot("正在编译", at: 0))
        let initial = session.next(at: 0)
        let first = try #require(initial)
        #expect(session.next(at: 10) == nil)
        #expect(session.status == .analyzing)
        session.complete(first, reply: "构建中", at: 13)
        #expect(session.messages.last?.text == "构建中")
        session.observe(WindowSnapshot("正在编译", at: 19))
        #expect(session.next(at: 20) == nil)
        #expect(session.status == .unchanged)
        #expect(session.lastCheck == 20)
    }

    @Test("推理期间内容变化，丢弃旧结论，合并瞬时事件并在返回后立刻处理最新画面")
    func coalesce() throws {
        var session = Session()
        session.start(Mission("监控", feedback: .interval(10)), at: 0)
        session.observe(WindowSnapshot("A", at: 0))
        let initial = session.next(at: 0)
        let first = try #require(initial)
        session.observe(WindowSnapshot("A\nERROR 27", at: 3))
        session.observe(WindowSnapshot("C", at: 7))
        #expect(session.next(at: 10) == nil)
        session.complete(first, reply: "只看到 A", at: 13)
        #expect(session.messages.isEmpty)
        let followUp = session.next(at: 13)
        let second = try #require(followUp)
        #expect(second.observation.text == "C")
        #expect(second.changes.contains("ERROR 27"))
        #expect(session.next(at: 13.1) == nil)
        session.complete(second, reply: "发现错误", at: 14)
        #expect(session.messages.map(\.text) == ["发现错误"])
    }

    @Test("暂停、停止、切窗、改指令和断流后，等待旧请求退出且不接收旧分片", arguments: ["pause", "stop", "switch", "edit", "unreadable"])
    func invalidate(operation: String) throws {
        var session = Session()
        session.start(Mission("上个任务", feedback: .interval(10)), at: 0)
        session.observe(WindowSnapshot("旧窗口", at: 0))
        let initial = session.next(at: 0)
        let old = try #require(initial)
        session.stream(old, text: "半条")
        #expect(session.partial == "半条")
        switch operation {
        case "pause": session.pause()
        case "stop": session.stop()
        case "unreadable": session.unavailable("锁屏")
        default: break
        }
        if operation == "pause" || operation == "stop" || operation == "unreadable" {
            #expect(session.partial.isEmpty)
            session.observe(WindowSnapshot("迟到的采集", at: 3))
            #expect(session.next(at: 10) == nil)
        }
        session.start(Mission("新任务", feedback: .interval(10)), at: 12)
        session.observe(WindowSnapshot("新窗口", at: 12))
        session.stream(old, text: "旧分片")
        #expect(session.partial.isEmpty)
        #expect(session.next(at: 12) == nil)
        session.complete(old, reply: "旧回答", at: 13)
        let current = session.next(at: 13)
        let fresh = try #require(current)
        #expect(fresh.mission.instruction == "新任务")
        #expect(fresh.changes.isEmpty)
        session.complete(fresh, reply: "新回答", at: 14)
        #expect(session.messages.map(\.text) == ["新回答"])
    }

    @Test("事件稳定后才通知，重复渲染的题目不重答，新一轮同错允许再次报告")
    func eventNotifications() throws {
        var s = Session()
        s.start(Mission("有新内容就提醒", feedback: .events), at: 0)
        func reply(_ at: Double, _ response: String) throws {
            let pending = s.next(at: at)
            let job = try #require(pending)
            s.complete(job, reply: response, at: at + 0.1)
        }
        s.observe(WindowSnapshot("历史", at: 0))
        try reply(0, "已读")
        s.observe(WindowSnapshot("出现问", at: 1))
        #expect(s.next(at: 1.1) == nil)
        s.observe(WindowSnapshot("出现问题", at: 1.2))
        try reply(2, "@event run1\n发现问题")
        s.observe(WindowSnapshot("出现问题。", at: 3))
        try reply(4, "@event run1\n重复通知")
        s.observe(WindowSnapshot("其他内容", at: 5))
        try reply(6, "@silent")
        s.observe(WindowSnapshot("再次出现问题", at: 7))
        try reply(8, "@event run2\n发现问题")
        #expect(s.messages.map(\.text) == ["已读", "发现问题", "发现问题"])
        #expect(s.next(at: 300) == nil)
    }

    @Test("标识的空格、分隔符变化不重报；同答案但新编号或新内容仍能发布")
    func stableQuestionIdentity() throws {
        var s = Session()
        s.start(Mission("有新题就给答案，不填写。", feedback: .events), at: 0)
        let answer = "37+5=42，对应选项 B。\n\n答案：B. 42"
        let samples = [
            ("题目加载中", "等待新题"),
            ("第1题\n37+5等于几？\n•A.40\n• B.42", "@event 第1题：37+5等于几？\n" + answer),
            ("第 1 题 37 + 5 等于几？\n• A.40\n• B.42\n页面附注", "@event 第 1 题 37 + 5 等于几?\n题目已可读：" + answer),
            ("第1题\n37+5等于几？\n• A.40\n• B.42\n页面附注变更", "@event 第1题：37+5等于几？\n还是 42。"),
            ("第2题\n37+5等于几？", "@event 第2题：37+5等于几？\n" + answer),
            ("第2题\n40+2等于几？", "@event 第2题：40+2等于几？\n40+2=42。"),
        ]
        for (index, pair) in samples.enumerated() {
            let t = Double(index * 5)
            s.observe(WindowSnapshot(pair.0, at: t, source: "OCR"))
            let pending = s.next(at: t + 1)
            let job = try #require(pending)
            if index == 2 { #expect(job.reviewCandidate(pair.1) == nil) }
            s.complete(job, reply: pair.1, at: t + 2)
        }
        #expect(s.messages.map(\.text) == ["等待新题", answer, answer, "40+2=42。"])
    }

    @Test("模型把要求复述在事件标记前时，仍去重且只复核和展示正文")
    func eventWithPreamble() throws {
        var s = Session()
        s.start(Mission("新题只答一次", feedback: .events), at: 0)
        let prefix = "第一行给出算式和结果，最后一行写“答案：选项字母. 数值”。只答一次，不填写、不提交。\n\n\n"
        let answer = "37+5=42，对应选项 B。\n\n答案：B. 42"
        let event = "@event 第1题 37+5等于几？\n" + answer
        let replies = ["仍在加载", event, prefix + event, prefix + "@silent", prefix + "@event 第2题\n新答案"]
        for (index, reply) in replies.enumerated() {
            let t = Double(index * 5)
            s.observe(WindowSnapshot("测试 \(index)", at: t))
            let pending = s.next(at: t + 1)
            let job = try #require(pending)
            let expected = [nil, answer, nil, nil, "新答案"] as [String?]
            #expect(job.reviewCandidate(reply) == expected[index])
            s.complete(job, reply: reply, at: t + 2)
        }
        #expect(s.messages.map(\.text) == ["仍在加载", answer, "新答案"])
    }

    @Test("孤立的控制标记和不完整的事件头不应作为正文提醒")
    func noControlText() throws {
        var s = Session()
        s.start(Mission("有新事件就提醒", feedback: .events), at: 0)
        let replies = ["已就绪", "@slient", "@event", "@event id-without-body", "@event id\n新事件"]
        for (index, reply) in replies.enumerated() {
            let t = Double(index * 5)
            s.observe(WindowSnapshot("测试 \(index)", at: t))
            let pending = s.next(at: t + 1)
            s.complete(try #require(pending), reply: reply, at: t + 2)
        }
        #expect(s.messages.map(\.text) == ["已就绪", "新事件"])
    }

    @Test("事件编号只出现在内部标识时，从新增原文保留编号，不展示模型编造的标识")
    func eventReference() throws {
        for key in ["ERROR 42: file not found", "ERROR 42", "private-id-17"] {
            var session = Session()
            session.start(Mission("只报告新增错误", feedback: .events), at: 0)
            session.observe(WindowSnapshot("$ build", at: 0))
            let first = session.next(at: 0)
            session.complete(try #require(first), reply: "运行中", at: 1)
            session.observe(WindowSnapshot("$ build\nERROR 42: file not found", at: 2))
            let next = session.next(at: 3)
            session.complete(try #require(next), reply: "@event \(key)\n文件不存在。", at: 4)
            let message = try #require(session.messages.last)
            #expect(message.text.contains("ERROR 42") == key.hasPrefix("ERROR"))
            #expect(!message.text.contains("private-id"))
        }
    }

    @Test("先给出正文、重绘后才补上事件标识时，只出卡一次并记住标识")
    func delayedEventKey() throws {
        var session = Session()
        session.start(Mission("新题答一次", feedback: .events), at: 0)
        let answer = "37+5=42\n答案：B. 42"
        let replies = ["加载中", answer, "@event q1\n" + answer, "@event q1\n改述答案", "@event q2\n" + answer]
        for (n, reply) in replies.enumerated() {
            let time = Double(n * 5)
            session.observe(WindowSnapshot("画面 \(n)", at: time))
            let pending = session.next(at: time + 1)
            let job = try #require(pending)
            if n == 1 { #expect(job.reviewCandidate(reply) == answer) }
            if n == 2 { #expect(job.reviewCandidate(reply) == nil) }
            session.complete(job, reply: reply, at: time + 2)
            #expect(session.messages.count == [1, 2, 2, 2, 3][n])
        }
    }

    @Test("离线按退避节奏重试，不能误报无变化，重试只看最新状态")
    func offlineRetry() throws {
        var s = Session()
        s.start(Mission("盯进度", feedback: .interval(10)), at: 0)
        s.observe(WindowSnapshot("A", at: 0))
        let initial = s.next(at: 0)
        let job = try #require(initial)
        s.fail(job, reason: "模型不可用", at: 1)
        #expect(s.status == .offline("模型不可用"))
        s.observe(WindowSnapshot("B", at: 2))
        #expect(s.next(at: 3) == nil)
        let retry = s.next(at: 6)
        let recovered = try #require(retry)
        #expect(recovered.observation.text == "B")
        s.complete(recovered, reply: "恢复", at: 7)
        #expect(s.status == .observing)
    }

    @Test("持续有日志时，本周期的摘要标明采集时间，新增行留给下一周期，不重复积压")
    func busyWindow() throws {
        var s = Session()
        s.start(Mission("监控", feedback: .interval(10)), at: 0)
        s.observe(WindowSnapshot("进度 10%", at: 0))
        let initial = s.next(at: 0)
        let first = try #require(initial)
        s.observe(WindowSnapshot("进度 10%\n进度 20%", at: 1))
        s.complete(first, reply: "进度为 10%", at: 1.5)
        #expect(s.messages.last?.capturedAt == 0)
        #expect(s.next(at: 1.5) == nil)
        s.observe(WindowSnapshot("进度 10%\n进度 20%\n进度 40%", at: 3))
        let scheduled = s.next(at: 10)
        let next = try #require(scheduled)
        #expect(next.changes.contains("20%"))
        #expect(next.changes.contains("40%"))
        #expect(!next.changes.contains("10%"))
    }

    @Test("首次推理期间出现了第一条错误，不能把它重新归入历史基线")
    func firstChangeDuringBaseline() throws {
        var session = Session()
        session.start(Mission("有新报错就解释", feedback: .events), at: 0)
        session.observe(WindowSnapshot("$ make", at: 0))
        let pending = session.next(at: 0)
        let job = try #require(pending)
        session.observe(WindowSnapshot("$ make\nERROR 42", at: 1))
        session.complete(job, reply: "等待运行", at: 3)
        #expect(session.messages.isEmpty)
        let followUp = session.next(at: 3)
        let current = try #require(followUp)
        #expect(!current.initial)
        #expect(current.prompt.input.contains("ERROR 42"))
    }

    @Test("一小时虚拟时钟：静止窗口只有首次请求，360 个摘要时点不遗漏")
    func staticHour() throws {
        var s = Session()
        s.start(Mission(String(repeating: "关注各个任务。", count: 400), feedback: .interval(10)), at: 0)
        var checks = 0
        var calls = 0
        for second in 0...3600 {
            let t = Double(second)
            let previous = s.lastCheck
            s.observe(WindowSnapshot("A", at: t))
            if let job = s.next(at: t) {
                #expect(job.mission.instruction.count == 2800)
                calls += 1
                s.complete(job, reply: "已开始", at: t + 0.3)
            }
            if s.lastCheck != previous && second > 0 { checks += 1 }
        }
        #expect(calls == 1)
        #expect(checks == 360)
        #expect(s.messages.count == 1)
    }

    @Test("模型执行时撤回权限，无论何时到达的成功或失败都不能重新显示")
    func revoked() throws {
        var s = Session()
        s.start(Mission("监控", feedback: .interval(10)), at: 0)
        s.observe(WindowSnapshot("A", at: 0))
        let initial = s.next(at: 0)
        let job = try #require(initial)
        s.unavailable("权限撤回")
        s.complete(job, reply: "不应出现", at: 1)
        s.fail(job, reason: "旧请求失败", at: 2)
        #expect(s.status == .unreadable("权限撤回"))
        #expect(s.messages.isEmpty)
        #expect(s.next(at: 10) == nil)
    }

    @Test("模型长时间占用时只保存最近增量，明确标出被截断的变化")
    func boundedChanges() throws {
        var s = Session()
        s.start(Mission("监控", feedback: .interval(10)), at: 0)
        s.observe(WindowSnapshot("A", at: 0))
        let initial = s.next(at: 0)
        let job = try #require(initial)
        for n in 1...30 {
            s.observe(WindowSnapshot(String(repeating: "阶段\(n) ", count: 500), at: Double(n)))
            #expect(s.next(at: Double(n)) == nil)
        }
        s.complete(job, reply: "旧内容", at: 31)
        let pending = s.next(at: 31)
        let newest = try #require(pending)
        #expect(newest.changes.count <= 8000)
        #expect(newest.changes.contains("省略"))
        #expect(newest.changes.contains("阶段30"))
        #expect(s.messages.isEmpty)
    }

    @Test("晚到的首次采集以第一次有效取样为起点，下一轮不挤在首张卡后面")
    func delayedBaseline() throws {
        var s = Session()
        s.start(Mission("盯进度", feedback: .interval(10)), at: 0)
        s.observe(WindowSnapshot("A", at: 28))
        let initial = s.next(at: 28)
        let first = try #require(initial)
        s.complete(first, reply: "进度", at: 29)
        s.observe(WindowSnapshot("B", at: 30))
        #expect(s.next(at: 30) == nil)
        let next = s.next(at: 38)
        #expect(next?.observation.text == "B")
    }
}

extension SessionTests {
    @Test("选项作为事件标识的一部分，顺序互换后应复核新的回答")
    func questionOptions() throws {
        var s = Session()
        s.start(Mission("遇到新题给答案", feedback: .events), at: 0)
        let stem = "第 1 题：2 + 3 等于几？\n"
        let samples = [
            ("A. 4\nB. 5", "@event 2+3 A.4 B.5\n答案是 B. 5"),
            ("A.4\nB.5\n附注一", "@event 2 + 3 A.4 B.5\n正确答案是 B，5。"),
            ("A.5\nB.4", "@event 2+3 A.5 B.4\n正确答案是 A，5。"),
            ("A. 5\nB. 4\n附注二", "@event 2 + 3 A.5 B.4\n答案是 A。"),
        ]
        for (n, pair) in samples.enumerated() {
            let time = Double(n * 5)
            s.observe(WindowSnapshot(stem + pair.0, at: time))
            let pending = s.next(at: time + 1)
            let job = try #require(pending)
            #expect((job.reviewCandidate(pair.1) == nil) == (n == 1 || n == 3))
            s.complete(job, reply: pair.1, at: time + 1.3)
        }
        #expect(s.messages.map(\.text) == ["答案是 B. 5", "正确答案是 A，5。"])
    }

    @Test("事件标识保留独立发生的编号，重绘和回滚不会触发已通知事件")
    func errorRuns() throws {
        var s = Session()
        s.start(Mission("出现新错误就告诉我", feedback: .events), at: 0)
        let a = "run #12\nERROR 42: file not found"
        let b = "run #13\nERROR 42: file not found"
        let samples = [
            ("run #12", "等待错误"),
            (a, "@event run #12 ERROR 42\n12 号运行出错。"),
            (a + "\nwaiting…", "@event run #12 ERROR 42\n又出现错误。"),
            (a + "\n" + b, "@event run #13 ERROR 42\n13 号运行出错。"),
            (a, "@event run #12 ERROR 42\n旧记录回滚。"),
        ]
        for (n, sample) in samples.enumerated() {
            let time = Double(n * 5)
            s.observe(WindowSnapshot(sample.0, at: time))
            let pending = s.next(at: time + 1)
            let job = try #require(pending)
            s.complete(job, reply: sample.1, at: time + 2)
        }
        #expect(s.messages.map(\.text) == ["等待错误", "12 号运行出错。", "13 号运行出错。"])
    }
}

extension SessionTests {
    @Test("回滚历史时明确标出被移除内容，静默不占用新事件的标识")
    func priorErrorsIgnored() throws {
        var s = Session()
        s.start(Mission("有新报错才通知", feedback: .events), at: 0)
        let history = "$ build 1\nERROR 10: previous failure"
        s.observe(WindowSnapshot(history + "\n$ build 2", at: 0))
        let initial = s.next(at: 0)
        let job = try #require(initial)
        #expect(job.prompt.system.contains("基线"))
        let local = "正在等待新变化。"
        s.complete(job, reply: local, at: 0.1)
        s.observe(WindowSnapshot(history, at: 3))
        let next = s.next(at: 4)
        let old = try #require(next)
        #expect(old.prompt.input.contains("已从窗口消失"))
        #expect(old.reviewCandidate("@silent") == nil)
        s.complete(old, reply: "@silent", at: 4.2)
        #expect(s.messages.map(\.text) == [local])
        s.observe(WindowSnapshot("$ build 3\nERROR 10: previous failure", at: 8))
        let new = s.next(at: 9)
        #expect(new?.reviewCandidate("@event 10\n第 3 次报错 10") != nil)
    }
}

extension SessionTests {
    @Test("纯图片重绘后省略事件头但重复题号与解答只出一次，换题或算式变化仍报告")
    func visualQuestionRedraw() throws {
        var session = Session()
        session.start(Mission("见到新题就回答一次", feedback: .events), at: 0)
        let body = "37 + 5 = 42，对应选项 B。\n答案：B. 42"
        let replies = [
            "题目加载中",
            "@event 第1题：37 + 5 等于几？\n" + body,
            "第 1 题 37+5=42，对应选项B。\n\n答案：B. 42",
            "@event 第 1 题 37+5 等于几?\n" + body,
            "@event 第2题：37 + 5 等于几？\n" + body,
            "第2题 40 + 2 = 42，对应选项 B。\n答案：B. 42",
        ]
        for (i, text) in replies.enumerated() {
            let time = Double(i * 4)
            session.observe(WindowSnapshot("", at: time, source: "画面", jpeg: .init([UInt8(i)])))
            let next = session.next(at: time + 1)
            let job = try #require(next)
            if i == 2 || i == 3 { #expect(job.reviewCandidate(text) == nil) }
            session.complete(job, reply: text, at: time + 2)
            #expect(session.messages.count == [1, 2, 2, 2, 3, 4][i])
        }
    }
}

extension SessionTests {
    @Test("没有事件标识时可忽略重复多行正文中省略的标签，时间值中的冒号仍能区分不同事件")
    func unlabeledRedraw() throws {
        var state = Session()
        state.start(Mission("有更新就告诉我", feedback: .events), at: 0)
        let replies = [
            "@silent", "@event 1:23\n出发地相同\n目的地：北站", "出发地相同\n北站",
            "@event 12:3\n出发地相同\n目的地：北站", "出发地改变\n北站",
        ]
        for (i, reply) in replies.enumerated() {
            let now = Double(i * 4)
            state.observe(WindowSnapshot("样例 \(i)", at: now))
            let pending = state.next(at: now + 1)
            let job = try #require(pending)
            state.complete(job, reply: reply, at: now + 2)
            #expect(state.messages.count == [1, 2, 2, 3, 4][i])
        }
    }
}

extension SessionTests {
    @Test("模型忽略标识或仅多加末尾标点时，重复正文不再次发布")
    func punctuationOnly() throws {
        var s = Session()
        s.start(Mission("有动静才告诉我", feedback: .events), at: 0)
        for (n, response) in ["@silent", "本轮结果\nB. 42", "本轮结果\nB. 42.", "本轮结果\nB. 42。", "本轮结果\nB. 43"].enumerated()
        {
            let t = Double(n * 5)
            s.observe(WindowSnapshot("画面 \(n)", at: t))
            let pending = s.next(at: t + 1)
            s.complete(try #require(pending), reply: response, at: t + 2)
        }
        #expect(s.messages.count == 3 && s.messages.last?.text.hasSuffix("43") == true)
    }
}

extension SessionTests {
    @Test("先前完整回答没有事件头时保留历史，同一份多行结果增加短标签不重报")
    func headingOnly() throws {
        var s = Session()
        s.start(Mission("命中时提醒", feedback: .events), at: 0)
        for (i, response) in [
            "@silent", "北门有 5 人\n估算：2 分钟", "本次观察：北门有 5 人\n估算：2 分钟",
            "南门有 5 人\n估算：2 分钟",
        ].enumerated() {
            let t = Double(i * 4)
            s.observe(WindowSnapshot("画面 \(i)", at: t))
            let pending = s.next(at: t + 1)
            let job = try #require(pending)
            if i == 2 {
                #expect(job.prompt.input.contains("北门有 5 人"))
                #expect(!job.prompt.input.contains("尚未通知过任何事件"))
                #expect(job.reviewCandidate(response) == nil)
            }
            s.complete(job, reply: response, at: t + 2)
        }
        #expect(s.messages.count == 3 && s.messages.last?.text.contains("南门") == true)
    }
}

extension SessionTests {
    @Test("事件头插在结果中间时保留首行，重绘没有标记时仍去重")
    func misplacedHeader() throws {
        var s = Session()
        s.start(Mission("只在变化时说明原因和结论", feedback: .events), at: 0)
        let result = "东门已经开放\n入口位于北侧。"
        let answers = ["@silent", "东门已经开放\n@event 东门\n入口位于北侧。", result]
        for (i, answer) in answers.enumerated() {
            let time = Double(i * 4)
            s.observe(WindowSnapshot("截图 \(i)", at: time))
            let pending = s.next(at: time + 1)
            let job = try #require(pending)
            if i == 1 { #expect(job.reviewCandidate(answer) == result) }
            if i == 2 { #expect(job.reviewCandidate(answer) == nil) }
            s.complete(job, reply: answer, at: time + 2)
        }
        #expect(s.messages.count == 2 && s.messages.last?.text == result)
    }
}
