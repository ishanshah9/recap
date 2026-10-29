import Foundation

/// Describes which parts of the raw recording end up in the exported video.
/// The app's exporter and preview player, and the transcript remapping, all
/// derive from `keptSegments` so they can't disagree.
public struct EditDecisionList: Hashable, Sendable {
    public var duration: Double
    public var trim: TimeRange?
    public var cuts: [TimeRange]

    public init(duration: Double, trim: TimeRange? = nil, cuts: [TimeRange] = []) {
        self.duration = duration
        self.trim = trim
        self.cuts = cuts
    }

    /// Ordered, non-overlapping ranges of the raw timeline that are kept.
    public var keptSegments: [TimeRange] {
        let lo = max(0, trim?.start ?? 0)
        let hi = min(duration, trim?.end ?? duration)
        guard hi > lo else { return [] }

        var result: [TimeRange] = []
        var cursor = lo
        for cut in EditDecisionList.merge(cuts) where cut.end > lo && cut.start < hi {
            if cut.start > cursor { result.append(TimeRange(start: cursor, end: cut.start)) }
            cursor = max(cursor, cut.end)
        }
        if hi > cursor { result.append(TimeRange(start: cursor, end: hi)) }
        // Drop slivers that would export as a stray frame.
        return result.filter { $0.duration >= 0.05 }
    }

    public var editedDuration: Double { keptSegments.reduce(0) { $0 + $1.duration } }

    /// Maps a raw time to the edited timeline; nil if that moment was cut.
    public func editedTime(forRaw t: Double) -> Double? {
        var offset = 0.0
        for seg in keptSegments {
            if seg.contains(t) { return offset + (t - seg.start) }
            offset += seg.duration
        }
        return nil
    }

    /// Maps an edited time back to the raw timeline.
    public func rawTime(forEdited t: Double) -> Double {
        var remaining = max(0, t)
        let segments = keptSegments
        for seg in segments {
            if remaining < seg.duration { return seg.start + remaining }
            remaining -= seg.duration
        }
        return segments.last?.end ?? 0
    }

    /// Sorts and merges overlapping or touching ranges.
    public static func merge(_ ranges: [TimeRange], gap: Double = 0) -> [TimeRange] {
        let sorted = ranges.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        var merged: [TimeRange] = []
        for r in sorted {
            if let last = merged.last, r.start <= last.end + gap {
                merged[merged.count - 1].end = max(last.end, r.end)
            } else {
                merged.append(r)
            }
        }
        return merged
    }
}
