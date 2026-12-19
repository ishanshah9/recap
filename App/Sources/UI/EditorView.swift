import AVKit
import RecapCore
import SwiftUI

struct EditorView: View {
    @Environment(AppModel.self) private var model
    let recordingID: String

    @State private var rec: Recording?
    @State private var player = AVPlayer()
    @State private var playheadRaw: Double = 0
    @State private var selection: ClosedRange<Int>?
    @State private var anchor: Int?
    @State private var needsExport = false
    @State private var busy: String?
    @State private var error: String?
    @State private var sharing = false
    @State private var publishing = false
    @State private var timeObserver: Any?
    @State private var rebuildTask: Task<Void, Never>?

    var body: some View {
        Group {
            if let rec {
                HSplitView {
                    VStack(alignment: .leading, spacing: 12) {
                        PlayerView(player: player)
                            .aspectRatio(16 / 10, contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        TrimBar(
                            duration: rec.rawDuration,
                            trim: Binding(get: { self.rec?.trim }, set: { self.rec?.trim = $0; editsChanged() }),
                            cuts: rec.cuts,
                            playhead: playheadRaw
                        )
                        .frame(height: 34)
                        metadata(rec)
                    }
                    .padding(16)
                    .frame(minWidth: 520)

                    TranscriptPane(
                        recording: rec,
                        playheadRaw: playheadRaw,
                        selection: selection,
                        onTap: tapWord,
                        onCutSelection: cutSelection,
                        onRestore: restoreWord
                    )
                    .frame(minWidth: 340, idealWidth: 420)
                }
                .toolbar { toolbar(rec) }
                .sheet(isPresented: $sharing) {
                    ShareSheet(recordingID: rec.id, needsExport: needsExport) { needsExport = false }
                        .environment(model)
                }
                .sheet(isPresented: $publishing) {
                    PublishSheet(recordingID: rec.id)
                        .environment(model)
                }
            } else {
                ProgressView()
            }
        }
        .navigationTitle(rec?.title ?? "Recording")
        .task { await load() }
        .onChange(of: model.recordings) {
            // Pick up pipeline results (transcript, summary) without losing local edits.
            guard let fresh = model.recording(recordingID), var current = rec else { return }
            if current.transcript == nil, fresh.transcript != nil { current.transcript = fresh.transcript; current.cuts = fresh.cuts }
            if !current.titleIsCustom { current.title = fresh.title }
            if !current.summaryIsCustom { current.summary = fresh.summary }
            current.chapters = fresh.chapters
            current.status = fresh.status
            current.shares = fresh.shares
            current.lastError = fresh.lastError
            rec = current
        }
        .onDisappear {
            if let timeObserver { player.removeTimeObserver(timeObserver) }
            player.pause()
        }
        .alert("Something went wrong", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
    }

    // MARK: Sections

    @ViewBuilder private func metadata(_ rec: Recording) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Title", text: Binding(
                get: { self.rec?.title ?? "" },
                set: { self.rec?.title = $0; self.rec?.titleIsCustom = true }
            ))
            .font(.title2.weight(.semibold))
            .textFieldStyle(.plain)
            .onSubmit(persist)

            TextEditor(text: Binding(
                get: { self.rec?.summary ?? "" },
                set: { self.rec?.summary = $0; self.rec?.summaryIsCustom = true }
            ))
            .font(.body)
            .frame(minHeight: 80, maxHeight: 160)
            .scrollContentBackground(.hidden)
            .padding(6)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            .overlay(alignment: .topLeading) {
                if rec.summary.isEmpty {
                    Text("Description — generated from the transcript, or write your own")
                        .foregroundStyle(.tertiary).padding(10).allowsHitTesting(false)
                }
            }

