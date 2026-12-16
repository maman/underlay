# Building

This document covers building Underlay from source: the host components
on a Mac, the guest packages on Arch Linux (aarch64), and the app bundle
that combines them.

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

- A machine running Arch Linux (aarch64) with `base-devel`. An existing
  Underlay guest works.

## Host components

`underlayd` links three native libraries that are built from upstream
sources with this project's patches applied. The script fetches each
project at a pinned commit. The first build takes about ten minutes.

```sh
vendor/build.sh           # libkrun, virglrenderer and KosmicKrisp into target/vendor/
vendor/build.sh libkrun   # rebuild one of them after changing its patches
```

The libkrun build also builds its EFI firmware from the pinned EDK2 source,
with `patches/edk2` applied. Krun's EFI uses the physical timer because HVF's
virtual timer stalls firmware running at EL2 with nested virtualization
([Apple FB21649319](https://lists.nongnu.org/archive/html/qemu-devel/2026-04/msg05889.html)).
The build embeds `target/vendor/prefix/share/underlay/KRUN_EFI.fd` through
`KRUN_EDK2_BINARY_PATH`, rather than libkrun's bundled firmware. To rebuild
only the firmware, run `vendor/build.sh edk2`; rebuild libkrun afterward to
embed it in the library.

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
    --disk disk.img --net gvproxy.sock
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
| `--pack-image` | Compresses a disk image with LZFSE for inclusion in a bundle |

| `underlayd` option | Effect |
|---|---|
| `--kernel Image [--initrd FILE]` | Boots a kernel directly instead of through the firmware |
| `--pace guest` | Uses the guest's own vblank timer instead of host pacing |
| `--share-owner UID:GID` | Sets the owner that shared files have in the guest |
| `--disk-key-file FILE`, `--disk-pass-file FILE` | Answers disk unlock requests without the app |

An ad hoc signed build is a new application to macOS each time it is
rebuilt, so the Accessibility permission has to be granted again after
each build.

## Guest packages

Build the guest packages with `makepkg` on Arch Linux (aarch64). Underlay
uses Arch Linux Ports' community-run, unofficial aarch64 repository, built
from upstream Arch's own PKGBUILDs; its packages require ARMv8.2 or newer,
which every Apple silicon Mac meets. Build the sandbox drivers in Ubuntu
24.04 first so they link against the libraries available in core24. Run
each command from the repository root:

```sh
(cd guest/kernel && makepkg -s)          # linux-underlay
(cd guest/mesa && makepkg -s)            # mesa with patched Zink
(cd guest/underlay-agent && makepkg -s)  # underlay-agent, built from the workspace
docker run --rm -v "$PWD":/src:ro -v "$PWD/guest/underlay-guest":/out \
    ubuntu:24.04 /src/guest/build.sh sandbox
(cd guest/underlay-guest && makepkg --nodeps)
```

The kernel build also produces the `Image` file that the image builder
boots.

The package build also includes the disabled-by-default
[KWin pointer integration](pointer.md). To build it separately,
run `(cd guest/underlay-pointer && makepkg -s)`.

## Disk images

macOS cannot write ext4 or chroot into a Linux tree, so images are built
inside a VM. The builder is a small initramfs made on Arch Linux
(aarch64):

```sh
# On Arch Linux (aarch64), with linux-underlay, dosfstools and gnupg installed:
guest/image/make-builder.sh builder.img
```

With the kernel's `Image`, `builder.img` and a directory that contains
the built packages, an image can be built on the Mac:

```sh
dist/build-image.sh -k Image -i builder.img -p pkgs/ -o disk.img [-c image.conf]
```

`image.conf` sets the host name, an account, additional packages or a
root SSH key. The available settings are listed at the top of
`guest/image/build-image.sh`. An image built with an SSH key has sshd
enabled. Images built by the app do not.

`builder.img` needs rebuilding only for a new kernel or a change to its
initcpio hooks. The build script itself is taken from the checkout on
each run.

## App bundle

```sh
dist/bundle.sh -k Image -b builder.img -p pkgs   # target/Underlay.app, about 160 MB
dist/bundle.sh -i disk.img -p pkgs               # with a finished image inside, about 630 MB
dist/dmg.sh                                      # target/Underlay.dmg
```

The bundle contains:

- the app
- `underlayd`, `gvproxy` and the `underlay` command as helpers
- the vendored libraries and every non-system library they load, with
  install names rewritten to `@rpath`
- the Vulkan driver manifest
- the guest packages as a pacman repository, generated by `dist/repo.py`
- either the image builder (`-k` and `-b`) or a compressed disk image
  (`-i`)

`-s DIR` adds a starter shader log, which lets a new installation warm
Metal's shader cache before the desktop starts.

## Releases

Releases are built by `.github/workflows/build.yml` on GitHub's runners,
from the repository alone:

1. On Linux (arm64), `guest/build.sh` builds the kernel, the guest
   packages and the image builder in an Arch Linux (aarch64) container
   made from Arch Linux Ports' bootstrap tarball, with the sandbox
   drivers built separately in Ubuntu 24.04. The kernel package is cached
   until `guest/kernel` changes.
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

On an EL2-capable Mac, check EFI boot against a powered-off Underlay disk:

```sh
dist/test-efi.sh target/release/underlayd /path/to/disk.img \
  target/vendor/prefix/share/vulkan/icd.d/kosmickrisp_mesa_icd.aarch64.json
```

The test boots APFS clones with and without `--nested`. Each must reach the
Linux disk-unlock request or guest-agent connection within 30 seconds. It
rejects a fallback to non-nested mode, supplies no disk keys, and stops each
VM before removing its clone. Logs remain under `target/efi-test.*`.
This checks the EFI-to-Linux handoff; a full boot and a KVM guest still need
separate runtime checks.

To check an upgrade, boot a disposable clone twice. The test verifies
the kit version and running agent on each boot, checks that a file
survived the upgrade and runs the normal platform checks. Both boots
use the same VMM. Omit `--upgrade-kernel` when the kernels match.

```sh
python3 tests/platform.py --distro debian --kit NEW_KIT --kernel NEW_IMAGE \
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
| `UNDERLAY_SYNTH=FIFO` | Reads synthetic two-finger scroll strokes from a FIFO, as `scroll SECONDS RATE_HZ SPEED_MM_S [JITTER_MS]`. Real touches suspend it for three seconds. |
| `UNDERLAY_INPUT_LOG=1` | Logs where pointer events are delivered and the trackpad's report rate |
| `UNDERLAY_CAMERA_LOG=1` | Logs one line of counts, gaps and per-frame CPU time when a camera capture session ends, as [benchmarking.md](benchmarking.md) describes |
| `UNDERLAY_TRACE_BRIDGE=1` | Logs every bridge message between the app and the guest's sessions |
| `UNDERLAY_PACE_EARLY_US`, `UNDERLAY_PACE_LEAD_US` | Tune when the guest is released relative to the display's vsync |

### User defaults

Settings that have no control in the app can be changed with
`defaults write <bundle id> KEY -bool NO`:

| Key | Effect when disabled |
|---|---|
| `clipboard` | Disables clipboard sharing in both directions |
| `followTimeZone` | The guest keeps its own time zone |
| `followScrolling` | The guest keeps its own scrolling direction |
