import Foundation
#if canImport(Security)
import Security
#endif

public enum SecretKey: Hashable, Sendable {
    case anthropicAPIKey
    /// Slack user token (xoxp-…) so posts appear as you.
    case slackUserToken
    case googleClientID
    case googleClientSecret
    /// Long-lived refresh token from the Google sign-in in Settings.
    case googleRefreshToken
    /// The client the refresh token belongs to (built-in or custom).
    case googleSignedInClientID
    case discordWebhook(name: String)

    public var account: String {
        switch self {
        case .anthropicAPIKey: "anthropic-api-key"
        case .slackUserToken: "slack-user-token"
        case .googleClientID: "google-client-id"
        case .googleClientSecret: "google-client-secret"
        case .googleRefreshToken: "google-refresh-token"
        case .googleSignedInClientID: "google-signed-in-client-id"
        case .discordWebhook(let name): "discord-webhook:\(name)"
        }
    }

    /// Environment variable fallback, mainly for CI and running the MCP server
    /// outside the app (RECAP_ANTHROPIC_API_KEY, RECAP_SLACK_USER_TOKEN, …).
    public var environmentName: String {
        switch self {
        case .discordWebhook(let name):
            let slug = name.uppercased().map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined()
            return "RECAP_DISCORD_WEBHOOK_\(slug)"
        default:
            return "RECAP_" + account.uppercased().replacingOccurrences(of: "-", with: "_")
        }
    }
}

public protocol SecretStore: Sendable {
    func get(_ key: SecretKey) -> String?
    func set(_ value: String?, for key: SecretKey) throws
}

public extension SecretStore {
    func require(_ key: SecretKey, hint: String) throws -> String {
        guard let v = get(key), !v.isEmpty else { throw SecretError.missing(key, hint: hint) }
        return v
    }
}

public enum SecretError: Error, LocalizedError {
    case missing(SecretKey, hint: String)
    case keychain(Int32)
    case readOnly

    public var errorDescription: String? {
        switch self {
        case .missing(let key, let hint):
            "Missing \(key.account). \(hint) (or set \(key.environmentName))."
        case .keychain(let status):
            "Keychain error \(status)."
        case .readOnly:
            "This secret store is read-only."
        }
    }
}

/// Reads RECAP_* environment variables.
public struct EnvironmentSecretStore: SecretStore {
    let environment: [String: String]

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.environment = environment
    }

    public func get(_ key: SecretKey) -> String? { environment[key.environmentName] }
    public func set(_ value: String?, for key: SecretKey) throws { throw SecretError.readOnly }
}

/// In-memory store for tests and previews.
public final class MemorySecretStore: SecretStore, @unchecked Sendable {
    private var values: [String: String]
    private let lock = NSLock()

    public init(_ values: [SecretKey: String] = [:]) {
        self.values = Dictionary(uniqueKeysWithValues: values.map { ($0.key.account, $0.value) })
    }

    public func get(_ key: SecretKey) -> String? { lock.withLock { values[key.account] } }
    public func set(_ value: String?, for key: SecretKey) throws { lock.withLock { values[key.account] = value } }
}

/// Environment first (explicit override), then the persistent store.
public struct LayeredSecretStore: SecretStore {
    let override: SecretStore
    let base: SecretStore

    public init(override: SecretStore, base: SecretStore) {
        self.override = override
        self.base = base
    }

    public func get(_ key: SecretKey) -> String? { override.get(key) ?? base.get(key) }
    public func set(_ value: String?, for key: SecretKey) throws { try base.set(value, for: key) }
}

#if canImport(Security)
/// macOS Keychain, generic password items under one service name.
///
/// The app and the bundled `recap-mcp` helper are signed with the same team
/// and share `accessGroup`, so the helper can read tokens without prompts.
/// An unsigned dev build of the helper falls back to a one-time Keychain
/// "Allow" prompt.
public struct KeychainSecretStore: SecretStore {
    public static let service = "app.recap.Recap"
    let accessGroup: String?

    public init(accessGroup: String? = nil) {
        self.accessGroup = accessGroup
    }

    private func query(_ key: SecretKey) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: key.account,
        ]
        if let accessGroup { q[kSecAttrAccessGroup as String] = accessGroup }
        return q
    }

    public func get(_ key: SecretKey) -> String? {
        var q = query(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func set(_ value: String?, for key: SecretKey) throws {
        let q = query(key)
        guard let value, !value.isEmpty else {
            let status = SecItemDelete(q as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw SecretError.keychain(status) }
            return
        }
        let data = Data(value.utf8)
        var status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = q
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw SecretError.keychain(status) }
    }
}
#endif

public enum Secrets {
    /// The store both the app and the MCP server use by default.
    public static func standard() -> SecretStore {
        #if canImport(Security)
        LayeredSecretStore(override: EnvironmentSecretStore(), base: KeychainSecretStore())
        #else
        EnvironmentSecretStore()
        #endif
    }
}
