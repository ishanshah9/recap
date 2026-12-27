import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import RecapCore
import Vision

/// Turns raw webcam frames into the finished picture with Core Image and
/// Vision. Used only on the camera queue.
///
/// Per frame, in order: grain removal → crop, mirror and resize → sharpening
/// → low-light curve → warmth and look → studio light → touch-up →
/// background. Everything after the resize works on the picture that ends up
/// in the video, so detail is only resampled once.
final class CameraEffectsRenderer {
    let context = CIContext(options: [.cacheIntermediates: false])

    /// Which part of the camera picture to use, and the size to make it.
    struct Framing: Equatable {
        var crop: CGRect
        var size: CGSize
        var mirror: Bool
    }

    struct Output {
        /// The finished picture, `Framing.size` large, origin bottom-left.
        var image: CIImage
        /// Person mask (white = you), when a background or cutout needed one.
        var mask: CIImage?
        /// Bounding box of the person mask, measured every few frames.
        var personBox: CGRect?
    }

    private let segmentation: VNGeneratePersonSegmentationRequest = {
        let r = VNGeneratePersonSegmentationRequest()
        r.qualityLevel = .accurate
        r.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return r
    }()
    private let faceRequest = VNDetectFaceRectanglesRequest()
    private let denoiser = TemporalDenoiser()
    private let visionPool = BufferPool()
    private let maskPool = BufferPool(format: kCVPixelFormatType_OneComponent8)
    private var previousMask: (image: CIImage, framing: Framing)?
    private var maskMilliseconds = 0.0
    private var exposure = ExposureController()
    private var curve: (ev: Double, data: Data)?
    private var frame = 0
    private var faces: [CGRect] = []
    private var personBox: CGRect?
    private var background: (key: String, image: CIImage)?

    /// Call when the camera or its mode changes.
    func reset() {
        denoiser.reset()
        previousMask = nil
        faces = []
        personBox = nil
        exposure = ExposureController()
    }

