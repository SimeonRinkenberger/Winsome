import Cocoa
import ApplicationServices

/// Keeps an up-to-date list of the windows a user would call open, across
/// every regular app: on screen in the current Space, minimized, full screen
/// on its own Space, or on another Space (remembered from when they were
/// last seen, so switching Spaces doesn't lose them). Windows an Electron
/// app merely hid on close, and windows of apps hidden with ⌘H, don't count.
///
/// Polls the Accessibility API on a background queue, gated on a cheap
/// window-server signature so idle cost stays low, and reports changes on
/// the main thread.
final class WindowTracker {

    struct Entry: Equatable {
        let id: CGWindowID
        let pid: pid_t
        let bundleID: String?
        let title: String
        let appName: String
        let minimized: Bool
        let element: AXUIElement

        var label: String { title.isEmpty ? appName : title }

        /// The Chrome profile this window belongs to. Chrome ends window
        /// titles with "… - Google Chrome - Profile Name" when the Mac has
        /// more than one profile, so nothing needs reading from Chrome's data.
        var browserProfile: String? {
            guard let marker = chromeTitleMarker else { return nil }
            let name = title[marker.upperBound...].trimmingCharacters(in: .whitespaces)
            return name.isEmpty ? nil : name
        }

        /// The page's own title, without Chrome's name and the profile.
        var browserPageTitle: String {
            chromeTitleMarker.map { String(title[..<$0.lowerBound]) } ?? title
        }

        private var chromeTitleMarker: Range<String.Index>? {
            guard bundleID?.hasPrefix("com.google.Chrome") == true else { return nil }
            return title.range(of: " - \(appName) - ", options: .backwards)
        }

        static func == (a: Entry, b: Entry) -> Bool {
            a.id == b.id && a.pid == b.pid && a.title == b.title && a.appName == b.appName
                && a.minimized == b.minimized
        }
    }

    private struct AppSnapshot {
        let pid: pid_t
        let name: String
        let bundleID: String?
        let hidden: Bool
    }

    /// Called on the main thread whenever the list or the active window changes.
    var onChange: (([Entry], CGWindowID?) -> Void)?

    // Main thread only.
    private(set) var entries: [Entry] = []
    private(set) var activeID: CGWindowID?
    private var order: [CGWindowID] = []
    private var lastSpaceChange: CFAbsoluteTime = 0

    private let axQueue = DispatchQueue(label: "redquits.ax.tracker")
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var running = false
    private var refreshing = false

    // axQueue only.
    private var isReal: [CGWindowID: Bool] = [:]       // a window's kind never changes
    private var lastOpen: [CGWindowID: CFAbsoluteTime] = [:]
    private var offSpace = Set<CGWindowID>()           // open, but on another Space
    private var lastSignature = 0
    private var lastFullPass: CFAbsoluteTime = 0

