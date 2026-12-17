#!/bin/bash
# Offline by default. With a source cache, also replay the patch series in
# a scratch directory against the pinned upstream trees.
set -euo pipefail
cache=${1:+$(cd "$1" && pwd)}
cd "$(dirname "$0")/../kernel"
spec=linux-underlay.spec
fail() { echo "kernel: $*" >&2; exit 1; }
digest() {
    if command -v sha256sum >/dev/null; then sha256sum < "$1"; else shasum -a 256 < "$1"; fi | cut -d' ' -f1
}

version=$(sed -n 's/^Version: //p' "$spec" | head -1)
release=$(sed -n 's/^Release: \([0-9][0-9]*\).*/\1/p' "$spec" | head -1)
[[ -n $version && -n $release ]] || fail "cannot read version from $spec"

declare -A sums=() declared=()
while read -r sum file; do
    [[ -n $sum && -n $file ]] || continue
    [[ $sum =~ ^[a-f0-9]{64}$ ]] || fail "invalid digest for $file"
    [[ -z ${sums[$file]:-} ]] || fail "duplicate checksum for $file"
    sums[$file]=$sum
done < sources.sha256

source_file() {
    local value=$1 file
    if [[ $value == http://* || $value == https://* ]]; then
        file=${value##*#/}
        [[ $file == "$value" ]] && file=${value##*/}
        echo "$file"
    else
        echo "$value"
    fi
}

mapfile -t sources < <(sed -n 's/^Source[0-9]*:[[:space:]]*//p' "$spec")
mapfile -t patches < <(sed -n 's/^Patch[0-9]*:[[:space:]]*//p' "$spec")
for value in "${sources[@]}" "${patches[@]}"; do
    file=$(source_file "$value")
    [[ -n ${sums[$file]:-} ]] || fail "no checksum for $file"
    declared[$file]=1
    case $value in
        http://*|https://*)
            if [[ -n $cache ]]; then
                [[ -f "$cache/$file" ]] || fail "missing $cache/$file"
                [[ $(digest "$cache/$file") == "${sums[$file]}" ]] || fail "changed $cache/$file"
            fi ;;
        *)
            [[ -f $value ]] || fail "missing $value"
            [[ $(digest "$value") == "${sums[$file]}" ]] || fail "changed $value" ;;
    esac
done
for file in "${!sums[@]}"; do
    [[ -n ${declared[$file]:-} ]] || fail "unlisted checksum $file"
done

actual=$(printf '%s\n' *.patch | LC_ALL=C sort)
listed=$(printf '%s\n' "${patches[@]}" | LC_ALL=C sort)
[[ $listed == "$actual" ]] || fail "unlisted or misordered patch"
[[ $(printf '%s\n' "${patches[@]}") == "$listed" ]] || fail "patch declarations are not in order"

prep=$(sed -n '/^%prep$/,/^%build$/p' "$spec")
applied=$(printf '%s\n' "$prep" | sed -n 's/.*git apply .*%{PATCH\([0-9][0-9]*\)}.*/\1/p')
[[ $(wc -l <<< "$applied") == $(( ${#patches[@]} - 1 )) ]] || fail "not every kernel patch is applied"
[[ $(printf '%s\n' "$applied") == "$(seq 0 $(( ${#patches[@]} - 2 )))" ]] || fail "patch apply order differs from Patch declarations"
printf '%s\n' "$prep" | grep -Fq 'patch -d %{_builddir}/v4l2loopback-%{loopbackver} -p1 < %{PATCH' ||
    fail "fresh-frame patch is not applied to v4l2loopback"
grep -Fq 'M=%{_builddir}/v4l2loopback-%{loopbackver} modules' "$spec" ||
    fail "camera module is not built with the kernel"
grep -Fq 'INSTALL_MOD_DIR=updates/underlay' "$spec" || fail "camera module is not packaged"
grep -Fq 'echo "-underlay" > localversion.20-pkgname' "$spec" || fail "kernel release name is not set"
grep -Fq '%package headers' "$spec" || fail "kernel headers package is missing"
grep -Fq '%files headers' "$spec" || fail "kernel headers file list is missing"
grep -Fq '%exclude /usr/lib/modules/%{version}-%{releasenum}-underlay/build' "$spec" ||
    fail "kernel image package includes the headers tree"
grep -Fq 'System.map' "$spec" || fail "kernel build exports System.map"
! grep -Fq 'CONFIG_LOCALVERSION="-ARCH"' config || fail "arch localversion remains"
echo "kernel: $version-$release-underlay, ${#patches[@]} patches, recipe verified"
[[ -n $cache ]] || exit 0

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
tar -xf "$cache/linux-7.3.tar.xz" -C "$tmp"
recipe=$PWD
cd "$tmp/linux-7.3"
xz -dc "$cache/patch-$version.xz" | git apply --whitespace=nowarn -
for patch in "${patches[@]}"; do
    case $patch in
        *fresh-camera-frame*) continue ;;
    esac
    git apply "$recipe/$patch"
done
tar -xzf "$cache/v4l2loopback-0.15.4.tar.gz" -C "$tmp"
fresh=$(printf '%s\n' "${patches[@]}" | grep 'fresh-camera-frame')
patch -d "$tmp/v4l2loopback-0.15.4" -p1 < "$recipe/$fresh"
echo "kernel: applied to $version"
