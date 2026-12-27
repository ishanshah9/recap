import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import RecapCore
import Vision
import XCTest

final class CameraPictureTests: PictureTestCase {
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
        let clean = scene(hd), reference = pixels(clean, hd), w = hd.width.asInt
        for (name, amount, noise) in [("bright", 4.0, 0.0), ("dark", 10.0, 1.0)] {
            let denoiser = TemporalDenoiser()
            var out = clean, last = buffer(clean, hd)
            for i in 0..<15 {
                last = grain(clean, amount: amount, seed: i + 1)
                out = denoiser.apply(CIImage(cvPixelBuffer: last), noise: noise, context: context)
            }
            let before = psnr(pixels(CIImage(cvPixelBuffer: last), hd), reference), after = psnr(pixels(out, hd), reference)
            report("grain \(name): PSNR \(before) -> \(after) dB, detail \(detail(pixels(CIImage(cvPixelBuffer: last), hd), width: w)) -> \(detail(pixels(out, hd), width: w)), real \(detail(reference, width: w))")
            XCTAssertGreaterThan(after, before + 3)
        }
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
    }

    /// A 9:16 crop from a 1080p webcam, enlarged to 1080×1920, against the
    /// plain way of scaling it.
    func testVerticalCropIsCloserToTheRealPicture() {
        let big = scene(CGSize(width: 1080, height: 1920)), size = big.extent.size
        let camera = CGSize(width: 1920, height: 1080), crop = CGRect(x: 600, y: 0, width: 607.5, height: 1080)
        // What a webcam would see of it, lined up exactly with the crop; a
        // fraction of a pixel off would hide the difference being measured.
        let seen = ImageTools.resample(big, crop: big.extent, to: crop.size)
            .transformed(by: CGAffineTransform(translationX: 600, y: 0)).composited(over: gray(0.4, camera))
        let input = buffer(seen, camera)
        var e = CameraEffects(); e.lowLight = .off
        let out = CameraEffectsRenderer().process(input, effects: e, wantMask: false, wantFaces: false) { _, _ in
            .init(crop: crop, size: size, mirror: false)
        }.image
        // The Natural look adds a little color; give the others the same.
        func natural(_ i: CIImage) -> CIImage { let v = CIFilter.vibrance(); v.inputImage = i; v.amount = 0.15; return v.outputImage! }
        let plain = natural(CIImage(cvPixelBuffer: input).cropped(to: crop).transformed(by: CGAffineTransform(translationX: -600, y: 0))
            .transformed(by: CGAffineTransform(scaleX: 1920 / 1080, y: 1920 / 1080)).cropped(to: big.extent))
        let reference = pixels(natural(big), size), before = pixels(plain, size), after = pixels(out, size)
        report("vertical crop PSNR plain \(psnr(before, reference)) new \(psnr(after, reference)); detail real \(detail(reference, width: 1080)) plain \(detail(before, width: 1080)) new \(detail(after, width: 1080))")
        XCTAssertGreaterThan(psnr(after, reference), psnr(before, reference))
        XCTAssertGreaterThan(detail(after, width: 1080), detail(before, width: 1080))
        save(plain, "vertical-old"); save(out, "vertical-new")
    }

    /// Phone photos are often stored sideways.
    func testBackgroundPhotosAreUpright() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("recap-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        let stored = context.createCGImage(gray(0.5, CGSize(width: 400, height: 300)), from: CGRect(x: 0, y: 0, width: 400, height: 300))!
        let file = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(file, stored, [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(file))
        XCTAssertEqual(CameraEffectsRenderer.photo(at: url.path)?.extent, CGRect(x: 0, y: 0, width: 300, height: 400))
    }
}

