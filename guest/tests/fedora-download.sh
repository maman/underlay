#!/bin/sh
# Exercise the Fedora image downloader without a VM or network.
set -eu

builder=$(cd "$(dirname "$0")/.." && pwd)/image/import-image.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
printf 'good' > good

cat > run <<'MOCK'
set -eu
log() { echo "$*" >> console; }
die() { echo "$*" >> failures; exit 1; }
keyring() { echo keyring >> calls; }
gpgv() { [ "$SCENARIO" != badsig ]; }
good_sha=$(sha256sum good | cut -d' ' -f1)

curl() {
    range= output= speed= seconds= limit= timeout= format= headers=
    while [ "$#" -gt 1 ]; do
        case $1 in
            --range) range=$2; shift ;;
            --max-filesize) limit=$2; shift ;;
            --max-time) timeout=$2; shift ;;
            --speed-time) seconds=$2; shift ;;
            --speed-limit) speed=$2; shift ;;
            --connect-timeout) shift ;;
            --retry) shift ;;
            -o) output=$2; shift ;;
            -D) headers=$2; shift ;;
            -w) format=$2; shift ;;
        esac
        shift
    done
    url=$1
    if [ -n "$range" ]; then
        echo "probe $url" >> calls
        [ "$range" = 0-262143 ] && [ "$limit" = 262144 ] && [ "$timeout" -le 5 ] || return 1
        case $url in
            *good.example/fedora/linux/releases/45/Cloud/aarch64/images/*)
                [ "$SCENARIO" != probefail ] || return 22
                echo '206 262144'; return 0 ;;
            *) return 22 ;;
        esac
    fi
    case $url in
        *mirrors.fedoraproject.org/mirrorlist*)
            [ "$SCENARIO" != nomirrorlist ] || return 28
            cat > "$output" <<EOF
# repo = fedora-45 arch = aarch64
https://good.example/fedora/linux/releases/45/Everything/aarch64/os/
https://other.example/fedora/linux/releases/45/Everything/aarch64/os/
https://dl.fedoraproject.org/pub/fedora/linux/releases/45/Everything/aarch64/os/
EOF
            return 0 ;;
    esac
    case $url in
        */Fedora-Cloud-45-1.4-aarch64-CHECKSUM)
            echo "checksum $url" >> calls
            [ "$SCENARIO" != nosums ] || return 22
            cat > "$output" <<EOF
-----BEGIN PGP SIGNED MESSAGE-----
Hash: SHA256

