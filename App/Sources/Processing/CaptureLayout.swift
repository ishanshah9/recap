import Foundation

/// Which audio tracks raw.mov contains, saved as capture.json beside it.
struct CaptureLayout: Codable {
    var hasSystemAudio: Bool
    var hasMicrophone: Bool

    /// Index into the asset's audio tracks.
    var microphoneTrackIndex: Int? { hasMicrophone ? (hasSystemAudio ? 1 : 0) : nil }
    var systemAudioTrackIndex: Int? { hasSystemAudio ? 0 : nil }

    static func url(in directory: URL) -> URL { directory.appendingPathComponent("capture.json") }

    static func load(from directory: URL) -> CaptureLayout {
        guard let data = try? Data(contentsOf: url(in: directory)),
              let layout = try? JSONDecoder().decode(CaptureLayout.self, from: data)
        else { return CaptureLayout(hasSystemAudio: false, hasMicrophone: true) }
        return layout
    }

    func save(to directory: URL) throws {
        try JSONEncoder().encode(self).write(to: Self.url(in: directory))
    }
}
