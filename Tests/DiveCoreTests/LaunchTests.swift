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
}
