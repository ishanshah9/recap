import AppKit
import AVFoundation
import Observation
import RecapCore
import Speech
import SwiftUI

@MainActor
@Observable
final class TeleprompterModel {
    let script: String
    let tokenRanges: [Range<String.Index>]
    private(set) var aligner: ScriptAligner
    var fontSize: CGFloat = 26
    /// Voice-follow is on by default; arrow keys still nudge the position.
    var followVoice = true
    private(set) var speechStatus: String?

    init(script: String) {
        self.script = script
        self.tokenRanges = ScriptAligner.tokenRanges(in: script)
        self.aligner = ScriptAligner(script: script)
    }

    var position: Int { aligner.position }

    func recognized(_ text: String) {
        guard followVoice else { return }
        aligner.update(recognized: text)
    }

    func nudge(by tokens: Int) {
        aligner.reset(to: aligner.position + tokens)
    }

    func setSpeechStatus(_ s: String?) { speechStatus = s }

    /// Script with spoken words dimmed and the next word highlighted.
    var attributed: AttributedString {
        var out = AttributedString(script)
        out.foregroundColor = .white
        guard !tokenRanges.isEmpty else { return out }
        let pos = min(position, tokenRanges.count)
        if pos > 0, let spoken = Range(script.startIndex..<tokenRanges[pos - 1].upperBound, in: out) {
            out[spoken].foregroundColor = .white.opacity(0.35)
        }
        if pos < tokenRanges.count, let range = Range(tokenRanges[pos], in: out) {
            out[range].foregroundColor = .yellow
        }
        return out
    }
}

/// Streams microphone buffers to on-device speech recognition and reports
/// the running transcript. Restarts the recognition task when it ends so long
/// recordings keep following.
final class LiveSpeechFollower: @unchecked Sendable {
    private let recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let lock = NSLock()
    private let onText: @Sendable (String) -> Void
    private let onStatus: @Sendable (String?) -> Void
    private var running = false

    init(locale: Locale = .current, onText: @escaping @Sendable (String) -> Void, onStatus: @escaping @Sendable (String?) -> Void) {
        recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        self.onText = onText
        self.onStatus = onStatus
    }

    static func requestAuthorization() async -> Bool {
        await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0 == .authorized) }
        }
    }

    func start() {
        guard let recognizer, recognizer.isAvailable else {
            onStatus("Speech recognition unavailable — use ↑/↓ to scroll")
            return
        }
        lock.withLock { running = true }
        startTask()
    }

    func stop() {
        lock.withLock {
            running = false
            request?.endAudio()
            task?.cancel()
            request = nil
            task = nil
        }
    }

    /// Called from the capture queue.
    func append(_ buffer: CMSampleBuffer) {
        lock.withLock { request?.appendAudioSampleBuffer(buffer) }
    }

    private func startTask() {
        guard let recognizer else { return }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }

        lock.withLock { self.request = request }
        let task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            if let result { self.onText(result.bestTranscription.formattedString) }
            if error != nil || result?.isFinal == true {
                // Recognition tasks end on long silences or time limits; start a new one.
                let shouldRestart = self.lock.withLock { self.running }
                if shouldRestart {
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { self.startTask() }
                }
            }
        }
        lock.withLock { self.task = task }
    }
}

struct TeleprompterView: View {
    @Bindable var model: TeleprompterModel

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    Text(model.attributed)
                        .font(.system(size: model.fontSize, weight: .medium))
                        .lineSpacing(model.fontSize * 0.35)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 60)
                        .background(alignment: .topLeading) {
                            // An invisible anchor that tracks reading progress so the
                            // current line stays near the top third.
                            GeometryReader { geo in
                                Color.clear
                                    .frame(height: 1)
                                    .offset(y: geo.size.height * progress)
                                    .id("cursor")
                            }
                        }
                }
                .onChange(of: model.position) {
                    withAnimation(.easeOut(duration: 0.35)) { proxy.scrollTo("cursor", anchor: UnitPoint(x: 0, y: 0.3)) }
                }
            }
            footer
        }
        .background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(alignment: .top) {
            // Keep eyes near the camera.
            Image(systemName: "arrowtriangle.down.fill").font(.caption2).foregroundStyle(.white.opacity(0.4)).padding(.top, 4)
        }
    }

    private var progress: CGFloat {
        model.tokenRanges.isEmpty ? 0 : CGFloat(model.position) / CGFloat(model.tokenRanges.count)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Toggle(isOn: $model.followVoice) { Image(systemName: "waveform") }
                .toggleStyle(.button)
                .help("Follow my voice")
            if let status = model.speechStatus {
                Text(status).font(.caption).foregroundStyle(.white.opacity(0.6))
            }
            Spacer()
            Button { model.nudge(by: -8) } label: { Image(systemName: "chevron.up") }.keyboardShortcut(.upArrow, modifiers: [])
            Button { model.nudge(by: 8) } label: { Image(systemName: "chevron.down") }.keyboardShortcut(.downArrow, modifiers: [])
            Button { model.fontSize = max(16, model.fontSize - 2) } label: { Image(systemName: "textformat.size.smaller") }
            Button { model.fontSize = min(48, model.fontSize + 2) } label: { Image(systemName: "textformat.size.larger") }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white.opacity(0.8))
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}

/// Places the teleprompter just under the menu bar, centered — close to the
/// built-in camera so your eyes stay near the lens.
@MainActor
final class TeleprompterWindow {
    let model: TeleprompterModel
    private var panel: FloatingPanel<TeleprompterView>?

    init(script: String) {
        model = TeleprompterModel(script: script)
    }

    func show(on screen: NSScreen) {
        let size = CGSize(width: min(720, screen.visibleFrame.width * 0.6), height: 220)
        let panel = FloatingPanel(rootView: TeleprompterView(model: model), size: size)
        // Stays clickable above the annotation canvas.
        panel.level = AnnotationController.controlsLevel
        let visible = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: visible.midX - size.width / 2, y: visible.maxY - size.height - 8))
        panel.orderFrontRegardless()
        self.panel = panel
    }

    func hide() {
        panel?.orderOut(nil)
        panel = nil
    }
}
