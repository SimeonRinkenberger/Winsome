import Cocoa
import ApplicationServices

/// Chrome's own interface as the Accessibility API shows it: the menu bar and
/// the tab strip. Going through these needs no Chrome-specific permission and
/// never touches Chrome's data. Call off the main thread.
enum ChromeUI {
    static let bundleID = "com.google.Chrome"

    struct Tab {
        let title: String
        let selected: Bool
        let element: AXUIElement
    }

    private static func menuItems(pid: pid_t, menu title: String) -> [AXUIElement] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        guard let bar = AXUtil.element(app, "AXMenuBar"),
              let root = AXUtil.elements(bar, "AXChildren")?.first(where: { AXUtil.string($0, AXUtil.title) == title }),
              let menu = AXUtil.elements(root, "AXChildren")?.first else { return [] }
        return AXUtil.elements(menu, "AXChildren") ?? []
    }

    /// The profiles are everything above the Profiles menu's first separator.
    static func profileNames(pid: pid_t) -> [String] {
        menuItems(pid: pid, menu: "Profiles")
            .map { AXUtil.string($0, AXUtil.title) ?? "" }
            .prefix { !$0.isEmpty }
            .map { $0 }
    }

    static func press(pid: pid_t, menu: String, item: String) -> Bool {
        guard let target = menuItems(pid: pid, menu: menu).first(where: { AXUtil.string($0, AXUtil.title) == item }) else {
            return false
        }
        return AXUtil.perform(target, AXUtil.pressAction)
    }

    /// A window's tabs in strip order. Tabs inside a collapsed group aren't listed.
    static func tabs(in window: AXUIElement) -> [Tab] {
        AXUIElementSetMessagingTimeout(window, 0.5)
        var found: [Tab] = []
        var stack = [window]
        var budget = 1500
        while let node = stack.popLast(), budget > 0 {
            budget -= 1
            let role = AXUtil.string(node, AXUtil.role) ?? ""
            if AXUtil.string(node, AXUtil.subrole) == "AXTabButton" {
                found.append(Tab(title: cleanTitle(AXUtil.string(node, AXUtil.title) ?? ""),
                                 selected: AXUtil.bool(node, "AXValue") ?? false, element: node))
                continue
            }
            // Web pages are huge and never contain tabs.
            guard role != "AXWebArea", let children = AXUtil.elements(node, "AXChildren") else { continue }
            stack.append(contentsOf: children.reversed())
        }
        return found
    }

    /// Chrome appends its memory readout to each tab's accessible name.
    private static func cleanTitle(_ title: String) -> String {
        title.replacingOccurrences(of: #" - (High )?[Mm]emory usage - .*$"#, with: "", options: .regularExpression)
    }
}

/// The Dock's list of pinned apps. Changes take effect when the Dock restarts.
enum DockPins {
    private static let domain = "com.apple.dock" as CFString
    private static let key = "persistent-apps" as CFString
    private static let pinPrefix = DockTiles.notificationPrefix + "pin."

    private static func items() -> [[String: Any]] {
        CFPreferencesAppSynchronize(domain)
        return CFPreferencesCopyAppValue(key, domain) as? [[String: Any]] ?? []
    }

    private static func save(_ items: [[String: Any]]) {
        CFPreferencesSetAppValue(key, items as CFArray, domain)
        CFPreferencesAppSynchronize(domain)
    }

    private static func tileData(_ item: [String: Any]) -> [String: Any]? { item["tile-data"] as? [String: Any] }
    private static func bundleID(_ item: [String: Any]) -> String? { tileData(item)?["bundle-identifier"] as? String }
    private static func urlString(_ item: [String: Any]) -> String? {
        (tileData(item)?["file-data"] as? [String: Any])?["_CFURLString"] as? String
    }

    static func restartDock() {
        let kill = Process()
        kill.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        kill.arguments = ["Dock"]
        try? kill.run()
        kill.waitUntilExit()
    }

    /// Pins sit right after Chrome's own icon, in the order they were added.
    static func add(url: URL, label: String, restartDock restart: Bool = true) {
        var all = items()
        guard !all.contains(where: { urlString($0) == url.absoluteString }) else { return }
        let identifier = Bundle(url: url)?.bundleIdentifier ?? ""
        let entry: [String: Any] = [
            "tile-type": "file-tile",
            "tile-data": [
                "bundle-identifier": identifier,
                "file-label": label,
                "file-data": ["_CFURLString": url.absoluteString, "_CFURLStringType": 15],
            ] as [String: Any],
        ]
        let anchor = all.lastIndex { bundleID($0) == ChromeUI.bundleID || bundleID($0)?.hasPrefix(pinPrefix) == true }
        all.insert(entry, at: anchor.map { $0 + 1 } ?? all.count)
        save(all)
        if restart { restartDock() }
    }

    static func remove(url: URL) {
        let all = items()
        let kept = all.filter { urlString($0) != url.absoluteString }
        guard kept.count != all.count else { return }
        save(kept)
        restartDock()
    }

    /// The given URL strings in the order they sit in the Dock.
    static func sorted(_ urls: [String]) -> [String] {
        let wanted = Set(urls)
        return items().compactMap(urlString).filter(wanted.contains)
    }
}
