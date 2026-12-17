#!/bin/sh
# Build the image, then power off either way.

encrypt=no
spec=
for arg in $(cat /proc/cmdline); do
    case $arg in
        underlay_encrypt=*) encrypt=yes; spec=${arg#underlay_encrypt=} ;;
    esac
done

if [ "$encrypt" = yes ]; then
    /usr/bin/underlay-encrypt "$spec" || echo "underlay-encrypt: FAILED" > /dev/console
else
    /usr/bin/underlay-image || echo "underlay-image: FAILED" > /dev/console
fi
sync
poweroff -f
