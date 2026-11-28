# Installing Recap in Applications

An app started with ⌘R in Xcode runs attached to Xcode; quitting Xcode quits it. To run Recap on its own, copy the built app into Applications.

## Steps
1. **Build the latest version.** In Xcode, press **⌘B** (or **⌘R**).
2. **Quit the running Recap.** Click Xcode's **■** stop button. If a Recap icon is still in the menu bar, click it and choose **Quit**.
3. **Find the built app.** Choose **Product → Show Build Folder in Finder**, then open **Products → Debug**. It contains **Recap.app**.
4. **Copy it to Applications.** Open a second Finder window (⌘N), click **Applications** in the sidebar, and drag **Recap.app** into it. Choose **Replace** if asked.
5. **Open it from Applications.** Press ⌘Space, type **Recap**, then press Return. You can quit Xcode and Terminal now.

## First launch from Applications
- **Screen recording:** macOS treats the copy as a new app.
  1. Open **System Settings → Privacy & Security → Screen & System Audio Recording**.
  2. If there are two **Recap** entries, remove both (**–**), click **+** and choose **/Applications/Recap.app**. Otherwise just turn Recap on.
  3. Quit Recap and open it again.

  Camera and microphone prompts may also come back; click Allow.
- **"Can't be opened" warning:** go to **System Settings → Privacy & Security**, scroll down and click **Open Anyway**.
- **Start at login (optional):** **System Settings → General → Login Items → +**, then choose Recap.

## Claude (MCP)
Point Claude at the copy in Applications, so it keeps working when Xcode's build folder is cleaned:

```bash
claude mcp remove recap
```

```bash
claude mcp add recap -- "/Applications/Recap.app/Contents/MacOS/recap-mcp"
```

Recap's **Settings → MCP** shows this path once you're running the Applications copy.

## Updating
1. Run `git pull`. If files were added, also run `./scripts/bootstrap.sh` and set your Team again.
2. Build in Xcode, quit Recap, and repeat steps 3–5 (Replace).
3. You may need to turn Screen Recording on again after replacing the app.

Don't run the Xcode copy and the Applications copy at the same time. You'd get two menu bar icons, and their shortcuts would clash.
