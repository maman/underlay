#!/bin/bash
# Exercise the packaged mount-fonts script without mounts or privileges.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed -e 's|/sys/fs/virtiofs|./devices|g' \
    -e 's|/usr/share/fonts|./fonts|g' \
    -e 's|/usr/share/fontconfig|./fontconfig|g' \
    -e 's|/var/lib/underlay|./state|g' \
    -e 's|/usr/lib/underlay|./lib|g' \
    underlay-guest/mount-fonts > "$tmp/mount-fonts"
cd "$tmp"
mkdir -p devices/{0,1,2,3} fonts lib bin
echo underlay-fonts-system > devices/0/tag
echo underlay-fonts-local > devices/1/tag
echo underlay-fonts-user > devices/2/tag
echo underlay-kit > devices/3/tag
mkdir -p "fonts/macos/system" fontconfig/conf.avail
echo rules-v1 > fontconfig/conf.avail/50-mac-system-font.conf
printf 'emoji-v1\n' > "fonts/macos/system/Apple Color Emoji.ttc"
touch -d '2026-01-01 00:00:00' "fonts/macos/system/Apple Color Emoji.ttc"
cat > lib/underlay-agent <<'MOCK'
#!/bin/sh
echo "$*" >> agent-calls
[ ! -f fail-agent ] || exit 1
printf 'converted:' > "$3"
cat "$2" >> "$3"
MOCK
chmod +x lib/underlay-agent
cat > bin/fc-cache <<'MOCK'
#!/bin/sh
echo "$*" >> fc-calls
[ ! -f fail-fc-cache ] || exit 1
MOCK
chmod +x bin/fc-cache
cat > bin/flatpak <<'MOCK'
#!/bin/sh
echo "$*" >> flatpak-calls
case $* in
    'override --system --show') [ ! -f overrides ] || cat overrides ;;
    'override --system --env=FONTCONFIG_FILE='*) echo "${3#--env=}" > overrides ;;
esac
MOCK
chmod +x bin/flatpak
cat > mocks <<'MOCK'
mountpoint() { [[ -n ${MOUNTED:-} && $2 == "$MOUNTED" ]]; }
findmnt() { printf '%s\n' "${MOUNT_SOURCE:-}"; }
mount() { echo "$*" >> mount-attempts; }
MOCK
export PATH="$PWD/bin:$PATH"
run() { BASH_ENV="$PWD/mocks" bash mount-fonts; }

# Releases before 50 hid Noto Color Emoji from /var/lib/underlay.
mkdir -p state && touch state/hide-noto-color-emoji.conf
run
[[ ! -e state/hide-noto-color-emoji.conf ]]
[[ $(cat mount-attempts) == $'-t virtiofs -o nodev,nosuid,ro underlay-fonts-system ./fonts/macos/system\n-t virtiofs -o nodev,nosuid,ro underlay-fonts-local ./fonts/macos/local\n-t virtiofs -o nodev,nosuid,ro underlay-fonts-user ./fonts/macos/user' ]]
[[ $(cat agent-calls) == 'apple-emoji ./fonts/macos/system/Apple Color Emoji.ttc ./fonts/apple-color-emoji/AppleColorEmoji.ttf.tmp.'* ]]
[[ $(cat fonts/apple-color-emoji/AppleColorEmoji.ttf) == $'converted:emoji-v1' ]]
[[ $(cat state/apple-emoji-source) == "$(stat -c '%s %Y' 'fonts/macos/system/Apple Color Emoji.ttc')" ]]
# The first boot rescans the Mac's fonts for the scan rules.
[[ $(cat fc-calls) == $'-sf ./fonts/macos\n-s' ]]
grep -q '<string>Noto Color Emoji</string>' fonts/apple-color-emoji/hide-noto-color-emoji.conf

# Without the Flatpak copy of the font settings, Flatpak is left alone.
[[ ! -e flatpak-calls ]]

# A later boot mounts the shares again but reuses the converted font.
run
[[ $(wc -l < agent-calls) -eq 1 ]]
[[ $(wc -l < mount-attempts) -eq 6 ]]
[[ $(wc -l < fc-calls) -eq 3 && $(tail -1 fc-calls) == '-s' ]]
# New scan rules rescan the Mac's fonts once more.
echo rules-v2 > fontconfig/conf.avail/50-mac-system-font.conf
run
[[ $(tail -2 fc-calls) == $'-sf ./fonts/macos\n-s' ]]
run
[[ $(tail -2 fc-calls) == $'-s\n-s' ]]

