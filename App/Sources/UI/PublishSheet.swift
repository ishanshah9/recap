import AppKit
import RecapCore
import SwiftUI
import UniformTypeIdentifiers

/// Exports a recording for YouTube, Shorts, X or LinkedIn: the right size
/// and bitrate for each, straight from the original recording with your
/// edits, plus an optional captions file.
struct PublishSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let recordingID: String

    @State private var destination: PublishDestination = .youtube
    @State private var quality: PublishQuality = .high
    @State private var saveCaptions = true
    @State private var sourceSize: CGSize?
    @State private var progress: Double?
    @State private var exported: URL?
    @State private var error: String?

    private var recording: Recording? { model.recording(recordingID) }
    private var duration: Double {
        guard let rec = recording else { return 0 }
        return rec.editedDuration > 0 ? rec.editedDuration : rec.rawDuration
    }
    private var spec: OutputSpec? {
        sourceSize.map { OutputSpec.make(for: destination, quality: quality, sourceSize: $0) }
    }
    private var isVertical: Bool { (sourceSize?.height ?? 0) > (sourceSize?.width ?? 1) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Publish").font(.title2.bold())

            Picker("For", selection: $destination) {
                ForEach(PublishDestination.allCases.filter { $0 != .chat }) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)

            Picker("Quality", selection: $quality) {
                ForEach(PublishQuality.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)

            if let spec, let sourceSize {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                    GridRow {
                        Text("Video").foregroundStyle(.secondary)
                        Text("\(spec.width)×\(spec.height) · H.264 · \(String(format: "%.1f", Double(spec.videoBitrate) / 1_000_000)) Mbps · \(spec.frameRate) fps")
                    }
                    GridRow {
                        Text("Shape").foregroundStyle(.secondary)
                        Text(VideoAspect.matching(sourceSize)?.label ?? "\(Int(sourceSize.width))×\(Int(sourceSize.height))")
                    }
                    GridRow {
                        Text("Length").foregroundStyle(.secondary)
                        Text(TimeFormat.clock(duration))
                    }
                    GridRow {
                        Text("File size").foregroundStyle(.secondary)
                        Text("about " + ByteCountFormatter.string(fromByteCount: spec.estimatedBytes(duration: duration), countStyle: .file))
                    }
                }
                .font(.callout)

                ForEach(OutputSpec.warnings(for: destination, sourceSize: sourceSize, duration: duration, estimatedBytes: spec.estimatedBytes(duration: duration)), id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                ProgressView().controlSize(.small)
            }

            Toggle("Also save captions (.srt) from the transcript", isOn: $saveCaptions)
                .disabled(recording?.transcript == nil)
                .help("Upload it alongside the video in YouTube Studio, LinkedIn or X so viewers can turn on captions.")

            if let progress {
                ProgressView(value: progress) { Text(progress < 1 ? "Exporting…" : "Done") }
            }
            if let error {
                Text(error).foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if let exported {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([exported]) }
                    if let upload = destination.uploadURL {
                        Link("Open \(destination == .shorts ? "YouTube" : destination.label)", destination: upload)
                    }
                }
                Spacer()
                Button(exported == nil ? "Cancel" : "Done") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Export…") { Task { await export() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(spec == nil || (progress ?? 1) < 1)
            }
        }
        .padding(20)
        .frame(width: 520)
        .task {
            do {
                let size = try await VideoExporter.videoSize(of: model.library.rawVideoURL(for: recordingID))
                sourceSize = size
                if size.height > size.width { destination = .shorts }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func export() async {
        guard let rec = recording else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = Self.filename(rec.title, destination)
        panel.canCreateDirectories = true
        panel.directoryURL = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let url = panel.url else { return }

        error = nil
        exported = nil
        progress = 0
        let destination = destination, quality = quality
        do {
            let layout = CaptureLayout.load(from: model.library.directory(for: rec.id))
            try await VideoExporter.export(
                source: model.library.rawVideoURL(for: rec.id), edits: rec.edits, layout: layout, to: url,
                progress: { p in Task { @MainActor in progress = p } },
                spec: { OutputSpec.make(for: destination, quality: quality, sourceSize: $0) }
            )
            if saveCaptions, let transcript = rec.transcript {
                let srt = Subtitles.srt(for: transcript, edits: rec.edits, maxCharacters: isVertical ? 28 : 42)
                try srt.write(to: url.deletingPathExtension().appendingPathExtension("srt"), atomically: true, encoding: .utf8)
            }
            progress = 1
            exported = url
        } catch {
            progress = nil
            self.error = error.localizedDescription
        }
    }

    static func filename(_ title: String, _ destination: PublishDestination) -> String {
        let clean = title.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|\n")).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return "\(clean.isEmpty ? "Recording" : String(clean.prefix(70))) (\(destination.label)).mp4"
    }
}
