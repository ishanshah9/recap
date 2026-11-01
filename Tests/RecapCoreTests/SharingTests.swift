import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import RecapCore

/// Records requests and replies from a queue of canned responses keyed by URL substring.
final class MockTransport: HTTPTransport, @unchecked Sendable {
    struct Sent {
        var request: URLRequest
        var body: Data
    }

    private let lock = NSLock()
    private(set) var sent: [Sent] = []
    private var routes: [(match: String, status: Int, headers: [String: String], body: Any)] = []

    func on(_ match: String, status: Int = 200, headers: [String: String] = [:], json body: Any) {
        routes.append((match, status, headers, body))
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try reply(request, body: request.httpBody ?? Data())
    }

    func upload(_ request: URLRequest, fromFile file: URL) async throws -> (Data, HTTPURLResponse) {
        try reply(request, body: try Data(contentsOf: file))
    }

    private func reply(_ request: URLRequest, body: Data) throws -> (Data, HTTPURLResponse) {
        try lock.withLock {
            sent.append(Sent(request: request, body: body))
            let url = request.url!.absoluteString
            guard let i = routes.firstIndex(where: { url.contains($0.match) }) else {
                throw HTTPError.api(service: "mock", message: "no route for \(url)")
            }
            let route = routes.remove(at: i)
            let data = try JSONSerialization.data(withJSONObject: route.body)
            let response = HTTPURLResponse(url: request.url!, statusCode: route.status, httpVersion: nil, headerFields: route.headers)!
            return (data, response)
        }
    }

    func json(_ i: Int) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: sent[i].body)) as? [String: Any] ?? [:]
    }

    func form(_ i: Int) -> [String: String] {
        let s = String(decoding: sent[i].body, as: UTF8.self)
        var out: [String: String] = [:]
        for pair in s.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? String($0) }
            if kv.count == 2 { out[kv[0]] = kv[1] }
        }
        return out
    }
}

func tempLibrary() throws -> LibraryStore {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("recap-tests-\(UUID().uuidString)")
    return LibraryStore(root: dir)
}

/// A recording with a fake video file of `size` bytes and a short transcript.
func makeRecording(in library: LibraryStore, size: Int, export: Bool = true) throws -> Recording {
    var rec = try library.create(script: nil)
    rec.status = .ready
    rec.rawDuration = 75
    rec.title = "Onboarding flow walkthrough"
    rec.summary = "I walk through the new onboarding flow."
    rec.chapters = [Chapter(start: 0, title: "Intro"), Chapter(start: 42, title: "Checklist")]
    rec.transcript = words([("Hi", 0.2, 0.4), ("team.", 0.5, 0.8)])
    try library.save(rec)
    let url = export ? library.exportedVideoURL(for: rec.id) : library.rawVideoURL(for: rec.id)
    try Data(repeating: 7, count: size).write(to: url)
    return rec
}

@Suite struct ChatLinkParserTests {
    @Test func slackPermalinks() {
        let top = ChatLinkParser.parse("https://acme.slack.com/archives/C024BE91L/p1700000000123456")
        #expect(top == ParsedChatLink(destination: .slack, channel: "C024BE91L", thread: "1700000000.123456"))

        let reply = ChatLinkParser.parse("https://acme.slack.com/archives/C024BE91L/p1700000555000100?thread_ts=1700000000.123456&cid=C024BE91L")
        #expect(reply?.thread == "1700000000.123456")

        let channel = ChatLinkParser.parse("https://acme.slack.com/archives/C024BE91L")
        #expect(channel?.channel == "C024BE91L")
        #expect(channel?.thread == nil)
    }

