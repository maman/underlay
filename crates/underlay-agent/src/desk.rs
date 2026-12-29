//! What the active local login and the Mac share beyond the clipboard.
//! When that user has a compositor and session bus, the root agent starts
//! `underlay-agent desk` as that user, which:
//!
//! - hears every notice a program posts (`org.freedesktop.Notifications`,
//!   by monitoring the bus: the desktop's own notification server keeps the
//!   name and shows them as before) and sends it on, for the Mac to show
//!   while Linux is out of sight;
//! - is a media player on the bus, `org.mpris.MediaPlayer2.underlay`, for
//!   what plays on the Mac: any desktop's media keys, panel or `playerctl`
//!   shows it and drives it. It is there only while the Mac has something
//!   playing or paused.
//!
//! - holds an idle inhibitor while Linux does not have the person's input
//!   (`focus` from the app), so time spent in macOS is not counted as idle
//!   and Plasma does not dim, lock or sleep behind the Mac's back: the
//!   Mac's own idle timer and lock cover the machine. Through
//!   `org.freedesktop.ScreenSaver`, the interface a video player uses.
//!
//! - keeps the default sink's volume and mute the same as the Mac's output
//!   (see `volume`);
//! - runs Mac screenshot chords on Plasma through Spectacle (see
//!   `screenshot`).
//!
//! All travel as [`Bridge`] messages, which the host only carries to the
//! app: `notice` (application, summary, body), `media-cmd` (play, pause,
//! playpause, next, previous, stop) and `active-app` (app class) go up;
//! `media` (state, title, artist, album, length and position in
//! microseconds, the Mac application's name), `focus` (yes, no) and
//! `screenshot` (capture mode and file or clipboard) come down; `volume`
//! (percent, muted `yes` or `no`) goes both ways. The helper also reports
//! `pointer-layout-v1`, a snapshot of Plasma's logical output rectangles.

mod pointer_layout;

use crate::sessions::Login;
use std::collections::HashMap;
use std::fs::File;
use std::io::{Read, Write};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use underlay_proto::agent::Msg;
use underlay_proto::{Bridge, Error};

use crate::volume::{Level, Volume};

const SCAN: Duration = Duration::from_secs(2);
const RESTART: Duration = Duration::from_secs(10);

struct Helper {
    child: Child,
    stdin: ChildStdin,
    wayland: Option<PathBuf>,
}

#[derive(Default)]
struct Inner {
    login: Option<Login>,
    helper: Option<Helper>,
    started: Option<Instant>,
    /// The latest of each topic from the Mac, for helpers that start later.
    latest: HashMap<String, Bridge>,
    /// The focused app frame the helper last reported, for a host that
    /// connects after the helper did.
    active_app: Vec<u8>,
    /// The active helper's layout, replayed after `ready` on reconnect.
    pointer_layout: Option<Bridge>,
    host: Option<File>,
}

impl Drop for Helper {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

impl Inner {
    fn refresh(&mut self) {
        let login = Login::current();
        if self.login != login {
            self.forget_helper();
            self.started = None;
            self.login = login;
        }
    }

    fn forget_helper(&mut self) {
        self.helper = None;
        if self.pointer_layout.take().is_some() {
            self.to_host(Bridge::new(pointer_layout::TOPIC, ""));
        }
    }

    fn to_host(&mut self, b: Bridge) -> bool {
        let mut out = Vec::new();
        Msg::Bridge(b).encode(&mut out);
        write_host(self, &out)
    }
}

fn write_host(inner: &mut Inner, bytes: &[u8]) -> bool {
    match inner.host.as_mut().map(|h| h.write_all(bytes)) {
        Some(Ok(())) => true,
        Some(Err(e)) => {
            eprintln!("desk: to the host: {e}");
            inner.host = None;
            false
        }
        None => false,
    }
}

/// The agent's side: a helper for the active desktop, and the way to the host.
#[derive(Clone, Default)]
pub struct Desks(Arc<Mutex<Inner>>);

impl Desks {
    pub fn start(&self) {
        let me = self.clone();
        let spawned = std::thread::Builder::new().name("desks".into()).spawn(move || {
            loop {
                me.scan();
                std::thread::sleep(SCAN);
            }
        });
        if let Err(e) = spawned {
            eprintln!("starting the desks thread: {e}");
        }
    }

