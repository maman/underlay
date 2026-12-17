# The Underlay guest kernel, built directly as a Fedora aarch64 RPM.
# The base configuration and the 0001-0005 patches come from Arch Linux
# ARM's linux-aarch64 recipe; the Underlay patches, v4l2loopback module,
# fresh-frame fix and direct-boot configuration live in this directory.
%global releasenum 19
%global loopbackver 0.15.4
%global debug_package %{nil}
%global __os_install_post %{nil}

Name: linux-underlay
Version: 7.3.8
Release: 19%{?dist}
Summary: Underlay guest kernel with virtio, camera and nested-virtualization support
License: GPL-2.0-only
URL: https://www.kernel.org/
ExclusiveArch: aarch64
AutoReqProv: no

BuildRequires: bc
BuildRequires: binutils
BuildRequires: bison
BuildRequires: coreutils
BuildRequires: diffutils
BuildRequires: elfutils-libelf-devel
BuildRequires: findutils
BuildRequires: flex
BuildRequires: gcc
BuildRequires: git
BuildRequires: gzip
BuildRequires: kmod
BuildRequires: make
BuildRequires: openssl-devel
BuildRequires: perl
BuildRequires: python3
BuildRequires: tar
BuildRequires: xz

Source0: https://www.kernel.org/pub/linux/kernel/v7.x/linux-7.3.tar.xz
Source1: https://www.kernel.org/pub/linux/kernel/v7.x/patch-7.3.8.xz
Source2: https://codeload.github.com/v4l2loopback/v4l2loopback/tar.gz/refs/tags/v0.15.4#/v4l2loopback-0.15.4.tar.gz
Source3: config
Source4: underlay.config

Patch0: 0001-arm64-dts-rockchip-disable-pwm0-on-rk3399-firefly.patch
Patch1: 0002-pps-Compatibility-hack-should-be-X86-specific.patch
Patch2: 0003-Revert-arm64-dts-rockchip-Move-rk3568-PCIe3-MSI-to-u.patch
Patch3: 0004-serial-amba-pl011-add-arm-pl011-axi-binding-for-RP1.patch
Patch4: 0005-arm64-dts-rpi5-add-RP1-UART0-GPIO14-15-console.patch
Patch5: 0101-drm-virtio-let-the-host-pace-page-flips.patch
Patch6: 0102-drm-virtio-offer-the-cursor-plane-to-every-compositor.patch
Patch7: 0103-power-supply-the-power-supplies-of-an-Underlay-host.patch
Patch8: 0104-drm-virtio-keep-a-blob-s-damage-across-page-flips.patch
Patch9: 0105-drm-virtio-scan-out-alpha-and-RGBA-ordered-framebuffers.patch
Patch10: 0106-drm-virtio-round-a-blob-s-size-up-to-the-host-s-alignment.patch
Patch11: 0107-drm-virtio-time-a-host-paced-flip-when-the-host-shows-it.patch
Patch12: 0108-v4l2loopback-wait-for-a-fresh-camera-frame.patch

%description
Linux %{version} for the Fedora guest Underlay boots directly, with
virtio, built-in btrfs/ext4/zstd, LUKS, KVM and the v4l2loopback camera
module.

%package headers
Summary: Headers and scripts for building modules for the Underlay guest kernel
License: GPL-2.0-only
Requires: %{name} = %{version}-%{release}

%description headers
Header files, Kconfig files, generated build files and scripts for
building external modules against %{name} %{version}.

%prep
rm -rf %{_builddir}/linux-7.3 %{_builddir}/v4l2loopback-%{loopbackver}
tar -xf %{SOURCE0} -C %{_builddir}
tar -xzf %{SOURCE2} -C %{_builddir}

cd %{_builddir}/linux-7.3
echo "-%{releasenum}" > localversion.10-pkgrel
echo "-underlay" > localversion.20-pkgname
xzcat %{SOURCE1} | git apply --whitespace=nowarn -

# Arch Linux ARM's board patches, retained as local deltas.
git apply --whitespace=nowarn %{PATCH0}
git apply --whitespace=nowarn %{PATCH1}
git apply --whitespace=nowarn %{PATCH2}
git apply --whitespace=nowarn %{PATCH3}
git apply --whitespace=nowarn %{PATCH4}

# Underlay's virtio-gpu, cursor, power-supply and display patches.
git apply --whitespace=nowarn %{PATCH5}
git apply --whitespace=nowarn %{PATCH6}
git apply --whitespace=nowarn %{PATCH7}
git apply --whitespace=nowarn %{PATCH8}
git apply --whitespace=nowarn %{PATCH9}
git apply --whitespace=nowarn %{PATCH10}
git apply --whitespace=nowarn %{PATCH11}

