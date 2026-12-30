import AppKit

/// Catches the brightness keys while the pointer is on a screen macOS can't dim itself. Only exists while the
/// user has turned it on, and needs the Accessibility access Prism already uses for scrolling.
@MainActor
final class BrightnessKeys {
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    /// Display under the pointer and the change, -1...1. Returns whether Prism took the key.
    var onStep: ((CGDirectDisplayID, Double) -> Bool)?

    func start() {
        guard port == nil, AXIsProcessTrusted() else { return }
        let me = Unmanaged.passUnretained(self).toOpaque()
        port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                 eventsOfInterest: 1 << 14 /* NX_SYSDEFINED: media keys */, callback: { _, type, event, ctx in
            guard let ctx else { return Unmanaged.passUnretained(event) }
            let taken = MainActor.assumeIsolated { Unmanaged<BrightnessKeys>.fromOpaque(ctx).takeUnretainedValue().handle(type, event) }
            return taken ? nil : Unmanaged.passUnretained(event)
        }, userInfo: me)
        guard let port else { return }
        source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    func stop() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let port { CFMachPortInvalidate(port) }
        source = nil
        port = nil
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return false
        }
        guard type.rawValue == 14, let e = NSEvent(cgEvent: event), e.subtype.rawValue == 8 else { return false }
        let key = e.data1 >> 16, down = (e.data1 >> 8) & 0xff == 0x0a
        guard key == 2 || key == 3 else { return false } // NX_KEYTYPE_BRIGHTNESS_UP, _DOWN
        var id: CGDirectDisplayID = 0, n: UInt32 = 0
        guard CGGetDisplaysWithPoint(event.location, 1, &id, &n) == .success, n == 1 else { return false }
        // 16 steps like macOS; Shift-Option makes quarter steps.
        let fine = e.modifierFlags.contains([.shift, .option])
        let step = (key == 2 ? 1.0 : -1.0) / (fine ? 64 : 16)
        return onStep?(id, down ? step : 0) ?? false
    }
}
