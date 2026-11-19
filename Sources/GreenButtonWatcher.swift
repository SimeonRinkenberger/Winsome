import Cocoa
import ApplicationServices

// Maps an accessibility window element to its window-server ID. Private API,
// but stable for many years and the standard way to bridge AX to CGWindowList.
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement,
                                   _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Intercepts plain clicks on windows' green full-screen buttons and, instead
/// of letting macOS take the window full screen, toggles it between its
/// current frame and the screen's visible area — the way maximize works on
/// Windows. Clicks with a modifier held (⌥, ⌘, …) and the button's hover menu
/// keep their native behavior, so real full screen stays reachable.
///
/// Unlike CloseButtonWatcher, which only observes clicks after the fact, this
/// must swallow the click before the target app sees it, so it uses an active
/// CGEventTap rather than a passive NSEvent monitor.
final class GreenButtonWatcher {

    // Accessibility API string constants. These are the stable public values;
    // they are spelled out because the SDK imports them with varying types.
    private enum AX {
        static let role = "AXRole"
        static let subrole = "AXSubrole"
        static let parent = "AXParent"
        static let window = "AXWindow"
        static let windows = "AXWindows"
        static let position = "AXPosition"
        static let size = "AXSize"
        static let fullscreen = "AXFullScreen"
        static let windowRole = "AXWindow"
        static let fullScreenButton = "AXFullScreenButton" // attribute on windows
        static let zoomButton = "AXZoomButton"             // ditto, pre-10.7 name
        static let fullScreenButtonSubrole = "AXFullScreenButton"
    }

    private struct MaximizeState {
        let original: CGRect // frame before we maximized
        let applied: CGRect  // frame the window actually settled on
    }

    private let systemWide = AXUIElementCreateSystemWide()
    private let axQueue = DispatchQueue(label: "winsome.ax.green")
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var swallowNextUp = false // tap callback (main) thread only

    /// Windows we maximized, so a second click restores them like the Windows
    /// maximize/restore toggle. Keyed by window-server ID; axQueue only.
    private var maxStates: [CGWindowID: MaximizeState] = [:]

    func start() {
        guard tap == nil else { return }
        let mask = (CGEventMask(1) << CGEventType.leftMouseDown.rawValue)
                 | (CGEventMask(1) << CGEventType.leftMouseUp.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            return Unmanaged<GreenButtonWatcher>.fromOpaque(refcon)
                .takeUnretainedValue()
                .handle(type: type, event: event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                          place: .headInsertEventTap,
                                          options: .defaultTap,
                                          eventsOfInterest: mask,
                                          callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            appLog("green button: could not create event tap")
            return
        }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        appLog("green button interception started")
    }

    func stop() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        tap = nil
        runLoopSource = nil
        swallowNextUp = false
        appLog("green button interception stopped")
    }

