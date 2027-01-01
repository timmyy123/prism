import AppKit
import ObjectiveC

/// How colour travels to a screen, laid out the way macOS describes it.
struct ColourSignal: Hashable, Codable {
    var depth: Int32
    /// 0 = limited range, 1 = full.
    var full: Int32
    /// 0 = standard, anything else is a kind of HDR.
    var hdr: Int32
    var encoding: Int32

    private static let encodings = ["RGB", "YCbCr 4:4:4", "YCbCr 4:2:2", "YCbCr 4:2:0"]
    var isKnown: Bool { Self.encodings.indices.contains(Int(encoding)) }
    var isFullRGB: Bool { encoding == 0 && full == 1 }
    var title: String {
        let e = isKnown ? Self.encodings[Int(encoding)] : "\(encoding)"
        return full == 1 ? String(format: String(localized: "%@, full range, %d-bit"), e, depth) : String(format: String(localized: "%@, limited range, %d-bit"), e, depth)
    }
}

/// Display features macOS has no public API for, looked up when first used. If a macOS version drops one, the
/// control for it disappears and nothing else changes.
enum DisplaySystem {
    static func function<T>(_ framework: String, _ name: String, as: T.Type) -> T? {
        guard let h = dlopen("/System/Library/PrivateFrameworks/\(framework).framework/\(framework)", RTLD_LAZY),
              let s = dlsym(h, name) else { return nil }
        return unsafeBitCast(s, to: T.self)
    }

    private static func method<T>(_ o: AnyObject, _ name: String, as: T.Type) -> (T, Selector)? {
        let s = NSSelectorFromString(name)
        guard let c = object_getClass(o), class_respondsToSelector(c, s), let i = class_getMethodImplementation(c, s) else { return nil }
        return (unsafeBitCast(i, to: T.self), s)
    }

