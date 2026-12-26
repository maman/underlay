# Desktop defaults, first-boot tools and sandbox graphics overlays staged
# into the guest kit as a Fedora noarch RPM.
%global debug_package %{nil}
# The sandbox overlays are Ubuntu arm64 libraries for Flatpak and Snap,
# staged as data rather than run by Fedora.
%global _binaries_in_noarch_packages_terminate_build 0

Name: underlay-guest
Version: 1
Release: 51%{?dist}
Summary: Settings and first-boot tools for Linux running under Underlay
License: GPL-3.0-only AND MIT AND BSD-3-Clause AND SGI-B-2.0
URL: https://github.com/seg6/underlay
BuildArch: noarch

Source0: underlay-guest-src.tar.gz

%description
Configuration, desktop setup and the Flatpak/Snap Mesa overlays shipped
in Underlay's guest kit.

%prep
%setup -q -n underlay-guest

%install
cd %{_builddir}/underlay-guest
mkdir sandbox
tar -xf sandbox.tar -C sandbox
dest=%{buildroot}/usr/share/underlay/sandbox/var/lib
fp=$dest/flatpak/extension/org.freedesktop.Platform.GL.host/aarch64/1.4
prefix=/usr/lib/aarch64-linux-gnu/GL/host/lib

if [ -f sandbox/share/licenses/mesa/license.rst ]; then
    install -Dm644 sandbox/share/licenses/mesa/license.rst \
        %{buildroot}/usr/share/licenses/underlay-guest/mesa.rst
fi
if [ -d sandbox/lib ]; then
    install -Dm755 -t "$fp/lib" \
        sandbox/lib/libEGL_mesa.so.0 \
        sandbox/lib/libGLX_mesa.so.0 \
        sandbox/lib/libgallium_dri.so \
        sandbox/lib/libvulkan_virtio.so
    install -Dm755 sandbox/lib/gbm/dri_gbm.so "$fp/lib/gbm/dri_gbm.so"
    install -Dm644 -t "$fp/glvnd/egl_vendor.d" sandbox/share/glvnd/egl_vendor.d/50_mesa.json
    # Flatpak merges by filename, first extension wins. Publish Venus once
    # in Asahi's slot: this VM has no Asahi native context to probe.
    icd="$fp/vulkan/icd.d/asahi_icd.aarch64.json"
    install -Dm644 sandbox/share/vulkan/icd.d/virtio_icd.aarch64.json "$icd"
    sed -i "s|/usr/lib/libvulkan_virtio.so|$prefix/libvulkan_virtio.so|" "$icd"

    # mesa-2404 already supplies virtio_icd.json. A second manifest would
    # enumerate the same GPU twice. Its wrapper checks host EGL vendors first.
    snap="$dest/snapd/lib"
    flatpak=/var/lib/flatpak/extension/org.freedesktop.Platform.GL.host/aarch64/1.4/lib
    mkdir -p "$snap/gl/gbm" "$snap/glvnd/egl_vendor.d"
    for lib in sandbox/lib/*.so*; do
        ln -s "$flatpak/${lib##*/}" "$snap/gl/"
    done
    # GBM tries the kernel driver name before the provider's generic dri_gbm.
    ln -s "$flatpak/gbm/dri_gbm.so" "$snap/gl/gbm/virtio_gpu_gbm.so"
    sed 's|libEGL_mesa.so.0|/var/lib/snapd/lib/gl/libEGL_mesa.so.0|' \
        sandbox/share/glvnd/egl_vendor.d/50_mesa.json > "$snap/glvnd/egl_vendor.d/10_underlay.json"
fi

