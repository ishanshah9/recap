import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Frame shapes for social video.
public enum VideoAspect: String, Codable, CaseIterable, Sendable, Identifiable {
    case vertical = "9:16"
    case landscape = "16:9"
    case square = "1:1"
    case portrait = "4:5"

    public var id: String { rawValue }

    /// Width divided by height.
    public var ratio: Double {
        switch self {
        case .vertical: 9.0 / 16.0
        case .landscape: 16.0 / 9.0
        case .square: 1
        case .portrait: 4.0 / 5.0
        }
    }

    public var label: String {
        switch self {
        case .vertical: "9:16 · Shorts, Reels"
        case .landscape: "16:9 · YouTube"
        case .square: "1:1 · Square"
        case .portrait: "4:5 · Feed"
        }
    }

    /// Recording size for camera-only videos: 1080 on the short side.
    public var outputSize: CGSize {
        switch self {
        case .vertical: CGSize(width: 1080, height: 1920)
        case .landscape: CGSize(width: 1920, height: 1080)
        case .square: CGSize(width: 1080, height: 1080)
        case .portrait: CGSize(width: 1080, height: 1350)
        }
    }

    /// The aspect `size` matches within 3%, if any.
    public static func matching(_ size: CGSize) -> VideoAspect? {
        guard size.width > 0, size.height > 0 else { return nil }
        let r = Double(size.width / size.height)
        return allCases.first { abs($0.ratio - r) / $0.ratio < 0.03 }
    }
}

// MARK: - Publishing

public enum PublishDestination: String, Codable, CaseIterable, Sendable, Identifiable {
    case youtube
    case shorts
    case x
    case linkedIn
    /// Small files for Slack / Google Chat / Discord.
    case chat

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .youtube: "YouTube"
        case .shorts: "YouTube Shorts"
        case .x: "X"
        case .linkedIn: "LinkedIn"
        case .chat: "Chat"
        }
    }

    /// Where to upload, for a convenience button after exporting.
    public var uploadURL: URL? {
        switch self {
        case .youtube, .shorts: URL(string: "https://studio.youtube.com")
        case .x: URL(string: "https://x.com/compose/post")
        case .linkedIn: URL(string: "https://www.linkedin.com/feed/?shareActive=true")
        case .chat: nil
        }
    }
}

public enum PublishQuality: String, Codable, CaseIterable, Sendable, Identifiable {
    case standard
    case high
    case best

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .standard: "Smaller file"
        case .high: "High"
        case .best: "Best"
        }
    }
}

/// Encoder settings for one export: H.264 + AAC in MP4, which every
/// platform accepts.
public struct OutputSpec: Hashable, Sendable {
    public var width: Int
    public var height: Int
    /// Bits per second.
    public var videoBitrate: Int
    public var audioBitrate: Int
    public var frameRate: Int

    public init(width: Int, height: Int, videoBitrate: Int, audioBitrate: Int, frameRate: Int = 30) {
        self.width = width
        self.height = height
        self.videoBitrate = videoBitrate
        self.audioBitrate = audioBitrate
        self.frameRate = frameRate
    }

    public var size: CGSize { CGSize(width: width, height: height) }

    public func estimatedBytes(duration: Double) -> Int64 {
        // ~2% container overhead.
        Int64(Double(videoBitrate + audioBitrate) * max(0, duration) / 8 * 1.02)
    }

    /// Fits the source inside the destination's resolution box and picks a
    /// bitrate from the pixel rate. At 1080p and 30 fps that's about 6 Mbps
    /// (smaller), 10 (high) and 16 (best). Every platform re-compresses what
    /// you upload, so the file you send needs some quality to spare.
    ///
    /// Nothing is enlarged, with one exception: Best for YouTube brings a
    /// 1080p landscape video up to 1440p, because in practice YouTube
    /// streams those with a better codec and more data, even at 1080p.
    public static func make(for destination: PublishDestination, quality: PublishQuality, sourceSize: CGSize) -> OutputSpec {
        let (longSide, shortSide, bitsPerPixel): (Double, Double, Double)
        switch (destination, quality) {
        case (.chat, _): (longSide, shortSide, bitsPerPixel) = (1920, 1080, 0.08)
        case (_, .standard): (longSide, shortSide, bitsPerPixel) = (1920, 1080, 0.1)
        case (_, .high): (longSide, shortSide, bitsPerPixel) = (1920, 1080, 0.16)
        case (.youtube, .best), (.shorts, .best): (longSide, shortSide, bitsPerPixel) = (2560, 1440, 0.18)
        case (_, .best): (longSide, shortSide, bitsPerPixel) = (1920, 1080, 0.26)
        }

        let w = max(2, Double(sourceSize.width)), h = max(2, Double(sourceSize.height))
        let srcLong = max(w, h), srcShort = min(w, h)
        let fit = min(longSide / srcLong, shortSide / srcShort)
        let mayEnlarge = destination == .youtube && quality == .best && w > h && srcShort >= 1000
        let scale = mayEnlarge ? fit : min(1, fit)
        let width = even(w * scale), height = even(h * scale)

        let fps = 30
        var bitrate = Int(bitsPerPixel * Double(width * height * fps))
        if destination == .x { bitrate = min(bitrate, 25_000_000) }
        bitrate = max(bitrate, 1_000_000)
        let audio = destination == .chat ? 128_000 : 192_000
        return OutputSpec(width: width, height: height, videoBitrate: bitrate, audioBitrate: audio, frameRate: fps)
    }

