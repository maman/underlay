//! The focused app and desktop of the active session, for the Mac's
//! Command-key translation. `underlay-agent desk` runs as the session's
//! user and owns `org.underlay.Window` on the session bus; the desktops
//! Underlay sets up push their focused window to it:
//!
//! - KWin through a small script loaded with its D-Bus scripting interface;
//! - GNOME Shell through the built-in `underlay-focus` extension.
//!
//! The class goes to the host as the `active-app` bridge topic, and which
//! desktop runs as `desktop`. It is only an app identifier and a desktop
//! name, never a window title or anything typed.

use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::Duration;
use zbus::blocking::Connection;
use zbus::interface;

const SERVICE: &str = "org.underlay.Window";
const PATH: &str = "/org/underlay/Window";
const KWIN_SCRIPT: &str = "underlay-window";
const GNOME_EXTENSION: &str = "underlay-focus@underlay.local";
const RETRY: Duration = Duration::from_secs(5);

static LAST: Mutex<Option<String>> = Mutex::new(None);

struct Window;

#[interface(name = "org.underlay.Window")]
impl Window {
    fn active_app(&self, class: String) {
        report(class);
    }
}

/// Starts reporting in the desk helper's user session.
pub fn start() {
    let spawned = std::thread::Builder::new().name("window".into()).spawn(|| {
        let conn = loop {
            match zbus::blocking::connection::Builder::session()
                .and_then(|b| b.name(SERVICE))
                .and_then(|b| b.serve_at(PATH, Window))
                .and_then(|b| b.build())
            {
                Ok(conn) => break conn,
                Err(e) => {
                    eprintln!("window: {SERVICE}: {e}");
                    std::thread::sleep(RETRY);
                }
            }
        };
        eprintln!("window: reporting the focused app");
        let mut desktop = Desktops::default();
        loop {
            desktop.ensure(&conn);
            std::thread::sleep(RETRY);
        }
    });
    if let Err(e) = spawned {
        eprintln!("window: starting: {e}");
    }
}

fn clean_class(raw: &mut String) {
    raw.retain(|c| !c.is_control());
    if let Some((at, _)) = raw.char_indices().nth(128) {
        raw.truncate(at);
    }
}

fn report(mut class: String) {
    clean_class(&mut class);
    let mut last = LAST.lock().unwrap_or_else(|e| e.into_inner());
    if last.as_deref() == Some(class.as_str()) {
        return;
    }
    crate::desk::say_active_app(&class);
    *last = Some(class);
}

fn owned(conn: &Connection, name: &str) -> bool {
    conn.call_method(
        Some("org.freedesktop.DBus"),
        "/org/freedesktop/DBus",
        Some("org.freedesktop.DBus"),
        "NameHasOwner",
        &(name,),
    )
    .and_then(|r| r.body().deserialize::<bool>())
    .unwrap_or(false)
}

#[derive(Default)]
struct Desktops {
    kwin_initial: bool,
    gnome_enabled: bool,
    reported: Option<&'static str>,
    warned_kwin: bool,
    warned_gnome: bool,
}

impl Desktops {
    fn ensure(&mut self, conn: &Connection) {
        let kwin = owned(conn, "org.kde.KWin");
        let shell = owned(conn, "org.gnome.Shell");
        let extensions = owned(conn, "org.gnome.Shell.Extensions");
        let gnome = shell || extensions;
        let desktop = if kwin {
            Some("plasma")
        } else if gnome {
            Some("gnome")
        } else {
            None
        };
        if let Some(desktop) = desktop
            && self.reported != Some(desktop)
        {
            crate::desk::say_desktop(desktop);
            self.reported = Some(desktop);
        }
        if kwin {
            self.kwin(conn);
        }
        if extensions && !self.gnome_enabled {
            match conn.call_method(
                Some("org.gnome.Shell.Extensions"),
                "/org/gnome/Shell/Extensions",
                Some("org.gnome.Shell.Extensions"),
                "EnableExtension",
                &(GNOME_EXTENSION,),
            ) {
                Ok(_) => {
                    self.gnome_enabled = true;
                    eprintln!("window: GNOME focus reporting enabled");
                }
                Err(e) => {
                    if !self.warned_gnome {
                        eprintln!("window: enabling {GNOME_EXTENSION}: {e}");
                        self.warned_gnome = true;
                    }
                }
            }
        }
    }

