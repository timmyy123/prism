// Prism's root helper. Only root can change fan speeds, switch a network interface or add screen sizes, so launchd starts this
// small service when Prism needs one of these, and it exits as soon as Prism lets go of them:
//
// - Fans: hold a fan at a speed inside the fan's own range, or give it back to macOS. Every fan goes back to
//   automatic when Prism quits or crashes (its connection closes), when this service is stopped, when the Mac
//   goes to sleep, and when macOS reports heavy heat.
// - Steady Wi-Fi: keep AWDL (the device-to-device link of AirDrop, AirPlay and Sidecar) off. While it is on, the
//   radio leaves the network for about 95 ms, almost four times a second. It comes back when Prism lets go.
// - Screen sizes: write, or take away, the file that gives one model of screen more HiDPI sizes. It stays until taken away.
#include "prism_smc.h"
#include <IOKit/IOMessage.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <Security/Security.h>
#include <arpa/inet.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <net/if.h>
#include <net/route.h>
#include <notify.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>
#include <xpc/xpc.h>

#define SERVICE "app.prism.mac.fans"
#define HELD_MARK "/var/run/app.prism.mac.fans.held" // exists while a fan is held, so a crash is cleaned up
#define AWDL "awdl0"
#define AWDL_MARK "/var/run/app.prism.mac.awdl.off" // the same for AWDL
#define HEAVY_HEAT 2                                 // OSThermalNotification: 0 nominal, 1 moderate, 2 heavy

static float held[10]; // rpm per fan, 0 = automatic
static xpc_connection_t client;      // the connection that holds fans
static xpc_connection_t wifi_client; // the connection that holds AWDL off
static dispatch_queue_t queue;

static bool any_held(void) {
    for (int i = 0; i < 10; i++) if (held[i] > 0) return true;
    return false;
}

static bool release_fan(int fan) {
    bool ok = smc_auto_fan(fan) || smc_auto_fan(fan);
    if (ok) held[fan] = 0;
    if (!any_held()) { smc_release(); unlink(HELD_MARK); }
    return ok;
}

static void release_all(void) {
    for (int i = 0, n = smc_fan_count(); i < n; i++) if (held[i] > 0) release_fan(i);
}

static bool hold_fan(int fan, float rpm) {
    int f = open(HELD_MARK, O_CREAT | O_WRONLY | O_NOFOLLOW, 0600);
    if (f >= 0) close(f);
    held[fan] = rpm;
    if (smc_set_fan(fan, rpm)) return true;
    release_fan(fan);
    return false;
}

/// Turns AWDL on or off. True if it is that way now.
static bool awdl_set(bool on) {
    int s = socket(AF_INET, SOCK_DGRAM, 0);
    if (s < 0) return false;
    struct ifreq r = {0};
    strlcpy(r.ifr_name, AWDL, sizeof r.ifr_name);
    bool ok = ioctl(s, SIOCGIFFLAGS, &r) == 0;
    if (ok && !!(r.ifr_flags & IFF_UP) != on) {
        r.ifr_flags = (short)(on ? r.ifr_flags | IFF_UP : r.ifr_flags & ~IFF_UP);
        ok = ioctl(s, SIOCSIFFLAGS, &r) == 0;
    }
    close(s);
    return ok;
}

/// The kernel announces every interface change on a routing socket, so nothing is polled: AirPlay or AirDrop
/// turning AWDL on wakes this service, which turns it off again.
static dispatch_source_t awdl_watch;

static void awdl_changed(int s) {
    union { struct rt_msghdr rt; struct if_msghdr interface; char bytes[2048]; } m;
    bool on = false;
    while (recv(s, &m, sizeof m, MSG_DONTWAIT) >= (ssize_t)sizeof m.interface) {
        if (m.rt.rtm_type == RTM_IFINFO && m.interface.ifm_index == if_nametoindex(AWDL)) on = m.interface.ifm_flags & IFF_UP;
    }
    if (!on) return;
    // Something that insists gets one answer a tenth of a second, not a race.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), queue, ^{ if (awdl_watch) awdl_set(false); });
}

