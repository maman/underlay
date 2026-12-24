//! Mac-style screenshot chords on Plasma: the host asks the desk helper to
//! run Spectacle with the background and clipboard options the desktop's
//! keybindings do not have. GNOME's own Print keys are sent by the host.
//!
//! The desk helper inherits `underlay-agent.service`'s `ProtectHome=read-only`
//! mount, so Spectacle is launched through the user's systemd manager, which
//! runs in the desktop session with a writable home for its config and files.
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

fn run_command(args: &[&'static str]) -> Command {
    let mut command = Command::new("systemd-run");
    command.args([
        "--user",
        "--quiet",
        "--no-block",
        "--collect",
        "--setenv=XDG_CURRENT_DESKTOP=KDE",
        "--setenv=XDG_SESSION_TYPE=wayland",
        "--setenv=QT_QPA_PLATFORM=wayland",
    ]);
    if let Ok(display) = std::env::var("WAYLAND_DISPLAY") {
        command.arg(format!("--setenv=WAYLAND_DISPLAY={display}"));
    }
    command
        .arg("--")
        .arg("spectacle")
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    command
}

pub(crate) fn run(b: &Bridge) {
    let fields = b.fields();
    let Some(args) = args(&fields) else { return };
    match run_command(&args).spawn() {
        Ok(mut child) => {
            let _ = std::thread::Builder::new().name("screenshot".into()).spawn(move || {
                let _ = child.wait();
            });
        }
        Err(e) => eprintln!("screenshot: systemd-run: {e}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn a(fields: &[&str]) -> Option<Vec<&'static str>> {
        args(fields)
    }

    #[test]
    fn runs_spectacle_in_the_users_systemd_manager() {
        let command = run_command(&["-b", "-n", "-r"]);
        assert_eq!(command.get_program(), "systemd-run");
        let args: Vec<_> = command.get_args().map(|a| a.to_str().unwrap()).collect();
        assert!(args.starts_with(&["--user", "--quiet", "--no-block", "--collect"]));
        assert!(args.contains(&"--setenv=XDG_CURRENT_DESKTOP=KDE"));
        assert!(args.contains(&"--setenv=QT_QPA_PLATFORM=wayland"));
        assert!(args.ends_with(&["--", "spectacle", "-b", "-n", "-r"]));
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
