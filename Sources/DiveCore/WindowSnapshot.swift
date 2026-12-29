import Foundation

package enum Feedback: Equatable, Sendable {
    case continuous
    case interval(Int)
    case events
}

package struct Mission: Equatable, Sendable {
    package let instruction: String
    package let feedback: Feedback
    let idleSeconds: Int?
    static func requestsEveryChange(_ instruction: String) -> Bool {
        instruction.contains(/每次变化|每个变化|所有变化|任何变化|每次都|每次更新|逐条|(?i:\bevery (?:change|update)\b)/)
    }
    var requiresPresentSignal: Bool {
        instruction.contains(
            /(?:仅|只)(?:关注|关心|看|报告|提醒|通知|当|在|汇报|显示)[^，。！？,;；\n]{0,16}(?:(?:当前|现在|目前|最新)(?:的)?(?:错误|异常|故障|告警|状态|报错)|仍然?存在|持续存在|一直存在|还在持续)|(?i:\bonly\b.{0,60}\b(?:still (?:present|active|visible)|currently (?:active|visible)|persistent)\b)/
        )
    }
    // A current reading and a still-present alert are different constraints. Naming the
    // current scope should not erase short-lived alerts requested elsewhere in the goal.
    var allowsRetrospective: Bool {
        !requiresPresentSignal && !requiresExactFormat && !tracksVisualDetails
            && !instruction.contains(/(?:仅|只)(?:关注|看|要|报告|报|显示|告诉我|给我|汇报)(?:当前|现在|目前|最新)/)
    }
    var itemized: Bool {
        feedback == .continuous && !requiresExactFormat && !tracksVisualDetails
            && instruction.contains(/分别|逐项|逐条|逐个|每(?:个|项|条|行)|(?i:\b(?:each|individually|one by one)\b)/)
    }
    var hasNumericConstraint: Bool {
        instruction.contains(/[\p{Nd}%％<>≤≥]|高于|低于|大于|小于|超过|达到/)
    }
    var requiresExactFormat: Bool {
        instruction.contains(/格式|仅输出|只(?:返回|给|答|输出|回复)|原样|逐字|(?i:\b(?:format|verbatim|only|json)\b)/)
    }
    var tracksVisualDetails: Bool {
        instruction.contains(
            /画面|看图|读图|图标|图表|图形|图像|截图|图片|布局|动画|动效|位置|移动|闪烁|光标|像素|颜色|轨迹|指示灯|(?i:\b(?:icon|motion|animation|blink|color|pixel|cursor|position|visual|image|screenshot|chart|diagram|layout)\b)/
        )
    }
    var requestsSimpleInactivity: Bool {
        guard idleSeconds != nil else { return false }
        return instruction.filter { !$0.isWhitespace }.wholeMatch(
            of:
                /(?:如果|若|只在|仅在)?(?:当前|整个)?(?:窗口|页面|画面|内容)?(?:连续|持续|超过)?(?:[0-9]{1,4}|[一二两三四五六七八九十]+)(?:秒钟?|分钟)(?:内|都|一直|仍然|仍)?(?:没有|没|无|未)(?:新)?(?:变化|更新)(?:时|后|就|请|，|,|再|才)*(?:提醒|告诉|通知)(?:我|一下|一次)*[。！!]?/
        ) != nil
    }
    package init(_ instruction: String, feedback: Feedback) {
        self.instruction = instruction
        self.feedback = feedback
        let compact = instruction.filter { !$0.isWhitespace }
        if let match = compact.firstMatch(
            of:
                /([0-9]{1,4}|[一二两三四五六七八九十]+)(秒钟?|分钟)(?:内|都|一直|仍然|仍)?(?:状态)?(?:没有|没|无|未)(?:新)?(?:变化|进展|更新).{0,8}(?:提醒|通知|告诉)/
        ) {
            idleSeconds = Feedback.seconds(String(match.1), unit: String(match.2))
        } else {
            idleSeconds = nil
        }
    }
}

/// Compare AX fields without treating a changing age or selection as progress.
struct AXComparison {
    let skipClock: Bool
    private let skipBadges: Bool