    private static func client(_ name: String) -> NSObject? {
        guard dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY) != nil,
              let c = NSClassFromString(name) as? NSObject.Type else { return nil }
        return c.init()
    }

    private typealias Ask = @convention(c) (AnyObject, Selector) -> Bool
    private typealias Tell = @convention(c) (AnyObject, Selector, Bool) -> Bool
    private typealias Fill = @convention(c) (AnyObject, Selector, UnsafeMutableRawPointer) -> Bool

    // MARK: True Tone and Night Shift (the whole Mac)

    private static let trueToneClient = client("CBTrueToneClient")
    private static let nightShiftClient = client("CBBlueLightClient")

    /// nil = this Mac doesn't have it.
    static var trueTone: Bool? {
        guard let c = trueToneClient, let (has, h) = method(c, "supported", as: Ask.self), has(c, h),
              let (on, s) = method(c, "enabled", as: Ask.self) else { return nil }
        return on(c, s)
    }
    static func setTrueTone(_ on: Bool) {
        if let c = trueToneClient, let (set, s) = method(c, "setEnabled:", as: Tell.self) { _ = set(c, s, on) }
    }

    static var nightShift: Bool? {
        guard let c = nightShiftClient, let (get, s) = method(c, "getBlueLightStatus:", as: Fill.self) else { return nil }
        var status = [UInt8](repeating: 0, count: 64) // active, enabled, …
        return status.withUnsafeMutableBytes { get(c, s, $0.baseAddress!) } ? status[1] != 0 : nil
    }
    static func setNightShift(_ on: Bool) {
        if let c = nightShiftClient, let (set, s) = method(c, "setEnabled:", as: Tell.self) { _ = set(c, s, on) }
    }

    // MARK: Per display

    static func autoBrightness(_ id: CGDirectDisplayID) -> Bool? {
        guard let has = function("DisplayServices", "DisplayServicesHasAmbientLightCompensation", as: (@convention(c) (CGDirectDisplayID) -> Bool).self), has(id),
              let get = function("DisplayServices", "DisplayServicesAmbientLightCompensationEnabled", as: (@convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Bool>) -> Int32).self) else { return nil }
        var on = false
        return get(id, &on) == 0 ? on : nil
    }
    static func setAutoBrightness(_ id: CGDirectDisplayID, _ on: Bool) {
        _ = function("DisplayServices", "DisplayServicesEnableAmbientLightCompensation", as: (@convention(c) (CGDirectDisplayID, Bool) -> Int32).self)?(id, on)
    }

    static func hdr(_ id: CGDirectDisplayID) -> Bool? {
        typealias F = @convention(c) (CGDirectDisplayID) -> Bool
        guard let can = function("SkyLight", "SLSDisplaySupportsHDRMode", as: F.self), can(id),
              let get = function("SkyLight", "SLSDisplayIsHDRModeEnabled", as: F.self) else { return nil }
        return get(id)
    }
    static func setHDR(_ id: CGDirectDisplayID, _ on: Bool) {
        _ = function("SkyLight", "SLSDisplaySetHDRModeEnabled", as: (@convention(c) (CGDirectDisplayID, Bool, Int32, Int32) -> Int32).self)?(id, on, 0, 0)
    }

    /// The ways macOS can send colour to this screen at the size it has now. nil = no choice here.
    static func signals(_ id: CGDirectDisplayID) -> (list: [ColourSignal], now: ColourSignal, mode: Int32)? {
        guard let current = function("SkyLight", "SLSGetCurrentDisplayMode", as: (@convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Int32>) -> Int32).self),
              let count = function("SkyLight", "SLSGetDisplayOutputModeCount", as: (@convention(c) (CGDirectDisplayID, Int32, UnsafeMutablePointer<Int32>) -> Int32).self),
              let read = function("SkyLight", "SLSGetDisplayOutputModeLinkDescriptions", as: (@convention(c) (CGDirectDisplayID, Int32, UnsafeMutableRawPointer, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>) -> Int32).self) else { return nil }
        var mode: Int32 = -1, n: Int32 = 0, now: Int32 = -1
        guard current(id, &mode) == 0, count(id, mode, &n) == 0, n > 0, n <= 256 else { return nil }
        var raw = [ColourSignal](repeating: ColourSignal(depth: 0, full: 0, hdr: 0, encoding: 0), count: Int(n))
        guard raw.withUnsafeMutableBytes({ read(id, mode, $0.baseAddress!, &n, &now) }) == 0, raw.indices.contains(Int(now)), now < n else { return nil }
        return (raw.prefix(Int(n)).filter { $0.depth > 0 }, raw[Int(now)], mode)
    }
    static func setSignal(_ id: CGDirectDisplayID, _ s: ColourSignal) -> Bool {
        // The four numbers travel as one 16-byte value, which fills two registers.
        typealias F = @convention(c) (CGDisplayConfigRef, CGDirectDisplayID, UInt64, UInt64) -> Int32
        guard let set = function("SkyLight", "SLSConfigureDisplayOutputMode", as: F.self) else { return false }
        func pair(_ a: Int32, _ b: Int32) -> UInt64 { UInt64(UInt32(bitPattern: a)) | UInt64(UInt32(bitPattern: b)) << 32 }
        return configure { set($0, id, pair(s.depth, s.full), pair(s.hdr, s.encoding)) == 0 }
    }

    /// Reference modes of an XDR screen: name and slot. Empty for other screens.
    static func presets(_ id: CGDirectDisplayID) -> [(slot: Int, name: String)] {
        guard let count = function("SkyLight", "SLSDisplayGetPresetCount", as: (@convention(c) (CGDirectDisplayID) -> Int32).self)?(id), count > 0,
              let copy = function("SkyLight", "SLSDisplayCopyPreset", as: (@convention(c) (CGDirectDisplayID, Int32) -> Unmanaged<AnyObject>?).self) else { return [] }
        return (0..<min(count, 100)).compactMap { i in
            // Unused slots have no name.
            ((copy(id, i)?.takeRetainedValue() as? NSDictionary)?["PresetName"] as? String).map { (Int(i), $0) }
        }
    }
    static func preset(_ id: CGDirectDisplayID) -> Int {
        Int(function("SkyLight", "SLSDisplayGetActivePresetIndex", as: (@convention(c) (CGDirectDisplayID) -> Int32).self)?(id) ?? 0)
    }
    static func setPreset(_ id: CGDirectDisplayID, _ slot: Int) {
        _ = function("SkyLight", "SLSDisplaySetActivePresetIndex", as: (@convention(c) (CGDirectDisplayID, Int32) -> Int32).self)?(id, Int32(slot))
    }

    static func rotate(_ id: CGDirectDisplayID, to degrees: Int) -> Bool {
        function("SkyLight", "SLSSetDisplayRotation", as: (@convention(c) (CGDirectDisplayID, Int32) -> Int32).self)?(id, Int32(degrees)) == 0
    }

    static func name(_ id: CGDirectDisplayID) -> String? {
        guard let h = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY), let s = dlsym(h, "CoreDisplay_DisplayCreateInfoDictionary") else { return nil }
        let info = unsafeBitCast(s, to: (@convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?).self)(id)?.takeRetainedValue() as NSDictionary?
        let names = info?["DisplayProductName"] as? [String: String]
        return names?[Locale.current.identifier] ?? names?["en_US"] ?? names?.values.first
    }

    // MARK: Arrangement

    /// Every screen macOS drives, mirrored ones included (NSScreen leaves those out).
    static var online: [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32), n: UInt32 = 0
        return CGGetOnlineDisplayList(32, &ids, &n) == .success ? Array(ids.prefix(Int(n))) : []
    }

    /// `lasting` false: only for as long as Prism runs.
    static func configure(lasting: Bool = true, _ change: (CGDisplayConfigRef) -> Bool) -> Bool {
        var c: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&c) == .success, let c else { return false }
        guard change(c) else { CGCancelDisplayConfiguration(c); return false }
        return CGCompleteDisplayConfiguration(c, lasting ? .permanently : .forAppOnly) == .success
    }

    static func setMode(_ m: CGDisplayMode, _ id: CGDirectDisplayID) -> Bool {
        configure { CGConfigureDisplayWithDisplayMode($0, id, m, nil) == .success }
    }

    /// Shows `source` on `id` too; nil gives `id` its own desktop back.
    static func mirror(_ id: CGDirectDisplayID, of source: CGDirectDisplayID?, lasting: Bool = true) -> Bool {
        configure(lasting: lasting) { CGConfigureDisplayMirrorOfDisplay($0, id, source ?? kCGNullDirectDisplay) == .success }
    }

    /// The main display is the one at the origin: move them all by the same amount.
    static func makeMain(_ id: CGDirectDisplayID) -> Bool {
        let o = CGDisplayBounds(id).origin
        return configure { c in
            online.filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }.allSatisfy {
                let b = CGDisplayBounds($0)
                return CGConfigureDisplayOrigin(c, $0, Int32(b.minX - o.x), Int32(b.minY - o.y)) == .success
            }
        }
    }

    /// macOS keeps a screen disconnected after Prism quits: DisplayControl connects it again on the way out.
    static func setConnected(_ id: CGDirectDisplayID, _ on: Bool) -> Bool {
        guard let f = function("SkyLight", "SLSConfigureDisplayEnabled", as: (@convention(c) (CGDisplayConfigRef, CGDirectDisplayID, Bool) -> Int32).self) else { return false }
        return configure(lasting: false) { f($0, id, on) == 0 }
    }

    // MARK: Virtual screens

    /// A screen that exists for as long as the returned object does.
    static func virtualScreen(name: String, width: Int, height: Int, rate: Double, serial: UInt32) -> (object: NSObject, id: CGDirectDisplayID)? {
        guard let D = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let S = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let V = NSClassFromString("CGVirtualDisplay"), let M = NSClassFromString("CGVirtualDisplayMode") else { return nil }
        let d = D.init()
        d.setValue(DispatchQueue.main, forKey: "queue")
        d.setValue(name, forKey: "name")
        d.setValue(width * 2, forKey: "maxPixelsWide")
        d.setValue(height * 2, forKey: "maxPixelsHigh")
        d.setValue(NSValue(size: NSSize(width: Double(width) * 0.2, height: Double(height) * 0.2)), forKey: "sizeInMillimeters") // about 127 points per inch
        d.setValue(0x5052, forKey: "vendorID")
        d.setValue(1, forKey: "productID")
        d.setValue(serial, forKey: "serialNum")
        // sRGB
        for (k, x, y) in [("redPrimary", 0.64, 0.33), ("greenPrimary", 0.30, 0.60), ("bluePrimary", 0.15, 0.06), ("whitePoint", 0.3127, 0.3290)] {
            d.setValue(NSValue(point: NSPoint(x: x, y: y)), forKey: k)
        }
        typealias NewMode = @convention(c) (UnsafeMutableRawPointer, Selector, UInt32, UInt32, Double) -> Unmanaged<NSObject>?
        typealias NewDisplay = @convention(c) (UnsafeMutableRawPointer, Selector, NSObject) -> Unmanaged<NSObject>?
        guard let mode = create(M, "initWithWidth:height:refreshRate:", as: NewMode.self, { $0($1, $2, UInt32(width), UInt32(height), rate) }),
              let v = create(V, "initWithDescriptor:", as: NewDisplay.self, { $0($1, $2, d) }) else { return nil }
        let s = S.init()
        s.setValue(1, forKey: "hiDPI")
        s.setValue([mode], forKey: "modes")
        typealias Apply = @convention(c) (AnyObject, Selector, NSObject) -> Bool
        guard let (apply, sel) = method(v, "applySettings:", as: Apply.self), apply(v, sel, s),
              let id = v.value(forKey: "displayID") as? UInt32, id != 0 else { return nil }
        return (v, id)
    }

    /// alloc + an init that takes plain numbers, which Swift can't spell for a class it has no header for.
    private static func create<T>(_ c: AnyClass, _ name: String, as: T.Type, _ call: (T, UnsafeMutableRawPointer, Selector) -> Unmanaged<NSObject>?) -> NSObject? {
        let s = NSSelectorFromString(name)
        guard class_respondsToSelector(c, s), let i = class_getMethodImplementation(c, s),
              let raw = (c as AnyObject).perform(NSSelectorFromString("alloc")) else { return nil }
        return call(unsafeBitCast(i, to: T.self), raw.toOpaque(), s)?.takeRetainedValue()
    }
}
