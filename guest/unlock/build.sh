#!/bin/bash
# Build the app's unlock-only initramfs on Fedora aarch64 with the matching
# linux-underlay installed. AGENT may point into an unpacked package so the
# build machine need not install the guest's services.
#   guest/unlock/build.sh OUT [AGENT]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=${1:?OUT}
agent=$(realpath "${2:-/usr/lib/underlay/underlay-agent}")
[[ -x $agent ]] || { echo "missing agent at $agent" >&2; exit 1; }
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
ln -s "$here/dracut/90underlay-unlock" "$basedir/modules.d/90underlay-unlock"

UNDERLAY_UNLOCK_AGENT=$agent dracutbasedir=$basedir dracut \
    --force --no-hostonly --no-hostonly-cmdline --no-early-microcode \
    --nostrip --nohardlink --zstd --modules "base bash underlay-unlock" \
    --kver "$release" "$tmp/unlock.img"
install -m644 "$tmp/unlock.img" "$out"