    @Test func googleChatLinks() {
        #expect(ChatLinkParser.parse("https://chat.google.com/room/AAAAbcd/XyZ123?cls=7")
            == ParsedChatLink(destination: .googleChat, channel: "spaces/AAAAbcd", thread: "spaces/AAAAbcd/threads/XyZ123"))
        #expect(ChatLinkParser.parse("https://mail.google.com/chat/u/0/#chat/space/AAAAbcd/XyZ123")?.thread
            == "spaces/AAAAbcd/threads/XyZ123")
        #expect(ChatLinkParser.parse("spaces/AAAAbcd")?.thread == nil)
    }

    @Test func discordLinks() {
        let p = ChatLinkParser.parse("https://discord.com/channels/111/222/333")
        #expect(p?.destination == .discord)
        #expect(p?.thread == "222")
        #expect(p?.guildID == "111")
    }

    @Test func rejectsOtherURLs() {
        #expect(ChatLinkParser.parse("https://example.com/archives/C1/p1") == nil)
        #expect(ChatLinkParser.parse("not a link") == nil)
    }
}

@Suite struct MessageFormatterTests {
    @Test func threadIsBoldTitleThenVideoThenDetails() {
        let chapters = [Chapter(start: 0, title: "Intro"), Chapter(start: 65, title: "Demo")]
        let slack = MessageFormatter.thread(destination: .slack, title: "Billing *fix*", description: "D", chapters: chapters, duration: 125, driveLink: "https://drive/x")
        #expect(slack.title == "*Billing fix*")
        #expect(slack.video == "▶️ <https://drive/x|Watch on Google Drive> · 2:05")
        #expect(slack.details == "D\n\n*Chapters*\n0:00  Intro\n1:05  Demo")

        let discord = MessageFormatter.thread(destination: .discord, title: "T", description: " ", chapters: [], duration: 5, driveLink: nil)
        #expect(discord.title == "**T**")
        #expect(discord.video == "🎬 Video · 0:05")
        #expect(discord.details == nil)
        #expect(discord.all.count == 2)
    }
}

@Suite struct ShareServiceTests {
    @Test func autoMethodPicksByLimit() {
        let s = RecapSettings()
        #expect(ShareService.resolve(.auto, size: 5_000_000, destination: .discord, settings: s) == .direct)
        #expect(ShareService.resolve(.auto, size: 50_000_000, destination: .discord, settings: s) == .drive)
        #expect(ShareService.resolve(.auto, size: 50_000_000, destination: .slack, settings: s) == .direct)
        #expect(ShareService.resolve(.direct, size: 5_000_000_000, destination: .slack, settings: s) == .direct)
    }

    @Test func slackNewThreadWithTitleVideoAndDescription() async throws {
        let library = try tempLibrary()
        let rec = try makeRecording(in: library, size: 1234)
        let http = MockTransport()
        http.on("chat.postMessage", json: ["ok": true, "ts": "1700000000.000100", "channel": "C024BE91L"])
        http.on("chat.getPermalink", json: ["ok": true, "permalink": "https://acme.slack.com/archives/C024BE91L/p1700000000000100"])
        http.on("files.getUploadURLExternal", json: ["ok": true, "upload_url": "https://files.slack.com/upload/v1/abc", "file_id": "F123"])
        http.on("files.slack.com/upload", json: [:])
        http.on("files.completeUploadExternal", json: ["ok": true, "files": [["id": "F123"]]])
        http.on("chat.postMessage", json: ["ok": true, "ts": "1700000000.000300", "channel": "C024BE91L"])
        http.on("chat.getPermalink", json: ["ok": true, "permalink": "x"])

        let service = ShareService(
            library: library, settings: RecapSettings(),
            secrets: MemorySecretStore([.slackUserToken: "xoxp-test"]), transport: http
        )
        let target = ShareTarget(destination: .slack, channel: "C024BE91L", channelName: "#eng")
        let record = try await service.share(ShareRequest(recordingID: rec.id, target: target, title: "Custom title")).records[0]

        #expect(record.method == .direct)
        #expect(record.permalink == "https://acme.slack.com/archives/C024BE91L/p1700000000000100")
        let urls = http.sent.map { $0.request.url!.lastPathComponent }
        #expect(urls == ["chat.postMessage", "chat.getPermalink", "files.getUploadURLExternal", "abc", "files.completeUploadExternal", "chat.postMessage", "chat.getPermalink"])

        // 1. The thread opens with the bold title only.
        let first = http.json(0)
        #expect(first["text"] as? String == "*Custom title*")
        #expect(first["thread_ts"] == nil)
        // 2. The video is uploaded as a reply.
        #expect(http.sent[0].request.value(forHTTPHeaderField: "Authorization") == "Bearer xoxp-test")
        #expect(http.form(2)["filename"] == "Custom title.mp4")
        #expect(http.sent[3].body.count == 1234)
        let complete = http.json(4)
        #expect(complete["thread_ts"] as? String == "1700000000.000100")
        #expect(complete["initial_comment"] as? String == "🎬 Video · 1:15")
        // 3. The description is a reply too, not part of the title.
        let details = http.json(5)
        #expect(details["thread_ts"] as? String == "1700000000.000100")
        #expect((details["text"] as? String)?.hasPrefix("I walk through the new onboarding flow.") == true)

        let saved = try library.load(rec.id)
        #expect(saved.shares.count == 1)
        #expect(saved.shares[0].targetDescription == "Slack #eng")
    }