static void release_awdl(void) {
    if (!awdl_watch) return;
    dispatch_source_cancel(awdl_watch);
    dispatch_release(awdl_watch);
    awdl_watch = NULL;
    if (awdl_set(true)) unlink(AWDL_MARK);
}

static bool hold_awdl(void) {
    if (awdl_watch) return awdl_set(false);
    int s = socket(PF_ROUTE, SOCK_RAW, 0);
    if (s < 0) return false;
    int f = open(AWDL_MARK, O_CREAT | O_WRONLY | O_NOFOLLOW, 0600);
    if (f >= 0) close(f);
    awdl_watch = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)s, 0, queue);
    dispatch_source_set_event_handler(awdl_watch, ^{ awdl_changed(s); });
    dispatch_source_set_cancel_handler(awdl_watch, ^{ close(s); });
    dispatch_resume(awdl_watch);
    if (awdl_set(false)) return true;
    release_awdl();
    return false;
}

#define OVERRIDES "/Library/Displays/Contents/Resources/Overrides"
#define OURS CFSTR("PrismSizes") // only a file with this key is ever replaced or removed

/// A folder that is there, or made now, and that only root can change.
static bool root_dir(const char *path) {
    struct stat s;
    if (mkdir(path, 0755) != 0 && errno != EEXIST) return false;
    return lstat(path, &s) == 0 && S_ISDIR(s.st_mode) && s.st_uid == 0 && !(s.st_mode & (S_IWGRP | S_IWOTH));
}

static bool is_ours(const char *file) {
    bool yes = false;
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)file, (CFIndex)strlen(file), false);
    CFReadStreamRef in = url ? CFReadStreamCreateWithFile(NULL, url) : NULL;
    if (in && CFReadStreamOpen(in)) {
        CFPropertyListRef p = CFPropertyListCreateWithStream(NULL, in, 0, kCFPropertyListImmutable, NULL, NULL);
        yes = p && CFGetTypeID(p) == CFDictionaryGetTypeID() && CFDictionaryGetValue(p, OURS) == kCFBooleanTrue;
        if (p) CFRelease(p);
        CFReadStreamClose(in);
    }
    if (in) CFRelease(in);
    if (url) CFRelease(url);
    return yes;
}

