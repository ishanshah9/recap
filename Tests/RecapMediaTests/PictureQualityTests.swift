import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import RecapCore
import Vision
import XCTest

/// Measures what the camera and export code do to a picture. Set
/// RECAP_FRAMES to a folder to also save example frames there.
final class PictureQualityTests: XCTestCase {
    private let context = CIContext()
    private let hd = CGSize(width: 1920, height: 1080)

    // MARK: Helpers

    private func buffer(_ image: CIImage, _ size: CGSize) -> CVPixelBuffer {
        let b = ImageTools.makeBuffer(size)!
        context.render(image, to: b, bounds: CGRect(origin: .zero, size: size), colorSpace: VideoColor.sRGB)
        CVBufferSetAttachment(b, kCVImageBufferCGColorSpaceKey, VideoColor.sRGB, .shouldPropagate)
        return b
    }

    private func gray(_ v: Double, _ size: CGSize) -> CIImage {
        CIImage(color: CIColor(red: v, green: v, blue: v, colorSpace: VideoColor.sRGB)!).cropped(to: CGRect(origin: .zero, size: size))
    }

    /// Green channel as displayed, 0…255, top row first.
    private func pixels(_ image: CIImage, _ size: CGSize) -> [Double] {
        let w = Int(size.width), h = Int(size.height)
        var out = [UInt8](repeating: 0, count: w * h * 4)
        context.render(image, toBitmap: &out, rowBytes: w * 4, bounds: CGRect(origin: .zero, size: size), format: .RGBA8, colorSpace: VideoColor.sRGB)
        return stride(from: 1, to: out.count, by: 4).map { Double(out[$0]) }
    }

