import AppKit
import CoreGraphics
import Foundation
import Testing

@testable import DiveCore
@testable import DiveMac

@Suite("桌面可见范围")
struct ScopeTests {
    let display = CGRect(x: 0, y: 0, width: 1000, height: 700)
    func window(_ id: UInt32, _ app: String, _ rect: CGRect, pid: Int32? = nil) -> Target {
        Target(id: id, pid: pid ?? Int32(id), launched: nil, app: app, title: "", bounds: rect)
    }

    @Test("覆盖在别的窗口下方的应用不能充当桌面证据")
    func visibility() {
        let back = window(2, "DeepSeek Harness", display)
        let left = window(10, "左侧", CGRect(x: 0, y: 0, width: 500, height: 700))
        let right = window(11, "右侧", CGRect(x: 500, y: 0, width: 500, height: 700))
        #expect(DesktopLayout.visible([left, right, back], on: display).map(\.target.id) == [10, 11])
        #expect(DesktopLayout.visible([left, back], on: display).map(\.target.id) == [10, 2])
        let other = CGRect(x: -1000, y: 0, width: 950, height: 700)
        #expect(DesktopLayout.visible([back], on: other).isEmpty)
    }

    @Test("指令中匹配到的真实应用按进程取证，不把其他窗口中出现的应用名当成目标")
    func appIdentity() {
        let target = window(2, "DeepSeek Harness", display)
        let other = window(3, "另一个任务", display)
        let prompt = "帮我盯着DeepSeek Harness的执行任务的情况"
        #expect(DesktopLayout.mentioned(in: prompt, names: ["另一个任务", target.app]) == [target.app])
        #expect(DesktopLayout.mentioned(in: "同时看编辑器和 Safari", names: ["编辑器", "Safari"]).count == 2)
        #expect(DesktopLayout.mentioned(in: "观察变化", names: [other.app]).isEmpty)
        let peer = window(4, "DeepSeek Harness", display, pid: 2)
        let restart = window(5, "DeepSeek Harness", display)
        #expect(Scope.application(target).matches([other, peer, restart, target]).map(\.id) == [4, 2])
        #expect(Scope.window(target).matches([peer, target]).map(\.id) == [2])
    }

    @Test("桌面 OCR 按实际屏幕坐标归属应用，不混入遮挡者的同名任务")
    func desktopOCR() {
        let sheet = window(1, "Editor", CGRect(x: 0, y: 0, width: 1000, height: 300))
        let harness = window(2, "DeepSeek Harness", display)
        let lines = [
            ScreenLine(
                text: "DeepSeek Harness 正在运行 8 个任务", bounds: CGRect(x: 0.1, y: 0.85, width: 0.5, height: 0.04)),
            ScreenLine(text: "当前没有进行中的任务", bounds: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.06)),
        ]
        let result = DesktopLayout.group(
            lines, on: display, windows: [sheet, harness], matching: ["DeepSeek Harness"])
        #expect(!result.contains("8 个"))
        #expect(result.contains("当前没有进行中的任务"))
        let whole = DesktopLayout.group(lines, on: display, windows: [sheet, harness], matching: [])
        #expect(whole.contains("Editor") && whole.contains("8 个") && whole.contains("当前没有"))
    }

    @Test("指定的应用只取露出的区域，副屏原点、缩放以及遮挡区均正确")
    func exposedPixels() throws {
        let screen = CGRect(x: -100, y: 20, width: 100, height: 100)
        let task = window(1, "Task", screen)
        let cover = window(2, "Other", CGRect(x: -100, y: 20, width: 50, height: 50))
        let regions = DesktopLayout.visible([cover, task], on: screen).filter { $0.target.id == 1 }
        let parts = regions.flatMap(\.rects)
        #expect(parts.reduce(0) { $0 + $1.width * $1.height } == 7500)
        #expect(parts.allSatisfy { $0.intersection(cover.bounds).isEmpty })
        let bitmap = try #require(
            CGContext(
                data: nil, width: 200, height: 200, bitsPerComponent: 8, bytesPerRow: 800,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
        let source = try #require(bitmap.makeImage())
        let masked = try VisionReader.mask(source, on: screen, keeping: parts)
        let bytes = try #require(masked.dataProvider?.data)
        let pixels = try #require(CFDataGetBytePtr(bytes))
        #expect(pixels[40 * masked.bytesPerRow + 40 * 4] == 0)
        #expect(pixels[150 * masked.bytesPerRow + 40 * 4] == 255)
        #expect(pixels[40 * masked.bytesPerRow + 150 * 4] == 255)
        #expect(throws: CaptureProblem.failed) { try VisionReader.mask(source, on: screen, keeping: []) }
        let strip = try VisionReader.mask(
            source, on: screen, keeping: [CGRect(x: -90, y: 25, width: 80, height: 30)])
        #expect(strip.width == 160)
        #expect(strip.height == 60)
    }

    @Test("任务应用仅露出边缘和标题时不产生正文证据")
    func noEvidence() {
        let visible = Set(["DeepSeek Harness"])
        #expect(!DesktopLayout.hasEvidence("【DeepSeek Harness】\nDeepSeek Harness", matching: visible))
        #expect(!DesktopLayout.hasEvidence("", matching: visible))
        #expect(DesktopLayout.hasEvidence("【DeepSeek Harness】\n构建任务甲正在进行中", matching: visible))
    }
}