    /// Bitrate for the original recording. It gets re-encoded for each
    /// platform, so it should lose as little as possible: about 12 Mbps at
    /// 1080p, 20 at 1440p and 30 at 4K, in HEVC. More wouldn't show in the
    /// exports (at most 1440p) and would fill the disk.
    public static func captureBitrate(width: Int, height: Int, frameRate: Int) -> Int {
        min(30_000_000, max(12_000_000, Int(0.18 * Double(width * height * frameRate))))
    }

    private static func even(_ v: Double) -> Int {
        let i = Int(v.rounded())
        return max(2, i - i % 2)
    }

    /// Things to fix before uploading, in plain words.
    public static func warnings(for destination: PublishDestination, sourceSize: CGSize, duration: Double, estimatedBytes: Int64) -> [String] {
        var out: [String] = []
        let landscape = sourceSize.width > sourceSize.height * 1.02
        let minutes = { (s: Double) in s >= 60 ? "\(Int(s) / 60) min\(Int(s) % 60 == 0 ? "" : " \(Int(s) % 60) s")" : "\(Int(s)) s" }
        switch destination {
        case .shorts:
            if landscape { out.append("Shorts need a vertical (9:16) or square video. This one is landscape, so YouTube will treat it as a regular video. Record with Camera only or Part of screen at 9:16.") }
            if duration > 180 { out.append("Shorts can be at most 3 min; this is \(minutes(duration)).") }
        case .x:
            if duration > 140 { out.append("X allows 2 min 20 s for most accounts (longer with Premium); this is \(minutes(duration)).") }
            if estimatedBytes > 512_000_000 { out.append("Over X's 512 MB upload limit. Choose Smaller file or trim the video.") }
        case .linkedIn:
            if duration > 900 { out.append("LinkedIn allows up to 15 min; this is \(minutes(duration)).") }
            if estimatedBytes > 5_000_000_000 { out.append("Over LinkedIn's 5 GB upload limit.") }
        case .youtube:
            if duration > 900 { out.append("Videos over 15 min need a verified YouTube account.") }
        case .chat:
            break
        }
        return out
    }
}

// MARK: - Framing

public enum StudioFraming {
    /// The largest crop of width/height `ratio` inside `frame`, following
    /// `focus` (a face center): centered on it horizontally, with the face
    /// about 40% down from the top, and kept inside the frame.
    public static func crop(frame: CGRect, ratio: Double, focus: CGPoint?) -> CGRect {
        let fw = Double(frame.width), fh = Double(frame.height)
        var w = fw, h = fw / ratio
        if h > fh { h = fh; w = fh * ratio }
        let cx = focus.map { Double($0.x) } ?? Double(frame.midX)
        // Core Image's y axis points up, so "40% from the top" is 60% from the bottom.
        let cy = focus.map { Double($0.y) - h * 0.1 } ?? Double(frame.midY)
        var x = cx - w / 2, y = cy - h / 2
        x = min(max(Double(frame.minX), x), Double(frame.maxX) - w)
        y = min(max(Double(frame.minY), y), Double(frame.maxY) - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// Moves `current` part of the way to `target`, so framing glides
    /// instead of jumping. Tiny changes are ignored to stop jitter.
    public static func ease(_ current: CGRect, toward target: CGRect, amount: Double) -> CGRect {
        let dx = Double(target.midX - current.midX), dy = Double(target.midY - current.midY)
        if hypot(dx, dy) < Double(current.width) * 0.02, abs(Double(target.width - current.width)) < 2 { return current }
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * CGFloat(amount) }
        return CGRect(x: mix(current.minX, target.minX), y: mix(current.minY, target.minY),
                      width: mix(current.width, target.width), height: mix(current.height, target.height))
    }
}
