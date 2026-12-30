import Foundation

package struct Analysis: Sendable {
    package let id = UUID()
    package let mission: Mission
    package let observation: WindowSnapshot
    package let textRecovery: Bool
    package let pastSignal: Bool
    /// Selects the dedicated retrospective prompt at dispatch.
    package let retrospective: Bool
    /// Manual continuous observation reports the captured sample, even with an ordinary prompt.
    /// A reminder about inactivity and a transient alert have their own validity checks.
    package var reportsSample: Bool { mission.manualContinuous && !pastSignal && quietSeconds == nil }
    var acceptsNewerFrames: Bool { reportsSample || retrospective }
    static let retrospectiveLabel = "取样回顾 · "
    package let changes: String
    let appended: Bool
    let repetition: WindowSnapshot.Repetition?
    package let revision: Int
    fileprivate let catchingUp: Bool
    package let recent: [String]
    package var reported: String? {
        if inspectingDetails { return detailSubjects.joined(separator: "\n") }
        guard reportsSample, !initial, followUp == nil, !recent.isEmpty,
            mission.listOverview || !mission.requestsEveryChange,
            !visualChangeOnly || mission.listOverview || (observation.hasAXLabels && !mission.tracksVisualDetails)
        else { return nil }
        return recent.joined(separator: "\n")
    }
    let followUp: String?
    let earlierFeedback: [String]
    package var followUpHistory: String? {
        guard followUp != nil else { return nil }
        let entries = earlierFeedback + recent
        return entries.isEmpty ? nil : entries.joined(separator: "\n")
    }
    package let transientSignals: [String]
    let oscillation: ReadingRun?
    let intermediateReadings: [(earlier: String, restored: String?)]
    let interimVisibility: (line: String, visible: Bool)?
    let lastShown: String?
    let visibleFacts: [String]
    let titleAlreadyReported: Bool
    let quietSeconds: Int?
    let previousText: String
    let referenceImage: Data?
    package let reportedEvents: [String]
    fileprivate let knownEvents: [String]
    fileprivate let unkeyedReply: String?
    package let initial: Bool
    let retryingOverview: Bool
    let detailSubjects: [String]
    var inspectingDetails: Bool { !detailSubjects.isEmpty }
    var hasEventHistory: Bool { !reportedEvents.isEmpty || unkeyedReply != nil }

    private static func compact(_ value: String) -> String {
        value.filter { !$0.isWhitespace }.replacingOccurrences(of: "：", with: ":")
            .replacingOccurrences(of: "？", with: "?")
            .replacing(/[。.]+$/, with: "")
    }

    /// Only normalize separators after a label. Times and ratios are part of the event identity.
    fileprivate static func eventKey(_ key: String) -> String {
        compact(key).replacing(/([^0-9]):/, with: { String($0.1) })
    }

    /// A model may continue a numbered series on an unrelated append. Require a new number
    /// only for the same label pattern that was actually visible in the previous text.
    private func inventedNumber(_ key: String) -> Bool {
        guard appended, observation.hasTextEvidence, observation.images.isEmpty, transientSignals.isEmpty,
            !reportedEvents.isEmpty, !changes.contains(where: \.isNumber)
        else { return false }
        let number = /\d+/
        let value = Self.eventKey(key)
        guard value.contains(number), value.contains(where: \.isLetter) else { return false }
        let shape = value.replacing(number, with: "#")
        let prior = Self.eventKey(previousText)
        return reportedEvents.contains {
            let seen = Self.eventKey($0)
            return seen != value && seen.replacing(number, with: "#") == shape && prior.contains(seen)
        }
    }

    package func withheldEventReason(_ reply: String) -> String {
        let key = String(reply.dropFirst(7).prefix(while: { !$0.isNewline }))
        return inventedNumber(key) ? "新增文字没有出现该事件编号，本轮不显示" : "相同事件已提醒，本轮不重复显示"
    }

    private func isRepeat(_ text: String, key: String?) -> Bool {
        let compact = Self.compact
        guard let key else {
            guard let lastShown else { return false }
            let body = compact(text)
            let last = compact(lastShown)
            if body == last { return true }
            // Compare multi-line results with short, optional line labels on either side.
            let lines = text.split(whereSeparator: \.isNewline).map { compact(String($0)) }
            let previous = lastShown.split(whereSeparator: \.isNewline).map { compact(String($0)) }
            func hasLabel(_ a: String, _ b: String) -> Bool {
                guard !b.isEmpty, a.hasSuffix(":" + b) else { return false }
                let label = a.dropLast(b.count + 1)
                return !label.isEmpty && label.count <= 12 && !label.contains(where: \.isNumber)
            }
            if lines.count > 1, lines.count == previous.count,
                zip(lines, previous).allSatisfy({ a, b in a == b || hasLabel(a, b) || hasLabel(b, a) })
            {
                return true
            }
            guard !last.isEmpty, body.hasSuffix(last), let prior = reportedEvents.last else { return false }
            let heading = body.dropLast(last.count).trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            return !heading.isEmpty && compact(prior).hasPrefix(heading)
        }
        return knownEvents.contains(Self.eventKey(key))
    }

    static func claimBody(_ reply: String) -> String {
        reply.trimmingCharacters(in: .whitespacesAndNewlines).replacing(/^@(?:check|检查)(?:\s+|$)/, with: "")
    }

    package func copiedPastSignal(_ reply: String) -> Bool {
        Self.claimBody(reply) == observation.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    package func repeatsFeedback(_ reply: String) -> Bool {
        guard mission.feedback == .continuous, !initial else { return false }
        let text = Self.claimBody(reply)
        if inspectingDetails {
            let key = Self.compact(text)
            if detailSubjects.contains(where: { Self.compact($0) == key }) { return true }
        }
        if case .appended(let line) = repetition,
            Self.factKey(line, ax: observation.hasAXLabels).replacing(/[。.]+$/, with: "")
                == Self.factKey(text).replacing(/[。.]+$/, with: "")
        {
            return false
        }
        if repeatsVisibleFacts(text) { return true }
        guard let lastShown else { return false }
        let prior =
            lastShown.hasPrefix(Self.retrospectiveLabel)
            ? String(lastShown.dropFirst(Self.retrospectiveLabel.count)) : lastShown
        if visualChangeOnly || retrospective || prior != lastShown {
            return Self.compact(text) == Self.compact(prior)
        }
        // Two identical descriptions can correspond to separate, freshly observed transitions.
        if text != prior {
            guard !mission.requiresExactFormat,
                text.replacing(/[。.]+$/, with: "") == prior.replacing(/[。.]+$/, with: "")
            else { return false }
        }
        return !matchesNewReading(text)
    }

    func parsedReply(_ reply: String) -> (text: String, key: String?)? {
        var text =
            mission.feedback == .events
            ? reply.trimmingCharacters(in: .whitespacesAndNewlines) : Self.claimBody(reply)
        guard !text.isEmpty else { return nil }
        if pastSignal {
            guard copiedPastSignal(reply) else { return nil }
            text = "此前取样曾显示「\(text)」。当前状态未知。"
        }
        if mission.feedback == .continuous {
            guard !text.hasPrefix("@"), !["无变化", "无变化。"].contains(text), !repeatsFeedback(text)
            else { return nil }
        }
        if mission.feedback == .events {
            // Keep a result split by a misplaced event marker, but omit a separate preamble.
            var leading = ""
            if let header = text.split(whereSeparator: \.isNewline).first(where: {
                $0.hasPrefix("@event ") || $0 == "@silent"
            }) {
                guard header != "@silent" else { return nil }
                let prefix = text[..<header.startIndex]
                let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, !prefix.hasSuffix("\n\n"), trimmed != mission.instruction {
                    leading = trimmed + "\n"
                }
                text = String(text[header.startIndex...])
            }
            guard text.wholeMatch(of: /@[a-zA-Z]+/) == nil else { return nil }
            if text.hasPrefix("@event ") {
                guard let end = text.firstIndex(where: \.isNewline) else { return nil }
                let key = String(text[..<end].dropFirst(7).prefix(120)).trimmingCharacters(in: .whitespaces)
                text = String(text[text.index(after: end)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty, !key.isEmpty else { return nil }
                text = leading + text
                guard !isRepeat(text, key: key), !inventedNumber(key) else { return nil }
                // Keep a missing reference only when it can be quoted verbatim from new evidence.
                if appended, text != unkeyedReply, let number = key.firstMatch(of: /[0-9]+/)?.output,
                    !text.contains(number), changes.contains(key)
                {
                    text = key + "\n" + text
                }
                return (text, key)
            }
            if isRepeat(text, key: nil) { return nil }
        }
        return (text, nil)
    }

    package func proposal(_ reply: String) -> (text: String, needsReview: Bool)? {
        guard let parsed = parsedReply(reply) else { return nil }
        if mission.feedback == .events {
            if parsed.key != nil && parsed.text == unkeyedReply { return nil }
            // Later event bodies remain guarded even if the planner omitted the event header.
            return (
                parsed.text,
                !initial || !transientSignals.isEmpty || parsed.key != nil || Self.needsCheck(parsed.text)
            )
        }
        // With the same list, edits elsewhere do not prove a new list event.
        let checkDifference =
            mission.listOverview && referenceImage != nil && reported != nil
            && !mission.attention.contains(.clock)
        return (
            parsed.text,
            checkDifference || !transientSignals.isEmpty || oscillation != nil || Self.needsCheck(reply)
        )
    }

    func reviewCandidate(_ reply: String) -> String? {
        guard let proposal = proposal(reply), proposal.needsReview else { return nil }
        return proposal.text
    }

    package static func assertsCause(_ text: String) -> Bool {
        text.split(whereSeparator: { $0.isNewline || "，,。；;".contains($0) }).contains { clause in
            clause.contains(
                /(?:原|根)因(?:是|为|在于|[:：])|因为|由于|导致|造成|(?i:\b(?:because|caused by|due to|resulted from)\b)/)
                && !clause.contains(/可能|或许|疑似|推测|猜测|不确定|无法确认|是否|(?i:\b(?:may|might|could|possibly)\b)/)
        }
    }

    package static func needsIndependentCheck(_ text: String) -> Bool {
        if assertsCause(text)
            || text.contains(
                /请(?:你|您)?(?:立即|立刻|尽快|及时|马上)?(?:帮忙|人工)?(?:确认|介入|处理|核实|检查|排查|查看)|建议.{0,12}(?:介入|处理|核实|确认|检查|排查)|(?:^|[，。；：！\s])(?:需要|需)(?:用户|人工|你|您)?(?:介入|处理|确认)/
            )
        {
            return true
        }
        var pairs = Set<String>()
        for pair in ReadingChange.reportedPairs(in: text) {
            if pair.from == pair.to || !pairs.insert("\(pair.from)→\(pair.to)").inserted { return true }
        }
        return false
    }

    // Supplement a missing marker without escalating ordinary progress or negated results.
    package static func needsCheck(_ text: String) -> Bool {
        if text.contains(/^\s*@(?:check|检查)(?:\s|$)/) { return true }
        return declaresCompletion(text) || needsIndependentCheck(text) || declaresProblem(text)
    }

    package static func declaresProblem(_ text: String) -> Bool {
        affirmative(text).contains(
            /失败|(?:被|已|发现|存在|(?:^|[^否没无])有)阻塞|(?:^|[^不无])(?:需要|需)(?:你|您|用户|人工)(?:处理|介入|确认)|(?i:\b(?:failed|blocked)\b)/
        )
    }

    package static func declaresCompletion(_ text: String) -> Bool {
        affirmative(text)
            .replacing(/(?:已(?:经)?|全部)?完成了?\s*[0-9]{1,2}(?:\.[0-9]+)?\s*[%％]/, with: "")
            .contains(
                /已(?:经)?完成|已结束|全部完成|已通关|完成了|(?:转为|变为|改为)\s*[「“"]?完成|任务完成(?=[。！,，.! ]|$)|(?i:\b(?:completed|finished|done)\b)/
            )
    }

    static func alert(_ text: String) -> Bool {
        text.contains(
            /失败|报错|错误|阻塞|受阻|断开|中断|待确认|等待确认|需(?:要)?(?:人工|用户|你|您)|(?i:\b(?:error|failed|blocked|disconnected|timeout)\b)/
        )
            && !text.contains(
                /(?:没有|未发现|未见|不再|未发生|无)(?:任何|新的?)?(?:失败|报错|错误|阻塞|受阻|断开|中断|需要|等待确认)|(?i:\b(?:no|not|without)\s+(?:errors?|failed|blocked|disconnected|timeout)\b)/
            )
    }

    static func affirmative(_ text: String) -> String {
        // Keep negation local to a status phrase. A different task after a comma may really have failed.
        text.replacing(/(?:未发现|未见|暂无|没有)(?:任何)?(?:需要|需)(?:你|您|用户|人工)(?:处理|介入|确认)/, with: "").replacing(
            #/
            (?:(?:信息不足以|无法)(?:确认|判断)其?是否|尚未|并未|未见|没有|暂无|未|无法|不能|无|(?:^|[^0-9])(?:0|零)\s*(?:项|条|个))\s*
            (?:据此)?(?:出现|发现|确认|判断|判定|证明|看到|观察到|证实|显示)?(?:任何|新(?:发现|增的?|的)?)?
            (?:(?:明确(?:标记)?|可见)的?)?
            (?:(?:需要|需|等待)(?:我|您|你|用户|人工)?(?:处理|介入|关注)的?)?
            (?:明确的?)?(?:任务|构建|编译)?(?:是否)?(?:已(?:经)?|被)?
            (?:完成了?|结束|失败|阻塞|受阻|报错|异常|等待(?:用户)?(?:确认|处理|输入|批准)|卡住)
            (?:\s*(?:、|或|和|及|与|/)\s*(?:(?:明确|可见)的?)?(?:已|被)?(?:完成|失败|阻塞|受阻|报错|异常|等待确认|卡住))*
            |(?:无法|不能|未能|不足以)(?:据此)?(?:推断|断定|认定|判定|确认|判断)
            (?:(?!已|但|却|而|不过|另外|其实|随后)[\p{L}\p{N}_-]){0,16}(?:已(?:经)?(?:全部)?(?:完成|结束|通关)|完成了)
            |(?:没有|未见|无法|不能)[^，。；、,;!？?\n]{0,14}?(?:转为|变为|改为)\s*[「“"]?完成
            |是否[^，。；、,;!？?\n]{0,14}?(?:已(?:经)?(?:全部)?完成|已结束|已通关)
            |(?i:\b(?:not|no)\s+(?:yet\s+)?(?:completed|finished|done|failed|blocked)\b)
            /#,
            with: "")
    }
}

package struct Message: Sendable, Identifiable {
    package let id: UUID
    package let text: String
    package let at: TimeInterval
    package let capturedAt: TimeInterval
    package let review: Review?
    package let reasoningTokens: Int?
    package var separateSampleLabel = false
}

/// Main-actor owned in the app. Time is monotonic and supplied by the caller.
package struct Session {
    package enum Status: Equatable {
        case stopped, waiting, analyzing, observing, unchanged, paused
        case unreadable(String)
        case offline(String)
    }

    package private(set) var status = Status.stopped
    package private(set) var messages: [Message] = []
    private var confirmedText = ""
    private var confirmedImage: Data?
    private enum Refresh { case presentation, recognition }
    private var refresh: Refresh?
    private var publishedRevision: Int?
    private var pendingDetails: [String] = []
    private var idleReported = false
    package private(set) var lastCheck: TimeInterval?
    package private(set) var partial = ""
    private var reportedEvents: [String] = []
    private var knownEvents: [String] = []
    private typealias Recall = (id: UUID, at: TimeInterval, text: String)
    private var milestones = [Recall]()
    private var checkpoints = [Recall]()
    private var followUp: String?
    private var unkeyedReply: String?
    private var lastChange: TimeInterval = 0
    private var dirtySince: TimeInterval?
    private var textEdits: (first: TimeInterval, last: TimeInterval, deadline: TimeInterval)?
    private var readings = ReadingHistory()
    private var interimVisibility: (line: String, visible: Bool)?
    private var motion: (last: TimeInterval, wait: TimeInterval, pending: Bool)?
    private var visualBacklog = false
    private enum Recovery { case readText, checkImage }
    private var recovery: Recovery?
    private var visualMisses = 0
    // Count empty image-only checks separately. A successful silent reply should
    // slow another animation check without causing the next text to lose its image.
    private var imageOnlyChecks = 0
    private var textMisses = 0
    private var scopeStart = 0
    private var currentRequest: UUID?
    package private(set) var mission: Mission?
    private var latest: WindowSnapshot?
    private var publishedBeforeWait: WindowSnapshot?
    private var changes = ""
    private var pendingSignals = [(revision: Int, line: String, at: TimeInterval)]()
    private var urgentUpdate = false
    private var retryPastSignal: (revision: Int, line: String)?
    private var onlyNewLines = true
    package private(set) var revision = 0
    private var analyzed = 0
    private var catchUp = false
    private var retryAt: TimeInterval?
    private var retryDelay: TimeInterval = 5
    private var nextDeadline: TimeInterval = 0
    package private(set) var hasNewerObservation = false
    private var inFlight: UUID?
    package var pendingLatest: Bool {
        mission?.manualContinuous == true && inFlight == nil
            && (!pendingDetails.isEmpty || (revision > analyzed && catchUp))
    }

    package init() {}

    package func isCurrent(_ job: Analysis) -> Bool {
        guard currentRequest == job.id, latest?.localStatus == nil else { return false }
        if job.acceptsNewerFrames { return job.revision >= scopeStart }
        if job.pastSignal {
            return pendingSignals.contains { $0.revision == job.revision && $0.line == job.observation.text }
        }
        return revision == job.revision || (job.textRecovery && changedRows?.isEmpty == true)
    }

    package func requiresHistoricalLabel(_ job: Analysis) -> Bool {
        guard hasNewerObservation else { return false }
        return job.reportsSample
            || (job.retrospective && (job.observation.displayedAt != nil || changedRows?.isEmpty != true))
    }

    package func requiresLiveEvidence(_ job: Analysis, for claim: String) -> Bool {
        guard !job.reportsSample, !job.pastSignal, hasNewerObservation,
            !isCurrent(job) || requiresHistoricalLabel(job)
        else {
            return false
        }
        return Analysis.declaresCompletion(claim) || Analysis.needsIndependentCheck(claim)
            || Analysis.declaresProblem(claim) || Analysis.alert(claim)
    }

    package func expiryReason(for job: Analysis) -> String {
        guard let latest, job.observation.windowIDs == latest.windowIDs else { return "读取的窗口已变化" }
        if job.pastSignal { return "此前提示的取样记录不再可用" }
        if job.retrospective { return job.revision < scopeStart ? "取样范围已变化" : "此结论需要用最新取样确认" }
        if job.textRecovery { return "重新核对时，文字或读取范围又有变化" }
        if !latest.sameScope(as: job.observation) { return "读取来源或可见范围已变化" }
        if latest.canMergeVisualChanges(from: job.observation, for: job.mission) {
            return "图片有更新，前后可读文字一致"
        }
        if latest.text != job.observation.text { return "判断期间文字已更新" }
        return latest.images != job.observation.images ? "判断期间图片已更新" : "判断期间取样内容曾变化"
    }

    // Track intermediate edits too. A row that disappeared and returned is not continuous evidence.
    private var changedRows: Set<String>?
    // Only keys derived from published, uniquely matched statements. Retire them on the first edit.
    private var visibleFacts = [String]()
    private var titleCopies = [Int: String]()
    private var titleAlreadyReported = false

    private mutating func absorbedTitleCopy(
        from before: WindowSnapshot, to after: WindowSnapshot, for mission: Mission
    ) -> Bool {
        let expected = titleCopies
        titleCopies.removeAll()
        titleAlreadyReported = false
        guard !expected.isEmpty, currentRequest == nil, analyzed == revision, after.sameScope(as: before)
        else { return false }
        let (old, new) = after.comparisonLines(from: before.text, for: mission)
        guard old.count == new.count else { return false }
        let edits = Analysis.titleEdits(from: old, to: new)
        guard !edits.isEmpty else { return false }
        let echoes = edits.filter { expected[$0] == new[$0] }
        guard echoes.count == edits.count else {
            titleAlreadyReported = !echoes.isEmpty
            return false
        }
        titleCopies = expected.filter { new[$0.key] != $0.value }
        return true
    }

    package func directFacts(in answer: String, for job: Analysis) -> String? {
        if job.reportsSample {
            return isCurrent(job) ? job.directFacts(in: answer, excluding: []) : nil
        }
        guard job.id == currentRequest, let changedRows, latest?.localStatus == nil else { return nil }
        return job.directFacts(in: answer, excluding: changedRows)
    }

    package func preservesEdit(_ reply: String, for job: Analysis) -> Bool {
        guard currentRequest == job.id, latest?.localStatus == nil, let changedRows else { return false }
        return job.describesStableEdit(reply, changed: changedRows)
    }

    private mutating func trackEdits(from before: WindowSnapshot, to after: WindowSnapshot, for mission: Mission) {
        guard changedRows != nil || !visibleFacts.isEmpty else { return }
        guard before.text != after.text else { return }
        let (old, new) = after.comparisonLines(from: before.text, for: mission)
        guard old != new else { return }
        let prefix = zip(old, new).prefix(while: ==).count
        let extra = abs(old.count - new.count)
        let (shorter, longer) = old.count < new.count ? (old, new) : (new, old)
        // A single block of AX rows may have been inserted or removed. Only align an
        // unchanged tail in one row list. A heading, reorder or field edit breaks alignment.
        let aligned =
            extra > 0 && after.hasAXLabels
            && longer[prefix..<(prefix + extra)].allSatisfy { $0.hasPrefix("Row ") }
            && (prefix == shorter.count || shorter[prefix].hasPrefix("Row "))
            && shorter[prefix...].elementsEqual(longer[(prefix + extra)...])
        let end = aligned ? prefix + extra : longer.count
        for i in prefix..<end {
            let paired = !aligned && shorter.indices.contains(i)
            if paired && shorter[i] == longer[i] { continue }
            for row in paired ? [longer[i], shorter[i]] : [longer[i]] {
                guard !row.hasPrefix("【"), !row.hasPrefix("Heading "), row.utf8.count <= 512,
                    (changedRows?.count ?? 0) < 128
                else {
                    changedRows = nil
                    visibleFacts.removeAll()
                    return
                }
                let key = Analysis.factKey(row, ax: after.hasAXLabels)
                changedRows?.insert(key)
                visibleFacts.removeAll { $0 == key }
            }
        }
    }

    package mutating func start(_ mission: Mission, at now: TimeInterval) {
        reset(.waiting)
        self.mission = mission
        nextDeadline = now
    }

    /// Keep only committed conversation when the user redirects the same observation.
    package mutating func revise(_ mission: Mission, at now: TimeInterval, visibilityChanged: Bool = false) {
        let previous = self.mission?.instruction
        var published: WindowSnapshot?
        if visibilityChanged, self.mission == mission, mission.feedback == .continuous {
            if let latest, latest.localStatus == nil, latest.images.isEmpty, analyzed == revision,
                let last = messages.last, last.capturedAt >= lastChange
            {
                published = latest
            } else {
                published = publishedBeforeWait
            }
        }
        reset(.waiting, keepHistory: true)
        publishedBeforeWait = published
        if let previous, mission.feedback != .events, mission.instruction.hasPrefix(previous + "\n") {
            followUp = String(mission.instruction.dropFirst(previous.count + 1))
        }
        self.mission = mission
        nextDeadline = now
    }

    private mutating func reset(_ newStatus: Status, keepHistory: Bool = false) {
        let previous = self
        self = Session()
        // Keep the network slot occupied until the cancelled transport returns.
        inFlight = previous.inFlight
        status = newStatus
        if keepHistory {
            mission = previous.mission
            messages = previous.messages
            reportedEvents = previous.reportedEvents
            knownEvents = previous.knownEvents
            milestones = previous.milestones
            checkpoints = previous.checkpoints
            unkeyedReply = previous.unkeyedReply
        }
    }

    package mutating func pause() { reset(.paused, keepHistory: true) }
    package mutating func stop() { reset(.stopped) }
    package mutating func unavailable(_ reason: String) { reset(.unreadable(reason)) }

    /// An age or read receipt changing around an old warning does not create a new incident.
    private static let signalFilter = AXComparison(continuous: true)

    private func signalLine(_ line: String, ax: Bool) -> String {
        ax ? Self.signalFilter.fields(line).joined() : line
    }

    private func signalLines(in text: String, ax: Bool) -> Set<String> {
        Set(text.split(separator: "\n").map { signalLine(String($0), ax: ax) })
    }

    private func transientSignals(in current: WindowSnapshot) -> [String] {
        guard current.localStatus == nil, !pendingSignals.isEmpty, mission?.requiresPresentSignal != true else {
            return []
        }
        let candidates = pendingSignals.filter { $0.revision > analyzed && $0.revision < revision }
        guard !candidates.isEmpty else { return [] }
        let visible = signalLines(in: confirmedText + "\n" + current.text, ax: current.hasAXLabels)
        return candidates.compactMap { visible.contains($0.line) ? nil : $0.line }
    }

    /// Preserve short, newly visible alerts even if the next redraw replaces the entire page.
    private mutating func rememberSignals(_ delta: String, _ before: WindowSnapshot, _ after: WindowSnapshot) {
        guard before.localStatus == nil, after.localStatus == nil, before.source == after.source,
            before.hasTextEvidence, after.hasTextEvidence
        else {
            pendingSignals.removeAll()
            return
        }
        let rows = delta.split(separator: "\n").filter { $0.utf8.count <= 640 && Analysis.alert(String($0)) }
        let checkCompletion =
            !urgentUpdate && mission?.feedback == .continuous && !delta.isEmpty
            && Analysis.declaresCompletion(delta)
        guard checkCompletion || !rows.isEmpty else { return }
        let prior = signalLines(in: before.text, ax: before.hasAXLabels)
        let visible = signalLines(in: after.text, ax: after.hasAXLabels)
        if checkCompletion {
            // A deletion, a reordered row or a changing age can all echo old completion
            // text in the diff. Only a newly visible statement may jump the queue.
            urgentUpdate = visible.subtracting(prior).contains(where: Analysis.declaresCompletion)
        }
        for row in rows {
            let key = signalLine(String(row), ax: after.hasAXLabels)
            guard visible.contains(key), !prior.contains(key), !pendingSignals.contains(where: { $0.line == key })
            else { continue }
            urgentUpdate = true
            pendingSignals.append((revision + 1, key, after.capturedAt))
            if pendingSignals.count > 4 { pendingSignals.removeFirst() }
        }
    }

    package mutating func observe(_ observation: WindowSnapshot) {
        guard status != .paused, let mission, observation.capturedAt >= (latest?.capturedAt ?? 0) else { return }
        if observation.localStatus != nil || (observation.hasTextEvidence && observation.displayedAt == nil)
            || observation.images.count != 1
            || observation.source != latest?.source
        {
            confirmedImage = nil
        }
        if let previous = latest {
            let sameScope = observation.sameScope(as: previous)
            let comparable =
                previous.windowIDs == observation.windowIDs && previous.source == observation.source
                && previous.hasTextEvidence && observation.hasTextEvidence && previous.localStatus == nil
                && observation.localStatus == nil
            if mission.listOverview, sameScope, previous.hasAXLabels,
                !comparable || previous.coverage != observation.coverage
            {
                visibleFacts.removeAll()
                changedRows = nil
            }
            if !sameScope {
                // A new window in the selected scope can itself be the requested event. Don't restart the mission.
                pendingDetails = []
                changedRows = nil
                visibleFacts.removeAll()
                if !comparable { confirmedText = "" }
                if !comparable || mission.feedback == .continuous { changes = "" }
                confirmedImage = nil
                pendingSignals.removeAll()
                urgentUpdate = false
                scopeStart = revision + 1
                textMisses = 0
                textEdits = nil
                visualMisses = 0
                partial = ""
            }
            let extraText =
                mission.manualContinuous && observation.deferredOCR && observation.hasTextEvidence
                && observation.displayedAt != nil && observation.displayedAt == previous.displayedAt
                && observation.coverage == previous.coverage && observation.text != previous.text
                && !observation.images.isEmpty && observation.images == previous.images
                && (analyzed < revision || publishedRevision == revision)
            if sameScope, motion?.pending != true,
                extraText || observation.isPresentationEdit(from: previous, for: mission)
            {
                refresh = extraText ? .recognition : .presentation
                latest = observation
                if analyzed == revision && inFlight == nil {
                    confirmedText = observation.text
                    if confirmedImage != nil { confirmedImage = observation.jpeg }
                }
                return
            }
            let visualOnly = observation.canMergeVisualChanges(from: previous, for: mission)
            if !visualOnly {
                imageOnlyChecks = 0
                recovery =
                    observation.displayedAt == nil && visualMisses > 0
                        && observation.canSeparateText(for: mission) ? .readText : nil
            }
            if visualOnly && observation.recurringMotion {
                // A slow animation may hold a frame across several polls. Learn only from recurring regions.
                let gap = observation.capturedAt - (motion?.last ?? observation.capturedAt)
                // A close pair of frames should not erase the longer pause between bursts.
                let recent = (motion?.wait ?? 0) * 0.9
                let wait = gap > 6 ? 1.2 : min(6, max(1.2, gap * 1.3, recent))
                motion = (observation.capturedAt, wait, true)
                latest = observation
                return
            }
            if !visualOnly || previous.images != observation.images { motion = nil }
            let settled = motion?.pending == true
            if let motion, settled, observation.capturedAt - motion.last < motion.wait {
                latest = observation
                return
            }
            self.motion?.pending = false
            if !settled, previous.text != observation.text,
                mission.feedback == .continuous || mission.feedback == .events,
                observation.updatesOnlyPresentation(from: previous, filter: AXComparison(for: mission))
            {
                latest = observation
                return
            }
            if settled || !sameScope || previous.text != observation.text || previous.images != observation.images
            {
                refresh = nil
                publishedBeforeWait = nil
                if absorbedTitleCopy(from: previous, to: observation, for: mission) {
                    latest = observation
                    confirmedText = observation.text
                    return
                }
                if sameScope { trackEdits(from: previous, to: observation, for: mission) }
                let delta =
                    sameScope || comparable
                    ? observation.difference(from: previous, compactRedraw: mission.feedback == .continuous) : ""
                if sameScope, mission.feedback == .continuous || mission.feedback == .events {
                    rememberSignals(delta, previous, observation)
                }
                let lineBoundary = previous.text.hasSuffix("\n") || delta.hasPrefix("\n")
                let append = lineBoundary && observation.text.hasPrefix(previous.text)
                onlyNewLines = sameScope && onlyNewLines && !delta.isEmpty && append
                if sameScope, mission.feedback == .continuous, !visualOnly, !append, !delta.isEmpty {
                    let now = observation.capturedAt
                    textEdits = (textEdits?.first ?? now, now, textEdits?.deadline ?? now + 2.5)
                }
                if !delta.isEmpty { changes += "\n" + delta }
                if changes.count > 8000 {
                    changes = "【部分早期变化已省略】\n" + changes.suffix(7800)
                }
                if !visualOnly {
                    readings.observe(
                        from: previous, to: observation, mission: mission,
                        sinceLastChange: observation.capturedAt - lastChange,
                        revision: revision + 1)
                }
                lastChange = observation.capturedAt
                idleReported = false
                visualBacklog =
                    visualOnly && !settled && (visualBacklog || (dirtySince == nil && currentRequest != nil))
                dirtySince = dirtySince ?? lastChange
                interimVisibility = nil
                if currentRequest != nil { hasNewerObservation = true }
                if mission.feedback != .continuous || observation.localStatus != nil { partial = "" }
                revision += 1
            }
        } else {
            revision += 1
            lastChange = observation.capturedAt
            if observation.localStatus == nil, let before = publishedBeforeWait {
                // Compare only after the original window is readable again. Never reuse its old timestamp.
                if observation.sameScope(as: before), observation.text == before.text {
                    publishedBeforeWait = observation
                    confirmedText = observation.text
                    analyzed = revision
                    status = .observing
                } else {
                    publishedBeforeWait = nil
                }
            }
        }
        latest = observation
    }

    package mutating func next(at now: TimeInterval, revisit: Bool = false, liveFrame: Bool = false) -> Analysis? {
        guard let mission, let latest else { return nil }
        guard inFlight == nil || currentRequest == inFlight else { return nil }
        if let retryAt {
            guard now >= retryAt else { return nil }
            catchUp = true
            self.retryAt = nil
        }
        // Don't immediately restart a slow visual request for every intermediate animation frame.
        // New text, missing coverage, user-directed visual tracking and actions bypass this delay.
        if !pendingLatest, recovery != .readText, visualBacklog, let dirtySince, analyzed > 0,
            pendingSignals.isEmpty,
            now
                < min(
                    max(lastChange, dirtySince, motion?.last ?? 0) + 1.2,
                    dirtySince + 4 * Double(max(1, visualMisses, imageOnlyChecks)))
        {
            return nil
        }
        // Only real rewrites count. New images must neither cancel nor prolong a text retry.
        if !pendingLatest, catchUp, let edits = textEdits, edits.last > edits.first,
            latest.hasTextEvidence, latest.localStatus == nil, !urgentUpdate, retryPastSignal == nil,
            now < min(edits.last + 0.7, edits.deadline),
            !mission.requestsEveryChange, !mission.tracksVisualDetails
        {
            return nil
        }
        if mission.feedback == .continuous, readings.current?.burst == true, let dirtySince, analyzed > 0,
            !catchUp,
            pendingSignals.isEmpty,
            now < min(lastChange + 0.45, dirtySince + 1.5)
        {
            return nil
        }
        if mission.feedback == .events, !liveFrame, let dirtySince, analyzed > 0,
            now < min(lastChange + 0.6, dirtySince + 2)
        {
            return nil
        }
        if case .interval(let seconds) = mission.feedback, !catchUp {
            if lastCheck == nil { nextDeadline = now }
            guard now >= nextDeadline else { return nil }
            let period = Double(max(seconds, 1))
            nextDeadline += (floor((now - nextDeadline) / period) + 1) * period
            lastCheck = now
        }
        guard inFlight == nil else { return nil }
        let catchingUp = catchUp && (status == .waiting || status == .observing)
        catchUp = false
        let idle =
            revision == analyzed && !idleReported && latest.localStatus == nil
            && mission.idleSeconds.map { now - lastChange >= Double($0) } == true
        guard revisit || revision != analyzed || idle || !pendingDetails.isEmpty || recovery == .checkImage else {
            if case .interval = mission.feedback { status = .unchanged }
            return nil
        }
        let signals = transientSignals(in: latest)
        let past = retryPastSignal.flatMap { selected in
            pendingSignals.first {
                $0.revision == selected.revision && $0.line == selected.line && signals.contains($0.line)
            }
        }
        retryPastSignal = nil
        let textRecovery = recovery == .readText && past == nil
        // A new list state or a real alert takes precedence over optional detail.
        var subjects = pendingDetails
        pendingDetails = []
        if !subjects.isEmpty, latest.text != confirmedText {
            let lines = latest.comparisonLines(from: confirmedText, for: mission)
            if lines.before.filter({ $0.hasPrefix("Row ") }) != lines.after.filter({ $0.hasPrefix("Row ") }) {
                subjects = []
            }
        }
        let details =
            !subjects.isEmpty && !idle && !textRecovery && past == nil && signals.isEmpty
            && latest.images.count == 1 && latest.localStatus == nil
        let input: WindowSnapshot
        if let past {
            input = WindowSnapshot(past.line, at: past.at, source: "此前取样", windowIDs: latest.windowIDs)
        } else if textRecovery {
            let rows = latest.comparisonLines(from: "", for: mission).after
            input = WindowSnapshot(
                rows.joined(separator: "\n"), at: latest.capturedAt, source: "AX",
                coverage: latest.coverage, windowIDs: latest.windowIDs)
        } else if !details, refresh == nil, latest.textOnlyChange, latest.hasTextEvidence, latest.hasAXLabels,
            mission.feedback == .continuous, !mission.tracksVisualDetails, analyzed >= scopeStart,
            analyzed > 0, revision == analyzed + 1, latest.text != confirmedText,
            latest.windowIDs.count == 1, signals.isEmpty, !catchingUp, !idle,
            latest.hasSameInputs(as: confirmedText)
        {
            // The full picture remains in latest. Only this request can rely on the changed label alone.
            input = WindowSnapshot(
                latest.text, at: latest.capturedAt, source: "AX", coverage: latest.coverage,
                windowIDs: latest.windowIDs, displayedAt: latest.displayedAt, textOnlyChange: true)
        } else {
            input = latest
        }
        if past == nil { recovery = nil }
        // Close the evidence interval before asking the model. Do not rebrand a late live answer.
        // A slow request may always finish in the quiet gap between two edits.
        // After a third miss, don't require another recent edit to bound the next report.
        let behind = textMisses >= 3 || (textMisses == 2 && lastChange + 1.5 > now)
        let rollingImage = visualMisses > 0 && input.displayedAt != nil && input.images.count == 1
        // Select the prompt independently of whether newer frames arrive during inference.
        let firstSnapshot = mission.manualContinuous && revision == 1 && analyzed == 0 && followUp == nil
        let retrospective =
            (firstSnapshot || rollingImage || (behind && input.images.isEmpty && input.hasTextEvidence))
            && mission.feedback == .continuous
            && !urgentUpdate && !idle && past == nil && signals.isEmpty
            && (!onlyNewLines || mission.manualContinuous)
            && (analyzed > 0 || followUp == nil) && input.localStatus == nil
            && input.windowIDs.count <= 1 && input.images.count <= 1
            && mission.allowsSnapshot(withImage: input.images.count == 1)
        // A bounded snapshot gets one turn. The next slot belongs to the live screen,
        // even if the snapshot was silent or could not support a conclusion.
        if rollingImage && retrospective { visualMisses = 0 }
        // An initial @silent acknowledges the sample, but gives the user no factual baseline.
        let needsOverview =
            milestones.isEmpty
            && ((rollingImage && retrospective)
                || (mission.listOverview && followUp == nil && !idle && past == nil && signals.isEmpty))
        let oscillation = readings.current.flatMap { $0.switches >= 4 && !$0.notified && !idle ? $0 : nil }
        let points =
            mission.feedback == .continuous && oscillation == nil && !idle && past == nil && signals.isEmpty
            ? readings.turns(since: confirmedText, in: input, mission: mission) : []
        let appended = past == nil && onlyNewLines && !changes.isEmpty
        let repetition =
            analyzed > 0 && analyzed >= scopeStart && !idle && !retrospective && !textRecovery
                && signals.isEmpty && oscillation == nil && points.isEmpty && interimVisibility == nil
            ? input.repetition(from: confirmedText, for: mission, appended: appended) : nil
        let recall =
            (followUp != nil && analyzed == 0)
            || (mission.manualContinuous && retrospective && analyzed > 0)
        let reference: Data?
        if mission.listOverview {
            // Redrawing a side panel can expose old details while the list itself stays unchanged.
            if let confirmedImage, !details, !needsOverview, !idle, !retrospective, past == nil, signals.isEmpty,
                input.hasAXLabels, input.hasTextEvidence, input.windowIDs.count == 1, input.images.count == 1,
                input.displayedAt != nil, input.jpeg != confirmedImage, analyzed >= scopeStart
            {
                let lines = input.comparisonLines(from: confirmedText, for: mission)
                let rows = lines.before.filter { $0.hasPrefix("Row ") }
                let sameList = !rows.isEmpty && rows == lines.after.filter { $0.hasPrefix("Row ") }
                reference = lines.before == lines.after || (sameList && !appended) ? confirmedImage : nil
            } else {
                reference = nil
            }
        } else {
            reference =
                confirmedImage == latest.jpeg || (latest.hasTextEvidence && latest.text != confirmedText)
                ? nil : confirmedImage
        }
        let request = Analysis(
            mission: mission, observation: input, textRecovery: textRecovery, pastSignal: past != nil,
            retrospective: retrospective, changes: past == nil ? changes : "",
            appended: appended, repetition: repetition,
            revision: past?.revision ?? revision, catchingUp: catchingUp,
            recent: messages.suffix(3).compactMap {
                switch $0.review {
                case nil, .screened, .clear, .supported: String($0.text.prefix(500))
                default: nil
                }
            },
            followUp: analyzed == 0 ? followUp : nil,
            earlierFeedback: recall
                ? (milestones + checkpoints).sorted { $0.at < $1.at }.compactMap { item in
                    guard !messages.suffix(3).contains(where: { $0.id == item.id }) else { return nil }
                    return item.text
                } : [],
            transientSignals: past.map { [$0.line] } ?? signals,
            oscillation: oscillation, intermediateReadings: points,
            interimVisibility: !idle && past == nil && signals.isEmpty && points.isEmpty ? interimVisibility : nil,
            lastShown: messages.last?.text, visibleFacts: visibleFacts, titleAlreadyReported: titleAlreadyReported,
            quietSeconds: idle ? mission.idleSeconds : nil, previousText: needsOverview ? "" : confirmedText,
            referenceImage: reference,
            reportedEvents: reportedEvents, knownEvents: knownEvents, unkeyedReply: unkeyedReply,
            initial: (analyzed == 0 && past == nil) || needsOverview,
            retryingOverview: mission.listOverview && needsOverview && analyzed > 0,
            detailSubjects: details ? subjects : [])
        if past == nil {
            // Only the first request seeing an urgent update jumps the queue. Later redraws can settle.
            urgentUpdate = false
            textEdits = nil
            dirtySince = nil
            visualBacklog = false
        }
        currentRequest = request.id
        changedRows = mission.feedback == .continuous && latest.hasTextEvidence && past == nil ? [] : nil
        hasNewerObservation = past != nil
        inFlight = request.id
        status = .analyzing
        return request
    }

    package mutating func stream(_ request: Analysis, text: String) {
        guard request.id == currentRequest, request.revision >= scopeStart, latest?.localStatus == nil,
            !request.pastSignal,
            !request.retrospective
        else { return }
        if request.mission.feedback == .continuous {
            guard revision == request.revision || !partial.isEmpty || onlyNewLines || request.catchingUp else {
                return
            }
            let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
            // Delay ambiguous prefixes until the response diverges from known facts.
            guard !body.isEmpty, !body.hasPrefix("@"), !"无变化。".hasPrefix(body),
                request.initial
                    || (request.lastShown?.hasPrefix(body) != true && !request.previewsKnownFact(body)
                        && !request.repeatsFeedback(body))
            else { return }
            partial = body
        } else if request.mission.feedback != .events && revision == request.revision {
            let mark = "@check\n"
            if mark.hasPrefix(text) { return }
            partial = text.hasPrefix(mark) ? String(text.dropFirst(mark.count)) : text
        }
    }

    private mutating func release(_ request: Analysis) -> Bool {
        guard request.id == inFlight else { return false }
        inFlight = nil
        guard currentRequest == request.id else { return false }
        currentRequest = nil
        changedRows = nil
        hasNewerObservation = false
        partial = ""
        return true
    }

    package mutating func discard(_ request: Analysis) {
        guard release(request) else { return }
        waitForNewerObservation(after: request)
    }

    private mutating func waitForNewerObservation(after request: Analysis) {
        if !request.retrospective, let latest, latest.displayedAt != nil, request.revision >= scopeStart,
            latest.sameScope(as: request.observation),
            revision > request.revision + (request.mission.manualContinuous ? 0 : 1)
        {
            // Several new pictures overtook a whole turn. Bound the *next* observation in time.
            visualMisses = min(3, visualMisses + 1)
        }
        if analyzed >= scopeStart, let latest {
            interimVisibility = request.interimRow(whenRestored: latest)
        }
        // Never make the first event that arrived during inference part of a new baseline.
        if request.initial, request.mission.feedback == .events, revision > request.revision {
            analyzed = request.revision
            confirmedText = request.observation.text
        }
        if request.revision >= scopeStart, request.mission.feedback == .continuous, !request.pastSignal,
            textEdits != nil, latest?.localStatus == nil
        {
            // An unusable historical conclusion must be followed by a live attempt.
            textMisses = request.retrospective ? 0 : min(3, textMisses + 1)
        }
        // A historical fact must not keep the current screen waiting on unrelated redraws.
        if request.mission.feedback == .continuous, !request.pastSignal, request.followUp == nil,
            !request.mission.tracksVisualDetails,
            let signal = pendingSignals.first(where: {
                $0.revision < request.revision && request.transientSignals.contains($0.line)
            })
        {
            retryPastSignal = (signal.revision, signal.line)
        }
        // A picture change can repeatedly overtake the same text update. Discard the old answer,
        // make a fresh text-only request, then inspect the latest picture in the same network slot.
        if let latest, latest.displayedAt == nil, latest.sameScope(as: request.observation),
            latest.canSeparateText(for: request.mission),
            request.followUp == nil, request.quietSeconds == nil
        {
            visualMisses = min(3, visualMisses + 1)
            let textChanged = !latest.canMergeVisualChanges(from: request.observation, for: request.mission)
            if !textChanged && request.visualChangeOnly { imageOnlyChecks = min(8, imageOnlyChecks + 1) }
            let transient = !transientSignals(in: latest).isEmpty
            // An alert that already disappeared needs its original text and an independent review.
            // A new, still-visible alert gets one more full visual check before the text-only path.
            if transient
                || ((textChanged || !request.visualChangeOnly) && (pendingSignals.isEmpty || visualMisses > 1))
            {
                recovery = .readText
            } else if pendingSignals.isEmpty {
                visualBacklog = true
            }
        }
        // A long image request can consume the whole settling window. Give a busy text retry
        // one chance to catch a pause, without extending the deadline on every new frame.
        if recovery == .readText { settleRetry() }
        status = .waiting
        catchUp = true
    }

    private mutating func settleRetry() {
        if let latest, let edits = textEdits {
            textEdits?.deadline = max(edits.deadline, latest.capturedAt + 1.5)
        }
    }

    package mutating func fail(_ request: Analysis, reason: String, at now: TimeInterval) {
        let retryText = request.textRecovery && changedRows?.isEmpty == true
        let retryDetails = request.inspectingDetails && isCurrent(request)
        guard release(request) else { return }
        // Dispatch consumed the recovery step. Restore only the unfinished work, never its sample.
        if retryDetails {
            pendingDetails = request.detailSubjects
        } else if retryText {
            recovery = .readText
        } else if revision == analyzed, request.visualChangeOnly, request.quietSeconds == nil {
            recovery = .checkImage
        }
        status = .offline(reason)
        retryAt = now + retryDelay
        retryDelay = min(60, retryDelay * 2)
    }

    private func canFinishSnapshot(_ request: Analysis, streamed: Bool) -> Bool {
        switch request.mission.feedback {
        case .continuous: streamed || onlyNewLines
        case .interval: onlyNewLines
        case .events: false
        }
    }

    /// Only a literal request for an unchanged view is decidable by the local sampling clock.
    package mutating func localReminder(for job: Analysis, at now: TimeInterval) -> String? {
        guard let seconds = job.quietSeconds, job.mission.requestsSimpleInactivity, isCurrent(job) else {
            return nil
        }
        let note = "当前可读内容已连续 \(seconds) 秒没有变化。"
        complete(job, reply: nil, at: now)
        messages.append(
            Message(
                id: job.id, text: note, at: now, capturedAt: job.observation.capturedAt,
                review: nil, reasoningTokens: nil))
        retainFeedback(for: job.mission)
        return note
    }

    /// A nil reply consumes the captured revision without publishing or acknowledging an event.
    package mutating func complete(
        _ request: Analysis, reply: String?, at now: TimeInterval, review: Review? = nil,
        reasoningTokens: Int? = nil, detailSubjects: [String] = []
    ) {
        let wasStreaming = !partial.isEmpty
        let editsDuringRequest = changedRows
        let recorded = request.pastSignal && isCurrent(request)
        let checkedText = request.textRecovery && changedRows?.isEmpty == true && isCurrent(request)
        let recordedWindow = request.acceptsNewerFrames && isCurrent(request)
        let historical = requiresHistoricalLabel(request)
        // Silence consumes only the sample the model actually saw. Keep later frames pending.
        let quietFrame =
            (request.mission.feedback == .events || (request.mission.manualContinuous && !request.initial))
            && reply == "@silent" && request.revision != revision
            && request.observation.displayedAt != nil && latest?.sameScope(as: request.observation) == true
        let needsLiveCheck = reply.map { requiresLiveEvidence(request, for: $0) } == true
        let stillVisible =
            !recordedWindow && !checkedText && revision != request.revision
            && reply.flatMap { value in
                let body = Analysis.claimBody(value)
                return preservesEdit(value, for: request) || directFacts(in: body, for: request) == body
            } == true
        guard release(request) else { return }
        retryDelay = 5
        if request.revision < scopeStart || needsLiveCheck || (request.acceptsNewerFrames && !recordedWindow) {
            waitForNewerObservation(after: request)
            return
        }
        // New text on the same image is evidence, not a second screen event. Only
        // retry an unanswered sample, and only when the request lacked that text.
        if refresh == .recognition, request.revision == revision, request.revision > analyzed,
            request.observation.text != latest?.text, reply == nil || reply == "@silent"
        {
            status = .observing
            catchUp = true
            return
        }
        if request.pastSignal {
            guard recorded else {
                waitForNewerObservation(after: request)
                return
            }
            pendingSignals.removeAll { $0.revision == request.revision && $0.line == request.observation.text }
            // Resume with a live read after the separate alert check.
            textMisses = 0
            status = .observing
            catchUp = true
        } else {
            if request.revision == revision || checkedText {
                textMisses = 0
                if checkedText {
                    recovery = .checkImage
                    dirtySince = dirtySince ?? now
                } else {
                    visualMisses = 0
                    imageOnlyChecks =
                        reply == "@silent" && request.visualChangeOnly ? min(8, imageOnlyChecks + 1) : 0
                }
                // A quiet visual turn is a hint to coalesce the next redraw even when the model is idle.
                visualBacklog = checkedText || (reply == "@silent" && request.visualChangeOnly)
                changes = ""
                onlyNewLines = true
            } else if latest?.localStatus == nil,
                quietFrame || recordedWindow || stillVisible || canFinishSnapshot(request, streamed: wasStreaming)
            {
                // A rolling log can change faster than inference. Retain the original capture time.
                if changes.hasPrefix(request.changes) { changes.removeFirst(request.changes.count) }
                // Stay in catch-up while every generation sees newer input, until a turn finishes in sync.
                catchUp =
                    request.mission.feedback == .continuous
                    && (request.catchingUp || request.mission.manualContinuous)
                if historical {
                    // Keep the same deadline as a normal retry. Only an image-to-text
                    // recovery can request extra settling time.
                    if let edits = textEdits, edits.first < edits.last {
                        if recovery == .readText { settleRetry() }
                    } else {
                        textMisses = 0
                    }
                } else {
                    textMisses = 0
                }
            } else {
                waitForNewerObservation(after: request)
                return
            }
            analyzed = request.revision
            readings.consume(through: analyzed)
            pendingSignals.removeAll { $0.revision <= analyzed }
            status = .observing
            guard request.observation.localStatus == nil else { return }
            // A cosmetic edit may arrive after dispatch. Advance the comparison baseline only,
            // never the timestamp or evidence used to verify this reply.
            let baseline =
                refresh != nil && request.revision == revision && motion?.pending != true
                ? latest ?? request.observation : request.observation
            confirmedText = baseline.text
            if request.mission.listOverview {
                confirmedImage =
                    request.observation.hasAXLabels && request.observation.windowIDs.count == 1
                        && request.observation.images.count == 1
                        && request.observation.displayedAt != nil ? baseline.jpeg : nil
            } else if request.mission.feedback == .events,
                !request.observation.hasTextEvidence || request.observation.displayedAt != nil,
                request.observation.images.count == 1
            {
                confirmedImage = request.observation.jpeg
            }
            if request.quietSeconds != nil && request.revision == revision { idleReported = true }
        }
        guard let reply, !quietFrame else { return }
        let text: String
        let separateLabel = historical && request.mission.requiresExactFormat
        if let parsed = request.parsedReply(reply) {
            if request.initial && request.checksOverview { pendingDetails = detailSubjects }
            text = historical && !separateLabel ? Analysis.retrospectiveLabel + parsed.text : parsed.text
            if let key = parsed.key {
                reportedEvents = Array((reportedEvents + [key]).suffix(40))
                knownEvents.append(Analysis.eventKey(key))
                if knownEvents.count > 512 { knownEvents.removeFirst() }
                // A redraw can supply the missing key for an answer that was already shown.
                unkeyedReply = nil
                if request.unkeyedReply == text { return }
            } else if request.mission.feedback == .events {
                unkeyedReply = text
            }
        } else if request.initial, messages.isEmpty,
            reply.trimmingCharacters(in: .whitespacesAndNewlines) == "@silent"
        {
            text = request.mission.feedback == .events ? "已检查当前内容，等待新事件。" : "已开始观察，等待新的进展。"
        } else {
            return
        }
        if reply != "@silent" { publishedRevision = request.revision }
        messages.append(
            Message(
                id: UUID(), text: String(text.prefix(4096)), at: now, capturedAt: request.observation.capturedAt,
                review: review, reasoningTokens: reasoningTokens, separateSampleLabel: separateLabel))
        if !historical, request.revision == revision {
            titleCopies = request.pendingTitleCopies(after: text)
        }
        if !historical, request.observation.images.isEmpty, let editsDuringRequest,
            let facts = request.matchedFacts(in: text, excluding: editsDuringRequest)
        {
            visibleFacts = Array((visibleFacts + facts.keys).suffix(20))
        } else if let editsDuringRequest, text.count <= 4096,
            review == nil || review == .clear || review == .screened || review == .supported,
            let rows = request.listFacts(in: Analysis.claimBody(reply))
        {
            let unchanged = rows.map(\.key).filter { !editsDuringRequest.contains($0) }
            visibleFacts = Array((visibleFacts + unchanged).suffix(20))
        }
        if request.oscillation != nil, request.revision == revision,
            text.contains(/往返|来回|反复|波动|交替|振荡|(?i:\b(?:fluctuat\w*|alternat\w*|back and forth)\b)/)
        {
            readings.current?.notified = true
        }
        // Recall is independent of the visible list. Never retain raw proposals or unverified answers.
        if let message = messages.last, !reply.hasPrefix("@silent"),
            review == nil || review == .clear || review == .screened || review == .supported,
            milestones.isEmpty || request.mission.feedback == .events || Analysis.alert(text)
                || Analysis.declaresCompletion(text) || request.oscillation != nil
        {
            if milestones.count == 6 { milestones.remove(at: 1) }
            milestones.append((message.id, message.at, String(message.text.prefix(160))))
        }
        retainFeedback(for: request.mission)
    }

    private mutating func retainFeedback(for mission: Mission) {
        if messages.count > 20 { messages.removeFirst() }
        // Sample a message when it leaves the three recent answers, even if the
        // visible list never fills up. Keep sparsely spaced points during a burst.
        guard mission.feedback == .continuous, let earlier = messages.dropLast(3).last,
            !milestones.contains(where: { $0.id == earlier.id }),
            earlier.review == nil || [.screened, .clear, .supported].contains(earlier.review)
        else { return }
        checkpoints.append((earlier.id, earlier.at, String(earlier.text.prefix(120))))
        if checkpoints.count > 4 {
            let span = { [checkpoints] (i: Int) in checkpoints[i + 1].at - checkpoints[i - 1].at }
            if let crowded = (1..<(checkpoints.count - 1)).min(by: { span($0) < span($1) }) {
                checkpoints.remove(at: crowded)
            }
        }
    }
}
