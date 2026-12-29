import CoreGraphics
import Foundation
import Testing

@testable import DiveMac

@Suite("窗口隔离与采集")
struct CaptureTests {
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
