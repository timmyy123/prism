import SwiftUI
import AppKit
import ServiceManagement
import DDC

struct DisplaysView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        @Bindable var state = state
        let control = state.displays
        ScrollView {
            GlassEffectContainer(spacing: 14) {
                VStack(spacing: 14) {
                    if let p = control.pending {
                        Card("Keep this change?") {
                            HStack {
                                Text("Goes back by itself in")
                                Text(timerInterval: Date()...max(Date(), p.until), countsDown: true).monospacedDigit()
                                Spacer()
                                Button("Go Back") { control.putBack() }.buttonStyle(.glass)
                                Button("Keep") { control.keep() }.buttonStyle(.glassProminent)
                            }
                        }
                    }
                    ForEach(control.disconnected.sorted { $0.key < $1.key }, id: \.key) { id, name in
                        Card(verbatim: name) {
                            HStack {
                                Text("Disconnected").foregroundStyle(.secondary)
                                Spacer()
                                Button("Connect") { control.connect(id) }.buttonStyle(.glassProminent)
                            }
                        }
                    }
                    ForEach(control.displays) { DisplayCard(display: $0) }
                    if control.trueTone != nil || control.nightShift != nil {
                        Card("Colour on every screen") {
                            if let on = control.trueTone { SwitchRow("True Tone", isOn: Binding(get: { on }, set: { control.setTrueTone($0) })) }
                            if let on = control.nightShift { SwitchRow("Night Shift", isOn: Binding(get: { on }, set: { control.setNightShift($0) })) }
                        }
                    }
                    VirtualScreensCard()
                    Card("Picture in Picture") {
                        HStack {
                            Text("Shows a screen or another app's window live in a small window that stays on top.").font(.callout).foregroundStyle(.secondary)
                            Spacer()
                            Button("Choose…") { PictureInPicture.shared.pick() }.buttonStyle(.glass)
                        }
                    }
                    Card("Keyboard") {
                        SwitchRow("Brightness keys work on external monitors", isOn: $state.config.brightnessKeys)
                        Text("The keys change the screen the pointer is on. Hold Shift and Option for smaller steps.").font(.callout).foregroundStyle(.secondary)
                        if state.config.brightnessKeys, !AXIsProcessTrusted() {
                            Button("Allow Accessibility") { ScrollReverser.requestPermission() }.buttonStyle(.glassProminent)
                        }
                    }
                }
                .padding(20)
            }
        }
        .navigationTitle("Displays")
        .toolbar(removing: .title)
        .task {
            control.reload()
            // Follows the brightness keys while the page is open and visible.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if MainWindow.isVisible { control.readBrightness() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .debounce(for: .seconds(0.5), scheduler: RunLoop.main)) { _ in control.reload() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in control.reload() }
    }
}

private struct DisplayCard: View {
    @Environment(AppState.self) private var state
    let display: DisplayInfo
    @State private var showAll = false
    /// Where the size slider was let go, until the screen has that size.
    @State private var draft: DisplayMode?
    /// Asked for the sizes, but the system service isn't allowed yet.
    @State private var wantsSizes = false

    /// Input sources of the DDC standard, and their codes.
    private static let inputs: [(Int, String)] = [(15, "DisplayPort 1"), (16, "DisplayPort 2"), (17, "HDMI 1"), (18, "HDMI 2"), (27, "USB-C"), (3, "DVI 1"), (4, "DVI 2"), (1, "VGA 1")]

    private var control: DisplayControl { state.displays }
    private var picture: Binding<Picture> {
        Binding(get: { state.config.pictures[display.key] ?? Picture() }, set: { control.setPicture(display, $0) })
    }
    private var modes: [DisplayMode] {
        let list = Set(display.sizes(flat: showAll) + [current].compactMap { $0 })
        return list.sorted { ($0.width, $0.height, $0.hiDPI ? 1 : 0) > ($1.width, $1.height, $1.hiDPI ? 1 : 0) }
    }
    private var current: DisplayMode? { control.currentSize(display) }

