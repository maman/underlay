# Underlay pointer for KWin

`underlay-pointer` loads the Mac trackpad's own acceleration curve, as a
libinput custom curve, into stock KWin without rebuilding it or modifying its executable. Installing the
package does not enable it. It is currently **KWin-only on Plasma Wayland**
and applies only to Underlay's virtual trackpad ("Underlay Trackpad"), not
its mouse or absolute pointer. Other compositors and X11 sessions are not supported.

The app reads the Mac's built-in trackpad curves (`HIDAccelCurves`, its
pointer resolution and report rate) from the I/O Registry and the live
Tracking speed from the HID event system, interpolates between speed notches
as macOS does, and sends the result as `pointer-curve-v1` when the guest's
agent connects. macOS announces no Tracking speed change, so the app reads the
curve again when Underlay becomes active and 10 seconds later (the registry
follows the slider after several seconds), and sends it only if it changed. The agent writes the curve to
`/run/underlay/pointer-curve`; the shim samples Apple's parametric formula
(`curve.h`) into 64 libinput points and applies it at the next input event
after the file changes, so a curve that arrives after KWin started applies
without logging out. Without that file, or with one libinput rejects,
the shim uses its built-in curve: Voyager's (Mac16,8) at the default speed,
0.6875, checked against physical one-finger gestures. It does not reproduce native momentum
scrolling. Save your work before logging out to apply a configuration change.

## Enable for one user

The Fedora guest build compiles the shim against Fedora's libinput and
installs it through the guest kit (`guest/build.sh fedora`). Update
Underlay to a build carrying the kit, then run these as the desktop user,
without sudo:

```sh
underlay-pointer enable
underlay-pointer status
```

Log out of Plasma and back in. This requires Plasma Wayland's systemd-managed
session (`plasma-kwin_wayland.service`). It does not change manual launches
of KWin.

The command installs only
`$XDG_CONFIG_HOME/systemd/user/plasma-kwin_wayland.service.d/90-underlay-pointer.conf`
(`~/.config` when `XDG_CONFIG_HOME` is unset). It does not restart the desktop.
Status reports the next login's configuration, not whether the current
compositor has loaded the shim. Check the current session with:

```sh
journalctl --user -b -u plasma-kwin_wayland.service
```

Look for `underlay-pointer` and `curve status=0`. The launcher
message alone does not prove a matching touchpad was configured.

## Upgrade from the experiment

The package replaces `underlay-pointer-experiment`. After installing it, run
`underlay-pointer enable` as each user who enabled the experiment. It writes
the new drop-in before removing the unchanged legacy drop-in.
Customized drop-ins are preserved and require manual review. Package upgrades
do not edit users' home directories or restart KWin; until you migrate, the
old PATH points to the removed experiment and the next login uses stock KWin.
The currently running compositor keeps its loaded shim until logout.

## Roll back without changing packages

```sh
underlay-pointer disable
```

Log out and back in. If the graphical login fails, switch to another Linux
console, sign in as the same user, run that command, then reboot. A failed
user-service-manager reload does not undo the saved rollback; reboot applies
it. No KWin reinstall or capability repair is needed.

The command leaves all other service drop-ins and Plasma input settings
alone. It also removes an unchanged legacy experiment drop-in. If someone
edited either drop-in, the command refuses to
overwrite or delete it and prints its path. To recover even if the package
was removed, delete only that named drop-in manually, then reboot:

```sh
rm -f -- "${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/plasma-kwin_wayland.service.d/90-underlay-pointer.conf"
```

Disable before removing the package. Removing it without disabling leaves
an unused PATH entry in the user's drop-in; the normal executable is then
found later on PATH.

If migration has not completed, the legacy filename is
`90-underlay-pointer-experiment.conf`; remove that file too only if you intend
to discard its settings.

## Known costs and limits

- KWin's file-granted `CAP_SYS_NICE` is not acquired by this launch. Scheduling
  and latency need testing on a real guest.
- Plasma still displays the profile it requested, even when the shim substitutes
  custom acceleration. Its speed slider does not change the curve; the Mac's
Tracking speed does.
- Scroll and gesture deltas use libinput's stock touchpad constant scale for
  Underlay's 100 units/mm device. Leaving the custom fallback at its default
  would instead expose raw device units. This preserves the stock scaling
  formula; it does not implement macOS scroll acceleration or momentum.
