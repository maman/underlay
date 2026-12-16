#!/bin/bash
# Builds the Linux side of a release in an aarch64 Arch Linux container
# from Arch Linux Ports' repository: the kernel package, the guest
# packages, and the image builder with the kernel it boots. For a machine
# that is not Arch Linux itself, a release runner for one.
#
#   guest/build.sh container           # on the host: makes the image "archports"
#   guest/build.sh kernel|packages     # inside it, as root
#   guest/build.sh sandbox             # inside Ubuntu 24.04, before packages
#
# Inside, the checkout is at /src (read only is enough) and results go to
# /out:
#
#   docker run --rm -v "$PWD":/src:ro -v "$PWD/out":/out archports /src/guest/build.sh kernel
#   docker run --rm -v "$PWD":/src:ro -v "$PWD/out":/out ubuntu:24.04 /src/guest/build.sh sandbox
#   docker run --rm -v "$PWD":/src:ro -v "$PWD/out":/out archports /src/guest/build.sh packages
#
# kernel writes /out/kernel/linux-underlay-*.pkg.tar.*, and does nothing if
# one is there. packages needs it, and writes /out/pkgs/ (what the app
# carries as its repository), /out/Image and /out/builder.img.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
TARBALL_URL=${TARBALL_URL:-https://arch-linux-repo.drzee.net/arch/tarballs/os/aarch64/archlinux-bootstrap-latest-aarch64.tar.zst}
# The key's fingerprint, which pacman trusts locally until archports-keyring
# is installed.
PORTS_KEY=9B2C213B21883BB65CE2FB900CF25682E6BA0751

container() {
    local tmp
    tmp=$(mktemp -d)
    curl -fsSL -o "$tmp/root.tar.zst" "$TARBALL_URL"
    curl -fsSL -o "$tmp/root.tar.zst.sig" "$TARBALL_URL.sig"
    gpg --dearmor < "$here/image/archports.asc" > "$tmp/key.gpg"
    gpgv --keyring "$tmp/key.gpg" "$tmp/root.tar.zst.sig" "$tmp/root.tar.zst"
    # A bootstrap tarball keeps the system under root.aarch64/.
    mkdir "$tmp/root"
    tar --zstd -xpf "$tmp/root.tar.zst" -C "$tmp/root" --strip-components=1 --numeric-owner
    cp "$here/image/archports.asc" "$tmp/root/root/archports.asc"
    tar -C "$tmp/root" --numeric-owner -c . | docker import - archports
    rm -rf "$tmp"
}

# The container as a build machine: current packages, the tools, and the
# sources where the unprivileged user makepkg insists on can write.
setup() {
    # pacman's own sandbox and its free space check need more of the
    # kernel than a container gives.
    sed -i -e 's/^CheckSpace/#CheckSpace/' -e '/^\[options\]/a DisableSandbox' /etc/pacman.conf
    pacman-key --init
    pacman-key --add /root/archports.asc
    pacman-key --lsign-key "$PORTS_KEY"
    pacman -Sy --noconfirm --needed archports-keyring
    pacman-key --populate archlinux archports
    pacman -Syu --noconfirm --needed base-devel git rust bc kmod inetutils python xmlto docbook-xsl \
        mkinitcpio dosfstools e2fsprogs gnupg libarchive curl iproute2 util-linux zstd qemu-img
    echo "MAKEFLAGS=\"-j$(nproc)\"" >> /etc/makepkg.conf
    # makepkg refuses to run as root; the bootstrap has no other user.
    id builder >/dev/null 2>&1 || useradd -m builder
    mkdir -p /build /out
    (cd /src && cp -r Cargo.toml Cargo.lock rustfmt.toml crates guest /build/)
    chown -R builder: /build
}

kernel() {
    mkdir -p /out/kernel
    if ls /out/kernel/linux-underlay-[0-9]*.pkg.tar.* >/dev/null 2>&1; then
        echo "kernel: already built"
        return
    fi
    setup
    (cd /build/guest/kernel && runuser -u builder -- makepkg --noconfirm)
    cp /build/guest/kernel/linux-underlay-*.pkg.tar.* /out/kernel/
}

# Build against the older userspace shipped by core24, not rolling Arch.
# Neither Flatpak nor snapd needs to be installed on the build machine.
sandbox() {
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends build-essential ca-certificates curl git \
        bison flex ninja-build pkg-config python3-mako python3-packaging python3-venv \
        python3-yaml libdrm-dev libglvnd-dev libwayland-dev libwayland-egl-backend-dev \
        libx11-xcb-dev libxcb-dri3-dev libxcb-glx0-dev libxcb-present-dev libxcb-shm0-dev \
        libxcb-sync-dev libxcb-xfixes0-dev libxext-dev libxrandr-dev libxshmfence-dev \
        libxxf86vm-dev libzstd-dev zlib1g-dev
    python3 -m venv --system-site-packages /build
    export PATH=/build/bin:$PATH
    pip install meson==1.7.0
    cd /build
    source /src/guest/mesa/PKGBUILD
    curl -fsSL -o mesa.tar.xz "${source[0]}"
    echo "${sha256sums[0]}  mesa.tar.xz" | sha256sum -c -
    tar xf mesa.tar.xz
    cp "/src/guest/mesa/${source[1]}" .
    (prepare)
    local mesa=mesa-$pkgver
    patch -d "$mesa" -p1 < /src/guest/mesa/0002-static-drirc-kernel-driver.patch
    cp /src/guest/underlay-guest/50-underlay-venus.conf "$mesa/src/util/"
    # Flatpak caches ld.so paths by extension commit. GL.host always has
    # the same identifier (local), even when the guest updates Mesa.
    meson setup drivers "$mesa" --prefix=/usr --libdir=lib --buildtype=release --strip \
        -Db_ndebug=true -Dplatforms=x11,wayland -Dglvnd=enabled -Dglx=dri -Degl=enabled \
        -Dgbm=enabled -Dgallium-drivers=zink,softpipe -Dllvm=disabled -Dvulkan-drivers=virtio \
        -Dvulkan-layers= -Dtools= -Dlibunwind=disabled -Dvalgrind=disabled \
        -Ddisplay-info=disabled -Dxmlconfig=disabled -Dexpat=disabled -Dunversion-libgallium=true
    meson install -C drivers --destdir /build/stage
    install -Dm644 "$mesa/docs/license.rst" stage/usr/share/licenses/mesa/license.rst
    tar -C stage/usr -cf /out/sandbox.tar lib share/glvnd share/vulkan share/licenses
}

packages() {
    local k
    k=$(ls /out/kernel/linux-underlay-[0-9]*.pkg.tar.* | sort -V | tail -1)
    setup
    (cd /build/guest/underlay-agent && runuser -u builder -- makepkg --noconfirm)
    (cd /build/guest/mesa
     source PKGBUILD
     pacman -S --needed --noconfirm "${depends[@]}" "${makedepends[@]}"
     runuser -u builder -- makepkg --noconfirm)
    (cd /build/guest/underlay-pointer
     source PKGBUILD
     pacman -S --needed --noconfirm "${depends[@]}" "${makedepends[@]}"
     runuser -u builder -- makepkg --noconfirm)
    cp /out/sandbox.tar /build/guest/underlay-guest/
    # Files only: what it depends on is for the guest to have, not the builder.
    (cd /build/guest/underlay-guest && runuser -u builder -- makepkg --noconfirm --nodeps)
    rm -rf /out/pkgs && mkdir -p /out/pkgs
    cp "$k" /build/guest/{mesa,underlay-agent,underlay-guest,underlay-pointer}/*.pkg.tar.* /out/pkgs/
    # The builder's initramfs holds this kernel's modules.
    pacman -U --noconfirm "$k"
    /build/guest/image/make-builder.sh /out/builder.img
    bsdtar -xOf "$k" boot/Image > /out/Image
    ls -la /out /out/pkgs
}

case "${1:-}" in
    container | kernel | sandbox | packages) "$1" ;;
    *) sed -n '2,20p' "$0" >&2; exit 2 ;;
esac
