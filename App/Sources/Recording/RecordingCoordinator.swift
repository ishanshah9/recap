import AVFoundation
import Observation
import RecapCore
import ScreenCaptureKit
import SwiftUI

struct RecordingOptions: Codable, Equatable {
    var displayID: CGDirectDisplayID?
    var cameraEnabled = true
    var cameraID: String?
    var microphoneID: String?
    var shape: BubbleShape = .circle
    var size: BubbleSize = .medium
    var captureSystemAudio = true
    var teleprompterEnabled = false
    var script = ""
    /// The last area picked with "Part of screen", offered again next time.
    var lastRegion: CaptureRegion?
    /// Shape to lock "Part of screen" to (nil = free).
    var regionAspect: VideoAspect?
    /// Set when recording just the camera (no screen), at this shape.
    var cameraOnlyAspect: VideoAspect?
    /// Remembered shape for Camera only, so switching back keeps it.
    var preferredCameraAspect: VideoAspect?

    static let key = "recordingOptions"

    static func load() -> RecordingOptions {
        guard let data = UserDefaults.standard.data(forKey: key),
              let o = try? JSONDecoder().decode(RecordingOptions.self, from: data) else { return RecordingOptions() }
        return o
    }

    func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }
}

@MainActor
@Observable
final class RecordingCoordinator {
    enum Phase: Equatable {
        case idle
        case countdown(Int)
        case recording
        case paused
        case finishing
    }

    private(set) var phase: Phase = .idle
    private(set) var elapsed: TimeInterval = 0
    var options = RecordingOptions.load() {
        didSet { options.save() }
    }
    var error: String?

    var isRecording: Bool { phase != .idle }

    /// Area for the next recording; nil records the whole screen (the
    /// default). It resets to the whole screen after each recording.
    private(set) var region: CaptureRegion?
    private let regionSelector = RegionSelector()
    private let regionOutline = RegionOutline()

    /// Whether the camera preview is showing. The camera only turns on when
    /// asked (See Camera) or when a recording starts.
    var isShowingCamera: Bool { bubble != nil }

    /// On-screen drawing while recording (pen, arrows, laser…).
    let annotations = AnnotationController()

    /// The webcam, shared by the bubble and the effects window.
    let camera = CameraController()

    /// Recording just the camera, at `options.cameraOnlyAspect`.
    var isCameraOnly: Bool { options.cameraOnlyAspect != nil }

    private var engine: (any RecordingEngine)?
    private var bubble: CameraBubble?
    private var teleprompter: TeleprompterWindow?
    private var speech: LiveSpeechFollower?
    private var controlBar: NSPanel?
    private var countdownPanel: NSPanel?
    private var recordingID: String?
    private var timer: Timer?
    private var segmentStart: Date?
    private var accumulated: TimeInterval = 0
    /// True while start() is setting up, before the phase changes.
    private var starting = false

    // MARK: Devices

