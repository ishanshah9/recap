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

    /// The small MP4 shared to chat (plays inline in Slack, Google Chat and Discord).
    static func export(source: URL, edits: EditDecisionList, layout: CaptureLayout, to output: URL) async throws {
        _ = try await export(source: source, edits: edits, layout: layout, to: output, progress: nil, spec: { size in
            OutputSpec.make(for: .chat, quality: .standard, sourceSize: size)
        })
    }

    /// Recordings are written in pieces this long. If Recap quits, the Mac
    /// loses power or the disk fills up, everything up to the last piece
    /// still plays.
    static let fragmentInterval = CMTime(value: 5, timescale: 1)

    /// Seconds of video in a file, or nil if it can't be played.
    static func playableDuration(of url: URL) async -> Double? {
        guard let track = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video).first,
              let range = try? await track.load(.timeRange), range.duration.seconds > 0.5 else { return nil }
        return range.end.seconds
    }

    /// Size of the recorded picture, after any rotation.
    static func videoSize(of url: URL) async throws -> CGSize {
        guard let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first else { throw ExportError.noVideoTrack }
        let natural = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let r = CGRect(origin: .zero, size: natural).applying(transform)
        return CGSize(width: abs(r.width), height: abs(r.height))
    }

    /// Re-encodes the edited recording as H.264/AAC MP4 with the bitrate and
    /// size `makeSpec` picks for the source size. Scales to fit (never
    /// squashing a vertical video) and puts the index at the front so
    /// uploads can start playing before they finish.
    @discardableResult
    static func export(
        source: URL, edits: EditDecisionList, layout: CaptureLayout, to output: URL,
        progress: (@Sendable (Double) -> Void)? = nil,
        spec makeSpec: (CGSize) -> OutputSpec
    ) async throws -> OutputSpec {
        let built = try await composition(source: source, edits: edits, layout: layout)
        let comp = built.composition
        guard let videoTrack = try await comp.loadTracks(withMediaType: .video).first else { throw ExportError.noVideoTrack }
        let natural = try await videoTrack.load(.naturalSize)
        let transform = try await videoTrack.load(.preferredTransform)
        let oriented = CGRect(origin: .zero, size: natural).applying(transform)
        let sourceSize = CGSize(width: abs(oriented.width), height: abs(oriented.height))
        let spec = makeSpec(sourceSize)
        let duration = try await comp.load(.duration)

        let videoComposition = try await Self.videoComposition(for: comp, spec: spec, sourceSize: sourceSize)

        let reader = try AVAssetReader(asset: comp)
        let videoOut = AVAssetReaderVideoCompositionOutput(videoTracks: [videoTrack], videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        videoOut.videoComposition = videoComposition
        videoOut.alwaysCopiesSampleData = false
        reader.add(videoOut)

        var audioOut: AVAssetReaderAudioMixOutput?
        let audioTracks = try await comp.loadTracks(withMediaType: .audio)
        if !audioTracks.isEmpty {
            let out = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            out.audioMix = built.audioMix
            if reader.canAdd(out) {
                reader.add(out)
                audioOut = out
            }
        }

        try? FileManager.default.removeItem(at: output)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: spec.width,
            AVVideoHeightKey: spec.height,
            AVVideoColorPropertiesKey: VideoColor.rec709,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: spec.videoBitrate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoH264EntropyModeKey: AVVideoH264EntropyModeCABAC,
                AVVideoMaxKeyFrameIntervalKey: spec.frameRate * 2,
                AVVideoExpectedSourceFrameRateKey: spec.frameRate,
            ] as [String: Any],
        ])
        writer.add(videoIn)
        var audioIn: AVAssetWriterInput?
        if audioOut != nil {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: spec.audioBitrate,
            ])
            writer.add(input)
            audioIn = input
        }

        guard reader.startReading() else { throw reader.error ?? ExportError.sessionFailed }
        guard writer.startWriting() else { throw writer.error ?? ExportError.sessionFailed }
        writer.startSession(atSourceTime: .zero)

        let total = max(duration.seconds, 0.001)
        async let videoDone: Void = pump(videoOut, into: videoIn, label: "video") { buffer in
            progress?(min(1, buffer.presentationTimeStamp.seconds / total))
        }
        if let audioOut, let audioIn {
            await pump(audioOut, into: audioIn, label: "audio", onSample: nil)
        }
        await videoDone

        if reader.status == .failed {
            writer.cancelWriting()
            throw reader.error ?? ExportError.sessionFailed
        }
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? ExportError.sessionFailed }
        progress?(1)
        return spec
    }

    /// Resizes every frame with the high-quality resampler, in standard HD
    /// video colors. Screen text and faces stay visibly crisper than with
    /// AVFoundation's built-in scaling.
    private static func videoComposition(for asset: AVAsset, spec: OutputSpec, sourceSize: CGSize) async throws -> AVVideoComposition {
        let size = spec.size
        let scale = Double(size.height / sourceSize.height)
        // Enlarging softens a little; put that back. Shrinking doesn't.
        let sharpen = scale > 1.01 ? 0.15 : 0
        let composition = try await AVMutableVideoComposition.videoComposition(with: asset) { request in
            // Frames arrive upright, at the recording's size.
            let source = request.sourceImage
            let picture = ImageTools.resample(source, crop: source.extent, to: size)
            request.finish(with: ImageTools.sharpened(picture, amount: sharpen, radius: 1.1 * max(1, scale)), context: nil)
        }
        composition.renderSize = size
        composition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(spec.frameRate))
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        return composition
    }

    /// Copies samples from a reader output to a writer input as fast as the
    /// writer accepts them.
    private static func pump(
        _ output: AVAssetReaderOutput, into input: AVAssetWriterInput, label: String,
        onSample: ((CMSampleBuffer) -> Void)?
    ) async {
        final class State: @unchecked Sendable { var done = false }
        let state = State()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            input.requestMediaDataWhenReady(on: DispatchQueue(label: "app.recap.export.\(label)")) {
                while input.isReadyForMoreMediaData, !state.done {
                    if let buffer = output.copyNextSampleBuffer(), input.append(buffer) {
                        onSample?(buffer)
                    } else {
                        state.done = true
                        input.markAsFinished()
                        cont.resume()
                    }
                }
            }
        }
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
