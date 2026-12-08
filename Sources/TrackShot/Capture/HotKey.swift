import Carbon.HIToolbox
import AppKit

/// A single system-wide hotkey via Carbon. Works without Accessibility
/// permission (unlike CGEventTap), and the key press is consumed system-wide so
/// it never leaks into the app being recorded.
///
/// Several instances coexist: each registers a unique `id`, and every instance's
/// handler dispatches by id (letting non-matching events fall through to the
/// other handlers), so adding a second hotkey can't hijack the first.
final class GlobalHotKey {
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let onFire: () -> Void
    private let id: UInt32

    /// 'TSHT' — shared signature for all of TrackShot's hotkeys.
    private static let signature = OSType(0x54534854)

    /// keyCode is a Carbon virtual key (e.g. `kVK_ANSI_R`); modifiers combine
    /// `cmdKey`, `shiftKey`, `optionKey`, `controlKey`. `id` must be unique.
    init?(keyCode: UInt32, modifiers: UInt32, id: UInt32, onFire: @escaping () -> Void) {
        self.onFire = onFire
        self.id = id

        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        let ptr = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let userData, let event else { return OSStatus(eventNotHandledErr) }
            let this = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()

            // Only handle *our* hotkey; let every other press fall through so a
            // sibling GlobalHotKey's handler gets its turn.
            var fired = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &fired)
            guard status == noErr,
                  fired.signature == GlobalHotKey.signature,
                  fired.id == this.id else {
                return OSStatus(eventNotHandledErr)
            }
            DispatchQueue.main.async { this.onFire() }
            return noErr
        }, 1, &spec, ptr, &handler)
        guard installStatus == noErr else { return nil }

        let hotKeyID = EventHotKeyID(signature: GlobalHotKey.signature, id: id)
        let status = RegisterEventHotKey(keyCode, modifiers, hotKeyID,
                                         GetApplicationEventTarget(), 0, &ref)
        // On failure just return nil; `deinit` still runs (self was fully
        // initialized) and removes the installed handler exactly once. Removing
        // it here too would double-free the Carbon handler.
        guard status == noErr else { return nil }
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
    }

    /// Default record shortcut: ⌘⇧R.
    static func defaultRecordHotKey(onFire: @escaping () -> Void) -> GlobalHotKey? {
        GlobalHotKey(keyCode: UInt32(kVK_ANSI_R),
                     modifiers: UInt32(cmdKey | shiftKey), id: 1,
                     onFire: onFire)
    }

    /// Teleprompter toggle: ⌘⇧P.
    static func defaultTeleprompterHotKey(onFire: @escaping () -> Void) -> GlobalHotKey? {
        GlobalHotKey(keyCode: UInt32(kVK_ANSI_P),
                     modifiers: UInt32(cmdKey | shiftKey), id: 2,
                     onFire: onFire)
    }

    /// The record-time picker's keys: Return / keypad Enter start, Esc
    /// cancels. They are bare keys, so hold them only while the picker is on
    /// screen — any longer and every Return typed into another app would be
    /// swallowed. Empty if the system refuses them; the picker's event
    /// monitors stay as the fallback.
    static func pickerHotKeys(onStart: @escaping () -> Void,
                              onCancel: @escaping () -> Void) -> [GlobalHotKey] {
        [GlobalHotKey(keyCode: UInt32(kVK_Return), modifiers: 0, id: 3, onFire: onStart),
         GlobalHotKey(keyCode: UInt32(kVK_ANSI_KeypadEnter), modifiers: 0, id: 4, onFire: onStart),
         GlobalHotKey(keyCode: UInt32(kVK_Escape), modifiers: 0, id: 5, onFire: onCancel)]
            .compactMap { $0 }
    }
}
