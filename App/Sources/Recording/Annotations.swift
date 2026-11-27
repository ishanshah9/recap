import AppKit
import Observation
import RecapCore
import SwiftUI

/// Zoom-style screen annotation while recording.
///
/// Two windows on the recorded display:
/// - the **canvas**: a transparent, full-screen panel the drawings live on.
///   It's the one Recap window (besides the camera) that the capture
///   includes, so drawings appear in the video. With the Mouse tool it lets
///   clicks through to the apps underneath.
/// - the **toolbox**: a small floating bar for tools, colors and sizes. Like
///   every other Recap control, it's left out of the video.
@MainActor
@Observable
final class AnnotationController {
    var tool: AnnotationTool = .mouse {
        didSet { applyTool() }
    }
    var color: AnnotationColor = .red
    var width: Double = 4
    /// Drawings fade away a few seconds after they're made.
    var fade = false
    private(set) var store = AnnotationStore()
    private(set) var isToolboxVisible = false

    static let widths: [Double] = [2, 4, 8]
    static let fadeLifetime: TimeInterval = 4
    static let laserLifetime: TimeInterval = 1.2

    @ObservationIgnored private var canvasPanel: NSPanel?
    @ObservationIgnored private var canvasView: AnnotationCanvasView?
    @ObservationIgnored private var toolboxPanel: NSPanel?
    @ObservationIgnored private var fadeTimer: Timer?

    /// Window number of the canvas, so the capture can include it.
    var canvasWindowNumber: Int? { canvasPanel?.windowNumber }

    // MARK: Lifecycle

    /// Puts the (empty, click-through) canvas over `screen`. Call before the
    /// capture starts so its window can be included.
    func attach(to screen: NSScreen) {
        detach()
        let panel = CanvasPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        // Above app windows and the camera bubble, below Recap's own controls.
        panel.level = Self.canvasLevel
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.acceptsMouseMovedEvents = true
        let view = AnnotationCanvasView(frame: NSRect(origin: .zero, size: screen.frame.size), controller: self)
        panel.contentView = view
        panel.setFrame(screen.frame, display: false)
        panel.orderFrontRegardless()
        canvasPanel = panel
        canvasView = view
        tool = .mouse
        applyTool()
    }

    func detach() {
        fadeTimer?.invalidate()
        fadeTimer = nil
        rememberToolboxPosition()
        toolboxPanel?.orderOut(nil)
        toolboxPanel = nil
        isToolboxVisible = false
        canvasPanel?.orderOut(nil)
        canvasPanel = nil
        canvasView = nil
        store = AnnotationStore()
        tool = .mouse
    }

    static let canvasLevel = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
    /// For the toolbox and recording controls, so they stay clickable above the canvas.
    static let controlsLevel = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)

    // MARK: Toolbox

    func toggleToolbox() {
        isToolboxVisible ? hideToolbox() : showToolbox()
    }

    static let toolboxSize = CGSize(width: 88, height: 352)
    private static let originKey = "annotationToolboxOrigin"

    func showToolbox() {
        guard let canvasPanel, toolboxPanel == nil else { return }
        let size = Self.toolboxSize
        let panel = FloatingPanel(rootView: AnnotationToolbox(controller: self), size: size)
        panel.level = Self.controlsLevel
        panel.setFrameOrigin(toolboxOrigin(size: size, canvas: canvasPanel.frame))
        panel.orderFrontRegardless()
        toolboxPanel = panel
        isToolboxVisible = true
        if tool == .mouse { tool = .pen }
    }

    /// Where the user last left the toolbox, if that's still fully on a
    /// screen's usable area; otherwise the left edge of the recorded screen,
    /// clear of the Dock and menu bar.
    private func toolboxOrigin(size: CGSize, canvas: NSRect) -> NSPoint {
        if let saved = UserDefaults.standard.string(forKey: Self.originKey).map(NSPointFromString) {
            let frame = NSRect(origin: saved, size: size)
            if NSScreen.screens.contains(where: { $0.visibleFrame.contains(frame) }) { return saved }
        }
        let screen = NSScreen.screens.first { $0.frame == canvas } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? canvas
        return NSPoint(x: visible.minX + 16, y: visible.midY - size.height / 2)
    }

    private func rememberToolboxPosition() {
        guard let origin = toolboxPanel?.frame.origin else { return }
        UserDefaults.standard.set(NSStringFromPoint(origin), forKey: Self.originKey)
    }

    func hideToolbox() {
        rememberToolboxPosition()
        toolboxPanel?.orderOut(nil)
        toolboxPanel = nil
        isToolboxVisible = false
        tool = .mouse
    }

    /// ⌥⇧A: start drawing with the pen, or go back to the mouse.
    func toggleDrawing() {
        guard canvasPanel != nil else { return }
        if tool.draws {
            tool = .mouse
        } else {
            showToolbox()
            tool = tool == .mouse ? .pen : tool
        }
    }

    // MARK: Editing

    func add(_ annotation: Annotation) {
        store.add(annotation)
        if annotation.lifetime != nil { startFadeTimer() }
        canvasView?.needsDisplay = true
    }

    func undo() { store.undo(); canvasView?.needsDisplay = true }
    func redo() { store.redo(); canvasView?.needsDisplay = true }
    func clear() { store.clear(); canvasView?.needsDisplay = true }

    /// Lifetime for a new drawing with the current settings.
    var lifetimeForNewDrawing: TimeInterval? {
        tool == .laser ? Self.laserLifetime : (fade ? Self.fadeLifetime : nil)
    }

    private func applyTool() {
        canvasPanel?.ignoresMouseEvents = !tool.draws
        canvasView?.toolChanged()
    }

    private func startFadeTimer() {
        guard fadeTimer == nil else { return }
        fadeTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { return timer.invalidate() }
                self.store.purgeExpired()
                self.canvasView?.needsDisplay = true
                if !self.store.hasFadingItems {
                    timer.invalidate()
                    self.fadeTimer = nil
                }
            }
        }
    }
}

