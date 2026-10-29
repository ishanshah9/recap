import Foundation

public enum DriveLinkAccess: String, Codable, Sendable, CaseIterable {
    /// Anyone with the link can view.
    case anyone
    /// Anyone in your Google Workspace domain with the link can view.
    case domain
    /// Only people the file is explicitly shared with.
    case restricted
}

public struct DiscordWebhook: Codable, Hashable, Sendable, Identifiable {
    public var id: String { name }
    /// Shown in pickers, e.g. "#eng-updates".
    public var name: String
    /// Kept in the Keychain under `SecretKey.discordWebhook(name)`, never here.
    public init(name: String) { self.name = name }
}

/// Non-secret preferences, stored as JSON so the MCP server reads the same
/// values as the app. Secrets live in `SecretStore`.
public struct RecapSettings: Codable, Hashable, Sendable {
    // AI
    public var claudeModel: String = "claude-opus-5-5"
    /// Extra guidance for titles and summaries ("Keep titles under 8 words", team jargon...).
    public var summaryInstructions: String = ""
    public var whisperModel: String? = nil
    public var transcriptionLanguage: String? = nil

    // Recording
    public var countdownSeconds: Int = 3
    public var autoRemoveFillers: Bool = false
    public var fillerOptions: FillerOptions = FillerOptions()

    // Sharing
    public var defaultShareMethod: ShareMethod = .auto
    public var driveFolderID: String? = nil
    public var driveLinkAccess: DriveLinkAccess = .domain
    /// Google Workspace domain used when `driveLinkAccess == .domain`.
    public var driveDomain: String? = nil
    /// Per-destination direct-upload ceilings in bytes. Above these, auto mode uses Drive.
    public var directUploadLimits: [DestinationKind: Int64] = [
        .slack: 1_000_000_000,      // Slack allows 1 GB per file
        .googleChat: 200_000_000,   // Chat attachments max 200 MB
        .discord: 10_000_000,       // Webhook uploads on non-boosted servers
    ]
    public var discordWebhooks: [DiscordWebhook] = []
    /// Display name used for Discord webhook posts so they appear as you.
    public var discordDisplayName: String? = nil
    public var discordAvatarURL: String? = nil
    /// Remembered destinations for one-click sharing, most recent first.
    public var recentTargets: [ShareTarget] = []

    public init() {}

    public func directUploadLimit(for kind: DestinationKind) -> Int64 {
        directUploadLimits[kind] ?? RecapSettings().directUploadLimits[kind] ?? 0
    }

    public mutating func remember(_ target: ShareTarget) {
        recentTargets.removeAll { $0 == target }
        recentTargets.insert(target, at: 0)
        if recentTargets.count > 10 { recentTargets.removeLast(recentTargets.count - 10) }
    }

    // Tolerate settings files written by older versions: missing keys fall back to defaults.
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys, _ into: inout T) {
            if let v = try? c.decode(T.self, forKey: key) { into = v }
        }
        read(.claudeModel, &claudeModel)
        read(.summaryInstructions, &summaryInstructions)
        whisperModel = try? c.decodeIfPresent(String.self, forKey: .whisperModel)
        transcriptionLanguage = try? c.decodeIfPresent(String.self, forKey: .transcriptionLanguage)
        read(.countdownSeconds, &countdownSeconds)
        read(.autoRemoveFillers, &autoRemoveFillers)
        read(.fillerOptions, &fillerOptions)
        read(.defaultShareMethod, &defaultShareMethod)
        driveFolderID = try? c.decodeIfPresent(String.self, forKey: .driveFolderID)
        read(.driveLinkAccess, &driveLinkAccess)
        driveDomain = try? c.decodeIfPresent(String.self, forKey: .driveDomain)
        read(.directUploadLimits, &directUploadLimits)
        read(.discordWebhooks, &discordWebhooks)
        discordDisplayName = try? c.decodeIfPresent(String.self, forKey: .discordDisplayName)
        discordAvatarURL = try? c.decodeIfPresent(String.self, forKey: .discordAvatarURL)
        read(.recentTargets, &recentTargets)
    }
}

public final class SettingsStore: Sendable {
    public let url: URL

    public static var defaultURL: URL {
        if let override = ProcessInfo.processInfo.environment["RECAP_SETTINGS"] {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("Recap/settings.json")
    }

    public init(url: URL = SettingsStore.defaultURL) {
        self.url = url
    }

    public func load() -> RecapSettings {
        guard let data = try? Data(contentsOf: url),
              let s = try? LibraryStore.decoder.decode(RecapSettings.self, from: data)
        else { return RecapSettings() }
        return s
    }

    public func save(_ settings: RecapSettings) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try LibraryStore.encoder.encode(settings).write(to: url, options: .atomic)
    }
}
