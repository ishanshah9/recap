import Foundation

public struct ShareRequest: Sendable {
    public var recordingID: String
    /// Every place to post. Each gets its own message (a new thread unless the
    /// target names one); a Drive upload, if needed, happens once.
    public var targets: [ShareTarget]
    public var method: ShareMethod
    /// Overrides for this post only; nil uses the recording's title/summary.
    public var title: String?
    public var description: String?
    public var includeChapters: Bool

    public init(
        recordingID: String, targets: [ShareTarget], method: ShareMethod = .auto,
        title: String? = nil, description: String? = nil, includeChapters: Bool = true
    ) {
        self.recordingID = recordingID
        self.targets = targets
        self.method = method
        self.title = title
        self.description = description
        self.includeChapters = includeChapters
    }

    public init(
        recordingID: String, target: ShareTarget, method: ShareMethod = .auto,
        title: String? = nil, description: String? = nil, includeChapters: Bool = true
    ) {
        self.init(
            recordingID: recordingID, targets: [target], method: method,
            title: title, description: description, includeChapters: includeChapters
        )
    }
}

public struct ShareOutcome: Sendable {
    public struct Failure: Sendable {
        public var target: ShareTarget
        public var message: String
    }

    public var records: [ShareRecord]
    public var failures: [Failure]
}

public enum ShareError: Error, LocalizedError {
    case noVideo
    case notConfigured(String)
    case noTargets
    case tooLargeForDirect(size: Int64, limit: Int64, destination: DestinationKind)

    public var errorDescription: String? {
        switch self {
        case .noVideo:
            "This recording has no video file to share yet."
        case .notConfigured(let what):
            what
        case .noTargets:
            "Choose at least one channel or space."
        case .tooLargeForDirect(let size, let limit, let destination):
            "The video is \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)), over \(destination.displayName)'s \(ByteCountFormatter.string(fromByteCount: limit, countStyle: .file)) upload limit. Share via Google Drive instead."
        }
    }
}

/// The messages that make up one shared video: the thread starts with the
/// bold title, and the video and the description are replies in it.
public struct ThreadPost: Hashable, Sendable {
    /// Top-level message that opens the thread.
    public var title: String
    /// Reply carrying the video (attachment) or the Drive link.
    public var video: String
    /// Reply with the description and chapters; nil when there's nothing to say.
    public var details: String?

    public var all: [String] { [title, video] + (details.map { [$0] } ?? []) }
}

