import SwiftUI
import AppKit
import ServiceManagement
@preconcurrency import XPC
import SMC

/// The Mac's own fans. Reading needs nothing; holding a speed goes through the PrismFans root service, which
/// launchd starts for as long as a fan is held and which gives the fans back to macOS when Prism goes away.
@MainActor
@Observable
final class FanControl {
    enum Access { case off, needsApproval, on }
    enum Problem { case refused, hot, noService }

    struct Fan: Equatable, Identifiable {
        let id: Int
        var min = 0, max = 0
    }

    /// Whole degrees Celsius; 0 = no such sensor.
    struct Temps: Equatable { var cpu = 0, gpu = 0, ssd = 0, battery = 0 }

    /// Fans in this Mac. 0 on a MacBook Air: the page isn't shown.
    let count = Int(smc_fan_count())
    private(set) var fans: [Fan] = []
    /// Current speeds, apart from `fans` so that a new reading only redraws the number.
    private(set) var rpm: [Int] = []
    private(set) var temps = Temps()
    private(set) var access = Access.off
    private(set) var problem: Problem?
    /// Another fan app that is running; both would write the same fans.
    private(set) var rival: NSRunningApplication?

    /// Speeds under the sliders while one is dragged; saved and sent when it's let go.
    private(set) var drafts: [Int: Int] = [:]

    @ObservationIgnored private var link: xpc_connection_t?
    @ObservationIgnored private var lastDrop = Date.distantPast
    @ObservationIgnored private let service = SMAppService.daemon(plistName: "app.prism.mac.fans.plist")

    // MARK: Reading, only while the page is on screen

    func refresh() {
        var now: [Fan] = [], speeds: [Int] = []
        for i in 0..<count {
            var f = smc_fan()
            let ok = smc_read_fan(Int32(i), &f)
            now.append(ok ? Fan(id: i, min: Int(f.min.rounded(.up)), max: Int(f.max.rounded(.down))) : Fan(id: i))
            // To the nearest 10: a fan never holds still to the last digit.
            speeds.append(ok ? Int((f.rpm / 10).rounded()) * 10 : 0)
        }
        var t = smc_temps()
        smc_read_temps(&t)
        let degrees = Temps(cpu: Int(t.cpu.rounded()), gpu: Int(t.gpu.rounded()), ssd: Int(t.ssd.rounded()), battery: Int(t.battery.rounded()))
        // Setting a value redraws whatever shows it, even when it's the same.
        if now != fans { fans = now }
        if speeds != rpm { rpm = speeds }
        if degrees != temps { temps = degrees }
    }

    func checkAccess() {
        access = switch service.status {
        case .enabled: .on
        case .requiresApproval: .needsApproval
        default: .off
        }
        rival = NSWorkspace.shared.runningApplications.first {
            ["com.crystalidea.macsfancontrol", "com.macfanscontrol.app"].contains($0.bundleIdentifier ?? "")
        }
    }

