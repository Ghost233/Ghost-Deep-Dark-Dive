import AppKit

package enum Scope: Sendable, Equatable {
    case desktop
    case application(Target)
    case window(Target)

    package var target: Target? {
        switch self {
        case .desktop: nil
        case .application(let target), .window(let target): target
        }
    }

    package var label: String {
        switch self {
        case .desktop: "整个桌面"
        case .application(let app): app.app
        case .window(let window): window.label
        }
    }

    func canReread(_ previous: [Target], _ current: [Target]) -> Bool {
        guard target?.launched != nil || target?.instance != nil else { return false }
        let before = Set(matches(previous).map(\.id))
        return !before.isEmpty && before == Set(matches(current).map(\.id))
    }

    func canRecoverAX(_ previous: [Target], _ current: [Target], mode: RunMode) -> Bool {
        guard case .application = self, !mode.acts else { return false }
        return canReread(previous, current)
    }

    package func matches(_ windows: [Target]) -> [Target] {
        guard let target else { return windows }
        return windows.filter {
            guard target.sameApplication($0) else { return false }
            if case .window = self { return $0.id == target.id }
            return true
        }
    }
}

package enum RunMode: String, CaseIterable, Sendable {
    case watch = "前台观察"
    case follow = "后台观察"
    case drive = "前台操作"
    case background = "后台操作"

    package var acts: Bool { self == .drive || self == .background }
    package var isBackground: Bool { self == .follow || self == .background }
}

enum DesktopLayout {
    static func hasEvidence(_ text: String, matching: Set<String>) -> Bool {
        var body = text
        for name in matching { body = body.replacingOccurrences(of: name, with: "", options: .caseInsensitive) }
        return body.filter { $0.isLetter || $0.isNumber }.count >= 4
    }

    static func group(_ lines: [ScreenLine], on display: CGRect, windows: [Target], matching: Set<String>)
        -> String
    {
        var groups = [String: [String]]()
        var order = [String]()
        for line in lines {
            // Vision has a bottom-left origin. Quartz windows use global top-left points.
            let point = CGPoint(
                x: display.minX + display.width * line.bounds.midX,
                y: display.minY + display.height * (1 - line.bounds.midY))
            let app = windows.first { $0.bounds.contains(point) }?.app ?? "桌面"
            guard matching.isEmpty || matching.contains(app) else { continue }
            if groups[app] == nil { order.append(app) }
            groups[app, default: []].append(line.text)
        }
        return order.map { "【\($0)】\n" + (groups[$0] ?? []).joined(separator: "\n") }.joined(separator: "\n")
    }

    /// CG lists windows front-to-back. Subtract the union of windows above each candidate.
    static func visible(_ windows: [Target], on display: CGRect) -> [(target: Target, rects: [CGRect])] {
        var uncovered = [display]
        var visible: [(target: Target, rects: [CGRect])] = []
        for window in windows {
            guard !uncovered.isEmpty else { break }
            var regions = [CGRect]()
            var next: [CGRect] = []
            for rect in uncovered {
                let cut = rect.intersection(window.bounds)
                if cut.isEmpty {
                    next.append(rect)
                    continue
                }
                regions.append(cut)
                next += [
                    CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: cut.minY - rect.minY),
                    CGRect(x: rect.minX, y: cut.maxY, width: rect.width, height: rect.maxY - cut.maxY),
                    CGRect(x: rect.minX, y: cut.minY, width: cut.minX - rect.minX, height: cut.height),
                    CGRect(x: cut.maxX, y: cut.minY, width: rect.maxX - cut.maxX, height: cut.height),
                ].filter { !$0.isEmpty }
            }
            if regions.reduce(CGFloat(0), { $0 + $1.width * $1.height }) >= 1024 {
                visible.append((window, regions))
            }
            uncovered = next
        }
        return visible
    }

    static func mentioned(in goal: String, names: [String]) -> [String] {
        func key(_ name: String) -> String { name.lowercased().filter { $0.isLetter || $0.isNumber } }
        let text = key(goal)
        return names.filter {
            let name = key($0)
            return name.count >= (name.utf8.count == name.count ? 4 : 2) && text.contains(name)
        }
    }
}
