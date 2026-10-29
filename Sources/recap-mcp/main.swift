import Foundation
import MCP
import RecapCore

// Recap's MCP server. Claude Desktop / Claude Code launch it over stdio and
// get tools to read recordings and post them to Slack, Google Chat or Discord.
// It shares the library, settings and Keychain entries with the Recap app.

let library = LibraryStore()
let settingsStore = SettingsStore()
let secrets = Secrets.standard()

let server = Server(
    name: "recap",
    version: "0.1.0",
    title: "Recap screen recorder",
    instructions: """
    Recap records screen + camera videos on this Mac. Recordings are addressed by id, \
    an id prefix, or "latest". Typical flow: list_recordings or get_recording("latest") → \
    generate_title_summary (or read get_transcript and write the title/description yourself) → \
    share_recording. To reply in an existing thread, pass the thread's link as `thread`. \
    Confirm the destination with the user before sharing; posts appear under their name.
    """,
    capabilities: .init(tools: .init(listChanged: false))
)

// MARK: - Schema helpers

func schema(_ properties: [String: Value], required: [String] = []) -> Value {
    .object([
        "type": "object",
        "properties": .object(properties),
        "required": .array(required.map { .string($0) }),
        "additionalProperties": false,
    ])
}

func prop(_ type: String, _ description: String, enum values: [String]? = nil) -> Value {
    var p: [String: Value] = ["type": .string(type), "description": .string(description)]
    if let values { p["enum"] = .array(values.map { .string($0) }) }
    return .object(p)
}

let idProp = prop("string", "Recording id, unique id prefix, or \"latest\".")

let tools: [Tool] = [
    Tool(
        name: "list_recordings",
        description: "List recent recordings, newest first, with id, title, date, duration and whether they've been shared.",
        inputSchema: schema(["limit": prop("integer", "Max recordings to return (default 20).")]),
        annotations: .init(readOnlyHint: true)
    ),
    Tool(
        name: "get_recording",
        description: "Get a recording's title, summary, chapters, file path, size and share history.",
        inputSchema: schema(["id": idProp], required: ["id"]),
        annotations: .init(readOnlyHint: true)
    ),
    Tool(
        name: "get_transcript",
        description: "Get a recording's transcript, on the edited timeline (trims and cuts applied).",
        inputSchema: schema([
            "id": idProp,
            "timestamps": prop("boolean", "Prefix each sentence with [m:ss] (default true)."),
        ], required: ["id"]),
        annotations: .init(readOnlyHint: true)
    ),
    Tool(
        name: "generate_title_summary",
        description: "Generate a title, description and chapters from the transcript with the Claude API and save them to the recording. Doesn't overwrite a title or summary the user typed unless overwrite_custom is true.",
        inputSchema: schema([
            "id": idProp,
            "instructions": prop("string", "Extra guidance, e.g. audience or tone."),
            "save": prop("boolean", "Save to the recording (default true)."),
            "overwrite_custom": prop("boolean", "Replace a user-edited title/summary (default false)."),
        ], required: ["id"]),
        annotations: .init(readOnlyHint: false, idempotentHint: false, openWorldHint: true)
    ),
    Tool(
        name: "update_recording",
        description: "Set a recording's title and/or summary (description).",
        inputSchema: schema([
            "id": idProp,
            "title": prop("string", "New title."),
            "summary": prop("string", "New description."),
        ], required: ["id"]),
        annotations: .init(readOnlyHint: false, idempotentHint: true)
    ),
    Tool(
        name: "list_destinations",
        description: "List the Slack channels, Google Chat spaces and Discord webhooks the user can share to.",
        inputSchema: schema([:]),
        annotations: .init(readOnlyHint: true, openWorldHint: true)
    ),
    Tool(
        name: "share_recording",
        description: """
        Post a recording to Slack, Google Chat or Discord as the user, with its title and description. \
        Small videos are uploaded into the chat; videos over the destination's limit go to Google Drive \
        and the post links to them (method "auto"). Pass a thread link in `thread` to reply in that thread.
        """,
        inputSchema: schema([
            "id": idProp,
            "destination": prop("string", "Where to post. Optional if `channel` or `thread` is a link.", enum: DestinationKind.allCases.map(\.rawValue)),
            "channel": prop("string", "Slack channel name (#eng) or ID, Google Chat space name or spaces/ID, or Discord webhook name. A channel link also works."),
            "thread": prop("string", "Link to a message/thread to reply in (Slack permalink, Google Chat thread link, Discord thread link), or a Slack thread ts."),
            "method": prop("string", "auto (default): direct upload if it fits, else Drive. direct: always upload. drive: always link.", enum: ShareMethod.allCases.map(\.rawValue)),
            "title": prop("string", "Override the title for this post."),
            "description": prop("string", "Override the description for this post."),
            "include_chapters": prop("boolean", "Include chapter list (default true)."),
        ], required: ["id"]),
        annotations: .init(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true)
    ),
]

// MARK: - Handlers

func json(_ value: Any) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
        return "\(value)"
    }
    return String(decoding: data, as: UTF8.self)
}

