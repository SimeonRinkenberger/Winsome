import Cocoa

/// Windows-style trackpad "edge motion": when a finger sliding across the
/// trackpad runs into its edge, the pointer keeps moving in that direction
/// until the finger moves away or lifts, so a drag never runs out of
/// trackpad. Finger positions come from the private MultitouchSupport
/// framework — the only way to know where a finger is on the pad — and the
/// movement is posted as ordinary mouse events, so a drag in progress just
/// keeps going.
final class EdgeMotion {

    // MARK: - MultitouchSupport bridge

    // Layout of the finger records the framework hands to contact callbacks
    // (96 bytes; unchanged since the Intel days and verified on macOS 26).
    private struct MTPoint { var x: Float; var y: Float }
    private struct MTReadout { var pos: MTPoint; var vel: MTPoint }
    private struct MTFinger {
        var frame: Int32
        var timestamp: Double
        var identifier: Int32
        var state: Int32 // 4 = touching
        var foo3: Int32
        var foo4: Int32
        var normalized: MTReadout // pos: 0…1 across the pad, y up
        var size: Float
        var zero1: Int32
        var angle: Float
        var majorAxis: Float
        var minorAxis: Float
        var mm: MTReadout
        var zero2: (Int32, Int32)
        var unk2: Float
    }
    private static let touchingState: Int32 = 4

