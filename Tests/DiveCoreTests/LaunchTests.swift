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
        #expect(desk.deliveryHint.contains("持续输出"))
        desk.prompt = "每 35 秒汇报一次"
        #expect(desk.deliveryHint.contains("每 35 秒"))
        desk.prompt = "只在出现新消息时提醒"
        #expect(desk.deliveryHint.contains("仅命中时提醒"))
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

    @Test("从操作页交代持续观察时，开始按钮明确改为只读，并保留前后台和范围")
    func watchFromControl() {
        let desk = Desk()
        desk.experimentalControls = true
        desk.canReadPixels = true
        let target = Target(id: 3, pid: 4, launched: nil, app: "示例", title: "窗口", bounds: .zero)
        desk.scope = .window(target)
        for (mode, observation) in [(RunMode.drive, RunMode.watch), (.background, .follow)] {
            desk.mode = mode
            for prompt in ["观察我的示例当前的任务，有没有需要我介入的", "请帮我盯着这个页面，有异常就提醒我", "Monitor this window for updates"] {
                desk.prompt = prompt
                #expect(desk.startMode == observation)
                #expect(desk.actionTitle.contains(observation.rawValue))
                #expect(desk.permissionHint == nil)
                #expect(desk.mode == mode && desk.scope == .window(target))
            }
            desk.keepControl = true
            #expect(desk.startMode == mode)
            desk.prompt = "持续观察此窗口"
            #expect(desk.startMode == observation)
            desk.useStartMode()
            #expect(desk.mode == observation && desk.scope == .window(target))
            #expect(!desk.monitor.active)
            desk.mode = mode
            for prompt in ["帮我通关这个游戏", "观察局面，按方向键移动", "请点击下一页，直到看到最后一页"] {
                desk.prompt = prompt
                #expect(desk.startMode == mode && desk.actionTitle.contains(mode.rawValue))
            }
        }
    }

    @Test("从整个桌面明确打开应用后，查看进度要落到只读观察，不把换窗当作按键目标")
    func openThenRead() throws {
        let desk = Desk()
        let text = "打开 测试 画板,看一下每个正在进行的项目,分别做到什么程度了"
        desk.prompt = text
        #expect(desk.openRequest == nil)
        desk.experimentalControls = true
        for mode in [RunMode.drive, .background] {
            desk.mode = mode
            let request = try #require(desk.openRequest)
            #expect(request.name == "测试 画板" && request.task == "看一下每个正在进行的项目,分别做到什么程度了")
            #expect(desk.startMode == (mode.isBackground ? .follow : .watch))
            #expect(request.matches("测试画板") && !request.matches("测试画板工具"))
        }
        desk.mode = .drive
        desk.prompt = "打开图集，按方向键翻页"
        #expect(desk.startMode == .drive)
        desk.prompt = "请帮我打开「资料夹助手」"
        #expect(desk.openRequest?.task.isEmpty == true)
        desk.prompt = "Please open Example Editor, show me the last update"
        #expect(desk.openRequest?.matches("Example Editor") == true && desk.startMode == .watch)
        desk.prompt = "观察文档里写着的「打开某应用」"
        #expect(desk.openRequest == nil)
        desk.prompt = "打开 https://example.org"
        #expect(desk.openRequest?.validName == false)
        desk.mode = .watch
        #expect(desk.openRequest == nil)
    }
}

extension LaunchTests {
    @Test("只看或明确禁止点击时，不因指令中提到动作就要求输入权限")
    func readOnlyLimits() {
        let desk = Desk()
        desk.experimentalControls = true
        desk.canReadAX = true
        for (mode, read) in [(RunMode.drive, RunMode.watch), (.background, .follow)] {
            desk.mode = mode
            for text in [
                "打开图集，查看详情，不要点击任何按钮", "打开图集，仅读取，禁止翻页", "查看这个窗口里的进度",
                "Open Viewer, report changes, do not press any keys",
            ] {
                desk.prompt = text
                #expect(desk.startMode == read)
            }
            desk.prompt = "打开图集，查看第一张后按方向键翻页"
            #expect(desk.startMode == mode)
        }
    }
}