    func start() {
        guard !running else { return }
        running = true
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.refresh(force: false)
        }
        let center = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
        ]
        for name in names {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.refresh()
            })
        }
        observers.append(center.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            self?.lastSpaceChange = CFAbsoluteTimeGetCurrent()
            self?.refresh()
        })
        refresh()
    }

    func stop() {
        guard running else { return }
        running = false
        timer?.invalidate()
        timer = nil
        let center = NSWorkspace.shared.notificationCenter
        observers.forEach { center.removeObserver($0) }
        observers = []
        entries = []
        order = []
        activeID = nil
        axQueue.async { [self] in
            isReal = [:]
            lastOpen = [:]
            offSpace = []
            lastSignature = 0
        }
    }

    /// Snapshots the running apps on the main thread, reads their windows on
    /// the accessibility queue, then applies the result back on main. The
    /// accessibility sweep is the expensive part, so unless forced it only
    /// runs when the window server reports a change (or every couple of
    /// seconds, to pick up retitled windows).
    func refresh(force: Bool = true) {
        guard running, !refreshing else { return }
        refreshing = true
        var apps: [AppSnapshot] = []
        let ownPrefix = Bundle.main.bundleIdentifier ?? "com.simeonrinkenberger.redquits"
        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular, !app.isTerminated,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                  !(app.bundleIdentifier?.hasPrefix(ownPrefix) ?? false) else { continue } // RedQuits and its tiles
            apps.append(AppSnapshot(pid: app.processIdentifier, name: app.localizedName ?? "App",
                                    bundleID: app.bundleIdentifier, hidden: app.isHidden))
        }
        let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let spaceChangedAt = lastSpaceChange
        axQueue.async { [weak self] in
            guard let self else { return }
            let server = AXUtil.windowServerSnapshot()
            // Only the tracked apps' windows matter for change detection;
            // tooltips, menus and other system windows come and go constantly.
            let tracked = Set(apps.map(\.pid))
            var hasher = Hasher()
            for id in server.ids where tracked.contains(server.owner[id] ?? 0) {
                hasher.combine(id)
                hasher.combine(server.onscreen.contains(id))
            }
            hasher.combine(frontPid ?? 0)
            // Switching windows inside the front app must count as a change.
            hasher.combine(frontPid.flatMap { server.frontWindow[$0] } ?? 0)
            hasher.combine(apps.map { "\($0.pid):\($0.hidden)" })
            let signature = hasher.finalize()
            let now = CFAbsoluteTimeGetCurrent()
            guard force || signature != self.lastSignature || now - self.lastFullPass > 3 else {
                DispatchQueue.main.async { self.refreshing = false }
                return
            }
            self.lastSignature = signature
            self.lastFullPass = now
            let (fresh, active, unreadable) = self.collect(apps: apps, frontPid: frontPid, server: server,
                                                           spaceChangedAt: spaceChangedAt, now: now)
            DispatchQueue.main.async { self.apply(fresh: fresh, active: active, unreadable: unreadable) }
        }
    }

    // axQueue
    private func collect(apps: [AppSnapshot], frontPid: pid_t?, server: AXUtil.WindowServerSnapshot,
                         spaceChangedAt: CFAbsoluteTime, now: CFAbsoluteTime) -> ([Entry], CGWindowID?, Set<pid_t>) {
        isReal = isReal.filter { server.ids.contains($0.key) }
        var result: [Entry] = []
        var active: CGWindowID?
        var unreadable = Set<pid_t>()
        for app in apps {
            let appElement = AXUIElementCreateApplication(app.pid)
            AXUIElementSetMessagingTimeout(appElement, 0.25)
            guard let windows = AXUtil.elements(appElement, AXUtil.windows) else {
                unreadable.insert(app.pid)
                continue
            }
            var focused: CGWindowID?
            if app.pid == frontPid, let window = AXUtil.element(appElement, AXUtil.focusedWindow) {
                focused = AXUtil.windowID(of: window)
            }
            for window in windows {
                guard let id = AXUtil.windowID(of: window), server.ids.contains(id) else { continue }
                let real: Bool
                if let known = isReal[id] {
                    real = known
                } else {
                    real = AXUtil.isRealWindow(window, subrole: AXUtil.string(window, AXUtil.subrole))
                    isReal[id] = real
                }
                guard real else { continue }

                let onscreen = server.onscreen.contains(id)
                var minimized = false
                var fullscreen = false
                if !onscreen {
                    minimized = AXUtil.bool(window, AXUtil.minimized) ?? false
                    if !minimized { fullscreen = AXUtil.bool(window, AXUtil.fullscreen) ?? false }
                }
                var open = onscreen || minimized || fullscreen
                if app.hidden {
                    open = false
                } else if open {
                    offSpace.remove(id)
                } else if offSpace.contains(id) {
                    open = true
                } else if let seen = lastOpen[id], now - seen < 3, now - spaceChangedAt < 2.5 {
                    // Vanished from the screen right as the Space changed:
                    // it is on the Space we just left, not closed.
                    offSpace.insert(id)
                    open = true
                }
                guard open else {
                    offSpace.remove(id)
                    continue
                }
                lastOpen[id] = now
                result.append(Entry(id: id, pid: app.pid, bundleID: app.bundleID,
                                    title: AXUtil.string(window, AXUtil.title) ?? "",
                                    appName: app.name, minimized: minimized, element: window))
                if id == focused { active = id }
            }
        }
        let present = Set(result.map(\.id))
        offSpace = offSpace.intersection(present)
        lastOpen = lastOpen.filter { now - $0.value < 10 }
        return (result, active, unreadable)
    }

    // Main thread. Keeps windows in the order they first appeared, with new
    // windows of an app slotted in after that app's other windows.
    private func apply(fresh newlyRead: [Entry], active newActive: CGWindowID?, unreadable: Set<pid_t>) {
        refreshing = false
        guard running else { return }
        // A busy app can fail to answer for a moment. That doesn't mean its
        // windows closed, so they stay as they were until it answers.
        let kept = entries.filter { unreadable.contains($0.pid) }
        let fresh = newlyRead + kept
        let active = newActive ?? kept.first { $0.id == activeID }?.id
        var byID: [CGWindowID: Entry] = [:]
        for entry in fresh where byID[entry.id] == nil { byID[entry.id] = entry }
        var newOrder = order.filter { byID[$0] != nil }
        for entry in fresh where !newOrder.contains(entry.id) {
            if let last = newOrder.lastIndex(where: { byID[$0]?.pid == entry.pid }) {
                newOrder.insert(entry.id, at: last + 1)
            } else {
                newOrder.append(entry.id)
            }
        }
        let ordered = newOrder.compactMap { byID[$0] }
        let changed = ordered != entries || active != activeID
        order = newOrder
        entries = ordered
        activeID = active
        if changed { onChange?(entries, activeID) }
    }

    func describeForDiagnostics() -> [String] {
        entries.map { entry in
            "\(entry.id == activeID ? "*" : " ") '\(entry.label.prefix(40))' app=\(entry.appName) pid=\(entry.pid) id=\(entry.id) minimized=\(entry.minimized)"
        }
    }
}
