import Cocoa
import ApplicationServices
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {

    private let watcher = CloseButtonWatcher()
    private let greenWatcher = GreenButtonWatcher()
    private let snap = SnapController()
    private let dockTiles = DockTiles()
    private let edgeMotion = EdgeMotion()
    private let f3Screenshot = F3Screenshot()
    private let swipeDownPaste = SwipeDownPaste()
    private var statusItem: NSStatusItem!
    private var trusted = false
    private var trustTimer: Timer?
    private var diagnosticsSignal: DispatchSourceSignal?
    private var wakeObserver: Any?

    private let menu = NSMenu()
    private let excludedMenu = NSMenu(title: "Excluded Apps")
    private let edgeMotionMenu = NSMenu(title: "Trackpad Edge Motion")
    private let chromePinsMenu = NSMenu(title: "Chrome Profiles in Dock")
    private let statusLine = NSMenuItem(title: "Winsome", action: nil, keyEquivalent: "")
    private var permissionItem: NSMenuItem!
    private var enabledItem: NSMenuItem!
    private var modeItem: NSMenuItem!
    private var greenItem: NSMenuItem!
    private var snapItem: NSMenuItem!
    private var dockTilesItem: NSMenuItem!
    private var chromePinsItem: NSMenuItem!
    private var controlNumberItem: NSMenuItem!
    private var f3Item: NSMenuItem!
    private var swipePasteItem: NSMenuItem!
    private var edgeMotionModeItems: [EdgeMotionMode: NSMenuItem] = [:]
    private var edgeMotionSpeedItems: [EdgeMotionSpeed: NSMenuItem] = [:]
    private var loginItem: NSMenuItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppLog.setUp()
        exitIfAlreadyRunning()
        Migration.runIfNeeded()
        buildMenu()
        let swipe = swipeDownPaste
        edgeMotion.onTouches = { swipe.receive($0) }
        buildStatusItem()
        installDiagnosticsSignal()
        dockTiles.closeHandler = { [weak self] pid, window in
            self?.watcher.windowCloseRequested(pid: pid, window: window)
        }

        // Prompts the user to grant Accessibility access on first launch.
        trusted = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        if trusted {
            startFeatures()
        }
        trustTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.refreshTrust()
        }
        refreshStatusIcon()

        // The global click monitor can go stale across sleep/wake; re-arm it.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            appLog("system woke from sleep — re-arming click monitor")
            if self.trusted {
                self.watcher.stop()
                self.watcher.start()
                self.greenWatcher.stop()
                self.greenWatcher.start()
                self.snap.stop()
                self.snap.start()
                self.edgeMotion.restart()
            }
        }

        appLog("launched (accessibility trusted: \(trusted))")
    }

    /// `pkill -USR1 -x Winsome` makes the app log a full accessibility
    /// snapshot of every running app's windows to ~/Library/Logs/Winsome.log.
    private func installDiagnosticsSignal() {
        signal(SIGUSR1, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            appLog("SIGUSR1 received — dumping diagnostics")
            appLog("dock tiles:")
            self.dockTiles.describeForDiagnostics().forEach { appLog("    \($0)") }
            self.watcher.dumpDiagnostics()
        }
        source.resume()
        diagnosticsSignal = source
    }

    private func exitIfAlreadyRunning() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        if !others.isEmpty {
            appLog("another instance is already running — exiting")
            NSApp.terminate(nil)
        }
    }

    // MARK: - Feature lifecycle

    /// Everything needs Accessibility access, so nothing runs until it is granted.
    private func startFeatures() {
        watcher.start()
        greenWatcher.start()
        snap.start()
        if Settings.shared.dockTiles { dockTiles.start() }
        if Settings.shared.trackpadListenerNeeded { edgeMotion.start() }
        if Settings.shared.f3Screenshot { f3Screenshot.start() }
    }

    private func stopFeatures() {
        watcher.stop()
        greenWatcher.stop()
        snap.stop()
        dockTiles.stop()
        edgeMotion.stop()
        f3Screenshot.stop()
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Tiles are helper processes; take them down with us.
        dockTiles.stop()
    }

    // MARK: - Status item & menu

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.menu = menu
        refreshStatusIcon()
    }

    private func buildMenu() {
        menu.delegate = self
        menu.addItem(statusLine)

        permissionItem = NSMenuItem(title: "Grant Accessibility Access…",
                                    action: #selector(openAccessibilitySettings), keyEquivalent: "")
        permissionItem.target = self
        permissionItem.toolTip = "If the switch in System Settings is already on but Winsome still shows this, remove Winsome from the Accessibility list with the − button, then add it back."
        menu.addItem(permissionItem)
        menu.addItem(.separator())

        enabledItem = NSMenuItem(title: "Enabled", action: #selector(toggleEnabled), keyEquivalent: "")
        enabledItem.target = self
        enabledItem.toolTip = "Pauses the red and green button behaviors. Snap layouts, Dock icons and the trackpad and key extras have their own switches."
        menu.addItem(enabledItem)

        modeItem = NSMenuItem(title: "Quit Only When Last Window Closes",
                              action: #selector(toggleMode), keyEquivalent: "")
        modeItem.target = self
        modeItem.toolTip = "On: closing an app's last window quits it (like Windows). Off: any red-button click quits the whole app."
        menu.addItem(modeItem)

        greenItem = NSMenuItem(title: "Green Button Maximizes",
                               action: #selector(toggleGreen), keyEquivalent: "")
        greenItem.target = self
        greenItem.toolTip = "On: clicking the green button maximizes the window (like Windows) instead of entering full screen; clicking again restores it. ⌥-click and the button's hover menu keep their native behavior."
        menu.addItem(greenItem)

        snapItem = NSMenuItem(title: "Snap Layouts When Dragging", action: #selector(toggleSnap), keyEquivalent: "")
        snapItem.target = self
        snapItem.toolTip = "Drag a window toward the top of a screen (or onto another screen) and a layout picker drops down: drop it on full screen, halves, thirds, two-thirds or quarters. Dragging a maximized window shrinks it back to its earlier size."
        menu.addItem(snapItem)
        menu.addItem(.separator())

        dockTilesItem = NSMenuItem(title: "Smart Dock Icons", action: #selector(toggleDockTiles), keyEquivalent: "")
        dockTilesItem.target = self
        dockTilesItem.toolTip = "Gives each open Chrome profile one colored Dock icon. Clicking the icon of whatever's in front moves to its next window, or minimizes it if it has only one."
        menu.addItem(dockTilesItem)

        chromePinsItem = NSMenuItem(title: "Chrome Profiles in Dock", action: nil, keyEquivalent: "")
        chromePinsItem.toolTip = "Keeps a Chrome profile's colored icon pinned in one spot in the Dock. With no window open, clicking it opens the profile."
        chromePinsMenu.delegate = self
        chromePinsItem.submenu = chromePinsMenu
        menu.addItem(chromePinsItem)

        controlNumberItem = NSMenuItem(title: "Control-Number Switches Windows", action: #selector(toggleControlNumber), keyEquivalent: "")
        controlNumberItem.target = self
        controlNumberItem.toolTip = "⌃1 through ⌃9 jump to your Chrome profiles, in their Dock order. Turn off if another app needs those keys."
        menu.addItem(controlNumberItem)

        let edgeRoot = NSMenuItem(title: "Trackpad Edge Motion", action: nil, keyEquivalent: "")
        edgeRoot.toolTip = "When a finger sliding on the trackpad reaches its edge, the pointer keeps moving that way until the finger moves back or lifts — so a drag never runs out of trackpad."
        edgeMotionMenu.delegate = self
        for mode in EdgeMotionMode.allCases {
            let item = NSMenuItem(title: mode.title, action: #selector(selectEdgeMotionMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            edgeMotionMenu.addItem(item)
            edgeMotionModeItems[mode] = item
        }
        edgeMotionMenu.addItem(.separator())
        let speedHeader = NSMenuItem(title: "Speed", action: nil, keyEquivalent: "")
        edgeMotionMenu.addItem(speedHeader)
        for speed in EdgeMotionSpeed.allCases {
            let item = NSMenuItem(title: speed.title, action: #selector(selectEdgeMotionSpeed(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = speed.rawValue
            item.indentationLevel = 1
            edgeMotionMenu.addItem(item)
            edgeMotionSpeedItems[speed] = item
        }
        edgeRoot.submenu = edgeMotionMenu
        menu.addItem(edgeRoot)

        swipePasteItem = NSMenuItem(title: "Four-Finger Swipe Down Pastes", action: #selector(toggleSwipePaste), keyEquivalent: "")
        swipePasteItem.target = self
        swipePasteItem.toolTip = "Swiping down with four fingers on the trackpad pastes (⌘V). Turn off App Exposé in System Settings → Trackpad → More Gestures if it's also set to a four-finger swipe down."
        menu.addItem(swipePasteItem)

        f3Item = NSMenuItem(title: "F3 Takes Screenshot to Clipboard", action: #selector(toggleF3), keyEquivalent: "")
        f3Item.target = self
        f3Item.toolTip = "F3 does ⌃⇧⌘4 (pick an area, copy it to the clipboard) instead of opening Mission Control."
        menu.addItem(f3Item)
        menu.addItem(.separator())

        let excludedRoot = NSMenuItem(title: "Excluded Apps", action: nil, keyEquivalent: "")
        excludedMenu.delegate = self
        excludedRoot.submenu = excludedMenu
        menu.addItem(excludedRoot)
        menu.addItem(.separator())

        loginItem = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin), keyEquivalent: "")
        loginItem.target = self
        menu.addItem(loginItem)
        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Winsome", action: #selector(quitSelf), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === excludedMenu {
            rebuildExcludedMenu()
        } else if menu === edgeMotionMenu {
            refreshEdgeMotionMenu()
        } else if menu === chromePinsMenu {
            rebuildChromePinsMenu()
        } else {
            refreshMainMenu()
        }
    }

    private func refreshMainMenu() {
        statusLine.title = trusted
            ? (Settings.shared.enabled ? "Winsome — watching" : "Winsome — paused")
            : "Winsome — needs Accessibility access"
        permissionItem.isHidden = trusted
        enabledItem.state = Settings.shared.enabled ? .on : .off
        modeItem.state = Settings.shared.lastWindowOnly ? .on : .off
        greenItem.state = Settings.shared.greenMaximizes ? .on : .off
        snapItem.state = Settings.shared.snapLayouts ? .on : .off
        dockTilesItem.state = Settings.shared.dockTiles ? .on : .off
        chromePinsItem.isEnabled = Settings.shared.dockTiles
        controlNumberItem.isEnabled = Settings.shared.dockTiles
        controlNumberItem.state = Settings.shared.controlNumberSwitching ? .on : .off
        swipePasteItem.state = Settings.shared.swipeDownPaste ? .on : .off
        f3Item.state = Settings.shared.f3Screenshot ? .on : .off
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    private func refreshEdgeMotionMenu() {
        let mode = Settings.shared.edgeMotionMode
        for (value, item) in edgeMotionModeItems { item.state = value == mode ? .on : .off }
        let speed = Settings.shared.edgeMotionSpeed
        for (value, item) in edgeMotionSpeedItems { item.state = value == speed ? .on : .off }
    }

    private func rebuildChromePinsMenu() {
        chromePinsMenu.removeAllItems()
        let profiles = dockTiles.pinnableProfiles()
        guard !profiles.isEmpty else {
            chromePinsMenu.addItem(NSMenuItem(title: "Open Chrome to see its profiles", action: nil, keyEquivalent: ""))
            return
        }
        let pinned = Set(Settings.shared.pinnedProfiles)
        for profile in profiles {
            let item = NSMenuItem(title: profile, action: #selector(toggleChromePin(_:)), keyEquivalent: "")
            item.target = self
            item.state = pinned.contains(profile) ? .on : .off
            chromePinsMenu.addItem(item)
        }
    }

    private func rebuildExcludedMenu() {
        excludedMenu.removeAllItems()
        let excluded = Settings.shared.excludedApps

        let header = NSMenuItem(title: "Click an app to exclude or include it", action: nil, keyEquivalent: "")
        excludedMenu.addItem(header)
        excludedMenu.addItem(.separator())

        var entries: [(name: String, bundleID: String)] = []
        var seen = Set<String>()
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard let id = app.bundleIdentifier, id != Bundle.main.bundleIdentifier, !seen.contains(id) else { continue }
            seen.insert(id)
            entries.append((app.localizedName ?? id, id))
        }
        for (id, name) in excluded where !seen.contains(id) {
            entries.append(("\(name) (not running)", id))
        }

        for entry in entries.sorted(by: { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) {
            let item = NSMenuItem(title: entry.name, action: #selector(toggleExcluded(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = entry.bundleID
            item.state = excluded[entry.bundleID] != nil ? .on : .off
            excludedMenu.addItem(item)
        }
    }

    // MARK: - Actions

    @objc private func toggleEnabled() {
        Settings.shared.enabled.toggle()
        refreshStatusIcon()
    }

    @objc private func toggleMode() {
        Settings.shared.lastWindowOnly.toggle()
    }

    @objc private func toggleGreen() {
        Settings.shared.greenMaximizes.toggle()
    }

    @objc private func toggleSnap() {
        snap.enabled.toggle()
        appLog("snap layouts: \(snap.enabled)")
    }

    @objc private func toggleDockTiles() {
        Settings.shared.dockTiles.toggle()
        guard trusted else { return }
        if Settings.shared.dockTiles {
            dockTiles.start()
        } else {
            dockTiles.stop()
        }
    }

    @objc private func toggleChromePin(_ sender: NSMenuItem) {
        dockTiles.setPinned(sender.title, sender.state != .on)
    }

    @objc private func toggleControlNumber() {
        dockTiles.setControlNumberSwitching(!Settings.shared.controlNumberSwitching)
    }

    @objc private func selectEdgeMotionMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = EdgeMotionMode(rawValue: raw) else { return }
        Settings.shared.edgeMotionMode = mode
        appLog("edge motion mode: \(mode.rawValue)")
        guard trusted else { return }
        updateTrackpadListener()
    }

    private func updateTrackpadListener() {
        if Settings.shared.trackpadListenerNeeded {
            edgeMotion.start()
        } else {
            edgeMotion.stop()
        }
    }

    @objc private func toggleSwipePaste() {
        Settings.shared.swipeDownPaste.toggle()
        appLog("four-finger swipe down paste: \(Settings.shared.swipeDownPaste)")
        guard trusted else { return }
        updateTrackpadListener()
    }

    @objc private func toggleF3() {
        Settings.shared.f3Screenshot.toggle()
        guard trusted else { return }
        if Settings.shared.f3Screenshot {
            f3Screenshot.start()
        } else {
            f3Screenshot.stop()
        }
    }

    @objc private func selectEdgeMotionSpeed(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let speed = EdgeMotionSpeed(rawValue: raw) else { return }
        Settings.shared.edgeMotionSpeed = speed
        appLog("edge motion speed: \(speed.rawValue)")
    }

    @objc private func toggleExcluded(_ sender: NSMenuItem) {
        guard let bundleID = sender.representedObject as? String else { return }
        let name = sender.title.replacingOccurrences(of: " (not running)", with: "")
        Settings.shared.toggleExcluded(bundleID: bundleID, name: name)
    }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
                if service.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                }
            }
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Could not update the login item"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    @objc private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quitSelf() {
        NSApp.terminate(nil)
    }

    // MARK: - State

    private func refreshTrust() {
        let nowTrusted = AXIsProcessTrusted()
        guard nowTrusted != trusted else { return }
        trusted = nowTrusted
        if trusted {
            startFeatures()
        } else {
            stopFeatures()
        }
        refreshStatusIcon()
        appLog("accessibility trust changed: \(trusted)")
    }

    private func refreshStatusIcon() {
        // Four panes: a nod to the Windows logo. Dotted while paused.
        let symbols: [String]
        if !trusted {
            symbols = ["exclamationmark.circle"]
        } else if Settings.shared.enabled {
            symbols = ["squareshape.split.2x2", "square.grid.2x2.fill"]
        } else {
            symbols = ["squareshape.split.2x2.dotted", "square.grid.2x2"]
        }
        let image = symbols.lazy.compactMap { NSImage(systemSymbolName: $0, accessibilityDescription: "Winsome") }.first
        image?.isTemplate = true
        statusItem?.button?.image = image
    }
}
