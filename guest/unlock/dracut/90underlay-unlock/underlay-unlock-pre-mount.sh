#!/bin/sh
# Ask the Mac for the disk key and open the LUKS2 volume as root.
spec=
for arg in $(cat /proc/cmdline); do
    case $arg in
        cryptdevice=*) spec=${arg#cryptdevice=} ;;
    esac
done

if [ -n "$spec" ] && [ "${root:-}" = /dev/mapper/root ] &&
    modprobe -a dm-crypt vmw_vsock_virtio_transport &&
    /usr/lib/underlay/underlay-agent unlock "$spec" &&
    udevadm settle &&
    [ -b /dev/mapper/root ]; then
    return 0
fi
echo "underlay-disk: unlock cancelled or failed" > /dev/console
poweroff -f
exit 1
