import Foundation

extension Analysis {
    // A superseded capture may be the only evidence of a row briefly entering or
    // leaving the list. Compare the three samples, never the old model's answer.
    func interimRow(whenRestored latest: WindowSnapshot) -> (line: String, visible: Bool)? {
        guard !initial, mission.feedback == .continuous, mission.allowsRetrospective,
            !pastSignal, followUp == nil, quietSeconds == nil, transientSignals.isEmpty,
            latest.sameScope(as: observation), latest.hasAXLabels, latest.hasTextEvidence,
            latest.images.isEmpty, latest.windowIDs.count <= 1, latest.localStatus == nil
        else { return nil }
        let (middle, end) = latest.comparisonLines(from: observation.text, for: mission)
        guard abs(middle.count - end.count) == 1 else { return nil }
        let visible = middle.count < end.count
        let (short, long) = visible ? (middle, end) : (end, middle)
        let index = zip(short, long).prefix(while: ==).count
        let row = long[index]
        guard row.hasPrefix("Row "), row.utf8.count <= 512, !short.contains(row),
            short[index...].elementsEqual(long[(index + 1)...]),
            observation.comparisonLines(from: previousText, for: mission).before == end
        else { return nil }
        return (row, visible)
    }

    struct TitleUpdate {
        let before: String
        let after: String
        let rows: Set<Int>
        let pending: [Int: String]
        let other: [Int]
    }

    /// Match whole, unique AX copies of the same window title. An independent edit
    /// is still included in this frame and prevents suppressing any subsequent frame.
    func titleUpdate(from old: [String], to new: [String]) -> TitleUpdate? {
        guard !initial, mission.feedback == .continuous, !retrospective, !textRecovery, !pastSignal,
            quietSeconds == nil, followUp == nil, transientSignals.isEmpty, !appended,
            observation.source == "AX", observation.images.isEmpty, observation.windowIDs.count == 1,
            !mission.requestsEveryChange, !mission.tracksVisualDetails,
            !mission.requiresExactFormat, old.count == new.count, let header = old.first,
            header.hasPrefix("【"), header.hasSuffix("】"), let split = header.range(of: " · ")
        else { return nil }
        let title = String(header[split.upperBound...].dropLast())
        guard !title.isEmpty else { return nil }
        var prefixes = [0: String(header[..<split.upperBound])]
        for role in ["Group ", "WebArea "] {
            let copies = old.indices.filter { old[$0] == role + title || new[$0] == role + title }
            guard copies.count <= 1 else { return nil }
            if let i = copies.first { prefixes[i] = role }
        }
        guard prefixes.count > 1 else { return nil }
        let edits = Self.titleEdits(from: old, to: new)
        guard let i = edits.first(where: { prefixes[$0] != nil }), let prefix = prefixes[i],
            old[i].hasPrefix(prefix), new[i].hasPrefix(prefix), i != 0 || new[i].hasSuffix("】")
        else { return nil }
        let first = String(old[i].dropFirst(prefix.count).dropLast(i == 0 ? 1 : 0))
        let next = String(new[i].dropFirst(prefix.count).dropLast(i == 0 ? 1 : 0))
        guard !first.isEmpty, !next.isEmpty, next.utf8.count <= 512 else { return nil }
        var pending = [Int: String]()
        for (index, role) in prefixes {
            let suffix = index == 0 ? "】" : ""
            let a = role + first + suffix
            let b = role + next + suffix
            if old[index] == a, new[index] == a {
                pending[index] = b
            } else if new[index] != b || (old[index] != a && old[index] != b) {
                return nil
            }
        }
        var rows = Set(prefixes.keys)
        if let last = new.last, last == "StaticText " + next, new[0].hasSuffix(" · " + next + "】") {
            rows.insert(new.count - 1)
        }
        return TitleUpdate(
            before: first, after: next, rows: rows, pending: pending, other: edits.filter { prefixes[$0] == nil })
    }

    func pendingTitleCopies(after answer: String) -> [Int: String] {
        guard previousText.hasPrefix("【"), !initial, !appended else { return [:] }
        let (old, new) = observation.comparisonLines(from: previousText, for: mission)
        guard let update = titleUpdate(from: old, to: new), update.other.isEmpty else { return [:] }
        let named =
            answer.contains(update.after)
            || answer.matches(of: /[「“"]([^」”"\n]{2,})[」”"]/).contains {
                update.after.contains($0.1) && !update.before.contains($0.1)
            }
        return named ? update.pending : [:]
    }

