import AppKit
import QuartzCore

/// Watches global mouse events, figures out when the user is dragging a
/// window (as opposed to dragging content inside one), and drives the picker
/// and preview panels. Idle cost is effectively zero: nothing runs except a
/// few arithmetic ops per event while the left button is actually dragging.
final class SnapController {
    var enabled: Bool {
        get { Settings.shared.snapLayouts }
        set {
            Settings.shared.snapLayouts = newValue
            if !newValue { reset() }
        }
    }

    private var monitors: [Any] = []
    private let picker = PickerPanel()
    private let preview = PreviewPanel()
    private let snapAnimator = WindowSnapAnimator()

    // Drag-tracking state, valid between mouse down and mouse up.
    private var mouseDownPoint: NSPoint?
    private var dragWindow: AXUIElement?
    private var windowStartFrameCG = CGRect.zero
    private var mouseAtIdentify = NSPoint.zero
    private var dragConfirmed = false
    private var gaveUp = false
    private var identifyAttempts = 0
    private var identifyRounds = 0
    private var lastAXCheck: CFTimeInterval = 0
    private var confirmTimer: Timer?
    private var pendingShow: DispatchWorkItem?
    private var hoveredZone: ZoneSpec?
    private var pickerScreenFrame = NSRect.zero
    private var pickerVisibleFrame = NSRect.zero
    private var dragStartScreenFrame = NSRect.zero
    private var dragStartScreenVisibleFrame = NSRect.zero
    private var didEvaluateShrink = false
    private var carryTargetSize: CGSize?
    private var shrinkReassertsLeft = 0
    private var lastShrinkAssert: CFTimeInterval = 0

    /// Sizes windows had before we snapped them, so dragging a window off a
    /// full-screen snap can restore it Windows-style. Small LRU list.
    private var preSnapSizes: [(window: AXUIElement, size: CGSize)] = []

    /// How much of a screen's height, measured down from the top, summons the
    /// picker on the screen the drag started on. Deliberately eager: on a big
    /// monitor you shouldn't have to carry the window anywhere near the menu
    /// bar. On any *other* screen the picker triggers everywhere — carrying a
    /// window across displays is a clear signal it's being placed.
    private let triggerFraction: CGFloat = 0.5
    /// Short dwell before showing, so the picker doesn't flash while the
    /// cursor merely passes through the band on its way to another display.
    private let dwell: TimeInterval = 0.12

