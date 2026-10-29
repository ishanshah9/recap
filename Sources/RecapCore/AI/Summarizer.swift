import Foundation

public struct VideoSummary: Codable, Hashable, Sendable {
    public var title: String
    /// 2–4 sentence description suitable for a chat message.
    public var summary: String
    /// Short bullet points of the key takeaways or action items.
    public var keyPoints: [String]
    public var chapters: [Chapter]

    public init(title: String, summary: String, keyPoints: [String] = [], chapters: [Chapter] = []) {
        self.title = title
        self.summary = summary
        self.keyPoints = keyPoints
        self.chapters = chapters
    }
}

/// Generates titles, descriptions and chapters from a transcript with Claude.
public struct Summarizer: Sendable {
    let client: ClaudeClient

    public init(client: ClaudeClient) {
        self.client = client
    }

    public static let systemPrompt = """
    You write the title and description that accompany a short screen-recording video \
    when it is posted to a team chat (Slack, Google Chat or Discord). Teammates decide from \
    this text whether to watch, so it should tell them what the video covers and what, if \
    anything, they need to do.

    - Title: specific and scannable, about 4–10 words, sentence case, no trailing period, \
    no emoji, no quotes. Name the actual feature, bug, decision or topic, not "Quick update" or "Video".
    - Summary: 2–4 plain sentences in the speaker's voice ("I walk through…", "We need…"). \
    No markdown headings. Mention any ask, decision or deadline the speaker states.
    - Key points: up to 5 short bullets of takeaways or action items actually stated in the \
    video. Empty if the video is too short to need them.
    - Chapters: only for videos longer than about 2 minutes with distinct sections; otherwise \
    empty. The first chapter starts at 0. Times are seconds on the timeline given in the \
    transcript's [m:ss] markers. Titles of 2–6 words.

    Base everything on the transcript. Speech recognition may garble names and jargon; \
    prefer spellings from the speaker's script when one is provided. Do not invent details.
    """

    static var schema: [String: Any] { [
        "type": "object",
        "properties": [
            "title": ["type": "string"],
            "summary": ["type": "string"],
            "key_points": ["type": "array", "items": ["type": "string"]],
            "chapters": [
                "type": "array",
                "items": [
                    "type": "object",
                    "properties": [
                        "start_seconds": ["type": "number"],
                        "title": ["type": "string"],
                    ],
                    "required": ["start_seconds", "title"],
                    "additionalProperties": false,
                ],
            ],
        ],
        "required": ["title", "summary", "key_points", "chapters"],
        "additionalProperties": false,
    ] }

    public static func userPrompt(for recording: Recording, instructions: String?) -> String? {
        guard let transcript = recording.transcript, !transcript.words.isEmpty else { return nil }
        var parts: [String] = []
        parts.append("Video length: \(TimeFormat.clock(recording.editedDuration))")
        if let script = recording.script?.trimmingCharacters(in: .whitespacesAndNewlines), !script.isEmpty {
            parts.append("<script>\n\(script)\n</script>")
        }
        parts.append("<transcript>\n\(transcript.timestampedText(edits: recording.edits))\n</transcript>")
        if let instructions = instructions?.trimmingCharacters(in: .whitespacesAndNewlines), !instructions.isEmpty {
            parts.append("<instructions>\n\(instructions)\n</instructions>")
        }
        return parts.joined(separator: "\n\n")
    }

    public func summarize(_ recording: Recording, instructions: String? = nil) async throws -> VideoSummary {
        guard let prompt = Self.userPrompt(for: recording, instructions: instructions) else {
            throw SummarizerError.noTranscript
        }
        let obj = try await client.structured(system: Self.systemPrompt, user: prompt, schema: Self.schema)
        return Self.parse(obj, duration: recording.editedDuration)
    }

    static func parse(_ obj: [String: Any], duration: Double) -> VideoSummary {
        let chapters = (obj["chapters"] as? [[String: Any]] ?? [])
            .compactMap { c -> Chapter? in
                guard let title = c["title"] as? String else { return nil }
                let start = (c["start_seconds"] as? NSNumber)?.doubleValue ?? 0
                return Chapter(start: min(max(0, start), duration), title: title)
            }
            .sorted { $0.start < $1.start }
        return VideoSummary(
            title: (obj["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            summary: (obj["summary"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            keyPoints: obj["key_points"] as? [String] ?? [],
            chapters: chapters
        )
    }
}

public enum SummarizerError: Error, LocalizedError {
    case noTranscript

    public var errorDescription: String? {
        "This recording has no transcript yet. Transcribe it first."
    }
}

public extension Recording {
    /// Applies a generated summary without clobbering fields the user edited.
    mutating func apply(_ s: VideoSummary, overwriteCustom: Bool = false) {
        if overwriteCustom || !titleIsCustom, !s.title.isEmpty {
            title = s.title
            titleIsCustom = false
        }
        if overwriteCustom || !summaryIsCustom {
            summary = s.keyPoints.isEmpty
                ? s.summary
                : s.summary + "\n\n" + s.keyPoints.map { "• \($0)" }.joined(separator: "\n")
            summaryIsCustom = false
        }
        chapters = s.chapters
    }
}
