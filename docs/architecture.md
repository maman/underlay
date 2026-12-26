# Architecture

This document describes how Underlay is put together: the processes
involved, where their code lives, and how each subsystem works. The
reasons behind the larger choices are in [design.md](design.md).

## Contents

- [Overview](#overview)
- [Repository layout](#repository-layout)
- [The guest](#the-guest)
- [Display](#display)
- [Input](#input)
- [Sound](#sound)
- [Camera](#camera)
- [Power, sleep and the clock](#power-sleep-and-the-clock)
- [Shared folders](#shared-folders)
- [Mac fonts](#mac-fonts)
- [Host and guest integration](#host-and-guest-integration)
- [Disk encryption](#disk-encryption)
- [The virtual machine and the first run](#the-virtual-machine-and-the-first-run)
- [Guest package updates](#guest-package-updates)
- [Files on the Mac](#files-on-the-mac)

## Overview

Underlay consists of three parts.

| Component | Language | Role |
|---|---|---|
| The app | Swift | Owns the windows, captures input, reads the Mac's hardware state and presents the settings and first-run interface. |
| `underlayd` | Rust | The virtual machine monitor. It links libkrun, exposes each host resource as a virtio device and relays messages between the app and the guest. |
| The guest | Linux | Fedora 45 from its official aarch64 cloud image, with the app's patched kernel, a guest kit and `underlay-agent`, a small daemon that handles what no virtio device covers. |

```mermaid
flowchart LR
    subgraph macOS
        app["Underlay.app<br/>windows, input, settings"]
        vmm["underlayd<br/>libkrun, virglrenderer, KosmicKrisp"]
        net["gvproxy<br/>user-mode networking"]
    end
    subgraph Guest["Fedora 45 guest"]
        kernel["linux-underlay<br/>virtio drivers"]
        agent["underlay-agent"]
        desktop["Wayland desktop"]
    end
    app -- "control socket" --> vmm
    vmm -- "IOSurfaces over Mach" --> app
    vmm -- "virtio" --> kernel
    vmm -- "vsock" --> agent
    vmm -- "unixgram" --> net
    desktop --> kernel
```

The app starts `underlayd` and `gvproxy` as child processes. It talks to
`underlayd` over a Unix control socket and receives frames from it as
IOSurfaces over a Mach service. `underlayd` talks to the guest through
virtio devices and, for everything else, through vsock connections to
`underlay-agent`.

## Repository layout

Rust code for both the host and the guest lives in one Cargo workspace
under `crates/`. The guest crates are built for
`aarch64-unknown-linux-gnu`. Code built with other toolchains has its own
top-level directory.

| Path | Contents |
|---|---|
| `crates/underlayd` | The VMM: libkrun setup, device wiring, the control socket, port forwarding and disk key handling |
| `crates/underlay-proto` | The wire types shared by the app, `underlayd` and the agent |
| `crates/underlay-agent` | The guest agent, which also provides the `mac-open` command |
| `crates/underlay-cli` | The `underlay` command for the Mac's terminal |
| `crates/underlay-bench` | The measurement harness |
| `host/` | The Swift app |
| `guest/kernel` | The `linux-underlay` Fedora RPM spec: base configuration and patches with Underlay's changes and the camera module, booted directly by the app |
| `guest/underlay-agent` | The Fedora RPM spec and sources for the agent, webcam receiver and systemd services |
| `guest/underlay-guest` | The Fedora noarch RPM spec and sources for guest configuration and desktop setup |
| `guest/mesa` | The Fedora `underlay-graphics` RPM spec: custom Mesa, Venus drirc and KWin pointer integration |
| `guest/image` | The image builder: imports Fedora's cloud image and the encrypted-disk copy from inside a VM using a dracut initramfs |
| `guest/kit` | The guest kit shared with every direct-boot machine: matching modules, agent, guest files and custom graphics RPM |
| `guest/unlock` | The unlock-only dracut initramfs and its verification for encrypted machines |
| `patches/` | The patch series for libkrun, virglrenderer and Mesa, described in [patches.md](patches.md) |
| `vendor/build.sh` | Fetches those projects at pinned commits, applies the patches and builds them into `target/vendor/` |
| `dist/` | Entitlements, code signing, and the scripts that build the image, the app bundle, the disk image and a release |
| `site/` | The project's website |

## The guest

The guest's disk is Fedora 45's official aarch64 cloud image, with its
kernel packages removed and Underlay's kernel booted directly from the
Mac's app bundle. Fedora manages its own user packages with `dnf`. The
guest kit adds the matching pieces:

| Piece | Contents |
|---|---|
| `linux-underlay` | The app's kernel and modules, including the `v4l2loopback` camera module |
| `underlay-graphics` | A Fedora-built Mesa with [patched Zink](patches.md#guest-mesa-zink), installed over Fedora's Mesa packages, with the KWin pointer shim |
| `underlay-agent` | The agent, its services and the webcam receiver |
| `underlay-guest` | Configuration: OpenGL through Zink, host-paced page flips, disk growth, share mounts, the first-boot service, boot-time tuning, the autologin keyring PAM setup and the Flatpak/Snap Mesa overlays |

### Boot

Every machine boots directly with the app's kernel:

```
underlayd --kernel Image --cmdline "console=hvc0 root=… rw quiet …" \
          --share-ro underlay-kit=Resources/kit
```

`import-image.sh` records the root partition, file system, subvolume and
security module arguments in `machine.conf`; the app stores them in
`machine.json` and passes them on every start. There is no EFI firmware,
ESP or bootloader. A disk without direct-boot metadata is not started.

The kernel's virtual devices, filesystems and compression support are
built in, so a plain machine needs no initramfs. The read-only
`underlay-kit` virtio-fs share carries the matching modules, agent,
configuration and custom Mesa overlay. `underlay-kit.service` runs before
udev loads modules, verifies the kit manifest and installs any changes.
An encrypted machine also boots a small unlock-only initramfs
(`unlock.img`) to open its LUKS2 root before switching to the system.

### Disk

The cloud image keeps its GPT partition layout and btrfs subvolumes. It
takes only the space in use. When the file is enlarged on the Mac, the
kit grows the last partition if necessary and extends the root filesystem
at the next boot. An encrypted machine uses a whole-disk LUKS2 volume with
an ext4 root filesystem; the kit grows it with `resize2fs`.

## Display

Each Mac display becomes a virtio-gpu scanout. The app opens one
full-screen window per display and passes a `--display` argument for each
to `underlayd`.

A return from macOS restores the covering windows on the current Space.
If the key window is still invisible after 400 ms, the app retries. If the
window is still not visible or the app is not active after another 800 ms,
it releases input and hides the desktop. Each return has its own identifier.
Leaving Linux or starting a new return cancels stale work.

A fully covered scanout still drains the display channel. Underlay skips
layer updates and display link work for that scanout, then presents its
latest complete frame on return.

### Rendering

The guest renders with Vulkan through Venus. On the host, virglrenderer
runs the Venus commands on KosmicKrisp, Mesa's Vulkan driver for Metal.
OpenGL clients in the guest use Zink on top of Venus. There is no
software rendering path.

### Presentation

The guest's scanout buffer is shared memory that only `underlayd` can
see. For each frame, `underlayd` copies the damaged region into an
IOSurface with a GPU blit and sends the app a small Mach message that
names the surface. The app assigns the surface to a Core Animation layer.
The app does no rendering of its own.

The app displays each scanout as a grid of 256-pixel tiles and updates
only the tiles that a frame changed, so WindowServer recomposites only
that part of the screen.

### Pacing

The guest kernel fences each flush of its primary plane and completes the
page flip when the host signals the fence. `underlayd` releases the fence
on the vsync timeline of the display, which the app reports from a
display link. The guest therefore draws at most one frame ahead of the
Mac's display. Pacing is described in detail in
[design.md](design.md#frame-pacing-is-driven-by-the-macs-display).

### Cursor

The guest's cursor is a virtio-gpu cursor plane. `underlayd` forwards the
cursor image and its position to the app, which draws it in its own
layer. Moving the pointer does not make the guest render a frame.

### The notch

By default, Underlay leaves a black strip across the top of every display
macOS reports a camera housing for, built-in or not, and gives Linux only
the rows below it. The host detects the notch from the display's safe area
and sets the virtual display mode, so Linux needs no Apple display driver.
The agent reports no notch for a display in this mode.

**Hide the notch** is chosen per display, under each display that has a
notch in **Settings → Displays**. A display not chosen for follows the old
single switch, which is on unless it was turned off. The choice goes with
the display across reconnects and applies at once, as a new display mode
sent to the guest. For a display turned off, to use its full panel, the
agent publishes the hidden rectangle on the system bus so the desktop can
keep it clear:

```sh
busctl get-property org.underlay.Host /org/underlay/Host org.underlay.Host1 Notches
# a(uuuuu) 1 0 1327 0 370 64
```

Each entry is a scanout number followed by x, y, width and height in
pixels. Scanout *n* is the output the guest names `Virtual-(n+1)`. The
property emits `PropertiesChanged` when a display changes, and a display
without a notch is omitted.

### Scaled display modes

A display in a scaled mode (**Looks like 3200 × 1800** on a 4K panel) has a
backing store of twice the "looks like" size, 6400 × 3600 there. By default
the guest gets that many pixels. Turn on **Limit to the panel's pixels** in
**Settings → Displays** to give it no more than the panel has (3840 × 2160
there). The guest gets the new display mode at once, with no restart. The app finds the panel's pixels from its native
display mode, or failing that its largest unscaled mode, and the frame layer
fits the smaller scanout to the window. The cursor and notch sizes follow the
scanout's pixels per point. Scanout sizes are rounded down to even numbers.
The setting is also (read live) `defaults write me.mahardi.underlay capScanoutToPanel -bool true`.

### Frame statistics

⌃⌥⌘F shows an overlay (`Stutter.swift`) with:

- the frames displayed and the frames the guest drew in the last second
- a bar per frame for the last three seconds
- the median, 99th percentile and worst frame time
- the time from the guest's flush to the display, broken down by stage
- a count of hitches by cause

A hitch is a gap of more than two and a half vsync periods between frames
that were otherwise arriving at the full rate. Each hitch is attributed
to one of three causes, and only attributed hitches are counted:

| Cause | Meaning |
|---|---|
| `shader` | A draw call waited for the GPU driver to compile a pipeline |
| `host` | The frame arrived more than one vsync before it was shown, or the guest was released late |
| `guest` | The guest took too long to render while the trackpad or a scroll wheel was in use |

Unattributed gaps are reported separately as pauses. Every gap is written
to the app's log with its cause and the timing of the five preceding
frames.

## Input

### Keyboard

Every key event is delivered to the guest, including Command-Q. With the
Accessibility permission, an event tap also captures system shortcuts
such as Command-Tab, Command-Space and Mission Control, and delivers them
to the guest. Without the permission, macOS keeps those shortcuts.

Mac-style Command shortcuts use Toshy's Right-Control model: Command is
virtualized as Right Control, and physical Control becomes Super outside
terminals while staying Left Control in a terminal. Mapping physical
Control waits until a key needs it, so a screenshot chord can use it as
the Mac's clipboard modifier instead of leaking Super or Left Control.
Unmapped Command chords therefore reach an app as Right Control plus the
key, which Linux treats as Control. In a terminal, Command is a separate
Control key; its copy, paste, tab, window and navigation chords map to
terminal actions while physical Control-C stays Control-C and interrupts.
Konsole and Ptyxis use Control-Insert for Command-C because an unhandled
Control-Shift-C with no selection falls through as SIGINT. Ghostty and Rex
keep their Linux split, pane and font-size chords; Kwi is treated as a KDE
terminal, with Command-K clearing like Ghostty. Konsole clears its
scrollback with Control-Shift-K and other terminals clear with Control-L.
Shift, Option and Control compose with Command; Option plus Left, Right,
Backspace or Delete gives word navigation or deletion.
Command-Left/Right/Up/Down become Home, End, Control-Home and Control-End
with Shift extending the selection. Translated shortcuts replay on each
macOS key-repeat event while the key and the modifiers it started with stay
held, and stop as soon as the key or any of those modifiers is released;
plain keys keep the guest's own text repeat. Command-Tab, Command-` and
Shift-Command-Tab hold Alt until Command is released so Linux's switcher
stays open; each Tab press and macOS repeat taps Tab to cycle, and Escape
cancels it. Command-Space taps Super for GNOME's overview or Plasma's
launcher.
Command-H and Command-M minimize the focused window through GNOME's
Super-H or Plasma's Meta-PageDown, since Linux has no hide-application
action. Command, Option and physical Control used with any left, right or
middle click, scroll, or trackpad touch first send Right Control, Alt and
Super (Left Control in terminals), so Command-click is Ctrl-click (for
example, opening a link in a new tab), Option-click is Alt-click, and all
buttons compose with Shift.
Command-Shift-3/4/5 capture the whole screen, an area or open the
screenshot UI; adding Control copies the screenshot to the clipboard.
GNOME uses its native Shift-Print and Print bindings (which also copy
every capture).
Plasma asks the desk helper to run Spectacle through the user's systemd
manager, since the agent service's `ProtectHome=read-only` mount otherwise
blocks Spectacle from writing its config; it captures the full screen or a
region in the background, with `-c` for clipboard-only results, or opens
its UI.
Outside terminals physical Control keeps macOS Emacs A, E, B, F, N, P, K
and D. The guest's desk helper reports the focused app class over the
`active-app` bridge topic and the session's desktop over `desktop`; it
reads KWin through a KWin scripting script and GNOME through the
`underlay-focus` Shell extension. Both skip duplicate classes, the helper
writes a stack-encoded binary frame, the agent forwards it unchanged, and
the app updates its mapping state on the control thread without a
main-queue hop. No per-app configuration lives in the guest.

Media keys are sent as the XF86 keys a Linux laptop's keyboard produces.
Brightness and keyboard backlight keys remain with macOS.

The app reserves the Control-Option-Command chords listed in the
[README](../README.md#usage), plus ⌃⌥⌘T, which starts and stops a frame
trace for the benchmarking harness.
The event tap and registered shortcut both route ⌃⌥⌘H through the desktop
switcher. Pointer capture requires a visible key window on the current Space.
The diagnostic report keeps up to 48 recent desktop events in memory.
It excludes key values, window titles and notification text.

### Trackpad and mouse

While Underlay is in front, the guest owns the pointer. The trackpad's
touches are forwarded as a multitouch touchpad of the same physical size
(named "Underlay Touchpad"), and the guest's libinput interprets them.
`underlay-guest` configures the touchpad with Apple's defaults:
two-finger click as right click, natural scrolling, and
disable-while-typing.

Other pointing devices appear as a relative mouse named "Underlay Mouse".
Its motion is sent as macOS moves the pointer, with macOS's acceleration,
one point to one of the guest's scaled pixels, so the pointer goes as far
as it would on macOS. The agent gives the mouse libinput's flat profile in
each desktop, so the guest does not accelerate it a second time.

The Mac's own cursor is hidden and detached from the mouse while the app
is in front. When the app loses focus, macOS regains the pointer at the
position of the guest's cursor.

## Sound

The guest has a virtio-snd card with one playback stream and one capture
stream. Playback goes to the Mac's default output device, so the Mac's
volume and output selection apply. Capture uses the Mac's default input
and holds the microphone only while something in the guest is recording.

The base image has no sound server. PipeWire with WirePlumber, installed
by the desktop setup, detects the card as a stereo sink and source.

### Volume

The Mac's output volume and mute and the guest's default sink are kept
equal, and whichever side the person is at leads.

- While Linux is in front, a change of the sink's volume or mute sets the
  Mac's. This covers the volume keys, a panel's slider and a mixer.
- Otherwise a change of the Mac's volume or mute sets the sink's.
- When the guest starts, and when the Mac comes to the front, the Mac's
  level is sent to the guest, so a change made while Linux was in front
  that Linux did not make does not last.

The level travels as the `volume` bridge topic in either direction: whole
percent (0 to 100) and `yes` or `no` for mute. The `desk` helper of each
session reads and sets the sink with `wpctl` and watches it with
`pactl subscribe` (`volume.rs`). The app reads and sets the default
output device through Core Audio and listens for its changes
(`MacVolume.swift`). Each side applies only what differs, so a level that
comes back is not sent again. A level above 100 percent in the guest
reaches the Mac as 100, and the sink is left where it is.

## Camera

A Mac camera appears in Linux as a V4L2 capture device, `/dev/video63`,
under the name it has on the Mac. Sharing is off by default and is
switched on in the Devices section of the Sharing settings.
The camera is the one macOS prefers, unless one is picked there. It runs
only while a Linux application streams from the device.

In the guest the device belongs to `v4l2loopback`, which is built with
`linux-underlay` so that the module matches the kernel. `underlay-agent`
loads the module, creates the device and listens for the app only while
sharing is on. With sharing off the guest holds no module, no device and
no listener. Loopback node 63 is reserved for Underlay: the agent
creates its device there, adopts or removes a loopback device with its
own configuration that it finds there, and leaves any other device at
that number alone. A udev rule keeps users away from the node until the
agent has attached to it, because PipeWire keeps what it sees at its
first probe.

The app and the agent use three channels.

| Channel | Carries |
|---|---|
| The `camera` bridge topic | The app's configuration, which is `off` or `on` with the camera's name, and the agent's answer, which is `listening` or `unavailable` with a reason |
| A connection from the app to the agent's vsock port 1005 | A greeting from the app and the agent's `accepted`, then a one-byte request from the agent for each frame and a nine-byte answer from the app |
| The frame file | The pixels: one 1280×720 I420 frame, followed by the frame's sequence number |

The frame file is 2 MiB and is the only file in a directory inside the
app's runtime directory. `underlayd` shares that directory read-only as
the virtio-fs device `underlay-camera` and gives it an 8 MiB mapping
window, which it takes out of the GPU's window. The agent mounts the
share with `dax=always` below a directory that only root can enter and
maps the file. The guest then reads the Mac's pages as its own memory,
and no frame crosses a socket.

Frames are pulled. The agent asks for one only while a Linux application
holds the device's capture stream. The app captures with AVFoundation
and keeps at most 30 pictures per second. For each request it converts
the newest picture to 1280×720 with letterboxing, packs it into the
file, writes the sequence number and answers. The agent copies the frame
out of its mapping, checks the sequence number before and after the
copy, and writes the copy into the device.

When the Linux application stops, the guest suspends or the connection
is lost, the agent closes the connection and overwrites the device's two
buffers with black. Closing the connection ends capture on the Mac, and
the app fills the frame file with zeros. Capture also ends when the
agent has asked for nothing for two seconds, so a guest that hangs does
not keep the camera on. The app holds no connection while the Mac sleeps
or while its login session is not the active one.

Two states outlast their cause, because the driver refuses to remove a
device that a program has open:

- After sharing is switched off, the device and the module stay until
  the last Linux program closes the device. Capture and the connection
  stop at once.
- After the camera changes, frames come from the new camera at once and
  the device keeps its old name until no program has it open. The agent
  then creates it again under the new name, which Linux sees as one
  camera unplugged and another plugged in.

The Sharing tab shows the camera's state: what Linux has, whether an
application is using it, and why sharing stopped or is unavailable. On a
kernel older than 7.3.8-12 the share cannot be mapped and the module is
missing, so the agent answers `unavailable`.

## Power, sleep and the clock

### Battery

The app reads the Mac's battery state on every power-source change and
every 30 seconds. The agent writes it into the `AC` and `BAT0` power
supplies of the kernel's `underlay_power` module, so UPower and desktop
panels show the charge, the power draw and the time remaining.

### Suspend

The guest cannot perform a real suspend, because libkrun cannot restore
virtio devices afterwards. Suspend is therefore implemented by logind
with its final step replaced: `systemd-suspend.service` runs
`underlay-agent suspend`, which notifies the host and returns when the
host reports the wake.

- Suspend in Linux or Underlay hides the desktop until Resume. macOS
  stays awake. If the Mac sleeps in the meantime, waking it leaves Linux
  suspended. The helper also exits if its agent connection closes.
- A sleep started on the Mac is delayed for up to eight seconds while the
  agent asks logind to suspend, so that screen lockers run first.

### Clock and time zone

The guest has no RTC. On every boot, `underlay-clock.service` runs
`underlay-agent clock` before `sysinit.target`, after `systemd-modules-load`
loads the vsock transport: it asks the Mac for its time on a dedicated
vsock port, sets the guest's clock and exits without consuming the account
or saved login carried on the agent channel. `underlayd` also sends the
Mac's time when the agent connects and after each wake or resume, and the
agent applies the Mac's time zone through systemd-timedated.

Early timers and services therefore run at the Mac's time. Offline updates
also check signed repository metadata in `system-update.target`, where
`underlay-agent.service` does not start; the boot clock prevents them from
rejecting keys or metadata dated after the image's build time.

### Shutdown

Quitting the app asks the agent to power the guest off, bypassing
shutdown inhibitors. The app waits up to 15 seconds before stopping the
VM. A guest without the agent receives a power-button press instead.

If `underlayd` exits without the guest having powered off, the app shows
the end of `underlayd`'s log and offers to start the guest again.

## Shared folders

Folders selected in the settings or during the first run are exposed as
virtio-fs devices tagged `mac-NAME`. `underlay-shares.service` mounts
each of them at `/mnt/mac/NAME` during boot. The set of shares is fixed
for the lifetime of a boot. A share can be read-only.

Shares use libkrun's simplified permission model. Files keep the modes
they have on the Mac, and every file is owned by UID and GID 1000 in the
guest, which is the first account. The owner can be changed with
`underlayd --share-owner UID:GID`.

A libkrun patch lets the guest cache file attributes for one second and
keep cached pages of unchanged files. The effect on common operations,
measured against unpatched libkrun:

| Operation | Patched | Unpatched |
|---|---|---|
| Open, read and close a small file | 66 µs | 205 µs |
| `find` over 5,000 cached files | 7 ms | 300 ms |
| `git status` in a repository | 1 ms | 78 ms |
| Create 5,000 files | 0.84 s | 1.35 s |

Large files are written at about 2 GB/s and read at about 4 GB/s in both
configurations. The cost of the cache is that a change made on the Mac
can take up to one second to appear in Linux.

## Mac fonts

The app also gives every guest read-only virtio-fs shares of the Mac's
font folders: `/System/Library/Fonts` as `underlay-fonts-system`,
`/Library/Fonts` as `underlay-fonts-local`, and `~/Library/Fonts` as
`underlay-fonts-user`, skipping folders that do not exist. Unlike the
folders in Sharing settings, these are part of the machine and need no
configuration. `underlay-fonts.service` runs
`/usr/lib/underlay/mount-fonts` before any login or display manager and
mounts them at `/usr/share/fonts/macos/system`, `local` and `user`.

The Mac's `Apple Color Emoji.ttc` stores its PNG bitmaps in Apple's
`sbix` format at 800 units per em; Linux font stacks expect CBDT/CBLC and
2048 units per em. When that file changes, `mount-fonts` runs
`underlay-agent apple-emoji` to convert the Mac's own copy into
`/usr/share/fonts/apple-color-emoji/AppleColorEmoji.ttf` and then runs
`fc-cache -s`. The conversion fills glyphs missing from smaller strikes
from the 160 px strike and mirrors the Mac's `flip` directional variants.
The converted font stays on the guest disk, keyed to the source file's
size and modification time, so later boots reuse it and new guest
machines build it without downloading or installing anything.
The guest's `50-apple-color-emoji.conf` rejects the source TTC and puts
Apple Color Emoji first for the generic `emoji` family and for the other
common emoji family names, keeping the installed color and monochrome
fonts as fallbacks and leaving the default text families alone. Konsole
and other Qt applications request Noto Color Emoji by name, which Qt
resolves without fontconfig's preferences, so while the converted font
exists `mount-fonts` also writes `hide-noto-color-emoji.conf` beside it,
which that configuration includes to hide Noto Color Emoji.
macOS names its system fonts with a leading dot (`.SF NS`, `.SF NS Rounded`,
`.SF NS Mono`), so `50-mac-system-font.conf` adds `SF Pro`,
`SF Pro Text`, `SF Pro Display`, `-apple-system`, `BlinkMacSystemFont`,
`SF Pro Rounded` and `SF Mono`, and `New York` and `ui-serif` for
`.New York`, to their family names when fontconfig scans
them. Aliases are not enough: Chromium-based browsers only accept a font
whose own family names include the requested one, and otherwise move on
to the next font in a page's stack. The same file corrects the Mac's
fonts as fontconfig scans them: it moves the variable fonts' Mac-only
grade instances (`Bold G3` and the like), which Qt otherwise picks over
the plain styles, into a `.Mac Grade Variants` family; sets the weights
of SF's and Skia's faces from their style names, so that fontconfig,
which ranks weight above width, picks the normal width; caps the weight
of normal-width requests for Helvetica Neue and Futura, whose heaviest
faces are condensed, and moves condensed requests to their condensed
faces, so both a black request and `font-stretch` pick the face CSS
does; and sets the weights that older fonts such as Kailasa leave
unusable. It also prefers SF Pro for `sans-serif`,
Times for `serif` and SF Mono for `monospace`, as browsers on macOS do,
and marks `.SF NS` sans-serif and `.New York` serif when fontconfig scans
them, since fontconfig ranks a font's generic family
above weakly preferred names; `mount-fonts` rebuilds the Mac fonts'
cache once for each version of these rules. `/etc/xdg/kdeglobals` names
SF Pro and SF Mono as Plasma's default fonts, below any choice saved in
`~/.config/kdeglobals`. Fonts added or replaced on the Mac therefore
appear in Linux at the next boot.

Flatpak applications read their runtime's `/etc/fonts`, not the guest's,
though they see the guest's `/usr/share/fonts` at `/run/host/fonts`. The
package therefore installs copies of both font rule files in
`/usr/share/fonts/underlay`, with a `fonts.conf` that runs them in the
same place as on the guest: after the runtime's rules that add a generic
family to a request, and before its defaults. `mount-fonts` points every
Flatpak application at that file through `FONTCONFIG_FILE` in Flatpak's
system-wide overrides, unless another value is already set there. The rules
find the Mac's fonts by `/fonts/macos/` in their path so they hold under
either prefix.

## Host and guest integration

Each feature in this section has a switch in Sharing settings. [security.md](security.md) lists what the host accepts
from the guest for each of them.

### Port forwarding

The agent reads `/proc/net/tcp` and `/proc/net/tcp6` once a second and
reports the listening ports numbered 1024 and above. `underlayd` asks
gvproxy to listen on the same port on the Mac's `127.0.0.1` and to
forward connections to the guest. The forward is removed when the
listener goes away.

A program that listens only on the guest's loopback address is reached
through a relay port that the agent opens. A port that is already in use
on the Mac is left alone.

Agent protocol 10 waits for the VMM to request `forward-v1` before it
opens relays. When gvproxy restarts, the VMM replays its last snapshot
on a separate worker. The agent sends a datagram to the private gateway
to register an otherwise idle guest.

In **Settings → Machine**, set **Network** to **Bridged via** a host
interface to connect Linux directly to that LAN without sudo. Interfaces
show their macOS names and BSD identifiers, such as **Wi-Fi (en0)**.
Shared with macOS stays the default. Underlay's `underlay-netd` helper,
inspired by [HanaLima](https://github.com/izawa/HanaLima), is signed with
the virtualization entitlement. It uses macOS vmnet and a private, per-run
socket; the LAN's DHCP server assigns the guest its address. The bridged
NIC replaces gvproxy's, so Linux still has one wired device; its MAC is
derived from the disk's path and differs from the shared network's.
Support depends on the macOS version and network adapter; upstream reports
rootless bridged mode tested on macOS 27.0.1. Some Wi-Fi networks do not
permit additional guest addresses. If the bridge cannot start, check
`network.log` in the Underlay logs. If traffic is slow, check `underlayd.log`
for bridge disconnections or guest queue saturation.

Bridging bypasses gvproxy. Linux gets its own LAN address, services
listening on that interface are reachable from the LAN and localhost
forwarding is off. The VMM waits for agent protocol 10 before connecting
the guest to the LAN. Network changes take effect after restarting Linux.
`underlayd --bridge-socket` also accepts an administrator's
[socket_vmnet bridge](https://github.com/lima-vm/socket_vmnet), but the
app does not offer one. macOS vmnet can interact with other virtualization
software's networks; see the upstream
[vmnet bridge conflict report](https://github.com/izawa/HanaLima/blob/main/docs/feedback/vmnet-bridge100-conflict.md).

### The `underlay` command

`underlay` runs a command in the running guest from the Mac's terminal.
The agent listens on a vsock port, which libkrun exposes to the host as a
Unix socket in the app's temporary directory. The agent starts the
command with `systemd-run` as the first account, in its login shell, with
access to the session bus and the Wayland display when a session exists.

| Invocation | Result |
|---|---|
| `underlay` | A login shell |
| `underlay CMD ARGS` | Runs the command with a terminal and returns its exit status |
| `underlay -u NAME CMD` | Runs the command as another account |
| `... \| underlay CMD` | Standard input and output are passed through |

When run from inside a shared folder, the command starts in the
corresponding directory under `/mnt/mac`.

### `mac-open`

`mac-open` is the agent's binary under another name. It asks the host to
open something on the Mac.

| Invocation | Result |
|---|---|
| `mac-open https://example.org` | Opens the URL in the Mac's default browser |
| `mac-open PATH` | Reveals a file or folder of a shared folder in the Finder |
| `mac-open --app ID` | Opens a Mac application from the allowed list |
| `mac-open --apps` | Prints the allowed applications |

### Mac applications in the Linux launcher

The settings hold a list of Mac applications that Linux is allowed to
open. The agent writes a desktop entry for each into
`/usr/local/share/applications`, so every desktop's launcher lists them.
Each entry runs `mac-open --app ID` and is registered as the handler for
the application's own URL schemes.

### Notifications and media

Messages between the app and a Linux session travel as bridge messages: a
topic and a payload that `underlayd` relays without interpreting. The
agent runs a helper as the user of each graphical session.

- **Notifications.** The helper monitors the session bus for
  `org.freedesktop.Notifications.Notify` calls. The app shows each as a
  Mac notification while Linux is not in front. A random identifier per
  VM boot prevents an old banner from opening an unrelated session.
- **Media.** While Spotify or Music is playing on the Mac, the helper
  registers `org.mpris.MediaPlayer2.underlay` with the current track.
  Playback commands from media keys, panels or `playerctl` are passed
  back to the Mac's player.

### Clipboard

The Mac's pasteboard and the guest's Wayland selection are synchronised
when the user switches sides. The Mac's contents are sent to the guest
when the app comes to the front, and the guest's most recent copy is
placed on the pasteboard when the app goes to the back. Text and PNG
images are supported, up to 32 MiB.

In the guest, the helper uses the data-control protocol (the `ext` or
`wlr` variant). Compositors that implement it, including Hyprland, sway,
niri and KWin, need no configuration. GNOME does not implement it. There
the helper is an X client of Xwayland instead: Mutter keeps the X
selection and the Wayland one the same, and an X client can watch, read
and own the selection without a window or focus. Large copies move in
pieces with ICCCM's `INCR`.

### Touch ID

When Touch ID is enabled, the agent adds one line ahead of the password
line in `/etc/pam.d/sudo`, `/etc/pam.d/polkit-1` and the services screen
lockers use (`gdm-password` for GNOME, `kde` for Plasma, `hyprlock`):

```
auth sufficient pam_exec.so quiet /usr/lib/underlay/underlay-agent touch
```

The command asks the agent, the agent asks the app, and the app requests
a fingerprint with LocalAuthentication while Linux is in front. A
successful check satisfies PAM. Any other outcome falls through to the
Linux password, which is never removed from the stack.

A locker's service is answered only for a user who has a session, so
logging in still takes the password. A locker can start asking the moment
it locks, which is when the person leaves, so its request waits in the app
until a key or a click arrives in Linux, and only then is the fingerprint
requested. Dismissing the prompt leaves the password.

### Scrolling direction

The agent applies the Mac's natural-scrolling setting to the guest:
through the compositor's socket in Hyprland and sway, and through the
session bus in KWin and GNOME.

## Disk encryption

Encryption is chosen when a machine is created and never converts an
existing disk. The app supplies a clean Fedora base to a second, offline
builder VM over a read-only share. `guest/image/encrypt.sh` rejects a
nonblank target, formats a new LUKS2 volume on the whole disk, verifies
both key slots and copies the base into an ext4 filesystem. The copy
preserves capabilities and labels and flattens Fedora's separate
subvolumes into directories. Underlay retains the security module
arguments and replaces the cloud-image root arguments with the encrypted
mapping. Imported disks skip this step.

The volume has two key slots:

| Slot | Stored | Used when |
|---|---|---|
| A random 64-byte key | In the Mac's login keychain when Touch ID is chosen | Given to the first boot once; later released only after a LocalAuthentication check |
| A recovery passphrase | Nowhere | Requested by the app when the keychain or Touch ID is unavailable, and usable with plain `cryptsetup` anywhere |

The app sends the fresh key and passphrase to `underlayd` over a pipe;
`underlayd --create-volume` and the agent's `disk-create` pass them to
`cryptsetup` through anonymous memory files. On later boots,
`underlayd --unlock-volume` lets `unlock.img` request the credential over
vsock. The initramfs checks the LUKS UUID, opens `/dev/mapper/root`, and
powers the machine off if the request is cancelled, unavailable or
rejected five times. See [security.md](security.md#disk-encryption) for
the key-handling boundary.

### Saved Linux login for the desktop keyring

On a new encrypted GNOME or Plasma machine with automatic login, the
first-run window can also opt in to saving the Linux account password in
the Mac's login keychain. Existing installations enroll from the Mac's
terminal with `underlay --save-login`, while that copy of Underlay is
running. The command opens a one-time secure dialog in the app; it accepts
no password arguments and sends no credentials through the notification
that requests the dialog. Settings has no enrollment action. The dialog
requires an encrypted installation with Touch ID and a saved disk key.
It saves the existing Linux account password, not the disk passphrase,
and the wallet password must match. The guest validates it at the next
Touch ID boot; enrollment does not unlock the current session.

The machine's explicit `credentialID` names the keychain item; the disk
key and login password stay separate. When the initramfs reports that
the disk opened, and only when Touch ID chose the
disk key or onboarding just created this machine, the app sends a
dedicated redacted `Login` control frame. `underlayd` holds it only for
that boot and forwards it to the agent as `Msg::Login`; nothing is sent
to an agent older than protocol 12. The agent checks the account and its
current hash in `/etc/shadow` with libxcrypt. A valid password becomes a
root `user` key `underlay-login-<uid>` in the root user keyring with a
300-second kernel timeout; a mismatch or missing account returns
`LoginResult` and the app forgets the saved item.

Before the display manager starts, the `underlay-login-key.service`
readiness unit runs `underlay-agent login-arm`. It waits a bounded time
for the host's credential and installs the key, then the display manager
starts. On Fedora, `setup-desktop` calls `underlay-login-pam`, which
copies the vendor PAM autologin stack into `/etc/pam.d`, replaces GDM's
`pam_gdm.so` loader with `pam_systemd_loadkey.so`, or adds the loader and
wallet auth hooks after `auth include postlogin` in Plasma Login
Manager's autologin stack. A service drop-in sets
`KeyringMode=shared` and orders the readiness unit ahead of the display
manager. Manual login, passphrase recovery, cancelled Touch ID,
unencrypted disks and machines without an enrolled password release
nothing. Fedora Plasma now uses Plasma Login Manager for both automatic
and manual login, since
`agetty --autologin` skips the PAM authentication phase these hooks need.
Fedora 45's KDE edition also ships a `plasma-setup` first-run wizard whose
higher-priority autologin override would otherwise take the next boot for
its own user. `underlay-login-pam` marks `/etc/plasma-setup-done` and
removes that override, and kit installation does the same for guests
created before the check existed. The kit also migrates older Fedora
Plasma installations with Underlay's tty1 autologin override and console
session launcher to Plasma Login Manager. It configures the PAM hooks,
preserves the autologin account, selects the graphical boot target and
clears the console launcher without starting or stopping a live session.
Manual console login and other desktops keep their existing configuration.
This migration does not enroll a saved password; wallet unlock still
requires the saved-login opt-in and a matching wallet password.

## The virtual machine and the first run

### One machine

Underlay keeps one Linux installation. Its directory holds the disk image
and `machine.json`, which stores the name, processor count, memory, disk
size and shared folders. The settings window has five tabs: Machine,
Sharing, Displays, Keys and Advanced. Powering the guest off from within
Linux quits the app; opening the app again starts the same machine.
Closing a window leaves Underlay in the menu bar and preserves the
machine's state. Quit and ⌃⌥⌘Q shut Linux down and exit Underlay.

| Setting | Default |
|---|---|
| `cpus` | All of the Mac's cores but two |
| `memoryMiB` | Half of the Mac's memory |
| `diskGiB` | 128. The disk can be enlarged but not shrunk. |
| `encryptedVolume` | LUKS UUID, present only for an encrypted disk. |
| `credentialID` | Stable keychain identity for an optional saved Linux login; made when first needed. |

These values are read when the guest starts. The Machine tab indicates
when a change requires a restart.

On a Mac with an M3 or later, the app starts `underlayd --nested`, which
asks libkrun for a guest that starts at EL2; the guest's kernel brings up
KVM. On any other Mac the option is not passed and the guest starts
without. A virtual machine inside Linux has a physical address space of
at most 36 bits, so a program that asks KVM for its default of 40 bits is
refused.

The memory is a limit, not a reservation. The Mac backs a page of it
when the guest first writes to it. Memory that the guest frees is given
back: its kernel reports free blocks of 2 MiB through the virtio balloon
(`CONFIG_PAGE_REPORTING` and the `virtio_balloon` module), and libkrun
replaces their pages with fresh memory, which `underlayd` asks for with
`--reclaim-memory`. A `madvise`, libkrun's default, does not release
pages that the guest has written to. The app passes the option unless
the `reclaimMemory` default is set to false.

### Building the disk

The app bundle contains an image builder: the app's kernel, the builder
initramfs and the guest kit. It runs `guest/image/build-image.sh` in a
temporary VM. On the first run, the builder:

1. downloads Fedora 45's aarch64 cloud image and its checksum file
2. verifies the checksum file's signature against the Fedora key in
   `guest/image/keys/fedora.asc`, then the image against the checksum
3. writes the qcow2 image to the sparse disk with `qemu-img`
4. disables cloud-init, removes Fedora's kernel packages, installs the
   Fedora Mesa dependencies and installs the guest kit, including the
   Fedora-built custom Mesa and pointer overlay
5. configures the network and console, labels files for SELinux and writes
   `machine.conf` with the root arguments

The result is kept as `base-fedora.img` (with its `.conf`) so a later
install is a clone of it and needs no network. A base image older than a
month is rebuilt on the next first run. An encrypted machine runs the
builder once more against the clean base with `guest/image/encrypt.sh`; a
new machine's disk is never a packed image inside the bundle.

### First-run window

On first run, the app shows a window that collects:

- the Linux account name and password
- the desktop to install
- the Accessibility and microphone permissions
- the folders and clipboard directions to share

The window also offers disk encryption for a new machine. Choosing it
asks for a separate recovery passphrase and optionally saves a random key
for Touch ID; the encrypted disk is created from the cached Fedora base
before the machine starts. With encryption and automatic login on a
machine with Touch ID, it also asks separately whether to save the Linux
account password in the Mac's keychain for the desktop keyring or
wallet, and warns that Linux can read any password released to it. The
account details are sent to the agent, and the `firstboot` service
creates the account before the first login prompt. A guest that receives
no account asks for one on the console.

### Desktop setup

`firstboot` runs `/usr/lib/underlay/setup-desktop` with the chosen
desktop. On Fedora it installs the following with `dnf`:

| Choice | Installed |
|---|---|
| Every choice | NetworkManager, rtkit, fonts, multimedia, Firefox and systemd-pam |
| KDE Plasma | KDE Plasma and its companions, Plasma Login Manager and pam-kwallet; Plasma logs in through Plasma Login Manager on both automatic and manual login |
| GNOME | GNOME with GDM, because GNOME Shell requires a session that logind classifies as graphical; GDM handles automatic and manual login |
| None | Nothing further |

Fedora's Mesa packages stay installed for their dependencies, while the
`mesa-*` dnf exclusion keeps desktop installation from replacing the
custom Mesa files from the kit. A starting configuration is written to
the account's home directory only where the desktop's defaults do not
suit the machine. Existing files are never overwritten, and package
updates do not touch them. Plasma and GNOME start with their idle timers
disabled, because time spent in macOS would otherwise count as idle time
in the guest.

## Guest package updates

The app bundle carries the guest kit (`Resources/kit`): `linux-underlay`
modules, `underlay-agent`, `underlay-guest`, and the `underlay-graphics`
RPM's custom Mesa, Venus drirc and KWin pointer files. The app shares it read-only
with the guest as the `underlay-kit` virtio-fs share. At boot,
`underlay-kit.service` runs `/usr/lib/underlay/kit-sync` before modules
and udev; it verifies the kit manifest and installs changed modules and
root files under `/etc/underlay/kit-version`. The app's own kernel is
always paired with the kit's modules.

Installing a newer version of the app therefore updates the guest's
Underlay pieces at the next boot. Fedora's own packages, including Mesa,
remain managed by `dnf`; the `mesa-*` exclusion preserves the custom
files. See [security.md](security.md#what-the-host-gives-the-guest) for
the trust boundary.

## Files on the Mac

| Path | Contents |
|---|---|
| `~/Library/Application Support/Underlay/machines/ID/disk.img` | The machine's disk |
| `~/Library/Application Support/Underlay/machines/ID/machine.json` | The machine's settings |
| `~/Library/Application Support/Underlay/base-fedora.img` | The Fedora base image that a new disk is cloned from |
| `~/Library/Application Support/Underlay/kernel/Image` | The bundle's kernel, unpacked for direct boot |
| `~/Library/Logs/Underlay/underlayd.log` | The VMM's log |
| `~/Library/Logs/Underlay/console.log` | The guest's serial console |
| `~/Library/Logs/Underlay/image-build.log` | The image builder's console |

Application-wide settings are stored in the app's user defaults.
