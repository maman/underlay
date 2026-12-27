#!/bin/bash
# Builds the Linux side of a release as Fedora aarch64 RPMs: the kernel, the
# guest tools, the custom Fedora Mesa/pointer graphics package, and the
# image builder and unlock initramfs.
#
#   guest/build.sh kernel|sandbox|fedora|packages
#
# Inside a container, the checkout is at /src (read only is enough) and
# results go to /out:
#
#   docker run --rm -v "$PWD":/src:ro -v "$PWD/target/guest":/out \
#       fedora:45 /src/guest/build.sh kernel
#   docker run --rm -v "$PWD":/src:ro -v "$PWD/target/guest":/out \
#       ubuntu:24.04 /src/guest/build.sh sandbox
#   docker run --rm -v "$PWD":/src:ro -v "$PWD/target/guest":/out \
#       fedora:45 /src/guest/build.sh fedora
#   docker run --rm -v "$PWD":/src:ro -v "$PWD/target/guest":/out \
#       fedora:45 /src/guest/build.sh packages
#
# kernel writes /out/kernel/linux-underlay-*.aarch64.rpm and
# linux-underlay-headers-*.aarch64.rpm, and does nothing if both are there.
# sandbox writes /out/sandbox.tar with the Flatpak/Snap Mesa
# userspace. fedora writes /out/graphics/underlay-graphics-*.aarch64.rpm.
# packages needs those and writes /out/pkgs/ (all release RPMs),
# /out/Image, /out/builder.img and /out/unlock.img.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)

rpm_topdir() {
    local top=$1
    rm -rf "$top"
    mkdir -p "$top"/BUILD "$top"/BUILDROOT "$top"/RPMS "$top"/SOURCES "$top"/SPECS "$top"/SRPMS
}

rpm_build() {
    local top=$1 spec=$2
    rpmbuild --define "_topdir $top" -bb "$spec"
}

spec_value() {
    sed -n "s/^$2: //p" "$1" | head -1
}

spec_release() {
    sed -n 's/^Release: \([0-9][0-9]*\).*/\1/p' "$1" | head -1
}