    init(_ instruction: String, continuous: Bool = false) {
        let everyChange = Mission.requestsEveryChange(instruction)
        skipClock =
            !everyChange
            && !instruction.contains(
                /计时|倒数|耗时|时长|多久|钟表|时间|超时|几分钟前|几秒前|(?i:\b(?:timer|clock|elapsed|duration|timestamp)\b)/)
        skipBadges =
            continuous && !everyChange
            && !instruction.contains(
                /已读|未读|选中|选择|焦点|标记|阅读状态|(?i:\b(?:read|unread|selected|selection|focus)\b)/)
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

    package let source: String
    package let images: [Data]
    package var jpeg: Data? { images.first }
    package let localStatus: String?
    package let coverage: String
    package let hasTextEvidence: Bool
    package let recurringMotion: Bool
    package let windowIDs: [UInt32]
    package let listRows: [String]
    private static func structured(_ source: String) -> Bool {
        source == "AX" || source == "AX + 画面" || source == "AX + OCR"
    }

    // Mixed material can contain literal role names supplied by OCR. Keep those labels verbatim.
    var hasAXLabels: Bool { source == "AX" || source == "AX + 画面" }
    var includesAX: Bool { Self.structured(source) }

    // Keep the list at the start of a split view when the adjacent document is long.
    // Plain logs keep their most recent tail. Avoid joining fragments into a fabricated row.
    private static func excerpt(_ text: String, source: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let marker = "\n【中间文字省略】\n"
        let head = text.prefix(limit / 3)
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
        listRows: [String] = []
    ) {
        self.text = Self.excerpt(text, source: source, limit: 16_000)
        self.source = source
        self.images = [jpeg].compactMap { $0 } + extraImages
        // Scope labels can accompany a screenshot even when no source supplied actual text.
        self.hasTextEvidence = hasTextEvidence ?? (images.isEmpty && !text.isEmpty)
        self.recurringMotion = recurringMotion
        self.windowIDs = windowIDs
        self.listRows = listRows
        self.localStatus = localStatus
        self.coverage = coverage
        capturedAt = time
    }

    func sameScope(as previous: WindowSnapshot) -> Bool {
        windowIDs == previous.windowIDs && source == previous.source && localStatus == previous.localStatus
            && coverage == previous.coverage && hasTextEvidence == previous.hasTextEvidence
            && images.count == previous.images.count
    }

    /// Ignore changing age labels, not arbitrary numbers in user content or numbered log lines.
    package func updatesOnlyClocks(from previous: WindowSnapshot, instruction: String) -> Bool {
        updatesOnlyPresentation(from: previous, filter: AXComparison(instruction))
    }

    func updatesOnlyPresentation(from previous: WindowSnapshot, filter: AXComparison) -> Bool {
        guard includesAX, sameScope(as: previous), images == previous.images, text != previous.text
        else { return false }
        return sameAXContent(as: previous, filter: filter)
    }

    private func sameAXContent(as previous: WindowSnapshot, filter: AXComparison) -> Bool {
        if text == previous.text { return true }
        let old = previous.text.components(separatedBy: "\n")
        let new = text.components(separatedBy: "\n")
        guard old.count == new.count else { return false }
        return zip(old, new).allSatisfy { $0 == $1 || filter.fields($0) == filter.fields($1) }
    }

    func canSeparateText(for mission: Mission) -> Bool {
        mission.feedback == .continuous && hasAXLabels && hasTextEvidence && windowIDs.count <= 1
            && localStatus == nil && images.count == 1 && !mission.tracksVisualDetails
            && AXComparison(mission.instruction, continuous: true).skipClock
    }

    func canMergeVisualChanges(from previous: WindowSnapshot, for mission: Mission) -> Bool {
        sameScope(as: previous) && canSeparateText(for: mission)
            && sameAXContent(as: previous, filter: AXComparison(mission.instruction, continuous: true))
    }

    func comparisonLines(from previousText: String, for mission: Mission) -> (before: [String], after: [String]) {
        let before = previousText.components(separatedBy: "\n")
        let after = text.components(separatedBy: "\n")
        guard mission.feedback == .continuous, hasAXLabels else { return (before, after) }
        let filter = AXComparison(mission.instruction, continuous: true)
        func normalized(_ rows: [String]) -> [String] {
            rows.map { filter.fields($0).joined() }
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
    package static func suggested(_ instruction: String) -> Feedback {
        detected(in: instruction) ?? .continuous
    }

    package static func detected(in instruction: String) -> Feedback? {
        let compact = instruction.lowercased().filter { !$0.isWhitespace }
        if compact.contains(
            /(?:才(?:通知|提醒|告诉|汇报)|仅(?:当|在|通知)|只(?:报告|汇报|提醒|通知)|只在.{1,30}(?:提醒|通知|告诉)|只(?:答|回答|通知|提示)(?:一|1)次|(?:有新|出现|发现|遇到).{0,15}就(?:告诉|把|提示|提醒|通知|回答|解释|作答))/
        ) {
            return .events
        }
        // Only an explicit reporting request changes delivery. A sampling hint is not a timer.
        if let parts = compact.firstMatch(
            of:
                /(?:每隔?|every)([0-9]{1,4}|[一二两三四五六七八九十]+)(秒钟?|分钟|min|s)(?:给我|主动|发一次|进行一次|向我|做一次)?(?:汇报|总结|报告|通知|摘要|推送|反馈|状态|report|summarize)/
        ) {
            if let interval = seconds(String(parts.1), unit: String(parts.2)) { return .interval(interval) }
        }
        return nil
    }

    fileprivate static func seconds(_ token: String, unit: String) -> Int? {
        let chinese = NumberFormatter()
        chinese.locale = Locale(identifier: "zh_CN")
        chinese.numberStyle = .spellOut
        guard
            let count = Int(token)
                ?? chinese.number(from: token.replacingOccurrences(of: "两", with: "二"))?.intValue
        else { return nil }
        let result = count * (["分钟", "min"].contains(unit) ? 60 : 1)
        return (1...3600).contains(result) ? result : nil
    }

    package var label: String {
        switch self {
        case .continuous: "持续输出"
        case .events: "仅命中时提醒"
        case .interval(let seconds): "每 \(seconds) 秒"
        }
    }
}
