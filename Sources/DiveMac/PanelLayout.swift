import Foundation

package enum PanelLayout: String, CaseIterable {
    case focus, live

    package var minimum: CGSize {
        switch self {
        case .focus: CGSize(width: 404, height: 380)
        case .live: CGSize(width: 346, height: 146)
        }
    }

    package func initial(in screen: CGRect) -> CGRect {
        let frame: CGRect
        switch self {
        case .focus:
            frame = CGRect(x: screen.midX - 232, y: screen.midY - 310, width: 464, height: 620)
        case .live:
            frame = CGRect(x: screen.maxX - 402, y: screen.minY + 24, width: 378, height: 172)
        }
        return bounded(frame, in: screen)
    }

    package func bounded(_ proposed: CGRect, in screen: CGRect) -> CGRect {
        let width = min(screen.width, max(minimum.width, proposed.width))
        let height = min(screen.height, max(minimum.height, proposed.height))
        return CGRect(
            x: max(screen.minX, min(screen.maxX - width, proposed.minX)),
            y: max(screen.minY, min(screen.maxY - height, proposed.minY)), width: width, height: height)
    }

    /// An empty edge set moves the window. Resizing keeps the opposite edge in place.
    package func preview(_ frame: CGRect, edges: Set<CGRectEdge>, delta: CGSize, in screen: CGRect) -> CGRect {
        if edges.isEmpty { return bounded(frame.offsetBy(dx: delta.width, dy: delta.height), in: screen) }
        var x = frame.minX
        var y = frame.minY
        var right = frame.maxX
        var top = frame.maxY
        if edges.contains(.minXEdge) { x = max(screen.minX, min(right - minimum.width, x + delta.width)) }
        if edges.contains(.minYEdge) { y = max(screen.minY, min(top - minimum.height, y + delta.height)) }
        if edges.contains(.maxXEdge) { right = min(screen.maxX, max(x + minimum.width, right + delta.width)) }
        if edges.contains(.maxYEdge) { top = min(screen.maxY, max(y + minimum.height, top + delta.height)) }
        return bounded(CGRect(x: x, y: y, width: right - x, height: top - y), in: screen)
    }
}
