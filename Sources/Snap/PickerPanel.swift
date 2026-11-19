import AppKit
import QuartzCore

/// The Windows-11-style layout picker that drops down from the top of the
/// screen while a window is being dragged. It never takes focus and ignores
/// mouse events entirely — hover tracking is done by SnapController from
/// global event coordinates.
final class PickerPanel: NSPanel {
    private let effect = NSVisualEffectView()
    private let grid = ZoneGridView()
    private var zoneScreenRects: [(rect: NSRect, spec: ZoneSpec)] = []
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
        hasShadow = true
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none

        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 16
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 1
        contentView = effect
        effect.addSubview(grid)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Shows the picker centered at the top of the given screen. The window
    /// is placed at its final frame immediately (so hover hit-testing is
    /// valid from the first event) and the *content* springs down into place.
    func show(on screen: NSScreen) {
        let size = grid.desiredSize
        grid.frame = NSRect(origin: .zero, size: size)
        grid.prepareForShow()

        effect.effectiveAppearance.performAsCurrentDrawingAppearance { [self] in
            effect.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.6).cgColor
        }

        let visible = screen.visibleFrame
        let finalFrame = NSRect(
            x: visible.midX - size.width / 2,
            y: visible.maxY - size.height - 6,
            width: size.width,
            height: size.height
        )
        computeZoneRects(finalFrame: finalFrame)
        setFrame(finalFrame, display: false)

        alphaValue = 0
        orderFrontRegardless()
        isShown = true

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.14
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = 1
        }

        // The whole card drops in with a soft spring…
        if let layer = effect.layer {
            layer.removeAllAnimations()
            let up: CGFloat = effect.isFlipped ? -1 : 1
            let drop = CASpringAnimation(keyPath: "transform.translation.y")
            drop.fromValue = up * 22
            drop.toValue = 0
            drop.stiffness = 260
            drop.damping = 21
            drop.duration = drop.settlingDuration
            layer.add(drop, forKey: "drop")
        }
        // …while the layout cells cascade in, left to right.
        grid.animateEntrance()
    }

    func hide() {
        guard isShown else { return }
        isShown = false
        // Hover state is deliberately left alone: the chosen zone stays lit
        // while the card departs. prepareForShow() resets it next time.
        grid.animateExit()

        if let layer = effect.layer {
            let up: CGFloat = effect.isFlipped ? -1 : 1
            let lift = CABasicAnimation(keyPath: "transform.translation.y")
            lift.fromValue = 0
            lift.toValue = up * 14
            lift.duration = 0.22
            lift.timingFunction = CAMediaTimingFunction(name: .easeIn)
            layer.add(lift, forKey: "lift")
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, !self.isShown else { return }
            self.orderOut(nil)
        })
    }

    func zone(atScreenPoint point: NSPoint) -> ZoneSpec? {
        guard isShown else { return nil }
        return zoneScreenRects.first { $0.rect.insetBy(dx: -3, dy: -3).contains(point) }?.spec
    }

    func highlight(_ spec: ZoneSpec?) {
        grid.hovered = spec
    }

    private func computeZoneRects(finalFrame: NSRect) {
        let height = finalFrame.height
        zoneScreenRects = grid.zoneViewRects.map { pair in
            // The grid view is flipped (y down); screen coords are y up.
            let converted = NSRect(
                x: finalFrame.minX + pair.rect.minX,
                y: finalFrame.minY + (height - pair.rect.maxY),
                width: pair.rect.width,
                height: pair.rect.height
            )
            return (converted, pair.spec)
        }
    }
}

/// Layer-backed row of mini-screens, each divided into its zones. Layers
/// (rather than draw(_:)) so hover changes, pops, and the entrance cascade
/// all animate smoothly on the render server.
final class ZoneGridView: NSView {
    var hovered: ZoneSpec? {
        didSet {
            guard hovered != oldValue, !suppressHoverAnimation else { return }
            applyHover(previous: oldValue)
        }
    }