install -Dm644 underlay.modprobe.conf %{buildroot}/usr/lib/modprobe.d/underlay.conf
install -Dm755 firstboot %{buildroot}/usr/lib/underlay/firstboot
install -Dm644 underlay-firstboot.service %{buildroot}/usr/lib/systemd/system/underlay-firstboot.service
install -Dm644 50-underlay-logind.conf %{buildroot}/usr/lib/systemd/logind.conf.d/50-underlay.conf
install -Dm644 serial-getty-term.conf %{buildroot}/usr/lib/systemd/system/serial-getty@hvc0.service.d/50-underlay.conf
install -Dm644 50-underlay.quirks %{buildroot}/usr/share/libinput/50-underlay.quirks
install -Dm644 50-underlay-sleep.conf %{buildroot}/usr/lib/systemd/sleep.conf.d/50-underlay.conf
install -Dm644 suspend-underlay.conf %{buildroot}/usr/lib/systemd/system/systemd-suspend.service.d/50-underlay.conf
install -Dm755 stop-plasma-keyboard %{buildroot}/usr/lib/underlay/stop-plasma-keyboard
install -Dm644 plasma-kwin-stop.conf %{buildroot}/usr/lib/systemd/user/plasma-kwin_wayland.service.d/50-underlay.conf
install -Dm644 underlay-modules.conf %{buildroot}/usr/lib/modules-load.d/underlay.conf
install -Dm755 mount-shares %{buildroot}/usr/lib/underlay/mount-shares
install -Dm644 underlay-shares.service %{buildroot}/usr/lib/systemd/system/underlay-shares.service
install -Dm755 mount-fonts %{buildroot}/usr/lib/underlay/mount-fonts
install -Dm644 underlay-fonts.service %{buildroot}/usr/lib/systemd/system/underlay-fonts.service
install -Dm644 50-apple-color-emoji.conf %{buildroot}/usr/share/fontconfig/conf.avail/50-apple-color-emoji.conf
install -d %{buildroot}/etc/fonts/conf.d
ln -s ../../../usr/share/fontconfig/conf.avail/50-apple-color-emoji.conf %{buildroot}/etc/fonts/conf.d/50-apple-color-emoji.conf
install -Dm644 50-mac-system-font.conf %{buildroot}/usr/share/fontconfig/conf.avail/50-mac-system-font.conf
ln -s ../../../usr/share/fontconfig/conf.avail/50-mac-system-font.conf %{buildroot}/etc/fonts/conf.d/50-mac-system-font.conf
# Flatpak applications see /usr/share/fonts at /run/host/fonts; mount-fonts
# points them at this copy of the font settings.
install -Dm644 flatpak-fonts.conf %{buildroot}/usr/share/fonts/underlay/fonts.conf
install -Dm644 -t %{buildroot}/usr/share/fonts/underlay 50-mac-system-font.conf 50-apple-color-emoji.conf
ext=underlay-focus@underlay.local
install -Dm644 gnome-extensions/$ext/metadata.json %{buildroot}/usr/share/gnome-shell/extensions/$ext/metadata.json
install -Dm644 gnome-extensions/$ext/extension.js %{buildroot}/usr/share/gnome-shell/extensions/$ext/extension.js
install -Dm644 kdeglobals %{buildroot}/etc/xdg/kdeglobals
install -Dm755 setup-desktop %{buildroot}/usr/lib/underlay/setup-desktop
install -Dm755 underlay-login-pam %{buildroot}/usr/lib/underlay/underlay-login-pam
install -Dm644 underlay-session.sh %{buildroot}/etc/profile.d/underlay-session.sh
(cd desktop && find . -type f -exec install -Dm644 {} %{buildroot}/usr/share/underlay/desktop/{} \;)

%files
/usr/share/underlay/sandbox/var/lib
/usr/share/licenses/underlay-guest/mesa.rst
/usr/lib/modprobe.d/underlay.conf
/usr/lib/underlay/firstboot
/usr/lib/systemd/system/underlay-firstboot.service
/usr/lib/systemd/logind.conf.d/50-underlay.conf
/usr/lib/systemd/system/serial-getty@hvc0.service.d/50-underlay.conf
/usr/share/libinput/50-underlay.quirks
/usr/lib/systemd/sleep.conf.d/50-underlay.conf
/usr/lib/systemd/system/systemd-suspend.service.d/50-underlay.conf
/usr/lib/underlay/stop-plasma-keyboard
/usr/lib/systemd/user/plasma-kwin_wayland.service.d/50-underlay.conf
/usr/lib/modules-load.d/underlay.conf
/usr/lib/underlay/mount-shares
/usr/lib/systemd/system/underlay-shares.service
/usr/lib/underlay/mount-fonts
/usr/lib/systemd/system/underlay-fonts.service
/usr/share/fontconfig/conf.avail/50-apple-color-emoji.conf
/etc/fonts/conf.d/50-apple-color-emoji.conf
/usr/share/fontconfig/conf.avail/50-mac-system-font.conf
/etc/fonts/conf.d/50-mac-system-font.conf
/usr/share/fonts/underlay
/usr/share/gnome-shell/extensions/underlay-focus@underlay.local/metadata.json
/usr/share/gnome-shell/extensions/underlay-focus@underlay.local/extension.js
/etc/xdg/kdeglobals
/usr/lib/underlay/setup-desktop
/usr/lib/underlay/underlay-login-pam
/etc/profile.d/underlay-session.sh
/usr/share/underlay/desktop

%postun
# Removing the package removes the file Flatpak applications are pointed at.
if [ "$1" = 0 ] && command -v flatpak >/dev/null 2>&1 &&
   flatpak override --system --show 2>/dev/null |
       grep -qx 'FONTCONFIG_FILE=/run/host/fonts/underlay/fonts.conf'; then
    flatpak override --system --unset-env=FONTCONFIG_FILE || :
fi
