import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Minimal HTTP abstraction so API clients can be tested without the network.
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
    /// Streams the request body from a file, for large video uploads.
    func upload(_ request: URLRequest, fromFile file: URL) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionTransport: HTTPTransport {
    let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await withCheckedThrowingContinuation { cont in
            session.dataTask(with: request) { data, response, error in
                Self.resume(cont, data, response, error)
            }.resume()
        }
    }

    public func upload(_ request: URLRequest, fromFile file: URL) async throws -> (Data, HTTPURLResponse) {
        try await withCheckedThrowingContinuation { cont in
            session.uploadTask(with: request, fromFile: file) { data, response, error in
                Self.resume(cont, data, response, error)
            }.resume()
        }
    }

    private static func resume(
        _ cont: CheckedContinuation<(Data, HTTPURLResponse), Error>,
        _ data: Data?, _ response: URLResponse?, _ error: Error?
    ) {
        if let error { return cont.resume(throwing: error) }
        guard let http = response as? HTTPURLResponse else {
            return cont.resume(throwing: HTTPError.noResponse)
        }
        cont.resume(returning: (data ?? Data(), http))
    }
}

public enum HTTPError: Error, LocalizedError {
    case noResponse
    case status(Int, service: String, body: String)
    case api(service: String, message: String)
    case invalidResponse(service: String, detail: String)

    public var errorDescription: String? {
        switch self {
        case .noResponse: "No HTTP response."
        case .status(let code, let service, let body): "\(service) returned HTTP \(code): \(body.prefix(500))"
        case .api(let service, let message): "\(service) error: \(message)"
        case .invalidResponse(let service, let detail): "Unexpected response from \(service): \(detail)"
        }
    }
}

extension HTTPTransport {
    /// Sends and decodes JSON, throwing on non-2xx.
    func json(_ request: URLRequest, service: String) async throws -> [String: Any] {
        let (data, response) = try await send(request)
        return try Self.decodeJSON(data, response, service: service)
    }

    func uploadJSON(_ request: URLRequest, file: URL, service: String) async throws -> [String: Any] {
        let (data, response) = try await upload(request, fromFile: file)
        return try Self.decodeJSON(data, response, service: service)
    }

    static func decodeJSON(_ data: Data, _ response: HTTPURLResponse, service: String) throws -> [String: Any] {
        guard (200..<300).contains(response.statusCode) else {
            throw HTTPError.status(response.statusCode, service: service, body: String(decoding: data, as: UTF8.self))
        }
        if data.isEmpty { return [:] }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HTTPError.invalidResponse(service: service, detail: "expected a JSON object")
        }
        return obj
    }
}

extension URLRequest {
    init(url: URL, method: String, headers: [String: String] = [:]) {
        self.init(url: url)
        httpMethod = method
        for (k, v) in headers { setValue(v, forHTTPHeaderField: k) }
    }

    mutating func setJSONBody(_ object: Any) throws {
        httpBody = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
    }

    mutating func setFormBody(_ fields: [(String, String)]) {
        httpBody = Data(FormEncoding.encode(fields).utf8)
        setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    }
}

enum FormEncoding {
    static let allowed: CharacterSet = {
        var s = CharacterSet.alphanumerics
        s.insert(charactersIn: "-._~")
        return s
    }()

    static func escape(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    static func encode(_ fields: [(String, String)]) -> String {
        fields.map { "\(escape($0.0))=\(escape($0.1))" }.joined(separator: "&")
    }
}

/// Builds a multipart body in a temporary file so large videos are streamed
/// from disk instead of loaded into memory.
struct MultipartFile {
    let boundary = "recap-\(UUID().uuidString)"
    let url: URL
    private let handle: FileHandle

    enum Kind { case formData, related }
    let kind: Kind

    init(kind: Kind = .formData) throws {
        self.kind = kind
        url = FileManager.default.temporaryDirectory.appendingPathComponent("recap-upload-\(UUID().uuidString)")
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
    }

    var contentType: String {
        switch kind {
        case .formData: "multipart/form-data; boundary=\(boundary)"
        case .related: "multipart/related; boundary=\(boundary)"
        }
    }

    func addField(name: String, value: String, contentType: String? = nil) throws {
        var header = "--\(boundary)\r\n"
        if kind == .formData { header += "Content-Disposition: form-data; name=\"\(name)\"\r\n" }
        if let contentType { header += "Content-Type: \(contentType)\r\n" }
        header += "\r\n"
        try write(header)
        try write(value)
        try write("\r\n")
    }

    func addFile(name: String, filename: String, contentType: String, file: URL) throws {
        var header = "--\(boundary)\r\n"
        if kind == .formData {
            header += "Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\n"
        }
        header += "Content-Type: \(contentType)\r\n\r\n"
        try write(header)
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        while let chunk = try input.read(upToCount: 4 << 20), !chunk.isEmpty {
            try handle.write(contentsOf: chunk)
        }
        try write("\r\n")
    }

    func finish() throws {
        try write("--\(boundary)--\r\n")
        try handle.close()
    }

    func remove() { try? FileManager.default.removeItem(at: url) }

    private func write(_ s: String) throws { try handle.write(contentsOf: Data(s.utf8)) }
}

func mimeType(for file: URL) -> String {
    switch file.pathExtension.lowercased() {
    case "mp4", "m4v": "video/mp4"
    case "mov": "video/quicktime"
    case "jpg", "jpeg": "image/jpeg"
    case "png": "image/png"
    default: "application/octet-stream"
    }
}
