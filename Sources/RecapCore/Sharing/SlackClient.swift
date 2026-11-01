import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct ChatChannel: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var isPrivate: Bool
    /// What kind of conversation this is, e.g. "Space", "Group chat", "Direct message".
    public var kind: String?

    public init(id: String, name: String, isPrivate: Bool = false, kind: String? = nil) {
        self.id = id
        self.name = name
        self.isPrivate = isPrivate
        self.kind = kind
    }
}

public struct PostedMessage: Hashable, Sendable {
    public var permalink: String?
    /// What later replies attach to: Slack message ts, Google Chat thread
    /// name, or Discord message id.
    public var ref: String?

    public init(permalink: String?, ref: String? = nil) {
        self.permalink = permalink
        self.ref = ref
    }
}

/// Slack Web API with a user token (xoxp-…), so posts appear as the user.
///
/// Required user scopes: `chat:write`, `files:write`, `channels:read`,
/// `groups:read`, `im:read`, `mpim:read`, `users:read`.
public struct SlackClient: Sendable {
    let token: String
    let transport: HTTPTransport
    let base = URL(string: "https://slack.com/api/")!

    public init(token: String, transport: HTTPTransport = URLSessionTransport()) {
        self.token = token
        self.transport = transport
    }

    // MARK: Web API plumbing

    func call(_ method: String, form: [(String, String)]) async throws -> [String: Any] {
        var req = URLRequest(url: base.appendingPathComponent(method), method: "POST", headers: [
            "Authorization": "Bearer \(token)",
        ])
        req.setFormBody(form)
        return try check(await transport.json(req, service: "Slack"), method: method)
    }

    func callJSON(_ method: String, body: [String: Any]) async throws -> [String: Any] {
        var req = URLRequest(url: base.appendingPathComponent(method), method: "POST", headers: [
            "Authorization": "Bearer \(token)",
        ])
        try req.setJSONBody(body)
        return try check(await transport.json(req, service: "Slack"), method: method)
    }

    private func check(_ response: [String: Any], method: String) throws -> [String: Any] {
        guard response["ok"] as? Bool == true else {
            let error = response["error"] as? String ?? "unknown_error"
            let needed = (response["needed"] as? String).map { " (needs scope \($0))" } ?? ""
            throw HTTPError.api(service: "Slack \(method)", message: error + needed)
        }
        return response
    }

    // MARK: Channels

    /// Channels and conversations the user is a member of.
    public func listChannels(limit: Int = 1000) async throws -> [ChatChannel] {
        var channels: [ChatChannel] = []
        var cursor: String?
        repeat {
            var form: [(String, String)] = [
                ("types", "public_channel,private_channel,mpim,im"),
                ("exclude_archived", "true"),
                ("limit", "200"),
            ]
            if let cursor { form.append(("cursor", cursor)) }
            let response = try await call("users.conversations", form: form)
            for c in response["channels"] as? [[String: Any]] ?? [] {
                guard let id = c["id"] as? String else { continue }
                let isIM = c["is_im"] as? Bool == true
                let name = (c["name"] as? String).map { isIM ? $0 : "#\($0)" } ?? (isIM ? "DM \(c["user"] as? String ?? id)" : id)
                channels.append(ChatChannel(id: id, name: name, isPrivate: c["is_private"] as? Bool == true))
            }
            let next = (response["response_metadata"] as? [String: Any])?["next_cursor"] as? String
            cursor = (next?.isEmpty ?? true) ? nil : next
        } while cursor != nil && channels.count < limit
        return channels.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Resolves "#eng", "eng" or a channel ID to a channel ID.
    public func resolveChannel(_ nameOrID: String) async throws -> ChatChannel {
        let key = nameOrID.trimmingCharacters(in: .whitespaces)
        if let first = key.first, "CGD".contains(first), key == key.uppercased(), key.count >= 9 {
            return ChatChannel(id: key, name: key)
        }
        let wanted = key.hasPrefix("#") ? key : "#\(key)"
        guard let match = try await listChannels().first(where: { $0.name.caseInsensitiveCompare(wanted) == .orderedSame }) else {
            throw HTTPError.api(service: "Slack", message: "No channel named \(wanted) that you're a member of.")
        }
        return match
    }

    // MARK: Posting

    /// Uploads a file into a channel or thread with a message, using the
    /// external upload flow (files.getUploadURLExternal → upload → files.completeUploadExternal).
    public func uploadFile(
        _ file: URL, filename: String, title: String, channel: String, threadTS: String?, message: String
    ) async throws -> PostedMessage {
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue ?? 0
        let ticket = try await call("files.getUploadURLExternal", form: [
            ("filename", filename), ("length", String(size)),
        ])
        guard let uploadURLString = ticket["upload_url"] as? String, let uploadURL = URL(string: uploadURLString),
              let fileID = ticket["file_id"] as? String else {
            throw HTTPError.invalidResponse(service: "Slack", detail: "missing upload_url")
        }

        var upload = URLRequest(url: uploadURL, method: "POST", headers: ["Content-Type": "application/octet-stream"])
        upload.timeoutInterval = 3600
        let (body, response) = try await transport.upload(upload, fromFile: file)
        guard (200..<300).contains(response.statusCode) else {
            throw HTTPError.status(response.statusCode, service: "Slack upload", body: String(decoding: body, as: UTF8.self))
        }

        var complete: [String: Any] = [
            "files": [["id": fileID, "title": title]],
            "channel_id": channel,
        ]
        if !message.isEmpty { complete["initial_comment"] = message }
        if let threadTS { complete["thread_ts"] = threadTS }
        let done = try await callJSON("files.completeUploadExternal", body: complete)
        let permalink = (done["files"] as? [[String: Any]])?.first?["permalink"] as? String
        return PostedMessage(permalink: permalink)
    }

    public func postMessage(channel: String, threadTS: String?, text: String, unfurl: Bool = true) async throws -> PostedMessage {
        var body: [String: Any] = [
            "channel": channel,
            "text": text,
            "unfurl_links": unfurl,
            "unfurl_media": unfurl,
        ]
        if let threadTS { body["thread_ts"] = threadTS }
        let response = try await callJSON("chat.postMessage", body: body)
        guard let ts = response["ts"] as? String, let channelID = response["channel"] as? String else {
            return PostedMessage(permalink: nil)
        }
        let link = try? await call("chat.getPermalink", form: [("channel", channelID), ("message_ts", ts)])
        return PostedMessage(permalink: link?["permalink"] as? String, ref: ts)
    }

    /// Who the token belongs to, for the Settings screen.
    public func whoAmI() async throws -> String {
        let response = try await call("auth.test", form: [])
        return "\(response["user"] as? String ?? "?") @ \(response["team"] as? String ?? "?")"
    }
}
