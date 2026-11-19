import AppKit

/// One droppable zone inside a layout group. `frac` is the zone's rectangle
/// expressed as fractions of a screen's visibleFrame, with a top-left origin
/// (y grows downward) so it matches how the picker draws its mini-screens.
struct ZoneSpec: Equatable {
    let group: Int
    let zone: Int
    let frac: CGRect

    static func == (lhs: ZoneSpec, rhs: ZoneSpec) -> Bool {
        lhs.group == rhs.group && lhs.zone == rhs.zone
    }
}

enum LayoutModel {
    /// The layout groups shown in the picker, left to right:
    /// full, left/right halves, top/bottom halves, ⅔+⅓, thirds, quarters.
    static let groups: [[CGRect]] = [
        [
            CGRect(x: 0, y: 0, width: 1, height: 1)
        ],
        [
            CGRect(x: 0, y: 0, width: 0.5, height: 1),
            CGRect(x: 0.5, y: 0, width: 0.5, height: 1)
        ],
        [
            CGRect(x: 0, y: 0, width: 1, height: 0.5),
            CGRect(x: 0, y: 0.5, width: 1, height: 0.5)
        ],
        [
            CGRect(x: 0, y: 0, width: 2.0 / 3.0, height: 1),
            CGRect(x: 2.0 / 3.0, y: 0, width: 1.0 / 3.0, height: 1)
        ],
        [
            CGRect(x: 0, y: 0, width: 1.0 / 3.0, height: 1),
            CGRect(x: 1.0 / 3.0, y: 0, width: 1.0 / 3.0, height: 1),
            CGRect(x: 2.0 / 3.0, y: 0, width: 1.0 / 3.0, height: 1)
        ],
        [
            CGRect(x: 0, y: 0, width: 0.5, height: 0.5),
            CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5),
            CGRect(x: 0, y: 0.5, width: 0.5, height: 0.5),
            CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5)
        ]
    ]

    /// Converts a top-left-origin fractional zone into a concrete Cocoa
    /// (bottom-left origin) rect within the given visibleFrame.
    static func cocoaRect(_ frac: CGRect, in visibleFrame: CGRect) -> CGRect {
        CGRect(
            x: visibleFrame.minX + frac.minX * visibleFrame.width,
            y: visibleFrame.minY + (1 - frac.minY - frac.height) * visibleFrame.height,
            width: frac.width * visibleFrame.width,
            height: frac.height * visibleFrame.height
        )
    }
}

/// Cocoa screen coordinates have a bottom-left origin; the Accessibility API
/// uses a top-left origin relative to the primary display.
enum Coords {
    static var primaryScreenHeight: CGFloat {
        NSScreen.screens.first?.frame.maxY ?? 0
    }

    static func cgPoint(fromCocoa point: NSPoint) -> CGPoint {
        CGPoint(x: point.x, y: primaryScreenHeight - point.y)
    }

    static func cgRect(fromCocoa rect: NSRect) -> CGRect {
        CGRect(x: rect.minX, y: primaryScreenHeight - rect.maxY, width: rect.width, height: rect.height)
    }
}
