#define _GNU_SOURCE
#include <dlfcn.h>
#include <libinput.h>
#include <locale.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <sys/inotify.h>
#include <unistd.h>
#include "curve.h"

/* The Mac's curve, written by the agent (`pointer-curve-v1`). */
#define CURVE_DIR "/run/underlay"
#define CURVE_NAME "pointer-curve"

static _Thread_local int applying;
/* KWin may configure devices and dispatch on different threads. */
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
/* Configured trackpads, referenced until libinput removes them. */
static struct libinput_device *devices[8];
static int watch_fd = -1, watching = -1;

static int target(struct libinput_device *device)
{
    const char *name = libinput_device_get_name(device);
    return (!strcmp(name, "Underlay Touchpad") || !strcmp(name, "Underlay Trackpad")) &&
           libinput_device_get_id_vendor(device) == 6900 &&
           libinput_device_get_id_product(device) == 320 &&
           (libinput_device_config_accel_get_profiles(device) & LIBINPUT_CONFIG_ACCEL_PROFILE_CUSTOM);
}

static int read_mac(struct mac_curve *c)
{
    FILE *f = fopen(CURVE_DIR "/" CURVE_NAME, "re");
    if (!f)
        return 0;
    /* KWin runs in the user's locale; the file uses a decimal point. */
    locale_t numeric = newlocale(LC_NUMERIC_MASK, "C", (locale_t)0);
    locale_t previous = numeric ? uselocale(numeric) : (locale_t)0;
    int n = fscanf(f, "%lf %lf %lf %lf %lf %lf %lf %lf", &c->linear, &c->parabolic, &c->cubic,
                   &c->quartic, &c->tangent, &c->root, &c->resolution, &c->rate);
    if (numeric) {
        uselocale(previous);
        freelocale(numeric);
    }
    fclose(f);
    return n == 8;
}

static enum libinput_config_status set_curve(struct libinput_device *device, const struct mac_curve *c)
{
    struct libinput_config_accel *config = libinput_config_accel_create(LIBINPUT_CONFIG_ACCEL_PROFILE_CUSTOM);
    if (!config)
        return LIBINPUT_CONFIG_STATUS_INVALID;
    double points[CURVE_POINTS];
    curve_points(c, points);
    /* CUSTOM otherwise uses raw units for scroll and gestures. Preserve the
     * stock touchpad constant filter at Underlay's 100 units/mm (2540 dpi). */
    double fallback[] = {0.0, 0.9 * 0.2968 * 1000.0 / 2540.0};
    enum libinput_config_status status = libinput_config_accel_set_points(
        config, LIBINPUT_ACCEL_TYPE_FALLBACK, 1.0, 2, fallback);
    if (status == LIBINPUT_CONFIG_STATUS_SUCCESS)
        status = libinput_config_accel_set_points(
            config, LIBINPUT_ACCEL_TYPE_MOTION, CURVE_STEP, CURVE_POINTS, points);
    if (status == LIBINPUT_CONFIG_STATUS_SUCCESS)
        status = libinput_device_config_accel_apply(device, config);
    libinput_config_accel_destroy(config);
    return status;
}

static void remember(struct libinput_device *device)
{
    for (size_t i = 0; i < sizeof(devices) / sizeof(devices[0]); i++)
        if (devices[i] == device)
            return;
    for (size_t i = 0; i < sizeof(devices) / sizeof(devices[0]); i++)
        if (!devices[i]) {
            devices[i] = libinput_device_ref(device);
            return;
        }
}

