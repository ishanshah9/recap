import AVFoundation
import CoreImage
import RecapCore

/// What the coordinator needs from a recorder, screen or camera.
protocol RecordingEngine: AnyObject {
    var layout: CaptureLayout { get }
    func pause()
    func resume()
    /// Finishes the file and returns the recorded duration in seconds.
    func stop() async throws -> Double
    func cancel() async
}

extension ScreenCaptureEngine: RecordingEngine {}

/// Camera only recording: writes the processed webcam picture (background,
/// touch-up, lighting, framing) and the microphone straight to a file, at
/// 1080 on the short side, without capturing the screen.
final class CameraRecordingEngine: RecordingEngine, @unchecked Sendable {
    let layout = CaptureLayout(hasSystemAudio: false, hasMicrophone: true)
    /// Microphone buffers, for the teleprompter's voice-follow.
    var onMicrophoneBuffer: (@Sendable (CMSampleBuffer) -> Void)?
    /// Called on the main queue if the file can't be written any more (disk full).
    var onStopWithError: ((Error) -> Void)?

    private let queue = DispatchQueue(label: "app.recap.camera-writer", qos: .userInitiated)
    private weak var camera: CameraController?
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var outputSize = CGSize(width: 1080, height: 1920)

    // Touched only on `queue`.
    private var sessionStarted = false
    private var paused = false
    private var resumePending = false
    private var timeOffset = CMTime.zero
    private var firstPTS = CMTime.invalid
    private var lastPTS = CMTime.invalid
    private var lastVideoPTS = CMTime.invalid
    private var lastAudioPTS = CMTime.invalid
    private var failureReported = false

    @MainActor
    func start(camera: CameraController, aspect: VideoAspect, microphoneID: String?, to url: URL) throws {
        outputSize = aspect.outputSize
        let width = Int(outputSize.width), height = Int(outputSize.height)

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: VideoColor.rec709,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: OutputSpec.captureBitrate(width: width, height: height, frameRate: 30),
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalKey: 60,
            ] as [String: Any],
        ])
        video.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        writer.add(video)

        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 128_000,
        ])
        audio.expectsMediaDataInRealTime = true
        writer.add(audio)
        writer.movieFragmentInterval = VideoExporter.fragmentInterval

        guard writer.startWriting() else { throw writer.error ?? CaptureError.writerFailed }
        self.writer = writer
        self.videoInput = video
        self.audioInput = audio
        self.adaptor = adaptor
        self.camera = camera

        try camera.addMicrophone(deviceID: microphoneID)
        camera.onStudioFrame = { [weak self] buffer, pts in
            self?.queue.async { self?.appendVideo(buffer, at: pts) }
        }
        camera.onAudio = { [weak self] buffer in
            self?.queue.async { self?.appendAudio(buffer) }
        }
    }

    func pause() { queue.async { self.paused = true } }

    func resume() {
        queue.async {
            guard self.paused else { return }
            self.paused = false
            self.resumePending = true
        }
    }

    func stop() async throws -> Double {
        await detachFromCamera()
        return try await withCheckedThrowingContinuation { cont in
            queue.async {
                guard let writer = self.writer, self.sessionStarted else {
                    self.writer?.cancelWriting()
                    return cont.resume(throwing: CaptureError.noFrames)
                }
                // Already failed, e.g. the disk filled up. Finishing it now
                // would raise an exception.
                guard writer.status == .writing else {
                    return cont.resume(throwing: writer.error ?? CaptureError.writerFailed)
                }
                self.videoInput?.markAsFinished()
                self.audioInput?.markAsFinished()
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
        await detachFromCamera()
        queue.sync { writer?.cancelWriting() }
    }

    @MainActor
    private func detachFromCamera() {
        camera?.onStudioFrame = nil
        camera?.onAudio = nil
        camera?.removeMicrophone()
    }

    // MARK: Writing (on `queue`)

    /// Shifts timestamps back by the time spent paused, so the file has no gap.
    private func adjusted(_ pts: CMTime) -> CMTime {
        if resumePending, lastPTS.isValid {
            let gap = pts - timeOffset - lastPTS
            if gap.seconds > 0 { timeOffset = timeOffset + gap }
            resumePending = false
        }
        return pts - timeOffset
    }

    private func appendVideo(_ buffer: CVPixelBuffer, at pts: CMTime) {
        if let writer, writer.status == .failed, !failureReported {
            failureReported = true
            let error = writer.error ?? CaptureError.writerFailed
            DispatchQueue.main.async { self.onStopWithError?(error) }
        }
        guard let writer, writer.status == .writing, !paused, let videoInput, let adaptor,
              CVPixelBufferGetWidth(buffer) == Int(outputSize.width), CVPixelBufferGetHeight(buffer) == Int(outputSize.height)
        else { return }
        if !sessionStarted {
            writer.startSession(atSourceTime: pts)
            sessionStarted = true
            firstPTS = pts
        }
        let time = adjusted(pts)
        if lastVideoPTS.isValid, time <= lastVideoPTS { return }
        guard videoInput.isReadyForMoreMediaData else { return }

        // Already in the video's color space; say so, or it's converted again.
        for (key, value) in [
            (kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2),
            (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2),
            (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
        ] { CVBufferSetAttachment(buffer, key, value, .shouldPropagate) }
        if adaptor.append(buffer, withPresentationTime: time) {
            lastVideoPTS = time
            if !lastPTS.isValid || time > lastPTS { lastPTS = time }
        }
    }

    private func appendAudio(_ buffer: CMSampleBuffer) {
        guard let writer, writer.status == .writing, sessionStarted, !paused, let audioInput else { return }
        let time = adjusted(buffer.presentationTimeStamp)
        // Audio from before the first video frame can't be written.
        if time < firstPTS { return }
        if lastAudioPTS.isValid, time <= lastAudioPTS { return }
        onMicrophoneBuffer?(buffer)
        let retimed = timeOffset == .zero ? buffer : ScreenCaptureEngine.retimed(buffer, by: timeOffset)
        guard let retimed, audioInput.isReadyForMoreMediaData, audioInput.append(retimed) else { return }
        lastAudioPTS = time
        if !lastPTS.isValid || time > lastPTS { lastPTS = time }
    }
}
