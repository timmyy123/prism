// How to reach a monitor's DDC channel on Apple silicon was learnt from m1ddc
// (https://github.com/waydabber/m1ddc, MIT) and MonitorControl (https://github.com/MonitorControl/MonitorControl, MIT).
#include "prism_ddc.h"
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void *sym(const char *framework, const char *name) {
    void *h = dlopen(framework, RTLD_LAZY);
    return h ? dlsym(h, name) : NULL;
}

// MARK: Built-in and Apple displays

#define DISPLAY_SERVICES "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"

bool prism_brightness_get(CGDirectDisplayID display, float *value) {
    static bool (*can)(CGDirectDisplayID);
    static int (*get)(CGDirectDisplayID, float *);
    if (!can) can = sym(DISPLAY_SERVICES, "DisplayServicesCanChangeBrightness");
    if (!get) get = sym(DISPLAY_SERVICES, "DisplayServicesGetBrightness");
    return can && get && can(display) && get(display, value) == 0;
}

bool prism_brightness_set(CGDirectDisplayID display, float value) {
    static int (*set)(CGDirectDisplayID, float);
    if (!set) set = sym(DISPLAY_SERVICES, "DisplayServicesSetBrightness");
    return set && set(display, value) == 0;
}

// MARK: DDC/CI

struct prism_ddc {
    CFTypeRef service;
    uint32_t chip;
};

#if defined(__arm64__)

#define IOKIT_PATH "/System/Library/Frameworks/IOKit.framework/IOKit"
#define CORE_DISPLAY "/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay"
#define HOST 0x51 // the sub-address DDC/CI messages are sent to and read from

static CFTypeRef (*av_create)(CFAllocatorRef, io_service_t);
static IOReturn (*av_read)(CFTypeRef, uint32_t, uint32_t, void *, uint32_t);
static IOReturn (*av_write)(CFTypeRef, uint32_t, uint32_t, void *, uint32_t);
static CFDictionaryRef (*display_info)(CGDirectDisplayID);

static bool load(void) {
    if (!av_create) av_create = sym(IOKIT_PATH, "IOAVServiceCreateWithService");
    if (!av_read) av_read = sym(IOKIT_PATH, "IOAVServiceReadI2C");
    if (!av_write) av_write = sym(IOKIT_PATH, "IOAVServiceWriteI2C");
    if (!display_info) display_info = sym(CORE_DISPLAY, "CoreDisplay_DisplayCreateInfoDictionary");
    return av_create && av_read && av_write && display_info;
}

static bool property_is(io_service_t s, CFStringRef key, CFStringRef want) {
    CFTypeRef v = IORegistryEntryCreateCFProperty(s, key, kCFAllocatorDefault, 0);
    bool same = v && CFEqual(v, want);
    if (v) CFRelease(v);
    return same;
}

/// The registry entry of the framebuffer that drives this display.
static uint64_t framebuffer_of(CGDirectDisplayID display) {
    uint64_t entry = 0;
    CFDictionaryRef i = display_info(display);
    if (!i) return 0;
    CFStringRef path = CFDictionaryGetValue(i, CFSTR("IODisplayLocation"));
    if (path && CFGetTypeID(path) == CFStringGetTypeID()) {
        io_registry_entry_t e = IORegistryEntryCopyFromPath(kIOMainPortDefault, path);
        if (e) { IORegistryEntryGetRegistryEntryID(e, &entry); IOObjectRelease(e); }
    }
    CFRelease(i);
    return entry;
}

prism_ddc *prism_ddc_open(CGDirectDisplayID display) {
    if (CGDisplayIsBuiltin(display) || !load()) return NULL;
    uint64_t want = framebuffer_of(display);
    io_iterator_t all;
    if (!want || IORegistryEntryCreateIterator(IORegistryGetRootEntry(kIOMainPortDefault), kIOServicePlane, kIORegistryIterateRecursively, &all) != KERN_SUCCESS) return NULL;
    // The registry lists each framebuffer before the video service that belongs to it.
    prism_ddc *found = NULL;
    bool ours = false;
    io_service_t s;
    while (!found && (s = IOIteratorNext(all))) {
        if (IOObjectConformsTo(s, "IOMobileFramebuffer")) {
            uint64_t id = 0;
            ours = IORegistryEntryGetRegistryEntryID(s, &id) == KERN_SUCCESS && id == want;
        } else if (ours && IOObjectConformsTo(s, "DCPAVServiceProxy") && property_is(s, CFSTR("Location"), CFSTR("External"))) {
            CFTypeRef av = av_create(kCFAllocatorDefault, s);
            if (av) {
                found = calloc(1, sizeof *found);
                found->service = av;
                found->chip = 0x37;
                // The built-in HDMI port of some Macs goes through a converter chip with its own address.
                io_registry_entry_t parent;
                if (IORegistryEntryGetParentEntry(s, kIOServicePlane, &parent) == KERN_SUCCESS) {
                    if (property_is(parent, CFSTR("EPICProviderClass"), CFSTR("AppleDCPMCDP29XX"))) found->chip = 0xB7;
                    IOObjectRelease(parent);
                }
            }
        }
        IOObjectRelease(s);
    }
    IOObjectRelease(all);
    return found;
}

/// Sends a message with its checksum. Twice: monitors drop some.
static bool transmit(prism_ddc *d, uint8_t *m, int n) {
    m[n] = 0x6E ^ HOST;
    for (int i = 0; i < n; i++) m[n] ^= m[i];
    bool ok = false;
    for (int i = 0; i < 2; i++) {
        usleep(10000);
        ok = av_write(d->service, d->chip, HOST, m, n + 1) == kIOReturnSuccess || ok;
    }
    return ok;
}

bool prism_ddc_write(prism_ddc *d, uint8_t code, uint16_t value) {
    uint8_t m[6] = { 0x84, 0x03, code, value >> 8, value & 0xff };
    return d && transmit(d, m, 5);
}

bool prism_ddc_read(prism_ddc *d, uint8_t code, uint16_t *current, uint16_t *max) {
    for (int attempt = 0; d && attempt < 4; attempt++) {
        uint8_t m[4] = { 0x82, 0x01, code }, r[12] = { 0 };
        if (!transmit(d, m, 3)) return false;
        usleep(50000);
        if (av_read(d->service, d->chip, HOST, r, sizeof r) != kIOReturnSuccess) continue;
        // 6E 88 02 result code type max(2) current(2) checksum. Some LG monitors send 51 instead of 88.
        uint8_t sum = 0x50 ^ 0x6E ^ 0x88;
        for (int i = 2; i < 10; i++) sum ^= r[i];
        if (r[0] != 0x6E || (r[1] != 0x88 && r[1] != HOST) || r[2] != 0x02 || r[4] != code || sum != r[10]) continue;
        if (r[3] != 0) return false; // the monitor doesn't have this setting
        *max = r[6] << 8 | r[7];
        *current = r[8] << 8 | r[9];
        return true;
    }
    return false;
}

void prism_ddc_close(prism_ddc *d) {
    if (!d) return;
    CFRelease(d->service);
    free(d);
}

#else

prism_ddc *prism_ddc_open(CGDirectDisplayID display) { return NULL; }
void prism_ddc_close(prism_ddc *d) {}
bool prism_ddc_read(prism_ddc *d, uint8_t code, uint16_t *current, uint16_t *max) { return false; }
bool prism_ddc_write(prism_ddc *d, uint8_t code, uint16_t value) { return false; }

#endif