    fn kwin(&mut self, conn: &Connection) {
        match kwin_loaded(conn) {
            Ok(false) => {
                self.kwin_initial = false;
                if let Err(e) = kwin_load(conn, &runtime().join("underlay-window-kwin.js"), true) {
                    if !self.warned_kwin {
                        eprintln!("window: loading the KWin script: {e}");
                        self.warned_kwin = true;
                    }
                    return;
                }
                self.kwin_initial = true;
                eprintln!("window: KWin focus reporting enabled");
            }
            Ok(true) if !self.kwin_initial => {
                // KWin already runs the script from an earlier helper. Ask it
                // once for the window that is focused now.
                match kwin_load(conn, &runtime().join("underlay-window-once.js"), false) {
                    Ok(()) => self.kwin_initial = true,
                    Err(e) => {
                        if !self.warned_kwin {
                            eprintln!("window: asking KWin for the focused window: {e}");
                            self.warned_kwin = true;
                        }
                    }
                }
            }
            Ok(true) => {}
            Err(e) => {
                if !self.warned_kwin {
                    eprintln!("window: reading KWin's script state: {e}");
                    self.warned_kwin = true;
                }
            }
        }
    }
}

fn runtime() -> PathBuf {
    std::env::var_os("XDG_RUNTIME_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(format!("/run/user/{}", unsafe { libc::getuid() })))
}

fn kwin_loaded(conn: &Connection) -> zbus::Result<bool> {
    conn.call_method(
        Some("org.kde.KWin"),
        "/Scripting",
        Some("org.kde.kwin.Scripting"),
        "isScriptLoaded",
        &(KWIN_SCRIPT,),
    )?
    .body()
    .deserialize::<bool>()
}

fn kwin_load(conn: &Connection, path: &Path, plugin: bool) -> zbus::Result<()> {
    let script = if plugin { KWIN_PLUGIN } else { KWIN_ONCE };
    std::fs::write(path, script)?;
    let path = path
        .to_str()
        .ok_or_else(|| zbus::Error::Failure("KWin script path is not UTF-8".into()))?;
    let id: i32 = if plugin {
        conn.call_method(
            Some("org.kde.KWin"),
            "/Scripting",
            Some("org.kde.kwin.Scripting"),
            "loadScript",
            &(path, KWIN_SCRIPT),
        )?
        .body()
        .deserialize()?
    } else {
        conn.call_method(
            Some("org.kde.KWin"),
            "/Scripting",
            Some("org.kde.kwin.Scripting"),
            "loadScript",
            &(path,),
        )?
        .body()
        .deserialize()?
    };
    let mut last = None;
    for object in [format!("/Scripting/Script{id}"), format!("/{id}")] {
        match conn.call_method(
            Some("org.kde.KWin"),
            object.as_str(),
            Some("org.kde.kwin.Script"),
            "run",
            &(),
        ) {
            Ok(_) => return Ok(()),
            Err(e) => last = Some(e),
        }
    }
    Err(last.unwrap_or_else(|| zbus::Error::Failure("KWin did not run the script".into())))
}

const KWIN_PLUGIN: &str = r#"
var underlayLastClass = null;
function underlayReport(w) {
    var cls = "";
    if (w) {
        try { cls = w.resourceClass || w.desktopFileName || ""; } catch (e) {}
    }
    cls = String(cls);
    if (cls === underlayLastClass) return;
    underlayLastClass = cls;
    callDBus("org.underlay.Window", "/org/underlay/Window", "org.underlay.Window",
             "ActiveApp", cls);
}
if (workspace.windowList) {
    workspace.windowActivated.connect(underlayReport);
} else if (workspace.clientActivated) {
    workspace.clientActivated.connect(underlayReport);
}
underlayReport(workspace.activeWindow || workspace.activeClient);
"#;

const KWIN_ONCE: &str = r#"
var w = workspace.activeWindow || workspace.activeClient;
var cls = "";
if (w) {
    try { cls = w.resourceClass || w.desktopFileName || ""; } catch (e) {}
}
callDBus("org.underlay.Window", "/org/underlay/Window", "org.underlay.Window",
         "ActiveApp", String(cls));
"#;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn app_classes_lose_control_characters_and_stop_at_the_field_limit() {
        let mut class = "kon\0sole\n".to_string();
        clean_class(&mut class);
        assert_eq!(class, "konsole");
        let mut class = "a".repeat(200);
        clean_class(&mut class);
        assert_eq!(class.chars().count(), 128);
    }
}
