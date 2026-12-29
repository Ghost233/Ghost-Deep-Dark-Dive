import AppKit
import Foundation
import FreefallInput
import Testing

@testable import DiveCore
@testable import DiveMac

@Suite("Mac 通用工具")
struct MacToolsTests {
    @Test("文字、组合键和鼠标独立注册，不按四个方向键或固定按钮名称过滤")
    func inputs() throws {
        let tools = Set(MacTool.allCases.map(\.rawValue))
        let required: Set<String> = [
            "focus_element", "type_text", "press_key", "hold_key", "release_key", "clipboard",
            "move_mouse", "click", "drag", "scroll", "hold_mouse", "release_mouse", "copy_region",
            "inspect_region", "wait", "open_application", "open_folder", "open_url", "note", "task",
            "mark_region", "clear_marks",
        ]
        #expect(required.isSubset(of: tools))
        let call = try MacCall(.key, .object(["keys": .string("cmd+shift+v")]))
        #expect(call.value == "cmd+shift+v")
    }
}

extension MacToolsTests {
    @Test("文字事件保留中文、换行和空格。清理时逆序释放按键和鼠标")
    func literalTextAndHold() throws {
        let text = "  北岸看日出🌤️  \n  café\n下一行"
        let call = try MacCall(.type, .object(["id": "focused", "text": .string(text)]))
        var held = HeldState()
        let events = try call.commands(in: .zero).flatMap { try EventPlanner.plan($0, mapping: nil, held: &held) }
        #expect(events.allSatisfy { $0.kind == .unicode })
        #expect(events.compactMap(\.text).joined() == text)
        #expect(!call.raw.contains("北岸"))
        for cmd in [FreefallInput.Command.hold(key: "shift"), .hold(key: "a"), .holdMouse(button: .right)] {
            _ = try EventPlanner.plan(cmd, mapping: nil, held: &held)
        }
        let release = EventPlanner.releaseAll(&held)
        #expect(held.isEmpty && release.map(\.kind) == [.mouseUp, .keyUp, .keyUp])
        #expect(release.compactMap(\.key) == ["a", "shift"])
    }

    @Test("剪贴板只核实本次选区，区域与按键必须有效，网址不接受脚本或文件")
    func boundaries() throws {
        #expect(ClipboardCheck.matches("示例\n", selection: "示例"))
        #expect(!ClipboardCheck.matches("旧内容", selection: "示例"))
        #expect(!ClipboardCheck.matches(" ", selection: ""))
        let paste = try MacCall(.clipboard, .object(["operation": "paste"]))
        #expect(paste.isPaste && paste.combo == ["cmd", "v"])
        let key = try MacCall(.key, .object(["keys": "v"]))
        #expect(throws: ActionError.self) { try key.checkHeld(["cmd"]) }
        #expect(throws: ModelError.self) { try MacCall(.key, .object(["keys": "cmd+a+b"])) }
        #expect(throws: ModelError.self) { try MacCall(.move, .object(["x": .number(4.1), "y": .number(3)])) }
        let drag = try MacCall(.drag, .object(["x": 1, "y": 2, "endX": 3, "endY": 90]))
        #expect(throws: ActionError.self) { try drag.commands(in: CGSize(width: 100, height: 90)) }
        let area = try MacCall(.inspect, .object(["x": 1, "y": 2, "width": 10, "height": -1]))
        #expect(throws: ActionError.self) { try area.region(in: CGSize(width: 100, height: 90)) }
        for url in ["file:///etc", "javascript:foo()", "app://test", "http://x:y@host"] {
            #expect(throws: ActionError.self) {
                try MacCall(.openURL, .object(["url": .string(url)])).destination()
            }
        }
    }

    @Test("未授权时没有操作工具。逐项查看不开放编辑。后台不能切换或启动其他应用")
    func modes() {
        let view = ControlView(
            items: [.init(id: "k", label: "姓名", selected: nil, input: true)],
            detail: "", text: "", keyboard: true, partial: false)
        let observer = MacTool.available(mode: .watch, browsing: false, view: view, visual: true)
        let browse = MacTool.available(mode: .background, browsing: true, view: view, visual: false)
        let edit = MacTool.available(mode: .background, browsing: false, view: view, visual: true)
        #expect(observer.isEmpty)
        #expect(browse.isDisjoint(with: [.clipboard, .type, .key, .click, .openURL, .openApp, .inspect]))
        #expect(edit.isSuperset(of: [.clipboard, .type, .focus, .inspect, .copyRegion]))
        #expect(edit.isDisjoint(with: [.openApp, .openFolder, .openURL]))
    }
}

extension MacToolsTests {
    @MainActor @Test("私有剪贴板变化后仅确认同一选区，敏感标记与其他来源的文字不回传")
    func probe() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let start = board.changeCount
        board.clearContents()
        board.setString("风雨同舟", forType: .string)
        let receipt = try await ClipboardCheck.confirm(start, selection: "风雨同舟", board: board)
        #expect(receipt?.1 == "风雨同舟")
        let wrong = try await ClipboardCheck.confirm(start, selection: "其他内容", board: board)
        #expect(wrong == nil)
        board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        let hidden = try await ClipboardCheck.confirm(start, selection: "风雨同舟", board: board)
        #expect(hidden == nil)
    }
}

extension MacToolsTests {
    @Test("字段编号映射回所属行，无须复述原文，失效编号没有接收行")
    func fields() throws {
        let items: [ControlView.Item] = [
            .init(id: "r1", label: "东厅 | 开放", selected: false, fields: ["东厅", "开放"]),
            .init(id: "r2", label: "南厅 | 维护", selected: true, fields: ["南厅", "维护"]),
            .init(id: "r3", label: "西厅 | 开放", selected: false, fields: ["西厅", "开放"]),
        ]
        let index = try #require(FieldIndex(items))
        let tool = try MacCall(.match, .object(["ids": .array(["f2", "f7"])]))
        let selected = index.resolve(tool.matches, in: items)
        #expect(selected.remaining == ["r1", "r3"])
        #expect(index.confirmed([["f1"], ["f2"]], in: items) == nil)
        #expect(index.confirmed([["f1"], ["f2"], ["f2"]], in: items)?.quotes == ["r1": "开放", "r3": "开放"])
        #expect(index.confirmed([["f1"], ["f2"], ["f4"]], in: items)?.remaining.isEmpty == true)
        #expect(!MacAgent.Stage.report("正文").permits(.key, registry: [.key, .summarize]))
    }
}
