import Foundation
import CoreGraphics
import IOKit
@preconcurrency import XPC

/// Every size in HiDPI as a size macOS itself has for a screen. macOS reads extra sizes for a model of screen from a file
/// when that screen connects. Only root can write there, so the PrismFans service does it, and only when the user asks.
@MainActor
enum ScreenSizes {
    /// The widest picture this Mac can draw for one screen, in pixels. 0 = it doesn't say (Intel).
    static let widestPicture: Int = {
        var it: io_iterator_t = 0, most = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebuffer"), &it) == KERN_SUCCESS else { return 0 }
        defer { IOObjectRelease(it) }
        while case let s = IOIteratorNext(it), s != 0 {
            let w = IORegistryEntryCreateCFProperty(s, "MaxVideoSrcDownscalingWidth" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int
            most = max(most, w ?? 0)
            IOObjectRelease(s)
        }
        return most
    }()

    /// Widths offered in the list. The slider has everything in between.
    static let common = [3840, 3200, 3008, 2880, 2560, 2304, 2048, 1920, 1760, 1600, 1440, 1280, 1024, 960]
    static let step = 32

    static func isOn(_ id: CGDirectDisplayID) -> Bool {
        let path = String(format: "/Library/Displays/Contents/Resources/Overrides/DisplayVendorID-%x/DisplayProductID-%x", CGDisplayVendorNumber(id), CGDisplayModelNumber(id))
        return NSDictionary(contentsOfFile: path)?["PrismSizes"] as? Bool == true
    }

    /// Writes the sizes, or takes them away when there are none. macOS uses the change the next time the screen connects.
    static func set(_ id: CGDirectDisplayID, _ sizes: [DisplayMode], done: @escaping @MainActor (Bool) -> Void) {
        let c = xpc_connection_create_mach_service("app.prism.mac.fans", .main, UInt64(XPC_CONNECTION_MACH_SERVICE_PRIVILEGED))
        xpc_connection_set_event_handler(c) { _ in } // a lost connection also ends the reply below
        xpc_connection_resume(c)
        let m = xpc_dictionary_create(nil, nil, 0)
        let flat = sizes.flatMap { [UInt32($0.width), UInt32($0.height)] }
        flat.withUnsafeBytes { xpc_dictionary_set_data(m, "sizes", $0.baseAddress ?? UnsafeRawPointer(bitPattern: 1)!, $0.count) }
        xpc_dictionary_set_uint64(m, "vendor", UInt64(CGDisplayVendorNumber(id)))
        xpc_dictionary_set_uint64(m, "product", UInt64(CGDisplayModelNumber(id)))
        xpc_connection_send_message_with_reply(c, m, .main) { reply in
            let ok = xpc_get_type(reply) == XPC_TYPE_DICTIONARY && xpc_dictionary_get_bool(reply, "ok")
            xpc_connection_cancel(c)
            MainActor.assumeIsolated { done(ok) }
        }
    }
}