// MARK: - Canvas

/// Borderless panels can't take keyboard input by default; the canvas needs
/// it for the text tool, Esc and ⌘Z. Being non-activating, it does so
/// without pulling Recap in front of the app you're demoing.
private final class CanvasPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class AnnotationCanvasView: NSView {
    private weak var controller: AnnotationController?
    /// The drawing in progress, shown live while dragging.
    private var draft: Annotation?
    private var dragStart: NSPoint?
    private var points: [CGPoint] = []
    private var textField: NSTextField?

    init(frame: NSRect, controller: AnnotationController) {
        self.controller = controller
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func toolChanged() {
        commitText()
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }

    override func resetCursorRects() {
        guard let tool = controller?.tool, tool.draws else { return }
        addCursorRect(bounds, cursor: tool == .text ? .iBeam : .crosshair)
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let controller else { return }
        let now = Date()
        for item in controller.store.items { Self.render(item, now: now) }
        if let draft { Self.render(draft, now: now) }
    }

    static func render(_ a: Annotation, now: Date) {
        let alpha = a.opacity * a.visibility(at: now)
        guard alpha > 0 else { return }
        let color = NSColor(srgbRed: a.color.red, green: a.color.green, blue: a.color.blue, alpha: alpha)

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        if a.glows {
            let glow = NSShadow()
            glow.shadowColor = color
            glow.shadowBlurRadius = a.width * 3
            glow.shadowOffset = .zero
            glow.set()
        }
        color.setStroke()
        color.setFill()

        switch a.shape {
        case .stroke(let pts):
            guard let first = pts.first else { return }
            let path = NSBezierPath()
            path.lineWidth = a.width
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.move(to: first)
            if pts.count == 1 {
                // A single click leaves a dot.
                NSBezierPath(ovalIn: NSRect(x: first.x - a.width / 2, y: first.y - a.width / 2, width: a.width, height: a.width)).fill()
                return
            }
            // Smooth through the midpoints of successive segments.
            for i in 1..<pts.count {
                let mid = CGPoint(x: (pts[i - 1].x + pts[i].x) / 2, y: (pts[i - 1].y + pts[i].y) / 2)
                path.curve(to: mid, controlPoint1: pts[i - 1], controlPoint2: pts[i - 1])
            }
            path.line(to: pts[pts.count - 1])
            path.stroke()

        case .arrow(let from, let to):
            let line = NSBezierPath()
            line.lineWidth = a.width
            line.lineCapStyle = .round
            line.move(to: from)
            line.line(to: to)
            line.stroke()
            let (l, r) = AnnotationGeometry.arrowHead(from: from, to: to, size: max(14, a.width * 4))
            let head = NSBezierPath()
            head.move(to: to)
            head.line(to: l)
            head.line(to: r)
            head.close()
            head.fill()

        case .rectangle(let rect):
            let path = NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4)
            path.lineWidth = a.width
            path.stroke()

        case .ellipse(let rect):
            let path = NSBezierPath(ovalIn: rect)
            path.lineWidth = a.width
            path.stroke()

        case .text(let string, let origin):
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: Self.fontSize(for: a.width), weight: .semibold),
                .foregroundColor: color,
            ]
            (string as NSString).draw(at: origin, withAttributes: attrs)
        }
    }

    static func fontSize(for width: Double) -> CGFloat { CGFloat(14 + width * 3) }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        guard let controller else { return }
        let p = convert(event.locationInWindow, from: nil)
        if controller.tool == .text {
            commitText()
            beginText(at: p)
            return
        }
        window?.makeKey()
        window?.makeFirstResponder(self)
        dragStart = p
        points = [p]
        draft = makeDraft(to: p, shift: event.modifierFlags.contains(.shift))
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragStart != nil else { return }
        let p = convert(event.locationInWindow, from: nil)
        points.append(p)
        draft = makeDraft(to: p, shift: event.modifierFlags.contains(.shift))
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let controller, dragStart != nil, var finished = draft else { return }
        if case .stroke(let pts) = finished.shape {
            finished.shape = .stroke(AnnotationGeometry.thinned(pts, minDistance: 1.5))
        }
        finished.createdAt = Date()
        // Ignore an accidental click with a shape tool.
        if let start = dragStart, !(isShapeTool(controller.tool) && hypot(start.x - points.last!.x, start.y - points.last!.y) < 4) {
            controller.add(finished)
        }
        draft = nil
        dragStart = nil
        points = []
        needsDisplay = true
    }

    private func isShapeTool(_ tool: AnnotationTool) -> Bool {
        tool == .arrow || tool == .rectangle || tool == .ellipse
    }

    private func makeDraft(to p: CGPoint, shift: Bool) -> Annotation? {
        guard let controller, let start = dragStart else { return nil }
        let shape: Annotation.Shape
        switch controller.tool {
        case .pen, .highlighter, .laser: shape = .stroke(points)
        case .arrow: shape = .arrow(from: start, to: p)
        case .rectangle: shape = .rectangle(AnnotationGeometry.rect(from: start, to: p, square: shift))
        case .ellipse: shape = .ellipse(AnnotationGeometry.rect(from: start, to: p, square: shift))
        case .mouse, .text: return nil
        }
        let highlighter = controller.tool == .highlighter
        let laser = controller.tool == .laser
        return Annotation(
            shape: shape,
            color: controller.color,
            width: highlighter ? controller.width * 4 : (laser ? 3 : controller.width),
            opacity: highlighter ? 0.35 : 1,
            glows: laser,
            lifetime: controller.lifetimeForNewDrawing
        )
    }

    // MARK: Text

    private func beginText(at point: CGPoint) {
        guard let controller else { return }
        let size = Self.fontSize(for: controller.width)
        let field = NSTextField(frame: NSRect(x: point.x, y: point.y - size * 0.3, width: 600, height: size * 1.5))
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: size, weight: .semibold)
        field.textColor = NSColor(srgbRed: controller.color.red, green: controller.color.green, blue: controller.color.blue, alpha: 1)
        field.placeholderString = "Type, then Return"
        field.target = self
        field.action = #selector(textReturned)
        addSubview(field)
        window?.makeKey()
        window?.makeFirstResponder(field)
        textField = field
    }

    @objc private func textReturned() { commitText() }

    /// Turns the text being typed into an annotation (or drops it if empty).
    func commitText() {
        guard let field = textField else { return }
        textField = nil
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let origin = CGPoint(x: field.frame.minX + 2, y: field.frame.minY + field.frame.height * 0.1)
        field.removeFromSuperview()
        guard let controller, !text.isEmpty else { return }
        controller.add(Annotation(
            shape: .text(text, at: origin), color: controller.color, width: controller.width,
            lifetime: controller.fade ? AnnotationController.fadeLifetime : nil
        ))
    }

    // MARK: Keys

    override func keyDown(with event: NSEvent) {
        guard let controller else { return super.keyDown(with: event) }
        let cmd = event.modifierFlags.contains(.command)
        switch (event.keyCode, cmd) {
        case (53, _): controller.tool = .mouse                    // Esc: back to the mouse
        case (6, true) where event.modifierFlags.contains(.shift): controller.redo()  // ⇧⌘Z
        case (6, true): controller.undo()                         // ⌘Z
        default: super.keyDown(with: event)
        }
    }
}