    static var microphones: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
    }

    static func displays() async throws -> [SCDisplay] {
        do {
            return try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true).displays
        } catch {
            throw CaptureError.permissionDenied
        }
    }

    // MARK: Camera preview

    /// Shows the camera bubble so it can be positioned and styled before
    /// recording. It stays up after the menu closes (so it can be dragged to
    /// another display) until closed with its × or the Camera toggle.
    func showPreview() {
        guard options.cameraEnabled || isCameraOnly, bubble == nil, let screen = targetScreen else { return }
        let bubble = makeBubble()
        do {
            try bubble.show(on: screen, at: bubbleOrigin(on: screen), cameraID: options.cameraID)
            self.bubble = bubble
        } catch {
            self.error = error.localizedDescription
        }
    }

    func hidePreview() {
        guard phase == .idle, !starting else { return }
        if let bubble {
            options.shape = bubble.state.shape
            options.size = bubble.state.size
            lastBubbleOrigin = bubble.frame?.origin
        }
        bubble?.hide()
        bubble = nil
    }

    /// Picking a different camera switches an open preview to it.
    func cameraChanged() {
        guard phase == .idle, !starting, bubble != nil else { return }
        hidePreview()
        showPreview()
    }

    func toggleCameraPreview() {
        if isShowingCamera { hidePreview() } else { showPreview() }
    }

    /// Picking a different display brings the camera along to it, and drops
    /// an area chosen on the old display.
    func displayChanged() {
        guard let screen = targetScreen else { return }
        bubble?.move(to: screen)
        lastBubbleOrigin = nil
        if let region, region.displayID != targetDisplayID { useFullScreen() }
    }

    // MARK: Area

    private var targetDisplayID: CGDirectDisplayID? {
        options.displayID ?? targetScreen?.displayID
    }

    /// Lets the user drag out part of the screen to record. Cancelling keeps
    /// whatever was chosen before.
    func selectArea() {
        guard phase == .idle, let screen = targetScreen, let displayID = targetDisplayID else { return }
        regionOutline.hide()
        regionSelector.begin(on: screen, displayID: displayID, previous: region ?? options.lastRegion, aspect: options.regionAspect) { [weak self] picked in
            guard let self else { return }
            if let picked {
                self.region = picked
                self.options.lastRegion = picked
            }
            self.showRegionOutline(recording: false)
        }
    }

    func useFullScreen() {
        region = nil
        regionOutline.hide()
    }

    private func showRegionOutline(recording: Bool) {
        guard let region, let screen = NSScreen.with(displayID: region.displayID) else {
            regionOutline.hide()
            return
        }
        regionOutline.show(
            region, on: screen, recording: recording,
            onRecord: { [weak self] in Task { await self?.start() } },
            onChange: { [weak self] in self?.selectArea() },
            onClear: { [weak self] in self?.useFullScreen() }
        )
    }

    /// Where the bubble was last left, if that's on the display being recorded.
    private var lastBubbleOrigin: NSPoint?

    private func bubbleOrigin(on screen: NSScreen) -> NSPoint? {
        guard let origin = lastBubbleOrigin, screen.frame.contains(origin) else { return nil }
        return origin
    }

    private func makeBubble() -> CameraBubble {
        let bubble = CameraBubble(camera: camera, shape: options.shape, size: options.size, studioAspect: options.cameraOnlyAspect)
        bubble.onClose = { [weak self] in self?.hidePreview() }
        return bubble
    }

    /// Switches between screen recording and Camera only (or changes the
    /// Camera only shape); an open preview is rebuilt to match.
    func setCameraOnly(_ aspect: VideoAspect?) {
        guard phase == .idle else { return }
        options.cameraOnlyAspect = aspect
        if let aspect { options.preferredCameraAspect = aspect; useFullScreen() }
        if bubble != nil {
            hidePreview()
            showPreview()
        }
    }

    func updatePreviewStyle() {
        bubble?.state.shape = options.shape
        bubble?.state.size = options.size
    }

    private var targetScreen: NSScreen? {
        options.displayID.flatMap(NSScreen.with(displayID:)) ?? NSScreen.main
    }

    // MARK: Lifecycle

    func toggle() {
        switch phase {
        case .idle: Task { await start() }
        case .recording, .paused: Task { await stop() }
        default: break
        }
    }

    func start() async {
        guard phase == .idle, !starting else { return }
        starting = true
        defer { starting = false }
        error = nil
        do {
            let displays = try await Self.displays()
            guard let display = displays.first(where: { $0.displayID == options.displayID }) ?? displays.first,
                  let screen = NSScreen.with(displayID: display.displayID) ?? NSScreen.main
            else { throw CaptureError.noDisplay }

            // Camera only always shows the framed preview; rebuild a bubble
            // left over from screen mode.
            if isCameraOnly, let b = bubble, b.state.studioAspect != options.cameraOnlyAspect {
                b.hide()
                bubble = nil
            }
            // An existing bubble stays wherever the user put it: in the video
            // if it's on this display, not if it's on another one.
            if options.cameraEnabled || isCameraOnly, bubble == nil {
                let b = makeBubble()
                try b.show(on: screen, at: bubbleOrigin(on: screen), cameraID: options.cameraID)
                bubble = b
            }

            let script = options.script.trimmingCharacters(in: .whitespacesAndNewlines)
            if options.teleprompterEnabled, !script.isEmpty {
                let t = TeleprompterWindow(script: script)
                t.show(on: screen)
                teleprompter = t
                if await LiveSpeechFollower.requestAuthorization() {
                    let model = t.model
                    speech = LiveSpeechFollower(
                        onText: { text in Task { @MainActor in model.recognized(text) } },
                        onStatus: { status in Task { @MainActor in model.setSpeechStatus(status) } }
                    )
                } else {
                    t.model.setSpeechStatus("Allow Speech Recognition in System Settings to follow your voice")
                }
            }

            // The drawing canvas must exist before the capture starts so it
            // can be included in the video. It lets clicks through until a
            // drawing tool is picked.
            if !isCameraOnly { annotations.attach(to: screen) }

            try await runCountdown(on: screen)

            let micID = options.microphoneID ?? AVCaptureDevice.default(for: .audio)?.uniqueID
            if let aspect = options.cameraOnlyAspect {
                let recording = try AppModel.shared.library.create(script: teleprompter == nil ? nil : script)
                recordingID = recording.id
                let engine = CameraRecordingEngine()
                let speech = self.speech
                engine.onMicrophoneBuffer = { buffer in speech?.append(buffer) }
                engine.onStopWithError = { [weak self] error in
                    self?.error = error.localizedDescription
                    Task { await self?.stop() }
                }
                try engine.start(camera: camera, aspect: aspect, microphoneID: micID, to: AppModel.shared.library.rawVideoURL(for: recording.id))
                self.engine = engine
                beginRecordingUI(on: screen)
                return
            }

            // Exclude every Recap window from the capture except the camera bubble.
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let ourApp = content.applications.first { $0.processID == ProcessInfo.processInfo.processIdentifier }
            // Recap windows in the video: the camera bubble and the annotation canvas.
            let includedIDs = Set([bubble?.windowNumber, annotations.canvasWindowNumber].compactMap { $0.map { CGWindowID($0) } })
            let bubbleWindows = content.windows.filter { includedIDs.contains($0.windowID) }

            let recording = try AppModel.shared.library.create(script: teleprompter == nil ? nil : script)
            recordingID = recording.id

            let engine = ScreenCaptureEngine()
            let speech = self.speech
            engine.onMicrophoneBuffer = { buffer in speech?.append(buffer) }
            engine.onStopWithError = { [weak self] error in
                self?.error = error.localizedDescription
                Task { await self?.stop() }
            }
            // Only the chosen area is recorded; the camera shows up in the
            // video only while it's inside that area.
            let area = region?.displayID == display.displayID ? region?.rect : nil
            try await engine.start(.init(
                display: display, excludedApp: ourApp, exceptWindows: bubbleWindows,
                microphoneID: micID, captureSystemAudio: options.captureSystemAudio,
                sourceRect: area
            ), to: AppModel.shared.library.rawVideoURL(for: recording.id))
            self.engine = engine
            if area != nil { showRegionOutline(recording: true) }
            beginRecordingUI(on: screen)
        } catch {
            self.error = error.localizedDescription
            await tearDown(deleteRecording: true)
        }
    }

    private func beginRecordingUI(on screen: NSScreen) {
        // Saved now rather than at the end, so an interrupted recording can
        // still be opened with the right audio track as your voice.
        if let engine, let id = recordingID { try? engine.layout.save(to: AppModel.shared.library.directory(for: id)) }
        speech?.start()
        bubble?.setRecording(true)
        showControlBar(on: screen)
        phase = .recording
        accumulated = 0
        segmentStart = Date()
        startTimer()
    }

    func togglePause() {
        switch phase {
        case .recording:
            engine?.pause()
            accumulated += Date().timeIntervalSince(segmentStart ?? Date())
            segmentStart = nil
            phase = .paused
        case .paused:
            engine?.resume()
            segmentStart = Date()
            phase = .recording
        default:
            break
        }
    }

    func stop() async {
        guard phase == .recording || phase == .paused, let engine, let id = recordingID else { return }
        phase = .finishing
        let library = AppModel.shared.library
        do {
            let duration: Double
            do {
                duration = try await engine.stop()
            } catch CaptureError.noFrames {
                throw CaptureError.noFrames
            } catch {
                // The file couldn't be finished (a full disk, say), but what
                // was written before that usually still plays.
                guard let saved = await VideoExporter.playableDuration(of: library.rawVideoURL(for: id)) else { throw error }
                duration = saved
                self.error = "The recording ended early, but the first \(TimeFormat.clock(saved)) was saved. (\(error.localizedDescription))"
            }
            try engine.layout.save(to: library.directory(for: id))
            try library.update(id) {
                $0.rawDuration = duration
                $0.status = .processing
            }
            await tearDown(deleteRecording: false)
            AppModel.shared.reload()
            WindowOpener.openEditor(id)
            ProcessingPipeline.run(recordingID: id)
        } catch CaptureError.noFrames {
            self.error = CaptureError.noFrames.localizedDescription
            await tearDown(deleteRecording: true)
        } catch {
            // Never throw away a take: keep the file and say what went wrong.
            self.error = "Couldn't finish the recording: \(error.localizedDescription) The file was kept in \(library.directory(for: id).path)."
            _ = try? library.update(id) {
                $0.status = .failed
                $0.lastError = error.localizedDescription
            }
            await tearDown(deleteRecording: false)
            AppModel.shared.reload()
        }
    }

    func cancel() async {
        await engine?.cancel()
        await tearDown(deleteRecording: true)
    }

    private func tearDown(deleteRecording: Bool) async {
        timer?.invalidate()
        timer = nil
        speech?.stop()
        speech = nil
        teleprompter?.hide()
        teleprompter = nil
        if let bubble {
            options.shape = bubble.state.shape
            options.size = bubble.state.size
            lastBubbleOrigin = bubble.frame?.origin
        }
        bubble?.hide()
        bubble = nil
        controlBar?.orderOut(nil)
        controlBar = nil
        annotations.detach()
        // Back to the default: the next recording is full screen.
        useFullScreen()
        countdownPanel?.orderOut(nil)
        countdownPanel = nil
        engine = nil
        if deleteRecording, let id = recordingID { AppModel.shared.delete(id) }
        recordingID = nil
        phase = .idle
        elapsed = 0
    }

    // MARK: Countdown, timer, controls

    private func runCountdown(on screen: NSScreen) async throws {
        let seconds = AppModel.shared.settings.countdownSeconds
        guard seconds > 0 else { return }
        let panel = FloatingPanel(rootView: CountdownView(coordinator: self), size: CGSize(width: 220, height: 220), movable: false)
        panel.setFrameOrigin(NSPoint(x: screen.frame.midX - 110, y: screen.frame.midY - 110))
        panel.orderFrontRegardless()
        countdownPanel = panel
        for n in stride(from: seconds, through: 1, by: -1) {
            phase = .countdown(n)
            try await Task.sleep(for: .seconds(1))
            if phase == .idle { throw CancellationError() }
        }
        panel.orderOut(nil)
        countdownPanel = nil
    }

    private func startTimer() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.elapsed = self.accumulated + (self.segmentStart.map { Date().timeIntervalSince($0) } ?? 0)
            }
        }
    }

    private func showControlBar(on screen: NSScreen) {
        let size = CGSize(width: 320, height: 52)
        let panel = FloatingPanel(rootView: ControlBarView(coordinator: self), size: size)
        panel.level = AnnotationController.controlsLevel
        panel.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - size.width / 2, y: screen.visibleFrame.minY + 24))
        panel.orderFrontRegardless()
        controlBar = panel
    }
}

