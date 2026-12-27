import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import RecapCore
import Vision

/// Applies `CameraEffects` to webcam frames with Core Image and Vision.
/// Used only on the camera queue.
///
/// Per frame, in order: noise reduction → low-light boost → warmth → look →
/// studio light → touch-up → background. Faces are detected every few
/// frames; the person mask (for backgrounds and the cutout bubble) every frame.
final class OldRenderer {
    let context = CIContext(options: [.cacheIntermediates: false])

    struct Output {
        var image: CIImage
        /// Person mask (white = you), when a background or cutout needed one.
        var mask: CIImage?
        /// Largest face, in image coordinates (origin bottom-left).
        var face: CGRect?
        /// Bounding box of the person mask, measured every few frames.
        var personBox: CGRect?
    }

    private let segmentation: VNGeneratePersonSegmentationRequest = {
        let r = VNGeneratePersonSegmentationRequest()
        r.qualityLevel = .balanced
        r.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return r
    }()
    private let faceRequest = VNDetectFaceRectanglesRequest()
    private var exposure = OldExposure()
    private var frame = 0
    private var faces: [CGRect] = []
    private var personBox: CGRect?
    private var background: (key: String, image: CIImage)?

    func process(_ pixelBuffer: CVPixelBuffer, effects e: CameraEffects, wantMask: Bool, wantFaces: Bool) -> Output {
        var image = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = image.extent
        frame += 1

        let needFaces = wantFaces || e.touchUp > 0.01 || e.studioLight > 0.01 || e.lowLight == .auto
        if needFaces, frame % 5 == 1 { detectFaces(pixelBuffer, extent: extent) }
        if !needFaces { faces = [] }

        // 1–2. Clean up sensor noise, then brighten if the room is dark.
        if frame % 6 == 1 || e.lowLight != .auto {
            let region = faces.first?.insetBy(dx: -faces[0].width * 0.2, dy: -faces[0].height * 0.2).intersection(extent)
            exposure.update(luma: e.lowLight == .auto ? averageLuma(image, in: region ?? extent) : 0.5, mode: e.lowLight)
        }
        let nr = CIFilter.noiseReduction()
        nr.inputImage = image
        nr.noiseLevel = Float(exposure.noiseLevel + 0.01 * e.touchUp)
        nr.sharpness = 0.45
        image = nr.outputImage ?? image
        if exposure.ev > 0.02 {
            let ex = CIFilter.exposureAdjust()
            ex.inputImage = image
            ex.ev = Float(exposure.ev)
            image = ex.outputImage ?? image
            let hs = CIFilter.highlightShadowAdjust()
            hs.inputImage = image
            hs.shadowAmount = Float(exposure.shadowLift)
            hs.highlightAmount = 0.9  // keep a bright window from blowing out
            image = hs.outputImage ?? image
        }

        // 3–4. Color.
        image = applyWarmth(image, amount: e.warmth + lookWarmth(e.look))
        image = applyLook(image, e.look)

        // 5. Studio light: a soft key light on the face, darker edges.
        if e.studioLight > 0.01, let face = faces.first {
            let center = CIVector(x: face.midX, y: face.midY)
            let lit = CIFilter.exposureAdjust()
            lit.inputImage = image
            lit.ev = Float(0.55 * e.studioLight)
            let glow = Self.radialMask(center: center, inner: face.width * 0.55, outer: face.width * 2.2, strength: 1, extent: extent)
            image = Self.blend(lit.outputImage ?? image, over: image, mask: glow)
            let v = CIFilter.vignetteEffect()
            v.inputImage = image
            v.center = CGPoint(x: face.midX, y: face.midY)
            v.radius = Float(max(extent.width, extent.height) * 0.55)
            v.intensity = Float(0.55 * e.studioLight)
            v.falloff = 0.6
            image = (v.outputImage ?? image).cropped(to: extent)
        }

        // 6. Touch up: soften skin inside each face, leaving the rest sharp.
        if e.touchUp > 0.01, !faces.isEmpty {
            let soft = image.clampedToExtent().applyingGaussianBlur(sigma: 1.5 + 3.5 * e.touchUp).cropped(to: extent)
            var mask = CIImage(color: .black).cropped(to: extent)
            for face in faces.prefix(3) {
                let m = Self.radialMask(
                    center: CIVector(x: face.midX, y: face.midY - face.height * 0.05),
                    inner: face.width * 0.32, outer: face.width * 0.62,
                    strength: 0.75 * e.touchUp, extent: extent, verticalStretch: 1.3
                )
                let maxed = CIFilter.maximumCompositing()
                maxed.inputImage = m
                maxed.backgroundImage = mask
                mask = maxed.outputImage ?? mask
            }
            image = Self.blend(soft, over: image, mask: mask)
        }

        // 7. Background.
        var mask: CIImage?
        if e.replacesBackground || wantMask {
            mask = personMask(pixelBuffer, extent: extent)
            if wantMask, frame % 8 == 1 || personBox == nil, let mask {
                personBox = Self.boundingBox(of: mask, in: extent, context: context) ?? personBox
            }
        }
        if e.replacesBackground, let mask, let bg = backgroundImage(e.background, original: image, extent: extent) {
            image = Self.blend(image, over: bg, mask: mask)
        }

        return Output(image: image.cropped(to: extent), mask: mask, face: faces.first, personBox: personBox)
    }