    @Test func largeDiscordVideoGoesThroughDrive() async throws {
        let library = try tempLibrary()
        let rec = try makeRecording(in: library, size: 20_000)
        var settings = RecapSettings()
        settings.directUploadLimits[.discord] = 10_000
        settings.driveLinkAccess = .domain
        settings.driveDomain = "acme.com"
        settings.discordDisplayName = "Ishan"
        settings.discordWebhooks = [DiscordWebhook(name: "eng")]

        let http = MockTransport()
        http.on("oauth2.googleapis.com/token", json: ["access_token": "ya29.x", "expires_in": 3600])
        http.on("upload/drive/v3/files", headers: ["Location": "https://www.googleapis.com/upload/drive/v3/files?upload_id=S1"], json: [:])
        http.on("upload_id=S1", json: ["id": "D1", "webViewLink": "https://drive.google.com/file/d/D1/view"])
        http.on("files/D1/permissions", json: ["id": "p"])
        http.on("discord.com/api/webhooks/1/tok", json: ["channel_id": "500", "guild_id": "G1"])  // thread check
        for id in ["M1", "M2", "M3"] {
            http.on("discord.com/api/webhooks/1/tok?wait=true&thread_id=999", json: ["id": id, "channel_id": "999"])
            http.on("discord.com/api/webhooks/1/tok", json: ["channel_id": "500", "guild_id": "G1"])  // permalink
        }

        let secrets = MemorySecretStore([
            .googleRefreshToken: "1//r", .googleClientID: "cid",
            .discordWebhook(name: "eng"): "https://discord.com/api/webhooks/1/tok",
        ])
        let service = ShareService(library: library, settings: settings, secrets: secrets, transport: http)
        let target = try await service.resolveTarget(destination: .discord, channel: "ENG", thread: "https://discord.com/channels/G1/999")
        let record = try await service.share(ShareRequest(recordingID: rec.id, target: target)).records[0]

        #expect(record.method == .drive)
        #expect(record.driveLink == "https://drive.google.com/file/d/D1/view")
        #expect(record.permalink == "https://discord.com/channels/G1/999/M1")

        let permission = http.sent.firstIndex { $0.request.url!.absoluteString.contains("permissions") }!
        #expect(http.json(permission)["domain"] as? String == "acme.com")

        let posts = http.sent.filter { $0.request.url!.absoluteString.contains("wait=true") }
            .map { String(decoding: $0.body, as: UTF8.self) }
        #expect(posts.count == 3)
        #expect(posts.allSatisfy { $0.contains(#""username":"Ishan""#) })
        #expect(posts[0].contains(#""content":"**Onboarding flow walkthrough**""#))
        #expect(posts[1].contains("Watch on Google Drive](https://drive.google.com/file/d/D1/view)"))
        #expect(!posts[1].contains("files[0]"))  // link only, no attachment
        #expect(posts[2].contains("I walk through the new onboarding flow."))
    }