    /// `framing` is asked where to crop, given the camera's full frame and
    /// the largest face in it (both in camera coordinates).
    func process(
        _ pixelBuffer: CVPixelBuffer, effects e: CameraEffects, wantMask: Bool, wantFaces: Bool,
        framing makeFraming: (_ frame: CGRect, _ face: CGRect?) -> Framing
    ) -> Output {
        let camera = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = camera.extent
        frame += 1

        let needFaces = wantFaces || e.touchUp > 0.01 || e.studioLight > 0.01 || e.lowLight == .auto
        if needFaces, frame % 5 == 1 { detectFaces(pixelBuffer, extent: extent) }
        if !needFaces { faces = [] }

        if frame % 6 == 1 || e.lowLight != .auto {
            let face = faces.first.map { $0.insetBy(dx: $0.width * 0.1, dy: $0.height * 0.1).intersection(extent) }
            let luma = e.lowLight == .auto ? averageLuma(camera, in: face ?? extent) : 0.5
            exposure.update(luma: luma, isFace: face != nil, mode: e.lowLight)
        }

        // 1. Average out grain where nothing moves.
        let clean = denoiser.apply(camera, noise: exposure.noise, context: context)

        // 2. Crop, resize and mirror to the final picture.
        let f = makeFraming(extent, faces.first)
        let bounds = CGRect(origin: .zero, size: f.size)
        let scale = f.size.height / f.crop.height
        let flip = CGAffineTransform(translationX: f.size.width, y: 0).scaledBy(x: -1, y: 1)
        var image = ImageTools.resample(clean, crop: f.crop, to: f.size)
        if f.mirror { image = image.transformed(by: flip).cropped(to: bounds) }
        // The same mapping for the faces found in the camera picture.
        var toPicture = CGAffineTransform(scaleX: f.size.width / f.crop.width, y: scale).translatedBy(x: -f.crop.minX, y: -f.crop.minY)
        if f.mirror { toPicture = toPicture.concatenating(flip) }
        let faces = self.faces.map { $0.applying(toPicture) }

        // The person mask comes from the clean picture, before any styling.
        var mask: CIImage?
        if e.replacesBackground || wantMask {
            mask = personMask(image, framing: f)
            if wantMask, frame % 8 == 1 || personBox == nil, let mask {
                personBox = Self.boundingBox(of: mask, in: bounds, context: context) ?? personBox
            }
        }

        // 3. Sharpen: webcams are soft, and enlarging a crop softens more.
        // Less in the dark, where it would mostly sharpen grain.
        let enlarged = min(1, max(0, Double(scale) - 1))
        image = ImageTools.sharpened(image, amount: (0.35 + 0.4 * enlarged) * (1 - 0.8 * exposure.noise), radius: 1.6 * max(1, Double(scale)))

        // 4. Brighten a dark room.
        if exposure.ev > 0.02 { image = brighten(image, ev: exposure.ev) }

        // 5. Color.
        image = applyWarmth(image, amount: e.warmth + lookWarmth(e.look))
        image = applyLook(image, e.look)

        // 6. Studio light: a soft key light on the face, darker edges.
        if e.studioLight > 0.01, let face = faces.first {
            let center = CIVector(x: face.midX, y: face.midY)
            let glow = Self.radialMask(center: center, inner: face.width * 0.55, outer: face.width * 2.2, strength: 1, extent: bounds)
            image = ImageTools.blend(brighten(image, ev: 0.7 * e.studioLight), over: image, mask: glow)
            let v = CIFilter.vignetteEffect()
            v.inputImage = image
            v.center = CGPoint(x: face.midX, y: face.midY)
            v.radius = Float(max(bounds.width, bounds.height) * 0.55)
            v.intensity = Float(0.55 * e.studioLight)
            v.falloff = 0.6
            image = (v.outputImage ?? image).cropped(to: bounds)
        }

        // 7. Touch up: even out skin inside each face, keeping eyes, brows,
        // lips and outlines sharp.
        if e.touchUp > 0.01, !faces.isEmpty {
            var skin = CIImage(color: .black).cropped(to: bounds)
            for face in faces.prefix(3) {
                let m = Self.radialMask(
                    center: CIVector(x: face.midX, y: face.midY),
                    inner: face.width * 0.4, outer: face.width * 0.68,
                    strength: 0.85 * e.touchUp, extent: bounds, verticalStretch: 1.3
                )
                let maxed = CIFilter.maximumCompositing()
                maxed.inputImage = m
                maxed.backgroundImage = skin
                skin = maxed.outputImage ?? skin
            }
            image = ImageTools.blend(Self.smoothedSkin(image, faceWidth: faces[0].width), over: image, mask: skin)
        }

        // 8. Background.
        if e.replacesBackground, let mask, let bg = backgroundImage(e.background, original: image, mask: mask, extent: bounds) {
            // Edge pixels still contain some of your real room; use your own
            // colors there, so there's no outline of it around you.
            var person = image
            if case .blur = e.background {} else { person = Self.cleanEdges(image, mask: mask) }
            image = ImageTools.blend(person, over: bg, mask: mask)
        }

        return Output(image: image.cropped(to: bounds), mask: mask, personBox: personBox)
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

    /// Average brightness as displayed (sRGB), 0…1.
    func averageLuma(_ image: CIImage, in rect: CGRect) -> Double {
        let avg = CIFilter.areaAverage()
        avg.inputImage = image
        avg.extent = rect.isEmpty ? image.extent : rect
        guard let out = avg.outputImage else { return 0.5 }
        var px = [UInt8](repeating: 0, count: 4)
        // Ask for sRGB explicitly: without a color space Core Image returns
        // linear light, which reads a normal room (0.5) as dark (0.2).
        context.render(out, toBitmap: &px, rowBytes: 4, bounds: out.extent, format: .RGBA8, colorSpace: VideoColor.sRGB)
        return (0.2126 * Double(px[0]) + 0.7152 * Double(px[1]) + 0.0722 * Double(px[2])) / 255
    }

    /// Finds the person and refines the outline against the picture itself.
    func personMask(_ image: CIImage, framing: Framing) -> CIImage? {
        // Vision scales its input down anyway; give it the final crop so all
        // of its resolution goes to what's in the video.
        let s = min(1, 1024 / max(framing.size.width, framing.size.height))
        let small = CGSize(width: (framing.size.width * s).rounded(), height: (framing.size.height * s).rounded())
        guard let input = visionPool.next(small) else { return nil }
        context.render(
            ImageTools.resample(image, crop: CGRect(origin: .zero, size: framing.size), to: small),
            to: input, bounds: CGRect(origin: .zero, size: small), colorSpace: VideoColor.sRGB
        )

        let started = CFAbsoluteTimeGetCurrent()
        let handler = VNImageRequestHandler(cvPixelBuffer: input, options: [:])
        guard (try? handler.perform([segmentation])) != nil,
              let raw = segmentation.results?.first?.pixelBuffer else { return previousMask?.image }
        adaptMaskQuality(milliseconds: (CFAbsoluteTimeGetCurrent() - started) * 1000)

        // The mask holds plain numbers, not colors: no color conversion.
        let mask = CIImage(cvPixelBuffer: raw, options: [.colorSpace: NSNull()])
        var refined = Self.refine(mask, guide: image, size: framing.size)

        // Average with the previous mask so the outline doesn't shimmer.
        if let previousMask, previousMask.framing == framing {
            let mix = CIFilter.dissolveTransition()
            mix.inputImage = previousMask.image
            mix.targetImage = refined
            mix.time = 0.65
            refined = (mix.outputImage ?? refined).cropped(to: refined.extent)
        }
        guard let store = maskPool.next(framing.size) else { return refined }
        context.render(refined, to: store, bounds: refined.extent, colorSpace: nil)
        let saved = CIImage(cvPixelBuffer: store, options: [.colorSpace: NSNull()])
        previousMask = (saved, framing)
        return saved
    }

    /// The most accurate mask takes about 30 ms on some Macs, too slow for
    /// smooth video. Drop to the faster one if this Mac can't keep up.
    private func adaptMaskQuality(milliseconds: Double) {
        guard segmentation.qualityLevel == .accurate, frame > 15 else { return }
        maskMilliseconds = maskMilliseconds == 0 ? milliseconds : maskMilliseconds * 0.9 + milliseconds * 0.1
        if maskMilliseconds > 20 {
            segmentation.qualityLevel = .balanced
            previousMask = nil
        }
    }

    /// Enlarges the low-resolution mask, snapping its outline to edges in
    /// the picture, then tightens the soft border.
    static func refine(_ mask: CIImage, guide: CIImage, size: CGSize) -> CIImage {
        let bounds = CGRect(origin: .zero, size: size)
        let enlarged = ImageTools.resample(mask, crop: mask.extent, to: size)
        var out = enlarged
        if let f = CIFilter(name: "CIGuidedFilter") {
            f.setValue(enlarged.clampedToExtent(), forKey: kCIInputImageKey)
            f.setValue(guide.clampedToExtent(), forKey: "inputGuideImage")
            f.setValue(max(4, size.height / 180), forKey: kCIInputRadiusKey)
            f.setValue(0.0005, forKey: "inputEpsilon")
            out = f.outputImage?.cropped(to: bounds) ?? enlarged
        }
        return ImageTools.levels(out, low: 0.15, high: 0.9).cropped(to: bounds)
    }

    /// Replaces the colors along the outline with colors from just inside it.
    static func cleanEdges(_ image: CIImage, mask: CIImage) -> CIImage {
        let extent = image.extent
        let inside = ImageTools.levels(mask, low: 0.85, high: 0.98)
        let clear = CIImage(color: .clear).cropped(to: extent)
        // Blurring the solid part spreads its colors outward; dividing by
        // the blurred coverage (the matrix does this) makes them full strength.
        let spread = ImageTools.blend(image, over: clear, mask: inside)
            .applyingGaussianBlur(sigma: max(3, extent.height / 200)).cropped(to: extent)
        let solid = CIFilter.colorMatrix()
        solid.inputImage = spread
        solid.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        solid.biasVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        guard let colors = solid.outputImage?.cropped(to: extent) else { return image }
        // Where nothing solid is nearby (fine strands), keep the original.
        let coverage = CIFilter.colorMatrix()
        coverage.inputImage = spread
        coverage.rVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        coverage.gVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        coverage.bVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        coverage.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        coverage.biasVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        let near = ImageTools.levels((coverage.outputImage ?? inside).cropped(to: extent), low: 0.02, high: 0.15)
        let filled = ImageTools.blend(colors, over: image, mask: near)
        return ImageTools.blend(image, over: filled, mask: inside)
    }

    /// Evens out blotches while leaving strong edges (eyes, lips) alone.
    static func smoothedSkin(_ image: CIImage, faceWidth: CGFloat) -> CIImage {
        guard let f = CIFilter(name: "CIGuidedFilter") else {
            return ImageTools.blurred(image, sigma: max(1.5, faceWidth / 120))
        }
        f.setValue(image.clampedToExtent(), forKey: kCIInputImageKey)
        f.setValue(image.clampedToExtent(), forKey: "inputGuideImage")
        f.setValue(max(3, faceWidth / 40), forKey: kCIInputRadiusKey)
        f.setValue(0.002, forKey: "inputEpsilon")
        return f.outputImage?.cropped(to: image.extent) ?? image
    }

    func brighten(_ image: CIImage, ev: Double) -> CIImage {
        let step = (ev * 50).rounded() / 50
        let data: Data
        if let curve, curve.ev == step {
            data = curve.data
        } else {
            data = LowLightCurve.table(ev: step).flatMap { [$0, $0, $0] }.withUnsafeBufferPointer { Data(buffer: $0) }
            curve = (step, data)
        }
        let f = CIFilter.colorCurves()
        f.inputImage = image
        f.curvesData = data
        f.curvesDomain = CIVector(x: 0, y: 1)
        f.colorSpace = VideoColor.sRGB
        return f.outputImage ?? image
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

    private func backgroundImage(_ bg: CameraEffects.Background, original: CIImage, mask: CIImage, extent: CGRect) -> CIImage? {
        switch bg {
        case .none:
            return nil
        case .blur(let strength):
            return Self.blurredRoom(original, mask: mask, sigma: (10 + 30 * strength) * Double(extent.height) / 1080)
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
            let crop = StudioFraming.crop(frame: source.extent, ratio: extent.width / extent.height, focus: nil)
            let filled = ImageTools.resample(source, crop: crop, to: extent.size)
            // Render once; decoding and scaling a photo every frame is slow.
            guard let store = ImageTools.makeBuffer(extent.size) else { return filled }
            context.render(filled, to: store, bounds: extent, colorSpace: VideoColor.sRGB)
            let img = CIImage(cvPixelBuffer: store, options: [.colorSpace: VideoColor.sRGB])
            background = (key, img)
            return img
        }
    }

    /// Blurs the room without you in it, so your outline doesn't glow.
    static func blurredRoom(_ image: CIImage, mask: CIImage, sigma: Double) -> CIImage {
        let extent = image.extent
        let clear = CIImage(color: .clear).cropped(to: extent)
        let you = ImageTools.levels(ImageTools.blurred(mask, sigma: 4), low: 0.02, high: 0.3)
        let room = ImageTools.blend(clear, over: image, mask: you)
        let solid = CIFilter.colorMatrix()
        solid.inputImage = room.applyingGaussianBlur(sigma: sigma).cropped(to: extent)
        solid.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        solid.biasVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        let plain = ImageTools.blurred(image, sigma: sigma)
        return (solid.outputImage ?? plain).cropped(to: extent)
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
}