    /// The host, while connected; `ready` asks the app for what it has.
    pub fn set_host(&self, host: Option<File>) {
        let mut inner = self.0.lock().unwrap();
        if host.is_some() {
            inner.refresh();
        }
        inner.host = host;
        if inner.host.is_none() {
            return;
        }
        inner.to_host(Bridge::new("ready", MAC_NOTICE));
        if let Some(layout) = inner.pointer_layout.clone() {
            inner.to_host(layout);
        }
        let active_app = inner.active_app.clone();
        drop(inner);
        self.to_host(Bridge::new("mesa", crate::mesa::version()));
        if !active_app.is_empty() {
            self.to_host_raw(&active_app);
        }
    }

    /// From the Mac: current focus and media for the active desktop.
    pub fn mac_said(&self, b: Bridge) {
        if matches!(b.topic.as_str(), "shares-v1" | "share-agent-v1") {
            crate::shares::request(b, self.clone());
            return;
        }
        if matches!(b.topic.as_str(), "network-ready" | "network-wake") {
            crate::ports::wake_proxy();
            return;
        }
        if b.topic == "setup-v1" {
            crate::setup::request(b, self.clone());
            return;
        }
        // On first boot the distribution may install Mesa after set_host.
        if b.topic == "mesa-refresh" {
            self.to_host(Bridge::new("mesa", crate::mesa::version()));
            return;
        }
        let mut out = Vec::new();
        Msg::Bridge(b.clone()).encode(&mut out);
        let mut inner = self.0.lock().unwrap();
        // A banner belongs only to the current login, never a later helper.
        if b.topic != MAC_NOTICE {
            inner.latest.insert(b.topic.clone(), b);
        }
        inner.refresh();
        if let Some(h) = &mut inner.helper
            && h.stdin.write_all(&out).is_err()
        {
            inner.forget_helper();
        }
    }

    /// To the app, from the agent itself. False with no host to carry it.
    pub fn send(&self, b: Bridge) -> bool {
        self.to_host(b)
    }

    fn to_host(&self, b: Bridge) -> bool {
        self.0.lock().unwrap().to_host(b)
    }

    fn forward(&self, pid: u32, b: Bridge) -> bool {
        let active = b.topic == "active-app";
        let mut out = Vec::new();
        Msg::Bridge(b.clone()).encode(&mut out);
        let mut inner = self.0.lock().unwrap();
        // The two-second scan drops the helper when the active login
        // changes. Keep logind off the focus hot path.
        if !active {
            inner.refresh();
        }
        if inner.helper.as_ref().is_none_or(|h| h.child.id() != pid) {
            return false;
        }
        match b.topic.as_str() {
            "volume" => {
                inner.latest.insert(b.topic.clone(), b);
            }
            pointer_layout::TOPIC => inner.pointer_layout = (!b.data.is_empty()).then_some(b),
            "active-app" => {
                inner.active_app.clear();
                inner.active_app.extend_from_slice(&out);
            }
            _ => {}
        }
        write_host(&mut inner, &out)
    }

    /// Forwards one already-encoded active-app frame unchanged, bypassing
    /// decode and re-encode on the focus hot path.
    fn forward_app_state(&self, pid: u32, frame: &[u8]) -> bool {
        let mut inner = self.0.lock().unwrap();
        if inner.helper.as_ref().is_none_or(|h| h.child.id() != pid) {
            return false;
        }
        let ok = write_host(&mut inner, frame);
        inner.active_app.clear();
        inner.active_app.extend_from_slice(frame);
        ok
    }

    fn to_host_raw(&self, frame: &[u8]) -> bool {
        let mut inner = self.0.lock().unwrap();
        write_host(&mut inner, frame)
    }

