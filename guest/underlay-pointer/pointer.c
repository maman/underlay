#define _GNU_SOURCE
#include <dlfcn.h>
#include <libinput.h>
#include <stdio.h>
#include <string.h>
#include "curve.h"

static _Thread_local int applying;

static int target(struct libinput_device *device)
{
    const char *name = libinput_device_get_name(device);
    return (!strcmp(name, "Underlay Touchpad") || !strcmp(name, "Underlay Trackpad")) &&
           libinput_device_get_id_vendor(device) == 6900 &&
           libinput_device_get_id_product(device) == 320 &&
           (libinput_device_config_accel_get_profiles(device) & LIBINPUT_CONFIG_ACCEL_PROFILE_CUSTOM);
}

static void apply(struct libinput_device *device)
{
    struct libinput_config_accel *config = libinput_config_accel_create(LIBINPUT_CONFIG_ACCEL_PROFILE_CUSTOM);
    if (!config) {
        fprintf(stderr, "underlay-pointer: cannot allocate curve; keeping stock settings\n");
        return;
    }
    enum libinput_config_accel_profile previous = libinput_device_config_accel_get_profile(device);
    double speed = libinput_device_config_accel_get_speed(device);
    /* CUSTOM otherwise uses raw units for scroll and gestures. Preserve the
     * stock touchpad constant filter at Underlay's 100 units/mm (2540 dpi). */
    double fallback[] = {0.0, 0.9 * 0.2968 * 1000.0 / 2540.0};
    enum libinput_config_status status = libinput_config_accel_set_points(
        config, LIBINPUT_ACCEL_TYPE_FALLBACK, 1.0, 2, fallback);
    if (status == LIBINPUT_CONFIG_STATUS_SUCCESS)
        status = libinput_config_accel_set_points(
            config, LIBINPUT_ACCEL_TYPE_MOTION, VOYAGER_CURVE_STEP,
            sizeof(voyager_curve) / sizeof(voyager_curve[0]), voyager_curve);
    /* accel_apply calls set_profile internally, which also reaches this shim. */
    applying = 1;
    if (status == LIBINPUT_CONFIG_STATUS_SUCCESS)
        status = libinput_device_config_accel_apply(device, config);
    if (status != LIBINPUT_CONFIG_STATUS_SUCCESS) {
        libinput_device_config_accel_set_profile(device, previous);
        libinput_device_config_accel_set_speed(device, speed);
    }
    applying = 0;
    libinput_config_accel_destroy(config);
    fprintf(stderr, "underlay-pointer: %s curve status=%d\n",
            libinput_device_get_name(device), status);
}

enum libinput_config_status libinput_device_config_accel_set_profile(
    struct libinput_device *device, enum libinput_config_accel_profile profile)
{
    enum libinput_config_status (*real)(struct libinput_device *, enum libinput_config_accel_profile) =
        dlsym(RTLD_NEXT, "libinput_device_config_accel_set_profile");
    enum libinput_config_status status = real(device, profile);
    if (!applying && status == LIBINPUT_CONFIG_STATUS_SUCCESS && target(device))
        apply(device);
    return status;
}

enum libinput_config_status libinput_device_config_accel_set_speed(struct libinput_device *device, double speed)
{
    enum libinput_config_status (*real)(struct libinput_device *, double) =
        dlsym(RTLD_NEXT, "libinput_device_config_accel_set_speed");
    enum libinput_config_status status = real(device, speed);
    if (!applying && status == LIBINPUT_CONFIG_STATUS_SUCCESS && target(device))
        apply(device);
    return status;
}