extension ScopeTests {
    @Test("后台读取偶发丢失只允许重读同一组窗口，替换窗口、重启、换应用均不重试")
    func sameTargetRetry() {
        let first = Target(
            id: 7, pid: 22, launched: Date(timeIntervalSince1970: 1), app: "Editor", title: "A", bounds: display)
        let refresh = Target(id: 7, pid: 22, launched: first.launched, app: "Editor", title: "B", bounds: display)
        let peer = Target(id: 8, pid: 22, launched: first.launched, app: "Editor", title: "A", bounds: display)
        let restart = Target(
            id: 7, pid: 22, launched: Date(timeIntervalSince1970: 9), app: "Editor", title: "A", bounds: display)
        let scope = Scope.application(first)
        #expect(scope.canReread([first], [refresh]))
        #expect(!scope.canReread([first], [peer]))
        #expect(!scope.canReread([first], [restart]))
        #expect(!scope.canReread([first], []))
        #expect(!scope.canReread([first], [first, peer]))
        #expect(!Scope.window(first).canReread([first, peer], [peer]))
        #expect(!Scope.desktop.canReread([first], [first]))
    }
}

extension ScopeTests {
    @Test("只读遇到无效画面只重取一次，连续失败不当成可等待的窗口，操作不重试")
    func invalidFrame() async {
        let original = Target(id: 11, pid: 44, launched: .distantPast, app: "示例", title: "A", bounds: display)
        let other = Target(id: 12, pid: 44, launched: .distantPast, app: "示例", title: "B", bounds: display)
        for mode in [RunMode.watch, .follow] {
            #expect(CaptureProblem.failed.mayRetry(mode))
            let reader = ScopeReader(.application(original), mode: mode, reading: .visual, instruction: "观察")
            await #expect(throws: CaptureProblem.failed) {
                try await reader.afterRetry(.failed, previous: [original], current: [original])
            }
            await #expect(throws: CaptureProblem.gone) {
                try await reader.afterRetry(.failed, previous: [original], current: [other])
            }
            await reader.stop()
        }
        #expect(!CaptureProblem.failed.mayRetry(.drive))
        #expect(!CaptureProblem.failed.mayRetry(.background))
    }

    @Test("只读观察短暂空内容可重读并等待，撤权、锁屏、身份变化与操作不能降级")
    func readInterruption() {
        #expect(CaptureProblem.empty.mayRetry(.follow))
        #expect(CaptureProblem.gone.mayRetry(.watch))
        #expect(CaptureProblem.moving.mayRetry(.follow))
        #expect(CaptureProblem.moving.mayRetry(.watch))
        #expect(!CaptureProblem.moving.mayRetry(.drive))
        #expect(!CaptureProblem.moving.mayRetry(.background))
        for issue: CaptureProblem in [
            .changed, .locked, .noAX, .noScreen, .protectedField, .offScreen, .ambiguous,
        ] {
            #expect(!issue.mayRetry(.follow))
        }
        #expect(!CaptureProblem.empty.mayRetry(.drive))
        #expect(!CaptureProblem.gone.mayRetry(.background))
    }
}

extension ScopeTests {
    @Test("系统未提供启动时间时，需要核对真实运行实例，两个空值不能证明身份")
    func missingLaunchDate() throws {
        // The CLI test host need not be registered with Launch Services. Use a live, registered
        // application and query only the instance identity, never its windows or contents.
        let instance = try #require(
            NSWorkspace.shared.runningApplications.first {
                !$0.isTerminated && $0.processIdentifier > 0 && $0.activationPolicy == .regular
            })
        let pid = instance.processIdentifier
        let secondRead = try #require(NSRunningApplication(processIdentifier: pid))
        let first = Target(
            id: 20, pid: pid, launched: nil, app: "Editor", title: "A", bounds: display, instance: instance)
        let same = Target(
            id: 20, pid: pid, launched: nil, app: "Editor", title: "B", bounds: display, instance: secondRead)
        let unknown = Target(id: 20, pid: pid, launched: nil, app: "Editor", title: "A", bounds: display)
        #expect(Scope.application(first).canReread([first], [same]))
        #expect(!Scope.application(unknown).canReread([unknown], [unknown]))
        #expect(!Scope.application(first).canReread([first], [unknown]))
        #expect(!Scope.window(first).matches([unknown]).contains(unknown))
    }
}

