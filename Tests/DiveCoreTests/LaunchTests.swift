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

    @Test("升级后原有的独立配置仍按基址、协议和模型单独确认，撤销确认会暂停任务")
    func proxyConsent() async throws {
        let suite = "DiveConsent-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let base = "http://127.0.0.1:3425/v1"
        defaults.set(base, forKey: "address")
        defaults.set("local/sample", forKey: "model")
        var old = DecisionSettings(saved: nil, previous: nil, address: base)
        old.screen.model = "local/sample"
        old.screen.enabled = true
        old.review = old.screen
        old.review.disableThinking = false
        defaults.set(try JSONEncoder().encode(old), forKey: "decisionSettings")
        let desk = Desk(defaults: defaults)
        desk.settings = true
        #expect(desk.models.profiles.count == 3)
        #expect(
            desk.models[.screen].generation.effort == .none && desk.models[.review].generation.effort == .server)
        #expect(desk.validModel && !desk.confirmed("main"))
        desk.confirm("main", allowed: true)
        #expect(!desk.confirmed("screen") && !desk.confirmed("review"))
        desk.prompt = "不可发送"
        desk.start()
        await desk.waitForStart()
        #expect(
            desk.settings && desk.page == .model && desk.editingProfile == "screen" && desk.issue.contains("快筛"))
        desk.confirm("screen", allowed: true)
        desk.confirm("review", allowed: true)
        desk.settings = false
        let next = Desk(defaults: defaults)
        #expect(ModelRole.allCases.allSatisfy { next.confirmed($0.rawValue) })
        next.models[.screen].api = .jev
        #expect(!next.confirmed("screen") && next.confirmed("review"))
        next.model = "local/other"
        #expect(!next.confirmed("main"))
        next.model = desk.model
        #expect(!next.confirmed("main"))
        next.monitor.start(Mission("示例", feedback: .continuous), source: EmptySource()) { _, _ in
            Issue.record("撤销授权后不应推理")
            throw ModelError.unavailable
        }
        next.confirm("review", allowed: false)
        #expect(!next.confirmed("review") && next.monitor.session.status == .paused)
        next.stop()
    }

    @Test("同一配置共享连接、密钥、授权和生成设置，改用另一份后独立，换地址不泄漏")
    func sharedProfiles() throws {
        let suite = "DiveProfiles-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let desk = Desk(defaults: defaults)
        desk.settings = true
        let first = desk.models[.main].id
        desk.address = "http://127.0.0.1:3425/v1"
        desk.model = "example/vision"
        desk.modelSettings.effort = .medium
        desk.modelSettings.thinkingBudget = 321
        desk.modelSettings.maxTokens = 2222
        desk.editKey(first, value: "fixture-only")
        desk.confirm(first, allowed: true)
        for role in [ModelRole.screen, .review] {
            desk.models.select(first, for: role)
            let config = desk.models[role]
            #expect(desk.confirmed(config.id))
            #expect(config.generation == desk.modelSettings)
            #expect(try desk.access.key(config.id, base: config.endpoint().base) == "fixture-only")
        }
        let other = desk.models.add()
        desk.models.select(other, for: .review)
        desk.models[.review].address = desk.address
        desk.models[.review].model = desk.model
        desk.models[.review].generation.maxTokens = 400
        #expect(!desk.confirmed(other) && desk.access.draft(other).isEmpty)
        desk.models[.screen].generation.maxTokens = 4444
        #expect(desk.modelSettings.maxTokens == 4444 && desk.models[.review].generation.maxTokens == 400)
        desk.settings = false
        let next = Desk(defaults: defaults)
        #expect(next.models == desk.models && !next.confirmed(first))
        #expect(!String(describing: defaults.persistentDomain(forName: suite)).contains("fixture-only"))
        desk.address = "http://127.0.0.1:1234/v1"
        #expect(!desk.confirmed(first) && desk.access.draft(first).isEmpty)
        #expect(desk.models[.screen].address == desk.address && desk.models[.review].address != desk.address)
        desk.models[.review].api = .jev
        desk.models.select(other, for: .main)
        #expect(desk.models[.main].id == first)
        desk.models.remove(first)
        #expect(desk.profile(first) != nil)
        desk.settings = true
        desk.address = "http://127.0.0.1:1234/v1?key=invalid-example"
        desk.settings = false
        let persisted = try #require(defaults.data(forKey: "modelLibrary"))
        #expect(!String(decoding: persisted, as: UTF8.self).contains("invalid-example"))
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

    @Test("操作模式下的只读阶段保留选择和追问入口，提交追加指令立即撤回旧轮")
    func reviseWithinControlMode() {
        let desk = Desk()
        desk.experimentalControls = true
        desk.canReadPixels = true
        desk.canReadAX = true
        desk.canInterrupt = false
        for mode in [RunMode.background, .drive] {
            desk.mode = mode
            desk.prompt = "先只看"
            desk.monitor.start(Mission(desk.prompt, feedback: .continuous), source: EmptySource()) { _, _ in
                Issue.record("新指令提交后不应继续上一轮")
                throw ModelError.unavailable
            }
            desk.followUp = "现在展开下一项"
            #expect(desk.mode == mode && desk.canFollowUp)
            #expect(desk.permissionHint == nil)
            desk.sendFollowUp()
            #expect(desk.opening && desk.monitor.session.status == .paused)
            desk.cancelOpening()
            #expect(desk.mode == mode && !desk.monitor.active && desk.followUp == "现在展开下一项")
            desk.stop()
        }
    }
}
