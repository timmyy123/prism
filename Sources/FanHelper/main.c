// Prism's fan helper. Only root can change fan speeds, so launchd starts this small service when Prism holds
// a fan, and it exits as soon as Prism lets go. It does one thing: hold a fan at a speed inside the fan's own
// range, or give it back to macOS.
//
// Every fan goes back to automatic when Prism quits or crashes (its connection closes), when this service is
// stopped, when the Mac goes to sleep, and when macOS reports heavy heat.
#include "prism_smc.h"
#include <IOKit/IOMessage.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <Security/Security.h>
#include <dispatch/dispatch.h>
#include <fcntl.h>
#include <notify.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <xpc/xpc.h>

#define SERVICE "app.prism.mac.fans"
#define HELD_MARK "/var/run/app.prism.mac.fans.held" // exists while a fan is held, so a crash is cleaned up
#define HEAVY_HEAT 2                                 // OSThermalNotification: 0 nominal, 1 moderate, 2 heavy

static float held[10]; // rpm per fan, 0 = automatic
static xpc_connection_t client;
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

static void handle(xpc_connection_t from, xpc_object_t msg) {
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
                client = peer; // it passed the signature check
                handle(peer, event);
            } else if (event == XPC_ERROR_CONNECTION_INVALID && (!client || client == peer)) {
                stop(); // Prism let go, quit or crashed
            }
        });
        xpc_connection_resume(peer);
    });
    xpc_connection_resume(listener);
    dispatch_main();
}