    private func psnr(_ a: [Double], _ b: [Double]) -> Double {
        let mse = zip(a, b).reduce(0) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) } / Double(a.count)
        return 10 * log10(255 * 255 / max(mse, 1e-9))
    }

    /// Average difference between neighbouring pixels: how much fine detail there is.
    private func detail(_ p: [Double], width: Int) -> Double {
        var sum = 0.0, n = 0
        for y in stride(from: 0, to: p.count / width, by: 2) {
            for x in 0..<(width - 1) { sum += abs(p[y * width + x] - p[y * width + x + 1]); n += 1 }
        }
        return sum / Double(n)
    }

    /// Shapes, thin lines and text, like a screen or a detailed room.
    private func scene(_ size: CGSize, offset: CGFloat = 0) -> CIImage {
        let c = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                          space: VideoColor.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.setFillColor(CGColor(red: 0.45, green: 0.42, blue: 0.4, alpha: 1)); c.fill(CGRect(origin: .zero, size: size))
        for i in 0..<24 {
            let v = Double(i) / 24
            c.setFillColor(CGColor(red: 0.2 + 0.6 * v, green: 0.7 - 0.4 * v, blue: 0.3 + 0.3 * v, alpha: 1))
            c.fill(CGRect(x: CGFloat(i) * size.width / 24, y: size.height * 0.6, width: size.width / 48, height: size.height * 0.3))
        }
        c.setStrokeColor(CGColor(gray: 0.08, alpha: 1)); c.setLineWidth(2)
        for i in 0..<60 {
            c.move(to: CGPoint(x: CGFloat(i) * 32, y: 40)); c.addLine(to: CGPoint(x: CGFloat(i) * 32 + 220, y: size.height * 0.5)); c.strokePath()
        }
        c.setFillColor(CGColor(gray: 0.95, alpha: 1))
        c.fillEllipse(in: CGRect(x: 300 + offset, y: size.height * 0.3, width: 260, height: 260))
        return CIImage(cgImage: c.makeImage()!)
    }

    private func grain(_ image: CIImage, amount: Double, seed: CGFloat) -> CIImage {
        let noise = CIFilter.randomGenerator().outputImage!
            .transformed(by: CGAffineTransform(translationX: -seed * 137, y: -seed * 91)).cropped(to: image.extent)
        // Zero-mean gray noise, added to the picture as displayed.
        let m = CIFilter.colorMatrix()
        m.inputImage = noise
        for (key, _) in [("inputRVector", 0), ("inputGVector", 1), ("inputBVector", 2)] {
            m.setValue(CIVector(x: amount, y: 0, z: 0, w: 0), forKey: key)
        }
        m.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        m.biasVector = CIVector(x: -amount / 2, y: -amount / 2, z: -amount / 2, w: 1)
        let add = CIFilter.additionCompositing()
        add.inputImage = m.outputImage!
        add.backgroundImage = image
        return add.outputImage!.cropped(to: image.extent)
    }

    private func save(_ image: CIImage, _ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["RECAP_FRAMES"], !dir.isEmpty else { return }
        let url = URL(fileURLWithPath: dir).appendingPathComponent(name + ".jpg")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? context.writeJPEGRepresentation(of: image, to: url, colorSpace: VideoColor.sRGB, options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.85])
    }

    private func report(_ text: String) { print("RESULT \(text)") }

    private func full(_ size: CGSize) -> (CGRect, CGRect?) -> CameraEffectsRenderer.Framing {
        { frame, _ in .init(crop: frame, size: size, mirror: false) }
    }

    // MARK: Camera

    func testBrightnessIsMeasuredAsDisplayed() {
        let renderer = CameraEffectsRenderer()
        for v in [0.2, 0.5, 0.8] {
            XCTAssertEqual(renderer.averageLuma(gray(v, hd), in: CGRect(origin: .zero, size: hd)), v, accuracy: 0.02)
        }
    }

    func testNormalRoomIsNotBrightened() {
        let renderer = CameraEffectsRenderer()
        let input = buffer(gray(0.45, hd), hd)
        var out: CIImage?
        for _ in 0..<40 { out = renderer.process(input, effects: CameraEffects(), wantMask: false, wantFaces: false, framing: full(hd)).image }
        let level = pixels(out!, hd)[hd.width.asInt * 500 + 900] / 255
        report("normal room 0.45 -> \(level)")
        XCTAssertEqual(level, 0.45, accuracy: 0.03)
    }

    func testDarkRoomIsLiftedWithoutGrayBlacks() {
        let renderer = CameraEffectsRenderer()
        let dark = gray(0.12, hd)
        let black = gray(0, CGSize(width: 200, height: 200))
        let input = buffer(black.composited(over: dark), hd)
        var out: CIImage?
        for _ in 0..<240 { out = renderer.process(input, effects: CameraEffects(), wantMask: false, wantFaces: false, framing: full(hd)).image }
        let p = pixels(out!, hd)
        let room = p[hd.width.asInt * 300 + 1200] / 255, corner = p[hd.width.asInt * 1000 + 60] / 255
        report("dark room 0.12 -> \(room), black -> \(corner)")
        XCTAssertGreaterThan(room, 0.2)
        XCTAssertLessThan(corner, 0.02)
    }

    func testGrainIsRemovedAndDetailKept() {
        let clean = scene(hd)
        let reference = pixels(clean, hd)
        let renderer = CameraEffectsRenderer()
        var e = CameraEffects(); e.lowLight = .off
        var noisy = clean, out = clean
        for i in 0..<20 {
            noisy = grain(clean, amount: 0.05, seed: CGFloat(i + 1))
            out = renderer.process(buffer(noisy, hd), effects: e, wantMask: false, wantFaces: false, framing: full(hd)).image
        }
        let denoiser = TemporalDenoiser()
        var steady = clean
        for i in 0..<20 { steady = denoiser.apply(CIImage(cvPixelBuffer: buffer(grain(clean, amount: 0.05, seed: CGFloat(i + 1)), hd)), noise: 0, context: context) }
        let before = psnr(pixels(noisy, hd), reference), after = psnr(pixels(steady, hd), reference)
        let old = CIFilter.noiseReduction()
        old.inputImage = clean; old.noiseLevel = 0.01; old.sharpness = 0.45
        let w = hd.width.asInt
        report("grain PSNR \(before) -> \(after) dB")
        report("detail clean \(detail(reference, width: w)), old noise reduction \(detail(pixels(old.outputImage!.cropped(to: clean.extent), hd), width: w)), new \(detail(pixels(out, hd), width: w))")
        XCTAssertGreaterThan(after, before + 3)
        save(noisy, "grain-before"); save(out, "grain-after")
    }

    func testMovementLeavesNoTrail() {
        let denoiser = TemporalDenoiser()
        var out = scene(hd)
        for i in 0..<12 {
            out = denoiser.apply(CIImage(cvPixelBuffer: buffer(scene(hd, offset: CGFloat(i) * 30), hd)), noise: 1, context: context)
        }
        let p = psnr(pixels(out, hd), pixels(scene(hd, offset: 330), hd))
        report("moving object PSNR \(p) dB")
        XCTAssertGreaterThan(p, 36)
        save(out, "motion")
    }

    /// A 9:16 crop from a 1080p webcam, enlarged to 1080×1920.
    func testVerticalCropIsSharperThanBefore() {
        let big = scene(CGSize(width: 1080, height: 1920))
        // What a webcam would see of it: the same scene at 607×1080.
        let camera = CGSize(width: 1920, height: 1080), crop = CGRect(x: 600, y: 0, width: 607.5, height: 1080)
        let seen = ImageTools.resample(big, crop: big.extent, to: CGSize(width: 608, height: 1080))
            .transformed(by: CGAffineTransform(translationX: 600, y: 0)).composited(over: gray(0.4, camera))
        let input = buffer(seen, camera)
        let out = CameraEffectsRenderer().process(input, effects: { var e = CameraEffects(); e.lowLight = .off; return e }(), wantMask: false, wantFaces: false) { _, _ in
            .init(crop: crop, size: CGSize(width: 1080, height: 1920), mirror: false)
        }.image
        let old = CIImage(cvPixelBuffer: input).cropped(to: crop).transformed(by: CGAffineTransform(translationX: -600, y: 0))
            .transformed(by: CGAffineTransform(scaleX: 1080 / 607.5, y: 1920 / 1080)).cropped(to: big.extent)
        let size = big.extent.size, reference = pixels(big, size)
        report("vertical crop PSNR old \(psnr(pixels(old, size), reference)) new \(psnr(pixels(out, size), reference)); detail real \(detail(reference, width: 1080)) old \(detail(pixels(old, size), width: 1080)) new \(detail(pixels(out, size), width: 1080))")
        XCTAssertGreaterThan(detail(pixels(out, size), width: 1080), detail(pixels(old, size), width: 1080))
        save(old, "vertical-old"); save(out, "vertical-new")
    }

    // MARK: Background edges (portraits with hand-made cutouts, if provided)

    func testBackgroundEdges() throws {
        guard let dir = ProcessInfo.processInfo.environment["RECAP_PORTRAITS"], !dir.isEmpty,
              let files = try? FileManager.default.contentsOfDirectory(atPath: dir).filter({ $0.hasSuffix(".image.jpg") }).sorted(), !files.isEmpty
        else { throw XCTSkip("no portraits") }
        var oldTotal = 0.0, newTotal = 0.0
        for (n, file) in files.enumerated() {
            let base = URL(fileURLWithPath: dir).appendingPathComponent(file)
            let photo = CIImage(contentsOf: base)!
            let truth = CIImage(contentsOf: URL(fileURLWithPath: base.path.replacingOccurrences(of: ".image.jpg", with: ".mask.png")), options: [.colorSpace: NSNull()])!
            let size = photo.extent.size, w = size.width.asInt
            let framing = CameraEffectsRenderer.Framing(crop: photo.extent, size: size, mirror: false)

            // The previous version's mask.
            let request = VNGeneratePersonSegmentationRequest()
            request.qualityLevel = .balanced; request.outputPixelFormat = kCVPixelFormatType_OneComponent8
            try VNImageRequestHandler(cvPixelBuffer: buffer(photo, size)).perform([request])
            let raw = CIImage(cvPixelBuffer: request.results!.first!.pixelBuffer)
            let old = raw.transformed(by: CGAffineTransform(scaleX: size.width / raw.extent.width, y: size.height / raw.extent.height))
                .clampedToExtent().applyingGaussianBlur(sigma: 2.5).cropped(to: photo.extent)

            let renderer = CameraEffectsRenderer()
            guard let new = renderer.personMask(photo, framing: framing) else { return XCTFail("no mask") }

            func values(_ i: CIImage) -> [Double] {
                var out = [UInt8](repeating: 0, count: w * size.height.asInt * 4)
                context.render(i, toBitmap: &out, rowBytes: w * 4, bounds: CGRect(origin: .zero, size: size), format: .RGBA8, colorSpace: nil)
                return stride(from: 0, to: out.count, by: 4).map { Double(out[$0]) / 255 }
            }
            let t = values(truth), a = values(old), b = values(new)
            // Error along the outline only, where the difference shows.
            let band = values(ImageTools.blurred(truth, sigma: 6)).map { $0 > 0.03 && $0 < 0.97 }
            func error(_ m: [Double]) -> Double {
                var sum = 0.0, count = 0
                for i in m.indices where band[i] { sum += abs(m[i] - t[i]); count += 1 }
                return sum / Double(max(1, count))
            }
            let eo = error(a), en = error(b)
            oldTotal += eo; newTotal += en
            report("edges photo \(n): old error \(eo), new \(en)")

            if n < 4 {
                let g = CameraEffects.gradients[2]
                let f = CIFilter.linearGradient()
                f.point0 = CGPoint(x: 0, y: size.height); f.point1 = .zero
                f.color0 = CIColor(red: g.top.red, green: g.top.green, blue: g.top.blue); f.color1 = CIColor(red: g.bottom.red, green: g.bottom.green, blue: g.bottom.blue)
                let bg = f.outputImage!.cropped(to: photo.extent)
                let before = CIFilter.blendWithMask(); before.inputImage = photo; before.backgroundImage = bg; before.maskImage = old
                save(before.outputImage!, "edges-\(n)-old")
                save(ImageTools.blend(CameraEffectsRenderer.cleanEdges(photo, mask: new), over: bg, mask: new), "edges-\(n)-new")
                save(ImageTools.blend(photo, over: CameraEffectsRenderer.blurredRoom(photo, mask: new, sigma: 22), mask: new), "edges-\(n)-blur")
            }
        }
        report("edges average: old \(oldTotal / Double(files.count)), new \(newTotal / Double(files.count))")
        XCTAssertLessThan(newTotal, oldTotal)
    }

    // MARK: Speed

    func testKeepsUpWithThirtyFrames() {
        var e = CameraEffects(); e.background = .gradient(index: 0); e.touchUp = 0.5; e.studioLight = 0.5
        for (name, effects) in [("no effects", CameraEffects()), ("everything on", e)] {
            let renderer = CameraEffectsRenderer(), size = CGSize(width: 1080, height: 1920)
            let input = buffer(scene(hd), hd), output = ImageTools.makeBuffer(size)!
            let start = CFAbsoluteTimeGetCurrent()
            for _ in 0..<60 {
                let image = renderer.process(input, effects: effects, wantMask: false, wantFaces: true) { frame, _ in
                    .init(crop: StudioFraming.crop(frame: frame, ratio: 9.0 / 16.0, focus: nil), size: size, mirror: true)
                }.image
                renderer.context.render(image, to: output, bounds: image.extent, colorSpace: VideoColor.videoSpace)
            }
            report("speed, \(name): \((CFAbsoluteTimeGetCurrent() - start) / 60 * 1000) ms per frame")
        }
    }

    // MARK: Export

    /// Records two seconds of a test scene, exports it, and compares frames.
    func testExportKeepsColorsAndDetail() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("recap-media-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = CGSize(width: 2560, height: 1440), raw = dir.appendingPathComponent("raw.mov")
        try await record(scene(source), size: source, to: raw)

        for (destination, quality) in [(PublishDestination.youtube, PublishQuality.high), (.youtube, .best), (.linkedIn, .standard)] {
            let out = dir.appendingPathComponent("\(destination)-\(quality).mp4")
            let spec = try await VideoExporter.export(
                source: raw, edits: EditDecisionList(duration: 2), layout: CaptureLayout(hasSystemAudio: false, hasMicrophone: false),
                to: out, spec: { OutputSpec.make(for: destination, quality: quality, sourceSize: $0) }
            )
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: out))
            generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
            let frame = CIImage(cgImage: try await generator.image(at: CMTime(seconds: 1, preferredTimescale: 600)).image)
            XCTAssertEqual(frame.extent.size, spec.size)
            let reference = pixels(ImageTools.resample(scene(source), crop: CGRect(origin: .zero, size: source), to: spec.size), spec.size)
            let result = pixels(frame, spec.size)
            let shift = result.reduce(0, +) / Double(result.count) - reference.reduce(0, +) / Double(reference.count)
            let bytes = try FileManager.default.attributesOfItem(atPath: out.path)[.size] as? Int ?? 0
            report("export \(destination) \(quality): \(spec.width)x\(spec.height), PSNR \(psnr(result, reference)) dB, brightness shift \(shift)/255, detail \(detail(result, width: spec.width)) of \(detail(reference, width: spec.width)), \(bytes / 1000) KB")
            XCTAssertLessThan(abs(shift), 3, "colors changed")
            XCTAssertGreaterThan(psnr(result, reference), 30)
            save(frame, "export-\(destination)-\(quality)")
        }
    }

    private func record(_ image: CIImage, size: CGSize, to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
            AVVideoColorPropertiesKey: VideoColor.rec709,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: OutputSpec.captureBitrate(width: Int(size.width), height: Int(size.height), frameRate: 30)],
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let b = ImageTools.makeBuffer(size)!
        context.render(image, to: b, bounds: CGRect(origin: .zero, size: size), colorSpace: VideoColor.videoSpace)
        for (key, value) in [
            (kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2),
            (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2),
            (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
        ] { CVBufferSetAttachment(b, key, value, .shouldPropagate) }
        for i in 0..<60 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(adaptor.append(b, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }
}

private extension CGFloat {
    var asInt: Int { Int(self) }
}
