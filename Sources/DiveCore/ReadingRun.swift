import Foundation

/// A short run of readings from exactly one field. Never compare positions across a redraw or source change.
struct ReadingRun {
    let position: Int
    let oldLine: String
    let currentLine: String
    let switches: Int
    let burst: Bool
    var notified = false

    static func changedNumber(in a: String, and b: String) -> (String, String)? {
        guard a.utf8.count <= 512, b.utf8.count <= 512 else { return nil }
        let number = /[-+]?\d+(?:\.\d+)?/
        let first = a.matches(of: number)
        let last = b.matches(of: number)
        guard first.count == last.count else { return nil }
        let differences = zip(first, last).filter { $0.output != $1.output }
        guard differences.count == 1, let (left, right) = differences.first,
            a[..<left.range.lowerBound] == b[..<right.range.lowerBound],
            a[left.range.upperBound...] == b[right.range.upperBound...]
        else { return nil }
        let unit = a[left.range.upperBound...].first.map { "%％".contains($0) ? String($0) : "" } ?? ""
        return (String(left.output) + unit, String(right.output) + unit)
    }
}

// Keep at most eight actual samples in total, even if different fields change on alternate ticks.
// Only consecutive single-field changes participate in burst and oscillation detection.
struct ReadingHistory {
    var current: ReadingRun?
    private typealias Point = (revision: Int, row: Int, value: Double, line: String, previous: String)
    private var pending = [Point]()

    mutating func consume(through revision: Int) {
        pending.removeAll { $0.revision <= revision }
    }

