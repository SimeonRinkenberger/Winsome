import Cocoa
import ApplicationServices

/// Smart Dock icons: every app and every Chrome profile appears in the Dock
/// exactly once. Clicking an icon whose window is already in front moves to
/// that app's or profile's next window, or minimizes it if it's the only one.
///
/// The Dock can't tell Chrome profiles apart, so each open profile gets a
/// tile of its own: a tiny helper process (WinsomeTile, see Tile/main.swift)
/// that shows the profile's color and name and speaks for all its windows.
/// Helpers launch from a generated per-profile bundle, whose name is the
/// Dock's hover label.
///
/// A pinned profile is a helper bundle kept in the Dock's pinned area. The
/// profile's tile runs from that bundle, so it sits in the pinned spot; with
/// no window open, clicking the pin opens the profile.
final class DockTiles: NSObject {

    static let notificationPrefix = "com.simeonrinkenberger.winsome.tile."

    /// The Dock adds tiles in the order helpers appear, so helpers launch one
    /// at a time with a pause between them.
    private static let launchSpacing: TimeInterval = 0.25

    private struct Tile {
        let process: Process
        let launchedAt: CFAbsoluteTime
        let pinned: Bool
        var title: String
        var minimized: Bool
        var highlighted: Bool
    }

    /// Called (on the main thread) when a tile closes a window on the user's
    /// behalf, so last-window quitting applies as for the red button.
    var closeHandler: ((pid_t, AXUIElement) -> Void)?

    private let tracker = WindowTracker()
    private let dockClicks = DockClickWatcher()
    private let hotkeys = WindowHotkeys()
    private let workQueue = DispatchQueue(label: "winsome.tiles")
    private let axQueue = DispatchQueue(label: "winsome.ax.tiles")
    private var actionObserver: NSObjectProtocol?
    private var running = false

    // Main thread only.
    private var tiles: [CGWindowID: Tile] = [:]
    /// Unpinned tiles in Dock order, including ones still waiting to launch.
    private var order: [CGWindowID] = []
    private var launching: CGWindowID?
    private var earlyExits: [CGWindowID: Int] = [:]
    private var highlighted: CGWindowID?
    /// Each profile's most recently active window.
    private var lastActive: [String: CGWindowID] = [:]
    /// The active window when the mouse last went down on the Dock. Clicking
    /// a tile activates the tile first, so this can't be read at click time.
    private var dockPress: (window: CGWindowID?, at: CFAbsoluteTime)?
    private(set) var chromeProfiles: [String] = []
    private var chromeProfilesReadAt: CFAbsoluteTime = 0

    // workQueue only.
    private var bundles: [String: URL] = [:]

    private var helperURL: URL? {
        Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("WinsomeTile")
    }

    func start() {
        guard !running else { return }
        guard helperURL.map({ FileManager.default.isExecutableFile(atPath: $0.path) }) == true else {
            appLog("dock tiles: WinsomeTile helper missing from the app bundle — feature disabled")
            return
        }
        running = true
        actionObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(DockTiles.notificationPrefix + "action"), object: nil, queue: .main
        ) { [weak self] notification in
            self?.handleAction(notification)
        }

        // Helpers left by a previous Winsome would hold the pinned spots
        // until they notice it has gone.
        let stale = NSWorkspace.shared.runningApplications.filter {
            $0.bundleIdentifier?.hasPrefix(DockTiles.notificationPrefix) == true
        }
        stale.forEach { $0.forceTerminate() }

