import Cocoa
import ApplicationServices

// Maps an accessibility window element to its window-server ID. Private API,
// but stable for many years and the standard way to bridge AX to CGWindowList.
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement,
                                   _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Watches for clicks on windows' red close buttons. Once a click has actually
/// closed (or hidden) the window — and, in last-window mode, no real windows
/// remain — the owning application is asked to quit, the graceful equivalent
/// of Cmd-Q.
final class CloseButtonWatcher {

    // Accessibility API string constants. These are the stable public values;
    // they are spelled out because the SDK imports them with varying types.
    private enum AX {
        static let role = "AXRole"
        static let subrole = "AXSubrole"
        static let parent = "AXParent"
        static let window = "AXWindow"
        static let windows = "AXWindows"
        static let title = "AXTitle"
        static let position = "AXPosition"
        static let size = "AXSize"
        static let minimized = "AXMinimized"
        static let fullscreen = "AXFullScreen"
        static let closeButton = "AXCloseButton"        // attribute on windows
        static let windowRole = "AXWindow"
        static let closeButtonSubrole = "AXCloseButton" // subrole of the button
        static let standardWindowSubrole = "AXStandardWindow"
        static let dialogSubrole = "AXDialog"
    }

    private struct WindowInfo {
        let element: AXUIElement
        let subrole: String?
        let size: CGSize?
        let minimized: Bool
        let fullscreen: Bool
        let cgID: CGWindowID?
        let hasCloseButton: Bool
    }

    private struct WatchKey: Hashable {
        let pid: pid_t
        let windowHash: CFHashCode
    }

    private let systemWide = AXUIElementCreateSystemWide()
    private let axQueue = DispatchQueue(label: "winsome.ax")
    private var monitor: Any?
    private var activeWatches = Set<WatchKey>() // main thread only

