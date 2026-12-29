import DiveCore
import Foundation

/// Recreate a capture cadence with dummy values. No desktop or HTTP access.
/// With --stdin, each sample is "milliseconds textChanged pictureChanged repeatedMotion" (three 0/1 flags).
@main struct ScheduleReplay {
    private struct Tick {
        let time: Double
        let text, image, motion: Bool
    }

    static func main() {
        var ticks: [Tick] = []
        if CommandLine.arguments.dropFirst().first == "--stdin" {
            while let line = readLine() {
                let fields = line.split(separator: " ")
                guard fields.count == 4, let stamp = Int(fields[0]), stamp >= 0,
                    fields.dropFirst().allSatisfy({ $0 == "0" || $0 == "1" })
                else { exit(2) }
                let time = Double(stamp) / 1000
                guard time >= (ticks.last?.time ?? 0), time <= 86400 else { exit(2) }
                ticks.append(
                    Tick(time: time, text: fields[1] == "1", image: fields[2] == "1", motion: fields[3] == "1"))
            }
        } else {
            // Intermittent animation and regular text updates. The last eight seconds are still.
            for i in 0...308 {
                let text = i < 300 && i.isMultiple(of: 25)
                let repeated = i < 300 && i.isMultiple(of: 3)
                ticks.append(Tick(time: Double(i), text: text, image: text || repeated, motion: repeated && !text))
            }
        }
        guard !ticks.isEmpty else { exit(2) }
        for delay in [1.5, 3.0, 5.0] { replay(ticks, delay: delay) }
    }

    private static func replay(_ ticks: [Tick], delay: Double) {
        var session = Session()
        session.start(Mission("持续关注读数", feedback: .continuous), at: 0)
        var pending: (job: Analysis, end: Double)?
        var text = 0
        var image = 0
        var starts = 0
        var stale = 0
        var delivered = 0
        var historical = 0
        var consecutive = 0
        var longest = 0
        let textOnly = CommandLine.arguments.contains("--text")
        var lastReported = ""
        func check(at now: Double) {
            if let active = pending, now >= active.end {
                let job = active.job
                if session.isCurrent(job) {
                    let different = job.observation.text != lastReported
                    let before = session.messages.last?.id
                    session.complete(job, reply: different ? job.observation.text : "@silent", at: now)
                    if different {
                        guard let note = session.messages.last, note.id != before,
                            note.capturedAt == job.observation.capturedAt
                        else { exit(1) }
                        if note.text.hasPrefix("取样回顾") {
                            historical += 1
                        } else {
                            guard job.observation.text == "Row 位置 A 记录 \(text)" else { exit(1) }
                            delivered += 1
                        }
                        lastReported = job.observation.text
                    }
                    consecutive = 0
                } else {
                    stale += 1
                    consecutive += 1
                    longest = max(longest, consecutive)
                    session.discard(job)
                }
                pending = nil
            }
            if pending == nil, let job = session.next(at: now) {
                starts += 1
                pending = (job, now + delay)
            }
        }
        var clock = 0.0
        for tick in ticks {
            while clock < tick.time {
                check(at: clock)
                clock += 0.15
            }
            if tick.text { text += 1 }
            if !textOnly && tick.image { image += 1 }
            session.observe(
                WindowSnapshot(
                    "Row 位置 A 记录 \(text)", at: tick.time, source: textOnly ? "AX" : "AX + 画面",
                    jpeg: textOnly ? nil : Data(String(image).utf8), hasTextEvidence: true,
                    recurringMotion: tick.motion))
            check(at: tick.time)
            clock = tick.time + 0.15
        }
        // A finite sample can end in motion. Give both builds an identical, quiet tail and drain one slot.
        let end = ticks.last!.time
        for second in 1...24 {
            let t = end + Double(second)
            session.observe(
                WindowSnapshot(
                    "Row 位置 A 记录 \(text)", at: t, source: textOnly ? "AX" : "AX + 画面",
                    jpeg: textOnly ? nil : Data(String(image).utf8), hasTextEvidence: true))
            check(at: t)
        }
        print(
            "delay", delay, "samples", ticks.count, "texts", text, "images", image, "starts", starts,
            "expired", stale, "distinct", delivered, "history", historical, "maxStreak", longest,
            "pending", pending != nil)
        guard pending == nil, lastReported == "Row 位置 A 记录 \(text)" else { exit(1) }
    }
}
