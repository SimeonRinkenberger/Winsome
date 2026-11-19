import CoreGraphics
import Foundation

/// Sizes windows had before the green button maximized them. Snap layouts
/// read it so dragging a maximized window off the top shrinks it back to that
/// size, the way Windows restores a maximized window you start dragging.
/// Written on the green button's queue, read on the main thread.
enum MaximizeMemory {
    private static let lock = NSLock()
    private static var sizes: [CGWindowID: CGSize] = [:]

    static func remember(original size: CGSize, of window: CGWindowID) {
        lock.lock(); defer { lock.unlock() }
        sizes[window] = size
        if sizes.count > 64, let oldest = sizes.keys.min() { sizes[oldest] = nil }
    }

    static func forget(_ window: CGWindowID) {
        lock.lock(); defer { lock.unlock() }
        sizes[window] = nil
    }

    static func originalSize(of window: CGWindowID) -> CGSize? {
        lock.lock(); defer { lock.unlock() }
        return sizes[window]
    }
}
