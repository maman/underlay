//! `underlay-agent`: runs in the guest, as root, and does what the host asks
//! that no device can carry (see `underlay_proto::agent`): power off,
//! whatever holds the power key, set the clock at boot and after the Mac
//! slept, and
//! keep the guest's battery the Mac's (see `power`), and share the clipboard
//! of every Wayland session with the Mac's (see `sessions`), and follow the
//! Mac's time zone and scrolling direction (see `prefs`), and tell the host
//! which ports are listened on (see `ports`), and run the commands the
//! Mac's `underlay` asks for (see `exec`), and share the Mac's camera with
//! Linux (see `camera`), and keep the sound volume the Mac's (see
//! `volume`, run by `desk`). What a desktop may want from the host (the notch)
//! it publishes on the system bus as `org.underlay.Host`.
//!
//! It connects to the host over vsock, and connects again whenever the
//! connection ends or cannot be made.

#[cfg(target_os = "linux")]
mod account;
#[cfg(target_os = "linux")]
mod bluetooth;
#[cfg(target_os = "linux")]
mod bus;
#[cfg(target_os = "linux")]
mod camera;
#[cfg(target_os = "linux")]
mod clipboard;
#[cfg(target_os = "linux")]
mod create;
#[cfg(target_os = "linux")]
mod desk;
#[cfg(target_os = "linux")]
mod exec;
#[cfg(target_os = "linux")]
mod fonts;
#[cfg(target_os = "linux")]
mod gamepad;
#[cfg(target_os = "linux")]
mod linux;
#[cfg(target_os = "linux")]
mod login;
#[cfg(target_os = "linux")]
mod macapps;
#[cfg(target_os = "linux")]
mod mesa;
#[cfg(target_os = "linux")]
mod open;
#[cfg(target_os = "linux")]
mod panels;
#[cfg(target_os = "linux")]
mod ports;
#[cfg(target_os = "linux")]
mod power;
#[cfg(target_os = "linux")]
mod prefs;
#[cfg(target_os = "linux")]
mod screenshot;
#[cfg(target_os = "linux")]
mod scroll;
#[cfg(target_os = "linux")]
mod pointer;
#[cfg(target_os = "linux")]
mod sessions;
#[cfg(target_os = "linux")]
mod setup;
#[cfg(any(target_os = "linux", test))]
mod shares;
#[cfg(target_os = "linux")]
mod touch;
#[cfg(target_os = "linux")]
mod unlock;
#[cfg(target_os = "linux")]
mod usb;
#[cfg(target_os = "linux")]
mod volume;
#[cfg(target_os = "linux")]
mod window;
#[cfg(target_os = "linux")]
mod xselection;
#[cfg(target_os = "linux")]
mod suspend;

fn main() {
    // `underlay-agent clipboard` is one session's clipboard, started by the
    // agent as that session's user.
    #[cfg(target_os = "linux")]
    let args: Vec<String> = std::env::args().collect();
    // As `mac-open`, a link to this program: the guest's command that has
    // the Mac open something.
    #[cfg(target_os = "linux")]
    if args.first().is_some_and(|a| a.ends_with("mac-open")) {
        open::main(&args[1..]);
    }
    #[cfg(target_os = "linux")]
    match args.get(1).map(String::as_str) {
        Some("clipboard") => clipboard::main(),
        // One session's notices and its player for what plays on the Mac.
        Some("desk") => desk::main(),
        // Set the clock from the Mac early in every boot.
        Some("clock") => linux::clock(),
        // Run by PAM: the Mac's Touch ID in place of typing the password.
        Some("touch") => touch::main(),
        // Run by the display-manager readiness unit: offer the saved login
        // credential to root's keyring for autologin PAM modules.
        Some("login-arm") => login::arm_cli(),
        // From the initramfs: the Mac's key for an encrypted disk.
        Some("unlock") => unlock::main(&args[2..]),
        Some("share-change") => println!("{}", shares::change(&args[2..])),
        Some("disk-create") => {
            if let Err(e) = create::create(&args[2..]) {
                eprintln!("underlay-agent: {e:#}");
                std::process::exit(1);
            }
        }
        // Turn the Mac's Apple Color Emoji.ttc into a CBDT/CBLC font for
        // the guest's fontconfig (see guest/underlay-guest/mount-fonts).
        Some("apple-emoji") => {
            if let Err(e) = fonts::main(&args[2..]) {
                eprintln!("underlay-agent apple-emoji: {e:#}");
                std::process::exit(1);
            }
        }
        // One session's scrolling direction, as that session's user.
        Some("scroll") => scroll::main(),
        // One session's Plasma panels, after the outputs changed.
        Some("panels") => panels::main(),
        // One session's pointer acceleration, for the desktop's own devices.
        Some("pointer") => pointer::main(),
        // In place of the sleep systemd-suspend.service would do.
        Some("suspend") => suspend::main(),
        _ => linux::main(),
    }
    #[cfg(not(target_os = "linux"))]
    {
        eprintln!("underlay-agent runs in the guest, on Linux");
        std::process::exit(1);
    }
}
