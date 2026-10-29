import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Raw HTTP client for the Claude Messages API (there is no official Swift SDK).
public struct ClaudeClient: Sendable {
    public static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    public static let apiVersion = "2026-10-21"
    /// Re-runs a request on Anthropic's recommended fallback model if the
    /// primary model's safety classifiers decline it.
    public static let fallbackBeta = "server-side-fallback-2026-07-01"

    let apiKey: String
    let model: String
    let transport: HTTPTransport

    public init(apiKey: String, model: String = "claude-opus-5-5", transport: HTTPTransport = URLSessionTransport()) {
        self.apiKey = apiKey
        self.model = model
        self.transport = transport
    }

    public enum ClaudeError: Error, LocalizedError {
        case refused(category: String?)
        case truncated
        case noText

        public var errorDescription: String? {
            switch self {
            case .refused(let category): "Claude declined to summarize this recording\(category.map { " (\($0))" } ?? "")."
            case .truncated: "Claude's response was cut off (max_tokens)."
            case .noText: "Claude returned no text."
            }
        }
    }

    /// Sends one user message and returns a JSON object conforming to `schema`
    /// via structured outputs.
    func structured(
        system: String, user: String, schema: [String: Any], effort: String = "medium", maxTokens: Int = 16000
    ) async throws -> [String: Any] {
        var request = URLRequest(url: Self.endpoint, method: "POST", headers: [
            "x-api-key": apiKey,
            "anthropic-version": Self.apiVersion,
            "anthropic-beta": Self.fallbackBeta,
        ])
        request.timeoutInterval = 600
        try request.setJSONBody([
            "model": model,
            "max_tokens": maxTokens,
            "fallbacks": "default",
            "system": system,
            "output_config": [
                "effort": effort,
                "format": ["type": "json_schema", "schema": schema],
            ],
            "messages": [["role": "user", "content": user]],
        ] as [String: Any])

        let response = try await transport.json(request, service: "Claude API")

        // Check stop_reason before reading content.
        switch response["stop_reason"] as? String {
        case "refusal":
            let details = response["stop_details"] as? [String: Any]
            throw ClaudeError.refused(category: details?["category"] as? String)
        case "max_tokens":
            throw ClaudeError.truncated
        default:
            break
        }
        let blocks = response["content"] as? [[String: Any]] ?? []
        let text = blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined()
        guard !text.isEmpty else { throw ClaudeError.noText }
        guard let obj = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw HTTPError.invalidResponse(service: "Claude API", detail: "structured output was not an object")
        }
        return obj
    }
}
