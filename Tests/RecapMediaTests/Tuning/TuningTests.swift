import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import RecapCore
import Vision
import XCTest

/// Temporary: tries settings side by side to pick the best.
final class TuneSharpening: PictureTestCase {
    func testSweep() {
        let big = scene(CGSize(width: 1080, height: 1920)), size = big.extent.size, truth = pixels(big, size)
        let seen = CIImage(cvPixelBuffer: buffer(ImageTools.resample(big, crop: big.extent, to: CGSize(width: 608, height: 1080)), CGSize(width: 608, height: 1080)))
        let up = CIImage(cvPixelBuffer: buffer(ImageTools.resample(seen, crop: seen.extent, to: size), size))
        let bilinear = seen.transformed(by: CGAffineTransform(scaleX: 1080.0 / 608, y: 1920.0 / 1080)).cropped(to: big.extent)
        report("up real detail \(detail(truth, width: 1080)); bilinear \(psnr(pixels(bilinear, size), truth)) detail \(detail(pixels(bilinear, size), width: 1080))")
        for r in [1.0, 2.0, 3.0] { for a in [0.0, 0.1, 0.2, 0.35, 0.5] {
            let p = pixels(ImageTools.sharpened(up, amount: a, radius: r), size)
            report("up amount \(a) radius \(r): PSNR \(psnr(p, truth)) detail \(detail(p, width: 1080))")
        } }
        let wide = scene(CGSize(width: 2560, height: 1440))
        let down = ImageTools.resample(wide, crop: wide.extent, to: hd)
        let linear = wide.transformed(by: CGAffineTransform(scaleX: 0.75, y: 0.75)).cropped(to: CGRect(origin: .zero, size: hd))
        report("down detail: bilinear \(detail(pixels(linear, hd), width: 1920)), lanczos \(detail(pixels(down, hd), width: 1920)), source \(detail(pixels(wide, wide.extent.size), width: 2560))")
        save(linear, "down-old", crop: CGRect(x: 100, y: 200, width: 500, height: 300)); save(down, "down-new", crop: CGRect(x: 100, y: 200, width: 500, height: 300))
    }
}

