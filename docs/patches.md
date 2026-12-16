# Patches

Underlay carries patches on four upstream projects. Each series is kept
under `patches/<project>/` or in the corresponding guest package and is
applied to the base listed below.

| Project | Base | Patches | Applied by |
|---|---|---|---|
| [libkrun](#libkrun) | `stable-1.19.x` at `9624b41` (v1.19.8) | 26 | `vendor/build.sh`, with `git am` |
| [virglrenderer](#virglrenderer) | `main` at `b3a13ac` | 3 | `vendor/build.sh`, with `git am` |
| [Mesa](#mesa-kosmickrisp) | `mesa-26.3.1` | 25 | `vendor/build.sh`, with `git apply` |
| [Guest Mesa](#guest-mesa-zink) | `26.3.1` | 1 | `guest/mesa/PKGBUILD` |
| [Linux](#linux-kernel) | Arch Linux ARM's `linux-aarch64` 7.3.8 | 7 | `guest/kernel/PKGBUILD` |

## libkrun

Built with `--no-default-features --features blk,net,gpu,input,snd` against the virglrenderer build
described below.

### Graphics and display

| Patch | Purpose |
|---|---|
| `0001` Map shm blobs | Maps the shared memory fd that upstream virglrenderer exports for a blob, and passes that address to `hv_vm_map`. |
| `0003` Handle `SET_SCANOUT_BLOB` | Allows blob resources to be scanned out. |
| `0004` Blob scanouts in place | Adds `KRUN_DISPLAY_FEATURE_BLOB_SCANOUT`. The display backend receives the blob's host memory directly and no longer gets a copy. |
| `0005` Display hot-plug | Adds `KRUN_DISPLAY_FEATURE_HOTPLUG`. The backend can connect, disconnect and change the mode of displays while the guest runs. |
| `0006` Present fence | Adds `KRUN_DISPLAY_FEATURE_PRESENT_FENCE`. The backend can hold the fence of a guest's flush until the frame is on screen, which allows the host's display to pace the guest. |
| `0007` 2D resources beside Venus | When virglrenderer runs Venus only, resources created with `RESOURCE_CREATE_3D` outside a context, such as dumb buffers and the console framebuffer, are handled by a 2D component. Without this the console never appears. |
| `0016` Keep 2D resources intact | A failed 2D transfer no longer leaves the resource unusable for every later transfer. |
| `0019` Physical display size | Refreshes the EDID when a replacement display has the same resolution but different physical dimensions. |
| `0020` Mirrored flushes | Track every pending scanout in a single descriptor and complete it once the last one is released. |

### Cursor

| Patch | Purpose |
|---|---|
| `0002` Accept cursor commands | `UPDATE_CURSOR` and `MOVE_CURSOR` return success and no longer cause a panic. |
| `0008` Cursor plane | Services the virtio-gpu cursor queue, which was never read, and adds `KRUN_DISPLAY_FEATURE_CURSOR` so the backend receives the cursor's image, hotspot and position. |
| `0014` Blob cursors | A cursor resource that is a blob has no dimensions of its own. It is treated as the 64×64 image the specification requires. |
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
| `0023` Worker waits | Respect finite and indefinite kqueue waits. Sleep idle input workers until events arrive. |
| `0025` Audio recovery | Report start errors, retain a usable stream state and reopen active streams on device changes or stalled callbacks. |
| `0026` Microphone access | Check permission on capture start and during route recovery. Release input on revocation. |

### Guest RAM on macOS

[`0028`](../patches/libkrun/0028-hvf-account-for-guest-ram-once.patch) uses
`hv_vm_allocate` for guest RAM at boot and for replacement blocks when
Linux reports free pages. This corrects [double accounting in the process
footprint](https://github.com/libkrun/libkrun/issues/938) when both the
host and the guest touch a page. The change leaves the VM's RAM size,
firmware and GPU mappings alone. Resident memory can still include both
mappings. A smaller footprint alone does not demonstrate physical savings.

Adapted from [thorinf's Steamac patch](https://github.com/fxgl/steamac/blob/82976cf1ccc9bc8444e8c585bbbd5fc8dadd029c/host/libkrun/patches/0024-hvf-use-hypervisor-backed-guest-ram.patch)
under Apache-2.0. On Apple Silicon run `tests/guest-ram.sh` after fetching
the vendor sources. It applies the series in a temporary directory, tests
the balloon and VMM, then runs the signed footprint check in its own
process. The check writes the same 64 MiB from the host and a small ARM64
guest, then repeats after block replacement.

### Other

| Patch | Purpose |
|---|---|
| `0010` Power button | The shutdown button sends `KEY_POWER` and not `KEY_RESTART`, so a guest that is asked to shut down powers off. |
| `0017` Cacheable shares | Adds `krun_set_virtiofs_simplified_owner`. A simplified share's files have one fixed owner, which allows the guest to cache attributes for a second and to keep cached pages of unchanged files. |
| `0029` GPU test build | Removes the obsolete `DisplayBackendConfig` import so the VMM tests compile with the same GPU features as Underlay. Runtime behaviour is unchanged. |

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
| `0003` Preserve explicit row pitch | For KosmicKrisp, Venus forwards the producer’s single-plane linear dma-buf layout through image creation and memory queries. Other drivers retain the existing linear tiling translation. Pair with Mesa `0011`. |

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
| `0011` Padded linear images | Validates the row pitch from virglrenderer `0003` and uses it for the Metal texture, memory requirements and subresource layout. This prevents a 740-pixel Chromium window with 3,072-byte rows from being read as 2,960-byte rows. See the [row pitch tests](../tests/mesa/README.md). |
| `0013` Preserve push descriptors | Gives internal blits and resolves private descriptor storage so the next draw still samples the application’s texture. The [pixel tests](../tests/mesa/README.md#push-descriptors-across-internal-transfers) cover pending and uploaded descriptors. Adapted from [Steamac 0122](https://github.com/fxgl/steamac/blob/82976cf1ccc9bc8444e8c585bbbd5fc8dadd029c/host/kosmickrisp/patches/0122-kk-isolate-meta-push-descriptors.patch). |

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
| `0010` Pipeline completion | Publish one compilation result to all waiting command buffers and stop recording on failure | [Concurrent draw regression test](../tests/mesa/README.md) |
| `0008` Compile counters | Exposes counts of pipelines compiled and draws that waited to the host process, for the app's frame statistics | — |
| `0012` Translated shader cache | Reuses precompiled NIR and translated MSL in memory and on disk. Invalid entries are rebuilt. Adapted from [Steamac 0054, 0055 and 0076](https://github.com/fxgl/steamac/tree/82976cf1ccc9bc8444e8c585bbbd5fc8dadd029c/host/kosmickrisp/patches). | [Reuse, corruption and concurrency tests](../tests/mesa/cache.md) |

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

Underlay's repository takes priority over Arch's for `mesa`. Keep the guest
package current with Arch Linux ARM's Mesa and LLVM updates. Arch still
supplies `vulkan-virtio`. Once stock Mesa passes both checks, remove the
guest Mesa package and replace the `underlay-zink` dependency with `mesa`.

## Linux kernel

`guest/kernel` is Arch Linux ARM's `linux-aarch64` recipe, packaged as
`linux-underlay`, with `underlay.config` merged over its configuration.

Linux 7.2 or later is required. `VIRTIO_GPU_F_BLOB_ALIGNMENT` makes the
guest align host-visible blobs to the 16 KiB pages that
Hypervisor.framework maps. Without it, `hv_vm_map` fails.

| Patch | Purpose | Enabled by |
|---|---|---|
| `0101` Host-paced page flips | Fences each flush of a blob primary plane and sends the page flip event when the host signals the fence, in place of the DRM vblank timer | `virtio_gpu.host_vblank=1` |
| `0102` Cursor plane for every compositor | Omits `DRIVER_CURSOR_HOTSPOT`, so atomic compositors that do not set the hotspot capability are still offered the cursor plane | `virtio_gpu.cursor_hotspot=0` |
| `0103` Power supplies | Adds the `underlay_power` module: a mains supply `AC` and a battery `BAT0` whose state root writes through sysfs | Module load |
| `0104` Damage across page flips | Recomputes `ignore_damage_clips` on each plane check. Previously it stayed set after the first flip, so every flush covered the whole plane. | Always |
| `0105` Additional scanout formats | The primary plane accepts ARGB8888, XBGR8888 and ABGR8888 in addition to XRGB8888, which allows direct scanout of a full-screen client's buffer | Always |
| `0106` Blob sizes rounded up | A blob whose size is not a multiple of the host's alignment (the Mac's 16K pages) is rounded up instead of refused with `EINVAL`. Mesa aligns its requests since 26.2; a guest with an older Mesa, such as Debian 13, otherwise has no Vulkan. | Always |
| `0107` Host-paced flip timestamps | Stamps the flip event at the guest fence callback instead of using the previous guest timer tick. | `virtio_gpu.host_vblank=1` |

Patches `0001` to `0005` in the same directory come from Arch Linux ARM's
recipe and are not part of Underlay.

## Guest environment

The guest sets the following environment variables for every login.

| Variable | Value | Reason |
|---|---|---|
| `MESA_LOADER_DRIVER_OVERRIDE` | `zink` | Selects Zink for OpenGL |
| `MESA_GL_VERSION_OVERRIDE` | `4.6` | Transform feedback alone does not give Zink all the features required for GL 4.6 and GLES 3.2 |
| `MESA_GLES_VERSION_OVERRIDE` | `3.2` | As above |
| `MESA_GLSL_VERSION_OVERRIDE` | `460` | As above |
| `VN_PERF` | `no_async_present` | Venus otherwise presents on a separate thread and drops presents after one failure, which left Qt Quick applications without a window if their first frame coincided with a resize |

One Venus option is set in a Mesa configuration file instead,
`/usr/share/drirc.d/50-underlay-venus.conf`, because Mesa prints a notice on
stderr from every program for an option set through the environment.

| Option | Value | Reason |
|---|---|---|
| `venus_implicit_fencing` | `true` | Venus otherwise holds `vkGetSemaphoreFdKHR` until the host has finished the batch. Zink calls it after every submit that touched a shared buffer, which kept Chromium's default WebGL renderer at 68 FPS at 5,000 draws a frame on an M4 Pro, against 98 with the option set. |
