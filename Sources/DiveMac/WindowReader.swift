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
    /// A wake-up, never an image queue. Poll-only sources need no producer.
    var updates: AsyncStream<Void>? { get }
    func sample() async throws -> Sample
    func stop() async
}

extension SampleSource {
    package var updates: AsyncStream<Void>? { nil }
}

/// A reader belongs to exactly one window and one run. It never changes its binding.
package actor WindowReader: SampleSource {
    private let target: Target
    private let mode: ReadMode
    private let forControl: Bool
    private let listOverview: Bool
    private var supplementalOCR = SupplementalOCR()
    private let ax = AccessibilityReader()
    private var filter: SCContentFilter?
    private let signal: AsyncStream<Void>.Continuation?
    private let options: CaptureOptions
    private var live: LiveFrames?
    private var liveSize: CGSize = .zero
    private var lastFrame: TimeInterval?
    private var imageTime: TimeInterval?
    private var cachedStructure: AXReading?
    private var textOnlyChange = false
    private var difference = FrameFilter()
    private var cachedImage: Data?
    private var cachedOCR = ""
    private var stopped = false

    package init(
        target: Target, mode: ReadMode, forControl: Bool = false, listOverview: Bool = false,
        updates: AsyncStream<Void>.Continuation? = nil, options: CaptureOptions = .init()
    ) {
        self.target = target
        self.mode = mode
        self.forControl = forControl
        self.listOverview = listOverview && !forControl && mode != .visual
        signal = updates
        self.options = options
    }

    package func stop() {
        stopped = true
        clearFrame()
        ax.stop()
    }

    func clearFrame() {
        live?.stop()
        live = nil
        lastFrame = nil
        imageTime = nil
        cachedStructure = nil
        textOnlyChange = false
        filter = nil
        difference = FrameFilter()
        supplementalOCR = SupplementalOCR()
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
        if !forControl, mode != .ax, live != nil || Permissions.screen {
            guard Permissions.screen else {
                clearFrame()
                throw CaptureProblem.noScreen
            }
            do {
                return try await observe(window, start: start)
            } catch let issue as CaptureProblem {
                guard issue == .failed || issue == .offScreen else { throw issue }
                // WindowServer can retire a window while ScreenCaptureKit is delivering its last buffer.
                // Re-check this ID only. Never substitute a new window of the same process.
                let current = try currentTarget()
                guard Permissions.screen else { throw CaptureProblem.noScreen }
                _ = try await Self.windowFilter(current)
                throw issue
            }
        }
        // AX-only observation, or the separate one-shot capture used by experimental tools.
        if !forControl && mode == .visual { throw CaptureProblem.noScreen }
        var reading = AXReading()
        var axIssue: CaptureProblem?
        do {
            reading = try ax.scan(window, locateText: !forControl)
        } catch let problem as CaptureProblem {
            if problem == .changed || problem == .axRebuilt || mode == .ax { throw problem }
            axIssue = problem
        }
        let visual = forControl && (mode == .visual || (mode == .automatic && !reading.hasBody && !reading.secure))
        let overview = listOverview ? reading.overview : nil
        var parts = [String]()
        var source = [String]()
        var notes = [String]()
        if !forControl && mode == .automatic { notes.append("屏幕录制未授权，当前仅 AX") }
        if reading.partial { notes.append("AX 仅读取部分内容") }
        if reading.clippedRows { notes.append("未计入被裁切的列表行") }
        if reading.secure { notes.append("已跳过安全输入框") }
        if !reading.text.isEmpty {
            parts.append(overview ?? reading.text)
            source.append("AX")
            if overview != nil { notes.append("主脑选择了列表概览，未展开详情") }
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
            try Task.checkCancellation()
            guard !stopped, Permissions.screen else { throw CaptureProblem.noScreen }
            _ = try currentTarget()
            let frame = try await takeImage(window)
            try Task.checkCancellation()
            guard !stopped else { throw CancellationError() }
            visualChanged = try difference.changed(frame)
            if visualChanged {
                cachedOCR = useOCR ? (try? VisionReader.recognize(frame)) ?? "" : ""
                cachedImage = cachedOCR.count < 8 ? try VisionReader.jpeg(frame) : nil
            }
            if !cachedOCR.isEmpty {
                parts.append(reading.text.isEmpty ? cachedOCR : "OCR " + cachedOCR.replacing("\n", with: "\nOCR "))
                source.append("OCR")
            }
            image = cachedImage
            if image != nil { source.append("画面") }
            if axIssue != nil { notes.append("仅能读取窗口画面") }
        } else {
            guard !parts.isEmpty else { throw axIssue ?? CaptureProblem.empty }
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
        if body.count > 16000 { notes.append("长内容已节选") }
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

    func prepare() async throws {
        let window = try currentTarget()
        _ = try await open(window)
    }

    private func open(_ window: Target) async throws -> LiveFrames {
        guard !stopped, !Task.isCancelled else { throw CancellationError() }
        if liveSize != window.bounds.size || live?.stalled == true {
            clearFrame()
            liveSize = window.bounds.size
        }
        let camera = live ?? LiveFrames(updates: signal)
        live = camera
        try await camera.openWindow(window, options: options)
        guard live === camera, !stopped else { throw CancellationError() }
        return camera
    }

    /// The stream owns the picture. Accessibility describes it, never decides if it should exist.
    private func observe(_ window: Target, start: TimeInterval) async throws -> Sample {
        let camera = try await open(window)
        let frame = try camera.current()
        let image = lastFrame != frame.displayedAt || cachedImage == nil ? try frame.image() : nil
        var changed = try image.map { try difference.changed($0) } ?? false
        var reading = cachedStructure ?? AXReading()
        if let image, changed || cachedImage == nil {
            // AX may already describe the next redraw. Never pair a new AX value with unchanged old pixels.
            async let encoded = options.encode(image)
            do {
                reading = try ax.scan(window, locateText: true)
            } catch let problem as CaptureProblem {
                if problem == .changed || problem == .axRebuilt { throw problem }
                reading = AXReading()
            }
            guard !reading.secure else {
                clearFrame()
                throw CaptureProblem.protectedField
            }
            if reading.onlyAddedTitleMenu(
                difference.changedBounds, from: cachedStructure, sampleSize: difference.sampleSize)
            {
                changed = false
                cachedStructure = reading
            } else {
                textOnlyChange =
                    mode == .automatic && reading.explains(difference.changedBounds, from: cachedStructure)
                cachedOCR = ""
                // When the image already has structured text, a partial AX tree is no reason to run
                // full-window recognition on the critical path. The original image remains available.
                if mode == .automatic, !reading.hasBody {
                    let ready = await VisionReader.recognizerReady()
                    cachedOCR = supplementalOCR.text(
                        at: start, changes: cachedStructure?.hasBody == false ? difference.changedAreas : nil,
                        motion: difference.movingAreas, ready: ready
                    ) { try VisionReader.lines(image) }
                } else {
                    supplementalOCR = SupplementalOCR()
                }
                cachedStructure = reading
                cachedImage = try await encoded
                imageTime = frame.displayedAt
            }
        }
        var deferredOCR = false
        if !changed, let cachedImage, mode == .automatic, !reading.hasBody,
            supplementalOCR.due(at: start), await VisionReader.recognizerReady()
        {
            cachedOCR = supplementalOCR.text(at: start, changes: []) { try VisionReader.lines(in: cachedImage) }
            deferredOCR = !cachedOCR.isEmpty
        }
        lastFrame = frame.displayedAt
        var notes = [String]()
        if reading.lines.isEmpty { notes.append("仅能读取窗口画面") }
        try Task.checkCancellation()
        guard Permissions.screen else { throw CaptureProblem.noScreen }
        guard try currentTarget().bounds == window.bounds else {
            clearFrame()
            throw CaptureProblem.moving
        }
        if reading.partial { notes.append("AX 仅读取部分内容") }
        if reading.clippedRows { notes.append("未计入被裁切的列表行") }
        // A prewarmed stream starts before the plan exists. Keep the same evidence on either
        // path and let the current analysis choose the list or the adjacent details.
        let body = reading.text
        var parts = [String]()
        var source = [String]()
        if !body.isEmpty && Permissions.permitsAX(target) {
            parts.append(body)
            source.append("AX")
        }
        if mode == .automatic {
            let extra = reading.hasBody ? reading.supplement(from: cachedOCR) : cachedOCR
            if !extra.isEmpty {
                parts.append(extra)
                source.append("OCR")
            }
        }
        source.append("画面")
        let snapshot = WindowSnapshot(
            parts.joined(separator: "\n"), at: start, source: source.joined(separator: " + "),
            jpeg: cachedImage, coverage: notes.joined(separator: " · "), hasTextEvidence: !parts.isEmpty,
            recurringMotion: changed && difference.recurringMotion, windowIDs: [target.id],
            displayedAt: imageTime, textOnlyChange: textOnlyChange, deferredOCR: deferredOCR)
        return Sample(
            observation: snapshot, window: window.label, readTime: ProcessInfo.processInfo.systemUptime - start,
            nodes: reading.lines.count, visualChanged: changed)
    }

    /// Crops only the selected window. The model always uses window-local points, including on Retina.
    func region(_ rect: CGRect, lossless: Bool) async throws -> Data {
        guard mode != .ax, Permissions.screen else { throw CaptureProblem.noScreen }
        let window = try currentTarget()
        guard window == target, CGRect(origin: .zero, size: window.bounds.size).contains(rect),
            !rect.isEmpty
        else { throw ActionError.changed }
        guard !(try ax.scan(window)).secure else { throw CaptureProblem.protectedField }
        let image = try await takeImage(window)
        try Task.checkCancellation()
        guard try currentTarget() == window, Permissions.screen, !(try ax.scan(window)).secure else {
            throw ActionError.changed
        }
        let sx = Double(image.width) / window.bounds.width
        let sy = Double(image.height) / window.bounds.height
        guard let crop = image.cropping(to: rect.applying(CGAffineTransform(scaleX: sx, y: sy)).integral)
        else { throw CaptureProblem.failed }
        if lossless {
            guard let data = NSBitmapImageRep(cgImage: crop).representation(using: .png, properties: [:])
            else { throw CaptureProblem.failed }
            return data
        }
        return try VisionReader.jpeg(crop)
    }

    static func windowFilter(_ window: Target) async throws -> SCContentFilter {
        let available = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard
            let selected = available.windows.first(where: {
                $0.windowID == window.id && $0.owningApplication?.processID == window.pid
            })
        else { throw CaptureProblem.gone }
        return SCContentFilter(desktopIndependentWindow: selected)
    }

    static func configuration(_ size: CGSize) -> SCStreamConfiguration {
        let scale = min(2, 1600 / max(size.width, size.height))
        let config = SCStreamConfiguration()
        config.width = Int(size.width * scale)
        config.height = Int(size.height * scale)
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.capturesAudio = false
        if #available(macOS 14.2, *) { config.includeChildWindows = false }
        return config
    }

    private func takeImage(_ window: Target) async throws -> CGImage {
        if filter == nil { filter = try await Self.windowFilter(window) }
        guard let filter, !stopped else { throw CancellationError() }
        return try await SCScreenshotManager.captureImage(
            contentFilter: filter, configuration: Self.configuration(window.bounds.size))
    }
}
