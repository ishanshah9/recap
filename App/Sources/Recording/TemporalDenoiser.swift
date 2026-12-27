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
            // Compare slightly blurred copies, so grain doesn't count as movement.
            let difference = CIFilter.differenceBlendMode()
            difference.inputImage = Self.display(ImageTools.blurred(image, sigma: 2))
            difference.backgroundImage = Self.display(ImageTools.blurred(previous, sigma: 2))
            if let d = difference.outputImage {
                let gray = CIFilter.maximumComponent()
                gray.inputImage = d
                let still = 0.012 + 0.014 * noise          // below this: grain
                let moving = still * 2.5                    // above this: movement
                let newest = 0.5 - 0.28 * noise             // share of the new frame where still
                // Widen moving areas a little so edges don't leave a trail.
                let spread = ImageTools.blurred((gray.outputImage ?? d).cropped(to: extent), sigma: 3)
                let weight = ImageTools.levels(spread, low: still, high: moving, floor: newest)
                result = ImageTools.blend(image, over: previous, mask: weight).cropped(to: extent)
            }
        }
        guard let next = pool.next(extent.size) else { return image }
        context.render(result, to: next, bounds: extent, colorSpace: VideoColor.linear)
        history = next
        return CIImage(cvPixelBuffer: next, options: [.colorSpace: VideoColor.linear])
    }

    /// Core Image works in linear light, where differences in dark areas look
    /// tiny. Compare brightness the way it's seen instead.
    private static func display(_ image: CIImage) -> CIImage {
        let f = CIFilter.linearToSRGBToneCurve()
        f.inputImage = image
        return f.outputImage ?? image
    }
}
