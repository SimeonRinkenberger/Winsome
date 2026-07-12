import AppKit
import QuartzCore

/// Translucent highlight showing where the dragged window will land. The
/// panel itself invisibly covers the whole target screen; the visible zone is
/// a layer inside it, so it can spring-morph between zones and pulse on drop.
final class PreviewPanel: NSPanel {
    private let container = NSView()
    private let zoneLayer = CALayer()
    private var hideWorkItem: DispatchWorkItem?
    private var sessionVisibleFrame = NSRect.zero
    private(set) var isShown = false

    init() {
        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none

        container.wantsLayer = true
        contentView = container
        zoneLayer.cornerRadius = 12
        zoneLayer.borderWidth = 2
        zoneLayer.opacity = 0
        container.layer?.addSublayer(zoneLayer)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Sizes the (invisible) panel to cover the target screen so the zone
    /// highlight can move anywhere on it. Called when the picker appears.
    func prepare(visibleFrame: NSRect) {
        guard sessionVisibleFrame != visibleFrame else { return }
        sessionVisibleFrame = visibleFrame
        setFrame(visibleFrame, display: false)
    }

    func show(rect: NSRect) {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        refreshColors()

        let local = CGRect(
            x: rect.minX - sessionVisibleFrame.minX,
            y: rect.minY - sessionVisibleFrame.minY,
            width: rect.width,
            height: rect.height
        )
        let position = CGPoint(x: local.midX, y: local.midY)
        let bounds = CGRect(origin: .zero, size: local.size)

        if !isShown {
            isShown = true
            alphaValue = 1
            orderFrontRegardless()

            zoneLayer.removeAllAnimations()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            zoneLayer.transform = CATransform3DIdentity
            zoneLayer.position = position
            zoneLayer.bounds = bounds
            zoneLayer.opacity = 1
            CATransaction.commit()

            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = 0.14
            zoneLayer.add(fade, forKey: "in-fade")

            let pop = CASpringAnimation(keyPath: "transform.scale")
            pop.fromValue = 0.92
            pop.toValue = 1
            pop.stiffness = 320
            pop.damping = 20
            pop.duration = pop.settlingDuration
            zoneLayer.add(pop, forKey: "in-pop")
        } else {
            // Morph from wherever the highlight currently is (mid-animation
            // included) to the new zone with a soft spring.
            let fromPosition = zoneLayer.presentation()?.position ?? zoneLayer.position
            let fromBounds = zoneLayer.presentation()?.bounds ?? zoneLayer.bounds

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            zoneLayer.position = position
            zoneLayer.bounds = bounds
            CATransaction.commit()

            let move = CASpringAnimation(keyPath: "position")
            move.fromValue = NSValue(point: fromPosition)
            move.toValue = NSValue(point: position)
            move.stiffness = 300
            move.damping = 25
            move.duration = move.settlingDuration
            zoneLayer.add(move, forKey: "morph-position")

            let resize = CASpringAnimation(keyPath: "bounds")
            resize.fromValue = NSValue(rect: fromBounds)
            resize.toValue = NSValue(rect: bounds)
            resize.stiffness = 300
            resize.damping = 25
            resize.duration = resize.settlingDuration
            zoneLayer.add(resize, forKey: "morph-bounds")
        }
    }

    /// Mirror of the bounce-in: the highlight shrinks away with a springy
    /// wobble as it fades.
    func hide() {
        guard isShown else { return }
        isShown = false
        fadeOutZone(duration: 0.16, scaleTo: 0.9, springy: true)
        scheduleOrderOut(after: 0.22)
    }

    /// Confirmation pulse played when a window actually snaps: the highlight
    /// swells slightly as it fades out.
    func flashAndHide() {
        guard isShown else { return }
        isShown = false
        fadeOutZone(duration: 0.28, scaleTo: 1.03, springy: false)
        scheduleOrderOut(after: 0.3)
    }

    private func fadeOutZone(duration: TimeInterval, scaleTo: CGFloat?, springy: Bool) {
        let presented = zoneLayer.presentation() ?? zoneLayer
        let currentOpacity = presented.opacity
        let currentScale = presented.value(forKeyPath: "transform.scale") as? CGFloat ?? 1.0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        zoneLayer.opacity = 0
        if let scaleTo {
            zoneLayer.setValue(scaleTo, forKeyPath: "transform.scale")
        }
        CATransaction.commit()

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = currentOpacity
        fade.toValue = 0
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        zoneLayer.add(fade, forKey: "out-fade")

        guard let scaleTo else { return }
        if springy {
            let shrink = CASpringAnimation(keyPath: "transform.scale")
            shrink.fromValue = currentScale
            shrink.toValue = scaleTo
            shrink.stiffness = 380
            shrink.damping = 14
            shrink.duration = shrink.settlingDuration
            zoneLayer.add(shrink, forKey: "out-scale")
        } else {
            let swell = CABasicAnimation(keyPath: "transform.scale")
            swell.fromValue = currentScale
            swell.toValue = scaleTo
            swell.duration = duration
            swell.timingFunction = CAMediaTimingFunction(name: .easeOut)
            zoneLayer.add(swell, forKey: "out-scale")
        }
    }

    private func scheduleOrderOut(after delay: TimeInterval) {
        hideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isShown else { return }
            self.orderOut(nil)
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func refreshColors() {
        var fill = NSColor.controlAccentColor.withAlphaComponent(0.18).cgColor
        var border = NSColor.controlAccentColor.withAlphaComponent(0.9).cgColor
        container.effectiveAppearance.performAsCurrentDrawingAppearance {
            fill = NSColor.controlAccentColor.withAlphaComponent(0.18).cgColor
            border = NSColor.controlAccentColor.withAlphaComponent(0.9).cgColor
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        zoneLayer.backgroundColor = fill
        zoneLayer.borderColor = border
        CATransaction.commit()
    }
}
