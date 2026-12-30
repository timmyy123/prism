import SwiftUI
import AppKit
import DDC

/// A monitor setting reached over DDC/CI.
struct MonitorSetting: Equatable {
    var value: Double
    var max: Double
}

struct DisplayMode: Hashable, Identifiable {
    let width, height: Int
    let hiDPI: Bool
    var id: Self { self }
    var title: String { "\(width) × \(height)" }
}

/// What Prism does to a screen's picture, on top of its brightness. All of it is one colour table.
struct Picture: Codable, Equatable {
    /// 0.2...1.6. 1 = as macOS shows it.
    var level = 1.0
    var contrast = 1.0
    var red = 1.0, green = 1.0, blue = 1.0
    var invert = false
    var isPlain: Bool { self == Picture() }
}

/// A screen made of nothing: share it, show it in a picture-in-picture window, or mirror a real one to it.
struct VirtualScreen: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var width, height: Int
    var on = true
}

@MainActor
@Observable
final class DisplayInfo: Identifiable {
    nonisolated let id: CGDirectDisplayID
    /// Stays the same across reconnects; settings are saved under it.
    let key: String
    let builtIn: Bool
    var name: String
    /// Brightness macOS sets itself, 0...1. nil = not that kind of display.
    var brightness: Double?
    var autoBrightness: Bool?
    var hdr: Bool?
    var presets: [(slot: Int, name: String)] = []
    var preset = 0
    /// The monitor's own settings, by DDC code. Empty until it has answered.
    var monitor: [UInt8: MonitorSetting] = [:]
    var asking = false
    var modes: [DisplayMode] = []
    var mode: DisplayMode?
    var rates: [Double] = []
    var rate = 0.0
    var rotation = 0
    var isMain = false
    /// The display this one repeats.
    var mirrors: CGDirectDisplayID?
    /// One of Prism's own virtual screens.
    var isVirtual = false
    /// How far past normal white this screen can go. 1 = it can't.
    var potentialEDR = 1.0
    /// Height ÷ width, and the widest custom scaling that makes sense.
    var aspect = 0.625
    var widest = 0

    init(_ id: CGDirectDisplayID, name: String) {
        self.id = id
        self.name = name
        builtIn = CGDisplayIsBuiltin(id) != 0
        key = Self.key(id)
    }

    static func key(_ id: CGDirectDisplayID) -> String {
        CGDisplayCreateUUIDFromDisplayID(id).map { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String } ?? "\(id)"
    }
}

/// The Mac's screens. Nothing runs while the page is closed: a changed picture is a colour table in the window
/// server, and macOS says when screens come and go.
@MainActor
@Observable
final class DisplayControl {
    private(set) var displays: [DisplayInfo] = []
    private(set) var trueTone: Bool?
    private(set) var nightShift: Bool?
    /// A change that could leave the user without a readable screen. Undone by itself unless they keep it.
    struct Pending {
        let until: Date
        let undo: @MainActor () -> Void
        let keep: @MainActor () -> Void
    }
    private(set) var pending: Pending?
    /// Screens Prism disconnected, by display id.
    private(set) var disconnected: [CGDirectDisplayID: String] = [:]

    @ObservationIgnored private var timeout: Task<Void, Never>?
    @ObservationIgnored private let queue = DispatchQueue(label: "app.prism.ddc", qos: .userInitiated)
    /// Latest value waiting to be sent, so a dragged slider doesn't queue up a hundred messages.
    @ObservationIgnored private var unsent: [String: UInt16] = [:]
    /// Colour tables as macOS made them, before Prism changed them.
    @ObservationIgnored private var tables: [CGDirectDisplayID: (r: [CGGammaValue], g: [CGGammaValue], b: [CGGammaValue])] = [:]
    @ObservationIgnored private var sparks: [CGDirectDisplayID: NSWindow] = [:]
    @ObservationIgnored private var screenObserver: NSObjectProtocol?
    @ObservationIgnored private var layout: Set<CGDirectDisplayID> = []
    /// Virtual screens that exist now, by VirtualScreen id.
    @ObservationIgnored private var virtuals: [UUID: (object: NSObject, id: CGDirectDisplayID, spec: VirtualScreen)] = [:]
    /// Custom scaling: the hidden virtual screen a display shows, by the display's key.
    private(set) var scalers: [String: (object: NSObject, id: CGDirectDisplayID, target: CGDirectDisplayID, width: Int)] = [:]
    @ObservationIgnored private var scaling: Set<String> = []
    @ObservationIgnored private let keys = BrightnessKeys()

