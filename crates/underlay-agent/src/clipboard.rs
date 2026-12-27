//! `underlay-agent clipboard`: the clipboard of one Wayland session, run by
//! the agent as the session's user (see `sessions`). It watches the
//! session's selection through KWin's data-control protocol and writes each
//! new copy to stdout as [`Clip`] chunks; the chunks it reads on stdin, the
//! Mac's copies, it makes the session's selection. No window, no focus:
//! data-control is how clipboard managers work.
//!
//! One representation per copy: a PNG if the copy has one, else UTF-8 text.
//! A selection this helper set itself carries [`OURS`] and is not sent
//! back.

use anyhow::{Context, Result, anyhow, bail};
use std::collections::HashMap;
use std::io::{Read, Write};
use std::os::fd::{AsFd, AsRawFd, OwnedFd};
use std::sync::Arc;
use std::time::{Duration, Instant};
use underlay_proto::agent::Msg;
use underlay_proto::clip::Assembler;
use underlay_proto::{Clip, Error};
use wayland_client::backend::ObjectId;
use wayland_client::globals::{GlobalListContents, registry_queue_init};
use wayland_client::protocol::{wl_registry, wl_seat};
use wayland_client::{Connection, Dispatch, Proxy, QueueHandle, event_created_child};
use wayland_protocols::ext::data_control::v1::client::{
    ext_data_control_device_v1::{self, ExtDataControlDeviceV1},
    ext_data_control_manager_v1::{self, ExtDataControlManagerV1},
    ext_data_control_offer_v1::{self, ExtDataControlOfferV1},
    ext_data_control_source_v1::{self, ExtDataControlSourceV1},
};

/// Marks a selection this helper made from the Mac's copy.
const OURS: &str = "application/x-underlay-from-host";
pub const TEXT: &str = "text/plain;charset=utf-8";
pub const PNG: &str = "image/png";
/// What text is offered as, for Wayland and X clients alike.
pub const TEXT_TYPES: [&str; 5] = [TEXT, "UTF8_STRING", "text/plain", "STRING", "TEXT"];
/// How long a copying client gets to hand over its data.
const READ_TIMEOUT: Duration = Duration::from_secs(3);

#[derive(Default)]
struct State {
    /// MIME types of offers announced and not yet destroyed.
    types: HashMap<ObjectId, Vec<String>>,
    /// The newest selection, to read after dispatching.
    selection: Option<ExtDataControlOfferV1>,
    /// What this helper's own selection holds, served on request.
    served: Option<(String, Arc<Vec<u8>>)>,
}

fn main_loop() -> Result<()> {
    let conn = Connection::connect_to_env().context("connecting to the Wayland compositor")?;
    let (globals, mut queue) = registry_queue_init::<State>(&conn).context("listing Wayland globals")?;
    let qh = queue.handle();
    let seat: wl_seat::WlSeat = globals.bind(&qh, 1..=1, ()).context("no seat")?;
    let manager: ExtDataControlManagerV1 = globals
        .bind(&qh, 1..=1, ())
        .map_err(|e| anyhow!("the compositor has no ext-data-control protocol: {e}"))?;
    let device = manager.get_data_device(&seat, &qh, ());
    let mut state = State::default();
    let mut input = Vec::new();
    let mut assembler = Assembler::default();
    let mut serial = 0u32;
    let stdin = std::io::stdin();
    loop {
        queue.dispatch_pending(&mut state)?;
        if let Some(offer) = state.selection.take() {
            let types = state.types.remove(&offer.id()).unwrap_or_default();
            if let Some((mime, data)) = read_selection(&conn, &offer, &types) {
                serial = serial.wrapping_add(1);
                send_up(serial, mime, &data)?;
            }
        }
        queue.flush()?;
        let Some(guard) = queue.prepare_read() else { continue };
        let mut fds = [
            libc::pollfd { fd: guard.connection_fd().as_raw_fd(), events: libc::POLLIN, revents: 0 },
            libc::pollfd { fd: stdin.as_fd().as_raw_fd(), events: libc::POLLIN, revents: 0 },
        ];
        // SAFETY: poll on two valid descriptors.
        if unsafe { libc::poll(fds.as_mut_ptr(), 2, -1) } < 0 {
            let e = std::io::Error::last_os_error();
            if e.kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            return Err(e.into());
        }
        if fds[0].revents != 0 {
            guard.read().context("reading from the compositor")?;
        } else {
            drop(guard);
        }
        if fds[1].revents != 0 {
            let mut chunk = [0u8; 64 * 1024];
            let n = stdin.lock().read(&mut chunk)?;
            if n == 0 {
                return Ok(()); // the agent went away
            }
            input.extend_from_slice(&chunk[..n]);
            loop {
                match Msg::decode(&input) {
                    Ok((m, len)) => {
                        input.drain(..len);
                        if let Msg::Clip(c) = m
                            && let Some((mime, data)) = assembler.feed(c)
                        {
                            set_selection(&manager, &device, &qh, &mut state, mime, data);
                        }
                    }
                    Err(Error::Short) => break,
                    Err(e) => bail!("bad message from the agent: {e}"),
                }
            }
        }
    }
}

