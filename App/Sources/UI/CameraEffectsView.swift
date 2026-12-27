import AppKit
import RecapCore
import SwiftUI
import UniformTypeIdentifiers

/// Zoom-style video settings with a live preview: background, touch-up,
/// lighting and color. Changes apply immediately to the camera bubble and to
/// Camera only recordings.
struct CameraEffectsView: View {
    @Environment(AppModel.self) private var model
    @State private var error: String?

    private var camera: CameraController { model.recorder.camera }

    private var effects: Binding<CameraEffects> {
        Binding(get: { model.settings.cameraEffects }, set: { model.settings.cameraEffects = $0 })
    }

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            VStack(spacing: 8) {
                LayerView(layer: camera.previewLayer, movesWindow: false)
                    .frame(width: 480, height: 270)
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                cameraStatus
                if let error {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
                Text("Tip: face a window or lamp. Effects help, but light from the front helps most.")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(width: 480)
                    .multilineTextAlignment(.center)
            }

            Form {
                Section("Background") { backgroundPicker }

                Section("Appearance") {
                    slider("Touch up", value: effects.touchUp, help: "Softens skin on your face.")
                    lowLightRow
                    slider("Studio light", value: effects.studioLight, help: "Brightens your face and gently darkens the edges.")
                    HStack {
                        Text("Warmth")
                        Slider(value: effects.warmth, in: -1...1)
                        Button("Reset") { model.settings.cameraEffects.warmth = 0 }.buttonStyle(.link)
                    }
                    Picker("Look", selection: effects.look) {
                        ForEach(CameraEffects.Look.allCases) { Text($0.label).tag($0) }
                    }
                }

                Section("Camera") {
                    Picker("Picture size", selection: effects.resolution) {
                        Text("Best available").tag(String?.none)
                        ForEach(camera.status.formats, id: \.name) { Text($0.name).tag(Optional($0.name)) }
                    }
                    Text("If the biggest size looks blocky, try the next one down. Some webcams stretch a smaller picture.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Mirror my video", isOn: effects.mirror)
                    Text("Turn off so text behind you reads correctly in the recording.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Keep me centered (Camera only)", isOn: effects.autoFrame)
                }

                HStack {
                    Spacer()
                    Button("Reset all") { model.settings.cameraEffects = CameraEffects() }
                }
            }
            .formStyle(.grouped)
            .frame(width: 380)
        }
        .padding(20)
        .onAppear(perform: startPreview)
        .onDisappear(perform: stopPreview)
    }

    /// The measured size and speed of the camera's picture.
    @ViewBuilder private var cameraStatus: some View {
        if let size = camera.status.resolution, let rate = camera.status.frameRate {
            Text("Your camera is delivering \(Int(size.width))×\(Int(size.height)) at \(Int(rate.rounded())) fps")
                .font(.caption).foregroundStyle(.secondary)
            if rate < 24 {
                Label("That's slow enough to look choppy. Webcams slow down in the dark, so add light, or pick a smaller size.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
                    .frame(width: 480)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let used = camera.status.usedFrameRate, used < rate * 0.85 {
                Label("Recap can only use \(Int(used.rounded())) of those frames each second with these settings. Pick a smaller picture size, or turn off the background or touch up.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
                    .frame(width: 480)
                    .fixedSize(horizontal: false, vertical: true)
            } else if size.height < 1000 {
                Label("This is below 1080p, so video of you will look soft, especially vertical video.", systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Preview

    @State private var acquired = false

    private func startPreview() {
        camera.previewEnabled = true
        do {
            try camera.acquire(deviceID: model.recorder.options.cameraID)
            acquired = true
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func stopPreview() {
        camera.previewEnabled = false
        if acquired { camera.release() }
        acquired = false
    }

    // MARK: Controls

    private func slider(_ title: String, value: Binding<Double>, help: String) -> some View {
        HStack {
            Text(title)
            Slider(value: value, in: 0...1)
        }
        .help(help)
    }

    private var lowLightRow: some View {
        let mode = Binding<Int>(
            get: {
                switch model.settings.cameraEffects.lowLight {
                case .off: 0
                case .auto: 1
                case .manual: 2
                }
            },
            set: { i in
                model.settings.cameraEffects.lowLight = i == 0 ? .off : i == 1 ? .auto : .manual(0.5)
            }
        )
        let amount = Binding<Double>(
            get: { if case .manual(let v) = model.settings.cameraEffects.lowLight { v } else { 0.5 } },
            set: { model.settings.cameraEffects.lowLight = .manual($0) }
        )
        return VStack(alignment: .leading) {
            Picker("Adjust for low light", selection: mode) {
                Text("Off").tag(0)
                Text("Auto").tag(1)
                Text("Manual").tag(2)
            }
            if mode.wrappedValue == 2 {
                Slider(value: amount, in: 0...1)
            }
        }
        .help("Brightens a dark room and reduces the grainy noise cheap webcams add.")
    }

    private var backgroundPicker: some View {
        let current = model.settings.cameraEffects.background
        let columns = Array(repeating: GridItem(.fixed(64), spacing: 8), count: 5)
        return VStack(alignment: .leading, spacing: 10) {
            LazyVGrid(columns: columns, spacing: 8) {
                tile("None", selected: current == .none) { model.settings.cameraEffects.background = .none } content: {
                    Image(systemName: "circle.slash").font(.title2)
                }
                tile("Blur", selected: current == .blur(strength: 0.3)) { model.settings.cameraEffects.background = .blur(strength: 0.3) } content: {
                    Image(systemName: "drop").font(.title2)
                }
                tile("Strong", selected: current == .blur(strength: 1)) { model.settings.cameraEffects.background = .blur(strength: 1) } content: {
                    Image(systemName: "drop.fill").font(.title2)
                }
                ForEach(Array(CameraEffects.gradients.enumerated()), id: \.offset) { i, g in
                    tile(g.name, selected: current == .gradient(index: i)) { model.settings.cameraEffects.background = .gradient(index: i) } content: {
                        LinearGradient(colors: [color(g.top), color(g.bottom)], startPoint: .top, endPoint: .bottom)
                    }
                }
                tile("Image…", selected: { if case .image = current { true } else { false } }()) { chooseImage() } content: {
                    if case .image(let path) = current, let img = NSImage(contentsOfFile: path) {
                        Image(nsImage: img).resizable().scaledToFill()
                    } else {
                        Image(systemName: "photo").font(.title2)
                    }
                }
            }
            HStack {
                ColorPicker("Solid color", selection: Binding(
                    get: {
                        if case .color(let c) = current { return color(c) }
                        return Color.green
                    },
                    set: { model.settings.cameraEffects.background = .color(annotationColor($0)) }
                ), supportsOpacity: false)
                if case .color = current { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
        }
    }

    private func tile<Content: View>(_ name: String, selected: Bool, action: @escaping () -> Void, @ViewBuilder content: () -> Content) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                content()
                    .frame(width: 60, height: 40)
                    .background(.quaternary)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2.5))
                Text(name).font(.caption2).lineLimit(1)
            }
        }
        .buttonStyle(.plain)
    }

    private func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a background image. Landscape photos work best."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            // Keep a copy so the background survives the original moving.
            let folder = SettingsStore.defaultURL.deletingLastPathComponent().appendingPathComponent("Backgrounds", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appendingPathComponent("\(UUID().uuidString).\(url.pathExtension.isEmpty ? "jpg" : url.pathExtension)")
            try FileManager.default.copyItem(at: url, to: copy)
            model.settings.cameraEffects.background = .image(path: copy.path)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func color(_ c: AnnotationColor) -> Color {
        Color(.sRGB, red: c.red, green: c.green, blue: c.blue)
    }

    private func annotationColor(_ color: Color) -> AnnotationColor {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? .green
        return AnnotationColor(red: Double(ns.redComponent), green: Double(ns.greenComponent), blue: Double(ns.blueComponent))
    }
}
