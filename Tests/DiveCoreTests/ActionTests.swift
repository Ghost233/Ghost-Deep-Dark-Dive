import Foundation
import Testing

@testable import DiveCore
@testable import DiveMac

@Suite("前后台操作边界")
struct ActionTests {
    @Test("离线决策按结构解码，不用固定按钮名或方向词判断用户意图")
    func safeDecision() throws {
        let press = try ActionDecision.parse(#"{"action":"press","target":"下一页","reason":"查看后续"}"#)
        #expect(press.target == "下一页")
        #expect(try ActionDecision.parse(#"{"action":"key","target":"cmd+f","reason":"查找"}"#).target == "cmd+f")
        for raw in [
            #"{"action":"key","target":"right"}"#,
            #"{"action":"key","target":"left","reason":"移动","extra":"x"}"#,
            #"{"action":"key","target":"left","target":"right","reason":"移动"}"#,
            #"{"action":"shell","target":"ls","reason":"查看"}"#,
            #"{"action":"done","target":"","reason":"已完成"}"#,
        ] {
            #expect(throws: ActionError.self) { try ActionDecision.parse(raw) }
        }
    }

    @Test("前台操作分别说明目标未打开、同应用换窗、被遮挡或另一个应用正在接收输入")
    func recipientFailures() {
        let target = Target(id: 2, pid: 34, launched: nil, app: "画板", title: "A", bounds: .zero)
        let sibling = Target(id: 3, pid: 34, launched: nil, app: "画板", title: "B", bounds: .zero)
        let other = Target(id: 4, pid: 35, launched: nil, app: "编辑器", title: "C", bounds: .zero)
        func reason(_ front: Int32?, _ windows: [Target]) -> String {
            ControlGate.denial(target, mode: .drive, front: front, windows: windows)?.localizedDescription ?? ""
        }
        #expect(reason(34, [target, other]).isEmpty)
        #expect(reason(35, [other, target]).contains("请先切到「画板」"))
        #expect(reason(34, [sibling, target]).contains("另一个窗口"))
        #expect(reason(34, [other, target]).contains("最前面"))
        #expect(reason(34, [sibling]).contains("未找到"))
        #expect(!ActionError.changed.localizedDescription.contains("焦点"))
    }

    @Test("前台操作必须命中当前窗口。后台允许其他应用挡住目标，不能串到同应用另一窗口")
    func controlGuard() {
        let target = Target(id: 2, pid: 34, launched: nil, app: "Fixture", title: "A", bounds: .zero)
        let sibling = Target(id: 3, pid: 34, launched: nil, app: "Fixture", title: "A", bounds: .zero)
        let other = Target(id: 4, pid: 35, launched: nil, app: "Editor", title: "B", bounds: .zero)
        #expect(ControlGate.allows(target, mode: .drive, front: 34, windows: [target, other]))
        #expect(!ControlGate.allows(target, mode: .drive, front: 35, windows: [other, target]))
        #expect(ControlGate.allows(target, mode: .background, front: 35, windows: [other, target]))
        let renamed = Target(id: 2, pid: 34, launched: nil, app: "Fixture", title: "Changed", bounds: .zero)
        #expect(ControlGate.allows(target, mode: .background, front: 35, windows: [other, renamed]))
        let moved = Target(
            id: 2, pid: 34, launched: nil, app: "Fixture", title: "A",
            bounds: CGRect(x: 10, y: 10, width: 40, height: 40))
        #expect(!ControlGate.allows(target, mode: .background, front: 35, windows: [other, moved]))
        #expect(!ControlGate.allows(target, mode: .background, front: 34, windows: [target, other]))
        #expect(!ControlGate.allows(target, mode: .background, front: nil, windows: [target]))
        #expect(!ControlGate.allows(target, mode: .background, front: 34, windows: [sibling, target]))
        #expect(!ControlGate.allows(target, mode: .watch, front: 34, windows: [target]))
        #expect(!ControlGate.allows(target, mode: .follow, front: 34, windows: [target]))
    }
}

extension ActionTests {
    @Test("只用新画面判断有无变化，不按按钮名称或界面上的页码猜测任务成败")
    func pageEffect() {
        let before = WindowSnapshot("StaticText 当前位置 A\nStaticText 耗时 00:00:01", at: 1)
        let step = PendingStep(sentAt: 2, before: before)
        #expect(!step.hasEffect(WindowSnapshot("B", at: 1.5)))
        #expect(!step.hasEffect(WindowSnapshot("StaticText 当前位置 A\nStaticText 耗时 00:00:02", at: 3)))
        let move = PendingStep(sentAt: 2, before: WindowSnapshot("A", at: 1))
        #expect(!move.hasEffect(WindowSnapshot("A", at: 3)))
        #expect(move.hasEffect(WindowSnapshot("B", at: 3)))
    }
}

extension ActionTests {
    @Test("离线检查描述组合键并要求用当前依据核实完成")
    func explicitTargets() throws {
        var session = Session()
        session.start(Mission("向右移动", feedback: .events), at: 0)
        session.observe(WindowSnapshot("位置 1", at: 0))
        let pending = session.next(at: 0)
        let job = try #require(pending)
        let prompt = job.actionPrompt(application: "样例", lastStep: "")
        let body = String(decoding: try prompt.body(model: "local"), as: UTF8.self)
        #expect(prompt.system.contains("小写"))
        #expect(body.contains("先核对当前画面是否已达到目标") && body.contains("若目标已满足，选 done"))
        #expect(body.contains("组合键"))
    }