/// The selection's bytes in the one type sent to the host, unless it is
/// this helper's own.
fn read_selection(conn: &Connection, offer: &ExtDataControlOfferV1, types: &[String]) -> Option<(&'static str, Vec<u8>)> {
    let has = |t: &str| types.iter().any(|x| x == t);
    let pick = if has(OURS) {
        None
    } else if has(PNG) {
        Some((PNG, PNG))
    } else {
        TEXT_TYPES.iter().find(|t| has(t)).map(|t| (TEXT, *t))
    };
    let result = pick.and_then(|(sent_as, asked)| {
        let (read, write) = pipe().ok()?;
        offer.receive(asked.into(), write.as_fd());
        drop(write);
        conn.flush().ok()?;
        match read_all(read) {
            Ok(data) => Some((sent_as, data)),
            Err(e) => {
                eprintln!("clipboard: reading the selection: {e:#}");
                None
            }
        }
    });
    offer.destroy();
    result
}

pub fn send_up(serial: u32, mime: &str, data: &[u8]) -> Result<()> {
    let mut out = Vec::new();
    for c in Clip::chunks(serial, mime, data) {
        Msg::Clip(c).encode(&mut out);
    }
    let mut stdout = std::io::stdout().lock();
    stdout.write_all(&out)?;
    stdout.flush()?;
    Ok(())
}

fn set_selection(
    manager: &ExtDataControlManagerV1,
    device: &ExtDataControlDeviceV1,
    qh: &QueueHandle<State>,
    state: &mut State,
    mime: String,
    data: Vec<u8>,
) {
    let types: Vec<&str> = if mime == TEXT { TEXT_TYPES.to_vec() } else { vec![mime.as_str()] };
    let source = manager.create_data_source(qh, ());
    for t in types.iter().chain([&OURS]) {
        source.offer((*t).into());
    }
    device.set_selection(Some(&source));
    state.served = Some((mime, Arc::new(data)));
}

/// Writes the served copy to a client that asked for it, off the event
/// loop: the client reads at its own pace.
fn serve(state: &State, fd: OwnedFd) {
    let Some((_, data)) = &state.served else { return };
    let data = data.clone();
    std::thread::spawn(move || {
        let _ = std::fs::File::from(fd).write_all(&data);
    });
}

