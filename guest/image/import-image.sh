#!/bin/sh
# Builds a Fedora machine from Fedora's official aarch64 cloud image. The
# image is written to the VM's empty disk as it is; the system on it is then
# set up to run on Underlay, with the app's kernel booted directly and the
# guest kit (guest/kit) supplying the kernel's modules and Underlay's tools.
#
# Runs in the builder's initramfs, with the share holding:
#
#   /share/image.conf     optional; DISTRO=fedora is the only supported value
#   /share/keys/          the key the Fedora checksum file is signed with
#   /share/kit/           the guest kit, including custom Mesa and pointer files
#
# and written here for the app, once the disk is ready:
#
#   /share/machine.conf   distro=, name=, arguments= (what the kernel's
#                         command line needs to find and start this system)
#
# What changes in the cloud image: cloud-init is switched off (nothing here
# speaks to it), the stock kernel packages are removed so dnf does not keep
# generating initramfs and boot entries, the network answers DHCP where
# cloud-init would have set it up, sshd is off unless a key is given, the
# console uses a Retina-sized font, and Underlay's guest kit is installed
# along with a Fedora-built Mesa. The first account is made on first boot.
#
# Settings, besides those above: ROOT_SSH_KEY= lets that key log in as
# root, for development images.
set -eu

log() { echo "underlay-image: $*" > /dev/console; }
die() { trap - EXIT; log "FAILED: $*"; sleep 2; poweroff -f; }
trap 'rc=$?; [ "$rc" = 0 ] || die "The installer stopped unexpectedly (status $rc)."' EXIT

DISK=/dev/vda
DISTRO=fedora
ROOT_SSH_KEY=
[ -f /share/image.conf ] && . /share/image.conf

case $DISTRO in
    fedora)
        title="Fedora"
        file=Fedora-Cloud-Base-Generic-45-1.4.aarch64.qcow2
        url=https://download.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/aarch64/images/$file
        sums=https://download.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/aarch64/images/Fedora-Cloud-45-1.4-aarch64-CHECKSUM ;;
    *) die "This version of Underlay installs Fedora only, not $DISTRO." ;;
esac

# An armoured key as the keyring gpgv reads.
keyring() { sed -e '1,/^$/d' -e '/^=/,$d' -e '/^-----/d' "/share/keys/$1.asc" | base64 -d > "$2"; }

for i in /sys/class/net/*; do
    n=${i##*/}; [ "$n" = lo ] && continue
    ip link set "$n" up
    udhcpc -q -n -t 10 -i "$n" -s /usr/share/udhcpc/default.script >/dev/null && break
done

# Into memory: the disk is what the image is written to.
mkdir -p /dl
mount -t tmpfs -o size=3g tmpfs /dl
image=/dl/$file
log "downloading $url"
size() { grep -i '^content-length:' | tail -1 | grep -o '[0-9]*'; }
# Only for the progress: a mirror that will not say leaves it unknown.
total=$(curl -fsSLI --retry 3 "$url" 2>/dev/null | size) || total=
( while sleep 1; do
      [ -f "$image" ] || continue
      log "downloaded $(( $(stat -c %s "$image") >> 20 )) of $(( ${total:-0} >> 20 )) MiB"
  done ) &
watch=$!
curl -fsSL --retry 3 -o "$image" "$url" || { kill $watch; die "Could not download $title. Check that the Mac is online, then try again."; }
kill $watch 2>/dev/null || true

log "verifying"
curl -fsSL --retry 3 -o /dl/sums "$sums" || die "Could not download the checksums for $title. Try again."
keyring fedora /dl/key.gpg
gpgv --keyring /dl/key.gpg /dl/sums 2>/dev/null || die "The checksums for $title have a bad signature, so the download was not used."
# Only what the signature covers.
sed -n '/^-----BEGIN PGP SIGNED MESSAGE-----/,/^-----BEGIN PGP SIGNATURE-----/p' /dl/sums > /dl/sums.signed
mv /dl/sums.signed /dl/sums
have=$(sha256sum "$image" | cut -d' ' -f1)
# "HASH  FILE", "HASH *FILE" or "SHA256 (FILE) = HASH".
grep -F "$file" /dl/sums | grep -qF "$have" || die "The $title download is damaged. Try again."

