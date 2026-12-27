import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import Observation
import QuartzCore
import RecapCore
import Vision

enum BubbleShape: String, CaseIterable, Codable, Identifiable {
    case circle
    case roundedSquare
    /// Person cut out of the background, framed on face and torso.
    case cutout

    var id: String { rawValue }

    var label: String {
        switch self {
        case .circle: "Circle"
        case .roundedSquare: "Square"
        case .cutout: "Cutout"
        }
    }

    var symbol: String {
        switch self {
        case .circle: "circle"
        case .roundedSquare: "square"
        case .cutout: "person.crop.rectangle"
        }
    }
}

enum BubbleSize: String, CaseIterable, Codable, Identifiable {
    case small, medium, large
    var id: String { rawValue }

    var width: CGFloat {
        switch self {
        case .small: 160
        case .medium: 240
        case .large: 360
        }
    }

    /// Long side of the Camera only preview window.
    var studioLongSide: CGFloat {
        switch self {
        case .small: 380
        case .medium: 540
        case .large: 720
        }
    }
}

/// Runs the webcam, applies effects, and delivers frames to the camera
/// bubble, the effects preview and (for Camera only recordings) the recorder.
///
/// One shared instance; the bubble and the effects window each `acquire()`
/// it and `release()` when done, so the camera runs only while something
/// is showing it.
final class CameraController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    /// The bubble's layer; frames are set as its contents.
    let layer = CALayer()
    /// The effects window's preview: the full, uncropped picture.
    let previewLayer = CALayer()

    private struct Config {
        var shape: BubbleShape = .circle
        var studioAspect: VideoAspect?
        var effects = CameraEffects()
        var previewEnabled = false
        var displayLongSide: CGFloat = 960
        var onStudioFrame: ((CVPixelBuffer, CMTime) -> Void)?
        var onAudio: ((CMSampleBuffer) -> Void)?
    }

    private var config = Config()
    private let lock = NSLock()

    var shape: BubbleShape {
        get { lock.withLock { config.shape } }
        set { lock.withLock { config.shape = newValue }; resetFraming() }
    }

    /// When set, frames are cropped to this aspect, following your face:
    /// the Camera only layout.
    var studioAspect: VideoAspect? {
        get { lock.withLock { config.studioAspect } }
        set { lock.withLock { config.studioAspect = newValue }; resetFraming() }
    }

    var effects: CameraEffects {
        get { lock.withLock { config.effects } }
        set {
            let old = lock.withLock { () -> CameraEffects in
                defer { config.effects = newValue }
                return config.effects
            }
            if old.resolution != newValue.resolution, users > 0 { restart() }
        }
    }

    /// Long side of the bubble on screen, in pixels. Frames for display are
    /// resized to this, because letting the window shrink a 1080p picture to
    /// a small bubble makes it shimmer and look rough.
    var displayLongSide: CGFloat {
        get { lock.withLock { config.displayLongSide } }
        set { lock.withLock { config.displayLongSide = max(64, newValue) } }
    }

    /// Whether to also render the full frame for the effects window.
    var previewEnabled: Bool {
        get { lock.withLock { config.previewEnabled } }
        set { lock.withLock { config.previewEnabled = newValue } }
    }

    /// Camera only recording: processed, cropped frames with their capture time.
    /// Pixels are in the video's color space, ready to be written.
    var onStudioFrame: ((CVPixelBuffer, CMTime) -> Void)? {
        get { lock.withLock { config.onStudioFrame } }
        set { lock.withLock { config.onStudioFrame = newValue } }
    }

    /// Camera only recording: microphone buffers on the same clock as the video.
    var onAudio: ((CMSampleBuffer) -> Void)? {
        get { lock.withLock { config.onAudio } }
        set { lock.withLock { config.onAudio = newValue } }
    }

    /// What the camera is really delivering, measured from its frames.
    let status = CameraStatus()

    private let session = AVCaptureSession()
    /// Everything that starts, stops or changes the session runs here, one
    /// step at a time. Starting or stopping it in the middle of a change
    /// makes AVFoundation throw, which would crash Recap.
    private let sessionQueue = DispatchQueue(label: "app.recap.camera-session", qos: .userInitiated)
    /// Frames are delivered and processed here.
    private let queue = DispatchQueue(label: "app.recap.camera", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "app.recap.camera-audio", qos: .userInitiated)
    private let renderer = CameraEffectsRenderer()
    private let studioPool = BufferPool()
    private var device: AVCaptureDevice?
    /// Used only on `queue`. `dropped` frames came from the camera while
    /// Recap was still busy with an earlier one.
    private var measured = (size: CGSize.zero, frames: 0, dropped: 0, since: CFAbsoluteTimeGetCurrent())
    private var cropRect: CGRect?
    private var users = 0
    private var deviceID: String?
    private var audioInput: AVCaptureDeviceInput?
    private var audioOutput: AVCaptureAudioDataOutput?

    override init() {
        super.init()
        for l in [layer, previewLayer] {
            l.contentsGravity = .resizeAspectFill
            l.masksToBounds = true
        }
        previewLayer.contentsGravity = .resizeAspect
    }

    static var cameras: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera, .deskViewCamera],
            mediaType: .video, position: .unspecified
        ).devices.filter { $0.deviceType != .deskViewCamera }
    }

    // MARK: Lifecycle

    /// Starts the camera (or switches device) and counts a user. Call on the main thread.
    func acquire(deviceID: String?) throws {
        if users == 0 || deviceID != self.deviceID {
            let device = try sessionQueue.sync { try configure(deviceID: deviceID) }
            self.deviceID = deviceID
            status.formats = Self.formats(of: device)
        }
        users += 1
        sessionQueue.async { if !self.session.isRunning { self.startSession() } }
    }

    /// Applies a newly picked camera mode.
    private func restart() {
        sessionQueue.async {
            // Not running yet: it picks up the new mode when it starts.
            guard self.session.isRunning else { return }
            self.session.stopRunning()
            self.queue.async { self.renderer.reset() }
            self.startSession()
        }
    }

    /// Call on `sessionQueue`.
    private func startSession() {
        queue.async {
            self.cropRect = nil
            self.measured.size = .zero
        }
        withCameraMode { self.session.startRunning() }
    }

    /// Runs `body` with our chosen camera mode in force. On the Mac, a
    /// capture session puts the camera back to its own default (often 720p)
    /// when it starts or is reconfigured, unless the device stays locked
    /// until that's done.
    private func withCameraMode(_ body: () -> Void) {
        guard let device, (try? device.lockForConfiguration()) != nil else { return body() }
        defer { device.unlockForConfiguration() }
        Self.applyBestFormat(to: device, preferred: effects.resolution)
        body()
    }

    /// Stops the camera when nobody is using it any more.
    func release() {
        users = max(0, users - 1)
        guard users == 0 else { return }
        sessionQueue.async { self.session.stopRunning() }
    }

    /// Call on `sessionQueue`, then start the session.
    private func configure(deviceID: String?) throws -> AVCaptureDevice {
        guard let device = deviceID.flatMap(AVCaptureDevice.init(uniqueID:)) ?? AVCaptureDevice.default(for: .video) else {
            throw CameraError.noCamera
        }
        // Before touching the session, so a camera that can't be opened
        // leaves the current one running.
        let input = try AVCaptureDeviceInput(device: device)
        if session.isRunning { session.stopRunning() }

        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .high
        for input in session.inputs where input !== audioInput { session.removeInput(input) }
        for output in session.outputs where output !== audioOutput { session.removeOutput(output) }

        guard session.canAddInput(input) else { throw CameraError.noCamera }
        session.addInput(input)
        if device.uniqueID != self.device?.uniqueID { queue.async { self.renderer.reset() } }
        self.device = device

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { throw CameraError.noCamera }
        session.addOutput(output)
        return device
    }

    /// The camera's smooth modes, largest first, for the settings menu.
    static func formats(of device: AVCaptureDevice) -> [CameraFormat] {
        let all = Set(device.formats.map(describe)).filter { $0.maxFrameRate >= 23 }
        var byName: [String: CameraFormat] = [:]
        for f in all where f.maxFrameRate > (byName[f.name]?.maxFrameRate ?? 0) { byName[f.name] = f }
        return byName.values.sorted { $0.width * $0.height > $1.width * $1.height }
    }

    private static func describe(_ format: AVCaptureDevice.Format) -> CameraFormat {
        let d = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        return CameraFormat(width: Int(d.width), height: Int(d.height), maxFrameRate: format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0)
    }

    /// Picks the sharpest mode that's still smooth, at 30 fps when possible.
    /// The device must be locked.
    private static func applyBestFormat(to device: AVCaptureDevice, preferred: String?) {
        guard let index = CameraFormat.best(of: device.formats.map(describe), preferred: preferred) else { return }
        let format = device.formats[index]
        if device.activeFormat != format { device.activeFormat = format }
        // Only values the camera lists are allowed; anything else throws.
        guard let range = format.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) else { return }
        let thirty = CMTime(value: 1, timescale: 30)
        let duration = range.minFrameDuration <= thirty && range.maxFrameDuration >= thirty ? thirty : range.minFrameDuration
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
    }

    /// Adds the microphone to the camera session so Camera only recordings
    /// get audio on the same clock as the video.
    func addMicrophone(deviceID: String?) throws {
        try sessionQueue.sync { try connectMicrophone(deviceID: deviceID) }
    }

    private func connectMicrophone(deviceID: String?) throws {
        guard audioInput == nil else { return }
        guard let mic = deviceID.flatMap(AVCaptureDevice.init(uniqueID:)) ?? AVCaptureDevice.default(for: .audio) else {
            throw CameraError.noMicrophone
        }
        let input = try AVCaptureDeviceInput(device: mic)
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        output.setSampleBufferDelegate(self, queue: audioQueue)
        var added = false
        withCameraMode {
            session.beginConfiguration()
            if session.canAddInput(input), session.canAddOutput(output) {
                session.addInput(input)
                session.addOutput(output)
                added = true
            }
            session.commitConfiguration()
        }
        guard added else { throw CameraError.noMicrophone }
        audioInput = input
        audioOutput = output
    }

    func removeMicrophone() {
        sessionQueue.sync {
            guard audioInput != nil || audioOutput != nil else { return }
            withCameraMode {
                session.beginConfiguration()
                if let audioInput { session.removeInput(audioInput) }
                if let audioOutput { session.removeOutput(audioOutput) }
                session.commitConfiguration()
            }
            audioInput = nil
            audioOutput = nil
        }
    }

    private func resetFraming() {
        queue.async { self.cropRect = nil }
    }

    // MARK: Frames

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output is AVCaptureAudioDataOutput {
            onAudio?(sampleBuffer)
            return
        }
        guard let pixelBuffer = sampleBuffer.imageBuffer else { return }
        measure(pixelBuffer)
        let started = CFAbsoluteTimeGetCurrent()
        let cfg = lock.withLock { config }
        let wantMask = cfg.studioAspect == nil && cfg.shape == .cutout
        let processed = renderer.process(
            pixelBuffer, effects: cfg.effects, wantMask: wantMask,
            wantFaces: cfg.studioAspect != nil && cfg.effects.autoFrame
        ) { frame, face in
            guard let aspect = cfg.studioAspect else {
                // The whole picture, at most 1080 on the short side.
                let s = min(1, 1080 / min(frame.width, frame.height))
                let size = CGSize(width: (frame.width * s).rounded(), height: (frame.height * s).rounded())
                return .init(crop: frame, size: size, mirror: cfg.effects.mirror)
            }
            let focus = cfg.effects.autoFrame ? face.map { CGPoint(x: $0.midX, y: $0.midY) } : nil
            let desired = StudioFraming.crop(frame: frame, ratio: aspect.ratio, focus: focus)
            let rect = cropRect.map { StudioFraming.ease($0, toward: desired, amount: 0.12) } ?? desired
            cropRect = rect
            return .init(crop: rect, size: aspect.outputSize, mirror: cfg.effects.mirror)
        }

        var image = processed.image
        let extent = image.extent
        let context = renderer.context
        var target = extent
        if cfg.studioAspect != nil {
            // Render once, in the video's colors; the recorder writes this
            // buffer as is and the preview below is made from it.
            guard let buffer = studioPool.next(extent.size) else { return }
            context.render(image, to: buffer, bounds: extent, colorSpace: VideoColor.videoSpace)
            cfg.onStudioFrame?(buffer, sampleBuffer.presentationTimeStamp)
            image = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: VideoColor.videoSpace])
        } else {
            switch cfg.shape {
            case .circle, .roundedSquare:
                let side = min(extent.width, extent.height)
                target = CGRect(x: (extent.width - side) / 2, y: (extent.height - side) / 2, width: side, height: side)
            case .cutout:
                guard let mask = processed.mask else { return }
                let person = cfg.effects.replacesBackground ? image : CameraEffectsRenderer.cleanEdges(image, mask: mask)
                image = ImageTools.blend(person, over: CIImage(color: .clear).cropped(to: extent), mask: mask)
                if let box = processed.personBox {
                    let framed = Self.torsoFrame(person: box, in: extent)
                    cropRect = cropRect.map { StudioFraming.ease($0, toward: framed, amount: 0.25) } ?? framed
                }
                target = (cropRect ?? extent).integral.intersection(extent)
            }
        }

        guard let cg = displayImage(image, target, longSide: cfg.displayLongSide) else { return }
        // The effects window shows the same picture, at its own size. For
        // Camera only it's already rendered, so don't do that work twice.
        let full = cfg.previewEnabled ? displayImage(cfg.studioAspect == nil ? processed.image : image, extent, longSide: 960) : nil
        renderer.finished(milliseconds: (CFAbsoluteTimeGetCurrent() - started) * 1000)
        DispatchQueue.main.async {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.layer.contents = cg
            if let full { self.previewLayer.contents = full }
            CATransaction.commit()
        }
    }

    /// A copy at the size it's shown on screen.
    private func displayImage(_ image: CIImage, _ rect: CGRect, longSide: CGFloat) -> CGImage? {
        let s = min(1, longSide / max(rect.width, rect.height))
        let size = CGSize(width: (rect.width * s).rounded(), height: (rect.height * s).rounded())
        let small = ImageTools.resample(image, crop: rect, to: size)
        return renderer.context.createCGImage(small, from: CGRect(origin: .zero, size: size), format: .RGBA8, colorSpace: VideoColor.sRGB)
    }

    /// Late frames are skipped, but the camera did deliver them.
    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        measured.dropped += 1
    }

    /// Counts frames and notes their size, so the settings can show what the
    /// camera really does rather than what was asked for.
    private func measure(_ buffer: CVPixelBuffer) {
        let size = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        if size != measured.size { measured = (size, 0, 0, CFAbsoluteTimeGetCurrent()) }
        measured.frames += 1
        let elapsed = CFAbsoluteTimeGetCurrent() - measured.since
        guard elapsed >= 2 else { return }
        let rate = Double(measured.frames + measured.dropped) / elapsed, used = Double(measured.frames) / elapsed
        measured = (size, 0, 0, CFAbsoluteTimeGetCurrent())
        DispatchQueue.main.async {
            self.status.resolution = size
            self.status.frameRate = rate
            self.status.usedFrameRate = used
        }
    }

    /// A 3:4 portrait frame around the head and shoulders.
    static func torsoFrame(person: CGRect, in extent: CGRect) -> CGRect {
        // Keep the top of the head with a little headroom; show about 1.4×
        // the person's width so shoulders aren't clipped.
        var width = min(extent.width, max(person.width * 1.4, extent.height * 0.45))
        var height = width * 4 / 3
        if height > extent.height {
            height = extent.height
            width = height * 3 / 4
        }
        let top = min(extent.maxY, person.maxY + height * 0.08)
        var rect = CGRect(x: person.midX - width / 2, y: top - height, width: width, height: height)
        rect.origin.x = min(max(extent.minX, rect.origin.x), extent.maxX - width)
        rect.origin.y = min(max(extent.minY, rect.origin.y), extent.maxY - height)
        return rect.integral
    }
}

/// What the camera is delivering right now. Updated on the main thread.
@Observable
final class CameraStatus {
    var resolution: CGSize?
    /// Frames the camera sends each second.
    var frameRate: Double?
    /// How many of those Recap has time to process.
    var usedFrameRate: Double?
    var formats: [CameraFormat] = []
}

enum CameraError: Error, LocalizedError {
    case noCamera
    case noMicrophone

    var errorDescription: String? {
        switch self {
        case .noCamera: "No camera available, or Recap doesn't have camera permission."
        case .noMicrophone: "No microphone available, or Recap doesn't have microphone permission."
        }
    }
}
