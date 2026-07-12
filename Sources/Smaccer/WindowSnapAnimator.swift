import AppKit
import ApplicationServices
import QuartzCore

/// Glides another app's window to a target frame (or size) by stepping its
/// AX geometry along a smooth ease-in-out curve. Runs only for the fraction
/// of a second around a snap or carry-shrink. Progress is time-based, so an
/// app that responds slowly simply gets fewer, coarser steps instead of
/// falling behind.
final class WindowSnapAnimator {
    private var timer: Timer?
    private var animatingWindow: AXUIElement?

    /// Animate position+size after a drop (the drag is over, so position is
    /// ours to drive). Ends with an exact final set plus a settle pass.
    func animate(window: AXUIElement, to target: CGRect, duration: TimeInterval = 0.28) {
        cancel()
        guard let start = AX.frame(of: window), start != target else {
            AX.setFrame(target, of: window)
            return
        }
        animatingWindow = window
        run(duration: duration) { eased in
            AX.setPositionAndSize(CGRect(
                x: start.minX + (target.minX - start.minX) * eased,
                y: start.minY + (target.minY - start.minY) * eased,
                width: start.width + (target.width - start.width) * eased,
                height: start.height + (target.height - start.height) * eased
            ), of: window)
        } finish: {
            AX.setFrame(target, of: window)
            // Settle pass for apps that re-assert their own frame after a
            // drag ends (Chrome and friends).
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                AX.setFrame(target, of: window)
            }
        }
    }

    /// Animate size only — safe during an active drag, where the window
    /// server owns position and clamps the grab point into the new width.
    func animateSize(window: AXUIElement, to target: CGSize, duration: TimeInterval = 0.22,
                     completion: (() -> Void)? = nil) {
        cancel()
        guard let start = AX.size(of: window), start != target else {
            AX.setSize(target, of: window)
            completion?()
            return
        }
        animatingWindow = window
        run(duration: duration) { eased in
            AX.setSize(CGSize(
                width: start.width + (target.width - start.width) * eased,
                height: start.height + (target.height - start.height) * eased
            ), of: window)
        } finish: {
            AX.setSize(target, of: window)
            completion?()
        }
    }

    func isAnimating(_ window: AXUIElement) -> Bool {
        guard let animating = animatingWindow else { return false }
        return CFEqual(animating, window)
    }

    /// Stops the animation if `window` is the one currently animating — used
    /// when the user grabs that window again mid-flight so we don't fight
    /// their drag.
    func cancelIfAnimating(_ window: AXUIElement) {
        guard isAnimating(window) else { return }
        cancel()
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
        animatingWindow = nil
    }

    private func run(duration: TimeInterval,
                     step: @escaping (CGFloat) -> Void,
                     finish: @escaping () -> Void) {
        let startTime = CACurrentMediaTime()
        let tick = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            let progress = min(1, (CACurrentMediaTime() - startTime) / duration)
            if progress >= 1 {
                timer.invalidate()
                if let self, self.timer === timer {
                    self.timer = nil
                    self.animatingWindow = nil
                }
                finish()
                return
            }
            step(Self.ease(CGFloat(progress)))
        }
        timer = tick
        RunLoop.main.add(tick, forMode: .common)
    }

    /// Smootherstep: gentle start, gentle landing — reads far smoother than a
    /// plain ease-out when a window is changing size under your eyes.
    private static func ease(_ t: CGFloat) -> CGFloat {
        t * t * t * (t * (t * 6 - 15) + 10)
    }
}
