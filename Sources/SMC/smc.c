#include "prism_smc.h"
#include <IOKit/IOKitLib.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

enum { CMD_READ = 5, CMD_WRITE = 6, CMD_KEY_AT = 8, CMD_INFO = 9 };

typedef struct { uint32_t size, type; uint8_t attributes; } key_info;
typedef struct {
    uint32_t key;
    uint8_t version[8];
    uint8_t limits[16];
    key_info info;
    uint8_t result, status, command;
    uint32_t index;
    uint8_t bytes[32];
} packet;
_Static_assert(sizeof(packet) == 80, "AppleSMC expects 80 bytes");

static io_connect_t conn;

#define FCC(a, b, c, d) ((uint32_t)(a) << 24 | (uint32_t)(b) << 16 | (uint32_t)(c) << 8 | (uint32_t)(d))
static uint32_t fan_key(int fan, char a, char b) { return FCC('F', '0' + fan, a, b); }

static bool call(packet *in, packet *out) {
    size_t n = sizeof *out;
    memset(out, 0, sizeof *out);
    return IOConnectCallStructMethod(conn, 2, in, sizeof *in, out, &n) == KERN_SUCCESS && out->result == 0;
}

static bool info(uint32_t key, key_info *i) {
    packet in = { .key = key, .command = CMD_INFO }, out;
    if (!call(&in, &out) || out.info.size == 0 || out.info.size > 32) return false;
    *i = out.info;
    return true;
}

static bool read_raw(uint32_t key, const key_info *i, uint8_t *bytes) {
    packet in = { .key = key, .info.size = i->size, .command = CMD_READ }, out;
    if (!call(&in, &out)) return false;
    memcpy(bytes, out.bytes, 32);
    return true;
}

static bool write_raw(uint32_t key, const key_info *i, const void *bytes) {
    packet in = { .key = key, .info = *i, .command = CMD_WRITE }, out;
    memcpy(in.bytes, bytes, i->size);
    return call(&in, &out);
}

static bool decode(const key_info *i, const uint8_t *b, float *v) {
    switch (i->type) {
    case FCC('f', 'l', 't', ' '): memcpy(v, b, 4); return true;
    case FCC('u', 'i', '8', ' '): *v = b[0]; return true;
    case FCC('f', 'p', 'e', '2'): *v = (b[0] << 8 | b[1]) / 4.0f; return true;      // Intel fan speeds
    case FCC('s', 'p', '7', '8'): *v = (int16_t)(b[0] << 8 | b[1]) / 256.0f; return true; // Intel temperatures
    default: return false;
    }
}

static bool read_value(uint32_t key, float *v) {
    key_info i;
    uint8_t b[32];
    return info(key, &i) && read_raw(key, &i, b) && decode(&i, b, v);
}

static bool write_byte(uint32_t key, uint8_t v) {
    key_info i;
    return info(key, &i) && i.size == 1 && write_raw(key, &i, &v);
}

static bool write_rpm(uint32_t key, float rpm) {
    key_info i;
    if (!info(key, &i)) return false;
    if (i.type == FCC('f', 'l', 't', ' ') && i.size == 4) return write_raw(key, &i, &rpm);
    if (i.type == FCC('f', 'p', 'e', '2') && i.size == 2) {
        uint16_t f = (uint16_t)(rpm * 4);
        uint8_t b[2] = { f >> 8, f & 0xff };
        return write_raw(key, &i, b);
    }
    return false;
}

bool smc_open(void) {
    if (conn) return true;
    io_service_t s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!s) return false;
    kern_return_t r = IOServiceOpen(s, mach_task_self(), 0, &conn);
    IOObjectRelease(s);
    if (r != KERN_SUCCESS) conn = 0;
    return conn != 0;
}

void smc_close(void) {
    if (conn) IOServiceClose(conn);
    conn = 0;
}

// MARK: Fans

int smc_fan_count(void) {
    float n;
    return smc_open() && read_value(FCC('F', 'N', 'u', 'm'), &n) && n > 0 && n < 10 ? (int)n : 0;
}

/// The mode key is F0Md, F0md on some newer Macs. Intel Macs without either use a bit per fan in "FS! ".
static uint32_t mode_key(int fan) {
    key_info i;
    if (info(fan_key(fan, 'M', 'd'), &i)) return fan_key(fan, 'M', 'd');
    if (info(fan_key(fan, 'm', 'd'), &i)) return fan_key(fan, 'm', 'd');
    return 0;
}

