//! The rules of camera sharing, as a state machine. [`Machine`] decides what
//! each input means and asks its [`World`] to do it. It never touches the
//! kernel, the share or the network itself, so the tests can check every
//! rule against a world that records the calls.
//!
//! Each public method is one input. Once its effects are done it asks for a
//! frame when one is due, so no frame is asked for before the rules that
//! come first have run.

use underlay_proto::camera::{ACCEPTED, Answer, Config, FRAME, GREETING, WRITTEN_LEN, parse_written};

use super::world::{ALONE, AddError, Conn, LABEL_MAX, NODE, OPENERS, RemoveError, Usage, World};

/// Where camera sharing stands.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Sharing {
    Off,
    /// Off, while another program still holds Underlay's device open. The
    /// tick removes the device once that program lets go.
    OffPending,
    On,
}

/// A connection whose greeting is not complete yet, with the bytes it sent.
struct Candidate {
    conn: Conn,
    sent: Vec<u8>,
}

/// A connection whose greeting was accepted. It carries the frame requests.
struct Link {
    conn: Conn,
    /// Whether a [`FRAME`] is outstanding on it.
    requested: bool,
    /// The bytes of the answer to that [`FRAME`] so far.
    answer: Vec<u8>,
}

/// The camera's state and rules. The camera thread owns one.
pub struct Machine<W: World> {
    world: W,
    sharing: Sharing,
    /// Whether the producer is open. Bring-up opens it before sharing is on,
    /// so a give-up after that must still close it.
    producer: bool,
    /// The device's label, while on.
    label: String,
    /// A label the device should take, not yet applied.
    rename: Option<String>,
    /// The number of the last usage event from the current producer.
    baseline: Option<u32>,
    /// Whether a Linux app streams. Only meaningful with a baseline.
    streaming: bool,
    candidate: Option<Candidate>,
    link: Option<Link>,
    suspended: bool,
    /// The name of an "on" that arrived while suspended.
    remembered: Option<String>,
}

impl<W: World> Machine<W> {
    pub fn new(world: W) -> Self {
        Machine {
            world,
            sharing: Sharing::Off,
            producer: false,
            label: String::new(),
            rename: None,
            baseline: None,
            streaming: false,
            candidate: None,
            link: None,
            suspended: false,
            remembered: None,
        }
    }

    pub fn world(&mut self) -> &mut W {
        &mut self.world
    }

    /// The app's configuration arrived on the bridge.
    pub fn config(&mut self, config: Config) {
        match config {
            Config::Off => {
                self.remembered = None;
                if let Err(reason) = self.teardown() {
                    self.world.answer(Answer::Unavailable { reason });
                }
            }
            Config::On { name } if self.suspended => self.remembered = Some(name),
            Config::On { name } => self.turn_on(name),
        }
        self.request();
    }

    /// The guest suspends.
    pub fn suspended(&mut self) {
        self.suspended = true;
        if self.sharing == Sharing::On {
            self.close_link();
            let step = self.blank();
            self.check(step);
        }
        self.request();
    }

    /// The Mac woke.
    pub fn woke(&mut self) {
        self.suspended = false;
        if let Some(name) = self.remembered.take() {
            self.config(Config::On { name });
        }
        self.request();
    }

    /// The world accepted a connection from the host on the camera port.
    pub fn connected(&mut self, conn: Conn) {
        if self.sharing != Sharing::On {
            self.world.close(conn);
        } else if let Some(old) = self.candidate.replace(Candidate { conn, sent: Vec::new() }) {
            self.world.close(old.conn);
        }
        self.request();
    }

    /// Bytes arrived on a connection.
    pub fn received(&mut self, conn: Conn, bytes: &[u8]) {
        if self.candidate.as_ref().is_some_and(|c| c.conn == conn) {
            self.greet(bytes);
        } else if self.link.as_ref().is_some_and(|l| l.conn == conn) {
            let step = self.read_answer(bytes);
            self.check(step);
        }
        self.request();
    }

    /// The other end closed a connection, or it failed.
    pub fn closed(&mut self, conn: Conn) {
        if self.candidate.as_ref().is_some_and(|c| c.conn == conn) {
            self.candidate = None;
            self.world.close(conn);
        } else if self.link.as_ref().is_some_and(|l| l.conn == conn) {
            let step = self.lose_link();
            self.check(step);
        }
        self.request();
    }