    fn scan(&self) {
        let mut inner = self.0.lock().unwrap();
        inner.refresh();
        let Some(login) = &inner.login else { return };
        let uid = login.uid;
        let sockets = login.sockets();
        if !Path::new(&format!("/run/user/{uid}/bus")).exists() || sockets.is_empty() {
            inner.forget_helper();
            inner.started = None;
            return;
        }
        // Don't choose a compositor arbitrarily if the login has more than one.
        let wayland = (sockets.len() == 1).then(|| sockets[0].clone());
        if let Some(h) = &mut inner.helper {
            if h.wayland == wayland && matches!(h.child.try_wait(), Ok(None)) {
                return;
            }
            if h.wayland != wayland {
                inner.started = None;
            }
        }
        inner.forget_helper();
        if inner.started.is_some_and(|t| t.elapsed() < RESTART) {
            return;
        }
        inner.started = Some(Instant::now());
        match self.spawn(uid, wayland) {
            Ok(mut h) => {
                let mut out = Vec::new();
                for b in inner.latest.values() {
                    Msg::Bridge(b.clone()).encode(&mut out);
                }
                if h.stdin.write_all(&out).is_ok() {
                    eprintln!("desk: with the session of user {uid}");
                    inner.helper = Some(h);
                }
            }
            Err(e) => eprintln!("desk of user {uid}: {e}"),
        }
    }

    fn spawn(&self, uid: u32, wayland: Option<PathBuf>) -> std::io::Result<Helper> {
        let runtime = format!("/run/user/{uid}");
        // SAFETY: getpwuid returns a pointer into static storage or null;
        // its fields are copied before any other call could reuse it.
        let (gid, home) = unsafe {
            let pw = libc::getpwuid(uid);
            if pw.is_null() {
                (uid, None)
            } else {
                let home = if (*pw).pw_dir.is_null() {
                    None
                } else {
                    Some(std::ffi::CStr::from_ptr((*pw).pw_dir).to_string_lossy().into_owned())
                };
                ((*pw).pw_gid, home)
            }
        };
        let mut command = Command::new("/proc/self/exe");
        command
            .arg("desk")
            .env_clear()
            .env("PATH", "/usr/bin")
            .env("XDG_RUNTIME_DIR", &runtime)
            .env("DBUS_SESSION_BUS_ADDRESS", format!("unix:path={runtime}/bus"));
        if let Some(home) = home {
            command.env("HOME", home);
        }
        if let Some(socket) = &wayland {
            command.env("WAYLAND_DISPLAY", socket);
        }
        let mut child = command
            .uid(uid)
            .gid(gid)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()?;
        let stdin = child.stdin.take().expect("piped");
        let mut stdout = child.stdout.take().expect("piped");
        let me = self.clone();
        let pid = child.id();
        std::thread::spawn(move || {
            let mut buf = Vec::new();
            let mut chunk = [0u8; 16 * 1024];
            while let Ok(n) = stdout.read(&mut chunk) {
                if n == 0 {
                    break;
                }
                buf.extend_from_slice(&chunk[..n]);
                loop {
                    if let Some((topic, data, len)) = underlay_proto::agent::parse_bridge_frame(&buf)
                        && topic == "active-app"
                        && data.len() <= 512
                        && std::str::from_utf8(data).is_ok()
                    {
                        me.forward_app_state(pid, &buf[..len]);
                        buf.drain(..len);
                        continue;
                    }
                    match Msg::decode(&buf) {
                        Ok((m, len)) => {
                            buf.drain(..len);
                            // Only what a session may say to the Mac.
                            if let Msg::Bridge(b) = m
                                && matches!(
                                    b.topic.as_str(),
                                    "notice" | MAC_NOTICE | "media-cmd" | "volume" | pointer_layout::TOPIC
                                )
                            {
                                me.forward(pid, b);
                            }
                        }
                        Err(Error::Short) => break,
                        Err(e) => {
                            eprintln!("desk helper: {e}");
                            return;
                        }
                    }
                }
            }
        });
        Ok(Helper { child, stdin, wayland })
    }
}

// The helper, as the session's user.

use std::sync::mpsc::{Sender, channel};
use zbus::blocking::Connection;
use zbus::interface;
use zbus::zvariant::{ObjectPath, OwnedValue, Value};

const PLAYER_NAME: &str = "org.mpris.MediaPlayer2.underlay";
const PLAYER_PATH: &str = "/org/mpris/MediaPlayer2";
const PLAYER_IFACE: &str = "org.mpris.MediaPlayer2.Player";

/// What plays on the Mac, as the app last said.
#[derive(Clone, Default, PartialEq)]
struct Media {
    playing: bool,
    title: String,
    artist: String,
    album: String,
    length_us: i64,
    position_us: i64,
    app: String,
    /// When `position_us` was true.
    at: Option<Instant>,
}

impl Media {
    fn from(b: &Bridge) -> Option<Media> {
        let f = b.fields();
        let state = *f.first()?;
        if state != "playing" && state != "paused" {
            return None;
        }
        let text = |i: usize| f.get(i).copied().unwrap_or("").to_string();
        let number = |i: usize| f.get(i).and_then(|s| s.parse::<i64>().ok()).unwrap_or(0).max(0);
        Some(Media {
            playing: state == "playing",
            title: text(1),
            artist: text(2),
            album: text(3),
            length_us: number(4),
            position_us: number(5),
            app: text(6),
            at: Some(Instant::now()),
        })
    }

