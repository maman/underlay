#!/bin/bash
# Build tiny Fedora RPMs and exercise updates without a VM or privileges.
# Needs rpmbuild, bsdtar and Python 3.
set -euo pipefail
guest=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
mkdir -p pkgs rpmtop/{BUILD,BUILDROOT,RPMS,SOURCES,SPECS,SRPMS}

package() {
    local name=$1 specpath=$2 arch=$3
    shift 3
    local spec=$guest/$specpath ver rel stage=$tmp/stage
    ver=$(sed -n 's/^Version: //p' "$spec" | head -1)
    rel=$(sed -n 's/^Release: \([0-9][0-9]*\).*/\1/p' "$spec" | head -1)
    rm -rf "$stage"
    mkdir -p "$stage"
    local path
    for path in "$@"; do
        mkdir -p "$stage/$(dirname "$path")"
        cp -a "$path" "$stage/$(dirname "$path")/"
    done
    local specfile=$tmp/rpmtop/SPECS/$name.spec
    cat > "$specfile" <<EOF
Name: $name
Version: $ver
Release: $rel
Summary: test
License: MIT
%global debug_package %{nil}
%global __os_install_post %{nil}
AutoReqProv: no
EOF
    [[ $arch == noarch ]] && echo 'BuildArch: noarch' >> "$specfile"
    cat >> "$specfile" <<EOF
%description
test
%install
cp -a "$stage"/. %{buildroot}/
%files
EOF
    local top
    for top in usr etc boot; do
        [ -e "$stage/$top" ] && echo "/$top" >> "$specfile"
    done
    local target=()
    [[ $arch == noarch ]] || target+=(--target "$arch")
    if ! rpmbuild --define "_topdir $tmp/rpmtop" --define "_dbpath $tmp/rpmdb" \
        "${target[@]}" -bb "$specfile" >"$tmp/rpmbuild.log" 2>&1; then
        cat "$tmp/rpmbuild.log" >&2
        exit 1
    fi
    cp "$tmp/rpmtop/RPMS/$arch/$name-$ver-$rel.$arch.rpm" pkgs/
}

kernel_spec=$guest/kernel/linux-underlay.spec
kernel_version=$(sed -n 's/^Version: //p' "$kernel_spec" | head -1)
kernel_release=$(sed -n 's/^Release: \([0-9][0-9]*\).*/\1/p' "$kernel_spec" | head -1)
release=$kernel_version-$kernel_release-underlay

mkdir -p etc usr/lib/underlay usr/lib/systemd/system \
    usr/lib/underlay/pointer \
    usr/share/underlay/sandbox/var/lib/flatpak/extension/org.freedesktop.Platform.GL.host/aarch64/1.4/lib
touch usr/lib/underlay/agent
echo sandbox > usr/share/underlay/sandbox/var/lib/flatpak/extension/org.freedesktop.Platform.GL.host/aarch64/1.4/lib/libEGL_mesa.so.0
echo custom > usr/lib/underlay/pointer/pointer.so
touch usr/share/underlay/custom-mesa
package underlay-agent underlay-agent/underlay-agent.spec aarch64 usr
package underlay-guest underlay-guest/underlay-guest.spec noarch usr etc
package underlay-graphics mesa/underlay-graphics.spec aarch64 usr

modules=usr/lib/modules/$release
mkdir -p boot "$modules/kernel" "$modules/updates/underlay"
module() {
    printf '%s\nvermagic=%s SMP preempt mod_unload aarch64\n' "$1" "$release"
}
module driver > "$modules/kernel/driver.ko"
module camera > "$modules/updates/underlay/v4l2loopback.ko"
echo image > boot/Image
build() { "$guest/kit/build.sh" pkgs kit "$1"; }
repack() {
    module "$1" > "$modules/test.ko"
    package linux-underlay kernel/linux-underlay.spec aarch64 usr/lib/modules boot
    build boot/Image
}
repack one
kernel=(pkgs/linux-underlay-*.rpm)
for path in usr/share/underlay/sandbox/var/lib/flatpak/extension/org.freedesktop.Platform.GL.host/aarch64/1.4/lib/libEGL_mesa.so.0 \
            usr/share/underlay/custom-mesa usr/lib/underlay/pointer/pointer.so \
            usr/lib/underlay/setup-sandbox usr/lib/systemd/system/underlay-sandbox.service; do
    bsdtar -tf kit/root.tar.gz | grep -Fqx "$path" || { echo "kit is missing $path"; exit 1; }
