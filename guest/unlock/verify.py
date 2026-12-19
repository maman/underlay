#!/usr/bin/env python3
"""Check both dracut initramfs images against the guest kit before signing."""
from pathlib import Path
import hashlib
import subprocess
import tarfile
import tempfile
import sys


def check(path, release, agent, builder, modules):
    image = path.read_bytes()
    # A (normally absent) uncompressed early CPIO archive may precede the
    # zstd stream. Strip it so the history starts at the actual image.
    if image.startswith(b"070701"):
        _, trailer, image = image.partition(b"TRAILER!!!\0")
        if not trailer:
            sys.exit(f"{path}: broken early archive")
        image = image.lstrip(b"\0")
    if not image.startswith(b"\x28\xb5\x2f\xfd"):
        sys.exit(f"{path}: expected a zstd-compressed initramfs")

    # macOS bsdtar can stop at the CPIO trailer while its zstd child is
    # still writing padding. Decode the complete stream once.
    with tempfile.TemporaryFile() as archive:
        subprocess.run(["zstd", "-qd"], input=image, stdout=archive, check=True)
        check_archive(path, archive, release, agent, builder, modules)


def check_archive(path, archive, release, agent, builder, modules):
    archive.seek(0)
    listed = subprocess.check_output(["bsdtar", "-tf", "-"], stdin=archive).decode().splitlines()
    # Normalize leading ./ and / for lookup, while keeping the member name
    # bsdtar expects for extraction.
    files = {}
    for name in listed:
        normalized = name
        if normalized.startswith("./"):
            normalized = normalized[2:]
        normalized = normalized.lstrip("/")
        files[normalized] = name

    def read(name):
        archive.seek(0)
        return subprocess.check_output(["bsdtar", "-xOf", "-", files.get(name, name)], stdin=archive)

    def hook(suffix):
        return any(
            name.startswith("var/lib/dracut/hooks/") and name.endswith(suffix)
            for name in files
        )

    common = {
        "init", "usr/lib/underlay/underlay-agent",
        "usr/bin/dmsetup",
        "usr/lib/udev/rules.d/10-dm.rules",
        "usr/lib/udev/rules.d/13-dm-disk.rules",
        "usr/lib/udev/rules.d/95-dm-notify.rules",
    }
    required = set(common)
    if "usr/bin/cryptsetup" not in files and "usr/sbin/cryptsetup" not in files:
        required.add("usr/bin/cryptsetup")
    if builder:
        required.update({
            "usr/bin/underlay-image", "usr/bin/underlay-encrypt",
            "usr/bin/underlay-loop", "usr/bin/underlay-copy",
            "usr/share/udhcpc/default.script",
        })
        expected_module = "underlay-image"
        hooks = ["underlay-image-cmdline.sh", "underlay-image-pre-mount.sh"]
        expected_ko = [
            "kernel/drivers/md/dm-crypt.ko",
            "kernel/net/vmw_vsock/vmw_vsock_virtio_transport.ko",
            "kernel/drivers/net/virtio_net.ko",
            "kernel/drivers/block/loop.ko",
        ]
    else:
        expected_module = "underlay-unlock"
        hooks = [
            "underlay-unlock-cmdline.sh",
            "underlay-unlock-pre-mount.sh",
            "underlay-unlock-mount.sh",
        ]
        expected_ko = [
            "kernel/drivers/md/dm-crypt.ko",
            "kernel/net/vmw_vsock/vmw_vsock_virtio_transport.ko",
        ]
    if missing := required - set(files):
        sys.exit(f"{path}: missing {', '.join(sorted(missing))}")
    for suffix in hooks:
        if not hook(suffix):
            sys.exit(f"{path}: missing dracut hook {suffix}")

    modules_txt = "usr/lib/dracut/modules.txt"
    if modules_txt not in files:
        modules_txt = "lib/dracut/modules.txt"
    if modules_txt not in files:
        sys.exit(f"{path}: missing dracut modules.txt")
    if expected_module not in read(modules_txt).decode().splitlines():
        sys.exit(f"{path}: missing dracut module {expected_module}")

    # Find every kernel module the image will load and compare its bytes
    # with the guest kit. A local kernel rebuild can keep the release string
    # while changing a driver.
    prefixes = [f"usr/lib/modules/{release}/", f"lib/modules/{release}/"]
    found_modules = {}
    for name in files:
        for prefix in prefixes:
            if name.startswith(prefix):
                rel = name[len(prefix):]
                if rel.endswith(".ko"):
                    found_modules[rel] = name
                break
    for rel in expected_ko:
        if rel not in found_modules:
            sys.exit(f"{path}: missing kernel module {rel}")
    for rel, name in sorted(found_modules.items()):
        expected = modules.get(f"usr/lib/modules/{release}/{rel}")
        if expected is None or hashlib.sha256(read(name)).digest() != expected:
            sys.exit(f"{path}: {name} differs from the guest kit")

    if read("usr/lib/underlay/underlay-agent") != agent:
        sys.exit(f"{path}: agent differs from the guest kit")


if __name__ == "__main__":
    kit, builder, unlock = map(Path, sys.argv[1:])
    release = (kit / "release").read_text().strip()
    agent = subprocess.check_output(["bsdtar", "-xOf", kit / "root.tar.gz", "usr/lib/underlay/underlay-agent"])
    modules = {}
    with tarfile.open(kit / "modules.tar.gz", "r|gz") as archive:
        for member in archive:
            if member.isfile() and member.name.endswith(".ko"):
                name = member.name[2:] if member.name.startswith("./") else member.name
                if name in modules:
                    sys.exit(f"duplicate module {name}")
                modules[name] = hashlib.sha256(archive.extractfile(member).read()).digest()
    check(builder, release, agent, True, modules)
    check(unlock, release, agent, False, modules)
