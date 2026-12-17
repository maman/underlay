#!/bin/bash
# Makes the image builder's initramfs with dracut on Fedora aarch64 with
# linux-underlay installed; writes builder.img.
#   make-builder.sh [OUT]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=${1:-$here/builder.img}
src=${UNDERLAY_IMAGE_SRC:-$here}
set -- /usr/lib/modules/*-underlay
[[ $# == 1 && -d $1 ]] || { echo "expected exactly one Underlay kernel" >&2; exit 1; }
release=${1##*/}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
basedir=$tmp/dracut
mkdir -p "$basedir/modules.d"
for item in /usr/lib/dracut/*; do
    [ "${item##*/}" = modules.d ] && continue
    ln -s "$item" "$basedir/${item##*/}"
done
for item in /usr/lib/dracut/modules.d/*; do
    ln -s "$item" "$basedir/modules.d/${item##*/}"
done
ln -s "$here/dracut/90underlay-image" "$basedir/modules.d/90underlay-image"

UNDERLAY_IMAGE_SRC=$src dracutbasedir=$basedir dracut \
    --force --no-hostonly --no-hostonly-cmdline --no-early-microcode \
    --nostrip --nohardlink --zstd --modules "base bash underlay-image" \
    --kver "$release" "$tmp/builder.img"
install -m644 "$tmp/builder.img" "$out"