    fn position(&self) -> i64 {
        let moved = match (self.playing, self.at) {
            (true, Some(at)) => at.elapsed().as_micros() as i64,
            _ => 0,
        };
        let p = self.position_us + moved;
        if self.length_us > 0 { p.min(self.length_us) } else { p }
    }

    fn status(&self) -> &'static str {
        if self.playing { "Playing" } else { "Paused" }
    }

    fn metadata(&self) -> HashMap<String, OwnedValue> {
        let mut m: HashMap<String, Value> = HashMap::new();
        let track = ObjectPath::from_static_str_unchecked("/org/underlay/mac/track");
        m.insert("mpris:trackid".into(), Value::from(track));
        m.insert("xesam:title".into(), Value::from(self.title.clone()));
        if !self.artist.is_empty() {
            m.insert("xesam:artist".into(), Value::from(vec![self.artist.clone()]));
        }
        if !self.album.is_empty() {
            m.insert("xesam:album".into(), Value::from(self.album.clone()));
        }
        if self.length_us > 0 {
            m.insert("mpris:length".into(), Value::from(self.length_us));
        }
        m.into_iter().filter_map(|(k, v)| Some((k, OwnedValue::try_from(v).ok()?))).collect()
    }
}

type Shared = Arc<Mutex<Media>>;

struct Root {
    media: Shared,
}

#[interface(name = "org.mpris.MediaPlayer2")]
impl Root {
    fn raise(&self) {}
    fn quit(&self) {}
    #[zbus(property)]
    fn can_quit(&self) -> bool {
        false
    }
    #[zbus(property)]
    fn can_raise(&self) -> bool {
        false
    }
    #[zbus(property)]
    fn has_track_list(&self) -> bool {
        false
    }
    #[zbus(property)]
    fn identity(&self) -> String {
        let app = self.media.lock().unwrap().app.clone();
        if app.is_empty() { "The Mac".to_string() } else { format!("{app} on the Mac") }
    }
    #[zbus(property)]
    fn supported_uri_schemes(&self) -> Vec<String> {
        Vec::new()
    }
    #[zbus(property)]
    fn supported_mime_types(&self) -> Vec<String> {
        Vec::new()
    }
}

struct Player {
    media: Shared,
    up: Sender<&'static str>,
}