fn pipe() -> std::io::Result<(OwnedFd, OwnedFd)> {
    let mut fds = [0; 2];
    // SAFETY: pipe2 into a two-element array; both descriptors are owned
    // right after.
    if unsafe { libc::pipe2(fds.as_mut_ptr(), libc::O_CLOEXEC) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    use std::os::fd::FromRawFd;
    // SAFETY: fresh descriptors from pipe2.
    Ok(unsafe { (OwnedFd::from_raw_fd(fds[0]), OwnedFd::from_raw_fd(fds[1])) })
}

/// Reads to the end, giving up after [`READ_TIMEOUT`] or past the largest
/// copy the host takes.
fn read_all(fd: OwnedFd) -> Result<Vec<u8>> {
    let deadline = Instant::now() + READ_TIMEOUT;
    let mut file = std::fs::File::from(fd);
    let mut data = Vec::new();
    let mut chunk = [0u8; 64 * 1024];
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            bail!("the copying client did not finish within {READ_TIMEOUT:?}");
        }
        let mut p = libc::pollfd { fd: file.as_raw_fd(), events: libc::POLLIN, revents: 0 };
        // SAFETY: poll on one valid descriptor.
        if unsafe { libc::poll(&mut p, 1, left.as_millis() as i32) } <= 0 {
            continue;
        }
        let n = file.read(&mut chunk)?;
        if n == 0 {
            return Ok(data);
        }
        data.extend_from_slice(&chunk[..n]);
        if data.len() > underlay_proto::clip::MAX_CLIP {
            bail!("the copy is over {} bytes", underlay_proto::clip::MAX_CLIP);
        }
    }
}

pub fn main() {
    if let Err(e) = main_loop() {
        eprintln!("clipboard: {e:#}");
        std::process::exit(1);
    }
}

impl Dispatch<wl_registry::WlRegistry, GlobalListContents> for State {
    fn event(
        _: &mut Self,
        _: &wl_registry::WlRegistry,
        _: wl_registry::Event,
        _: &GlobalListContents,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
    }
}

impl Dispatch<wl_seat::WlSeat, ()> for State {
    fn event(_: &mut Self, _: &wl_seat::WlSeat, _: wl_seat::Event, _: &(), _: &Connection, _: &QueueHandle<Self>) {}
}

impl Dispatch<ExtDataControlManagerV1, ()> for State {
    fn event(
        _: &mut Self,
        _: &ExtDataControlManagerV1,
        _: ext_data_control_manager_v1::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
    }
}

impl Dispatch<ExtDataControlDeviceV1, ()> for State {
    fn event(
        state: &mut Self,
        _: &ExtDataControlDeviceV1,
        event: ext_data_control_device_v1::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        use ext_data_control_device_v1::Event;
        match event {
            Event::DataOffer { id } => {
                state.types.insert(id.id(), Vec::new());
            }
            Event::Selection { id } => {
                // A selection not read yet is replaced by a newer one.
                if let Some(old) = state.selection.take() {
                    state.types.remove(&old.id());
                    old.destroy();
                }
                state.selection = id;
            }
            Event::PrimarySelection { id: Some(o) } => {
                state.types.remove(&o.id());
                o.destroy();
            }
            _ => {}
        }
    }

    event_created_child!(State, ExtDataControlDeviceV1, [
        ext_data_control_device_v1::EVT_DATA_OFFER_OPCODE => (ExtDataControlOfferV1, ()),
    ]);
}

impl Dispatch<ExtDataControlOfferV1, ()> for State {
    fn event(
        state: &mut Self,
        offer: &ExtDataControlOfferV1,
        event: ext_data_control_offer_v1::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        if let ext_data_control_offer_v1::Event::Offer { mime_type } = event {
            state.types.entry(offer.id()).or_default().push(mime_type);
        }
    }
}

impl Dispatch<ExtDataControlSourceV1, ()> for State {
    fn event(
        state: &mut Self,
        source: &ExtDataControlSourceV1,
        event: ext_data_control_source_v1::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        match event {
            ext_data_control_source_v1::Event::Send { fd, .. } => serve(state, fd),
            ext_data_control_source_v1::Event::Cancelled => source.destroy(),
            _ => {}
        }
    }
}