/* With the lock held. */
static void apply(struct libinput_device *device)
{
    enum libinput_config_accel_profile previous = libinput_device_config_accel_get_profile(device);
    double speed = libinput_device_config_accel_get_speed(device);
    struct mac_curve mac;
    int from_mac = read_mac(&mac);
    /* accel_apply calls set_profile internally, which also reaches this shim. */
    applying = 1;
    enum libinput_config_status status = set_curve(device, from_mac ? &mac : &voyager);
    if (status != LIBINPUT_CONFIG_STATUS_SUCCESS && from_mac) {
        fprintf(stderr, "underlay-pointer: the Mac's curve status=%d; using Voyager's\n", status);
        from_mac = 0;
        status = set_curve(device, &voyager);
    }
    if (status != LIBINPUT_CONFIG_STATUS_SUCCESS) {
        libinput_device_config_accel_set_profile(device, previous);
        libinput_device_config_accel_set_speed(device, speed);
    }
    applying = 0;
    remember(device);
    fprintf(stderr, "underlay-pointer: %s %s curve status=%d\n",
            libinput_device_get_name(device), from_mac ? "Mac" : "Voyager", status);
}

/* Whether the agent replaced the curve since the last call. */
static int curve_changed(void)
{
    if (watch_fd < 0)
        watch_fd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
    if (watch_fd < 0)
        return 0;
    /* The agent may create the directory after KWin starts. */
    if (watching < 0)
        watching = inotify_add_watch(watch_fd, CURVE_DIR, IN_CLOSE_WRITE | IN_MOVED_TO);
    char buffer[4096] __attribute__((aligned(__alignof__(struct inotify_event))));
    int changed = 0;
    ssize_t n;
    while ((n = read(watch_fd, buffer, sizeof(buffer))) > 0)
        for (char *p = buffer; p < buffer + n;) {
            struct inotify_event *event = (struct inotify_event *)p;
            if (event->len && !strcmp(event->name, CURVE_NAME))
                changed = 1;
            p += sizeof(*event) + event->len;
        }
    return changed;
}

int libinput_dispatch(struct libinput *libinput)
{
    int (*real)(struct libinput *) = dlsym(RTLD_NEXT, "libinput_dispatch");
    pthread_mutex_lock(&lock);
    if (curve_changed())
        for (size_t i = 0; i < sizeof(devices) / sizeof(devices[0]); i++)
            if (devices[i])
                apply(devices[i]);
    pthread_mutex_unlock(&lock);
    return real(libinput);
}

struct libinput_event *libinput_get_event(struct libinput *libinput)
{
    struct libinput_event *(*real)(struct libinput *) = dlsym(RTLD_NEXT, "libinput_get_event");
    struct libinput_event *event = real(libinput);
    if (event && libinput_event_get_type(event) == LIBINPUT_EVENT_DEVICE_REMOVED) {
        struct libinput_device *device = libinput_event_get_device(event);
        pthread_mutex_lock(&lock);
        for (size_t i = 0; i < sizeof(devices) / sizeof(devices[0]); i++)
            if (devices[i] == device) {
                libinput_device_unref(device);
                devices[i] = NULL;
            }
        pthread_mutex_unlock(&lock);
    }
    return event;
}

enum libinput_config_status libinput_device_config_accel_set_profile(
    struct libinput_device *device, enum libinput_config_accel_profile profile)
{
    enum libinput_config_status (*real)(struct libinput_device *, enum libinput_config_accel_profile) =
        dlsym(RTLD_NEXT, "libinput_device_config_accel_set_profile");
    enum libinput_config_status status = real(device, profile);
    if (!applying && status == LIBINPUT_CONFIG_STATUS_SUCCESS && target(device)) {
        pthread_mutex_lock(&lock);
        apply(device);
        pthread_mutex_unlock(&lock);
    }
    return status;
}

enum libinput_config_status libinput_device_config_accel_set_speed(struct libinput_device *device, double speed)
{
    enum libinput_config_status (*real)(struct libinput_device *, double) =
        dlsym(RTLD_NEXT, "libinput_device_config_accel_set_speed");
    enum libinput_config_status status = real(device, speed);
    if (!applying && status == LIBINPUT_CONFIG_STATUS_SUCCESS && target(device)) {
        pthread_mutex_lock(&lock);
        apply(device);
        pthread_mutex_unlock(&lock);
    }
    return status;
}