final class TuneMask: PictureTestCase {
    func testVariants() throws {
        let dir = ProcessInfo.processInfo.environment["RECAP_PORTRAITS"] ?? ""
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".image.jpg") }.sorted().prefix(6)
        report("filters: \(CIFilter.filterNames(inCategories: nil).filter { $0.contains("Guided") || $0.contains("EdgePreserve") || $0.contains("Segment") || $0.contains("Matt") })")
        var sums: [String: Double] = [:], order: [String] = []
        for file in files {
            let base = URL(fileURLWithPath: dir).appendingPathComponent(file)
            let photo = CIImage(contentsOf: base)!, size = photo.extent.size, w = size.width.asInt
            let truth = CIImage(contentsOf: URL(fileURLWithPath: base.path.replacingOccurrences(of: ".image.jpg", with: ".mask.png")), options: [.colorSpace: NSNull()])!
            func values(_ i: CIImage) -> [Double] {
                var out = [UInt8](repeating: 0, count: w * size.height.asInt * 4)
                context.render(i, toBitmap: &out, rowBytes: w * 4, bounds: CGRect(origin: .zero, size: size), format: .RGBA8, colorSpace: nil)
                return stride(from: 0, to: out.count, by: 4).map { Double(out[$0]) / 255 }
            }
            let t = values(truth), band = values(ImageTools.blurred(truth, sigma: 6)).map { $0 > 0.03 && $0 < 0.97 }
            func note(_ name: String, _ image: CIImage) {
                let m = values(image); var sum = 0.0, n = 0
                for i in m.indices where band[i] { sum += abs(m[i] - t[i]); n += 1 }
                if sums[name] == nil { order.append(name) }
                sums[name, default: 0] += sum / Double(max(1, n)) / Double(files.count)
            }
            for (q, level) in [("balanced", VNGeneratePersonSegmentationRequest.QualityLevel.balanced), ("accurate", .accurate)] {
                let request = VNGeneratePersonSegmentationRequest(); request.qualityLevel = level; request.outputPixelFormat = kCVPixelFormatType_OneComponent8
                try VNImageRequestHandler(cvPixelBuffer: buffer(photo, size)).perform([request])
                let result = request.results!.first!.pixelBuffer
                if file == files.first { report("\(q) mask \(CVPixelBufferGetWidth(result))x\(CVPixelBufferGetHeight(result)) for \(Int(size.width))x\(Int(size.height))") }
                let managed = CIImage(cvPixelBuffer: result), plain = CIImage(cvPixelBuffer: result, options: [.colorSpace: NSNull()])
                let big = ImageTools.resample(plain, crop: plain.extent, to: size)
                note("\(q) old way", ImageTools.blurred(ImageTools.resample(managed, crop: managed.extent, to: size), sigma: 2.5))
                note("\(q) plain", big)
                for (lo, hi) in [(0.1, 0.9), (0.2, 0.8), (0.3, 0.9), (0.3, 0.7)] { note("\(q) plain levels \(lo)-\(hi)", ImageTools.levels(big, low: lo, high: hi)) }
                for r in [4.0, 8.0, 16.0] { for eps in [0.0001, 0.001, 0.01] {
                    guard let f = CIFilter(name: "CIGuidedFilter") else { continue }
                    f.setValue(big.clampedToExtent(), forKey: kCIInputImageKey); f.setValue(photo.clampedToExtent(), forKey: "inputGuideImage")
                    f.setValue(r, forKey: kCIInputRadiusKey); f.setValue(eps, forKey: "inputEpsilon")
                    if let o = f.outputImage?.cropped(to: photo.extent) { note("\(q) guided r\(r) e\(eps)", o); note("\(q) guided r\(r) e\(eps) levels .2-.8", ImageTools.levels(o, low: 0.2, high: 0.8)) }
                } }
                for (sp, l) in [(3.0, 0.15), (5.0, 0.1), (5.0, 0.05), (8.0, 0.1)] {
                    let f = CIFilter.edgePreserveUpsample(); f.inputImage = photo; f.smallImage = plain; f.spatialSigma = Float(sp); f.lumaSigma = Float(l)
                    if let o = f.outputImage?.cropped(to: photo.extent) { note("\(q) upsample s\(sp) l\(l)", o); note("\(q) upsample s\(sp) l\(l) levels .2-.8", ImageTools.levels(o, low: 0.2, high: 0.8)) }
                }
            }
        }
        for name in order { report("mask \(name): \(sums[name]!)") }
    }
}

final class TuneSpeed: PictureTestCase {
    func time(_ name: String, _ n: Int = 12, _ body: () -> Void) {
        body(); body()
        let t = CFAbsoluteTimeGetCurrent(); for _ in 0..<n { body() }
        report("time \(name): \((CFAbsoluteTimeGetCurrent() - t) / Double(n) * 1000) ms")
    }

