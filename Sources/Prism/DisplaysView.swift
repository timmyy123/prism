import SwiftUI
import AppKit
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
    @State private var scaleDraft: Double?

    /// Input sources of the DDC standard, and their codes.
    private static let inputs: [(Int, String)] = [(15, "DisplayPort 1"), (16, "DisplayPort 2"), (17, "HDMI 1"), (18, "HDMI 2"), (27, "USB-C"), (3, "DVI 1"), (4, "DVI 2"), (1, "VGA 1")]

    private var control: DisplayControl { state.displays }
    private var picture: Binding<Picture> {
        Binding(get: { state.config.pictures[display.key] ?? Picture() }, set: { control.setPicture(display, $0) })
    }
    private var modes: [DisplayMode] {
        guard !showAll, display.modes.contains(where: \.hiDPI) else { return display.modes }
        return display.modes.filter { $0.hiDPI || $0 == display.mode }
    }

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
        let scaled = control.scaledWidth(display)
        if let m = display.mode, scaled == nil {
            FieldRow("Resolution") {
                Picker("Resolution", selection: Binding(get: { m }, set: { control.choose(display, mode: $0) })) {
                    ForEach(modes) { Text(verbatim: $0.title + ($0.hiDPI ? " HiDPI" : "")).tag($0) }
                }
                .fixedSize()
            }
            if display.rates.count > 1 {
                FieldRow("Refresh rate") {
                    Picker("Refresh rate", selection: Binding(get: { display.rate }, set: { control.choose(display, rate: $0) })) {
                        ForEach(display.rates, id: \.self) { Text(verbatim: $0.formatted(.number.precision(.fractionLength(0...2))) + " Hz").tag($0) }
                    }
                    .fixedSize()
                }
            }
            if display.modes.contains(where: \.hiDPI), display.modes.contains(where: { !$0.hiDPI }) {
                SwitchRow("Show resolutions that aren't HiDPI", isOn: $showAll)
            }
        }
        if !display.isVirtual, display.widest > 1000, display.mirrors == nil {
            SwitchRow("Custom scaling", isOn: Binding(get: { scaled != nil }, set: { control.scale(display, to: $0 ? display.mode?.width : nil) }))
            if let scaled {
                let w = scaleDraft ?? Double(scaled)
                HStack {
                    Text("Looks like").frame(width: 140, alignment: .leading)
                    Slider(value: Binding(get: { w }, set: { scaleDraft = ($0 / 16).rounded() * 16 }), in: 960...Double(display.widest)) { editing in
                        if !editing, let d = scaleDraft { control.scale(display, to: Int(d)); scaleDraft = nil }
                    }
                    Text(verbatim: "\(Int(w)) × \(Int((w * display.aspect / 2).rounded()) * 2)").monospacedDigit().frame(width: 100, alignment: .trailing)
                }
                Text("Any size, always sharp HiDPI. Works while Prism runs, and uses more graphics memory.").font(.callout).foregroundStyle(.secondary)
            }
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
            if !others.isEmpty, control.scaledWidth(display) == nil {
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
                if !display.isMain, display.mirrors == nil, control.scaledWidth(display) == nil {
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
