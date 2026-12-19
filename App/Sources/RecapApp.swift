import SwiftUI
import RecapCore

@main
struct RecapApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @State private var model = AppModel.shared

    var body: some Scene {
        MenuBarExtra {
            MenuBarContent()
                .environment(model)
        } label: {
            Image(systemName: model.recorder.isRecording ? "record.circle.fill" : "record.circle")
                .symbolRenderingMode(model.recorder.isRecording ? .multicolor : .monochrome)
        }
        .menuBarExtraStyle(.window)

        Window("Recap Library", id: WindowID.library) {
            LibraryView()
                .environment(model)
                .frame(minWidth: 900, minHeight: 560)
        }
        .defaultSize(width: 1100, height: 700)

        WindowGroup("Edit Recording", id: WindowID.editor, for: String.self) { $recordingID in
            if let recordingID {
                EditorView(recordingID: recordingID)
                    .environment(model)
                    .frame(minWidth: 960, minHeight: 640)
            }
        }
        .defaultSize(width: 1200, height: 780)

        Window("Camera Effects", id: WindowID.effects) {
            CameraEffectsView()
                .environment(model)
        }
        .windowResizability(.contentSize)

        Settings {
            SettingsView()
                .environment(model)
        }
    }
}

enum WindowID {
    static let library = "library"
    static let editor = "editor"
    static let effects = "effects"
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        HotKeyCenter.shared.register()
        Task { @MainActor in
            AppModel.shared.reload()
            AppModel.shared.resumeInterruptedProcessing()
        }
    }

    // The MCP server edits recording.json files inside subfolders, which the
    // directory watcher doesn't see; refresh whenever the user comes back.
    func applicationDidBecomeActive(_ notification: Notification) {
        Task { @MainActor in AppModel.shared.reload() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

/// Lets non-SwiftUI code (hotkeys, the recording pipeline) open windows.
@MainActor
enum WindowOpener {
    static var openWindow: OpenWindowAction?

    static func openEditor(_ id: String) {
        NSApp.activate()
        openWindow?.callAsFunction(id: WindowID.editor, value: id)
    }

    static func openLibrary() {
        NSApp.activate()
        openWindow?.callAsFunction(id: WindowID.library)
    }
}