struct CountdownView: View {
    let coordinator: RecordingCoordinator

    var body: some View {
        ZStack {
            Circle().fill(.black.opacity(0.7))
            if case .countdown(let n) = coordinator.phase {
                Text("\(n)")
                    .font(.system(size: 110, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .contentTransition(.numericText(countsDown: true))
            }
        }
        .animation(.snappy, value: coordinator.phase)
    }
}

struct ControlBarView: View {
    let coordinator: RecordingCoordinator

    var body: some View {
        HStack(spacing: 14) {
            DragGrip(vertical: true)
            Circle()
                .fill(coordinator.phase == .paused ? Color.orange : Color.red)
                .frame(width: 10, height: 10)
            Text(TimeFormat.clock(coordinator.elapsed))
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(.white)
                .frame(width: 56, alignment: .leading)
            Button { coordinator.togglePause() } label: {
                Image(systemName: coordinator.phase == .paused ? "play.fill" : "pause.fill")
            }
            .help("Pause / resume (⌥⇧P)")
            if !coordinator.isCameraOnly {
                Button { coordinator.annotations.toggleToolbox() } label: {
                    Image(systemName: "pencil.tip.crop.circle")
                        .foregroundStyle(coordinator.annotations.isToolboxVisible ? Color.accentColor : .white)
                }
                .help("Draw on screen (⌥⇧A)")
            }
            Button { Task { await coordinator.stop() } } label: {
                Image(systemName: "stop.fill").foregroundStyle(.red)
            }
            .help("Finish (⌥⇧R)")
            Button { Task { await coordinator.cancel() } } label: {
                Image(systemName: "trash")
            }
            .help("Discard")
        }
        .buttonStyle(.plain)
        .font(.title3)
        .foregroundStyle(.white)
        .padding(.leading, 10)
        .padding(.trailing, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.8), in: Capsule())
    }
}
