import Foundation

package enum Feedback: Equatable, Sendable {
    case continuous
    case interval(Int)
    case events
}

package struct Mission: Equatable, Sendable {
    package let instruction: String
    package let feedback: Feedback
    let sampledContinuous: Bool
    let listOverview: Bool
    package enum Attention: String, CaseIterable, Decodable, Sendable {
        case everyChange, clock, selection, visual, exact, currentOnly, stillPresent, idleOnly
        case numberOnly, calculation, estimate
    }

    package let attention: Set<Attention>
    package let idleSeconds: Int?
    package let stopText: String
    var requestsEveryChange: Bool { attention.contains(.everyChange) }
    var requiresPresentSignal: Bool { attention.contains(.stillPresent) }
    var requiresExactFormat: Bool { attention.contains(.exact) || attention.contains(.numberOnly) }
    var tracksVisualDetails: Bool { attention.contains(.visual) }
    var requestsSimpleInactivity: Bool { idleSeconds != nil && attention.contains(.idleOnly) }
    var allowsRetrospective: Bool { allowsSnapshot(withImage: false) }

    func allowsSnapshot(withImage: Bool) -> Bool {
        guard !requiresPresentSignal, !attention.contains(.currentOnly) else { return false }
        return (!requiresExactFormat && !tracksVisualDetails) || (sampledContinuous && withImage)
    }

    package init(
        _ instruction: String, feedback: Feedback, attention: Set<Attention> = [], idleSeconds: Int? = nil,
        stopText: String = "", sampledContinuous: Bool = false, listOverview: Bool = false
    ) {
        self.instruction = instruction
        self.feedback = feedback
        self.sampledContinuous = sampledContinuous && feedback == .continuous
        self.listOverview = self.sampledContinuous && listOverview
        self.attention = attention
        self.idleSeconds = idleSeconds
        self.stopText = stopText
    }
}

/// Compare AX fields without treating a changing age or selection as progress.
struct AXComparison {
    private(set) var skipClock: Bool
    private let skipBadges: Bool
    private var compareLabels = false

    init(_ attention: Set<Mission.Attention> = [], continuous: Bool = false) {
        skipClock = attention.isDisjoint(with: [.everyChange, .clock])
        skipBadges = continuous && attention.isDisjoint(with: [.everyChange, .selection])
    }

    init(for mission: Mission) {
        self.init(mission.attention, continuous: mission.feedback == .continuous)
        // Following every list update need not turn each elapsed second into a new row.
        if mission.listOverview { skipClock = !mission.attention.contains(.clock) }
        compareLabels = mission.sampledContinuous && skipClock
    }

    /// Some buttons repeat the entire sequence of accessible labels in their name.
    /// A separate timer is not a measurement of the last word in a title. Require an
    /// exact copy, so a lone metric or a neighbouring number keeps its meaning.
    func fields(in rows: [String], at index: Int) -> [Substring] {
        let line = rows[index]
        guard compareLabels, line.hasPrefix("Button ") else { return fields(line) }
        var rest = line.dropFirst("Button ".count)
        for child in rows[(index + 1)...] {
            guard child.hasPrefix("StaticText ") || child.hasPrefix("Image "),
                let space = child.firstIndex(of: " ")
            else { break }
            let value = child[child.index(after: space)...]
            guard !value.isEmpty, rest.hasPrefix(value) else { break }
            if rest == value {
                if child.hasPrefix("StaticText "), fields(child).joined() == "StaticText" {
                    return [line.dropLast(value.count + 1)]
                }
                break
            }
            rest = rest.dropFirst(value.count)
            guard rest.first == " " else { break }
            rest = rest.dropFirst()
        }
        return fields(line)
    }

