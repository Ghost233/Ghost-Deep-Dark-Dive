import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers
import Vision

/// Compare to the last accepted frame, not the last sample. Tiny changes can accumulate.
struct FrameFilter {
    private var previous: [UInt8] = []
    private var size = CGSize.zero
    private var recentRegions = [Set<Int>]()
    private var stillFrames = 0
    private(set) var recurringMotion = false
    // Vision uses normalized bottom-left coordinates. A nil region list invalidates the entire frame.
    private(set) var changedAreas: [CGRect]?
    private(set) var movingAreas: [CGRect] = []

    mutating func changed(_ image: CGImage) throws -> Bool {
        let scale = min(1, 480 / Double(max(image.width, image.height)))
        let w = max(1, Int(Double(image.width) * scale))
        let h = max(1, Int(Double(image.height) * scale))
        let dimensions = CGSize(width: image.width, height: image.height)
        guard
            let bitmap = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: 4 * w, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
            let memory = bitmap.data
        else { throw CaptureProblem.failed }
        bitmap.interpolationQuality = .high
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = UnsafeBufferPointer(start: memory.assumingMemoryBound(to: UInt8.self), count: w * h * 4)
        defer { withExtendedLifetime(bitmap) {} }
        let sameSize = size == dimensions
        let smallLimit = min(640, max(12, w * h / 200))
        let regionLimit = w * h / 12
        var count = 0
        var regions = Set<Int>()
        var left = w
        var right = -1
        var top = h
        var bottom = -1
        var hasDetail = false
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            for channel in 0..<3 {
                let pixel = Int(pixels[offset + channel])
                if !hasDetail && abs(pixel - Int(pixels[channel])) > 15 { hasDetail = true }
                if sameSize && abs(pixel - Int(previous[offset + channel])) > 16 {
                    let x = (offset / 4) % w
                    let y = (offset / 4) / w
                    count += 1
                    if count <= regionLimit { regions.insert((y / 12) * 40 + x / 12) }
                    left = min(left, x)
                    right = max(right, x)
                    top = min(top, y)
                    bottom = max(bottom, y)
                    break
                }
            }
        }
        guard hasDetail else { throw CaptureProblem.failed }
        // Learn recurring regions even when other content changes in the same frame.
        // Never merge a large redraw, and forget locations after a change of scene.
        recurringMotion = false
        changedAreas = []
        if !sameSize {
            stillFrames = 0
            recentRegions.removeAll()
        } else {
            // Repeated samples of the very same frame aren't new motion observations. Expire after a quiet run.
            if count == 0 {
                stillFrames += 1
                if stillFrames == 2 { movingAreas.removeAll() }
                if stillFrames == 6 { recentRegions.removeAll() }
                return false
            }
            stillFrames = 0
            let tiny = count <= smallLimit && regions.count <= 48
            if tiny && recentRegions.count >= 5 {
                recurringMotion = regions.allSatisfy { area in
                    recentRegions.filter { $0.contains(area) }.count >= 2
                }
            }
            if count > regionLimit {
                recentRegions.removeAll()
            } else {
                recentRegions.append(regions)
                if recentRegions.count > 6 { recentRegions.removeFirst() }
            }
            if right - left <= 1 && bottom - top < 24 { return false }
        }
        if sameSize && count <= regionLimit {
            func box(_ area: Int) -> CGRect {
                let x = CGFloat(area % 40 * 12) / CGFloat(w)
                let y = 1 - CGFloat((area / 40 + 1) * 12) / CGFloat(h)
                return CGRect(x: x, y: y, width: 12 / CGFloat(w), height: 12 / CGFloat(h))
            }
            changedAreas = regions.map(box)
            let recent = recentRegions.suffix(2).reduce(Set<Int>()) { $0.union($1) }
            movingAreas = recent.filter { area in
                recentRegions.filter { $0.contains(area) }.count >= 2
            }.map(box)
        } else {
            changedAreas = nil
            movingAreas = []
        }
        size = dimensions
        previous = Array(pixels)
        return true
    }
}

struct ScreenLine: Sendable {
    let text: String
    let bounds: CGRect
}

/// Partial AX still supplies live text during motion. Invalidate affected lines immediately,
/// coalescing redraws into a single recognition of the newest frame.
struct SupplementalOCR {
    private var lines: [ScreenLine] = []
    private var dirty: [CGRect] = []
    private var nextScan: TimeInterval = 0

