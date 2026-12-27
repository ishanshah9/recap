import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import RecapCore
import Vision
import XCTest

/// Helpers to measure what the camera and export code do to a picture. Set
/// RECAP_FRAMES=1 to also print example frames to the log.
class PictureTestCase: XCTestCase {
    let context = CIContext()
    let hd = CGSize(width: 1920, height: 1080)

    // MARK: Helpers

    func buffer(_ image: CIImage, _ size: CGSize) -> CVPixelBuffer {
        let b = ImageTools.makeBuffer(size)!
        context.render(image, to: b, bounds: CGRect(origin: .zero, size: size), colorSpace: VideoColor.sRGB)
        CVBufferSetAttachment(b, kCVImageBufferCGColorSpaceKey, VideoColor.sRGB, .shouldPropagate)
        return b
    }

    func gray(_ v: Double, _ size: CGSize) -> CIImage {
        CIImage(color: CIColor(red: v, green: v, blue: v, colorSpace: VideoColor.sRGB)!).cropped(to: CGRect(origin: .zero, size: size))
    }

    /// Green channel as displayed, 0…255, top row first.
    func pixels(_ image: CIImage, _ size: CGSize) -> [Double] {
        let w = Int(size.width), h = Int(size.height)
        var out = [UInt8](repeating: 0, count: w * h * 4)
        context.render(image, toBitmap: &out, rowBytes: w * 4, bounds: CGRect(origin: .zero, size: size), format: .RGBA8, colorSpace: VideoColor.sRGB)
        return stride(from: 1, to: out.count, by: 4).map { Double(out[$0]) }
    }

    func psnr(_ a: [Double], _ b: [Double]) -> Double {
        let mse = zip(a, b).reduce(0) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) } / Double(a.count)
        return 10 * log10(255 * 255 / max(mse, 1e-9))
    }

    /// Average difference between neighbouring pixels: how much fine detail there is.
    func detail(_ p: [Double], width: Int) -> Double {
        var sum = 0.0, n = 0
        for y in stride(from: 0, to: p.count / width, by: 2) {
            for x in 0..<(width - 1) { sum += abs(p[y * width + x] - p[y * width + x + 1]); n += 1 }
        }
        return sum / Double(n)
    }

    /// Shapes, thin lines and text, like a screen or a detailed room.
    func scene(_ size: CGSize, offset: CGFloat = 0) -> CIImage {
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

    /// Adds zero-mean random grain, `amount` levels (of 255) strong, the same way every run.
    func grain(_ image: CIImage, amount: Double, seed: Int) -> CVPixelBuffer {
        let b = buffer(image, image.extent.size)
        CVPixelBufferLockBaseAddress(b, [])
        defer { CVPixelBufferUnlockBaseAddress(b, []) }
        let base = CVPixelBufferGetBaseAddress(b)!.assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(b)
        var state = UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 | 1
        func next() -> Double { state ^= state << 13; state ^= state >> 7; state ^= state << 17; return Double(state >> 40) / Double(1 << 24) }
        // A table of normal-ish values, picked at random per pixel, is quick.
        let table = (0..<4096).map { _ in ((0..<6).reduce(0.0) { sum, _ in sum + next() } - 3) * 1.414 * amount }
        for y in 0..<CVPixelBufferGetHeight(b) {
            for x in 0..<CVPixelBufferGetWidth(b) {
                state ^= state << 13; state ^= state >> 7; state ^= state << 17
                let n = table[Int(state >> 52)]
                for c in 0..<3 {
                    let i = y * row + x * 4 + c
                    base[i] = UInt8(min(255, max(0, Double(base[i]) + n)))
                }
            }
        }
        return b
    }

    /// Prints a small JPEG to the log, so results can be looked at from CI.
    func save(_ image: CIImage, _ name: String, crop: CGRect? = nil) {
        guard ProcessInfo.processInfo.environment["RECAP_FRAMES"] == "1" else { return }
        let area = crop ?? image.extent, k = min(1, 640 / max(area.width, area.height))
        let size = CGSize(width: (area.width * k).rounded(), height: (area.height * k).rounded())
        let small = ImageTools.resample(image, crop: area, to: size)
        guard let data = context.jpegRepresentation(of: small, colorSpace: VideoColor.sRGB, options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.8]) else { return }
        let text = data.base64EncodedString()
        for (n, start) in stride(from: 0, to: text.count, by: 4000).enumerated() {
            let from = text.index(text.startIndex, offsetBy: start), to = text.index(from, offsetBy: 4000, limitedBy: text.endIndex) ?? text.endIndex
            print("FRAME \(name) \(n) \(text[from..<to])")
        }
    }

    func report(_ text: String) { print("RESULT \(text)") }

    func full(_ size: CGSize) -> (CGRect, CGRect?) -> CameraEffectsRenderer.Framing {
        { frame, _ in .init(crop: frame, size: size, mirror: false) }
    }

    /// Writes a still scene the way Recap's recorders do: the camera's in the
    /// video's colors, or `asScreen` in sRGB with the labels
    /// ScreenCaptureKit adds. `beforeFinishing` runs with the file still open.
    func record(_ image: CIImage, size: CGSize, to url: URL, frames: Int = 60, asScreen: Bool = false, beforeFinishing: () async throws -> Void = {}) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieFragmentInterval = VideoExporter.fragmentInterval
        var settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: OutputSpec.captureBitrate(width: Int(size.width), height: Int(size.height), frameRate: 30)],
        ]
        if !asScreen { settings[AVVideoColorPropertiesKey] = VideoColor.rec709 }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let b = ImageTools.makeBuffer(size)!
        context.render(image, to: b, bounds: CGRect(origin: .zero, size: size), colorSpace: asScreen ? VideoColor.sRGB : VideoColor.videoSpace)
        for (key, value) in [
            (kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2),
            (kCVImageBufferTransferFunctionKey, asScreen ? kCVImageBufferTransferFunction_sRGB : kCVImageBufferTransferFunction_ITU_R_709_2),
            (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
        ] { CVBufferSetAttachment(b, key, value, .shouldPropagate) }
        for i in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(adaptor.append(b, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 30)))
        }
        try await beforeFinishing()
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }
}

extension CGFloat {
    var asInt: Int { Int(self) }
}
