import AppKit
import Observation
import SwiftUI

@Observable
final class BubbleState {
    var shape: BubbleShape
    var size: BubbleSize
    /// Hover controls are hidden while recording because the bubble is captured.
    var isRecording = false

    init(shape: BubbleShape, size: BubbleSize) {
        self.shape = shape
        self.size = size
    }

    var frameSize: CGSize {
        switch shape {
        case .circle, .roundedSquare: CGSize(width: size.width, height: size.width)
        case .cutout: CGSize(width: size.width, height: size.width * 4 / 3)
        }
    }
}

/// The on-screen camera window. It's a real window on the recorded display,
/// so ScreenCaptureKit captures it like Loom's bubble.
@MainActor
final class CameraBubble {
    let camera = CameraController()
    let state: BubbleState
    private(set) var panel: FloatingPanel<CameraBubbleView>?

    init(shape: BubbleShape, size: BubbleSize) {
        state = BubbleState(shape: shape, size: size)
        camera.shape = shape
    }

    var windowNumber: Int? { panel?.windowNumber }

    func show(on screen: NSScreen, cameraID: String?) throws {
        try camera.start(deviceID: cameraID)
        let view = CameraBubbleView(state: state, camera: camera) { [weak self] in self?.resize() }
        let panel = FloatingPanel(rootView: view, size: state.frameSize)
        // Bottom-left corner, like Loom.
        let visible = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: visible.minX + 32, y: visible.minY + 32))
        panel.orderFrontRegardless()
        self.panel = panel
    }

    func setRecording(_ recording: Bool) {
        state.isRecording = recording
    }

    func hide() {
        camera.stop()
        panel?.orderOut(nil)
        panel = nil
    }

    private func resize() {
        camera.shape = state.shape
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
    @State private var hovering = false

    var body: some View {
        ZStack(alignment: .bottom) {
            LayerView(layer: camera.layer)
                .clipShape(clipShape)
                .overlay(border)
                .shadow(color: .black.opacity(state.shape == .cutout ? 0 : 0.35), radius: 8, y: 3)

            if hovering && !state.isRecording {
                controls.padding(8)
            }
        }
        .frame(width: state.frameSize.width, height: state.frameSize.height)
        .onHover { hovering = $0 }
        .onChange(of: state.shape) { onLayoutChange() }
        .onChange(of: state.size) { onLayoutChange() }
    }

    private var clipShape: AnyShape {
        switch state.shape {
        case .circle: AnyShape(Circle())
        case .roundedSquare: AnyShape(RoundedRectangle(cornerRadius: state.size.width * 0.12, style: .continuous))
        case .cutout: AnyShape(Rectangle())
        }
    }

    @ViewBuilder private var border: some View {
        switch state.shape {
        case .circle: Circle().strokeBorder(.white.opacity(0.9), lineWidth: 3)
        case .roundedSquare: RoundedRectangle(cornerRadius: state.size.width * 0.12, style: .continuous).strokeBorder(.white.opacity(0.9), lineWidth: 3)
        case .cutout: EmptyView()
        }
    }

    private var controls: some View {
        HStack(spacing: 4) {
            ForEach(BubbleShape.allCases) { shape in
                Button { state.shape = shape } label: {
                    Image(systemName: shape.symbol).frame(width: 22, height: 22)
                }
                .help(shape.label)
                .buttonStyle(.plain)
                .foregroundStyle(state.shape == shape ? Color.accentColor : .white)
            }
            Divider().frame(height: 16)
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

    func makeNSView(context: Context) -> LayerHostView { LayerHostView(hosted: layer) }
    func updateNSView(_ view: LayerHostView, context: Context) {}
}

final class LayerHostView: NSView {
    let hosted: CALayer

    init(hosted: CALayer) {
        self.hosted = hosted
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(hosted)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hosted.frame = bounds
        CATransaction.commit()
    }
}
