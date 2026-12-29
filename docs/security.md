# Security

This document describes the trust boundary between the guest and the
host: what the guest can cause the host to do, and what the host gives
the guest.

## Threat model

The guest belongs to the user, but it is the less trusted side. It runs
whatever the user installs from Fedora's repositories, Flatpak, Snap and
the web. The host
must therefore remain safe if the guest is fully compromised, including
its root account and its kernel.

Three properties follow from this:

- The host never executes a command supplied by the guest.
- Every request the host accepts from the guest is listed in this
  document and has explicit limits.
- Any message from the guest that is not listed is ignored.

The Mac's own lock screen is the security boundary for physical access.
The full-screen window is not: the escape chord leaves it, and anyone at
an unlocked Mac can use macOS.

## Requests the host accepts from the guest

Requests arrive either on one of the agent's vsock ports or, from a
session helper through the agent, as bridge messages on the control
socket. None of them is authenticated, because the host cannot
distinguish a compromised guest from a legitimate one. Each is bounded
instead.

| Request | Who in the guest can send it | Limits on the host | Setting |
|---|---|---|---|
| Protocol version | The agent | Can only lower the version the host speaks. One per connection. | None |
| The clock | Any process | Returns the Mac's current time on the dedicated clock vsock port. | None |
| Setup and mount replies | Root | Match the current request and interpret only known setup states or share tags. | None |
| USB transfers | Guest kernel | The helper takes exclusive control of the selected device. See [USB handoff](peripherals.md). | Manual per device |
| Clipboard contents | Any process that can set the Wayland selection | One copy is kept, up to 32 MiB. It reaches the pasteboard only when the user leaves the app. | `clipboard` |
| Listening ports | Root | Forwarded on the Mac's `127.0.0.1` only, for ports 1024 and above, to the guest's own address. At most 128 ports. | `forwardPorts` |
| Open a URL or reveal a path | Any process | `http` and `https` only. A path is revealed in the Finder and never opened, and only if it resolves inside a shared folder. One request per 300 ms. | `openOnMac` |
| Open a Mac application | Any process | Only applications on the user's allow list, by bundle identifier. A URL is passed only in a scheme that the application declares, and never `file`, `http` or `https`. | `openOnMac` |
| Show a notification | Any process on a session bus | Text only, truncated. Five in ten seconds. Shown only while Linux is not in front. Clicking it only brings Linux forward. | `noticesOnMac` |
| Focus a Mac banner's app | Anyone in the guest holding its click reference | Once per reference, only while Linux has focus, and only the original running process. The guest cannot supply an app name, URL or command. | `noticesInLinux`, on by default |
| Control the Mac's media player | Any process on a session bus | Six fixed commands (play, pause, play/pause, stop, next, previous), sent only to Spotify or Music, and only to the one that last reported playing | `mediaInLinux`, off by default |
| Set the Mac's volume | Any process on a session bus that can change the guest's sound volume | A level from 0 to 100 percent and mute, applied to the Mac's default output, and only while Linux is in front. The Mac's volume can be raised to full. | None |
| Request Touch ID | Any process | See [Touch ID](#touch-id). One prompt at a time, only while Linux is in front. | `touchID`, off by default |
| Request the disk key | Early-boot initramfs through underlayd's key port | See [Disk encryption](#disk-encryption) | None |
| Scan for phone passkeys | Any process that may start Bluetooth discovery through BlueZ | The agent sends only `scan on` or `scan off`. The Mac scans while asked and stops three seconds after `off` or when the machine stops. macOS asks for Bluetooth access at the first scan. See [What the host gives the guest](#what-the-host-gives-the-guest). | None |
| A camera frame | The agent, which asks while a process in the guest streams from the camera's device | Answered only while camera sharing is on for the running machine and macOS has granted Underlay the camera, and only on a connection the app opened to its own `underlayd`. The picture goes into the frame file and nowhere else. The camera stops two seconds after the last request. | The machine's `camera`, off by default |
| The camera's state | The agent | `listening` only makes the app connect to the agent's camera port. `unavailable` carries a reason, which the app cuts to its first 120 Unicode scalars. The Sharing tab shows it as text while camera sharing is on. | The machine's `camera`, off by default |

### Notes

**Port forwarding.** A forwarded port gives programs on this Mac access
to a service that the guest chose to listen with. gvproxy listens on
`127.0.0.1` only and never on the Mac's other addresses, so the service
is not exposed to the network.

**Revealing files.** Revealing a file in the Finder executes nothing.
Opening it could run whatever the guest wrote into a share, so the host
does not open files.

**Clipboard.** The guest cannot write to the pasteboard while the user is
working in macOS. It can only determine what the user finds there after
leaving Linux. In the other direction, the Mac's clipboard is sent to the
guest only when the user switches to it.

**Media metadata.** The title, artist and album of what is playing on the
Mac are sent to the guest only when `mediaInLinux` is enabled.

**Camera.** While camera sharing is on, a compromised
guest can ask for frames at any time, which turns the camera and its
light on. With sharing off, or without the camera permission from macOS,
no request starts the camera. The app answers requests only on a
connection it made itself, to a socket whose peer it has checked to be
its own `underlayd`, so no other process on the Mac can start the camera
by taking that socket's place.

## Requests the guest accepts from the host

With Accessibility access, Underlay shares visible Mac banner text and app
icons with the focused Linux desktop by default. To turn this off, run
`defaults write me.mahardi.underlay noticesInLinux -bool NO`. Messages and codes
can remain in Plasma's notification history. A compromised guest can
return a click reference without a real click. Underlay keeps at most
128 references and clears them on agent reconnect or when sharing stops.

The host sends the guest power-off requests, the clock, the notch
geometry, the battery state, the Mac's time zone, the first account,
sleep notifications, and, only after an authorized encrypted-disk boot,
an optional saved Linux login password for the display manager's
autologin PAM stack.

The `underlay` command on the Mac runs commands in the guest as any of
its accounts. It reaches the agent through a socket in the app's
directory under the user's temporary directory, which has mode 0700, so
only the Mac's user can run it. The agent accepts commands from the
host's vsock address only.

## What the host gives the guest

**Guest kit.** The kernel modules, agent, configuration and custom
Fedora Mesa/pointer overlay are provided as a read-only virtio-fs share
(`underlay-kit`) from the app bundle. The guest's `kit-sync` verifies the
kit manifest before installing anything, because the guest already trusts
its host and the bundle is signed as a whole. The guest cannot write to
the share.

**The system itself.** The app downloads Fedora 45's official aarch64
cloud image and its checksum file from Fedora's mirrors, falling back
across them when one fails. It checks the checksum file's signature
against Fedora's release key in `guest/image/keys/fedora.asc`, then
checks the image against the signed checksum, so a mirror over HTTP
cannot supply an unverified image. The guest's own kernel packages are
removed and the app's kernel is booted directly, so no guest-controlled
initramfs runs.

**Mac fonts.** The app shares `/System/Library/Fonts`, `/Library/Fonts`
and the user's `~/Library/Fonts` read-only with every guest
(`underlay-fonts-*`), so Linux can use the Mac's fonts and convert its
own copy of `Apple Color Emoji.ttc`. The guest can read these font folders
but cannot write to them. The converted emoji font is written only to the
guest's own disk.

**Shared folders.** Apart from the built-in read-only Mac fonts, only the
folders selected by the user are shared. None of the writable file shares
are on by default. Root in the guest can do in a writable share whatever
the Mac's user can do there, and no more, because `underlayd` runs as
that user. macOS still asks for consent before the first access to
Desktop, Documents or Downloads. Read-only shares are enforced by
`underlayd` and not by the guest.

**The first account.** The password entered in the first-run window
crosses to the guest for account creation. It is held in memory by the
app and by `underlayd`, which drops it after sending and never logs it.
The agent writes it to a root-only file on a tmpfs for the first-boot
service, which reads it, deletes it and passes it to `chpasswd`. Only the
hash reaches the disk. The guest creates the account only if it has none.
If the user explicitly opts in while creating a new encrypted Plasma
machine with automatic login, the same account password can also be saved
for later boots; see
[Saved Linux login password](#saved-linux-login-password).

### Saved Linux login password

For a new encrypted Plasma machine with automatic login, the first-run
window can opt in to saving the Linux account password in this Mac's
login keychain so the desktop
keyring or wallet can unlock without a second password prompt. The item
is nonsynchronizing and keyed by the machine's explicit credential
identity; the password never enters `machine.json`, defaults, argv, the
environment or logs. The app reads it only for an eligible boot after
Touch ID unlocked the disk, or on the first boot of the machine
onboarding just created, and only once the initramfs reports the disk
opened. It crosses in the dedicated `Login` control frame and agent
message, held only in memory by `underlayd` for that boot, and the answer
is a one-byte `LoginResult`. The guest agent checks the account and its
current password hash before installing it as a root `user` key with a
bounded kernel timeout; the Plasma Login Manager autologin PAM stack
loads it through `pam_systemd_loadkey.so` for the wallet modules
before the account session starts. A missing or rejected key skips the
wallet hooks, leaving the wallet locked instead of falling back to a
blank password.

A password the guest reports as a mismatch or missing account is deleted
from the keychain rather than used to create a wallet. The settings
window shows whether a password is saved and can forget it; disabling
Touch ID or forgetting the disk key also deletes it. Nothing is released
for an unencrypted machine, a passphrase-unlocked disk, a cancelled or
unavailable Touch ID, manual login, an older agent, or an existing
machine that did not opt in.
Releasing the password to the guest means a compromised guest root can
read it, so the opt-in warns the user to use a Linux-only password. As
with the saved disk key, the item relies on the Mac login keychain and
the app's authorization path rather than a separate biometric access
control on the keychain item itself.

**Phone passkey advertisements.** While the guest's Bluetooth
controller scans, the app forwards the service data of nearby
advertisements for FIDO hybrid's UUIDs (`FFF9` and Google's `FDE2`), up to
20 bytes each, repeated at most once a second per phone. It forwards
nothing else the Mac hears: no names, other services or connections. The
data is the encrypted advertisement any nearby Bluetooth receiver can
hear, and means something only to the browser that showed the QR code.
Each advertiser is given an address made from the identifier macOS
assigns it, so the guest can tell advertisers apart during a scan but
does not learn their Bluetooth addresses. The guest's controller cannot
advertise, connect or pair.

**The camera.** Camera sharing is off by default and is switched on for
the guest. While it is on, the guest receives the camera's picture
only while a program in the guest streams from the camera's device, and
any program there that may open the device can read it, as with a camera
on any Linux system. The picture travels in one file in the app's
directory, which the guest maps through a read-only share. `underlayd`
enforces that the guest cannot write to it. The file holds zeros except
during a stream.

A program of the Mac's user can read that file, and so sees the picture
during a stream without holding the camera permission itself. This gives
it nothing it lacks: through the `underlay` command's socket in the same
directory it can already run a program in the guest that reads the
shared camera.

## Touch ID

Touch ID is disabled unless switched on in the settings.

When enabled, PAM's `sudo` and `polkit-1` services and the screen lockers'
ask the agent, which
asks the app, which performs a LocalAuthentication check restricted to
biometrics. The prompt on the Mac names the service and the account, and
appears only while Linux is in front.

- A successful check stands in for the Linux password in those services:
  `sudo`, polkit, and Plasma's screen lockers.
- Any other outcome leaves PAM asking for the password. The password is
  never removed from the PAM stack.
- A guest process that requests a check on its own gains only the prompt.
  The result is returned to the requesting process and is useful only to
  PAM.
- A screen locker is answered only for a user who is logged in, and the
  fingerprint is requested only once a key or a click arrives in Linux
  while it is in front.

## Disk encryption

A fresh encrypted machine gets two LUKS2 slots. A 64-byte random key is
saved in the Mac's login keychain only if the user chooses Touch ID; the
recovery passphrase is never stored on the Mac. The first boot uses the
fresh key once. Later starts require either a successful
LocalAuthentication biometric check in the app before the saved key is
read, or the disk passphrase. Cancelling a prompt ends that boot; five
attempts are allowed per boot, including a rejected saved key.

Only an encrypted boot or the isolated installer gets a disk-key port.
The Mac's `underlayd` listener checks that the Unix peer is its own VMM
process before serving a request. The app checks the control socket
peer against the process it launched and answers only for the current
volume, process and attempt. The guest agent cannot forward an unlock
request over its desktop bridge; disk bridge messages are excluded from
tracing. The key and passphrase are sent over an anonymous pipe or
memfd, never argv or logs. Forgetting the saved key leaves the passphrase
slot usable.

The unlock-only initramfs trusts the app for the expected LUKS UUID,
checks the actual volume against it, and powers off rather than falling
through to a plain root if the key request fails or is cancelled.
Encryption protects guest files at rest while the host remains trusted.
VM settings, logs, shared Mac folders and the clean Fedora base remain
outside the encrypted volume, and copies of a disk share its keys.

## Screen locking

A screen locker in the guest locks the guest's session and nothing on the
Mac. It asks for the Linux password.

Programs in the guest continue to run, and keep their network access,
while the Mac is locked.