func describe(_ r: Recording, detailed: Bool) -> [String: Any] {
    var d: [String: Any] = [
        "id": r.id,
        "title": r.title,
        "created_at": r.createdAt.ISO8601Format(),
        "duration": TimeFormat.clock(r.editedDuration > 0 ? r.editedDuration : r.rawDuration),
        "status": r.status.rawValue,
        "shared": !r.shares.isEmpty,
    ]
    guard detailed else { return d }
    d["summary"] = r.summary
    d["chapters"] = r.chapters.map { ["start": TimeFormat.clock($0.start), "title": $0.title] }
    d["has_transcript"] = r.transcript != nil
    if let url = library.shareableVideoURL(for: r.id) {
        d["file"] = url.path
        d["size_bytes"] = library.fileSize(url)
    }
    d["shares"] = r.shares.map { s -> [String: Any] in
        var e: [String: Any] = [
            "destination": s.destination.rawValue, "target": s.targetDescription,
            "method": s.method.rawValue, "shared_at": s.sharedAt.ISO8601Format(),
        ]
        if let p = s.permalink { e["permalink"] = p }
        if let l = s.driveLink { e["drive_link"] = l }
        return e
    }
    if let error = r.lastError { d["last_error"] = error }
    return d
}

func handle(_ name: String, _ args: [String: Value]) async throws -> String {
    func string(_ key: String) -> String? {
        guard let s = args[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }
    func bool(_ key: String, default value: Bool) -> Bool { args[key]?.boolValue ?? value }
    let settings = settingsStore.load()

    switch name {
    case "list_recordings":
        let limit = args["limit"]?.intValue ?? args["limit"]?.doubleValue.map { Int($0) } ?? 20
        return json(try library.list().prefix(max(1, limit)).map { describe($0, detailed: false) })

    case "get_recording":
        return json(describe(try library.resolve(string("id") ?? "latest"), detailed: true))

    case "get_transcript":
        let r = try library.resolve(string("id") ?? "latest")
        guard let transcript = r.transcript else { throw SummarizerError.noTranscript }
        return bool("timestamps", default: true)
            ? transcript.timestampedText(edits: r.edits)
            : transcript.remapped(to: r.edits).plainText

    case "generate_title_summary":
        var r = try library.resolve(string("id") ?? "latest")
        let key = try secrets.require(.anthropicAPIKey, hint: "Add an Anthropic API key in Recap → Settings → AI")
        let summarizer = Summarizer(client: ClaudeClient(apiKey: key, model: settings.claudeModel))
        let extra = [settings.summaryInstructions, string("instructions") ?? ""].filter { !$0.isEmpty }.joined(separator: "\n")
        let summary = try await summarizer.summarize(r, instructions: extra)
        if bool("save", default: true) {
            r.apply(summary, overwriteCustom: bool("overwrite_custom", default: false))
            try library.save(r)
        }
        return json([
            "title": summary.title, "summary": summary.summary, "key_points": summary.keyPoints,
            "chapters": summary.chapters.map { ["start": TimeFormat.clock($0.start), "title": $0.title] },
            "saved": bool("save", default: true),
        ])

    case "update_recording":
        let r = try library.resolve(string("id") ?? "latest")
        let updated = try library.update(r.id) { rec in
            if let t = string("title") { rec.title = t; rec.titleIsCustom = true }
            if let s = args["summary"]?.stringValue { rec.summary = s; rec.summaryIsCustom = true }
        }
        return json(describe(updated, detailed: true))

    case "list_destinations":
        let d = await ShareService(library: library, settings: settings, secrets: secrets).listDestinations()
        var out: [String: Any] = ["discord_webhooks": d.discord]
        out["slack_channels"] = d.slack.map { $0.map { ["id": $0.id, "name": $0.name] } } ?? "not connected"
        out["google_chat_spaces"] = d.googleChat.map { $0.map { ["id": $0.id, "name": $0.name] } } ?? "not connected"
        if !d.errors.isEmpty { out["errors"] = d.errors }
        out["recent_targets"] = settings.recentTargets.map { ["destination": $0.destination.rawValue, "channel": $0.channelName ?? $0.channel] }
        return json(out)

    case "share_recording":
        let r = try library.resolve(string("id") ?? "latest")
        let service = ShareService(library: library, settings: settings, secrets: secrets)
        let target = try await service.resolveTarget(
            destination: string("destination").flatMap(DestinationKind.init(rawValue:)),
            channel: string("channel"),
            thread: string("thread")
        )
        let method = string("method").flatMap(ShareMethod.init(rawValue:)) ?? settings.defaultShareMethod
        let record = try await service.share(ShareRequest(
            recordingID: r.id, target: target, method: method,
            title: string("title"), description: args["description"]?.stringValue,
            includeChapters: bool("include_chapters", default: true)
        ))
        var updated = settingsStore.load()
        updated.remember(target)
        try? settingsStore.save(updated)
        var out: [String: Any] = ["posted_to": record.targetDescription, "method": record.method.rawValue]
        if let p = record.permalink { out["permalink"] = p }
        if let l = record.driveLink { out["drive_link"] = l }
        return json(out)

    default:
        throw MCPError.methodNotFound("Unknown tool \(name)")
    }
}

await server.withMethodHandler(ListTools.self) { _ in .init(tools: tools) }

await server.withMethodHandler(CallTool.self) { params in
    do {
        let text = try await handle(params.name, params.arguments ?? [:])
        return .init(content: [.text(text: text, annotations: nil, _meta: nil)], isError: false)
    } catch {
        return .init(content: [.text(text: error.localizedDescription, annotations: nil, _meta: nil)], isError: true)
    }
}

try await server.start(transport: StdioTransport())
await server.waitUntilCompleted()
