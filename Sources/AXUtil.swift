import Cocoa
import ApplicationServices

// Maps an accessibility window element to its window-server ID. Private API,
// but stable for many years and the standard way to bridge AX to CGWindowList.
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement,
                                   _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Thin helpers over the Accessibility C API used by the window bar. The
/// attribute names are spelled out because the SDK imports the constants
/// with varying types.
enum AXUtil {
    static let role = "AXRole"
    static let subrole = "AXSubrole"
    static let windows = "AXWindows"
    static let focusedWindow = "AXFocusedWindow"
    static let title = "AXTitle"
    static let position = "AXPosition"
    static let size = "AXSize"
    static let minimized = "AXMinimized"
    static let fullscreen = "AXFullScreen"
    static let main = "AXMain"
    static let focused = "AXFocused"
    static let frontmost = "AXFrontmost"
    static let closeButton = "AXCloseButton"
    static let standardWindowSubrole = "AXStandardWindow"
    static let dialogSubrole = "AXDialog"
    static let raiseAction = "AXRaise"
    static let pressAction = "AXPress"

    static func string(_ element: AXUIElement, _ name: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? String
    }

    static func bool(_ element: AXUIElement, _ name: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? Bool
    }

    static func element(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    /// An array-valued attribute. nil when the element can't be asked right
    /// now; an empty array when the attribute has no value.
    static func elements(_ element: AXUIElement, _ name: String) -> [AXUIElement]? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        if error == .noValue { return [] }
        guard error == .success, let value, CFGetTypeID(value) == CFArrayGetTypeID() else { return nil }
        let array = value as! CFArray
        var result: [AXUIElement] = []
        for index in 0..<CFArrayGetCount(array) {
            guard let pointer = CFArrayGetValueAtIndex(array, index) else { continue }
            result.append(unsafeBitCast(pointer, to: AXUIElement.self))
        }
        return result
    }

    static func frame(of element: AXUIElement) -> CGRect? {
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, position as CFString, &positionRef) == .success,
              AXUIElementCopyAttributeValue(element, size as CFString, &sizeRef) == .success,
              let positionRef, let sizeRef,
              CFGetTypeID(positionRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue((positionRef as! AXValue), .cgPoint, &origin),
              AXValueGetValue((sizeRef as! AXValue), .cgSize, &dimensions) else { return nil }
        return CGRect(origin: origin, size: dimensions)
    }

    static func windowID(of element: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        guard _AXUIElementGetWindow(element, &id) == .success, id != 0 else { return nil }
        return id
    }

    @discardableResult
    static func set(_ element: AXUIElement, _ name: String, _ value: Bool) -> Bool {
        AXUIElementSetAttributeValue(element, name as CFString, (value ? kCFBooleanTrue : kCFBooleanFalse) as CFTypeRef) == .success
    }

    @discardableResult
    static func perform(_ element: AXUIElement, _ action: String) -> Bool {
        AXUIElementPerformAction(element, action as CFString) == .success
    }

    /// Windows that keep an app conceptually "open": standard windows and
    /// dialogs. Tiny phantom windows some apps keep around are ignored, and a
    /// window with no subrole only counts if it can actually be closed.
    static func isRealWindow(_ window: AXUIElement, subrole: String?) -> Bool {
        if let size = frame(of: window)?.size, size.width < 10 || size.height < 10 { return false }
        switch subrole {
        case standardWindowSubrole, dialogSubrole: return true
        case nil: return element(window, closeButton) != nil
        default: return false
        }
    }

    struct WindowServerSnapshot {
        let ids: Set<CGWindowID>      // every window the server knows (any Space)
        let onscreen: Set<CGWindowID> // visible in the current Space
        let owner: [CGWindowID: pid_t]
        let frontWindow: [pid_t: CGWindowID] // each app's frontmost normal window
    }

    static func windowServerSnapshot() -> WindowServerSnapshot {
        guard let raw = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements],
                                                   kCGNullWindowID) as? [[String: Any]] else {
            return WindowServerSnapshot(ids: [], onscreen: [], owner: [:], frontWindow: [:])
        }
        var ids = Set<CGWindowID>()
        var onscreen = Set<CGWindowID>()
        var owner: [CGWindowID: pid_t] = [:]
        var frontWindow: [pid_t: CGWindowID] = [:]
        for entry in raw {
            guard let number = entry[kCGWindowNumber as String] as? NSNumber else { continue }
            let id = CGWindowID(truncating: number)
            ids.insert(id)
            if (entry[kCGWindowIsOnscreen as String] as? Bool) == true {
                onscreen.insert(id)
            }
            if let pid = entry[kCGWindowOwnerPID as String] as? Int32 {
                owner[id] = pid
                // The list runs front to back, so the first one seen wins.
                if onscreen.contains(id), (entry[kCGWindowLayer as String] as? Int) == 0, frontWindow[pid] == nil {
                    frontWindow[pid] = id
                }
            }
        }
        return WindowServerSnapshot(ids: ids, onscreen: onscreen, owner: owner, frontWindow: frontWindow)
    }
}
