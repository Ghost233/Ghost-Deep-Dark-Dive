import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import DiveCore
@testable import DiveMac

@Suite("窗口隔离与采集")
struct CaptureTests {
    @Test("仅合并新增系统控件范围内的重绘，标题之外或正文变化仍处理")
    func captureChrome() {
        var before = AXReading()
        before.lines = ["StaticText 内容"]
        var after = before
        let bounds = CGRect(x: 0.01, y: 0.01, width: 0.09, height: 0.05)
        after.titleMenu = bounds
        #expect(after.onlyAddedTitleMenu(bounds, from: before))
        #expect(!after.onlyAddedTitleMenu(bounds.offsetBy(dx: 0.2, dy: 0), from: before))
        #expect(!after.onlyAddedTitleMenu(bounds, from: after))
        let pixel = CGSize(width: 1.0 / 479, height: 1.0 / 360)
        let edge = bounds.offsetBy(dx: pixel.width / 4, dy: 0)
        #expect(after.onlyAddedTitleMenu(edge, from: before, sampleSize: pixel))
        #expect(!after.onlyAddedTitleMenu(edge.offsetBy(dx: pixel.width, dy: 0), from: before, sampleSize: pixel))
        after.title = "标题有更新"
        #expect(!after.onlyAddedTitleMenu(edge, from: before, sampleSize: pixel))
        after.title = before.title
        after.lines.append("StaticText 新内容")
        #expect(!after.onlyAddedTitleMenu(bounds, from: before))
    }