    private var cellLayers: [CALayer] = []
    private var zoneLayers: [(layer: CALayer, spec: ZoneSpec)] = []
    private var layersBuilt = false
    private var suppressHoverAnimation = false

    private let cellSize = NSSize(width: 96, height: 64)
    private let gap: CGFloat = 12
    private let pad: CGFloat = 16
    private let zoneInset: CGFloat = 2.5

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    var desiredSize: NSSize {
        let count = CGFloat(LayoutModel.groups.count)
        return NSSize(
            width: pad * 2 + cellSize.width * count + gap * (count - 1),
            height: pad * 2 + cellSize.height
        )
    }

    var zoneViewRects: [(rect: NSRect, spec: ZoneSpec)] {
        var result: [(NSRect, ZoneSpec)] = []
        for (groupIndex, zones) in LayoutModel.groups.enumerated() {
            let cell = cellRect(groupIndex)
            for (zoneIndex, frac) in zones.enumerated() {
                let rect = NSRect(
                    x: cell.minX + frac.minX * cellSize.width,
                    y: cell.minY + frac.minY * cellSize.height,
                    width: frac.width * cellSize.width,
                    height: frac.height * cellSize.height
                ).insetBy(dx: zoneInset, dy: zoneInset)
                result.append((rect, ZoneSpec(group: groupIndex, zone: zoneIndex, frac: frac)))
            }
        }
        return result
    }

    /// Clears stale hover/exit state and rebuilds colors; called each time
    /// the picker is about to appear (also picks up light/dark and accent
    /// changes).
    func prepareForShow() {
        buildLayersIfNeeded()
        suppressHoverAnimation = true
        hovered = nil
        suppressHoverAnimation = false

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for cell in cellLayers {
            cell.removeAllAnimations()
            cell.opacity = 1
        }
        for pair in zoneLayers {
            pair.layer.removeAllAnimations()
            pair.layer.opacity = 1
            pair.layer.setValue(1.0, forKeyPath: "transform.scale")
            pair.layer.zPosition = 0
        }
        CATransaction.commit()
        refreshColors()
    }

    /// Left-to-right cascade: each layout group fades and drops in with a
    /// small per-group delay.
    func animateEntrance() {
        let base = CACurrentMediaTime()
        for (groupIndex, cell) in cellLayers.enumerated() {
            addEntrance(to: cell, delay: Double(groupIndex) * 0.022, base: base)
        }
        for pair in zoneLayers {
            addEntrance(to: pair.layer, delay: Double(pair.spec.group) * 0.022, base: base)
        }
    }

    /// Mirror of the entrance: each group fades and lifts away with a small
    /// left-to-right stagger. Layers keep their final animation state until
    /// the window orders out (prepareForShow resets them).
    func animateExit() {
        let base = CACurrentMediaTime()
        for (groupIndex, cell) in cellLayers.enumerated() {
            addExit(to: cell, delay: Double(groupIndex) * 0.012, base: base)
        }
        for pair in zoneLayers {
            addExit(to: pair.layer, delay: Double(pair.spec.group) * 0.012, base: base)
        }
    }

    private func addExit(to layer: CALayer, delay: TimeInterval, base: CFTimeInterval) {
        let presented = layer.presentation() ?? layer

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = presented.opacity
        fade.toValue = 0
        fade.duration = 0.14
        fade.beginTime = base + delay
        fade.fillMode = .both
        fade.isRemovedOnCompletion = false
        fade.timingFunction = CAMediaTimingFunction(name: .easeIn)
        layer.add(fade, forKey: "out-fade")

        // Flipped geometry: negative y is up, so the tiles retreat upward.
        let rise = CABasicAnimation(keyPath: "transform.translation.y")
        rise.fromValue = 0
        rise.toValue = -8
        rise.duration = 0.16
        rise.beginTime = base + delay
        rise.fillMode = .both
        rise.isRemovedOnCompletion = false
        rise.timingFunction = CAMediaTimingFunction(name: .easeIn)
        layer.add(rise, forKey: "out-rise")
    }

