//! Mac-style screenshot chords on Plasma: the host asks the desk helper to
//! run Spectacle with the background and clipboard options the desktop's
//! keybindings do not have. GNOME's own Print keys are sent by the host.
//!
//! Topics from the host are `screenshot` with two fields: `full`, `area` or
//! `ui`, and `file` or `clipboard`.

use std::process::{Command, Stdio};
use underlay_proto::Bridge;

/// Spectacle's arguments for a screenshot request, or none for an unknown
/// one.
pub(crate) fn args(fields: &[&str]) -> Option<Vec<&'static str>> {
    let target = *fields.first()?;
    let clipboard = match *fields.get(1)? {
        "clipboard" => true,
        "file" => false,
        _ => return None,
    };
    if target == "ui" {
        return Some(vec!["-l"]);
    }
    let mut args = vec!["-b", "-n"];
    match target {
        "full" => args.push("-f"),
        "area" => args.push("-r"),
        _ => return None,
    }
    if clipboard {
        args.push("-c");
    }
    Some(args)
}

pub(crate) fn run(b: &Bridge) {
    let fields = b.fields();
    let Some(args) = args(&fields) else { return };
    let mut command = Command::new("spectacle");
    command
        .args(args)
        .env("XDG_CURRENT_DESKTOP", "KDE")
        .env("XDG_SESSION_TYPE", "wayland")
        .env("QT_QPA_PLATFORM", "wayland")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    match command.spawn() {
        Ok(mut child) => {
            let _ = std::thread::Builder::new().name("screenshot".into()).spawn(move || {
                let _ = child.wait();
            });
        }
        Err(e) => eprintln!("screenshot: spectacle: {e}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn a(fields: &[&str]) -> Option<Vec<&'static str>> {
        args(fields)
    }

    #[test]
    fn spectacle_saves_or_copies_the_requested_target() {
        assert_eq!(a(&["full", "file"]), Some(vec!["-b", "-n", "-f"]));
        assert_eq!(a(&["full", "clipboard"]), Some(vec!["-b", "-n", "-f", "-c"]));
        assert_eq!(a(&["area", "file"]), Some(vec!["-b", "-n", "-r"]));
        assert_eq!(a(&["area", "clipboard"]), Some(vec!["-b", "-n", "-r", "-c"]));
        assert_eq!(a(&["ui", "file"]), Some(vec!["-l"]));
        assert_eq!(a(&["ui", "clipboard"]), Some(vec!["-l"]));
    }

    #[test]
    fn unknown_screenshot_requests_are_ignored() {
        assert_eq!(a(&[]), None);
        assert_eq!(a(&["full"]), None);
        assert_eq!(a(&["window", "file"]), None);
        assert_eq!(a(&["full", "printer"]), None);
    }
}
