# Recap — Product Requirements

A Mac screen recorder in the spirit of Loom, built for async updates that land in team chat with a useful title and summary already written.

**Status:** v0.1 scaffold · **Audience:** internal team first, built so it can be distributed publicly later.

## 1. Problem

Recording a quick walkthrough is easy. The parts around it are slow: remembering what to say, cleaning up the "um"s, and writing a post that tells teammates whether the video is worth their two minutes. Loom solves recording but leaves sharing to chat as a manual step, and its transcripts and summaries stay inside Loom.

## 2. Goals

1. Record the screen with a camera overlay and a hidden teleprompter in one click.
2. Turn a recording into a shareable video with a good title, description and chapters with no manual writing.
3. Post into the right Slack, Google Chat or Discord channel or **thread**, as the user, in seconds.
4. Let Claude do all of the above on request through an MCP server ("share my last recording in the release thread").

**Non-goals for v1:** a hosted viewer page with comments and analytics, region or window capture, Teams support, mobile, and Windows.

## 3. Decisions from requirement review

| Topic | Decision |
|---|---|
| Teleprompter vs. captions | **Teleprompter.** You paste a script before recording, and it shows near the camera without being captured. |
| Teleprompter behavior | **Voice-follow.** On-device speech recognition tracks your place and pauses when you go off script; ↑/↓ nudge it. |
| Transcription and AI | **Hybrid.** On-device transcription (WhisperKit), so audio never leaves the Mac. Only transcript text goes to the Claude API for the title, summary and chapters. |
| MCP role | **The app ships an MCP server** (`recap-mcp`). The Share button and the MCP tools use the same sharing code. |
| Destinations | **Slack, Google Chat, Discord.** |
| Hosting | **Upload into chat, with Google Drive as a fallback.** Auto mode picks per destination by file size; you can override it per share. |
| Post identity | **As me:** a Slack user token and Google user OAuth. Discord forbids user-account automation, so it uses a webhook with your name and avatar. |
| Layouts | **Screen + camera bubble:** circle, rounded square, or cutout (background removed, framed on face and torso). |
| Editing | **Trim, plus filler and pause cleanup**, and cutting by selecting transcript words. |
| Audience | **Me and my team now; public later.** See §9. |

## 4. Users and core flows

**Record.** Open the menu bar → pick the display, camera, mic and bubble shape → optionally paste a script → **Start** (or ⌥⇧R) → 3-2-1 countdown → record with pause/resume → **Finish**.

**Process (automatic).** Recap transcribes on-device, can auto-remove fillers if enabled, exports an H.264 MP4, creates a thumbnail, and has Claude write the title, summary and chapters. A notification fires when it's done, and the editor opens immediately so you can work while it processes.

**Edit.** Preview plays the edited result live (trim and cuts applied, no export needed). Click a transcript word to seek; shift-click to select a range, then ⌫ to cut; click a struck word to restore it. **Remove fillers & pauses** works in one click. Title and description are editable, and **Write title & summary** regenerates them.

**Share.** Pick a destination and channel, or paste any message or thread link and Recap fills in the destination, channel and thread. Edit the title and description for this post, preview the message, then **Share**. You get a permalink to copy.

**Share via Claude.** In Claude Desktop or Claude Code: *"Summarize my latest recording for the design team and post it as a reply in https://acme.slack.com/archives/C0…/p1730…"*.

## 5. Functional requirements

### 5.1 Capture
- Records one display at native resolution, capped at 4K width, 30 fps, HEVC in the raw `.mov`.
- Mic and system audio go on separate tracks; system audio is optional. Recap excludes its own audio.
- The camera bubble is a real on-screen window, so it is captured. Every other Recap window (teleprompter, controls, countdown, editor) is excluded with a ScreenCaptureKit app exclusion.
- Pause and resume leave no gap in the file.
- Global hotkeys work without Accessibility permission: ⌥⇧R start/stop, ⌥⇧P pause.

