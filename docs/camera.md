# Camera sharing

Open a machine's **Sharing** tab and turn on **Share the Mac's camera**.
You can do this while the machine is off. Use **Permissions** above the
switch to grant macOS access. Choose Automatic or pin a built-in, external
or Continuity camera. The pin belongs to the Mac; consent belongs to each
installation. Copies and newly created machines start with sharing off.
Linux sees the Mac camera's name on `/dev/video63`.

Any process allowed to open that device, including guest root, can request
video while sharing is enabled. Capture starts only when a Linux app streams.
Turning sharing off, suspending, sleeping or switching users stops capture.
Permission revocation clears consent; restoring permission requires a new
opt-in. Custom command-line launches do not receive a camera connection.

## Transport

The app's `CameraMachine` coordinates capture, permission, device changes
and reconnects. `CameraSharing` keeps the library's per-installation consent
and gates this camera, rather than starting the old Webcam capture relay.

`underlayd --camera PATH --camera-share DIR` exposes a private socket to
the agent's privileged vsock port 1005 and a read-only virtio-fs DAX share.
The app verifies the socket peer is its own helper before exchanging control
messages. Pixels do not travel over vsock: the app writes an I420 frame and
sequence number into a 2 MiB file; the Rust agent maps it read-only and copies
the requested frame into v4l2loopback. The GPU window gives up the camera's
address space so the total remains unchanged. Stopping clears the frame file
and guest buffers. A guest suspend waits for blanking before notifying the Mac.

## Guest requirements

The same guest kit supports Arch and imported distributions. It supplies the
Rust agent, udev rule and separately built v4l2loopback module matching the
bundled kernel. The kernel enables memory hotplug, device memory and FUSE DAX.
Check the agent journal, `uname -r` and `modinfo -F vermagic v4l2loopback` when
sharing is unavailable. The agent uses `modprobe`, udev and virtio-fs; the old
`underlay-webcam.socket` and C receiver are no longer packaged or started.
Kit and package upgrades disable the old relay.

Keep `_kernel` in `guest/underlay-camera/PKGBUILD` aligned with the kernel
recipe. Distribution policies, especially SELinux, need real-guest testing.

## Verification

`cargo test --locked -p underlay-proto -p underlay-agent` covers the wire
format, guest state machine, frame layout and V4L2 structures.
`swift test --package-path host --filter WebcamTests` covers installation
consent, revocation and the existing endpoint helpers. Those legacy relay
unit tests do not establish end-to-end DAX capture correctness.
`guest/tests/kit.sh` checks module inclusion, rollback and relay retirement.
See [benchmarking.md](benchmarking.md#camera) for performance checks.

Before release, test real capture, the last reader closing, reconnects,
device switching, sleep, suspension, fast user switching and revocation on
Arch and an imported guest. Confirm the camera indicator stops and a fresh
reader never sees a previous session's picture.

The v4l2loopback source is pinned to 0.15.4 under GPL-2.0-or-later. The kit's
separate module recipe and fresh-frame patch retain the upstream integration
adapted from Robert Borg's PR #5 at `76d2ad8`, under GPL-3.0-only.
