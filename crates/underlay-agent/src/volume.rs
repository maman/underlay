//! The session's sound volume, kept equal to the Mac's. Part of the `desk`
//! helper, so it runs as the session's user, where that user's PipeWire is.
//!
//! The level is that of the default sink, read and set with `wpctl`, and
//! watched with `pactl subscribe` (the pulse interface PipeWire serves),
//! which says when something changed it: a key, a panel's slider, a mixer.
//!
//! Two bridge messages, both named `volume`, both the level in whole
//! percent (0 to 100) and whether it is muted (`yes` or `no`):
//!
//! - from the Mac: set the sink to this;
//! - from here: the sink is now this, said only when it is a level the Mac
//!   has not been told.
//!
//! Which of the two counts is the app's to decide (it knows which side the
//! person is at); this side says what changed and does what it is told.

use std::io::{BufRead, BufReader};
use std::os::unix::process::CommandExt;
use std::process::{Command, Stdio};
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender, channel};
use std::time::Duration;
use underlay_proto::Bridge;

/// Between tries when the sound server is not there yet or has no sink.
const RETRY: Duration = Duration::from_secs(5);
const SINK: &str = "@DEFAULT_AUDIO_SINK@";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Level {
    pub percent: u8,
    pub muted: bool,
}

impl Level {
    /// From a `volume` bridge message.
    pub fn from(b: &Bridge) -> Option<Level> {
        let f = b.fields();
        let percent = f.first()?.parse::<u8>().ok()?.min(100);
        Some(Level { percent, muted: *f.get(1)? == "yes" })
    }

    fn to_bridge(self) -> Bridge {
        Bridge::new("volume", format!("{}\0{}", self.percent, if self.muted { "yes" } else { "no" }))
    }

    /// From `wpctl get-volume`: `Volume: 0.50` and `Volume: 0.50 [MUTED]`.
    /// A level above 100% (PipeWire allows it) is 100: the Mac has no more.
    fn parse(wpctl: &str) -> Option<Level> {
        let rest = wpctl.trim().strip_prefix("Volume:")?;
        let mut words = rest.split_whitespace();
        let volume = words.next()?.parse::<f64>().ok()?;
        Some(Level {
            percent: (volume * 100.0).round().clamp(0.0, 100.0) as u8,
            muted: words.next() == Some("[MUTED]"),
        })
    }
}

enum Event {
    /// The Mac's level, to be applied.
    Set(Level),
    /// The sink may have changed.
    Look,
}

/// The way to hand the sink the Mac's level.
pub struct Volume(Sender<Event>);

impl Volume {
    /// Starts following the sink, and says each change to the app through
    /// `say`.
    pub fn start(say: fn(Bridge)) -> Volume {
        let (events, inbox) = channel();
        let watching = events.clone();
        std::thread::spawn(move || watch(watching));
        std::thread::spawn(move || follow(inbox, say));
        Volume(events)
    }

    pub fn set(&self, level: Level) {
        let _ = self.0.send(Event::Set(level));
    }
}

fn wpctl(args: &[&str]) -> Option<String> {
    let out = Command::new("wpctl").args(args).stdin(Stdio::null()).stderr(Stdio::null()).output().ok()?;
    out.status.success().then(|| String::from_utf8_lossy(&out.stdout).into_owned())
}

fn read() -> Option<Level> {
    Level::parse(&wpctl(&["get-volume", SINK])?)
}

/// Sets what differs. False if the sound server did not take it.
fn apply(now: Level, want: Level) -> bool {
    if now.percent != want.percent {
        let volume = format!("{:.2}", f64::from(want.percent) / 100.0);
        if wpctl(&["set-volume", SINK, &volume]).is_none() {
            return false;
        }
    }
    now.muted == want.muted || wpctl(&["set-mute", SINK, if want.muted { "1" } else { "0" }]).is_some()
}

/// One `pactl subscribe` after another, each line that is about a sink (or
/// the server, whose default sink may have changed) a reason to look.
fn watch(events: Sender<Event>) {
    loop {
        let mut cmd = Command::new("pactl");
        cmd.arg("subscribe").stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null());
        // SAFETY: prctl in the forked child, before exec, touches nothing
        // of the parent's. pactl goes when the helper does.
        unsafe {
            cmd.pre_exec(|| {
                libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL);
                Ok(())
            });
        }
        if let Ok(mut child) = cmd.spawn() {
            let stdout = child.stdout.take().expect("piped");
            if events.send(Event::Look).is_err() {
                return;
            }
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                if (line.contains(" on sink ") || line.contains(" on server")) && events.send(Event::Look).is_err() {
                    return;
                }
            }
            let _ = child.kill();
            let _ = child.wait();
        }
        std::thread::sleep(RETRY);
    }
}

fn follow(inbox: Receiver<Event>, say: fn(Bridge)) {
    // The level the Mac and the sink last agreed on, and one from the Mac
    // that the sink has not taken yet.
    let mut known: Option<Level> = None;
    let mut wanted: Option<Level> = None;
    loop {
        let first = if wanted.is_some() || known.is_none() {
            match inbox.recv_timeout(RETRY) {
                Ok(e) => Some(e),
                Err(RecvTimeoutError::Timeout) => None,
                Err(RecvTimeoutError::Disconnected) => return,
            }
        } else {
            match inbox.recv() {
                Ok(e) => Some(e),
                Err(_) => return,
            }
        };
        // A slider makes many: only the last counts.
        for e in first.into_iter().chain(inbox.try_iter()) {
            if let Event::Set(level) = e {
                wanted = Some(level);
            }
        }
        let Some(now) = read() else { continue };
        if let Some(want) = wanted {
            if apply(now, want) {
                known = Some(want);
                wanted = None;
            }
        } else if known != Some(now) {
            // The first reading is where the two start from, not news.
            if known.is_some() {
                say(now.to_bridge());
            }
            known = Some(now);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_wpctl() {
        assert_eq!(Level::parse("Volume: 0.50\n"), Some(Level { percent: 50, muted: false }));
        assert_eq!(Level::parse("Volume: 0.37 [MUTED]\n"), Some(Level { percent: 37, muted: true }));
        assert_eq!(Level::parse("Volume: 1.50\n"), Some(Level { percent: 100, muted: false }));
        assert_eq!(Level::parse("Volume: 0.00\n"), Some(Level { percent: 0, muted: false }));
        assert_eq!(Level::parse("Could not connect"), None);
    }

    #[test]
    fn bridge_round_trip() {
        let l = Level { percent: 42, muted: true };
        assert_eq!(Level::from(&l.to_bridge()), Some(l));
        assert_eq!(Level::from(&Bridge::new("volume", "250\0no")), Some(Level { percent: 100, muted: false }));
        assert_eq!(Level::from(&Bridge::new("volume", "300\0no")), None);
        assert_eq!(Level::from(&Bridge::new("volume", "abc\0no")), None);
        assert_eq!(Level::from(&Bridge::new("volume", "50")), None);
    }
}