# Changing the Mac's font converts it again.
printf 'emoji-v2-longer\n' > "fonts/macos/system/Apple Color Emoji.ttc"
touch -d '2026-02-01 00:00:00' "fonts/macos/system/Apple Color Emoji.ttc"
run
[[ $(wc -l < agent-calls) -eq 2 ]]
[[ $(cat fonts/apple-color-emoji/AppleColorEmoji.ttf) == $'converted:emoji-v2-longer' ]]

# A failed conversion leaves the previous font and its marker in place.
before=$(cat state/apple-emoji-source)
printf 'emoji-v3\n' > "fonts/macos/system/Apple Color Emoji.ttc"
touch -d '2026-03-01 00:00:00' "fonts/macos/system/Apple Color Emoji.ttc"
touch fail-agent
if run; then echo "conversion failure hidden"; exit 1; fi
rm fail-agent
[[ $(wc -l < agent-calls) -eq 3 ]]
[[ $(cat fonts/apple-color-emoji/AppleColorEmoji.ttf) == $'converted:emoji-v2-longer' ]]
[[ $(cat state/apple-emoji-source) == "$before" ]]
! compgen -G 'fonts/apple-color-emoji/AppleColorEmoji.ttf.tmp.*' >/dev/null
run
[[ $(wc -l < agent-calls) -eq 4 ]]
[[ $(cat fonts/apple-color-emoji/AppleColorEmoji.ttf) == $'converted:emoji-v3' ]]

# Without the host's shares nothing is mounted or converted.
mv devices devices.saved
mkdir devices
fc_before=$(wc -l < fc-calls)
agent_before=$(wc -l < agent-calls)
attempts_before=$(wc -l < mount-attempts)
run
[[ $(wc -l < fc-calls) -eq $fc_before && $(wc -l < agent-calls) -eq $agent_before ]]
[[ $(wc -l < mount-attempts) -eq $attempts_before ]]
# The converted font from an earlier boot still hides Noto Color Emoji.
[[ -f fonts/apple-color-emoji/hide-noto-color-emoji.conf ]]
# Without it, Noto Color Emoji appears again.
mv fonts/apple-color-emoji/AppleColorEmoji.ttf converted.saved
mv "fonts/macos/system/Apple Color Emoji.ttc" source.saved
run
[[ ! -e fonts/apple-color-emoji/hide-noto-color-emoji.conf ]]
mv converted.saved fonts/apple-color-emoji/AppleColorEmoji.ttf
mv source.saved "fonts/macos/system/Apple Color Emoji.ttc"
rmdir devices
mv devices.saved devices

# An existing mount at the wrong source is reported and left alone.
export MOUNTED=./fonts/macos/system MOUNT_SOURCE=another-device
if run; then echo "conflict hidden"; exit 1; fi
[[ $(tail -2 mount-attempts) == $'-t virtiofs -o nodev,nosuid,ro underlay-fonts-local ./fonts/macos/local\n-t virtiofs -o nodev,nosuid,ro underlay-fonts-user ./fonts/macos/user' ]]
unset MOUNTED MOUNT_SOURCE

# A symbolic link at a mount point is refused rather than followed.
rm -rf fonts/macos/user
ln -s /tmp fonts/macos/user
attempts_before=$(wc -l < mount-attempts)
if run; then echo "symlink accepted"; exit 1; fi
[[ $(wc -l < mount-attempts) -eq $((attempts_before + 2)) ]]
rm fonts/macos/user

# Flatpak applications are pointed at the font settings once.
mkdir -p fonts/underlay && touch fonts/underlay/fonts.conf
run
[[ $(cat overrides) == 'FONTCONFIG_FILE=/run/host/fonts/underlay/fonts.conf' ]]
run
[[ $(grep -c -- --env= flatpak-calls) -eq 1 ]]
# A FONTCONFIG_FILE set by someone else stays.
echo 'FONTCONFIG_FILE=/elsewhere.conf' > overrides
run
[[ $(cat overrides) == 'FONTCONFIG_FILE=/elsewhere.conf' && $(grep -c -- --env= flatpak-calls) -eq 1 ]]

echo "mount-fonts tests passed"
