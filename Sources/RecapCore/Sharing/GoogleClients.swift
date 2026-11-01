import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Google OAuth for an installed (desktop) app using a loopback redirect and PKCE.
/// The app runs the browser half (it owns the local listener and CryptoKit for
/// the code challenge); everything here is plain HTTP so the MCP server can
/// refresh tokens too.
public struct GoogleOAuth: Sendable {
    public static let scopes = [
        "openid", "email",
        // Files this app creates, so it can upload videos and set link sharing.
        "https://www.googleapis.com/auth/drive.file",
        // Post messages as the user and upload attachments.
        "https://www.googleapis.com/auth/chat.messages.create",
        "https://www.googleapis.com/auth/chat.spaces.readonly",
    ]

    let clientID: String
    let clientSecret: String?
    let transport: HTTPTransport

    public init(clientID: String, clientSecret: String?, transport: HTTPTransport = URLSessionTransport()) {
        self.clientID = clientID
        self.clientSecret = clientSecret
        self.transport = transport
    }

    /// For an "iOS" type client (what Google uses for Mac apps; it has no
    /// secret), the custom URL scheme Google redirects to after sign-in:
    /// `1234-abc.apps.googleusercontent.com` → `com.googleusercontent.apps.1234-abc`.
    public static func appRedirectScheme(clientID: String) -> String? {
        let suffix = ".apps.googleusercontent.com"
        let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard id.hasSuffix(suffix) else { return nil }
        let prefix = id.dropLast(suffix.count)
        guard !prefix.isEmpty, !prefix.contains(".") else { return nil }
        return "com.googleusercontent.apps.\(prefix)"
    }

    public static func appRedirectURI(clientID: String) -> String? {
        appRedirectScheme(clientID: clientID).map { "\($0):/oauth2redirect/google" }
    }

    public func authorizationURL(redirectURI: String, codeChallenge: String, state: String) -> URL {
        var c = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        c.queryItems = [
            .init(name: "client_id", value: clientID),
            .init(name: "redirect_uri", value: redirectURI),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: Self.scopes.joined(separator: " ")),
            .init(name: "code_challenge", value: codeChallenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "state", value: state),
            .init(name: "access_type", value: "offline"),
            .init(name: "prompt", value: "consent"),
        ]
        return c.url!
    }

    public struct Tokens: Sendable {
        public var accessToken: String
        public var refreshToken: String?
        public var expiresAt: Date
    }

    public func exchange(code: String, redirectURI: String, codeVerifier: String) async throws -> Tokens {
        var form = [
            ("grant_type", "authorization_code"), ("code", code), ("redirect_uri", redirectURI),
            ("client_id", clientID), ("code_verifier", codeVerifier),
        ]
        if let clientSecret { form.append(("client_secret", clientSecret)) }
        return try await token(form)
    }

    public func refresh(refreshToken: String) async throws -> Tokens {
        var form = [("grant_type", "refresh_token"), ("refresh_token", refreshToken), ("client_id", clientID)]
        if let clientSecret { form.append(("client_secret", clientSecret)) }
        return try await token(form)
    }

    private func token(_ form: [(String, String)]) async throws -> Tokens {
        var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!, method: "POST")
        req.setFormBody(form)
        let r = try await transport.json(req, service: "Google OAuth")
        guard let access = r["access_token"] as? String else {
            throw HTTPError.invalidResponse(service: "Google OAuth", detail: "no access_token")
        }
        let ttl = (r["expires_in"] as? NSNumber)?.doubleValue ?? 3600
        return Tokens(accessToken: access, refreshToken: r["refresh_token"] as? String, expiresAt: Date().addingTimeInterval(ttl - 60))
    }
}

/// Caches a Google access token and refreshes it from the stored refresh token.
public actor GoogleTokenProvider {
    let secrets: SecretStore
    let transport: HTTPTransport
    private var cached: GoogleOAuth.Tokens?

    public init(secrets: SecretStore, transport: HTTPTransport = URLSessionTransport()) {
        self.secrets = secrets
        self.transport = transport
    }

    public var isSignedIn: Bool { secrets.get(.googleRefreshToken) != nil }

    public func accessToken() async throws -> String {
        if let cached, cached.expiresAt > Date() { return cached.accessToken }
        let hint = "Sign in with Google in Recap → Settings → Accounts"
        let refresh = try secrets.require(.googleRefreshToken, hint: hint)
        // Refresh with the client that signed in. The built-in client has no
        // secret; a custom Desktop client does.
        let custom = secrets.get(.googleClientID)
        let clientID = secrets.get(.googleSignedInClientID) ?? custom
        guard let clientID, !clientID.isEmpty else { throw SecretError.missing(.googleSignedInClientID, hint: hint) }
        let oauth = GoogleOAuth(
            clientID: clientID,
            clientSecret: clientID == custom ? secrets.get(.googleClientSecret) : nil,
            transport: transport
        )
        let tokens = try await oauth.refresh(refreshToken: refresh)
        cached = tokens
        return tokens.accessToken
    }
}