    mutating func text(
        at time: TimeInterval, changes: [CGRect]?, motion: [CGRect] = [], recognize: () throws -> [ScreenLine]
    ) -> String {
        let changed = changes ?? [CGRect(x: 0, y: 0, width: 1, height: 1)]
        if changes == nil { dirty.removeAll() }
        if !changed.isEmpty {
            lines.removeAll { line in changed.contains { $0.intersects(line.bounds) } }
            dirty.append(contentsOf: changed)
        }
        if time >= nextScan, dirty.contains(where: { !motion.contains($0) }) {
            nextScan = time + 3
            let recognized = (try? recognize()) ?? []
            let new = recognized.filter { line in
                dirty.contains { $0.intersects(line.bounds) } && !motion.contains { $0.intersects(line.bounds) }
            }
            lines.append(contentsOf: new)
            lines.sort {
                $0.bounds.midY == $1.bounds.midY
                    ? $0.bounds.minX < $1.bounds.minX : $0.bounds.midY > $1.bounds.midY
            }
            dirty = motion
        } else if time >= nextScan {
            dirty = motion
        }
        return lines.map(\.text).joined(separator: "\n")
    }
}

/// Give a warm recognizer a short head start. Never stall capture on a cold Vision service.
actor OCRPreparation {
    private let deadline = ContinuousClock.now + .milliseconds(800)
    private var complete = false

    func finish() { complete = true }

    func ready() async throws -> Bool {
        while !complete && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        try Task.checkCancellation()
        return complete
    }
}

package enum VisionReader {
    private static let preparation = OCRPreparation()

    /// Give Vision a head start while the user is composing. Never pre-read the desktop.
    private static let prime = Task.detached(priority: .utility) {
        guard
            let context = CGContext(
                data: nil, width: 480, height: 110, bitsPerComponent: 8,
                bytesPerRow: 1920, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 480, height: 110))
        context.textPosition = CGPoint(x: 20, y: 40)
        let sample = NSAttributedString(
            string: "Deep Dark Dive · 任务",
            attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(
                    "Helvetica" as CFString, 32, nil)
            ])
        CTLineDraw(CTLineCreateWithAttributedString(sample), context)
        if let image = context.makeImage(), (try? recognize(image)) != nil {
            await preparation.finish()
        }
    }

    package static func prepare() {
        _ = preparation
        _ = prime
    }

    static func prepared() async throws -> Bool {
        prepare()
        return try await preparation.ready()
    }

    /// Window coordinates are global top-left points. Clip in bottom-left pixels, rounding inward.
    static func mask(_ image: CGImage, on display: CGRect, keeping regions: [CGRect]) throws -> CGImage {
        let width = image.width
        let height = image.height
        let sx = CGFloat(width) / display.width
        let sy = CGFloat(height) / display.height
        let rects = regions.compactMap { region -> CGRect? in
            let left = ceil((region.minX - display.minX) * sx)
            let right = floor((region.maxX - display.minX) * sx)
            let bottom = ceil((display.maxY - region.maxY) * sy)
            let top = floor((display.maxY - region.minY) * sy)
            guard right > left, top > bottom else { return nil }
            return CGRect(x: left, y: bottom, width: right - left, height: top - bottom)
        }
        let crop = rects.reduce(CGRect.null) { $0.union($1) }
        guard !crop.isEmpty,
            let bitmap = CGContext(
                data: nil, width: Int(crop.width), height: Int(crop.height), bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw CaptureProblem.failed }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        bitmap.translateBy(x: -crop.minX, y: -crop.minY)
        bitmap.setFillColor(gray: 0, alpha: 1)
        bitmap.fill(bounds)
        bitmap.clip(to: rects)
        bitmap.draw(image, in: bounds)
        guard let masked = bitmap.makeImage() else { throw CaptureProblem.failed }
        return masked
    }

    package static func jpeg(_ image: CGImage) throws -> Data {
        let bytes = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw CaptureProblem.failed }
        CGImageDestinationAddImage(
            destination, image, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CaptureProblem.failed }
        return bytes as Data
    }

    package static func recognize(_ image: CGImage) throws -> String {
        try lines(image).map(\.text).joined(separator: "\n")
    }

    static func lines(_ image: CGImage) throws -> [ScreenLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { item in
            guard let value = item.topCandidates(1).first else { return nil }
            return ScreenLine(text: value.string, bounds: item.boundingBox)
        }
    }
}