#define FORCE_BITS FCC('F', 'S', '!', ' ')
static bool set_mode(int fan, bool manual) {
    uint32_t mode = mode_key(fan);
    if (mode) return write_byte(mode, manual ? 1 : 0);
    key_info i;
    uint8_t b[32];
    if (!info(FORCE_BITS, &i) || i.size != 2 || !read_raw(FORCE_BITS, &i, b)) return false;
    uint16_t bits = b[0] << 8 | b[1];
    bits = manual ? bits | 1 << fan : bits & ~(1 << fan);
    uint8_t w[2] = { bits >> 8, bits & 0xff };
    return write_raw(FORCE_BITS, &i, w);
}

static bool is_manual(int fan) {
    float v;
    uint32_t mode = mode_key(fan);
    if (mode) return read_value(mode, &v) && v == 1;
    key_info i;
    uint8_t b[32];
    return info(FORCE_BITS, &i) && i.size == 2 && read_raw(FORCE_BITS, &i, b) && ((b[0] << 8 | b[1]) >> fan & 1);
}

bool smc_read_fan(int fan, smc_fan *out) {
    if (!smc_open()) return false;
    *out = (smc_fan){ 0 };
    if (!read_value(fan_key(fan, 'A', 'c'), &out->rpm)) return false;
    read_value(fan_key(fan, 'M', 'n'), &out->min);
    read_value(fan_key(fan, 'M', 'x'), &out->max);
    out->manual = is_manual(fan);
    return true;
}

// Many Apple silicon Macs refuse manual mode until "Ftst" is set; macOS then lets go within a few seconds.
#define UNLOCK FCC('F', 't', 's', 't')

bool smc_set_fan(int fan, float rpm) {
    smc_fan f;
    if (fan < 0 || fan >= smc_fan_count() || !smc_read_fan(fan, &f) || f.max <= 0 || !(rpm > 0)) return false;
    if (rpm < f.min) rpm = f.min;
    if (rpm > f.max) rpm = f.max;
    if (!f.manual && !set_mode(fan, true)) {
        if (!write_byte(UNLOCK, 1)) return false;
        bool ok = false;
        for (int i = 0; i < 100 && !ok; i++) {
            usleep(100000);
            ok = set_mode(fan, true);
        }
        if (!ok) return false;
    }
    return write_rpm(fan_key(fan, 'T', 'g'), rpm);
}

bool smc_auto_fan(int fan) { return smc_open() && set_mode(fan, false); }

void smc_release(void) {
    key_info i;
    if (smc_open() && info(UNLOCK, &i)) write_byte(UNLOCK, 0);
}

// MARK: Temperatures

enum { CPU, GPU, SSD, BATTERY, KINDS };
typedef struct { uint32_t key; key_info info; int kind; } sensor;
static sensor sensors[128];
static int sensor_count = -1;

static int kind_of(uint32_t key) {
    char a = key >> 16, b = key >> 8, c = key;
    if (key >> 24 != 'T') return -1;
    switch (a) {
    case 'p': case 'e': return CPU; // performance and efficiency cores
    case 'g': case 'G': return GPU;
    case 'f': return b == '0' || b == '4' ? CPU : b == '1' || b == '2' ? GPU : -1; // M3
    case 'C': return (b >= '0' && b <= '9' && (c == 'C' || c == 'c' || c == 'P')) ? CPU : -1; // Intel cores
    case 'H': return b == '0' ? SSD : -1;
    case 'B': return c == 'T' ? BATTERY : -1;
    default: return -1;
    }
}

static void find_sensors(void) {
    sensor_count = 0;
    key_info i;
    uint8_t b[32];
    if (!info(FCC('#', 'K', 'E', 'Y'), &i) || !read_raw(FCC('#', 'K', 'E', 'Y'), &i, b)) return;
    uint32_t n = (uint32_t)b[0] << 24 | b[1] << 16 | b[2] << 8 | b[3];
    for (uint32_t k = 0; k < n && sensor_count < 128; k++) {
        packet in = { .command = CMD_KEY_AT, .index = k }, out;
        if (!call(&in, &out)) continue;
        int kind = kind_of(out.key);
        float v;
        if (kind < 0 || !info(out.key, &i) || !read_raw(out.key, &i, b) || !decode(&i, b, &v)) continue;
        sensors[sensor_count++] = (sensor){ out.key, i, kind };
    }
}

void smc_read_temps(smc_temps *out) {
    *out = (smc_temps){ 0 };
    if (!smc_open()) return;
    if (sensor_count < 0) find_sensors();
    float top[KINDS] = { 0 };
    for (int s = 0; s < sensor_count; s++) {
        uint8_t b[32];
        float v;
        if (!read_raw(sensors[s].key, &sensors[s].info, b) || !decode(&sensors[s].info, b, &v)) continue;
        if (v > 5 && v < 130 && v > top[sensors[s].kind]) top[sensors[s].kind] = v; // unused sensors read 0 or junk
    }
    *out = (smc_temps){ top[CPU], top[GPU], top[SSD], top[BATTERY] };
}