    var body: some View {
        Card(verbatim: display.name) {
            light
            size
            if display.asking { Text("Asking the monitor for its settings…").font(.callout).foregroundStyle(.secondary) }
            else if display.brightness == nil, display.monitor.isEmpty, !display.isVirtual {
                Text("This monitor doesn't let the Mac change its settings.").font(.callout).foregroundStyle(.secondary)
            }
            DisclosureGroup("Picture") { pictureControls.padding(.top, 8) }
            if control.displays.count > 1 || !display.builtIn {
                DisclosureGroup("Arrangement") { arrangement.padding(.top, 8) }
            }
        }
    }

    @ViewBuilder private var light: some View {
        if let b = display.brightness {
            PercentRow("Brightness", Binding(get: { b }, set: { control.setBrightness(display, $0) }), in: 0...1)
        }
        monitorRow("Brightness", PRISM_VCP_BRIGHTNESS)
        monitorRow("Contrast", PRISM_VCP_CONTRAST)
        monitorRow("Volume", PRISM_VCP_VOLUME)
        // Snaps to normal, so it's easy to get back to.
        PercentRow("Light level", Binding(get: { picture.wrappedValue.level }, set: { picture.wrappedValue.level = abs($0 - 1) < 0.02 ? 1 : $0 }),
                   in: DisplayControl.dimmest...(display.potentialEDR > 1 ? DisplayControl.brightest : 1))
        Group {
            if display.potentialEDR > 1 {
                Text("Brighter than normal uses the screen's HDR range and more power. Darker goes below what the brightness keys reach.")
            } else {
                Text("Goes darker than the screen's own brightness.")
            }
        }
        .font(.callout).foregroundStyle(.secondary)
        if let on = display.autoBrightness {
            SwitchRow("Adjust brightness automatically", isOn: Binding(get: { on }, set: { control.setAutoBrightness(display, $0) }))
        }
        if let on = display.hdr {
            SwitchRow("High dynamic range", isOn: Binding(get: { on }, set: { control.setHDR(display, $0) }))
        }
        if display.presets.count > 1 {
            FieldRow("Preset") {
                Picker("Preset", selection: Binding(get: { display.preset }, set: { control.setPreset(display, $0) })) {
                    ForEach(display.presets, id: \.slot) { Text(verbatim: $0.name).tag($0.slot) }
                }
                .fixedSize()
            }
        }
        if let i = display.monitor[UInt8(PRISM_VCP_INPUT)] {
            let now = Int(i.value) & 0xff
            FieldRow("Input") {
                Picker("Input", selection: Binding(get: { now }, set: { control.set(display, UInt8(PRISM_VCP_INPUT), Double($0)) })) {
                    ForEach(Self.inputs, id: \.0) { Text(verbatim: $0.1).tag($0.0) }
                    if !Self.inputs.contains(where: { $0.0 == now }) { Text(verbatim: "\(now)").tag(now) }
                }
                .fixedSize()
            }
        }
    }

