import Foundation

/// Zoom-style camera adjustments, applied live to the webcam picture.
public struct CameraEffects: Codable, Hashable, Sendable {
    public enum Background: Codable, Hashable, Sendable {
        case none
        /// 0 = gentle, 1 = strong.
        case blur(strength: Double)
        /// Index into `CameraEffects.gradients`.
        case gradient(index: Int)
        case color(AnnotationColor)
        /// An image file copied into Recap's support folder.
        case image(path: String)
    }

    public enum LowLight: Codable, Hashable, Sendable {
        case off
        /// Brightens only as much as the room needs.
        case auto
        /// Fixed brightening, 0…1.
        case manual(Double)
    }

    public enum Look: String, Codable, CaseIterable, Sendable, Identifiable {
        case natural, warm, cool, vivid, film, mono
        public var id: String { rawValue }
        public var label: String { rawValue.capitalized }
    }

    public var background: Background = .none
    /// Skin smoothing on detected faces, 0…1.
    public var touchUp: Double = 0
    public var lowLight: LowLight = .auto
    /// Brightens your face and gently darkens the edges, like a key light, 0…1.
    public var studioLight: Double = 0
    /// -1 cooler … 1 warmer.
    public var warmth: Double = 0
    public var look: Look = .natural
    /// Mirror the picture like a mirror. Off makes text behind you read
    /// correctly in the video.
    public var mirror: Bool = true
    /// In Camera only recordings, keep your face centered as you move.
    public var autoFrame: Bool = true
    /// Camera mode to use ("1920×1080"); nil picks the best one.
    public var resolution: String?

    public init() {}

    public var replacesBackground: Bool { background != .none }

    public struct Gradient: Hashable, Sendable {
        public var name: String
        public var top: AnnotationColor
        public var bottom: AnnotationColor
    }

    /// Built-in backgrounds, so there's something good without picking a file.
    public static let gradients: [Gradient] = [
        Gradient(name: "Studio", top: AnnotationColor(red: 0.36, green: 0.38, blue: 0.42), bottom: AnnotationColor(red: 0.12, green: 0.13, blue: 0.15)),
        Gradient(name: "Sunset", top: AnnotationColor(red: 0.98, green: 0.6, blue: 0.38), bottom: AnnotationColor(red: 0.55, green: 0.22, blue: 0.45)),
        Gradient(name: "Ocean", top: AnnotationColor(red: 0.24, green: 0.62, blue: 0.86), bottom: AnnotationColor(red: 0.05, green: 0.2, blue: 0.4)),
        Gradient(name: "Forest", top: AnnotationColor(red: 0.42, green: 0.66, blue: 0.46), bottom: AnnotationColor(red: 0.08, green: 0.26, blue: 0.18)),
        Gradient(name: "Midnight", top: AnnotationColor(red: 0.2, green: 0.18, blue: 0.4), bottom: AnnotationColor(red: 0.03, green: 0.03, blue: 0.08)),
    ]

    // Tolerate settings written by other versions: unknown or missing keys
    // fall back to defaults instead of resetting everything.
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys, _ into: inout T) {
            if let v = try? c.decode(T.self, forKey: key) { into = v }
        }
        read(.background, &background)
        read(.touchUp, &touchUp)
        read(.lowLight, &lowLight)
        read(.studioLight, &studioLight)
        read(.warmth, &warmth)
        read(.look, &look)
        read(.mirror, &mirror)
        read(.autoFrame, &autoFrame)
        resolution = try? c.decodeIfPresent(String.self, forKey: .resolution)
    }
}

/// Decides how much to brighten a dark picture. Auto mode eases toward the
/// boost that brings the measured brightness up to a natural level, and
/// leaves a picture that's already bright enough completely alone.
public struct ExposureController: Sendable {
    /// Brightness (0…1, as displayed) a face should have at least. A normally
    /// lit face reads about 0.45–0.65, so this only triggers in a dim room.
    public static let faceTarget = 0.42
    /// The same for the whole picture when no face is found; rooms are
    /// usually darker than faces.
    public static let sceneTarget = 0.3
    public static let maxEV = 2.0
    public private(set) var ev: Double = 0

    public init() {}