    @Test func directOverLimitIsRejected() async throws {
        let library = try tempLibrary()
        let rec = try makeRecording(in: library, size: 20_000)
        var settings = RecapSettings()
        settings.directUploadLimits[.googleChat] = 1000
        let service = ShareService(library: library, settings: settings, secrets: MemorySecretStore(), transport: MockTransport())
        await #expect(throws: ShareError.self) {
            try await service.share(ShareRequest(
                recordingID: rec.id, target: ShareTarget(destination: .googleChat, channel: "spaces/A"), method: .direct
            ))
        }
    }

    @Test func googleChatReplyInExistingThread() async throws {
        let library = try tempLibrary()
        let rec = try makeRecording(in: library, size: 500)
        let http = MockTransport()
        http.on("oauth2.googleapis.com/token", json: ["access_token": "ya29.x", "expires_in": 3600])
        http.on("attachments:upload", json: ["attachmentDataRef": ["resourceName": "R1"]])
        for m in ["M1", "M2", "M3"] {
            http.on("spaces/AAA/messages", json: ["name": "spaces/AAA/messages/\(m)", "thread": ["name": "spaces/AAA/threads/T1"]])
        }
        let service = ShareService(
            library: library, settings: RecapSettings(),
            secrets: MemorySecretStore([.googleRefreshToken: "r", .googleClientID: "c"]), transport: http
        )
        let target = try await service.resolveTarget(destination: nil, channel: nil, thread: "https://chat.google.com/room/AAA/T1")
        let record = try await service.share(ShareRequest(recordingID: rec.id, target: target)).records[0]
        #expect(record.permalink == "https://chat.google.com/room/AAA/T1")

        let posts = http.sent.indices.filter { http.sent[$0].request.url!.path.hasSuffix("/messages") }
        #expect(posts.count == 3)
        for i in posts {
            #expect((http.json(i)["thread"] as? [String: Any])?["name"] as? String == "spaces/AAA/threads/T1")
        }
        #expect(http.json(posts[0])["text"] as? String == "*Onboarding flow walkthrough*")
        #expect(((http.json(posts[1])["attachment"] as? [[String: Any]])?.first?["attachmentDataRef"] as? [String: Any])?["resourceName"] as? String == "R1")
        #expect((http.json(posts[2])["text"] as? String)?.hasPrefix("I walk through") == true)
    }

    @Test func infersTheOnlyConfiguredDestination() async throws {
        var settings = RecapSettings()
        settings.discordWebhooks = [DiscordWebhook(name: "eng")]
        let service = ShareService(library: try tempLibrary(), settings: settings, secrets: MemorySecretStore(), transport: MockTransport())
        #expect(service.configuredDestinations == [.discord])
        let target = try await service.resolveTarget(destination: nil, channel: nil, thread: nil)
        #expect(target.destination == .discord && target.channel == "eng")
    }

    @Test func resolvesSlackChannelByName() async throws {
        let http = MockTransport()
        http.on("users.conversations", json: [
            "ok": true,
            "channels": [["id": "C1", "name": "general"], ["id": "C2", "name": "eng", "is_private": true]],
            "response_metadata": ["next_cursor": ""],
        ])
        let service = ShareService(
            library: try tempLibrary(), settings: RecapSettings(),
            secrets: MemorySecretStore([.slackUserToken: "x"]), transport: http
        )
        let target = try await service.resolveTarget(destination: .slack, channel: "#eng", thread: "https://acme.slack.com/archives/C2/p1700000000123456")
        #expect(target == ShareTarget(destination: .slack, channel: "C2", channelName: "#eng", thread: "1700000000.123456"))
    }
}