            if !rec.chapters.isEmpty {
                Text("Chapters").font(.headline)
                ForEach(rec.chapters, id: \.self) { chapter in
                    Button {
                        seek(edited: chapter.start)
                    } label: {
                        HStack {
                            Text(TimeFormat.clock(chapter.start)).monospacedDigit().foregroundStyle(.secondary)
                            Text(chapter.title)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }

            if !rec.shares.isEmpty {
                Text("Shared").font(.headline)
                ForEach(rec.shares, id: \.self) { share in
                    HStack {
                        Text(share.targetDescription)
                        Text(share.sharedAt, style: .relative).foregroundStyle(.secondary)
                        if let link = share.permalink.flatMap(URL.init(string:)) { Link("Open", destination: link) }
                        if let link = share.driveLink.flatMap(URL.init(string:)) { Link("Drive", destination: link) }
                    }
                    .font(.callout)
                }
            }

            if let status = model.processing[rec.id] ?? busy {
                HStack { ProgressView().controlSize(.small); Text(status).foregroundStyle(.secondary) }
            }
            if let lastError = rec.lastError {
                Label(lastError, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout)
            }
        }
    }

    @ToolbarContentBuilder private func toolbar(_ rec: Recording) -> some ToolbarContent {
        ToolbarItemGroup {
            Button {
                persist()
                publishing = true
            } label: {
                Label("Publish", systemImage: "play.rectangle.on.rectangle")
            }
            .help("Export for YouTube, Shorts, X or LinkedIn")
            .disabled(rec.rawDuration <= 0)

            Button {
                Task { await generate() }
            } label: {
                Label("Write title & summary", systemImage: "sparkles")
            }
            .help("Generate a title, description and chapters with Claude")
            .disabled(rec.transcript == nil || busy != nil)

            Button {
                removeFillers()
            } label: {
                Label("Remove fillers & pauses", systemImage: "scissors")
            }
            .help("Cut um/uh and shorten long pauses")
            .disabled(rec.transcript == nil)

            Button {
                self.rec?.cuts = []
                self.rec?.trim = nil
                editsChanged()
            } label: {
                Label("Reset edits", systemImage: "arrow.uturn.backward")
            }
            .disabled(rec.cuts.isEmpty && rec.trim == nil)

            Button {
                Task { await saveAndExport() }
            } label: {
                Label("Save", systemImage: "square.and.arrow.down")
            }
            .disabled(!needsExport || busy != nil)

            Button {
                persist()
                sharing = true
            } label: {
                Label("Share", systemImage: "paperplane")
            }
            .buttonStyle(.borderedProminent)
            .disabled(rec.status == .processing && model.processing[rec.id] != nil)
        }
    }

    // MARK: Actions

    private func load() async {
        rec = model.recording(recordingID)
        await rebuildPlayer()
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { time in
            MainActor.assumeIsolated {
                guard let edits = self.rec?.edits else { return }
                self.playheadRaw = edits.rawTime(forEdited: time.seconds)
            }
        }
    }

    private func rebuildPlayer() async {
        guard let rec else { return }
        let dir = model.library.directory(for: rec.id)
        do {
            let built = try await VideoExporter.composition(
                source: model.library.rawVideoURL(for: rec.id), edits: rec.edits, layout: CaptureLayout.load(from: dir)
            )
            let item = AVPlayerItem(asset: built.composition)
            item.audioMix = built.audioMix
            let resumeAt = rec.edits.editedTime(forRaw: playheadRaw) ?? 0
            player.replaceCurrentItem(with: item)
            await player.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600))
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func editsChanged() {
        needsExport = true
        persist()
        // Dragging the trim handles fires continuously; rebuild once it settles.
        rebuildTask?.cancel()
        rebuildTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await rebuildPlayer()
        }
    }

    private func persist() {
        if let rec { model.save(rec) }
    }