log "writing the disk"
need=$(qemu-img info "$image" | sed -n 's/^virtual size:.*(\([0-9]*\) bytes)/\1/p')
have=$(( $(cat /sys/class/block/${DISK#/dev/}/size) * 512 ))
[ "${need:-0}" -le "$have" ] || die "This image needs a disk of at least $(( need >> 30 )) GB."
qemu-img convert -n --target-is-zero -O raw "$image" "$DISK" || die "Could not write the image to the disk."
umount /dl
# A partition table's second copy belongs at the end of this disk, not of
# the image; then the kernel reads the table again.
sfdisk --relocate gpt-bak-std "$DISK" >/dev/null 2>&1 || true
blockdev --rereadpt "$DISK" 2>/dev/null || true
sleep 1

log "system"
# The root file system: the one with an os-release, on a partition or on
# the whole disk, in a btrfs subvolume or not.
mkdir -p /mnt
root= sub=
for dev in $(ls ${DISK}?* 2>/dev/null) "$DISK"; do
    case $(blkid -s TYPE -o value "$dev" 2>/dev/null) in ext4 | btrfs | xfs) ;; *) continue ;; esac
    mount -o ro "$dev" /mnt 2>/dev/null || continue
    for s in "" root @ @rootfs; do
        if [ -e "/mnt/$s/usr/lib/os-release" ] || [ -e "/mnt/$s/etc/os-release" ]; then
            root=$dev sub=$s
            break
        fi
    done
    umount /mnt
    [ -n "$root" ] && break
done
[ -n "$root" ] || die "No Linux system was found in the image."
if [ -n "$sub" ]; then mount -o "subvol=$sub" "$root" /mnt; else mount "$root" /mnt; fi

if [ "$root" = "$DISK" ]; then
    arguments="root=$DISK"
else
    arguments="root=PARTUUID=$(blkid -s PARTUUID -o value "$root")"
fi
# Named, so the kernel does not try the root as every file system it
# knows and say of each why it was not that one.
arguments="$arguments rootfstype=$(blkid -s TYPE -o value "$root")"
[ -n "$sub" ] && arguments="$arguments rootflags=subvol=$sub"

for d in proc sys dev run; do mount --rbind /$d /mnt/$d; done
mkdir -p /mnt/run/underlay-kit
mount --bind /share/kit /mnt/run/underlay-kit
chr() { chroot /mnt /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/root LANG=C.UTF-8 "$@"; }
# What the system mounts beside its root (Fedora keeps /var and /home in
# subvolumes of their own).
chr mount -a -t btrfs,ext4,xfs,vfat 2>/dev/null || true

id=$(. /mnt/etc/os-release && echo "${ID:-linux}")
# The name without the edition an image is of ("Cloud Edition"): the
# desktop set up at the first start makes it another.
name=$(. /mnt/etc/os-release && echo "${NAME:-Linux}${VERSION_ID:+ $VERSION_ID}")
[ -x /mnt/usr/bin/systemctl ] || [ -x /mnt/bin/systemctl ] || die "$name does not use systemd, which Underlay needs."
[ "$id" = fedora ] || die "Expected Fedora, found $name."

# cloud-init's own switch: nothing here answers its questions, and it
# would wait for an answer.
[ -d /mnt/etc/cloud ] && touch /mnt/etc/cloud/cloud-init.disabled

# The distribution's own kernel is never started here, and keeping it
# means an initramfs made again at every update of it.
kernels=$(chr rpm -qa 'kernel' 'kernel-core' 'kernel-modules' 'kernel-modules-core' 'kernel-modules-extra')
[ -n "$kernels" ] && { chr rpm -e --nodeps $kernels >/dev/null 2>&1 || true; }

# Package installation needs the builder's resolver: the cloud image's
# systemd-resolved is not running inside this chroot.
resolv=$(readlink /mnt/etc/resolv.conf || true)
rm -f /mnt/etc/resolv.conf
cp /etc/resolv.conf /mnt/etc/resolv.conf

log "installing Fedora packages"
# Install the Fedora Mesa packages first so their dependencies exist and
# dnf knows the package names. The kit then overlays the fork's custom Mesa
# build over them. Excluding mesa-* afterwards keeps a later dnf operation
# (including the first desktop setup) from replacing those files.
chr dnf -y install --setopt=install_weak_deps=False \
        mesa-libEGL mesa-libGL mesa-libgbm mesa-dri-drivers mesa-vulkan-drivers libinput ||
    die "Could not install Fedora's graphics and input packages."
chr dnf clean all >/dev/null 2>&1 || true
if ! grep -qs '^exclude=.*mesa-\*' /mnt/etc/dnf/dnf.conf; then
    echo 'exclude=mesa-*' >> /mnt/etc/dnf/dnf.conf
fi

# An address by DHCP, where the image leaves the network to cloud-init
# and has systemd-networkd for it. NetworkManager asks by itself.
if [ ! -e /mnt/usr/sbin/NetworkManager ] && [ ! -e /mnt/usr/bin/NetworkManager ] &&
   [ -e /mnt/usr/lib/systemd/systemd-networkd ]; then
    mkdir -p /mnt/etc/systemd/network
    cat > /mnt/etc/systemd/network/80-underlay.network <<CONF
# From Underlay's image builder: this machine's network answers DHCP.
# A desktop set up by the app replaces this with NetworkManager.
[Match]
Type=ether

[Network]
DHCP=yes
CONF
    chr systemctl enable systemd-networkd.service >/dev/null 2>&1 || true
fi

# The kernel draws the console in a font fit for the panel; a smaller one
# set here would replace it.
[ -f /mnt/etc/vconsole.conf ] && sed -i 's/^FONT=/#FONT=/' /mnt/etc/vconsole.conf
if [ -f /mnt/etc/default/console-setup ]; then
    sed -i -e 's/^FONTFACE=.*/FONTFACE="Terminus"/' -e 's/^FONTSIZE=.*/FONTSIZE="16x32"/' /mnt/etc/default/console-setup
fi

if [ -n "$ROOT_SSH_KEY" ]; then
    mkdir -p /mnt/root/.ssh
    echo "$ROOT_SSH_KEY" > /mnt/root/.ssh/authorized_keys
    chmod 700 /mnt/root/.ssh
    chr ssh-keygen -A >/dev/null 2>&1 || true
    chr systemctl enable sshd.service >/dev/null 2>&1 || chr systemctl enable ssh.service >/dev/null 2>&1 || true
else
    chr systemctl disable sshd.service ssh.service ssh.socket >/dev/null 2>&1 || true
fi

log "installing Underlay's side"
chr sh /run/underlay-kit/install /run/underlay-kit || die "Could not install Underlay's tools in the system."

# The first console is the kernel's own, with a plain login prompt: the
# first start shows its progress there, and logs the account in there
# where the desktop has no login screen. A system that draws that console
# itself (kmscon, on Fedora) would cover both.
if [ -L /mnt/etc/systemd/system/getty.target.wants/kmsconvt@tty1.service ]; then
    chr systemctl --root=/ disable kmsconvt@tty1.service >/dev/null 2>&1
    rm -f /mnt/etc/systemd/system/autovt@.service
    chr systemctl --root=/ enable getty@tty1.service >/dev/null 2>&1
fi

# Which security module the system is built around, for the kernel to
# start: ours has both and starts neither unasked.
lsm=
if grep -qs '^SELINUX=\(enforcing\|permissive\)' /mnt/etc/selinux/config; then
    lsm=selinux
    # Everything written here is unlabelled: SELinux was not running.
    type=$(sed -n 's/^SELINUXTYPE=//p' /mnt/etc/selinux/config)
    contexts=/etc/selinux/${type:-targeted}/contexts/files/file_contexts
    if [ -f "/mnt$contexts" ] && [ -x /mnt/usr/sbin/setfiles ]; then
        log "labelling for SELinux"
        chr setfiles -F -e /proc -e /sys -e /dev -e /run "$contexts" / /var /home >/dev/null 2>&1 || true
    fi
elif [ -d /mnt/etc/apparmor.d ] && { [ -x /mnt/usr/sbin/apparmor_parser ] || [ -x /mnt/sbin/apparmor_parser ]; }; then
    lsm=apparmor
fi
[ -n "$lsm" ] && arguments="$arguments lsm=landlock,yama,$lsm"

# Put back the cloud image's resolver after the package-manager chroot.
rm -f /mnt/etc/resolv.conf
if [ -n "$resolv" ]; then
    ln -s "$resolv" /mnt/etc/resolv.conf
fi

# Every machine copied from this one gets an identity of its own.
[ -f /mnt/etc/machine-id ] && : > /mnt/etc/machine-id

cat > /share/machine.conf <<CONF
distro=$id
name=$name
arguments=$arguments
CONF

umount /mnt/run/underlay-kit
rmdir /mnt/run/underlay-kit
fstrim /mnt >/dev/null 2>&1 || true
umount -R /mnt || { log "unmounting lazily"; umount -R -l /mnt; }
sync
log "done"
