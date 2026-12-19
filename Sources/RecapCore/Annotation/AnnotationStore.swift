import Foundation
#if canImport(CoreGraphics)
// On Apple platforms CGRect(x:y:width:height:) and friends live here, not in Foundation.
import CoreGraphics
#endif

/// On-screen drawing tools, like Zoom's annotation toolbar.
public enum AnnotationTool: String, CaseIterable, Sendable {
    /// Clicks go through to the apps underneath; nothing is drawn.
    case mouse
    case pen
    case highlighter
    case arrow
    case rectangle
    case ellipse
    case text
    /// A glowing trail that disappears on its own, for pointing at things.
    case laser

    public var draws: Bool { self != .mouse }
}

public struct AnnotationColor: Codable, Hashable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    public static let red = AnnotationColor(red: 0.96, green: 0.23, blue: 0.21)
    public static let yellow = AnnotationColor(red: 1.0, green: 0.82, blue: 0.1)
    public static let green = AnnotationColor(red: 0.2, green: 0.78, blue: 0.35)
    public static let blue = AnnotationColor(red: 0.16, green: 0.5, blue: 1.0)
    public static let white = AnnotationColor(red: 1, green: 1, blue: 1)
    public static let black = AnnotationColor(red: 0.08, green: 0.08, blue: 0.08)
    public static let palette: [AnnotationColor] = [.red, .yellow, .green, .blue, .white, .black]
}

public struct Annotation: Identifiable, Sendable {
    public enum Shape: Sendable {
        case stroke([CGPoint])
        case arrow(from: CGPoint, to: CGPoint)
        case rectangle(CGRect)
        case ellipse(CGRect)
        case text(String, at: CGPoint)
    }

    public let id = UUID()
    public var shape: Shape
    public var color: AnnotationColor
    public var width: Double
    /// Highlighter ink is translucent.
    public var opacity: Double
    /// Laser trails glow instead of drawing a hard line.
    public var glows: Bool
    public var createdAt: Date
    /// nil keeps it until cleared; otherwise it fades out and is removed.
    public var lifetime: TimeInterval?

    public init(
        shape: Shape, color: AnnotationColor, width: Double, opacity: Double = 1, glows: Bool = false,
        createdAt: Date = Date(), lifetime: TimeInterval? = nil
    ) {
        self.shape = shape
        self.color = color
        self.width = width
        self.opacity = opacity
        self.glows = glows
        self.createdAt = createdAt
        self.lifetime = lifetime
    }

    /// How long the fade-out at the end of a lifetime takes.
    public static let fadeDuration: TimeInterval = 0.6

    /// Opacity multiplier at `now`: 1 until the fade starts, then down to 0.
    public func visibility(at now: Date) -> Double {
        guard let lifetime else { return 1 }
        let remaining = lifetime - now.timeIntervalSince(createdAt)
        if remaining <= 0 { return 0 }
        return min(1, remaining / min(Annotation.fadeDuration, lifetime))
    }

    public func isExpired(at now: Date) -> Bool {
        guard let lifetime else { return false }
        return now.timeIntervalSince(createdAt) >= lifetime
    }
}

/// The drawings on screen, with undo/redo. Clearing can be undone too.
public struct AnnotationStore: Sendable {
    public private(set) var items: [Annotation] = []
    private var undoStack: [[Annotation]] = []
    private var redoStack: [[Annotation]] = []

    public init() {}

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }
    /// True while anything is fading, so the view knows to keep redrawing.
    public var hasFadingItems: Bool { items.contains { $0.lifetime != nil } }

    public mutating func add(_ annotation: Annotation) {
        // Self-erasing ink isn't worth an undo step.
        if annotation.lifetime == nil { checkpoint() }
        items.append(annotation)
    }

    public mutating func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(items)
        items = previous
    }

    public mutating func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(items)
        items = next
    }

    public mutating func clear() {
        guard !items.isEmpty else { return }
        checkpoint()
        items = []
    }

    /// Removes faded-out items. Returns true if anything was removed.
    @discardableResult
    public mutating func purgeExpired(at now: Date = Date()) -> Bool {
        let before = items.count
        items.removeAll { $0.isExpired(at: now) }
        return items.count != before
    }

    private mutating func checkpoint() {
        undoStack.append(items.filter { $0.lifetime == nil })
        if undoStack.count > 100 { undoStack.removeFirst() }
        redoStack = []
    }
}

public enum AnnotationGeometry {
    /// The two back corners of an arrowhead at `tip`, pointing away from `tail`.
    public static func arrowHead(from tail: CGPoint, to tip: CGPoint, size: Double) -> (CGPoint, CGPoint) {
        let angle = atan2(Double(tip.y - tail.y), Double(tip.x - tail.x))
        let spread = Double.pi / 7
        func corner(_ a: Double) -> CGPoint {
            CGPoint(x: Double(tip.x) - size * cos(a), y: Double(tip.y) - size * sin(a))
        }
        return (corner(angle - spread), corner(angle + spread))
    }

    /// Rectangle spanning two drag points; `square` forces equal sides (Shift).
    public static func rect(from a: CGPoint, to b: CGPoint, square: Bool = false) -> CGRect {
        var w = b.x - a.x, h = b.y - a.y
        if square {
            let side = max(abs(w), abs(h))
            w = w < 0 ? -side : side
            h = h < 0 ? -side : side
        }
        return CGRect(x: min(a.x, a.x + w), y: min(a.y, a.y + h), width: abs(w), height: abs(h))
    }

    /// Drops points closer than `minDistance` to the last kept point, keeping
    /// the final point so the stroke ends where the mouse did.
    public static func thinned(_ points: [CGPoint], minDistance: Double) -> [CGPoint] {
        guard points.count > 2 else { return points }
        var out = [points[0]]
        for p in points.dropFirst().dropLast() {
            let last = out[out.count - 1]
            if hypot(Double(p.x - last.x), Double(p.y - last.y)) >= minDistance { out.append(p) }
        }
        out.append(points[points.count - 1])
        return out
    }
}