/// Formats messages in each chat's markup.
public enum MessageFormatter {
    public static func thread(
        destination: DestinationKind, title: String, description: String,
        chapters: [Chapter], duration: Double, driveLink: String?
    ) -> ThreadPost {
        let bold: (String) -> String = { s in
            // Stray asterisks would end the bold early.
            let clean = s.replacingOccurrences(of: "*", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            switch destination {
            case .slack, .googleChat: return "*\(clean)*"
            case .discord: return "**\(clean)**"
            }
        }
        let link: (String, String) -> String = { label, url in
            switch destination {
            case .slack, .googleChat: "<\(url)|\(label)>"
            case .discord: "[\(label)](\(url))"
            }
        }

        let clock = TimeFormat.clock(duration)
        let video = driveLink.map { "▶️ \(link("Watch on Google Drive", $0)) · \(clock)" } ?? "🎬 Video · \(clock)"

        var lines: [String] = []
        let desc = description.trimmingCharacters(in: .whitespacesAndNewlines)
        if !desc.isEmpty { lines.append(desc) }
        if !chapters.isEmpty {
            if !lines.isEmpty { lines.append("") }
            lines.append(bold("Chapters"))
            lines += chapters.map { "\(TimeFormat.clock($0.start))  \($0.title)" }
        }
        return ThreadPost(title: bold(title.isEmpty ? "Recording" : title), video: video, details: lines.isEmpty ? nil : lines.joined(separator: "\n"))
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
        case posting(ShareTarget)
    }

    /// Posts to every target in the request. Failures for individual targets
    /// are collected rather than stopping the rest; if nothing was posted at
    /// all, the first error is thrown.
    @discardableResult
    public func share(_ request: ShareRequest, progress: (@Sendable (Progress) -> Void)? = nil) async throws -> ShareOutcome {
        guard !request.targets.isEmpty else { throw ShareError.noTargets }
        let recording = try library.load(request.recordingID)
        guard let video = library.shareableVideoURL(for: recording.id) else { throw ShareError.noVideo }
        let size = library.fileSize(video)

        let title = request.title ?? recording.title
        let description = request.description ?? recording.summary
        let filename = Self.filename(for: title, ext: video.pathExtension)
        let duration = recording.editedDuration > 0 ? recording.editedDuration : recording.rawDuration

        var driveLink: String?
        var records: [ShareRecord] = []
        var failures: [ShareOutcome.Failure] = []
        var firstError: Error?

        for target in request.targets {
            let destination = target.destination
            do {
                let method = Self.resolve(request.method, size: size, destination: destination, settings: settings)
                let limit = settings.directUploadLimit(for: destination)
                if method == .direct, size > limit {
                    throw ShareError.tooLargeForDirect(size: size, limit: limit, destination: destination)
                }

                if method == .drive, driveLink == nil {
                    progress?(.uploadingToDrive)
                    let drive = DriveClient(tokens: googleTokens, transport: transport)
                    driveLink = try await drive.upload(
                        video, name: filename, description: description, folderID: settings.driveFolderID,
                        access: settings.driveLinkAccess, domain: settings.driveDomain
                    ).webViewLink
                }

                progress?(.posting(target))
                let link = method == .drive ? driveLink : nil
                let messages = MessageFormatter.thread(
                    destination: destination, title: title, description: description,
                    chapters: request.includeChapters ? recording.chapters : [],
                    duration: duration, driveLink: link
                )
                let posted = try await postThread(
                    messages, title: title, filename: filename,
                    attachment: method == .direct ? video : nil, target: target
                )
                records.append(ShareRecord(
                    destination: destination, targetDescription: target.displayName,
                    permalink: posted.permalink, driveLink: link, method: method
                ))
            } catch {
                firstError = firstError ?? error
                failures.append(.init(target: target, message: error.localizedDescription))
            }
        }

        if !records.isEmpty {
            try library.update(recording.id) { $0.shares.append(contentsOf: records) }
        } else if let firstError {
            throw firstError
        }
        return ShareOutcome(records: records, failures: failures)
    }

    /// Posts the title as a new thread (or into `target.thread` when replying
    /// to an existing one), then the video and the description as replies.
    /// Returns the first message, which is what links point to.
    private func postThread(
        _ messages: ThreadPost, title: String, filename: String, attachment: URL?, target: ShareTarget
    ) async throws -> PostedMessage {
        switch target.destination {
        case .slack:
            let token = try secrets.require(.slackUserToken, hint: "Add a Slack user token in Recap → Settings → Accounts")
            let slack = SlackClient(token: token, transport: transport)
            let first = try await slack.postMessage(channel: target.channel, threadTS: target.thread, text: messages.title, unfurl: false)
            let thread = target.thread ?? first.ref
            if let attachment {
                _ = try await slack.uploadFile(
                    attachment, filename: filename, title: title,
                    channel: target.channel, threadTS: thread, message: messages.video
                )
            } else {
                _ = try await slack.postMessage(channel: target.channel, threadTS: thread, text: messages.video)
            }
            if let details = messages.details {
                _ = try await slack.postMessage(channel: target.channel, threadTS: thread, text: details, unfurl: false)
            }
            return first

        case .googleChat:
            let chat = GoogleChatClient(tokens: googleTokens, transport: transport)
            let first = try await chat.post(space: target.channel, thread: target.thread, text: messages.title, attachment: nil)
            let thread = target.thread ?? first.ref
            _ = try await chat.post(space: target.channel, thread: thread, text: messages.video, attachment: attachment)
            if let details = messages.details {
                _ = try await chat.post(space: target.channel, thread: thread, text: details, attachment: nil)
            }
            return first

        case .discord:
            // Webhooks can't open threads in ordinary text channels, so outside
            // a thread the three messages are posted one after another.
            let raw = try secrets.require(
                .discordWebhook(name: target.channel),
                hint: "Add a webhook named \"\(target.channel)\" in Recap → Settings → Accounts"
            )
            guard let url = URL(string: raw) else { throw ShareError.notConfigured("Discord webhook \"\(target.channel)\" is not a valid URL.") }
            let discord = DiscordClient(webhookURL: url, transport: transport)
            var threadID = target.thread
            // A pasted link to the webhook's own channel means "post in the channel".
            if let t = threadID, let info = try? await discord.info(), info.channelID == t { threadID = nil }
            let post = { (text: String, file: URL?) in
                try await discord.post(
                    content: text, threadID: threadID, file: file,
                    username: self.settings.discordDisplayName, avatarURL: self.settings.discordAvatarURL
                )
            }
            let first = try await post(messages.title, nil)
            _ = try await post(messages.video, attachment)
            if let details = messages.details { _ = try await post(details, nil) }
            return first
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

    /// Resolves several channel names at once (listing spaces only once).
    /// A thread can only be given together with a single channel.
    public func resolveTargets(destination: DestinationKind?, channels: [String], thread: String?) async throws -> [ShareTarget] {
        let names = channels.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if names.count > 1, thread != nil {
            throw ShareError.notConfigured("A thread link can only be used with one channel. Leave it out to start a new thread in each.")
        }
        guard !names.isEmpty else { return [try await resolveTarget(destination: destination, channel: nil, thread: thread)] }
        var cache: [DestinationKind: [ChatChannel]] = [:]
        var targets: [ShareTarget] = []
        for name in names {
            let target = try await resolveTarget(destination: destination, channel: name, thread: thread, cache: &cache)
            if !targets.contains(target) { targets.append(target) }
        }
        return targets
    }

    public func resolveTarget(destination: DestinationKind?, channel: String?, thread: String?) async throws -> ShareTarget {
        var cache: [DestinationKind: [ChatChannel]] = [:]
        return try await resolveTarget(destination: destination, channel: channel, thread: thread, cache: &cache)
    }

    /// Picks the channel a name refers to: exact name, then pinned channels,
    /// then a unique partial match. Ambiguous names list the candidates.
    public static func match(_ query: String, in channels: [ChatChannel], pinned: [PinnedChannel] = [], label: String) throws -> ChatChannel {
        let q = query.trimmingCharacters(in: .whitespaces)
        if let exact = channels.first(where: { $0.id == q || $0.name.caseInsensitiveCompare(q) == .orderedSame }) { return exact }
        let pinnedIDs = Set(pinned.map(\.id))
        let partial = channels.filter { $0.name.localizedCaseInsensitiveContains(q) }
        let pinnedPartial = partial.filter { pinnedIDs.contains($0.id) }
        if pinnedPartial.count == 1 { return pinnedPartial[0] }
        if partial.count == 1 { return partial[0] }
        if partial.isEmpty { throw ShareError.notConfigured("No \(label) matching \"\(q)\".") }
        let names = partial.prefix(10).map { "\"\($0.name)\"" }.joined(separator: ", ")
        throw ShareError.notConfigured("\"\(q)\" matches several \(label)s: \(names)\(partial.count > 10 ? ", …" : ""). Use the full name.")
    }

    /// Builds a target from user input: a pasted thread/channel link, or a
    /// channel name/ID plus optional thread link.
    func resolveTarget(
        destination: DestinationKind?, channel: String?, thread: String?, cache: inout [DestinationKind: [ChatChannel]]
    ) async throws -> ShareTarget {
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
            let slack = SlackClient(token: token, transport: transport)
            let resolved: ChatChannel
            if let first = channel.first, "CGD".contains(first), channel == channel.uppercased(), channel.count >= 9 {
                resolved = ChatChannel(id: channel, name: settings.pins(for: .slack).first { $0.id == channel }?.name ?? channel)
            } else {
                if cache[.slack] == nil { cache[.slack] = try await slack.listChannels() }
                let wanted = channel.hasPrefix("#") ? channel : "#\(channel)"
                let all = cache[.slack] ?? []
                resolved = try (all.first { $0.name.caseInsensitiveCompare(wanted) == .orderedSame })
                    ?? Self.match(channel.hasPrefix("#") ? String(channel.dropFirst()) : channel, in: all, pinned: settings.pins(for: .slack), label: "Slack channel")
            }
            return ShareTarget(destination: .slack, channel: resolved.id, channelName: resolved.name, thread: thread.map(Self.slackThreadTS))

        case .googleChat:
            if let link = parsedChannel ?? parsedThread, link.destination == .googleChat {
                return ShareTarget(destination: .googleChat, channel: link.channel, thread: parsedThread?.thread ?? link.thread)
            }
            guard let channel, !channel.isEmpty else { throw ShareError.notConfigured("Which Google Chat space?") }
            let pins = settings.pins(for: .googleChat)
            if channel.hasPrefix("spaces/") {
                let name = pins.first { $0.id == channel }?.name
                return ShareTarget(destination: .googleChat, channel: channel, channelName: name, thread: thread)
            }
            if cache[.googleChat] == nil {
                cache[.googleChat] = try await GoogleChatClient(tokens: googleTokens, transport: transport).listSpaces()
            }
            let space = try Self.match(channel, in: cache[.googleChat] ?? [], pinned: pins, label: "Google Chat space")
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
