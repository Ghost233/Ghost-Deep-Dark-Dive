import AppKit
import DiveCore
@preconcurrency import ScreenCaptureKit

package enum ReadMode: String, CaseIterable, Sendable {
    case automatic = "自动"
    case ax = "仅 AX"
    case visual = "图文"
}

package struct Sample: Sendable {
    package let observation: WindowSnapshot
    package let window: String
    package let readTime: TimeInterval
    package let nodes: Int
    package let visualChanged: Bool

    package init(
        observation: WindowSnapshot, window: String, readTime: TimeInterval, nodes: Int = 0,
        visualChanged: Bool = false
    ) {
        self.observation = observation
        self.window = window
        self.readTime = readTime
        self.nodes = nodes
        self.visualChanged = visualChanged
    }
}

package protocol SampleSource: Sendable {
    func sample() async throws -> Sample
    func stop() async
}

/// A reader belongs to exactly one window and one run. It never changes its binding.
package actor WindowReader: SampleSource {
    private let target: Target
    private let mode: ReadMode
    private let ax = AccessibilityReader()
    private var filter: SCContentFilter?
    private var difference = FrameFilter()
    private var cachedImage: Data?
    private var cachedOCR = ""
    private var stopped = false

    package init(target: Target, mode: ReadMode) {
        self.target = target
        self.mode = mode
    }

    package func stop() {
        stopped = true
        clearFrame()
        ax.stop()
    }

    func clearFrame() {
        filter = nil
        difference = FrameFilter()
        cachedImage = nil
        cachedOCR = ""
    }

    // A minimized window can disappear from WindowServer. Only trust the already bound AX element.
    func minimized() -> Bool {
        guard !stopped, !Permissions.locked, Permissions.permitsAX(target), ax.minimized else { return false }
        clearFrame()
        return true
    }

    private func currentTarget() throws -> Target {
        do { return try target.refresh() } catch CaptureProblem.gone where minimized() {
            throw CaptureProblem.offScreen
        }
    }

    package func sample() async throws -> Sample {
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        let start = ProcessInfo.processInfo.systemUptime
        let window = try currentTarget()
        var reading = AXReading()
        var axIssue: CaptureProblem?
        do {
            reading = try ax.scan(window)
        } catch let problem as CaptureProblem {
            if problem == .changed || problem == .axRebuilt || mode == .ax { throw problem }
            axIssue = problem
        }
        let visual = mode == .visual || (mode == .automatic && !reading.hasBody && !reading.secure)
        var parts = [String]()
        var source = [String]()
        var notes = [String]()
        if reading.partial { notes.append("AX 仅读取部分内容") }
        if reading.secure { notes.append("已跳过安全输入框") }
        if !reading.text.isEmpty {
            parts.append(reading.text)
            source.append("AX")
        }
        var image: Data?
        var visualChanged = false
        if visual {
            guard !reading.secure else { throw CaptureProblem.protectedField }
            guard Permissions.screen else {
                if axIssue == .ambiguous { throw CaptureProblem.ambiguous }
                throw CaptureProblem.noScreen
            }
            let useOCR = mode == .automatic ? try await VisionReader.prepared() : false
            if mode == .automatic {
                try Task.checkCancellation()
                guard !stopped, Permissions.screen else { throw CaptureProblem.noScreen }
                _ = try currentTarget()
            }
            let frame: CGImage
            do {
                frame = try await takeImage(window)
                try Task.checkCancellation()
                guard !stopped else { throw CancellationError() }
                visualChanged = try difference.changed(frame)
            } catch {
                // ScreenCaptureKit can fail mid-frame if the window just went off screen.
                // Distinguish confirmed invisibility from a real capture or permission error.
                try Task.checkCancellation()
                guard !stopped else { throw CancellationError() }
                guard Permissions.screen else { throw CaptureProblem.noScreen }
                _ = try currentTarget()
                throw error
            }
            if visualChanged {
                cachedOCR = useOCR ? (try? VisionReader.recognize(frame)) ?? "" : ""
                cachedImage = cachedOCR.count < 8 ? try VisionReader.jpeg(frame) : nil
            }
            if !cachedOCR.isEmpty {
                parts.append(cachedOCR)
                source.append("OCR")
            }
            image = cachedImage
            if image != nil { source.append("画面") }
            if axIssue != nil { notes.append("仅能读取窗口画面") }
        } else {
            guard !parts.isEmpty else { throw CaptureProblem.empty }
            if !reading.hasBody { notes.append("AX 未找到足够的正文") }
        }
        try Task.checkCancellation()
        let checked = try currentTarget()
        guard checked.bounds == window.bounds else {
            clearFrame()
            throw CaptureProblem.moving
        }
        if visual && !Permissions.screen { throw CaptureProblem.noScreen }
        if source.contains("AX") && !Permissions.permitsAX(target) { throw CaptureProblem.noAX }
        let title = reading.title.isEmpty ? checked.label : checked.app + " · " + reading.title
        let body = parts.joined(separator: "\n")
        if body.count > 16000 { notes.append("只保留最近的文字") }
        let observation = WindowSnapshot(
            body, at: start, source: source.joined(separator: " + "),
            jpeg: image, coverage: notes.joined(separator: " · "),
            hasTextEvidence: image == nil || reading.hasBody,
            recurringMotion: mode == .visual && visualChanged && reading.hasBody && difference.recurringMotion,
            windowIDs: [target.id])
        return Sample(
            observation: observation, window: title, readTime: ProcessInfo.processInfo.systemUptime - start,
            nodes: reading.lines.count, visualChanged: visualChanged)
    }

    private func takeImage(_ window: Target) async throws -> CGImage {
        if filter == nil {
            let available = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard
                let selected = available.windows.first(where: {
                    $0.windowID == window.id && $0.owningApplication?.processID == window.pid
                })
            else { throw CaptureProblem.gone }
            filter = SCContentFilter(desktopIndependentWindow: selected)
        }
        guard let filter, !stopped else { throw CancellationError() }
        let size = window.bounds.size
        let scale = min(2, 1600 / max(size.width, size.height))
        let config = SCStreamConfiguration()
        config.width = Int(size.width * scale)
        config.height = Int(size.height * scale)
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.capturesAudio = false
        if #available(macOS 14.2, *) { config.includeChildWindows = false }
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }
}
