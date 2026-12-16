//! The Mac's camera, as a camera in the guest. The Mac app writes each frame
//! into a file the guest maps read-only (see `share`), and the agent copies
//! it into a v4l2loopback device, `/dev/video63`, which Linux apps open as a
//! camera (see `v4l2`).
//!
//! The app sends its camera's name on the bridge, and the agent answers once
//! the device, the producer and the share are ready. The app then connects on
//! vsock port `underlay_proto::camera::PORT`, and the agent asks it for a
//! frame whenever a Linux app streams from the device. The rules are in
//! `machine`, and what they ask of the kernel is in `world`. One thread runs
//! them, and it is the only one that touches the camera. The agent's own
//! threads only queue a command and wake that thread, so they do not wait for
//! the camera, with one exception: a suspend waits up to a second for the
//! device to be blanked, so the Mac does not sleep on a picture. The answers
//! to the app go out through a thread of their own, so a host that stops
//! reading does not stop the camera.

mod machine;
mod share;
mod v4l2;
mod world;

use crate::desk::Desks;
use machine::Machine;
use share::Share;
use std::io;
use std::os::fd::{AsFd, AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::sync::OnceLock;
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender, channel};
use std::time::{Duration, Instant};
use underlay_proto::Bridge;
use underlay_proto::camera::{Answer, Config, PORT, TOPIC};
use v4l2::Producer;
use world::{AddError, Conn, Device, RemoveError, Usage, World};

/// How often the machine's tick runs while it wants one.
const TICK: Duration = Duration::from_secs(2);

/// How long a suspend waits for the camera thread. A stuck camera thread
/// then delays the Mac's sleep by this much, and does not prevent it.
const SUSPEND_WAIT: Duration = Duration::from_secs(1);

/// How long the camera thread waits after its poll fails, before it polls
/// again.
const POLL_RETRY: Duration = Duration::from_secs(1);

/// What the agent's other threads ask of the camera thread.
enum Command {
    Config(Config),
    /// The guest suspends. The camera thread sends on the sender once the
    /// machine has applied the suspend.
    Suspended(Sender<()>),
    Woke,
}

/// The way in from the agent's threads: the commands, and the eventfd that
/// wakes the camera thread's poll.
struct Front {
    commands: Sender<Command>,
    wake: OwnedFd,
}

static FRONT: OnceLock<Front> = OnceLock::new();

/// Starts the camera thread, and the thread that sends its answers to the
/// app. Until then the calls below do nothing.
pub fn start(desks: Desks) {
    let (commands, inbox) = channel();
    let wake = match eventfd() {
        Ok(fd) => fd,
        Err(e) => return eprintln!("camera: a wakeup descriptor: {e}"),
    };
    let Ok(thread_wake) = wake.try_clone() else {
        return eprintln!("camera: a wakeup descriptor: cannot be copied");
    };
    let (answers, outbox) = channel::<Answer>();
    // Sending takes the desks' lock and writes to the host, either of which
    // can block. This thread waits for that in the camera thread's place,
    // and sends the answers in the order the camera gave them. It ends when
    // the camera thread drops its sender.
    let sender = std::thread::Builder::new()
        .name("camera-answers".into())
        .spawn(move || {
            for answer in outbox {
                // The app asks again when the host comes back, so a lost
                // answer is not kept.
                let _ = desks.send(Bridge::new(TOPIC, answer.to_bytes()));
            }
        });
    if let Err(e) = sender {
        return eprintln!("starting the camera's answer thread: {e}");
    }
    let spawned = std::thread::Builder::new()
        .name("camera".into())
        .spawn(move || run(inbox, thread_wake, answers));
    match spawned {
        Ok(_) => {
            let _ = FRONT.set(Front { commands, wake });
        }
        Err(e) => eprintln!("starting the camera thread: {e}"),
    }
}

/// A bridge message that is the camera's: the app's config, which the camera
/// thread applies. False for any other topic.
pub fn from_mac(b: &Bridge) -> bool {
    if b.topic != TOPIC {
        return false;
    }
    match Config::from_bytes(&b.data) {
        Some(config) => {
            match &config {
                Config::Off => eprintln!("camera: the app turned sharing off"),
                Config::On { name } => eprintln!("camera: the app shares {name:?}"),
            }
            command(Command::Config(config));
        }
        None => eprintln!("camera: a config that cannot be read"),
    }
    true
}

/// The guest is suspending, and the host is about to be told. Returns once
/// the camera thread has applied the suspend, which closes the link and
/// blanks the device, or after [`SUSPEND_WAIT`], whichever is first.
/// Returns at once without a camera thread.
pub fn suspended() {
    let (done, applied) = channel();
    // When the command does not reach the camera thread, `done` is dropped
    // with it, and the wait below ends at once.
    command(Command::Suspended(done));
    if applied.recv_timeout(SUSPEND_WAIT) == Err(RecvTimeoutError::Timeout) {
        eprintln!("camera: the suspend was not applied within a second; the Mac may sleep on a picture");
    }
}

