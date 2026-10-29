import Carbon.HIToolbox
import Foundation

/// System-wide shortcuts via Carbon hot keys (no Accessibility permission needed).
///   ⌥⇧R  start / stop recording
///   ⌥⇧P  pause / resume
final class HotKeyCenter {
    static let shared = HotKeyCenter()

    private var refs: [EventHotKeyRef?] = []
    private var handler: EventHandlerRef?

    private enum Action: UInt32 {
        case toggleRecording = 1
        case togglePause = 2
    }

    func register() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let recorder = AppModel.shared.recorder
                    switch Action(rawValue: id.id) {
                    case .toggleRecording: recorder.toggle()
                    case .togglePause: recorder.togglePause()
                    case nil: break
                    }
                }
            }
            return OSStatus(noErr)
        }, 1, &spec, nil, &handler)

        let modifiers = UInt32(optionKey | shiftKey)
        add(.toggleRecording, keyCode: UInt32(kVK_ANSI_R), modifiers: modifiers)
        add(.togglePause, keyCode: UInt32(kVK_ANSI_P), modifiers: modifiers)
    }

    private func add(_ action: Action, keyCode: UInt32, modifiers: UInt32) {
        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: OSType(0x5243_4150), id: action.rawValue)  // 'RCAP'
        RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &ref)
        refs.append(ref)
    }
}
