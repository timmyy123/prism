import AppKit

/// Quits an app when its last window is closed with the red button, instead of leaving it running without a window.
/// It only listens to clicks, and only while it is turned on: none is delayed or changed. The app gets a normal quit
/// request, so it can still ask about unsaved work or refuse.
final class RedButton: @unchecked Sendable {
    @MainActor private var monitor: Any?
    private let queue = DispatchQueue(label: "app.prism.mac.red-button", qos: .userInitiated)

    // On the queue only.
    private struct Window {
        let app: NSRunningApplication
        let element: AXUIElement
        let window: AXUIElement
        let button: CGRect
    }
    /// The red button the mouse went down on.
    private var pressed: Window?
    /// A window that asks something before it closes, such as whether to save. The next clicks may answer it.
    private var asking: (window: Window, since: Date)?

    @MainActor var isRunning: Bool { monitor != nil }

    @MainActor func update(on: Bool) {
        guard on, AXIsProcessTrusted() else {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            return
        }
        guard monitor == nil else { return }
        // Prism's own windows don't come through here.
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] e in
            guard let self, let point = e.cgEvent?.location else { return }
            if e.type == .leftMouseDown {
                let id = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
                self.queue.async { self.down(point, window: CGWindowID(max(id, 0))) }
            } else {
                self.queue.async { self.up(point) }
            }
        }
    }

    // MARK: Clicks

    func down(_ point: CGPoint, window id: CGWindowID) {
        pressed = nil
        // The app is only asked when the click is near a top corner of its window, where the button can be.
        guard let info = (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]])?.first,
              let pid = info[kCGWindowOwnerPID as String] as? pid_t,
              let bounds = (info[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
              point.y - bounds.minY < 110, min(point.x - bounds.minX, bounds.maxX - point.x) < 110,
              let app = NSRunningApplication(processIdentifier: pid), Self.quits(app) else { return }
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.5)
        for window in Self.windows(of: element) ?? [] {
            guard let button = Self.value(window, kAXCloseButtonAttribute), let frame = Self.frame(button as! AXUIElement)?.insetBy(dx: -2, dy: -2),
                  frame.contains(point) else { continue }
            if Self.counts(window) { pressed = Window(app: app, element: element, window: window, button: frame) }
            return
        }
    }

    func up(_ point: CGPoint) {
        if let pressed {
            self.pressed = nil
            if pressed.button.contains(point) { asking = nil; follow(pressed, checks: [0.3, 0.5, 1.2]) }
        } else if asking != nil {
            queue.asyncAfter(deadline: .now() + 0.6) { self.answered() }
        }
    }

    /// Looks a few times whether the window is gone, since some apps take a moment.
    private func follow(_ w: Window, checks: ArraySlice<Double>) {
        guard let wait = checks.first else {
            if Self.asks(w.element, w.window) { asking = (w, Date()) }
            return
        }
        queue.asyncAfter(deadline: .now() + wait) {
            guard let open = Self.windows(of: w.element) else { return }
            if Self.gone(w, open) { self.closed(w) } else { self.follow(w, checks: checks.dropFirst()) }
        }
    }

    private func answered() {
        guard let a = asking, let open = Self.windows(of: a.window.element), Date().timeIntervalSince(a.since) < 120 else { asking = nil; return }
        if Self.gone(a.window, open) {
            asking = nil
            closed(a.window)
        } else if !Self.asks(a.window.element, a.window.window) {
            asking = nil // cancelled: the window stays
        }
    }

    private func closed(_ w: Window) {
        // Some apps open another window in place of the one that closed.
        queue.asyncAfter(deadline: .now() + 0.4) {
            guard !w.app.isTerminated, Self.quits(w.app), let open = Self.windows(of: w.element), Self.gone(w, open),
                  !open.contains(where: { Self.counts($0) && !CFEqual($0, w.window) }), !Self.hasWindowElsewhere(w.app.processIdentifier) else { return }
            w.app.terminate()
        }
    }

    // MARK: Apps and windows

    /// Apps with a Dock icon. Finder is the desktop, and a menu bar app is meant to run without a window.
    private static func quits(_ app: NSRunningApplication) -> Bool {
        guard app.activationPolicy == .regular, app.bundleIdentifier != "com.apple.finder", app != .current else { return false }
        let agent = app.bundleURL.flatMap(Bundle.init(url:))?.object(forInfoDictionaryKey: "LSUIElement")
        return !((agent as? NSNumber)?.boolValue ?? (agent as? NSString)?.boolValue ?? false)
    }

    private static func value(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }

    /// Windows on the Spaces in view, and minimized ones. nil when the app doesn't answer.
    private static func windows(of app: AXUIElement) -> [AXUIElement]? { value(app, kAXWindowsAttribute) as? [AXUIElement] }

    /// Panels and overlays don't keep an app open.
    private static func counts(_ window: AXUIElement) -> Bool {
        [kAXStandardWindowSubrole, kAXDialogSubrole].contains(value(window, kAXSubroleAttribute) as? String)
    }

    /// Closed, or hidden together with the app, which is what Discord does instead of closing its window.
    private static func gone(_ w: Window, _ open: [AXUIElement]) -> Bool {
        !open.contains { CFEqual($0, w.window) } || (value(w.element, kAXHiddenAttribute) as? Bool == true && !asks(w.element, w.window))
    }

    private static func asks(_ app: AXUIElement, _ window: AXUIElement) -> Bool {
        let inside = value(window, kAXChildrenAttribute) as? [AXUIElement] ?? []
        return inside.contains { value($0, kAXRoleAttribute) as? String == kAXSheetRole }
            || (windows(of: app) ?? []).contains { value($0, kAXModalAttribute) as? Bool == true }
    }

    private static func frame(_ e: AXUIElement) -> CGRect? {
        guard let p = value(e, kAXPositionAttribute), let s = value(e, kAXSizeAttribute) else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    /// Whether the app has a window on a Space that isn't in view, which it doesn't list itself. If macOS doesn't say, it may have.
    private static func hasWindowElsewhere(_ pid: pid_t) -> Bool {
        guard let me = DisplaySystem.function("SkyLight", "SLSMainConnectionID", as: (@convention(c) () -> Int32).self)?(),
              let list = DisplaySystem.function("SkyLight", "SLSCopyManagedDisplaySpaces", as: (@convention(c) (Int32) -> Unmanaged<CFArray>?).self)?(me)?
                  .takeRetainedValue() as? [[String: Any]],
              let spaces = DisplaySystem.function("SkyLight", "SLSCopySpacesForWindows", as: (@convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?).self)
        else { return true }
        let inView = Set(list.compactMap { ($0["Current Space"] as? [String: Any])?["ManagedSpaceID"] as? Int })
        let all = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return all.contains { w in
            guard w[kCGWindowOwnerPID as String] as? pid_t == pid, w[kCGWindowLayer as String] as? Int == 0, w[kCGWindowAlpha as String] as? Double != 0,
                  let id = w[kCGWindowNumber as String] as? Int, let b = w[kCGWindowBounds as String] as? [String: Double],
                  b["Width"] ?? 0 >= 50, b["Height"] ?? 0 >= 50 else { return false }
            let on = spaces(me, 7, [id] as CFArray)?.takeRetainedValue() as? [Int] ?? []
            return !on.isEmpty && inView.isDisjoint(with: on)
        }
    }
}
