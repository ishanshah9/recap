import CoreImage
import CoreImage.CIFilterBuiltins

/// Removes webcam grain by averaging each pixel with the same pixel in
/// earlier frames wherever nothing moved. Unlike blurring, this keeps the
/// detail, because the detail is the same in every frame and the grain isn't.
final class TemporalDenoiser {
    private let pool = BufferPool(format: kCVPixelFormatType_64RGBAHalf)
    private var history: CVPixelBuffer?

    func reset() { history = nil }

    /// `noise` is 0 for a well-lit picture and 1 for a very dark one.
    func apply(_ image: CIImage, noise: Double, context: CIContext) -> CIImage {
        let extent = image.extent
        var result = image
        if let history, CVPixelBufferGetWidth(history) == Int(extent.width), CVPixelBufferGetHeight(history) == Int(extent.height) {
            let previous = CIImage(cvPixelBuffer: history, options: [.colorSpace: VideoColor.linear])
            // Compare slightly blurred copies, so grain doesn't count as
            // movement. Half size is plenty for that, and much quicker.
            let difference = CIFilter.differenceBlendMode()
            difference.inputImage = Self.preview(image)
            difference.backgroundImage = Self.preview(previous)
            if let d = difference.outputImage {
                let gray = CIFilter.maximumComponent()
                gray.inputImage = d
                let still = 0.012 + 0.014 * noise          // below this: grain
                let moving = still * 2.5                    // above this: movement
                let newest = 0.5 - 0.28 * noise             // share of the new frame where still
                // Widen moving areas a little so edges don't leave a trail.
                let spread = ImageTools.blurred((gray.outputImage ?? d).cropped(to: Self.half(extent)), sigma: 1.5)
                let weight = ImageTools.levels(spread, low: still, high: moving, floor: newest)
                    .clampedToExtent().transformed(by: CGAffineTransform(scaleX: 2, y: 2)).cropped(to: extent)
                result = ImageTools.blend(image, over: previous, mask: weight).cropped(to: extent)
            }
        }
        guard let next = pool.next(extent.size) else { return image }
        context.render(result, to: next, bounds: extent, colorSpace: VideoColor.linear)
        history = next
        return CIImage(cvPixelBuffer: next, options: [.colorSpace: VideoColor.linear])
    }

    private static func half(_ extent: CGRect) -> CGRect {
        CGRect(x: 0, y: 0, width: (extent.width / 2).rounded(.up), height: (extent.height / 2).rounded(.up))
    }

    /// A small, soft copy with brightness as it's seen: Core Image works in
    /// linear light, where differences in dark areas look tiny.
    private static func preview(_ image: CIImage) -> CIImage {
        let small = image.clampedToExtent().transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5)).cropped(to: half(image.extent))
        let f = CIFilter.linearToSRGBToneCurve()
        f.inputImage = ImageTools.blurred(small, sigma: 1)
        return f.outputImage ?? small
    }
}
