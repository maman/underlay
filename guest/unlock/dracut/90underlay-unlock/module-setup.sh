#!/bin/bash
# Dracut module: unlock the LUKS2 root with a key supplied by the Mac, then
# mount only that mapping as root. Never fall through to a plain root.
check() {
    require_binaries cryptsetup || return 1
    return 0
}

depends() {
    echo "base bash"
}

installkernel() {
    instmods dm_crypt vmw_vsock_virtio_transport
}

install() {
    local agent=${UNDERLAY_UNLOCK_AGENT:-/usr/lib/underlay/underlay-agent}
    local busybox

    [ -x "$agent" ] || { derror "missing agent at $agent"; exit 1; }
    busybox=$(find_binary busybox) || { derror "busybox is required"; exit 1; }
    inst "$busybox" /usr/bin/busybox || exit 1
    ln_r /usr/bin/busybox /usr/sbin/poweroff

    inst "$agent" /usr/lib/underlay/underlay-agent || exit 1
    inst_multiple cryptsetup dmsetup || exit 1
    inst_rules 10-dm.rules 13-dm-disk.rules 95-dm-notify.rules || exit 1
    inst_hook cmdline 20 "$moddir/underlay-unlock-cmdline.sh"
    inst_hook pre-mount 30 "$moddir/underlay-unlock-pre-mount.sh"
    inst_hook mount 30 "$moddir/underlay-unlock-mount.sh"
}
