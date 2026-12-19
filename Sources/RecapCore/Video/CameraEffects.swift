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
    }
}

/// Decides how much to brighten a dark picture. Auto mode eases toward the
/// exposure that brings the measured brightness to `target`, and never
/// darkens, so a well-lit room is left alone.
public struct ExposureController: Sendable {
    public var target: Double = 0.42
    public static let maxEV: Double = 1.6
    public private(set) var ev: Double = 0

    public init() {}

    /// `luma` is the average brightness (0…1) of the face or frame before adjustment.
    @discardableResult
    public mutating func update(luma: Double, mode: CameraEffects.LowLight) -> Double {
        switch mode {
        case .off:
            ev = 0
        case .manual(let amount):
            ev = min(max(amount, 0), 1) * Self.maxEV
        case .auto:
            let desired = min(max(log2(target / max(luma, 0.02)), 0), Self.maxEV)
            ev += (desired - ev) * 0.15
        }
        return ev
    }

    /// Shadow lift and noise reduction grow with the boost, since dark
    /// webcam footage is mostly noise in the shadows.
    public var shadowLift: Double { min(0.6, ev * 0.4) }
    public var noiseLevel: Double { 0.01 + 0.025 * ev / Self.maxEV }
}