// MARK: - Toolbox

struct AnnotationToolbox: View {
    @Bindable var controller: AnnotationController

    private struct ToolButton: Identifiable {
        let tool: AnnotationTool
        let symbol: String
        let help: String
        var id: String { tool.rawValue }
    }

    private let tools: [ToolButton] = [
        ToolButton(tool: .mouse, symbol: "cursorarrow", help: "Mouse (Esc): click through to your apps"),
        ToolButton(tool: .pen, symbol: "pencil.tip", help: "Pen"),
        ToolButton(tool: .highlighter, symbol: "highlighter", help: "Highlighter"),
        ToolButton(tool: .arrow, symbol: "arrow.up.right", help: "Arrow"),
        ToolButton(tool: .rectangle, symbol: "rectangle", help: "Box (Shift for square)"),
        ToolButton(tool: .ellipse, symbol: "circle", help: "Oval (Shift for circle)"),
        ToolButton(tool: .text, symbol: "textformat", help: "Text"),
        ToolButton(tool: .laser, symbol: "wand.and.rays", help: "Laser pointer (fades by itself)"),
    ]

    private let twoColumns = [GridItem(.fixed(32), spacing: 4), GridItem(.fixed(32), spacing: 4)]
    private let threeColumns = Array(repeating: GridItem(.fixed(20), spacing: 6), count: 3)