    @ViewBuilder private var size: some View {
        let scaled = control.hiddenSize(display) != nil
        if let now = current {
            FieldRow("Resolution") {
                Picker("Resolution", selection: Binding(get: { now }, set: { m in Task { await control.choose(display, mode: m) } })) {
                    ForEach(modes) { Text(verbatim: $0.title + ($0.hiDPI ? " HiDPI" : "")).tag($0) }
                }
                .fixedSize()
            }
            if control.hasSizeSlider(display) {
                let m = draft ?? now
                HStack {
                    Text("Looks like").lineLimit(1).minimumScaleFactor(0.75).frame(width: 140, alignment: .leading)
                    Slider(value: Binding(get: { Double(m.width) }, set: { draft = display.size(at: $0) }), in: 960...Double(display.widest)) { editing in
                        guard !editing, let d = draft else { return }
                        Task {
                            if d != now { await control.choose(display, mode: d) }
                            if draft == d { draft = nil }
                        }
                    }
                    Text(verbatim: m.title).monospacedDigit().frame(width: 100, alignment: .trailing)
                }
                if control.sizeRefused == display.key { Text("This screen didn't take that size.").font(.callout).foregroundStyle(.orange) }
                if scaled {
                    Text("Any size, always sharp HiDPI. Works while Prism runs, and uses more graphics memory.").font(.callout).foregroundStyle(.secondary)
                }
            }
            if !scaled, display.rates.count > 1 {
                FieldRow("Refresh rate") {
                    Picker("Refresh rate", selection: Binding(get: { display.rate }, set: { hz in Task { await control.choose(display, rate: hz) } })) {
                        ForEach(display.rates, id: \.self) { Text(verbatim: $0.formatted(.number.precision(.fractionLength(0...2))) + " Hz").tag($0) }
                    }
                    .fixedSize()
                }
            }
            if let now = display.signal, display.signals.count > 1 {
                FieldRow("Colour signal") {
                    Picker("Colour signal", selection: Binding(get: { now }, set: { s in Task { await control.choose(display, signal: s) } })) {
                        ForEach(display.signals, id: \.self) { Text(verbatim: $0.title).tag($0) }
                    }
                    .fixedSize()
                }
                if control.signalRefused == display.key {
                    Text("macOS kept the colour signal as it was.").font(.callout).foregroundStyle(.orange)
                } else if !now.isFullRGB, display.signals.contains(where: \.isFullRGB) {
                    Text("On most monitors, RGB with full range gives the truest colours.").font(.callout).foregroundStyle(.secondary)
                }
            }
            if display.modes.contains(where: \.hiDPI), display.modes.contains(where: { !$0.hiDPI }) {
                SwitchRow("Show resolutions that aren't HiDPI", isOn: $showAll)
            }
            if !display.builtIn, !display.isVirtual, display.widest > 1000, display.mirrors == nil { realSizes }
        }
    }

