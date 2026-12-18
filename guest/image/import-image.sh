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
        sumsfile=Fedora-Cloud-45-1.4-aarch64-CHECKSUM ;;
    *) die "This version of Underlay installs Fedora only, not $DISTRO." ;;
esac

# An armoured key as the keyring gpgv reads.
keyring() { sed -e '1,/^$/d' -e '/^=/,$d' -e '/^-----/d' "/share/keys/$1.asc" | base64 -d > "$2"; }

# Fedora's redirector chooses one mirror per request; sample the nearest
# official mirrors and fall back across them when one fails, stalls or
# serves a damaged image.
fedora=https://dl.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/aarch64/images
fedora_redirect=https://download.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/aarch64/images
fedora_mirrorlist='https://mirrors.fedoraproject.org/mirrorlist?repo=fedora-45&arch=aarch64'

# Only a complete 256 KiB range counts, as a mirror that ignores Range or
# is too slow is not worth waiting for.
probe_fedora() {
    reply=$(curl -fsSL --range 0-262143 --max-filesize 262144 --max-time 4 \
        -o /dev/null -w '%{http_code} %{size_download}' "$1/$file" 2>/dev/null) || return 0
    [ "$reply" = "206 262144" ] && echo "$1"
    return 0
}

fedora_mirrors() {
    if [ -s /dl/mirrors ]; then
        n=0
        while IFS= read -r base; do
            case $base in
                */Everything/aarch64/os/)
                    base=${base%/Everything/aarch64/os/}/Cloud/aarch64/images
                    case $base in "$fedora"|"$fedora_redirect") continue ;; esac
                    probe_fedora "$base" &
                    n=$((n + 1))
                    [ "$n" -lt 8 ] || break ;;
            esac
        done < /dl/mirrors
        wait
    fi
    printf '%s\n%s\n' "$fedora" "$fedora_redirect"
}

download_fedora() {
    url=$fedora/$file
    # The mirror list is only a hint; the direct hosts are always tried.
    curl -fsSL --connect-timeout 4 --max-time 8 \
        -o /dl/mirrors "$fedora_mirrorlist" 2>/dev/null || :
    candidates=$(fedora_mirrors)
    log "downloading $url"

    keyring fedora /dl/key.gpg
    got=0 signed=0
    for base in $candidates; do
        rm -f /dl/sums
        if curl -fsSL --connect-timeout 8 --max-time 30 --speed-limit 1024 --speed-time 15 \
            -o /dl/sums "$base/$sumsfile" 2>/dev/null; then
            got=1
            if gpgv --keyring /dl/key.gpg /dl/sums 2>/dev/null; then
                signed=1
                break
            fi
            log "The $title checksums from $base have a bad signature, trying another mirror."
        fi
    done
    [ "$got" = 1 ] || die "Could not download the checksums for $title. Try again."
    [ "$signed" = 1 ] ||
        die "The checksums for $title have a bad signature, so the download was not used."
    # Only what the signature covers.
    sed -n '/^-----BEGIN PGP SIGNED MESSAGE-----/,/^-----BEGIN PGP SIGNATURE-----/p' /dl/sums > /dl/sums.signed
    mv /dl/sums.signed /dl/sums
    want=$(grep -F "$file" /dl/sums | grep -o '[0-9a-f]\{64\}' | head -1) || want=

    image=/dl/$file
    ( while sleep 1; do
          [ -f "$image" ] && [ -f "$image.hdr" ] || continue
          bytes=$(stat -c %s "$image" 2>/dev/null) || continue
          total=$(grep -i '^content-length:' "$image.hdr" 2>/dev/null | tail -1 | grep -o '[0-9]*') || total=
          log "downloaded $(( bytes >> 20 )) of $(( ${total:-0} >> 20 )) MiB"
      done ) &
    watch=$!

    downloaded=0 corrupt=0
    for base in $candidates; do
        rm -f "$image" "$image.hdr"
        log "downloading $base/$file"
        if curl -fsSL --connect-timeout 8 --max-time 3600 --speed-limit 65536 --speed-time 30 \
            -D "$image.hdr" -o "$image" "$base/$file" 2>/dev/null; then
            rm -f "$image.hdr"
            log "verifying"
            have=$(sha256sum "$image" | cut -d' ' -f1)
            # "HASH  FILE", "HASH *FILE" or "SHA256 (FILE) = HASH".
            if [ -n "$want" ] && [ "$have" = "$want" ]; then
                downloaded=1
                break
            fi
            corrupt=1
            log "The $title download from $base is damaged, trying another mirror."
        else
            log "The $title download from $base failed or stalled, trying another mirror."
        fi
    done
    kill "$watch" 2>/dev/null || true
    wait "$watch" 2>/dev/null || true
    rm -f "$image.hdr"
    if [ "$downloaded" != 1 ]; then
        [ "$corrupt" = 0 ] || die "The $title download is damaged. Try again."
        die "Could not download $title. Check that the Mac is online, then try again."
    fi
}

# The builder VM has no wall clock, so HTTPS certificates look not yet
# valid. The host has just copied the share for this run; use its time.
set_clock() {
    clock_src= clock_now=
    for clock_src in /share/image.conf /share/kit/version /share; do
        [ -e "$clock_src" ] || continue
        clock_now=$(stat -c %Y "$clock_src" 2>/dev/null) || continue
        case $clock_now in ''|*[!0-9]*) clock_now= ;; esac
        [ -n "$clock_now" ] && [ "$clock_now" -gt 0 ] && break
        clock_now=
    done
    [ -n "$clock_now" ] || return 0
    /usr/bin/busybox date -u -s "@$clock_now" >/dev/null 2>&1 || true
    log "builder clock set from $clock_src"
}

# The builder initramfs can reach this hook before udev has replayed the
# devices it booted with, leaving only loopback; load the NIC driver
# directly, as encrypt.sh does for its modules.
bring_up_network() {
    modprobe virtio_net
    for i in /sys/class/net/*; do
        n=${i##*/}; [ "$n" = lo ] && continue
        ip link set "$n" up
        udhcpc -q -n -t 10 -i "$n" -s /usr/share/udhcpc/default.script >/dev/null && break
    done
}

set_clock
bring_up_network

# Into memory: the disk is what the image is written to.
mkdir -p /dl
mount -t tmpfs -o size=3g tmpfs /dl
download_fedora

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