@Suite struct SummarizerTests {
    @Test func requestShapeAndParsing() async throws {
        let library = try tempLibrary()
        var rec = try makeRecording(in: library, size: 10)
        rec.script = "Hi team."
        let http = MockTransport()
        let structured = #"{"title":"Onboarding checklist demo","summary":"I show the checklist.","key_points":["Ship Friday"],"chapters":[{"start_seconds":0,"title":"Intro"},{"start_seconds":999,"title":"Late"}]}"#
        http.on("api.anthropic.com/v1/messages", json: [
            "stop_reason": "end_turn",
            "content": [["type": "text", "text": structured]],
        ])
        let summary = try await Summarizer(client: ClaudeClient(apiKey: "sk-test", transport: http))
            .summarize(rec, instructions: "Audience: design team")

        let req = http.sent[0].request
        #expect(req.value(forHTTPHeaderField: "x-api-key") == "sk-test")
        #expect(req.value(forHTTPHeaderField: "anthropic-version") == "2026-10-21")
        #expect(req.value(forHTTPHeaderField: "anthropic-beta") == "server-side-fallback-2026-07-01")
        let body = http.json(0)
        #expect(body["model"] as? String == "claude-opus-5-5")
        #expect(body["fallbacks"] as? String == "default")
        #expect(body["thinking"] == nil)
        #expect(body["temperature"] == nil)
        let output = body["output_config"] as? [String: Any]
        #expect(output?["effort"] as? String == "medium")
        #expect((output?["format"] as? [String: Any])?["type"] as? String == "json_schema")
        let user = ((body["messages"] as? [[String: Any]])?.first?["content"] as? String) ?? ""
        #expect(user.contains("<script>\nHi team.\n</script>"))
        #expect(user.contains("[0:00] Hi team."))
        #expect(user.contains("Audience: design team"))

        #expect(summary.title == "Onboarding checklist demo")
        #expect(summary.chapters.last?.start == 75)  // clamped to duration

        rec.titleIsCustom = true
        rec.apply(summary)
        #expect(rec.title == "Onboarding flow walkthrough")
        #expect(rec.summary == "I show the checklist.\n\n• Ship Friday")
    }

    @Test func refusalIsSurfaced() async throws {
        let library = try tempLibrary()
        let rec = try makeRecording(in: library, size: 10)
        let http = MockTransport()
        http.on("v1/messages", json: ["stop_reason": "refusal", "stop_details": ["category": "cyber"], "content": []])
        await #expect(throws: ClaudeClient.ClaudeError.self) {
            try await Summarizer(client: ClaudeClient(apiKey: "k", transport: http)).summarize(rec)
        }
    }
}

@Suite struct StorageTests {
    @Test func resolveByPrefixAndLatest() throws {
        let library = try tempLibrary()
        let a = try library.create()
        Thread.sleep(forTimeInterval: 0.01)
        var b = try library.create()
        b.createdAt = a.createdAt.addingTimeInterval(5)
        try library.save(b)
        #expect(try library.resolve("latest").id == b.id)
        #expect(try library.resolve(String(a.id.prefix(8))).id == a.id)
        #expect(throws: LibraryStore.Error.self) { try library.resolve("zzzz") }
    }

    @Test func shareableVideoPrefersExport() throws {
        let library = try tempLibrary()
        let rec = try makeRecording(in: library, size: 10, export: false)
        #expect(library.shareableVideoURL(for: rec.id)?.lastPathComponent == "raw.mov")
        try Data([1]).write(to: library.exportedVideoURL(for: rec.id))
        #expect(library.shareableVideoURL(for: rec.id)?.lastPathComponent == "final.mp4")
    }

    @Test func settingsRoundTripAndTolerateMissingKeys() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("recap-settings-\(UUID().uuidString).json")
        let store = SettingsStore(url: url)
        var s = RecapSettings()
        s.driveDomain = "acme.com"
        s.directUploadLimits[.discord] = 50_000_000
        s.remember(ShareTarget(destination: .slack, channel: "C1"))
        try store.save(s)
        #expect(store.load() == s)
        #expect(String(decoding: try Data(contentsOf: url), as: UTF8.self).contains(#""discord" : 50000000"#))

        try Data(#"{"claudeModel":"claude-sonnet-5-5"}"#.utf8).write(to: url)
        let partial = store.load()
        #expect(partial.claudeModel == "claude-sonnet-5-5")
        #expect(partial.directUploadLimit(for: .googleChat) == 200_000_000)
    }

    @Test func environmentSecretNames() {
        #expect(SecretKey.slackUserToken.environmentName == "RECAP_SLACK_USER_TOKEN")
        #expect(SecretKey.discordWebhook(name: "eng-updates").environmentName == "RECAP_DISCORD_WEBHOOK_ENG_UPDATES")
        let env = EnvironmentSecretStore(environment: ["RECAP_ANTHROPIC_API_KEY": "k"])
        #expect(env.get(.anthropicAPIKey) == "k")
    }
}

