import AVFoundation
import CoreImage
import RecapCore

/// Builds compositions from raw.mov + an edit decision list. The editor plays
/// the same composition the exporter writes, so preview and output match.
enum VideoExporter {
    struct Built {
        let composition: AVMutableComposition
        let audioMix: AVAudioMix?
    }

    static func composition(source url: URL, edits: EditDecisionList, layout: CaptureLayout) async throws -> Built {
        let asset = AVURLAsset(url: url)
        let composition = AVMutableComposition()
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard let sourceVideo = videoTracks.first else { throw ExportError.noVideoTrack }

        let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        video?.preferredTransform = try await sourceVideo.load(.preferredTransform)
        let audioPairs = audioTracks.map { ($0, composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)) }

        var cursor = CMTime.zero
        let timescale: CMTimeScale = 600
        let assetDuration = try await asset.load(.duration)
        for segment in edits.keptSegments {
            let start = CMTime(seconds: segment.start, preferredTimescale: timescale)
            let end = CMTimeMinimum(CMTime(seconds: segment.end, preferredTimescale: timescale), assetDuration)
            guard end > start else { continue }
            let range = CMTimeRange(start: start, end: end)
            try video?.insertTimeRange(range, of: sourceVideo, at: cursor)
            for (source, target) in audioPairs {
                // An audio track may be shorter than the video (e.g. mic started late).
                let audioRange = range.intersection(try await source.load(.timeRange))
                guard !audioRange.isEmpty else { continue }
                try target?.insertTimeRange(audioRange, of: source, at: cursor + (audioRange.start - range.start))
            }
            cursor = cursor + range.duration
        }

        // Voice on top, system audio a bit lower.
        var params: [AVMutableAudioMixInputParameters] = []
        for (i, (_, track)) in audioPairs.enumerated() {
            guard let track else { continue }
            let p = AVMutableAudioMixInputParameters(track: track)
            p.setVolume(i == layout.systemAudioTrackIndex ? 0.6 : 1.0, at: .zero)
            params.append(p)
        }
        let mix = AVMutableAudioMix()
        mix.inputParameters = params
        return Built(composition: composition, audioMix: params.isEmpty ? nil : mix)
    }

    /// Exports an H.264 MP4 (plays inline in Slack, Google Chat and Discord).
    static func export(source: URL, edits: EditDecisionList, layout: CaptureLayout, to output: URL) async throws {
        let built = try await composition(source: source, edits: edits, layout: layout)
        try? FileManager.default.removeItem(at: output)
        guard let session = AVAssetExportSession(asset: built.composition, presetName: AVAssetExportPreset1920x1080) else {
            throw ExportError.sessionFailed
        }
        session.audioMix = built.audioMix
        session.shouldOptimizeForNetworkUse = true
        try await session.export(to: output, as: .mp4)
    }

    /// Writes just the microphone track as M4A, for transcription.
    static func exportMicrophoneAudio(source: URL, layout: CaptureLayout, to output: URL) async throws {
        let asset = AVURLAsset(url: source)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard let index = layout.microphoneTrackIndex ?? (audioTracks.isEmpty ? nil : 0), index < audioTracks.count else {
            throw ExportError.noMicrophone
        }
        let track = audioTracks[index]
        let composition = AVMutableComposition()
        let target = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        let range = try await track.load(.timeRange)
        // Keep the mic aligned with the video timeline (it may start slightly after 0).
        try target?.insertTimeRange(range, of: track, at: range.start)

        try? FileManager.default.removeItem(at: output)
        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else {
            throw ExportError.sessionFailed
        }
        try await session.export(to: output, as: .m4a)
    }

    static func thumbnail(source: URL, at seconds: Double, to output: URL) async throws {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: source))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        let (image, _) = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600))
        let ci = CIImage(cgImage: image)
        try CIContext().writeJPEGRepresentation(of: ci, to: output, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: [:])
    }
}

enum ExportError: Error, LocalizedError {
    case noVideoTrack
    case noMicrophone
    case sessionFailed

    var errorDescription: String? {
        switch self {
        case .noVideoTrack: "The recording has no video track."
        case .noMicrophone: "The recording has no microphone audio to transcribe."
        case .sessionFailed: "Couldn't start the video export."
        }
    }
}
