//! The agent channel: `underlayd` and `underlay-agent` in the guest.
//!
//! What the guest cannot be told through a device: to power off whatever
//! holds the power key, and the time after the Mac slept (the guest's
//! counter stops while the Mac sleeps). The agent connects to the host on
//! vsock port [`PORT`]; libkrun hands the connection to a Unix socket
//! `underlayd` listens on. Each side sends [`Msg::Hello`] first. The agent
//! reconnects whenever the connection ends.
//!
//! Messages share the control channel's header: `u32` payload length,
//! `u16` kind, two reserved bytes; little-endian.

use crate::{Account, Bridge, Clip, Error, HEADER_LEN, Login, LoginStatus, MAX_PAYLOAD, Notch, Power, Prefs};

/// The vsock port the agent connects to on the host (CID 2).
pub const PORT: u32 = 1100;

/// The vsock port the guest asks for the Mac's time on before starting the
/// agent channel. It carries one [`Msg::SetTime`] and closes, so early boot
/// does not consume the account or saved login carried on [`PORT`].
pub const CLOCK_PORT: u32 = 1105;

/// Bumped whenever a message is added. Each side sends its own in its hello;
/// the host answers with the lower of the two, and both then speak that
/// version, so an older agent in an existing guest keeps working with a
/// newer host (and the other way round). Version 2 added [`Msg::Notch`],
/// version 3 [`Msg::Power`], version 4 [`Msg::Clip`], version 5
/// [`Msg::Prefs`], version 6 [`Msg::Account`], version 7 [`Msg::Sleep`]
/// and [`Msg::Suspended`], version 8 [`Msg::Ports`], version 9
/// [`Msg::Bridge`]. Version 10 creates TCP relays only after a host
/// explicitly requests localhost forwarding with `forward-v1`.
/// Version 11 supports draining and mounting live shares in PID 1’s namespace.
/// Version 12 adds a saved login credential ([`Msg::Login`]) and its answer
/// ([`Msg::LoginResult`]) for the display manager's PAM keyring modules.
pub const VERSION: u32 = 12;

/// The guest's TCP ports that something listens on, for the host to
/// forward its own localhost to. All of them each time.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Ports {
    /// The guest's address on the network the host gives it.
    pub addr: [u8; 4],
    /// The port a program in the guest listens on, which is the one to
    /// open on the Mac, and the port at `addr` that reaches it: the same,
    /// or the agent's relay for a program that listens on the guest's
    /// localhost alone.
    pub ports: Vec<(u16, u16)>,
}

impl Ports {
    pub fn to_bytes(&self) -> Vec<u8> {
        let mut out = self.addr.to_vec();
        for (port, target) in &self.ports {
            out.extend_from_slice(&port.to_le_bytes());
            out.extend_from_slice(&target.to_le_bytes());
        }
        out
    }

