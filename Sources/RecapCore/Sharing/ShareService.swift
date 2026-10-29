import Foundation

public struct ShareRequest: Sendable {
    public var recordingID: String
    public var target: ShareTarget
    public var method: ShareMethod
    /// Overrides for this post only; nil uses the recording's title/summary.
    public var title: String?
    public var description: String?
    public var includeChapters: Bool

    public init(
        recordingID: String, target: ShareTarget, method: ShareMethod = .auto,
        title: String? = nil, description: String? = nil, includeChapters: Bool = true
    ) {
        self.recordingID = recordingID
        self.target = target
        self.method = method
        self.title = title
        self.description = description
        self.includeChapters = includeChapters
    }
}

public enum ShareError: Error, LocalizedError {
    case noVideo
    case notConfigured(String)
    case tooLargeForDirect(size: Int64, limit: Int64, destination: DestinationKind)

    public var errorDescription: String? {
        switch self {
        case .noVideo:
            "This recording has no video file to share yet."
        case .notConfigured(let what):
            what
        case .tooLargeForDirect(let size, let limit, let destination):
            "The video is \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)), over \(destination.displayName)'s \(ByteCountFormatter.string(fromByteCount: limit, countStyle: .file)) upload limit. Share via Google Drive instead."
        }
    }
}

/// Formats the post text for each chat's markup.
public enum MessageFormatter {
    public static func text(
        destination: DestinationKind, title: String, description: String,
        chapters: [Chapter], duration: Double, driveLink: String?
    ) -> String {
        let bold: (String) -> String = { s in
            switch destination {
            case .slack, .googleChat: "*\(s)*"
            case .discord: "**\(s)**"
            }
        }
        let link: (String, String) -> String = { label, url in
            switch destination {
            case .slack: "<\(url)|\(label)>"
            case .googleChat: "<\(url)|\(label)>"
            case .discord: "[\(label)](\(url))"
            }
        }

        var lines = ["🎬 \(bold(title)) · \(TimeFormat.clock(duration))"]
        let desc = description.trimmingCharacters(in: .whitespacesAndNewlines)
        if !desc.isEmpty { lines += ["", desc] }
        if !chapters.isEmpty {
            lines += ["", bold("Chapters")]
            lines += chapters.map { "\(TimeFormat.clock($0.start))  \($0.title)" }
        }
        if let driveLink { lines += ["", "▶️ " + link("Watch on Google Drive", driveLink)] }
        return lines.joined(separator: "\n")
    }
}

/// Decides how to deliver a video and posts it.
public struct ShareService: Sendable {
    let library: LibraryStore
    let settings: RecapSettings
    let secrets: SecretStore
    let transport: HTTPTransport
    let googleTokens: GoogleTokenProvider

    public init(
        library: LibraryStore, settings: RecapSettings, secrets: SecretStore,
        transport: HTTPTransport = URLSessionTransport(), googleTokens: GoogleTokenProvider? = nil
    ) {
        self.library = library
        self.settings = settings
        self.secrets = secrets
        self.transport = transport
        self.googleTokens = googleTokens ?? GoogleTokenProvider(secrets: secrets, transport: transport)
    }

    /// The method `auto` resolves to for a file of `size` bytes.
    public static func resolve(_ method: ShareMethod, size: Int64, destination: DestinationKind, settings: RecapSettings) -> ShareMethod {
        guard method == .auto else { return method }
        return size <= settings.directUploadLimit(for: destination) ? .direct : .drive
    }

    public enum Progress: Sendable {
        case uploadingToDrive
        case posting
    }