    // MARK: Analysis

    private func detectFaces(_ pixelBuffer: CVPixelBuffer, extent: CGRect) {
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:])
        guard (try? handler.perform([faceRequest])) != nil else { return }
        let found = (faceRequest.results ?? [])
            .map { VNImageRectForNormalizedRect($0.boundingBox, Int(extent.width), Int(extent.height)) }
            .sorted { $0.width * $0.height > $1.width * $1.height }
        // Keep the last faces for a moment if detection blinks.
        if !found.isEmpty || frame % 30 == 1 { faces = found }
    }

    private func averageLuma(_ image: CIImage, in rect: CGRect) -> Double {
        let avg = CIFilter.areaAverage()
        avg.inputImage = image
        avg.extent = rect.isEmpty ? image.extent : rect
        guard let out = avg.outputImage else { return 0.5 }
        var px = [UInt8](repeating: 0, count: 4)
        context.render(out, toBitmap: &px, rowBytes: 4, bounds: out.extent, format: .RGBA8, colorSpace: nil)
        return (0.2126 * Double(px[0]) + 0.7152 * Double(px[1]) + 0.0722 * Double(px[2])) / 255
    }

    private func personMask(_ pixelBuffer: CVPixelBuffer, extent: CGRect) -> CIImage? {
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:])
        guard (try? handler.perform([segmentation])) != nil,
              let maskBuffer = segmentation.results?.first?.pixelBuffer else { return nil }
        let mask = CIImage(cvPixelBuffer: maskBuffer)
        // The mask is low resolution; scale it up and soften the edge.
        return mask
            .transformed(by: CGAffineTransform(scaleX: extent.width / mask.extent.width, y: extent.height / mask.extent.height))
            .clampedToExtent()
            .applyingGaussianBlur(sigma: 2.5)
            .cropped(to: extent)
    }

    /// Bounding box of mask pixels above 50%, from a small downsampled render.
    static func boundingBox(of mask: CIImage, in extent: CGRect, context: CIContext) -> CGRect? {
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
        return CGRect(x: CGFloat(minX) * sx, y: extent.height - CGFloat(maxY + 1) * sy,
                      width: CGFloat(maxX - minX + 1) * sx, height: CGFloat(maxY - minY + 1) * sy)
    }

    // MARK: Building blocks

    private func backgroundImage(_ bg: CameraEffects.Background, original: CIImage, extent: CGRect) -> CIImage? {
        switch bg {
        case .none:
            return nil
        case .blur(let strength):
            return original.clampedToExtent().applyingGaussianBlur(sigma: 10 + 30 * strength).cropped(to: extent)
        case .color(let c):
            return CIImage(color: CIColor(red: c.red, green: c.green, blue: c.blue)).cropped(to: extent)
        case .gradient(let index):
            let key = "g\(index)-\(Int(extent.width))x\(Int(extent.height))"
            if let background, background.key == key { return background.image }
            let presets = CameraEffects.gradients
            let g = presets[min(max(index, 0), presets.count - 1)]
            let f = CIFilter.linearGradient()
            f.point0 = CGPoint(x: extent.midX, y: extent.maxY)
            f.point1 = CGPoint(x: extent.midX, y: extent.minY)
            f.color0 = CIColor(red: g.top.red, green: g.top.green, blue: g.top.blue)
            f.color1 = CIColor(red: g.bottom.red, green: g.bottom.green, blue: g.bottom.blue)
            guard let img = f.outputImage?.cropped(to: extent) else { return nil }
            background = (key, img)
            return img
        case .image(let path):
            let key = "i\(path)-\(Int(extent.width))x\(Int(extent.height))"
            if let background, background.key == key { return background.image }
            guard let source = CIImage(contentsOf: URL(fileURLWithPath: path)) else { return nil }
            // Fill the frame, centered.
            let s = max(extent.width / source.extent.width, extent.height / source.extent.height)
            let scaled = source.transformed(by: CGAffineTransform(scaleX: s, y: s))
            let moved = scaled.transformed(by: CGAffineTransform(
                translationX: extent.midX - scaled.extent.midX, y: extent.midY - scaled.extent.midY
            ))
            let img = moved.cropped(to: extent)
            background = (key, img)
            return img
        }
    }

    private func lookWarmth(_ look: CameraEffects.Look) -> Double {
        switch look {
        case .warm: 0.5
        case .cool: -0.5
        default: 0
        }
    }

    private func applyWarmth(_ image: CIImage, amount: Double) -> CIImage {
        guard abs(amount) > 0.01 else { return image }
        let m = CIFilter.colorMatrix()
        m.inputImage = image
        m.rVector = CIVector(x: 1 + 0.08 * amount, y: 0, z: 0, w: 0)
        m.gVector = CIVector(x: 0, y: 1 + 0.01 * amount, z: 0, w: 0)
        m.bVector = CIVector(x: 0, y: 0, z: 1 - 0.08 * amount, w: 0)
        m.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        return m.outputImage ?? image
    }

    private func applyLook(_ image: CIImage, _ look: CameraEffects.Look) -> CIImage {
        switch look {
        case .natural, .warm, .cool:
            let v = CIFilter.vibrance()
            v.inputImage = image
            v.amount = 0.15
            return v.outputImage ?? image
        case .vivid:
            let v = CIFilter.vibrance()
            v.inputImage = image
            v.amount = 0.55
            let c = CIFilter.colorControls()
            c.inputImage = v.outputImage ?? image
            c.contrast = 1.06
            c.saturation = 1.05
            c.brightness = 0
            return c.outputImage ?? image
        case .film:
            let f = CIFilter.photoEffectInstant()
            f.inputImage = image
            return f.outputImage ?? image
        case .mono:
            let f = CIFilter.photoEffectMono()
            f.inputImage = image
            return f.outputImage ?? image
        }
    }

    /// A soft spot: `strength` gray inside `inner`, fading to black at `outer`.
    static func radialMask(center: CIVector, inner: CGFloat, outer: CGFloat, strength: Double, extent: CGRect, verticalStretch: CGFloat = 1) -> CIImage {
        let g = CIFilter.radialGradient()
        g.center = CGPoint(x: center.x, y: center.y)
        g.radius0 = Float(inner)
        g.radius1 = Float(outer)
        g.color0 = CIColor(red: strength, green: strength, blue: strength)
        g.color1 = CIColor(red: 0, green: 0, blue: 0)
        var out = g.outputImage ?? CIImage(color: .black)
        if verticalStretch != 1 {
            out = out.transformed(by: CGAffineTransform(translationX: center.x, y: center.y)
                .scaledBy(x: 1, y: verticalStretch)
                .translatedBy(x: -center.x, y: -center.y))
        }
        return out.cropped(to: extent)
    }

    static func blend(_ top: CIImage, over bottom: CIImage, mask: CIImage) -> CIImage {
        let f = CIFilter.blendWithMask()
        f.inputImage = top
        f.backgroundImage = bottom
        f.maskImage = mask
        return f.outputImage ?? bottom
    }
}

struct OldExposure: Sendable {
    var target: Double = 0.42
    static let maxEV: Double = 1.6
    private(set) var ev: Double = 0

    init() {}

    /// `luma` is the average brightness (0…1) of the face or frame before adjustment.
    @discardableResult
    mutating func update(luma: Double, mode: CameraEffects.LowLight) -> Double {
        switch mode {
        case .off:
            ev = 0
        case .manual(let amount):
            ev = min(max(amount, 0), 1) * Self.maxEV
        case .auto:
            let desired = min(max(log2(target / max(luma, 0.02)), 0), Self.maxEV)
            ev += (desired - ev) * 0.15
        }
        return ev
    }

    /// Shadow lift and noise reduction grow with the boost, since dark
    /// webcam footage is mostly noise in the shadows.
    var shadowLift: Double { min(0.6, ev * 0.4) }
    var noiseLevel: Double { 0.01 + 0.025 * ev / Self.maxEV }
}
