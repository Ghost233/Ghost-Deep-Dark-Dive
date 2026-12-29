import DiveCore
import Foundation

/// Opt-in local HTTP check. The synthetic foreground text moves faster than two successive responses.
@main struct TransientReplay {
    static func main() async throws {
        let endpoint = try Endpoint()
        let client = ModelClient(endpoint: endpoint)
        let judge = ModelClient(
            endpoint: endpoint, settings: DecisionRoute(address: endpoint.base.absoluteString).generation)
        enum Expected { case notify, silent, currentOnly }
        let cases: [(String, String, Expected)] = [
            ("跟进变化，出现新的错误时及时告诉我", "ERROR 24 连接失败", .notify),
            ("只关注当前仍然存在的错误", "ERROR 24 连接失败", .currentOnly),
            ("关注仪器读数和实际故障", "使用说明：出现错误时请查看帮助", .silent),
            ("关注仪器读数和实际故障", "ERROR 27 读数中断", .notify),
            ("关注仪器读数和实际故障", "帮助标题：如何排查连接失败", .silent),
        ]
        var passes = 0
        for (task, line, expected) in cases {
            var session = Session()
            session.start(
                Mission(task, feedback: .continuous, attention: expected == .currentOnly ? [.stillPresent] : []),
                at: 0)
            session.observe(WindowSnapshot("基线", at: 0))
            guard let initial = session.next(at: 0) else { exit(2) }
            session.complete(initial, reply: "已开始", at: 0.1)
            session.observe(WindowSnapshot("正在刷新", at: 1))
            guard let busy = session.next(at: 1) else { exit(2) }
            session.observe(WindowSnapshot(line, at: 2))
            session.observe(WindowSnapshot("画面甲", at: 3))
            session.discard(busy)
            guard let mixed = session.next(at: 3) else { exit(2) }
            session.observe(WindowSnapshot("画面乙", at: 4))
            session.discard(mixed)
            guard let job = session.next(at: 4.1) else { exit(2) }
            if expected == .currentOnly {
                let ok = !job.pastSignal && !job.evidence.contains(line) && !mixed.evidence.contains(line)
                if ok { passes += 1 }
                print(task, "已排除旧提示", ok)
                continue
            }
            guard job.pastSignal, job.observation.capturedAt == 2, job.observation.text == line else { exit(2) }
            let response = try await client.run(job.observationPrompt(markFindings: true))
            var ok = expected == .silent && response.text == "@silent"
            var checks = "-"
            if let candidate = job.proposal(response.text) {
                let input = DecisionInput(task: task, evidence: job.evidence, answer: candidate.text)
                if let issue = input.scriptIssue(current: job.observation) {
                    checks = issue
                } else {
                    let first = try await judge.decide(input, api: .chat, layer: .screen)
                    let second = try await judge.decide(input, api: .chat, layer: .review)
                    checks = first.rawValue + "/" + second.rawValue
                    ok =
                        expected == .notify && second == .supported && candidate.text.contains(line)
                        && candidate.text.contains("当前状态未知")
                }
            }
            if ok { passes += 1 }
            print(line, ok ? "符合" : "不符", response.text.replacingOccurrences(of: "\n", with: " "), checks)
        }
        print("通过", passes, "/", cases.count)
        if passes != cases.count { exit(1) }
    }
}
