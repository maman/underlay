# Patches

Underlay carries patches on four upstream projects. Each series is kept
under `patches/<project>/` or in the corresponding guest package and is
applied to the base listed below.

| Project | Base | Patches | Applied by |
|---|---|---|---|
| [libkrun](#libkrun) | `stable-1.19.x` at `9624b41` (v1.19.8) | 22 | `vendor/build.sh`, with `git am` |
| [virglrenderer](#virglrenderer) | `main` at `b3a13ac` | 2 | `vendor/build.sh`, with `git am` |
| [Mesa](#mesa-kosmickrisp) | `mesa-26.3.1` | 24 | `vendor/build.sh`, with `git apply` |
| [Guest Mesa](#guest-mesa-zink) | `26.3.1` | 1 native, 2 sandbox | `guest/mesa/underlay-graphics.spec`, `guest/build.sh sandbox`, `guest/build.sh fedora` |
| [Linux](#linux-kernel) | `linux-7.3` with the 7.3.8 stable patch and the base config | 7 + camera | `guest/kernel/linux-underlay.spec` |

## libkrun

Built without EFI (`--no-default-features --features blk,net,gpu,input,snd`)
against the virglrenderer build described below. The app boots Underlay's
kernel directly.

### Graphics and display

| Patch | Purpose |
|---|---|
| `0001` Map shm blobs | Maps the shared memory fd that upstream virglrenderer exports for a blob, and passes that address to `hv_vm_map`. |
| `0003` Handle `SET_SCANOUT_BLOB` | Allows blob resources to be scanned out. |
| `0004` Blob scanouts in place | Adds `KRUN_DISPLAY_FEATURE_BLOB_SCANOUT`. The display backend receives the blob's host memory directly and no longer gets a copy. |
| `0005` Display hot-plug | Adds `KRUN_DISPLAY_FEATURE_HOTPLUG`. The backend can connect, disconnect and change the mode of displays while the guest runs. |
| `0006` Present fence | Adds `KRUN_DISPLAY_FEATURE_PRESENT_FENCE`. The backend can hold the fence of a guest's flush until the frame is on screen, which allows the host's display to pace the guest. |
| `0007` 2D resources beside Venus | When virglrenderer runs Venus only, resources created with `RESOURCE_CREATE_3D` outside a context, such as dumb buffers and the console framebuffer, are handled by a 2D component. Without this the console never appears. |
| `0019` Display physical size | A display whose resolution stays the same but whose size changes now counts as changed, so the guest is told and reads the new EDID, from which desktops choose a scale. |
| `0016` Keep 2D resources intact | A failed 2D transfer no longer leaves the resource unusable for every later transfer. |

### Cursor

| Patch | Purpose |
|---|---|
| `0002` Accept cursor commands | `UPDATE_CURSOR` and `MOVE_CURSOR` return success and no longer cause a panic. |
| `0008` Cursor plane | Services the virtio-gpu cursor queue, which was never read, and adds `KRUN_DISPLAY_FEATURE_CURSOR` so the backend receives the cursor's image, hotspot and position. |
| `0014` Blob cursors | A cursor resource that is a blob has no dimensions of its own. Recognize the packed 128×128 BGRA plane by its byte count, otherwise use the standard 64×64 size. |
| `0015` Fenced cursor transfers | A fenced transfer on context 0 is answered with the command's own response and not with an error that the guest logs on every cursor change. |

### Networking

| Patch | Purpose |
|---|---|
| `0009` Tolerate a missing proxy | A frame that cannot be sent because the proxy has exited is dropped, so the guest's transmit queue does not stall. The backend reconnects when the proxy restarts. |
| `0011` Start without the proxy | The backend opens unconnected if the proxy is not yet listening and connects on the guest's first frame. Previously, activation failed and the guest hung. |

### Sound

| Patch | Purpose |
|---|---|
| `0012` Core Audio playback | Adds a Core Audio backend to virtio-snd, which previously had only a PipeWire backend that does not build on macOS. |
| `0013` Core Audio capture | Records from the Mac's default input through an audio queue that exists only while the guest is recording. |
| `0018` Late PCM buffers | A buffer the guest queued before its stream stopped, and that is handled after, is returned unused. It used to end the sound worker, and the guest had no audio until the VM was started again. |

### Other

| Patch | Purpose |
|---|---|
| `0010` Power button | The shutdown button sends `KEY_POWER` and not `KEY_RESTART`, so a guest that is asked to shut down powers off. |
| `0017` Cacheable shares | Adds `krun_set_virtiofs_simplified_owner`. A simplified share's files have one fixed owner, which allows the guest to cache attributes for a second and to keep cached pages of unchanged files. |
| `0020` Read-only DAX windows | Upstream's `6c7b5d4`, which is newer than `stable-1.19.x`. The hypervisor maps no shared mapping of a file opened read-only into a guest, so a guest that mapped a file of a share without write access faulted on its first read. Such a file is opened for writing on the Mac and mapped into the guest without write access. |
| `0021` No spin after a guest's close | Upstream's `801d948`, also newer than `stable-1.19.x`. When the guest closed a connection to a socket on the Mac, the socket stayed polled and reported end-of-file on every poll, so the vsock thread ran in a loop for the five seconds until the connection was dropped. The socket is no longer polled once the guest has closed both directions. |
| `0022` An answer to the last request of an unmount | libkrun answered `FUSE_DESTROY`, the last request of an unmount, with no bytes, and the guest's kernel, which needs a reply header on every answer, logged `virtio-fs: response too short (0)` at every unmount of a share. It is now answered with a header and no error, as libfuse answers it. |

### Renderer flags

`underlayd` initialises virglrenderer with:

```
VIRGLRENDERER_VENUS | VIRGLRENDERER_NO_VIRGL | VIRGLRENDERER_RENDER_SERVER |
VIRGLRENDERER_THREAD_SYNC | VIRGLRENDERER_USE_ASYNC_FENCE_CB
```

`THREAD_SYNC` is required. Without it, upstream creates neither a fence
eventfd nor a sync thread, and the guest waits on fences indefinitely.

## virglrenderer

Built with `-Dvenus=true -Dvrend=false -Drender-server-mode=thread`.
Meson needs a Python installation that has `mako`.

| Patch | Purpose |
|---|---|
| `0001` LINEAR dma-bufs on macOS | Emulates fd and dma-buf external memory and LINEAR-only DRM format modifiers on top of shared memory imported through `VK_EXT_external_memory_host`. See [design.md](design.md#vulkan-through-venus-and-kosmickrisp). |
| `0002` Mappable memory stays device local | Upstream moves the first memory type to index 1 behind a device-local-only type 0, and takes `DEVICE_LOCAL` off it. On a Mac that leaves no memory that is both device local and host visible, so Zink falls back to type 0 for memory it maps, and the map fails. Firefox crashed on start. |

## Mesa (KosmicKrisp)

Only KosmicKrisp is built:

```
-Dvulkan-drivers=kosmickrisp -Dgallium-drivers= -Dopengl=false -Degl=disabled
-Dglx=disabled -Dgbm=disabled -Dplatforms= -Dllvm=enabled
```

### Correctness

| Patch | Purpose |
|---|---|
| `0000` Transform feedback | Carries the driver changes from [Mesa !44928](https://gitlab.freedesktop.org/mesa/mesa/-/merge_requests/44928) at `310d5a2`. KosmicKrisp uses Mesa's Poly geometry shader emulation to capture vertex outputs, track offsets and answer stream queries. |
| `0001` Linear colour attachments | Allows colour attachments on linear images and rejects input attachments on them instead. |
| `0012` Native RGB texel buffers | Backports [Mesa e287c76e](https://gitlab.freedesktop.org/mesa/mesa/-/commit/e287c76e6b3cb9fe14ad1c5e9a6b0ed0f8c1ec03) for Apple GPU family 11 and newer. |
| `0013` Packed RGB32 reads | On earlier GPUs, reads three 32-bit components directly at a 12-byte stride. Uniform texel descriptors grow to 16 bytes with 8-byte alignment. Family 11+ keeps the original 8-byte descriptors and native shader path. |
| `0014` Custom border colours | Enables KosmicKrisp's experimental `custom_border` implementation by default. Venus can then expose `VK_EXT_custom_border_color` and `VK_EXT_border_color_swizzle` to Zink. |

Mesa 26.3.1 has no geometry shaders in KosmicKrisp, and `0000` is written
against Mesa's `main`. The nine `0000-backport` patches are the commits of
`main` it needs, applied in their order there:

| Patches | Commits of `main` | Purpose |
|---|---|---|
| `01` to `06` | `9a40f0c`, `5c14578`, `531e208`, `d9d36e7`, `2d817e5`, `14f59d0` | Geometry shaders through Poly, and adjacency topologies without one. |
| `07` | `a8ea655` | Workaround 19, for compute dispatches on M1 and M2. `0000` passes it to each shader it compiles. |
| `08`, `09` | `e06eb32`, `2768560` | The barriers `0000` places between its compute passes. |

`07` and `09` differ from their commits where 26.3.1 lacks the code around
them. Each file's header says how. Drop every `0000` patch when updating to
a revision that includes transform feedback.
To check the full path, boot the guest with the rebuilt host. Check that
`vulkaninfo` reports `VK_EXT_transform_feedback` and `transformFeedback = true`
on Venus. Run `/usr/bin/chromium` with a fresh profile and no GPU flags.
On the ANGLE OpenGL renderer backed by Zink, WebGL2
must expose at least four separate attributes and read back the captured
values in both separate and interleaved modes. The ANGLE Vulkan renderer
emulates capture independently, so a pass there does not test this patch.

Check `TRANSFORM_FEEDBACK_PRIMITIVES_WRITTEN` on the **first** capture in a
fresh context. Draw three points, pause capture for one point, then resume
and draw two more. Expect five records in each of four separate buffers and
a count of five. Repeat in fresh Chromium and Electron processes without
`ZINK_DEBUG`. Later captures can pass even when the first one fails.

### RGB32 texture buffers

Zink needs all three RGB32 formats for `ARB_texture_buffer_object_rgb32`
and `OES_texture_buffer`. Without them Mesa cannot report GL 4.0 or GLES
3.2 on its own. On an M4 Pro with patches `0012` and `0013`, Zink on Venus
reported GL 4.6 Core, GLSL 4.60, GLES 3.2 and GLSL ES 3.20 without version
overrides.

Run the shared compute shader through Vulkan and OpenGL in the guest with
`glslang`, Vulkan headers, the Vulkan loader and libglvnd installed:

```sh
cd guest/mesa
out=$(mktemp -d)
glslangValidator -V rgb32.comp --vn rgb32 -o "$out/rgb32-spv.h"
cc -I"$out" rgb32.c -lvulkan -lEGL -lGL -o "$out/rgb32"
EGL_PLATFORM=surfaceless "$out/rgb32"
```

The default run requires Venus with KosmicKrisp as its underlying Vulkan
driver. It checks that Zink reports the same device name and the KosmicKrisp
driver ID. For a software reference run, pass `--reference` to the executable.
That mode still requires Zink, but does not verify the Underlay stack.

Both runs check nonzero offsets, unequal view sizes, source updates and
swapping RGB32 and RGBA32 views in a dynamically indexed array. Vulkan
also checks nonuniform indexing within a workgroup, transfer writes and
`robustBufferAccess2` at both ends of the view. OpenGL checks the pixel
produced by vertex and fragment shader fetches.

### Custom border colours

Mesa 26.3.1 gates both extensions behind the same host flag. KosmicKrisp
samples with black and white borders and combines the results in the shader.
Its experimental path skips shadow samplers. To check ordinary sampling,
run this in the guest and confirm the renderer names Venus and KosmicKrisp:

```sh
out=$(mktemp -d)
cc guest/mesa/border.c -lEGL -lGL -o "$out/border"
EGL_PLATFORM=surfaceless "$out/border"
```

The test checks a floating-point border, a half-filtered edge, the centre
texel and an unsigned integer border. Zink should print no missing-feature
warning.

### Draw performance

| Patch | Purpose |
|---|---|
| `0002` Unroll ahead of the render pass | Moves independent direct draw unrolls before the render pass. Indirect, adjacency, tessellation and geometry draws, including transform feedback, retain Mesa's dispatch order. |
| `0003` Parallel unrolls | Publishes the independent unrolls with one barrier at the end of the compute encoder. |
| `0010` Upload only the push set in use | Uploads the bytes a push descriptor set's layout uses instead of the whole fixed-size set on every draw that changes it. Zink pushes a set per draw. |
| `0011` Keep a frame of upload chunks | Raises the free 128 KiB upload chunks a command pool keeps from 32 to 256, so that a frame of several thousand draws reuses them instead of allocating Metal heaps. A pool holds at most 32 MiB this way, up from 4 MiB. |

On an M4 Pro at 10,000 WebGL draws a frame, Chromium's default renderer
reaches 64 FPS with `0010` and 68 FPS with both, up from 53. The ANGLE
Vulkan renderer does not push descriptors; `0011` takes it from 76 to 81 FPS.

### Shader compilation

| Patch | Purpose | Measured effect |
|---|---|---|
| `0004` Compile as MSL 4.0 first | Tries MSL 4.0 before the version the OS offers | A page's largest shaders compile in 48 ms, down from 118 ms |
| `0007` Compile as MSL 2.4 first | Tries MSL 2.4 before newer versions. 394 of 400 logged shaders compile as 2.4. | A sampling fragment shader compiles in 12 ms, down from 42 ms |
| `0006` Compile on a thread pool | Compiles a pipeline's libraries and render state on four worker threads, and waits only where a draw first uses the pipeline | Loading a shader-heavy page cold: 2.5 to 2.7 s waiting at draws, down from 6.6 s on the context's thread |
| `0005` Log compiled shaders | With `MESA_KK_SHADER_LOG=DIR`, writes each compiled MSL source to a directory, so that `underlayd` can compile them again at start | — |
| `0009` Log render pipelines | Also logs each render pipeline with its state, so that a pipeline seen before costs a cache hit | 0.6 ms median, down from about 8 ms |
| `0008` Compile counters | Exposes counts of pipelines compiled and draws that waited to the host process, for the app's frame statistics | — |

The thread pool can be tuned with `MESA_KK_COMPILE_THREADS` and observed
with `MESA_KK_COMPILE_LOG=1`. `MESA_KK_MSL_FIRST` selects a different
first version.

## Guest Mesa (Zink)

When Zink emulates multisampled rendering to a texture, it can blit existing
pixels into the attachment while starting a render pass. This suspends the
query that Zink just started. Patch `0001` makes `zink_batch_rp` resume any
queries still suspended after setup when queries are enabled. It keeps
render-pass tracking and the early query start intact.

Run this in the guest to exercise the first draw without a browser:

```sh
cc guest/mesa/xfb-query.c -lEGL -lGLESv2 -o xfb-query
EGL_PLATFORM=surfaceless ./xfb-query
```

Stock Zink 26.3.1 captures all five values but counts only the two points
after resume. Expect `Captured five points, query reported 5` with the patch.

The guest runs Fedora 45. `guest/build.sh fedora` builds Mesa 26.3.1 with
these Zink patches in a Fedora 45 arm64 container as the `underlay-graphics`
RPM, which the guest kit overlays after Fedora's own Mesa packages. The
Fedora cloud image keeps its own Mesa packages for their dependencies,
while `dnf` excludes `mesa-*` so desktop installation cannot replace the
overlay. Fedora's `mesa-vulkan-drivers` also installs its Asahi Vulkan
manifest. Mesa's Asahi driver claims the guest's virtio-gpu render node as
an Asahi native context, fails to open it and prints `could not connect vdrm`
and `Error opening virtio-gpu device for Asahi native context` on every
Vulkan initialization, including EGL through Zink. The guest kit removes
`/usr/share/vulkan/icd.d/asahi_icd*.json`; Venus and Lavapipe stay
available. Keep the patch series and `guest/mesa/underlay-graphics.spec`
current; once stock Fedora Mesa passes both checks, remove the overlay.

## Linux kernel

`guest/kernel/linux-underlay.spec` builds the pinned Linux 7.3 source with
the 7.3.8 stable patch as the `linux-underlay` Fedora RPM, booted directly
by the app for the Fedora guest, with `underlay.config` merged over the base
configuration. The merged config keeps virtio-blk, btrfs (including zstd
decompression), ext4, EFI/GPT partition parsing and the LUKS crypto modules
available so Fedora's cloud image and encrypted disks boot without a
guest-generated initramfs.

Linux 7.2 or later is required. `VIRTIO_GPU_F_BLOB_ALIGNMENT` makes the
guest align host-visible blobs to the 16 KiB pages that
Hypervisor.framework maps. Without it, `hv_vm_map` fails.

| Patch | Purpose | Enabled by |
|---|---|---|
| `0101` Host-paced page flips | Fences each flush of a blob primary plane and sends the page flip event when the host signals the fence, in place of the DRM vblank timer | `virtio_gpu.host_vblank=1` |
| `0102` Cursor plane for every compositor | Offers a 128×128 cursor plane for scaled desktops. The hotspot properties are available but optional, so compositors that do not set the capability still see the plane. | `virtio_gpu.cursor_hotspot=0` |
| `0103` Power supplies | Adds the `underlay_power` module: a mains supply `AC` and a battery `BAT0` whose state root writes through sysfs | Module load |
| `0104` Damage across page flips | Recomputes `ignore_damage_clips` on each plane check. Previously it stayed set after the first flip, so every flush covered the whole plane. | Always |
| `0105` Additional scanout formats | The primary plane accepts ARGB8888, XBGR8888 and ABGR8888 in addition to XRGB8888, which allows direct scanout of a full-screen client's buffer | Always |
| `0106` Blob sizes rounded up | A blob whose size is not a multiple of the host's alignment (the Mac's 16K pages) is rounded up instead of refused with `EINVAL`. Mesa aligns its requests since 26.2; a guest with an older Mesa, such as Debian 13, otherwise has no Vulkan. | Always |

Patches `0001` to `0005` in the same directory come from Arch Linux ARM's
recipe and are not part of Underlay.

Two things in the package serve the camera. The kernel spec applies
`0108-v4l2loopback-wait-for-a-fresh-camera-frame.patch` to the
`v4l2loopback` source and builds the module against the same kernel, so
the module always matches it. `underlay.config` switches on memory
hotplug and DAX for FUSE, without which the guest cannot mount the
camera's share with `dax`.

## Guest environment

The guest configures Mesa in `/usr/share/drirc.d/50-underlay-venus.conf`.
It needs no Mesa or Venus environment overrides. On Mesa 26.3.1, implicit
fencing also makes `vn_QueuePresentKHR` present on the calling thread.
This avoids dropping the next frame after a failed present during a resize,
which could leave Qt Quick applications without a window.

| Option | Value | Reason |
|---|---|---|
| `dri_driver` | `zink` | The loader selects Zink only for the `virtio_gpu` kernel driver. |
| `venus_implicit_fencing` | `true` | Venus otherwise holds `vkGetSemaphoreFdKHR` until the host has finished the batch. Zink calls it after every submit that touched a shared buffer, which kept Chromium's default WebGL renderer at 68 FPS at 5,000 draws a frame on an M4 Pro, against 98 with the option set. |

## Flatpak and Snap

`underlay-guest` ships Mesa for aarch64 sandboxes. Installing an app
doesn't require a guest SDK, a driver build or a login script. The app
still needs permission to use the GPU. Underlay doesn't grant permissions,
install either package manager or change an app's runtime.

Neither runtime reliably reads the guest's `/usr/share/drirc.d`. The
sandbox build compiles the same file into Mesa with `-Dxmlconfig=disabled`.
Patch `0002` preserves `kernel_driver` in Mesa's static configuration.
Without it, the loader rule would select Zink even on an unrelated device.
The native build still reads drirc at runtime.

### Flatpak

Flathub's aarch64 `GL.default` for Freedesktop 25.08 lacks Venus.
[Flatpak](https://docs.flatpak.org/en/latest/extension.html) enables `host`
by default. Its `org.freedesktop.Platform.GL.host/aarch64/1.4` extension
supplies Venus, EGL, GLX and the GBM backend ahead of `GL.default` for
runtimes that list this branch. Apps need `dri` access. After upgrading
from the old setup, start a fresh login so the old `FLATPAK_GL_DRIVERS`
value no longer excludes `host`.

To repeat the [RGB32 test](#rgb32-texture-buffers) inside Freedesktop
25.08, run these commands from the same shell and directory as that test:

```sh
cp rgb32.comp "$out/"
flatpak run --device=dri --filesystem="$out:ro" --cwd="$out" \
    --env=EGL_PLATFORM=surfaceless --command="$out/rgb32" org.freedesktop.Platform//25.08
```

Flatpak merges Vulkan manifests by filename. `GL.host` publishes its one
Venus manifest as `asahi_icd.aarch64.json`, so the loader never probes
`GL.default`'s Asahi driver for a native context the VM cannot provide.
The library path in the manifest selects Venus. Other drivers, including
Lavapipe, remain available. Check that both RGB32 tests pass without
`could not connect vdrm` or `Error opening virtio-gpu device for Asahi native context`.

### Snap

[Canonical's `gpu-2404` provider](https://github.com/canonical/mesa-2404)
already includes a Venus manifest. Adding another could enumerate one GPU
twice. Its wrapper searches `/var/lib/snapd/lib/glvnd/egl_vendor.d` first,
so the Underlay manifest names the absolute path to the matching EGL
library. GBM tries `virtio_gpu_gbm.so` before the generic backend. GLX and
Vulkan library order depends on the app's command chain.

This path targets core24 apps connected to `opengl` and `gpu-2404` that
use the provider wrapper. Snaps that bundle their own drivers or bypass
host discovery can still select software rendering. A provider test alone
doesn't verify snapd confinement. The guest kernel has AppArmor disabled.
