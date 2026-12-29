import Foundation
import Testing

@testable import DiveMac

@Suite("专注和实时浮窗的位置预览")
struct PanelLayoutTests {
    let screen = CGRect(x: -1440, y: 44, width: 1440, height: 826)

    @Test("两种形态能独立移动、放大、缩小、跨屏和恢复")
    func bounds() {
        for mode in PanelLayout.allCases {
            let frame = mode.initial(in: screen)
            #expect(screen.contains(frame))
            let moved = mode.preview(frame, edges: [], delta: CGSize(width: 100, height: 20), in: screen)
            #expect(moved.size == frame.size && moved.minY == frame.minY + 20)
            let target = CGRect(x: 0, y: -120, width: 900, height: 680)
            let crossed = mode.preview(frame, edges: [], delta: CGSize(width: 3000, height: -3000), in: target)
            #expect(target.contains(crossed) && crossed.maxX == target.maxX && crossed.minY == target.minY)
            for edges: Set<CGRectEdge> in [
                [.minXEdge, .minYEdge], [.minXEdge, .maxYEdge], [.maxXEdge, .minYEdge], [.maxXEdge, .maxYEdge],
            ] {
                for sign: CGFloat in [1, -1] {
                    let proposed = mode.preview(
                        frame, edges: edges, delta: CGSize(width: sign * 3000, height: sign * 3000), in: screen)
                    #expect(screen.contains(proposed))
                    #expect(proposed.width >= mode.minimum.width && proposed.height >= mode.minimum.height)
                    #expect(edges.contains(.minXEdge) ? proposed.maxX == frame.maxX : proposed.minX == frame.minX)
                    #expect(edges.contains(.minYEdge) ? proposed.maxY == frame.maxY : proposed.minY == frame.minY)
                }
            }
            let tiny = CGRect(x: 900, y: 10, width: 280, height: 168)
            #expect(mode.bounded(frame, in: tiny) == tiny)
        }
        let glass = PanelLayout.live.initial(in: screen)
        #expect(glass.maxY < screen.midY)
        #expect(glass.width <= 380 && glass.height <= 176)
        let slim = PanelLayout.live.preview(
            glass, edges: [.maxYEdge], delta: .init(width: 0, height: -100), in: screen)
        #expect(slim.height <= 150 && slim.minY == glass.minY)
    }
}
