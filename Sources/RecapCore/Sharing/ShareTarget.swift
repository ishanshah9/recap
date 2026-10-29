import Foundation

/// Where to post: a channel/space, optionally a thread within it.
public struct ShareTarget: Codable, Hashable, Sendable {
    public var destination: DestinationKind
    /// Slack channel ID (C…, G…, D…), Google Chat space ("spaces/AAAA"),
    /// or the name of a configured Discord webhook.
    public var channel: String
    /// Display name, e.g. "#eng".
    public var channelName: String?
    /// Slack parent message ts ("1700000000.123456"), Google Chat thread
    /// ("spaces/AAAA/threads/BBBB"), or Discord thread channel ID.
    public var thread: String?

    public init(destination: DestinationKind, channel: String, channelName: String? = nil, thread: String? = nil) {
        self.destination = destination
        self.channel = channel
        self.channelName = channelName
        self.thread = thread
    }

    public var displayName: String {
        let base = channelName ?? channel
        return thread == nil ? "\(destination.displayName) \(base)" : "\(destination.displayName) \(base) (thread)"
    }
}

/// What a pasted chat link points at.
public struct ParsedChatLink: Hashable, Sendable {
    public var destination: DestinationKind
    /// Slack channel ID, Google Chat space, or Discord channel ID.
    public var channel: String
    public var thread: String?
    /// Discord only.
    public var guildID: String?
}

public enum ChatLinkParser {
    /// Parses message/thread/channel links copied from Slack, Google Chat or Discord.
    ///
    /// - Slack: `https://acme.slack.com/archives/C0123/p1700000000123456`
    ///   (a reply link carries `?thread_ts=…` pointing at the parent).
    /// - Google Chat: `https://chat.google.com/room/AAAA/BBBB`,
    ///   `https://mail.google.com/chat/u/0/#chat/space/AAAA/BBBB`, or `spaces/AAAA/threads/BBBB`.
    /// - Discord: `https://discord.com/channels/<guild>/<channel or thread>[/<message>]`.
    public static func parse(_ raw: String) -> ParsedChatLink? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        if text.hasPrefix("spaces/") {
            let parts = text.split(separator: "/").map(String.init)
            guard parts.count >= 2 else { return nil }
            let space = "spaces/\(parts[1])"
            let thread = parts.count >= 4 && parts[2] == "threads" ? "\(space)/threads/\(parts[3])" : nil
            return ParsedChatLink(destination: .googleChat, channel: space, thread: thread)
        }

        guard let url = URL(string: text), let host = url.host?.lowercased() else { return nil }
        let path = url.pathComponents.filter { $0 != "/" }

        if host.hasSuffix("slack.com"), let i = path.firstIndex(of: "archives"), i + 1 < path.count {
            let channel = path[i + 1]
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if let parent = query.first(where: { $0.name == "thread_ts" })?.value {
                return ParsedChatLink(destination: .slack, channel: channel, thread: parent)
            }
            let thread = i + 2 < path.count ? slackTS(fromPermalinkSegment: path[i + 2]) : nil
            return ParsedChatLink(destination: .slack, channel: channel, thread: thread)
        }

        if host == "chat.google.com", path.first == "room" || path.first == "dm", path.count >= 2 {
            let space = "spaces/\(path[1])"
            let thread = path.count >= 3 ? "\(space)/threads/\(path[2])" : nil
            return ParsedChatLink(destination: .googleChat, channel: space, thread: thread)
        }

        if host == "mail.google.com", let fragment = url.fragment {
            // "chat/space/AAAA/BBBB"
            let parts = fragment.split(separator: "/").map(String.init)
            if let i = parts.firstIndex(where: { $0 == "space" || $0 == "dm" }), i + 1 < parts.count {
                let space = "spaces/\(parts[i + 1])"
                let thread = i + 2 < parts.count ? "\(space)/threads/\(parts[i + 2])" : nil
                return ParsedChatLink(destination: .googleChat, channel: space, thread: thread)
            }
        }

        if host == "discord.com" || host.hasSuffix(".discord.com") || host == "discordapp.com",
           path.first == "channels", path.count >= 3 {
            // A thread is itself a channel; whether path[2] is a thread or the
            // webhook's own channel is resolved against the webhook at post time.
            return ParsedChatLink(destination: .discord, channel: path[2], thread: path[2], guildID: path[1])
        }

        return nil
    }

    /// "p1700000000123456" → "1700000000.123456"
    static func slackTS(fromPermalinkSegment s: String) -> String? {
        guard s.hasPrefix("p") else { return nil }
        let digits = s.dropFirst()
        guard digits.count > 6, digits.allSatisfy(\.isNumber) else { return nil }
        let split = digits.index(digits.endIndex, offsetBy: -6)
        return "\(digits[..<split]).\(digits[split...])"
    }
}