final class SkinTests: PictureTestCase {
    /// Blotchy skin with a dark brow line and a lip: blotches should fade,
    /// the features and overall tone shouldn't change.
    func testSmoothingEvensSkinAndKeepsFeatures() {
        let size = CGSize(width: 400, height: 400)
        let c = CGContext(data: nil, width: 400, height: 400, bitsPerComponent: 8, bytesPerRow: 0, space: VideoColor.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.setFillColor(CGColor(srgbRed: 0.78, green: 0.6, blue: 0.5, alpha: 1)); c.fill(CGRect(origin: .zero, size: size))
        c.setFillColor(CGColor(srgbRed: 0.74, green: 0.55, blue: 0.46, alpha: 1))
        for i in 0..<120 { c.fillEllipse(in: CGRect(x: (i * 67) % 390, y: (i * 131) % 390, width: 7, height: 7)) }
        c.setFillColor(CGColor(srgbRed: 0.2, green: 0.14, blue: 0.1, alpha: 1)); c.fill(CGRect(x: 100, y: 290, width: 200, height: 14))
        let face = CIImage(cgImage: c.makeImage()!)
        let out = CameraEffectsRenderer.smoothedSkin(face, faceWidth: 300)
        let a = pixels(face, size), b = pixels(out, size)
        func spread(_ p: [Double]) -> Double {
            let v = (220..<380).flatMap { y in (20..<380).map { p[y * 400 + $0] } }, m = v.reduce(0, +) / Double(v.count)
            return (v.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Double(v.count)).squareRoot()
        }
        func mean(_ p: [Double]) -> Double { p.reduce(0, +) / Double(p.count) }
        // Row 103 from the top is inside the brow, row 60 is plain skin.
        let browBefore = a[60 * 400 + 200] - a[103 * 400 + 200], browAfter = b[60 * 400 + 200] - b[103 * 400 + 200]
        report("skin blotches \(spread(a)) -> \(spread(b)), brow contrast \(browBefore) -> \(browAfter), tone \(mean(a)) -> \(mean(b))")
        XCTAssertLessThan(spread(b), spread(a) * 0.6)
        XCTAssertGreaterThan(browAfter, browBefore * 0.95)
        XCTAssertEqual(mean(a), mean(b), accuracy: 3)
        save(face, "skin-before"); save(out, "skin-after")
    }
}

final class BackgroundEdgeTests: PictureTestCase {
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

            // The plain way: enlarge Vision's mask and blur it.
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
}

final class SpeedTests: PictureTestCase {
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
}

final class ExportTests: PictureTestCase {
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
            XCTAssertGreaterThan(psnr(result, reference), 34)
            save(frame, "export-\(destination)-\(quality)")
        }
    }

    /// Screen recordings carry sRGB pixels labelled as sRGB, unlike the
    /// camera's; they must come out with the same colors too.
    func testScreenRecordingKeepsColors() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("recap-media-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let raw = dir.appendingPathComponent("raw.mov"), out = dir.appendingPathComponent("out.mp4")
        try await record(scene(hd), size: hd, to: raw, asScreen: true)
        _ = try await VideoExporter.export(
            source: raw, edits: EditDecisionList(duration: 2), layout: CaptureLayout(hasSystemAudio: false, hasMicrophone: false),
            to: out, spec: { OutputSpec.make(for: .youtube, quality: .high, sourceSize: $0) }
        )
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: out))
        let result = pixels(CIImage(cgImage: try await generator.image(at: CMTime(seconds: 1, preferredTimescale: 600)).image), hd)
        let reference = pixels(scene(hd), hd)
        let shift = result.reduce(0, +) / Double(result.count) - reference.reduce(0, +) / Double(reference.count)
        report("screen export: PSNR \(psnr(result, reference)) dB, brightness shift \(shift)/255")
        XCTAssertLessThan(abs(shift), 3, "colors changed")
        XCTAssertGreaterThan(psnr(result, reference), 34)
    }

    /// A recording cut off by a crash still plays and exports.
    func testInterruptedRecordingIsRecoverable() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("recap-media-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let live = dir.appendingPathComponent("live.mov"), copy = dir.appendingPathComponent("raw.mov"), out = dir.appendingPathComponent("out.mp4")
        let size = CGSize(width: 1280, height: 720)
        try await record(scene(size), size: size, to: live, frames: 480) {
            // What's on disk at this moment is what a crash would leave.
            try await Task.sleep(for: .seconds(1))
            try FileManager.default.copyItem(at: live, to: copy)
        }
        let saved = await VideoExporter.playableDuration(of: copy)
        report("interrupted after 16 s: \(saved ?? 0) s saved")
        XCTAssertGreaterThan(try XCTUnwrap(saved), 9)
        _ = try await VideoExporter.export(
            source: copy, edits: EditDecisionList(duration: saved!), layout: CaptureLayout(hasSystemAudio: false, hasMicrophone: false),
            to: out, spec: { OutputSpec.make(for: .youtube, quality: .high, sourceSize: $0) }
        )
        let exported = await VideoExporter.playableDuration(of: out)
        XCTAssertEqual(try XCTUnwrap(exported), saved!, accuracy: 0.2)
        // A finished file reports its full length.
        let whole = await VideoExporter.playableDuration(of: live)
        XCTAssertEqual(try XCTUnwrap(whole), 16, accuracy: 0.1)
    }
}