### 5.1a Recording area
- The default is **full screen**; nothing needs choosing for a normal recording.
- **Part of screen:** drag out a rectangle on a dimmed overlay. Return reuses the last area; Esc cancels. A dashed outline and a small toolbar (**Record this area / Change / Full screen**) stay around it until recording. During recording the outline turns red and sits just outside the recorded pixels.
- Only that area is recorded (ScreenCaptureKit `sourceRect`). The camera bubble is in the video only while it's inside the area.
- The area resets to full screen after each recording; the last area is remembered and offered next time.

### 5.2 Camera bubble
- The camera stays **off** when the menu opens. **See Camera** shows the preview so you can position and style it; **Hide Camera** turns it off. Starting a recording with *Include camera* on turns it on automatically.
- Shapes: circle, rounded square, cutout. Sizes: S, M, L. It's draggable, and its shape and size can be changed on hover before recording; controls are hidden while recording.
- Cutout uses Vision person segmentation (balanced quality) with a soft edge, plus automatic 3:4 head-and-shoulders framing that eases to follow you.
- The camera image is mirrored, like a mirror.
- **Multiple displays:** the bubble can be dragged freely to any display, before or during recording. It appears in the video only while it's on the display being recorded. Choosing a different display in the menu moves the bubble to that display. The preview stays on screen after the menu closes, so it can be positioned; × on the bubble or the Camera toggle hides it.

### 5.2a Screen annotation (while recording)
- A pencil button in the recording control bar (or ⌥⇧A) opens a compact vertical toolbox, Zoom-style. Its tools are Mouse, Pen, Highlighter, Arrow, Box, Oval, Text and Laser pointer. It also has 6 colors, 3 line widths, a **Fade** toggle (drawings vanish after 4 s), Undo, Clear and Close.
- Drawings appear **in the video**. They live on a transparent canvas over the recorded display, which the capture includes like the camera bubble. The toolbox, control bar and teleprompter stay out of the video.
- **Mouse** (or Esc) lets clicks through to your apps, so you can switch between demoing and drawing. ⌘Z / ⇧⌘Z undo and redo; ⌥⇧C clears.
- The laser pointer leaves a glowing trail that disappears in about a second. Shift constrains boxes and ovals to squares and circles.
- Lightweight by design: no selection, moving or editing of existing drawings, and drawings aren't saved separately. They're part of the video, and the canvas is wiped when recording ends.

### 5.2b Camera quality and effects
- The webcam runs at its best mode up to 1080p30 (was 720p).
- Zoom-style effects, live in a **Camera Effects** window with preview:
  - Background (blur ×2, 5 gradients, color, image)
  - Touch up (skin smoothing on detected faces)
  - Low-light adjustment (Auto/Manual). Auto leaves a normally lit face alone. Grain is averaged out over time where nothing moves, instead of blurring each frame
  - Studio light (face key light plus vignette)
  - Warmth and looks (Natural/Warm/Cool/Vivid/Film/Mono)
  - Mirror toggle
- Effects are applied in Core Image and Vision on the camera queue, and affect both the bubble and Camera only recordings.
- **Camera only** recording (9:16, 16:9, 1:1, 4:5) writes the processed webcam picture and the mic straight to the file at 1080 on the short side, with face-following auto-framing. No screen is captured.
- **Part of screen** can be locked to these shapes, for vertical screen Shorts.

### 5.2c Publishing
- **Publish** in the editor exports H.264/AAC MP4 for YouTube, Shorts, X or LinkedIn from the original recording plus edits.
- It fits the platform's resolution box (1080p; 1440p for YouTube at Best) without distorting vertical video, and sets the bitrate (~6/10/16 Mbps at 1080p). Best for YouTube brings 1080p landscape up to 1440p. The index goes at the front of the file.
- It shows the estimated file size and platform warnings (Shorts must be vertical and ≤3 min; X ≤2:20 and 512 MB; LinkedIn ≤15 min).
- It can also write an `.srt` captions file from the transcript.
- The chat copy (`final.mp4`) uses the same encoder with a smaller preset, which fixes vertical videos being shrunk by the old 1920×1080 preset.

