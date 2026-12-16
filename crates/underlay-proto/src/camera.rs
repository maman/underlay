//! Camera sharing between the Mac and the guest: the constants both sides
//! agree on.
//!
//! The Mac app captures frames, and the agent in the guest feeds them to a
//! V4L2 device. Three programs read these names: `underlayd`, the guest
//! agent, and the Mac app, which mirrors them by hand in Swift. Change all
//! three together.
//!
//! Three parts carry the camera, each over a different channel:
//!
//! - **The bridge.** The app and the agent talk on the [`TOPIC`] topic of
//!   [`crate::Bridge`], which `underlayd` passes on as it is. The app sends
//!   a [`Config`], and the agent answers with an [`Answer`].
//! - **The link.** The app connects to the agent on vsock port [`PORT`].
//!   The app sends [`GREETING`] first, and the agent answers with the byte
//!   [`ACCEPTED`]. From then on the agent sends [`FRAME`] each time it wants
//!   a picture, and the app answers each one with the nine bytes of
//!   [`written`]: the byte [`WRITTEN`], then the sequence number of the
//!   frame it wrote.
//! - **The frame file.** The pixels do not cross the link. The app writes
//!   each frame into one file, [`FILE_NAME`], in the share [`SHARE_TAG`],
//!   which the guest maps read-only through virtio-fs. The file holds one
//!   I420 frame of [`WIDTH`] by [`HEIGHT`] at offset 0. Right after it, at
//!   [`SEQUENCE_OFFSET`], is the frame's sequence number as a little-endian
//!   `u64`, which is [`NO_FRAME`] while the file holds no picture.
//!
//! Everything is little-endian.

/// The agent's vsock port. Below 1024, so only root in the guest can bind it.
pub const PORT: u32 = 1005;

/// The bridge topic of the camera messages.
pub const TOPIC: &str = "camera";

/// App to agent, first on a link.
pub const GREETING: &[u8; 7] = b"ULCAM1\n";

/// Agent to app, once, after the greeting.
pub const ACCEPTED: u8 = 1;

/// Agent to app: write the next frame.
pub const FRAME: u8 = 2;

/// App to agent: the first byte of the answer to a [`FRAME`].
pub const WRITTEN: u8 = 3;

/// Length of the answer to a [`FRAME`]: [`WRITTEN`] and the sequence number.
pub const WRITTEN_LEN: usize = 9;

/// The sequence number of a frame file that holds no picture yet. Never
/// announced.
pub const NO_FRAME: u64 = 0;

/// Width of a frame in pixels.
pub const WIDTH: u32 = 1280;

/// Height of a frame in pixels.
pub const HEIGHT: u32 = 720;

/// Bytes of one I420 frame: the luma plane, then two quarter-size chroma
/// planes.
pub const FRAME_LEN: usize = WIDTH as usize * HEIGHT as usize * 3 / 2;

/// The virtio-fs tag of the share that holds the frame file.
pub const SHARE_TAG: &str = "underlay-camera";

/// The frame file's name in that share.
pub const FILE_NAME: &str = "frame";

/// The frame file's size: one of the guest's 2 MiB mapping units.
pub const FILE_LEN: u64 = 2 * 1024 * 1024;

/// Where the sequence number is in the frame file, right after the frame.
pub const SEQUENCE_OFFSET: usize = FRAME_LEN;

/// The size of the share's mapping window in the guest's address space.
pub const WINDOW_LEN: u64 = 8 * 1024 * 1024;

/// What the app asks of the agent: `off`, or `on`, a NUL byte, and the Mac
/// camera's name.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Config {
    /// Stop sharing the camera.
    Off,
    /// Share the Mac camera with this name.
    On {
        /// The Mac camera's name. An empty name does not decode.
        name: String,
    },
}

impl Config {
    /// The bridge data for this config.
    pub fn to_bytes(&self) -> Vec<u8> {
        match self {
            Config::Off => b"off".to_vec(),
            Config::On { name } => {
                let mut b = b"on\0".to_vec();
                b.extend_from_slice(name.as_bytes());
                b
            }
        }
    }

    /// Decodes bridge data, or `None` if it is not a config.
    pub fn from_bytes(b: &[u8]) -> Option<Config> {
        if b == b"off" {
            return Some(Config::Off);
        }
        let name = std::str::from_utf8(b.strip_prefix(b"on\0")?).ok()?;
        (!name.is_empty()).then(|| Config::On { name: name.to_owned() })
    }
}

/// The agent's answer to a [`Config`]: `listening`, or `unavailable`, a NUL
/// byte, and the reason.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Answer {
    /// The agent is ready to take the link on [`PORT`].
    Listening,
    /// The camera cannot be shared.
    Unavailable {
        /// Why, in words the app may show. May be empty.
        reason: String,
    },
}

