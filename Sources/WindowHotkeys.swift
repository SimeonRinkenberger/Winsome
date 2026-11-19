import Carbon

/// ⌃1 through ⌃9, system-wide. Carbon hot keys are still the supported way to
/// do this and need no permission.
final class WindowHotkeys {

    var onPress: ((Int) -> Void)? // main thread

    private static let signature: OSType = 0x5251_4B59 // 'RQKY'
    private static let keyCodes = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
                                   kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]

    private var hotKeys: [EventHotKeyRef] = []
    private var handler: EventHandlerRef?

    func start() {
        guard handler == nil else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr else {
                return OSStatus(eventNotHandledErr)
            }
            Unmanaged<WindowHotkeys>.fromOpaque(context).takeUnretainedValue().onPress?(Int(id.id))
            return noErr
        }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr else {
            appLog("control-number switching: could not install the handler (\(status))")
            return
        }
        for (index, code) in WindowHotkeys.keyCodes.enumerated() {
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: WindowHotkeys.signature, id: UInt32(index + 1))
            if RegisterEventHotKey(UInt32(code), UInt32(controlKey), id, GetApplicationEventTarget(), 0, &ref) == noErr,
               let ref {
                hotKeys.append(ref)
            } else {
                appLog("control-number switching: Control-\(index + 1) is already taken")
            }
        }
        appLog("control-number switching on (\(hotKeys.count) keys)")
    }

    func stop() {
        hotKeys.forEach { UnregisterEventHotKey($0) }
        hotKeys = []
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }
}