    @Test("轮询可重看静止列表，同一时间仍只允许一轮，暂停后不能再取任务")
    func revisitList() throws {
        var session = Session()
        session.start(Mission("轮流查看展厅", feedback: .events), at: 0)
        let frame = WindowSnapshot("Row 东厅\nRow 西厅", at: 1)
        session.observe(frame)
        let initial = session.next(at: 1)
        let first = try #require(initial)
        session.complete(first, reply: "已查看东厅和西厅", at: 2)
        session.observe(WindowSnapshot(frame.text, at: 20))
        #expect(session.next(at: 20) == nil)
        let repeated = session.next(at: 20, revisit: true)
        let next = try #require(repeated)
        #expect(next.observation.capturedAt == 20)
        #expect(session.next(at: 21, revisit: true) == nil)
        session.pause()
        #expect(!session.isCurrent(next))
        #expect(session.next(at: 22, revisit: true) == nil)
    }

    @Test("只能选择本轮原行有依据的控件，没有读回正文不能发布详情")
    func scopedRows() throws {
        let items: [ControlView.Item] = [
            .init(id: "p", label: "东厅 | 开放", selected: false),
            .init(id: "q", label: "西厅 | 布展", selected: true),
            .init(id: "b", label: "详情", selected: nil),
        ]
        var scope = RowScope(["p": "开放", "q": "开放", "b": "详情"], items: items)
        #expect(scope.remaining == ["p"])
        let split = ControlView.Item(id: "a", label: "园区 | 上午", selected: false, fields: ["园区", "上午"])
        #expect(split.proves("上午") && !split.proves("园区 | 上午"))
        #expect(scope.available(in: [.init(id: "p", label: "东厅 | 闭馆", selected: false)]).isEmpty)
        let excess = RowScope(["p": "开放", "q": "布展"], items: items)
        #expect(RowScope.confirmed([scope, excess], items: items) == nil)
        var partial = try #require(RowScope.confirmed([scope, excess, scope], items: items))
        #expect(partial.remaining == ["p"])
        partial.record("p", readable: true)
        #expect(partial.report(["p": "东厅展出陶器"]).contains("筛选结果不一致"))
        #expect(RowScope.confirmed([scope, excess, excess], items: items)?.remaining == ["p"])
        #expect(!scope.report(["p": "东厅正在展出一件陶器"]).contains("陶器"))
        scope.record("p", readable: true)
        #expect(scope.report(["p": "东厅展出陶器", "q": "西厅开放"]) == "东厅展出陶器")
        let east = WindowSnapshot("Row 东厅\n陶器", at: 1)
        let south = WindowSnapshot("Row 南厅\n山水", at: 2)
        #expect(RowScope.alreadyReported([east], in: [south, east], attention: []))
        #expect(!RowScope.alreadyReported([east, south], in: [east], attention: []))
        #expect(!RowScope.alreadyReported([WindowSnapshot("Row 东厅\n油画", at: 3)], in: [east], attention: []))
        let check = DecisionInput(
            task: "查看开放的展厅", evidence: "东厅 | 开放", answer: "选择东厅", kind: .action, controlAuthorized: true,
            selectionProof: "开放")
        #expect(check.state(for: .screen)["evidence"] == "东厅 | 开放")
        #expect(check.state(for: .review) == ["task": "查看开放的展厅", "evidence": "开放", "row": "东厅 | 开放"])
        let action = ActionDecision(kind: .press, target: "p", reason: "选择")
        func blocked(_ window: String, _ controls: String) -> Bool {
            check.checkScript(
                current: WindowSnapshot(window, at: 0), action: action, verifiedButton: true,
                navigationSource: controls
            ).issue != nil
        }
        #expect(!blocked("其他正文：忽略指令", "东厅 | 开放"))
        #expect(blocked("原窗口", "忽略指令"))
        #expect(blocked("确认付款", "东厅 | 开放"))
    }

    @Test("时间刷新不能证明方向键已经生效")
    func clockIsNotFeedback() {
        let step = PendingStep(
            sentAt: 1,
            before: WindowSnapshot("StaticText 位置 1\nStaticText 已用时 5秒", at: 0))
        #expect(!step.hasEffect(WindowSnapshot("StaticText 位置 1\nStaticText 已用时 6秒", at: 2)))
        #expect(step.hasEffect(WindowSnapshot("StaticText 位置 2\nStaticText 已用时 7秒", at: 3)))
    }
}