    @discardableResult
    public func share(_ request: ShareRequest, progress: (@Sendable (Progress) -> Void)? = nil) async throws -> ShareRecord {
        let recording = try library.load(request.recordingID)
        guard let video = library.shareableVideoURL(for: recording.id) else { throw ShareError.noVideo }
        let size = library.fileSize(video)
        let destination = request.target.destination

        let method = Self.resolve(request.method, size: size, destination: destination, settings: settings)
        let limit = settings.directUploadLimit(for: destination)
        if method == .direct, size > limit {
            throw ShareError.tooLargeForDirect(size: size, limit: limit, destination: destination)
        }

        let title = request.title ?? recording.title
        let description = request.description ?? recording.summary
        let filename = Self.filename(for: title, ext: video.pathExtension)

        var driveLink: String?
        if method == .drive {
            progress?(.uploadingToDrive)
            let drive = DriveClient(tokens: googleTokens, transport: transport)
            let uploaded = try await drive.upload(
                video, name: filename, description: description, folderID: settings.driveFolderID,
                access: settings.driveLinkAccess, domain: settings.driveDomain
            )
            driveLink = uploaded.webViewLink
        }

        progress?(.posting)
        let text = MessageFormatter.text(
            destination: destination, title: title, description: description,
            chapters: request.includeChapters ? recording.chapters : [],
            duration: recording.editedDuration > 0 ? recording.editedDuration : recording.rawDuration,
            driveLink: driveLink
        )
        let attachment = method == .direct ? video : nil
        let posted = try await post(text: text, title: title, filename: filename, attachment: attachment, target: request.target)

        let record = ShareRecord(
            destination: destination, targetDescription: request.target.displayName,
            permalink: posted.permalink, driveLink: driveLink, method: method
        )
        try library.update(recording.id) { $0.shares.append(record) }
        return record
    }

    private func post(text: String, title: String, filename: String, attachment: URL?, target: ShareTarget) async throws -> PostedMessage {
        switch target.destination {
        case .slack:
            let token = try secrets.require(.slackUserToken, hint: "Add a Slack user token in Recap → Settings → Accounts")
            let slack = SlackClient(token: token, transport: transport)
            if let attachment {
                return try await slack.uploadFile(
                    attachment, filename: filename, title: title,
                    channel: target.channel, threadTS: target.thread, message: text
                )
            }
            return try await slack.postMessage(channel: target.channel, threadTS: target.thread, text: text)

        case .googleChat:
            let chat = GoogleChatClient(tokens: googleTokens, transport: transport)
            return try await chat.post(space: target.channel, thread: target.thread, text: text, attachment: attachment)

        case .discord:
            let raw = try secrets.require(
                .discordWebhook(name: target.channel),
                hint: "Add a webhook named \"\(target.channel)\" in Recap → Settings → Accounts"
            )
            guard let url = URL(string: raw) else { throw ShareError.notConfigured("Discord webhook \"\(target.channel)\" is not a valid URL.") }
            let discord = DiscordClient(webhookURL: url, transport: transport)
            var threadID = target.thread
            // A pasted link to the webhook's own channel means "post in the channel".
            if let t = threadID, let info = try? await discord.info(), info.channelID == t { threadID = nil }
            return try await discord.post(
                content: text, threadID: threadID, file: attachment,
                username: settings.discordDisplayName, avatarURL: settings.discordAvatarURL
            )
        }
    }

    static func filename(for title: String, ext: String) -> String {
        let cleaned = title
            .components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t"))
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return "\(cleaned.isEmpty ? "Recording" : String(cleaned.prefix(80))).\(ext.isEmpty ? "mp4" : ext)"
    }

    // MARK: Destinations

    public struct Destinations: Sendable {
        public var slack: [ChatChannel]?
        public var googleChat: [ChatChannel]?
        public var discord: [String]
        public var errors: [String]
    }

    /// Channels available on each configured destination. Errors for one
    /// destination don't hide the others.
    public func listDestinations() async -> Destinations {
        var result = Destinations(slack: nil, googleChat: nil, discord: settings.discordWebhooks.map(\.name), errors: [])
        if let token = secrets.get(.slackUserToken) {
            do { result.slack = try await SlackClient(token: token, transport: transport).listChannels() }
            catch { result.errors.append("Slack: \(error.localizedDescription)") }
        }
        if await googleTokens.isSignedIn {
            do { result.googleChat = try await GoogleChatClient(tokens: googleTokens, transport: transport).listSpaces() }
            catch { result.errors.append("Google Chat: \(error.localizedDescription)") }
        }
        return result
    }

