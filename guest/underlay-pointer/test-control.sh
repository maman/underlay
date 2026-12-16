#!/bin/bash
# Run after installing the package, as a non-root user with Plasma installed.
set -eu
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
export XDG_CONFIG_HOME=$root
command=underlay-pointer
directory=$root/systemd/user/plasma-kwin_wayland.service.d
file=$directory/90-underlay-pointer.conf
legacy=$directory/90-underlay-pointer-experiment.conf
legacy_content='[Service]
Environment="PATH=/usr/lib/underlay/pointer-experiment:/usr/local/bin:/usr/bin"'

$command status | grep -q Disabled
$command enable
test -f "$file"
$command enable
$command status | grep -q Enabled
printf '[Service]\nEnvironment=UNRELATED=1\n' > "$directory/10-unrelated.conf"
$command disable
test ! -e "$file"
test -f "$directory/10-unrelated.conf"
$command disable
$command status | grep -q Disabled

# An upgrade migrates only the known legacy file, and disable handles either name.
printf '%s\n' "$legacy_content" > "$legacy"
$command status | grep -q Legacy
$command enable
test ! -e "$legacy"
cmp "$file" /usr/share/underlay/pointer/90-underlay-pointer.conf
$command disable
printf '%s\n' "$legacy_content" > "$legacy"
$command disable
test ! -e "$legacy"
test ! -e "$file"
test -f "$directory/10-unrelated.conf"

printf '%s\n# user edit\n' "$legacy_content" > "$legacy"
cp "$legacy" "$root/expected-legacy"
if $command enable; then echo 'Overwrote a customized legacy drop-in' >&2; exit 1; fi
test ! -e "$file"
if $command disable; then echo 'Deleted a customized legacy drop-in' >&2; exit 1; fi
cmp "$legacy" "$root/expected-legacy"
rm "$legacy"

$command enable
printf '# user edit\n' >> "$file"
cp "$file" "$root/expected"
if $command enable; then echo 'Overwrote a customized drop-in' >&2; exit 1; fi
if $command disable; then echo 'Deleted a customized drop-in' >&2; exit 1; fi
cmp "$file" "$root/expected"
echo 'PASS: opt-in, migration, idempotent rollback, unrelated and customized drop-ins preserved'
