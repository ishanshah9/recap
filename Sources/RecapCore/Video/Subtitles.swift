import Foundation

/// Caption files from the transcript, for uploading alongside a video
/// (YouTube, LinkedIn and X all accept .srt).
public enum Subtitles {
    public struct Cue: Hashable, Sendable {
        public var start: Double
        public var end: Double
        public var text: String
    }

    /// Cues on the edited timeline (cut words are dropped). Lines are split
    /// at sentence ends, pauses, `maxCharacters` or `maxDuration` seconds.
    /// Use a shorter `maxCharacters` (~28) for vertical video.
    public static func cues(for transcript: Transcript, edits: EditDecisionList? = nil, maxCharacters: Int = 42, maxDuration: Double = 4) -> [Cue] {
        let words = (edits.map { transcript.remapped(to: $0) } ?? transcript).words
        var cues: [Cue] = []
        var current: [TranscriptWord] = []

        func flush() {
            guard let first = current.first, let last = current.last else { return }
            let text = current.map(\.text).joined(separator: " ")
            cues.append(Cue(start: first.start, end: max(last.end, first.start + 0.5), text: text))
            current = []
        }

        for word in words {
            if let last = current.last, let first = current.first {
                let length = current.map(\.text.count).reduce(0, +) + current.count + word.text.count
                let endsSentence = last.text.hasSuffix(".") || last.text.hasSuffix("?") || last.text.hasSuffix("!")
                if endsSentence || word.start - last.end > 0.8 || length > maxCharacters || word.end - first.start > maxDuration {
                    flush()
                }
            }
            current.append(word)
        }
        flush()

        // Never overlap the next cue.
        for i in cues.indices.dropLast() where cues[i].end > cues[i + 1].start {
            cues[i].end = max(cues[i].start + 0.1, cues[i + 1].start)
        }
        return cues
    }

    public static func srt(for transcript: Transcript, edits: EditDecisionList? = nil, maxCharacters: Int = 42) -> String {
        cues(for: transcript, edits: edits, maxCharacters: maxCharacters).enumerated().map { i, cue in
            "\(i + 1)\n\(timestamp(cue.start)) --> \(timestamp(cue.end))\n\(cue.text)\n"
        }.joined(separator: "\n")
    }

    /// "HH:MM:SS,mmm"
    public static func timestamp(_ seconds: Double) -> String {
        let ms = Int((max(0, seconds) * 1000).rounded())
        return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, (ms / 60_000) % 60, (ms / 1000) % 60, ms % 1000)
    }
}
