# Build and test checklist

Work through this in order. If a step fails, copy the exact error (Xcode's Issue navigator, ⌘5) and send it back.

## 1. Build

1. Unzip `recap.zip`, then `cd recap` in Terminal.
2. Run `swift test`. You should see 56 tests pass.
3. Run `./scripts/bootstrap.sh`, then `open Recap.xcodeproj`.
4. Wait for "Resolving packages" to finish (WhisperKit and the MCP SDK download).
5. Select the **Recap** target → **Signing & Capabilities** → choose your Team. Do the same for **RecapMCP**.
6. Choose the **Recap** scheme and **My Mac**, then press ⌘R.

## 2. Permissions (first launch)

1. A record icon appears in the menu bar. Click it.
2. Allow Camera and Microphone when asked.
3. Screen Recording: **System Settings → Privacy & Security → Screen & System Audio Recording** → enable Recap. Then quit (⌘Q from Xcode's Stop button) and run again.

## 3. Record

- [ ] With two displays: pick the second display in the menu, and the camera moves there. Drag it back to the first display and record: it's not in the video. Drag it onto the recorded display mid-recording: it appears.
- [ ] Opening the menu does **not** turn the camera on. Click **See Camera** to show it and **Hide Camera** to turn it off.
- [ ] **Record → Part of screen:** drag a rectangle; the outline and toolbar appear. Put the camera inside the area and record: it's in the video. Move it outside: it's not. After the recording, the menu is back to **Full screen**.
- [ ] After **See Camera**, the camera bubble appears bottom-left. Switch Circle / Square / Cutout and S / M / L. Cutout removes the background.
- [ ] Turn on **Teleprompter**, paste a few sentences, and press **Start recording**.
- [ ] A 3-2-1 countdown appears. The teleprompter shows under the menu bar and highlights words as you read them aloud.
- [ ] Say "um" a couple of times and pause for 3 seconds once.
- [ ] Press ⌥⇧P to pause, then again to resume.
- [ ] The toolbox opens on the left of the recorded screen, clear of the Dock. Drag it by the ••• grip at its top; it reopens where you left it. The control bar has a grip on its left too.
- [ ] **Draw on screen:** click the pencil in the control bar (or ⌥⇧A). Try Pen, Highlighter, Arrow, Box, Text and the Laser; change color and width; ⌘Z undoes. Switch to **Mouse** (or Esc) and click an app: clicks go through. Turn on **Fade** and draw: it vanishes after ~4 s. ⌥⇧C clears.
- [ ] Press ⌥⇧R to finish. In the video, the drawings appear; the toolbox and control bar don't.

## 3b. Camera effects and Camera only
- [ ] Menu → **Camera effects…**: after a couple of seconds the line under the preview says what the camera is really delivering (e.g. "Your camera is delivering 1920×1080 at 30 fps"). Try Blur, a gradient and your own image; Touch up; Low light Auto in a dim room; Studio light; Warmth; Looks. Changes show live in the bubble too.
- [ ] **Record → Camera only → 9:16**: a vertical preview appears on the right. Move side to side; it follows your face. Record 20 s with AirPods as the mic; the editor plays a 1080×1920 video with sound and a transcript.
- [ ] **Picture quality, before and after:** in the same seat and light, record 20 s of **Camera only → 9:16** in the old app (Applications) and in the new build (Xcode). Publish both at **High** and compare them side by side: skin detail, grain on the wall behind you, and the outline around your hair with a background on.
- [ ] With the camera showing, switch **Record** between Full screen and Camera only a few times quickly, and pick another camera if you have one. The picture comes back each time.
- [ ] Record 20 s, then force-quit Recap (⌥⌘Esc). Open it again: the recording is in the library, missing at most the last few seconds.
- [ ] **Part of screen** with **Area shape 9:16**: the selection is locked vertical. Keys 1–5 switch shape.

## 4. Process and edit

- [ ] The editor opens and shows "Transcribing…". The first run downloads the Whisper model, which takes 1–3 minutes.
- [ ] The transcript appears. Click a word and the video jumps there.
- [ ] **Remove fillers & pauses**: the "um"s are struck through and the preview skips them.
- [ ] The teleprompter, control bar and countdown are **not** in the video; the camera bubble **is**.
- [ ] Drag the trim handles, then press **Save** to re-export.
- [ ] Add an Anthropic key (Settings → AI), then click ✨ **Write title & summary**.

## 4b. Publish
- [ ] In the editor, click **Publish**. A vertical recording picks **YouTube Shorts** automatically. Check the size estimate and warnings, then **Export…** with captions on. You get `… (YouTube Shorts).mp4` at 1080×1920 and an `.srt` next to it.
- [ ] Export a landscape recording for **YouTube** at **High**; it's 1920×1080 at about 10 Mbps. Pick **Shorts** for it and a warning appears.

## 5. Share

- [ ] Set up Slack (docs/SETUP.md). **Share** → Slack → pick a channel → **Share**. Check that the video appears in Slack.
- [ ] Paste a Slack message link into "Reply in a thread" and share again. Check that it lands as a thread reply.
- [ ] Google Chat: **Share** → Google Chat. All your spaces are listed; search for one, click the pin icon on two or three, and drag the pinned ones into your preferred order.
- [ ] Tick two spaces and click **Share to 2**. Each space gets a new thread: bold title first, then the video as a reply, then the description as a reply.
- [ ] Optional: set up Discord the same way. Set the Discord limit to 1 MB in Settings → Sharing to force the Drive route.

## 6. MCP with Claude

1. Copy the command from **Settings → MCP**, or run:

   ```bash
   claude mcp add recap -- "<path shown in Settings → MCP>"
   ```

2. In Claude Code, ask: "List my Recap recordings", then "Share my latest recording to #your-channel".

To find the built app: in Xcode, **Product → Show Build Folder in Finder** → `Products/Debug/Recap.app`. Drag it to /Applications if you want the path in docs/SETUP.md to work.
