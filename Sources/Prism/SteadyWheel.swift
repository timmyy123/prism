import AppKit

/// Keeps wheel turns made while the mouse is moving, which Xbox Cloud Gaming loses in every browser. Its page sends mouse
/// input every 4 ms and keeps only the last wheel value until then, and every movement sets that value to zero.
/// So while a browser is in front, movement right after a wheel notch waits until the page has sent the notch, then goes
/// on in one piece. None of it is lost, and Prism makes up no input.
/// The hooks exist only while the player has this turned on, and outside browsers both are off. Movement passes through Prism only in that moment after a notch.
final class SteadyWheel: @unchecked Sendable {
    private var moves: CFMachPort?
    private var wheel: CFMachPort?
    private var loop: CFRunLoop?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    @MainActor private var browsers: [String: Bool] = [:]

    // Written on the main thread, read on the hook thread.
    private let lock = NSLock()
    private var inBrowser = false
    private var screens: [(bounds: CGRect, frame: UInt64)] = []

    // Hook thread only.
    private var since: UInt64 = 0
    /// When movement may go on, 0 = nothing waits.
    private var until: UInt64 = 0
    /// The last movement that waits, with the distance of all of them.
    private var held: CGEvent?

    /// How often the page sends, in nanoseconds.
    private static let pageInterval: UInt64 = 4_000_000
    private static let distances: [CGEventField] = [.mouseEventDeltaX, .mouseEventDeltaY,
                                                    .eventUnacceleratedPointerMovementX, .eventUnacceleratedPointerMovementY]

    var isRunning: Bool { wheel != nil }

    @MainActor func update(on: Bool) {
        if on { start() } else { stop() }
    }

    // MARK: Hooks

    @MainActor private func start() {
        guard wheel == nil, ScrollReverser.hasPermission else { return }
        let me = Unmanaged.passUnretained(self).toOpaque()
        let kinds: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                                    .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp]
        // First, so that movement let go ahead of a notch (from the wheel's hook) doesn't come through here again.
        let moves = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .defaultTap,
                                      eventsOfInterest: kinds.reduce(0) { $0 | CGEventMask(1 << $1.rawValue) },
                                      callback: { proxy, type, event, ctx in
            guard let ctx, type != .tapDisabledByTimeout, type != .tapDisabledByUserInput else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<SteadyWheel>.fromOpaque(ctx).takeUnretainedValue()
            let goesOn = me.mouse(type, event, now: DispatchTime.now().uptimeNanoseconds) { $0.tapPostEvent(proxy) }
            return goesOn ? Unmanaged.passUnretained(event) : nil
        }, userInfo: me)
        guard let moves else { return }
        CGEvent.tapEnable(tap: moves, enable: false)
        let wheel = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .defaultTap,
                                      eventsOfInterest: CGEventMask(1 << CGEventType.scrollWheel.rawValue),
                                      callback: { proxy, type, event, ctx in
            guard let ctx else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<SteadyWheel>.fromOpaque(ctx).takeUnretainedValue()
            if type == .scrollWheel {
                me.notch(event, now: DispatchTime.now().uptimeNanoseconds) { $0.tapPostEvent(proxy) }
            } else if let w = me.wheel, me.lock.withLock({ me.inBrowser }) {
                CGEvent.tapEnable(tap: w, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }, userInfo: me)
        guard let wheel else { CFMachPortInvalidate(moves); return }
        self.moves = moves
        self.wheel = wheel

        nonisolated(unsafe) let sources = [moves, wheel].map { CFMachPortCreateRunLoopSource(nil, $0, 0) }
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            ScrollReverser.makeRealtime()
            self?.loop = CFRunLoopGetCurrent()
            for s in sources { CFRunLoopAddSource(CFRunLoopGetCurrent(), s, .commonModes) }
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "Prism wheel"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()

        let apps = NSWorkspace.shared.notificationCenter, screens = NotificationCenter.default
        observers = [
            (apps, apps.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.appChanged() }
            }),
            (screens, screens.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.screensChanged() }
            }),
        ]
        screensChanged()
        appChanged()
    }

    @MainActor private func stop() {
        for (center, o) in observers { center.removeObserver(o) }
        observers = []
        for p in [wheel, moves].compactMap(\.self) { CFMachPortInvalidate(p) }
        if let loop { CFRunLoopStop(loop) }
        wheel = nil; moves = nil; loop = nil
        held = nil; until = 0
    }

    @MainActor private func appChanged() {
        guard let wheel else { return }
        let on = isBrowser(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        lock.withLock { inBrowser = on }
        CGEvent.tapEnable(tap: wheel, enable: on)
        if !on, let moves { CGEvent.tapEnable(tap: moves, enable: false) }
    }

    /// An app that opens web pages, or a page a browser runs as an app of its own (com.google.Chrome.app.…).
    @MainActor private func isBrowser(_ id: String?) -> Bool {
        guard let id else { return false }
        if let known = browsers[id] { return known }
        let all = NSWorkspace.shared.urlsForApplications(toOpen: URL(string: "https://play.xbox.com")!).compactMap { Bundle(url: $0)?.bundleIdentifier }
        let answer = all.contains { id == $0 || id.hasPrefix($0 + ".app.") }
        browsers[id] = answer
        return answer
    }

    @MainActor private func screensChanged() {
        let list = NSScreen.screens.compactMap { s -> (bounds: CGRect, frame: UInt64)? in
            guard let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return nil }
            return (CGDisplayBounds(id), 1_000_000_000 / UInt64(max(s.maximumFramesPerSecond, 1)))
        }
        lock.withLock { screens = list }
    }

    // MARK: On the hook thread

    /// The browser hands a notch to the page with its next frame, and the page sends it up to 4 ms later.
    private func wait(at p: CGPoint) -> UInt64 {
        let frame = lock.withLock { screens.first { $0.bounds.contains(p) }?.frame } ?? 1_000_000_000 / 60
        return frame + Self.pageInterval
    }

    func notch(_ e: CGEvent, now: UInt64, pass: (CGEvent) -> Void) {
        // Trackpads and free-spinning wheels send a stream of small steps, not notches.
        guard e.getIntegerValueField(.scrollWheelEventIsContinuous) == 0 else { return }
        let wait = wait(at: e.location)
        if until == 0 || now - since >= wait {
            // The notches before this one are sent by now, so movement can go ahead of it. In a fast spin this keeps
            // the aim moving.
            if let held { pass(held) }
            held = nil
            since = now
        }
        until = now + wait
        if let moves { CGEvent.tapEnable(tap: moves, enable: true) }
    }

    /// Whether the event goes on now. A movement that waits is part of the next one that does.
    func mouse(_ type: CGEventType, _ e: CGEvent, now: UInt64, pass: (CGEvent) -> Void) -> Bool {
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            if let held {
                for d in Self.distances { e.setDoubleValueField(d, value: e.getDoubleValueField(d) + held.getDoubleValueField(d)) }
            }
            if now < until, let copy = e.copy() {
                held = copy
                return false
            }
        default:
            // A click never waits, and the aim before it goes first.
            if let held { pass(held) }
        }
        held = nil
        until = 0
        if let moves { CGEvent.tapEnable(tap: moves, enable: false) }
        return true
    }
}
