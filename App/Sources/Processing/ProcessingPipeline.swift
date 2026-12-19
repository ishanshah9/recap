import Foundation
import RecapCore

/// After a recording stops: transcribe → (optionally) remove fillers →
/// export → thumbnail → title/summary. Each step saves progress, so a failure
/// late in the pipeline still leaves a usable recording.
@MainActor
enum ProcessingPipeline {
    static func run(recordingID id: String) {
        Task { await process(id) }
    }

    static func process(_ id: String) async {
        let model = AppModel.shared
        let library = model.library
        let dir = library.directory(for: id)
        let raw = library.rawVideoURL(for: id)
        let layout = CaptureLayout.load(from: dir)
        func status(_ s: String?) { model.processing[id] = s }

        do {
            var rec = try library.load(id)

            if layout.hasMicrophone {
                status("Transcribing…")
                // A transcription problem (no audio, model download failed)
                // shouldn't stop the video from being exported.
                do {
                    let audio = dir.appendingPathComponent("mic.m4a")
                    try await VideoExporter.exportMicrophoneAudio(source: raw, layout: layout, to: audio)
                    rec.transcript = try await Transcriber.shared.transcribe(
                        audio: audio, model: model.settings.whisperModel, language: model.settings.transcriptionLanguage
                    )
                    try? FileManager.default.removeItem(at: audio)
                    if model.settings.autoRemoveFillers, let transcript = rec.transcript {
                        rec.cuts = FillerDetector.detect(in: transcript, duration: rec.rawDuration, options: model.settings.fillerOptions).map(\.range)
                    }
                } catch {
                    rec.lastError = "Transcription failed: \(error.localizedDescription)"
                }
                model.save(rec)
            }

            status("Exporting video…")
            try await VideoExporter.export(source: raw, edits: rec.edits, layout: layout, to: library.exportedVideoURL(for: id))
            try? await VideoExporter.thumbnail(source: raw, at: min(1, rec.rawDuration / 2), to: library.thumbnailURL(for: id))

            if let summarizer = model.summarizer, rec.transcript?.words.isEmpty == false {
                status("Writing title and summary…")
                do {
                    let summary = try await summarizer.summarize(rec, instructions: model.settings.summaryInstructions)
                    rec = try library.load(id)  // keep edits made while we waited
                    rec.apply(summary)
                } catch {
                    rec.lastError = "Summary failed: \(error.localizedDescription)"
                }
            }

            rec.status = .ready
            model.save(rec)
            status(nil)
            model.notify("Recording ready", rec.title)
        } catch {
            status(nil)
            if var rec = try? library.load(id) {
                rec.status = .failed
                rec.lastError = error.localizedDescription
                model.save(rec)
            }
            model.lastError = error.localizedDescription
        }
    }

    /// Re-exports after edits in the editor.
    static func reexport(_ id: String) async throws {
        let model = AppModel.shared
        let library = model.library
        let rec = try library.load(id)
        model.processing[id] = "Exporting video…"
        defer { model.processing[id] = nil }
        let layout = CaptureLayout.load(from: library.directory(for: id))
        try await VideoExporter.export(source: library.rawVideoURL(for: id), edits: rec.edits, layout: layout, to: library.exportedVideoURL(for: id))
    }
}
