import AppKit
import Observation
import RecapCore
import SwiftUI

@Observable
final class BubbleState {
    var shape: BubbleShape
    var size: BubbleSize
    /// Camera only: the bubble becomes a framed preview of the video.
    var studioAspect: VideoAspect?
    /// Hover controls are hidden while recording because the bubble is captured.
    var isRecording = false

    init(shape: BubbleShape, size: BubbleSize, studioAspect: VideoAspect? = nil) {
        self.shape = shape
        self.size = size
        self.studioAspect = studioAspect
    }

    var frameSize: CGSize {
        if let studioAspect {
            let long = size.studioLongSide, r = CGFloat(studioAspect.ratio)
            return r >= 1 ? CGSize(width: long, height: (long / r).rounded()) : CGSize(width: (long * r).rounded(), height: long)
        }
        switch shape {
        case .circle, .roundedSquare: return CGSize(width: size.width, height: size.width)
        case .cutout: return CGSize(width: size.width, height: size.width * 4 / 3)
        }
    }
}

/// The on-screen camera window. It can be dragged to any display; it appears
/// in the video only while it's on the display being recorded (it's a real
/// window there, which the capture includes).
@MainActor
final class CameraBubble {
    let camera: CameraController
    let state: BubbleState
    private(set) var panel: FloatingPanel<CameraBubbleView>?
    private var acquired = false

    init(camera: CameraController, shape: BubbleShape, size: BubbleSize, studioAspect: VideoAspect? = nil) {
        self.camera = camera
        state = BubbleState(shape: shape, size: size, studioAspect: studioAspect)
        camera.shape = shape
        camera.studioAspect = studioAspect
    }

    var windowNumber: Int? { panel?.windowNumber }
    var frame: NSRect? { panel?.frame }

    /// Called when the user closes the bubble with its × button.
    var onClose: (() -> Void)?

    /// Shows the bubble at `origin` if that's on a screen, else in the
    /// bottom-left corner of `screen`, like Loom.
    func show(on screen: NSScreen, at origin: NSPoint? = nil, cameraID: String?) throws {
        try camera.acquire(deviceID: cameraID)
        acquired = true
        let view = CameraBubbleView(
            state: state, camera: camera,
            onLayoutChange: { [weak self] in self?.resize() },
            onClose: { [weak self] in self?.onClose?() }
        )
        let panel = FloatingPanel(rootView: view, size: state.frameSize)
        let size = state.frameSize
        updateDisplaySize()
        if let origin, NSScreen.screens.contains(where: { $0.frame.intersects(NSRect(origin: origin, size: size)) }) {
            panel.setFrameOrigin(origin)
        } else if state.studioAspect != nil {
            // The Camera only preview goes on the right, clear of the teleprompter.
            let visible = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: visible.maxX - size.width - 32, y: visible.midY - size.height / 2))
        } else {
            let visible = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: visible.minX + 32, y: visible.minY + 32))
        }
        panel.orderFrontRegardless()
        self.panel = panel
    }

    /// Moves the bubble onto `screen`, keeping its offset from the
    /// bottom-left corner and staying fully on screen.
    func move(to screen: NSScreen) {
        guard let panel else { return }
        let current = NSScreen.screens.first { $0.frame.contains(NSPoint(x: panel.frame.midX, y: panel.frame.midY)) } ?? panel.screen
        guard current != screen else { return }
        let from = current?.visibleFrame ?? screen.visibleFrame
        let to = screen.visibleFrame
        var origin = NSPoint(x: to.minX + (panel.frame.minX - from.minX), y: to.minY + (panel.frame.minY - from.minY))
        origin.x = min(max(to.minX, origin.x), to.maxX - panel.frame.width)
        origin.y = min(max(to.minY, origin.y), to.maxY - panel.frame.height)
        panel.setFrameOrigin(origin)
    }

    func setRecording(_ recording: Bool) {
        state.isRecording = recording
    }

    func hide() {
        if acquired { camera.release() }
        acquired = false
        camera.studioAspect = nil
        panel?.orderOut(nil)
        panel = nil
    }

    /// Asks for frames at exactly the bubble's size in screen pixels.
    private func updateDisplaySize() {
        let scale = NSScreen.screens.map(\.backingScaleFactor).max() ?? 2
        camera.displayLongSide = max(state.frameSize.width, state.frameSize.height) * scale
    }

    private func resize() {
        camera.shape = state.shape
        updateDisplaySize()
        guard let panel else { return }
        var frame = panel.frame
        let size = state.frameSize
        // Keep the bottom-left corner fixed.
        frame.size = size
        panel.setFrame(frame, display: true, animate: true)
    }
}