    // MARK: - Event tap (main thread)

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // macOS disables taps whose callback stalls (an unresponsive app
            // can drag out the hit test); just re-arm and let events flow.
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        case .leftMouseUp:
            guard swallowNextUp else { return Unmanaged.passUnretained(event) }
            // The matching down was swallowed; an unmatched up would leave the
            // app's button tracking in a weird state.
            swallowNextUp = false
            return nil
        case .leftMouseDown:
            guard shouldIntercept(event),
                  let corner = cornerHit(at: event.location),
                  let window = interceptTarget(at: event.location, corner: corner) else {
                return Unmanaged.passUnretained(event)
            }
            swallowNextUp = true
            axQueue.async { [weak self] in self?.toggleMaximize(window: window) }
            return nil
        default:
            return Unmanaged.passUnretained(event)
        }
    }

    /// Whether the click is one we might rewrite: feature on, no modifier keys
    /// held (⌥-click and friends keep their native meaning).
    private func shouldIntercept(_ event: CGEvent) -> Bool {
        guard Settings.shared.enabled, Settings.shared.greenMaximizes else { return false }
        let modifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
        return event.flags.intersection(modifiers).isEmpty
    }

    /// Cheap pre-filter using only the window server: is the point inside the
    /// top-left corner of the window under it, where the traffic lights live?
    /// Keeps the accessibility hit test — a synchronous round-trip to the
    /// clicked app that would delay the click — off the path of ordinary
    /// clicks. Returns the window's owner and ID for the fallback lookup, or
    /// (0, 0) when the window list can't be read at all.
    private func cornerHit(at point: CGPoint) -> (pid: pid_t, windowID: CGWindowID)? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else {
            return (0, 0) // can't tell — fall through to the precise check
        }
        // The list is ordered front to back; the first visible window
        // containing the point is the one the click would land in. Fully
        // transparent overlays (screen recorders, helper windows) don't take
        // clicks, so they must not shadow the window underneath.
        for entry in list {
            if let alpha = entry[kCGWindowAlpha as String] as? Double, alpha <= 0 { continue }
            guard let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  bounds.contains(point) else { continue }
            // Generous corner region: apps with custom title bars (Electron)
            // place the traffic lights at varying offsets.
            guard CGRect(x: bounds.minX, y: bounds.minY, width: 160, height: 80).contains(point) else {
                return nil
            }
            var pid: pid_t = 0
            var windowID: CGWindowID = 0
            if let owner = entry[kCGWindowOwnerPID as String] as? Int32 { pid = owner }
            if let number = entry[kCGWindowNumber as String] as? NSNumber {
                windowID = CGWindowID(truncating: number)
            }
            return (pid, windowID)
        }
        return nil
    }

    /// The window whose green button is under the point, or nil when the click
    /// should be left alone. Runs synchronously in the tap callback — the
    /// event is held until this returns — so element timeouts are kept short.
    private func interceptTarget(at point: CGPoint,
                                 corner: (pid: pid_t, windowID: CGWindowID)) -> AXUIElement? {
        var hit: AXUIElement?
        if AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hit) == .success,
           let element = hit {
            AXUIElementSetMessagingTimeout(element, 0.2)
            var pid: pid_t = 0
            if AXUIElementGetPid(element, &pid) == .success, pid > 0,
               pid != ProcessInfo.processInfo.processIdentifier,
               let target = NSRunningApplication(processIdentifier: pid),
               target.activationPolicy == .regular { // ignore menu bar / background agents
                guard !Settings.shared.isExcluded(target.bundleIdentifier) else { return nil }
                let window = elementAttribute(element, AX.window) ?? ancestorWindow(of: element)
                if let window { AXUIElementSetMessagingTimeout(window, 0.2) }
                let detection: String?
                if stringAttribute(element, AX.subrole) == AX.fullScreenButtonSubrole {
                    detection = "button"
                } else if let window,
                          let frame = greenButtonFrame(of: window),
                          frame.insetBy(dx: -2, dy: -2).contains(point) {
                    // Electron apps (Discord, Teams, …) often answer the hit
                    // test with their web content instead of the button drawn
                    // on top of it, so also match the button's actual frame.
                    detection = "frame"
                } else {
                    detection = nil
                }
                if let detection, let window {
                    // In real full screen the green button means "exit full
                    // screen" — already the Windows-like behavior; leave it.
                    if boolAttribute(window, AX.fullscreen) == true { return nil }
                    appLog("green button clicked in \(target.localizedName ?? "pid \(pid)") (via \(detection))")
                    return window
                }
                // A regular app answered and the click is not on its green
                // button — an ordinary click; no need for the fallback.
                if corner.pid == pid { return nil }
            }
        }
        // The hit test failed, or answered with something that isn't the
        // window under the mouse (the green button's own hover menu is served
        // by a system process, for example). Resolve the window the window
        // server says is under the point instead.
        return fallbackWindow(pid: corner.pid, windowID: corner.windowID, at: point)
    }

    /// Finds the clicked window via the window-server ID from the pre-filter
    /// and checks the point against its green button's frame directly.
    private func fallbackWindow(pid: pid_t, windowID: CGWindowID, at point: CGPoint) -> AXUIElement? {
        guard pid > 0, windowID != 0,
              pid != ProcessInfo.processInfo.processIdentifier,
              let target = NSRunningApplication(processIdentifier: pid),
              target.activationPolicy == .regular,
              !Settings.shared.isExcluded(target.bundleIdentifier) else { return nil }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.2)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, AX.windows as CFString, &value) == .success,
              let value, CFGetTypeID(value) == CFArrayGetTypeID() else { return nil }
        let array = value as! CFArray
        for index in 0..<CFArrayGetCount(array) {
            guard let pointer = CFArrayGetValueAtIndex(array, index) else { continue }
            let window = unsafeBitCast(pointer, to: AXUIElement.self)
            guard cgWindowID(of: window) == windowID else { continue }
            AXUIElementSetMessagingTimeout(window, 0.2)
            guard let frame = greenButtonFrame(of: window),
                  frame.insetBy(dx: -2, dy: -2).contains(point),
                  boolAttribute(window, AX.fullscreen) != true else { return nil }
            appLog("green button clicked in \(target.localizedName ?? "pid \(pid)") (via window list)")
            return window
        }
        return nil
    }

    // MARK: - Maximize / restore (axQueue)

    private func toggleMaximize(window: AXUIElement) {
        // Off the event path now — allow slower apps more time than the tap
        // callback could afford.
        AXUIElementSetMessagingTimeout(window, 1.0)
        guard let current = frame(of: window),
              let target = maximizedFrame(around: current) else {
            appLog("green button: could not read the window frame — leaving it alone")
            return
        }
        let id = cgWindowID(of: window)

        // Second click on a window we maximized: restore it, Windows-style.
        // The window still counts as maximized when it sits where it settled
        // after our resize (apps rarely land on the exact requested frame) or
        // on the ideal target.
        if let id, let state = maxStates[id],
           approximatelyEqual(current, state.applied, tolerance: 32)
               || approximatelyEqual(current, target, tolerance: 32) {
            maxStates[id] = nil
            MaximizeMemory.forget(id)
            let achieved = animateFrame(of: window, from: current, to: state.original)
            appLog("green button: restored window to \(Int(achieved.width))x\(Int(achieved.height))")
            return
        }

        let achieved = animateFrame(of: window, from: current, to: target)
        if approximatelyEqual(achieved, current, tolerance: 8),
           !approximatelyEqual(current, target, tolerance: 8) {
            appLog("green button: window refused the resize (still \(Int(achieved.width))x\(Int(achieved.height)))")
            return
        }
        // Only remember frames meaningfully different from maximized, so
        // restore never "restores" to nearly-maximized.
        if let id, !approximatelyEqual(current, target, tolerance: 32) {
            maxStates[id] = MaximizeState(original: current, applied: achieved)
            MaximizeMemory.remember(original: current.size, of: id)
        }
        let clamped = approximatelyEqual(achieved, target, tolerance: 32)
            ? "" : " (app clamped it; wanted \(Int(target.width))x\(Int(target.height)))"
        appLog("green button: maximized window to \(Int(achieved.width))x\(Int(achieved.height))\(clamped)")
    }

    /// Moves the window to `end` with a short eased animation, then verifies
    /// and re-asserts the frame — some apps (Electron especially) apply
    /// accessibility resizes asynchronously and only partially, and terminals
    /// clamp to their character grid. Returns the frame the window actually
    /// settled on.
    private func animateFrame(of window: AXUIElement, from start: CGRect, to end: CGRect) -> CGRect {
        let distance = max(abs(start.minX - end.minX), abs(start.minY - end.minY),
                           abs(start.width - end.width), abs(start.height - end.height))
        if distance > 40, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let duration = 0.22
            let began = CFAbsoluteTimeGetCurrent()
            while true {
                let t = min(1, (CFAbsoluteTimeGetCurrent() - began) / duration)
                let eased = CGFloat(t * t * (3 - 2 * t)) // smoothstep ease-in-out
                setFrameOnce(of: window, to: interpolate(start, end, eased))
                if t >= 1 { break }
                usleep(8_000)
            }
        }
        var achieved = end
        for _ in 0..<3 {
            setFrameStrict(of: window, to: end)
            usleep(50_000)
            guard let now = frame(of: window) else { break }
            achieved = now
            if approximatelyEqual(now, end, tolerance: 4) { break }
        }
        return achieved
    }

    /// The visible screen area (without menu bar and Dock) in the
    /// top-left-origin coordinates the Accessibility API uses, for the screen
    /// showing most of the window.
    private func maximizedFrame(around windowFrame: CGRect) -> CGRect? {
        guard let primary = NSScreen.screens.first else { return nil }
        // NSScreen uses bottom-left-origin coordinates with the primary screen
        // at (0,0); AX and CGEvent use top-left-origin global coordinates.
        let flipHeight = primary.frame.height
        func flipped(_ rect: NSRect) -> CGRect {
            CGRect(x: rect.origin.x, y: flipHeight - rect.maxY,
                   width: rect.width, height: rect.height)
        }
        func overlap(_ screen: NSScreen) -> CGFloat {
            let intersection = flipped(screen.frame).intersection(windowFrame)
            return intersection.isNull ? 0 : intersection.width * intersection.height
        }
        guard let best = NSScreen.screens.max(by: { overlap($0) < overlap($1) }) else { return nil }
        return flipped(best.visibleFrame)
    }

    private func interpolate(_ a: CGRect, _ b: CGRect, _ t: CGFloat) -> CGRect {
        CGRect(x: a.minX + (b.minX - a.minX) * t,
               y: a.minY + (b.minY - a.minY) * t,
               width: a.width + (b.width - a.width) * t,
               height: a.height + (b.height - a.height) * t)
    }

    private func approximatelyEqual(_ a: CGRect, _ b: CGRect, tolerance: CGFloat) -> Bool {
        abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance
            && abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }

    private func setFrameOnce(of window: AXUIElement, to rect: CGRect) {
        var origin = rect.origin
        var size = rect.size
        guard let positionValue = AXValueCreate(.cgPoint, &origin),
              let sizeValue = AXValueCreate(.cgSize, &size) else { return }
        AXUIElementSetAttributeValue(window, AX.position as CFString, positionValue)
        AXUIElementSetAttributeValue(window, AX.size as CFString, sizeValue)
    }

    private func setFrameStrict(of window: AXUIElement, to rect: CGRect) {
        var origin = rect.origin
        var size = rect.size
        guard let positionValue = AXValueCreate(.cgPoint, &origin),
              let sizeValue = AXValueCreate(.cgSize, &size) else { return }
        // Position before size, then position again: some apps nudge the
        // window while resizing.
        AXUIElementSetAttributeValue(window, AX.position as CFString, positionValue)
        AXUIElementSetAttributeValue(window, AX.size as CFString, sizeValue)
        AXUIElementSetAttributeValue(window, AX.position as CFString, positionValue)
    }

    // MARK: - Accessibility helpers

    private func greenButtonFrame(of window: AXUIElement) -> CGRect? {
        let button = elementAttribute(window, AX.fullScreenButton)
            ?? elementAttribute(window, AX.zoomButton)
        // Only intercept the full-screen flavor of the button; where a plain
        // click already zooms (windows that can't go full screen), native
        // behavior is fine as it is.
        guard let button, stringAttribute(button, AX.subrole) == AX.fullScreenButtonSubrole else {
            return nil
        }
        return frame(of: button)
    }

    private func cgWindowID(of element: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        guard _AXUIElementGetWindow(element, &id) == .success, id != 0 else { return nil }
        return id
    }

    private func frame(of element: AXUIElement) -> CGRect? {
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, AX.position as CFString, &positionRef) == .success,
              AXUIElementCopyAttributeValue(element, AX.size as CFString, &sizeRef) == .success,
              let positionRef, let sizeRef,
              CFGetTypeID(positionRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue((positionRef as! AXValue), .cgPoint, &position),
              AXValueGetValue((sizeRef as! AXValue), .cgSize, &size) else { return nil }
        return CGRect(origin: position, size: size)
    }

    private func stringAttribute(_ element: AXUIElement, _ name: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private func boolAttribute(_ element: AXUIElement, _ name: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? Bool
    }

    private func elementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func ancestorWindow(of element: AXUIElement) -> AXUIElement? {
        var current = element
        for _ in 0..<25 {
            guard let parent = elementAttribute(current, AX.parent) else { return nil }
            if stringAttribute(parent, AX.role) == AX.windowRole { return parent }
            current = parent
        }
        return nil
    }
}
