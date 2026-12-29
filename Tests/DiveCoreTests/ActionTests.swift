import Foundation
import Testing

@testable import DiveCore
@testable import DiveMac

@Suite("前后台操作边界")
struct ActionTests {
    @Test("只接受整条单步决策，拒绝组合键、敏感按钮和模型虚构的完成证据")
    func safeDecision() throws {
        let press = try ActionDecision.parse(#"{"action":"press","target":"下一页","reason":"查看后续"}"#)
        #expect(press.target == "下一页")
        for raw in [
            #"{"action":"press","target":"确认付款","reason":"继续"}"#,
            #"{"action":"press","target":"删除","reason":"清理"}"#,
            #"{"action":"key","target":"cmd+q","reason":"关闭"}"#,
            #"{"action":"key","target":"return","reason":"发送"}"#,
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
        #expect(!ControlGate.allows(target, mode: .background, front: 34, windows: [sibling, target]))
        #expect(!ControlGate.allows(target, mode: .watch, front: 34, windows: [target]))
        #expect(!ControlGate.allows(target, mode: .follow, front: 34, windows: [target]))
    }
}

extension ActionTests {
    @Test("翻页要看到对应页码。计时刷新、旧样本、跳错页和多个页码不能解锁下一步")
    func pageEffect() {
        let before = WindowSnapshot("当前第 1 页，共 4 页。\n耗时 0:01", at: 1)
        let step = PendingStep(target: "下一页", sentAt: 2, before: before)
        #expect(!step.hasEffect(WindowSnapshot("第 2 页", at: 1.5)))
        #expect(!step.hasEffect(WindowSnapshot("当前第 1 页，共 4 页。\n耗时 0:02", at: 3)))
        #expect(!step.hasEffect(WindowSnapshot("加载中", at: 3)))
        #expect(!step.hasEffect(WindowSnapshot("第 3 页", at: 3)))
        #expect(!step.hasEffect(WindowSnapshot("第 1 页\n第 2 页", at: 3)))
        #expect(step.hasEffect(WindowSnapshot("当前第 2 页，共 4 页。", at: 3)))
        let back = PendingStep(target: "Previous Page", sentAt: 2, before: WindowSnapshot("Page 4 of 5", at: 1))
        #expect(!back.hasEffect(WindowSnapshot("Page 5 of 5", at: 3)))
        #expect(back.hasEffect(WindowSnapshot("Page 3 of 5", at: 3)))
        let move = PendingStep(target: "right", sentAt: 2, before: WindowSnapshot("A", at: 1))
        #expect(!move.hasEffect(WindowSnapshot("A", at: 3)))
        #expect(move.hasEffect(WindowSnapshot("B", at: 3)))
    }
}

extension ActionTests {
    @Test("动作工具与实际允许的方向键保持一致，完成必须引用当前结果")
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
        #expect(Set(ActionDecision.Kind.allCases.map(\.rawValue)) == ["press", "key", "wait", "done", "ask"])
        #expect(body.components(separatedBy: ActionDecision.arrows.joined(separator: "/")).count >= 3)
        #expect(throws: ActionError.denied) {
            try ActionDecision.parse(#"{"action":"key","target":"Right","reason":"右移"}"#)
        }
    }

    @Test("时间刷新不能证明方向键已经生效")
    func clockIsNotFeedback() {
        let step = PendingStep(
            target: "right", sentAt: 1,
            before: WindowSnapshot("StaticText 位置 1\nStaticText 已用时 5秒", at: 0))
        #expect(!step.hasEffect(WindowSnapshot("StaticText 位置 1\nStaticText 已用时 6秒", at: 2)))
        #expect(step.hasEffect(WindowSnapshot("StaticText 位置 2\nStaticText 已用时 7秒", at: 3)))
    }
}
