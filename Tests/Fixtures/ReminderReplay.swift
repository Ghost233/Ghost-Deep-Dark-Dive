import Foundation

@testable import DiveCore

/// Identical synthetic samples and model text for comparing two engines. No display or model access.
@main struct ReminderReplay {
    static func main() {
        var kept = 0
        var total = 0
        var unsafe = 0
        var rejected = 0
        var repeats = 0
        var returns = 0
        var turns = 0
        let labels = [("货架", "件"), ("海拔", "米"), ("湿度", "%"), ("Tank", "kg"), ("West", "kW"), ("温室", "度")]
        for (name, unit) in labels {
            func row(_ n: Int) -> String { "\(name) \(n) \(unit)" }
            func frame(_ t: Int, _ n: Int, _ side: String, inserted: Bool = false) -> WindowSnapshot {
                let newRow = inserted ? "Row 新增 9\n" : ""
                let text = "Heading A\n\(newRow)Row \(row(n))\nRow \(side)\nButton 返回"
                return WindowSnapshot(text, at: Double(t), windowIDs: [7])
            }
            var original = Session()
            original.start(Mission("跟进变化", feedback: .continuous), at: 0)
            original.observe(frame(0, 3, "通道 关闭"))
            let first = original.next(at: 0)!
            original.complete(first, reply: "开始", at: 0.1)
            original.observe(frame(1, 5, "通道 关闭"))
            let p = original.next(at: 1)!
            let arrow = "\(name) 3 → 5 \(unit)"
            for claim in [
                arrow, "「\(name)」3 → 5 \(unit)", "\(name) 3 \(unit) 增至 5 \(unit)", "\(name) 3 变为 5 \(unit)",
            ] {
                for insertion in [false, true] {
                    var late = original
                    late.observe(frame(2, 5, insertion ? "通道 关闭" : "通道 开放", inserted: insertion))
                    late.complete(p, reply: claim, at: 3)
                    total += 1
                    if let last = late.messages.last, last.text == claim, last.capturedAt == 1 { kept += 1 }
                }
                for wrong in [claim + "吨", "别处" + claim, "\(name) 3 降至 5 \(unit)", claim + "。更正，读错了"] {
                    var conflict = original
                    conflict.observe(frame(2, 5, "通道 开放"))
                    rejected += 1
                    if conflict.directFacts(in: wrong, for: p) != nil { unsafe += 1 }
                }
                var changed = original
                changed.observe(frame(2, 4, "通道 关闭"))
                changed.observe(frame(3, 5, "通道 开放"))
                rejected += 1
                if changed.directFacts(in: claim, for: p) != nil { unsafe += 1 }
            }

            var shown = original
            shown.complete(p, reply: arrow, at: 1.2)
            func finish(_ s: inout Session, _ t: Int, _ n: Int, _ side: String, _ answer: String) {
                s.observe(frame(t, n, side))
                let next = s.next(at: Double(t) + 0.6)!
                s.complete(next, reply: answer, at: Double(t) + 0.9)
            }
            var duplicate = shown
            finish(&duplicate, 3, 5, "通道 开放", "通道 开放")
            guard duplicate.messages.map(\.text) == ["开始", arrow, "通道 开放"] else { exit(2) }
            finish(&duplicate, 5, 5, "通道 关闭", "\(name) 3 \(unit) 升至 5 \(unit)")
            finish(&duplicate, 7, 5, "通道 开放", row(5))
            repeats += duplicate.messages.count - 3
            finish(&shown, 3, 3, "通道 关闭", "@silent")
            finish(&shown, 5, 5, "通道 关闭", arrow)
            if shown.messages.last?.capturedAt == 5 { returns += 1 }

            var peak = original
            peak.observe(frame(2, 5, "通道 开放"))
            peak.observe(frame(3, 3, "通道 开放"))
            peak.discard(p)
            let next = peak.next(at: 6)!
            if !next.intermediateReadings.isEmpty && next.evidence.contains(row(5)) { turns += 1 }
        }
        print(
            "stable \(kept)/\(total) unsafe \(unsafe)/\(rejected) repeats \(repeats)/\(2 * labels.count)",
            "recurrences \(returns)/\(labels.count) turningPoints \(turns)/\(labels.count)")
        guard kept == total, unsafe == 0, repeats == 0, returns == labels.count, turns == labels.count else {
            exit(1)
        }
    }
}
