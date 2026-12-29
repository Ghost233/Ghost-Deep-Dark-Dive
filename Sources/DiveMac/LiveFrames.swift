import Foundation
@preconcurrency import ScreenCaptureKit
import VideoToolbox

/// One producer per authorized filter. The SC callback only swaps the newest buffer.
/// No AX, Vision, JPEG or model work runs on this queue.
final class LiveFrames: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    struct Frame: @unchecked Sendable {
        let pixels: CVPixelBuffer
        let displayedAt: TimeInterval

        func image() throws -> CGImage {
            var image: CGImage?
            guard VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &image) == noErr,
                let image
            else { throw CaptureProblem.failed }
            return image
        }

        // A window stream can deliver complete buffers at the display rate even while static.
        // Compare the BGRA rows off the capture queue before waking any AX or Vision work.
        func identical(to other: Frame) -> Bool {
            let width = CVPixelBufferGetWidth(pixels)
            let height = CVPixelBufferGetHeight(pixels)
            guard width == CVPixelBufferGetWidth(other.pixels), height == CVPixelBufferGetHeight(other.pixels),
                CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess
            else { return false }
            defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
            guard CVPixelBufferLockBaseAddress(other.pixels, .readOnly) == kCVReturnSuccess else { return false }
            defer { CVPixelBufferUnlockBaseAddress(other.pixels, .readOnly) }
            guard let a = CVPixelBufferGetBaseAddress(pixels), let b = CVPixelBufferGetBaseAddress(other.pixels)
            else { return false }
            let strideA = CVPixelBufferGetBytesPerRow(pixels)
            let strideB = CVPixelBufferGetBytesPerRow(other.pixels)
            for y in 0..<height where memcmp(a + y * strideA, b + y * strideB, width * 4) != 0 { return false }
            return true
        }
    }

    private let lock = NSLock()
    private let updates: AsyncStream<Void>.Continuation?
    private let first = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var stream: SCStream?
    private var closed = false
    private var failure: CaptureProblem?
    private var latest: Frame?
    private var pending: Frame?
    private let compare = DispatchSource.makeUserDataAddSource(queue: DispatchQueue(label: "dive.diff"))
    private var lastSignal = ProcessInfo.processInfo.systemUptime

    init(updates: AsyncStream<Void>.Continuation?) {
        self.updates = updates
        super.init()
        compare.setEventHandler { [weak self] in self?.advance() }
        compare.activate()
    }

    private func advance() {
        let (next, previous) = lock.withLock {
            defer { pending = nil }
            return (pending, latest)
        }
        guard let next, let previous, !next.identical(to: previous) else { return }
        let accepted = lock.withLock {
            guard !closed, latest?.displayedAt == previous.displayedAt else { return false }
            latest = next
            return true
        }
        if accepted { updates?.yield(()) }
    }

    func openWindow(_ window: Target, options: CaptureOptions) async throws {
        if let failure = lock.withLock({ failure }) { throw failure }
        if lock.withLock({ stream != nil }) { return }
        let filter = try await WindowReader.windowFilter(window)
        try Task.checkCancellation()
        let config = Self.configuration(filter, options: options)
        config.ignoreShadowsSingleWindow = true
        if #available(macOS 14.2, *) { config.includeChildWindows = false }
        try await start(filter: filter, configuration: config)
    }

    static func configuration(_ filter: SCContentFilter, options: CaptureOptions) -> SCStreamConfiguration {
        let scale = CGFloat(filter.pointPixelScale)
        let native = CGSize(width: filter.contentRect.width * scale, height: filter.contentRect.height * scale)
        let pixels = options.size(for: native)
        let config = SCStreamConfiguration()
        config.width = Int(pixels.width)
        config.height = Int(pixels.height)
        config.showsCursor = false
        config.capturesAudio = false
        return config
    }

    func start(filter: SCContentFilter, configuration: SCStreamConfiguration) async throws {
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.queueDepth = 4
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        let source = SCStream(filter: filter, configuration: configuration, delegate: self)
        try source.addStreamOutput(self, type: .screen, sampleHandlerQueue: DispatchQueue(label: "dive.frames"))
        try lock.withLock {
            guard !closed else { throw CaptureProblem.failed }
            stream = source
        }
        do {
            try await source.startCapture()
            try Task.checkCancellation()
            guard lock.withLock({ stream === source }) else {
                try? await source.stopCapture()
                throw lock.withLock { failure ?? CaptureProblem.failed }
            }
            let timeout = Task {
                try await Task.sleep(for: .seconds(2))
                first.continuation.finish()
            }
            defer { timeout.cancel() }
            for await _ in first.stream { break }
            try Task.checkCancellation()
            _ = try current()
        } catch {
            stop()
            if let failure = lock.withLock({ failure }) { throw failure }
            if let issue = error as? SCStreamError { throw Self.problem(issue) }
            throw error
        }
    }

    func stop() {
        let source = lock.withLock {
            let old = stream
            closed = true
            stream = nil
            latest = nil
            pending = nil
            return old
        }
        first.continuation.finish()
        compare.cancel()
        source?.stopCapture { _ in }
    }

    /// Idle frames verify liveness without changing the last image's timestamp.
    var stalled: Bool {
        lock.withLock { !closed && ProcessInfo.processInfo.systemUptime - lastSignal > 3 }
    }

    func current() throws -> Frame {
        try lock.withLock {
            guard let latest else { throw failure ?? CaptureProblem.failed }
            return latest
        }
    }

    private static func problem(_ error: SCStreamError) -> CaptureProblem {
        switch error.code {
        case .userDeclined: .noScreen
        case .userStopped: .streamEnded
        case .noCaptureSource: .offScreen
        default: .failed
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard
            lock.withLock({
                guard self.stream === stream else { return false }
                failure = (error as? SCStreamError).map(Self.problem) ?? .failed
                return true
            })
        else { return }
        stop()
        updates?.yield(())
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
            let info =
                (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]])?.first,
            let raw = info[.status] as? Int, let status = SCFrameStatus(rawValue: raw)
        else { return }
        let received = ProcessInfo.processInfo.systemUptime
        let notify = lock.withLock {
            guard self.stream === stream else { return false }
            lastSignal = received
            if status == .idle || status == .started { return false }
            guard status == .complete, let pixels = sample.imageBuffer else {
                latest = nil
                pending = nil
                first.continuation.finish()
                return true
            }
            let displayed =
                (info[.displayTime] as? UInt64).map {
                    CMClockMakeHostTimeFromSystemUnits($0).seconds
                } ?? received
            let next = Frame(pixels: pixels, displayedAt: displayed)
            if latest == nil {
                latest = next
                first.continuation.yield(())
            } else {
                pending = next
                compare.add(data: 1)
            }
            return false
        }
        if notify { updates?.yield(()) }
    }
}
