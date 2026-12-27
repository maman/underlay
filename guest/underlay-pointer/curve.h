/* Apple's parametric pointer acceleration as a libinput custom table.
 * IOHIDAcceleration.cpp and IOHIDAccelerationAlgorithm.cpp (IOHIDFamily),
 * modeled for Underlay Trackpad's 100 units/mm and the Mac's 8ms frames.
 * calibrate.py is the reference model and checks this file against it. */
#include <math.h>

struct mac_curve {
    /* HIDAccelCurves for one Tracking speed, already interpolated. */
    double linear, parabolic, cubic, quartic, tangent, root;
    /* HIDPointerResolution (counts/inch) and HIDPointerReportRate (Hz). */
    double resolution, rate;
};

/* Voyager (Mac16,8) at Tracking speed 0.6875, for a guest with no curve
 * from the Mac. */
static const struct mac_curve voyager = {
    62915 / 65536.0, 54395 / 65536.0, 7864 / 65536.0, 0, 465306 / 65536.0, 18, 400, 120,
};

#define CURVE_STEP 1.0     /* input device units/ms, 100 units/mm */
#define CURVE_POINTS 64    /* libinput's custom-profile limit */
#define CURVE_INTERVAL 8.0 /* the Mac's multitouch frame interval, ms */

static double curve_polynomial(const struct mac_curve *c, double x)
{
    return c->linear * x + pow(c->parabolic * x, 2) + pow(c->cubic * x, 3) + pow(c->quartic * x, 4);
}

static double curve_slope(const struct mac_curve *c, double x)
{
    return c->linear + 2 * x * pow(c->parabolic, 2) + 3 * x * x * pow(c->cubic, 3) +
           4 * pow(x, 3) * pow(c->quartic, 4);
}

/* IOHIDParametricAcceleration::multiplier, before kCursorScale. */
static double curve_apple(const struct mac_curve *c, double x)
{
    double t0 = HUGE_VAL, t1 = HUGE_VAL, m0 = 0, b0 = 0, m1 = 0, b1 = 0;
    if (c->tangent != 0) {
        m0 = curve_slope(c, c->tangent);
        b0 = curve_polynomial(c, c->tangent) - m0 * c->tangent;
        t0 = c->tangent;
        if (c->root != 0) {
            double y1 = m0 * c->root + b0;
            m1 = 2 * y1 * m0;
            b1 = y1 * y1 - m1 * c->root;
            t1 = c->root;
        }
    } else if (c->root != 0) {
        double y0 = curve_polynomial(c, c->root);
        m1 = curve_slope(c, c->root);
        b1 = y0 * y0 - m1 * c->root;
        t0 = c->root;
    }
    if (x <= t0)
        return curve_polynomial(c, x);
    if (x <= t1 && t0 == c->tangent)
        return m0 * x + b0;
    return sqrt(m1 * x + b1);
}

/* Device units/ms in, logical pointer points/ms out: one CURVE_INTERVAL
 * event through IOHIDPointerAccelerator, with its whole-count velocity. */
static double curve_velocity(const struct mac_curve *c, double speed)
{
    double counts_per_unit = c->resolution / 25.4 / 100;
    double counts = speed * CURVE_INTERVAL * counts_per_unit;
    double period = 1000 / c->rate;
    double velocity = fmax(floor(counts) * period / fmax(CURVE_INTERVAL, period), 1 / 65536.0);
    double x = velocity / (c->resolution / 67);
    return speed * counts_per_unit * curve_apple(c, x) * (96 / 67.0) / velocity;
}

static void curve_points(const struct mac_curve *c, double points[CURVE_POINTS])
{
    for (int i = 0; i < CURVE_POINTS; i++)
        points[i] = curve_velocity(c, i * CURVE_STEP);
}
