import AVFoundation
import RecapCore
import ScreenCaptureKit
import SwiftUI

/// The menu bar popover: pick sources, camera style and script, then record.
struct MenuBarContent: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @State private var displays: [SCDisplay] = []
    @State private var showScript = false

    private var recorder: RecordingCoordinator { model.recorder }

    var body: some View {
        @Bindable var recorder = model.recorder
        VStack(alignment: .leading, spacing: 12) {
            if recorder.isRecording {
                recordingControls
            } else {
                Picker("Screen", selection: $recorder.options.displayID) {
                    ForEach(displays, id: \.displayID) { d in
                        Text(Self.name(for: d)).tag(Optional(d.displayID))
                    }
                }

                Picker("Record", selection: Binding(
                    get: { recorder.isCameraOnly ? 2 : (recorder.region != nil ? 1 : 0) },
                    set: { mode in
                        switch mode {
                        case 1:
                            recorder.setCameraOnly(nil)
                            recorder.selectArea()
                        case 2:
                            recorder.setCameraOnly(recorder.options.preferredCameraAspect ?? .vertical)
                        default:
                            recorder.setCameraOnly(nil)
                            recorder.useFullScreen()
                        }
                    }
                )) {
                    Text("Full screen").tag(0)
                    Text("Part of screen").tag(1)
                    Text("Camera only").tag(2)
                }
                .pickerStyle(.segmented)

                if recorder.isCameraOnly {
                    Picker("Shape", selection: Binding(
                        get: { recorder.options.cameraOnlyAspect ?? .vertical },
                        set: { recorder.setCameraOnly($0) }
                    )) {
                        ForEach(VideoAspect.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text("Records just you, at \((recorder.options.cameraOnlyAspect ?? .vertical).label). 1080p, with your camera effects.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else {
                    Picker("Area shape", selection: $recorder.options.regionAspect) {
                        Text("Free").tag(VideoAspect?.none)
                        ForEach(VideoAspect.allCases) { Text($0.rawValue).tag(Optional($0)) }
                    }
                    .help("Lock Part of screen to a shape, e.g. 9:16 for Shorts")
                }
                if let region = recorder.region {
                    HStack {
                        Text("Area: \(Int(region.rect.width)) × \(Int(region.rect.height))")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Change area…") { recorder.selectArea() }.buttonStyle(.link).font(.caption)
                    }
                }

                if !recorder.isCameraOnly {
                    Toggle("Include camera", isOn: $recorder.options.cameraEnabled)
                }
                if recorder.options.cameraEnabled || recorder.isCameraOnly {
                    Picker("Camera", selection: $recorder.options.cameraID) {
                        Text("Default").tag(String?.none)
                        ForEach(CameraController.cameras, id: \.uniqueID) { Text($0.localizedName).tag(Optional($0.uniqueID)) }
                    }
                    .labelsHidden()
                    if !recorder.isCameraOnly {
                        Picker("Shape", selection: $recorder.options.shape) {
                            ForEach(BubbleShape.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                    Picker("Size", selection: $recorder.options.size) {
                        ForEach(BubbleSize.allCases) { Text($0.rawValue.capitalized).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    Button {
                        recorder.toggleCameraPreview()
                    } label: {
                        Label(recorder.isShowingCamera ? "Hide Camera" : "See Camera",
                              systemImage: recorder.isShowingCamera ? "video.slash" : "video")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                    Button {
                        openWindow(id: WindowID.effects)
                        NSApp.activate()
                    } label: {
                        Label("Camera effects…", systemImage: "camera.filters").frame(maxWidth: .infinity)
                    }
                    .help("Background, touch up, low light, studio light")
                    if !recorder.isCameraOnly {
                        Text("Drag the camera anywhere. It's only in the video while it's inside the screen or area being recorded.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }

                Picker("Microphone", selection: $recorder.options.microphoneID) {
                    Text("Default").tag(String?.none)
                    ForEach(RecordingCoordinator.microphones, id: \.uniqueID) { Text($0.localizedName).tag(Optional($0.uniqueID)) }
                }
                if !recorder.isCameraOnly {
                    Toggle("Record system audio", isOn: $recorder.options.captureSystemAudio)
                }

                Divider()
                Toggle("Teleprompter", isOn: $recorder.options.teleprompterEnabled)
                if recorder.options.teleprompterEnabled {
                    TextEditor(text: $recorder.options.script)
                        .font(.body)
                        .frame(height: 140)
                        .overlay(alignment: .topLeading) {
                            if recorder.options.script.isEmpty {
                                Text("Paste your script. It scrolls as you speak and isn't recorded.")
                                    .foregroundStyle(.tertiary).padding(6).allowsHitTesting(false)
                            }
                        }
                        .border(.separator)
                }

                if let error = recorder.error {
                    Text(error).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }

                Button {
                    Task { await recorder.start() }
                } label: {
                    Label("Start recording", systemImage: "record.circle").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                Text("⌥⇧R start/stop · ⌥⇧P pause · ⌥⇧A draw").font(.caption).foregroundStyle(.secondary)
            }

            Divider()
            HStack {
                Button("Library") { openWindow(id: WindowID.library); NSApp.activate() }
                Spacer()
                Button("Settings…") { openSettings(); NSApp.activate() }
                Button("Quit") { NSApp.terminate(nil) }
            }
            .buttonStyle(.borderless)
        }
        .padding(16)
        .frame(width: 390)
        .task {
            WindowOpener.openWindow = openWindow
            displays = (try? await RecordingCoordinator.displays()) ?? []
            if recorder.options.displayID == nil { recorder.options.displayID = displays.first?.displayID }
            if displays.isEmpty { recorder.error = CaptureError.permissionDenied.localizedDescription }
        }
        .onChange(of: recorder.options.displayID) { recorder.displayChanged() }
        .onChange(of: recorder.options.cameraID) { recorder.cameraChanged() }
        .onChange(of: recorder.options.shape) { recorder.updatePreviewStyle() }
        .onChange(of: recorder.options.size) { recorder.updatePreviewStyle() }
        .onChange(of: recorder.options.cameraEnabled) { _, on in if !on { recorder.hidePreview() } }
    }

    private var recordingControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(recorder.phase == .paused ? "Paused" : "Recording", systemImage: "record.circle.fill")
                .foregroundStyle(recorder.phase == .paused ? .orange : .red)
            Text(TimeFormat.clock(recorder.elapsed)).font(.system(.largeTitle, design: .monospaced))
            HStack {
                Button(recorder.phase == .paused ? "Resume" : "Pause") { recorder.togglePause() }
                Button("Finish") { Task { await recorder.stop() } }.buttonStyle(.borderedProminent)
                Button("Discard", role: .destructive) { Task { await recorder.cancel() } }
            }
        }
    }

    static func name(for display: SCDisplay) -> String {
        NSScreen.with(displayID: display.displayID)?.localizedName ?? "Display \(display.displayID)"
    }
}
