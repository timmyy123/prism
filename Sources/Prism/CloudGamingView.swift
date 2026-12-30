import ServiceManagement
import SwiftUI

struct CloudGamingView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        @Bindable var state = state
        ScrollView {
            GlassEffectContainer(spacing: 14) {
                VStack(spacing: 14) {
                    Card("Low-Lag Wi-Fi") {
                        SwitchRow("Keep Wi-Fi on your network", isOn: $state.config.steadyWiFi)
                        Text("To look for nearby devices, a Mac's Wi-Fi leaves your network almost four times a second, for about a tenth of a second each time. In a streamed game you feel that as lag.")
                            .font(.callout).foregroundStyle(.secondary)
                        Text("While this is on, AirDrop, Sidecar, Universal Control and other direct links to nearby devices don't work over Wi-Fi. They come back when you turn it off or quit Prism.")
                            .font(.callout).foregroundStyle(.secondary)
                        if state.config.steadyWiFi {
                            if state.fans.access != .on {
                                Text("This needs a small system service. macOS asks you to allow it once in System Settings, under Login Items & Extensions.")
                                    .font(.callout).foregroundStyle(.orange)
                                if state.fans.access == .needsApproval {
                                    Button("Open System Settings") { SMAppService.openSystemSettingsLoginItems() }.buttonStyle(.glassProminent)
                                } else {
                                    Button("Turn On System Service") { state.fans.enable(); state.wifi.apply() }.buttonStyle(.glassProminent)
                                }
                            } else if state.wifi.failed {
                                Text("The system service didn't answer, so Wi-Fi still leaves your network.").font(.callout).foregroundStyle(.orange)
                            }
                        }
                    }
                    Card("Mouse Wheel") {
                        SwitchRow("Keep wheel turns while the mouse moves", isOn: $state.config.steadyWheel)
                        Text("Xbox Cloud Gaming can lose a wheel turn made while the mouse is moving, in every browser, so your weapon doesn't switch. With this on, the movement right after a turn waits about a hundredth of a second and the game gets both.")
                            .font(.callout).foregroundStyle(.secondary)
                        if state.needsWheelPermission {
                            Text("This works while Prism runs and needs Accessibility access.").font(.callout).foregroundStyle(.orange)
                            Button("Allow Accessibility") { ScrollReverser.requestPermission() }.buttonStyle(.glassProminent)
                        }
                    }
                    Card("Upscaling and Frame Generation") {
                        Text("A Chrome extension for Xbox Cloud Gaming. It shows the game at your screen's full resolution and doubles its frames on screens of 120 Hz or more. It runs in Chrome on its own, even when Prism is closed.")
                            .font(.callout).foregroundStyle(.secondary)
                        let chrome = ChromeExtension.chrome
                        let addOn = ChromeExtension.shared
                        HStack(spacing: 10) {
                            Button("Install Chrome Extension") { addOn.install() }.buttonStyle(.glassProminent).disabled(chrome == nil || addOn.isBusy)
                            if addOn.isBusy { ProgressView().controlSize(.small) }
                        }
                        if chrome == nil {
                            Text("Google Chrome isn't installed on this Mac.").font(.callout).foregroundStyle(.orange)
                        } else if addOn.failed {
                            Text("The extension couldn't be downloaded from GitHub. Check your internet connection and try again.").font(.callout).foregroundStyle(.orange)
                        } else {
                            Text("Prism downloads it from GitHub. Chrome only adds it by hand, in two steps. Its Extensions page opens, and a small window on top shows you what to do.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(20)
            }
        }
        .navigationTitle("Cloud Gaming")
        .toolbar(removing: .title)
        .onAppear { state.fans.checkAccess() }
        // Back from System Settings, where the service may have been allowed.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            state.fans.checkAccess()
            if state.config.steadyWiFi, !state.wifi.isHeld { state.wifi.apply() }
        }
    }
}
