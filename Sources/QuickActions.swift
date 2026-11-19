import Cocoa
import Carbon

/// Sends a keyboard shortcut as if it were typed, so the system (or the app
/// in front) handles it exactly like the real keys.
enum KeyShortcut {
    static func post(keyCode: Int, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: down) else { continue }
            event.flags = flags
            event.post(tap: .cghidEventTap)
        }
    }

    /// ⌃⇧⌘4: copy a picture of a selected area to the clipboard.
    static func screenshotSelectionToClipboard() {
        post(keyCode: kVK_ANSI_4, flags: [.maskControl, .maskShift, .maskCommand])
    }

    /// ⌘V: paste.
    static func paste() {
        post(keyCode: kVK_ANSI_V, flags: .maskCommand)
    }
}

/// Makes F3 take a selected-area screenshot to the clipboard (⌃⇧⌘4) instead
/// of opening Mission Control. On Apple keyboards the F3 key arrives as the
/// Mission Control key (key code 160) unless fn is held, when it arrives as
/// plain F3 — only the Mission Control key is caught, so fn-F3 still works
/// as a normal F3. Needs Accessibility access (event tap).
final class F3Screenshot {

    /// The Mission Control key Apple keyboards send from F3 (without fn).
    private static let keyCodes: Set<Int64> = [160]

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    func start() {
        guard tap == nil else { return }
        let mask = CGEventMask((1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue))
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                // macOS switches a slow or interrupted tap off; switch it back on.
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let refcon, let tap = Unmanaged<F3Screenshot>.fromOpaque(refcon).takeUnretainedValue().tap {
                        CGEvent.tapEnable(tap: tap, enable: true)
                    }
                    return Unmanaged.passUnretained(event)
                }
                let code = event.getIntegerValueField(.keyboardEventKeycode)
                guard F3Screenshot.keyCodes.contains(code) else { return Unmanaged.passUnretained(event) }
                // Leave modified F3 (⌃F3 and friends) alone.
                let modifiers: CGEventFlags = [.maskCommand, .maskControl, .maskShift, .maskAlternate]
                guard event.flags.intersection(modifiers).isEmpty else { return Unmanaged.passUnretained(event) }
                if type == .keyDown, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                    DispatchQueue.main.async {
                        appLog("F3 → selected-area screenshot to clipboard")
                        KeyShortcut.screenshotSelectionToClipboard()
                    }
                }
                return nil // swallow it so Mission Control doesn't open
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            appLog("F3 screenshot: could not create the keyboard event tap")
            return
        }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        runLoopSource = source
        CGEvent.tapEnable(tap: tap, enable: true)
        appLog("F3 screenshot on")
    }

    func stop() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes) }
        CFMachPortInvalidate(tap)
        self.tap = nil
        runLoopSource = nil
        appLog("F3 screenshot off")
    }
}

/// Four-finger swipe down on the trackpad pastes (⌘V). Fed the same finger
/// positions as edge motion (see EdgeMotion.onTouches), on its queue.
final class SwipeDownPaste {

    private var engine = SwipeDownEngine()
    private var lastFrame: CFAbsoluteTime = 0

    func receive(_ touches: [EdgeMotionEngine.Touch]) {
        guard Settings.shared.swipeDownPaste else { return }
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastFrame > 0.3 { engine.reset() }
        lastFrame = now
        if engine.update(touches) {
            DispatchQueue.main.async {
                appLog("four-finger swipe down → paste")
                KeyShortcut.paste()
            }
        }
    }
}

/// Recognizes one four-finger swipe down. Pure logic, no trackpad needed.
struct SwipeDownEngine {

    /// How far (fraction of the pad's height) the fingers must travel down.
    var distance: Float = 0.12

    private var start: (x: Float, y: Float)?
    private var fired = false

    /// Returns true once per swipe, at the moment it is recognized.
    mutating func update(_ touches: [EdgeMotionEngine.Touch]) -> Bool {
        if touches.isEmpty { reset(); return false }
        guard touches.count == 4 else {
            start = nil // fingers landing or lifting; `fired` holds until all lift
            return false
        }
        let x = touches.map(\.x).reduce(0, +) / 4
        let y = touches.map(\.y).reduce(0, +) / 4
        guard let start else {
            self.start = (x, y)
            return false
        }
        guard !fired else { return false }
        let down = start.y - y // pad y grows upward
        if down > distance, down > abs(x - start.x) {
            fired = true
            return true
        }
        return false
    }

    mutating func reset() {
        start = nil
        fired = false
    }
}
