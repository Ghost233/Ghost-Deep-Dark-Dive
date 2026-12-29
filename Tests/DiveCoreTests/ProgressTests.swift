import Foundation
import Testing

@testable import DiveCore

@Suite("通用变化与静默提醒")
struct ProgressTests {
    @Test("来源和行的内容不影响变化处理，同帧的其他信息不会被筛掉", arguments: ["AX", "OCR", "AX + OCR"])
    func mixedContent(source: String) throws {
        for (before, after) in [
            ("Row 进行中 3 个子代理运行中 修复报错", "Row 进行中 4 个子代理运行中 修复报错"),
            ("Row 昨收 37.1", "Row 昨收 38.5"),
            ("Group 色温 3500K", "Group 色温 4500K"),
            ("Field 等待确认", "Field 已收到"),
            ("静音", "有声"),
        ] {
            var s = Session()
            s.start(Mission("按我的要求比较新旧内容", feedback: .continuous), at: 0)
            let first = before + "\nStaticText 网络正常"
            let second = after + "\nStaticText 磁盘已满"
            s.observe(WindowSnapshot(first, at: 0, source: source))
            let initial = s.next(at: 0)
            let baseline = try #require(initial)
            #expect(baseline.evidence == first)
            s.complete(baseline, reply: "已读取", at: 0.2)
            s.observe(WindowSnapshot(second, at: 1, source: source))
            let pending = s.next(at: 1)
            let next = try #require(pending)
            #expect(next.previousText == first && next.observation.text == second)
            if source == "AX" && before.hasPrefix("Row ") {
                #expect(next.evidence.contains("列表行内容：" + before.dropFirst(4)))
                #expect(next.evidence.contains("列表行内容：" + after.dropFirst(4)))
            } else {
                #expect(next.evidence.contains(before) && next.evidence.contains(after))
            }
            #expect(next.evidence.contains("磁盘已满"))
            s.complete(next, reply: "@silent", at: 1.1)
            #expect(s.messages.map(\.text) == ["已读取"])
            #expect(s.next(at: 20) == nil)
        }
    }

    @Test("反向变化、字段不可读和恢复时前值来自最近一次实际读取，不从历史回复猜测")
    func previousValue() throws {
        var s = Session()
        s.start(Mission("有变化就说", feedback: .continuous), at: 0)
        var previous = ""
        for (n, value) in ["3", "4", "3", "", "3", "2"].enumerated() {
            let current = "Row 内容甲 \(value)\nRow 内容乙 0"
            let now = Double(n * 3)
            s.observe(WindowSnapshot(current, at: now))
            let next = s.next(at: now)
            let job = try #require(next)
            #expect(job.previousText == previous)
            #expect(job.observation.text == current)
            #expect(job.initial == (n == 0))
            s.complete(job, reply: n == 3 ? "@silent" : "反馈 \(n)", at: now + 1)
            previous = current
        }
        #expect(s.messages.count == 5)
    }

