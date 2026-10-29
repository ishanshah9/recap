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
    @State private var channelID: String?
    @State private var channelFilter = ""
    @State private var threadLink = ""
    @State private var method: ShareMethod = .auto
    @State private var title = ""
    @State private var description = ""
    @State private var includeChapters = true
    @State private var saveAsDefault = true
    @State private var loadingChannels = false
    @State private var status: String?
    @State private var result: ShareRecord?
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
            } else if let result {
                success(result)
            } else {
                form
            }
        }
        .padding(20)
        .frame(width: 560)
        .task {
            if let rec = recording {
                title = rec.title
                description = rec.summary
            }
            if let recent = model.settings.recentTargets.first(where: { configured.contains($0.destination) }) {
                destination = recent.destination
                channelID = recent.channel
            } else if let first = configured.first {
                destination = first
            }
            method = model.settings.defaultShareMethod
            await loadChannels()
        }
        .onChange(of: destination) {
            channelID = nil
            Task { await loadChannels() }
        }
        .onChange(of: threadLink) {
            // A pasted thread link picks its destination and channel.
            guard let link = parsedThread, configured.contains(link.destination) else { return }
            if destination != link.destination { destination = link.destination }
            if link.destination != .discord { channelID = link.channel }
        }
    }

    // MARK: Form

    private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Destination", selection: $destination) {
                ForEach(configured, id: \.self) { Text($0.displayName).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            channelPicker

            TextField("Reply in a thread — paste a message or thread link (optional)", text: $threadLink)
                .textFieldStyle(.roundedBorder)
            if !threadLink.isEmpty, parsedThread == nil, destination != .slack || Double(threadLink) == nil {
                Text("That doesn't look like a \(destination.displayName) link.").font(.caption).foregroundStyle(.orange)
            }

            Divider()

            TextField("Title", text: $title).textFieldStyle(.roundedBorder).font(.headline)
            TextEditor(text: $description)
                .frame(height: 110)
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
                .frame(maxHeight: 140)
            }

            if let error {
                Text(error).foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if let status { ProgressView().controlSize(.small); Text(status).foregroundStyle(.secondary) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Share") { Task { await share() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(status != nil || (channelID == nil && parsedThread == nil) || title.isEmpty)
            }
        }
    }

    @ViewBuilder private var channelPicker: some View {
        let filtered = channelFilter.isEmpty ? channels : channels.filter { $0.name.localizedCaseInsensitiveContains(channelFilter) }
        HStack {
            if destination != .discord {
                TextField("Filter", text: $channelFilter).textFieldStyle(.roundedBorder).frame(width: 140)
            }
            Picker(destination == .googleChat ? "Space" : destination == .discord ? "Webhook" : "Channel", selection: $channelID) {
                Text("Choose…").tag(String?.none)
                ForEach(filtered) { c in
                    Text(c.isPrivate && destination == .slack ? "🔒 \(c.name)" : c.name).tag(Optional(c.id))
                }
            }
            if loadingChannels { ProgressView().controlSize(.small) }
        }
    }

    private var methodExplanation: String {
        let size = ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
        let limit = ByteCountFormatter.string(fromByteCount: model.settings.directUploadLimit(for: destination), countStyle: .file)
        switch (method, resolvedMethod) {
        case (.auto, .direct): return "\(size) fits \(destination.displayName)'s \(limit) limit, so it will be uploaded into the chat."
        case (.auto, _): return "\(size) is over \(destination.displayName)'s \(limit) limit, so it goes to Google Drive and the post links to it."
        case (.direct, _): return "Uploads the \(size) video into the chat."
        case (.drive, _): return "Uploads to Google Drive (\(model.settings.driveLinkAccess.rawValue) link) and posts the link."
        }
    }

    private var previewText: String {
        MessageFormatter.text(
            destination: destination, title: title, description: description,
            chapters: includeChapters ? (recording?.chapters ?? []) : [],
            duration: recording?.editedDuration ?? 0,
            driveLink: resolvedMethod == .drive ? "https://drive.google.com/…" : nil
        )
    }

    private func success(_ record: ShareRecord) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Posted to \(record.targetDescription)", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.headline)
            if let link = record.permalink ?? record.driveLink {
                HStack {
                    Text(link).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(link, forType: .string)
                    }
                    if let url = URL(string: link) { Link("Open", destination: url) }
                }
            }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
    }

    // MARK: Actions

    private func loadChannels() async {
        loadingChannels = true
        defer { loadingChannels = false }
        error = nil
        do {
            switch destination {
            case .slack:
                guard let token = model.secrets.get(.slackUserToken) else { channels = []; return }
                channels = try await SlackClient(token: token).listChannels()
            case .googleChat:
                channels = try await GoogleChatClient(tokens: GoogleTokenProvider(secrets: model.secrets)).listSpaces()
            case .discord:
                channels = model.settings.discordWebhooks.map { ChatChannel(id: $0.name, name: $0.name) }
                if channelID == nil, channels.count == 1 { channelID = channels[0].id }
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
            var target = try await service.resolveTarget(
                destination: destination,
                channel: channelID,
                thread: threadLink.isEmpty ? nil : threadLink
            )
            if target.channelName == nil { target.channelName = channels.first { $0.id == target.channel }?.name }

            status = resolvedMethod == .drive ? "Uploading to Google Drive…" : "Uploading…"
            let record = try await service.share(ShareRequest(
                recordingID: recordingID, target: target, method: method,
                title: title, description: description, includeChapters: includeChapters
            )) { progress in
                Task { @MainActor in
                    status = progress == .uploadingToDrive ? "Uploading to Google Drive…" : "Posting…"
                }
            }
            model.settings.remember(target)
            model.reload()
            status = nil
            result = record
        } catch {
            status = nil
            self.error = error.localizedDescription
        }
    }
}
