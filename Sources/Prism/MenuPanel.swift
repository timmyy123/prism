import SwiftUI

struct BatteryBadge: View {
    let status: DeviceStatus?
    var body: some View {
        if let s = status, s.battery >= 0 {
            Text(verbatim: s.charging ? String(format: String(localized: "%d%% charging"), s.battery) : "\(s.battery)%").monospacedDigit()
            .foregroundStyle(s.battery < 20 && !s.charging ? .red : .secondary)
            .font(.caption)
        }
    }
}

/// Shown while another app holds the devices exclusively and overrides Prism's lighting.
struct ConflictBanner: View {
    @Environment(AppState.self) private var state
    let name: String
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: String(format: String(localized: "%@ is controlling your Razer devices and overrides Prism's lighting."), name))
                .font(.callout)
                .foregroundStyle(.orange)
            Button(String(format: String(localized: "Quit %@"), name)) { state.quitConflictingApp() }
                .buttonStyle(.glassProminent)
                .tint(.orange)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular.tint(.orange.opacity(0.15)), in: .rect(cornerRadius: 14))
    }
}

/// Label on the left, switch pinned to the trailing edge, so stacked switches line up.
struct SwitchRow: View {
    let title: LocalizedStringKey
    @Binding var isOn: Bool
    init(_ title: LocalizedStringKey, isOn: Binding<Bool>) { self.title = title; _isOn = isOn }
    var body: some View {
        HStack {
            Text(title)
            Spacer(minLength: 12)
            Toggle(title, isOn: $isOn).toggleStyle(.switch).labelsHidden()
        }
    }
}

/// Prism in the menu bar. A native menu, so that its rows can hold switches, which SwiftUI's own menu shows as checkmarks.
@MainActor
final class MenuBarItem: NSObject {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

    override init() {
        super.init()
        item.button?.image = PrismMark.menuBar
        item.button?.setAccessibilityTitle("Prism")
        let menu = NSMenu()
        menu.addItem(row(MenuSwitch("Low-Lag Wi-Fi", \.steadyWiFi) {
            // Without the system service it can't work yet: Cloud Gaming says how to allow it.
            guard AppState.shared.fans.access != .on else { return }
            AppState.shared.studioRoute = .cloud
            MainWindow.show()
        }))
        menu.addItem(row(MenuSwitch("Red Button Quits Apps", \.redButtonQuits) {
            if AppState.shared.needsRedButtonPermission { SettingsWindow.show() }
        }))
        menu.addItem(.separator())
        menu.addItem(action(String(localized: "Open Prism"), #selector(open)))
        menu.addItem(.separator())
        menu.addItem(action(String(localized: "Quit"), #selector(quit)))
        item.menu = menu
    }

    private func row(_ view: MenuSwitch) -> NSMenuItem {
        let host = NSHostingView(rootView: view)
        host.frame.size = host.fittingSize
        host.autoresizingMask = .width
        let row = NSMenuItem()
        row.view = host
        return row
    }

    private func action(_ title: String, _ selector: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        i.target = self
        return i
    }

    @objc private func open() { MainWindow.show() }
    @objc private func quit() { NSApp.terminate(nil) }
}

struct MenuSwitch: View {
    let title: LocalizedStringKey
    let setting: WritableKeyPath<AppConfig, Bool>
    let turnedOn: () -> Void
    init(_ title: LocalizedStringKey, _ setting: WritableKeyPath<AppConfig, Bool>, turnedOn: @escaping () -> Void) {
        self.title = title; self.setting = setting; self.turnedOn = turnedOn
    }

    var body: some View {
        Toggle(title, isOn: Binding(get: { AppState.shared.config[keyPath: setting] }, set: { on in
            AppState.shared.config[keyPath: setting] = on
            if on { turnedOn() }
        }))
        .toggleStyle(MenuSwitchStyle())
    }
}

/// macOS draws a switch that is on in grey outside the key window, and a menu never is one. This one keeps its colour.
private struct MenuSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack {
                configuration.label
                Spacer(minLength: 24)
                Capsule()
                    .fill(configuration.isOn ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary))
                    .frame(width: 44, height: 20)
                    .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                        Capsule().fill(.white).frame(width: 26, height: 16).padding(2)
                    }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}