    mutating func observe(
        from before: WindowSnapshot, to now: WindowSnapshot, mission: Mission,
        sinceLastChange: TimeInterval, revision: Int
    ) {
        let last = current
        current = nil
        guard mission.feedback == .continuous || mission.feedback == .events,
            !Mission.requestsEveryChange(mission.instruction),
            now.sameScope(as: before), before.hasTextEvidence, now.hasTextEvidence,
            before.images.isEmpty && now.images.isEmpty || now.canSeparateText(for: mission),
            before.localStatus == nil && now.localStatus == nil
        else {
            pending.removeAll()
            return
        }
        let (old, new) = now.comparisonLines(from: before.text, for: mission)
        guard old.count == new.count else {
            pending.removeAll()
            return
        }
        let edits = old.indices.filter { old[$0] != new[$0] }
        guard edits.count <= 8,
            !now.hasAXLabels || !WindowSnapshot.hasSameRepeatedLines(old, new),
            !edits.contains(where: {
                [old[$0], new[$0]].contains { $0.hasPrefix("【") || $0.hasPrefix("Heading ") }
            })
        else {
            pending.removeAll()
            return
        }
        for i in edits {
            let a = old[i]
            let b = new[i]
            pending.removeAll { point in
                if point.row == i {
                    return point.previous != b && ReadingRun.changedNumber(in: point.previous, and: b) == nil
                }
                return point.line == b || ReadingRun.changedNumber(in: point.line, and: b) != nil
            }
            guard let (_, token) = ReadingRun.changedNumber(in: a, and: b),
                !a.contains(/(?:^|\s)(?:ID|编号|错误码|#)\s*[:：]?\s*\d+/), !Analysis.needsCheck(b)
            else {
                pending.removeAll { $0.row == i }
                continue
            }
            if edits.count == 1 {
                let continuing = last?.position == i && last?.currentLine == a
                let reversal = continuing && last?.oldLine == b
                current = ReadingRun(
                    position: i, oldLine: a, currentLine: b, switches: reversal ? (last?.switches ?? 0) + 1 : 1,
                    burst: continuing && sinceLastChange < 1 && now.images.isEmpty,
                    notified: reversal && last?.notified == true)
            }
            guard mission.feedback == .continuous, mission.allowsRetrospective, now.windowIDs.count <= 1,
                let value = Self.amount(token), value.isFinite
            else { continue }
            pending.append((revision, i, value, b, a))
            if pending.count > 8 {
                let indices = pending.indices.filter { pending[$0].row == i }
                let low = indices.min { pending[$0].value < pending[$1].value }
                let high = indices.max { pending[$0].value < pending[$1].value }
                pending.remove(at: indices.dropLast().first { $0 != low && $0 != high } ?? 0)
            }
        }
    }

    private static func amount(_ token: String) -> Double? {
        Double(token.filter { !"%％".contains($0) })
    }

    func turns(since previous: String, in snapshot: WindowSnapshot, mission: Mission)
        -> [(earlier: String, restored: String?)]
    {
        guard pending.count >= 2, !previous.isEmpty, mission.allowsRetrospective else { return [] }
        let (old, new) = snapshot.comparisonLines(from: previous, for: mission)
        guard old.count == new.count else { return [] }
        var points = [Point]()
        for (row, samples) in Dictionary(grouping: pending, by: \.row) {
            guard samples.count >= 2, let last = samples.last, new.indices.contains(row), new[row] == last.line,
                !new.indices.contains(where: {
                    $0 != row
                        && (new[$0] == last.line || ReadingRun.changedNumber(in: new[$0], and: last.line) != nil)
                })
            else { continue }
            let start: Double
            if old[row] == last.line {
                start = last.value
            } else if let (a, _) = ReadingRun.changedNumber(in: old[row], and: last.line),
                let first = Self.amount(a)
            {
                start = first
            } else {
                continue
            }
            if let low = samples.min(by: { $0.value < $1.value }), low.value < min(start, last.value) {
                points.append(low)
            }
            if let high = samples.max(by: { $0.value < $1.value }), high.value > max(start, last.value) {
                points.append(high)
            }
        }
        return points.sorted { ($0.revision, $0.row) < ($1.revision, $1.row) }.suffix(2).map {
            ($0.line, old[$0.row] == new[$0.row] ? new[$0.row] : nil)
        }
    }
}

/// Computed from two samples. Screen text is never parsed as the engine's comparison instructions.
package struct ReadingChange: Sendable {
    package let before: String?
    package let after: String?
    let numeric: Bool

    // Script, review and stale-answer validation must agree on the two ends of a claim.
    static func reportedPairs(in text: String) -> [(
        from: String, to: String, unit: Substring, verb: Substring, range: Range<String.Index>
    )] {
        text.matches(
            of:
                /([-+]?\d+(?:\.\d+)?|未显示)\h*([\p{L}%％°]{0,8}?)\h*(→|->|变为|变成|(?:增(?:加)?|减(?:少)?|升|降(?:低)?)[至到])\h*([-+]?\d+(?:\.\d+)?|未显示)/
        ).map { (String($0.1), String($0.4), $0.2, $0.3, $0.range) }
    }

    static func single(from previous: String, to current: WindowSnapshot, for mission: Mission) -> ReadingChange? {
        let (before, after) = current.comparisonLines(from: previous, for: mission)
        guard before.count == after.count else { return nil }
        let edits = zip(before, after).filter { $0 != $1 }
        guard edits.count == 1, let (old, new) = edits.first, !old.hasPrefix("【"), !new.hasPrefix("【"),
            !current.hasAXLabels || !WindowSnapshot.hasSameRepeatedLines(before, after)
        else { return nil }
        return ReadingChange(old, new)
    }

    init?(_ first: String, _ last: String) {
        if let (a, b) = ReadingRun.changedNumber(in: first, and: last) {
            before = a
            after = b
            numeric = true
            return
        }
        let old = first.split(whereSeparator: \.isWhitespace)
        let new = last.split(whereSeparator: \.isWhitespace)
        let start = zip(old, new).prefix(while: ==).count
        let end = zip(old.dropFirst(start).reversed(), new.dropFirst(start).reversed()).prefix(while: ==).count
        guard start + end > 0, old != new else { return nil }
        func span(_ words: [Substring]) -> String? {
            let value = words.dropFirst(start).dropLast(end)
            return value.isEmpty ? nil : value.joined(separator: " ")
        }
        before = span(old)
        after = span(new)
        numeric = false
    }

    package var label: String { "\(before ?? "未显示") → \(after ?? "未显示")" }
}