struct CameraBubbleView: View {
    @Bindable var state: BubbleState
    let camera: CameraController
    let onLayoutChange: () -> Void
    let onClose: () -> Void
    @State private var hovering = false

    var body: some View {
        ZStack(alignment: .bottom) {
            // Fully transparent pixels don't take clicks, so in cutout mode the
            // cleared background would be impossible to grab. A near-invisible
            // fill keeps the whole frame draggable before recording starts.
            if state.shape == .cutout && state.studioAspect == nil && !state.isRecording {
                Rectangle().fill(.black.opacity(hovering ? 0.12 : 0.01))
            }
            LayerView(layer: camera.layer)
                .clipShape(clipShape)
                .overlay(border)
                .shadow(color: .black.opacity(state.shape == .cutout && state.studioAspect == nil ? 0 : 0.35), radius: 8, y: 3)

            if hovering && !state.isRecording {
                controls.padding(8)
            }
        }
        .overlay(alignment: .topTrailing) {
            if hovering && !state.isRecording {
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .black.opacity(0.65))
                }
                .buttonStyle(.plain)
                .help("Hide camera")
                .padding(4)
            }
        }
        .frame(width: state.frameSize.width, height: state.frameSize.height)
        .onHover { hovering = $0 }
        .onChange(of: state.shape) { onLayoutChange() }
        .onChange(of: state.size) { onLayoutChange() }
    }

    private var clipShape: AnyShape {
        if state.studioAspect != nil { return AnyShape(RoundedRectangle(cornerRadius: 10, style: .continuous)) }
        switch state.shape {
        case .circle: return AnyShape(Circle())
        case .roundedSquare: return AnyShape(RoundedRectangle(cornerRadius: state.size.width * 0.12, style: .continuous))
        case .cutout: return AnyShape(Rectangle())
        }
    }

    @ViewBuilder private var border: some View {
        if state.studioAspect != nil {
            // Red while recording: this preview is what the video shows.
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(state.isRecording ? Color.red : .white.opacity(0.7), lineWidth: state.isRecording ? 3 : 1.5)
        } else {
            shapeBorder
        }
    }

    @ViewBuilder private var shapeBorder: some View {
        switch state.shape {
        case .circle: Circle().strokeBorder(.white.opacity(0.9), lineWidth: 3)
        case .roundedSquare: RoundedRectangle(cornerRadius: state.size.width * 0.12, style: .continuous).strokeBorder(.white.opacity(0.9), lineWidth: 3)
        case .cutout: EmptyView()
        }
    }

    private var controls: some View {
        HStack(spacing: 4) {
            if state.studioAspect == nil {
                ForEach(BubbleShape.allCases) { shape in
                    Button { state.shape = shape } label: {
                        Image(systemName: shape.symbol).frame(width: 22, height: 22)
                    }
                    .help(shape.label)
                    .buttonStyle(.plain)
                    .foregroundStyle(state.shape == shape ? Color.accentColor : .white)
                }
                Divider().frame(height: 16)
            }
            ForEach(BubbleSize.allCases) { size in
                Button { state.size = size } label: {
                    Text(size.rawValue.prefix(1).uppercased()).font(.caption.bold()).frame(width: 18, height: 22)
                }
                .buttonStyle(.plain)
                .foregroundStyle(state.size == size ? Color.accentColor : .white)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.black.opacity(0.65), in: Capsule())
    }
}

/// Hosts a CALayer whose contents the camera controller updates.
struct LayerView: NSViewRepresentable {
    let layer: CALayer
    /// Dragging the picture moves its window (the camera bubble).
    var movesWindow = true

    func makeNSView(context: Context) -> LayerHostView {
        let view = LayerHostView(hosted: layer)
        view.movesWindow = movesWindow
        return view
    }
    func updateNSView(_ view: LayerHostView, context: Context) {}
}

final class LayerHostView: NSView {
    let hosted: CALayer
    var movesWindow = true

    init(hosted: CALayer) {
        self.hosted = hosted
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(hosted)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // Dragging anywhere on the camera image moves the bubble, including
    // across displays.
    override var mouseDownCanMoveWindow: Bool { movesWindow }

    override func mouseDown(with event: NSEvent) {
        if movesWindow { window?.performDrag(with: event) } else { super.mouseDown(with: event) }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hosted.frame = bounds
        CATransaction.commit()
    }
}
