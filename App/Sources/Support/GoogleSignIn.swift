import AppKit
import AuthenticationServices
import CryptoKit
import Foundation
import Network
import RecapCore
import Security

/// Google sign-in. Two ways, tried in this order:
///
/// 1. **Your own Desktop client** typed into Settings → Advanced (client ID
///    *and* secret): browser + loopback redirect, as before.
/// 2. **The built-in client** (default): an "iOS" type OAuth client whose ID
///    is compiled into the app (`GOOGLE_OAUTH_CLIENT_ID` in
///    Config/Google.xcconfig). It has no secret; sign-in runs in the system's
///    secure web sheet and returns via the client's custom URL scheme.
///
/// Both use PKCE and store the refresh token in the Keychain.
enum GoogleSignIn {
    enum SignInError: Error, LocalizedError {
        case missingClientID
        case denied(String)
        case stateMismatch
        case timedOut
        case cancelled

        var errorDescription: String? {
            switch self {
            case .missingClientID: "This build of Recap has no Google client ID. Add one in Config/Google.xcconfig (see docs/GOOGLE_SETUP.md), or enter your own under Advanced."
            case .denied(let reason): "Google sign-in failed: \(reason)"
            case .stateMismatch: "Google sign-in response didn't match the request."
            case .timedOut: "Google sign-in timed out."
            case .cancelled: "Sign-in cancelled."
            }
        }
    }

    /// Client ID compiled into this build, if any.
    static var builtInClientID: String? {
        guard let id = Bundle.main.object(forInfoDictionaryKey: "RecapGoogleClientID") as? String else { return nil }
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        return GoogleOAuth.appRedirectScheme(clientID: trimmed) == nil ? nil : trimmed
    }

    /// True when the user has entered their own Desktop client.
    static func usesCustomClient(_ secrets: SecretStore) -> Bool {
        !(secrets.get(.googleClientSecret) ?? "").isEmpty && !(secrets.get(.googleClientID) ?? "").isEmpty
    }

    /// Returns the signed-in email when Google provides it.
    @MainActor
    static func signIn(secrets: SecretStore) async throws -> String? {
        let verifier = randomURLSafe(bytes: 48)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncoded
        let state = randomURLSafe(bytes: 16)

        let oauth: GoogleOAuth
        let redirect: String
        let query: [String: String]

        if usesCustomClient(secrets), let clientID = secrets.get(.googleClientID) {
            oauth = GoogleOAuth(clientID: clientID, clientSecret: secrets.get(.googleClientSecret))
            let receiver = try LoopbackReceiver()
            let port = try await receiver.start()
            redirect = "http://127.0.0.1:\(port)"
            NSWorkspace.shared.open(oauth.authorizationURL(redirectURI: redirect, codeChallenge: challenge, state: state))
            query = try await receiver.waitForRedirect(timeout: 300)
            try secrets.set(clientID, for: .googleSignedInClientID)
        } else {
            guard let clientID = builtInClientID,
                  let scheme = GoogleOAuth.appRedirectScheme(clientID: clientID),
                  let appRedirect = GoogleOAuth.appRedirectURI(clientID: clientID)
            else { throw SignInError.missingClientID }
            oauth = GoogleOAuth(clientID: clientID, clientSecret: nil)
            redirect = appRedirect
            let callback = try await WebAuthSession.run(
                url: oauth.authorizationURL(redirectURI: redirect, codeChallenge: challenge, state: state),
                scheme: scheme
            )
            let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
            query = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
            // Token refreshes (here and in the MCP server) must use the same client.
            try secrets.set(clientID, for: .googleSignedInClientID)
        }

        if let error = query["error"] { throw SignInError.denied(error) }
        guard query["state"] == state else { throw SignInError.stateMismatch }
        guard let code = query["code"] else { throw SignInError.denied("no authorization code") }

        let tokens = try await oauth.exchange(code: code, redirectURI: redirect, codeVerifier: verifier)
        guard let refresh = tokens.refreshToken else { throw SignInError.denied("Google didn't return a refresh token") }
        try secrets.set(refresh, for: .googleRefreshToken)
        return try? await fetchEmail(accessToken: tokens.accessToken)
    }

    private static func fetchEmail(accessToken: String) async throws -> String? {
        var req = URLRequest(url: URL(string: "https://openidconnect.googleapis.com/v1/userinfo")!)
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, _) = try await URLSession.shared.data(for: req)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["email"] as? String
    }

    private static func randomURLSafe(bytes: Int) -> String {
        var data = Data(count: bytes)
        _ = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
        return data.base64URLEncoded
    }
}

/// Runs Google's sign-in page in the system web-auth sheet and returns the
/// redirect URL (custom scheme), so no browser tab or local server is needed.
@MainActor
final class WebAuthSession: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    static func run(url: URL, scheme: String) async throws -> URL {
        let runner = WebAuthSession()
        return try await runner.start(url: url, scheme: scheme)
    }

    private func start(url: URL, scheme: String) async throws -> URL {
        try await withCheckedThrowingContinuation { cont in
            let session = ASWebAuthenticationSession(url: url, callback: .customScheme(scheme)) { callback, error in
                if let callback { return cont.resume(returning: callback) }
                if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                    return cont.resume(throwing: GoogleSignIn.SignInError.cancelled)
                }
                cont.resume(throwing: error ?? GoogleSignIn.SignInError.denied("no response"))
            }
            session.presentationContextProvider = self
            // Share cookies with the user's browser so an existing Google
            // session can be reused.
            session.prefersEphemeralWebBrowserSession = false
            self.session = session
            if !session.start() {
                cont.resume(throwing: GoogleSignIn.SignInError.denied("couldn't open the sign-in window"))
            }
        }
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated { NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible } ?? NSWindow() }
    }
}

/// One-shot HTTP listener on 127.0.0.1 for the OAuth redirect.
final class LoopbackReceiver: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "app.recap.oauth")
    private var continuation: CheckedContinuation<[String: String], Error>?

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { cont in
            let resumed = Flag()
            listener.stateUpdateHandler = { [listener] state in
                guard !resumed.value else { return }
                switch state {
                case .ready:
                    resumed.value = true
                    cont.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    resumed.value = true
                    cont.resume(throwing: error)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.handle(connection) }
            listener.start(queue: queue)
        }
    }

    func waitForRedirect(timeout: TimeInterval) async throws -> [String: String] {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                self.continuation = cont
                self.queue.asyncAfter(deadline: .now() + timeout) {
                    self.finish(.failure(GoogleSignIn.SignInError.timedOut))
                }
            }
        }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            guard let self, let data, let request = String(data: data, encoding: .utf8) else { return }
            // "GET /?code=…&state=… HTTP/1.1"
            let target = request.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            let items = URLComponents(string: "http://localhost\(target)")?.queryItems ?? []
            let query = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
            guard !query.isEmpty else {
                connection.cancel()  // favicon etc.
                return
            }
            let body = "<html><body style=\"font-family:-apple-system;padding:40px\"><h2>You're signed in to Recap.</h2><p>You can close this tab.</p></body></html>"
            let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            self.finish(.success(query))
        }
    }

    private func finish(_ result: Result<[String: String], Error>) {
        guard let continuation else { return }
        self.continuation = nil
        listener.cancel()
        continuation.resume(with: result)
    }
}

/// Mutable flag for Network's @Sendable callbacks, which all run on one queue.
private final class Flag: @unchecked Sendable {
    var value = false
}

extension Data {
    var base64URLEncoded: String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
