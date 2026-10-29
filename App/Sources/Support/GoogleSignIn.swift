import AppKit
import CryptoKit
import Foundation
import Network
import RecapCore
import Security

/// Google OAuth for installed apps: opens the browser, catches the redirect on
/// a loopback port, exchanges the code (PKCE) and stores the refresh token.
enum GoogleSignIn {
    enum SignInError: Error, LocalizedError {
        case missingClientID
        case denied(String)
        case stateMismatch
        case timedOut

        var errorDescription: String? {
            switch self {
            case .missingClientID: "Enter your Google OAuth client ID first."
            case .denied(let reason): "Google sign-in failed: \(reason)"
            case .stateMismatch: "Google sign-in response didn't match the request."
            case .timedOut: "Google sign-in timed out."
            }
        }
    }

    /// Returns the signed-in email when Google provides it.
    @MainActor
    static func signIn(secrets: SecretStore) async throws -> String? {
        guard let clientID = secrets.get(.googleClientID), !clientID.isEmpty else { throw SignInError.missingClientID }
        let oauth = GoogleOAuth(clientID: clientID, clientSecret: secrets.get(.googleClientSecret))

        let verifier = randomURLSafe(bytes: 48)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncoded
        let state = randomURLSafe(bytes: 16)

        let receiver = try LoopbackReceiver()
        let port = try await receiver.start()
        let redirect = "http://127.0.0.1:\(port)"
        NSWorkspace.shared.open(oauth.authorizationURL(redirectURI: redirect, codeChallenge: challenge, state: state))

        let query = try await receiver.waitForRedirect(timeout: 300)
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