# Fedora-Cloud-Base-Generic-45-1.4.aarch64.qcow2: 596705280 bytes
SHA256 (Fedora-Cloud-Base-Generic-45-1.4.aarch64.qcow2) = $good_sha
-----BEGIN PGP SIGNATURE-----
sig
-----END PGP SIGNATURE-----
EOF
            return 0 ;;
    esac
    case $url in
        */Fedora-Cloud-Base-Generic-45-1.4.aarch64.qcow2)
            echo "download $url" >> calls
            fail=0
            case $SCENARIO:$url in
                allfail:*) fail=1 ;;
                failhost:*good.example/*) fail=1 ;;
            esac
            if [ "$fail" = 1 ]; then
                printf 'partial' > "$output"
                return 28
            fi
            [ -n "$headers" ] && printf 'HTTP/1.1 200 OK\nContent-Length: 2097152\n' > "$headers"
            case $SCENARIO:$url in
                corrupt:*good.example/*) printf 'bad' > "$output" ;;
                allcorrupt:*) printf 'bad' > "$output" ;;
                *) printf 'good' > "$output" ;;
            esac
            return 0 ;;
    esac
    return 1
}

# Extracted from guest/image/import-image.sh.
MOCK
{
    sed -n '/^fedora=/,/^$/p' "$builder"
    sed -n -e '/^probe_fedora()/,/^}$/p' -e '/^fedora_mirrors()/,/^}$/p' -e '/^download_fedora()/,/^}$/p' "$builder"
} | sed 's@/dl/@dl/@g' >> run
cat >> run <<'RUN'
title=Fedora
file=Fedora-Cloud-Base-Generic-45-1.4.aarch64.qcow2
sumsfile=Fedora-Cloud-45-1.4-aarch64-CHECKSUM
mkdir -p dl
download_fedora
echo ok >> calls
RUN

image=dl/Fedora-Cloud-Base-Generic-45-1.4.aarch64.qcow2
attempt() {
    rm -rf dl
    : > calls; : > console; : > failures
    if SCENARIO=$1 ${TEST_SHELL:-sh} run >out 2>err; then status=0; else status=$?; fi
}
fail() { echo "fedora download: $*" >&2; exit 1; }

# The first complete mirror is chosen and its image verified.
attempt ok
[ "$status" = 0 ] || fail "normal download failed: $(cat failures)"
[ "$(cat "$image")" = good ] || fail "normal download wrote the wrong image"
grep -q 'download https://good.example/.*Fedora-Cloud-Base-Generic' calls || fail "did not choose the responsive mirror"
! grep -q 'probe https://dl.fedoraproject.org' calls || fail "probed a host it already had directly"
grep -q 'verifying' console || fail "did not report verification"

# A failed or stalled download tries the next mirror.
for scenario in failhost; do
    attempt "$scenario"
    [ "$status" = 0 ] || fail "$scenario did not fall back: $(cat failures)"
    [ "$(cat "$image")" = good ] || fail "$scenario wrote the wrong image"
    grep -q 'download https://dl.fedoraproject.org/.*Fedora-Cloud-Base-Generic' calls ||
        fail "$scenario did not reach the direct mirror"
done

# A mirror returning a damaged image is skipped for the next one.
attempt corrupt
[ "$status" = 0 ] || fail "corrupt image did not fall back: $(cat failures)"
[ "$(cat "$image")" = good ] || fail "corrupt image was kept"
grep -q 'is damaged' console || fail "corrupt image was not reported"
grep -q 'download https://dl.fedoraproject.org/.*Fedora-Cloud-Base-Generic' calls ||
    fail "corrupt image did not try the direct mirror"

# A blocked mirror list or range probe still uses Fedora's direct hosts.
for scenario in probefail nomirrorlist; do
    attempt "$scenario"
    [ "$status" = 0 ] || fail "$scenario did not fall back: $(cat failures)"
    [ "$(cat "$image")" = good ] || fail "$scenario wrote the wrong image"
    [ "$scenario" = nomirrorlist ] && ! grep -q '^probe ' calls || true
done

# A bad checksum signature stops before downloading the image.
attempt badsig
[ "$status" != 0 ] || fail "accepted a bad checksum signature"
grep -q 'bad signature' failures || fail "bad signature message missing"
grep -q '^download ' calls && fail "downloaded the image without a valid signature"

# Missing checksums and failed images keep their own messages.
attempt nosums
[ "$status" != 0 ] || fail "accepted missing checksums"
grep -q 'Could not download the checksums for Fedora' failures || fail "checksum failure message missing"

attempt allfail
[ "$status" != 0 ] || fail "accepted a failed download"
grep -q 'Could not download Fedora. Check that the Mac is online, then try again.' failures ||
    fail "download failure message missing"
! grep -q 'ok' calls || fail "reported success after every mirror failed"

attempt allcorrupt
[ "$status" != 0 ] || fail "accepted a damaged download"
grep -q 'The Fedora download is damaged. Try again.' failures || fail "damage message missing"

# The NIC driver is loaded before DHCP looks for interfaces, and loopback
# is still ignored.
mkdir -p net/lo
cat > netrun <<'MOCK'
set -eu
modprobe() {
    echo "modprobe $*" >> netcalls
    [ "$1" = virtio_net ] || return 1
    mkdir -p net/eth0
}
ip() { echo "ip $*" >> netcalls; }
udhcpc() { echo "udhcpc $*" >> netcalls; }
MOCK
sed -n '/^bring_up_network()/,/^}$/p' "$builder" | sed "s@/sys/class/net@net@g" >> netrun
echo 'bring_up_network' >> netrun
: > netcalls
${TEST_SHELL:-sh} netrun
[ "$(cat netcalls)" = "$(printf '%s\n' \
    'modprobe virtio_net' \
    'ip link set eth0 up' \
    'udhcpc -q -n -t 10 -i eth0 -s /usr/share/udhcpc/default.script')" ] ||
    fail "network did not load virtio_net before DHCP: $(cat netcalls)"

# The builder sets the VM clock from the share the host just copied,
# before any HTTPS request can check a certificate's dates.
mkdir -p share/kit
touch -d @1797634241 share/image.conf
expected=$(stat -c %Y share/image.conf)
cat > clockrun <<'MOCK'
set -eu
log() { echo "$*" >> clockcalls; }
busybox() { echo "$*" >> clockcalls; }
MOCK
sed -n '/^set_clock()/,/^}$/p' "$builder" |
    sed -e 's@/share@share@g' -e 's@/usr/bin/busybox@busybox@g' >> clockrun
echo 'set_clock' >> clockrun
: > clockcalls
${TEST_SHELL:-sh} clockrun
[ "$(cat clockcalls)" = "$(printf '%s\n' \
    "date -u -s @$expected" \
    'builder clock set from share/image.conf')" ] ||
    fail "clock was not set from the share: $(cat clockcalls)"

echo "Fedora download tests passed"