done
[[ $(bsdtar -xOf kit/root.tar.gz usr/share/underlay/sandbox/var/lib/flatpak/extension/org.freedesktop.Platform.GL.host/aarch64/1.4/lib/libEGL_mesa.so.0) == sandbox ]]
# Build the conflicting names inside the archive so this also exercises
# case-insensitive hosts. Both file contents must affect the kit version.
case_pair() {
    module "$1" > "$modules/kernel/xt_DSCP.ko"
    module lower > "$modules/kernel/xt_dscp.ko"
    package linux-underlay kernel/linux-underlay.spec aarch64 usr/lib/modules boot
    build boot/Image
    [[ $(bsdtar -xOf kit/modules.tar.gz "usr/lib/modules/$release/kernel/xt_DSCP.ko") == "$(module "$1")" ]]
    [[ $(bsdtar -xOf kit/modules.tar.gz "usr/lib/modules/$release/kernel/xt_dscp.ko") == "$(module lower)" ]]
}
case_pair upper
cp kit/version previous
case_pair changed
if cmp -s previous kit/version; then echo "ignored a mixed-case module update"; exit 1; fi
rm "$modules/kernel/xt_DSCP.ko" "$modules/kernel/xt_dscp.ko"
# A kernel package naming a second module release is rejected.
mkdir -p "usr/lib/modules/wrong-underlay/kernel"
echo wrong > "usr/lib/modules/wrong-underlay/kernel/x.ko"
package linux-underlay kernel/linux-underlay.spec aarch64 usr/lib/modules boot
if build boot/Image; then echo "accepted mismatched module release"; exit 1; fi
rm -rf "usr/lib/modules/wrong-underlay"
# A module in the right tree but built for another release is rejected.
printf 'stale\nvermagic=7.3.0-0-underlay SMP preempt mod_unload aarch64\n' > "$modules/kernel/stale.ko"
package linux-underlay kernel/linux-underlay.spec aarch64 usr/lib/modules boot
if build boot/Image; then echo "accepted stale kernel module"; exit 1; fi
rm "$modules/kernel/stale.ko"
repack one
if build /dev/null; then echo "accepted mismatched image"; exit 1; fi
cp pkgs/underlay-agent-*.aarch64.rpm pkgs/underlay-agent-0.1.0-0.aarch64.rpm
if build boot/Image; then echo "accepted two agents"; exit 1; fi
rm pkgs/underlay-agent-0.1.0-0.aarch64.rpm