static CFDataRef sizes_file(uint32_t vendor, uint32_t product, const uint32_t *wh, size_t count) {
    CFMutableArrayRef list = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
    for (size_t i = 0; i < count; i++) {
        // Pixels across and down (two per point), and the mark of a HiDPI size. Big-endian.
        uint32_t e[4] = { htonl(wh[i * 2] * 2), htonl(wh[i * 2 + 1] * 2), htonl(1), htonl(0x00200000) };
        CFDataRef d = CFDataCreate(NULL, (const UInt8 *)e, sizeof e);
        CFArrayAppendValue(list, d);
        CFRelease(d);
    }
    CFNumberRef v = CFNumberCreate(NULL, kCFNumberSInt32Type, &vendor), m = CFNumberCreate(NULL, kCFNumberSInt32Type, &product);
    const void *keys[] = { CFSTR("DisplayVendorID"), CFSTR("DisplayProductID"), CFSTR("scale-resolutions"), OURS };
    const void *values[] = { v, m, list, kCFBooleanTrue };
    CFDictionaryRef all = CFDictionaryCreate(NULL, keys, values, 4, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDataRef out = CFPropertyListCreateData(NULL, all, kCFPropertyListXMLFormat_v1_0, 0, NULL);
    CFRelease(all); CFRelease(v); CFRelease(m); CFRelease(list);
    return out;
}

/// The sizes of one model of screen. None = take the file away. The caller names the screen, never a path.
static bool set_sizes(uint64_t vendor, uint64_t product, const uint32_t *wh, size_t count) {
    if (vendor == 0 || vendor > 0xffffffff || product > 0xffffffff || count > 256) return false;
    for (size_t i = 0; i < count * 2; i++) if (wh[i] < 200 || wh[i] > 4096 || wh[i] % 2) return false;
    char dir[256], file[320], fresh[328];
    snprintf(dir, sizeof dir, OVERRIDES "/DisplayVendorID-%x", (unsigned)vendor);
    snprintf(file, sizeof file, "%s/DisplayProductID-%x", dir, (unsigned)product);
    snprintf(fresh, sizeof fresh, "%s.new", file);
    struct stat s;
    bool there = lstat(file, &s) == 0;
    if (there && (!S_ISREG(s.st_mode) || !is_ours(file))) return false;
    if (count == 0) {
        bool gone = !there || unlink(file) == 0;
        rmdir(dir); // stays when something else is in it
        return gone;
    }
    const char *parts[] = { "/Library/Displays", "/Library/Displays/Contents", "/Library/Displays/Contents/Resources", OVERRIDES, dir };
    for (int i = 0; i < 5; i++) if (!root_dir(parts[i])) return false;
    CFDataRef data = sizes_file((uint32_t)vendor, (uint32_t)product, wh, count);
    if (!data) return false;
    unlink(fresh);
    int f = open(fresh, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0644);
    bool ok = f >= 0 && write(f, CFDataGetBytePtr(data), (size_t)CFDataGetLength(data)) == CFDataGetLength(data) && fchmod(f, 0644) == 0;
    if (f >= 0) close(f);
    CFRelease(data);
    ok = ok && rename(fresh, file) == 0;
    if (!ok) unlink(fresh);
    return ok;
}

static void handle(xpc_connection_t from, xpc_object_t msg) {
    size_t bytes = 0;
    const void *wh = xpc_dictionary_get_data(msg, "sizes", &bytes);
    if (xpc_dictionary_get_value(msg, "sizes")) {
        uint32_t list[512];
        bool fits = bytes % 8 == 0 && bytes <= sizeof list;
        if (fits && bytes) memcpy(list, wh, bytes);
        bool done = fits && set_sizes(xpc_dictionary_get_uint64(msg, "vendor"), xpc_dictionary_get_uint64(msg, "product"), list, bytes / 8);
        xpc_object_t answer = xpc_dictionary_create_reply(msg);
        if (!answer) return;
        xpc_dictionary_set_bool(answer, "ok", done);
        xpc_connection_send_message(from, answer);
        xpc_release(answer);
        return;
    }
    if (xpc_dictionary_get_value(msg, "steadyWiFi")) {
        wifi_client = from;
        bool done = true;
        if (xpc_dictionary_get_bool(msg, "steadyWiFi")) done = hold_awdl(); else release_awdl();
        xpc_object_t answer = xpc_dictionary_create_reply(msg);
        if (!answer) return;
        xpc_dictionary_set_bool(answer, "ok", done);
        xpc_connection_send_message(from, answer);
        xpc_release(answer);
        return;
    }
    client = from;
    int64_t fan = xpc_dictionary_get_int64(msg, "fan");
    double rpm = xpc_dictionary_get_double(msg, "rpm");
    bool ok = fan >= 0 && fan < smc_fan_count() && (rpm > 0 ? hold_fan((int)fan, (float)rpm) : release_fan((int)fan));
    xpc_object_t reply = xpc_dictionary_create_reply(msg);
    if (!reply) return;
    xpc_dictionary_set_bool(reply, "ok", ok);
    xpc_connection_send_message(from, reply);
    xpc_release(reply);
}

/// Only the Prism app signed by the same team as this helper may talk to it.
static char *requirement(void) {
    SecCodeRef me = NULL;
    SecStaticCodeRef file = NULL;
    CFDictionaryRef sign = NULL;
    char *out = NULL, team[32];
    if (SecCodeCopySelf(kSecCSDefaultFlags, &me) == errSecSuccess && SecCodeCopyStaticCode(me, kSecCSDefaultFlags, &file) == errSecSuccess
        && SecCodeCopySigningInformation(file, kSecCSSigningInformation, &sign) == errSecSuccess) {
        CFStringRef id = CFDictionaryGetValue(sign, kSecCodeInfoTeamIdentifier);
        if (id && CFStringGetCString(id, team, sizeof team, kCFStringEncodingUTF8))
            asprintf(&out, "identifier \"app.prism.mac\" and anchor apple generic and certificate leaf[subject.OU] = \"%s\"", team);
    }
    if (sign) CFRelease(sign);
    if (file) CFRelease(file);
    if (me) CFRelease(me);
    return out;
}

/// A held fan keeps spinning while the Mac sleeps, lid closed and all: let go first. Prism asks for its speeds
/// again when the Mac is fully awake, so the short wakes in between (mail, updates) stay silent.
static io_connect_t power;
static void power_changed(void *ctx, io_service_t service, natural_t message, void *id) {
    (void)ctx; (void)service;
    if (message == kIOMessageSystemWillSleep) release_all();
    if (message == kIOMessageSystemWillSleep || message == kIOMessageCanSystemSleep) IOAllowPowerChange(power, (long)id);
}

static void stop(void) {
    release_all();
    release_awdl();
    exit(0);
}

int main(void) {
    if (geteuid() != 0 || !smc_open()) return 1;
    char *req = requirement();
    if (!req) return 1; // built without a Developer ID: no way to tell who is calling
    queue = dispatch_queue_create(SERVICE, DISPATCH_QUEUE_SERIAL);

    // A previous run was killed while it held a fan.
    if (access(HELD_MARK, F_OK) == 0) {
        for (int i = 0, n = smc_fan_count(); i < n; i++) smc_auto_fan(i);
        smc_release();
        unlink(HELD_MARK);
    }

    if (access(AWDL_MARK, F_OK) == 0 && awdl_set(true)) unlink(AWDL_MARK);

    signal(SIGTERM, SIG_IGN);
    dispatch_source_t term = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, queue);
    dispatch_source_set_event_handler(term, ^{ stop(); });
    dispatch_resume(term);

    IONotificationPortRef port = NULL;
    io_object_t notifier;
    power = IORegisterForSystemPower(NULL, &port, power_changed, &notifier);
    if (power == MACH_PORT_NULL) return 1; // never hold a fan without knowing when to let go
    IONotificationPortSetDispatchQueue(port, queue);

    int heat;
    notify_register_dispatch("com.apple.system.thermalpressurelevel", &heat, queue, ^(int token) {
        uint64_t level = 0;
        notify_get_state(token, &level);
        if (level < HEAVY_HEAT || !any_held()) return;
        release_all();
        if (client) {
            xpc_object_t m = xpc_dictionary_create(NULL, NULL, 0);
            xpc_dictionary_set_bool(m, "hot", true);
            xpc_connection_send_message(client, m);
            xpc_release(m);
        }
    });

    xpc_connection_t listener = xpc_connection_create_mach_service(SERVICE, queue, XPC_CONNECTION_MACH_SERVICE_LISTENER);
    xpc_connection_set_event_handler(listener, ^(xpc_object_t peer) {
        if (xpc_get_type(peer) != XPC_TYPE_CONNECTION) return;
        if (xpc_connection_set_peer_code_signing_requirement(peer, req) != 0) { xpc_connection_cancel(peer); return; }
        xpc_connection_set_target_queue(peer, queue);
        xpc_retain(peer);
        xpc_connection_set_event_handler(peer, ^(xpc_object_t event) {
            if (xpc_get_type(event) == XPC_TYPE_DICTIONARY) {
                handle(peer, event); // it passed the signature check
            } else if (event == XPC_ERROR_CONNECTION_INVALID) {
                // Prism let go, quit or crashed
                if (client == peer) { release_all(); client = NULL; }
                if (wifi_client == peer) { release_awdl(); wifi_client = NULL; }
                if (!client && !wifi_client) stop();
            }
        });
        xpc_connection_resume(peer);
    });
    xpc_connection_resume(listener);
    dispatch_main();
}