### 5.3 Teleprompter
- A panel under the menu bar near the camera, with adjustable font size, spoken words dimmed and the next word highlighted.
- Voice-follow: it compares the last ~5 recognized words to the script by characters, so split or merged words and misheard names still match. It holds position when nothing matches and limits jumps when there's little speech.
- Recognition is on-device when supported and restarts itself through long recordings.

### 5.4 Transcription and cleanup
- WhisperKit runs on-device with word timestamps and VAD chunking. Model and language are configurable, with auto-detect by default.
- Filler detection uses a configurable word and phrase list. Pauses longer than *X* seconds are shortened to *Y* seconds (default 1.0s → 0.4s), and leading and trailing silence is trimmed.
- One edit decision list (trim + cuts) drives preview, export and the transcript times given to the summarizer, so chapter times match the exported video.

### 5.5 Title, summary, chapters
- Claude API (default `claude-opus-5-5`, configurable) with structured JSON output: title, 2–4 sentence summary, up to 5 key points, and chapters only for videos longer than ~2 minutes.
- Inputs: the transcript on the edited timeline, the teleprompter script if any (for name spellings), and team guidance from Settings.
- Fields you typed are never overwritten by automatic regeneration; an explicit **Regenerate** click does overwrite them.
- Refusals and truncation produce clear errors, and server-side fallback is enabled.

### 5.6 Sharing
- **Slack:** external upload flow (`files.getUploadURLExternal` → upload → `files.completeUploadExternal`) into a channel or thread with the message as the initial comment. Links go through `chat.postMessage`.
- **Google Chat:** `media.upload` attachment plus `spaces.messages.create` with `REPLY_MESSAGE_FALLBACK_TO_NEW_THREAD`.
- **Discord:** webhook post with `thread_id`, your display name and avatar, and a multipart file.
- **Drive:** resumable upload to an optional folder. Link access can be domain (default), anyone, or restricted, using the `drive.file` scope.
- **Auto routing** uses default limits of Slack 1 GB, Google Chat 200 MB and Discord 10 MB, all configurable. Forcing direct upload when the file is over the limit is refused with a clear message.
- Message format is per-platform markup: 🎬 **Title** · duration, then the description, chapters, and the Drive link when used.
- Link parsing handles Slack permalinks (including reply links with `thread_ts`), Google Chat room, `mail.google.com` and `spaces/…` forms, and Discord channel and thread links.
- Share history is stored per recording; the last 10 targets are remembered for one-click reuse.
- **Thread layout:** every share is a thread. The **bold title** is the first message; the **video** (attachment or Drive link) is the first reply; the **description and chapters** are the second reply. When replying in an existing thread, all three go into that thread. Discord webhooks can't open threads in normal channels, so there they're three consecutive messages.
- **Choosing channels:** the share sheet lists every channel or space you belong to. For Google Chat that's named spaces first, then group chats; DMs are behind a toggle. The list is searchable, and you can select several. Each selected channel gets **a new thread containing the video**. Google Chat uses a unique thread key, so this also works in spaces with in-line threading. Pasting a thread link replies in that one thread instead.
- **Pins:** any channel or space can be pinned. Pins appear first in the share sheet and in `list_destinations`, in the order you choose; drag to reorder in the share sheet or in Settings → Sharing.
- Posting to several channels uploads to Drive at most once. One failing channel doesn't stop the others; results are shown per channel.

### 5.7 MCP server (`recap-mcp`, stdio)

| Tool | Purpose |
|---|---|
| `list_recordings` | Recent recordings (id, title, date, duration, shared?) |
| `get_recording` | Metadata, summary, chapters, file path and size, share history |
| `get_transcript` | Transcript on the edited timeline, optionally with timestamps |
| `generate_title_summary` | Claude-written title, summary and chapters; saved by default, respecting custom edits |
| `update_recording` | Set the title and/or description |
| `list_destinations` | Slack channels, Chat spaces (with kind), Discord webhooks; pinned first; `query` search for people in hundreds of spaces |
| `pin_destination` | Pin, unpin or reposition a channel/space |
| `share_recording` | Post to one or more channels (`channels`), each as a new thread, or reply in a `thread`; routing, overrides, chapters toggle |

