import AppKit
import SwiftUI

/// Part of a display to record, in that display's points with a top-left
/// origin (what ScreenCaptureKit's `sourceRect` expects).
struct CaptureRegion: Codable, Equatable {
    var displayID: CGDirectDisplayID
    var rect: CGRect

    /// The region in global AppKit coordinates (bottom-left origin) for `screen`.
    func globalFrame(on screen: NSScreen) -> NSRect {
        NSRect(
            x: screen.frame.minX + rect.minX,
            y: screen.frame.minY + (screen.frame.height - rect.maxY),
            width: rect.width, height: rect.height
        )
    }

    /// Converts a rect in a full-screen overlay view (bottom-left origin) to a region.
    init(displayID: CGDirectDisplayID, viewRect r: NSRect, screenHeight: CGFloat) {
        self.displayID = displayID
        self.rect = CGRect(x: r.minX, y: screenHeight - r.maxY, width: r.width, height: r.height).integral
    }

    init(displayID: CGDirectDisplayID, rect: CGRect) {
        self.displayID = displayID
        self.rect = rect
    }
}

// MARK: - Selection overlay

/// Dims a display and lets the user drag out the area to record.
/// Return keeps the previous area, Esc cancels.
@MainActor
final class RegionSelector {
    private var window: SelectionWindow?
    private var completion: ((CaptureRegion?) -> Void)?

    func begin(on screen: NSScreen, displayID: CGDirectDisplayID, previous: CaptureRegion?, completion: @escaping (CaptureRegion?) -> Void) {
        self.completion = completion
        let view = SelectionView(frame: NSRect(origin: .zero, size: screen.frame.size))
        if let previous, previous.displayID == displayID {
            view.selection = NSRect(
                x: previous.rect.minX, y: screen.frame.height - previous.rect.maxY,
                width: previous.rect.width, height: previous.rect.height
            )
        }
        view.onFinish = { [weak self] rect in
            self?.finish(rect.map { CaptureRegion(displayID: displayID, viewRect: $0, screenHeight: screen.frame.height) })
        }
        let window = SelectionWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.level = .screenSaver
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.contentView = view
        window.setFrame(screen.frame, display: true)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        NSCursor.crosshair.push()
        self.window = window
    }

    private func finish(_ region: CaptureRegion?) {
        NSCursor.pop()
        window?.orderOut(nil)
        window = nil
        let completion = self.completion
        self.completion = nil
        completion?(region)
    }
}

private final class SelectionWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

private final class SelectionView: NSView {
    var selection: NSRect?
    var onFinish: ((NSRect?) -> Void)?
    private var dragStart: NSPoint?

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.4).setFill()
        bounds.fill()
        if let selection {
            NSColor.clear.setFill()
            selection.fill(using: .copy)
            let border = NSBezierPath(rect: selection.insetBy(dx: -1, dy: -1))
            border.lineWidth = 2
            NSColor.systemRed.setStroke()
            border.stroke()
            let label = "\(Int(selection.width)) × \(Int(selection.height))" as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.white,
                .backgroundColor: NSColor.black.withAlphaComponent(0.6),
            ]
            label.draw(at: NSPoint(x: selection.minX + 4, y: max(4, selection.minY - 20)), withAttributes: attrs)
        }
        let hint = (selection == nil
            ? "Drag to select the area to record  ·  Esc to cancel"
            : "Drag to select a new area  ·  Return to use this one  ·  Esc to cancel") as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let size = hint.size(withAttributes: attrs)
        let pill = NSRect(x: bounds.midX - size.width / 2 - 14, y: bounds.maxY - 90, width: size.width + 28, height: size.height + 14)
        NSColor.black.withAlphaComponent(0.7).setFill()
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
        hint.draw(at: NSPoint(x: pill.minX + 14, y: pill.minY + 7), withAttributes: attrs)
    }

    override func mouseDown(with event: NSEvent) {
        dragStart = convert(event.locationInWindow, from: nil)
        selection = nil
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart else { return }
        let p = convert(event.locationInWindow, from: nil)
        selection = NSRect(x: min(start.x, p.x), y: min(start.y, p.y), width: abs(p.x - start.x), height: abs(p.y - start.y))
            .intersection(bounds)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        dragStart = nil
        // A click without a real drag isn't a selection.
        guard let selection, selection.width >= 80, selection.height >= 60 else {
            self.selection = nil
            needsDisplay = true
            return
        }
        onFinish?(selection)
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: onFinish?(nil)                                      // Esc
        case 36, 76: if let selection { onFinish?(selection) }       // Return, Enter
        default: super.keyDown(with: event)
        }
    }
}

// MARK: - Outline while an area is chosen

/// A dashed outline just outside the chosen area, plus a small toolbar
/// beneath it before recording. Both are Recap windows, which the capture
/// excludes, and the outline sits outside the recorded pixels anyway.
@MainActor
final class RegionOutline {
    private var outline: NSPanel?
    private var toolbar: NSPanel?

    func show(_ region: CaptureRegion, on screen: NSScreen, recording: Bool, onRecord: @escaping () -> Void, onChange: @escaping () -> Void, onClear: @escaping () -> Void) {
        hide()
        let frame = region.globalFrame(on: screen).insetBy(dx: -4, dy: -4)
        let outline = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        outline.isOpaque = false
        outline.backgroundColor = .clear
        outline.hasShadow = false
        outline.ignoresMouseEvents = true
        outline.level = .floating
        outline.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        outline.contentView = NSHostingView(rootView:
            RoundedRectangle(cornerRadius: 3)
                .strokeBorder(recording ? Color.red : Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8, 5]))
        )
        outline.orderFrontRegardless()
        self.outline = outline

        guard !recording else { return }
        let size = CGSize(width: 330, height: 40)
        var origin = NSPoint(x: frame.midX - size.width / 2, y: frame.minY - size.height - 8)
        if origin.y < screen.visibleFrame.minY { origin.y = frame.minY + 8 }  // no room below: tuck inside
        let toolbar = FloatingPanel(rootView: RegionToolbar(onRecord: onRecord, onChange: onChange, onClear: onClear), size: size, movable: false)
        toolbar.setFrameOrigin(origin)
        toolbar.orderFrontRegardless()
        self.toolbar = toolbar
    }

    func hide() {
        outline?.orderOut(nil)
        toolbar?.orderOut(nil)
        outline = nil
        toolbar = nil
    }
}

private struct RegionToolbar: View {
    let onRecord: () -> Void
    let onChange: () -> Void
    let onClear: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onRecord) {
                Label("Record this area", systemImage: "record.circle.fill").foregroundStyle(.red)
            }
            Button("Change", action: onChange)
            Button("Full screen", action: onClear)
        }
        .buttonStyle(.plain)
        .font(.callout.weight(.medium))
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.8), in: Capsule())
    }
}