    @ViewBuilder private var realSizes: some View {
        SwitchRow("Add every size to macOS", isOn: Binding(get: { display.addsSizes || wantsSizes }, set: { on in
            state.fans.checkAccess()
            wantsSizes = on && state.fans.access != .on
            if !wantsSizes { control.addSizes(display, on) }
        }))
        Text("macOS then has every size in HiDPI itself. That takes less graphics memory and also works without Prism.").font(.callout).foregroundStyle(.secondary)
        if wantsSizes {
            Text("This needs a small system service. macOS asks you to allow it once in System Settings, under Login Items & Extensions.")
                .font(.callout).foregroundStyle(.orange)
            Group {
                if state.fans.access == .needsApproval {
                    Button("Open System Settings") { SMAppService.openSystemSettingsLoginItems() }.buttonStyle(.glassProminent)
                } else {
                    Button("Turn On System Service") { state.fans.enable() }.buttonStyle(.glassProminent)
                }
            }
            // Allowed by now, or back from System Settings: go on with what was asked for.
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in state.fans.checkAccess() }
            .onChange(of: state.fans.access) { _, now in if now == .on { wantsSizes = false; control.addSizes(display, true) } }
        } else if control.sizesRefused {
            Text("The sizes couldn't be changed. This screen stays as it was.").font(.callout).foregroundStyle(.orange)
        } else if display.addsSizes != display.hasSizes {
            Text("To finish, unplug this screen and plug it in again, or restart the Mac.").font(.callout).foregroundStyle(.orange)
        }
    }

    @ViewBuilder private var pictureControls: some View {
        VStack(spacing: 10) {
            PercentRow("Contrast", picture.contrast, in: 0.5...1.5)
            PercentRow("Red", picture.red, in: 0...1)
            PercentRow("Green", picture.green, in: 0...1)
            PercentRow("Blue", picture.blue, in: 0...1)
            SwitchRow("Invert colours", isOn: picture.invert)
            if !picture.wrappedValue.isPlain {
                Button("Reset") { picture.wrappedValue = Picture() }.buttonStyle(.glass).frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    @ViewBuilder private var arrangement: some View {
        VStack(alignment: .leading, spacing: 10) {
            let others = control.displays.filter { $0.id != display.id && $0.mirrors == nil }
            if !others.isEmpty, control.hiddenSize(display) == nil {
                FieldRow("Shows") {
                    Picker("Shows", selection: Binding(get: { display.mirrors }, set: { control.mirror(display, of: $0) })) {
                        Text("Its own desktop").tag(CGDirectDisplayID?.none)
                        ForEach(others) { Text(verbatim: String(format: String(localized: "Same as %@"), $0.name)).tag(CGDirectDisplayID?.some($0.id)) }
                    }
                    .fixedSize()
                }
            }
            if !display.builtIn {
                FieldRow("Rotation") {
                    Picker("Rotation", selection: Binding(get: { display.rotation }, set: { control.rotate(display, to: $0) })) {
                        ForEach([0, 90, 180, 270], id: \.self) { Text(verbatim: "\($0)°").tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
            }
            HStack {
                if !display.isMain, display.mirrors == nil, control.hiddenSize(display) == nil {
                    Button("Make Main Display") { control.makeMain(display) }.buttonStyle(.glass)
                }
                if control.canDisconnect(display) { Button("Disconnect") { control.disconnect(display) }.buttonStyle(.glass) }
            }
        }
    }

    @ViewBuilder private func monitorRow(_ title: LocalizedStringKey, _ code: Int) -> some View {
        if let s = display.monitor[UInt8(code)] {
            PercentRow(title, Binding(get: { s.value / s.max }, set: { control.set(display, UInt8(code), $0 * s.max) }), in: 0...1)
        }
    }
}

private struct VirtualScreensCard: View {
    @Environment(AppState.self) private var state
    @State private var size = 0
    private static let sizes = [(1280, 720), (1920, 1080), (1920, 1200), (2560, 1440), (2560, 1600), (3008, 1692), (1080, 1920)]

    var body: some View {
        @Bindable var state = state
        Card("Virtual Screens") {
            Text("Extra HiDPI screens that exist only while Prism runs: to share in a call, or to use from another computer.").font(.callout).foregroundStyle(.secondary)
            ForEach($state.config.virtualScreens) { $s in
                HStack {
                    Text(verbatim: "\(s.name)  \(s.width) × \(s.height)")
                    Spacer()
                    Button("Delete") { let id = s.id; state.config.virtualScreens.removeAll { $0.id == id } }.buttonStyle(.glass)
                    Toggle("On", isOn: $s.on).toggleStyle(.switch).labelsHidden()
                }
            }
            HStack {
                Picker("Size", selection: $size) {
                    ForEach(Self.sizes.indices, id: \.self) { Text(verbatim: "\(Self.sizes[$0].0) × \(Self.sizes[$0].1)").tag($0) }
                }
                .labelsHidden().fixedSize()
                Button("Add Virtual Screen") { state.displays.addVirtual(width: Self.sizes[size].0, height: Self.sizes[size].1) }.buttonStyle(.glass)
            }
        }
    }
}

private struct PercentRow: View {
    let title: LocalizedStringKey
    @Binding var value: Double
    let range: ClosedRange<Double>
    init(_ title: LocalizedStringKey, _ value: Binding<Double>, in range: ClosedRange<Double>) { self.title = title; _value = value; self.range = range }
    var body: some View {
        HStack {
            Text(title).lineLimit(1).minimumScaleFactor(0.75).frame(width: 140, alignment: .leading)
            Slider(value: $value, in: range)
            Text(verbatim: "\(Int((value * 100).rounded()))%").monospacedDigit().frame(width: 44, alignment: .trailing)
        }
    }
}
