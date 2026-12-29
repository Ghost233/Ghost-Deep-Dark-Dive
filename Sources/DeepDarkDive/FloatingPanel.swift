import AppKit
import DiveMac
import SwiftUI

/// Restrict move gestures to the title. Text selection, scrolling and buttons stay native.
struct PanelHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ view: Handle, context: Context) {}

    final class Handle: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
        override func mouseDown(with event: NSEvent) {
            (window as? FloatingPanel)?.beginAdjustment(event, edges: [])
        }
    }
}

struct FramePreview: View {
    let size: CGSize
    var body: some View {
        RoundedRectangle(cornerRadius: 16)
            .fill(Color.accentColor.opacity(0.13))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.white.opacity(0.8), lineWidth: 3))
            .overlay(
                RoundedRectangle(cornerRadius: 16).strokeBorder(
                    .blue, style: StrokeStyle(lineWidth: 2, dash: [7, 4]))
            )
            .overlay {
                VStack(spacing: 3) {
                    Text("\(Int(size.width)) × \(Int(size.height)) pt").font(.headline.monospacedDigit())
                    Text("松开应用 · Esc 取消").font(.caption)
                }
                .foregroundStyle(.white).padding(.horizontal, 16).padding(.vertical, 9)
                .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 10))
            }
    }
}

@MainActor final class FloatingPanel: NSPanel {
    let layout: PanelLayout
    private var editingLive = false
    override var canBecomeKey: Bool { layout == .focus || adjustment != nil || editingLive }
    override var canBecomeMain: Bool { false }
    private let preferences: UserDefaults
    private var key: String { "panel.frame." + layout.rawValue }
    private var adjustment: (origin: CGPoint, edges: Set<CGRectEdge>, wasKey: Bool)?
    private(set) var outline: NSPanel?

    init(_ layout: PanelLayout, preferences: UserDefaults = .standard) {
        self.layout = layout
        self.preferences = preferences
        super.init(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        level = .floating
        isReleasedWhenClosed = false
        hasShadow = true
        hidesOnDeactivate = false
        acceptsMouseMovedEvents = true
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        isRestorable = false
        title = layout == .focus ? "Deep Dark Dive · 专注模式" : "Deep Dark Dive · 实时浮窗"
        setAccessibilityLabel(title)
    }

    func mount<V: View>(_ view: V) {
        let host = NSHostingView(
            rootView: view.overlay(alignment: .bottomTrailing) {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary.opacity(0.65))
                    .padding(7).allowsHitTesting(false).accessibilityHidden(true)
            })
        host.sizingOptions = []
        contentView = host
    }

    func present(on screen: NSScreen) {
        if !isVisible {
            let stored = preferences.string(forKey: key).map(NSRectFromString)
            let area =
                stored.flatMap { rect in
                    NSScreen.screens.first { $0.frame.contains(CGPoint(x: rect.midX, y: rect.midY)) }
                }?.visibleFrame ?? screen.visibleFrame
            let rect =
                stored.flatMap { $0.isEmpty ? nil : layout.bounded($0, in: area) } ?? layout.initial(in: area)
            setFrame(rect, display: true)
        }
        if layout == .focus { makeKeyAndOrderFront(nil) } else { orderFrontRegardless() }
    }

    func resetFrame() {
        finishAdjustment(commit: false)
        preferences.removeObject(forKey: key)
        if let screen = screen ?? NSScreen.main {
            setFrame(layout.initial(in: screen.visibleFrame), display: true)
        }
    }

    func fit() {
        finishAdjustment(commit: false)
        if let screen = screen ?? NSScreen.main {
            setFrame(layout.bounded(frame, in: screen.visibleFrame), display: true)
        }
    }