    func fields(_ line: String) -> [Substring] {
        guard line.hasPrefix("StaticText ") || line.hasPrefix("Row ") || line.hasPrefix("Button ") else {
            return [line[...]]
        }
        let separated = line.contains(" · ")
        let text = skipBadges && separated ? line.replacing(#/ · (?:已读|未读|已选中)(?= · |$)/#, with: "") : line
        guard skipClock, separated || text.last.map({ "刚前秒钟分时hms".contains($0) || $0.isNumber }) == true else {
            return [text[...]]
        }
        let clocks =
            /(?: · |[ \t]+)(?:刚刚|\d+\s*天前|(?:\d+\s*(?:秒钟?|分钟|分|小时|[hms]))+前?|\d{1,2}:\d{2}:\d{2})(?= · |$)/
        var parts = [Substring]()
        var start = text.startIndex
        for clock in text.matches(of: clocks) {
            let label = text[..<clock.range.lowerBound]
            if !clock.output.hasSuffix("前"),
                label.contains(
                    /(?:等待|剩余|还有|预计|延迟|延误|倒计时|(?i:\b(?:wait|remaining|eta|delay)))(?:时间|时长)?\s*[:：]?(?: ·)?$/)
            {
                continue
            }
            parts.append(text[start..<clock.range.lowerBound])
            start = clock.range.upperBound
        }
        parts.append(text[start...])
        return parts
    }
}

package struct WindowSnapshot: Sendable {
    package let text: String
    package let capturedAt: TimeInterval
    /// WindowServer time for the actual input pixels. A health check never advances it.
    package let displayedAt: TimeInterval?
    package let textOnlyChange: Bool
    package let deferredOCR: Bool

    package let source: String
    package let images: [Data]
    package var jpeg: Data? { images.first }
    package let localStatus: String?
    package let coverage: String
    package let hasTextEvidence: Bool
    package let recurringMotion: Bool
    package let windowIDs: [UInt32]
    private static func structured(_ source: String) -> Bool {
        source == "AX" || source == "AX + 画面" || source == "AX + OCR"
    }

    // Mixed material can contain literal role names supplied by OCR. Keep those labels verbatim.
    var hasAXLabels: Bool { source == "AX" || source == "AX + 画面" }
    var includesAX: Bool { Self.structured(source) }

    // Keep the list at the start of a split view when the adjacent document is long.
    // Plain logs keep their most recent tail. Avoid joining fragments into a fabricated row.
    static func excerpt(_ text: String, source: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let marker = "\n【中间文字省略】\n"
        var head = text.prefix(limit / 3)
        if structured(source), limit > 2 * marker.count {
            // A list can cross the usual cutoff. Keep complete rows while reserving
            // at least a third of the budget for the most recent document text.
            let room = text.prefix((limit - marker.count) * 2 / 3)
            if let last = room.range(of: "\nRow ", options: .backwards),
                let end = room[last.upperBound...].firstIndex(of: "\n"), end >= head.endIndex
            {
                head = text[...end]
            }
        }
        guard structured(source), head.hasPrefix("Row ") || head.contains("\nRow "),
            let end = head.lastIndex(of: "\n"), limit > marker.count * 2
        else { return String(text.suffix(limit)) }
        let tail = text.suffix(limit - head.count - marker.count)
        let start = tail.firstIndex(of: "\n").map { tail.index(after: $0) } ?? tail.startIndex
        return String(head[..<end]) + marker + tail[start...]
    }

    package func excerpt(limit: Int) -> String { Self.excerpt(text, source: source, limit: limit) }

    package init(
        _ text: String, at time: TimeInterval, source: String = "AX",
        jpeg: Data? = nil, coverage: String = "", extraImages: [Data] = [], localStatus: String? = nil,
        hasTextEvidence: Bool? = nil, recurringMotion: Bool = false, windowIDs: [UInt32] = [],
        displayedAt: TimeInterval? = nil, textOnlyChange: Bool = false, deferredOCR: Bool = false
    ) {
        self.text = Self.excerpt(text, source: source, limit: 16_000)
        self.source = source
        self.images = [jpeg].compactMap { $0 } + extraImages
        // Scope labels can accompany a screenshot even when no source supplied actual text.
        self.hasTextEvidence = hasTextEvidence ?? (images.isEmpty && !text.isEmpty)
        self.recurringMotion = recurringMotion
        self.windowIDs = windowIDs
        self.localStatus = localStatus
        self.coverage = coverage
        capturedAt = time
        self.displayedAt = displayedAt
        self.textOnlyChange = textOnlyChange
        self.deferredOCR = deferredOCR
    }

    func sameScope(as previous: WindowSnapshot) -> Bool {
        if displayedAt != nil, previous.displayedAt != nil, !windowIDs.isEmpty {
            return windowIDs == previous.windowIDs && localStatus == previous.localStatus
        }
        return windowIDs == previous.windowIDs && source == previous.source && localStatus == previous.localStatus
            && coverage == previous.coverage && hasTextEvidence == previous.hasTextEvidence
            && images.count == previous.images.count
    }

    /// Ignore changing age labels, not arbitrary numbers in user content or numbered log lines.
    package func updatesOnlyClocks(from previous: WindowSnapshot, attention: Set<Mission.Attention> = []) -> Bool {
        updatesOnlyPresentation(from: previous, filter: AXComparison(attention))
    }

    func updatesOnlyPresentation(from previous: WindowSnapshot, filter: AXComparison) -> Bool {
        guard includesAX, sameScope(as: previous), images == previous.images, text != previous.text
        else { return false }
        return sameAXContent(as: previous, filter: filter)
    }

    func hasSameInputs(as previousText: String) -> Bool {
        func inputs(_ body: String) -> [Substring] {
            body.split(separator: "\n").filter { $0.hasPrefix("TextField ") }
        }
        return inputs(previousText) == inputs(text)
    }

    /// Only the live reader can attest that a single, stationary AX element accounts for
    /// the entire pixel delta. A second edit or any unaccounted-for pixels still need analysis.
    func isPresentationEdit(from previous: WindowSnapshot, for mission: Mission) -> Bool {
        guard mission.sampledContinuous, !mission.tracksVisualDetails,
            textOnlyChange, hasAXLabels, source == previous.source, coverage == previous.coverage,
            images.count == 1, previous.images.count == 1, hasTextEvidence, previous.hasTextEvidence,
            let displayedAt, let prior = previous.displayedAt, displayedAt > prior, windowIDs.count == 1,
            localStatus == nil, text != previous.text, images != previous.images
        else { return false }
        let before = previous.text.components(separatedBy: "\n")
        let after = text.components(separatedBy: "\n")
        guard before.count == after.count else { return false }
        let changes = before.indices.filter { before[$0] != after[$0] }
        guard changes.count == 1, let i = changes.first else { return false }
        if mission.listOverview, !mission.requiresExactFormat, !mission.attention.contains(.selection),
            before[i].hasPrefix("TextField "), after[i].hasPrefix("TextField "),
            before.contains(where: { $0.hasPrefix("Row ") })
        {
            return true
        }
        let filter = AXComparison(for: mission)
        return filter.fields(in: before, at: i) == filter.fields(in: after, at: i)
    }

    private func sameAXContent(as previous: WindowSnapshot, filter: AXComparison) -> Bool {
        if text == previous.text { return true }
        let old = previous.text.components(separatedBy: "\n")
        let new = text.components(separatedBy: "\n")
        guard old.count == new.count else { return false }
        return old.indices.allSatisfy {
            old[$0] == new[$0] || filter.fields(in: old, at: $0) == filter.fields(in: new, at: $0)
        }
    }

    func canSeparateText(for mission: Mission) -> Bool {
        mission.feedback == .continuous && hasAXLabels && hasTextEvidence && windowIDs.count <= 1
            && localStatus == nil && images.count == 1 && !mission.tracksVisualDetails
            && AXComparison(mission.attention, continuous: true).skipClock
    }

    func canMergeVisualChanges(from previous: WindowSnapshot, for mission: Mission) -> Bool {
        sameScope(as: previous) && canSeparateText(for: mission)
            && sameAXContent(as: previous, filter: AXComparison(for: mission))
    }

    func comparisonLines(from previousText: String, for mission: Mission) -> (before: [String], after: [String]) {
        let before = previousText.components(separatedBy: "\n")
        let after = text.components(separatedBy: "\n")
        guard mission.feedback == .continuous, hasAXLabels else { return (before, after) }
        let filter = AXComparison(for: mission)
        func normalized(_ rows: [String]) -> [String] {
            rows.indices.map { filter.fields(in: rows, at: $0).joined() }
        }
        return (normalized(before), normalized(after))
    }

    func difference(from previous: WindowSnapshot, compactRedraw: Bool) -> String {
        if text.hasPrefix(previous.text) {
            return String(text.dropFirst(previous.text.count))
        }
        let old = previous.text.components(separatedBy: "\n")
        let current = text.components(separatedBy: "\n")
        return Self.difference(old: old, current: current, compactRedraw: compactRedraw)
    }

    // No row text has appeared or disappeared. Multiple copies can exchange positions
    // or change their counts without identifying a single changing object.
    static func hasSameRepeatedLines(_ before: [String], _ after: [String]) -> Bool {
        let keys = Set(before)
        return keys.count < max(before.count, after.count) && keys == Set(after)
    }

    enum Repetition: Sendable {
        case appended(String)
        case counts([(line: String, before: Int, after: Int)])
    }

    // Keep append-only evidence separate from a redraw of the same group of rows.
    func repetition(from prior: String, for mission: Mission, appended: Bool) -> Repetition? {
        guard mission.feedback == .continuous, hasTextEvidence, images.isEmpty, windowIDs.count <= 1,
            !prior.isEmpty, prior != text, !mission.tracksVisualDetails
        else { return nil }
        if appended {
            guard text.hasPrefix(prior) else { return nil }
            let delta = text.dropFirst(prior.count).split(whereSeparator: \.isNewline)
            guard delta.count == 1, let line = delta.first, line.utf8.count <= 512,
                prior.split(whereSeparator: \.isNewline).contains(line)
            else { return nil }
            return .appended(String(line))
        }
        guard hasAXLabels else { return nil }
        let (before, after) = comparisonLines(from: prior, for: mission)
        guard Self.hasSameRepeatedLines(before, after) else { return nil }
        let old = Dictionary(grouping: before, by: { $0 }).mapValues(\.count)
        let now = Dictionary(grouping: after, by: { $0 }).mapValues(\.count)
        let changed = old.keys.filter { old[$0] != now[$0] }.sorted()
        guard !changed.isEmpty else { return nil }
        return .counts(changed.map { ($0, old[$0, default: 0], now[$0, default: 0]) })
    }

    /// Count matches so a second identical line still reaches the observer.
    static func additions(from before: ArraySlice<String>, to after: ArraySlice<String>) -> [String] {
        var counts = [String: Int]()
        for line in before { counts[line, default: 0] += 1 }
        return after.filter { line in
            guard let count = counts[line], count > 0 else { return true }
            counts[line] = count - 1
            return false
        }
    }

    static func difference(old: [String], current: [String], compactRedraw: Bool) -> String {
        let prefix = zip(old, current).prefix(while: ==).count
        let suffix = zip(old.dropFirst(prefix).reversed(), current.dropFirst(prefix).reversed())
            .prefix(while: ==).count
        let changed = current.dropFirst(prefix).dropLast(suffix)
        if changed.isEmpty {
            return "已从窗口消失：" + old.dropFirst(prefix).dropLast(suffix).joined(separator: "\n")
        }
        if compactRedraw {
            let added = additions(from: old.dropFirst(prefix).dropLast(suffix), to: changed)
            if !added.isEmpty { return added.joined(separator: "\n") }
        }
        if old.count == current.count {
            // If the same lines changed order, preserve that ordering.
            return changed.indices.compactMap { old[$0] == current[$0] ? nil : current[$0] }.joined(
                separator: "\n")
        }
        return changed.joined(separator: "\n")
    }
}

extension Feedback {
    package var label: String {
        switch self {
        case .continuous: "持续输出"
        case .events: "仅命中时提醒"
        case .interval(let seconds): "每 \(seconds) 秒"
        }
    }
}
