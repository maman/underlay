#!/bin/sh
# The direct-boot unlock image only knows the encrypted mapping.
if [ "${root:-}" != /dev/mapper/root ]; then
    echo "underlay-disk: expected root=/dev/mapper/root" > /dev/console
    poweroff -f
    exit 1
fi
rootok=1