    @Test("默认保留全幅原色，缩小和灰度分别可选")
    func captureFidelity() throws {
        let options = CaptureOptions()
        let native = CGSize(width: 3024, height: 1964)
        #expect(options.size(for: native) == native)
        #expect(!options.grayscale)
        var smaller = options
        smaller.scale = .half
        #expect(smaller.size(for: native) == CGSize(width: 1512, height: 982))
        let context = try #require(
            CGContext(
                data: nil, width: 20, height: 10, bitsPerComponent: 8,
                bytesPerRow: 80, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0, green: 0.5, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 20, height: 10))
        let color = try #require(context.makeImage())
        for gray in [false, true] {
            var choice = options
            choice.grayscale = gray
            let data = try choice.encode(color)
            let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
            let frame = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(frame.width == 20 && frame.height == 10)
            #expect(frame.colorSpace?.model == (gray ? .monochrome : .rgb))
        }
    }

    @Test("保留正常尺寸和未知尺寸的列表行，排除被裁到细线的行并说明范围")
    func thinRows() {
        var info = AXReading()
        #expect(!info.clippedRows)
        for size in [nil, .zero, CGSize(width: 360, height: 28)] {
            let skip = info.skipClippedRow(size: size)
            #expect(!skip && !info.clippedRows)
        }
        let clipped = info.skipClippedRow(size: CGSize(width: 360, height: 1))
        #expect(clipped)
        #expect(info.clippedRows)
    }

    @Test("列表概览只使用真实 AX 角色，正文的写法不能伪造列表")
    func nativeRows() {
        var reading = AXReading()
        reading.append(role: "AXStaticText", text: String(repeating: "Row A | 甲 | 1\n", count: 320), row: nil)
        #expect(reading.overview == nil)
        reading.append(role: "AXRow", text: "甲", row: nil)
        reading.append(role: "AXRow", text: "乙", row: nil)
        #expect(reading.overview == "Row 甲\nRow 乙")
        var session = Session()
        session.start(Mission("列出展品", feedback: .continuous, sampledContinuous: true, listOverview: true), at: 0)
        reading.append(role: "AXRow", text: "丙\n已入场", row: nil)
        session.observe(
            WindowSnapshot(
                reading.text, at: 1, source: "AX + 画面", jpeg: Data([1]),
                hasTextEvidence: true, windowIDs: [1], displayedAt: 1))
        let job = session.next(at: 1)
        #expect(job?.prompt.overviewRows == ["甲", "乙", "丙 已入场"])
    }

    @Test("AX 有正文但读取不全时只在自动模式补识别，不重复发送已有文字或孤立数字")
    func incompleteReading() {
        var reading = AXReading(lines: ["StaticText 北区 水位 8 米"], bodyCount: 12, partial: true)
        #expect(reading.needsSupplement(mode: .automatic, screen: true))
        #expect(!reading.needsSupplement(mode: .ax, screen: true))
        #expect(!reading.needsSupplement(mode: .automatic, screen: false))
        let ocr = "北区水位 8 米\n北区\n05:20\n17\n南区水位 12 米\n南区水位 12 米"
        #expect(reading.supplement(from: ocr) == "南区水位 12 米")
        reading.secure = true
        #expect(!reading.needsSupplement(mode: .automatic, screen: true))
        reading.secure = false
        reading.partial = false
        #expect(!reading.needsSupplement(mode: .automatic, screen: true))
        reading.partial = true
        reading.lines = [String(repeating: "长", count: 16_001)]
        #expect(!reading.needsSupplement(mode: .automatic, screen: true))
    }

    @Test("画面一直变化也能补读，局部变化立即丢掉旧读数，静止后不重复识字")
    func supplementalMotion() throws {
        let north = ScreenLine(text: "北区水位 8 米", bounds: CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.1))
        let south = ScreenLine(text: "南区水位 12 米", bounds: CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.1))
        let updated = ScreenLine(text: "南区水位 18 米", bounds: south.bounds)
        var calls = 0
        var reader = SupplementalOCR()
        func read(_ at: TimeInterval, _ changes: [CGRect]?) -> String {
            reader.text(at: at, changes: changes) {
                calls += 1
                return [north, at < 1 ? south : updated]
            }
        }
        let cold = reader.text(at: 0, changes: nil, ready: false) {
            calls += 1
            return [south]
        }
        #expect(cold.isEmpty && calls == 0 && reader.due(at: 0))
        #expect(read(0, []).contains("12 米"))
        for tick in 1...8 {
            #expect(read(Double(tick) / 4, [south.bounds]).contains("北区"))
        }
        #expect(!read(2.2, [south.bounds]).contains("12 米"))
        #expect(calls == 1)
        #expect(!reader.due(at: 2.9) && reader.due(at: 3))
        #expect(read(3, []).contains("18 米"))
        #expect(!reader.due(at: 10))
        #expect(read(4, []).contains("18 米"))
        #expect(read(10, []).contains("18 米"))
        #expect(calls == 2)
        #expect(read(10.1, nil).contains("18 米"))
        #expect(read(11, nil).isEmpty)
    }

    @Test("一处反复闪动不会反复重读全窗，别处新增的文字仍能读到")
    func blinkingOverlay() {
        let title = ScreenLine(text: "入口", bounds: CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.1))
        let blink = ScreenLine(text: "闪动", bounds: CGRect(x: 0.8, y: 0.4, width: 0.1, height: 0.1))
        let update = ScreenLine(text: "水位 45 米", bounds: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.1))
        var reader = SupplementalOCR()
        var calls = 0
        func sample(_ time: TimeInterval, _ changes: [CGRect]?, _ motion: [CGRect]) -> String {
            reader.text(at: time, changes: changes, motion: motion) {
                calls += 1
                return time == 0 ? [title, blink] : [blink, update]
            }
        }
        _ = sample(0, nil, [])
        for second in 1...8 {
            #expect(sample(Double(second), [blink.bounds], [blink.bounds]) == title.text)
            #expect(!reader.due(at: Double(second) + 0.35))
        }
        #expect(calls == 1)
        let result = sample(9, [blink.bounds, update.bounds], [blink.bounds])
        #expect(result.contains(title.text) && result.contains(update.text) && !result.contains(blink.text))
        #expect(calls == 2)
        #expect(reader.due(at: 12))
        #expect(sample(12, [], []).contains(blink.text))
        #expect(calls == 3)
    }

    @Test("同应用多窗口仅按唯一匹配读取；同名、同尺寸且位置相同则放弃 AX")
    func matchAXWindow() {
        let rect = CGRect(x: -200, y: 250, width: 1024, height: 768)
        let target = Target(id: 100, pid: 10, launched: nil, app: "Editor", title: "任务 A", bounds: rect)
        let first = WindowMetadata(title: "任务 A", bounds: rect)
        let second = WindowMetadata(title: "任务 B", bounds: rect)
        let third = WindowMetadata(title: "任务 A", bounds: rect.offsetBy(dx: 300, dy: 0))
        #expect(target.match([third, second, first]) == 2)
        #expect(target.match([first, first]) == nil)
        #expect(target.match([second, third]) == nil)
        let hidden = Target(id: 100, pid: 10, launched: nil, app: "Editor", title: "", bounds: rect)
        #expect(hidden.match([first, second]) == nil)
        #expect(hidden.match([first, third]) == 0)
    }

    @Test("静止与细光标闪烁跳过 OCR，小范围文字和颜色变化仍会唤醒")
    func frameChanges() throws {
        func frame(_ edit: (CGContext) -> Void) throws -> CGImage {
            let buffer = try #require(
                CGContext(
                    data: nil, width: 320, height: 200, bitsPerComponent: 8,
                    bytesPerRow: 1280, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            buffer.setFillColor(gray: 1, alpha: 1)
            buffer.fill(CGRect(x: 0, y: 0, width: 320, height: 200))
            buffer.setFillColor(gray: 0, alpha: 1)
            buffer.fill(CGRect(x: 20, y: 30, width: 90, height: 18))
            edit(buffer)
            return try #require(buffer.makeImage())
        }
        let base = try frame { _ in }
        let caret = try frame { $0.fill(CGRect(x: 115, y: 30, width: 1, height: 18)) }
        let word = try frame { $0.fill(CGRect(x: 115, y: 30, width: 8, height: 16)) }
        var filter = FrameFilter()
        let initial = try filter.changed(base)
        #expect(initial)
        for image in [base, caret, base, caret, base] {
            let changed = try filter.changed(image)
            #expect(!changed)
        }
        let updated = try filter.changed(word)
        #expect(updated)
        let changes = try #require(filter.changedAreas)
        #expect(changes.contains { $0.contains(CGPoint(x: 119.0 / 320, y: 38.0 / 200)) })
        #expect(!changes.contains { $0.contains(CGPoint(x: 119.0 / 320, y: 162.0 / 200)) })
    }

    @Test("OCR 冷启动只短暂等待一次，后续画面可直接读图，就绪后改用文字")
    func coldVision() async throws {
        let preparation = OCRPreparation()
        let start = ContinuousClock.now
        let first = try await preparation.ready()
        #expect(!first)
        #expect(ContinuousClock.now - start < .seconds(2))
        let next = ContinuousClock.now
        #expect(try await !preparation.ready())
        #expect(ContinuousClock.now - next < .milliseconds(350))
        await preparation.finish()
        #expect(try await preparation.ready())
    }

    @Test("等待本机识字时取消，不继续取图")
    func cancelPreparation() async throws {
        let preparation = OCRPreparation()
        let task = Task { try await preparation.ready() }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test("无目标时使用系统默认 AX 查询，不申请或改变权限")
    func axPermissionQuery() {
        #expect(Permissions.permitsAX(nil) == Permissions.accessibility)
    }
}

extension CaptureTests {
    @Test("反复在同一小区域变动才标为动画，其他位置的小图标、较大变化和静止帧不合并")
    func recurringMotion() throws {
        var filter = FrameFilter()
        func frame(_ i: Int, x: Int = 36, side: Int = 4, items: Int = 1) throws -> CGImage {
            let canvas = try #require(
                CGContext(
                    data: nil, width: 320, height: 200, bitsPerComponent: 8,
                    bytesPerRow: 1280, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            canvas.setFillColor(gray: 1, alpha: 1)
            canvas.fill(CGRect(x: 0, y: 0, width: 320, height: 200))
            canvas.setFillColor(gray: 0, alpha: 1)
            canvas.fill(CGRect(x: 10, y: 10, width: 80, height: 10))
            if !i.isMultiple(of: 2) {
                for j in 0..<items { canvas.fill(CGRect(x: x + 18 * j, y: 54, width: side, height: side)) }
            }
            return try #require(canvas.makeImage())
        }
        for i in 0...9 {
            let delta = try filter.changed(frame(i))
            #expect(delta)
            if i < 3 { #expect(!filter.recurringMotion) }
            if i >= 6 { #expect(filter.recurringMotion) }
        }
        _ = try filter.changed(frame(9, x: 48))
        #expect(!filter.recurringMotion)
        _ = try filter.changed(frame(9, side: 32))
        #expect(!filter.recurringMotion)
        #expect(try !filter.changed(frame(9, side: 32)))
        #expect(!filter.recurringMotion)
        for _ in 0...8 { _ = try filter.changed(frame(9)) }
        _ = try filter.changed(frame(10))
        #expect(!filter.recurringMotion)
        for i in 1...10 { _ = try filter.changed(frame(i, items: 12)) }
        #expect(filter.recurringMotion)
        _ = try filter.changed(frame(11, items: 13))
        #expect(!filter.recurringMotion)

        // Slow blinking is still the same movement. Short holds must not evict its region history.
        var spaced = FrameFilter()
        for i in 0...8 {
            _ = try spaced.changed(frame(i))
            if i >= 6 { #expect(spaced.recurringMotion) }
            for _ in 0..<3 { #expect(try !spaced.changed(frame(i))) }
        }
        _ = try spaced.changed(frame(9, x: 96))
        #expect(!spaced.recurringMotion)
        for _ in 0..<8 { _ = try spaced.changed(frame(9, x: 96)) }
        _ = try spaced.changed(frame(10))
        #expect(!spaced.recurringMotion)
    }
}
