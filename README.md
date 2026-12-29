<p align="center">
  <img src="site/media/icon.png" width="128" alt="">
</p>

<h1 align="center">Underlay</h1>

<p align="center">
  Linux on an Apple silicon Mac, full screen, as a single Mac app.
</p>

Underlay runs Fedora Linux in a virtual machine and gives it the whole
display, the keyboard and the trackpad. Linux renders on the Mac's GPU at
the panel's refresh rate. macOS keeps running underneath and provides the
drivers, the GPU and power management, and it is one keystroke away.

There is nothing to install besides the app. On first launch Underlay
asks for an account, downloads Fedora's signed aarch64 cloud image, builds
the disk with Underlay's direct-boot kernel and boots it. It sets up KDE
Plasma on first boot.

## Features

| Area | What Underlay provides |
|---|---|
| Display | A Wayland desktop at the panel's native resolution and 120 Hz, paced by the Mac's vsync. External displays are supported. |
| Graphics | Vulkan 1.4 on the Mac's GPU through Venus and KosmicKrisp, and OpenGL 4.6 through Zink. |
| Input | Every key reaches Linux, including system shortcuts and media keys. The trackpad is passed through as a multitouch touchpad, so scrolling, tapping and gestures are handled by libinput. Set mouse acceleration and scroll direction in Linux. |
| Boot | A login prompt in under a second. |
| Hardware | Sound, the microphone, the camera, networking, the battery, the lid, sleep, the clock and the time zone. |
| Storage | A sparse disk image that grows on demand. Optional LUKS encryption unlocked by the Mac's keychain after Touch ID, or by a passphrase. |
| Shared folders | Selected Mac folders appear in Linux under `/mnt/mac`. |
| Fonts | The Mac's fonts appear in Linux, with Apple Color Emoji preferred and the Mac's own emoji font converted for Linux at boot. |
| Clipboard | One clipboard for text and images, synchronised when switching between Linux and macOS. |
| Networking | A server that listens in Linux is reachable at `localhost` on the Mac. |
| Command line | `underlay CMD` runs a command in Linux from the Mac's terminal. `mac-open` in Linux opens a URL, a shared file or a Mac application. |
| Desktop integration | Mac applications in the Linux launcher, Linux notifications on the Mac, Mac banners in Plasma, the Mac's media player exposed over MPRIS, and Touch ID for `sudo`, polkit and the lock screen. |

### Known limitations

- The camera reaches Linux at 1280×720 and at most 30 frames per second.
- [USB sharing](docs/peripherals.md) is available through the USB Devices menu and a Terminal command. USB audio and video transfers are unsupported.
- Video decoding is not hardware accelerated.

## Requirements

- A Mac with Apple silicon
- macOS 26 or later
- A network connection for the first run, which downloads Fedora's cloud
  image and KDE Plasma's packages

## Installation

1. Download `Underlay.dmg` from the
   [latest release](https://github.com/seg6/underlay/releases/latest).
2. Drag Underlay to the Applications folder and open it.
3. macOS blocks the first launch. Allow it from Terminal:

   ```sh
   xattr -dr com.apple.quarantine /Applications/Underlay.app
   ```

   Or open System Settings, go to Privacy & Security and choose Open Anyway.
4. Follow the first-run window. Setup takes a few minutes, most of it
   downloading packages.

## Usage

Every key goes to Linux. Underlay reserves a small set of chords that use
Control-Option-Command:

| Shortcut | Action |
|---|---|
| ⌃⌥⌘H | Switch to macOS. Open Underlay again to return to Linux. |
| ⌃⌥⌘, | Open Underlay's settings |
| ⌃⌥⌘S | Suspend Linux and switch to macOS |
| ⌃⌥⌘R | Restart Linux |
| ⌃⌥⌘Q | Shut Linux down and quit |
| ⌃⌥⌘F | Show or hide the frame rate overlay |

Holding Control-Option-Command shows this list on screen.

Closing a window leaves Underlay in the menu bar. Choose **Go to Linux**
to return to a running machine. **Suspend** in Linux or Underlay pauses
the Linux desktop and leaves macOS awake. Choose **Resume Linux** or
press ⌃⌥⌘H to return. Linux system services can still run while suspended.
**Shut Down and Quit** exits Underlay.

From the Mac's terminal, once the command-line tool is installed from
Underlay's settings:

```sh
underlay                  # a login shell in Linux
underlay make -j8         # run one command; the exit status is the command's
tar c . | underlay tar x  # pipes work in both directions
```

The guest is an ordinary installation of Fedora 45, updated with `dnf` as
usual. Underlay boots its own patched kernel directly and updates that
kernel, its modules and Underlay's guest kit with the app; the guest kit
also carries a Fedora-built custom Mesa and pointer overlay protected from
`dnf` replacement. Fedora manages the rest of the system and desktop
packages.

## Building from source

Building needs Xcode's command-line tools, Rust and a few Homebrew
packages on the Mac, and arm64 Linux containers for the guest kernel and
packages. [docs/building.md](docs/building.md) has the full
instructions.

```sh
vendor/build.sh     # libkrun, virglrenderer and KosmicKrisp with this project's patches
dist/dev-build.sh   # underlayd and the app
```

## Documentation

| Document | Contents |
|---|---|
| [Architecture](docs/architecture.md) | The components, the repository layout and how each subsystem works |
| [Building](docs/building.md) | Building the host, the guest packages, the disk image and the app bundle |
| [Design decisions](docs/design.md) | The significant technical choices and the alternatives that were considered |
| [Security](docs/security.md) | The trust boundary between the guest and the host |
| [Patches](docs/patches.md) | The patches carried on libkrun, virglrenderer, Mesa and the Linux kernel |
| [Benchmarking](docs/benchmarking.md) | The measurement harness and its suites |
| [Maintaining this fork](CONTRIBUTING.md) | Upstream and feature merges, ancestry preservation and verification without rewriting published history |

## Support

Underlay is free. If it is useful to you, you can support its development on
[Ko-fi](https://ko-fi.com/seg6_).

## Licence

Underlay is licensed under the GNU General Public License, version 3. See
[LICENSE](LICENSE).

The patch series modify other projects and remain under those projects'
licences: `patches/libkrun` is Apache-2.0, `patches/mesa`, `guest/mesa` and
`patches/virglrenderer` are MIT, and the kernel patches in `guest/kernel`
are GPL-2.0.

Underlay is an independent project. It is not affiliated with Fedora,
Red Hat, Arch Linux or Apple. Their names are their owners' trademarks and
are used here to say what the app installs.