- The launcher depends on KDE's wrapper finding `kwin_wayland` on PATH and on
  `KWIN_FORCE_OWN_QPA`. These are compatibility assumptions to recheck after
  Plasma upgrades, not a supported KDE extension API.

The service retains KDE's stock wrapper and its socket/restart handling. A
private PATH entry selects the launcher, which invokes glibc's ELF loader
with `--preload` for this executable only. It removes that PATH entry before
starting KWin and does not export `LD_PRELOAD` to applications. The shim uses
libinput's public API and reapplies the curve after KWin changes speed or
profile, and when `/run/underlay/pointer-curve` changes (inotify, checked on
each `libinput_dispatch`). A re-entry guard prevents libinput's own profile call from recursively
applying the curve.

## Build and check

Run `guest/build.sh fedora` in the Fedora 45 arm64 build container to build
the shim with the custom Mesa overlay as the `underlay-graphics` RPM; the
normal `guest/build.sh packages` step then packs it into the kit.
Installation is inactive by default. The
build's `calibrate.py --check` compiles `curve.h` and compares its tables
with the Python reference model for the built-in curve and every curve shape
Apple's algorithm defines, then compares the formula against 63 independent
Swift reference samples and the built-in table against 132 physical-motion
windows. The command regression check requires
the package and Plasma installed:

```sh
bash guest/underlay-pointer/test-control.sh
```

It uses a temporary user configuration directory and never restarts Plasma.
The initial injection investigation used stock KWin 6.3.6 and libinput 1.28.1
on x86-64 with a synthetic multitouch device. The calibrated shim was also
confirmed loaded and applied in a live KWin 6.8.4 ARM session; the user reported
good pointer and scrolling feel. Scheduling under load remains unmeasured,
and the session logs the expected failure to acquire real-time priority.

## Capture and approximation

Voyager's Mac16,8 was captured on 2026-12-15 with macOS 27.2.1. The trackpad
measures 124.8 × 76.8 mm at 100 device units/mm, with roughly 8 ms contact
reports. The display uses two physical pixels per logical point. The curve
returns logical-point deltas; do not multiply it by the display scale.

