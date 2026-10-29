import Foundation

/// Tracks where the speaker is in a teleprompter script from live speech
/// recognition results.
///
/// Recognizers revise their partial results constantly, so the aligner only
/// looks at the last few recognized words and searches a window around the
/// current position. When nothing in the window matches well (the speaker
/// went off script), the position stays put.
public struct ScriptAligner: Sendable {
    public let scriptTokens: [String]
    /// Index of the next script token the speaker is expected to say.
    public private(set) var position: Int = 0

    /// How many recent spoken words to match.
    public var probeLength = 5
    /// How far ahead of the current position to search.
    public var lookahead = 40
    /// How far behind (for re-reads and recognizer corrections).
    public var lookbehind = 8
    /// Character similarity (0…1) required to move.
    public var minScore = 0.75

    public init(script: String) {
        self.scriptTokens = TextNormalizer.tokens(script)
    }

    /// Character ranges of each script token in the original text, index-aligned
    /// with `scriptTokens`, so the UI can highlight the current word.
    public static func tokenRanges(in script: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var start: String.Index?
        var i = script.startIndex
        func flush(_ end: String.Index) {
            if let s = start, !TextNormalizer.normalize(String(script[s..<end])).isEmpty {
                ranges.append(s..<end)
            }
            start = nil
        }
        while i < script.endIndex {
            let c = script[i]
            if c.isWhitespace || c == "—" || c == "–" { flush(i) } else if start == nil { start = i }
            i = script.index(after: i)
        }
        flush(script.endIndex)
        return ranges
    }

    public var progress: Double {
        scriptTokens.isEmpty ? 0 : Double(position) / Double(scriptTokens.count)
    }

    public mutating func reset(to position: Int = 0) {
        self.position = min(max(0, position), scriptTokens.count)
    }

    /// Feed the full current recognition text. Returns the new position.
    @discardableResult
    public mutating func update(recognized text: String) -> Int {
        let spoken = TextNormalizer.tokens(text)
        guard !spoken.isEmpty, !scriptTokens.isEmpty else { return position }
        // Compare characters, not words: recognizers split and merge words
        // ("on boarding" / "onboarding") and misspell names.
        let probe = spoken.suffix(probeLength).joined()

        let lo = max(0, position - lookbehind)
        // One or two words could match almost anywhere, so only allow a small step.
        let reach = spoken.count < 3 ? 3 : lookahead
        let hi = min(scriptTokens.count, position + reach)
        guard hi > lo else { return position }
        var best: (end: Int, score: Double)?

        // Candidate `end` = index just past the last spoken word in the script.
        for end in (lo + 1)...hi {
            let score = similarity(probe: probe, endingAt: end)
            // Prefer the candidate closest to the current position on ties so
            // repeated phrases don't make the prompter jump ahead.
            if score >= minScore, best == nil || score > best!.score + 1e-9
                || (abs(score - best!.score) < 1e-9 && abs(end - position) < abs(best!.end - position)) {
                best = (end, score)
            }
        }
        if let best { position = best.end }
        return position
    }

    /// 0…1 similarity between the probe and the script text ending at `end`.
    /// Tries the shortest run of script tokens covering the probe's length and
    /// one token less, since the probe may start mid-word.
    private func similarity(probe: String, endingAt end: Int) -> Double {
        var candidate = ""
        var shorter = ""
        var i = end - 1
        while i >= 0, candidate.count < probe.count {
            shorter = candidate
            candidate = scriptTokens[i] + candidate
            i -= 1
        }
        let probeChars = Array(probe)
        func score(_ c: String) -> Double {
            guard !c.isEmpty else { return 0 }
            let d = ScriptAligner.levenshtein(probeChars, Array(c))
            return 1 - Double(d) / Double(max(probeChars.count, c.count))
        }
        return max(score(candidate), score(shorter))
    }

    static func levenshtein(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var cur = prev
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                cur[j] = a[i - 1] == b[j - 1] ? prev[j - 1] : 1 + min(prev[j - 1], prev[j], cur[j - 1])
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }
}