# Redirect absolute paths, stub the Linux tools and record extraction.
sed -e 's|/sys/fs/|./sys/fs/|g' -e 's|/run/|./run/|g' -e 's|/etc/|./etc/|g' -e 's|/usr/|./disk/usr/|g' -e 's|/var/lib/underlay|./disk/var/lib/underlay|g' kit/install > install
cat > mocks <<'MOCK'
tar() {
    echo "$2" >> operations
    if [[ $2 == */root.tar.gz && -f fail ]]; then return 1; fi
    bsdtar -xzf "$2" -C disk
}
depmod() {
    touch "disk/usr/lib/modules/$1/modules.dep"
    [[ ! -f fail-depmod ]]
}
mv() {
    if [[ -f interrupt && $3 == */kit-version ]]; then
        # The simulated guest is its own process. Interrupt after writing
        # kit-version.tmp but before publishing the installation marker.
        exit 137
    fi
    command mv "$@"
}
restorecon() { :; }
findmnt() {
    case "$*" in
        *FSTYPE*) echo btrfs ;;
        *OPTIONS*) echo compress=zstd:1,subvol=var ;;
        *SOURCE*) echo /dev/fixture ;;
        *) return 1 ;;
    esac
}
mountpoint() { [[ -f var-mounted ]]; }
mount() {
    [[ $* == "-t btrfs -o subvol=var /dev/fixture "* ]] || return 1
    mkdir -p "${!#}/lib/selinux/targeted/active/modules"
}
umount() { rmdir "$1"/lib/selinux/targeted/active/modules "$1"/lib/selinux/targeted/active "$1"/lib/selinux/targeted "$1"/lib/selinux "$1"/lib; }
semodule() {
    echo "$*" >> policy-operations
    cmp "${!#}" "$policy" && [[ ! -f fail-policy ]]
}
systemctl() {
    echo "$*" >> units
    [[ ! -f fail-plasma || $* != '--root=/ enable plasmalogin.service' ]] || return 1
    [[ ! -f fail-unit || $* != *underlay-agent.service ]]
}
MOCK
mkdir disk
boot_guest() { BASH_ENV="$PWD/mocks" bash install kit; }
echo ID=fedora > etc/os-release
boot_guest
boot_guest
[[ $(wc -l < operations) -eq 2 ]]
grep -q underlay-firstboot.service units
grep -q underlay-kit.service units
grep -q underlay-sandbox.service units
grep -q underlay-clock.service units
grep -q underlay-fonts.service units
if grep -Eq 'underlay-(repo|esp).service' units; then echo "enabled obsolete units"; exit 1; fi
# Simulate a missing marker with a matching kit and modules.dep. If
# depmod fails after writing its index, both markers must remain invalid.
rm etc/underlay/modules-version
touch fail-depmod
if boot_guest; then echo "ignored depmod failure"; exit 1; fi
[[ ! -e etc/underlay/modules-version && ! -e etc/underlay/kit-version ]]
rm fail-depmod
touch interrupt
if boot_guest; then echo "ignored interruption"; exit 1; else [[ $? == 137 ]]; fi
[[ ! -e etc/underlay/kit-version && -e etc/underlay/kit-version.tmp ]]
grep -Fxq "$(cat etc/underlay/modules-version)" kit/SHA256SUMS
rm interrupt
# The module update finished. A retry should only reinstall the root.
before=$(grep -c modules.tar.gz operations)
boot_guest
[[ $(grep -c modules.tar.gz operations) -eq $before ]]
cmp etc/underlay/kit-version kit/version
# A different module digest invalidates the fast path too.
echo stale > etc/underlay/modules-version
boot_guest
[[ $(grep -c modules.tar.gz operations) -eq $((before+1)) ]]
grep -Fxq "$(cat etc/underlay/modules-version)" kit/SHA256SUMS
# If systemd rejected a mandatory boot unit, retry on the next boot.
echo old > etc/underlay/kit-version
touch fail-unit
if boot_guest; then echo "ignored agent enable failure"; exit 1; fi
[[ ! -e etc/underlay/kit-version ]]
rm fail-unit
boot_guest
cmp etc/underlay/kit-version kit/version
# Fedora policy updates must survive a failed load and retry at next boot.
export policy="$guest/kit/underlay.cil"
mkdir -p etc/selinux/targeted/contexts/files
echo old > etc/underlay/kit-version
touch fail-policy
if boot_guest; then echo "ignored policy load failure"; exit 1; fi
[[ ! -e etc/underlay/kit-version && ! -e etc/underlay/underlay.cil ]]
rm fail-policy
grep -q '^-n -i ' policy-operations
# An update during early boot must use the unmounted Fedora var store
# and release it even when the policy compiler returns an error.
mkdir -p sys/fs/selinux run
touch sys/fs/selinux/enforce fail-policy
if boot_guest; then echo "ignored early policy failure"; exit 1; fi
grep -q '^-S ./run/underlay-var.*lib/selinux -i ' policy-operations
[[ ! -e etc/underlay/kit-version && -z $(ls -A run) ]]
rm fail-policy
boot_guest
[[ -z $(ls -A run) ]]
touch var-mounted
mkdir -p run/systemd/system disk/usr/lib/systemd/system
touch disk/usr/lib/systemd/system/underlay-{webcam.socket,fonts.service}
rm etc/underlay/{kit-version,underlay.cil}
boot_guest
tail -1 policy-operations | grep -q '^-i '
grep -qx 'start --no-block underlay-webcam.socket' units
grep -qx 'start --no-block underlay-fonts.service' units
cmp etc/underlay/underlay.cil "$policy"
cmp etc/underlay/kit-version kit/version
# A failed extraction must leave the previous kit marked for retry.
repack two
touch fail
if boot_guest; then echo "ignored failed extraction"; exit 1; fi
[[ ! -e etc/underlay/kit-version ]]
[[ -f "disk/usr/lib/modules/$release/updates/underlay/v4l2loopback.ko" ]]
rm fail
boot_guest
cmp etc/underlay/kit-version kit/version
[[ $(cat "disk/usr/lib/modules/$release/test.ko") == "$(module two)" ]]
repack three
cp kit/SHA256SUMS original
for archive in modules root; do
    grep -v "  $archive.tar.gz$" original > kit/SHA256SUMS
    if boot_guest; then echo "accepted missing $archive hash"; exit 1; fi
    [[ -s etc/underlay/kit-version && -s etc/underlay/modules-version ]]