    private func edges(at p: CGPoint) -> Set<CGRectEdge> {
        var result = Set<CGRectEdge>()
        let corner = (p.x < 21 || p.x > frame.width - 21) && (p.y < 21 || p.y > frame.height - 21)
        let band: CGFloat = corner ? 20 : 6
        if p.x < band { result.insert(.minXEdge) }
        if p.x >= frame.width - band { result.insert(.maxXEdge) }
        if p.y < band { result.insert(.minYEdge) }
        if p.y >= frame.height - band { result.insert(.maxYEdge) }
        return result
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            let hit = edges(at: event.locationInWindow)
            if !hit.isEmpty {
                beginAdjustment(event, edges: hit)
                return
            }
        case .leftMouseDragged where adjustment != nil:
            preview(at: convertPoint(toScreen: event.locationInWindow))
            return
        case .leftMouseUp where adjustment != nil:
            preview(at: convertPoint(toScreen: event.locationInWindow))
            finishAdjustment(commit: true)
            return
        case .keyDown where adjustment != nil && event.keyCode == 53:
            finishAdjustment(commit: false)
            return
        case .mouseMoved:
            let hit = edges(at: event.locationInWindow)
            if hit.count == 2 {
                if #available(macOS 15.0, *) {
                    let left = hit.contains(.minXEdge)
                    let top = hit.contains(.maxYEdge)
                    let position: NSCursor.FrameResizePosition =
                        top
                        ? (left ? .topLeft : .topRight) : (left ? .bottomLeft : .bottomRight)
                    NSCursor.frameResize(position: position, directions: .all).set()
                } else {
                    NSCursor.crosshair.set()
                }
                return
            }
            if !hit.isEmpty {
                (hit.contains(.maxXEdge) || hit.contains(.minXEdge) ? NSCursor.resizeLeftRight : .resizeUpDown)
                    .set()
                return
            }
        default: break
        }
        super.sendEvent(event)
    }

    func beginAdjustment(_ event: NSEvent, edges: Set<CGRectEdge>) {
        guard adjustment == nil else { return }
        adjustment = (convertPoint(toScreen: event.locationInWindow), edges, isKeyWindow)
        let box = NSPanel(
            contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        box.ignoresMouseEvents = true
        box.isOpaque = false
        box.backgroundColor = .clear
        box.hasShadow = false
        box.hidesOnDeactivate = false
        box.isReleasedWhenClosed = false
        box.level = NSWindow.Level(rawValue: level.rawValue + 1)
        box.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        let host = NSHostingView(rootView: FramePreview(size: frame.size))
        host.sizingOptions = []
        box.contentView = host
        box.alphaValue = alphaValue
        box.orderFrontRegardless()
        outline = box
        makeKey()
        if edges.isEmpty { NSCursor.closedHand.set() }
    }

    private func preview(at point: CGPoint) {
        guard let adjustment, let outline else { return }
        let destination = adjustment.edges.isEmpty ? NSScreen.screens.first { $0.frame.contains(point) } : screen
        guard let area = (destination ?? screen ?? NSScreen.main)?.visibleFrame else { return }
        let delta = CGSize(width: point.x - adjustment.origin.x, height: point.y - adjustment.origin.y)
        let rect = layout.preview(frame, edges: adjustment.edges, delta: delta, in: area).integral
        if outline.frame.size != rect.size {
            (outline.contentView as? NSHostingView<FramePreview>)?.rootView = FramePreview(size: rect.size)
        }
        outline.setFrame(rect, display: true)
    }

    func finishAdjustment(commit: Bool) {
        guard let adjustment, let outline else { return }
        if commit, outline.frame != frame {
            setFrame(outline.frame, display: true)
            preferences.set(NSStringFromRect(frame), forKey: key)
        }
        outline.orderOut(nil)
        self.outline = nil
        self.adjustment = nil
        NSCursor.arrow.set()
        if !adjustment.wasKey && layout == .live { resignKey() }
    }

    func editLive(_ enabled: Bool) {
        guard layout == .live else { return }
        editingLive = enabled
        if enabled {
            makeKey()
        } else if isKeyWindow && adjustment == nil {
            makeFirstResponder(nil)
            resignKey()
        }
    }

    override func orderOut(_ sender: Any?) {
        editLive(false)
        finishAdjustment(commit: false)
        super.orderOut(sender)
    }
}