    private typealias ContactCallback = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
    private typealias CreateListFn = @convention(c) () -> Unmanaged<CFArray>?
    private typealias RegisterFn = @convention(c) (UnsafeMutableRawPointer?, ContactCallback?) -> Void
    private typealias StartFn = @convention(c) (UnsafeMutableRawPointer?, Int32) -> Int32
    private typealias StopFn = @convention(c) (UnsafeMutableRawPointer?) -> Int32
    private typealias DeviceIDFn = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt64>?) -> Int32

    private struct Framework {
        let createList: CreateListFn
        let register: RegisterFn
        let unregister: RegisterFn?
        let start: StartFn
        let stop: StopFn
        let deviceID: DeviceIDFn?

        static func load() -> Framework? {
            let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
            guard let handle = dlopen(path, RTLD_NOW) else { return nil }
            func symbol<T>(_ name: String) -> T? {
                guard let pointer = dlsym(handle, name) else { return nil }
                return unsafeBitCast(pointer, to: T.self)
            }
            guard let createList: CreateListFn = symbol("MTDeviceCreateList"),
                  let register: RegisterFn = symbol("MTRegisterContactFrameCallback"),
                  let start: StartFn = symbol("MTDeviceStart"),
                  let stop: StopFn = symbol("MTDeviceStop") else { return nil }
            return Framework(createList: createList, register: register,
                             unregister: symbol("MTUnregisterContactFrameCallback"),
                             start: start, stop: stop, deviceID: symbol("MTDeviceGetDeviceID"))
        }
    }

    private struct Device {
        let object: AnyObject // keeps the framework's device alive
        let ref: UnsafeMutableRawPointer
        let id: UInt64
    }

    // The framework's callback carries no context pointer, so the running
    // instance is reachable through a static.
    private static var current: EdgeMotion?

    private static let contactCallback: ContactCallback = { _, data, count, _, _ in
        guard let instance = current, let data, count > 0 else {
            current?.receive(touches: [])
            return 0
        }
        let fingers = data.bindMemory(to: MTFinger.self, capacity: Int(count))
        var touches: [EdgeMotionEngine.Touch] = []
        for index in 0..<Int(count) where fingers[index].state == touchingState {
            let finger = fingers[index]
            touches.append(EdgeMotionEngine.Touch(id: finger.identifier,
                                                  x: finger.normalized.pos.x,
                                                  y: finger.normalized.pos.y))
        }
        instance.receive(touches: touches)
        return 0
    }

    // MARK: - State

    private let queue = DispatchQueue(label: "winsome.edgemotion")
    private var framework: Framework?
    private var devices: [Device] = []
    private var rescanTimer: Timer?
    private var running = false

    /// Every frame of finger positions, on the edge-motion queue. Lets other
    /// trackpad features (four-finger swipe down) share this listener.
    var onTouches: (([EdgeMotionEngine.Touch]) -> Void)?

    // queue only
    private var engine = EdgeMotionEngine()
    private var direction: EdgeMotionEngine.Direction?
    private var lastFrame: CFAbsoluteTime = 0
    private var motionStart: CFAbsoluteTime = 0
    private var carry = CGPoint.zero // sub-pixel remainder between ticks
    private var motionTimer: DispatchSourceTimer?
    private let eventSource = CGEventSource(stateID: .hidSystemState)

    func start() {
        guard !running else { return }
        if framework == nil { framework = Framework.load() }
        guard framework != nil else {
            appLog("edge motion: MultitouchSupport framework unavailable — feature disabled")
            return
        }
        running = true
        EdgeMotion.current = self
        attachDevices()
        // Trackpads can come and go (Magic Trackpad over Bluetooth); pick up
        // new ones now and then.
        rescanTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.attachDevices()
        }
        appLog("edge motion started (\(devices.count) trackpad(s), mode \(Settings.shared.edgeMotionMode.rawValue))")
    }

    func stop() {
        guard running else { return }
        running = false
        rescanTimer?.invalidate()
        rescanTimer = nil
        if let framework {
            for device in devices {
                _ = framework.stop(device.ref)
                framework.unregister?(device.ref, EdgeMotion.contactCallback)
            }
        }
        devices = []
        EdgeMotion.current = nil
        queue.async { [self] in
            stopMotion()
            engine.reset()
            direction = nil
        }
        appLog("edge motion stopped")
    }

    /// After sleep the framework's device sessions may be stale; start over.
    func restart() {
        guard running else { return }
        stop()
        start()
    }

    private func attachDevices() {
        guard running, let framework,
              let list = framework.createList()?.takeRetainedValue() as? [AnyObject] else { return }
        for object in list {
            let ref = Unmanaged.passUnretained(object).toOpaque()
            var id: UInt64 = 0
            _ = framework.deviceID?(ref, &id)
            guard !devices.contains(where: { $0.id == id && id != 0 }) else { continue }
            framework.register(ref, EdgeMotion.contactCallback)
            let status = framework.start(ref, 0)
            if status == 0 {
                devices.append(Device(object: object, ref: ref, id: id))
            } else {
                appLog("edge motion: trackpad \(id) failed to start (status \(status))")
            }
        }
    }

    // MARK: - Frames (framework thread → queue)

    private func receive(touches: [EdgeMotionEngine.Touch]) {
        queue.async { [self] in
            let now = CFAbsoluteTimeGetCurrent()
            // Frames stream continuously while anything touches the pad, so
            // a gap means every finger lifted: start the next gesture fresh
            // (touch identifiers get reused).
            if now - lastFrame > 0.3 { engine.reset() }
            lastFrame = now
            onTouches?(touches)
            direction = engine.update(touches)
            if direction != nil, shouldMove() {
                startMotion()
            } else {
                stopMotion()
            }
        }
    }

    private func shouldMove() -> Bool {
        switch Settings.shared.edgeMotionMode {
        case .off: return false
        case .always: return true
        case .dragging: return CGEventSource.buttonState(.combinedSessionState, button: .left)
        }
    }

    // MARK: - Motion (queue)

    private func startMotion() {
        guard motionTimer == nil else { return }
        motionStart = CFAbsoluteTimeGetCurrent()
        carry = .zero
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        motionTimer = timer
    }

    private func stopMotion() {
        motionTimer?.cancel()
        motionTimer = nil
    }

    private func tick() {
        guard running, let direction else { stopMotion(); return }
        let now = CFAbsoluteTimeGetCurrent()
        // No frames for a while means the fingers are gone.
        guard now - lastFrame < 0.3, shouldMove() else { stopMotion(); return }

        // Ease in over the first half second so the pointer doesn't lurch.
        let ramp = min(1, 0.4 + (now - motionStart) / 0.5)
        var step = Settings.shared.edgeMotionSpeed.pixelsPerSecond / 60 * ramp
        if direction.dx != 0, direction.dy != 0 { step /= 2.0.squareRoot() }
        carry.x += CGFloat(Double(direction.dx) * step)
        carry.y += CGFloat(Double(direction.dy) * step)
        let dx = carry.x.rounded(.towardZero)
        let dy = carry.y.rounded(.towardZero)
        guard dx != 0 || dy != 0 else { return }
        carry.x -= dx
        carry.y -= dy
        move(dx: dx, dy: dy, dragging: CGEventSource.buttonState(.combinedSessionState, button: .left))
    }

    /// Nudges the pointer, as a drag event when a button is held so the app
    /// being dragged in sees an uninterrupted drag.
    private func move(dx: CGFloat, dy: CGFloat, dragging: Bool) {
        guard let current = CGEvent(source: nil)?.location else { return }
        let target = clamp(CGPoint(x: current.x + dx, y: current.y + dy), near: current)
        guard target != current else { return }
        let type: CGEventType = dragging ? .leftMouseDragged : .mouseMoved
        guard let event = CGEvent(mouseEventSource: eventSource, mouseType: type,
                                  mouseCursorPosition: target, mouseButton: .left) else { return }
        event.setIntegerValueField(.mouseEventDeltaX, value: Int64((target.x - current.x).rounded()))
        event.setIntegerValueField(.mouseEventDeltaY, value: Int64((target.y - current.y).rounded()))
        event.post(tap: .cghidEventTap)
    }

    /// Lets the pointer cross onto a neighbouring display but never leave
    /// every display.
    private func clamp(_ point: CGPoint, near current: CGPoint) -> CGPoint {
        var display = CGDirectDisplayID()
        var count: UInt32 = 0
        if CGGetDisplaysWithPoint(point, 1, &display, &count) == .success, count > 0 { return point }
        guard CGGetDisplaysWithPoint(current, 1, &display, &count) == .success, count > 0 else { return current }
        let bounds = CGDisplayBounds(display)
        return CGPoint(x: min(max(point.x, bounds.minX), bounds.maxX - 1),
                       y: min(max(point.y, bounds.minY), bounds.maxY - 1))
    }
}