    private func addEntrance(to layer: CALayer, delay: TimeInterval, base: CFTimeInterval) {
        layer.removeAnimation(forKey: "in-fade")
        layer.removeAnimation(forKey: "in-slide")

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 0.18
        fade.beginTime = base + delay
        fade.fillMode = .backwards
        layer.add(fade, forKey: "in-fade")

        // Flipped geometry: negative y is up, so this settles downward.
        let slide = CABasicAnimation(keyPath: "transform.translation.y")
        slide.fromValue = -10
        slide.toValue = 0
        slide.duration = 0.22
        slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
        slide.beginTime = base + delay
        slide.fillMode = .backwards
        layer.add(slide, forKey: "in-slide")
    }

    private func cellRect(_ groupIndex: Int) -> NSRect {
        NSRect(
            x: pad + CGFloat(groupIndex) * (cellSize.width + gap),
            y: pad,
            width: cellSize.width,
            height: cellSize.height
        )
    }

    private func buildLayersIfNeeded() {
        guard !layersBuilt, let hostLayer = layer else { return }
        layersBuilt = true
        for groupIndex in 0..<LayoutModel.groups.count {
            let cell = CALayer()
            cell.cornerRadius = 9
            let rect = cellRect(groupIndex)
            cell.bounds = CGRect(origin: .zero, size: rect.size)
            cell.position = CGPoint(x: rect.midX, y: rect.midY)
            hostLayer.addSublayer(cell)
            cellLayers.append(cell)
        }
        for pair in zoneViewRects {
            let zone = CALayer()
            zone.cornerRadius = 5
            zone.bounds = CGRect(origin: .zero, size: pair.rect.size)
            zone.position = CGPoint(x: pair.rect.midX, y: pair.rect.midY)
            hostLayer.addSublayer(zone)
            zoneLayers.append((zone, pair.spec))
        }
    }

    private func refreshColors() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, cell) in cellLayers.enumerated() {
            cell.backgroundColor = cellColor(active: index == hovered?.group)
        }
        for pair in zoneLayers {
            pair.layer.backgroundColor = zoneColor(hovered: pair.spec == hovered)
        }
        CATransaction.commit()
    }

    private func applyHover(previous: ZoneSpec?) {
        guard layersBuilt else { return }

        CATransaction.begin()
        CATransaction.setAnimationDuration(0.16)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        for (index, cell) in cellLayers.enumerated() {
            cell.backgroundColor = cellColor(active: index == hovered?.group)
        }
        for pair in zoneLayers where pair.spec == hovered || pair.spec == previous {
            pair.layer.backgroundColor = zoneColor(hovered: pair.spec == hovered)
        }
        CATransaction.commit()

        // Springy pop on the zone gaining or losing the highlight.
        for pair in zoneLayers where pair.spec == hovered || pair.spec == previous {
            let isHovered = pair.spec == hovered
            let target: CGFloat = isHovered ? 1.08 : 1.0
            let current = (pair.layer.presentation() ?? pair.layer)
                .value(forKeyPath: "transform.scale") as? CGFloat ?? 1.0

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            pair.layer.setValue(target, forKeyPath: "transform.scale")
            pair.layer.zPosition = isHovered ? 1 : 0
            CATransaction.commit()

            let pop = CASpringAnimation(keyPath: "transform.scale")
            pop.fromValue = current
            pop.toValue = target
            pop.stiffness = 420
            pop.damping = 16
            pop.duration = pop.settlingDuration
            pair.layer.add(pop, forKey: "pop")
        }
    }

    private func zoneColor(hovered: Bool) -> CGColor {
        var color = NSColor.labelColor.withAlphaComponent(0.22).cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            color = hovered
                ? NSColor.controlAccentColor.cgColor
                : NSColor.labelColor.withAlphaComponent(0.22).cgColor
        }
        return color
    }

    private func cellColor(active: Bool) -> CGColor {
        var color = NSColor.labelColor.withAlphaComponent(0.07).cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            color = NSColor.labelColor.withAlphaComponent(active ? 0.13 : 0.07).cgColor
        }
        return color
    }
}
