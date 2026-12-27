#!/usr/bin/env python3
"""Reference model for curve.h: Apple's parametric acceleration as a libinput
table. Checks Voyager's curve, the shim's fallback, against physical gestures
and checks curve.h against this model for every curve shape Apple defines.

Capture: 2026-12-15, Mac16,8, macOS 27.2.1 (26B131).
Source: Apple's IOHIDAcceleration.cpp and IOHIDAccelerationAlgorithm.cpp.
The 400cpi conversion is inferred from HID metadata, checked against captured
finger motion and cursor displacement, not observed inside Apple's driver.
"""

import csv
import json
import math
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile

STEP = 1.0  # input device units/ms, 100 units/mm
COUNT = 64  # libinput's custom-profile limit
INTERVAL = 8.0  # captured sensor interval, ms
RESOLUTION = 400.0  # declared HID pointer counts/inch
RATE = 120.0  # live pointer accelerator report rate
LINEAR = 62915 / 65536
PARABOLIC = 54395 / 65536
CUBIC = 7864 / 65536
TANGENT = 465306 / 65536
ROOT_TANGENT = 18.0


VOYAGER = (LINEAR, PARABOLIC, CUBIC, 0.0, TANGENT, ROOT_TANGENT, RESOLUTION, RATE)


def apple(curve, x):
    """IOHIDParametricAcceleration::multiplier before kCursorScale."""
    linear, parabolic, cubic, quartic, tangent, root = curve[:6]

    def polynomial(v):
        return linear * v + (parabolic * v) ** 2 + (cubic * v) ** 3 + (quartic * v) ** 4

    def slope(v):
        return linear + 2 * v * parabolic**2 + 3 * v**2 * cubic**3 + 4 * v**3 * quartic**4

    t0 = t1 = math.inf
    if tangent:
        m0 = slope(tangent)
        b0 = polynomial(tangent) - m0 * tangent
        t0 = tangent
        if root:
            y1 = m0 * root + b0
            m1 = 2 * y1 * m0
            b1 = y1**2 - m1 * root
            t1 = root
    elif root:
        m1 = slope(root)
        b1 = polynomial(root) ** 2 - m1 * root
        t0 = root
    if x <= t0:
        return polynomial(x)
    if x <= t1 and t0 == tangent:
        return m0 * x + b0
    return math.sqrt(m1 * x + b1)


def output_velocity(speed, interval=INTERVAL, curve=VOYAGER):
    """100-unit/mm input units/ms -> logical pointer points/ms."""
    resolution, rate = curve[6:]
    counts_per_unit = resolution / 25.4 / 100
    counts = speed * interval * counts_per_unit
    period = 1000 / rate
    velocity = max(math.floor(counts) * period / max(interval, period), 1 / 65536)
    x = velocity / (resolution / 67)
    return speed * counts_per_unit * apple(curve, x) * (96 / 67) / velocity


def table_velocity(points, speed):
    i = min(int(speed / STEP), len(points) - 2)
    return points[i] + (points[i + 1] - points[i]) * (speed / STEP - i)


# MacBookPro18,1's slowest and fastest Tracking speeds (a public IORegistry
# dump), and one of each shape: quartic, root only, tangent only, polynomial.
SHAPES = [
    VOYAGER,
    (1.0, 0, 0, 0, 484966 / 65536, 1376256 / 65536, 400, 120),
    (1.0, 123208 / 65536, 23593 / 65536, 0, 7.0, 12.0, 400, 120),
    (0.5, 0.3, 0.1, 0.05, 5.0, 12.0, 600, 90),
    (1.0, 0.4, 0.05, 0, 0, 10.0, 400, 120),
    (0.8, 0.5, 0, 0, 6.0, 0, 400, 120),
    (1.2, 0.2, 0, 0, 0, 0, 400, 125),
]

