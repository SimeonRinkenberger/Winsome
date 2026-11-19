import Foundation

/// What a Chrome profile's tile says: the profile's short name in large type
/// and the page title underneath.
struct TileLabel {
    var headline = ""
    var detail = ""

    init(entry: WindowTracker.Entry, knownProfiles: [String]) {
        guard let profile = entry.browserProfile else { return }
        headline = TileLabel.shortName(profile, knownProfiles: knownProfiles)
        detail = entry.browserPageTitle
    }

    /// "John (Quarterdeck Collective)" is just "John" on a tile, unless
    /// another profile shares that first name: then "Simeon (Work)" is "Work".
    static func shortName(_ profile: String, knownProfiles: [String]) -> String {
        guard let open = profile.range(of: " ("), profile.hasSuffix(")"), open.lowerBound > profile.startIndex else {
            return profile
        }
        let base = String(profile[..<open.lowerBound])
        let isShared = knownProfiles.contains { $0 != profile && ($0 == base || $0.hasPrefix(base + " (")) }
        return isShared ? String(profile[open.upperBound...].dropLast()) : base
    }
}
