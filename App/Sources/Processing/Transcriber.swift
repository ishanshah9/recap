import Foundation
import RecapCore
import WhisperKit

/// On-device transcription with word timestamps via WhisperKit (Core ML).
/// The model downloads on first use and is cached.
actor Transcriber {
    static let shared = Transcriber()

    private var pipeline: WhisperKit?
    private var loadedModel: String??

    private func load(model: String?) async throws -> WhisperKit {
        if let pipeline, loadedModel == .some(model) { return pipeline }
        // nil picks WhisperKit's recommended model for this Mac.
        let kit = try await WhisperKit(WhisperKitConfig(model: model, verbose: false, prewarm: true))
        pipeline = kit
        loadedModel = .some(model)
        return kit
    }

    func transcribe(audio url: URL, model: String?, language: String?) async throws -> Transcript {
        let kit = try await load(model: model)
        let options = DecodingOptions(
            task: .transcribe,
            language: language,
            detectLanguage: language == nil,
            wordTimestamps: true,
            chunkingStrategy: .vad
        )
        let results = try await kit.transcribe(audioPath: url.path, decodeOptions: options)

        var words: [TranscriptWord] = []
        for segment in results.flatMap(\.segments) {
            for w in segment.words ?? [] {
                let text = Self.clean(w.word)
                guard !text.isEmpty else { continue }
                words.append(TranscriptWord(text: text, start: Double(w.start), end: Double(w.end), confidence: Double(w.probability)))
            }
        }
        words.sort { $0.start < $1.start }
        return Transcript(language: results.first?.language, words: words)
    }

    /// Strips Whisper's special tokens and leading spaces.
    private static func clean(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("<|"), t.hasSuffix("|>") { t = "" }
        return t
    }
}