kernel() {
    mkdir -p /out/kernel
    if compgen -G '/out/kernel/linux-underlay-[0-9]*.aarch64.rpm' >/dev/null &&
       compgen -G '/out/kernel/linux-underlay-headers-[0-9]*.aarch64.rpm' >/dev/null; then
        echo "kernel: already built"
        return
    fi
    dnf -y install --setopt=install_weak_deps=False \
        rpm-build gcc make binutils bc flex bison perl python3 git patch tar xz gzip \
        diffutils findutils which kmod openssl-devel elfutils-libelf-devel \
        xmlto docbook-style-xsl curl ca-certificates coreutils sed grep >/dev/null

    local spec=/src/guest/kernel/linux-underlay.spec
    local work=/build/linux-underlay-rpm value file url
    rpm_topdir "$work"
    cp "$spec" "$work/SPECS/"
    while IFS= read -r value; do
        case $value in
            http://*|https://*)
                file=${value##*#/}
                [ "$file" = "$value" ] && file=${value##*/}
                url=${value%%#*}
                curl -fsSL --retry 3 -o "$work/SOURCES/$file" "$url" ;;
            *)
                cp "/src/guest/kernel/$value" "$work/SOURCES/$value" ;;
        esac
    done < <(sed -n 's/^\(Source\|Patch\)[0-9]*:[[:space:]]*//p' "$spec")
    (cd "$work/SOURCES" && sha256sum -c /src/guest/kernel/sources.sha256)

    rpm_build "$work" "$work/SPECS/linux-underlay.spec"
    cp "$work"/RPMS/aarch64/linux-underlay-*.aarch64.rpm /out/kernel/
}

# Build against the older userspace shipped by core24, not rolling Arch.
# Neither Flatpak nor snapd needs to be installed on the build machine.
sandbox() {
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends build-essential ca-certificates curl git patch \
        bison flex ninja-build pkg-config python3-mako python3-packaging python3-venv \
        python3-yaml libdrm-dev libglvnd-dev libwayland-dev libwayland-egl-backend-dev \
        libx11-xcb-dev libxcb-dri3-dev libxcb-glx0-dev libxcb-present-dev libxcb-shm0-dev \
        libxcb-sync-dev libxcb-xfixes0-dev libxext-dev libxrandr-dev libxshmfence-dev \
        libxxf86vm-dev libzstd-dev zlib1g-dev

    local work
    work=$(mktemp -d)
    trap "rm -rf '$work'" EXIT
    cd "$work"
    python3 -m venv --system-site-packages venv
    export PATH="$work/venv/bin:$PATH"
    pip install meson==1.7.0

    local spec=/src/guest/mesa/underlay-graphics.spec
    local version release url file sha mesa
    version=$(spec_value "$spec" Version)
    release=$(spec_release "$spec")
    url=$(spec_value "$spec" Source0)
    file=${url##*/}
    sha=$(awk -v file="$file" '$2 == file { print $1 }' /src/guest/mesa/sources.sha256)
    [ -n "$sha" ] || { echo "missing checksum for $file" >&2; exit 1; }
    curl -fsSL -o "$file" "$url"
    echo "$sha  $file" | sha256sum -c -
    tar xf "$file"
    mesa=mesa-$version
    echo "$version-underlay$release" > "$mesa/VERSION"
    patch -d "$mesa" -p1 < /src/guest/mesa/0001-zink-resume-suspended-queries.patch
    patch -d "$mesa" -p1 < /src/guest/mesa/0002-static-drirc-kernel-driver.patch
    cp /src/guest/underlay-guest/50-underlay-venus.conf "$mesa/src/util/"

    # Flatpak caches ld.so paths by extension commit. GL.host always has
    # the same identifier (local), even when the guest updates Mesa.
    meson setup drivers "$mesa" --prefix=/usr --libdir=lib --buildtype=release --strip \
        -Db_ndebug=true -Dplatforms=x11,wayland -Dglvnd=enabled -Dglx=dri -Degl=enabled \
        -Dgbm=enabled -Dgallium-drivers=zink,softpipe -Dllvm=disabled -Dvulkan-drivers=virtio \
        -Dvulkan-layers= -Dtools= -Dlibunwind=disabled -Dvalgrind=disabled \
        -Ddisplay-info=disabled -Dxmlconfig=disabled -Dexpat=disabled -Dunversion-libgallium=true
    meson install -C drivers --destdir "$work/stage"
    install -Dm644 "$mesa/docs/license.rst" "$work/stage/usr/share/licenses/mesa/license.rst"
    tar -C "$work/stage/usr" -cf /out/sandbox.tar lib share/glvnd share/vulkan share/licenses
}

# Build the custom Mesa and pointer integration against Fedora's userspace.
# The cloud image already has the matching Fedora Mesa package dependencies;
# the kit overlays these files after that and keeps dnf from replacing them.
fedora() {
    dnf -y install --setopt=install_weak_deps=False \
        rpm-build gcc gcc-c++ make meson ninja-build pkgconf-pkg-config \
        python3 python3-mako python3-packaging python3-pyyaml bison flex git patch tar xz \
        curl ca-certificates diffutils kernel-headers lua \
        libdrm-devel libglvnd-devel wayland-devel wayland-protocols-devel \
        libX11-devel libxcb-devel libXext-devel libXrandr-devel libXdamage-devel libXfixes-devel \
        libxshmfence-devel libXxf86vm-devel xorg-x11-proto-devel \
        expat-devel elfutils-libelf-devel zlib-ng-compat-devel libzstd-devel llvm-devel \
        glslang-devel spirv-tools-devel spirv-llvm-translator-devel libva-devel venus-protocol-devel \
        vulkan-loader-devel vulkan-headers libinput-devel >/dev/null

    local spec=/src/guest/mesa/underlay-graphics.spec
    local work=/build/underlay-graphics-rpm url file sha
    rpm_topdir "$work"
    cp "$spec" "$work/SPECS/"
    url=$(spec_value "$spec" Source0)
    file=${url##*/}
    sha=$(awk -v file="$file" '$2 == file { print $1 }' /src/guest/mesa/sources.sha256)
    [ -n "$sha" ] || { echo "missing checksum for $file" >&2; exit 1; }
    curl -fsSL --retry 3 -o "$work/SOURCES/$file" "$url"
    (cd "$work/SOURCES" && echo "$sha  $file" | sha256sum -c -)
    cp /src/guest/mesa/0001-zink-resume-suspended-queries.patch \
        /src/guest/mesa/0002-static-drirc-kernel-driver.patch "$work/SOURCES/"
    cp /src/guest/underlay-guest/50-underlay-venus.conf "$work/SOURCES/"
    cp /src/guest/underlay-pointer/pointer.c \
        /src/guest/underlay-pointer/kwin_wayland \
        /src/guest/underlay-pointer/underlay-pointer \
        /src/guest/underlay-pointer/90-underlay-pointer.conf \
        /src/guest/underlay-pointer/calibrate.py \
        /src/guest/underlay-pointer/curve.h \
        /src/guest/underlay-pointer/voyager-reference.csv \
        /src/guest/underlay-pointer/voyager-physical.jsonl "$work/SOURCES/"

    rpm_build "$work" "$work/SPECS/underlay-graphics.spec"
    mkdir -p /out/graphics
    cp "$work"/RPMS/aarch64/underlay-graphics-*.aarch64.rpm /out/graphics/
}

packages() {
    set -- /out/kernel/linux-underlay-[0-9]*.aarch64.rpm
    [[ $# == 1 && -f $1 ]] || { echo "expected one kernel RPM in /out/kernel" >&2; exit 1; }
    local kernel_rpm=$1
    set -- /out/graphics/underlay-graphics-[0-9]*.aarch64.rpm
    [[ $# == 1 && -f $1 ]] || { echo "expected one graphics RPM in /out/graphics" >&2; exit 1; }
    local graphics_rpm=$1
    [ -f /out/sandbox.tar ] || { echo "missing /out/sandbox.tar: run the sandbox step first" >&2; exit 1; }

    dnf -y install --setopt=install_weak_deps=False \
        rpm-build cargo rust gcc gcc-c++ make kmod kmod-devel pkgconf-pkg-config \
        tar gzip xz dracut busybox cryptsetup device-mapper e2fsprogs dosfstools \
        gnupg2 gnupg2-verify bsdtar libarchive iproute util-linux zstd qemu-img \
        curl ca-certificates coreutils sed grep findutils diffutils which >/dev/null

    local work
    work=/build/underlay-agent-rpm
    rpm_topdir "$work"
    cp /src/guest/underlay-agent/underlay-agent.spec "$work/SPECS/"
    tar -C /src -czf "$work/SOURCES/underlay-agent-workspace.tar.gz" \
        Cargo.toml Cargo.lock rustfmt.toml crates
    cp /src/guest/underlay-agent/webcam.c \
        /src/guest/underlay-agent/underlay-agent.service \
        /src/guest/underlay-agent/underlay-login-key.service \
        /src/guest/underlay-agent/underlay-clock.service \
        /src/guest/underlay-agent/underlay-webcam.socket \
        /src/guest/underlay-agent/underlay-webcam@.service \
        /src/guest/underlay-agent/org.underlay.Host.conf \
        /src/guest/underlay-agent/72-underlay-camera.rules "$work/SOURCES/"
    rpm_build "$work" "$work/SPECS/underlay-agent.spec"
    local agent_rpm
    agent_rpm=$(echo "$work"/RPMS/aarch64/underlay-agent-*.aarch64.rpm)

    work=/build/underlay-guest-rpm
    rpm_topdir "$work"
    cp /src/guest/underlay-guest/underlay-guest.spec "$work/SPECS/"
    mkdir -p "$work/src/underlay-guest"
    cp -a /src/guest/underlay-guest/. "$work/src/underlay-guest/"
    cp /out/sandbox.tar "$work/src/underlay-guest/sandbox.tar"
    tar -C "$work/src" -czf "$work/SOURCES/underlay-guest-src.tar.gz" underlay-guest
    rpm_build "$work" "$work/SPECS/underlay-guest.spec"
    local guest_rpm
    guest_rpm=$(echo "$work"/RPMS/noarch/underlay-guest-*.noarch.rpm)

    # Install just the kernel modules and agent the initramfs needs.
    rpm -ivh --nodeps --nosignature "$kernel_rpm" >/dev/null
    local release
    set -- /usr/lib/modules/*-underlay
    [[ $# == 1 && -d $1 ]] || { echo "kernel RPM did not install one module tree" >&2; exit 1; }
    release=${1##*/}
    depmod -a "$release"
    mkdir -p /usr/lib/underlay
    bsdtar -xf "$agent_rpm" -C / usr/lib/underlay/underlay-agent
    bash /src/guest/image/make-builder.sh /out/builder.img
    bash /src/guest/unlock/build.sh /out/unlock.img /usr/lib/underlay/underlay-agent
    bsdtar -xOf "$kernel_rpm" ./boot/Image > /out/Image

    rm -rf /out/pkgs
    mkdir -p /out/pkgs
    cp "$kernel_rpm" "$graphics_rpm" "$agent_rpm" "$guest_rpm" /out/pkgs/
    ls -la /out /out/pkgs
}

case "${1:-}" in
    kernel | sandbox | fedora | packages) "$1" ;;
    *) sed -n '2,24p' "$0" >&2; exit 2 ;;
esac
