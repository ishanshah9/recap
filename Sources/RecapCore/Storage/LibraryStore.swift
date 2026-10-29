import Foundation

/// On-disk library shared by the app and the MCP server.
///
///     <root>/<id>/recording.json   metadata, transcript, edits, shares
///     <root>/<id>/raw.mov          capture as recorded
///     <root>/<id>/final.mp4        exported (trimmed, cuts applied)
///     <root>/<id>/thumbnail.jpg
///
/// Writes are atomic file replacements, so the two processes can read while the
/// other writes. Last writer wins on concurrent edits to the same recording.
public final class LibraryStore: Sendable {
    public let root: URL

    public static var defaultRoot: URL {
        if let override = ProcessInfo.processInfo.environment["RECAP_LIBRARY"] {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies")
        return movies.appendingPathComponent("Recap", isDirectory: true)
    }

    public init(root: URL = LibraryStore.defaultRoot) {
        self.root = root
    }

    public enum Error: Swift.Error, LocalizedError {
        case notFound(String)
        case noRecordings

        public var errorDescription: String? {
            switch self {
            case .notFound(let id): "No recording with id \(id)."
            case .noRecordings: "The library has no recordings yet."
            }
        }
    }

    // MARK: Paths

    public func directory(for id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }
    public func metadataURL(for id: String) -> URL { directory(for: id).appendingPathComponent("recording.json") }
    public func rawVideoURL(for id: String) -> URL { directory(for: id).appendingPathComponent("raw.mov") }
    public func exportedVideoURL(for id: String) -> URL { directory(for: id).appendingPathComponent("final.mp4") }
    public func thumbnailURL(for id: String) -> URL { directory(for: id).appendingPathComponent("thumbnail.jpg") }

    /// The file to share: the export if it exists, otherwise the raw capture.
    public func shareableVideoURL(for id: String) -> URL? {
        let fm = FileManager.default
        let exported = exportedVideoURL(for: id)
        if fm.fileExists(atPath: exported.path) { return exported }
        let raw = rawVideoURL(for: id)
        return fm.fileExists(atPath: raw.path) ? raw : nil
    }

    // MARK: CRUD

    public func create(script: String? = nil) throws -> Recording {
        var rec = Recording()
        rec.script = script
        try FileManager.default.createDirectory(at: directory(for: rec.id), withIntermediateDirectories: true)
        try save(rec)
        return rec
    }

    public func save(_ recording: Recording) throws {
        let dir = directory(for: recording.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try Self.encoder.encode(recording)
        try data.write(to: metadataURL(for: recording.id), options: .atomic)
    }

    public func load(_ id: String) throws -> Recording {
        let url = metadataURL(for: id)
        guard let data = try? Data(contentsOf: url) else { throw Error.notFound(id) }
        return try Self.decoder.decode(Recording.self, from: data)
    }

    /// Accepts an id, a unique id prefix, or "latest".
    public func resolve(_ idOrAlias: String) throws -> Recording {
        let key = idOrAlias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if key.isEmpty || key == "latest" || key == "last" {
            guard let first = try list().first else { throw Error.noRecordings }
            return first
        }
        if let exact = try? load(key) { return exact }
        let matches = try list().filter { $0.id.hasPrefix(key) }
        guard matches.count == 1 else { throw Error.notFound(idOrAlias) }
        return matches[0]
    }

    /// Mutates and saves a recording in one step.
    @discardableResult
    public func update(_ id: String, _ body: (inout Recording) throws -> Void) throws -> Recording {
        var rec = try load(id)
        try body(&rec)
        try save(rec)
        return rec
    }

    /// Newest first.
    public func list() throws -> [Recording] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return [] }
        let dirs = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        return dirs
            .compactMap { try? load($0.lastPathComponent) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    public func delete(_ id: String) throws {
        try FileManager.default.removeItem(at: directory(for: id))
    }

    public func fileSize(_ url: URL) -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
