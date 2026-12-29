# Building

This document covers building Underlay from source: the host components
on a Mac, the guest RPMs and initramfs in Fedora 45 (aarch64) with the
sandbox Mesa pieces in Ubuntu 24.04 (aarch64), and the app bundle that
combines them.

## Contents

- [Prerequisites](#prerequisites)
- [Host components](#host-components)
- [Running a development build](#running-a-development-build)
- [Guest packages](#guest-packages)
- [Disk images](#disk-images)
- [App bundle](#app-bundle)
- [Releases](#releases)
- [Tests and checks](#tests-and-checks)
- [Development options](#development-options)

## Prerequisites

On the Mac:

- Apple silicon and macOS 26 or later
- Xcode's command-line tools
- Rust
- Go
- Homebrew packages: `meson ninja pkgconf llvm lld libepoxy vulkan-loader
  vulkan-headers glslang spirv-tools spirv-headers spirv-llvm-translator
  libclc lua zstd acpica`

For the guest kernel and packages:

- A Linux arm64 machine with Docker and the ability to run arm64 containers.
  The kernel, agent, guest files and custom Fedora Mesa/pointer RPM build in
  Fedora 45 (aarch64) containers, and the sandbox Mesa pieces in Ubuntu
  24.04 arm64. `guest/build.sh` documents the containers and commands.

## Host components

`underlayd` links three native libraries that are built from upstream
sources with this project's patches applied. The script fetches each
project at a pinned commit. The first build takes about ten minutes.

```sh
vendor/build.sh           # libkrun, virglrenderer and KosmicKrisp into target/vendor/
vendor/build.sh libkrun   # rebuild one of them after changing its patches
```

libkrun is built without EFI firmware: the app boots its own kernel
directly. There is no EDK2 source, `KRUN_EFI.fd` artifact or EL2 firmware
patch to build.

Then build `underlayd` and the app:

```sh
dist/dev-build.sh
```

The script signs `underlayd` with the hypervisor entitlement, which
macOS requires before a process may create a virtual machine.

Run the same command after edits. Keep `target/` and `host/.build/` in
place. Cargo reuses incremental work. On toolchains that provide SwiftPM's
native driver, Swift recompiles changed files and their dependents with
optimizations enabled. Other toolchains use the standard release build.
Use `dist/dev-build.sh release` to match the release compiler settings,
including Swift whole-module optimization.

## Running a development build

```sh
host/.build/release/Underlay --underlayd target/release/underlayd [--windowed] -- \
    --kernel Image --disk disk.img --net gvproxy.sock
```

Arguments after `--` are passed to `underlayd`. The app adds a
`--display` argument for each screen, the control socket and the display
service.

| App option | Effect |
|---|---|
| `--windowed` | Runs in a window. The pointer stays with macOS and is sent to the guest as an absolute pointer. |
| `--background` | Starts behind other applications |
| `--onboarding` | Shows the first-run window as a new installation does |
| `--ui-snapshots DIR` | Writes images of the first-run pages, settings tabs and shortcut overlay without starting a guest |
| `--build-image DISK` | Builds a machine's disk from the terminal, as the first run does |
| `--pack-image` | Compresses a kernel image with LZFSE for inclusion in a bundle |

| `underlayd` option | Effect |
|---|---|
| `--kernel Image` | Boots the guest kernel directly; required for every machine |
| `--initrd FILE` | Adds an initramfs, such as the builder or encrypted-disk unlock image |
| `--share-ro underlay-kit=DIR` | Shares the matching guest kit read-only |
| `--unlock-volume UUID` | Lets the app answer early-boot key requests for this LUKS volume |
| `--create-volume UUID` | Reads a fresh key and passphrase on stdin for the isolated encrypted-disk installer |
| `--pace guest` | Uses the guest's own vblank timer instead of host pacing |
| `--share-owner UID:GID` | Sets the owner that shared files have in the guest |
| `--disk-key-file FILE`, `--disk-pass-file FILE` | Answers disk unlock requests without the app |

An ad hoc signed build is a new application to macOS each time it is
rebuilt, so the Accessibility permission has to be granted again after
each build.

## Guest packages

The guest is Fedora 45, built from Fedora's signed aarch64 cloud image.
The kernel, agent, guest files and custom Mesa/KWin pointer overlay are
built directly as Fedora aarch64 RPMs in Fedora 45; only the Flatpak/Snap
sandbox Mesa userspace is built in Ubuntu 24.04 so it matches core24. Run
these commands from the repository root on an arm64 Linux host with Docker:

```sh
docker run --rm -v "$PWD":/src:ro -v "$PWD/target/guest":/out fedora:45 \
    /src/guest/build.sh kernel
docker run --rm -v "$PWD":/src:ro -v "$PWD/target/guest":/out ubuntu:24.04 \
    /src/guest/build.sh sandbox
docker run --rm -v "$PWD":/src:ro -v "$PWD/target/guest":/out fedora:45 \
    /src/guest/build.sh fedora
docker run --rm -v "$PWD":/src:ro -v "$PWD/target/guest":/out fedora:45 \
    /src/guest/build.sh packages
```

`kernel` writes `linux-underlay-*.aarch64.rpm` and
`linux-underlay-headers-*.aarch64.rpm` to `target/guest/kernel/`.
`sandbox` writes `sandbox.tar` with the Flatpak/Snap Mesa userspace.
`fedora` writes `underlay-graphics-*.aarch64.rpm` containing the Fedora-built
Mesa with patched Zink, the Venus drirc and the KWin pointer shim. `packages`
builds `underlay-agent` and `underlay-guest` RPMs, then writes
`target/guest/pkgs/` (all four release RPMs), `Image`, `builder.img` and
`unlock.img`. The kernel RPM is installed before both dracut initramfs
images are made, so their modules match the kit. The headers RPM is for
building out-of-tree modules against the guest kernel and is not part of
the guest kit.

Custom package changes reach existing guests through the app bundle's guest
kit, not `dnf`: bump the affected spec's `Release` (and `releasenum` in the
kernel/graphics specs), rebuild the changed RPM (`guest/build.sh fedora` for
`underlay-graphics`, `kernel` for the kernel, `packages` for the agent and
guest files) and the app bundle, and the early-boot `underlay-kit.service`
replaces the installed files on the next boot. `underlay-graphics` is an
overlay on Fedora's Mesa packages and is not recorded in the guest's RPM
database. Changing the cloud-image builder (`guest/image/import-image.sh`)
instead requires removing or refreshing the cached `base-fedora.img`.

The package build also includes the disabled-by-default
[KWin pointer integration](pointer.md).

## Disk images

macOS cannot write btrfs or ext4 or chroot into a Linux tree, so images
are built inside a VM. The builder is a small dracut initramfs made during
the guest package build from the same kernel RPM; `guest/image/encrypt.sh`
builds encrypted copies, and `guest/unlock/build.sh` builds the unlock-only
dracut initramfs.

With `Image`, `builder.img`, `unlock.img` and a directory that contains
the built RPMs, an image can be built on the Mac:

```sh
dist/build-image.sh -k Image -i builder.img -p pkgs/ -o disk.img [-c image.conf]
```

`image.conf` sets `ROOT_SSH_KEY` for a development image; Fedora is the
only supported distribution. An image built with an SSH key has sshd
enabled. Images built by the app do not. The builder writes the Fedora
cloud image to the disk, installs the guest kit and writes `disk.img.conf`
with the direct-boot root arguments.

`builder.img` and `unlock.img` need rebuilding only for a new kernel or a
change to their dracut modules. The build scripts themselves are taken
from the checkout on each run.

## App bundle

```sh
dist/bundle.sh -k Image -b builder.img -u unlock.img -p pkgs
dist/dmg.sh
```

The bundle contains:

- the app
- `underlayd`, `gvproxy` and the `underlay` command as helpers
- the vendored libraries and every non-system library they load, with
  install names rewritten to `@rpath`
- the Vulkan driver manifest
- the Fedora image builder: packed kernel, builder and unlock initramfs,
  importer scripts and Fedora's signing key
- the guest kit built by `guest/kit/build.sh` from the release RPMs
- no packed disk image and no package repository

`-s DIR` adds a starter shader log, which lets a new installation warm
Metal's shader cache before the desktop starts. `dist/bundle.sh` verifies
the built app with `dist/verify-bundle.py` and checks both initramfs images
against the kit modules with `guest/unlock/verify.py`.

## Releases

Releases are built by `.github/workflows/build.yml` on GitHub's runners,
from the repository alone:

1. On Linux (arm64), `guest/build.sh` builds the kernel, guest RPMs and
   dracut initramfs in Fedora 45 (aarch64), the sandbox Mesa pieces in
   Ubuntu 24.04 (aarch64), and the custom Fedora Mesa and pointer RPM in
   Fedora 45. The kernel RPM is cached until `guest/kernel` changes.
2. On macOS 26, the oldest release the app runs on, the workflow builds
   the libraries, `underlayd` and the app, bundles them with the Linux
   parts and makes `Underlay.dmg`. It then checks that every library in
   the image loads and that nothing in it requires a newer macOS.

Changes to host inputs on `main` run the Mac build and tests without
starting a Linux build or importing the release certificate. A release
tag can reuse the resulting caches. Swift executables, native libraries
and Rust helpers are saved separately as soon as each build succeeds.
Only exact matches skip compilation. On a partial Rust match Cargo
rechecks dependencies. Packaging, release signing and image verification
run on every release.

To release, set the version in `Cargo.toml` using
`<upstream version>-patched.<patch number>`, push, and push the matching
tag:

```sh
git tag v0.2.0-patched.1 && git push origin v0.2.0-patched.1
```

The workflow attaches the image to a draft release. Publish the draft
when the run has passed:

```sh
gh release edit v0.2.0-patched.1 --draft=false --latest
```

Run by hand (`gh workflow run build.yml`), the workflow leaves the image
as an artifact of the run and makes no release.

If the repository has the secrets `SIGN_P12` (a base64-encoded PKCS #12
file) and `SIGN_P12_PASSWORD`, the bundle is signed with that
certificate. macOS ties permissions such as Accessibility to the
signature, so releases signed with one certificate keep them across
updates. Without the secrets the bundle is signed ad hoc. The project's
releases are signed with a self-signed certificate that exists only as
those secrets. Its public half is `dist/release-signing.pem`:

```sh
codesign -d --extract-certificates /Applications/Underlay.app   # writes codesign0
openssl x509 -inform der -in codesign0 -noout -fingerprint -sha256
openssl x509 -in dist/release-signing.pem -noout -fingerprint -sha256
```

To have Apple notarize a build, sign it with a Developer ID and
`SIGN_RUNTIME=1`, which turns on the hardened runtime, then submit and
staple first the app and then the image:

```sh
SIGN_IDENTITY=<SHA-1> SIGN_RUNTIME=1 dist/bundle.sh ...
ditto -c -k --keepParent target/Underlay.app target/Underlay.zip
xcrun notarytool submit target/Underlay.zip --key KEY.p8 --key-id ID --issuer ISSUER --wait
xcrun stapler staple target/Underlay.app
dist/dmg.sh
codesign -s <SHA-1> --timestamp target/Underlay.dmg
xcrun notarytool submit target/Underlay.dmg --key KEY.p8 --key-id ID --issuer ISSUER --wait
xcrun stapler staple target/Underlay.dmg
```

The self-signed certificate cannot be used with `SIGN_RUNTIME`.

`dist/shaders.tar.zst` is the starter shader log that the workflow passes
to `dist/bundle.sh -s`.

`dist/release.sh [-n NOTES.md] [-d]` publishes a locally built
`target/Underlay.dmg` the same way. It requires a clean working tree
whose `HEAD` matches `origin/main`.

The website in `site/` is deployed to GitHub Pages by
`.github/workflows/pages.yml` on every push to `main`.

## Tests and checks

```sh
cargo test
cargo clippy --workspace --all-targets -- -D warnings
cargo fmt --all --check
```

On a Mac, check the encrypted-disk path against a disposable copy of a
cached Fedora base:

```sh
python3 guest/tests/encrypted-image.py base-fedora.img Image \
  builder.img unlock.img kit
```

The test copies the base into a new LUKS2 disk in the builder VM, presents
the disk again to ensure the builder rejects a nonblank target, then boots
`unlock.img` with the key and with the recovery passphrase, checks that
the root mapping and UUID are right, checks disk growth and confirms no
credential appeared on the console.

To check an upgrade, boot a disposable clone twice. The test verifies
the kit version and running agent on each boot, checks that a file
survived the upgrade and runs the normal platform checks. Both boots
use the same VMM. Omit `--upgrade-kernel` when the kernels match.

```sh
python3 tests/platform.py --distro fedora --kit NEW_KIT --kernel NEW_IMAGE \
  --upgrade-from OLD_KIT --upgrade-kernel OLD_IMAGE --suspend
```

`--suspend` holds the upgraded guest suspended past two minutes, resumes
it, then exercises suspend from Linux itself.

## Development options

### Environment variables

| Variable | Effect |
|---|---|
| `UNDERLAY_SUPPORT=DIR` | Uses DIR instead of `~/Library/Application Support/Underlay`, so a build can run beside an installed copy |
| `UNDERLAY_SSH_PORT=PORT` | Forwards a port on the Mac to the guest's SSH server |
| `UNDERLAY_EXEC=PATH` | Tells the `underlay` command which socket to use for a VM that was started by hand |
| `UNDERLAY_UI=FIFO` | Reads interface actions from a FIFO, one per line, for scripted testing (`Remote.swift`) |
| `UNDERLAY_ACCOUNT="NAME PASSWORD [DESKTOP] [HOST]"` | Skips onboarding with a first-run account (`Remote.swift`). `DESKTOP` is `plasma` (the default) or `console`/`none`; `HOST` sets the guest's host name. |
| `UNDERLAY_SYNTH=FIFO` | Reads synthetic two-finger scroll strokes from a FIFO, as `scroll SECONDS RATE_HZ SPEED_MM_S [JITTER_MS]`. Real touches suspend it for three seconds. |
| `UNDERLAY_INPUT_LOG=1` | Logs where pointer events are delivered and the trackpad's report rate |
| `UNDERLAY_CAMERA_LOG=1` | Logs one line of counts, gaps and per-frame CPU time when a camera capture session ends, as [benchmarking.md](benchmarking.md) describes |
| `UNDERLAY_TRACE_BRIDGE=1` | Logs every bridge message between the app and the guest's sessions |
| `UNDERLAY_PACE_EARLY_US`, `UNDERLAY_PACE_LEAD_US` | Tune when the guest is released relative to the display's vsync |

For example, `UNDERLAY_ACCOUNT="qa secret console"` creates a console-only
guest on first boot: `firstboot` skips `setup-desktop` and leaves the
account on tty1 instead of installing KDE Plasma. The onboarding window
itself always installs KDE Plasma.

Through `UNDERLAY_UI`, the FIFO action `onboard NAME PASSWORD
[plasma|console|none]` fills the first-run window and starts it. `plasma`
is the default; `console` or `none` skips `setup-desktop` and leaves the
account on tty1, as with `UNDERLAY_ACCOUNT`. For example, `onboard qa
secret console` starts a console-only machine from the FIFO.

### User defaults

These defaults can also be changed with
`defaults write <bundle id> KEY -bool YES` or `NO`:

| Key | Effect |
|---|---|
| `clipboard` | Disabled: no clipboard sharing in either direction |
| `followTimeZone` | Disabled: the guest keeps its own time zone |
| `noticesOnMac` | On by default: show Linux notifications while Underlay is inactive. Defaults only. |
| `noticesInLinux` | On by default: share visible Mac banners while Linux has focus. Requires Accessibility access. Defaults only. |