    func start() {
        guard monitors.isEmpty else { return }
        if let down = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown, handler: { [weak self] _ in
            self?.handleMouseDown()
        }) { monitors.append(down) }
        if let dragged = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged, handler: { [weak self] _ in
            self?.handleMouseDragged()
        }) { monitors.append(dragged) }
        if let up = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp, handler: { [weak self] _ in
            self?.handleMouseUp()
        }) { monitors.append(up) }
    }

    func stop() {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors = []
        reset()
    }

    // MARK: - Event handling

    private func handleMouseDown() {
        reset()
        guard enabled else { return }
        let point = NSEvent.mouseLocation
        mouseDownPoint = point
        let screen = screenContaining(point)
        dragStartScreenFrame = screen?.frame ?? .zero
        dragStartScreenVisibleFrame = screen?.visibleFrame ?? .zero
    }

    private func handleMouseDragged() {
        guard enabled, let downPoint = mouseDownPoint, !gaveUp else { return }
        let point = NSEvent.mouseLocation

        // Step 1: once the drag has moved a little, find the window under the
        // cursor. This is the only phase that queries the AX tree by position.
        if dragWindow == nil {
            guard hypot(point.x - downPoint.x, point.y - downPoint.y) > 5 else { return }
            let now = CACurrentMediaTime()
            guard now - lastAXCheck > 0.09 else { return }
            lastAXCheck = now
            var identified: (AXUIElement, CGRect)?
            if let window = AX.window(atCocoaPoint: point), AX.pid(of: window) != getpid() {
                // If this window is still gliding from a previous snap, stop
                // that first so the drag baseline isn't a moving target.
                snapAnimator.cancelIfAnimating(window)
                if let frame = AX.frame(of: window) {
                    identified = (window, frame)
                }
            }
            guard let (window, frame) = identified else {
                identifyAttempts += 1
                if identifyAttempts >= 4 { gaveUp = true }
                return
            }
            dragWindow = window
            windowStartFrameCG = frame
            mouseAtIdentify = point

            // Fast path: a grab that started in the window's title-bar strip
            // is a window drag — confirm immediately, so the picker appears
            // even for short drags of a window already inside the trigger
            // zone. Grabs elsewhere are verified by movement correlation.
            let cgPoint = Coords.cgPoint(fromCocoa: point)
            let relX = cgPoint.x - frame.minX
            let relY = cgPoint.y - frame.minY
            if relY >= -8, relY <= 34, relX >= -8, relX <= frame.width + 8 {
                confirm()
            } else {
                startConfirmTimer()
                return
            }
        }

        // Step 2: for grabs outside the title bar, confirm the window is
        // actually moving with the mouse — this distinguishes dragging the
        // window from selecting text or dragging a file inside it.
        if !dragConfirmed {
            attemptConfirm()
            guard dragConfirmed else { return }
        }

        // Step 3: confirmed window drag — pure geometry from here on.
        guard NSEvent.pressedMouseButtons & 1 == 1 else {
            reset()
            return
        }
        maybeShrinkForCarry(cursor: point)
        updateUI(cursor: point)
    }

    /// Windows-style "restore on drag": once a drag of a screen-filling
    /// window is clearly deliberate, shrink the window to a carry-friendly
    /// size so hauling it to a smaller display isn't like dragging a barn
    /// door. Mid-drag the window server owns position and will clamp the
    /// cursor into the new width, so only the size is set — and it's
    /// reasserted a few times because some windows (native tiles especially)
    /// swallow the first attempts.
    private func maybeShrinkForCarry(cursor point: NSPoint) {
        if let target = carryTargetSize {
            reassertCarrySize(target)
            return
        }
        guard !didEvaluateShrink, dragWindow != nil, let down = mouseDownPoint else { return }
        // Wait for a deliberate move so a grab-and-release doesn't resize.
        guard hypot(point.x - down.x, point.y - down.y) >= 24 else { return }
        didEvaluateShrink = true

        let startVF = dragStartScreenVisibleFrame
        guard startVF.width > 0,
              windowStartFrameCG.width >= startVF.width * 0.85,
              windowStartFrameCG.height >= startVF.height * 0.85 else { return }

        let targetSize = carrySize(for: dragWindow!, currentVisibleFrame: startVF)
        guard targetSize.width < windowStartFrameCG.width - 40
                || targetSize.height < windowStartFrameCG.height - 40 else { return }

        appLog("snap: shrink-for-carry \(Int(windowStartFrameCG.width))x\(Int(windowStartFrameCG.height))"
               + " -> \(Int(targetSize.width))x\(Int(targetSize.height))")
        carryTargetSize = targetSize
        shrinkReassertsLeft = 0
        lastShrinkAssert = 0
        beginShrinkAnimation(window: dragWindow!, target: targetSize)
    }

    /// Animates the carry-shrink, then verifies it took. Windows that swallow
    /// mid-drag resizes (native tiles resisting, stubborn apps) fall back to
    /// per-event instant reasserts and, failing that, the drop-time fallback.
    private func beginShrinkAnimation(window: AXUIElement, target: CGSize) {
        snapAnimator.animateSize(window: window, to: target, duration: 0.22) { [weak self] in
            guard let self else { return }
            var took = false
            if let size = AX.size(of: window),
               abs(size.width - target.width) < 20, abs(size.height - target.height) < 20 {
                took = true
            }
            // Only touch drag state if this drag is still live on this window.
            if let current = self.dragWindow, CFEqual(current, window) {
                if took {
                    // Re-baseline so the drop-time stationary-window check
                    // measures from here, not from the maximized frame.
                    if let frame = AX.frame(of: window) {
                        self.windowStartFrameCG = frame
                        self.mouseAtIdentify = NSEvent.mouseLocation
                    }
                } else {
                    self.shrinkReassertsLeft = 4
                    self.lastShrinkAssert = 0
                }
            }
            appLog(took ? "snap: shrink-for-carry took"
                        : "snap: shrink animation didn't take; retrying")
        }
    }

    private func reassertCarrySize(_ target: CGSize) {
        guard shrinkReassertsLeft > 0, let window = dragWindow else { return }
        let now = CACurrentMediaTime()
        guard now - lastShrinkAssert > 0.08 else { return }
        lastShrinkAssert = now
        if let size = AX.size(of: window),
           abs(size.width - target.width) < 20, abs(size.height - target.height) < 20 {
            // The resize took. Re-baseline so the drop-time stationary-window
            // check measures from here, not from the maximized frame.
            shrinkReassertsLeft = 0
            if let frame = AX.frame(of: window) {
                windowStartFrameCG = frame
                mouseAtIdentify = NSEvent.mouseLocation
            }
            appLog("snap: shrink-for-carry took")
            return
        }
        shrinkReassertsLeft -= 1
        AX.setSize(target, of: window)
    }

    /// If the mid-drag resize never took (an app that refuses geometry
    /// changes during drags), apply the carry size the moment the drag ends.
    /// A shrink animation still in flight is left to finish on its own.
    private func applyCarryFallbackIfNeeded() {
        guard let target = carryTargetSize, let window = dragWindow,
              !snapAnimator.isAnimating(window) else { return }
        if let size = AX.size(of: window),
           size.width > target.width + 40 || size.height > target.height + 40 {
            appLog("snap: mid-drag resize didn't take; applying carry size at drop")
            AX.setSize(target, of: window)
        }
    }

    /// The size a screen-filling window shrinks to for carrying: its
    /// remembered pre-snap size when we have one, then its size before the
    /// green button maximized it, otherwise something comfortably smaller
    /// than the smallest connected display.
    private func carrySize(for window: AXUIElement, currentVisibleFrame: CGRect) -> CGSize {
        if let remembered = recallPreSnapSize(window) { return remembered }
        if let id = AXUtil.windowID(of: window), let original = MaximizeMemory.originalSize(of: id) {
            return original
        }
        let smallest = NSScreen.screens.map(\.visibleFrame)
            .min { $0.width * $0.height < $1.width * $1.height } ?? currentVisibleFrame
        return CGSize(
            width: max(500, min(smallest.width * 0.8, currentVisibleFrame.width * 0.6)),
            height: max(350, min(smallest.height * 0.8, currentVisibleFrame.height * 0.6))
        )
    }

    private func rememberPreSnapSize(_ window: AXUIElement, _ size: CGSize) {
        preSnapSizes.removeAll { CFEqual($0.window, window) }
        preSnapSizes.append((window, size))
        if preSnapSizes.count > 16 { preSnapSizes.removeFirst() }
    }

    private func recallPreSnapSize(_ window: AXUIElement) -> CGSize? {
        preSnapSizes.first { CFEqual($0.window, window) }?.size
    }

    private func confirm() {
        dragConfirmed = true
        stopConfirmTimer()
    }

    /// Movement-correlation check, callable from drag events and from the
    /// confirm timer. The timer covers quick, short drags that end in a
    /// motionless hold — no further drag events arrive, so without it the
    /// state machine would stall unconfirmed and the picker would never show.
    private func attemptConfirm() {
        guard !dragConfirmed, !gaveUp, let window = dragWindow else { return }
        let now = CACurrentMediaTime()
        guard now - lastAXCheck > 0.07 else { return }
        lastAXCheck = now
        let point = NSEvent.mouseLocation
        let mouseDX = point.x - mouseAtIdentify.x
        let mouseDY = -(point.y - mouseAtIdentify.y) // Cocoa y-up -> CG y-down
        let mouseDistance = hypot(mouseDX, mouseDY)
        guard mouseDistance > 8 else { return }
        guard let windowPosition = AX.position(of: window) else {
            gaveUp = true
            stopConfirmTimer()
            return
        }
        let windowDX = windowPosition.x - windowStartFrameCG.minX
        let windowDY = windowPosition.y - windowStartFrameCG.minY
        let windowDistance = hypot(windowDX, windowDY)
        let mismatch = hypot(windowDX - mouseDX, windowDY - mouseDY)
        if windowDistance >= mouseDistance * 0.5, mismatch <= max(16, mouseDistance * 0.5) {
            confirm()
            updateUI(cursor: point)
        } else if mouseDistance > 90, windowDistance < mouseDistance * 0.15 {
            // The window isn't following the mouse. Either this is a content
            // drag, or a fast flick made us grab the wrong window; allow one
            // re-identification before giving up.
            dragWindow = nil
            stopConfirmTimer()
            identifyRounds += 1
            if identifyRounds >= 2 { gaveUp = true }
        }
    }

    private func startConfirmTimer() {
        stopConfirmTimer()
        let timer = Timer(timeInterval: 0.09, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard self.enabled, !self.gaveUp, self.dragWindow != nil, !self.dragConfirmed,
                  NSEvent.pressedMouseButtons & 1 == 1 else {
                self.stopConfirmTimer()
                return
            }
            self.attemptConfirm()
            if self.dragConfirmed { self.stopConfirmTimer() }
        }
        confirmTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopConfirmTimer() {
        confirmTimer?.invalidate()
        confirmTimer = nil
    }

    private func handleMouseUp() {
        guard enabled, dragConfirmed, picker.isShown,
              let zone = hoveredZone, let window = dragWindow else {
            applyCarryFallbackIfNeeded()
            reset()
            return
        }
        // Sanity check for fast-path confirmations: a drag that began in the
        // title-bar strip but never moved the window despite sideways travel
        // (tab reorder, proxy-icon drag, tab tear-off) must not snap the
        // stationary window. Vertical-only travel is exempt — a window pinned
        // against the menu bar can't follow the cursor upward.
        let point = NSEvent.mouseLocation
        if abs(point.x - mouseAtIdentify.x) > 10,
           let position = AX.position(of: window),
           hypot(position.x - windowStartFrameCG.minX, position.y - windowStartFrameCG.minY) < 3 {
            reset()
            return
        }
        // Remember the size the window had before this snap (unless it was
        // already screen-filling) so a later drag off a full-screen snap can
        // restore it.
        if let current = AX.frame(of: window),
           current.width < pickerVisibleFrame.width * 0.85 || current.height < pickerVisibleFrame.height * 0.85 {
            rememberPreSnapSize(window, current.size)
        }
        let target = LayoutModel.cocoaRect(zone.frac, in: pickerVisibleFrame)
        let cgTarget = Coords.cgRect(fromCocoa: target)
        // The window glides into its zone rather than teleporting; the
        // animator enforces the exact frame (plus a settle pass) at the end.
        snapAnimator.animate(window: window, to: cgTarget)
        // Dismiss with a confirmation pulse instead of an abrupt cut.
        resetDragState()
        hoveredZone = nil
        picker.hide()
        preview.flashAndHide()
    }

    // MARK: - Picker/preview management

    /// Whether the picker should be visible for a cursor at `point` on
    /// `screen`: in the upper part of the drag's starting screen, or anywhere
    /// on a different screen.
    private func shouldTrigger(at point: NSPoint, on screen: NSScreen) -> Bool {
        if point.y >= screen.frame.maxY - screen.frame.height * triggerFraction { return true }
        return screen.frame != dragStartScreenFrame
    }

    private func updateUI(cursor point: NSPoint) {
        guard let screen = screenContaining(point) else { return }
        let triggered = shouldTrigger(at: point, on: screen)

        if picker.isShown {
            let nearPicker = picker.frame.insetBy(dx: -80, dy: -80).contains(point)
            if screen.frame == pickerScreenFrame && (triggered || nearPicker) {
                setHovered(picker.zone(atScreenPoint: point))
            } else {
                hideUI()
            }
            return
        }

        if triggered {
            if pendingShow == nil {
                let work = DispatchWorkItem { [weak self] in self?.firePickerShow() }
                pendingShow = work
                DispatchQueue.main.asyncAfter(deadline: .now() + dwell, execute: work)
            }
        } else {
            pendingShow?.cancel()
            pendingShow = nil
        }
    }

    private func firePickerShow() {
        pendingShow = nil
        guard enabled, dragConfirmed, NSEvent.pressedMouseButtons & 1 == 1 else { return }
        let point = NSEvent.mouseLocation
        guard let screen = screenContaining(point),
              shouldTrigger(at: point, on: screen) else { return }
        pickerScreenFrame = screen.frame
        pickerVisibleFrame = screen.visibleFrame
        preview.prepare(visibleFrame: screen.visibleFrame)
        picker.show(on: screen)
    }

    private func setHovered(_ zone: ZoneSpec?) {
        guard zone != hoveredZone else { return }
        hoveredZone = zone
        picker.highlight(zone)
        if let zone {
            let rect = LayoutModel.cocoaRect(zone.frac, in: pickerVisibleFrame)
            preview.show(rect: rect.insetBy(dx: 4, dy: 4))
        } else {
            preview.hide()
        }
    }

    private func hideUI() {
        pendingShow?.cancel()
        pendingShow = nil
        hoveredZone = nil
        picker.hide()
        preview.hide()
    }

    /// Clears drag-tracking state without touching the panels, so a snap can
    /// end with its own dismiss animation.
    private func resetDragState() {
        mouseDownPoint = nil
        dragWindow = nil
        windowStartFrameCG = .zero
        dragConfirmed = false
        gaveUp = false
        identifyAttempts = 0
        identifyRounds = 0
        lastAXCheck = 0
        dragStartScreenFrame = .zero
        dragStartScreenVisibleFrame = .zero
        didEvaluateShrink = false
        carryTargetSize = nil
        shrinkReassertsLeft = 0
        lastShrinkAssert = 0
        stopConfirmTimer()
        pendingShow?.cancel()
        pendingShow = nil
    }

    private func reset() {
        resetDragState()
        hideUI()
    }

    private func screenContaining(_ point: NSPoint) -> NSScreen? {
        NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) } ?? NSScreen.main
    }
}
