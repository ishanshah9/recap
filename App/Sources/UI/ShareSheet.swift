import RecapCore
import SwiftUI

struct ShareSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let recordingID: String
    let needsExport: Bool
    let onExported: () -> Void

    @State private var destination: DestinationKind = .slack
    @State private var channels: [ChatChannel] = []
    @State private var selection: Set<String> = []
    @State private var threadLink = ""
    @State private var method: ShareMethod = .auto
    @State private var title = ""
    @State private var description = ""
    @State private var includeChapters = true
    @State private var saveAsDefault = true
    @State private var loadingChannels = false
    @State private var status: String?
    @State private var outcome: ShareOutcome?
    @State private var error: String?

    private var recording: Recording? { model.recording(recordingID) }
    private var configured: [DestinationKind] { model.shareService.configuredDestinations }

    private var fileSize: Int64 {
        model.library.shareableVideoURL(for: recordingID).map(model.library.fileSize) ?? 0
    }

    private var resolvedMethod: ShareMethod {
        ShareService.resolve(method, size: fileSize, destination: destination, settings: model.settings)
    }

    private var parsedThread: ParsedChatLink? { ChatLinkParser.parse(threadLink) }
    private var replyingInThread: Bool { !threadLink.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Share recording").font(.title2.bold())

            if configured.isEmpty {
                ContentUnavailableView {
                    Label("No chat accounts connected", systemImage: "bubble.left.and.exclamationmark.bubble.right")
                } description: {
                    Text("Connect Slack, Google Chat or Discord in Settings → Accounts.")
                } actions: {
                    SettingsLink { Text("Open Settings") }
                }
            } else if let outcome {
                results(outcome)
            } else {
                form
            }
        }
        .padding(20)
        .frame(width: 620)
        .task {
            if let rec = recording {
                title = rec.title
                description = rec.summary
            }
            if let recent = model.settings.recentTargets.first(where: { configured.contains($0.destination) }) {
                destination = recent.destination
            } else if let first = configured.first {
                destination = first
            }
            method = model.settings.defaultShareMethod
            await loadChannels()
        }
        .onChange(of: destination) {
            selection = []
            Task { await loadChannels() }
        }
        .onChange(of: threadLink) {
            // A pasted thread link picks its destination.
            guard let link = parsedThread, configured.contains(link.destination), destination != link.destination else { return }
            destination = link.destination
        }
    }

    // MARK: Form

    private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker("Destination", selection: $destination) {
                    ForEach(configured, id: \.self) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Button {
                    Task { await loadChannels(refresh: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Reload the list")
                if loadingChannels { ProgressView().controlSize(.small) }
            }

            ChannelPicker(destination: destination, channels: channels, selection: $selection, disabled: replyingInThread)

            TextField("Or reply in an existing thread — paste its link (optional)", text: $threadLink)
                .textFieldStyle(.roundedBorder)
            Text(targetSummary).font(.caption).foregroundStyle(.secondary)

            Divider()

            TextField("Title", text: $title).textFieldStyle(.roundedBorder).font(.headline)
            TextEditor(text: $description)
                .frame(height: 90)
                .scrollContentBackground(.hidden)
                .padding(4)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            HStack {
                Toggle("Include chapters", isOn: $includeChapters).disabled(recording?.chapters.isEmpty ?? true)
                Spacer()
                Toggle("Save title & description to the recording", isOn: $saveAsDefault)
            }
            .font(.callout)

            Picker("Video", selection: $method) {
                Text("Auto").tag(ShareMethod.auto)
                Text("Upload to chat").tag(ShareMethod.direct)
                Text("Google Drive link").tag(ShareMethod.drive)
            }
            .pickerStyle(.segmented)
            Text(methodExplanation).font(.caption).foregroundStyle(.secondary)

            DisclosureGroup("Preview") {
                ScrollView {
                    Text(previewText).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 120)
            }

            if let error {
                Text(error).foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if let status { ProgressView().controlSize(.small); Text(status).foregroundStyle(.secondary) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(shareButtonTitle) { Task { await share() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(status != nil || title.isEmpty || (!replyingInThread && selection.isEmpty))
            }
        }
    }

    private var noun: String {
        destination == .googleChat ? "space" : destination == .discord ? "webhook" : "channel"
    }

    private var targetSummary: String {
        if replyingInThread {
            guard let link = parsedThread else {
                return destination == .slack && Double(threadLink) != nil
                    ? "Replies in that thread." : "That doesn't look like a \(destination.displayName) thread link."
            }
            return link.thread == nil ? "Posts a new thread in the linked \(noun)." : "Replies in that thread (the list above is ignored)."
        }
        switch selection.count {
        case 0: return "Select one or more \(noun)s. Each gets a new thread titled with the bold title; the video and description are replies in it."
        case 1: return "Starts a new thread in 1 \(noun): bold title, then the video and description as replies."
        default: return "Starts a new thread in each of \(selection.count) \(noun)s: bold title, then the video and description as replies."
        }
    }

    private var shareButtonTitle: String {
        !replyingInThread && selection.count > 1 ? "Share to \(selection.count)" : "Share"
    }

    private var methodExplanation: String {
        let size = ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
        let limit = ByteCountFormatter.string(fromByteCount: model.settings.directUploadLimit(for: destination), countStyle: .file)
        switch (method, resolvedMethod) {
        case (.auto, .direct): return "\(size) fits \(destination.displayName)'s \(limit) limit, so it's uploaded into each post."
        case (.auto, _): return "\(size) is over \(destination.displayName)'s \(limit) limit, so it's uploaded to Google Drive once and every post links to it."
        case (.direct, _): return "Uploads the \(size) video into each post."
        case (.drive, _): return "Uploads to Google Drive once (\(model.settings.driveLinkAccess.rawValue) link) and every post links to it."
        }
    }

    private var previewText: String {
        let post = MessageFormatter.thread(
            destination: destination, title: title, description: description,
            chapters: includeChapters ? (recording?.chapters ?? []) : [],
            duration: recording?.editedDuration ?? 0,
            driveLink: resolvedMethod == .drive ? "https://drive.google.com/…" : nil
        )
        var parts = ["Thread title:\n\(post.title)", "↳ Reply 1 (video):\n\(post.video)"]
        if let details = post.details { parts.append("↳ Reply 2 (description):\n\(details)") }
        return parts.joined(separator: "\n\n")
    }

    private func results(_ outcome: ShareOutcome) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(outcome.records.enumerated()), id: \.offset) { _, record in
                HStack {
                    Label(record.targetDescription, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    Spacer()
                    if let link = record.permalink ?? record.driveLink {
                        Button("Copy link") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(link, forType: .string)
                        }
                        if let url = URL(string: link) { Link("Open", destination: url) }
                    }
                }
            }
            ForEach(Array(outcome.failures.enumerated()), id: \.offset) { _, failure in
                VStack(alignment: .leading) {
                    Label(failure.target.displayName, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                    Text(failure.message).font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
    }

    // MARK: Actions

    private func loadChannels(refresh: Bool = false) async {
        loadingChannels = true
        defer { loadingChannels = false }
        error = nil
        do {
            channels = try await model.channels(for: destination, refresh: refresh)
            if selection.isEmpty, let recent = model.settings.recentTargets.first(where: { $0.destination == destination }),
               channels.contains(where: { $0.id == recent.channel }) || model.settings.isPinned(destination, recent.channel) {
                selection = [recent.channel]
            }
        } catch {
            channels = []
            self.error = error.localizedDescription
        }
    }

    private func share() async {
        error = nil
        do {
            if saveAsDefault, var rec = recording {
                if rec.title != title { rec.title = title; rec.titleIsCustom = true }
                if rec.summary != description { rec.summary = description; rec.summaryIsCustom = true }
                model.save(rec)
            }
            if needsExport {
                status = "Exporting video…"
                try await ProcessingPipeline.reexport(recordingID)
                onExported()
            }

            let service = model.shareService
            let targets: [ShareTarget]
            if replyingInThread {
                targets = [try await service.resolveTarget(destination: destination, channel: nil, thread: threadLink)]
            } else {
                // Keep the on-screen order: pinned first, then the list.
                let names = Dictionary(channels.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
                let ordered = model.settings.pins(for: destination).map(\.id) + channels.map(\.id)
                var seen = Set<String>()
                targets = ordered.filter { selection.contains($0) && seen.insert($0).inserted }.map { id in
                    ShareTarget(
                        destination: destination, channel: id,
                        channelName: names[id] ?? model.settings.pins(for: destination).first { $0.id == id }?.name
                    )
                }
            }

            status = resolvedMethod == .drive ? "Uploading to Google Drive…" : "Uploading…"
            let outcome = try await service.share(ShareRequest(
                recordingID: recordingID, targets: targets, method: method,
                title: title, description: description, includeChapters: includeChapters
            )) { progress in
                Task { @MainActor in
                    switch progress {
                    case .uploadingToDrive: status = "Uploading to Google Drive…"
                    case .posting(let target): status = "Posting to \(target.channelName ?? target.channel)…"
                    }
                }
            }
            for target in targets where !outcome.failures.contains(where: { $0.target == target }) {
                model.settings.remember(target)
            }
            model.reload()
            status = nil
            self.outcome = outcome
        } catch {
            status = nil
            self.error = error.localizedDescription
        }
    }
}