    @Test("增量不反复附带未变的大段内容，新增的同名行也要保留")
    func delta() throws {
        var s = Session()
        s.start(Mission("观察变化", feedback: .continuous), at: 0)
        let rest = String(repeating: "原文的长段内容\n", count: 640)
        let first = "标题甲\n" + rest + "末行"
        s.observe(WindowSnapshot(first, at: 0))
        let baseline = s.next(at: 0)
        s.complete(try #require(baseline), reply: "开始", at: 0.1)
        let second = "标题乙\n" + rest + "更新"
        s.observe(WindowSnapshot(second, at: 2))
        let changed = s.next(at: 2)
        let job = try #require(changed)
        #expect(job.evidence.contains("标题乙") && job.evidence.contains("更新"))
        #expect(job.evidence.count < first.count / 2)
        s.complete(job, reply: "已更新", at: 2.1)
        s.observe(WindowSnapshot(second + "\n更新", at: 3))
        let more = s.next(at: 3)
        let append = try #require(more)
        #expect(append.appended && append.evidence.contains("更新"))
        #expect(!append.evidence.contains("原文的长段内容"))
    }

    @Test("每段持续静止只检查一次，下一次真实变化后重新计时", arguments: [Feedback.continuous, .events])
    func idle(feedback: Feedback) throws {
        var s = Session()
        s.start(Mission("连续十秒没变化就提醒我", feedback: feedback, attention: [.idleOnly], idleSeconds: 10), at: 0)
        for i in 0...2 {
            let time = Double(100 * i)
            s.observe(WindowSnapshot("StaticText 读数 \(i) 1秒", at: time))
            let pending = s.next(at: time + 1)
            s.complete(try #require(pending), reply: "@silent", at: time + 2)
            s.observe(WindowSnapshot("StaticText 读数 \(i) 10秒", at: time + 9))
            #expect(s.next(at: time + 9.99) == nil)
            let check = s.next(at: time + 10)
            let request = try #require(check)
            #expect(request.quietSeconds == 10)
            #expect(request.prompt.input.contains("连续 10 秒没有变化"))
            s.complete(request, reply: "@silent", at: time + 11)
            #expect(s.next(at: time + 99) == nil)
        }
        #expect(s.messages.count == 1)
    }

    @Test("暂停、换目标和不可读重置计时，恢复前没有可供分析的旧画面")
    func freshness() throws {
        let goal = Mission("30 秒无更新时通知", feedback: .events, idleSeconds: 30)
        for operation in ["pause", "switch", "unavailable"] {
            var s = Session()
            s.start(goal, at: 0)
            s.observe(WindowSnapshot("内容甲", at: 0))
            let first = s.next(at: 0)
            s.complete(try #require(first), reply: "已读取", at: 1)
            switch operation {
            case "pause": s.pause()
            case "switch": s.stop()
            default: s.unavailable("权限被撤销")
            }
            #expect(s.next(at: 40) == nil)
            s.start(goal, at: 50)
            s.observe(WindowSnapshot("内容乙", at: 50))
            let pending = s.next(at: 50)
            let job = try #require(pending)
            #expect(job.initial && job.previousText.isEmpty && job.evidence == "内容乙")
            s.complete(job, reply: "新状态", at: 50.1)
            #expect(s.next(at: 79) == nil)
            #expect(s.next(at: 80)?.quietSeconds == 30)
        }
    }

    @Test("两次局部重绘恢复原文后不将短暂中间状态作为当前依据")
    func transient() throws {
        var s = Session()
        s.start(Mission("只显示最新状态", feedback: .continuous, attention: [.currentOnly]), at: 0)
        s.observe(WindowSnapshot("总数 4", at: 0))
        let pending = s.next(at: 0)
        s.complete(try #require(pending), reply: "总数 4", at: 0.1)
        s.observe(WindowSnapshot("总数 1", at: 1))
        s.observe(WindowSnapshot("总数 4", at: 1.1))
        if let latest = s.next(at: 2) {
            #expect(latest.evidence == "总数 4")
            s.complete(latest, reply: "总数 4", at: 2.1)
        }
        #expect(s.messages.count == 1)
    }

    @Test("非列表也过滤纯计时，不能吞掉百分比、日志、时间要求与新错误")
    func unstructuredClock() throws {
        for watchClock in [false, true] {
            var s = Session()
            s.start(
                Mission(
                    watchClock ? "盯着任务计时变化" : "盯着任务情况", feedback: .continuous,
                    attention: watchClock ? [.clock] : []), at: 0)
            s.observe(WindowSnapshot("Button 运行中 查看记录 59秒\nStaticText 59秒\n构建 32%", at: 0))
            let old = s.next(at: 0)
            s.complete(try #require(old), reply: "构建中", at: 0.1)
            s.observe(WindowSnapshot("Button 运行中 查看记录 1分0秒\nStaticText 1分0秒\n构建 32%", at: 1))
            let clock = s.next(at: 1)
            #expect((clock != nil) == watchClock)
            if let clock { s.complete(clock, reply: "一分钟", at: 1.3) }
            s.observe(WindowSnapshot("Button 运行中 查看记录 1分1秒\nStaticText 1分1秒\n构建 33%\nERROR 50", at: 2))
            let next = s.next(at: 2)
            #expect(next?.evidence.contains("33%") == true)
            #expect(next?.evidence.contains("ERROR 50") == true)
        }
    }
}

extension ProgressTests {
    @Test("属性不可见与恢复不是零，数值变化保留完整内容，不按应用或字段名分流")
    func missingField() throws {
        for label in ["图层甲", "水位站丁", "风向标", "档位二"] {
            var s = Session()
            s.start(Mission("关注变化", feedback: .continuous), at: 0)
            for (i, value) in ["21 个单位 ", "", "12 个单位 ", "13 个单位 "].enumerated() {
                let t = Double(i * 5)
                s.observe(WindowSnapshot("Row 已连接 " + value + label, at: t))
                let pending = s.next(at: t)
                let job = try #require(pending)
                if i == 1 { #expect(job.evidence.contains("21 个单位 → 未显示")) }
                if i == 2 { #expect(job.evidence.contains("未显示 → 12 个单位")) }
                if i == 3 { #expect(job.evidence.contains("12 → 13")) }
                #expect(job.evidence.contains(label))
                s.complete(job, reply: "@silent", at: t + 1)
            }
        }
    }
}

extension ProgressTests {
    @Test("长页面滚动只提交少数新增和移除的行，避免不相关的完整页面反复进入模型")
    func shiftingPage() throws {
        var s = Session()
        s.start(Mission("说明变化", feedback: .continuous), at: 0)
        let lines = (0..<500).map { "StaticText \($0) 原始标签 这些内容保持不变" }
        s.observe(WindowSnapshot(lines.joined(separator: "\n"), at: 0))
        let first = s.next(at: 0)
        s.complete(try #require(first), reply: "已经看到", at: 0.1)
        var shifted = Array(lines.dropFirst(2)) + ["刚刚新增 1", "刚刚新增 2"]
        shifted[120] = "StaticText 刚刚变动"
        s.observe(WindowSnapshot(shifted.joined(separator: "\n"), at: 1))
        let next = s.next(at: 1)
        let job = try #require(next)
        #expect(job.evidence.count < 700)
        #expect(job.evidence.contains("刚刚变动"))
        #expect(job.evidence.contains("刚刚新增 2"))
        #expect(job.evidence.contains(lines[122]))
        #expect(!job.evidence.contains(lines[210]))
    }

    @Test("只重排而未增删时保留新的顺序，重复行不会被当作同一条")
    func reordered() {
        let old = WindowSnapshot("第一行\n第二行\n第三行", at: 1)
        let new = WindowSnapshot("第二行\n第一行\n第三行", at: 2)
        #expect(new.difference(from: old, compactRedraw: true).contains("第二行\n第一行"))
        let repeatLine = WindowSnapshot("第二行\n第二行\n第一行\n第三行", at: 3)
        #expect(repeatLine.difference(from: old, compactRedraw: true) == "第二行")
    }
}

extension ProgressTests {
    @Test("等待和剩余时长是读数，不能被当作自动走动的时间标签", arguments: [Feedback.continuous, .events])
    func visibleDurationChange(_ feedback: Feedback) throws {
        for label in ["Row 公交车 南湖线路 等待", "StaticText 队列 剩余", "Row Download ETA:"] {
            var s = Session()
            s.start(Mission("关注数值变化", feedback: feedback), at: 0)
            s.observe(WindowSnapshot("\(label) 23 分钟", at: 0))
            let first = s.next(at: 0)
            s.complete(try #require(first), reply: "@silent", at: 0.1)
            s.observe(WindowSnapshot("\(label) 17 分钟", at: 1))
            let changed = s.next(at: 2)
            #expect(changed?.evidence.contains("17") == true)
        }
        let before = WindowSnapshot("StaticText 上次更新 23 分钟前", at: 1)
        let after = WindowSnapshot("StaticText 上次更新 24 分钟前", at: 60)
        #expect(after.updatesOnlyClocks(from: before))
        let mixed = WindowSnapshot(before.text + "\nOCR 北区 8 米", at: 1, source: "AX + OCR")
        let next = WindowSnapshot(after.text + "\nOCR 北区 8 米", at: 60, source: "AX + OCR")
        let real = WindowSnapshot(after.text + "\nOCR 北区 9 米", at: 60, source: "AX + OCR")
        #expect(next.updatesOnlyClocks(from: mixed))
        #expect(!real.updatesOnlyClocks(from: mixed))
    }
}

extension ProgressTests {
    @Test("只解释 AX 的行首角色，保留控件实际名称、原始采样和前后值")
    func readableChange() throws {
        for (role, label) in [("StaticText", "文本内容"), ("Button", "按钮文字"), ("Row", "列表行内容")] {
            var s = Session()
            s.start(Mission("有变化就汇报", feedback: .continuous), at: 0)
            let old = "\(role) Row 数据 17 个"
            let new = "\(role) Row 数据 23 个"
            s.observe(WindowSnapshot(old, at: 0))
            let first = s.next(at: 0)
            s.complete(try #require(first), reply: "已读取", at: 0.1)
            s.observe(WindowSnapshot(new, at: 1))
            let pending = s.next(at: 1)
            let next = try #require(pending)
            let prompt = next.observationPrompt(markFindings: true)
            #expect(next.observation.text == new && next.previousText == old)
            #expect(prompt.input.contains("之前「\(label)：Row 数据 17 个」 → 现在「\(label)：Row 数据 23 个」"))
            #expect(prompt.input.contains("17 → 23") && !prompt.input.contains("…"))
            #expect(prompt.input == next.evidence)
            #expect(prompt.system.contains("属性") && prompt.system.contains("单位"))
        }
    }
}

extension ProgressTests {
    @Test("复合 AX 标签内的走时不发卡，数字、选中状态、异常和等待时间仍可触发")
    func clocksInsideFields() {
        func skipped(_ before: String, _ after: String, attention: Set<Mission.Attention> = []) -> Bool {
            WindowSnapshot(after, at: 60).updatesOnlyClocks(
                from: WindowSnapshot(before, at: 0), attention: attention)
        }
        let old = "Row 操作记录 8分钟 · 已选中\nStaticText 8分钟"
        let now = "Row 操作记录 9分钟 · 已选中\nStaticText 9分钟"
        #expect(skipped(old, now))
        #expect(!skipped(old, now, attention: [.clock]))
        #expect(skipped("Button 提醒 · 59秒 · 可用", "Button 提醒 · 1分0秒 · 可用"))
        #expect(skipped("Row 连接 23分钟 · 1分钟前", "Row 连接 24分钟 · 2分钟前"))
        #expect(!skipped(old, now.replacing("已选中", with: "已取消")))
        #expect(!skipped(old, now + " ERROR 29"))
        #expect(!skipped("Row 8分钟 · 5 项", "Row 9分钟 · 6 项"))
        #expect(!skipped("StaticText 预计等待 8分钟 · 提示", "StaticText 预计等待 5分钟 · 提示"))
        #expect(!skipped("Row 剩余 · 23分钟 · 只读", "Row 剩余 · 17分钟 · 只读"))
        #expect(!skipped("警告 1分钟 · 失败", "警告 2分钟 · 失败"))
        let previous = WindowSnapshot(old, at: 0, source: "OCR")
        let latest = WindowSnapshot(now, at: 60, source: "OCR")
        #expect(!latest.updatesOnlyClocks(from: previous))
    }
}