patch -d %{_builddir}/v4l2loopback-%{loopbackver} -p1 < %{PATCH12}

cat %{SOURCE3} > .config
scripts/kconfig/merge_config.sh -m .config %{SOURCE4}
make olddefconfig
# Fail the build if a requested option did not stick, or if one that was
# turned off came back because another option selects it.
while IFS= read -r line; do
    case $line in
        CONFIG_*)
            grep -qx -- "$line" .config || { echo "not applied: $line"; exit 1; }
            ;;
        "# CONFIG_"*" is not set")
            opt=${line#\# }
            opt=${opt% is not set}
            ! grep -qE -- "^${opt}=[ym]$" .config || { echo "not disabled: $opt"; exit 1; }
            ;;
    esac
done < %{SOURCE4}

%build
cd %{_builddir}/linux-7.3
make %{?_smp_mflags} prepare
make -s kernelrelease > version
unset LDFLAGS
make %{?_smp_mflags} Image Image.gz modules System.map
make %{?_smp_mflags} M=%{_builddir}/v4l2loopback-%{loopbackver} modules

%install
cd %{_builddir}/linux-7.3
kernver=$(<version)
[ "$kernver" = "%{version}-%{releasenum}-underlay" ]
modulesdir=%{buildroot}/usr/lib/modules/$kernver
install -Dm644 arch/arm64/boot/Image %{buildroot}/boot/Image
install -Dm644 arch/arm64/boot/Image.gz %{buildroot}/boot/Image.gz
make INSTALL_MOD_PATH=%{buildroot}/usr INSTALL_MOD_STRIP=1 DEPMOD=/doesnt/exist modules_install
make M=%{_builddir}/v4l2loopback-%{loopbackver} INSTALL_MOD_PATH=%{buildroot}/usr \
    INSTALL_MOD_DIR=updates/underlay INSTALL_MOD_STRIP=1 DEPMOD=/doesnt/exist modules_install
install -Dm644 .config "$modulesdir/config"
rm -f "$modulesdir/build" "$modulesdir/source"
install -Dm644 COPYING %{buildroot}/usr/share/licenses/linux-underlay/COPYING

# A build tree for external modules, matching the running kernel's release.
headersdir="$modulesdir/build"
install -d "$headersdir"
install -m644 .config Makefile Module.symvers System.map localversion.* version vmlinux "$headersdir/"
install -d "$headersdir/kernel" "$headersdir/arch/arm64" "$headersdir/arch/arm"
install -m644 kernel/Makefile "$headersdir/kernel/"
install -m644 arch/arm64/Makefile "$headersdir/arch/arm64/"
cp -a scripts "$headersdir/"
cp -a include "$headersdir/"
cp -a arch/arm64/include "$headersdir/arch/arm64/"
install -Dm644 arch/arm64/kernel/asm-offsets.s "$headersdir/arch/arm64/kernel/asm-offsets.s"
cp -a arch/arm/include "$headersdir/arch/arm/"
for dir in drivers/md net/mac80211 drivers/media/usb/dvb-usb \
           drivers/media/dvb-frontends drivers/media/tuners drivers/iio/common/hid-sensors; do
    install -d "$headersdir/$dir"
    cp -a "$dir"/*.h "$headersdir/$dir/"
done
install -Dm644 drivers/media/i2c/msp3400-driver.h \
    "$headersdir/drivers/media/i2c/msp3400-driver.h"
find . -name 'Kconfig*' -type f | while IFS= read -r file; do
    install -Dm644 "${file#./}" "$headersdir/${file#./}"
done
for dir in "$headersdir"/arch/*; do
    case ${dir##*/} in
        arm64 | arm) ;;
        *) rm -rf "$dir" ;;
    esac
done
rm -rf "$headersdir/Documentation"
find "$headersdir" -xtype l -delete
find "$headersdir" -type f -name '*.o' -delete
install -d %{buildroot}/usr/src
ln -s ../lib/modules/$kernver/build %{buildroot}/usr/src/linux-underlay
install -Dm644 COPYING %{buildroot}/usr/share/licenses/linux-underlay-headers/COPYING

%files
%license /usr/share/licenses/linux-underlay/COPYING
%exclude /usr/lib/modules/%{version}-%{releasenum}-underlay/build
/boot/Image
/boot/Image.gz
/usr/lib/modules/%{version}-%{releasenum}-underlay

%files headers
%license /usr/share/licenses/linux-underlay-headers/COPYING
/usr/lib/modules/%{version}-%{releasenum}-underlay/build
/usr/src/linux-underlay
