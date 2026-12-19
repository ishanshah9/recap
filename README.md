# Recap

A Mac screen recorder like Loom, with a hidden teleprompter, a camera bubble (circle, square, or background-removed cutout), on-device transcription, filler-word cleanup, and one-click sharing to **Slack, Google Chat and Discord threads**. Claude writes the title, summary and chapters. An MCP server lets Claude find, summarize and share recordings for you.

- Product requirements: [docs/PRD.md](docs/PRD.md)
- Account setup (Slack, Google, Discord, MCP): [docs/SETUP.md](docs/SETUP.md)

## Requirements

- macOS 15 or later, Apple Silicon
- Xcode 16 or later
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`

## Build and run

```bash
./scripts/bootstrap.sh
```

```bash
open Recap.xcodeproj
```

In Xcode, set your team under **Signing & Capabilities** for both targets (or set `DEVELOPMENT_TEAM` in `project.yml` and re-run the bootstrap script), then run the **Recap** scheme.

On first launch, macOS asks for Screen Recording, Camera, Microphone and Speech Recognition permission. After granting Screen Recording, quit and reopen Recap once, because macOS requires it.

To run Recap without Xcode, copy it into Applications: see [docs/INSTALL.md](docs/INSTALL.md).

Making videos for YouTube, Shorts, X or LinkedIn: see [docs/CREATOR.md](docs/CREATOR.md).

The first transcription downloads the WhisperKit model (a few hundred MB), which takes a minute.

## Tests

The shared core and MCP server are plain SwiftPM and build anywhere Swift 6.1+ runs:

```bash
swift test
```

```bash
swift build -c release --product recap-mcp
```

## Layout

```
Package.swift            RecapCore library + recap-mcp executable + tests
Sources/RecapCore/       models, editing (EDL, filler detection), teleprompter alignment,
                         Claude client + summarizer, Slack/Google/Discord clients, storage
Sources/recap-mcp/       MCP server (stdio)
Tests/RecapCoreTests/    unit tests with a mock HTTP transport
App/Sources/             macOS app: capture, camera bubble, teleprompter, pipeline, UI
project.yml              XcodeGen spec: RecapCore library, the app, and the bundled recap-mcp tool
```

Recordings live in `~/Movies/Recap/<id>/` as `raw.mov`, `final.mp4`, `thumbnail.jpg` and `recording.json`. Settings are in `~/Library/Application Support/Recap/settings.json`, and tokens are in the Keychain.