done
cp original kit/SHA256SUMS
cp kit/modules.tar.gz modules-backup
echo corrupt >> kit/modules.tar.gz
if boot_guest; then echo "accepted corrupt modules"; exit 1; fi
[[ $(cat "disk/usr/lib/modules/$release/test.ko") == "$(module two)" ]]
cp modules-backup kit/modules.tar.gz
echo corrupt >> kit/root.tar.gz
if boot_guest; then echo "accepted corrupt kit"; exit 1; fi
[[ $(cat "disk/usr/lib/modules/$release/test.ko") == "$(module two)" ]]
# The camera module is part of the kernel package and must be present.
rm "$modules/updates/underlay/v4l2loopback.ko"
package linux-underlay kernel/linux-underlay.spec aarch64 usr/lib/modules boot
if build boot/Image; then echo "accepted missing camera module"; exit 1; fi
module camera > "$modules/updates/underlay/v4l2loopback.ko"
repack one
boot_guest
[[ $(cat "disk/usr/lib/modules/$release/test.ko") == "$(module one)" ]]
# A changed custom graphics package changes the kit version and replaces the
# files installed in the guest on the next kit install.
cp kit/version previous-graphics
echo updated > usr/lib/underlay/pointer/pointer.so
package underlay-graphics mesa/underlay-graphics.spec aarch64 usr
build boot/Image
if cmp -s previous-graphics kit/version; then
    echo "ignored a graphics package update"
    exit 1
fi
boot_guest
[[ $(cat disk/usr/lib/underlay/pointer/pointer.so) == updated ]]
# A Fedora Plasma guest made before the wizard check skips plasma-setup on
# its next kit update and removes the wizard's higher-priority autologin.
mkdir -p disk/var/lib/underlay disk/usr/libexec etc/plasmalogin.conf.d etc/sddm.conf.d
touch disk/var/lib/underlay/user-created disk/usr/libexec/plasma-setup-bootutil etc/plasmalogin.conf
echo 'User=plasma-setup' > etc/plasmalogin.conf.d/99-plasma-setup.conf
echo 'User=plasma-setup' > etc/sddm.conf.d/99-plasma-setup.conf
rm etc/underlay/kit-version
boot_guest
[[ -f etc/plasma-setup-done && ! -e etc/plasmalogin.conf.d/99-plasma-setup.conf && ! -e etc/sddm.conf.d/99-plasma-setup.conf ]]
# Fedora's Asahi Vulkan manifest is removed on installation; the other
# manifests, including Venus and Lavapipe, stay.
mkdir -p disk/usr/share/vulkan/icd.d
touch disk/usr/share/vulkan/icd.d/asahi_icd.aarch64.json \
      disk/usr/share/vulkan/icd.d/virtio_icd.aarch64.json
