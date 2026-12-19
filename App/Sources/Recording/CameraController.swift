import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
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
        var onStudioFrame: ((CIImage, CMTime) -> Void)?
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
        set { lock.withLock { config.effects = newValue } }
    }

    /// Whether to also render the full frame for the effects window.
    var previewEnabled: Bool {
        get { lock.withLock { config.previewEnabled } }
        set { lock.withLock { config.previewEnabled = newValue } }
    }

    /// Camera only recording: processed, cropped frames with their capture time.
    var onStudioFrame: ((CIImage, CMTime) -> Void)? {
        get { lock.withLock { config.onStudioFrame } }
        set { lock.withLock { config.onStudioFrame = newValue } }
    }

    /// Camera only recording: microphone buffers on the same clock as the video.
    var onAudio: ((CMSampleBuffer) -> Void)? {
        get { lock.withLock { config.onAudio } }
        set { lock.withLock { config.onAudio = newValue } }
    }

    /// The format the camera is delivering, e.g. 1920×1080.
    private(set) var activeResolution: CGSize?

    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "app.recap.camera", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "app.recap.camera-audio", qos: .userInitiated)
    private let renderer = CameraEffectsRenderer()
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
            try configure(deviceID: deviceID)
        }
        users += 1
        if !session.isRunning { queue.async { self.session.startRunning() } }
    }

    /// Stops the camera when nobody is using it any more.
    func release() {
        users = max(0, users - 1)
        guard users == 0 else { return }
        queue.async { self.session.stopRunning() }
    }

    private func configure(deviceID: String?) throws {
        guard let device = deviceID.flatMap(AVCaptureDevice.init(uniqueID:)) ?? AVCaptureDevice.default(for: .video) else {
            throw CameraError.noCamera
        }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .high
        for input in session.inputs where input !== audioInput { session.removeInput(input) }
        for output in session.outputs where output !== audioOutput { session.removeOutput(output) }

        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw CameraError.noCamera }
        session.addInput(input)
        Self.selectBestFormat(device)
        let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        activeResolution = CGSize(width: Int(dims.width), height: Int(dims.height))

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { throw CameraError.noCamera }
        session.addOutput(output)
        self.deviceID = deviceID
        resetFraming()
    }

    /// Cheap webcams default to 720p or lower. Pick the largest format up to
    /// 1080p that does 30 fps.
    private static func selectBestFormat(_ device: AVCaptureDevice) {
        let candidates = device.formats.filter { format in
            let d = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return d.width <= 1920 && d.height <= 1080
                && format.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 29 }
        }
        guard let best = candidates.max(by: { a, b in
            let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
            let db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
            return Int(da.width) * Int(da.height) < Int(db.width) * Int(db.height)
        }) else { return }
        do {
            try device.lockForConfiguration()
            device.activeFormat = best
            if best.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }) {
                device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
                device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
            }
            device.unlockForConfiguration()
        } catch {
            // Keep the default format.
        }
    }

    /// Adds the microphone to the camera session so Camera only recordings
    /// get audio on the same clock as the video.
    func addMicrophone(deviceID: String?) throws {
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
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input), session.canAddOutput(output) else { throw CameraError.noMicrophone }
        session.addInput(input)
        session.addOutput(output)
        audioInput = input
        audioOutput = output
    }

    func removeMicrophone() {
        session.beginConfiguration()
        if let audioInput { session.removeInput(audioInput) }
        if let audioOutput { session.removeOutput(audioOutput) }
        session.commitConfiguration()
        audioInput = nil
        audioOutput = nil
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
        let cfg = lock.withLock { config }
        let wantMask = cfg.studioAspect == nil && cfg.shape == .cutout
        let processed = renderer.process(
            pixelBuffer, effects: cfg.effects, wantMask: wantMask,
            wantFaces: cfg.studioAspect != nil && cfg.effects.autoFrame
        )
        var image = processed.image
        var mask = processed.mask
        var face = processed.face
        var person = processed.personBox
        let extent = image.extent

        if cfg.effects.mirror {
            let flip = CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -extent.width, y: 0)
            image = image.transformed(by: flip)
            mask = mask?.transformed(by: flip)
            face = face?.applying(flip)
            person = person?.applying(flip)
        }

        let target: CGRect
        if let aspect = cfg.studioAspect {
            let focus = cfg.effects.autoFrame ? face.map { CGPoint(x: $0.midX, y: $0.midY) } : nil
            let desired = StudioFraming.crop(frame: extent, ratio: aspect.ratio, focus: focus)
            let rect = cropRect.map { StudioFraming.ease($0, toward: desired, amount: 0.12) } ?? desired
            cropRect = rect
            target = rect.integral.intersection(extent)
            if let onStudioFrame = cfg.onStudioFrame {
                let studio = image.cropped(to: target).transformed(by: CGAffineTransform(translationX: -target.minX, y: -target.minY))
                onStudioFrame(studio, sampleBuffer.presentationTimeStamp)
            }
        } else {
            switch cfg.shape {
            case .circle, .roundedSquare:
                let side = min(extent.width, extent.height)
                target = CGRect(x: (extent.width - side) / 2, y: (extent.height - side) / 2, width: side, height: side)
            case .cutout:
                guard let mask else { return }
                image = CameraEffectsRenderer.blend(image, over: CIImage(color: .clear).cropped(to: extent), mask: mask)
                if let person {
                    let framed = Self.torsoFrame(person: person, in: extent)
                    cropRect = cropRect.map { StudioFraming.ease($0, toward: framed, amount: 0.25) } ?? framed
                }
                target = cropRect ?? extent
            }
        }

        let srgb = CGColorSpace(name: CGColorSpace.sRGB)
        let context = renderer.context
        guard let cg = context.createCGImage(image.cropped(to: target), from: target, format: .RGBA8, colorSpace: srgb) else { return }
        var full: CGImage?
        if cfg.previewEnabled {
            // A smaller copy is plenty for the settings preview.
            let s = min(1, 960 / extent.width)
            let small = processed.image
                .transformed(by: cfg.effects.mirror ? CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -extent.width, y: 0) : .identity)
                .transformed(by: CGAffineTransform(scaleX: s, y: s))
            full = context.createCGImage(small, from: small.extent, format: .RGBA8, colorSpace: srgb)
        }
        DispatchQueue.main.async {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.layer.contents = cg
            if let full { self.previewLayer.contents = full }
            CATransaction.commit()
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
