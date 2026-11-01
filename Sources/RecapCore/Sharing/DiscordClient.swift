import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Posts through a Discord channel webhook.
///
/// Discord forbids automating user accounts, so "posting as you" means a
/// webhook post with your display name and avatar. Each webhook belongs to one
/// channel; threads and forum posts in that channel are reached with `thread_id`.
public struct DiscordClient: Sendable {
    let webhookURL: URL
    let transport: HTTPTransport

    public init(webhookURL: URL, transport: HTTPTransport = URLSessionTransport()) {
        self.webhookURL = webhookURL
        self.transport = transport
    }

    public struct WebhookInfo: Sendable {
        public var channelID: String
        public var guildID: String?
        public var name: String?
    }

    public func info() async throws -> WebhookInfo {
        let r = try await transport.json(URLRequest(url: webhookURL, method: "GET"), service: "Discord")
        guard let channel = r["channel_id"] as? String else {
            throw HTTPError.invalidResponse(service: "Discord", detail: "webhook has no channel_id")
        }
        return WebhookInfo(channelID: channel, guildID: r["guild_id"] as? String, name: r["name"] as? String)
    }

    public func post(
        content: String, threadID: String?, file: URL?, username: String?, avatarURL: String?
    ) async throws -> PostedMessage {
        // Discord rejects message content over 2000 characters.
        var payload: [String: Any] = ["content": String(content.prefix(2000))]
        if let username, !username.isEmpty { payload["username"] = username }
        if let avatarURL, !avatarURL.isEmpty { payload["avatar_url"] = avatarURL }

        var c = URLComponents(url: webhookURL, resolvingAgainstBaseURL: false)!
        c.queryItems = (c.queryItems ?? []) + [.init(name: "wait", value: "true")]
        if let threadID { c.queryItems?.append(.init(name: "thread_id", value: threadID)) }

        let body = try MultipartFile()
        defer { body.remove() }
        let payloadJSON = String(decoding: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
        try body.addField(name: "payload_json", value: payloadJSON, contentType: "application/json")
        if let file {
            try body.addFile(name: "files[0]", filename: file.lastPathComponent, contentType: mimeType(for: file), file: file)
        }
        try body.finish()

        var req = URLRequest(url: c.url!, method: "POST", headers: ["Content-Type": body.contentType])
        req.timeoutInterval = 3600
        let r = try await transport.uploadJSON(req, file: body.url, service: "Discord")
        let info = try? await self.info()
        guard let id = r["id"] as? String, let channel = r["channel_id"] as? String, let guild = info?.guildID else {
            return PostedMessage(permalink: nil)
        }
        return PostedMessage(permalink: "https://discord.com/channels/\(guild)/\(channel)/\(id)", ref: id)
    }
}
