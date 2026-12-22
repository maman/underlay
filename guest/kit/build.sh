#!/bin/bash
# Build the matching tools and modules the app shares with every guest
# booted on its kernel (see kit-sync beside this file).
#
#   guest/kit/build.sh PKGDIR OUT [Image]
#
# PKGDIR has the Fedora RPMs a release builds: linux-underlay,
# underlay-agent, underlay-guest and underlay-graphics. The kit is their
# contents plus the files here. Needs bsdtar, Python 3 and a SHA-256 tool.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
pkgs=${1:?PKGDIR} out=${2:?OUT}
mkdir -p "$out"
pkgs=$(cd "$pkgs" && pwd) out=$(cd "$out" && pwd)
fail() { echo "kit: $*" >&2; exit 1; }

sha256() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$@"; else shasum -a 256 "$@"; fi
}

spec_version() { sed -n 's/^Version: //p' "$1" | head -1; }
spec_release() { sed -n 's/^Release: \([0-9][0-9]*\).*/\1/p' "$1" | head -1; }

# Require a single matching build of each package.
pick() {
    local name=$1 spec=$2 arch=$3 version release files=() base verrel
    version=$(spec_version "$spec")
    release=$(spec_release "$spec")
    [[ -n $version && -n $release ]] || fail "cannot read version from $spec"
    files=("$pkgs/$name-$version-"[0-9]*."$arch".rpm)
    [[ ${#files[@]} == 1 && -f ${files[0]} ]] ||
        fail "expected exactly one $name-$version-*.$arch.rpm in $pkgs"
    base=${files[0]##*/}
    verrel=${base#"$name-$version-"}
    verrel=${verrel%."$arch".rpm}
    [[ $verrel == "$release" || $verrel == "$release".* ]] ||
        fail "$base has unexpected release $verrel (expected $release)"
    echo "${files[0]}"
}

kernel_spec=$here/../kernel/linux-underlay.spec
kernel_version=$(spec_version "$kernel_spec")
kernel_release=$(spec_release "$kernel_spec")
[[ -n $kernel_version && -n $kernel_release ]] || fail "cannot read version from $kernel_spec"
release=$kernel_version-$kernel_release-underlay

kernel=$(pick linux-underlay "$kernel_spec" aarch64)
agent=$(pick underlay-agent "$here/../underlay-agent/underlay-agent.spec" aarch64)
guest=$(pick underlay-guest "$here/../underlay-guest/underlay-guest.spec" noarch)
graphics=$(pick underlay-graphics "$here/../mesa/underlay-graphics.spec" aarch64)

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/root"
export COPYFILE_DISABLE=1
bsdtar -xf "$agent" -C "$tmp/root" usr
bsdtar -xf "$guest" -C "$tmp/root" usr etc
bsdtar -xf "$graphics" -C "$tmp/root" usr
r=$tmp/root
install -m755 "$here/kit-sync" "$r/usr/lib/underlay/kit-sync"
install -m755 "$here/setup-sandbox" "$r/usr/lib/underlay/setup-sandbox"
install -m644 "$here/underlay-kit.service" "$r/usr/lib/systemd/system/underlay-kit.service"
install -m644 "$here/underlay-sandbox.service" "$r/usr/lib/systemd/system/underlay-sandbox.service"
mkdir -p "$r/usr/share/underlay"
install -m644 "$here/underlay.cil" "$r/usr/share/underlay/underlay.cil"

# The kernel's modules must live in exactly the release tree its spec names.
module_roots=()
while IFS= read -r root; do
    module_roots+=("$root")
done < <(
    bsdtar -tf "$kernel" |
        sed 's#^\./##' |
        sed -n 's#^usr/lib/modules/\([^/]*\)/.*#\1#p' |
        LC_ALL=C sort -u
)
[[ ${#module_roots[@]} == 1 && ${module_roots[0]} == "$release" ]] ||
    fail "$kernel has unexpected module tree (expected $release)"

bsdtar -xOf "$kernel" ./boot/Image > "$tmp/Image"
if [[ -n ${3:-} ]]; then
    cmp -s "$3" "$tmp/Image" || fail "$3 differs from $kernel"
fi

# Repack directly. Extracting to a default macOS volume silently merges
# distinct Linux modules such as xt_DSCP.ko and xt_dscp.ko.
bsdtar -czf "$tmp/modules.tar.gz" --format gnutar --uid 0 --gid 0 --uname root --gname root \
    --include 'usr/lib/modules/*' --exclude 'usr/lib/modules/*/vmlinuz' \
    -s ',^\./,,' "@$kernel"
python3 - "$tmp/modules.tar.gz" "$release" > "$tmp/module-hashes" <<'PY'
import hashlib
import sys
import tarfile

archive, release = sys.argv[1:]
prefix = f"usr/lib/modules/{release}/"
hashes = {}
with tarfile.open(archive, "r|gz") as modules:
    for member in modules:
        name = member.name
        if name.startswith("./"):
            name = name[2:]
        if member.isdir():
            continue
        if not name.startswith(prefix) or ".." in name.split("/"):
            sys.exit(f"kit: unexpected path for {release}: {name}")
        if not member.isfile() or name in hashes:
            sys.exit(f"kit: invalid or duplicate module file: {name}")
        data = modules.extractfile(member).read()
        if name.endswith(".ko"):
            at = data.find(b"vermagic=")
            vermagic = data[at:].split(b"\0", 1)[0] if at >= 0 else b""
            if not vermagic.startswith(b"vermagic=" + release.encode() + b" "):
                sys.exit(f"kit: {name} has {vermagic.decode(errors='replace') or 'no vermagic'}, not {release}")
        hashes[name] = hashlib.sha256(data).hexdigest()
if not any(name.startswith(prefix + "kernel/") and name.endswith(".ko") for name in hashes):
    sys.exit(f"kit: missing kernel modules for {release}")
if prefix + "updates/underlay/v4l2loopback.ko" not in hashes:
    sys.exit("kit: missing camera module")
for name in sorted(hashes):
    print(f"{hashes[name]}  {name}")
PY

rm -rf "$out"
mkdir -p "$out"
tarball() { bsdtar -czf "$1" --format gnutar --uid 0 --gid 0 --uname root --gname root -C "$2" "${@:3}"; }
tarball "$out/root.tar.gz" "$r" usr etc
mv "$tmp/modules.tar.gz" "$out/"
echo "$release" > "$out/release"
install -m755 "$here/install" "$out/install"
# Preserve the content hash order (kernel, root, installer) independently
# of archive timestamps and the host file system's case sensitivity.
{
    echo "$(basename "$kernel") $(basename "$agent") $(basename "$guest") $(basename "$graphics") $release"
    {
        cat "$tmp/module-hashes"
        (cd "$tmp" && find root -type f | LC_ALL=C sort | while IFS= read -r file; do sha256 "$file"; done)
        sha256 < "$out/install"
    } | sha256 | cut -d' ' -f1
} > "$out/version"
(cd "$out" && sha256 release install version root.tar.gz modules.tar.gz > SHA256SUMS)
echo "kit: $(head -1 "$out/version")"
