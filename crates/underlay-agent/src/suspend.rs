//! Sleep. The guest has no sleep of its own: when the Mac sleeps its vCPUs
//! stop, and they run again when it wakes. But a desktop expects the steps
//! around a suspend: logind tells lockers and idle daemons to prepare, the
//! machine sleeps, and on resume they ask for the password. So suspending
//! stays logind's, and only the sleep itself is replaced: underlay-guest
//! makes `systemd-suspend.service` run `underlay-agent suspend`, which asks
//! this agent, over a socket in /run, to tell the host the guest is
//! suspended. The helper waits for an explicit resume or loss of the
//! agent connection. A desktop suspend need not involve Mac sleep.

use std::fs::File;
use std::io::{Read, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::process::Command;
use std::sync::{Arc, Mutex, MutexGuard};
use underlay_proto::agent::Msg;

const SOCKET: &str = "/run/underlay/suspend.sock";

#[derive(Default)]
struct Inner {
    host: Option<File>,
    /// `underlay-agent suspend` processes waiting for resume.
    waiting: Vec<UnixStream>,
    /// How many times every suspend has ended: the Mac woke, or the host
    /// came or went. Only [`Suspend::woke`] and [`Suspend::set_host`] count
    /// it. A suspend reads it when it is asked for, and gives up if it has
    /// moved by the time the host would be told: the end it would wait for
    /// has already come.
    endings: u64,
}

#[derive(Default)]
struct Shared {
    state: Mutex<Inner>,
    /// Held by one suspend at a time, from before it asks the camera until
    /// it has told the host or given up. Two suspends can overlap, as when
    /// the Mac's sleep arrives while the guest's own suspend is under way;
    /// one at a time, the later one never sees the earlier one's steps. A
    /// wake and a host change never take it: a suspend holds it across the
    /// camera wait, and the agent's main loop must not wait for the camera.
    /// It is never taken while `state` is held.
    gate: Mutex<()>,
}

#[derive(Clone, Default)]
pub struct Suspend(Arc<Shared>);

impl Suspend {
    pub fn start(&self) {
        let _ = std::fs::create_dir_all("/run/underlay");
        let _ = std::fs::remove_file(SOCKET);
        let listener = match UnixListener::bind(SOCKET) {
            Ok(l) => l,
            Err(e) => return eprintln!("listening on {SOCKET}: {e}"),
        };
        let _ = std::fs::set_permissions(SOCKET, std::fs::Permissions::from_mode(0o600));
        let me = self.clone();
        let spawned = std::thread::Builder::new().name("suspend".into()).spawn(move || {
            for s in listener.incoming().flatten() {
                me.suspended(s);
            }
        });
        if let Err(e) = spawned {
            eprintln!("starting the suspend thread: {e}");
        }
    }

    pub fn set_host(&self, host: Option<File>) {
        let mut inner = self.0.state.lock().unwrap();
        inner.host = host;
        inner.endings += 1;
        if inner.host.is_none() {
            // Nobody is left to say the Mac woke.
            inner.waiting.clear();
            crate::camera::woke();
        }
    }

    /// systemd reached the sleep itself: tell the host, and keep the
    /// caller waiting. Without a host it returns at once.
    ///
    /// The camera is blanked first, since the Mac may sleep as soon as the
    /// host is told (see [`Suspend::prepare`]). A suspend the Mac woke from
    /// in the meantime ends at once, and the host is not told.
    fn suspended(&self, caller: UnixStream) {
        let asked = self.endings();
        let Some((_gate, mut inner)) = self.prepare(asked) else {
            return eprintln!("the Mac woke while suspending; the suspend ends at once");
        };
        if tell(&mut inner.host) {
            eprintln!("suspended; waiting for resume");
            inner.waiting.push(caller);
        } else {
            eprintln!("no host to sleep; the suspend ends at once");
            crate::camera::woke();
        }
    }

    /// The count of endings, read when a suspend is asked for.
    fn endings(&self) -> u64 {
        self.0.state.lock().unwrap().endings
    }

    /// Has the camera blank its device for a suspend asked for when the
    /// count of endings was `asked`, then returns the gate and the state,
    /// which the caller holds while it tells the host. `None` if a wake or
    /// a host change came after the ask, so that suspend has already ended.
    ///
    /// The count is read by the caller when the suspend is asked for, before
    /// the gate, so a wake while this suspend waits in line ends it too. The
    /// camera is waited for without the state, which the agent's main loop
    /// takes, so a wake can also come during that wait. Its wake to the
    /// camera may then have gone before the suspend, so the camera is woken
    /// again.
    fn prepare(&self, asked: u64) -> Option<(MutexGuard<'_, ()>, MutexGuard<'_, Inner>)> {
        let gate = self.0.gate.lock().unwrap();
        if self.0.state.lock().unwrap().endings != asked {
            // The camera was not asked, so it owes no wake.
            return None;
        }
        crate::camera::suspended();
        let inner = self.0.state.lock().unwrap();
        if inner.endings == asked {
            Some((gate, inner))
        } else {
            crate::camera::woke();
            None
        }
    }

    /// The Mac woke (the host set the clock): suspends end, also one still
    /// waiting for the camera.
    pub fn woke(&self) {
        let mut inner = self.0.state.lock().unwrap();
        inner.endings += 1;
        if !inner.waiting.is_empty() {
            eprintln!("resuming");
            inner.waiting.clear();
        }
        crate::camera::woke();
    }

    /// The Mac is about to sleep: suspend as the desktop sees it. If
    /// logind will not (an inhibitor, sleep turned off), the Mac is not
    /// kept waiting.
    pub fn mac_sleeping(&self) {
        // Read now, not after systemctl, which can take a while: a wake in
        // that time ends this suspend before the host is told of it.
        let ask = self.endings();
        let me = self.clone();
        let _ = std::thread::Builder::new().name("mac-sleeping".into()).spawn(move || {
            let asked = Command::new("systemctl").args(["suspend", "--no-block"]).status();
            if !asked.is_ok_and(|s| s.success()) {
                eprintln!("the Mac is sleeping and systemd would not suspend; letting it go");
                let Some((_gate, mut inner)) = me.prepare(ask) else {
                    return eprintln!("the Mac woke before the host was told");
                };
                if !tell(&mut inner.host) {
                    crate::camera::woke();
                }
            }
        });
    }
}

fn tell(host: &mut Option<File>) -> bool {
    let mut out = Vec::new();
    Msg::Suspended.encode(&mut out);
    match host.as_mut().map(|h| h.write_all(&out)) {
        Some(Ok(())) => true,
        Some(Err(e)) => {
            eprintln!("telling the host of the suspend: {e}");
            *host = None;
            false
        }
        None => false,
    }
}

/// The agent closes its end on resume, host disconnect or agent exit.
/// A timeout here would silently resume the desktop behind a paused UI.
pub fn main() {
    let Ok(mut s) = UnixStream::connect(SOCKET) else {
        eprintln!("no agent to suspend; continuing");
        return;
    };
    let _ = s.read_exact(&mut [0u8; 1]);
}