@Suite struct GoogleChatSpacesTests {
    func service(_ http: MockTransport, settings: RecapSettings = RecapSettings(), library: LibraryStore? = nil) throws -> ShareService {
        http.on("oauth2.googleapis.com/token", json: ["access_token": "ya29.x", "expires_in": 3600])
        return ShareService(
            library: try library ?? tempLibrary(), settings: settings,
            secrets: MemorySecretStore([.googleRefreshToken: "r", .googleClientID: "c"]), transport: http
        )
    }

    static var spaces: [String: Any] { [
        "spaces": [
            ["name": "spaces/DM1", "spaceType": "DIRECT_MESSAGE"],
            ["name": "spaces/ENG", "displayName": "Engineering", "spaceType": "SPACE"],
            ["name": "spaces/ENGL", "displayName": "Eng Leads", "spaceType": "SPACE"],
            ["name": "spaces/GRP", "displayName": "Launch crew", "spaceType": "GROUP_CHAT"],
            ["name": "spaces/DES", "displayName": "Design reviews", "spaceType": "SPACE"],
        ],
        "nextPageToken": "",
    ] }

    @Test func listsSpacesByKindThenName() async throws {
        let http = MockTransport()
        http.on("oauth2.googleapis.com/token", json: ["access_token": "ya29.x", "expires_in": 3600])
        http.on("chat.googleapis.com/v1/spaces", json: Self.spaces)
        let tokens = GoogleTokenProvider(secrets: MemorySecretStore([.googleRefreshToken: "r", .googleClientID: "c"]), transport: http)
        let spaces = try await GoogleChatClient(tokens: tokens, transport: http).listSpaces()
        #expect(spaces.map(\.name) == ["Design reviews", "Eng Leads", "Engineering", "Launch crew", "Direct message DM1"])
        #expect(spaces.map(\.kind) == ["Space", "Space", "Space", "Group chat", "Direct message"])
    }

    @Test func nameMatchingPrefersExactThenPinnedThenUnique() throws {
        let all = [
            ChatChannel(id: "spaces/ENG", name: "Engineering"),
            ChatChannel(id: "spaces/ENGL", name: "Eng Leads"),
            ChatChannel(id: "spaces/DES", name: "Design reviews"),
        ]
        #expect(try ShareService.match("engineering", in: all, label: "space").id == "spaces/ENG")
        #expect(try ShareService.match("design", in: all, label: "space").id == "spaces/DES")
        #expect(throws: ShareError.self) { try ShareService.match("eng", in: all, label: "space") }
        let pinned = [PinnedChannel(destination: .googleChat, id: "spaces/ENGL", name: "Eng Leads")]
        #expect(try ShareService.match("eng", in: all, pinned: pinned, label: "space").id == "spaces/ENGL")
        #expect(throws: ShareError.self) { try ShareService.match("marketing", in: all, label: "space") }
    }

