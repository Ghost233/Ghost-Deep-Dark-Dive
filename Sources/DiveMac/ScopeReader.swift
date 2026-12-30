import AppKit
import DiveCore
@preconcurrency import ScreenCaptureKit

/// Visible desktop pixels and application windows have different privacy boundaries.
/// Never substitute one capture path for the other on a permission failure.
package actor ScopeReader: SampleSource {
    private let scope: Scope
    private let mode: RunMode
    private let reading: ReadMode
    private let applications: [Target]
    private let listOverview: Bool
    private let options: CaptureOptions
    private nonisolated let signal: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation)?
    package nonisolated var updates: AsyncStream<Void>? { signal?.stream }
    private var readers: [CGWindowID: WindowReader] = [:]
    private var surfaces: [CGDirectDisplayID: Surface] = [:]
    private var stopped = false
    private let identified: Set<String>
    private var label: String {
        guard scope == .desktop, !identified.isEmpty else { return scope.label }
        let name = identified.sorted().joined(separator: "、")
        return "\(name) · \(mode.isBackground ? "后台" : "桌面")"
    }

    private struct Surface {
        let feed: LiveFrames
        let bounds: CGRect
        let included: [CGWindowID]
        let excluded: [pid_t]
        var regions = [CGRect]()
        var lastFrame: TimeInterval?
        var displayedAt: TimeInterval?
        var lastOCR: TimeInterval?
        var needsOCR = false
        var filter = FrameFilter()
        var lines: [ScreenLine] = []
        var image: Data?
    }

    package init(
        _ scope: Scope, mode: RunMode, reading: ReadMode, applications: [Target] = [], listOverview: Bool = false,
        options: CaptureOptions = .init()
    ) {
        self.scope = scope
        self.mode = mode
        self.reading = reading
        self.applications = applications
        self.listOverview = listOverview
        self.options = options
        if !mode.acts && reading == .automatic { VisionReader.prepare() }
        signal =
            !mode.acts && reading != .ax
            ? AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1)) : nil
        identified = Set(applications.map(\.app))
    }

    /// Start the selected feed concurrently with task interpretation, without retaining an old first answer.
    package func prepare() async throws {
        guard !stopped, !mode.acts, scope.target != nil, reading != .ax, Permissions.screen,
            !Permissions.locked, !Task.isCancelled
        else { return }
        let windows = Target.windows()
        guard let target = scope.matches(windows).first,
            mode.isBackground
                || (target.id == windows.first?.id
                    && NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid)
        else { return }
        let reader = WindowReader(target: target, mode: reading, updates: signal?.continuation, options: options)
        readers[target.id] = reader
        do {
            try await reader.prepare()
        } catch {
            await readers.removeValue(forKey: target.id)?.stop()
            if let problem = error as? CaptureProblem, problem == .streamEnded || problem == .noScreen {
                throw problem
            }
        }
    }

    package func stop() async {
        stopped = true
        signal?.continuation.finish()
        closeSurfaces()
        for reader in readers.values { await reader.stop() }
        readers.removeAll()
    }

    private func closeSurfaces() {
        for surface in surfaces.values { surface.feed.stop() }
        surfaces.removeAll()
    }

    private func check() throws {
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        guard !Permissions.locked else { throw CaptureProblem.locked }
    }

    private func matchesApplication(_ window: Target) -> Bool {
        applications.isEmpty || applications.contains { $0.sameApplication(window) }
    }

    package func sample() async throws -> Sample {
        try check()
        let start = ProcessInfo.processInfo.systemUptime
        let windows = Target.windows()
        guard !applications.contains(where: { $0.instance?.isTerminated == true }) else {
            throw CaptureProblem.gone
        }
        let result: Sample
        if scope == .desktop && (!mode.isBackground || (!mode.acts && applications.isEmpty)) {
            result = try await desktop(windows, start: start)
        } else {
            do {
                result = try await application(windows, start: start)
            } catch CaptureProblem.offScreen {
                try check()
                result = try afterRetry(.offScreen, previous: windows, current: Target.windows())
            } catch let issue as CaptureProblem where issue.mayRetry(mode) && scope.target != nil {
                // WindowServer can briefly miss a live window during a redraw.
                try await Task.sleep(for: .milliseconds(120))
                try check()
                let current = Target.windows()
                if scope.canReread(windows, current) {
                    do {
                        result = try await application(current, start: ProcessInfo.processInfo.systemUptime)
                    } catch let issue as CaptureProblem {
                        try check()
                        result = try afterRetry(issue, previous: current, current: Target.windows())
                    }
                } else {
                    result = try afterRetry(issue, previous: windows, current: current)
                }
            }
        }
        if result.observation.localStatus != nil {
            closeSurfaces()
            for reader in readers.values { await reader.clearFrame() }
        }
        try check()
        return result
    }

    func afterRetry(_ issue: CaptureProblem, previous: [Target], current: [Target]) throws -> Sample {
        // A window can move, then go off screen during the retry delay. Only an exact
        // lookup can establish that the missing binding still exists. Never read new peers here.
        let sameWindows = scope.canReread(previous, current)
        // AppKit may omit the process itself on the first lookup. A new poll is safe
        // only after the exact original instance and window have both returned.
        if !mode.acts, issue == .gone, let bound = scope.target, bound.instance != nil || bound.launched != nil,
            !previous.contains(where: { $0.pid == bound.pid || $0.id == bound.id }),
            scope.matches(current).contains(where: { $0.id == bound.id })
        {
            return waiting("已重新确认原窗口，正在重新读取。", at: ProcessInfo.processInfo.systemUptime)
        }
        if !mode.acts, !sameWindows, issue == .offScreen || issue.mayRetry(mode),
            let bound = scope.target, bound.instance != nil || bound.launched != nil,
            scope.matches(previous).contains(where: { $0.id == bound.id })
        {
            let visible = scope.matches(current)
            if visible.isEmpty, bound.instance?.isTerminated == false {
                do { _ = try bound.refresh() } catch CaptureProblem.offScreen {}
                return waiting("目标窗口可见性有变化，恢复后会重新读取。", at: ProcessInfo.processInfo.systemUptime)
            }
            if case .application = scope, visible.contains(where: { $0.id == bound.id }) {
                return waiting("应用窗口有变化，原窗口仍在，正在重新读取。", at: ProcessInfo.processInfo.systemUptime)
            }
        }
        if issue == .offScreen, !mode.acts, let target = scope.target {
            // The capture proved that the bound window was hidden. Never read a replacement
            // during this poll. The next poll must authenticate the original binding again.
            let hidden = scope.matches(current).isEmpty && target.instance?.isTerminated == false
            guard hidden || sameWindows else { throw issue }
            return waiting("目标窗口暂不可见。恢复后会重新读取。", at: ProcessInfo.processInfo.systemUptime)
        }
        guard issue.mayRetry(mode), scope.target != nil else { throw issue }
        guard sameWindows else {
            throw issue == .moving ? CaptureProblem.changed : CaptureProblem.gone
        }
        let reason: String
        switch issue {
        case .moving:
            reason = "目标窗口正在移动或调整大小，稳定后会重新读取。"
        case .empty:
            guard Permissions.permitsAX(scope.target) else { throw CaptureProblem.noAX }
            reason = "目标窗口仍在，暂时读不到正文。恢复可读后会自动继续。"
        case .gone:
            reason = "原窗口仍在，暂时无法采集。稍后会重新读取。"
        default: throw issue
        }
        return waiting(reason, at: ProcessInfo.processInfo.systemUptime)
    }

    private func waiting(_ text: String, at start: TimeInterval) -> Sample {
        Sample(
            observation: WindowSnapshot("", at: start, source: "可见性检查", localStatus: text),
            window: label, readTime: ProcessInfo.processInfo.systemUptime - start)
    }

    private func desktop(_ windows: [Target], start: TimeInterval) async throws -> Sample {
        guard reading != .ax else { throw CaptureProblem.noAX }
        guard Permissions.screen else { throw CaptureProblem.noScreen }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let displays = content.displays.sorted { $0.displayID < $1.displayID }
        guard !displays.isEmpty else { throw CaptureProblem.failed }
        let excluded = content.applications.filter {
            $0.processID == ProcessInfo.processInfo.processIdentifier
                || $0.bundleIdentifier == "com.ghost233.DeepDarkDive"
        }
        let visible = displays.map { display in
            DesktopLayout.visible(windows, on: display.frame).filter {
                matchesApplication($0.target)
            }
        }
        if !identified.isEmpty && visible.allSatisfy(\.isEmpty) {
            let name = identified.sorted().joined(separator: "、")
            return waiting("当前桌面看不到 \(name)。请让它露出来，或选择后台观察。", at: start)
        }
        for id in surfaces.keys where !displays.contains(where: { $0.displayID == id }) {
            surfaces.removeValue(forKey: id)?.feed.stop()
        }
        var text = [String]()
        var images = [Data]()
        var changed = false
        var deferredOCR = false
        var foundBody = false
        var displayedAt: TimeInterval?
        for (index, display) in displays.enumerated() {
            try check()
            let regions = visible[index]
            let owners = regions.map(\.target)
            let filter: SCContentFilter
            if identified.isEmpty {
                filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])
            } else {
                guard !regions.isEmpty else {
                    surfaces.removeValue(forKey: display.displayID)?.feed.stop()
                    continue
                }
                let matched = content.windows.filter { window in
                    owners.contains { $0.id == window.windowID && $0.pid == window.owningApplication?.processID }
                }
                guard matched.count == owners.count else { throw CaptureProblem.changed }
                filter = SCContentFilter(display: display, including: matched)
            }
            if #available(macOS 14.2, *) { filter.includeMenuBar = identified.isEmpty }
            let included = identified.isEmpty ? [] : owners.map(\.id).sorted()
            let omitted = excluded.map(\.processID).sorted()
            let id = display.displayID
            if let previous = surfaces[id],
                previous.feed.stalled || previous.bounds != display.frame
                    || previous.included != included || previous.excluded != omitted
            {
                surfaces.removeValue(forKey: id)?.feed.stop()
            }
            if surfaces[id] == nil {
                let feed = LiveFrames(updates: signal?.continuation)
                surfaces[id] = Surface(feed: feed, bounds: display.frame, included: included, excluded: omitted)
                let config = LiveFrames.configuration(filter, options: options)
                try await feed.start(filter: filter, configuration: config)
            }
            try check()
            guard var surface = surfaces[id] else { throw CancellationError() }
            let captured = try surface.feed.current()
            let parts = identified.isEmpty ? [] : regions.flatMap(\.rects)
            let bounds = identified.isEmpty ? display.frame : parts.reduce(CGRect.null) { $0.union($1) }
            var fresh: CGImage?
            if surface.lastFrame != captured.displayedAt || parts != surface.regions {
                let image = try captured.image()
                let frame =
                    identified.isEmpty ? image : try VisionReader.mask(image, on: display.frame, keeping: parts)
                if try surface.filter.changed(frame) || parts != surface.regions {
                    changed = true
                    surface.image = try options.encode(frame)
                    surface.displayedAt = captured.displayedAt
                    surface.lines = []
                    surface.needsOCR = reading == .automatic
                    fresh = frame
                }
                surface.lastFrame = captured.displayedAt
                surface.regions = parts
            }
            if surface.needsOCR, let image = surface.image, start - (surface.lastOCR ?? -.infinity) >= 1,
                await VisionReader.recognizerReady()
            {
                surface.needsOCR = false
                surface.lastOCR = start
                surface.lines = (try? fresh.map(VisionReader.lines) ?? VisionReader.lines(in: image)) ?? []
                if fresh == nil && !surface.lines.isEmpty { deferredOCR = true }
            }
            surfaces[id] = surface
            if let time = surface.displayedAt { displayedAt = max(displayedAt ?? 0, time) }
            let names = Set(owners.map(\.app)).sorted()
            let grouped = DesktopLayout.group(
                surface.lines, on: bounds, windows: owners, matching: identified)
            if DesktopLayout.hasEvidence(grouped, matching: identified) { foundBody = true }
            text.append("屏幕 \(index + 1) 可见应用：\(names.joined(separator: "、"))\n" + grouped)
            if let image = surface.image { images.append(image) }
        }
        guard Permissions.screen else { throw CaptureProblem.noScreen }
        if !identified.isEmpty && !foundBody && images.isEmpty {
            let name = identified.sorted().joined(separator: "、")
            return waiting("能看到 \(name) 的窗口，但读不到正文。请将它切到前台，或改用后台观察。", at: start)
        }
        let source = images.isEmpty ? "桌面 OCR" : "桌面画面"
        let snapshot = WindowSnapshot(
            text.joined(separator: "\n"), at: start, source: source,
            jpeg: images.first, coverage: "\(text.count) 块屏幕 · 仅可见部分",
            extraImages: Array(images.dropFirst()), hasTextEvidence: foundBody,
            windowIDs: Set(visible.flatMap { $0.map { $0.target.id } }).sorted(), displayedAt: displayedAt,
            deferredOCR: deferredOCR && !changed)
        return Sample(
            observation: snapshot, window: label,
            readTime: ProcessInfo.processInfo.systemUptime - start, visualChanged: changed)
    }

    private func application(_ windows: [Target], start: TimeInterval) async throws -> Sample {
        var targets = scope.matches(windows)
        if scope == .desktop && !identified.isEmpty {
            targets = targets.filter(matchesApplication)
        }
        if let target = scope.target {
            guard let process = NSRunningApplication(processIdentifier: target.pid),
                !process.isTerminated, target.instance?.isEqual(process) == true
            else { throw CaptureProblem.gone }
            if !mode.isBackground, NSWorkspace.shared.frontmostApplication?.processIdentifier != target.pid {
                return waiting("\(target.app) 不在前台。切回该应用后会自动继续，也可以改用后台观察。", at: start)
            }
        }
        if case .window(let target) = scope, targets.isEmpty {
            if let reader = readers[target.id], await reader.minimized() {
                guard !mode.acts else { throw CaptureProblem.offScreen }
                return waiting("目标窗口已最小化，恢复后会重新读取。", at: start)
            }
            // A hidden window can recreate its AX hierarchy when it comes back. Rebind only
            // after the exact process and window ID are visible again.
            if !mode.acts { await readers.removeValue(forKey: target.id)?.stop() }
            _ = try target.refresh()
        }
        guard !targets.isEmpty else {
            return waiting("当前空间没有可读取的目标窗口。请检查窗口是否最小化或已移到其他桌面。", at: start)
        }
        if !mode.isBackground {
            if targets.first?.id != windows.first?.id {
                return waiting("目标窗口不在最前方。请切回目标或使用后台观察。", at: start)
            }
            targets = Array(targets.prefix(1))
        }
        let limit = 8
        let selected = Array(targets.prefix(limit))
        for id in Array(readers.keys) where !selected.contains(where: { $0.id == id }) {
            await readers.removeValue(forKey: id)?.stop()
        }
        var samples = [Sample]()
        var windowIDs = [CGWindowID]()
        var failure: Error?
        for window in selected {
            try check()
            let reader =
                readers[window.id]
                ?? WindowReader(
                    target: window, mode: reading, forControl: mode.acts, listOverview: listOverview,
                    updates: signal?.continuation, options: options)
            readers[window.id] = reader
            do {
                samples.append(try await reader.sample())
                windowIDs.append(window.id)
            } catch {
                failure = error
                if error as? CaptureProblem == .streamEnded { throw error }
                if error as? CaptureProblem == .moving {
                    // Another readable window may still produce a sample. Drop the missing window's pixels now.
                    await reader.clearFrame()
                } else {
                    await readers.removeValue(forKey: window.id)?.stop()
                }
                if error as? CaptureProblem == .axRebuilt {
                    try check()
                    guard scope.canRecoverAX(windows, Target.windows(), mode: mode) else { throw error }
                    guard Permissions.permitsAX(window) else { throw CaptureProblem.noAX }
                    // Invalidate the old suggestion before any new accessibility objects are read.
                    return waiting("目标应用正在重建界面，正在重新读取。", at: ProcessInfo.processInfo.systemUptime)
                }
            }
        }
        try check()
        guard let first = samples.first else { throw failure ?? CaptureProblem.empty }
        if case .window = scope { return first }
        let perWindow = 15_000 / samples.count
        let texts = samples.map { "【\($0.window.prefix(120))】\n" + $0.observation.excerpt(limit: perWindow) }
        let images = samples.flatMap(\.observation.images)
        let sources = Set(samples.map(\.observation.source)).sorted().joined(separator: "、")
        var notes = ["已读取 \(samples.count)/\(targets.count) 个窗口"]
        notes += Set(samples.map(\.observation.coverage).filter { !$0.isEmpty }).sorted()
        if samples.contains(where: { $0.observation.text.count > perWindow })
            && !notes.contains(where: { $0.contains("长内容已节选") })
        {
            notes.append("长内容已节选")
        }
        if samples.count < targets.count { notes.append("仅汇报已读部分") }
        let snapshot = WindowSnapshot(
            texts.joined(separator: "\n"), at: start, source: sources, jpeg: images.first,
            coverage: notes.joined(separator: " · "), extraImages: Array(images.dropFirst()),
            hasTextEvidence: samples.contains { $0.observation.hasTextEvidence },
            recurringMotion: samples.count == 1 && first.observation.recurringMotion,
            windowIDs: windowIDs.sorted(),
            displayedAt: samples.compactMap { $0.observation.displayedAt }.max(),
            textOnlyChange: samples.count == 1 && first.observation.textOnlyChange,
            deferredOCR: samples.contains { $0.observation.deferredOCR }
                && !samples.contains(where: \.visualChanged)
        )
        return Sample(
            observation: snapshot, window: label,
            readTime: ProcessInfo.processInfo.systemUptime - start,
            nodes: samples.map(\.nodes).reduce(0, +), visualChanged: samples.contains(where: \.visualChanged))
    }
}