    /// The producer has usage events waiting.
    pub fn usage(&mut self) {
        while self.sharing == Sharing::On {
            let Some(event) = self.world.usage_event() else { break };
            let step = self.take_usage(event);
            self.check(step);
        }
        self.request();
    }

    /// Two seconds passed while `wants_tick` was true.
    pub fn tick(&mut self) {
        match self.sharing {
            Sharing::Off => {}
            Sharing::OffPending => self.sharing = self.remove_own(),
            Sharing::On => {
                let step = self.try_rename();
                self.check(step);
            }
        }
        self.request();
    }

    /// Whether the camera thread should call `tick` every two seconds.
    pub fn wants_tick(&self) -> bool {
        match self.sharing {
            Sharing::Off => false,
            Sharing::OffPending => true,
            Sharing::On => self.rename.is_some() && self.baseline.is_some() && !self.streaming,
        }
    }

    /// Turns sharing on under `name`, or renames the device it is on.
    fn turn_on(&mut self, name: String) {
        let label = label_of(&name);
        match self.sharing {
            Sharing::On => {
                self.rename = (label != self.label).then_some(label);
                let step = self.try_rename();
                self.check(step);
                if self.sharing == Sharing::On {
                    self.world.answer(Answer::Listening);
                }
            }
            Sharing::Off | Sharing::OffPending => match self.bring_up(label) {
                Ok(()) => self.world.answer(Answer::Listening),
                Err(reason) => self.give_up(reason),
            },
        }
    }

    /// Brings sharing up in the order the rules give. The first step that
    /// fails ends it, and its reason, which the world words for a person,
    /// goes to the app.
    fn bring_up(&mut self, label: String) -> Result<(), String> {
        self.world.open_share()?;
        self.world.load_module()?;
        self.rename = None;
        match self.world.query(NODE) {
            Some(device) if !device.is_underlays() => {
                return Err(format!("another loopback device is at /dev/video{NODE}"));
            }
            Some(device) => {
                if !self.world.set_max_openers(OPENERS) {
                    return Err(format!("/dev/video{NODE} refused its openers"));
                }
                self.rename = (device.label != label).then_some(label);
                self.label = device.label;
            }
            None => {
                self.add_device(&label)?;
                self.label = label;
            }
        }
        self.start_producer()?;
        self.blank()?;
        self.world.announce();
        self.world.listen()?;
        self.sharing = Sharing::On;
        Ok(())
    }

    /// Creates Underlay's device under `label` at [`NODE`]. If the driver
    /// puts it at another node, another driver holds [`NODE`]: that device is
    /// removed and the step fails.
    fn add_device(&mut self, label: &str) -> Result<(), String> {
        match self.world.add(label) {
            Ok(NODE) => Ok(()),
            Ok(node) => {
                let _ = self.world.remove(node);
                Err(format!("another driver holds /dev/video{NODE}"))
            }
            Err(AddError::Exists) => Err(format!("/dev/video{NODE} is taken")),
            Err(AddError::Other(e)) => Err(format!("creating the camera device: {e}")),
        }
    }

    fn start_producer(&mut self) -> Result<(), String> {
        self.world.open_producer()?;
        self.producer = true;
        self.baseline = None;
        self.streaming = false;
        Ok(())
    }

    fn stop_producer(&mut self) {
        self.world.close_producer();
        self.producer = false;
        self.baseline = None;
        self.streaming = false;
    }

    /// Writes two black frames, which overwrite both buffers of the device.
    /// Both are written even if the first fails.
    fn blank(&mut self) -> Result<(), String> {
        let first = self.world.write_black();
        let second = self.world.write_black();
        if first && second {
            Ok(())
        } else {
            Err("writing a black frame to the camera failed".into())
        }
    }

    /// Removes Underlay's device at [`NODE`] if it is there, and says where
    /// sharing stands. A device another program holds stays, and sharing is
    /// off pending until the tick can remove it.
    fn remove_own(&mut self) -> Sharing {
        let held = match self.world.query(NODE) {
            Some(device) if device.is_underlays() => {
                matches!(self.world.remove(NODE), Err(RemoveError::Busy))
            }
            _ => false,
        };
        if held {
            return Sharing::OffPending;
        }
        self.world.unload_module_if_empty();
        Sharing::Off
    }

