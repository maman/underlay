#!/bin/sh
# Mount the unlocked mapping. A missing mapping is fatal; never try another
# device or fall through to an interactive shell.
if [ "${root:-}" != /dev/mapper/root ] || [ ! -b "$root" ]; then
    echo "underlay-disk: unlocked root is missing" > /dev/console
    poweroff -f
    exit 1
fi
mkdir -p "$NEWROOT"
fs=${fstype:-ext4}
[ "$fs" = auto ] && fs=ext4
opts=${rflags:-rw}
mount -t "$fs" -o "$opts" "$root" "$NEWROOT" || {
    echo "underlay-disk: could not mount $root" > /dev/console
    poweroff -f
    exit 1
}