    @Test func postsANewThreadInEachSpaceAndUploadsToDriveOnce() async throws {
        let library = try tempLibrary()
        let rec = try makeRecording(in: library, size: 5000)
        var settings = RecapSettings()
        settings.directUploadLimits[.googleChat] = 1000  // force Drive
        settings.driveDomain = "acme.com"
        let http = MockTransport()
        let service = try service(http, settings: settings, library: library)
        http.on("chat.googleapis.com/v1/spaces?", json: Self.spaces)
        http.on("upload/drive/v3/files", headers: ["Location": "https://www.googleapis.com/upload/drive/v3/files?upload_id=S1"], json: [:])
        http.on("upload_id=S1", json: ["id": "D1", "webViewLink": "https://drive.google.com/file/d/D1/view"])
        http.on("files/D1/permissions", json: [:])
        for _ in 0..<3 {
            http.on("spaces/ENG/messages", json: ["name": "spaces/ENG/messages/M1", "thread": ["name": "spaces/ENG/threads/T1"]])
            http.on("spaces/DES/messages", json: ["name": "spaces/DES/messages/M2", "thread": ["name": "spaces/DES/threads/T2"]])
        }

        let targets = try await service.resolveTargets(destination: .googleChat, channels: ["Engineering", "design"], thread: nil)
        #expect(targets.map(\.channel) == ["spaces/ENG", "spaces/DES"])
        let outcome = try await service.share(ShareRequest(recordingID: rec.id, targets: targets))

        #expect(outcome.failures.isEmpty)
        #expect(outcome.records.map(\.permalink) == ["https://chat.google.com/room/ENG/T1", "https://chat.google.com/room/DES/T2"])
        #expect(http.sent.filter { $0.request.url!.absoluteString.contains("uploadType=resumable") }.count == 1)

        let posts = http.sent.indices.filter { http.sent[$0].request.url!.path.hasSuffix("/messages") }
        #expect(posts.count == 6)
        for space in ["ENG", "DES"] {
            let mine = posts.filter { http.sent[$0].request.url!.path.contains("spaces/\(space)/") }
            #expect(mine.count == 3)
            // The bold title starts a new thread…
            let opener = http.json(mine[0])
            #expect(((opener["thread"] as? [String: Any])?["threadKey"] as? String)?.hasPrefix("recap-") == true)
            #expect(opener["text"] as? String == "*Onboarding flow walkthrough*")
            // …and the video link and description reply inside it.
            let thread = space == "ENG" ? "spaces/ENG/threads/T1" : "spaces/DES/threads/T2"
            for i in mine.dropFirst() {
                #expect((http.json(i)["thread"] as? [String: Any])?["name"] as? String == thread)
            }
            #expect((http.json(mine[1])["text"] as? String)?.contains("Watch on Google Drive") == true)
            #expect((http.json(mine[2])["text"] as? String)?.hasPrefix("I walk through") == true)
        }
        #expect(try library.load(rec.id).shares.count == 2)
    }

    @Test func oneFailingSpaceDoesNotStopTheOthers() async throws {
        let library = try tempLibrary()
        let rec = try makeRecording(in: library, size: 100)
        let http = MockTransport()
        let service = try service(http, library: library)
        http.on("spaces/A/attachments:upload", json: ["attachmentDataRef": ["resourceName": "R"]])
        http.on("spaces/A/messages", status: 403, json: ["error": ["message": "no permission"]])
        http.on("spaces/B/attachments:upload", json: ["attachmentDataRef": ["resourceName": "R"]])
        for _ in 0..<3 {
            http.on("spaces/B/messages", json: ["name": "spaces/B/messages/M", "thread": ["name": "spaces/B/threads/T"]])
        }
        let outcome = try await service.share(ShareRequest(recordingID: rec.id, targets: [
            ShareTarget(destination: .googleChat, channel: "spaces/A"),
            ShareTarget(destination: .googleChat, channel: "spaces/B"),
        ]))
        #expect(outcome.records.count == 1)
        #expect(outcome.failures.map(\.target.channel) == ["spaces/A"])
    }

    @Test func threadOnlyWithOneChannel() async throws {
        let service = try service(MockTransport())
        await #expect(throws: ShareError.self) {
            try await service.resolveTargets(destination: .googleChat, channels: ["spaces/A", "spaces/B"], thread: "spaces/A/threads/T")
        }
    }
}

@Suite struct PinTests {
    @Test func pinReorderAndUnpin() throws {
        var s = RecapSettings()
        for (id, name) in [("spaces/A", "Alpha"), ("spaces/B", "Beta"), ("spaces/C", "Gamma")] {
            s.setPinned(true, destination: .googleChat, channel: ChatChannel(id: id, name: name))
        }
        s.setPinned(true, destination: .slack, channel: ChatChannel(id: "C1", name: "#eng"))
        #expect(s.pins(for: .googleChat).map(\.name) == ["Alpha", "Beta", "Gamma"])

        s.movePins(for: .googleChat, fromOffsets: IndexSet(integer: 2), toOffset: 0)
        #expect(s.pins(for: .googleChat).map(\.name) == ["Gamma", "Alpha", "Beta"])
        s.movePin(.googleChat, "spaces/C", to: 2)
        #expect(s.pins(for: .googleChat).map(\.name) == ["Alpha", "Beta", "Gamma"])
        s.movePin(.googleChat, "spaces/A", to: 1)
        #expect(s.pins(for: .googleChat).map(\.name) == ["Beta", "Alpha", "Gamma"])

        s.setPinned(false, destination: .googleChat, channel: ChatChannel(id: "spaces/A", name: "Alpha"))
        #expect(s.pins(for: .googleChat).map(\.name) == ["Beta", "Gamma"])
        #expect(s.isPinned(.slack, "C1"))

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("recap-pins-\(UUID().uuidString).json")
        try SettingsStore(url: url).save(s)
        #expect(SettingsStore(url: url).load().pinnedChannels == s.pinnedChannels)
    }
}