HARNESS = r"""
#include <stdio.h>
#include "curve.h"
int main(void) {
    struct mac_curve c;
    double p[CURVE_POINTS];
    printf("%.17g %d %.17g\n", CURVE_STEP, CURVE_POINTS, CURVE_INTERVAL);
    curve_points(&voyager, p);
    for (int i = 0; i < CURVE_POINTS; i++) printf("%.17g\n", p[i]);
    while (scanf("%lf %lf %lf %lf %lf %lf %lf %lf", &c.linear, &c.parabolic, &c.cubic, &c.quartic,
                 &c.tangent, &c.root, &c.resolution, &c.rate) == 8) {
        curve_points(&c, p);
        for (int i = 0; i < CURVE_POINTS; i++) printf("%.17g\n", p[i]);
    }
    return 0;
}
"""


def check_c(points):
    """curve.h's built-in curve and table builder against this model."""
    here = Path(__file__).parent
    with tempfile.TemporaryDirectory() as tmp:
        binary = Path(tmp) / "curve"
        subprocess.run(["cc", "-std=gnu11", "-Wall", "-Wextra", "-Werror", "-I", str(here),
                        "-x", "c", "-", "-o", str(binary), "-lm"],
                       input=HARNESS, text=True, check=True)
        given = "\n".join(" ".join(repr(float(v)) for v in shape) for shape in SHAPES)
        out = subprocess.run([str(binary)], input=given, text=True, capture_output=True,
                             check=True).stdout.split()
    assert [float(v) for v in out[:3]] == [STEP, COUNT, INTERVAL], out[:3]
    values = [float(v) for v in out[3:]]
    tables = [points] + [[output_velocity(i * STEP, curve=s) for i in range(COUNT)] for s in SHAPES]
    assert len(values) == COUNT * len(tables)
    for n, table in enumerate(tables):
        got = values[n * COUNT:(n + 1) * COUNT]
        assert all(math.isfinite(v) and v >= 0 for v in got), n
        for a, b in zip(got, table):
            assert math.isclose(a, b, rel_tol=1e-12, abs_tol=1e-15), (n, a, b)
    print(f"curve.h parity: built-in curve and {len(SHAPES)} curve shapes, {len(values)} points")


def lua_module(points):
    values = ",\n    ".join(format(value, ".17g") for value in points)
    return f"""-- Generated by calibrate.py --lua; the C shim's built-in Voyager 8ms table.
-- Math module only, NOT an installable libinput event plugin.
-- Input: 100 device units/mm, milliseconds. Output: logical pointer points.
local points = {{
    {values}
}}
local step = {STEP}
local curve = {{}}

function curve.velocity(speed)
    local i = math.min(math.floor(speed / step), #points - 2)
    return points[i + 1] + (points[i + 2] - points[i + 1]) * (speed / step - i)
end

-- dt must be positive. Caller owns filtering, timing and contact lifecycle.
function curve.motion(dx, dy, dt)
    local speed = math.sqrt(dx * dx + dy * dy) / dt
    if speed == 0 then return 0, 0 end
    local gain = curve.velocity(speed) / speed
    return dx * gain, dy * gain
end

-- Stock libinput constant scaling, not macOS scroll acceleration/momentum.
function curve.fallback(dx, dy)
    local gain = 0.9 * 0.2968 * 1000 / 2540
    return dx * gain, dy * gain
end

return curve
"""


