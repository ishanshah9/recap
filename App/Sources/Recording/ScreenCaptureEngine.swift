import AVFoundation
import CoreMedia
import ScreenCaptureKit

/// Captures one display plus system audio and microphone with ScreenCaptureKit
/// and writes them to a .mov with AVAssetWriter.
///
/// Track layout: video, then system audio (if enabled), then microphone. The
/// layout is saved next to the recording (`CaptureLayout`) so the transcriber
/// knows which audio track is the speaker.
final class ScreenCaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    struct Configuration {
        var display: SCDisplay
        /// Our own app, so the teleprompter and controls never show up in the video…
        var excludedApp: SCRunningApplication?
        /// …except these windows (the camera bubble).
        var exceptWindows: [SCWindow]
        var microphoneID: String?
        var captureSystemAudio: Bool
        var framesPerSecond: Int = 30
        /// Part of the display to record (display points, top-left origin);
        /// nil records the whole display.
        var sourceRect: CGRect?
    }

    /// Called on the capture queue with every microphone buffer, for live speech recognition.
    var onMicrophoneBuffer: (@Sendable (CMSampleBuffer) -> Void)?
    /// Called on the main queue if capture stops on its own (display unplugged, permission revoked).
    var onStopWithError: ((Error) -> Void)?

    private let queue = DispatchQueue(label: "app.recap.capture", qos: .userInitiated)
    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var systemAudioInput: AVAssetWriterInput?
    private var micInput: AVAssetWriterInput?

    // Mutated only on `queue`.
    private var sessionStarted = false
    private var paused = false
    private var resumePending = false
    private var timeOffset = CMTime.zero
    /// Latest timestamp written to any track (after pause adjustment).
    private var lastPTS = CMTime.invalid
    private var lastPTSByInput: [ObjectIdentifier: CMTime] = [:]
    private var firstPTS = CMTime.invalid

    private(set) var layout = CaptureLayout(hasSystemAudio: false, hasMicrophone: false)

    func start(_ config: Configuration, to url: URL) async throws {
        let filter: SCContentFilter
        if let app = config.excludedApp {
            filter = SCContentFilter(display: config.display, excludingApplications: [app], exceptingWindows: config.exceptWindows)
        } else {
            filter = SCContentFilter(display: config.display, excludingWindows: [])
        }

        // Capture at the display's native pixel size, capped at 4K width.
        let scale = Double(filter.pointPixelScale)
        let displayBounds = CGRect(x: 0, y: 0, width: config.display.width, height: config.display.height)
        let area = config.sourceRect.map { $0.intersection(displayBounds) }.flatMap { $0.isEmpty ? nil : $0 }
        var width = Int(Double(area?.width ?? CGFloat(config.display.width)) * scale)
        var height = Int(Double(area?.height ?? CGFloat(config.display.height)) * scale)
        if width > 3840 {
            height = height * 3840 / width
            width = 3840
        }
        width -= width % 2
        height -= height % 2

        let sc = SCStreamConfiguration()
        if let area { sc.sourceRect = area }
        sc.width = width
        sc.height = height
        sc.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(config.framesPerSecond))
        sc.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        sc.colorSpaceName = CGColorSpace.sRGB
        sc.showsCursor = true
        sc.queueDepth = 6
        sc.capturesAudio = config.captureSystemAudio
        sc.excludesCurrentProcessAudio = true
        sc.sampleRate = 48_000
        sc.channelCount = 2
        sc.captureMicrophone = config.microphoneID != nil
        if let mic = config.microphoneID { sc.microphoneCaptureDeviceID = mic }

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                // Screen content compresses well; ~0.08 bits/pixel/frame keeps text crisp.
                AVVideoAverageBitRateKey: max(4_000_000, Int(Double(width * height * config.framesPerSecond) * 0.08)),
                AVVideoExpectedSourceFrameRateKey: config.framesPerSecond,
                AVVideoMaxKeyFrameIntervalKey: config.framesPerSecond * 2,
            ] as [String: Any],
        ])
        video.expectsMediaDataInRealTime = true
        writer.add(video)
        videoInput = video

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 160_000,
        ]
        if config.captureSystemAudio {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            writer.add(input)
            systemAudioInput = input
        }
        if config.microphoneID != nil {
            var micSettings = audioSettings
            micSettings[AVNumberOfChannelsKey] = 1
            micSettings[AVEncoderBitRateKey] = 96_000
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: micSettings)
            input.expectsMediaDataInRealTime = true
            writer.add(input)
            micInput = input
        }
        layout = CaptureLayout(hasSystemAudio: config.captureSystemAudio, hasMicrophone: config.microphoneID != nil)
        self.writer = writer

        let stream = SCStream(filter: filter, configuration: sc, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if config.captureSystemAudio { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue) }
        if config.microphoneID != nil { try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue) }
        self.stream = stream

        guard writer.startWriting() else { throw writer.error ?? CaptureError.writerFailed }
        try await stream.startCapture()
    }

    func pause() { queue.async { self.paused = true } }

    func resume() {
        queue.async {
            guard self.paused else { return }
            self.paused = false
            self.resumePending = true
        }
    }

    /// Stops capture and finalizes the file. Returns the recorded duration in seconds.
    func stop() async throws -> Double {
        if let stream { try? await stream.stopCapture() }
        stream = nil
        return try await withCheckedThrowingContinuation { cont in
            queue.async {
                guard let writer = self.writer, self.sessionStarted else {
                    self.writer?.cancelWriting()
                    return cont.resume(throwing: CaptureError.noFrames)
                }
                self.videoInput?.markAsFinished()
                self.systemAudioInput?.markAsFinished()
                self.micInput?.markAsFinished()
                let duration = self.lastPTS.isValid && self.firstPTS.isValid ? (self.lastPTS - self.firstPTS).seconds : 0
                writer.finishWriting {
                    if writer.status == .completed {
                        cont.resume(returning: duration)
                    } else {
                        cont.resume(throwing: writer.error ?? CaptureError.writerFailed)
                    }
                }
            }
        }
    }

    func cancel() async {
        if let stream { try? await stream.stopCapture() }
        stream = nil
        queue.sync { writer?.cancelWriting() }
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid, let writer, writer.status == .writing else { return }

        switch type {
        case .screen:
            guard Self.isCompleteFrame(sampleBuffer) else { return }
            if !sessionStarted {
                let pts = sampleBuffer.presentationTimeStamp
                writer.startSession(atSourceTime: pts)
                sessionStarted = true
                firstPTS = pts
            }
            append(sampleBuffer, to: videoInput)
        case .audio:
            guard sessionStarted else { return }
            append(sampleBuffer, to: systemAudioInput)
        case .microphone:
            guard sessionStarted else { return }
            if !paused { onMicrophoneBuffer?(sampleBuffer) }
            append(sampleBuffer, to: micInput)
        @unknown default:
            return
        }
    }

    private func append(_ buffer: CMSampleBuffer, to input: AVAssetWriterInput?) {
        guard let input, !paused else { return }
        let pts = buffer.presentationTimeStamp

        // On the first buffer after a resume, shift everything that follows
        // back by the length of the pause so the file has no gap.
        if resumePending, lastPTS.isValid {
            let gap = pts - timeOffset - lastPTS
            if gap.seconds > 0 { timeOffset = timeOffset + gap }
            resumePending = false
        }

        let adjusted = timeOffset == .zero ? buffer : Self.retimed(buffer, by: timeOffset)
        guard let adjusted, input.isReadyForMoreMediaData else { return }
        let adjustedPTS = adjusted.presentationTimeStamp
        // Each track's timestamps must keep increasing; drop stragglers from before a pause.
        let key = ObjectIdentifier(input)
        if let previous = lastPTSByInput[key], adjustedPTS <= previous { return }
        if input.append(adjusted) {
            lastPTSByInput[key] = adjustedPTS
            if !lastPTS.isValid || adjustedPTS > lastPTS { lastPTS = adjustedPTS }
        }
    }

    private static func retimed(_ buffer: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer? {
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(buffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        var timing = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        CMSampleBufferGetSampleTimingInfoArray(buffer, entryCount: count, arrayToFill: &timing, entriesNeededOut: &count)
        for i in timing.indices {
            timing[i].presentationTimeStamp = timing[i].presentationTimeStamp - offset
            if timing[i].decodeTimeStamp.isValid { timing[i].decodeTimeStamp = timing[i].decodeTimeStamp - offset }
        }
        var out: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(
            allocator: nil, sampleBuffer: buffer, sampleTimingEntryCount: count,
            sampleTimingArray: &timing, sampleBufferOut: &out
        )
        return out
    }

    /// ScreenCaptureKit also delivers idle/blank status frames; only complete ones carry pixels.
    private static func isCompleteFrame(_ buffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: raw)
        else { return false }
        return status == .complete
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { self.onStopWithError?(error) }
    }
}

enum CaptureError: Error, LocalizedError {
    case writerFailed
    case noFrames
    case noDisplay
    case permissionDenied

    var errorDescription: String? {
        switch self {
        case .writerFailed: "Couldn't write the recording file."
        case .noFrames: "No video was captured."
        case .noDisplay: "No display to record."
        case .permissionDenied: "Recap needs Screen Recording permission. Enable it in System Settings → Privacy & Security → Screen & System Audio Recording, then try again."
        }
    }
}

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