    private func seek(edited t: Double) {
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func tapWord(_ index: Int, extend: Bool) {
        guard let words = rec?.transcript?.words, words.indices.contains(index), let edits = rec?.edits else { return }
        if extend, let anchor {
            selection = min(anchor, index)...max(anchor, index)
        } else {
            anchor = index
            selection = index...index
            if let t = edits.editedTime(forRaw: words[index].start) { seek(edited: t) }
        }
    }

    private func cutSelection() {
        guard let selection, let words = rec?.transcript?.words else { return }
        let first = words[selection.lowerBound], last = words[selection.upperBound]
        // Extend to the neighbours' edges so the gap goes too.
        let start = selection.lowerBound > 0 ? words[selection.lowerBound - 1].end : first.start
        let end = selection.upperBound + 1 < words.count ? words[selection.upperBound + 1].start : last.end
        rec?.cuts.append(TimeRange(start: start, end: end))
        rec?.cuts = EditDecisionList.merge(rec?.cuts ?? [])
        self.selection = nil
        editsChanged()
    }

    private func restoreWord(_ index: Int) {
        guard let w = rec?.transcript?.words[index] else { return }
        let span = TimeRange(start: w.start, end: w.end)
        rec?.cuts.removeAll { $0.overlaps(span) }
        editsChanged()
    }

    private func removeFillers() {
        guard var r = rec, let transcript = r.transcript else { return }
        let found = FillerDetector.detect(in: transcript, duration: r.rawDuration, options: model.settings.fillerOptions)
        r.cuts = EditDecisionList.merge(r.cuts + found.map(\.range))
        rec = r
        editsChanged()
    }

    private func generate() async {
        guard let summarizer = model.summarizer else {
            error = "Add your Anthropic API key in Settings → AI to generate titles and summaries."
            return
        }
        guard var r = rec else { return }
        busy = "Writing title and summary…"
        defer { busy = nil }
        do {
            let summary = try await summarizer.summarize(r, instructions: model.settings.summaryInstructions)
            // An explicit click regenerates even fields the user typed.
            r.apply(summary, overwriteCustom: true)
            rec = r
            persist()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func saveAndExport() async {
        persist()
        busy = "Exporting video…"
        defer { busy = nil }
        do {
            try await ProcessingPipeline.reexport(recordingID)
            needsExport = false
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - Player

/// AppKit's AVPlayerView. SwiftUI's VideoPlayer crashes on macOS 27 while
/// building its metadata inside a split view, so it isn't used.
struct PlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = true
        view.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}

// MARK: - Trim bar

/// Raw timeline with draggable trim handles; cuts are shown as hatched gaps.
struct TrimBar: View {
    let duration: Double
    @Binding var trim: TimeRange?
    let cuts: [TimeRange]
    let playhead: Double

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let x: (Double) -> CGFloat = { duration > 0 ? CGFloat($0 / duration) * w : 0 }
            let start = trim?.start ?? 0
            let end = trim?.end ?? duration

            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 4).fill(.quaternary)
                RoundedRectangle(cornerRadius: 4).fill(Color.accentColor.opacity(0.35))
                    .frame(width: max(0, x(end) - x(start)))
                    .offset(x: x(start))
                ForEach(cuts, id: \.self) { cut in
                    Rectangle().fill(.red.opacity(0.45))
                        .frame(width: max(1, x(cut.end) - x(cut.start)))
                        .offset(x: x(cut.start))
                }
                Rectangle().fill(.primary).frame(width: 2).offset(x: x(playhead))
                handle.offset(x: x(start) - 5)
                    .gesture(DragGesture(coordinateSpace: .named("trim")).onChanged { v in
                        let t = min(max(0, Double(v.location.x / w) * duration), end - 0.5)
                        trim = TimeRange(start: t, end: end)
                    })
                handle.offset(x: x(end) - 5)
                    .gesture(DragGesture(coordinateSpace: .named("trim")).onChanged { v in
                        let t = max(min(duration, Double(v.location.x / w) * duration), start + 0.5)
                        trim = TimeRange(start: start, end: t)
                    })
            }
            .coordinateSpace(name: "trim")
        }
    }

    private var handle: some View {
        RoundedRectangle(cornerRadius: 3).fill(Color.accentColor).frame(width: 10)
    }
}

// MARK: - Transcript

struct TranscriptPane: View {
    let recording: Recording
    let playheadRaw: Double
    let selection: ClosedRange<Int>?
    let onTap: (Int, Bool) -> Void
    let onCutSelection: () -> Void
    let onRestore: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Transcript").font(.headline)
                Spacer()
                if selection != nil {
                    Button("Cut selection", systemImage: "scissors", action: onCutSelection)
                        .keyboardShortcut(.delete, modifiers: [])
                }
            }
            .padding(12)
            Divider()
            if let transcript = recording.transcript {
                let kept = recording.edits.keptSegments
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(transcript.segments(), id: \.wordRange) { segment in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(TimeFormat.clock(segment.start)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                WordFlow(spacing: 4) {
                                    ForEach(segment.wordRange, id: \.self) { i in
                                        word(i, transcript.words[i], kept: kept)
                                    }
                                }
                            }
                        }
                    }
                    .padding(12)
                }
                Text("Click a word to jump there. Shift-click to select a range, then ⌫ to cut it. Click a struck-out word to restore it.")
                    .font(.caption).foregroundStyle(.secondary).padding(12)
            } else {
                ContentUnavailableView("Transcribing…", systemImage: "waveform", description: Text("The transcript appears here when it's ready."))
            }
        }
    }

    @ViewBuilder private func word(_ i: Int, _ w: TranscriptWord, kept: [TimeRange]) -> some View {
        let mid = (w.start + w.end) / 2
        let isCut = !kept.contains { $0.contains(mid) }
        let isCurrent = playheadRaw >= w.start && playheadRaw < w.end
        let isSelected = selection?.contains(i) ?? false
        Text(w.text)
            .strikethrough(isCut, color: .red)
            .foregroundStyle(isCut ? .secondary : .primary)
            .padding(.horizontal, 2)
            .background(
                RoundedRectangle(cornerRadius: 3).fill(
                    isSelected ? Color.accentColor.opacity(0.35) : isCurrent ? Color.yellow.opacity(0.35) : .clear
                )
            )
            .onTapGesture {
                if isCut { onRestore(i) } else { onTap(i, NSEvent.modifierFlags.contains(.shift)) }
            }
    }
}

/// Left-to-right wrapping layout for transcript words.
struct WordFlow: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 400
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x + size.width > width, x > 0 { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: width, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX, x > bounds.minX { x = bounds.minX; y += rowHeight + spacing; rowHeight = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