    pub fn from_bytes(b: &[u8]) -> Option<Ports> {
        if b.len() < 4 || !b.len().is_multiple_of(4) {
            return None;
        }
        let pair = |c: &[u8]| (u16::from_le_bytes([c[0], c[1]]), u16::from_le_bytes([c[2], c[3]]));
        Some(Ports {
            addr: [b[0], b[1], b[2], b[3]],
            ports: b[4..].chunks(4).map(pair).collect(),
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Msg {
    /// Both ways, first: `u32 version`.
    Hello { version: u32 },
    /// Host to guest: power off now, inhibitors or not. No payload.
    PowerOff,
    /// Host to guest: set the clock. `u64` nanoseconds since the Unix epoch.
    SetTime { unix_ns: u64 },
    /// Host to guest: the notch of one scanout's screen (see [`Notch`]);
    /// sent on connecting and whenever it changes.
    Notch(Notch),
    /// Host to guest: the Mac's mains and battery (see [`Power`]); sent on
    /// connecting and whenever they change.
    Power(Power),
    /// Both ways: a chunk of a copy to the clipboard (see [`Clip`]). The
    /// host sends the Mac's when the user comes to the guest; the agent
    /// sends the guest's whenever it changes.
    Clip(Clip),
    /// Host to guest: the Mac's settings the guest follows (see
    /// [`Prefs`]); sent on connecting and whenever one changes.
    Prefs(Prefs),
    /// Host to guest: the first account to make, if the guest has none
    /// (see [`Account`]); sent on connecting while the app has one.
    Account(Account),
    /// Host to guest: the Mac is about to sleep; suspend, as the desktop
    /// sees it, and answer [`Msg::Suspended`].
    Sleep,
    /// Guest to host: the guest is suspended, after [`Msg::Sleep`] or by
    /// itself, until the next [`Msg::SetTime`].
    Suspended,
    /// Guest to host: the ports something in the guest listens on (see
    /// [`Ports`]); sent on connecting and whenever they change.
    Ports(Ports),
    /// Both ways: a message between the agent and the app, which the host
    /// only carries (see [`Bridge`]).
    Bridge(Bridge),
    /// Host to guest: a saved Linux login credential to offer the display
    /// manager's autologin PAM stack; kept in memory and never logged.
    Login(Login),
    /// Guest to host: the result of validating and offering [`Msg::Login`].
    LoginResult(LoginStatus),
}

const HELLO: u16 = 1;
const POWER_OFF: u16 = 2;
const SET_TIME: u16 = 3;
const NOTCH: u16 = 4;
const POWER: u16 = 5;
const CLIP: u16 = 6;
const PREFS: u16 = 7;
const ACCOUNT: u16 = 8;
const SLEEP: u16 = 9;
const SUSPENDED: u16 = 10;
const PORTS: u16 = 11;
const BRIDGE: u16 = 12;
const LOGIN: u16 = 13;
const LOGIN_RESULT: u16 = 14;

impl Msg {
    /// The message's name, for logs that should not hold a copy's bytes.
    pub fn kind_name(&self) -> &'static str {
        match self {
            Msg::Hello { .. } => "hello",
            Msg::PowerOff => "power-off",
            Msg::SetTime { .. } => "set-time",
            Msg::Notch(_) => "notch",
            Msg::Power(_) => "power",
            Msg::Clip(_) => "clip",
            Msg::Prefs(_) => "prefs",
            Msg::Account(_) => "account",
            Msg::Sleep => "sleep",
            Msg::Suspended => "suspended",
            Msg::Ports(_) => "ports",
            Msg::Bridge(_) => "bridge",
            Msg::Login(_) => "login",
            Msg::LoginResult(_) => "login-result",
        }
    }

    /// Appends the encoded message to `out`.
    pub fn encode(&self, out: &mut Vec<u8>) {
        let notch;
        let power;
        let clip;
        let prefs;
        let account;
        let ports;
        let bridge;
        let login;
        let result;
        let (kind, payload): (u16, &[u8]) = match self {
            Msg::Hello { version } => (HELLO, &version.to_le_bytes()),
            Msg::PowerOff => (POWER_OFF, &[]),
            Msg::Sleep => (SLEEP, &[]),
            Msg::Suspended => (SUSPENDED, &[]),
            Msg::SetTime { unix_ns } => (SET_TIME, &unix_ns.to_le_bytes()),
            Msg::Notch(n) => {
                notch = n.to_bytes();
                (NOTCH, &notch)
            }
            Msg::Power(p) => {
                power = p.to_bytes();
                (POWER, &power)
            }
            Msg::Clip(c) => {
                clip = c.to_bytes();
                (CLIP, &clip)
            }
            Msg::Prefs(s) => {
                prefs = s.to_bytes();
                (PREFS, &prefs)
            }
            Msg::Account(a) => {
                account = a.to_bytes();
                (ACCOUNT, &account)
            }
            Msg::Ports(p) => {
                ports = p.to_bytes();
                (PORTS, &ports)
            }
            Msg::Bridge(b) => {
                bridge = b.to_bytes();
                (BRIDGE, &bridge)
            }
            Msg::Login(l) => {
                login = l.to_bytes();
                (LOGIN, &login)
            }
            Msg::LoginResult(s) => {
                result = s.to_u8();
                (LOGIN_RESULT, std::slice::from_ref(&result))
            }
        };
        out.extend_from_slice(&(payload.len() as u32).to_le_bytes());
        out.extend_from_slice(&kind.to_le_bytes());
        out.extend_from_slice(&[0, 0]);
        out.extend_from_slice(payload);
    }

    /// Decodes one message from the front of `buf`, returning it and the
    /// number of bytes it took. [`Error::Short`] means read more.
    pub fn decode(buf: &[u8]) -> Result<(Msg, usize), Error> {
        if buf.len() < HEADER_LEN {
            return Err(Error::Short);
        }
        let len = u32::from_le_bytes(buf[0..4].try_into().unwrap()) as usize;
        if len > MAX_PAYLOAD {
            return Err(Error::TooLong(len));
        }
        if buf.len() < HEADER_LEN + len {
            return Err(Error::Short);
        }
        let kind = u16::from_le_bytes([buf[4], buf[5]]);
        let p = &buf[HEADER_LEN..HEADER_LEN + len];
        let msg = match (kind, p.len()) {
            (HELLO, 4) => Msg::Hello {
                version: u32::from_le_bytes(p.try_into().unwrap()),
            },
            (POWER_OFF, 0) => Msg::PowerOff,
            (SET_TIME, 8) => Msg::SetTime {
                unix_ns: u64::from_le_bytes(p.try_into().unwrap()),
            },
            (NOTCH, _) if Notch::from_bytes(p).is_some() => Msg::Notch(Notch::from_bytes(p).unwrap()),
            (POWER, _) if Power::from_bytes(p).is_some() => Msg::Power(Power::from_bytes(p).unwrap()),
            (CLIP, _) => Msg::Clip(Clip::from_bytes(p).ok_or(Error::BadAgentPayload(kind))?),
            (PREFS, _) => Msg::Prefs(Prefs::from_bytes(p).ok_or(Error::BadAgentPayload(kind))?),
            (ACCOUNT, _) => Msg::Account(Account::from_bytes(p).ok_or(Error::BadAgentPayload(kind))?),
            (SLEEP, 0) => Msg::Sleep,
            (SUSPENDED, 0) => Msg::Suspended,
            (PORTS, _) => Msg::Ports(Ports::from_bytes(p).ok_or(Error::BadAgentPayload(kind))?),
            (BRIDGE, _) => Msg::Bridge(Bridge::from_bytes(p).ok_or(Error::BadAgentPayload(kind))?),
            (LOGIN, _) => Msg::Login(Login::from_bytes(p).ok_or(Error::BadAgentPayload(kind))?),
            (LOGIN_RESULT, 1) => Msg::LoginResult(LoginStatus::from_u8(p[0]).ok_or(Error::BadAgentPayload(kind))?),
            (HELLO | POWER_OFF | SET_TIME | NOTCH | POWER | SLEEP | SUSPENDED | LOGIN_RESULT, _) => {
                return Err(Error::BadAgentPayload(kind));
            }
            _ => return Err(Error::UnknownKind(kind)),
        };
        Ok((msg, HEADER_LEN + len))
    }
}

/// Encodes one [`Msg::Bridge`] frame straight into `out`, avoiding the
/// intermediate buffers of [`Msg::encode`]. Returns the frame's length.
pub fn encode_bridge_frame(topic: &str, data: &[u8], out: &mut [u8]) -> Option<usize> {
    let topic = topic.as_bytes();
    if topic.is_empty()
        || topic.len() > Bridge::MAX_TOPIC
        || !topic
            .iter()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || *c == b'-')
    {
        return None;
    }
    let payload = 1 + topic.len() + data.len();
    if payload > MAX_PAYLOAD {
        return None;
    }
    let total = HEADER_LEN + payload;
    if out.len() < total {
        return None;
    }
    out[0..4].copy_from_slice(&(payload as u32).to_le_bytes());
    out[4..6].copy_from_slice(&BRIDGE.to_le_bytes());
    out[6..8].fill(0);
    out[HEADER_LEN] = topic.len() as u8;
    out[HEADER_LEN + 1..HEADER_LEN + 1 + topic.len()].copy_from_slice(topic);
    out[HEADER_LEN + 1 + topic.len()..total].copy_from_slice(data);
    Some(total)
}

/// Reads a complete [`Msg::Bridge`] at the front of `buf` without allocating,
/// returning its topic, data and full frame length.
pub fn parse_bridge_frame(buf: &[u8]) -> Option<(&str, &[u8], usize)> {
    if buf.len() < HEADER_LEN {
        return None;
    }
    let len = u32::from_le_bytes(buf[0..4].try_into().ok()?) as usize;
    if len > MAX_PAYLOAD || len < 1 || buf.len() < HEADER_LEN + len {
        return None;
    }
    let kind = u16::from_le_bytes([buf[4], buf[5]]);
    if kind != BRIDGE {
        return None;
    }
    let p = &buf[HEADER_LEN..HEADER_LEN + len];
    let (&topic_len, rest) = p.split_first()?;
    let topic_len = topic_len as usize;
    if topic_len == 0 || topic_len > Bridge::MAX_TOPIC || rest.len() < topic_len {
        return None;
    }
    let topic = std::str::from_utf8(&rest[..topic_len]).ok()?;
    if !topic
        .bytes()
        .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-')
    {
        return None;
    }
    Some((topic, &rest[topic_len..], HEADER_LEN + len))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trips() {
        for m in [
            Msg::Hello { version: VERSION },
            Msg::Clip(Clip::chunks(4, "text/plain;charset=utf-8", "héllo".as_bytes())[0].clone()),
            Msg::PowerOff,
            Msg::Ports(Ports {
                addr: [192, 168, 127, 2],
                ports: vec![(3000, 3000), (8080, 41234)],
            }),
            Msg::Sleep,
            Msg::Suspended,
            Msg::Account(Account {
                name: "ada".into(),
                password: "pw".into(),
                autologin: false,
                desktop: crate::Desktop::Hyprland,
                host: "box".into(),
            }),
            Msg::Prefs(Prefs {
                timezone: Some("Europe/Berlin".into()),
                natural_scroll: Some(true),
            }),
            Msg::SetTime {
                unix_ns: 1_796_822_000_123_456_789,
            },
            Msg::Power(Power {
                ac_online: true,
                present: true,
                capacity: 50,
                ..Power::default()
            }),
            Msg::Login(Login {
                name: "ada".into(),
                password: "pw".into(),
            }),
            Msg::LoginResult(LoginStatus::Mismatch),
            Msg::Notch(Notch {
                scanout: 0,
                x: 1312,
                y: 0,
                width: 400,
                height: 74,
            }),
        ] {
            let mut buf = Vec::new();
            m.encode(&mut buf);
            buf.extend_from_slice(&[9, 9]);
            assert_eq!(Msg::decode(&buf), Ok((m, buf.len() - 2)));
            assert_eq!(Msg::decode(&buf[..buf.len() - 3]), Err(Error::Short));
        }
    }

    #[test]
    fn bridge_fast_frame_matches_full_codec() {
        let mut out = [0u8; 128];
        let n = encode_bridge_frame("active-app", b"org.kde.konsole", &mut out).unwrap();
        let mut expected = Vec::new();
        Msg::Bridge(Bridge::new("active-app", b"org.kde.konsole".to_vec())).encode(&mut expected);
        assert_eq!(&out[..n], expected.as_slice());
        assert_eq!(
            Msg::decode(&out[..n]),
            Ok((Msg::Bridge(Bridge::new("active-app", b"org.kde.konsole".to_vec())), n))
        );
        let (topic, data, total) = parse_bridge_frame(&out[..n]).unwrap();
        assert_eq!((topic, data, total), ("active-app", b"org.kde.konsole".as_slice(), n));
        assert_eq!(parse_bridge_frame(&out[..n - 1]), None);
        assert!(encode_bridge_frame("Bad", b"", &mut out).is_none());
    }

    #[test]
    fn rejects_a_bad_payload() {
        let mut buf = Vec::new();
        Msg::PowerOff.encode(&mut buf);
        buf[0] = 1;
        buf.push(0);
        assert_eq!(Msg::decode(&buf), Err(Error::BadAgentPayload(POWER_OFF)));
        let mut buf = Vec::new();
        Msg::Login(Login {
            name: "ada".into(),
            password: "pw".into(),
        })
        .encode(&mut buf);
        let last = buf.len() - 1;
        buf[last] = 0;
        assert_eq!(Msg::decode(&buf), Err(Error::BadAgentPayload(LOGIN)));
        let mut buf = Vec::new();
        Msg::LoginResult(LoginStatus::Ok).encode(&mut buf);
        buf[0] = 2;
        buf.push(0);
        assert_eq!(Msg::decode(&buf), Err(Error::BadAgentPayload(LOGIN_RESULT)));
    }
}