    /// Installs the root service. macOS asks the user to allow it in System Settings.
    func enable() {
        problem = nil
        do { try service.register() } catch {
            checkAccess()
            if access == .off { problem = .noService }
        }
        checkAccess()
        if access == .needsApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    func disable() {
        AppState.shared.config.fanSpeeds = [:]
        service.unregister { _ in Task { @MainActor in AppState.shared.fans.checkAccess() } }
    }

    // MARK: Choosing a speed

    /// The same speed for one fan, or for all of them when they are kept in sync, each within its own range.
    private func spread(_ rpm: Int, from id: Int) -> [Int: Int] {
        var out: [Int: Int] = [:]
        for f in fans where f.max > f.min && (f.id == id || AppState.shared.config.fanSync) { out[f.id] = min(max(rpm, f.min), f.max) }
        return out
    }

    func hold(_ id: Int, at rpm: Int) {
        AppState.shared.config.fanSpeeds.merge(spread(rpm, from: id)) { $1 }
    }

    func release(_ id: Int) {
        if AppState.shared.config.fanSync { AppState.shared.config.fanSpeeds = [:] } else { AppState.shared.config.fanSpeeds[id] = nil }
    }

    func drag(_ id: Int, to rpm: Int) {
        let d = spread(rpm, from: id)
        if d != drafts { drafts = d }
    }

    func drop(_ id: Int) {
        let rpm = drafts[id]
        drafts = [:]
        if let rpm { hold(id, at: rpm) }
    }

    /// Turning it on brings every fan to the first one with a fixed speed. If all are automatic, they stay so.
    func setSync(_ on: Bool) {
        AppState.shared.config.fanSync = on
        if on, let first = AppState.shared.config.fanSpeeds.min(by: { $0.key < $1.key }) { hold(first.key, at: first.value) }
    }

    // MARK: Holding a speed

    /// Makes the fans match the saved speeds: at launch, after a change, and after sleep (the service lets go of them for that).
    func apply(changed: Set<Int>? = nil) {
        let want = AppState.shared.config.fanSpeeds
        guard count > 0 else { return }
        checkAccess()
        guard access == .on else { return }
        if want.isEmpty {
            // Closing the connection is enough: the service restores every fan and exits.
            close()
            return
        }
        for i in changed ?? Set(want.keys) where i < count { send(fan: i, rpm: want[i] ?? 0) }
    }

    private func close() {
        if let l = link { link = nil; xpc_connection_cancel(l) }
    }

    private func connection() -> xpc_connection_t {
        if let link { return link }
        let c = xpc_connection_create_mach_service("app.prism.mac.fans", .main, UInt64(XPC_CONNECTION_MACH_SERVICE_PRIVILEGED))
        xpc_connection_set_event_handler(c) { event in
            MainActor.assumeIsolated {
                let f = AppState.shared.fans
                guard f.link === c else { return }
                if xpc_get_type(event) == XPC_TYPE_DICTIONARY {
                    if xpc_dictionary_get_bool(event, "hot") { f.problem = .hot; AppState.shared.config.fanSpeeds = [:] }
                } else {
                    f.dropped()
                }
            }
        }
        xpc_connection_resume(c)
        link = c
        return c
    }

    /// The service went away while a fan was held. Start it again once; if it goes again soon, give up.
    private func dropped() {
        close()
        guard !AppState.shared.config.fanSpeeds.isEmpty else { return }
        let again = Date().timeIntervalSince(lastDrop) > 30
        lastDrop = Date()
        if again { apply() } else { problem = .noService; AppState.shared.config.fanSpeeds = [:] }
    }

    private func send(fan: Int, rpm: Int) {
        let m = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_int64(m, "fan", Int64(fan))
        xpc_dictionary_set_double(m, "rpm", Double(rpm))
        xpc_connection_send_message_with_reply(connection(), m, .main) { reply in
            MainActor.assumeIsolated {
                guard xpc_get_type(reply) == XPC_TYPE_DICTIONARY else { return } // the event handler deals with it
                if !xpc_dictionary_get_bool(reply, "ok"), rpm > 0 {
                    let f = AppState.shared.fans
                    f.problem = .refused
                    AppState.shared.config.fanSpeeds[fan] = nil
                }
            }
        }
    }

    func clearProblem() { problem = nil }
}

struct FansView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        let fans = state.fans
        ScrollView {
            GlassEffectContainer(spacing: 14) {
                VStack(spacing: 14) {
                    if let r = fans.rival, let name = r.localizedName {
                        Card {
                            Text(verbatim: String(format: String(localized: "%@ is also controlling this Mac's fans. Quit it so the two don't fight."), name))
                                .font(.callout).foregroundStyle(.orange)
                            Button(String(format: String(localized: "Quit %@"), name)) { r.terminate() }
                                .buttonStyle(.glassProminent).tint(.orange)
                        }
                    }
                    if fans.access != .on {
                        Card("Fan control is off") {
                            Text("Changing fan speed needs a small system service. macOS asks you to allow it once in System Settings, under Login Items & Extensions.")
                                .font(.callout).foregroundStyle(.secondary)
                            if fans.access == .needsApproval {
                                Button("Open System Settings") { SMAppService.openSystemSettingsLoginItems() }.buttonStyle(.glassProminent)
                            } else {
                                Button("Turn On Fan Control") { fans.enable() }.buttonStyle(.glassProminent)
                            }
                        }
                    }
                    if let p = fans.problem {
                        Card {
                            switch p {
                            case .refused: Text("The Mac refused the fan speed. The fan is back on automatic.")
                            case .hot: Text("The Mac got very hot, so its fans went back to automatic.")
                            case .noService: Text("The fan service didn't start. The fans are on automatic.")
                            }
                        }
                        .foregroundStyle(.orange)
                    }
                    if fans.fans.count > 1 {
                        Card {
                            SwitchRow("Keep all fans at the same speed", isOn: Binding(get: { state.config.fanSync }, set: { fans.setSync($0) }))
                            Text("Moving one slider moves them all. Each fan stays within its own range.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        .disabled(fans.access != .on)
                    }
                    ForEach(fans.fans) { FanCard(fan: $0, enabled: fans.access == .on) }
                    Card("Temperatures") {
                        TempRow("Processor", \.cpu)
                        TempRow("Graphics", \.gpu)
                        TempRow("Storage", \.ssd)
                        TempRow("Battery", \.battery)
                        Text("The hottest sensor of each kind. Read only while this page is open.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Text("Fans go back to automatic when Prism quits, while the Mac sleeps, and if it gets very hot.")
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if fans.access == .on {
                        Button("Turn Off Fan Control") { fans.disable() }.buttonStyle(.glass)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(20)
            }
        }
        .navigationTitle("Fans")
        .toolbar(removing: .title)
        .task {
            // Lives as long as the page; skips reading while the window can't be seen.
            fans.checkAccess()
            fans.refresh()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if MainWindow.isVisible { fans.refresh() }
            }
        }
        .onDisappear { fans.clearProblem() }
        // Back from System Settings, or the other fan app quit.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in fans.checkAccess() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { _ in fans.checkAccess() }
    }
}

private struct TempRow: View {
    @Environment(AppState.self) private var state
    let title: LocalizedStringKey
    let kind: KeyPath<FanControl.Temps, Int>
    init(_ title: LocalizedStringKey, _ kind: KeyPath<FanControl.Temps, Int>) { self.title = title; self.kind = kind }
    var body: some View {
        let value = state.fans.temps[keyPath: kind]
        if value > 0 {
            HStack {
                Text(title)
                Spacer()
                Text(Measurement(value: Double(value), unit: UnitTemperature.celsius)
                    .formatted(.measurement(width: .abbreviated, numberFormatStyle: .number.precision(.fractionLength(0)))))
                    .monospacedDigit()
                    .frame(width: 80, alignment: .trailing) // a fixed size keeps the rest of the page out of it
            }
        }
    }
}

private struct FanSpeed: View {
    @Environment(AppState.self) private var state
    let id: Int
    var body: some View {
        let all = state.fans.rpm
        Text(verbatim: "\((all.indices.contains(id) ? all[id] : 0).formatted()) RPM").monospacedDigit()
            .frame(width: 110, alignment: .trailing)
    }
}

private struct FanCard: View {
    @Environment(AppState.self) private var state
    let fan: FanControl.Fan
    let enabled: Bool

    var body: some View {
        let fans = state.fans
        let saved = state.config.fanSpeeds[fan.id]
        Card(verbatim: String(format: String(localized: "Fan %d"), fan.id + 1)) {
            HStack {
                Text("Current speed")
                Spacer()
                FanSpeed(id: fan.id)
            }
            if fan.max > fan.min {
                FieldRow("Speed") {
                    Picker("Speed", selection: Binding(
                        get: { saved != nil },
                        set: { if $0 { fans.hold(fan.id, at: fans.rpm.indices.contains(fan.id) ? fans.rpm[fan.id] : 0) } else { fans.release(fan.id) } })) {
                        Text("Automatic").tag(false)
                        Text("Fixed").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
                if let saved {
                    let speed = min(max(fans.drafts[fan.id] ?? saved, fan.min), fan.max)
                    HStack {
                        Slider(value: Binding(get: { Double(speed) }, set: { fans.drag(fan.id, to: Int($0.rounded())) }),
                               in: Double(fan.min)...Double(fan.max)) { editing in
                            if !editing { fans.drop(fan.id) }
                        }
                        Text(verbatim: "\(speed.formatted()) RPM").monospacedDigit().frame(width: 90, alignment: .trailing)
                    }
                }
            }
        }
        .disabled(!enabled)
    }
}