    /// Builds a target from user input: a pasted thread/channel link, or a
    /// channel name/ID plus optional thread link.
    public func resolveTarget(destination: DestinationKind?, channel: String?, thread: String?) async throws -> ShareTarget {
        let parsedThread = thread.flatMap(ChatLinkParser.parse)
        let parsedChannel = channel.flatMap(ChatLinkParser.parse)
        guard let kind = destination ?? parsedChannel?.destination ?? parsedThread?.destination ?? onlyConfiguredDestination else {
            throw ShareError.notConfigured("Say which destination to use: slack, google_chat or discord.")
        }

        switch kind {
        case .slack:
            if let link = parsedChannel ?? parsedThread, link.destination == .slack {
                // A plain channel name alongside a thread link is kept for display.
                let name = parsedChannel == nil ? channel.map { $0.hasPrefix("#") ? $0 : "#\($0)" } : nil
                return ShareTarget(destination: .slack, channel: link.channel, channelName: name, thread: parsedThread?.thread ?? link.thread)
            }
            guard let channel, !channel.isEmpty else { throw ShareError.notConfigured("Which Slack channel?") }
            let token = try secrets.require(.slackUserToken, hint: "Add a Slack user token in Recap → Settings → Accounts")
            let resolved = try await SlackClient(token: token, transport: transport).resolveChannel(channel)
            return ShareTarget(destination: .slack, channel: resolved.id, channelName: resolved.name, thread: thread.map(Self.slackThreadTS))

        case .googleChat:
            if let link = parsedChannel ?? parsedThread, link.destination == .googleChat {
                return ShareTarget(destination: .googleChat, channel: link.channel, thread: parsedThread?.thread ?? link.thread)
            }
            guard let channel, !channel.isEmpty else { throw ShareError.notConfigured("Which Google Chat space?") }
            if channel.hasPrefix("spaces/") { return ShareTarget(destination: .googleChat, channel: channel, thread: thread) }
            let spaces = try await GoogleChatClient(tokens: googleTokens, transport: transport).listSpaces()
            guard let space = spaces.first(where: { $0.name.caseInsensitiveCompare(channel) == .orderedSame }) else {
                throw ShareError.notConfigured("No Google Chat space named \"\(channel)\".")
            }
            return ShareTarget(destination: .googleChat, channel: space.id, channelName: space.name, thread: thread)

        case .discord:
            let names = settings.discordWebhooks.map(\.name)
            let webhook = channel.flatMap { c in names.first { $0.caseInsensitiveCompare(c) == .orderedSame } } ?? (names.count == 1 ? names[0] : nil)
            guard let webhook else {
                throw ShareError.notConfigured("Pick a Discord webhook: \(names.isEmpty ? "none configured" : names.joined(separator: ", ")).")
            }
            let threadID = parsedThread?.thread ?? thread.flatMap { $0.allSatisfy(\.isNumber) ? $0 : nil }
            return ShareTarget(destination: .discord, channel: webhook, channelName: webhook, thread: threadID)
        }
    }

    public var configuredDestinations: [DestinationKind] {
        var kinds: [DestinationKind] = []
        if secrets.get(.slackUserToken) != nil { kinds.append(.slack) }
        if secrets.get(.googleRefreshToken) != nil { kinds.append(.googleChat) }
        if !settings.discordWebhooks.isEmpty { kinds.append(.discord) }
        return kinds
    }

    private var onlyConfiguredDestination: DestinationKind? {
        let kinds = configuredDestinations
        return kinds.count == 1 ? kinds[0] : nil
    }

    /// Accepts a raw ts or a permalink.
    static func slackThreadTS(_ s: String) -> String {
        if let parsed = ChatLinkParser.parse(s), let ts = parsed.thread { return ts }
        return s
    }
}