    func testStages() {
        let input = buffer(scene(hd), hd), tall = CGSize(width: 1080, height: 1920), out = ImageTools.makeBuffer(tall)!
        report("GPU \(MTLCreateSystemDefaultDevice()?.name ?? "none")")
        var styled = CameraEffects(); styled.touchUp = 0.5; styled.studioLight = 0.5
        var gradient = styled; gradient.background = .gradient(index: 0)
        let crop = CGRect(x: 600, y: 0, width: 607.5, height: 1080)
        for (name, e) in [("plain", CameraEffects()), ("styled", styled), ("background", gradient)] {
            let old = OldRenderer(), new = CameraEffectsRenderer()
            time("old \(name)", 8) {
                let image = old.process(input, effects: e, wantMask: false, wantFaces: true).image
                _ = old.context.createCGImage(image.cropped(to: crop), from: crop, format: .RGBA8, colorSpace: VideoColor.sRGB)
                let s = image.cropped(to: crop).transformed(by: CGAffineTransform(translationX: -600, y: 0)).transformed(by: CGAffineTransform(scaleX: 1080 / 607.5, y: 1920 / 1080))
                old.context.render(s, to: out, bounds: CGRect(origin: .zero, size: tall), colorSpace: VideoColor.sRGB)
            }
            time("new \(name)", 8) {
                let image = new.process(input, effects: e, wantMask: false, wantFaces: true) { _, _ in .init(crop: crop, size: tall, mirror: true) }.image
                new.context.render(image, to: out, bounds: image.extent, colorSpace: VideoColor.videoSpace)
                let small = ImageTools.resample(CIImage(cvPixelBuffer: out), crop: image.extent, to: CGSize(width: 540, height: 960))
                _ = new.context.createCGImage(small, from: small.extent, format: .RGBA8, colorSpace: VideoColor.sRGB)
            }
        }
        let ctx = CIContext(options: [.cacheIntermediates: false]), d = TemporalDenoiser()
        time("denoiser alone") { _ = d.apply(CIImage(cvPixelBuffer: input), noise: 0, context: ctx) }
        time("resize alone") { ctx.render(ImageTools.resample(CIImage(cvPixelBuffer: input), crop: crop, to: tall), to: out, bounds: CGRect(origin: .zero, size: tall), colorSpace: VideoColor.videoSpace) }
        time("copy alone") { ctx.render(CIImage(cvPixelBuffer: input), to: out, bounds: CGRect(origin: .zero, size: tall), colorSpace: VideoColor.videoSpace) }
        for (q, level) in [("balanced", VNGeneratePersonSegmentationRequest.QualityLevel.balanced), ("accurate", .accurate)] {
            let r = VNGeneratePersonSegmentationRequest(); r.qualityLevel = level
            time("vision \(q)", 4) { try? VNImageRequestHandler(cvPixelBuffer: input).perform([r]) }
        }
    }
}

final class TuneColor: PictureTestCase {
    func testStages() async throws {
        let size = CGSize(width: 640, height: 360), levels = [0.1, 0.2, 0.45, 0.8]
        var strip = gray(0, size)
        for (i, v) in levels.enumerated() { strip = gray(v, CGSize(width: 160, height: 360)).transformed(by: CGAffineTransform(translationX: CGFloat(i) * 160, y: 0)).composited(over: strip) }
        func read(_ i: CIImage, _ space: CGColorSpace?) -> [Int] {
            var out = [UInt8](repeating: 0, count: 640 * 360 * 4)
            context.render(i, toBitmap: &out, rowBytes: 640 * 4, bounds: CGRect(origin: .zero, size: size), format: .RGBA8, colorSpace: space)
            return levels.indices.map { Int(out[(180 * 640 + $0 * 160 + 80) * 4 + 1]) }
        }
        report("color wanted (sRGB) \(levels.map { Int($0 * 255) })")
        let spaces: [(String, CGColorSpace)] = [("itur709", CGColorSpace(name: CGColorSpace.itur_709)!), ("coreMedia709", CGColorSpace(name: CGColorSpace.coreMedia709)!), ("sRGB", VideoColor.sRGB)]
        for (name, space) in spaces {
            report("color \(name) code values \(read(strip, space))")
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let raw = dir.appendingPathComponent("raw.mov"), out = dir.appendingPathComponent("out.mp4")
            try await record(strip, size: size, to: raw, space: space)
            _ = try await VideoExporter.export(source: raw, edits: EditDecisionList(duration: 2), layout: CaptureLayout(hasSystemAudio: false, hasMicrophone: false), to: out, spec: { OutputSpec.make(for: .youtube, quality: .high, sourceSize: $0) })
            for (stage, url) in [("recorded", raw), ("exported", out)] {
                let cg = try await AVAssetImageGenerator(asset: AVURLAsset(url: url)).image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image
                report("color \(name) \(stage): shown \(read(CIImage(cgImage: cg), VideoColor.sRGB)) codes \(read(CIImage(cgImage: cg, options: [.colorSpace: NSNull()]), nil)) space \(cg.colorSpace?.name as String? ?? "?")")
            }
        }
    }
}
