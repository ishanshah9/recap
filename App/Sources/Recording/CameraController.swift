import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import QuartzCore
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
}

/// Runs the camera and renders frames for the bubble, removing the background
/// with Vision person segmentation in cutout mode.
final class CameraController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    /// The bubble view's layer; frames are set as its contents.
    let layer = CALayer()

    var shape: BubbleShape = .circle {
        didSet { queue.async { self.cropRect = nil } }
    }
    var mirrored = true

    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "app.recap.camera", qos: .userInteractive)
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private let segmentation: VNGeneratePersonSegmentationRequest = {
        let r = VNGeneratePersonSegmentationRequest()
        r.qualityLevel = .balanced
        r.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return r
    }()
    private var cropRect: CGRect?
    private var frameCount = 0

    override init() {
        super.init()
        layer.contentsGravity = .resizeAspectFill
        layer.masksToBounds = true
    }

    static var cameras: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera, .deskViewCamera],
            mediaType: .video, position: .unspecified
        ).devices.filter { $0.deviceType != .deskViewCamera }
    }

    func start(deviceID: String?) throws {
        guard let device = deviceID.flatMap(AVCaptureDevice.init(uniqueID:)) ?? AVCaptureDevice.default(for: .video) else {
            throw CameraError.noCamera
        }
        session.beginConfiguration()
        session.sessionPreset = .hd1280x720
        session.inputs.forEach(session.removeInput)
        session.outputs.forEach(session.removeOutput)

        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw CameraError.noCamera }
        session.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { throw CameraError.noCamera }
        session.addOutput(output)
        session.commitConfiguration()

        queue.async { self.session.startRunning() }
    }

    func stop() {
        queue.async { self.session.stopRunning() }
    }

    // MARK: Frames

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixelBuffer = sampleBuffer.imageBuffer else { return }
        var image = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = image.extent
        frameCount += 1

        if mirrored {
            image = image.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -extent.width, y: 0))
        }

        let target: CGRect
        switch shape {
        case .circle, .roundedSquare:
            // Center square crop.
            let side = min(extent.width, extent.height)
            target = CGRect(x: (extent.width - side) / 2, y: (extent.height - side) / 2, width: side, height: side)

        case .cutout:
            guard let mask = personMask(pixelBuffer: pixelBuffer, extent: extent) else { return }
            let maskImage = mirrored
                ? mask.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -extent.width, y: 0))
                : mask
            let blend = CIFilter.blendWithMask()
            blend.inputImage = image
            blend.backgroundImage = CIImage(color: .clear).cropped(to: extent)
            blend.maskImage = maskImage
            image = blend.outputImage ?? image
            // Re-measure where the person is a few times a second, and ease
            // the crop toward it so the framing doesn't jitter.
            if frameCount % 8 == 0 || cropRect == nil, let box = Self.boundingBox(of: maskImage, in: extent, context: ciContext) {
                let framed = Self.torsoFrame(person: box, in: extent)
                cropRect = cropRect.map { Self.lerp($0, framed, 0.25) } ?? framed
            }
            target = cropRect ?? extent
        }

        let cropped = image.cropped(to: target)
        guard let cg = ciContext.createCGImage(cropped, from: target, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { return }
        DispatchQueue.main.async {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.layer.contents = cg
            CATransaction.commit()
        }
    }

    private func personMask(pixelBuffer: CVPixelBuffer, extent: CGRect) -> CIImage? {
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:])
        guard (try? handler.perform([segmentation])) != nil,
              let maskBuffer = segmentation.results?.first?.pixelBuffer else { return nil }
        let mask = CIImage(cvPixelBuffer: maskBuffer)
        // The mask comes back at a lower resolution; scale it up and soften the edge.
        let scaled = mask.transformed(by: CGAffineTransform(
            scaleX: extent.width / mask.extent.width, y: extent.height / mask.extent.height
        ))
        return scaled.applyingGaussianBlur(sigma: 2).cropped(to: extent)
    }

    /// Bounding box of mask pixels above 50%, from a small downsampled render.
    private static func boundingBox(of mask: CIImage, in extent: CGRect, context: CIContext) -> CGRect? {
        let w = 64, h = 36
        let small = mask.transformed(by: CGAffineTransform(scaleX: CGFloat(w) / extent.width, y: CGFloat(h) / extent.height))
        var pixels = [UInt8](repeating: 0, count: w * h)
        context.render(small, toBitmap: &pixels, rowBytes: w, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .L8, colorSpace: nil)
        var minX = w, minY = h, maxX = -1, maxY = -1
        for y in 0..<h {
            for x in 0..<w where pixels[y * w + x] > 127 {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        // Bitmap rows are top-down; Core Image's origin is bottom-left.
        let sx = extent.width / CGFloat(w), sy = extent.height / CGFloat(h)
        return CGRect(
            x: CGFloat(minX) * sx,
            y: extent.height - CGFloat(maxY + 1) * sy,
            width: CGFloat(maxX - minX + 1) * sx,
            height: CGFloat(maxY - minY + 1) * sy
        )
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

    private static func lerp(_ a: CGRect, _ b: CGRect, _ t: CGFloat) -> CGRect {
        CGRect(
            x: a.minX + (b.minX - a.minX) * t, y: a.minY + (b.minY - a.minY) * t,
            width: a.width + (b.width - a.width) * t, height: a.height + (b.height - a.height) * t
        )
    }
}

enum CameraError: Error, LocalizedError {
    case noCamera
    var errorDescription: String? { "No camera available, or Recap doesn't have camera permission." }
}
