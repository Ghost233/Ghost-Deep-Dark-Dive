import DiveCore
import DiveMac
import Foundation
import ImageIO

private actor VisualPage: SampleSource {
    let images: [Data]
    var phase = 0
    init(_ images: [Data]) { self.images = images }
    func select(_ n: Int) { phase = n }
    func stop() {}
    func sample() -> Sample {
        Sample(
            observation: WindowSnapshot(
                "", at: ProcessInfo.processInfo.systemUptime, source: "画面", jpeg: images[phase]),
            window: "模拟练习页", readTime: 0)
    }
}

/// Use local, synthetic web frames only. No desktop input or browser connection is used.
@main struct VisualFeedback {
    @MainActor static func main() async {
        do {
            let images = try ["loading", "ready", "redraw"].map { name in
                let url = URL(fileURLWithPath: ".build/quiz/\(name).png")
                guard let input = CGImageSourceCreateWithURL(url as CFURL, nil),
                    let image = CGImageSourceCreateImageAtIndex(input, 0, nil)
                else { throw CaptureProblem.failed }
                return try VisionReader.jpeg(image)
            }
            let client = try ModelClient(endpoint: Endpoint())
            var config = DecisionSettings(saved: nil, previous: nil, address: client.endpoint.base.absoluteString)
            config.screen.model = client.endpoint.model
            config.screen.enabled = true
            config.review = config.screen
            let judge = ModelClient(
                endpoint: client.endpoint,
                settings: DecisionRoute(address: client.endpoint.base.absoluteString).generation)
            let mission = Mission(
                "遇到新题先独立计算，不复述选项列表。第一行给出算式和结果，最后一行写“答案：选项字母. 数值”。只答一次，不填写、不提交。", feedback: .events)
            let wrong = CommandLine.arguments.contains("--wrong")
            let source = VisualPage(images)
            let monitor = Monitor()
            var shown = [Notice]()
            monitor.show = { notice in if notice.kind == .event { shown.append(notice) } }
            monitor.onTurn = { t in
                print(
                    t.number, t.answer.prefix(180), t.script, t.screen?.rawValue ?? "-", t.review?.rawValue ?? "-",
                    t.outcome.rawValue, t.reason ?? "")
                fflush(nil)
            }
            monitor.start(
                mission, source: source, scriptEnabled: true,
                imageSource: config.sharedImageEndpoint(for: client.endpoint),
                screen: { try await judge.decide($0, api: .chat, layer: .screen) },
                review: { try await judge.decide($0, api: .chat, layer: .review) },
                infer: { job, update in
                    if wrong {
                        return Inference(
                            text: job.initial ? "@silent" : "@event 第1题\n37 + 5 = 44\n答案：A. 44", firstToken: 0,
                            total: 0)
                    }
                    return try await client.run(job.observationPrompt(markFindings: true), onText: update)
                })
            for i in 0..<(wrong ? 2 : 3) {
                if i > 0 {
                    await source.select(i)
                    monitor.refreshSoon()
                }
                let end = ContinuousClock.now + .seconds(55)
                while monitor.active, monitor.turns.count <= i, ContinuousClock.now < end {
                    try await Task.sleep(for: .milliseconds(50))
                }
                guard monitor.active, monitor.turns.count == i + 1 else { throw ModelError.timeout }
            }
            let j = monitor.turns[1]
            let passed =
                wrong
                ? (shown.isEmpty && j.imageChecks == [.screen, .review] && j.outcome == .blocked
                    && [.insufficient, .contradicted].contains(j.review))
                : (shown.count == 1 && shown[0].body.contains("42") && shown[0].body.contains("B")
                    && j.outcome == .published && j.imageChecks.contains(.screen) && j.screen != nil
                    && monitor.turns[2].outcome == .silent)
            print(wrong ? "错误答案" : "纯画面答题", "符合预期", passed, "事件卡片", shown.count, "活跃", monitor.active)
            monitor.stop()
            exit(passed && monitor.turns.isEmpty ? 0 : 1)
        } catch {
            print("测试中断", ModelError.message(for: error))
            exit(2)
        }
    }
}