// MARK: - Drive

public struct DriveClient: Sendable {
    let tokens: GoogleTokenProvider
    let transport: HTTPTransport

    public init(tokens: GoogleTokenProvider, transport: HTTPTransport = URLSessionTransport()) {
        self.tokens = tokens
        self.transport = transport
    }

    public struct UploadedFile: Sendable {
        public var id: String
        public var webViewLink: String
    }

    /// Uploads with a resumable session, then applies link sharing.
    public func upload(
        _ file: URL, name: String, description: String, folderID: String?,
        access: DriveLinkAccess, domain: String?
    ) async throws -> UploadedFile {
        let token = try await tokens.accessToken()
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0

        var start = URLRequest(
            url: URL(string: "https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&fields=id,webViewLink&supportsAllDrives=true")!,
            method: "POST",
            headers: [
                "Authorization": "Bearer \(token)",
                "X-Upload-Content-Type": mimeType(for: file),
                "X-Upload-Content-Length": String(size),
            ]
        )
        var metadata: [String: Any] = ["name": name, "description": description]
        if let folderID, !folderID.isEmpty { metadata["parents"] = [folderID] }
        try start.setJSONBody(metadata)
        let (startBody, startResponse) = try await transport.send(start)
        guard (200..<300).contains(startResponse.statusCode),
              let location = startResponse.value(forHTTPHeaderField: "Location"), let sessionURL = URL(string: location)
        else {
            throw HTTPError.status(startResponse.statusCode, service: "Google Drive", body: String(decoding: startBody, as: UTF8.self))
        }

        var put = URLRequest(url: sessionURL, method: "PUT", headers: ["Content-Type": mimeType(for: file)])
        put.timeoutInterval = 3600
        let uploaded = try await transport.uploadJSON(put, file: file, service: "Google Drive")
        guard let id = uploaded["id"] as? String else {
            throw HTTPError.invalidResponse(service: "Google Drive", detail: "no file id")
        }
        try await share(fileID: id, access: access, domain: domain, token: token)
        let link = uploaded["webViewLink"] as? String ?? "https://drive.google.com/file/d/\(id)/view"
        return UploadedFile(id: id, webViewLink: link)
    }

    private func share(fileID: String, access: DriveLinkAccess, domain: String?, token: String) async throws {
        let permission: [String: Any]
        switch access {
        case .restricted: return
        case .anyone: permission = ["type": "anyone", "role": "reader"]
        case .domain:
            guard let domain, !domain.isEmpty else {
                throw HTTPError.api(service: "Google Drive", message: "Set your Workspace domain in Settings to use domain-only links.")
            }
            permission = ["type": "domain", "role": "reader", "domain": domain]
        }
        var req = URLRequest(
            url: URL(string: "https://www.googleapis.com/drive/v3/files/\(fileID)/permissions?supportsAllDrives=true")!,
            method: "POST", headers: ["Authorization": "Bearer \(token)"]
        )
        try req.setJSONBody(permission)
        _ = try await transport.json(req, service: "Google Drive permissions")
    }
}

// MARK: - Google Chat

public enum GoogleChatSetupError: Error, LocalizedError, Equatable {
    case chatAppNotConfigured
    case apiDisabled

    public static let configurationURL = "https://console.cloud.google.com/apis/api/chat.googleapis.com/hangouts-chat"

    public var errorDescription: String? {
        switch self {
        case .chatAppNotConfigured:
            """
            Google Chat needs a one-time setup in your Google Cloud project: open \(Self.configurationURL), \
            fill in App name, Avatar URL and Description, turn off "Interactive features", and click Save. \
            Then try again (it can take a minute to apply). See docs/SETUP.md → Google.
            """
        case .apiDisabled:
            "The Google Chat API is turned off in your Google Cloud project. Enable it at https://console.cloud.google.com/apis/library/chat.googleapis.com and try again."
        }
    }
}