impl Answer {
    /// The bridge data for this answer.
    pub fn to_bytes(&self) -> Vec<u8> {
        match self {
            Answer::Listening => b"listening".to_vec(),
            Answer::Unavailable { reason } => {
                let mut b = b"unavailable\0".to_vec();
                b.extend_from_slice(reason.as_bytes());
                b
            }
        }
    }

    /// Decodes bridge data, or `None` if it is not an answer.
    pub fn from_bytes(b: &[u8]) -> Option<Answer> {
        if b == b"listening" {
            return Some(Answer::Listening);
        }
        let reason = std::str::from_utf8(b.strip_prefix(b"unavailable\0")?).ok()?;
        Some(Answer::Unavailable {
            reason: reason.to_owned(),
        })
    }
}

/// The answer to a [`FRAME`] that wrote `sequence`: [`WRITTEN`], then the
/// number as 8 little-endian bytes.
pub fn written(sequence: u64) -> [u8; WRITTEN_LEN] {
    let mut b = [0; WRITTEN_LEN];
    b[0] = WRITTEN;
    b[1..].copy_from_slice(&sequence.to_le_bytes());
    b
}

/// The sequence number in an answer to a [`FRAME`]. `None` if the answer
/// does not start with [`WRITTEN`], or if it announces [`NO_FRAME`].
pub fn parse_written(b: &[u8; WRITTEN_LEN]) -> Option<u64> {
    if b[0] != WRITTEN {
        return None;
    }
    let sequence = u64::from_le_bytes(b[1..].try_into().unwrap());
    (sequence != NO_FRAME).then_some(sequence)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn layout_fits_the_frame_file() {
        assert_eq!(FRAME_LEN, 1_382_400);
        assert_eq!(FILE_LEN, 2_097_152);
        assert_eq!(SEQUENCE_OFFSET + 8, 1_382_408);
        assert_eq!(WINDOW_LEN, 8_388_608);
        assert_eq!(WINDOW_LEN % FILE_LEN, 0);
        const { assert!(PORT < 1024) };
    }

    #[test]
    fn config_round_trips() {
        assert_eq!(Config::Off.to_bytes(), b"off");
        assert_eq!(Config::from_bytes(b"off"), Some(Config::Off));
        let on = Config::On {
            name: "FaceTime HD Camera".into(),
        };
        assert_eq!(on.to_bytes(), b"on\0FaceTime HD Camera");
        assert_eq!(Config::from_bytes(&on.to_bytes()), Some(on));
        let accented = Config::On {
            name: "Cámara de iPhone".into(),
        };
        assert_eq!(Config::from_bytes(&accented.to_bytes()), Some(accented));
    }

    #[test]
    fn config_rejects_the_malformed() {
        let cases: [&[u8]; 7] = [b"", b"on", b"on\0", b"On\0x", b"off\0", b"offline", b"on\0\xff"];
        for b in cases {
            assert!(Config::from_bytes(b).is_none(), "{b:?}");
        }
    }

    #[test]
    fn answer_round_trips() {
        assert_eq!(Answer::Listening.to_bytes(), b"listening");
        assert_eq!(Answer::from_bytes(b"listening"), Some(Answer::Listening));
        let full = Answer::Unavailable {
            reason: "no v4l2loopback module".into(),
        };
        assert_eq!(Answer::from_bytes(&full.to_bytes()), Some(full));
        let empty = Answer::Unavailable { reason: String::new() };
        assert_eq!(empty.to_bytes(), b"unavailable\0");
        assert_eq!(Answer::from_bytes(&empty.to_bytes()), Some(empty));
    }

    #[test]
    fn answer_rejects_the_malformed() {
        let cases: [&[u8]; 4] = [b"", b"unavailable", b"listening\0", b"unavailable\0\xff"];
        for b in cases {
            assert!(Answer::from_bytes(b).is_none(), "{b:?}");
        }
    }

    #[test]
    fn written_carries_the_sequence() {
        assert_eq!(written(1), [3, 1, 0, 0, 0, 0, 0, 0, 0]);
        assert_eq!(written(0x0102030405060708), [3, 8, 7, 6, 5, 4, 3, 2, 1]);
        assert_eq!(parse_written(&written(1)), Some(1));
        assert_eq!(parse_written(&written(0x0102030405060708)), Some(0x0102030405060708));
        assert_eq!(parse_written(&[2, 1, 0, 0, 0, 0, 0, 0, 0]), None);
        assert_eq!(parse_written(&[3, 0, 0, 0, 0, 0, 0, 0, 0]), None);
    }
}
