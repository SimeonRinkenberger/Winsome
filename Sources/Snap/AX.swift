import AppKit
import ApplicationServices

/// Thin wrappers around the Accessibility API used to find and move windows
/// belonging to other applications.
enum AX {
    private static let systemWide: AXUIElement = {
        let element = AXUIElementCreateSystemWide()
        // Global timeout so a hung app can never stall our event handling.
        AXUIElementSetMessagingTimeout(element, 0.25)
        return element
    }()

    /// The window (if any) under the given point in Cocoa screen coordinates.
    static func window(atCocoaPoint point: NSPoint) -> AXUIElement? {
        let cg = Coords.cgPoint(fromCocoa: point)
        var elementRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(cg.x), Float(cg.y), &elementRef) == .success,
              let element = elementRef else { return nil }

        if role(of: element) == kAXWindowRole { return element }
        if let window = elementAttribute(element, kAXWindowAttribute) { return window }

        var current = element
        for _ in 0..<8 {
            guard let parent = elementAttribute(current, kAXParentAttribute) else { return nil }
            if role(of: parent) == kAXWindowRole { return parent }
            current = parent
        }
        return nil
    }

    static func pid(of element: AXUIElement) -> pid_t {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        return pid
    }

    static func position(of window: AXUIElement) -> CGPoint? {
        guard let value = axValueAttribute(window, kAXPositionAttribute) else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(value, .cgPoint, &point) else { return nil }
        return point
    }

    static func size(of window: AXUIElement) -> CGSize? {
        guard let value = axValueAttribute(window, kAXSizeAttribute) else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(value, .cgSize, &size) else { return nil }
        return size
    }

    static func frame(of window: AXUIElement) -> CGRect? {
        guard let position = position(of: window), let size = size(of: window) else { return nil }
        return CGRect(origin: position, size: size)
    }

    /// Size-only set. During an active title-bar drag the window server owns
    /// the window's position (and clamps the grab point into the new width),
    /// so mid-drag resizes must not touch position.
    static func setSize(_ size: CGSize, of window: AXUIElement) {
        var size = size
        if let value = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value)
        }
    }

    /// Single position+size pass, used for animation steps where the final
    /// exact frame is enforced separately.
    static func setPositionAndSize(_ rect: CGRect, of window: AXUIElement) {
        var origin = rect.origin
        var size = rect.size
        if let value = AXValueCreate(.cgPoint, &origin) {
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value)
        }
        if let value = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value)
        }
    }

    /// Moves and resizes a window to the given rect in CG (top-left origin)
    /// coordinates. Position is set again after the resize because some apps
    /// clamp the first move until their size changes.
    static func setFrame(_ rect: CGRect, of window: AXUIElement) {
        var origin = rect.origin
        var size = rect.size
        if let value = AXValueCreate(.cgPoint, &origin) {
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value)
        }
        if let value = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value)
        }
        if let value = AXValueCreate(.cgPoint, &origin) {
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value)
        }
    }

    // MARK: - Attribute helpers

    private static func rawAttribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func role(of element: AXUIElement) -> String? {
        rawAttribute(element, kAXRoleAttribute) as? String
    }

    private static func elementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = rawAttribute(element, name),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func axValueAttribute(_ element: AXUIElement, _ name: String) -> AXValue? {
        guard let value = rawAttribute(element, name),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return (value as! AXValue)
    }
}