rm etc/underlay/kit-version
boot_guest
[[ ! -e disk/usr/share/vulkan/icd.d/asahi_icd.aarch64.json &&
   -e disk/usr/share/vulkan/icd.d/virtio_icd.aarch64.json ]]

# A legacy console Plasma installation migrates without starting the DM.
# Use the real PAM configurator, with only its filesystem paths relocated.
mkdir -p disk/usr/lib/pam.d disk/usr/lib64/security etc/systemd/system/getty@tty1.service.d
touch disk/usr/lib/systemd/system/plasmalogin.service disk/usr/lib64/security/pam_systemd_loadkey.so
cat > disk/usr/lib/pam.d/plasmalogin-autologin <<'PAM'
#%PAM-1.0
auth required pam_env.so
auth required pam_permit.so
auth include postlogin
account include system-auth
session include system-auth
-session optional pam_kwallet5.so auto_start
PAM
sed -e "s|/usr/|$tmp/disk/usr/|g" -e "s|/etc/|$tmp/etc/|g" \
    "$guest/underlay-guest/underlay-login-pam" > disk/usr/lib/underlay/underlay-login-pam
chmod +x disk/usr/lib/underlay/underlay-login-pam
echo 'demo:x:1234:1234::/home/demo:/bin/bash' > etc/passwd
echo 'dbus-run-session /usr/bin/startplasma-wayland' > etc/underlay/session
legacy=etc/systemd/system/getty@tty1.service.d/50-underlay-autologin.conf
cat > "$legacy" <<'CONF'
# Underlay's first run: demo is logged in on the first console without a
[Service]
ExecStart=
ExecStart=-/usr/bin/agetty -o '-p -f -- \\u' --noclear --autologin demo %I $TERM
CONF
cp "$legacy" legacy-backup
retry_kit() { rm -f etc/underlay/kit-version; boot_guest; }
# Non-Fedora and administrator-owned overrides keep their current path.
echo ID=debian > etc/os-release
retry_kit
cmp "$legacy" legacy-backup
echo ID=fedora > etc/os-release
sed -i '1d' "$legacy"
retry_kit
[[ -s etc/underlay/session && ! -e etc/pam.d/plasmalogin-autologin ]]
# Manual console login is not silently changed to automatic login.
rm "$legacy"
retry_kit
[[ -s etc/underlay/session && ! -e etc/plasmalogin.conf.d/90-underlay-autologin.conf ]]
cp legacy-backup "$legacy"
# A failed enable leaves the install unmarked and can retry after the PAM
# helper has removed the old getty configuration.
touch fail-plasma
if retry_kit; then echo "ignored Plasma enable failure"; exit 1; fi
[[ ! -e etc/underlay/kit-version && -s etc/underlay/session ]]
rm fail-plasma
: > units
boot_guest
grep -Fxq 'User=demo' etc/plasmalogin.conf.d/90-underlay-autologin.conf
grep -Fxq 'Session=plasma.desktop' etc/plasmalogin.conf.d/90-underlay-autologin.conf
grep -Fq 'pam_systemd_loadkey.so keyname=underlay-login-1234' etc/pam.d/plasmalogin-autologin
grep -Fq 'pam_kwallet5.so' etc/pam.d/plasmalogin-autologin
grep -Fxq 'After=underlay-login-key.service' etc/systemd/system/plasmalogin.service.d/50-underlay-login.conf
[[ ! -e $legacy && ! -s etc/underlay/session ]]
grep -Fxq -- '--root=/ enable plasmalogin.service' units
grep -Fxq -- '--root=/ set-default graphical.target' units
if grep -E '(^| )(start|stop|restart|daemon-reload)( |$)' units | grep -vFx -e 'start --no-block underlay-webcam.socket' -e 'start --no-block underlay-fonts.service'; then
    echo "changed a live session"; exit 1
fi
retry_kit
[[ ! -s etc/underlay/session ]]
echo "kit tests passed"