`calibrate.py` evaluates the live parametric pointer gains using Apple's
[IOHIDFamily algorithm](https://github.com/apple-oss-distributions/IOHIDFamily/tree/main/IOHIDEventSystemPlugIns).
The 400 counts/inch conversion comes from HID metadata and is checked against
physical motion rather than observed inside Apple's driver. A 64-point table
fits libinput's public custom-profile API. Compared with the independent
8 ms reference samples, its maximum approximation error is 12.70%, including
extrapolation to 1600 mm/s. It cannot reproduce Apple's per-event quantization
or varying report intervals exactly.

The 60-second physical capture contains 4,698 contact frames, 1,406 pointer
events and 4,450 scroll events on a shared monotonic clock. Safari was
frontmost at capture start and end. The checked-in `voyager-physical.jsonl`
contains only derived movement windows and archive-hash provenance, without
application metadata. Windows exclude contact starts/ends, screen edges,
reversals and tiny movements. Across 132 usable 64 ms windows, the table's
offline displacement error is 3.42% median and 13.85% at the 90th percentile.
The 43 held-out windows have 3.17% median and 6.86% 90th-percentile error.
These figures compare a model with Mac output; they do not establish Linux
replay accuracy or subjective feel.

On linux-amp-app, the aarch64 package build was replayed through
uinput and stock libinput 1.32. The synthetic device was exclusively grabbed
so it could not affect the active desktop. Ten single-finger episodes produced
1,595 libinput motion events per mode. Against the same 132 Mac windows:

| Profile | Median displacement error | 90th percentile | Held-out median |
| --- | ---: | ---: | ---: |
| Voyager shim | 5.12% | 20.26% | 3.81% |
| Stock adaptive, speed 0 | 42.14% | 129.19% | 45.03% |
| Stock flat, speed 0 | 57.18% | 156.77% | 61.14% |

The shim's worst window was 59.98%; held-out 90th-percentile error was 12.44%.
Matching raw and emitted deltas showed median timestamp alignment of +0.011 ms.
Libinput's initial touch-history warm-up is excluded by the windows' 40 ms
start margin. Hysteresis, filtering and coalescing still change the movement
stream. No fitted time shift is used in the reported errors. This verifies
pointer deltas through libinput, not a live KWin session or application feel.

Ten captured two-finger episodes produced 2,424 nonzero scroll events and ten
stop events per replay. The motion-only candidate scaled scroll by 9.5088×
stock; the final fallback matches stock scroll sums in every episode to
floating-point equality. Libinput emitted no post-lift scroll events. Native
macOS produced 925 post-lift momentum events in this capture; matching stock
libinput scaling does not reproduce that momentum.

Wrong-name/vendor/product devices and mouse controls retained stock output.
Enable/disable checks passed in an isolated filesystem with a fake service
manager, including preservation of unrelated and customized drop-ins. The
real desktop was not restarted or enabled. Timing checks had occasional
219–1,564 µs harness send-lateness failures; the final control rerun passed.
The replay harness used root real-time scheduling, so it does not establish
the packaged launcher's live scheduling behavior without `CAP_SYS_NICE`.

The capture also records native scroll settings and post-lift momentum.
Synthetic CGEvent/IOHID injection bypassed native trackpad acceleration, so
those synthetic sweeps were not used as a calibration target. Scroll output
units, application behavior, gesture recognition and momentum need separate
validation before claiming macOS parity.

## Lua port and plugin limits

The build also generates `curve.lua` from the built-in curve's 64 points.
It exports `velocity(speed)`, `motion(dx, dy, dt)` and `fallback(dx, dy)`.
Speeds are nonnegative device units/ms; motion uses signed device-unit deltas
and a positive interval in milliseconds. Pointer output is logical points.
The fallback uses stock scroll/gesture scaling, not a native Mac scroll curve.
The caller still owns event timing, filtering and contact lifetimes.

This is a Lua math module, **not an active libinput plugin**. It is packaged
under `/usr/share/underlay/pointer/curve.lua`, outside plugin search
paths. Building or installing it does not replace the working C shim. The
Lua check exercises interpolation boundaries, extrapolation, zero and signed
motion, fallback scaling and every step in the 132 physical reference windows.
Its 1,188 comparisons establish numerical parity with the existing table;
they are not another end-to-end pointer measurement.

Libinput's [Lua plugin API](https://wayland.freedesktop.org/libinput/doc/latest/lua-plugins.html)
operates on raw evdev frames before touchpad processing and acceleration.
API version 1 has no custom acceleration setter, post-acceleration callback,
or acceleration-disable feature. Its feature-disable list covers button/wheel
debouncing and touchpad hysteresis, jump detection and palm detection.

Applying the curve directly to raw contact coordinates would feed the result
through libinput's acceleration again. Those coordinates also drive scrolling,
palm rejection and multi-finger gestures. Turning the device into a relative
mouse would discard touchpad behavior. Neither approach faithfully ports the
working shim, so no coordinate-rewriting plugin is enabled or shipped.

Plugins also require an explicit compositor call to
`libinput_plugin_system_load_plugins()`. Default search paths alone do not
make them universal. The guest's stock KWin 6.8.4 calls it by default unless
`KWIN_LIBINPUT_NO_PLUGINS=1`; this was checked in the versioned source and the
installed binary's imports. Other desktops need separate checks.

On the ARM guest, libinput 1.32.0-2 links Lua 5.5.1 (despite the documentation
describing Lua 5.4). The package built and passed all 1,188 comparisons there.
A private libinput context loaded a scratch plugin embedding the generated
module and passed 19 additional math checks inside the real sandbox. It
matched an exclusively grabbed synthetic Underlay touchpad and left every
frame unchanged; pointer/button output matched the no-plugin control. Calling
`disable_feature("pointer-acceleration")` returned
`Unknown feature: pointer-acceleration`, confirming the missing API at runtime.
No global plugin or replacement package was installed; the active C shim and
desktop session stayed unchanged.

The module supplies the math for a future acceleration hook, but stock Lua
API 1 cannot install that curve independently of the compositor's acceleration
settings. A faithful plugin replacement needs a native libinput acceleration
hook or a native bridge; it cannot be implemented solely by this Lua module.
