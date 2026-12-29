import DiveCore
import DiveMac
import Foundation
import Testing

@testable import DeepDarkDive

@Suite("预览版启动与操作权限")
@MainActor
struct LaunchTests {
    @Test("未明确开启实验性操作时不能选中任何操作模式")
    func readOnlyLaunch() {
        let desk = Desk()
        #expect(desk.mode == .watch)
        desk.mode = .drive
        #expect(desk.mode == .watch)
        desk.mode = .follow
        desk.mode = .background
        #expect(desk.mode == .follow)
    }

    @Test("操作授权只在本次启动有效，撤销立即停止并退回相应的只读模式")
    func revokeControl() {
        let desk = Desk()
        #expect(desk.availableModes == [.watch, .follow])
        for mode in [RunMode.drive, .background] {
            desk.experimentalControls = true
            #expect(Desk().availableModes == [.watch, .follow])
            desk.mode = mode
            #expect(desk.mode == mode)
            desk.monitor.start(Mission("翻页", feedback: .events), source: EmptySource()) { _, _ in
                Issue.record("撤销后不应继续推理")
                throw ModelError.unavailable
            }
            #expect(desk.monitor.active)
            desk.experimentalControls = false
            #expect(!desk.monitor.active)
            #expect(desk.monitor.session.status == .stopped)
            #expect(desk.mode == (mode.isBackground ? .follow : .watch))
            desk.stop()
        }
    }

    private struct EmptySource: SampleSource {
        func sample() async throws -> Sample { throw CaptureProblem.failed }
        func stop() async {}
    }

    @Test("首次启动可测试本机接口，完成引导不启动任务，再次打开保留配置且仍为只读")
    func firstRun() throws {
        let suite = "DiveLaunchTests-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let desk = Desk(defaults: defaults)
        desk.showWelcomeIfNeeded()
        #expect(desk.showsWelcome)
        #expect(desk.targets.isEmpty)
        #expect(!desk.monitor.active && !desk.checking)
        #expect(!desk.experimentalControls)
        let unfinished = Desk(defaults: defaults)
        unfinished.showWelcomeIfNeeded()
        #expect(unfinished.showsWelcome)
        desk.model = "local-vision"
        desk.address = "http://localhost:8123/v1"
        desk.finishWelcome(openPermissions: true)
        #expect(!desk.showsWelcome && desk.settings && desk.page == .access)
        #expect(!desk.monitor.active && !desk.checking && desk.prompt.isEmpty)
        desk.experimentalControls = true
        desk.mode = .background
        let next = Desk(defaults: defaults)
        next.showWelcomeIfNeeded()
        #expect(!next.showsWelcome)
        #expect(!next.experimentalControls && next.mode == .watch)
        #expect(next.model == desk.model && next.address == desk.address)
        #expect(!next.settings && !next.monitor.active)
    }

    @Test("引导拒绝外部接口，修改后可暂不申请权限直接进入空闲面板")
    func repairEndpoint() throws {
        let suite = "DiveLaunchTests-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let desk = Desk(defaults: defaults)
        desk.showWelcomeIfNeeded()
        desk.address = "https://example.org/v1"
        desk.finishWelcome(openPermissions: false)
        #expect(desk.showsWelcome)
        #expect(defaults.string(forKey: "address") == nil)
        desk.address = Endpoint.defaultAddress
        desk.finishWelcome(openPermissions: false)
        #expect(!desk.showsWelcome && !desk.settings)
        #expect(!desk.checking && !desk.monitor.active)
        #expect(desk.targets.isEmpty)
    }

    @Test("反馈菜单显示实际选择，自动判断另行显示；操作权限与读取模式独立")
    func feedbackAndPermissions() {
        let desk = Desk()
        desk.canReadPixels = true
        desk.canReadAX = true
        desk.canInterrupt = false
        desk.prompt = "帮我关注进展"
        #expect(desk.replyMode.rawValue == "跟随提示词")
        #expect(desk.feedback == nil && desk.deliveryHint.contains("主脑"))
        desk.replyMode = .continuous
        #expect(desk.feedback == .continuous)
        #expect(!desk.deliveryHint.contains("仅命中时提醒"))
        desk.experimentalControls = true
        #expect(desk.permissionHint == nil)
        for mode in [RunMode.drive, .background] {
            desk.mode = mode
            #expect(desk.permissionHint?.contains("输入监控") == true)
        }
        desk.experimentalControls = false
        #expect(desk.permissionHint == nil)
    }

    @Test("启动和追问时留在原页，主脑思考中不生成卡片或回看记录")
    func thinkingInPlace() async throws {
        struct Source: SampleSource {
            func sample() async -> Sample {
                Sample(
                    observation: WindowSnapshot("现有信息", at: ProcessInfo.processInfo.systemUptime),
                    window: "示例", readTime: 0)
            }
            func stop() async {}
        }
        let desk = Desk()
        desk.prompt = "核对当前画面"
        desk.start()
        #expect(desk.pendingStatus == "主脑思考中" && !desk.showRunningTask)
        desk.cancelOpening()
        #expect(desk.pendingStatus == nil && desk.prompt == "核对当前画面")
        var cards = [Notice]()
        desk.monitor.show = { cards.append($0) }
        desk.monitor.start(Mission(desk.prompt, feedback: .interval(1)), source: Source()) { _, _ in
            try await Task.sleep(for: .milliseconds(1400))
            return Inference(text: "已读到现有信息", firstToken: nil, total: 1.4)
        }
        defer { desk.stop() }
        try await waitForMonitor { desk.pendingStatus != nil }
        #expect(!desk.showRunningTask && cards.isEmpty && desk.monitor.turns.isEmpty)
        try await waitForMonitor { desk.monitor.session.messages.count == 1 }
        #expect(desk.pendingStatus == nil && desk.showRunningTask)
        desk.followUp = "再核对一下"
        desk.sendFollowUp()
        #expect(desk.pendingStatus == "主脑思考中" && desk.showRunningTask)
        #expect(cards.count == 1 && desk.monitor.session.messages.last?.text == "已读到现有信息")
    }

    @Test("输入中的语序、称呼、否定和引号不会在发给主脑前改动已选模式或推测下一步")
    func unchangedUntilStart() {
        let desk = Desk()
        desk.experimentalControls = true
        desk.mode = .background
        let button = desk.actionTitle
        let hint = desk.deliveryHint
        for goal in [
            "打开我的示例 画板,看一下现在有哪些项目再执行,你一个一个核对一下",
            "十秒后看看示例画板那边怎么样 不用每 3 秒汇报",
        ] {
            desk.prompt = goal
            #expect(desk.actionTitle == button && desk.deliveryHint == hint)
            #expect(desk.ready && !desk.opening && desk.prompt == goal)
            #expect(desk.mode == .background && desk.scope == .desktop && !desk.monitor.active)
        }
    }
}
