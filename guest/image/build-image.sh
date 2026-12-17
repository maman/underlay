#!/bin/sh
# The builder initramfs entry point for the guest image. The image is the
# Fedora cloud image, imported by import-image.sh; the app boots the kernel
# and shares the guest kit separately.
set -eu

log() { echo "underlay-image: $*" > /dev/console; }
die() { trap - EXIT; log "FAILED: $*"; sleep 2; poweroff -f; }
trap 'rc=$?; [ "$rc" = 0 ] || die "The installer stopped unexpectedly (status $rc)."' EXIT

mkdir -p /share
grep -q " /share " /proc/mounts || mount -t virtiofs image /share || die "The installer could not reach the app's files."
# The builder's own copy hands over to the checkout's, which the host puts
# in the share, so a change there needs no new builder.
if [ -z "${UNDERLAY_IMAGE_SCRIPT:-}" ] && [ -f /share/build-image.sh ]; then
    UNDERLAY_IMAGE_SCRIPT=1 exec /bin/sh /share/build-image.sh
fi
exec /bin/sh /share/import-image.sh
