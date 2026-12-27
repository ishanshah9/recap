import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import RecapCore
import Vision
import XCTest

/// Temporary: tries settings side by side to pick the best.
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
        let r = VNGeneratePersonSegmentationRequest(); r.qualityLevel = .balanced
        time("vision balanced", 4) { try? VNImageRequestHandler(cvPixelBuffer: input).perform([r]) }
    }
}
