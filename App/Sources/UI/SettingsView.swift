import RecapCore
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            AccountsSettings().tabItem { Label("Accounts", systemImage: "person.crop.circle") }
            AISettings().tabItem { Label("AI", systemImage: "sparkles") }
            RecordingSettings().tabItem { Label("Recording", systemImage: "record.circle") }
            SharingSettings().tabItem { Label("Sharing", systemImage: "paperplane") }
            MCPSettings().tabItem { Label("MCP", systemImage: "point.3.connected.trianglepath.dotted") }
        }
        .frame(width: 620, height: 520)
    }
}

/// A SecureField bound to a Keychain entry.
struct SecretField: View {
    @Environment(AppModel.self) private var model
    let label: String
    let key: SecretKey
    var prompt: String = ""
    @State private var value = ""

    var body: some View {
        SecureField(label, text: $value, prompt: Text(prompt))
            .onAppear { value = model.secrets.get(key) ?? "" }
            .onChange(of: value) { _, new in try? model.secrets.set(new.trimmingCharacters(in: .whitespacesAndNewlines), for: key) }
    }
}

struct AccountsSettings: View {
    @Environment(AppModel.self) private var model
    @State private var slackStatus: String?
    @State private var googleStatus: String?
    @State private var newWebhookName = ""
    @State private var showGoogleAdvanced = GoogleSignIn.builtInClientID == nil
    @State private var newWebhookURL = ""

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                SecretField(label: "User token", key: .slackUserToken, prompt: "xoxp-…")
                HStack {
                    Button("Test") { Task { await testSlack() } }
                    if let slackStatus { Text(slackStatus).foregroundStyle(.secondary) }
                }
            } header: {
                Text("Slack")
            } footer: {
                Text("Create a Slack app with user scopes chat:write, files:write, channels:read, groups:read, im:read, mpim:read, users:read; install it to your workspace and paste the User OAuth Token. Posts appear as you. See docs/SETUP.md.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                HStack {
                    Button(model.secrets.get(.googleRefreshToken) == nil ? "Sign in with Google" : "Sign in again") {
                        Task { await signInGoogle() }
                    }
                    .buttonStyle(.borderedProminent)
                    if model.secrets.get(.googleRefreshToken) != nil {
                        Button("Sign out") {
                            try? model.secrets.set(nil, for: .googleRefreshToken)
                            try? model.secrets.set(nil, for: .googleSignedInClientID)
                            googleStatus = "Signed out"
                        }
                    }
                    if let googleStatus { Text(googleStatus).foregroundStyle(.secondary) }
                }
                if GoogleSignIn.builtInClientID == nil {
                    Text("This build has no built-in Google client. Whoever builds Recap adds one in Config/Google.xcconfig (docs/GOOGLE_SETUP.md), or enter your own under Advanced.")
                        .font(.caption).foregroundStyle(.orange)
                }
                DisclosureGroup("Advanced: use your own OAuth client", isExpanded: $showGoogleAdvanced) {
                    SecretField(label: "OAuth client ID", key: .googleClientID, prompt: "….apps.googleusercontent.com")
                    SecretField(label: "OAuth client secret", key: .googleClientSecret)
                    Text("Only for a Desktop-type client from your own Google Cloud project. Leave both empty to use Recap's built-in sign-in.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("Google (Drive + Chat)")
            } footer: {
                Text("Recap can post to Google Chat as you and upload large videos to your Drive. It can only see Drive files it created.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                ForEach(model.settings.discordWebhooks) { hook in
                    HStack {
                        Text(hook.name)
                        Spacer()
                        Button("Remove", role: .destructive) {
                            try? model.secrets.set(nil, for: .discordWebhook(name: hook.name))
                            model.settings.discordWebhooks.removeAll { $0 == hook }
                        }
                    }
                }
                HStack {
                    TextField("Name", text: $newWebhookName, prompt: Text("#eng-updates")).frame(width: 140)
                    TextField("Webhook URL", text: $newWebhookURL, prompt: Text("https://discord.com/api/webhooks/…"))
                    Button("Add") {
                        let name = newWebhookName.trimmingCharacters(in: .whitespaces)
                        guard !name.isEmpty, URL(string: newWebhookURL) != nil else { return }
                        try? model.secrets.set(newWebhookURL, for: .discordWebhook(name: name))
                        model.settings.discordWebhooks.append(DiscordWebhook(name: name))
                        newWebhookName = ""; newWebhookURL = ""
                    }
                }
                TextField("Post as (display name)", text: Binding(
                    get: { model.settings.discordDisplayName ?? "" },
                    set: { model.settings.discordDisplayName = $0.isEmpty ? nil : $0 }
                ))
                TextField("Avatar URL", text: Binding(
                    get: { model.settings.discordAvatarURL ?? "" },
                    set: { model.settings.discordAvatarURL = $0.isEmpty ? nil : $0 }
                ))
            } header: {
                Text("Discord")
            } footer: {
                Text("Discord doesn't allow apps to post as your user account, so Recap posts through a channel webhook using your name and avatar. Server Settings → Integrations → Webhooks.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func testSlack() async {
        guard let token = model.secrets.get(.slackUserToken) else { slackStatus = "No token"; return }
        do { slackStatus = "Connected as " + (try await SlackClient(token: token).whoAmI()) }
        catch { slackStatus = error.localizedDescription }
    }

    private func signInGoogle() async {
        googleStatus = "Waiting for Google…"
        do {
            let email = try await GoogleSignIn.signIn(secrets: model.secrets)
            googleStatus = "Signed in\(email.map { " as \($0)" } ?? "")"
        } catch {
            googleStatus = error.localizedDescription
        }
    }
}

struct AISettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Claude") {
                SecretField(label: "Anthropic API key", key: .anthropicAPIKey, prompt: "sk-ant-…")
                Picker("Model", selection: $model.settings.claudeModel) {
                    Text("Claude Opus 5.5").tag("claude-opus-5-5")
                    Text("Claude Sonnet 5.5").tag("claude-sonnet-5-5")
                    Text("Claude Haiku 5.5").tag("claude-haiku-5-5")
                }
                VStack(alignment: .leading) {
                    Text("Title & summary guidance")
                    TextEditor(text: $model.settings.summaryInstructions)
                        .frame(height: 80)
                        .font(.body)
                    Text("e.g. \"Audience is the design team. Keep titles under 8 words. Our product is called Nimbus.\"")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Transcription (on-device)") {
                TextField("Whisper model", text: Binding(
                    get: { model.settings.whisperModel ?? "" },
                    set: { model.settings.whisperModel = $0.isEmpty ? nil : $0 }
                ), prompt: Text("Recommended for this Mac"))
                TextField("Language", text: Binding(
                    get: { model.settings.transcriptionLanguage ?? "" },
                    set: { model.settings.transcriptionLanguage = $0.isEmpty ? nil : $0 }
                ), prompt: Text("Auto-detect (or e.g. en)"))
                Text("Audio never leaves your Mac. Only the transcript text is sent to Claude.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

struct RecordingSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Stepper("Countdown: \(model.settings.countdownSeconds)s", value: $model.settings.countdownSeconds, in: 0...10)
            Section("Filler cleanup") {
                Toggle("Remove fillers and long pauses automatically after recording", isOn: $model.settings.autoRemoveFillers)
                Toggle("Cut filler words", isOn: $model.settings.fillerOptions.removeFillers)
                TextField("Filler words", text: Binding(
                    get: { model.settings.fillerOptions.fillerWords.joined(separator: ", ") },
                    set: { model.settings.fillerOptions.fillerWords = $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
                ))
                TextField("Filler phrases", text: Binding(
                    get: { model.settings.fillerOptions.fillerPhrases.joined(separator: ", ") },
                    set: { model.settings.fillerOptions.fillerPhrases = $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
                ), prompt: Text("e.g. you know, sort of"))
                Toggle("Shorten long pauses", isOn: $model.settings.fillerOptions.removeSilences)
                HStack {
                    Text("Pauses longer than")
                    TextField("", value: $model.settings.fillerOptions.maxPause, format: .number.precision(.fractionLength(1))).frame(width: 50)
                    Text("s are cut down to")
                    TextField("", value: $model.settings.fillerOptions.keptPause, format: .number.precision(.fractionLength(1))).frame(width: 50)
                    Text("s")
                }
            }
            Section("Shortcuts") {
                LabeledContent("Start / stop recording", value: "⌥⇧R")
                LabeledContent("Pause / resume", value: "⌥⇧P")
                LabeledContent("Draw on screen / back to mouse", value: "⌥⇧A")
                LabeledContent("Clear drawings", value: "⌥⇧C")
                LabeledContent("Undo / redo drawing", value: "⌘Z / ⇧⌘Z")
            }
        }
        .formStyle(.grouped)
    }
}

struct SharingSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Picker("Default", selection: $model.settings.defaultShareMethod) {
                Text("Auto (upload if it fits, else Drive)").tag(ShareMethod.auto)
                Text("Always upload to chat").tag(ShareMethod.direct)
                Text("Always Google Drive link").tag(ShareMethod.drive)
            }
            Section("Direct upload limits") {
                ForEach(DestinationKind.allCases, id: \.self) { kind in
                    HStack {
                        Text(kind.displayName)
                        Spacer()
                        TextField("", value: Binding(
                            get: { Double(model.settings.directUploadLimit(for: kind)) / 1_000_000 },
                            set: { model.settings.directUploadLimits[kind] = Int64($0 * 1_000_000) }
                        ), format: .number).frame(width: 80).multilineTextAlignment(.trailing)
                        Text("MB")
                    }
                }
                Text("Discord webhooks accept 10 MB on most servers (more on boosted servers). Google Chat accepts up to 200 MB; Slack up to 1 GB.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                ForEach(model.shareService.configuredDestinations, id: \.self) { kind in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(kind.displayName).font(.headline)
                        PinnedChannelsEditor(destination: kind)
                    }
                }
            } header: {
                Text("Pinned channels")
            } footer: {
                Text("Pinned channels and spaces appear first when sharing and in Claude's list. Drag to reorder.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Google Drive") {
                Picker("Link access", selection: $model.settings.driveLinkAccess) {
                    Text("Anyone in my organization").tag(DriveLinkAccess.domain)
                    Text("Anyone with the link").tag(DriveLinkAccess.anyone)
                    Text("Restricted").tag(DriveLinkAccess.restricted)
                }
                TextField("Workspace domain", text: Binding(
                    get: { model.settings.driveDomain ?? "" },
                    set: { model.settings.driveDomain = $0.isEmpty ? nil : $0 }
                ), prompt: Text("acme.com"))
                TextField("Folder ID", text: Binding(
                    get: { model.settings.driveFolderID ?? "" },
                    set: { model.settings.driveFolderID = $0.isEmpty ? nil : $0 }
                ), prompt: Text("Optional — from the folder's URL"))
            }
        }
        .formStyle(.grouped)
    }
}

struct MCPSettings: View {
    private var helperPath: String {
        Bundle.main.url(forAuxiliaryExecutable: "recap-mcp")?.path ?? "/path/to/recap/.build/release/recap-mcp"
    }

    private var claudeDesktopConfig: String {
        """
        {
          "mcpServers": {
            "recap": {
              "command": "\(helperPath)"
            }
          }
        }
        """
    }

    private var claudeCodeCommand: String { "claude mcp add recap -- \"\(helperPath)\"" }

    var body: some View {
        Form {
            Section {
                Text("Recap includes an MCP server, so Claude can list your recordings, read transcripts, write titles and summaries, and post videos to Slack, Google Chat or Discord threads for you, e.g. \"Share my latest recording to #eng in the release thread\".")
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section("Claude Code") {
                copyable(claudeCodeCommand)
            }
            Section("Claude Desktop — add to claude_desktop_config.json") {
                copyable(claudeDesktopConfig)
            }
            Section {
                Text("The server uses the same library, settings and Keychain tokens as the app. The first time it reads a token, macOS may ask to allow access; choose Always Allow.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func copyable(_ text: String) -> some View {
        HStack(alignment: .top) {
            Text(text).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            Spacer()
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }
    }
}
