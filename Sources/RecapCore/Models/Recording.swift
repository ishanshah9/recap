import Foundation

/// A half-open time range in seconds on the recording's original timeline.
public struct TimeRange: Codable, Hashable, Sendable {
    public var start: Double
    public var end: Double

    public init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }

    public var duration: Double { max(0, end - start) }

    public func contains(_ t: Double) -> Bool { t >= start && t < end }

    public func overlaps(_ other: TimeRange) -> Bool { start < other.end && other.start < end }
}

public struct Chapter: Codable, Hashable, Sendable {
    /// Seconds on the *exported* (edited) timeline.
    public var start: Double
    public var title: String

    public init(start: Double, title: String) {
        self.start = start
        self.title = title
    }
}

public enum ShareMethod: String, Codable, Sendable, CaseIterable {
    /// Pick direct upload when the file fits the destination's limit, otherwise Drive.
    case auto
    /// Upload the video file into the chat message.
    case direct
    /// Upload to Google Drive and post the link.
    case drive
}

public enum DestinationKind: String, Codable, Sendable, CaseIterable, CodingKeyRepresentable {
    case slack
    case googleChat = "google_chat"
    case discord

    public var displayName: String {
        switch self {
        case .slack: "Slack"
        case .googleChat: "Google Chat"
        case .discord: "Discord"
        }
    }
}

public struct ShareRecord: Codable, Hashable, Sendable {
    public var destination: DestinationKind
    /// Human-readable target, e.g. "#eng (thread)".
    public var targetDescription: String
    /// Link to the posted message or file, when the API returns one.
    public var permalink: String?
    /// Drive link, when the video went through Drive.
    public var driveLink: String?
    public var method: ShareMethod
    public var sharedAt: Date

    public init(
        destination: DestinationKind, targetDescription: String, permalink: String?,
        driveLink: String?, method: ShareMethod, sharedAt: Date = Date()
    ) {
        self.destination = destination
        self.targetDescription = targetDescription
        self.permalink = permalink
        self.driveLink = driveLink
        self.method = method
        self.sharedAt = sharedAt
    }
}

public enum RecordingStatus: String, Codable, Sendable {
    case recording
    case processing
    case ready
    case failed
}

public struct Recording: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var createdAt: Date
    public var status: RecordingStatus
    /// Duration of the raw capture in seconds.
    public var rawDuration: Double

    public var title: String
    /// True once the user has edited the title, so regeneration won't overwrite it.
    public var titleIsCustom: Bool
    public var summary: String
    public var summaryIsCustom: Bool
    public var chapters: [Chapter]

    /// Teleprompter script used while recording, if any.
    public var script: String?
    public var transcript: Transcript?

    /// Trim applied to the raw timeline. nil means the full recording.
    public var trim: TimeRange?
    /// Sections removed from the raw timeline (filler words, silences, manual cuts).
    public var cuts: [TimeRange]

    public var shares: [ShareRecord]
    public var lastError: String?

    public init(id: String = UUID().uuidString.lowercased(), createdAt: Date = Date()) {
        self.id = id
        self.createdAt = createdAt
        self.status = .recording
        self.rawDuration = 0
        self.title = Recording.defaultTitle(for: createdAt)
        self.titleIsCustom = false
        self.summary = ""
        self.summaryIsCustom = false
        self.chapters = []
        self.script = nil
        self.transcript = nil
        self.trim = nil
        self.cuts = []
        self.shares = []
        self.lastError = nil
    }

    public static func defaultTitle(for date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMM d, yyyy 'at' h:mm a"
        return "Recording – \(f.string(from: date))"
    }

    /// The edit decision list for this recording.
    public var edits: EditDecisionList {
        EditDecisionList(duration: rawDuration, trim: trim, cuts: cuts)
    }

    /// Duration after trim and cuts.
    public var editedDuration: Double { edits.editedDuration }
}