    static let dimmest = 0.2, brightest = 1.6

    private var config: AppConfig { AppState.shared.config }

    // MARK: Start and stop

    /// Puts the saved display settings in place. Does nothing when there are none.
    func start() {
        // A Prism that was killed can leave a screen disconnected.
        for id in config.disconnectedScreens { _ = DisplaySystem.setConnected(id, true) }
        if !config.disconnectedScreens.isEmpty { AppState.shared.config.disconnectedScreens = [] }
        syncVirtuals()
        applyPictures()
        applyScaling()
        updateKeys()
    }

    func shutdown() {
        for id in disconnected.keys { _ = DisplaySystem.setConnected(id, true) }
        disconnected = [:]
        if !config.disconnectedScreens.isEmpty { AppState.shared.config.disconnectedScreens = [] }
    }

    /// After sleep macOS may have put its own colour tables back.
    func wake() {
        guard !config.pictures.isEmpty else { return }
        CGDisplayRestoreColorSyncSettings()
        tables = [:]
        applyPictures()
    }

    /// macOS announces screen changes; listen only while something saved depends on them.
    private func watchScreens() {
        let want = !config.pictures.isEmpty || !config.scaling.isEmpty || config.brightnessKeys
        if want, screenObserver == nil {
            layout = Set(DisplaySystem.online)
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { AppState.shared.displays.screensChanged() }
            }
        } else if !want, let o = screenObserver {
            NotificationCenter.default.removeObserver(o)
            screenObserver = nil
        }
    }

    /// Screens came or went, or a screen's room above white changed.
    private func screensChanged() {
        let now = Set(DisplaySystem.online)
        if now != layout {
            layout = now
            // macOS set the colour tables again: start from its own.
            if !tables.isEmpty { CGDisplayRestoreColorSyncSettings(); tables = [:] }
            for (k, s) in scalers where !now.contains(s.target) { scalers[k] = nil }
            applyScaling()
            if config.brightnessKeys { reload() }
        }
        applyPictures()
    }

    // MARK: Reading

    private static func screens() -> [CGDirectDisplayID: NSScreen] {
        Dictionary(NSScreen.screens.compactMap { s in
            (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { ($0.uint32Value, s) }
        }, uniquingKeysWith: { a, _ in a })
    }

    /// Called when the page opens and when screens come and go.
    func reload() {
        let screens = Self.screens(), hidden = Set(scalers.values.map(\.id)), mine = Set(virtuals.values.map(\.id))
        displays = DisplaySystem.online.filter { !hidden.contains($0) }.map { id in
            let d = displays.first { $0.id == id } ?? DisplayInfo(id, name: "")
            // A screen that repeats another one has no NSScreen, and so no friendly name.
            if let n = screens[id]?.localizedName { d.name = n }
            else if d.name.isEmpty { d.name = d.builtIn ? String(localized: "Built-in Display") : DisplaySystem.name(id) ?? String(localized: "Display") }
            d.isVirtual = mine.contains(id)
            d.potentialEDR = Double(screens[id]?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1)
            d.isMain = CGDisplayIsMain(id) != 0
            let source = CGDisplayMirrorsDisplay(id)
            d.mirrors = source == kCGNullDirectDisplay || hidden.contains(source) ? nil : source
            d.rotation = Int(CGDisplayRotation(id).rounded())
            d.hdr = DisplaySystem.hdr(id)
            d.presets = DisplaySystem.presets(id)
            d.preset = DisplaySystem.preset(id)
            readModes(d)
            return d
        }
        readBrightness()
        readColour()
        for d in displays where d.brightness == nil && !d.isVirtual && d.monitor.isEmpty && !d.asking { askMonitor(d) }
        if config.brightnessKeys { keys.start() }
    }

    /// Brightness also changes from the keyboard and by itself.
    func readBrightness() {
        for d in displays {
            var v: Float = 0
            let now = prism_brightness_get(d.id, &v) ? Double(v) : nil
            if now != d.brightness { d.brightness = now }
        }
    }

    private func readColour() {
        trueTone = DisplaySystem.trueTone
        nightShift = DisplaySystem.nightShift
        for d in displays { d.autoBrightness = DisplaySystem.autoBrightness(d.id) }
    }

    func setBrightness(_ d: DisplayInfo, _ v: Double) {
        if prism_brightness_set(d.id, Float(v)) { d.brightness = v }
    }
    func setAutoBrightness(_ d: DisplayInfo, _ on: Bool) { DisplaySystem.setAutoBrightness(d.id, on); readColour() }
    func setTrueTone(_ on: Bool) { DisplaySystem.setTrueTone(on); readColour() }
    func setNightShift(_ on: Bool) { DisplaySystem.setNightShift(on); readColour() }
    func setHDR(_ d: DisplayInfo, _ on: Bool) { DisplaySystem.setHDR(d.id, on); d.hdr = DisplaySystem.hdr(d.id) }
    func setPreset(_ d: DisplayInfo, _ slot: Int) { DisplaySystem.setPreset(d.id, slot); d.preset = DisplaySystem.preset(d.id) }

    // MARK: Changes the user has to keep

    private func ask(undo: @escaping @MainActor () -> Void, keep: @escaping @MainActor () -> Void = {}) {
        // Not decided about the last one yet: one answer covers both.
        let old = pending
        pending = Pending(until: Date().addingTimeInterval(15),
                          undo: { undo(); old?.undo() }, keep: { old?.keep(); keep() })
        timeout?.cancel()
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled { self?.putBack() }
        }
        reload()
    }

    func keep() {
        guard let p = pending else { return }
        timeout?.cancel()
        pending = nil
        p.keep()
    }

    func putBack() {
        guard let p = pending else { return }
        timeout?.cancel()
        pending = nil
        p.undo()
        reload()
    }

    // MARK: Resolution

    private static func allModes(_ id: CGDirectDisplayID) -> [CGDisplayMode] {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        return ((CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode]) ?? []).filter { $0.isUsableForDesktopGUI() }
    }

    private static func size(_ m: CGDisplayMode) -> DisplayMode {
        DisplayMode(width: m.width, height: m.height, hiDPI: m.pixelWidth > m.width)
    }

    private func readModes(_ d: DisplayInfo) {
        let all = Self.allModes(d.id)
        let now = CGDisplayCopyDisplayMode(d.id)
        d.mode = now.map(Self.size)
        d.rate = now?.refreshRate ?? 0
        d.modes = Set(all.map(Self.size)).sorted { ($0.width, $0.height, $0.hiDPI ? 1 : 0) > ($1.width, $1.height, $1.hiDPI ? 1 : 0) }
        d.rates = Set(all.filter { Self.size($0) == d.mode && $0.refreshRate > 0 }.map(\.refreshRate)).sorted(by: >)
        if scalers[d.key] == nil, let now, now.width > 0 {
            d.aspect = Double(now.height) / Double(now.width)
            d.widest = min(all.map(\.pixelWidth).max() ?? 0, 3008)
        }
    }

    func choose(_ d: DisplayInfo, mode: DisplayMode? = nil, rate: Double? = nil) {
        guard let want = mode ?? d.mode, let old = CGDisplayCopyDisplayMode(d.id) else { return }
        let hz = rate ?? d.rate, id = d.id
        guard let m = Self.allModes(id).filter({ Self.size($0) == want }).min(by: { abs($0.refreshRate - hz) < abs($1.refreshRate - hz) }),
              DisplaySystem.setMode(m, id) else { return }
        ask(undo: { _ = DisplaySystem.setMode(old, id) })
    }

    // MARK: Arrangement

    func rotate(_ d: DisplayInfo, to degrees: Int) {
        let id = d.id, old = d.rotation
        guard degrees != old, DisplaySystem.rotate(id, to: degrees) else { return }
        ask(undo: { _ = DisplaySystem.rotate(id, to: old) })
    }

    func mirror(_ d: DisplayInfo, of source: CGDirectDisplayID?) {
        let id = d.id, old = d.mirrors
        guard source != old, DisplaySystem.mirror(id, of: source) else { return }
        ask(undo: { _ = DisplaySystem.mirror(id, of: old) })
    }

    func makeMain(_ d: DisplayInfo) {
        let old = CGMainDisplayID()
        guard DisplaySystem.makeMain(d.id) else { return }
        ask(undo: { _ = DisplaySystem.makeMain(old) })
    }

    /// Never the last real screen.
    func canDisconnect(_ d: DisplayInfo) -> Bool {
        !d.isVirtual && scalers[d.key] == nil && displays.contains { $0.id != d.id && !$0.isVirtual && $0.mirrors != d.id && CGDisplayIsActive($0.id) != 0 }
    }

    func disconnect(_ d: DisplayInfo) {
        guard canDisconnect(d) else { return }
        let id = d.id
        // Saved first: if Prism is killed, the next launch connects it again.
        AppState.shared.config.disconnectedScreens.append(id)
        AppState.shared.flush()
        guard DisplaySystem.setConnected(id, false) else { connected(id); return }
        disconnected[id] = d.name
        ask(undo: { [weak self] in self?.connect(id) })
    }

    func connect(_ id: CGDirectDisplayID) {
        guard disconnected[id] != nil else { return }
        _ = DisplaySystem.setConnected(id, true)
        connected(id)
        reload()
    }

    private func connected(_ id: CGDirectDisplayID) {
        disconnected[id] = nil
        AppState.shared.config.disconnectedScreens.removeAll { $0 == id }
    }

    // MARK: Virtual screens

    /// Makes the virtual screens that exist match the saved ones.
    func syncVirtuals() {
        let want = Dictionary(uniqueKeysWithValues: config.virtualScreens.filter(\.on).map { ($0.id, $0) })
        for (id, v) in virtuals where want[id] != v.spec { virtuals[id] = nil }
        for (id, s) in want where virtuals[id] == nil {
            // The same serial every time, so macOS remembers where the user put the screen.
            let serial = UInt32(id.uuid.0) << 16 | UInt32(id.uuid.1) << 8 | UInt32(id.uuid.2) | 1
            if let v = DisplaySystem.virtualScreen(name: s.name, width: s.width, height: s.height, rate: 60, serial: serial) { virtuals[id] = (v.object, v.id, s) }
        }
    }

    func addVirtual(width: Int, height: Int) {
        let n = (1...).first { n in !config.virtualScreens.contains { $0.name == Self.virtualName(n) } }!
        AppState.shared.config.virtualScreens.append(VirtualScreen(name: Self.virtualName(n), width: width, height: height))
    }
    private static func virtualName(_ n: Int) -> String { String(format: String(localized: "Virtual Screen %d"), n) }

    // MARK: Custom scaling: the display shows a hidden virtual screen of any size, which macOS scales to fit

    func scaledWidth(_ d: DisplayInfo) -> Int? { scalers[d.key]?.width }

    /// nil turns it off.
    func scale(_ d: DisplayInfo, to width: Int?) {
        let old = scalers[d.key]?.width, key = d.key
        guard width != old else { return }
        guard let width else {
            unscale(d.id, key)
            AppState.shared.config.scaling[key] = nil
            reload()
            return
        }
        let id = d.id, aspect = d.aspect
        Task {
            guard await makeScaler(id, key, width, aspect) else { reload(); return }
            ask(undo: { [self] in
                unscale(id, key)
                if let old { Task { _ = await makeScaler(id, key, old, aspect); reload() } }
            }, keep: { AppState.shared.config.scaling[key] = width })
        }
    }

    private func unscale(_ id: CGDirectDisplayID, _ key: String) {
        guard scalers[key] != nil else { return }
        _ = DisplaySystem.mirror(id, of: nil, lasting: false)
        scalers[key] = nil
    }

    private func makeScaler(_ id: CGDirectDisplayID, _ key: String, _ width: Int, _ aspect: Double) async -> Bool {
        guard !scaling.contains(key) else { return false }
        scaling.insert(key)
        defer { scaling.remove(key) }
        let before = CGDisplayBounds(id).origin, wasMain = CGDisplayIsMain(id) != 0
        let rate = CGDisplayCopyDisplayMode(id)?.refreshRate ?? 60
        let height = Int((Double(width) * aspect / 2).rounded()) * 2
        guard let v = DisplaySystem.virtualScreen(name: DisplaySystem.name(id) ?? "Prism", width: width, height: height, rate: rate > 0 ? rate : 60, serial: 0x5000_0000 | id) else { return false }
        for _ in 0..<20 where !DisplaySystem.online.contains(v.id) { try? await Task.sleep(for: .milliseconds(100)) }
        try? await Task.sleep(for: .milliseconds(300))
        // Same place as the display it stands in for, so the other screens stay where they are.
        _ = DisplaySystem.configure(lasting: false) { c in
            CGConfigureDisplayMirrorOfDisplay(c, id, v.id) == .success
                && CGConfigureDisplayOrigin(c, v.id, Int32(before.x), Int32(before.y)) == .success
        }
        guard CGDisplayMirrorsDisplay(id) == v.id else { _ = DisplaySystem.mirror(id, of: nil, lasting: false); return false }
        if wasMain, CGDisplayIsMain(v.id) == 0 { _ = DisplaySystem.makeMain(v.id) }
        scalers[key] = (v.object, v.id, id, width) // lets go of the one before it, if any
        return true
    }

    private func applyScaling() {
        guard !config.scaling.isEmpty else { watchScreens(); return }
        for id in DisplaySystem.online {
            let key = DisplayInfo.key(id)
            guard let w = config.scaling[key], scalers[key] == nil, !scaling.contains(key), let m = CGDisplayCopyDisplayMode(id), m.width > 0 else { continue }
            Task { _ = await makeScaler(id, key, w, Double(m.height) / Double(m.width)) }
        }
        watchScreens()
    }

    // MARK: Brightness keys for screens macOS can't dim

    func updateKeys() {
        if config.brightnessKeys {
            keys.onStep = { [weak self] id, step in self?.keyStep(id, step) ?? false }
            reload()
        } else {
            keys.stop()
        }
        watchScreens()
    }

    /// False = not ours, macOS handles the key.
    private func keyStep(_ id: CGDirectDisplayID, _ step: Double) -> Bool {
        let id = scalers.values.first { $0.id == id }?.target ?? id
        guard let d = displays.first(where: { $0.id == id }), d.brightness == nil else { return false }
        if let s = d.monitor[UInt8(PRISM_VCP_BRIGHTNESS)] {
            set(d, UInt8(PRISM_VCP_BRIGHTNESS), min(max(0, s.value + step * s.max), s.max))
        } else {
            var p = config.pictures[d.key] ?? Picture()
            p.level = min(max(Self.dimmest, p.level + step), 1)
            setPicture(d, p)
        }
        return true
    }

    // MARK: Monitor settings

    private func askMonitor(_ d: DisplayInfo) {
        d.asking = true
        let id = d.id
        queue.async {
            var found: [UInt8: MonitorSetting] = [:]
            if let c = prism_ddc_open(id) {
                for code in [PRISM_VCP_BRIGHTNESS, PRISM_VCP_CONTRAST, PRISM_VCP_VOLUME, PRISM_VCP_INPUT] {
                    var now: UInt16 = 0, top: UInt16 = 0
                    if prism_ddc_read(c, UInt8(code), &now, &top), top > 0 {
                        found[UInt8(code)] = MonitorSetting(value: Double(now), max: Double(top))
                    }
                }
                prism_ddc_close(c)
            }
            let answer = found
            Task { @MainActor in
                guard let d = AppState.shared.displays.displays.first(where: { $0.id == id }) else { return }
                d.monitor = answer
                d.asking = false
            }
        }
    }

    func set(_ d: DisplayInfo, _ code: UInt8, _ v: Double) {
        d.monitor[code]?.value = v
        let id = d.id, slot = "\(id)/\(code)"
        let waiting = unsent[slot] != nil
        unsent[slot] = UInt16(v.rounded())
        if waiting { return }
        queue.async {
            guard let v = DispatchQueue.main.sync(execute: { MainActor.assumeIsolated { AppState.shared.displays.unsent.removeValue(forKey: slot) } }),
                  let c = prism_ddc_open(id) else { return }
            _ = prism_ddc_write(c, code, v)
            prism_ddc_close(c)
        }
    }

    // MARK: Picture

    func setPicture(_ d: DisplayInfo, _ p: Picture) { AppState.shared.config.pictures[d.key] = p.isPlain ? nil : p }

    /// Applies the saved pictures: at launch, after a change, and when screens change.
    func applyPictures() {
        let saved = config.pictures, screens = Self.screens(), online = DisplaySystem.online
        for id in online {
            let p = saved[DisplayInfo.key(id)] ?? Picture()
            guard !p.isPlain || tables[id] != nil else { continue }
            if tables[id] == nil { tables[id] = readTable(id) }
            guard let t = tables[id] else { continue }
            var light = min(p.level, 1)
            if p.level > 1, let s = screens[id] {
                spark(s, id)
                // Only as far as the screen has room right now; macOS says when it has more.
                light = min(p.level, max(1, Double(s.maximumExtendedDynamicRangeColorComponentValue)))
            } else {
                sparks.removeValue(forKey: id)?.close()
            }
            func bend(_ c: [CGGammaValue], _ gain: Double) -> [CGGammaValue] {
                c.map { v in
                    let x = min(max(0, (Double(v) - 0.5) * p.contrast + 0.5), 1)
                    return Float((p.invert ? 1 - x : x) * gain * light)
                }
            }
            CGSetDisplayTransferByTable(id, UInt32(t.r.count), bend(t.r, p.red), bend(t.g, p.green), bend(t.b, p.blue))
            if p.isPlain { tables[id] = nil }
        }
        for id in Array(sparks.keys) where screens[id] == nil { sparks.removeValue(forKey: id)?.close() }
        tables = tables.filter { online.contains($0.key) }
        watchScreens()
    }

    private func readTable(_ id: CGDirectDisplayID) -> (r: [CGGammaValue], g: [CGGammaValue], b: [CGGammaValue])? {
        // Not the full capacity: macOS cuts values above 1 off in a 1024-entry table, but not in a 256-entry one.
        let n = min(CGDisplayGammaTableCapacity(id), 256)
        guard n > 1 else { return nil }
        var r = [CGGammaValue](repeating: 0, count: Int(n)), g = r, b = r, got: UInt32 = 0
        guard CGGetDisplayTransferByTable(id, n, &r, &g, &b, &got) == .success, got > 1 else { return nil }
        return (Array(r.prefix(Int(got))), Array(g.prefix(Int(got))), Array(b.prefix(Int(got))))
    }

    /// macOS raises a screen's light output only while something brighter than white is on it: a 2-point HDR
    /// dot in the corner. Drawn once.
    private func spark(_ s: NSScreen, _ id: CGDirectDisplayID) {
        let at = NSRect(x: s.frame.minX, y: s.frame.minY, width: 2, height: 2)
        if let w = sparks[id] { if w.frame != at { w.setFrame(at, display: false) }; return }
        guard let cs = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3),
              let ctx = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 16, bytesPerRow: 0, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
              let bright = CGColor(colorSpace: cs, components: [4, 4, 4, 1]) else { return }
        ctx.setFillColor(bright)
        ctx.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        let w = NSWindow(contentRect: at, styleMask: .borderless, backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.level = .screenSaver
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 2, height: 2))
        v.wantsLayer = true
        let l = CALayer()
        l.frame = v.bounds
        l.contents = ctx.makeImage()
        // The newer preferredDynamicRange doesn't raise the screen's light output (tested on macOS 27.3).
        l.wantsExtendedDynamicRangeContent = true
        v.layer?.addSublayer(l)
        w.contentView = v
        w.orderFrontRegardless()
        sparks[id] = w
    }
}