    /// Turns sharing off: closes the connections, stops listening, and takes
    /// the producer and the share down. It runs in full even when sharing is
    /// already off, because an earlier run of the agent may have left a
    /// device behind.
    ///
    /// The device is blanked before the producer closes, and the error says
    /// it was not: a Linux app that holds the device may then still see the
    /// last picture. Everything else runs whatever the blanking did. With no
    /// producer open there is nothing to blank, which counts as blanked.
    fn teardown(&mut self) -> Result<(), String> {
        if let Some(candidate) = self.candidate.take() {
            self.world.close(candidate.conn);
        }
        self.close_link();
        self.world.stop_listening();
        let blanked = if self.producer {
            let blanked = self.blank();
            self.stop_producer();
            blanked
        } else {
            Ok(())
        };
        self.world.close_share();
        self.rename = None;
        self.sharing = self.remove_own();
        blanked
    }

    /// Gives the camera up: turns sharing off and tells the app why. The
    /// reason given is the one that made it give up, so a failed blanking
    /// on the way down is not a second answer.
    fn give_up(&mut self, reason: String) {
        let _ = self.teardown();
        self.world.answer(Answer::Unavailable { reason });
    }

    /// Gives up if a step failed.
    fn check(&mut self, step: Result<(), String>) {
        if let Err(reason) = step {
            self.give_up(reason);
        }
    }

    fn close_link(&mut self) {
        if let Some(link) = self.link.take() {
            self.world.close(link.conn);
        }
    }

    /// Closes the link and forgets it. A Linux app that was streaming then
    /// sees the device's last picture, so the picture is blanked.
    fn lose_link(&mut self) -> Result<(), String> {
        self.close_link();
        if self.baseline.is_some() && self.streaming {
            self.blank()
        } else {
            Ok(())
        }
    }

    /// Adds bytes to the candidate's greeting. A wrong greeting is closed. A
    /// complete one is sent [`ACCEPTED`] first, and only once that is sent
    /// does it replace the link, so a candidate that cannot take it costs
    /// only itself. Replacing the link does not blank: the device keeps its
    /// picture.
    fn greet(&mut self, bytes: &[u8]) {
        let Some(mut candidate) = self.candidate.take() else {
            return;
        };
        candidate.sent.extend_from_slice(bytes);
        if !GREETING.starts_with(&candidate.sent) {
            self.world.close(candidate.conn);
        } else if candidate.sent.len() < GREETING.len() {
            self.candidate = Some(candidate);
        } else if self.world.send(candidate.conn, &[ACCEPTED]) {
            self.close_link();
            self.link = Some(Link {
                conn: candidate.conn,
                requested: false,
                answer: Vec::new(),
            });
        } else {
            self.world.close(candidate.conn);
        }
    }

    /// Reads bytes from the link. Its answer to a frame request is
    /// [`WRITTEN_LEN`] bytes, and anything else the link sends loses it.
    fn read_answer(&mut self, bytes: &[u8]) -> Result<(), String> {
        let Some(link) = self.link.as_mut() else { return Ok(()) };
        if !link.requested {
            return self.lose_link();
        }
        link.answer.extend_from_slice(bytes);
        if link.answer.len() > WRITTEN_LEN {
            return self.lose_link();
        }
        if link.answer.len() < WRITTEN_LEN {
            return Ok(());
        }
        let answer: [u8; WRITTEN_LEN] = link.answer.as_slice().try_into().unwrap();
        link.answer.clear();
        link.requested = false;
        let Some(sequence) = parse_written(&answer) else {
            return self.lose_link();
        };
        if self.world.copy_frame(sequence) && !self.world.write_frame() {
            return self.lose_link();
        }
        Ok(())
    }

    /// Asks the app for a frame when one is due: sharing is on, the guest is
    /// awake, a Linux app streams from a known producer, and the link has no
    /// request outstanding.
    fn request(&mut self) {
        if self.sharing != Sharing::On || self.suspended || self.baseline.is_none() || !self.streaming {
            return;
        }
        let Some(link) = self.link.as_mut() else { return };
        if link.requested {
            return;
        }
        link.requested = true;
        let conn = link.conn;
        if !self.world.send(conn, &[FRAME]) {
            let step = self.lose_link();
            self.check(step);
        }
    }

    /// Takes one usage event. A missed event counts as a stream stop, and so
    /// does a stream that ends. Either one closes the link and blanks.
    fn take_usage(&mut self, event: Usage) -> Result<(), String> {
        if let Some(previous) = self.baseline {
            // Compared as wrapping `u32`, so the number after `u32::MAX` is 0.
            let in_order = event.sequence == previous.wrapping_add(1);
            if !in_order || (self.streaming && !event.streaming) {
                self.close_link();
                self.blank()?;
            }
        }
        self.baseline = Some(event.sequence);
        self.streaming = event.streaming;
        self.try_rename()
    }