def check_lua(points):
    module = Path(__file__).with_name("curve.lua")
    assert module.read_text() == lua_module(points)
    windows = [json.loads(line) for line in Path(__file__).with_name("voyager-physical.jsonl").read_text().splitlines()[1:]]
    speeds = [0, .001, .5, .999, 1, 1.001, 62.999, 63, 63.001, 160]
    script = ["local curve = assert(loadfile(arg[1]))()",
              'local function emit(x, y) print(string.format("%.17g %.17g", x, y)) end']
    expected = []
    for speed in speeds:
        script.append(f"emit(curve.velocity({speed}), 0)")
        expected.append((table_velocity(points, speed), 0))
    # Both axes/signs, zero motion, irregular intervals, and extrapolation.
    steps = [(8, 0, 0), (.5, -3, 4), (8, 1280, -960)]
    steps += [(dt, dx, dy) for window in windows for dt, dx, dy, _ in window["steps"]]
    for dt, dx, dy in steps:
        script.append(f"emit(curve.motion({dx}, {dy}, {dt}))")
        speed = math.hypot(dx, dy) / dt
        gain = table_velocity(points, speed) / speed if speed else 0
        expected.append((dx * gain, dy * gain))
    script.append("emit(curve.fallback(-3, 7))")
    expected.append((-3 * .9 * .2968 * 1000 / 2540, 7 * .9 * .2968 * 1000 / 2540))
    result = subprocess.run(["lua", "-", str(module)], input="\n".join(script),
                            text=True, capture_output=True, check=True)
    actual = [tuple(map(float, line.split())) for line in result.stdout.splitlines()]
    assert len(actual) == len(expected)
    for got, want in zip(actual, expected):
        assert len(got) == 2
        assert all(math.isclose(a, b, rel_tol=1e-12, abs_tol=1e-12) for a, b in zip(got, want)), (got, want)
    print(f"Lua/C-table parity: {len(actual)} cases including all {len(windows)} physical windows")


def check(points):
    # Independent reference: the Mac capture helper's Swift derivation, saved
    # before this implementation. Include the three captured report intervals.
    rows = list(csv.DictReader(Path(__file__).with_name("voyager-reference.csv").open()))
    errors = []
    for row in rows:
        speed = float(row["input_units_per_ms_100_per_mm"])
        expected = float(row["output_pointer_points_per_ms"])
        interval = float(row["event_interval_ms"])
        assert math.isclose(output_velocity(speed, interval), expected, rel_tol=1e-10)
        if row["series"] == "sensor_8ms_125hz":
            errors.append(abs(table_velocity(points, speed) / expected - 1))
    assert len(rows) == 63 and len(errors) == 21
    assert points[0] == 0 and all(a < b for a, b in zip(points, points[1:]))
    # A uniform public-API table cannot reproduce Apple's per-event count
    # quantization. Bound the approximation, including extrapolation to 1600mm/s.
    assert max(errors) < 0.13, max(errors)
    check_c(points)
    print(f"Derived-model reference: {len(rows)} rows; 8ms table error "
          f"max={max(errors):.2%}, mean={sum(errors) / len(errors):.2%}")
    physical = [json.loads(line) for line in Path(__file__).with_name("voyager-physical.jsonl").read_text().splitlines()]
    metadata, windows = physical[0], physical[1:]
    physical_errors, heldout_errors = [], []
    for window in windows:
        x = y = 0.0
        for dt, dx, dy, overlap in window["steps"]:
            speed = math.hypot(dx, dy) / dt
            if speed:
                gain = table_velocity(points, speed) / speed
                x += dx * gain * overlap
                y += dy * gain * overlap
        mx, my = window["macos"]
        error = math.hypot(x - mx, y - my) / math.hypot(mx, my)
        physical_errors.append(error)
        if window["segment"] in metadata["holdout_segments"]:
            heldout_errors.append(error)
    p90 = sorted(physical_errors)[int(.9 * (len(physical_errors) - 1))]
    heldout_p90 = sorted(heldout_errors)[int(.9 * (len(heldout_errors) - 1))]
    assert len(windows) == 132 and len(heldout_errors) == 43
    assert statistics.median(physical_errors) < .05 and p90 < .16
    assert statistics.median(heldout_errors) < .05 and heldout_p90 < .10
    print(f"Physical reference: {len(windows)} windows, median={statistics.median(physical_errors):.2%}, "
          f"p90={p90:.2%}; held-out median={statistics.median(heldout_errors):.2%}, p90={heldout_p90:.2%}")


if __name__ == "__main__":
    points = [output_velocity(i * STEP) for i in range(COUNT)]
    if sys.argv[1:] == ["--check"]:
        check(points)
    elif sys.argv[1:] == ["--check-lua"]:
        check_lua(points)
    elif sys.argv[1:] == ["--lua"]:
        print(lua_module(points), end="")
    else:
        sys.exit("Usage: calibrate.py --check | --lua | --check-lua")
