import Cocoa
import ServiceManagement

/// One-time move from the two apps Winsome replaces: RedQuits (red and green
/// buttons, Dock icons, trackpad extras) and Smaccer (snap layouts). Copies
/// their settings, points pinned Chrome profile icons at Winsome's folder, and
/// keeps Winsome starting at login the way they did.
enum Migration {
    private static let doneKey = "migratedFromRedQuitsAndSmaccer"
    private static let redQuitsDomain = "com.simeonrinkenberger.redquits"
    private static let smaccerDomain = "com.simeon.smaccer"

    static func runIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKey) else { return }
        defaults.set(true, forKey: doneKey)

        let redQuits = defaults.persistentDomain(forName: redQuitsDomain)
        let smaccer = defaults.persistentDomain(forName: smaccerDomain)
        guard redQuits != nil || smaccer != nil else { return }

        // Settings: what Winsome already has wins.
        let own = Bundle.main.bundleIdentifier.flatMap { defaults.persistentDomain(forName: $0) } ?? [:]
        for (key, value) in redQuits ?? [:] where own[key] == nil && key != doneKey {
            defaults.set(value, forKey: key)
        }
        if own["snapLayouts"] == nil, let snapOn = smaccer?["enabled"] as? Bool {
            defaults.set(snapOn, forKey: "snapLayouts")
        }

        // Tiles left by RedQuits would hold the pinned Dock spots.
        NSWorkspace.shared.runningApplications
            .filter { $0.bundleIdentifier?.hasPrefix(redQuitsDomain + ".tile.") == true }
            .forEach { $0.forceTerminate() }
        movePinnedProfiles()

        // Both old apps started at login, so Winsome does too.
        do {
            if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
        } catch {
            appLog("migration: could not add the login item: \(error.localizedDescription)")
        }
        appLog("migration: moved settings from\(redQuits != nil ? " RedQuits" : "")\(smaccer != nil ? " Smaccer" : "")")
    }

    /// Rewrites the Dock's pinned Chrome profile icons from RedQuits' folder
    /// to Winsome's, keeping their place. They show as blank until Dock icons
    /// start and Winsome writes the new pin bundles.
    private static func movePinnedProfiles() {
        let domain = "com.apple.dock" as CFString
        let key = "persistent-apps" as CFString
        let oldFolder = "/Application%20Support/RedQuits/Launchers.noindex/"
        let newFolder = "/Application%20Support/Winsome/Launchers.noindex/"
        CFPreferencesAppSynchronize(domain)
        guard var items = CFPreferencesCopyAppValue(key, domain) as? [[String: Any]] else { return }
        var changed = 0
        for index in items.indices {
            guard var tile = items[index]["tile-data"] as? [String: Any],
                  var file = tile["file-data"] as? [String: Any],
                  let url = file["_CFURLString"] as? String, url.contains(oldFolder) else { continue }
            file["_CFURLString"] = url.replacingOccurrences(of: oldFolder, with: newFolder)
            tile["file-data"] = file
            if let id = tile["bundle-identifier"] as? String {
                tile["bundle-identifier"] = id.replacingOccurrences(of: redQuitsDomain, with: "com.simeonrinkenberger.winsome")
            }
            items[index]["tile-data"] = tile
            changed += 1
        }
        if changed > 0 {
            CFPreferencesSetAppValue(key, items as CFArray, domain)
            CFPreferencesAppSynchronize(domain)
            // Restart the Dock right away: left running, it writes its own copy
            // of the list back later and the old pins return beside the new.
            DockPins.restartDock()
            appLog("migration: moved \(changed) pinned profile icon(s) to Winsome")
        }
        if let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            try? FileManager.default.removeItem(at: support.appendingPathComponent("RedQuits"))
        }
    }
}