        let pins = Settings.shared.pinnedProfiles.map { (profile: $0, url: pinBundleURL(for: $0), label: tileLabelHeadline(for: $0)) }
        let slots = Settings.shared.pinnedProfiles.map { Settings.shared.profileColorSlot(for: $0) }
        workQueue.async { [weak self] in
            guard let self else { return }
            self.removeOldTileBundles()
            let dockChanged = self.preparePins(pins, slots: slots)
            let delay: TimeInterval = dockChanged ? 2 : (stale.isEmpty ? 0 : 0.5)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self.beginTracking() }
        }
        appLog("dock tiles started")
    }

    private func beginTracking() {
        guard running else { return }
        tracker.onChange = { [weak self] entries, active in self?.sync(entries, active: active) }
        tracker.start()
        dockClicks.onAppIconClick = { [weak self] url in self?.appIconClicked(url) }
        dockClicks.onDockPress = { [weak self] in
            guard let self else { return }
            self.dockPress = (self.tracker.activeID, CFAbsoluteTimeGetCurrent())
        }
        dockClicks.start()
        hotkeys.onPress = { [weak self] number in self?.jump(to: number) }
        if Settings.shared.controlNumberSwitching { hotkeys.start() }
    }

    func stop() {
        guard running else { return }
        running = false
        if let actionObserver { DistributedNotificationCenter.default().removeObserver(actionObserver) }
        actionObserver = nil
        hotkeys.stop()
        dockClicks.stop()
        tracker.stop()
        for tile in tiles.values { tile.process.terminate() }
        tiles = [:]
        order = []
        launching = nil
        earlyExits = [:]
        highlighted = nil
        appLog("dock tiles stopped")
    }

    func setControlNumberSwitching(_ enabled: Bool) {
        Settings.shared.controlNumberSwitching = enabled
        guard running else { return }
        if enabled { hotkeys.start() } else { hotkeys.stop() }
    }

    // MARK: - Keeping tiles in step with windows (main thread)

    /// One window per open Chrome profile: the window a profile's tile is
    /// attached to. The tile speaks for all of that profile's windows.
    private func profileHolders(_ entries: [WindowTracker.Entry]) -> [WindowTracker.Entry] {
        var seen = Set<String>()
        return entries.filter { entry in
            guard let profile = entry.browserProfile, (earlyExits[entry.id] ?? 0) < 3 else { return false }
            return seen.insert(profile).inserted
        }
    }

    /// The holders whose tile lives in a pinned spot.
    private func pinHolders(_ holders: [WindowTracker.Entry]) -> Set<CGWindowID> {
        let pinned = Set(Settings.shared.pinnedProfiles)
        return Set(holders.filter { $0.browserProfile.map(pinned.contains) == true }.map(\.id))
    }

    private func windows(sharingProfileOf holder: WindowTracker.Entry) -> [WindowTracker.Entry] {
        tracker.entries.filter { $0.browserProfile == holder.browserProfile }
    }

    /// What a profile's tile shows: its most recently used window, dimmed only
    /// when every window is minimized, outlined when any window is in front.
    private func presentation(of holder: WindowTracker.Entry)
        -> (current: WindowTracker.Entry, minimized: Bool, highlighted: Bool) {
        let group = windows(sharingProfileOf: holder)
        let recent = holder.browserProfile.flatMap { lastActive[$0] }
        let current = group.first { $0.id == recent } ?? holder
        return (current, group.allSatisfy(\.minimized), group.contains { $0.id == highlighted })
    }

    private func sync(_ all: [WindowTracker.Entry], active: CGWindowID?) {
        guard running else { return }
        refreshChromeProfiles(all)
        // Clicking a tile makes the helper frontmost for a moment; keep the
        // outline where it is rather than flickering it off.
        let tileIsFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier?
            .hasPrefix(DockTiles.notificationPrefix) == true
        if active != nil || !tileIsFront { highlighted = active }
        if let highlighted, let profile = all.first(where: { $0.id == highlighted })?.browserProfile {
            lastActive[profile] = highlighted
        }

        let entries = profileHolders(all)
        let holders = pinHolders(entries)
        let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        for (id, tile) in tiles where byID[id] == nil || tile.pinned != holders.contains(id) {
            removeTile(id)
            appLog("dock tiles: window \(id) no longer needs this tile — removed")
        }
        order.removeAll { byID[$0] == nil || holders.contains($0) }
        for entry in entries where !holders.contains(entry.id) && !order.contains(entry.id) {
            order.insert(entry.id, at: orderPosition(for: entry, byID: byID))
        }
        // The Dock only ever adds at the end, so a tile that belongs in the
        // middle means relaunching the ones that should follow it.
        if let firstMissing = order.firstIndex(where: { tiles[$0] == nil }) {
            for id in order[firstMissing...] where tiles[id] != nil { removeTile(id) }
        }

        for entry in entries {
            guard var tile = tiles[entry.id] else { continue }
            let shown = presentation(of: entry)
            if tile.title != shown.current.title || tile.minimized != shown.minimized || tile.highlighted != shown.highlighted {
                tile.title = shown.current.title
                tile.minimized = shown.minimized
                tile.highlighted = shown.highlighted
                tiles[entry.id] = tile
                postUpdate(entry)
            }
        }
        launchNext()
    }

    /// Unpinned profiles stay in color-slot order so they don't swap places.
    private func orderPosition(for entry: WindowTracker.Entry, byID: [CGWindowID: WindowTracker.Entry]) -> Int {
        guard let profile = entry.browserProfile else { return order.count }
        let slot = Settings.shared.profileColorSlot(for: profile)
        let sameApp = { (id: CGWindowID) in byID[id]?.pid == entry.pid }
        if let last = order.lastIndex(where: { id in
            guard sameApp(id), let other = byID[id]?.browserProfile else { return false }
            return Settings.shared.profileColorSlot(for: other) <= slot
        }) {
            return last + 1
        }
        return order.firstIndex(where: sameApp) ?? order.count
    }

    private func removeTile(_ id: CGWindowID) {
        guard let tile = tiles[id] else { return }
        tile.process.terminationHandler = nil
        tile.process.terminate()
        tiles[id] = nil
    }

    private func launchNext() {
        guard running, launching == nil else { return }
        let entries = profileHolders(tracker.entries)
        let holders = pinHolders(entries)
        let pinnedFirst = entries.filter { holders.contains($0.id) && tiles[$0.id] == nil }
        let unpinned = order.filter { tiles[$0] == nil }.compactMap { id in entries.first { $0.id == id } }
        guard let next = pinnedFirst.first ?? unpinned.first else { return }
        launching = next.id
        launch(next, pinned: holders.contains(next.id))
    }

    private func labelArguments(_ holder: WindowTracker.Entry) -> [String] {
        let shown = presentation(of: holder)
        let label = TileLabel(entry: shown.current, knownProfiles: Settings.shared.knownProfiles)
        var arguments = ["--headline", label.headline, "--detail", label.detail]
        if let profile = holder.browserProfile {
            arguments += ["--profile", profile, "--color", "\(Settings.shared.profileColorSlot(for: profile))"]
        }
        if shown.highlighted { arguments += ["--active", "1"] }
        return arguments
    }

    private func launch(_ entry: WindowTracker.Entry, pinned: Bool) {
        let extra = labelArguments(entry)
        let pinURL = pinned ? entry.browserProfile.map(pinBundleURL(for:)) : nil
        workQueue.async { [weak self] in
            guard let self else { return }
            var process: Process?
            let bundle = pinURL.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
                ?? self.tileBundleURL(for: entry)
            if let bundle {
                let launcher = Process()
                launcher.executableURL = bundle.appendingPathComponent("Contents/MacOS/WinsomeTile")
                launcher.arguments = ["--window", "\(entry.id)", "--pid", "\(entry.pid)",
                                      "--parent", "\(ProcessInfo.processInfo.processIdentifier)",
                                      "--title", entry.title, "--app", entry.appName] + extra
                launcher.standardOutput = FileHandle.nullDevice
                launcher.standardError = FileHandle.nullDevice
                do {
                    try launcher.run()
                    process = launcher
                } catch {
                    appLog("dock tiles: could not launch a tile for \(entry.appName): \(error.localizedDescription)")
                }
            }
            DispatchQueue.main.async {
                self.finishLaunch(entry, process: process, pinned: pinned)
                DispatchQueue.main.asyncAfter(deadline: .now() + DockTiles.launchSpacing) {
                    if self.launching == entry.id { self.launching = nil }
                    self.launchNext()
                }
            }
        }
    }

    private func finishLaunch(_ entry: WindowTracker.Entry, process: Process?, pinned: Bool) {
        guard let process else {
            earlyExits[entry.id, default: 0] += 1
            return
        }
        // The feature may have been switched off, or the window closed,
        // while the helper was launching.
        let current = profileHolders(tracker.entries)
        guard running, current.contains(where: { $0.id == entry.id }),
              pinHolders(current).contains(entry.id) == pinned else {
            process.terminate()
            return
        }
        let launchedAt = CFAbsoluteTimeGetCurrent()
        process.terminationHandler = { [weak self] exited in
            DispatchQueue.main.async { self?.tileExited(entry.id, process: exited, launchedAt: launchedAt) }
        }
        let shown = presentation(of: entry)
        tiles[entry.id] = Tile(process: process, launchedAt: launchedAt, pinned: pinned, title: shown.current.title,
                               minimized: shown.minimized, highlighted: shown.highlighted)
        appLog("dock tiles: tile for '\(entry.label)' (\(entry.appName))\(pinned ? " in its pinned spot" : "") is pid \(process.processIdentifier)")
        if let latest = tracker.entries.first(where: { $0.id == entry.id }), latest != entry {
            postUpdate(latest)
        }
    }

    /// A helper ended on its own — the user chose Quit on its tile (which
    /// closes the window), or it crashed. If the window is still open in a
    /// moment, it gets a fresh tile; a helper that keeps dying is given up on.
    private func tileExited(_ id: CGWindowID, process: Process, launchedAt: CFAbsoluteTime) {
        guard tiles[id]?.process === process else { return }
        tiles[id] = nil
        order.removeAll { $0 == id }
        if CFAbsoluteTimeGetCurrent() - launchedAt < 3 {
            earlyExits[id, default: 0] += 1
            if earlyExits[id] == 3 { appLog("dock tiles: tile for window \(id) keeps exiting — giving up on it") }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.running else { return }
            self.sync(self.tracker.entries, active: self.tracker.activeID)
        }
    }

    private func postUpdate(_ holder: WindowTracker.Entry) {
        let shown = presentation(of: holder)
        let label = TileLabel(entry: shown.current, knownProfiles: Settings.shared.knownProfiles)
        var info: [String: Any] = ["window": Int(holder.id), "title": shown.current.title, "minimized": shown.minimized,
                                   "headline": label.headline, "detail": label.detail,
                                   "active": shown.highlighted]
        if let profile = holder.browserProfile {
            info["profile"] = profile
            info["color"] = Settings.shared.profileColorSlot(for: profile)
        }
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name(DockTiles.notificationPrefix + "update"), object: nil,
            userInfo: info, deliverImmediately: true)
    }

    // MARK: - Chrome's profile list (main thread)

    /// Chrome's Profiles menu is the list of profiles, read now and then so
    /// the Winsome menu can offer them and they get colors up front.
    private func refreshChromeProfiles(_ entries: [WindowTracker.Entry]) {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - chromeProfilesReadAt > 30,
              let pid = entries.first(where: { $0.bundleID == ChromeUI.bundleID })?.pid else { return }
        chromeProfilesReadAt = now
        axQueue.async { [weak self] in
            let names = ChromeUI.profileNames(pid: pid)
            DispatchQueue.main.async {
                guard let self, !names.isEmpty else { return }
                self.chromeProfiles = names
                let known = Set(Settings.shared.knownProfiles)
                names.forEach { _ = Settings.shared.profileColorSlot(for: $0) }
                guard Set(names) != known, self.running else { return }
                // A new name can change a short label ("Simeon (Work)" → "Work").
                self.tracker.entries.filter { self.tiles[$0.id] != nil }.forEach(self.postUpdate)
            }
        }
    }

    func pinnableProfiles() -> [String] {
        chromeProfiles.isEmpty ? Settings.shared.knownProfiles : chromeProfiles
    }

    // MARK: - Pinned profiles

    private func tileLabelHeadline(for profile: String) -> String {
        TileLabel.shortName(profile, knownProfiles: Settings.shared.knownProfiles)
    }

    private func pinBundleURL(for profile: String) -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let slot = Settings.shared.profileColorSlot(for: profile)
        return support.appendingPathComponent("Winsome/Launchers.noindex/\(slot)/\(DockTiles.safeFileName(profile)).app")
    }

    private static func safeFileName(_ name: String) -> String {
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return safe.isEmpty ? "Window" : safe
    }

    /// Adds or removes a profile's pin. The Dock restarts to pick it up, and
    /// tiles lose their drawing when it does, so they're all relaunched.
    func setPinned(_ profile: String, _ pinned: Bool) {
        guard running else { return }
        let url = pinBundleURL(for: profile)
        stop()
        var list = Settings.shared.pinnedProfiles.filter { $0 != profile }
        if pinned { list.append(profile) }
        Settings.shared.pinnedProfiles = list
        workQueue.async { [weak self] in
            if !pinned {
                DockPins.remove(url: url)
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + (pinned ? 0 : 1.5)) { self?.start() }
        }
    }

    /// Refreshes every pin's bundle so it matches this build. A pin whose
    /// bundle is new is added to the Dock; one that already existed is left
    /// alone, so a pin dragged out of the Dock stays out. Returns whether the
    /// Dock was restarted. workQueue only.
    private func preparePins(_ pins: [(profile: String, url: URL, label: String)], slots: [Int]) -> Bool {
        guard let helperURL else { return false }
        let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: ChromeUI.bundleID)
        var added: [(url: URL, label: String)] = []
        for (pin, slot) in zip(pins, slots) {
            let isNew = !FileManager.default.fileExists(atPath: pin.url.path)
            do {
                let info: [String: Any] = ["WinsomeProfile": pin.profile, "CFBundleIconFile": "icon"]
                try writeBundle(at: pin.url, identifier: DockTiles.notificationPrefix + "pin.\(slot)",
                                name: pin.profile, extraInfo: info)
                let resources = pin.url.appendingPathComponent("Contents/Resources")
                try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
                let render = Process()
                render.executableURL = helperURL
                render.arguments = ["--render-icon", resources.appendingPathComponent("icon.icns").path,
                                    "--headline", pin.label, "--color", "\(slot)", "--icon-app", chrome?.path ?? ""]
                try render.run()
                render.waitUntilExit()
                DockTiles.sign(pin.url)
                if isNew { added.append((pin.url, pin.profile)) }
            } catch {
                appLog("dock tiles: could not prepare the pin for \(pin.profile): \(error.localizedDescription)")
            }
        }
        guard !added.isEmpty else { return false }
        added.forEach { DockPins.add(url: $0.url, label: $0.label, restartDock: false) }
        DockPins.restartDock()
        appLog("dock tiles: pinned \(added.map(\.label).joined(separator: ", "))")
        return true
    }

    // MARK: - Helper bundles (workQueue)

    private func removeOldTileBundles() {
        bundles = [:]
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        try? FileManager.default.removeItem(at: support.appendingPathComponent("Winsome/Tiles.noindex"))
    }

    /// A copy of the helper wrapped in an app bundle named after the Chrome
    /// profile, under ~/Library/Application Support/Winsome/Tiles.noindex.
    /// Rebuilt on every launch of Winsome so it always matches the helper
    /// shipped inside the app. Each profile gets a bundle because the Dock's
    /// hover label is the bundle's name and can't change once the tile exists.
    private func tileBundleURL(for entry: WindowTracker.Entry) -> URL? {
        let profile = entry.browserProfile
        let base = entry.bundleID ?? "pid-\(entry.pid)"
        let key = profile.map { "\(base).profile\(DockTiles.stableID($0))" } ?? base
        if let existing = bundles[key] { return existing }
        let displayName = profile ?? entry.appName
        let unsafe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-")).inverted
        let safeKey = key.components(separatedBy: unsafe).joined(separator: "-")
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let bundle = support.appendingPathComponent("Winsome/Tiles.noindex/\(safeKey)/\(DockTiles.safeFileName(displayName)).app")
        do {
            try? FileManager.default.removeItem(at: bundle.deletingLastPathComponent())
            try writeBundle(at: bundle, identifier: DockTiles.notificationPrefix + safeKey, name: displayName, extraInfo: [:])
        } catch {
            appLog("dock tiles: could not prepare the tile bundle for \(displayName): \(error.localizedDescription)")
            return nil
        }
        DockTiles.sign(bundle)
        bundles[key] = bundle
        return bundle
    }

    /// Profile names can hold anything; this keeps bundle IDs valid.
    private static func stableID(_ text: String) -> String {
        Array(text.utf8).reduce(UInt32(2166136261)) { ($0 ^ UInt32($1)) &* 16777619 }.description
    }

    private func writeBundle(at bundle: URL, identifier: String, name: String, extraInfo: [String: Any]) throws {
        guard let helperURL else { return }
        let manager = FileManager.default
        let executable = bundle.appendingPathComponent("Contents/MacOS/WinsomeTile")
        try manager.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? manager.removeItem(at: executable)
        try manager.copyItem(at: helperURL, to: executable)
        var info: [String: Any] = [
            "CFBundleExecutable": "WinsomeTile",
            "CFBundleIdentifier": identifier,
            "CFBundleName": name,
            "CFBundleDisplayName": name,
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0",
            "CFBundleVersion": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1",
            "LSMinimumSystemVersion": "13.0",
            "LSUIElement": true,
            "NSHighResolutionCapable": true,
        ]
        info.merge(extraInfo) { _, new in new }
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        try "APPL????".write(to: bundle.appendingPathComponent("Contents/PkgInfo"), atomically: true, encoding: .utf8)
    }

    /// Apple silicon refuses unsigned code; an ad-hoc signature is enough.
    private static func sign(_ bundle: URL) {
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", bundle.path]
        sign.standardOutput = FileHandle.nullDevice
        sign.standardError = FileHandle.nullDevice
        try? sign.run()
        sign.waitUntilExit()
    }

    // MARK: - Requests from tiles (main thread)

    private func raise(_ entry: WindowTracker.Entry, activate: Bool) {
        let app = NSRunningApplication(processIdentifier: entry.pid)
        axQueue.async {
            AXUIElementSetMessagingTimeout(entry.element, 0.5)
            if entry.minimized { AXUtil.set(entry.element, AXUtil.minimized, false) }
            AXUtil.perform(entry.element, AXUtil.raiseAction)
            AXUtil.set(entry.element, AXUtil.main, true)
            AXUtil.set(entry.element, AXUtil.focused, true)
            guard activate else { return }
            let appElement = AXUIElementCreateApplication(entry.pid)
            AXUIElementSetMessagingTimeout(appElement, 0.5)
            AXUtil.set(appElement, AXUtil.frontmost, true)
            DispatchQueue.main.async { app?.activate() }
        }
    }

    /// An app's own Dock icon was clicked. If the app was not already in
    /// front the Dock has done the right thing; otherwise the click moves on.
    private func appIconClicked(_ url: URL) {
        guard running else { return }
        let path = url.standardizedFileURL.path
        let group = tracker.entries.filter {
            NSRunningApplication(processIdentifier: $0.pid)?.bundleURL?.standardizedFileURL.path == path
        }
        guard !group.isEmpty else { return }
        let pressedWindow = takePressedWindow()
        // Most apps restore a lone minimized window themselves, but not all.
        if group.count == 1, group[0].minimized {
            raise(group[0], activate: true)
            return
        }
        guard let pressed = pressedWindow, group.contains(where: { $0.id == pressed }) else { return }
        appLog("dock tiles: icon of the app in front clicked (\(group[0].appName), \(group.count) windows)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.advance(in: group, from: pressed, activate: false)
        }
    }

    /// The window that was in front when the Dock was just pressed, if any.
    private func takePressedWindow() -> CGWindowID? {
        defer { dockPress = nil }
        guard let press = dockPress, CFAbsoluteTimeGetCurrent() - press.at < 1.5 else { return nil }
        return press.window
    }

    /// One window: minimize it. Several: bring the next one forward.
    private func advance(in group: [WindowTracker.Entry], from pressed: CGWindowID, activate: Bool) {
        guard let index = group.firstIndex(where: { $0.id == pressed }) else { return }
        if group.count == 1 {
            minimize(group[0])
        } else {
            raise(group[(index + 1) % group.count], activate: activate)
        }
    }

    private func minimize(_ entry: WindowTracker.Entry) {
        axQueue.async { AXUtil.set(entry.element, AXUtil.minimized, true) }
    }

    /// A profile's tile was clicked or picked in ⌘-Tab.
    private func tileActivated(_ holder: WindowTracker.Entry) {
        let group = windows(sharingProfileOf: holder)
        if let pressed = takePressedWindow(), group.contains(where: { $0.id == pressed }) {
            advance(in: group, from: pressed, activate: true)
        } else {
            raise(presentation(of: holder).current, activate: true)
        }
    }

    private func handleAction(_ notification: Notification) {
        guard running, let info = notification.userInfo, let action = info["action"] as? String else { return }
        if action == "openProfile" {
            if let profile = info["profile"] as? String { openProfile(profile) }
            return
        }
        guard let raw = info["window"] as? Int,
              let holder = tracker.entries.first(where: { $0.id == CGWindowID(raw) }) else { return }
        // A tile's actions apply to its profile's most recently used window,
        // or to the one the right-click menu named.
        let group = windows(sharingProfileOf: holder)
        let current = presentation(of: holder).current
        let entry = (info["target"] as? Int).flatMap { target in group.first { $0.id == CGWindowID(target) } } ?? current
        switch action {
        case "raise":
            tileActivated(holder)
        case "window":
            appLog("dock tiles: raising '\(entry.label)' from its profile's menu")
            raise(entry, activate: true)
        case "minimize":
            appLog("dock tiles: minimizing '\(entry.label)' (\(entry.appName))")
            minimize(entry)
        case "close":
            appLog("dock tiles: closing '\(entry.label)' (\(entry.appName))")
            closeHandler?(entry.pid, entry.element)
            axQueue.async {
                if let button = AXUtil.element(entry.element, AXUtil.closeButton) {
                    AXUtil.perform(button, AXUtil.pressAction)
                }
            }
        case "tabs":
            axQueue.async {
                let tabs = ChromeUI.tabs(in: entry.element)
                DistributedNotificationCenter.default().postNotificationName(
                    Notification.Name(DockTiles.notificationPrefix + "tabs"), object: nil,
                    userInfo: ["window": raw, "titles": tabs.map(\.title),
                               "selected": tabs.firstIndex(where: \.selected) ?? -1,
                               "windowTitles": group.map(\.browserPageTitle),
                               "windowIDs": group.map { Int($0.id) },
                               "current": Int(entry.id)],
                    deliverImmediately: true)
            }
            return
        case "tab":
            guard let index = info["index"] as? Int, let title = info["tabTitle"] as? String else { return }
            appLog("dock tiles: switching '\(entry.label)' to tab \(index)")
            axQueue.async {
                let tabs = ChromeUI.tabs(in: entry.element)
                let tab = tabs.indices.contains(index) && tabs[index].title == title
                    ? tabs[index] : tabs.first { $0.title == title }
                if let tab { AXUtil.perform(tab.element, AXUtil.pressAction) }
            }
            raise(entry, activate: true)
        case "newWindow":
            appLog("dock tiles: new window in the profile of '\(entry.label)'")
            raise(entry, activate: true)
            axQueue.asyncAfter(deadline: .now() + 0.35) {
                _ = ChromeUI.press(pid: entry.pid, menu: "File", item: "New Window")
            }
        default:
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.tracker.refresh() }
    }

    /// A pin clicked with no tile running in it: bring the profile up, or
    /// open it through Chrome's Profiles menu, launching Chrome if need be.
    private func openProfile(_ profile: String) {
        if let holder = tracker.entries.first(where: { $0.browserProfile == profile }) {
            raise(presentation(of: holder).current, activate: true)
            return
        }
        appLog("dock tiles: opening Chrome profile \(profile)")
        if NSRunningApplication.runningApplications(withBundleIdentifier: ChromeUI.bundleID).isEmpty,
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: ChromeUI.bundleID) {
            NSWorkspace.shared.openApplication(at: url, configuration: .init())
        }
        pressProfile(profile, attemptsLeft: 24)
    }

    private func pressProfile(_ profile: String, attemptsLeft: Int) {
        guard attemptsLeft > 0 else {
            appLog("dock tiles: Chrome's Profiles menu never offered \(profile)")
            return
        }
        guard let chrome = NSRunningApplication.runningApplications(withBundleIdentifier: ChromeUI.bundleID).first else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.pressProfile(profile, attemptsLeft: attemptsLeft - 1)
            }
            return
        }
        axQueue.async { [weak self] in
            let pressed = ChromeUI.press(pid: chrome.processIdentifier, menu: "Profiles", item: profile)
            DispatchQueue.main.async {
                if pressed {
                    chrome.activate()
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        self?.pressProfile(profile, attemptsLeft: attemptsLeft - 1)
                    }
                }
            }
        }
    }

    // MARK: - Control-number switching

    /// ⌃1 is the first profile: pinned ones in their Dock order, then any
    /// others left to right. A closed pinned profile opens.
    private func jump(to number: Int) {
        guard running else { return }
        let entries = profileHolders(tracker.entries)
        let holders = pinHolders(entries)
        let urls = Dictionary(Settings.shared.pinnedProfiles.map { (pinBundleURL(for: $0).absoluteString, $0) },
                              uniquingKeysWith: { first, _ in first })
        let pins = DockPins.sorted(Array(urls.keys)).compactMap { urls[$0] }

        var targets: [() -> Void] = pins.map { profile in
            { [weak self] in self?.openProfile(profile) }
        }
        for id in order where !holders.contains(id) {
            if let profile = entries.first(where: { $0.id == id })?.browserProfile {
                targets.append { [weak self] in self?.openProfile(profile) }
            }
        }
        guard targets.indices.contains(number - 1) else { return }
        appLog("dock tiles: Control-\(number)")
        targets[number - 1]()
    }

    // MARK: - Diagnostics

    func describeForDiagnostics() -> [String] {
        var lines = tracker.describeForDiagnostics()
        lines.append("tiles: " + tiles.map { "\($0.key)→pid \($0.value.process.processIdentifier)\($0.value.pinned ? " pinned" : "")" }.sorted().joined(separator: ", "))
        lines.append("tile order: " + order.map(String.init).joined(separator: ", "))
        lines.append("highlighted: \(highlighted.map(String.init) ?? "none")")
        lines.append("dock items: " + dockClicks.describeDockItems().joined(separator: " | "))
        return lines
    }
}

