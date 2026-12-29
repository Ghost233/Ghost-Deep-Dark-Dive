import Foundation
import Testing

@testable import DiveCore
@testable import DiveMac

@Suite("只读复用主脑已见的画面")
struct SharedImageTests {
    @Test("所有已启用的防护都与主脑同址、同名且使用兼容对话时才能复用图片")
    func sameRoute() throws {
        let main = try Endpoint()
        var config = DecisionSettings(saved: nil, previous: nil, address: main.base.absoluteString)
        #expect(config.sharedImageEndpoint(for: main) == nil)
        config.screen.enabled = true
        config.screen.model = main.model
        #expect(config.sharedImageEndpoint(for: main) == main)
        config.review = config.screen
        #expect(config.sharedImageEndpoint(for: main) == main)
        config.review.api = .jev
        #expect(config.sharedImageEndpoint(for: main) == nil)
        config.review.api = .chat
        config.review.model = "other"
        #expect(config.sharedImageEndpoint(for: main) == nil)
        config.review.model = main.model
        config.review.address = "http://localhost:36123/v1"
        #expect(config.sharedImageEndpoint(for: main) == nil)
        config.review.enabled = false
        #expect(config.sharedImageEndpoint(for: main) == main)
    }

    @Test("观察图片保持新旧顺序，操作只可复核绑定窗口的当前图，其他模型和 JEV 不收图")
    func endpointBoundary() async throws {
        var state = Session()
        state.start(Mission("新增内容才通知", feedback: .events), at: 0)
        let endpoint = try Endpoint()
        for n in 1...2 {
            let now = Double(n * 5)
            state.observe(WindowSnapshot("", at: now, source: "画面", jpeg: Data([UInt8(n)])))
            let pending = state.next(at: now + 1)
            let job = try #require(pending)
            let visual = try #require(DecisionInput.SharedImages(job: job, source: endpoint))
            let input = DecisionInput(task: "检查", evidence: job.evidence, answer: "示例", visual: visual)
            for layer in [DecisionLayer.screen, .review] {
                let prompt = try input.prompt(layer: layer)
                #expect(prompt.images == job.prompt.images && prompt.images.count == n)
                #expect(prompt.system.contains("画面"))
                #expect(prompt.system.contains("上次") == (n == 2))
                #expect(throws: ModelError.invalidEndpoint) {
                    try JEV.body(model: "test", input: input, layer: layer)
                }
            }
            let action = DecisionInput(task: "测试", evidence: "", answer: "下一步", kind: .action, visual: visual)
            #expect(try action.prompt().images.isEmpty)
            let fresh = WindowSnapshot("目标", at: now, jpeg: Data([9]), windowIDs: [15])
            let current = try #require(DecisionInput.SharedImages(window: fresh, source: endpoint))
            let authorized = DecisionInput(
                task: "拖动", evidence: "", answer: "拖动", kind: .action,
                visual: current, controlAuthorized: true)
            #expect(try authorized.prompt().images == [Data([9])])
            #expect(DecisionInput.SharedImages(window: fresh, source: nil) == nil)
            let other = ModelClient(endpoint: try Endpoint(model: "different"))
            await #expect(throws: ModelError.invalidEndpoint) { try await other.decide(input, api: .chat) }
            await #expect(throws: ModelError.invalidEndpoint) {
                try await ModelClient(endpoint: endpoint).decide(input, api: .jev)
            }
            state.complete(job, reply: "@silent", at: now + 1.2)
        }
    }

    @MainActor @Test("主脑看图后前置脚本照常执行，同模型快筛和复核可核实纯图。拒绝仍不出卡", arguments: [true, false])
    func guardedCards(_ correct: Bool) async throws {
        struct Still: SampleSource {
            func sample() async -> Sample {
                Sample(
                    observation: WindowSnapshot(
                        "", at: ProcessInfo.processInfo.systemUptime, source: "画面", jpeg: Data([1])),
                    window: "样例", readTime: 0)
            }
            func stop() async {}
        }
        let m = Monitor()
        defer { m.stop() }
        m.start(
            Mission("读取颜色", feedback: .continuous), source: Still(), scriptEnabled: true,
            imageSource: try Endpoint(),
            screen: { input in
                let p = try input.prompt(layer: .screen)
                #expect(p.images == [Data([1])])
                return .escalate
            },
            review: { input in
                let p = try input.prompt()
                #expect(p.images == [Data([1])])
                return correct ? .supported : .contradicted
            }, infer: { _, _ in Inference(text: "@check\n左侧绿色", firstToken: 0, total: 0) })
        let deadline = ContinuousClock.now + .seconds(3)
        while m.turns.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let turn = try #require(m.turns.first)
        #expect(turn.script == "通过" && turn.screen == .escalate && turn.review != nil)
        #expect(turn.imageChecks == [.screen, .review])
        #expect(turn.outcome == (correct ? .published : .blocked))
        #expect(m.active && (m.lastNotice != nil) == correct)
        m.stop()
        #expect(m.turns.isEmpty)
    }
}
