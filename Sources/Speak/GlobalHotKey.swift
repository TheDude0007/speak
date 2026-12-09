import Carbon

/// A system-wide shortcut via Carbon's RegisterEventHotKey: needs no extra
/// permission and swallows the keystroke so the front app never sees it.
final class GlobalHotKey {
    private var ref: EventHotKeyRef?
    private static var handlers: [UInt32: () -> Void] = [:]
    private static var installed = false
    private static var nextID: UInt32 = 1

    init?(keyCode: UInt32, modifiers: UInt32, handler: @escaping () -> Void) {
        Self.installHandler()
        let id = Self.nextID; Self.nextID += 1
        let hkID = EventHotKeyID(signature: OSType(0x5350_4B32), id: id)   // 'SPK2'
        guard RegisterEventHotKey(keyCode, modifiers, hkID, GetApplicationEventTarget(), 0, &ref) == noErr else { return nil }
        Self.handlers[id] = handler
    }

    deinit { if let ref { UnregisterEventHotKey(ref) } }

    private static func installHandler() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            if let h = GlobalHotKey.handlers[hk.id] { DispatchQueue.main.async(execute: h) }
            return noErr
        }, 1, &spec, nil, nil)
    }
}