// MARK: - Dock clicks

/// Notices plain clicks on app icons in the Dock, via the Dock's own
/// accessibility tree, and reports the clicked app's bundle URL.
final class DockClickWatcher {

    var onAppIconClick: ((URL) -> Void)? // main thread
    var onDockPress: (() -> Void)?       // main thread, as the mouse goes down

    private let systemWide = AXUIElementCreateSystemWide()
    private let queue = DispatchQueue(label: "winsome.ax.dock")
    private var monitor: Any?

    func start() {
        guard monitor == nil else { return }
        AXUIElementSetMessagingTimeout(systemWide, 0.5)
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
            guard let self,
                  event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                  let location = event.cgEvent?.location else { return }
            let isDown = event.type == .leftMouseDown
            self.queue.async {
                if !isDown {
                    self.inspect(location)
                } else if DockClickWatcher.isInDock(location) {
                    DispatchQueue.main.async { self.onDockPress?() }
                }
            }
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func inspect(_ point: CGPoint) {
        guard DockClickWatcher.isInDock(point) else { return }
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hit) == .success,
              let element = hit,
              AXUtil.string(element, AXUtil.role) == "AXDockItem",
              AXUtil.string(element, AXUtil.subrole) == "AXApplicationDockItem",
              let url = DockClickWatcher.url(of: element) else { return }
        DispatchQueue.main.async { self.onAppIconClick?(url) }
    }

