import Foundation

public struct TranscriptWord: Codable, Hashable, Sendable {
    public var text: String
    /// Seconds on the raw timeline.
    public var start: Double
    public var end: Double
    public var confidence: Double?

    public init(text: String, start: Double, end: Double, confidence: Double? = nil) {
        self.text = text
        self.start = start
        self.end = end
        self.confidence = confidence
    }

    /// Lowercased word with surrounding punctuation stripped, for matching.
    public var normalized: String { TextNormalizer.normalize(text) }
}

public struct TranscriptSegment: Hashable, Sendable {
    public var start: Double
    public var end: Double
    public var text: String
    /// Indices into `Transcript.words`.
    public var wordRange: Range<Int>
}

public struct Transcript: Codable, Hashable, Sendable {
    public var language: String?
    public var words: [TranscriptWord]

    public init(language: String? = nil, words: [TranscriptWord]) {
        self.language = language
        self.words = words
    }

    public var plainText: String {
        Transcript.join(words.map(\.text))
    }

    /// Groups words into sentence-like segments: split on terminal punctuation,
    /// on pauses longer than `pauseThreshold`, or when a segment grows past `maxWords`.
    public func segments(pauseThreshold: Double = 1.2, maxWords: Int = 40) -> [TranscriptSegment] {
        var result: [TranscriptSegment] = []
        var startIndex = 0
        for i in words.indices {
            let w = words[i]
            let isLast = i == words.count - 1
            let endsSentence = w.text.hasSuffix(".") || w.text.hasSuffix("?") || w.text.hasSuffix("!")
            let longPause = !isLast && words[i + 1].start - w.end > pauseThreshold
            let tooLong = i - startIndex + 1 >= maxWords
            if isLast || endsSentence || longPause || tooLong {
                let slice = words[startIndex...i]
                result.append(TranscriptSegment(
                    start: slice.first!.start,
                    end: slice.last!.end,
                    text: Transcript.join(slice.map(\.text)),
                    wordRange: startIndex..<(i + 1)
                ))
                startIndex = i + 1
            }
        }
        return result
    }

    /// Transcript text with `[m:ss]` markers per segment, on the edited timeline
    /// when `edits` is given. Words that were cut out are dropped.
    public func timestampedText(edits: EditDecisionList? = nil) -> String {
        let source = edits.map { remapped(to: $0) } ?? self
        return source.segments()
            .map { "[\(TimeFormat.clock($0.start))] \($0.text)" }
            .joined(separator: "\n")
    }

    /// Returns a transcript containing only words kept by `edits`, with times
    /// moved onto the edited timeline.
    public func remapped(to edits: EditDecisionList) -> Transcript {
        // A word survives if its midpoint survives; its edges are clamped to the
        // kept segment so a word straddling a cut doesn't bleed across it.
        let segments = edits.keptSegments
        let kept = words.compactMap { w -> TranscriptWord? in
            let mid = (w.start + w.end) / 2
            guard let seg = segments.first(where: { $0.contains(mid) }),
                  let start = edits.editedTime(forRaw: max(w.start, seg.start)),
                  let end = edits.editedTime(forRaw: min(w.end, seg.end - 1e-6))
            else { return nil }
            return TranscriptWord(text: w.text, start: start, end: max(start, end), confidence: w.confidence)
        }
        return Transcript(language: language, words: kept)
    }

    static func join(_ tokens: [String]) -> String {
        tokens
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

public enum TextNormalizer {
    public static func normalize(_ s: String) -> String {
        let lowered = s.lowercased()
        let scalars = lowered.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == "'"
        }
        return String(String.UnicodeScalarView(scalars))
    }

    /// Splits free text into normalized tokens, dropping empties.
    public static func tokens(_ text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace || $0 == "—" || $0 == "–" })
            .map { normalize(String($0)) }
            .filter { !$0.isEmpty }
    }
}

public enum TimeFormat {
    /// "m:ss" or "h:mm:ss".
    public static func clock(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }
}
