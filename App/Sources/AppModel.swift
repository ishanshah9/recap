import Foundation
import Observation
import RecapCore
import UserNotifications

/// App-wide state: the library, settings, and the recorder.
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    let library = LibraryStore()
    let settingsStore = SettingsStore()
    let secrets: SecretStore = Secrets.standard()
    let recorder = RecordingCoordinator()

    private(set) var recordings: [Recording] = []
    var settings: RecapSettings {
        didSet {
            try? settingsStore.save(settings)
            if settings.cameraEffects != oldValue.cameraEffects { recorder.camera.effects = settings.cameraEffects }
        }
    }
    /// Recording ids currently being transcribed/exported/summarized, with a status line.
    var processing: [String: String] = [:]
    var lastError: String?

    private var watcher: DispatchSourceFileSystemObject?

    private init() {
        settings = settingsStore.load()
        recorder.camera.effects = settings.cameraEffects
        watchLibrary()
    }

    func reload() {
        recordings = (try? library.list()) ?? []
    }

    func recording(_ id: String) -> Recording? {
        recordings.first { $0.id == id } ?? (try? library.load(id))
    }

    /// Saves and refreshes the in-memory copy.
    func save(_ recording: Recording) {
        do {
            try library.save(recording)
            if let i = recordings.firstIndex(where: { $0.id == recording.id }) {
                recordings[i] = recording
            } else {
                reload()
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func delete(_ id: String) {
        try? library.delete(id)
        reload()
    }

    /// Recordings left mid-processing by a quit or crash get processed again.
    /// One that was cut off while recording is saved up to that point.
    func resumeInterruptedProcessing() {
        for rec in recordings where processing[rec.id] == nil {
            let hasVideo = FileManager.default.fileExists(atPath: library.rawVideoURL(for: rec.id).path)
            switch rec.status {
            case .processing where hasVideo && rec.rawDuration > 0:
                ProcessingPipeline.run(recordingID: rec.id)
            case .recording:
                Task { await recover(rec) }
            default:
                break
            }
        }
    }

    private func recover(_ interrupted: Recording) async {
        var rec = interrupted
        if let duration = await VideoExporter.playableDuration(of: library.rawVideoURL(for: rec.id)) {
            rec.rawDuration = duration
            rec.status = .processing
            save(rec)
            ProcessingPipeline.run(recordingID: rec.id)
        } else {
            rec.status = .failed
            rec.lastError = "Recap quit before this recording finished."
            save(rec)
        }
    }

    /// Channels/spaces per destination, cached for the session because
    /// people can belong to hundreds of Google Chat spaces.
    private(set) var channelCache: [DestinationKind: [ChatChannel]] = [:]

    func channels(for destination: DestinationKind, refresh: Bool = false) async throws -> [ChatChannel] {
        if !refresh, let cached = channelCache[destination] { return cached }
        let channels: [ChatChannel]
        switch destination {
        case .slack:
            guard let token = secrets.get(.slackUserToken) else { return [] }
            channels = try await SlackClient(token: token).listChannels()
        case .googleChat:
            channels = try await GoogleChatClient(tokens: GoogleTokenProvider(secrets: secrets)).listSpaces()
        case .discord:
            channels = settings.discordWebhooks.map { ChatChannel(id: $0.name, name: $0.name) }
        }
        if destination != .discord { channelCache[destination] = channels }
        return channels
    }

    var shareService: ShareService {
        ShareService(library: library, settings: settings, secrets: secrets)
    }

    var summarizer: Summarizer? {
        guard let key = secrets.get(.anthropicAPIKey), !key.isEmpty else { return nil }
        return Summarizer(client: ClaudeClient(apiKey: key, model: settings.claudeModel))
    }

    func notify(_ title: String, _ body: String) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    /// Picks up changes the MCP server makes (new titles, share records).
    private func watchLibrary() {
        try? FileManager.default.createDirectory(at: library.root, withIntermediateDirectories: true)
        let fd = open(library.root.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.reload() }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        watcher = source
    }
}