extension ScopeTests {
    @Test("后台观察保留同应用多窗，前后台操作的证据只来自绑定的接收窗口")
    func boundControl() throws {
        let active = window(11, "本地示例", display, pid: 92)
        let sibling = window(12, "本地示例", display, pid: 92)
        let unrelated = window(13, "另一个应用", display, pid: 93)
        let windows = [active, sibling, unrelated]
        #expect(Scope.application(active).matches(windows).count == 2)
        for mode in [RunMode.drive, .background] {
            for scope in [Scope.application(active), .desktop, .window(active)] {
                let binding = try scope.boundForOperation(mode, instruction: "在本地示例中翻页", windows: windows)
                #expect(binding == .window(active))
                #expect(binding.matches([sibling, active, unrelated]) == [active])
                #expect(binding.matches([sibling, unrelated]).isEmpty)
                #expect(!ControlGate.allows(active, mode: mode, front: 92, windows: [sibling, active]))
            }
        }
        #expect(throws: ActionError.self) {
            try Scope.desktop.boundForOperation(.background, instruction: "翻到下一页", windows: windows)
        }
        #expect(throws: ActionError.self) {
            try Scope.window(active).boundForOperation(.background, instruction: "翻页", windows: [sibling])
        }
    }

    @Test("不同坐标和缩放的 50 组窗口身份正例与 30 组拒绝样本")
    func targetMatrix() {
        for index in 0..<50 {
            let scale = index.isMultiple(of: 2) ? 2.0 : 1.0
            let origin = index < 25 ? -1480.0 : 130.0
            let bounds = CGRect(
                x: origin + Double(index) / scale, y: Double(index * 9) - 77, width: 720 / scale,
                height: 410 / scale)
            let target = window(300, "示例", bounds)
            let current = WindowMetadata(title: "", bounds: bounds)
            let peer = WindowMetadata(title: "", bounds: bounds.offsetBy(dx: 15, dy: 0))
            #expect(target.match([peer, current]) == 1)
            if index < 30 {
                let wrong = WindowMetadata(title: "", bounds: bounds.offsetBy(dx: Double(index + 2), dy: -2))
                #expect(target.match(index.isMultiple(of: 2) ? [current, current] : [wrong]) == nil)
            }
        }
    }
}

extension ScopeTests {
    @Test("通过启动器恢复后台只读观察时，只能定位唯一应用实例，不跨进程猜测")
    func launchTarget() throws {
        let date = Date(timeIntervalSince1970: 100)
        func item(_ id: UInt32, pid: pid_t, launch: Date? = nil) -> Target {
            Target(id: id, pid: pid, launched: launch, app: "任务台", title: "窗口", bounds: display)
        }
        let a = item(1, pid: 20, launch: date)
        let peer = item(2, pid: 20, launch: date)
        let other = item(3, pid: 70, launch: date)
        let restarted = item(4, pid: 20, launch: date.addingTimeInterval(1))
        let unrelated = window(6, "其他应用", display)
        let chosen = try #require(Target.uniqueApplication("任务台", in: [unrelated, a, peer]))
        #expect(Scope.application(chosen).matches([unrelated, a, peer]) == [a, peer])
        #expect(Target.uniqueApplication("任务", in: [a]) == nil)
        #expect(Target.uniqueApplication(" ", in: [a]) == nil)
        #expect(Target.uniqueApplication("任务台", in: [a, other]) == nil)
        #expect(Target.uniqueApplication("任务台", in: [a, restarted]) == nil)
        #expect(Target.uniqueApplication("任务台", in: [item(7, pid: 20)]) == nil)
        #expect(Target.uniqueApplication("任务台", in: [unrelated]) == nil)
    }
}

