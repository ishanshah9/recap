import Foundation

public struct FillerOptions: Codable, Hashable, Sendable {
    /// Single words treated as filler. Matched after normalization.
    public var fillerWords: [String]
    /// Multi-word fillers like "you know". Matched as consecutive words.
    public var fillerPhrases: [String]
    /// Pauses longer than this get shortened.
    public var maxPause: Double
    /// How much of a long pause to keep so speech doesn't sound clipped.
    public var keptPause: Double
    public var removeFillers: Bool
    public var removeSilences: Bool

    public init(
        fillerWords: [String] = ["um", "umm", "uh", "uhh", "uhm", "erm", "er", "ah", "hmm", "mm"],
        fillerPhrases: [String] = [],
        maxPause: Double = 1.0,
        keptPause: Double = 0.4,
        removeFillers: Bool = true,
        removeSilences: Bool = true
    ) {
        self.fillerWords = fillerWords
        self.fillerPhrases = fillerPhrases
        self.maxPause = maxPause
        self.keptPause = keptPause
        self.removeFillers = removeFillers
        self.removeSilences = removeSilences
    }
}

public enum CutReason: String, Codable, Sendable {
    case filler
    case silence
}

public struct SuggestedCut: Hashable, Sendable {
    public var range: TimeRange
    public var reason: CutReason
    /// The filler text, for display in the editor.
    public var label: String
}

/// Finds filler words and long silences from word timestamps.
public enum FillerDetector {
    public static func detect(
        in transcript: Transcript, duration: Double, options: FillerOptions = FillerOptions()
    ) -> [SuggestedCut] {
        let words = transcript.words
        var cuts: [SuggestedCut] = []

        if options.removeFillers {
            let fillerSet = Set(options.fillerWords.map(TextNormalizer.normalize))
            let phrases = options.fillerPhrases.map(TextNormalizer.tokens).filter { !$0.isEmpty }
            var i = 0
            while i < words.count {
                if let phrase = phrases.first(where: { matches($0, words: words, at: i) }) {
                    let last = i + phrase.count - 1
                    cuts.append(fillerCut(words: words, from: i, to: last))
                    i = last + 1
                } else if fillerSet.contains(words[i].normalized) {
                    cuts.append(fillerCut(words: words, from: i, to: i))
                    i += 1
                } else {
                    i += 1
                }
            }
        }

        if options.removeSilences {
            // Gaps between words, plus leading and trailing silence.
            var boundaries: [(Double, Double)] = []
            if let first = words.first { boundaries.append((0, first.start)) }
            for (a, b) in zip(words, words.dropFirst()) { boundaries.append((a.end, b.start)) }
            if let last = words.last { boundaries.append((last.end, duration)) }

            for (gapStart, gapEnd) in boundaries where gapEnd - gapStart > options.maxPause {
                let half = options.keptPause / 2
                let isLeading = gapStart == 0
                let isTrailing = gapEnd == duration
                let start = isLeading ? 0 : gapStart + half
                let end = isTrailing ? duration : gapEnd - half
                if end - start > 0.1 {
                    cuts.append(SuggestedCut(range: TimeRange(start: start, end: end), reason: .silence, label: "pause"))
                }
            }
        }

        return cuts.sorted { $0.range.start < $1.range.start }
    }

    private static func matches(_ phrase: [String], words: [TranscriptWord], at i: Int) -> Bool {
        guard i + phrase.count <= words.count else { return false }
        return phrase.enumerated().allSatisfy { words[i + $0.offset].normalized == $0.element }
    }

    /// Cuts from the end of the previous word to the start of the next one,
    /// so the gap the filler sat in disappears with it.
    private static func fillerCut(words: [TranscriptWord], from: Int, to: Int) -> SuggestedCut {
        let prevEnd = from > 0 ? words[from - 1].end : words[from].start
        let nextStart = to + 1 < words.count ? words[to + 1].start : words[to].end
        // Don't swallow more than 0.3s of surrounding silence on either side.
        let start = max(prevEnd, words[from].start - 0.3)
        let end = min(nextStart, words[to].end + 0.3)
        let label = words[from...to].map(\.text).joined(separator: " ")
        return SuggestedCut(range: TimeRange(start: start, end: end), reason: .filler, label: label)
    }
}
