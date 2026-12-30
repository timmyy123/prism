#ifndef PRISM_DDC_H
#define PRISM_DDC_H
#include <CoreGraphics/CoreGraphics.h>
#include <stdbool.h>
#include <stdint.h>

// Monitor controls macOS has no public API for. The private functions are looked up when first used, so a
// macOS without them only loses the control.

/// Brightness macOS itself can set (built-in and Apple displays), 0...1.
bool prism_brightness_get(CGDirectDisplayID display, float *value);
bool prism_brightness_set(CGDirectDisplayID display, float value);

// DDC/CI: the monitor's own settings, over its cable. Apple silicon only. Every call blocks for tens of
// milliseconds: never on the main thread.
enum { PRISM_VCP_BRIGHTNESS = 0x10, PRISM_VCP_CONTRAST = 0x12, PRISM_VCP_INPUT = 0x60, PRISM_VCP_VOLUME = 0x62 };
typedef struct prism_ddc prism_ddc;
prism_ddc *prism_ddc_open(CGDirectDisplayID display);
void prism_ddc_close(prism_ddc *d);
/// False if the monitor doesn't have this setting or didn't answer.
bool prism_ddc_read(prism_ddc *d, uint8_t code, uint16_t *current, uint16_t *max);
bool prism_ddc_write(prism_ddc *d, uint8_t code, uint16_t value);
#endif