extension ScopeTests {
    @Test("辅助功能对象重建后只能在同一应用实例与窗口集合上恢复只读观察")
    func rebuiltAccessibilityObject() {
        let launch = Date(timeIntervalSince1970: 500)
        func target(_ id: UInt32, _ pid: Int32, _ time: Date? = nil) -> Target {
            Target(id: id, pid: pid, launched: time, app: "测试", title: "列表", bounds: display)
        }
        let original = target(7, 22, launch)
        let refreshed = target(7, 22, launch)
        let sibling = target(8, 22, launch)
        let scope = Scope.application(original)
        for mode in [RunMode.follow, .watch] {
            #expect(scope.canRecoverAX([original], [refreshed], mode: mode))
            #expect(!scope.canRecoverAX([original], [sibling], mode: mode))
            #expect(!scope.canRecoverAX([original], [refreshed, sibling], mode: mode))
            #expect(!scope.canRecoverAX([original], [target(7, 45, launch)], mode: mode))
            #expect(!scope.canRecoverAX([original], [target(7, 22, launch.addingTimeInterval(1))], mode: mode))
            #expect(!Scope.window(original).canRecoverAX([original], [refreshed], mode: mode))
            #expect(!Scope.desktop.canRecoverAX([original], [refreshed], mode: mode))
        }
        #expect(!scope.canRecoverAX([original], [refreshed], mode: .drive))
        #expect(!scope.canRecoverAX([original], [refreshed], mode: .background))
    }
}

extension ScopeTests {
    @Test("重读仍称窗口消失时，只有原实例和原窗口集合都能重新确认才允许空白等待")
    func transientWindowLookup() async throws {
        let launch = Date(timeIntervalSince1970: 7)
        func item(_ id: UInt32, launchDate: Date) -> Target {
            Target(id: id, pid: 19, launched: launchDate, app: "相同名称", title: "标题", bounds: display)
        }
        let bound = item(21, launchDate: launch)
        let sibling = item(22, launchDate: launch)
        let restarted = item(21, launchDate: launch.addingTimeInterval(1))
        for scope in [Scope.application(bound), .window(bound)] {
            for mode in [RunMode.drive, .background, .watch, .follow] {
                let reader = ScopeReader(scope, mode: mode, reading: .automatic, instruction: "观察")
                for invalid in [[], [sibling], [restarted]] {
                    await #expect(throws: CaptureProblem.gone) {
                        try await reader.afterRetry(.gone, previous: [bound], current: invalid)
                    }
                }
                for error in [CaptureProblem.noAX, .noScreen, .locked, .protectedField, .changed, .ambiguous] {
                    await #expect(throws: error) {
                        try await reader.afterRetry(error, previous: [bound], current: [bound])
                    }
                }
                if mode.acts {
                    await #expect(throws: CaptureProblem.gone) {
                        try await reader.afterRetry(.gone, previous: [bound], current: [bound])
                    }
                } else {
                    let sample = try await reader.afterRetry(.gone, previous: [bound], current: [bound])
                    #expect(sample.observation.localStatus?.contains("重新读取") == true)
                    #expect(sample.observation.text.isEmpty && sample.observation.images.isEmpty)
                }
                await reader.stop()
            }
        }
    }
}

extension ScopeTests {
    @Test("读取过程中瞬时离屏只使已确认的同一只读目标等待，绝不借机切窗或重试操作")
    func temporaryVisibility() async throws {
        let launch = Date(timeIntervalSince1970: 8)
        func target(_ id: UInt32, _ pid: pid_t) -> Target {
            Target(id: id, pid: pid, launched: launch, app: "示例", title: "", bounds: display)
        }
        let bound = target(75, 120)
        let other = target(78, 120)
        let replacement = target(75, 121)
        let unknown = window(75, "示例", display, pid: 120)
        let noIdentity = ScopeReader(.application(unknown), mode: .follow, reading: .automatic, instruction: "观察")
        await #expect(throws: CaptureProblem.offScreen) {
            try await noIdentity.afterRetry(.offScreen, previous: [unknown], current: [unknown])
        }
        for scope in [Scope.application(bound), .window(bound), .desktop] {
            for mode in RunMode.allCases {
                let reader = ScopeReader(scope, mode: mode, reading: .automatic, instruction: "关注变化")
                if mode.acts || scope.target == nil {
                    await #expect(throws: CaptureProblem.offScreen) {
                        try await reader.afterRetry(.offScreen, previous: [bound], current: [bound])
                    }
                } else {
                    let paused = try await reader.afterRetry(.offScreen, previous: [bound], current: [bound])
                    #expect(paused.observation.text.isEmpty && paused.observation.images.isEmpty)
                    #expect(paused.observation.localStatus?.contains("恢复") == true)
                    for invalid in [[other], [replacement]] {
                        await #expect(throws: CaptureProblem.offScreen) {
                            try await reader.afterRetry(.offScreen, previous: [bound], current: invalid)
                        }
                    }
                }
                await reader.stop()
            }
        }
    }
}

