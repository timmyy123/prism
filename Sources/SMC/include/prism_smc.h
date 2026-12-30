#ifndef PRISM_SMC_H
#define PRISM_SMC_H
#include <stdbool.h>
#include <stdint.h>

// The Mac's System Management Controller: fans and temperature sensors. Reading works for any user,
// writing only for root (see Sources/FanHelper).

typedef struct {
    float rpm, min, max;
    bool manual;
} smc_fan;

typedef struct { // degrees Celsius, 0 = this Mac has no such sensor
    float cpu, gpu, ssd, battery;
} smc_temps;

bool smc_open(void);
void smc_close(void);
int smc_fan_count(void);
bool smc_read_fan(int fan, smc_fan *out);
/// Hottest sensor of each kind. The first call lists the Mac's sensors, later ones only read them.
void smc_read_temps(smc_temps *out);

/// Root only. Holds a fan at `rpm` (clamped to the fan's own range). Can take several seconds on Macs where
/// macOS has to give the fans up first. Returns false if the Mac refused.
bool smc_set_fan(int fan, float rpm);
/// Root only. Gives a fan back to macOS.
bool smc_auto_fan(int fan);
/// Root only. Tells macOS no fan is held any more. Call once every fan is automatic.
void smc_release(void);
#endif
