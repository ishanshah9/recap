import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import RecapCore

/// How Recap's video files are encoded and labelled: standard HD video
/// color. Pixels must be rendered in `videoSpace` to match the label;
/// writing sRGB values under a Rec. 709 label makes the file look paler
/// than the preview. It has to be the CoreMedia variant: macOS plays Rec.
/// 709 video with that curve, and the plain `itur_709` one is off by far.
enum VideoColor {
    static let rec709: [String: Any] = [
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
    ]
    static let videoSpace = CGColorSpace(name: CGColorSpace.coreMedia709)!
    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    static let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
}

/// Core Image building blocks shared by the camera and the exporter.
enum ImageTools {
    /// Scales the `crop` part of `image` to exactly `size`, with its
    /// bottom-left corner at the origin. Uses Lanczos resampling, which
    /// keeps text and detail much crisper than Core Image's default.
    static func resample(_ image: CIImage, crop: CGRect, to size: CGSize) -> CIImage {
        let moved = image.cropped(to: crop).transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
        let sx = size.width / crop.width, sy = size.height / crop.height
        let bounds = CGRect(origin: .zero, size: size)
        if abs(sx - 1) < 0.0005, abs(sy - 1) < 0.0005 { return moved.cropped(to: bounds) }
        let f = CIFilter.lanczosScaleTransform()
        // Extend the edge pixels, or the resampler fades the border to clear.
        f.inputImage = moved.clampedToExtent()
        f.scale = Float(sy)
        f.aspectRatio = Float(sx / sy)
        return (f.outputImage ?? moved.transformed(by: CGAffineTransform(scaleX: sx, y: sy))).cropped(to: bounds)
    }

    static func sharpened(_ image: CIImage, amount: Double, radius: Double) -> CIImage {
        guard amount > 0.01 else { return image }
        let f = CIFilter.sharpenLuminance()
        f.inputImage = image.clampedToExtent()
        f.sharpness = Float(amount)
        f.radius = Float(radius)
        return (f.outputImage ?? image).cropped(to: image.extent)
    }

    static func blurred(_ image: CIImage, sigma: Double) -> CIImage {
        image.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: image.extent)
    }

    /// `top` where the mask's red channel is 1, `bottom` where it's 0.
    static func blend(_ top: CIImage, over bottom: CIImage, mask: CIImage) -> CIImage {
        let f = CIFilter.blendWithRedMask()
        f.inputImage = top
        f.backgroundImage = bottom
        f.maskImage = mask
        return f.outputImage ?? bottom
    }

    /// Remaps a gray image so `low` becomes 0 and `high` becomes 1, then
    /// limits it to `floor…1`.
    static func levels(_ image: CIImage, low: Double, high: Double, floor: Double = 0) -> CIImage {
        let gain = 1 / max(high - low, 1e-6)
        let m = CIFilter.colorMatrix()
        m.inputImage = image
        m.rVector = CIVector(x: gain, y: 0, z: 0, w: 0)
        m.gVector = CIVector(x: gain, y: 0, z: 0, w: 0)
        m.bVector = CIVector(x: gain, y: 0, z: 0, w: 0)
        m.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        m.biasVector = CIVector(x: -low * gain, y: -low * gain, z: -low * gain, w: 1)
        let c = CIFilter.colorClamp()
        c.inputImage = m.outputImage ?? image
        c.minComponents = CIVector(x: floor, y: floor, z: floor, w: 1)
        c.maxComponents = CIVector(x: 1, y: 1, z: 1, w: 1)
        return c.outputImage ?? image
    }

    static func makeBuffer(_ size: CGSize, format: OSType = kCVPixelFormatType_32BGRA) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(size.width), Int(size.height), format, [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ] as CFDictionary, &buffer)
        return buffer
    }
}

/// Reuses pixel buffers of one size instead of allocating one per frame.
final class BufferPool {
    private let format: OSType
    private var pool: CVPixelBufferPool?
    private var size = CGSize.zero

    init(format: OSType = kCVPixelFormatType_32BGRA) { self.format = format }

    func next(_ wanted: CGSize) -> CVPixelBuffer? {
        if pool == nil || size != wanted {
            pool = nil
            size = wanted
            CVPixelBufferPoolCreate(nil, nil, [
                kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferWidthKey as String: Int(wanted.width),
                kCVPixelBufferHeightKey as String: Int(wanted.height),
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ] as CFDictionary, &pool)
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        return buffer
    }
}
