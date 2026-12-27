# The custom Fedora-built Mesa (Zink/Venus), drirc and KWin pointer shim
# shipped as the guest kit's graphics RPM.
%global debug_package %{nil}
%global __os_install_post %{nil}
%global releasenum 4

Name: underlay-graphics
Version: 26.3.1
Release: 5%{?dist}
Summary: Patched Mesa and KWin pointer integration for Underlay's Fedora guest
License: MIT AND BSD-3-Clause AND SGI-B-2.0 AND GPL-3.0-only
URL: https://www.mesa3d.org/
ExclusiveArch: aarch64
AutoReqProv: no

BuildRequires: bison
BuildRequires: ca-certificates
BuildRequires: curl
BuildRequires: diffutils
BuildRequires: elfutils-libelf-devel
BuildRequires: expat-devel
BuildRequires: flex
BuildRequires: gcc
BuildRequires: gcc-c++
BuildRequires: git
BuildRequires: glslang-devel
BuildRequires: kernel-headers
BuildRequires: libdrm-devel
BuildRequires: libglvnd-devel
BuildRequires: libinput-devel
BuildRequires: libva-devel
BuildRequires: libX11-devel
BuildRequires: libXdamage-devel
BuildRequires: libXext-devel
BuildRequires: libXfixes-devel
BuildRequires: libXrandr-devel
BuildRequires: libxshmfence-devel
BuildRequires: libXxf86vm-devel
BuildRequires: libxcb-devel
BuildRequires: libzstd-devel
BuildRequires: llvm-devel
BuildRequires: lua
BuildRequires: meson
BuildRequires: ninja-build
BuildRequires: patch
BuildRequires: pkgconf-pkg-config
BuildRequires: python3
BuildRequires: python3-mako
BuildRequires: python3-packaging
BuildRequires: python3-pyyaml
BuildRequires: spirv-llvm-translator-devel
BuildRequires: spirv-tools-devel
BuildRequires: tar
BuildRequires: venus-protocol-devel
BuildRequires: vulkan-headers
BuildRequires: vulkan-loader-devel
BuildRequires: wayland-devel
BuildRequires: wayland-protocols-devel
BuildRequires: xorg-x11-proto-devel
BuildRequires: xz
BuildRequires: zlib-ng-compat-devel

Source0: https://archive.mesa3d.org/mesa-26.3.1.tar.xz
Source1: 50-underlay-venus.conf
Source2: pointer.c
Source3: kwin_wayland
Source4: underlay-pointer
Source5: 90-underlay-pointer.conf
Source6: calibrate.py
Source7: voyager-reference.csv
Source8: voyager-physical.jsonl
Source9: curve.h

Patch0: 0001-zink-resume-suspended-queries.patch
Patch1: 0002-static-drirc-kernel-driver.patch

%description
Mesa 26.3.1 with Underlay's Zink query and static drirc fixes, the Venus
driconf entry, and the calibrated KWin libinput pointer shim.

%prep
rm -rf %{_builddir}/mesa-%{version} %{_builddir}/pointer
tar -xJf %{SOURCE0} -C %{_builddir}
cd %{_builddir}/mesa-%{version}
patch -Np1 < %{PATCH0}
patch -Np1 < %{PATCH1}
echo "%{version}-underlay%{releasenum}" > VERSION
install -m644 %{SOURCE1} src/util/50-underlay-venus.conf
mkdir -p %{_builddir}/pointer
cp %{SOURCE2} %{_builddir}/pointer/pointer.c
cp %{SOURCE6} %{_builddir}/pointer/calibrate.py
cp %{SOURCE7} %{_builddir}/pointer/voyager-reference.csv
cp %{SOURCE8} %{_builddir}/pointer/voyager-physical.jsonl
cp %{SOURCE9} %{_builddir}/pointer/curve.h

%build
cd %{_builddir}/mesa-%{version}
# DRM, wayland and X11 headers are enough for the desktop; skip optional
# dependencies the guest may not carry, while keeping the dynamic drirc
# file under /usr/share/drirc.d active.
meson setup build . --prefix=/usr --libdir=lib64 --buildtype=plain -Db_ndebug=true \
    -Dplatforms=x11,wayland -Dglvnd=enabled -Dglx=dri -Degl=enabled -Dgbm=enabled \
    -Dgallium-drivers=zink,virgl,llvmpipe,softpipe -Dgallium-va=enabled -Dvideo-codecs=all \
    -Dllvm=enabled -Dshared-llvm=enabled -Dvulkan-drivers=virtio -Dvulkan-layers= -Dtools= \
    -Dexpat=enabled -Dxmlconfig=enabled -Dzstd=enabled \
    -Ddisplay-info=disabled -Dlibunwind=disabled -Dvalgrind=disabled -Dlmsensors=disabled
meson compile -C build

cd %{_builddir}/pointer
python3 calibrate.py --lua > curve.lua
cc %{optflags} -I. -fPIC -shared -Wall -Wextra -Werror \
    pointer.c -o pointer.so $(pkg-config --cflags --libs libinput) -ldl -lm -lpthread

%check
cd %{_builddir}/pointer
python3 calibrate.py --check
python3 calibrate.py --check-lua

%install
cd %{_builddir}/mesa-%{version}
meson install -C build --destdir %{buildroot} --no-rebuild
# A runtime overlay: headers stay with Fedora's -devel packages.
rm -rf %{buildroot}/usr/include
ln -s libGLX_mesa.so.0 %{buildroot}/usr/lib64/libGLX_indirect.so.0
install -Dm644 docs/license.rst %{buildroot}/usr/share/licenses/mesa/license.rst

install -Dm755 %{_builddir}/pointer/pointer.so %{buildroot}/usr/lib/underlay/pointer/pointer.so
install -Dm755 %{SOURCE3} %{buildroot}/usr/lib/underlay/pointer/kwin_wayland
install -Dm755 %{SOURCE4} %{buildroot}/usr/bin/underlay-pointer
install -Dm644 %{_builddir}/pointer/curve.lua %{buildroot}/usr/share/underlay/pointer/curve.lua
install -Dm644 %{SOURCE5} %{buildroot}/usr/share/underlay/pointer/90-underlay-pointer.conf
install -Dm644 %{SOURCE1} %{buildroot}/usr/share/drirc.d/50-underlay-venus.conf
mkdir -p %{buildroot}/usr/share/underlay
touch %{buildroot}/usr/share/underlay/custom-mesa

%files
/usr/lib64
/usr/lib/underlay
/usr/bin/underlay-pointer
/usr/share
