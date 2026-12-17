# Rust workspace guidance

- Crate paths below are relative to `crates/`; `host/`, `guest/`, `docs/`, `vendor/`, `dist/`, `target/` and `CONTRIBUTING.md` refer to the repository root.

## Keep behavior in its owning process

- `underlay-proto` owns shared wire types and codecs. `underlayd` owns libkrun/device setup, the control socket, Mach display transport and host-side guest request handling. `underlay-agent` owns Linux integration and its per-session helpers; package/service configuration lives in `guest/underlay-agent`.
- Keep the call path visible: the Swift app talks to `underlayd` over the control socket, receives display IOSurfaces over Mach, and reaches the guest agent through the VMM's vsock plumbing. `Bridge` topics carry app/desktop integration through the VMM without putting desktop policy there; see `underlay-proto/src/lib.rs` and `docs/architecture.md` (repository root).
- `underlay-cli` runs commands in the guest through the exec channel; it does not execute guest requests on the Mac. `underlay-bench` owns host measurements; use `docs/benchmarking.md` for its runtime requirements.

## Coordinate wire changes

- Change Rust codecs and their Swift mirrors together. Control/display layouts in `underlay-proto/src/lib.rs` and `underlay-proto/src/display.rs` match `host/Sources/Underlay/Protocol.swift`; bump the control `VERSION` on incompatible changes.
- Agent compatibility is separate: `underlay-proto/src/agent.rs` negotiates the lower version so existing guest images keep working. Bump its version when adding messages and gate new behavior in both `underlayd/src/agent.rs` and `underlay-agent/src/linux.rs`; retain reconnect behavior.
- For camera changes, coordinate `underlay-proto/src/camera.rs`, the daemon, the agent and Swift camera code together, including the shared frame-file layout. For USB offers, coordinate `underlay-proto/src/usb.rs` with `host/Sources/UnderlayUSB/main.swift`. Follow each channel's encoding: control/agent/camera are little-endian; USB offers and USB/IP use big-endian fields.
- Keep decode bounds and malformed/truncated-input rejection intact. Control and agent frames cap payloads at 64 KiB; clipboard assembly caps a copy at 32 MiB (`underlay-proto/src/lib.rs`, `underlay-proto/src/agent.rs`, `underlay-proto/src/clip.rs`). Extend the affected codec's existing tests when changing its contract.

## Preserve trust boundaries

- Treat guest root as untrusted by the host; consult `docs/security.md` before adding a guest-to-host request. Keep host actions explicitly bounded rather than accepting guest-supplied shell commands.
- Preserve `underlayd/src/hostopen.rs` restrictions: web URLs are HTTP(S), Mac apps come from the allow list, and shared paths are canonicalized inside their share and revealed with `open -R`, never opened as executable content.
- Keep forwarding bound to `127.0.0.1`, with the guest-network address filter and unprivileged source/target ports in `underlayd/src/forward.rs`. Enforce read-only shares in the VMM, not merely through guest mount options (`underlayd/src/main.rs`, `underlayd/src/shares.rs`).
- Keep the host-CID check in `underlay-agent/src/exec.rs`; one connection owns one command's lifetime. Run user commands through the transient systemd service rather than weakening the agent's sandbox. Session helpers run as the session's user (`underlay-agent/src/sessions.rs`).
- Keep account passwords out of debug output and logs (`underlay-proto/src/lib.rs`). Preserve the root-only tmpfs handoff to firstboot and refusal to recreate an existing account (`underlay-agent/src/account.rs`).
- Keep disk credentials out of logs and argv (`underlayd/src/diskkey.rs`, `underlay-agent/src/unlock.rs`, `create.rs`). Only an installer or encrypted boot may request keys; keep the vsock peer check, per-volume/per-attempt request validation, one-shot listener retirement and key memory zeroing intact.

## Verify on the relevant platform

- Run commands from the repository root. Linux coverage is `cargo test --locked -p underlay-proto -p underlay-agent`. The agent's non-Linux entry point is a stub, so Mac-only checks cannot establish Linux agent behavior.
- On macOS with real vendored libraries, use `cargo check --locked --workspace --tests`, `swift test --package-path host` for coordinated Swift changes, and `dist/dev-build.sh` for the signed app/VMM build. `underlayd/build.rs` requires `libkrun.dylib` from `vendor/build.sh` under `target/vendor/prefix` or `UNDERLAY_VENDOR_PREFIX`; do not substitute fake libraries to claim verification.
- Use `cargo fmt --all --check` for formatting and, on the host build platform, `cargo clippy --workspace --all-targets -- -D warnings`. Follow `CONTRIBUTING.md` for additional guest checks; compilation alone does not exercise vsock, systemd sessions, Mach/IOSurface transport or physical devices.
