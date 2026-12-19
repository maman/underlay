#!/bin/bash
# Exercise Fedora's GDM and Plasma Login Manager autologin PAM overrides
# with isolated paths and no root.
set -euo pipefail
guest=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"

mkdir -p usr/lib/pam.d usr/lib64/security usr/lib/security lib64/security lib/security \
         etc/pam.d etc/systemd/system/getty@tty1.service.d bin
touch usr/lib64/security/pam_systemd_loadkey.so

# Fedora 45's vendor files, with the same auth blocks the script edits.
cat > usr/lib/pam.d/gdm-autologin <<'PAM'
#%PAM-1.0
auth       [success=ok default=2] pam_gdm.so
-auth      optional    pam_gnome_keyring.so
-auth      optional    pam_oo7.so
auth       sufficient  pam_permit.so
account    required    pam_nologin.so
password   include     system-auth
session    include     system-auth
PAM
cat > usr/lib/pam.d/plasmalogin-autologin <<'PAM'
 #%PAM-1.0
auth       required    pam_env.so
auth       required    pam_permit.so
auth       include     postlogin

account    required    pam_nologin.so
account    include     system-auth

password   include     system-auth

session    required    pam_selinux.so close
session    include     system-auth
-session   optional    pam_gnome_keyring.so auto_start
-session   optional    pam_kwallet5.so auto_start
-session   optional    pam_oo7.so auto_start
session    include     postlogin
PAM

cat > bin/systemctl <<'MOCK'
#!/bin/sh
echo "$*" >> "$SYSTEMCTL_LOG"
MOCK
chmod +x bin/systemctl
export PATH="$PWD/bin:$PATH" SYSTEMCTL_LOG="$PWD/systemctl.log"

sed \
    -e 's|/usr/lib64/security|@MOD64@|g' \
    -e 's|/usr/lib/security|@MOD@|g' \
    -e 's|/lib64/security|@LIB64@|g' \
    -e 's|/lib/security|@LIB@|g' \
    -e 's|/usr/lib/pam.d|@USRPAM@|g' \
    -e 's|/etc/pam.d|@ETCPAM@|g' \
    -e 's|/etc/systemd/system|@ETCSYS@|g' \
    -e 's|/etc/plasma-setup-done|@SETUPDONE@|g' \
    -e 's|/etc/plasmalogin.conf.d|@PLMCONF@|g' \
    -e 's|/etc/sddm.conf.d|@SDDMCONF@|g' \
    "$guest/underlay-guest/underlay-login-pam" |
sed \
    -e "s|@MOD64@|$tmp/usr/lib64/security|g" \
    -e "s|@MOD@|$tmp/usr/lib/security|g" \
    -e "s|@LIB64@|$tmp/lib64/security|g" \
    -e "s|@LIB@|$tmp/lib/security|g" \
    -e "s|@USRPAM@|$tmp/usr/lib/pam.d|g" \
    -e "s|@ETCPAM@|$tmp/etc/pam.d|g" \
    -e "s|@ETCSYS@|$tmp/etc/systemd/system|g" \
    -e "s|@SETUPDONE@|$tmp/etc/plasma-setup-done|g" \
    -e "s|@PLMCONF@|$tmp/etc/plasmalogin.conf.d|g" \
    -e "s|@SDDMCONF@|$tmp/etc/sddm.conf.d|g" \
    > login-pam
chmod +x login-pam

check_dropin() {
    diff -u <(cat <<'CONF'
[Unit]
Wants=underlay-login-key.service
After=underlay-login-key.service

[Service]
KeyringMode=shared
CONF
) "$1"
}

./login-pam demo 1000 gnome 1
grep -Fxq 'auth       [success=ok default=2] pam_systemd_loadkey.so keyname=underlay-login-1000' etc/pam.d/gdm-autologin
if grep -q pam_gdm.so etc/pam.d/gdm-autologin; then echo "pam_gdm.so survived"; exit 1; fi
[[ $(grep -n 'pam_systemd_loadkey.so' etc/pam.d/gdm-autologin | cut -d: -f1) == 2 ]]
[[ $(grep -n -- '-auth      optional    pam_gnome_keyring.so' etc/pam.d/gdm-autologin | cut -d: -f1) == 3 ]]
[[ $(grep -n -- '-auth      optional    pam_oo7.so' etc/pam.d/gdm-autologin | cut -d: -f1) == 4 ]]
check_dropin etc/systemd/system/gdm.service.d/50-underlay-login.conf
grep -Fxq 'daemon-reload' systemctl.log
[[ ! -e etc/plasma-setup-done ]]

echo '--autologin demo ' > etc/systemd/system/getty@tty1.service.d/50-underlay-autologin.conf
mkdir -p etc/plasmalogin.conf.d etc/sddm.conf.d
echo wizard > etc/plasmalogin.conf.d/99-plasma-setup.conf
echo wizard > etc/sddm.conf.d/99-plasma-setup.conf
./login-pam demo 1000 plasma 1
[[ -f etc/plasma-setup-done ]]
[[ ! -e etc/plasmalogin.conf.d/99-plasma-setup.conf && ! -e etc/sddm.conf.d/99-plasma-setup.conf ]]
awk '
    /^[[:space:]]*auth[[:space:]]+include[[:space:]]+postlogin([[:space:]]|$)/ { inc = NR }
    /pam_systemd_loadkey\.so/ { load = NR; if ($0 !~ /default=3/ || $0 !~ /keyname=underlay-login-1000/) bad = 1 }
    /pam_gnome_keyring\.so/ { gnome = NR }
    /pam_kwallet5\.so/ { kwallet = NR }
    /pam_oo7\.so/ { oo7 = NR }
    END { exit !(inc && load == inc + 1 && load < gnome && gnome < kwallet && kwallet < oo7 && !bad) }
' etc/pam.d/plasmalogin-autologin
check_dropin etc/systemd/system/plasmalogin.service.d/50-underlay-login.conf
[[ ! -e etc/systemd/system/getty@tty1.service.d/50-underlay-autologin.conf ]]

./login-pam demo 1000 plasma 0
rm -f etc/plasma-setup-done
echo wizard > etc/plasmalogin.conf.d/99-plasma-setup.conf
./login-pam demo 1000 plasma 0
[[ -f etc/plasma-setup-done && ! -e etc/plasmalogin.conf.d/99-plasma-setup.conf ]]
[[ ! -e etc/pam.d/plasmalogin-autologin && ! -e etc/systemd/system/plasmalogin.service.d/50-underlay-login.conf ]]

# Manual mode rewrites only our override, never someone else's PAM file.
./login-pam demo 1000 gnome 1
./login-pam demo 1000 gnome 0
[[ ! -e etc/pam.d/gdm-autologin && ! -e etc/systemd/system/gdm.service.d/50-underlay-login.conf ]]
echo custom > etc/pam.d/gdm-autologin
./login-pam demo 1000 gnome 0
[[ $(cat etc/pam.d/gdm-autologin) == custom ]]

# Missing pam_systemd_loadkey leaves the wallet locked and changes nothing.
rm usr/lib64/security/pam_systemd_loadkey.so
./login-pam demo 1000 plasma 1
[[ ! -e etc/pam.d/plasmalogin-autologin && ! -e etc/systemd/system/plasmalogin.service.d/50-underlay-login.conf ]]

if ./login-pam demo nope gnome 1; then echo "invalid arguments were accepted"; exit 1; fi
echo "login PAM tests passed"