    /// Cheap pre-filter: is the point inside the Dock's own window?
    private static func isInDock(_ point: CGPoint) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return true
        }
        let dockLevel = Int(CGWindowLevelForKey(.dockWindow))
        for entry in list where (entry[kCGWindowOwnerName as String] as? String) == "Dock" {
            guard (entry[kCGWindowLayer as String] as? Int) == dockLevel,
                  let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else { continue }
            if bounds.contains(point) { return true }
        }
        return false
    }

    private static func url(of element: AXUIElement) -> URL? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXURL" as CFString, &value) == .success,
              let url = value as? NSURL else { return nil }
        return url as URL
    }

    func describeDockItems() -> [String] {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else {
            return ["Dock not running"]
        }
        let app = AXUIElementCreateApplication(dock.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let list = AXUtil.elements(app, "AXChildren")?.first,
              let items = AXUtil.elements(list, "AXChildren") else { return ["Dock items not readable"] }
        return items.compactMap { item in
            guard AXUtil.string(item, AXUtil.subrole) == "AXApplicationDockItem" else { return nil }
            let title = AXUtil.string(item, AXUtil.title) ?? "?"
            let name = DockClickWatcher.url(of: item)?.lastPathComponent ?? "?"
            return "\(title) [\(name)]"
        }
    }
}
