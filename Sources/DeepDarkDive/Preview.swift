#if DEBUG
import DiveCore
import DiveMac
import SwiftUI

/// Draw only the app's views with fabricated labels. Never capture the desktop or read a target.
@MainActor
enum Preview {
    private struct Story: SampleSource {
        var text = "编译中"
        func sample() async throws -> Sample {
            Sample(
                observation: WindowSnapshot(text, at: ProcessInfo.processInfo.systemUptime),
                window: "示例应用 · 当前内容", readTime: 0.06)
        }
        func stop() async {}
    }

    static func render(to directory: URL) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "DivePreview-" + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw CaptureProblem.failed }
        defer { defaults.removePersistentDomain(forName: suite) }
        let desk = Desk(defaults: defaults)
        desk.address = "http://127.0.0.1:54841/v1"
        desk.model = "summarymodel"
        let target = Target(
            id: 10, pid: 20, launched: nil, app: "示例应用",
            title: "开发任务", bounds: .zero)
        desk.canReadPixels = true
        desk.prompt = "帮我观察这个窗口，重要变化及时告诉我。"
        let card = Notice(
            window: target.label, kind: .summary,
            body: "3 个任务中，1 个已完成，1 个正在编译（40%）。\n登录测试等待确认，暂未发现重复执行。",
            captureTime: Date(timeIntervalSinceNow: -2))

        for dark in [false, true] {
            let suffix = dark ? "-dark" : "-light"
            func save<V: View>(_ view: V, _ label: String) throws {
                let host = NSHostingView(rootView: view.environment(\.colorScheme, dark ? .dark : .light))
                let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.backgroundColor = dark ? .black : .white
                window.contentView = host
                window.setContentSize(host.fittingSize)
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                    throw CaptureProblem.failed
                }
                host.cacheDisplay(in: host.bounds, to: rep)
                guard let data = rep.representation(using: .png, properties: [:]) else {
                    throw CaptureProblem.failed
                }
                try data.write(to: directory.appending(path: label + suffix + ".png"))
                print(label, host.bounds.size)
            }
            desk.settings = false
            desk.modelSettings = .init()
            desk.mode = .watch
            desk.scope = .desktop
            let focus = PanelLayout.focus.minimum
            let live = PanelLayout.live.minimum
            desk.showsWelcome = true
            try save(CommandView(desk: desk).frame(width: focus.width, height: focus.height), "welcome-min")
            try save(CommandView(desk: desk).frame(width: 464, height: 620), "welcome")
            desk.showsWelcome = false
            try save(CommandView(desk: desk).frame(width: focus.width, height: focus.height), "command-min")
            try save(CommandView(desk: desk).frame(width: 464, height: 620), "command")
            let original = desk.prompt
            desk.prompt = "只在出现新错误时提醒我"
            try save(CommandView(desk: desk).frame(width: focus.width, height: 580), "automatic-events")
            desk.prompt = original
            desk.settings = true
            desk.page = .access
            try save(CommandView(desk: desk).frame(width: 464, height: 620), "access")
            desk.settings = false
            desk.scope = .application(target)
            desk.experimentalControls = true
            desk.mode = .background
            try save(CommandView(desk: desk).frame(width: focus.width, height: 580), "suggest-watch")
            desk.prompt = "翻到下一页，看到第 2 页就停止。"
            try save(CommandView(desk: desk).frame(width: 464, height: 620), "operation")
            desk.settings = true
            desk.page = .access
            try save(CommandView(desk: desk).frame(width: 464, height: 620), "settings")
            desk.experimentalControls = false
            desk.prompt = original
            desk.mode = .watch
            desk.page = .defense
            try save(CommandView(desk: desk).frame(width: focus.width, height: focus.height), "defense-min")
            try save(CommandView(desk: desk).frame(width: 464, height: 620), "defense")
            let reviewID = desk.models.add()
            desk.models.select(reviewID, for: .review)
            desk.models[.review].name = "本机复核"
            desk.models[.review].model = "local-check"
            desk.models.screenEnabled = true
            desk.models.reviewEnabled = true
            desk.scriptPage = .cases
            try save(CommandView(desk: desk).frame(width: focus.width, height: focus.height), "cases-min")
            try save(CommandView(desk: desk).frame(width: 470, height: 650), "cases")
            desk.scriptPage = .source
            try save(CommandView(desk: desk).frame(width: 640, height: 650), "script")
            desk.scriptPage = nil
            desk.results[.screen] = "样例通过 · 已标记疑点 · 0.56 秒"
            desk.results[.review] = "样例通过 · 已识别矛盾 · 0.82 秒"
            try save(CommandView(desk: desk).frame(width: 464, height: 620), "judges")
            desk.models.scriptEnabled = false
            try save(CommandView(desk: desk).frame(width: 464, height: 620), "skip")
            desk.models.scriptEnabled = true
            desk.page = .brain
            try save(CommandView(desk: desk).frame(width: 464, height: 620), "brain")
            desk.page = .model
            try save(CommandView(desk: desk).frame(width: 464, height: 620), "profiles")
            desk.editingProfile = desk.models[.main].id
            try save(CommandView(desk: desk).frame(width: 464, height: 620), "model")
            desk.modelSettings.effort = .low
            desk.modelSettings.thinkingBudget = 735
            desk.modelSettings.maxTokens = 6123
            try save(CommandView(desk: desk).frame(width: focus.width, height: 580), "custom-tokens")
            desk.connection = "首字 0.74 秒 · 思考 48 token"
            try save(CommandView(desk: desk).frame(width: 464, height: 620), "thinking")
            desk.modelSettings = .init()
            desk.connection = ""
            desk.settings = false
            desk.mode = .follow
            let mission = Mission(desk.prompt, feedback: .continuous)
            let answer = card.body
            desk.monitor.start(mission, source: Story()) { _, _ in
                try await Task.sleep(for: .seconds(20))
                return Inference(text: answer, firstToken: nil, total: 20)
            }
            for _ in 0..<80 where desk.pendingStatus == nil { try await Task.sleep(for: .milliseconds(20)) }
            guard desk.pendingStatus != nil, !desk.showRunningTask else { throw CaptureProblem.failed }
            desk.monitor.received(HTTPActivity(model: desk.model))
            try save(CommandView(desk: desk).frame(width: 464, height: 620), "pending")
            try save(LiveView(desk: desk).frame(width: live.width, height: live.height), "pending-min")
            desk.stop()
            desk.monitor.clearTurns()
            desk.monitor.start(mission, source: Story()) { job, update in
                if job.mission != mission {
                    await update("登录测试已经等待确认。编译仍在继续，进度从 40% 到了 85%")
                    try await Task.sleep(for: .seconds(30))
                }
                return Inference(text: answer, firstToken: 0.4, total: 1.2, reasoningTokens: 0)
            }
            for _ in 0..<80 where desk.monitor.lastNotice == nil { try await Task.sleep(for: .milliseconds(20)) }
            guard desk.monitor.lastNotice?.kind == .summary else { throw CaptureProblem.failed }
            let proposal = PanelLayout.live.initial(in: CGRect(x: 0, y: 0, width: 1400, height: 900)).size
            try save(LiveView(desk: desk).frame(width: proposal.width, height: proposal.height), "live")
            try save(
                ZStack(alignment: .topLeading) {
                    LinearGradient(colors: [.indigo, .teal], startPoint: .topLeading, endPoint: .bottomTrailing)
                    LiveView(desk: desk).frame(width: proposal.width, height: proposal.height)
                        .shadow(radius: 11, y: 4).offset(x: 34, y: 35)
                    FramePreview(size: proposal).frame(width: proposal.width, height: proposal.height)
                        .offset(x: 215, y: 135)
                }.frame(width: 627, height: 342), "drag")
            var request = HTTPActivity(model: desk.model)
            desk.monitor.received(request)
            request.advance(.headers, code: 200)
            desk.monitor.received(request)
            try save(LiveView(desk: desk).frame(width: 418, height: 220), "activity")
            request.advance(.streaming)
            desk.monitor.received(request)
            try save(LiveView(desk: desk).frame(width: live.width, height: live.height), "live-min")
            try save(LiveView(desk: desk).frame(width: proposal.width, height: proposal.height), "compact-http")
            try save(LiveView(desk: desk).frame(width: 418, height: 220), "http")
            var second = HTTPActivity(model: "local-check", layer: .review)
            desk.monitor.received(second)
            second.advance(.headers, code: 200)
            desk.monitor.received(second)
            try save(LiveView(desk: desk).frame(width: 418, height: 220), "reviewing")
            desk.showsModel = false
            try save(LiveView(desk: desk).frame(width: 418, height: 220), "compact")
            desk.showsModel = true
            try save(CommandView(desk: desk).frame(width: focus.width, height: focus.height), "active-min")
            try save(CommandView(desk: desk).frame(width: 464, height: 620), "active")
            let question = mission.instruction + "\n哪个任务卡住了？"
            desk.monitor.revise(Mission(question, feedback: .continuous))
            desk.prompt = question
            for _ in 0..<80 where desk.monitor.draft == nil { try await Task.sleep(for: .milliseconds(20)) }
            guard desk.monitor.draft != nil else { throw CaptureProblem.failed }
            try save(LiveView(desk: desk).frame(width: 418, height: 220), "stream")
            try save(CommandView(desk: desk).frame(width: 464, height: 620), "followup")
            desk.stop()
            desk.prompt = mission.instruction
            let lastID = desk.monitor.turns.last?.id
            desk.monitor.start(
                Mission("观察任务进度", feedback: .continuous), source: Story(), scriptEnabled: true,
                screen: { [weak monitor = desk.monitor] _ in
                    await monitor?.received(HTTPActivity(model: "local-fast", layer: .screen))
                    return .escalate
                },
                review: { [weak monitor = desk.monitor] _ in
                    var event = HTTPActivity(model: "local-review", layer: .review)
                    await monitor?.received(event)
                    event.advance(.completed, code: 200)
                    await monitor?.received(event)
                    return .insufficient
                },
                infer: { [weak monitor = desk.monitor] _, _ in
                    await monitor?.received(HTTPActivity(model: "summarymodel"))
                    return Inference(text: "@check\n这次编译由小王负责，预计下午交付。", firstToken: 0.62, total: 1.13)
                })
            for _ in 0..<80 where desk.monitor.turns.last?.id == lastID {
                try await Task.sleep(for: .milliseconds(20))
            }
            guard desk.monitor.turns.last?.outcome == .blocked, desk.monitor.active,
                desk.monitor.lastNotice == nil, desk.monitor.session.messages.isEmpty
            else { throw CaptureProblem.failed }
            try save(LiveView(desk: desk).frame(width: live.width, height: live.height), "conflict-min")
            try save(LiveView(desk: desk).frame(width: 444, height: 270), "conflict")
            desk.showsTurns = true
            try save(CommandView(desk: desk).frame(width: 464, height: 620), "turns")
            desk.stop()
            desk.monitor.clearTurns()

            desk.monitor.start(
                Mission("观察下载进度", feedback: .continuous), source: Story(text: "下载 45%"), scriptEnabled: true,
                screen: { _ in .escalate }, review: { $0.answer == "下载 45%" ? .supported : .insufficient },
                infer: { _, _ in
                    Inference(text: "@check\n下载 45%。还需 8 秒。", firstToken: 0.43, total: 0.82)
                })
            for _ in 0..<80 where desk.monitor.turns.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
            guard desk.monitor.turns.last?.earlierCheck != nil, desk.monitor.lastNotice?.body == "下载 45%"
            else { throw CaptureProblem.failed }
            desk.showsTurns = true
            try save(CommandView(desk: desk).frame(width: 464, height: 820), "partial")
            desk.stop()
            desk.monitor.clearTurns()
        }
    }
}
#endif