    /// `luma` is the average brightness as displayed (sRGB, 0…1) of the face
    /// or the whole picture, before adjustment.
    @discardableResult
    public mutating func update(luma: Double, isFace: Bool = true, mode: CameraEffects.LowLight) -> Double {
        switch mode {
        case .off:
            ev = 0
        case .manual(let amount):
            ev = min(max(amount, 0), 1) * Self.maxEV
        case .auto:
            // Invert the curve in `LowLightCurve`: the gain that maps the
            // measured light to the target.
            let x = LowLightCurve.linear(max(luma, 0.02))
            let t = LowLightCurve.linear(isFace ? Self.faceTarget : Self.sceneTarget)
            let gain = t * (1 - x) / (x * (1 - t))
            let desired = min(max(log2(gain), 0), Self.maxEV)
            ev += (desired - ev) * 0.15
            if desired == 0, ev < 0.02 { ev = 0 }
        }
        return ev
    }

    /// How noisy the picture is likely to be, 0…1. Webcams turn up their
    /// sensor gain in the dark, and brightening makes the grain more visible.
    public var noise: Double { min(1, ev / Self.maxEV) }
}

/// The brightening curve: shadows and midtones are multiplied like opening
/// up the lens, while highlights roll off toward white instead of clipping.
/// Black stays black, so the picture keeps its contrast.
public enum LowLightCurve {
    public static func linear(_ v: Double) -> Double {
        v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }

    public static func encoded(_ v: Double) -> Double {
        v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055
    }

    /// Input and output are display (sRGB) values, 0…1.
    public static func apply(_ v: Double, ev: Double) -> Double {
        let x = linear(min(max(v, 0), 1)), g = pow(2, ev)
        return encoded(x * g / (1 + x * (g - 1)))
    }

    /// The curve as a lookup table.
    public static func table(ev: Double, count: Int = 256) -> [Float] {
        (0..<count).map { Float(apply(Double($0) / Double(count - 1), ev: ev)) }
    }
}

// MARK: - Keeping up

/// Watches how long each camera frame takes. On a Mac that can't keep up
/// with 30 fps it gives up grain removal, the costliest refinement: smooth
/// video matters more than the last bit of polish.
public struct ProcessingBudget: Sendable {
    /// A frame lasts 33 ms at 30 fps; leave some room for everything else.
    public static let limit = 28.0
    public private(set) var allowsGrainRemoval = true
    private var average = 0.0
    private var frames = 0

    public init() {}

    public mutating func record(milliseconds: Double) {
        frames += 1
        // The first frames include one-time setup.
        guard frames > 10 else { return }
        average = average == 0 ? milliseconds : average * 0.92 + milliseconds * 0.08
        if frames > 40, average > Self.limit { allowsGrainRemoval = false }
    }
}

// MARK: - Camera formats

/// One mode a webcam offers.
public struct CameraFormat: Hashable, Sendable, Codable {
    public var width: Int
    public var height: Int
    public var maxFrameRate: Double

    public init(width: Int, height: Int, maxFrameRate: Double) {
        self.width = width
        self.height = height
        self.maxFrameRate = maxFrameRate
    }

    public var name: String { "\(width)×\(height)" }

    /// The index of the mode to use. Smooth motion comes first (many cheap
    /// webcams list a big mode that only manages 5 fps), then the most
    /// pixels up to 4K, then a wide shape. `preferred` is a mode the user
    /// picked by name.
    public static func best(of formats: [CameraFormat], preferred: String? = nil) -> Int? {
        func rank(_ f: CameraFormat) -> (Int, Int, Int, Double) {
            let speed = f.maxFrameRate >= 29 ? 2 : f.maxFrameRate >= 23 ? 1 : 0
            let wide = abs(Double(f.width) / Double(max(1, f.height)) - 16.0 / 9.0) < 0.03 ? 1 : 0
            // Below 24 fps, faster beats bigger.
            let pixels = speed == 0 ? Int(f.maxFrameRate * 1000) : f.width * f.height
            return (speed, pixels, wide, f.maxFrameRate)
        }
        if let preferred {
            let matches = formats.indices.filter { formats[$0].name == preferred }
            if let i = matches.max(by: { formats[$0].maxFrameRate < formats[$1].maxFrameRate }) { return i }
        }
        let usable = formats.indices.filter { formats[$0].width * formats[$0].height <= 3840 * 2160 }
        return usable.max { rank(formats[$0]) < rank(formats[$1]) }
    }
}