public struct GoogleChatClient: Sendable {
    /// Turns Google's setup errors (Chat app not configured, API disabled)
    /// into instructions instead of raw JSON.
    static func explainingSetupErrors<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch HTTPError.status(let code, _, let responseBody) {
            if code == 404, responseBody.contains("Chat app not found") { throw GoogleChatSetupError.chatAppNotConfigured }
            if code == 403, responseBody.contains("SERVICE_DISABLED") || responseBody.contains("has not been used in project") {
                throw GoogleChatSetupError.apiDisabled
            }
            throw HTTPError.status(code, service: "Google Chat", body: responseBody)
        }
    }

    let tokens: GoogleTokenProvider
    let transport: HTTPTransport

    public init(tokens: GoogleTokenProvider, transport: HTTPTransport = URLSessionTransport()) {
        self.tokens = tokens
        self.transport = transport
    }

    public func listSpaces() async throws -> [ChatChannel] {
        let token = try await tokens.accessToken()
        var spaces: [ChatChannel] = []
        var pageToken: String?
        repeat {
            var c = URLComponents(string: "https://chat.googleapis.com/v1/spaces")!
            c.queryItems = [.init(name: "pageSize", value: "1000")]
            if let pageToken { c.queryItems?.append(.init(name: "pageToken", value: pageToken)) }
            let r = try await Self.explainingSetupErrors {
                try await transport.json(
                    URLRequest(url: c.url!, method: "GET", headers: ["Authorization": "Bearer \(token)"]),
                    service: "Google Chat"
                )
            }
            for s in r["spaces"] as? [[String: Any]] ?? [] {
                guard let name = s["name"] as? String else { continue }
                let display = (s["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                let kind: String
                switch s["spaceType"] as? String {
                case "SPACE": kind = "Space"
                case "GROUP_CHAT": kind = "Group chat"
                case "DIRECT_MESSAGE": kind = "Direct message"
                default: kind = (s["type"] as? String) == "DM" ? "Direct message" : "Space"
                }
                spaces.append(ChatChannel(id: name, name: display ?? "\(kind) \(name.dropFirst("spaces/".count))", isPrivate: kind != "Space", kind: kind))
            }
            pageToken = r["nextPageToken"] as? String
            if pageToken?.isEmpty == true { pageToken = nil }
        } while pageToken != nil
        // Named spaces first, then group chats and DMs, each alphabetical.
        let order = ["Space": 0, "Group chat": 1, "Direct message": 2]
        return spaces.sorted {
            let (a, b) = (order[$0.kind ?? ""] ?? 3, order[$1.kind ?? ""] ?? 3)
            return a != b ? a < b : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    /// Posts a message with an optional attachment. Replies in `thread` when
    /// given; otherwise starts a new thread (a unique thread key guarantees
    /// that, including in spaces that use in-line threading).
    public func post(space: String, thread: String?, text: String, attachment file: URL?) async throws -> PostedMessage {
        let token = try await tokens.accessToken()
        var message: [String: Any] = ["text": text]

        if let file {
            let ref = try await uploadAttachment(file, space: space, token: token)
            message["attachment"] = [["attachmentDataRef": ref]]
        }

        var c = URLComponents(string: "https://chat.googleapis.com/v1/\(space)/messages")!
        message["thread"] = thread.map { ["name": $0] } ?? ["threadKey": "recap-\(UUID().uuidString.lowercased())"]
        c.queryItems = [.init(name: "messageReplyOption", value: "REPLY_MESSAGE_FALLBACK_TO_NEW_THREAD")]
        var req = URLRequest(url: c.url!, method: "POST", headers: ["Authorization": "Bearer \(token)"])
        try req.setJSONBody(message)
        let r = try await Self.explainingSetupErrors { try await transport.json(req, service: "Google Chat") }
        let threadName = (r["thread"] as? [String: Any])?["name"] as? String
        return PostedMessage(permalink: Self.permalink(messageName: r["name"] as? String, thread: threadName), ref: threadName)
    }

    private func uploadAttachment(_ file: URL, space: String, token: String) async throws -> [String: Any] {
        let body = try MultipartFile(kind: .related)
        defer { body.remove() }
        try body.addField(name: "metadata", value: #"{"filename":"\#(file.lastPathComponent)"}"#, contentType: "application/json; charset=UTF-8")
        try body.addFile(name: "file", filename: file.lastPathComponent, contentType: mimeType(for: file), file: file)
        try body.finish()

        var req = URLRequest(
            url: URL(string: "https://chat.googleapis.com/upload/v1/\(space)/attachments:upload?uploadType=multipart")!,
            method: "POST",
            headers: ["Authorization": "Bearer \(token)", "Content-Type": body.contentType]
        )
        req.timeoutInterval = 3600
        let r = try await Self.explainingSetupErrors {
            try await transport.uploadJSON(req, file: body.url, service: "Google Chat upload")
        }
        guard let ref = r["attachmentDataRef"] as? [String: Any] else {
            throw HTTPError.invalidResponse(service: "Google Chat upload", detail: "no attachmentDataRef")
        }
        return ref
    }

    /// spaces/AAAA/messages/BBBB → https://chat.google.com/room/AAAA/<thread>
    static func permalink(messageName: String?, thread: String?) -> String? {
        let source = thread ?? messageName
        guard let parts = source?.split(separator: "/"), parts.count >= 4 else { return nil }
        return "https://chat.google.com/room/\(parts[1])/\(parts[3])"
    }
}