    var body: some View {
        VStack(spacing: 8) {
            DragGrip()

            LazyVGrid(columns: twoColumns, spacing: 4) {
                ForEach(tools) { item in
                    Button { controller.tool = item.tool } label: {
                        Image(systemName: item.symbol).frame(width: 32, height: 28)
                    }
                    .help(item.help)
                    .background(controller.tool == item.tool ? Color.white.opacity(0.22) : .clear, in: RoundedRectangle(cornerRadius: 6))
                }
            }

            separator

            LazyVGrid(columns: threeColumns, spacing: 6) {
                ForEach(AnnotationColor.palette, id: \.self) { c in
                    Button { controller.color = c; if !controller.tool.draws { controller.tool = .pen } } label: {
                        Circle()
                            .fill(Color(.sRGB, red: c.red, green: c.green, blue: c.blue))
                            .frame(width: 18, height: 18)
                            .overlay(Circle().strokeBorder(.white, lineWidth: controller.color == c ? 2.5 : 0.5))
                    }
                }
            }

            separator

            HStack(spacing: 4) {
                ForEach(AnnotationController.widths, id: \.self) { w in
                    Button { controller.width = w } label: {
                        Circle().fill(.white).frame(width: w + 3, height: w + 3).frame(width: 20, height: 20)
                    }
                    .help("Line width")
                    .background(controller.width == w ? Color.white.opacity(0.22) : .clear, in: RoundedRectangle(cornerRadius: 4))
                }
            }

            separator

            LazyVGrid(columns: twoColumns, spacing: 4) {
                Toggle(isOn: $controller.fade) { Image(systemName: "timer").frame(width: 32, height: 24) }
                    .toggleStyle(.button)
                    .help("Fade drawings after \(Int(AnnotationController.fadeLifetime)) seconds")
                Button { controller.undo() } label: { Image(systemName: "arrow.uturn.backward").frame(width: 32, height: 24) }
                    .help("Undo (⌘Z)")
                    .disabled(!controller.store.canUndo)
                Button { controller.clear() } label: { Image(systemName: "trash").frame(width: 32, height: 24) }
                    .help("Clear all (⌥⇧C)")
                Button { controller.hideToolbox() } label: { Image(systemName: "xmark").frame(width: 32, height: 24) }
                    .help("Close the toolbox (⌥⇧A to reopen)")
            }
        }
        .buttonStyle(.plain)
        .font(.system(size: 14, weight: .medium))
        .foregroundStyle(.white)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var separator: some View {
        Rectangle().fill(.white.opacity(0.25)).frame(width: 64, height: 1)
    }
}