#[interface(name = "org.mpris.MediaPlayer2.Player")]
impl Player {
    fn next(&self) {
        let _ = self.up.send("next");
    }
    fn previous(&self) {
        let _ = self.up.send("previous");
    }
    fn pause(&self) {
        let _ = self.up.send("pause");
    }
    fn play_pause(&self) {
        let _ = self.up.send("playpause");
    }
    fn stop(&self) {
        let _ = self.up.send("stop");
    }
    fn play(&self) {
        let _ = self.up.send("play");
    }
    fn seek(&self, _offset: i64) {}
    fn set_position(&self, _track: ObjectPath<'_>, _position: i64) {}
    fn open_uri(&self, _uri: &str) {}

    #[zbus(property)]
    fn playback_status(&self) -> String {
        self.media.lock().unwrap().status().to_string()
    }
    #[zbus(property)]
    fn rate(&self) -> f64 {
        1.0
    }
    #[zbus(property)]
    fn metadata(&self) -> HashMap<String, OwnedValue> {
        self.media.lock().unwrap().metadata()
    }
    #[zbus(property)]
    fn volume(&self) -> f64 {
        1.0
    }
    #[zbus(property(emits_changed_signal = "false"))]
    fn position(&self) -> i64 {
        self.media.lock().unwrap().position()
    }
    #[zbus(property)]
    fn minimum_rate(&self) -> f64 {
        1.0
    }
    #[zbus(property)]
    fn maximum_rate(&self) -> f64 {
        1.0
    }
    #[zbus(property)]
    fn can_go_next(&self) -> bool {
        true
    }
    #[zbus(property)]
    fn can_go_previous(&self) -> bool {
        true
    }
    #[zbus(property)]
    fn can_play(&self) -> bool {
        true
    }
    #[zbus(property)]
    fn can_pause(&self) -> bool {
        true
    }
    #[zbus(property)]
    fn can_seek(&self) -> bool {
        false
    }
    #[zbus(property)]
    fn can_control(&self) -> bool {
        true
    }
}

pub(crate) fn say(b: Bridge) {
    let mut out = Vec::new();
    Msg::Bridge(b).encode(&mut out);
    write_stdout(&out);
}

/// Writes the helper's binary frame to fd 1 without the extra copy through
/// Rust's buffered stdout, still holding the stdout lock so frames never
/// interleave.
fn write_stdout(bytes: &[u8]) {
    use std::os::fd::AsRawFd;
    let stdout = std::io::stdout();
    let _guard = stdout.lock();
    let fd = stdout.as_raw_fd();
    let mut off = 0;
    while off < bytes.len() {
        // SAFETY: bytes is valid for its length; fd 1 stays open for the helper.
        let n = unsafe { libc::write(fd, bytes[off..].as_ptr().cast(), bytes.len() - off) };
        if n < 0 {
            if std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            std::process::exit(0);
        }
        if n == 0 {
            std::process::exit(0);
        }
        off += n as usize;
    }
}

/// A small bridge frame for a single string field, on the stack so status
/// updates do not allocate.
fn say_field(topic: &str, value: &str) {
    const MAX: usize = underlay_proto::HEADER_LEN + 1 + 32 + 512;
    let mut frame = [0u8; MAX];
    if let Some(n) = underlay_proto::agent::encode_bridge_frame(topic, value.as_bytes(), &mut frame) {
        write_stdout(&frame[..n]);
    }
}

/// The active-app fast path: one stack buffer, one raw write, no heap.
pub(crate) fn say_active_app(class: &str) {
    say_field("active-app", class);
}

const MAC_NOTICE: &str = "mac-notice-v1";

type Notify = (
    String,
    u32,
    String,
    String,
    String,
    Vec<String>,
    HashMap<String, OwnedValue>,
    i32,
);

// Five NUL-terminated text fields, then the app's PNG (which may itself contain NULs).
fn mac_notice(data: &[u8]) -> Option<(Notify, &str)> {
    let mut fields = data.splitn(6, |&byte| byte == 0);
    let mut text = || std::str::from_utf8(fields.next()?).ok();
    let (app, bundle, action, summary, body) = (text()?, text()?, text()?, text()?, text()?);
    let png = fields.next()?;
    let mut hints = HashMap::from([
        ("x-underlay-mac".into(), OwnedValue::from(true)),
        (
            "x-kde-display-appname".into(),
            OwnedValue::from(zbus::zvariant::Str::from(app.to_owned())),
        ),
        (
            "x-kde-origin-name".into(),
            OwnedValue::from(zbus::zvariant::Str::from("macOS")),
        ),
    ]);
    let mut icon = String::new();
    if underlay_proto::exec::MacApp::valid_id(bundle) {
        let entry = format!("underlay-mac-{bundle}");
        hints.insert(
            "desktop-entry".into(),
            OwnedValue::from(zbus::zvariant::Str::from(entry.clone())),
        );
        if !png.is_empty()
            && let Some(runtime) = std::env::var_os("XDG_RUNTIME_DIR")
        {
            let path = PathBuf::from(runtime).join(format!("{entry}.png"));
            if path.is_file() || File::create_new(&path).and_then(|mut file| file.write_all(png)).is_ok() {
                icon = format!("file://{}", path.display());
            }
        }
    }
    let actions = if action.is_empty() {
        vec![]
    } else {
        vec!["default".into(), "Open on Mac".into()]
    };
    let body = body.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;");
    Some(((app.into(), 0, icon, summary.into(), body, actions, hints, -1), action))
}

/// Keep slow Notify replies off the helper's input loop. Plasma can reuse IDs
/// after a restart, so a click must also come from the same bus owner.
fn mac_notices(conn: Connection, notices: std::sync::mpsc::Receiver<Vec<u8>>) -> zbus::Result<()> {
    let service = "org.freedesktop.Notifications";
    let proxy = zbus::blocking::Proxy::new(&conn, service, "/org/freedesktop/Notifications", service)?;
    let signals = proxy.receive_all_signals()?;
    let actions = Arc::new(Mutex::new(std::collections::VecDeque::<(String, u32, String)>::new()));
    let pending = actions.clone();
    std::thread::spawn(move || {
        for signal in signals {
            let header = signal.header();
            let Some(sender) = header.sender() else { continue };
            let (id, clicked) = match header.member().map(|m| m.as_str()) {
                Some("ActionInvoked") => match signal.body().deserialize::<(u32, String)>() {
                    Ok((id, key)) if key == "default" => (id, true),
                    _ => continue,
                },
                Some("NotificationClosed") => match signal.body().deserialize::<(u32, u32)>() {
                    Ok((id, _)) => (id, false),
                    _ => continue,
                },
                _ => continue,
            };
            let mut pending = pending.lock().unwrap();
            if let Some(index) = pending
                .iter()
                .position(|(owner, n, _)| owner == sender.as_str() && *n == id)
            {
                let (_, _, action) = pending.remove(index).unwrap();
                drop(pending);
                if clicked {
                    say(Bridge::new(MAC_NOTICE, action));
                }
            }
        }
    });
    for data in notices {
        let Some((args, action)) = mac_notice(&data) else {
            continue;
        };
        let mut pending = actions.lock().unwrap();
        let Ok(reply) = proxy.call_method("Notify", &args) else {
            continue;
        };
        let Ok(id) = reply.body().deserialize::<u32>() else {
            continue;
        };
        let header = reply.header();
        let Some(owner) = header.sender() else { continue };
        pending.retain(|(_, n, _)| *n != id);
        if !action.is_empty() {
            if pending.len() == 128 {
                pending.pop_front();
            }
            pending.push_back((owner.to_string(), id, action.to_owned()));
        }
    }
    Ok(())
}

/// Hears each `Notify` call on the session bus and passes it up.
fn notices() -> zbus::Result<()> {
    let conn = Connection::session()?;
    let rules = ["type='method_call',interface='org.freedesktop.Notifications',member='Notify',path='/org/freedesktop/Notifications'"];
    conn.call_method(
        Some("org.freedesktop.DBus"),
        "/org/freedesktop/DBus",
        Some("org.freedesktop.DBus.Monitoring"),
        "BecomeMonitor",
        &(&rules[..], 0u32),
    )?;
    for message in zbus::blocking::MessageIterator::from(conn) {
        let message = message?;
        if message.header().member().map(|m| m.as_str()) != Some("Notify") {
            continue;
        }
        let Ok((app, _, _, summary, body, _, hints, _)) = message.body().deserialize::<Notify>() else { continue };
        // What says of itself that it is not worth keeping is not worth
        // carrying to another screen either (a volume bar, say).
        let transient = hints.get("transient").is_some_and(|v| bool::try_from(v).unwrap_or(false));
        if transient || hints.contains_key("x-underlay-mac") || (summary.is_empty() && body.is_empty()) {
            continue;
        }
        let clip = |s: &str, n: usize| s.chars().filter(|c| *c != '\0').take(n).collect::<String>();
        say(Bridge::new("notice", format!("{}\0{}\0{}", clip(&app, 64), clip(&summary, 200), clip(&body, 600))));
    }
    Ok(())
}

fn changed(conn: &Connection, media: &Media) -> zbus::Result<()> {
    let mut props: HashMap<&str, Value> = HashMap::new();
    props.insert("PlaybackStatus", Value::from(media.status()));
    props.insert("Metadata", Value::from(media.metadata()));
    conn.emit_signal(
        None::<&str>,
        PLAYER_PATH,
        "org.freedesktop.DBus.Properties",
        "PropertiesChanged",
        &(PLAYER_IFACE, props, Vec::<&str>::new()),
    )
}

/// An idle inhibitor of the session's, while one is wanted. Plasma drops it
/// by itself if this helper goes, with its bus connection.
#[derive(Default)]
struct IdleHold {
    /// Wanted: Linux does not have the input.
    want: bool,
    /// The inhibitor's cookie.
    held: Option<u32>,
}

const SCREENSAVER: (&str, &str, &str) = ("org.freedesktop.ScreenSaver", "/org/freedesktop/ScreenSaver", "org.freedesktop.ScreenSaver");
const WHY: &str = "Linux is out of sight; the Mac times idleness";

impl IdleHold {
    fn hold(&mut self, conn: &Connection, want: bool) {
        self.want = want;
        self.settle(conn);
    }