Recordings are addressed by id, unique prefix, or `latest`. The server shares the library, settings and Keychain with the app. The Claude API key is optional for MCP use, since the client model can read the transcript and write the post text itself.

## 6. Non-functional requirements

- **Privacy:** audio and video stay on the Mac unless shared. Only transcript text goes to Anthropic. Tokens live in the Keychain and settings hold no secrets.
- **Performance:** capture runs on a dedicated queue and drops late frames rather than stalling. Segmentation targets 30 fps on Apple Silicon at 720p input.
- **Reliability:** pipeline steps save progress, so a summary failure still leaves a shareable export. Writes are atomic so the app and MCP server can share the library.
- **Platform:** macOS 15+ on Apple Silicon (ScreenCaptureKit microphone capture and the async export APIs need macOS 15).

## 7. Architecture

```
RecapCore (SwiftPM, cross-platform, unit-tested)
  Models/       Recording, Transcript, TimeRange, Chapter, ShareRecord
  Editing/      EditDecisionList, FillerDetector
  Teleprompter/ ScriptAligner
  AI/           ClaudeClient (raw HTTP), Summarizer
  Sharing/      Slack, Google (OAuth, Drive, Chat), Discord clients,
                ChatLinkParser, MessageFormatter, ShareService
  Storage/      LibraryStore (~/Movies/Recap), SettingsStore, SecretStore (Keychain/env)

recap-mcp (SwiftPM executable, MCP Swift SDK, stdio)

Recap.app (SwiftUI + AppKit, XcodeGen)
  Recording/    ScreenCaptureEngine (SCStream → AVAssetWriter), CameraController
                (AVCapture + Vision), CameraBubble, Teleprompter + LiveSpeechFollower,
                RecordingCoordinator, control bar, countdown
  Processing/   Transcriber (WhisperKit), VideoExporter (AVComposition), ProcessingPipeline
  UI/           Menu bar, Library, Editor (player, trim, transcript), ShareSheet, Settings
  Support/      GoogleSignIn (loopback + PKCE), HotKeyCenter (Carbon)
```

## 8. Success metrics (internal pilot)

- Median time from **Finish** to posted in chat is under 60 seconds for a 3-minute video.
- At least 80% of posts ship with the auto-generated title unchanged or lightly edited.
- At least half of the team's async updates go through Recap after 4 weeks.

## 9. Path to public distribution

These are already built in:
- Hardened runtime and minimal entitlements, ready for notarization.
- Secrets behind a `SecretStore` protocol, so OAuth installs can replace pasted tokens without changing callers.
- Destinations behind a single `ShareService`, so adding Teams is one client plus a case.
- Settings decoding tolerates missing keys, so upgrades never wipe preferences.

Still needed before a public launch:
1. Developer ID signing, notarization and Sparkle auto-updates.
2. A **Slack OAuth install flow** (distributed Slack app with a redirect to a small auth relay) in place of pasted tokens.
3. Google sign-in already uses a built-in, secret-less iOS-type client (Config/Google.xcconfig). Remaining: Google OAuth app verification for the `drive.file` and Chat scopes, plus a published privacy policy.
4. A shared Keychain access group for the app and helper (removes the first-run "Allow" prompt).
5. Onboarding: a permissions walkthrough for Screen Recording, Camera, Mic and Speech, and account connection.
6. Optional hosted viewer page if teams want comments and analytics; this would be a separate service.
7. Crash reporting and opt-in telemetry.

## 10. Open questions

- Should Claude also suggest *which* channel or thread to post to, based on recent targets and the transcript?
- Should Recap keep the raw `.mov` after export, or offer to clean up to save disk?
- Should summaries be translated for multilingual teams?