    func start() {
        guard monitor == nil else { return }
        // Keep accessibility calls from hanging on unresponsive apps.
        AXUIElementSetMessagingTimeout(systemWide, 0.5)
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] event in
            guard let self, Settings.shared.enabled else { return }
            guard let location = event.cgEvent?.location else { return }
            self.axQueue.async { self.inspectClick(at: location) }
        }
        appLog("click monitoring started")
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        appLog("click monitoring stopped")
    }

    // MARK: - Click handling (axQueue)

    private func inspectClick(at point: CGPoint) {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hit) == .success,
              let element = hit else { return }

        let window = elementAttribute(element, AX.window) ?? ancestorWindow(of: element)
        let detection: String
        if stringAttribute(element, AX.subrole) == AX.closeButtonSubrole {
            detection = "button"
        } else if let window,
                  let frame = closeButtonFrame(of: window),
                  frame.insetBy(dx: -2, dy: -2).contains(point) {
            // Electron apps (Discord, Teams, …) often answer the hit test with
            // their web content instead of the close button drawn on top of
            // it, so also match the click against the button's actual frame.
            detection = "frame"
        } else {
            return
        }

        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid > 0 else { return }
        DispatchQueue.main.async { self.beginWatch(pid: pid, window: window, detection: detection) }
    }

    // MARK: - Watch lifecycle (main thread)

    /// The window bar closed a window on the user's behalf; treat it exactly
    /// like a red-button click so last-window quitting applies.
    func windowCloseRequested(pid: pid_t, window: AXUIElement) {
        beginWatch(pid: pid, window: window, detection: "window bar")
    }

    private func beginWatch(pid: pid_t, window: AXUIElement?, detection: String) {
        guard Settings.shared.enabled,
              pid != ProcessInfo.processInfo.processIdentifier,
              let target = NSRunningApplication(processIdentifier: pid),
              target.activationPolicy == .regular, // ignore menu bar / background agents
              !Settings.shared.isExcluded(target.bundleIdentifier) else { return }

        let key = WatchKey(pid: pid, windowHash: window.map { CFHash($0) } ?? 0)
        guard !activeWatches.contains(key) else { return }
        activeWatches.insert(key)
        appLog("close button clicked in \(target.localizedName ?? "pid \(pid)") (via \(detection))")
        scheduleTick(target: target, window: window, key: key, tick: 0)
    }

    private func scheduleTick(target: NSRunningApplication, window: AXUIElement?, key: WatchKey, tick: Int) {
        // Fast checks while the close finishes, then slower ones so a
        // "Save changes?" sheet the user is still reading stays watched.
        let delay = tick < 12 ? 0.35 : 1.0
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.runTick(target: target, window: window, key: key, tick: tick)
        }
    }

    private func runTick(target: NSRunningApplication, window: AXUIElement?, key: WatchKey, tick: Int) {
        if target.isTerminated || !Settings.shared.enabled {
            activeWatches.remove(key)
            return
        }
        if tick > 45 {
            activeWatches.remove(key)
            appLog("\(target.localizedName ?? "app"): window still open after ~50s — giving up")
            return
        }
        let pid = target.processIdentifier
        axQueue.async { [weak self] in
            guard let self else { return }
            let list = self.windowList(pid: pid)
            // Electron apps (Discord, Teams, …) hide windows on close but keep
            // them in their window list, so membership alone can't tell whether
            // a window is still open — the window server can: open means on
            // screen, minimized, or full screen on another Space.
            let snapshot = self.cgWindowSnapshot()
            let watchedOpen: Bool
            if let window, let list,
               let info = list.first(where: { CFEqual($0.element, window) }) {
                watchedOpen = self.isOpen(info, cgOnscreen: snapshot.onscreen)
            } else {
                watchedOpen = false
            }
            let openCount = list.map { windows in
                windows.filter {
                    self.isRealWindow($0) && self.isOpen($0, cgOnscreen: snapshot.onscreen)
                }.count
            }
            DispatchQueue.main.async {
                self.evaluate(target: target, window: window, key: key, tick: tick,
                              windowOpen: watchedOpen, openCount: openCount)
            }
        }
    }

    private func evaluate(target: NSRunningApplication, window: AXUIElement?, key: WatchKey,
                          tick: Int, windowOpen: Bool, openCount: Int?) {
        if target.isTerminated {
            activeWatches.remove(key)
            return
        }
        guard let openCount else {
            // App was busy or not answering accessibility calls; try again.
            scheduleTick(target: target, window: window, key: key, tick: tick + 1)
            return
        }
        let windowGone = !windowOpen
        let shouldQuit = Settings.shared.lastWindowOnly ? (windowGone && openCount == 0) : windowGone
        if shouldQuit {
            activeWatches.remove(key)
            quit(target)
        } else if windowGone {
            activeWatches.remove(key)
            appLog("\(target.localizedName ?? "app"): window closed, \(openCount) open window(s) remain — not quitting")
        } else {
            scheduleTick(target: target, window: window, key: key, tick: tick + 1)
        }
    }

    private func quit(_ target: NSRunningApplication) {
        let name = target.localizedName ?? "pid \(target.processIdentifier)"
        appLog("quitting \(name)")
        // terminate() sends the same graceful quit event as Cmd-Q, so apps with
        // unsaved changes still get to ask about them. Never force-kill.
        if !target.terminate() {
            appLog("quit request could not be delivered to \(name)")
        }
    }

    // MARK: - Diagnostics

    /// Logs every regular app's windows and close buttons, including what a
    /// hit test at each button's center returns. Triggered by SIGUSR1:
    ///   pkill -USR1 -x Winsome
    func dumpDiagnostics() {
        axQueue.async { [weak self] in self?.performDump() }
    }

    private func performDump() {
        appLog("===== diagnostics dump =====")
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            let name = app.localizedName ?? "?"
            let pid = app.processIdentifier
            guard let list = windowList(pid: pid) else {
                appLog("· \(name) [\(app.bundleIdentifier ?? "?")]: AXWindows not readable")
                continue
            }
            let cgWindows = cgWindowSnapshot()
            let realCount = list.filter(isRealWindow).count
            let openCount = list.filter {
                isRealWindow($0) && isOpen($0, cgOnscreen: cgWindows.onscreen)
            }.count
            appLog("· \(name) [\(app.bundleIdentifier ?? "?")] — \(list.count) listed, \(realCount) real, \(openCount) open")
            for info in list {
                let title = stringAttribute(info.element, AX.title) ?? ""
                let sizeText = info.size.map { "\(Int($0.width))x\(Int($0.height))" } ?? "?"
                var line = "    '\(title.prefix(40))' subrole=\(info.subrole ?? "nil") size=\(sizeText) minimized=\(info.minimized) fullscreen=\(info.fullscreen)"
                if let id = info.cgID {
                    line += " cgID=\(id) inServerList=\(cgWindows.ids.contains(id)) onscreen=\(cgWindows.onscreen.contains(id))"
                } else {
                    line += " cgID=unresolved"
                }
                if let frame = closeButtonFrame(of: info.element) {
                    let center = CGPoint(x: frame.midX, y: frame.midY)
                    var hit: AXUIElement?
                    if AXUIElementCopyElementAtPosition(systemWide, Float(center.x), Float(center.y), &hit) == .success,
                       let hit {
                        var hitPid: pid_t = 0
                        AXUIElementGetPid(hit, &hitPid)
                        let hitDescription = stringAttribute(hit, AX.subrole) ?? stringAttribute(hit, AX.role) ?? "?"
                        line += " closeBtn@(\(Int(center.x)),\(Int(center.y))) hit=\(hitDescription) pidMatch=\(hitPid == pid)"
                    } else {
                        line += " closeBtn present, hit-test failed"
                    }
                } else {
                    line += " closeBtn=none"
                }
                appLog(line)
            }
        }
        appLog("===== end dump =====")
    }

    // MARK: - Window-server helpers (axQueue)

    private struct CGSnapshot {
        let ids: Set<CGWindowID>
        let onscreen: Set<CGWindowID>
    }

    /// All windows the window server knows about (any Space, minimized or not),
    /// and which of them are on screen in the current Space.
    private func cgWindowSnapshot() -> CGSnapshot {
        guard let raw = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements],
                                                   kCGNullWindowID) as? [[String: Any]] else {
            return CGSnapshot(ids: [], onscreen: [])
        }
        var ids = Set<CGWindowID>()
        var onscreen = Set<CGWindowID>()
        for entry in raw {
            guard let number = entry[kCGWindowNumber as String] as? NSNumber else { continue }
            let id = CGWindowID(truncating: number)
            ids.insert(id)
            if (entry[kCGWindowIsOnscreen as String] as? Bool) == true {
                onscreen.insert(id)
            }
        }
        return CGSnapshot(ids: ids, onscreen: onscreen)
    }

    private func cgWindowID(of element: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        guard _AXUIElementGetWindow(element, &id) == .success, id != 0 else { return nil }
        return id
    }

    // MARK: - Accessibility helpers (axQueue)

    /// Snapshot of the app's window list, or nil when the app can't be asked
    /// right now. An empty list means "no windows".
    private func windowList(pid: pid_t) -> [WindowInfo]? {
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.5)
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(appElement, AX.windows as CFString, &value)
        if error == .noValue { return [] }
        guard error == .success, let value, CFGetTypeID(value) == CFArrayGetTypeID() else { return nil }
        let array = value as! CFArray
        var result: [WindowInfo] = []
        for index in 0..<CFArrayGetCount(array) {
            guard let pointer = CFArrayGetValueAtIndex(array, index) else { continue }
            let element = unsafeBitCast(pointer, to: AXUIElement.self)
            var minimizedRef: CFTypeRef?
            AXUIElementCopyAttributeValue(element, AX.minimized as CFString, &minimizedRef)
            var fullscreenRef: CFTypeRef?
            AXUIElementCopyAttributeValue(element, AX.fullscreen as CFString, &fullscreenRef)
            result.append(WindowInfo(element: element,
                                     subrole: stringAttribute(element, AX.subrole),
                                     size: frame(of: element)?.size,
                                     minimized: (minimizedRef as? Bool) ?? false,
                                     fullscreen: (fullscreenRef as? Bool) ?? false,
                                     cgID: cgWindowID(of: element),
                                     hasCloseButton: elementAttribute(element, AX.closeButton) != nil))
        }
        return result
    }

    /// Windows that keep an app conceptually "open": standard windows and
    /// dialogs. Tiny phantom windows some apps keep around are ignored, and a
    /// window with no subrole only counts if it can actually be closed.
    private func isRealWindow(_ window: WindowInfo) -> Bool {
        if let size = window.size, size.width < 10 || size.height < 10 { return false }
        switch window.subrole {
        case AX.standardWindowSubrole, AX.dialogSubrole: return true
        case nil: return window.hasCloseButton
        default: return false
        }
    }

    /// Whether a listed window is actually open from the user's point of view.
    /// Electron apps (Discord, Teams, Spotify, …) keep windows they merely hid
    /// on close in their window list; those are on neither the screen nor in
    /// the Dock, so they must not count. Minimized windows and full-screen
    /// windows living on another Space do count as open, Windows-taskbar style.
    /// App-level hiding deliberately does NOT count: close-to-tray apps
    /// (Discord marks itself hidden after closing its window) would otherwise
    /// never qualify as closed. The cost is small: Cmd-H only misreads as
    /// closed while a close-button watch is running, i.e. within ~50s of a
    /// red-button click on that same app.
    private func isOpen(_ window: WindowInfo, cgOnscreen: Set<CGWindowID>) -> Bool {
        if window.minimized || window.fullscreen { return true }
        guard let id = window.cgID else { return true } // can't tell — play safe
        return cgOnscreen.contains(id)
    }

    private func closeButtonFrame(of window: AXUIElement) -> CGRect? {
        guard let button = elementAttribute(window, AX.closeButton) else { return nil }
        return frame(of: button)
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