    /// Renames the device once no Linux app streams. Lowering the openers to
    /// one is how to learn whether another program holds the device: the
    /// driver refuses while one does, and then nothing has changed.
    fn try_rename(&mut self) -> Result<(), String> {
        let Some(new) = self.rename.clone() else { return Ok(()) };
        if self.sharing != Sharing::On || self.baseline.is_none() || self.streaming {
            return Ok(());
        }
        if !self.world.set_max_openers(ALONE) {
            return Ok(());
        }
        self.stop_producer();
        match self.world.remove(NODE) {
            Ok(()) => {
                self.add_device(&new)?;
                self.label = new;
                self.rename = None;
                self.start_producer()?;
                self.blank()?;
                self.world.announce();
                Ok(())
            }
            Err(RemoveError::Busy) => {
                if !self.world.set_max_openers(OPENERS) {
                    return Err(format!("/dev/video{NODE} refused its openers"));
                }
                self.start_producer()?;
                self.blank()
            }
            Err(_) => Err("renaming the camera failed".into()),
        }
    }
}

/// The label of a camera name: the name without its control characters, cut
/// at a character boundary to what the driver keeps. The driver stops at a
/// NUL, so a longer label would never match the device's own.
fn label_of(name: &str) -> String {
    let mut label = String::new();
    for c in name.chars().filter(|c| !c.is_control()) {
        if label.len() + c.len_utf8() > LABEL_MAX {
            break;
        }
        label.push(c);
    }
    if label.is_empty() {
        "Underlay Camera".to_owned()
    } else {
        label
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::camera::world::Device;
    use std::collections::VecDeque;

    /// A world that records each call in `log` and answers as the test sets.
    struct Fake {
        log: Vec<String>,
        device: Option<Device>,
        share: Result<(), String>,
        add_answer: Result<u32, AddError>,
        remove_answer: Result<(), RemoveError>,
        openers_ok: bool,
        black_ok: bool,
        copy_ok: bool,
        /// Connections whose every send fails.
        send_fails: Vec<u32>,
        usages: VecDeque<Usage>,
    }

    impl Fake {
        fn new() -> Fake {
            Fake {
                log: Vec::new(),
                device: None,
                share: Ok(()),
                add_answer: Ok(NODE),
                remove_answer: Ok(()),
                openers_ok: true,
                black_ok: true,
                copy_ok: true,
                send_fails: Vec::new(),
                usages: VecDeque::new(),
            }
        }
    }

    impl World for Fake {
        fn answer(&mut self, answer: Answer) {
            self.log.push(format!("answer {answer:?}"));
        }
        fn open_share(&mut self) -> Result<(), String> {
            self.log.push("open_share".into());
            self.share.clone()
        }
        fn close_share(&mut self) {
            self.log.push("close_share".into());
        }
        fn copy_frame(&mut self, sequence: u64) -> bool {
            self.log.push(format!("copy_frame {sequence}"));
            self.copy_ok
        }
        fn load_module(&mut self) -> Result<(), String> {
            self.log.push("load_module".into());
            Ok(())
        }
        fn unload_module_if_empty(&mut self) {
            self.log.push("unload".into());
        }
        fn query(&mut self, node: u32) -> Option<Device> {
            self.log.push(format!("query {node}"));
            self.device.clone()
        }
        fn add(&mut self, label: &str) -> Result<u32, AddError> {
            self.log.push(format!("add {label}"));
            if self.add_answer == Ok(NODE) {
                self.device = Some(Device::underlays(label));
            }
            self.add_answer.clone()
        }
        fn remove(&mut self, node: u32) -> Result<(), RemoveError> {
            self.log.push(format!("remove {node}"));
            if self.remove_answer == Ok(()) {
                self.device = None;
            }
            self.remove_answer.clone()
        }
        fn set_max_openers(&mut self, openers: u32) -> bool {
            self.log.push(format!("openers {openers}"));
            self.openers_ok
        }
        fn announce(&mut self) {
            self.log.push("announce".into());
        }
        fn open_producer(&mut self) -> Result<(), String> {
            self.log.push("open_producer".into());
            Ok(())
        }
        fn close_producer(&mut self) {
            self.log.push("close_producer".into());
        }
        fn write_black(&mut self) -> bool {
            self.log.push("black".into());
            self.black_ok
        }
        fn write_frame(&mut self) -> bool {
            self.log.push("write_frame".into());
            true
        }
        fn usage_event(&mut self) -> Option<Usage> {
            self.usages.pop_front()
        }
        fn listen(&mut self) -> Result<(), String> {
            self.log.push("listen".into());
            Ok(())
        }
        fn stop_listening(&mut self) {
            self.log.push("stop_listening".into());
        }
        fn send(&mut self, conn: Conn, bytes: &[u8]) -> bool {
            self.log.push(format!("send {} {bytes:?}", conn.0));
            !self.send_fails.contains(&conn.0)
        }
        fn close(&mut self, conn: Conn) {
            self.log.push(format!("close {}", conn.0));
        }
    }

    fn machine() -> Machine<Fake> {
        Machine::new(Fake::new())
    }

    /// Sharing on under `name`, with the device made and the log cleared.
    fn on(name: &str) -> Machine<Fake> {
        let mut m = machine();
        m.config(Config::On { name: name.into() });
        calls(&mut m);
        m
    }

    /// The calls the world has had since the last call, in order.
    fn calls(m: &mut Machine<Fake>) -> Vec<String> {
        std::mem::take(&mut m.world().log)
    }

    /// Connects `conn` and sends the whole greeting, which makes it the link.
    fn link(m: &mut Machine<Fake>, conn: u32) {
        m.connected(Conn(conn));
        m.received(Conn(conn), GREETING);
    }

    /// The producer reports one usage event.
    fn report(m: &mut Machine<Fake>, sequence: u32, streaming: bool) {
        m.world().usages.push_back(Usage { sequence, streaming });
        m.usage();
    }

    #[test]
    fn case_01_bring_up_makes_the_steps_in_order() {
        let mut m = machine();
        m.config(Config::On {
            name: "FaceTime HD Camera".into(),
        });
        assert_eq!(
            calls(&mut m),
            [
                "open_share",
                "load_module",
                "query 63",
                "add FaceTime HD Camera",
                "open_producer",
                "black",
                "black",
                "announce",
                "listen",
                "answer Listening",
            ]
        );
    }

    #[test]
    fn case_02_failing_open_share_gives_up_without_adding() {
        let mut m = machine();
        m.world().share = Err("no share".into());
        m.config(Config::On { name: "Cam".into() });
        let log = calls(&mut m);
        assert_eq!(
            log[..5],
            ["open_share", "stop_listening", "close_share", "query 63", "unload"]
        );
        assert!(log[5].starts_with("answer Unavailable"));
        assert_eq!(log.len(), 6);
    }

    #[test]
    fn case_03_device_at_63_with_four_buffers_is_never_removed() {
        let mut m = machine();
        m.world().device = Some(Device {
            max_buffers: 4,
            ..Device::underlays("Cam")
        });
        m.config(Config::On { name: "Cam".into() });
        let log = calls(&mut m);
        assert_eq!(
            log[..7],
            [
                "open_share",
                "load_module",
                "query 63",
                "stop_listening",
                "close_share",
                "query 63",
                "unload"
            ]
        );
        assert!(log[7].starts_with("answer Unavailable"));
        assert_eq!(log.len(), 8);
        m.config(Config::Off);
        assert_eq!(calls(&mut m), ["stop_listening", "close_share", "query 63", "unload"]);
    }

    #[test]
    fn case_04_add_at_64_removes_it_and_gives_up() {
        let mut m = machine();
        m.world().add_answer = Ok(64);
        m.config(Config::On { name: "Cam".into() });
        let log = calls(&mut m);
        assert_eq!(
            log[..9],
            [
                "open_share",
                "load_module",
                "query 63",
                "add Cam",
                "remove 64",
                "stop_listening",
                "close_share",
                "query 63",
                "unload",
            ]
        );
        assert!(log[9].starts_with("answer Unavailable"));
        assert_eq!(log.len(), 10);
    }

    #[test]
    fn case_05_adopting_a_device_with_another_label_renames_it_later() {
        let mut m = machine();
        m.world().device = Some(Device::underlays("Old Name"));
        m.config(Config::On {
            name: "New Name".into(),
        });
        assert_eq!(
            calls(&mut m),
            [
                "open_share",
                "load_module",
                "query 63",
                "openers 10",
                "open_producer",
                "black",
                "black",
                "announce",
                "listen",
                "answer Listening",
            ]
        );
        report(&mut m, 1, false);
        assert_eq!(
            calls(&mut m),
            [
                "openers 1",
                "close_producer",
                "remove 63",
                "add New Name",
                "open_producer",
                "black",
                "black",
                "announce",
            ]
        );
    }

    #[test]
    fn case_06_no_frame_until_a_linux_app_streams() {
        let mut m = on("Cam");
        link(&mut m, 1);
        assert_eq!(calls(&mut m), ["send 1 [1]"]);
        report(&mut m, 5, true);
        assert_eq!(calls(&mut m), ["send 1 [2]"]);
    }

    #[test]
    fn case_07_frames_are_copied_written_and_requested_again() {
        let mut m = on("Cam");
        link(&mut m, 1);
        report(&mut m, 5, true);
        calls(&mut m);
        let answer = [3, 42, 0, 0, 0, 0, 0, 0, 0];
        m.received(Conn(1), &answer[..4]);
        assert!(calls(&mut m).is_empty());
        m.received(Conn(1), &answer[4..]);
        assert_eq!(calls(&mut m), ["copy_frame 42", "write_frame", "send 1 [2]"]);
        m.world().copy_ok = false;
        m.received(Conn(1), &[3, 43, 0, 0, 0, 0, 0, 0, 0]);
        assert_eq!(calls(&mut m), ["copy_frame 43", "send 1 [2]"]);
    }

    #[test]
    fn case_08_in_order_stop_closes_link_and_blacks() {
        let mut m = on("Cam");
        link(&mut m, 1);
        report(&mut m, 5, true);
        calls(&mut m);
        report(&mut m, 6, false);
        assert_eq!(calls(&mut m), ["close 1", "black", "black"]);
        m.closed(Conn(1));
        assert!(calls(&mut m).is_empty());
    }

    #[test]
    fn case_09_skipped_event_closes_link_and_new_link_gets_frame_at_once() {
        let mut m = on("Cam");
        link(&mut m, 1);
        report(&mut m, 5, true);
        calls(&mut m);
        report(&mut m, 7, true);
        assert_eq!(calls(&mut m), ["close 1", "black", "black"]);
        link(&mut m, 2);
        assert_eq!(calls(&mut m), ["send 2 [1]", "send 2 [2]"]);
    }

    #[test]
    fn case_10_wrapping_sequence_is_in_order() {
        let mut m = on("Cam");
        link(&mut m, 1);
        calls(&mut m);
        report(&mut m, u32::MAX, true);
        assert_eq!(calls(&mut m), ["send 1 [2]"]);
        report(&mut m, 0, true);
        assert!(calls(&mut m).is_empty());
    }

    #[test]
    fn case_11_greeting_in_two_pieces_is_accepted_once_complete() {
        let mut m = on("Cam");
        m.connected(Conn(1));
        m.received(Conn(1), &GREETING[..3]);
        assert!(calls(&mut m).is_empty());
        m.received(Conn(1), &GREETING[3..]);
        assert_eq!(calls(&mut m), ["send 1 [1]"]);
        report(&mut m, 5, true);
        assert_eq!(calls(&mut m), ["send 1 [2]"]);
    }

    #[test]
    fn case_11_second_candidate_replaces_the_first_and_greeting_replaces_link_unblacked() {
        let mut m = on("Cam");
        link(&mut m, 1);
        report(&mut m, 5, true);
        calls(&mut m);
        m.connected(Conn(2));
        m.received(Conn(2), b"ULC");
        assert!(calls(&mut m).is_empty());
        m.connected(Conn(3));
        assert_eq!(calls(&mut m), ["close 2"]);
        m.received(Conn(3), GREETING);
        assert_eq!(calls(&mut m), ["send 3 [1]", "close 1", "send 3 [2]"]);
    }

    #[test]
    fn case_11_a_candidate_that_cannot_take_accepted_leaves_the_link() {
        let mut m = on("Cam");
        link(&mut m, 1);
        report(&mut m, 5, true);
        calls(&mut m);
        m.world().send_fails.push(2);
        m.connected(Conn(2));
        m.received(Conn(2), GREETING);
        // Only the candidate goes: link 1 is neither closed nor blanked.
        assert_eq!(calls(&mut m), ["send 2 [1]", "close 2"]);
        // Link 1 still carries the stream: its answer is written and the
        // next frame is asked of it.
        m.received(Conn(1), &[3, 42, 0, 0, 0, 0, 0, 0, 0]);
        assert_eq!(calls(&mut m), ["copy_frame 42", "write_frame", "send 1 [2]"]);
    }

    #[test]
    fn case_11_wrong_greeting_is_closed() {
        let mut m = on("Cam");
        m.connected(Conn(4));
        m.received(Conn(4), b"XLCAM1\n");
        assert_eq!(calls(&mut m), ["close 4"]);
        m.connected(Conn(5));
        m.received(Conn(5), b"ULCAM1\nX");
        assert_eq!(calls(&mut m), ["close 5"]);
    }

    #[test]
    fn case_12_off_held_by_another_program_waits_for_the_tick() {
        let mut m = on("Cam");
        m.world().remove_answer = Err(RemoveError::Busy);
        m.config(Config::Off);
        assert_eq!(
            calls(&mut m),
            [
                "stop_listening",
                "black",
                "black",
                "close_producer",
                "close_share",
                "query 63",
                "remove 63"
            ]
        );
        assert!(m.wants_tick());
        m.tick();
        assert_eq!(calls(&mut m), ["query 63", "remove 63"]);
        assert!(m.wants_tick());
        m.world().remove_answer = Ok(());
        m.tick();
        assert_eq!(calls(&mut m), ["query 63", "remove 63", "unload"]);
        assert!(!m.wants_tick());
    }

    #[test]
    fn case_13_rename_applies_at_once_when_idle() {
        let mut m = on("Old");
        report(&mut m, 1, false);
        calls(&mut m);
        m.config(Config::On { name: "New".into() });
        assert_eq!(
            calls(&mut m),
            [
                "openers 1",
                "close_producer",
                "remove 63",
                "add New",
                "open_producer",
                "black",
                "black",
                "announce",
                "answer Listening",
            ]
        );
    }

    #[test]
    fn case_13_rename_stays_pending_when_openers_are_refused() {
        let mut m = on("Old");
        report(&mut m, 1, false);
        calls(&mut m);
        m.world().openers_ok = false;
        m.config(Config::On { name: "New".into() });
        assert_eq!(calls(&mut m), ["openers 1", "answer Listening"]);
        assert!(m.wants_tick());
    }

    #[test]
    fn case_13_rename_waits_for_the_stream_to_stop() {
        let mut m = on("Old");
        report(&mut m, 1, true);
        calls(&mut m);
        m.config(Config::On { name: "New".into() });
        assert_eq!(calls(&mut m), ["answer Listening"]);
        report(&mut m, 2, false);
        assert_eq!(
            calls(&mut m),
            [
                "black",
                "black",
                "openers 1",
                "close_producer",
                "remove 63",
                "add New",
                "open_producer",
                "black",
                "black",
                "announce",
            ]
        );
    }

    #[test]
    fn case_13_busy_rename_stays_pending_until_it_can_run() {
        let mut m = on("Old");
        report(&mut m, 1, false);
        calls(&mut m);
        m.world().remove_answer = Err(RemoveError::Busy);
        m.config(Config::On { name: "New".into() });
        assert_eq!(
            calls(&mut m),
            [
                "openers 1",
                "close_producer",
                "remove 63",
                "openers 10",
                "open_producer",
                "black",
                "black",
                "answer Listening",
            ]
        );
        m.world().openers_ok = false;
        report(&mut m, 1, false);
        assert_eq!(calls(&mut m), ["openers 1"]);
        assert!(m.wants_tick());
    }

    #[test]
    fn a_new_producer_starts_without_a_baseline() {
        let mut m = on("Old");
        link(&mut m, 1);
        report(&mut m, 7, false);
        m.config(Config::On { name: "New".into() });
        calls(&mut m);
        // The renamed device has a new producer, whose first event has a
        // number of its own: it is the baseline, not a gap, so the link
        // stays and carries the request.
        report(&mut m, 1, true);
        assert_eq!(calls(&mut m), ["send 1 [2]"]);
    }

    #[test]
    fn case_14_suspend_blacks_and_defers_on_until_wake() {
        let mut m = on("Cam");
        link(&mut m, 1);
        report(&mut m, 5, true);
        calls(&mut m);
        m.suspended();
        assert_eq!(calls(&mut m), ["close 1", "black", "black"]);
        m.config(Config::On { name: "Cam".into() });
        assert!(calls(&mut m).is_empty());
        link(&mut m, 2);
        assert_eq!(calls(&mut m), ["send 2 [1]"]);
        m.woke();
        assert_eq!(calls(&mut m), ["answer Listening", "send 2 [2]"]);
    }

    #[test]
    fn case_15_bytes_without_a_request_close_the_link() {
        let mut m = on("Cam");
        link(&mut m, 1);
        calls(&mut m);
        m.received(Conn(1), &[3]);
        assert_eq!(calls(&mut m), ["close 1"]);
    }

    #[test]
    fn case_15_an_answer_not_starting_with_written_closes_the_link() {
        let mut m = on("Cam");
        link(&mut m, 1);
        report(&mut m, 5, true);
        calls(&mut m);
        m.received(Conn(1), &[2, 42, 0, 0, 0, 0, 0, 0, 0]);
        assert_eq!(calls(&mut m), ["close 1", "black", "black"]);
    }

    #[test]
    fn a_link_lost_during_a_stream_blacks_and_one_lost_before_it_does_not() {
        let mut m = on("Cam");
        link(&mut m, 1);
        m.closed(Conn(1));
        assert_eq!(calls(&mut m), ["send 1 [1]", "close 1"]);
        link(&mut m, 2);
        report(&mut m, 5, true);
        calls(&mut m);
        m.closed(Conn(2));
        assert_eq!(calls(&mut m), ["close 2", "black", "black"]);
    }

    #[test]
    fn case_16_black_failure_during_bring_up_gives_up_with_sharing_off() {
        let mut m = machine();
        m.world().black_ok = false;
        m.config(Config::On { name: "Cam".into() });
        let log = calls(&mut m);
        assert_eq!(
            log[..15],
            [
                "open_share",
                "load_module",
                "query 63",
                "add Cam",
                "open_producer",
                "black",
                "black",
                "stop_listening",
                "black",
                "black",
                "close_producer",
                "close_share",
                "query 63",
                "remove 63",
                "unload",
            ]
        );
        assert!(log[15].starts_with("answer Unavailable"));
        assert_eq!(log.len(), 16);
        assert!(!m.wants_tick());
    }

    #[test]
    fn case_16_black_failure_while_turning_off_still_tears_down_and_says_so() {
        let mut m = on("Cam");
        link(&mut m, 1);
        report(&mut m, 5, true);
        calls(&mut m);
        m.world().black_ok = false;
        m.config(Config::Off);
        let log = calls(&mut m);
        assert_eq!(
            log[..10],
            [
                "close 1",
                "stop_listening",
                "black",
                "black",
                "close_producer",
                "close_share",
                "query 63",
                "remove 63",
                "unload",
                "answer Unavailable { reason: \"writing a black frame to the camera failed\" }",
            ]
        );
        assert_eq!(log.len(), 10);
        assert!(!m.wants_tick());
    }

    #[test]
    fn case_16_black_failure_during_a_give_up_answers_once() {
        let mut m = on("Cam");
        link(&mut m, 1);
        report(&mut m, 5, true);
        calls(&mut m);
        m.world().black_ok = false;
        // The stream stops, the blanking fails, and the camera gives up; the
        // teardown's blanking fails as well.
        report(&mut m, 6, false);
        let log = calls(&mut m);
        assert_eq!(
            log[..11],
            [
                "close 1",
                "black",
                "black",
                "stop_listening",
                "black",
                "black",
                "close_producer",
                "close_share",
                "query 63",
                "remove 63",
                "unload",
            ]
        );
        assert_eq!(log.iter().filter(|c| c.starts_with("answer")).count(), 1);
        assert!(log[11].starts_with("answer Unavailable"));
        assert_eq!(log.len(), 12);
    }

    #[test]
    fn case_17_label_cuts_at_a_character_boundary() {
        let mut m = machine();
        // Byte 31 falls inside the two-byte "é", which does not fit whole.
        let name = format!("{}é{}", "a".repeat(30), "b".repeat(8));
        assert_eq!(name.len(), 40);
        m.config(Config::On { name });
        assert!(calls(&mut m).contains(&format!("add {}", "a".repeat(30))));
    }

    #[test]
    fn case_17_controls_are_dropped_and_an_empty_label_gets_the_default() {
        let mut m = machine();
        m.config(Config::On {
            name: "Cam\0era".into(),
        });
        assert!(calls(&mut m).contains(&"add Camera".to_string()));
        let mut m = machine();
        m.config(Config::On { name: "\u{1}\0".into() });
        assert!(calls(&mut m).contains(&"add Underlay Camera".to_string()));
    }
}
