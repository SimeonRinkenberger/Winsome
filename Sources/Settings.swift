import Foundation

/// When trackpad edge motion applies.
enum EdgeMotionMode: String, CaseIterable {
    case off
    case dragging // only while the mouse button is held (a drag in progress)
    case always   // whenever a finger moved to the edge

    var title: String {
        switch self {
        case .off: return "Off"
        case .dragging: return "While Dragging"
        case .always: return "Always"
        }
    }
}

enum EdgeMotionSpeed: String, CaseIterable {
    case slow, medium, fast

    var title: String {
        switch self {
        case .slow: return "Slow"
        case .medium: return "Medium"
        case .fast: return "Fast"
        }
    }

    var pixelsPerSecond: Double {
        switch self {
        case .slow: return 200
        case .medium: return 360
        case .fast: return 700
        }
    }
}

final class Settings {
    static let shared = Settings()

    private enum Key {
        static let enabled = "enabled"
        static let lastWindowOnly = "lastWindowOnly"
        static let greenMaximizes = "greenMaximizes"
        static let excludedApps = "excludedApps"
        static let dockTiles = "dockTiles"
        static let profileColorSlots = "profileColorSlots"
        static let pinnedProfiles = "pinnedProfiles"
        static let controlNumberSwitching = "controlNumberSwitching"
        static let edgeMotionMode = "edgeMotionMode"
        static let edgeMotionSpeed = "edgeMotionSpeed"
        static let f3Screenshot = "f3Screenshot"
        static let swipeDownPaste = "swipeDownPaste"
        static let snapLayouts = "snapLayouts"
    }

    private let defaults = UserDefaults.standard

    private init() {
        defaults.register(defaults: [
            Key.enabled: true,
            Key.lastWindowOnly: true,
            Key.greenMaximizes: true,
            Key.dockTiles: true,
            Key.controlNumberSwitching: true,
            Key.edgeMotionMode: EdgeMotionMode.dragging.rawValue,
            Key.edgeMotionSpeed: EdgeMotionSpeed.medium.rawValue,
            Key.f3Screenshot: true,
            Key.swipeDownPaste: true,
            Key.snapLayouts: true,
            // Quitting Finder only makes it relaunch, so it is excluded out of the box.
            Key.excludedApps: ["com.apple.finder": "Finder"],
        ])
    }

    var enabled: Bool {
        get { defaults.bool(forKey: Key.enabled) }
        set { defaults.set(newValue, forKey: Key.enabled) }
    }

    /// true: an app quits only when its last window is closed with the red button
    /// (Windows-style). false: any red-button click quits the whole app.
    var lastWindowOnly: Bool {
        get { defaults.bool(forKey: Key.lastWindowOnly) }
        set { defaults.set(newValue, forKey: Key.lastWindowOnly) }
    }

    /// true: clicking a window's green button maximizes it to fill the screen
    /// (Windows-style) instead of entering macOS full screen.
    var greenMaximizes: Bool {
        get { defaults.bool(forKey: Key.greenMaximizes) }
        set { defaults.set(newValue, forKey: Key.greenMaximizes) }
    }

    /// true: every open window gets its own Dock icon (a helper process per
    /// window), like the Windows taskbar.
    var dockTiles: Bool {
        get { defaults.bool(forKey: Key.dockTiles) }
        set { defaults.set(newValue, forKey: Key.dockTiles) }
    }

    /// Chrome profiles with a permanent pinned Dock icon.
    var pinnedProfiles: [String] {
        get { defaults.stringArray(forKey: Key.pinnedProfiles) ?? [] }
        set { defaults.set(newValue, forKey: Key.pinnedProfiles) }
    }

    /// true: ⌃1 through ⌃9 jump to the Dock tiles by position.
    var controlNumberSwitching: Bool {
        get { defaults.bool(forKey: Key.controlNumberSwitching) }
        set { defaults.set(newValue, forKey: Key.controlNumberSwitching) }
    }

    /// Every Chrome profile that has been given a color.
    var knownProfiles: [String] {
        let slots = (defaults.dictionary(forKey: Key.profileColorSlots) as? [String: Int]) ?? [:]
        return slots.keys.sorted { slots[$0, default: 0] < slots[$1, default: 0] }
    }

    /// A browser profile's color on its Dock tiles. Slots are handed out first
    /// come, first served and remembered, so a profile keeps its color and two
    /// profiles don't share one the way hashing their names could.
    func profileColorSlot(for profile: String) -> Int {
        var slots = (defaults.dictionary(forKey: Key.profileColorSlots) as? [String: Int]) ?? [:]
        if let slot = slots[profile] { return slot }
        let used = Set(slots.values)
        var slot = 0
        while used.contains(slot) { slot += 1 }
        slots[profile] = slot
        defaults.set(slots, forKey: Key.profileColorSlots)
        return slot
    }

    var edgeMotionMode: EdgeMotionMode {
        get { EdgeMotionMode(rawValue: defaults.string(forKey: Key.edgeMotionMode) ?? "") ?? .dragging }
        set { defaults.set(newValue.rawValue, forKey: Key.edgeMotionMode) }
    }

    var edgeMotionSpeed: EdgeMotionSpeed {
        get { EdgeMotionSpeed(rawValue: defaults.string(forKey: Key.edgeMotionSpeed) ?? "") ?? .medium }
        set { defaults.set(newValue.rawValue, forKey: Key.edgeMotionSpeed) }
    }

    /// true: F3 takes a selected-area screenshot to the clipboard (⌃⇧⌘4)
    /// instead of opening Mission Control.
    var f3Screenshot: Bool {
        get { defaults.bool(forKey: Key.f3Screenshot) }
        set { defaults.set(newValue, forKey: Key.f3Screenshot) }
    }

    /// true: dragging a window toward the top of a screen drops down the
    /// snap layout picker (halves, thirds, quarters, full).
    var snapLayouts: Bool {
        get { defaults.bool(forKey: Key.snapLayouts) }
        set { defaults.set(newValue, forKey: Key.snapLayouts) }
    }

    /// true: a four-finger swipe down on the trackpad pastes (⌘V).
    var swipeDownPaste: Bool {
        get { defaults.bool(forKey: Key.swipeDownPaste) }
        set { defaults.set(newValue, forKey: Key.swipeDownPaste) }
    }

    /// The trackpad listener is shared by edge motion and swipe-down paste.
    var trackpadListenerNeeded: Bool {
        edgeMotionMode != .off || swipeDownPaste
    }

    /// Apps the red and green buttons leave alone (never quit or maximized). Keys are bundle identifiers, values are
    /// display names (kept so the menu can list apps that are not running).
    var excludedApps: [String: String] {
        get { (defaults.dictionary(forKey: Key.excludedApps) as? [String: String]) ?? [:] }
        set { defaults.set(newValue, forKey: Key.excludedApps) }
    }

    func isExcluded(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return excludedApps[bundleID] != nil
    }

    func toggleExcluded(bundleID: String, name: String) {
        var map = excludedApps
        if map[bundleID] != nil {
            map[bundleID] = nil
        } else {
            map[bundleID] = name
        }
        excludedApps = map
    }
}
