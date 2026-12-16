#!/bin/bash
# Boot an APFS clone through EFI, with and without EL2. No disk keys or
# host shares are supplied. Requires an EL2-capable Mac and an Underlay disk.
set -euo pipefail

if [ "$#" -ne 3 ]; then
    echo "usage: $0 UNDERLAYD DISK_IMAGE VULKAN_ICD" >&2
    exit 2
fi
root=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$root/target"
work=$(mktemp -d "$root/target/efi-test.XXXXXX")
pid=
cleanup() {
    if [ -n "$pid" ]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
    rm -f "$work/plain.img" "$work/nested.img"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
echo "EFI boot logs: $work"

for mode in plain nested; do
    cp -c "$2" "$work/$mode.img"
    flags=(--cpus 2 --memory 2048)
    [ "$mode" != nested ] || flags+=(--nested)
    "$1" --disk "$work/$mode.img" --icd "$3" \
        --console "$work/$mode.console" --exec "$work/$mode.sock" \
        "${flags[@]}" > "$work/$mode.log" 2>&1 &
    pid=$!
    booted=false
    for ((second = 0; second < 30; second++)); do
        # Both milestones originate in Linux, beyond the EFI timer wait.
        if grep -Eq 'disk: the guest: unlock |agent: connected, protocol ' "$work/$mode.log"; then
            booted=true
            break
        fi
        kill -0 "$pid" 2>/dev/null || break
        sleep 1
    done
    if [ "$mode" = nested ] && ! grep -q 'nested virtualization: on' "$work/$mode.log"; then
        echo "FAIL: nested virtualization was not enabled; this test requires EL2" >&2
        exit 1
    fi
    if [ "$booted" != true ]; then
        echo "FAIL: $mode did not reach Linux within 30 seconds; see $work/$mode.log" >&2
        exit 1
    fi
    echo "PASS: $mode EFI boot reached Linux"
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    pid=
    rm "$work/$mode.img"
done