@Suite struct GoogleChatSetupErrorTests {
    @Test func chatAppNotFoundBecomesInstructions() async throws {
        let library = try tempLibrary()
        let rec = try makeRecording(in: library, size: 100)
        let http = MockTransport()
        http.on("oauth2.googleapis.com/token", json: ["access_token": "ya29.x", "expires_in": 3600])
        http.on("spaces/A/messages", json: ["name": "spaces/A/messages/M", "thread": ["name": "spaces/A/threads/T"]])
        http.on("attachments:upload", status: 404, json: ["error": [
            "code": 404, "status": "NOT_FOUND",
            "message": "Google Chat app not found. To create a Chat app, you must turn on the Chat API and configure the app in the Google Cloud console.",
        ]])
        let service = ShareService(
            library: library, settings: RecapSettings(),
            secrets: MemorySecretStore([.googleRefreshToken: "r", .googleClientID: "c"]), transport: http
        )
        await #expect(throws: GoogleChatSetupError.chatAppNotConfigured) {
            try await service.share(ShareRequest(recordingID: rec.id, target: ShareTarget(destination: .googleChat, channel: "spaces/A")))
        }
    }
}

@Suite struct GoogleOAuthTests {
    @Test func appRedirectFromClientID() {
        #expect(GoogleOAuth.appRedirectScheme(clientID: "1234-abcd.apps.googleusercontent.com") == "com.googleusercontent.apps.1234-abcd")
        #expect(GoogleOAuth.appRedirectURI(clientID: " 1234-abcd.apps.googleusercontent.com\n") == "com.googleusercontent.apps.1234-abcd:/oauth2redirect/google")
        #expect(GoogleOAuth.appRedirectScheme(clientID: "not-a-client") == nil)
        #expect(GoogleOAuth.appRedirectScheme(clientID: ".apps.googleusercontent.com") == nil)
    }

    @Test func refreshUsesTheClientThatSignedIn() async throws {
        let http = MockTransport()
        http.on("oauth2.googleapis.com/token", json: ["access_token": "a1", "expires_in": 3600])
        // A stale custom client in Settings mustn't leak its secret into the built-in client's refresh.
        let secrets = MemorySecretStore([
            .googleRefreshToken: "r", .googleSignedInClientID: "1-built.apps.googleusercontent.com",
            .googleClientID: "2-custom.apps.googleusercontent.com", .googleClientSecret: "s3cret",
        ])
        #expect(try await GoogleTokenProvider(secrets: secrets, transport: http).accessToken() == "a1")
        #expect(http.form(0)["client_id"] == "1-built.apps.googleusercontent.com")
        #expect(http.form(0)["client_secret"] == nil)
    }

    @Test func publicClientExchangeSendsNoSecret() async throws {
        let http = MockTransport()
        http.on("oauth2.googleapis.com/token", json: ["access_token": "a", "refresh_token": "r", "expires_in": 3600])
        let tokens = try await GoogleOAuth(clientID: "1-x.apps.googleusercontent.com", clientSecret: nil, transport: http)
            .exchange(code: "c", redirectURI: "com.googleusercontent.apps.1-x:/oauth2redirect/google", codeVerifier: "v")
        #expect(tokens.refreshToken == "r")
        let form = http.form(0)
        #expect(form["client_secret"] == nil)
        #expect(form["code_verifier"] == "v")
        #expect(form["redirect_uri"] == "com.googleusercontent.apps.1-x:/oauth2redirect/google")
    }
}