/// The Mac woke, or the host went away: the suspend has ended.
pub fn woke() {
    command(Command::Woke);
}

/// Hands a command to the camera thread and wakes it. Never waits.
fn command(cmd: Command) {
    let Some(front) = FRONT.get() else { return };
    if front.commands.send(cmd).is_err() {
        return eprintln!("camera: the camera thread has stopped");
    }
    let one = 1u64;
    // SAFETY: eventfd(2) takes one 8-byte counter value, and the descriptor
    // stays open as long as FRONT does.
    unsafe { libc::write(front.wake.as_raw_fd(), (&raw const one).cast(), size_of::<u64>()) };
}

/// An eventfd, a counter a write adds to and that is readable while it is not
/// zero.
fn eventfd() -> io::Result<OwnedFd> {
    // SAFETY: eventfd(2) with constant arguments; the descriptor is owned
    // right away.
    let fd = unsafe { libc::eventfd(0, libc::EFD_NONBLOCK | libc::EFD_CLOEXEC) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: fd is a new descriptor nothing else owns.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

/// What a descriptor in the poll is. A connection is named by its number, so
/// the camera never acts on a descriptor it no longer holds.
#[derive(Clone, Copy)]
enum Source {
    Wake,
    Producer(RawFd),
    Listener(RawFd),
    Conn(Conn),
}

/// The camera thread: one poll, then one call on the machine for each
/// readiness, and the tick when it is due.
fn run(inbox: Receiver<Command>, wake: OwnedFd, answers: Sender<Answer>) {
    let mut machine = Machine::new(Real {
        answers,
        share: None,
        producer: None,
        listener: None,
        conns: Vec::new(),
        next: 0,
    });
    let mut deadline: Option<Instant> = None;
    loop {
        let timeout = deadline.map_or(-1, |at| millis(at.saturating_duration_since(Instant::now())));
        let (mut fds, sources) = interest(&wake, machine.world());
        // SAFETY: fds holds fds.len() pollfds, which poll reads and fills in.
        let ready = unsafe { libc::poll(fds.as_mut_ptr(), fds.len() as libc::nfds_t, timeout) };
        if ready < 0 {
            let e = io::Error::last_os_error();
            if e.kind() != io::ErrorKind::Interrupted {
                // Ending here would leave the device and the share behind
                // and every later command unanswered, so wait and try again.
                eprintln!("camera: waiting for events: {e}");
                std::thread::sleep(POLL_RETRY);
            }
            continue;
        }
        for (fd, source) in fds.iter().zip(sources) {
            if fd.revents != 0 {
                act(&mut machine, &inbox, &wake, fd.revents, source);
            }
        }
        // The deadline moves only when the tick runs or the machine stops
        // wanting one, so other wakeups do not push it back.
        if deadline.is_some_and(|at| at <= Instant::now()) {
            machine.tick();
            deadline = None;
        }
        if !machine.wants_tick() {
            deadline = None;
        } else if deadline.is_none() {
            deadline = Some(Instant::now() + TICK);
        }
    }
}

/// The poll's timeout for `wait`, rounded up to a whole millisecond so that
/// the poll does not return before the deadline.
fn millis(wait: Duration) -> i32 {
    i32::try_from(wait.as_nanos().div_ceil(1_000_000)).unwrap_or(i32::MAX)
}

/// The descriptors to poll, and what each one is. The wakeup is first.
fn interest(wake: &OwnedFd, real: &Real) -> (Vec<libc::pollfd>, Vec<Source>) {
    let mut fds = Vec::new();
    let mut sources = Vec::new();
    let mut watch = |fd: RawFd, events: i16, source: Source| {
        fds.push(libc::pollfd { fd, events, revents: 0 });
        sources.push(source);
    };
    watch(wake.as_raw_fd(), libc::POLLIN, Source::Wake);
    if let Some(fd) = real.producer_fd() {
        // The producer is always writable, so only its usage events matter.
        watch(fd, libc::POLLPRI, Source::Producer(fd));
    }
    if let Some(fd) = real.listener_fd() {
        watch(fd, libc::POLLIN, Source::Listener(fd));
    }
    for (conn, fd) in &real.conns {
        watch(fd.as_raw_fd(), libc::POLLIN, Source::Conn(*conn));
    }
    (fds, sources)
}

/// Acts on one readiness. An earlier step may have changed what the camera
/// holds, so a descriptor is used only while the camera still holds it.
fn act(machine: &mut Machine<Real>, inbox: &Receiver<Command>, wake: &OwnedFd, revents: i16, source: Source) {
    match source {
        Source::Wake if revents & libc::POLLIN != 0 => {
            drain(wake);
            while let Ok(cmd) = inbox.try_recv() {
                apply(machine, cmd);
            }
        }
        Source::Producer(fd) if revents & libc::POLLPRI != 0 && machine.world().producer_fd() == Some(fd) => {
            machine.usage();
        }
        Source::Listener(fd) if revents & libc::POLLIN != 0 && machine.world().listener_fd() == Some(fd) => {
            accept(machine);
        }
        Source::Conn(conn) if revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) != 0 => {
            receive(machine, conn);
        }
        _ => {}
    }
}

/// Gives one command to the machine.
fn apply(machine: &mut Machine<Real>, cmd: Command) {
    match cmd {
        Command::Config(config) => machine.config(config),
        Command::Suspended(done) => {
            machine.suspended();
            let _ = done.send(());
        }
        Command::Woke => machine.woke(),
    }
}

/// Reads the eventfd's counter, which makes it unreadable again.
fn drain(wake: &OwnedFd) {
    let mut count = 0u64;
    // SAFETY: eventfd(2) reads its 8-byte counter into count.
    unsafe { libc::read(wake.as_raw_fd(), (&raw mut count).cast(), size_of::<u64>()) };
}

/// Takes every connection waiting on the listener. A peer that is not the
/// host is refused, as the exec port refuses one.
fn accept(machine: &mut Machine<Real>) {
    loop {
        let Some(listener) = machine.world().listener_fd() else {
            return;
        };
        // SAFETY: a zeroed sockaddr_vm for accept4 to fill, and its length.
        let mut addr: libc::sockaddr_vm = unsafe { std::mem::zeroed() };
        let mut len = size_of::<libc::sockaddr_vm>() as libc::socklen_t;
        // SAFETY: addr and len describe one sockaddr_vm, and the listener is
        // open because the camera holds it.
        let fd = unsafe {
            libc::accept4(
                listener,
                (&raw mut addr).cast(),
                &raw mut len,
                libc::SOCK_NONBLOCK | libc::SOCK_CLOEXEC,
            )
        };
        if fd < 0 {
            let e = io::Error::last_os_error();
            // Nothing else waits, or a signal came: the next poll says so.
            if !matches!(e.raw_os_error(), Some(libc::EAGAIN | libc::EINTR)) {
                eprintln!("camera: accepting a connection: {e}");
                std::thread::sleep(Duration::from_millis(200));
            }
            return;
        }
        // SAFETY: fd is the accepted descriptor, owned here alone.
        let fd = unsafe { OwnedFd::from_raw_fd(fd) };
        if addr.svm_cid != libc::VMADDR_CID_HOST {
            eprintln!(
                "camera: a connection from CID {} is not the host's; refused",
                addr.svm_cid
            );
            continue;
        }
        let conn = machine.world().adopt(fd);
        machine.connected(conn);
    }
}

/// Reads what the host sent on a connection, and gives it to the machine. The
/// end of the stream, or an error, closes the connection for the machine.
fn receive(machine: &mut Machine<Real>, conn: Conn) {
    let Some(fd) = machine.world().conn_fd(conn) else {
        return;
    };
    let mut buf = [0u8; 64];
    // SAFETY: buf is a live array of the length passed, and fd is a
    // connection the camera holds.
    let n = unsafe { libc::read(fd, buf.as_mut_ptr().cast(), buf.len()) };
    match usize::try_from(n) {
        Ok(0) => machine.closed(conn),
        Ok(n) => machine.received(conn, &buf[..n]),
        Err(_) => {
            let e = io::Error::last_os_error();
            if !matches!(e.raw_os_error(), Some(libc::EAGAIN | libc::EINTR)) {
                eprintln!("camera: reading from the host: {e}");
                machine.closed(conn);
            }
        }
    }
}

/// A listener on the camera port, for any peer. It and its connections are
/// non-blocking and close on exec.
fn listen_on_port() -> io::Result<OwnedFd> {
    // SAFETY: socket(2) with constant arguments; the descriptor is owned
    // right away.
    let fd = unsafe {
        libc::socket(
            libc::AF_VSOCK,
            libc::SOCK_STREAM | libc::SOCK_NONBLOCK | libc::SOCK_CLOEXEC,
            0,
        )
    };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: fd is a new descriptor nothing else owns.
    let fd = unsafe { OwnedFd::from_raw_fd(fd) };
    // SAFETY: a zeroed sockaddr_vm is valid; the fields are set below.
    let mut addr: libc::sockaddr_vm = unsafe { std::mem::zeroed() };
    addr.svm_family = libc::AF_VSOCK as libc::sa_family_t;
    addr.svm_cid = libc::VMADDR_CID_ANY;
    addr.svm_port = PORT;
    // SAFETY: addr is a sockaddr_vm of the size passed.
    let r = unsafe {
        libc::bind(
            fd.as_raw_fd(),
            (&raw const addr).cast(),
            size_of::<libc::sockaddr_vm>() as libc::socklen_t,
        )
    };
    // SAFETY: listen on the bound descriptor.
    if r != 0 || unsafe { libc::listen(fd.as_raw_fd(), 16) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(fd)
}

/// The camera's world: the share, the producer, the listener and the
/// connections, which the machine's rules drive. Each method does one thing
/// the rules ask for.
struct Real {
    /// The way to the thread that sends the answers to the app.
    answers: Sender<Answer>,
    share: Option<Share>,
    producer: Option<Producer>,
    listener: Option<OwnedFd>,
    conns: Vec<(Conn, OwnedFd)>,
    /// The number the next connection gets.
    next: u32,
}

impl Real {
    /// Keeps a connection the listener accepted, under the next number.
    fn adopt(&mut self, fd: OwnedFd) -> Conn {
        let conn = Conn(self.next);
        self.next += 1;
        self.conns.push((conn, fd));
        conn
    }

    fn conn_fd(&self, conn: Conn) -> Option<RawFd> {
        self.conns
            .iter()
            .find(|(c, _)| *c == conn)
            .map(|(_, fd)| fd.as_raw_fd())
    }

    fn listener_fd(&self) -> Option<RawFd> {
        self.listener.as_ref().map(AsRawFd::as_raw_fd)
    }

    fn producer_fd(&self) -> Option<RawFd> {
        self.producer.as_ref().map(|p| p.as_fd().as_raw_fd())
    }
}

impl World for Real {
    fn answer(&mut self, answer: Answer) {
        match &answer {
            Answer::Listening => eprintln!("camera: listening for the app"),
            Answer::Unavailable { reason } => eprintln!("camera: unavailable: {reason}"),
        }
        if self.answers.send(answer).is_err() {
            eprintln!("camera: the answer thread has stopped");
        }
    }

    fn open_share(&mut self) -> Result<(), String> {
        self.share = Some(Share::open()?);
        Ok(())
    }

    fn close_share(&mut self) {
        // The share is unmapped on drop, and unmounting fails while it is
        // still mapped.
        self.share = None;
        if let Err(e) = share::unmount() {
            eprintln!("camera: {e}");
        }
    }

    fn copy_frame(&mut self, sequence: u64) -> bool {
        self.share.as_mut().is_some_and(|s| s.copy_frame(sequence))
    }

    fn load_module(&mut self) -> Result<(), String> {
        v4l2::load_module()
    }

    fn unload_module_if_empty(&mut self) {
        v4l2::unload_module_if_empty();
    }

    fn query(&mut self, node: u32) -> Option<Device> {
        v4l2::query(node)
    }

    fn add(&mut self, label: &str) -> Result<u32, AddError> {
        v4l2::add(label)
    }

    fn remove(&mut self, node: u32) -> Result<(), RemoveError> {
        v4l2::remove(node)
    }

    fn set_max_openers(&mut self, openers: u32) -> bool {
        v4l2::set_max_openers(openers)
    }

    fn announce(&mut self) {
        v4l2::announce();
    }

    fn open_producer(&mut self) -> Result<(), String> {
        self.producer = Some(Producer::open()?);
        Ok(())
    }

    fn close_producer(&mut self) {
        self.producer = None;
    }

    fn write_black(&mut self) -> bool {
        self.producer.as_ref().is_some_and(|p| p.write_black())
    }

    fn write_frame(&mut self) -> bool {
        match (&self.producer, &self.share) {
            (Some(producer), Some(share)) => producer.write_frame(share.frame()),
            _ => false,
        }
    }

    fn usage_event(&mut self) -> Option<Usage> {
        self.producer.as_ref()?.usage_event()
    }

    fn listen(&mut self) -> Result<(), String> {
        if self.listener.is_none() {
            let listener = listen_on_port().map_err(|e| format!("listening on the camera port: {e}"))?;
            self.listener = Some(listener);
        }
        Ok(())
    }

    fn stop_listening(&mut self) {
        self.listener = None;
    }

    fn send(&mut self, conn: Conn, bytes: &[u8]) -> bool {
        let Some(fd) = self.conn_fd(conn) else { return false };
        // SAFETY: bytes is a live slice of the length passed, and fd is a
        // connection the camera holds.
        let n = unsafe { libc::send(fd, bytes.as_ptr().cast(), bytes.len(), libc::MSG_NOSIGNAL) };
        usize::try_from(n) == Ok(bytes.len())
    }

    fn close(&mut self, conn: Conn) {
        self.conns.retain(|(c, _)| *c != conn);
    }
}
