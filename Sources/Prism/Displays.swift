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
    /// The ways to send colour that fit the HDR switch as it is now.
    var signals: [ColourSignal] = []
    var signal: ColourSignal?
    var presets: [(slot: Int, name: String)] = []
    var preset = 0
    /// The monitor's own settings, by DDC code. Empty until it has answered.
    var monitor: [UInt8: MonitorSetting] = [:]
    var asking = false
    var modes: [DisplayMode] = []
    var mode: DisplayMode?
    /// The panel's own pixels, one to one.
    var native: DisplayMode?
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
    /// The panel's height ÷ width, and the widest size that makes sense.
    var aspect = 0.625
    var widest = 0

    init(_ id: CGDirectDisplayID, name: String) {
        self.id = id
        self.name = name
        builtIn = CGDisplayIsBuiltin(id) != 0
        key = Self.key(id)
    }

    /// The user gave macOS every size for this screen, and macOS has them by now.
    var addsSizes = false
    var hasSizes: Bool { modes.count { $0.hiDPI && [1056, 1184, 1312, 1568, 1888].contains($0.width) } > 2 }

    /// The HiDPI size at a place on the size slider: one of the screen's own where it has one, else any width in steps of 16.
    func size(at width: Double) -> DisplayMode {
        let near = hasSizes ? Double(ScreenSizes.step) : 8
        let own = modes.filter { $0.hiDPI && abs(Double($0.width) - width) <= near && abs(Double($0.height) / Double($0.width) - aspect) < 0.01 }
        return own.min { abs(Double($0.width) - width) < abs(Double($1.width) - width) } ?? size(scaledTo: Int((width / 16).rounded()) * 16)
    }
    func size(scaledTo width: Int) -> DisplayMode {
        DisplayMode(width: width, height: Int((Double(width) * aspect / 2).rounded()) * 2, hiDPI: true)
    }

    /// What the list shows: every size in HiDPI, and with `flat` also the ones without it.
    func sizes(flat: Bool) -> [DisplayMode] {
        // A built-in screen has enough HiDPI sizes of its own.
        guard !builtIn, !isVirtual, widest > 1000 else { return flat || !modes.contains(where: \.hiDPI) ? modes : modes.filter(\.hiDPI) }
        var sharp = Set(ScreenSizes.common.filter { $0 <= widest }.map(size(scaledTo:)))
        for m in modes where m.width <= widest && !(hasSizes && isStep(m)) { sharp.insert(DisplayMode(width: m.width, height: m.height, hiDPI: true)) }
        return Array(sharp) + (flat ? modes.filter { !$0.hiDPI && !(hasSizes && isStep($0)) } : [])
    }
    private func isStep(_ m: DisplayMode) -> Bool { m.width % ScreenSizes.step == 0 && m.height == size(scaledTo: m.width).height && m != native && !ScreenSizes.common.contains(m.width) }

    /// What macOS is asked to add: the slider's steps and everything in the list.
    var sizesToAdd: [DisplayMode] {
        let steps = stride(from: 960, through: widest, by: ScreenSizes.step).map(size(scaledTo:))
        return Set(steps + sizes(flat: false)).filter { $0.width >= 640 && $0.height >= 400 && $0.width % 2 == 0 && $0.height % 2 == 0 }.sorted { ($0.width, $0.height) > ($1.width, $1.height) }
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
    /// Sizes the screen doesn't have itself: the hidden virtual screen a display shows, by the display's key.
    private(set) var scalers: [String: (object: NSObject, id: CGDirectDisplayID, target: CGDirectDisplayID, size: DisplayMode)] = [:]
    /// Displays whose size is changing right now. One change at a time, in order.
    @ObservationIgnored private var resizing: Set<String> = []
    @ObservationIgnored private var sizeWork: Task<Void, Never>?
    /// Asked to read the screens again while one was changing.
    @ObservationIgnored private var reloadWaiting = false
    private typealias Size = (own: (size: DisplayMode, rate: Double)?, hidden: DisplayMode?)
    /// The screen that didn't take the last size.
    private(set) var sizeRefused: String?
    @ObservationIgnored private var evenScaler = false
    /// The system service couldn't write the sizes.
    private(set) var sizesRefused = false
    /// macOS didn't take the last colour signal.
    private(set) var signalRefused: String?
    /// The size at which a saved colour signal was last put back, so that it's asked for once and never in a tug of war.
    @ObservationIgnored private var signalTried: [String: Int32] = [:]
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
        applySignals()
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
        let want = !config.pictures.isEmpty || !config.scaling.isEmpty || !config.colourSignals.isEmpty || config.brightnessKeys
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
            // With another screen plugged in or out, macOS starts a new arrangement and lets go of the hidden ones.
            for (k, s) in scalers where CGDisplayMirrorsDisplay(s.target) != s.id {
                Task { await inOrder { await self.showAgain(k, s.id, on: s.target) } }
            }
            applyScaling()
            signalTried = [:]
            if config.brightnessKeys { reload() }
        }
        applySignals()
        applyPictures()
    }

    // MARK: Reading

    private static func screens() -> [CGDirectDisplayID: NSScreen] {
        Dictionary(NSScreen.screens.compactMap { s in
            (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { ($0.uint32Value, s) }
        }, uniquingKeysWith: { a, _ in a })
    }

    /// Called when the page or the menu opens and when screens come and go.
    func reload(askingMonitors: Bool = true) {
        // Halfway through a change the hidden screen looks like one more screen, and the display has the wrong size.
        reloadWaiting = !resizing.isEmpty
        guard !reloadWaiting else { return }
        let screens = Self.screens(), hidden = Set(scalers.values.map(\.id)), mine = Set(virtuals.values.map(\.id))
        let all = DisplaySystem.online.filter { !hidden.contains($0) }.map { id in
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
            readSignals(d)
            d.addsSizes = !d.builtIn && !d.isVirtual && ScreenSizes.isOn(id)
            return d
        }
        // macOS lists the main screen first, which changes with every hidden screen. Each card stays where it is.
        displays = all.sorted { ($0.builtIn ? 0 : $0.isVirtual ? 2 : 1, $0.key) < ($1.builtIn ? 0 : $1.isVirtual ? 2 : 1, $1.key) }
        readBrightness()
        readColour()
        if askingMonitors { for d in displays where d.brightness == nil && !d.isVirtual && d.monitor.isEmpty && !d.asking { askMonitor(d) } }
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

    // MARK: Changes that can leave the user without a picture, and so go back unless kept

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
        applySignals()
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
        d.native = all.filter { $0.ioFlags & 0x0200_0000 != 0 && $0.pixelWidth == $0.width }.max { $0.width < $1.width }.map(Self.size)
        if scalers[d.key] == nil, let now, now.width > 0 {
            d.aspect = Self.aspect(all, now)
            // Half as wide again as the panel, if the Mac can draw that in HiDPI.
            let panel = Double(d.native?.width ?? all.map(\.pixelWidth).max() ?? 0), most = ScreenSizes.widestPicture / 2
            // A hidden screen of 3520 points works, one of 3840 doesn't come up.
            d.widest = min(Int(panel * 1.5 / 32) * 32, most > 0 ? most : 3008, 3520)
        }
    }

    /// The panel's shape. The size in use can have another one (4:3 on a wide screen), and only tells which way the screen is turned.
    private static func aspect(_ all: [CGDisplayMode], _ now: CGDisplayMode) -> Double {
        let most = all.max { $0.pixelWidth * $0.pixelHeight < $1.pixelWidth * $1.pixelHeight } ?? now
        let m = (most.height > most.width) == (now.height > now.width) ? most : now
        return Double(m.height) / Double(m.width)
    }

    /// One of the screen's own sizes, or any other in HiDPI. A screen that doesn't take it gets its last size back.
    func choose(_ d: DisplayInfo, mode: DisplayMode? = nil, rate: Double? = nil) async {
        guard let want = mode ?? d.mode else { return }
        let id = d.id, key = d.key, hz = rate ?? d.rate
        sizeRefused = nil
        await inOrder { [self] in
            let was = sizeNow(id, key)
            // While a hidden screen is shown, macOS also lists that one's size.
            guard want != was.hidden else { return }
            let isOwn = Self.own(id, want, hz) != nil
            guard isOwn || want.hiDPI else { return }
            guard await setSize(id, key, own: isOwn ? (want, hz) : nil, hidden: isOwn ? nil : want) else {
                _ = await setSize(id, key, own: was.own, hidden: was.hidden)
                sizeRefused = key
                reload()
                return
            }
            let s = scalers[key]?.size
            AppState.shared.config.scaling[key] = s?.width
            AppState.shared.config.scalingHeight[key] = s.flatMap { $0 == d.size(scaledTo: $0.width) ? nil : $0.height }
            reload()
        }
    }

    private func sizeNow(_ id: CGDirectDisplayID, _ key: String) -> Size {
        if let h = scalers[key]?.size { return (nil, h) }
        return (CGDisplayCopyDisplayMode(id).map { (Self.size($0), $0.refreshRate) }, nil)
    }

    private static func own(_ id: CGDirectDisplayID, _ size: DisplayMode, _ hz: Double) -> CGDisplayMode? {
        allModes(id).filter { Self.size($0) == size }.min { abs($0.refreshRate - hz) < abs($1.refreshRate - hz) }
    }

    private func inOrder(_ work: @escaping @MainActor () async -> Void) async {
        let last = sizeWork
        let t = Task {
            await last?.value
            await work()
            if reloadWaiting { reload() }
        }
        sizeWork = t
        await t.value
    }

    /// `own` nil leaves the screen's own size alone; `hidden` is the size of the hidden screen to show, if any.
    private func setSize(_ id: CGDirectDisplayID, _ key: String, own: (size: DisplayMode, rate: Double)?, hidden: DisplayMode?) async -> Bool {
        resizing.insert(key)
        defer { resizing.remove(key) }
        let signal = DisplaySystem.signals(id)?.now
        await unscale(id, key)
        if let own {
            guard await setOwn(id, own.size, own.rate) else {
                // The same size and sharpness through a hidden screen.
                return own.size.hiDPI ? await makeScaler(id, key, own.size) : false
            }
        }
        if let hidden, !(await makeScaler(id, key, hidden)) { return false }
        // macOS goes to its own colour signal at every new size.
        if let signal, let s = DisplaySystem.signals(id), s.now != signal, s.now.hdr == signal.hdr, s.list.contains(signal) { _ = DisplaySystem.setSignal(id, signal) }
        return true
    }

    /// Right after a hidden screen is gone macOS is still busy with that, and refuses the next change for a moment.
    private func setOwn(_ id: CGDirectDisplayID, _ size: DisplayMode, _ hz: Double) async -> Bool {
        for _ in 0..<20 {
            if let m = Self.own(id, size, hz), CGDisplayCopyDisplayMode(id)?.ioDisplayModeID == m.ioDisplayModeID || DisplaySystem.setMode(m, id) { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// Gives macOS every size of this screen in HiDPI, or takes them away again.
    func addSizes(_ d: DisplayInfo, _ on: Bool) {
        sizesRefused = false
        ScreenSizes.set(d.id, on ? d.sizesToAdd : []) { [weak self] ok in
            self?.sizesRefused = !ok
            self?.reload()
        }
    }

    // MARK: Colour signal

    private func readSignals(_ d: DisplayInfo) {
        let s = d.isVirtual ? nil : DisplaySystem.signals(d.id)
        d.signal = s?.now
        d.signals = s.map { s in s.list.filter { $0.isKnown && ($0.hdr == s.now.hdr) } } ?? []
    }

    /// Goes back by itself unless the user keeps it: a monitor can stay black on a signal it says it takes.
    func choose(_ d: DisplayInfo, signal want: ColourSignal) async {
        let id = d.id, key = d.key
        signalRefused = nil
        await inOrder { [self] in
            guard let old = DisplaySystem.signals(id)?.now, old != want else { return }
            _ = DisplaySystem.setSignal(id, want)
            for _ in 0..<20 where DisplaySystem.signals(id)?.now != want { try? await Task.sleep(for: .milliseconds(100)) }
            guard DisplaySystem.signals(id)?.now == want else {
                signalRefused = key
                reload()
                return
            }
            ask(undo: { _ = DisplaySystem.setSignal(id, old) },
                keep: { [self] in
                    AppState.shared.config.colourSignals[key] = want
                    watchScreens()
                })
        }
    }

    /// Puts the chosen signals back after macOS went to its own.
    private func applySignals() {
        guard !config.colourSignals.isEmpty, pending == nil else { return }
        for id in DisplaySystem.online {
            let key = DisplayInfo.key(id)
            guard let want = config.colourSignals[key], let s = DisplaySystem.signals(id) else { continue }
            if s.now.hdr != want.hdr { signalTried[key] = nil; continue }
            guard s.now != want, s.list.contains(want), signalTried[key] != s.mode else { continue }
            signalTried[key] = s.mode
            _ = DisplaySystem.setSignal(id, want)
        }
    }

    // MARK: Arrangement

    func rotate(_ d: DisplayInfo, to degrees: Int) {
        let id = d.id, old = d.rotation
        guard degrees != old, DisplaySystem.rotate(id, to: degrees) else { return }
        reload()
    }

    func mirror(_ d: DisplayInfo, of source: CGDirectDisplayID?) {
        let id = d.id, old = d.mirrors
        guard source != old, DisplaySystem.mirror(id, of: source) else { return }
        reload()
    }

    func makeMain(_ d: DisplayInfo) {
        guard DisplaySystem.makeMain(d.id) else { return }
        reload()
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

    // MARK: Any size: the display shows a hidden virtual screen, which macOS scales to fit

    func hiddenSize(_ d: DisplayInfo) -> DisplayMode? { scalers[d.key]?.size }
    func currentSize(_ d: DisplayInfo) -> DisplayMode? { hiddenSize(d) ?? d.mode }
    func hasSizeSlider(_ d: DisplayInfo) -> Bool { !d.isVirtual && d.widest > 1000 && d.mirrors == nil && currentSize(d) != nil }


    private func unscale(_ id: CGDirectDisplayID, _ key: String) async {
        guard let old = scalers[key]?.id else { return }
        _ = DisplaySystem.mirror(id, of: nil, lasting: false)
        scalers[key] = nil
        // The display only gets its own place back once the hidden screen is gone.
        for _ in 0..<15 where DisplaySystem.online.contains(old) { try? await Task.sleep(for: .milliseconds(100)) }
    }

    private func makeScaler(_ id: CGDirectDisplayID, _ key: String, _ size: DisplayMode) async -> Bool {
        let rate = CGDisplayCopyDisplayMode(id)?.refreshRate ?? 60
        guard let v = DisplaySystem.virtualScreen(name: DisplaySystem.name(id) ?? "Prism", width: size.width, height: size.height, rate: rate > 0 ? rate : 60, serial: (evenScaler ? 0x5000_0000 : 0x5800_0000) | id) else { return false }
        // macOS refuses a screen with the serial of one that is still going away, so two take turns.
        evenScaler.toggle()
        // It is listed before it has its size, and the largest take a second or more. macOS only mirrors it once it has.
        for _ in 0..<40 where Int(CGDisplayBounds(v.id).width) != size.width { try? await Task.sleep(for: .milliseconds(100)) }
        try? await Task.sleep(for: .milliseconds(200))
        guard show(v.id, on: id) else { _ = DisplaySystem.mirror(id, of: nil, lasting: false); return false }
        scalers[key] = (v.object, v.id, id, size)
        return true
    }

    /// macOS can still be busy with the new arrangement and refuse this for a moment.
    private func showAgain(_ key: String, _ hidden: CGDirectDisplayID, on id: CGDirectDisplayID) async {
        for _ in 0..<20 where scalers[key]?.id == hidden && CGDisplayMirrorsDisplay(id) != hidden && !show(hidden, on: id) {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// The hidden screen takes the place of the display it stands in for, so the other screens stay where they are.
    private func show(_ hidden: CGDirectDisplayID, on id: CGDirectDisplayID) -> Bool {
        let place = CGDisplayBounds(id).origin, wasMain = CGDisplayIsMain(id) != 0
        _ = DisplaySystem.configure(lasting: false) { c in
            CGConfigureDisplayMirrorOfDisplay(c, id, hidden) == .success
                && CGConfigureDisplayOrigin(c, hidden, Int32(place.x), Int32(place.y)) == .success
        }
        guard CGDisplayMirrorsDisplay(id) == hidden else { return false }
        if wasMain, CGDisplayIsMain(hidden) == 0 { _ = DisplaySystem.makeMain(hidden) }
        return true
    }

    private func applyScaling() {
        guard !config.scaling.isEmpty else { watchScreens(); return }
        for id in DisplaySystem.online {
            let key = DisplayInfo.key(id)
            guard let w = config.scaling[key], scalers[key] == nil, !resizing.contains(key),
                  let m = CGDisplayCopyDisplayMode(id), m.width > 0 else { continue }
            let h = config.scalingHeight[key] ?? Int((Double(w) * Self.aspect(Self.allModes(id), m) / 2).rounded()) * 2
            resizing.insert(key)
            Task { await inOrder { _ = await self.setSize(id, key, own: nil, hidden: DisplayMode(width: w, height: h, hiDPI: true)) } }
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