/// Decides, from where the fingers are on the trackpad, which way the
/// pointer should keep moving. Pure logic, kept separate so it can be
/// reasoned about (and tested) without a trackpad.
struct EdgeMotionEngine {

    struct Touch {
        let id: Int32
        let x: Float // 0 = left edge … 1 = right edge
        let y: Float // 0 = bottom edge (nearest the user) … 1 = top edge
    }

    /// Screen direction: +dx right, +dy down.
    struct Direction: Equatable {
        let dx: Int
        let dy: Int
    }

    /// Fraction of the pad's width/height that counts as "at the edge".
    var edge: Float = 0.07
    /// A finger has to have been this far inside the edge zone before that
    /// edge can trigger, so a finger that simply lands near an edge (a thumb
    /// resting at the bottom while another finger drags, say) does nothing.
    var armDistance: Float = 0.04

    private struct Armed {
        var left = false, right = false, bottom = false, top = false
    }
    private var armed: [Int32: Armed] = [:]

    mutating func update(_ touches: [Touch]) -> Direction? {
        let ids = Set(touches.map(\.id))
        armed = armed.filter { ids.contains($0.key) }
        let inner = edge + armDistance
        var left = false, right = false, bottom = false, top = false
        for touch in touches {
            var arm = armed[touch.id] ?? Armed()
            if touch.x > inner { arm.left = true }
            if touch.x < 1 - inner { arm.right = true }
            if touch.y > inner { arm.bottom = true }
            if touch.y < 1 - inner { arm.top = true }
            armed[touch.id] = arm
            if arm.left, touch.x < edge { left = true }
            if arm.right, touch.x > 1 - edge { right = true }
            if arm.bottom, touch.y < edge { bottom = true }
            if arm.top, touch.y > 1 - edge { top = true }
        }
        let dx = (left ? -1 : 0) + (right ? 1 : 0)
        let dy = (top ? -1 : 0) + (bottom ? 1 : 0) // pad top = screen up
        return (dx == 0 && dy == 0) ? nil : Direction(dx: dx, dy: dy)
    }

    mutating func reset() {
        armed = [:]
    }
}
