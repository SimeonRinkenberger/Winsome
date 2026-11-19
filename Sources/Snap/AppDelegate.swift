import AppKit
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let controller = SnapController()
    private var permissionTimer: Timer?

    private var enabledItem: NSMenuItem!
    private var loginItem: NSMenuItem!
    private var permissionItem: NSMenuItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        setUpStatusItem()
        if AXIsProcessTrusted() {
            controller.start()
        } else {
            promptForPermission()
        }
    }

    private func setUpStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            let image = NSImage(systemSymbolName: "rectangle.grid.2x2", accessibilityDescription: "Smaccer")
                ?? NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: "Smaccer")
            image?.isTemplate = true
            button.image = image
            button.toolTip = "Smaccer — drag a window toward the top of a screen"
        }

        enabledItem = NSMenuItem(title: "Snap Layouts Enabled", action: #selector(toggleEnabled(_:)), keyEquivalent: "")
        loginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin(_:)), keyEquivalent: "")
        permissionItem = NSMenuItem(title: "Grant Accessibility Access…", action: #selector(openAccessibilitySettings(_:)), keyEquivalent: "")
        let quitItem = NSMenuItem(title: "Quit Smaccer", action: #selector(quit(_:)), keyEquivalent: "q")

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        for item in [enabledItem!, loginItem!, permissionItem!, quitItem] {
            item.target = self
        }
        menu.addItem(enabledItem)
        menu.addItem(loginItem)
        menu.addItem(.separator())
        menu.addItem(permissionItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)
        statusItem.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        let trusted = AXIsProcessTrusted()
        enabledItem.state = controller.enabled ? .on : .off
        enabledItem.isEnabled = trusted
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        permissionItem.isHidden = trusted
    }

    @objc private func toggleEnabled(_ sender: Any?) {
        controller.enabled.toggle()
    }

    @objc private func toggleLogin(_ sender: Any?) {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            NSLog("Smaccer: failed to update login item: \(error)")
        }
    }

    @objc private func openAccessibilitySettings(_ sender: Any?) {
        promptForPermission()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quit(_ sender: Any?) {
        NSApp.terminate(nil)
    }

    /// Shows the system Accessibility prompt, then polls until access is
    /// granted so the app starts working without a relaunch. The timer only
    /// exists while permission is missing.
    private func promptForPermission() {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
        guard permissionTimer == nil else { return }
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            guard AXIsProcessTrusted() else { return }
            timer.invalidate()
            self?.permissionTimer = nil
            self?.controller.start()
        }
    }
}
