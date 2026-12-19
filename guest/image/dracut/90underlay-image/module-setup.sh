#!/bin/bash
# Dracut module: build the Fedora cloud-image system or an encrypted copy,
# then power off.
check() {
    require_binaries cryptsetup || return 1
    return 0
}

depends() {
    echo "base bash"
}

installkernel() {
    instmods virtio_net loop dm_crypt vmw_vsock_virtio_transport
}

install() {
    local src=${UNDERLAY_IMAGE_SRC:?set UNDERLAY_IMAGE_SRC to guest/image}
    local busybox ca

    busybox=$(find_binary busybox) || { derror "busybox is required"; exit 1; }
    inst "$busybox" /usr/bin/busybox || exit 1
    ln_r /usr/bin/busybox /usr/sbin/poweroff
    ln_r /usr/bin/busybox /usr/sbin/udhcpc

    inst_multiple sfdisk cryptsetup mkfs.ext4 blkid bsdtar curl gpgv chroot ip fstrim \
        qemu-img blockdev base64 sha256sum sha512sum grep sed cut head tail stat sleep sync \
        losetup cp mount umount rmdir touch || exit 1
    # Opening the encrypted mapping waits for libdevmapper's udev cookie;
    # without dmsetup and its rules the notification never arrives.
    inst_multiple dmsetup || exit 1
    inst_rules 10-dm.rules 13-dm-disk.rules 95-dm-notify.rules || exit 1
    # The base busybox applets lack --partscan and xattr copying.
    inst "$(find_binary losetup)" /usr/bin/underlay-loop || exit 1
    inst "$(find_binary cp)" /usr/bin/underlay-copy || exit 1
    inst /usr/lib/underlay/underlay-agent || exit 1
    inst_simple "$src/encrypt.sh" /usr/bin/underlay-encrypt
    inst_simple "$src/build-image.sh" /usr/bin/underlay-image
    inst_simple "$src/udhcpc.script" /usr/share/udhcpc/default.script
    chmod 0755 "$initdir/usr/bin/underlay-encrypt" "$initdir/usr/bin/underlay-image"
    chmod 0755 "$initdir/usr/share/udhcpc/default.script"

    ca=/etc/pki/tls/certs/ca-bundle.crt
    if [ ! -f "${dracutsysrootdir:-}$ca" ]; then
        ca=/etc/ssl/certs/ca-certificates.crt
    fi
    inst_simple "${dracutsysrootdir:-}$ca" /etc/pki/tls/certs/ca-bundle.crt || exit 1
    inst_simple "${dracutsysrootdir:-}$ca" /etc/ssl/certs/ca-certificates.crt || exit 1

    inst_hook cmdline 20 "$moddir/underlay-image-cmdline.sh"
    inst_hook pre-mount 30 "$moddir/underlay-image-pre-mount.sh"
}
