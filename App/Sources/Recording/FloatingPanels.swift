import AppKit
import SwiftUI

/// A borderless, transparent, always-on-top panel that doesn't steal focus.
final class FloatingPanel<Content: View>: NSPanel {
    init(rootView: Content, size: CGSize, movable: Bool = true) {
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        isFloatingPanel = true
        level = .floating
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        isMovableByWindowBackground = movable
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let host = NSHostingView(rootView: rootView)
        host.sizingOptions = []
        contentView = host
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// A grip that moves its window when dragged. SwiftUI content doesn't
/// reliably move a window by its background, so panels with buttons use this.
struct WindowDragHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> DragHandleView { DragHandleView() }
    func updateNSView(_ view: DragHandleView, context: Context) {}
}

final class DragHandleView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
}

/// The dotted grip drawn on movable panels.
struct DragGrip: View {
    var vertical = false

    var body: some View {
        Image(systemName: "ellipsis")
            .rotationEffect(.degrees(vertical ? 90 : 0))
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.white.opacity(0.55))
            .frame(width: vertical ? 16 : 44, height: vertical ? 30 : 14)
            .contentShape(Rectangle())
            .overlay(WindowDragHandle())
            .help("Drag to move")
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// The screen that matches a ScreenCaptureKit display id.
    static func with(displayID: CGDirectDisplayID) -> NSScreen? {
        screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID }
    }
}