extension ScopeTests {
    @Test("重读遇到同一应用的附加窗口增减，只要仍能核对原窗口就撤下本轮并等待")
    func changingWindowSet() async throws {
        let launch = Date(timeIntervalSince1970: 11)
        func item(_ id: UInt32, launched: Date = launch) -> Target {
            Target(id: id, pid: 169, launched: launched, app: "测试", title: "同名", bounds: display)
        }
        let bound = item(11)
        let second = item(12)
        let restarted = item(11, launched: launch.addingTimeInterval(1))
        let scope = Scope.application(bound)
        for mode in [RunMode.watch, .follow] {
            let reader = ScopeReader(scope, mode: mode, reading: .visual, instruction: "观察")
            for (previous, current) in [([bound], [bound, second]), ([second, bound], [bound])] {
                #expect(!scope.canReread(previous, current))
                for issue in [CaptureProblem.moving, .gone, .offScreen, .failed, .empty] {
                    let waiting = try await reader.afterRetry(issue, previous: previous, current: current)
                    #expect(waiting.observation.localStatus?.contains("重新读取") == true)
                    #expect(waiting.observation.text.isEmpty && waiting.observation.images.isEmpty)
                }
                for issue in [
                    CaptureProblem.noScreen, .locked, .noAX, .protectedField, .ambiguous, .changed, .axRebuilt,
                ] {
                    await #expect(throws: issue) {
                        try await reader.afterRetry(issue, previous: previous, current: current)
                    }
                }
            }
            for invalid in [[], [second], [second, restarted]] {
                await #expect(throws: CaptureProblem.gone) {
                    try await reader.afterRetry(.gone, previous: [bound], current: invalid)
                }
            }
            await reader.stop()
        }
        for mode in [RunMode.drive, .background] {
            let reader = ScopeReader(scope, mode: mode, reading: .visual, instruction: "导航")
            await #expect(throws: CaptureProblem.moving) {
                try await reader.afterRetry(.moving, previous: [bound], current: [second, bound])
            }
            await reader.stop()
        }
    }
}

extension ScopeTests {
    @Test("首查未返回进程，重查确认原实例和原窗口时只读先撤下旧结果，不能借此接受替代窗口")
    func originalReturnsOnRetry() async throws {
        let launch = Date(timeIntervalSince1970: 3)
        func window(_ id: UInt32, pid: pid_t = 88, since: Date? = launch) -> Target {
            Target(id: id, pid: pid, launched: since, app: "样例", title: "同名", bounds: display)
        }
        let bound = window(13)
        let peer = window(17)
        let unrelated = window(77, pid: 101)
        let restarted = window(13, since: launch.addingTimeInterval(1))
        let wrongOwner = window(13, pid: 101)
        for scope in [Scope.window(bound), .application(bound)] {
            for mode in RunMode.allCases {
                let reader = ScopeReader(scope, mode: mode, reading: .automatic, instruction: "观察")
                #expect(!scope.canReread([], [bound]))
                for invalid in [[], [peer], [wrongOwner], [restarted], [window(13, since: nil)]] {
                    await #expect(throws: CaptureProblem.gone) {
                        try await reader.afterRetry(.gone, previous: [], current: invalid)
                    }
                }
                for invalid in [[wrongOwner], [restarted], [peer]] {
                    await #expect(throws: CaptureProblem.gone) {
                        try await reader.afterRetry(.gone, previous: invalid, current: [bound])
                    }
                }
                for error in [CaptureProblem.noAX, .noScreen, .locked, .changed, .protectedField, .ambiguous] {
                    await #expect(throws: error) {
                        try await reader.afterRetry(error, previous: [], current: [bound])
                    }
                }
                if mode.acts {
                    await #expect(throws: CaptureProblem.gone) {
                        try await reader.afterRetry(.gone, previous: [], current: [bound])
                    }
                } else {
                    for first in [[], [unrelated]] {
                        let sample = try await reader.afterRetry(.gone, previous: first, current: [bound])
                        #expect(sample.observation.localStatus?.contains("重新读取") == true)
                        #expect(sample.observation.text.isEmpty && sample.observation.images.isEmpty)
                    }
                }
                await reader.stop()
            }
        }
        let unbound = window(13, since: nil)
        let reader = ScopeReader(.application(unbound), mode: .follow, reading: .automatic, instruction: "观察")
        await #expect(throws: CaptureProblem.gone) {
            try await reader.afterRetry(.gone, previous: [], current: [unbound])
        }
    }
}