    /// Takes or lets go of the inhibitor as wanted; again every few
    /// seconds, for a session whose idle service was not up yet.
    fn settle(&mut self, conn: &Connection) {
        let want = self.want;
        if want == self.held.is_some() {
            return;
        }
        if let Some(cookie) = self.held.take() {
            let (name, path, iface) = SCREENSAVER;
            if let Err(e) = conn.call_method(Some(name), path, Some(iface), "UnInhibit", &(cookie,)) {
                eprintln!("desk: letting go of the idle inhibitor: {e}");
            }
            return;
        }
        let owned = conn
            .call_method(
                Some("org.freedesktop.DBus"),
                "/org/freedesktop/DBus",
                Some("org.freedesktop.DBus"),
                "NameHasOwner",
                &(SCREENSAVER.0,),
            )
            .and_then(|r| r.body().deserialize::<bool>())
            .unwrap_or(false);
        if !owned {
            // No Plasma idle service yet; the next scan tries again.
            return;
        }
        let (name, path, iface) = SCREENSAVER;
        let taken = conn
            .call_method(Some(name), path, Some(iface), "Inhibit", &("Underlay", WHY))
            .and_then(|r| r.body().deserialize::<u32>());
        match taken {
            Ok(cookie) => self.held = Some(cookie),
            Err(e) => eprintln!("desk: holding an idle inhibitor: {e}"),
        }
    }
}

/// The player on the bus, following what the agent hands in on stdin.
fn player() -> zbus::Result<()> {
    let media: Shared = Arc::default();
    let (up, commands) = channel::<&'static str>();
    std::thread::spawn(move || {
        for command in commands {
            say(Bridge::new("media-cmd", command));
        }
    });
    let conn = zbus::blocking::connection::Builder::session()?
        .serve_at(PLAYER_PATH, Root { media: media.clone() })?
        .serve_at(PLAYER_PATH, Player { media: media.clone(), up })?
        .build()?;
    let mut named = false;
    let (banners, incoming) = std::sync::mpsc::sync_channel(16);
    let bus = conn.clone();
    std::thread::spawn(move || {
        if let Err(e) = mac_notices(bus, incoming) {
            eprintln!("desk: Mac notices: {e}");
        }
    });
    let volume = Volume::start(say);
    let idle = Arc::new(Mutex::new(IdleHold::default()));
    {
        let (idle, conn) = (idle.clone(), conn.clone());
        std::thread::spawn(move || {
            loop {
                std::thread::sleep(Duration::from_secs(5));
                idle.lock().unwrap().settle(&conn);
            }
        });
    }
    let mut stdin = std::io::stdin().lock();
    let mut buf = Vec::new();
    let mut chunk = [0u8; 16 * 1024];
    loop {
        let n = stdin.read(&mut chunk).unwrap_or(0);
        if n == 0 {
            return Ok(());
        }
        buf.extend_from_slice(&chunk[..n]);
        loop {
            let b = match Msg::decode(&buf) {
                Ok((m, len)) => {
                    buf.drain(..len);
                    let Msg::Bridge(b) = m else { continue };
                    b
                }
                Err(Error::Short) => break,
                Err(_) => return Ok(()),
            };
            if b.topic == MAC_NOTICE {
                let _ = banners.try_send(b.data);
                continue;
            }
            if b.topic == "focus" {
                idle.lock().unwrap().hold(&conn, b.fields().first() == Some(&"no"));
                continue;
            }
            if b.topic == "volume" {
                if let Some(level) = Level::from(&b) {
                    volume.set(level);
                }
                continue;
            }
            if b.topic == "screenshot" {
                crate::screenshot::run(&b);
                continue;
            }
            if b.topic != "media" {
                continue;
            }
            match Media::from(&b) {
                Some(now) => {
                    *media.lock().unwrap() = now.clone();
                    if !named {
                        conn.request_name(PLAYER_NAME)?;
                        named = true;
                    }
                    changed(&conn, &now)?;
                }
                None if named => {
                    conn.release_name(PLAYER_NAME)?;
                    named = false;
                    *media.lock().unwrap() = Media::default();
                }
                None => {}
            }
        }
    }
}

pub fn main() -> ! {
    if std::env::var_os("WAYLAND_DISPLAY").is_some() {
        std::thread::spawn(pointer_layout::watch);
    }
    std::thread::spawn(|| {
        if let Err(e) = notices() {
            eprintln!("desk: notices: {e}");
        }
    });
    crate::window::start();
    let code = match player() {
        Ok(()) => 0,
        Err(e) => {
            eprintln!("desk: the player: {e}");
            1
        }
    };
    std::process::exit(code)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mac_banner_is_plain_text_and_not_echoed_or_replayed() {
        let desks = Desks::default();
        let data = "Mail\0com.apple.mail\0token\0Inbox\0<a>&\0";
        desks.mac_said(Bridge::new(MAC_NOTICE, data));
        assert!(!desks.0.lock().unwrap().latest.contains_key(MAC_NOTICE));
        let ((app, _, _, summary, body, actions, hints, _), action) = mac_notice(data.as_bytes()).unwrap();
        assert_eq!(app, "Mail");
        assert_eq!(summary, "Inbox");
        assert_eq!(body, "&lt;a&gt;&amp;");
        assert_eq!(action, "token");
        assert_eq!(actions[0], "default");
        assert_eq!(
            <&str>::try_from(&hints["desktop-entry"]).unwrap(),
            "underlay-mac-com.apple.mail"
        );
        assert!(hints.contains_key("x-underlay-mac"));
        assert!(mac_notice(b"truncated").is_none());
    }

    #[test]
    fn media_reads_the_macs_fields() {
        let b = Bridge::new("media", "playing\0Song\0Band\0Album\0200000000\05000000\0Spotify");
        let m = Media::from(&b).unwrap();
        assert!(m.playing && m.title == "Song" && m.artist == "Band" && m.length_us == 200_000_000);
        assert!(m.position() >= 5_000_000 && m.position() <= 200_000_000);
        assert_eq!(m.status(), "Playing");
        assert!(m.metadata().contains_key("xesam:artist"));
        assert!(Media::from(&Bridge::new("media", "none")).is_none());
        assert!(Media::from(&Bridge::new("media", "")).is_none());
    }
}
