# Underlay repository guidance

## Find the owning layer

- Read `CONTRIBUTING.md` before branch maintenance or publishing; it owns the checkout configuration, merge procedure and verification checklist.
- For Rust, follow `crates/AGENTS.md`. For Swift app work in `host/`, guest packaging in `guest/`, and build changes in `vendor/`, `patches/` or `dist/`, read the scoped guidance present in those directories before editing.
- Use `docs/architecture.md` for process and subsystem ownership, `docs/design.md` for design choices, `docs/security.md` for host/guest trust boundaries, `docs/building.md` for platform-specific builds, and `docs/patches.md` for vendored changes. Cross-check implementation claims against this branch's sources and build scripts: some documents retain upstream-only flows or historical patch inventories.
- Keep platform boundaries explicit: `host/` is the macOS Swift app; `underlayd` is the macOS Rust VMM; `underlay-agent` runs inside Linux. Host builds require Apple silicon/macOS and patched native libraries; the guest kernel, agent, guest files and custom Fedora Mesa/pointer RPM build in Fedora 45 (aarch64), with the sandbox Mesa userspace built in Ubuntu 24.04 (aarch64). Linux protocol/agent tests do not verify the Mac app, VMM or a booted guest.

## Maintain the fork's ancestry

- Keep `main` an exact mirror of `seg6/underlay`'s `main`, with no fork changes. Use `amahardi-main` as the permanent integration branch in `maman/underlay`.
- Follow upstream's `Cargo.toml` version, adding only the fork's `-patched.<number>` postfix. Raise `<number>` for each fork release, and reset it to `1` when the upstream version changes; update `Cargo.lock` to match.
- Keep `camera`, `zink-webgl2`, `flatpak-gl-underlay` and `notch-toggle` independently based on upstream. Start new features from `upstream/main`; merge upstream directly into integration and each maintained feature branch, then merge each feature normally into integration.
- Never merge or fast-forward integration into a feature branch, or copy the integration tree onto one. Resolve feature interactions on integration; document a genuine feature dependency instead of importing all fork features.
- Preserve published ancestry with normal merges. Routine syncs must not squash, rebase or force-push. Follow `CONTRIBUTING.md` for review, ancestry checks and publishing all maintained refs; leave unrelated branches alone.
- Compare overlapping implementations and port fork choices onto upstream's current interfaces. Preserve the fork's camera, direct-boot Fedora guest and nested-virtualization choices unless the user requests a change, while retaining upstream input recovery, gamepads, USB forwarding and live shares. Do not resolve a merge with blanket `ours` or `-Xours`.
- Treat “the feature is implemented” and “the branch tip is an ancestor” as separate claims. Inspect both code differences and Git ancestry; similar code is not a reason to mark a whole branch merged with `ours`.

## Verification and delivery

- Select checks from `CONTRIBUTING.md` and `docs/building.md` for the affected platform; record checks that could not run. Hardware, nested virtualization and guest boot changes require runtime evidence beyond compilation.
- The app build workflow (`.github/workflows/build.yml`) runs manually or on `v*` tags, not ordinary branch pushes. No checks after a push is not a passing build; do not create a release tag just to obtain CI.
