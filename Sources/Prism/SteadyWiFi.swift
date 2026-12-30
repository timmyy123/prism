import Foundation
import OSLog
@preconcurrency import XPC

/// Keeps the Mac's Wi-Fi on its network. For AirDrop, Sidecar and the like, macOS makes the radio leave it almost four
/// times a second to look for nearby devices, which a streamed game shows as lag. The PrismFans root service holds that
/// link (AWDL) off for as long as this connection is open, and turns it back on when Prism goes away.
@MainActor
@Observable
final class SteadyWiFi {
    private(set) var isHeld = false
    private(set) var failed = false

    // Its own connection: the one of the fans closes when no fan is held.
    @ObservationIgnored private var link: xpc_connection_t?
    @ObservationIgnored private var lastDrop = Date.distantPast

    /// Makes Wi-Fi match the setting: at launch, after a change and after sleep.
    func apply() {
        let state = AppState.shared
        guard state.config.steadyWiFi else { close(); failed = false; return }
        state.fans.checkAccess()
        guard state.fans.access == .on else { return close() }
        let c = connection(), m = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_bool(m, "steadyWiFi", true)
        xpc_connection_send_message_with_reply(c, m, .main) { reply in
            MainActor.assumeIsolated {
                let w = AppState.shared.wifi
                guard w.link === c, xpc_get_type(reply) == XPC_TYPE_DICTIONARY else { return } // the event handler deals with it
                w.isHeld = xpc_dictionary_get_bool(reply, "ok")
                w.failed = !w.isHeld
                Logger(subsystem: "app.prism.mac", category: "wifi").debug("kept on the network: \(w.isHeld)")
            }
        }
    }

    /// Closing the connection is enough: the service turns the link back on.
    private func close() {
        if let l = link { link = nil; xpc_connection_cancel(l) }
        isHeld = false
    }

    private func connection() -> xpc_connection_t {
        if let link { return link }
        let c = xpc_connection_create_mach_service("app.prism.mac.fans", .main, UInt64(XPC_CONNECTION_MACH_SERVICE_PRIVILEGED))
        xpc_connection_set_event_handler(c) { event in
            MainActor.assumeIsolated {
                let w = AppState.shared.wifi
                if w.link === c, xpc_get_type(event) != XPC_TYPE_DICTIONARY { w.dropped() }
            }
        }
        xpc_connection_resume(c)
        link = c
        return c
    }

    /// The service went away. Start it again once; if it goes again soon, give up.
    private func dropped() {
        close()
        let again = Date().timeIntervalSince(lastDrop) > 30
        lastDrop = Date()
        if again { apply() } else { failed = true }
    }
}
