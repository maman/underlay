//! `underlay-agent scroll true|false|keep`: the Mac's scrolling direction
//! (or Plasma's own, with keep), and the mouse's flat profile, for KWin,
//! run by the agent as the session's user (see `prefs`).
//!
//! KWin has an object per input device with `naturalScroll` and
//! `pointerAccelerationProfileFlat` properties, which it also writes to the
//! user's configuration. Exits 0 when KWin was told, 3 when the session has
//! no KWin.

use zbus::blocking::{Connection, Proxy};

const NO_KWIN: i32 = 3;

pub fn main() -> ! {
    let natural = match std::env::args().nth(2).as_deref() {
        Some("true") => Some(true),
        Some("false") => Some(false),
        _ => None,
    };
    let code = match run(natural) {
        Ok(true) => 0,
        Ok(false) => NO_KWIN,
        Err(e) => {
            eprintln!("scrolling: {e}");
            1
        }
    };
    std::process::exit(code)
}

/// KWin's name for the mouse the app sends.
const MOUSE: &str = "Underlay Mouse";

fn run(natural: Option<bool>) -> zbus::Result<bool> {
    let bus = Connection::session()?;
    let dbus = Proxy::new(&bus, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus")?;
    if !dbus.call::<_, _, bool>("NameHasOwner", &("org.kde.KWin",))? {
        return Ok(false);
    }
    kwin(&bus, natural)?;
    Ok(true)
}

fn kwin(bus: &Connection, natural: Option<bool>) -> zbus::Result<()> {
    const ROOT: &str = "/org/kde/KWin/InputDevice";
    let manager = Proxy::new(bus, "org.kde.KWin", ROOT, "org.kde.KWin.InputDeviceManager")?;
    for name in manager.get_property::<Vec<String>>("devicesSysNames")? {
        let device = Proxy::new(bus, "org.kde.KWin", format!("{ROOT}/{name}"), "org.kde.KWin.InputDevice")?;
        if let Some(natural) = natural
            && device.get_property::<bool>("supportsNaturalScroll").unwrap_or(false)
            && device.get_property::<bool>("naturalScroll").ok() != Some(natural)
        {
            device.set_property("naturalScroll", natural).map_err(zbus::Error::from)?;
        }
        if device.get_property::<String>("name").ok().as_deref() == Some(MOUSE)
            && device.get_property::<bool>("pointerAccelerationProfileFlat").ok() == Some(false)
        {
            device.set_property("pointerAccelerationProfileFlat", true).map_err(zbus::Error::from)?;
        }
    }
    Ok(())
}