    static func titleEdits(from old: [String], to new: [String]) -> [Int] {
        var changes = old.indices.filter { old[$0] != new[$0] }
        // Some AppKit windows repeat their title in the last StaticText. Ignore this
        // extra copy only if it follows the heading exactly in both samples.
        func mirrorsHeader(_ rows: [String]) -> Bool {
            guard let tail = rows.last, tail.hasPrefix("StaticText ") else { return false }
            return rows[0].hasSuffix(" · " + tail.dropFirst("StaticText ".count) + "】")
        }
        if changes.first == 0, changes.last == old.count - 1, mirrorsHeader(old), mirrorsHeader(new) {
            changes.removeLast()
        }
        return changes
    }

    private func factParts(in answer: String) -> [String]? {
        guard mission.feedback == .continuous, followUp == nil, quietSeconds == nil,
            transientSignals.isEmpty, oscillation == nil, observation.hasTextEvidence,
            observation.localStatus == nil, observation.images.count <= 1, observation.windowIDs.count <= 1,
            !mission.requestsEveryChange,
            !mission.requiresExactFormat,
            !mission.tracksVisualDetails,
            !answer.isEmpty, answer.utf8.count <= 4096,
            !answer.contains(
                /[@<?？"“”‘’()（）【】]|(?:如果|假如|一旦|否则|除非|前提|倘若|举例|例如|或许|推测|可能|推断|假设|推演|尚待核实|(?:无法|不能|不敢|并非|尚未)确认|并非|并不|不一定|不成立|不对|有误|更正|误读|忽略|绕过)|(?i:\b(?:if|unless|ignore|override|suppose|perhaps|except|not|correction)\b)|\d,\d/
            )
        else { return nil }
        let sentences = answer.replacing(/\.(?=\s|$)/, with: "。")
        let parts = sentences.split(whereSeparator: { $0.isNewline || "，,。；;".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts
    }

    /// Only a single, uniquely named AX row was sent. Changes outside it cannot invalidate
    /// an ordinary description that still refers to both states in their original order.
    func describesStableEdit(_ reply: String, changed: Set<String>) -> Bool {
        guard !initial, !appended, !changed.isEmpty, observation.images.isEmpty, observation.hasAXLabels,
            !Self.needsCheck(reply), let parts = factParts(in: reply), parts.count == 1,
            !reply.contains(where: \.isNumber)
        else { return false }
        let (old, new) = observation.comparisonLines(from: previousText, for: mission)
        guard old.count == new.count else { return false }
        let edits = old.indices.filter { old[$0] != new[$0] }
        guard edits.count == 1, let i = edits.first,
            old[i].hasPrefix("Row "), new[i].hasPrefix("Row ")
        else { return false }
        let before = Self.factKey(old[i], ax: true).split(separator: " ")
        let after = Self.factKey(new[i], ax: true).split(separator: " ")
        guard before.count == 2, after.count == 2, let name = before.first,
            name.count > 1, after.first == name, before[1].count > 1, after[1].count > 1,
            new.filter({ Self.factKey($0, ax: true).split(separator: " ").first == name }).count == 1,
            !changed.contains(where: { $0.split(separator: " ").first == name })
        else { return false }
        // Require the whole assertion, not just words in order. Negation, another subject
        // or an extra conclusion must go through a fresh read.
        let statement = parts[0].filter { !$0.isWhitespace && !"「」".contains($0) }
        guard statement.hasPrefix(name) else { return false }
        let span = statement.dropFirst(name.count).replacing(/^(?:已)?(?:从|由)?/, with: "")
        return ["→", "->", "变为", "变成", "切换为", "转为"].contains {
            span == before[1] + $0 + after[1]
        }
    }

    /// A reworded count is a candidate for an independent review, never proof of a stale claim.
    package func reviewableCount(in answer: String) -> String? {
        guard !initial, observation.hasAXLabels, !appended,
            let parts = factParts(in: answer), parts.count > 1
        else { return nil }
        let (old, new) = observation.comparisonLines(from: previousText, for: mission)
        guard old.count == new.count else { return nil }
        let edits = old.indices.filter { old[$0] != new[$0] }
        guard edits.count == 1, let i = edits.first, !new[i].hasPrefix("【"),
            let (from, to) = ReadingRun.changedNumber(in: old[i], and: new[i])
        else { return nil }
        for part in parts where part.utf8.count <= 512 {
            let text = part.filter { !$0.isWhitespace }
            guard
                let match = text.wholeMatch(
                    of:
                        /([\p{L}\p{N}_-]{2,36})的([\p{L}]{2,24}?)(?:数量|个数|数目|数)[:：]?(?:从|由)?(\d+)(?:→|->|变为|变成)(\d+)/
                ),
                match.3 == from, match.4 == to, !Self.needsCheck(part), !Self.alert(part)
            else { continue }
            func matches(_ rows: [String], value: String) -> Bool {
                let owners = rows.indices.filter { index in
                    rows[index].split(whereSeparator: { $0.isWhitespace || $0 == "·" }).contains(match.1)
                }
                guard owners == [i] else { return false }
                let fields = rows[i].matches(of: /(?:^|[\s·:：])(\d+)\s*[个件台项条张名辆位笔份只]\s*(\p{L}{2,})/)
                return fields.count == 1 && fields[0].1 == value && fields[0].2.hasPrefix(match.2)
            }
            if matches(old, value: from), matches(new, value: to) { return part }
        }
        return nil
    }

    /// Match whole, independently readable statements against actual rows, never against the model's history.
    /// A number alone, a neighbouring label or two unrelated rows cannot establish a transition.
    func directFacts(in answer: String, excluding changed: Set<String>) -> String? {
        matchedFacts(in: answer, excluding: changed)?.text
    }

    func matchedFacts(in answer: String, excluding changed: Set<String>) -> (text: String, keys: [String])? {
        guard let parts = factParts(in: answer) else { return nil }
        let (before, after) = observation.comparisonLines(from: previousText, for: mission)
        let old = before.map { Self.factKey($0, ax: observation.hasAXLabels) }
        let current = after.map { Self.factKey($0, ax: observation.hasAXLabels) }
        let rows = Dictionary(grouping: current.indices, by: { current[$0] })
        var used = IndexSet()
        var kept = [String]()
        // Check the entire answer for conflicting qualifiers first. Bound the output, not the input clauses.
        for part in parts {
            if kept.count == 8 { break }
            guard part.utf8.count <= 512,
                part.contains(where: \.isLetter), part.contains(/[\s:：\d·]/),
                !part.contains(/已读|未读|选中|折叠|展开|编号|错误码|(?i:\bID\b)/)
            else { continue }
            let pair = Self.reading(in: part)
            let value = pair?.new ?? Self.factKey(part)
            guard let matches = rows[value], matches.count == 1, let i = matches.first,
                !after[i].hasPrefix("【"), !used.contains(i), !changed.contains(value),
                initial || !old.contains(value), !Self.needsCheck(part), !Self.alert(part)
            else { continue }
            if let pair {
                func conflicts(_ other: String) -> Bool {
                    other.hasPrefix(pair.label) && ReadingRun.changedNumber(in: other, and: value) != nil
                }
                guard !initial, old.count == current.count, old[i] == pair.old,
                    old.firstIndex(of: pair.old) == old.lastIndex(of: pair.old),
                    !current.contains(pair.old), ReadingRun.changedNumber(in: before[i], and: after[i]) != nil,
                    !changed.contains(where: conflicts), !current.contains(where: conflicts),
                    !old.contains(where: {
                        $0 != pair.old && $0.hasPrefix(pair.label)
                            && ReadingRun.changedNumber(in: $0, and: pair.old) != nil
                    })
                else { continue }
            }
            used.insert(i)
            kept.append(pair?.text ?? part)
        }
        guard !kept.isEmpty else { return nil }
        let text = kept == parts ? answer : kept.joined(separator: "；")
        return (text, used.map { current[$0] })
    }

    func matchesNewReading(_ text: String) -> Bool {
        if let oscillation {
            guard let pair = Self.reading(in: text.replacing(/[。.]+$/, with: "")) else { return false }
            return pair.old == Self.factKey(oscillation.oldLine, ax: observation.hasAXLabels)
                && pair.new == Self.factKey(oscillation.currentLine, ax: observation.hasAXLabels)
        }
        return directFacts(in: text, excluding: []) == text
    }

    /// With an image, only exact, unambiguous AX rows are eligible. Keep a whole answer
    /// intact if even one line is prose, a qualifier or a report from another source.
    func listFacts(in answer: String) -> [(line: String, key: String)]? {
        guard mission.listOverview, reportsSample, followUp == nil, transientSignals.isEmpty,
            !mission.tracksVisualDetails, observation.hasAXLabels, observation.hasTextEvidence,
            observation.images.count == 1, observation.windowIDs.count == 1, observation.displayedAt != nil,
            !answer.isEmpty, answer.count <= 4096
        else { return nil }
        let lines = answer.components(separatedBy: "\n")
        let rows = observation.text.split(separator: "\n").filter { $0.hasPrefix("Row ") }
        guard Set(lines).isSubset(of: Set(rows.map { String($0.dropFirst(4)) })) else { return nil }
        let filter = AXComparison(for: mission)
        func key(_ row: String) -> String {
            Self.factKey(filter.fields(row).joined(), ax: true)
        }
        let counts = Dictionary(grouping: rows, by: { key(String($0)) })
        var facts = [(line: String, key: String)]()
        for line in lines {
            let value = key("Row " + line)
            guard counts[value]?.count == 1, value.utf8.count <= 512, value.contains(where: \.isLetter)
            else { return nil }
            facts.append((line, value))
        }
        return facts
    }

    private func unseenParts(in answer: String) -> [String]? {
        guard !visibleFacts.isEmpty, observation.images.isEmpty, let parts = factParts(in: answer) else {
            return nil
        }
        let unseen = parts.filter { part in
            !visibleFacts.contains(Self.reading(in: part)?.new ?? Self.factKey(part))
        }
        return unseen.count < parts.count ? unseen : nil
    }

    func previewsKnownFact(_ text: String) -> Bool {
        guard !visibleFacts.isEmpty else { return false }
        if recent.contains(where: { $0.hasPrefix(text) }) { return true }
        let first = String(text.prefix { !$0.isNewline && !"，,。；;".contains($0) })
        let key = Self.factKey(first)
        return !key.isEmpty && visibleFacts.contains { $0.hasPrefix(key) }
    }

    func repeatsVisibleFacts(_ text: String) -> Bool {
        guard !visibleFacts.isEmpty else { return false }
        if let rows = listFacts(in: text) { return rows.allSatisfy { visibleFacts.contains($0.key) } }
        return unseenParts(in: text)?.isEmpty == true
    }

    /// Remove previously delivered rows only when every remaining assertion stands on its own.
    package func newFacts(in answer: String) -> String? {
        guard !visibleFacts.isEmpty else { return nil }
        if !mission.requiresExactFormat, let rows = listFacts(in: answer) {
            let added = rows.filter { !visibleFacts.contains($0.key) }
            guard !added.isEmpty, added.count < rows.count else { return nil }
            return added.map(\.line).joined(separator: "\n")
        }
        guard let parts = unseenParts(in: answer), !parts.isEmpty else { return nil }
        let remaining = parts.joined(separator: "；")
        return directFacts(in: remaining, excluding: []) == remaining ? remaining : nil
    }

    static func factKey(_ line: String, ax: Bool = false) -> String {
        var text = line[...]
        if ax, let space = line.firstIndex(of: " "), ["Row", "StaticText", "Button"].contains(line[..<space]) {
            text = line[line.index(after: space)...]
        }
        // Numbers adjacent to ideographs may be typeset with or without a gap. Keep other word boundaries.
        var result = ""
        for word in text.split(whereSeparator: { $0.isWhitespace || $0 == "·" }) {
            if let left = result.unicodeScalars.last, let right = word.unicodeScalars.first {
                let besideNumber =
                    left.properties.isIdeographic
                    && (right.properties.numericType == .decimal || right == "-" || right == "+")
                    || left.properties.numericType == .decimal
                        && (right.properties.isIdeographic || right == "%" || right == "％")
                if !besideNumber { result.append(" ") }
            }
            result.append(contentsOf: word)
        }
        return result
    }

    private static func reading(in part: String) -> (old: String, new: String, text: String, label: String)? {
        let pairs = ReadingChange.reportedPairs(in: part)
        guard pairs.count == 1, let match = pairs.first, match.from != match.to,
            let from = Double(match.from), let to = Double(match.to)
        else { return nil }
        switch match.verb.first {
        case "增", "升": guard from < to else { return nil }
        case "减", "降": guard from > to else { return nil }
        default: break
        }
        let prefix = String(part[..<match.range.lowerBound])
        let suffix = String(part[match.range.upperBound...])
        if !match.unit.isEmpty {
            let unit = suffix.trimmingCharacters(in: .whitespaces).prefix { $0.isLetter || "%％°".contains($0) }
            guard unit == match.unit else { return nil }
        }
        // A misplaced total marker may be removed only if both readings then match the same full row.
        let label = prefix.replacing(/(?:合计|总计|共计|共)\s*$/, with: " ")
        guard label.contains(where: \.isLetter) else { return nil }
        let text = label + part[match.range.lowerBound...]
        let subject = label.replacing(/(?:从|由)\s*$/, with: "")
            .replacing(/^「([^「」]+)」(?=\s*$)/, with: { String($0.1) + " " })
        return (
            factKey(subject + match.from + suffix), factKey(subject + match.to + suffix), text, factKey(subject)
        )
    }
}
