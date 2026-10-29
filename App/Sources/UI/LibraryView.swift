import RecapCore
import SwiftUI

struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var search = ""
    @State private var pendingDelete: Recording?

    private var filtered: [Recording] {
        guard !search.isEmpty else { return model.recordings }
        return model.recordings.filter {
            $0.title.localizedCaseInsensitiveContains(search)
                || $0.summary.localizedCaseInsensitiveContains(search)
                || ($0.transcript?.plainText.localizedCaseInsensitiveContains(search) ?? false)
        }
    }

    var body: some View {
        NavigationStack { content }
    }

    private var content: some View {
        ScrollView {
            if model.recordings.isEmpty {
                ContentUnavailableView(
                    "No recordings yet",
                    systemImage: "record.circle",
                    description: Text("Start one from the menu bar or press ⌥⇧R.")
                )
                .padding(.top, 120)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 20)], spacing: 20) {
                ForEach(filtered) { rec in
                    RecordingCard(recording: rec, status: model.processing[rec.id])
                        .onTapGesture(count: 2) { openWindow(id: WindowID.editor, value: rec.id) }
                        .contextMenu {
                            Button("Open") { openWindow(id: WindowID.editor, value: rec.id) }
                            Button("Show in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([model.library.directory(for: rec.id)])
                            }
                            Divider()
                            Button("Delete…", role: .destructive) { pendingDelete = rec }
                        }
                }
            }
            .padding(20)
        }
        .searchable(text: $search, prompt: "Search titles and transcripts")
        .navigationTitle("Recap")
        .toolbar {
            Button {
                Task { await model.recorder.start() }
            } label: {
                Label("New recording", systemImage: "record.circle")
            }
        }
        .task { WindowOpener.openWindow = openWindow; model.reload() }
        .confirmationDialog(
            "Delete \"\(pendingDelete?.title ?? "")\"?", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }), presenting: pendingDelete
        ) { rec in
            Button("Delete", role: .destructive) { model.delete(rec.id); pendingDelete = nil }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: { _ in
            Text("The video and transcript are removed from this Mac. Posts already shared are not affected.")
        }
    }
}

struct RecordingCard: View {
    @Environment(AppModel.self) private var model
    let recording: Recording
    let status: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                Rectangle().fill(.quaternary)
                if let image = NSImage(contentsOf: model.library.thumbnailURL(for: recording.id)) {
                    Image(nsImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: "film").font(.largeTitle).foregroundStyle(.secondary)
                }
                if let status {
                    VStack { ProgressView().controlSize(.small); Text(status).font(.caption) }
                        .padding(10)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .aspectRatio(16 / 10, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(alignment: .bottomTrailing) {
                Text(TimeFormat.clock(recording.editedDuration > 0 ? recording.editedDuration : recording.rawDuration))
                    .font(.caption.monospacedDigit()).padding(4)
                    .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
                    .foregroundStyle(.white).padding(6)
            }

            Text(recording.title).font(.headline).lineLimit(2)
            HStack {
                Text(recording.createdAt, style: .date)
                if !recording.shares.isEmpty {
                    Label("\(recording.shares.count)", systemImage: "paperplane.fill")
                }
                if recording.status == .failed {
                    Label("Failed", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
    }
}
