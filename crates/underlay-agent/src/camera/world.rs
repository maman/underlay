//! What the camera's rules ask of the machine around them. The rules, in
//! `machine`, decide; a [`World`] does. The agent's world drives the
//! kernel, and the tests' world records what was asked and answers as the
//! test says, so every rule is checked without a camera or a module.

use underlay_proto::camera::{Answer, HEIGHT, WIDTH};

/// The loopback node reserved for Underlay: `/dev/video63`.
pub const NODE: u32 = 63;

/// The buffers of Underlay's device: two, so two black frames overwrite
/// every picture in it.
pub const BUFFERS: i32 = 2;

/// How many programs may hold the device open, the driver's default. The
/// rules lower it to [`ALONE`] only to learn whether anyone else does.
pub const OPENERS: u32 = 10;

/// The limit that only the agent's own producer fits under.
pub const ALONE: u32 = 1;

/// The longest name the driver keeps, in bytes: its `card_label` holds 32
/// with the NUL.
pub const LABEL_MAX: usize = 31;

/// One connection from the host on the camera port, numbered by the world
/// that accepted it. A number is not used again.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Conn(pub u32);

/// What the driver says of a loopback device: the fields a device keeps
/// from its creation, and its name.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Device {
    pub label: String,
    pub min_width: u32,
    pub max_width: u32,
    pub min_height: u32,
    pub max_height: u32,
    pub max_buffers: i32,
    pub announce_all_caps: bool,
}

impl Device {
    /// The device [`World::add`] creates under `label`.
    pub fn underlays(label: &str) -> Device {
        Device {
            label: label.to_owned(),
            min_width: WIDTH,
            max_width: WIDTH,
            min_height: HEIGHT,
            max_height: HEIGHT,
            max_buffers: BUFFERS,
            announce_all_caps: false,
        }
    }

    /// Whether this is a device of Underlay's configuration, whatever its
    /// name: the agent adopts and removes only such a device.
    pub fn is_underlays(&self) -> bool {
        *self == Device::underlays(&self.label)
    }
}

/// Why [`World::add`] created no device.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AddError {
    /// The driver's place for [`NODE`] is taken (`EEXIST`).
    Exists,
    Other(String),
}

/// Why [`World::remove`] removed no device.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RemoveError {
    /// A program holds the device open (`EBUSY`).
    Busy,
    /// No loopback device is at that node, or the module is not loaded.
    Gone,
    Other(String),
}

/// One usage event of the producer: the number Linux gave it, and whether
/// a Linux app holds the capture stream.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Usage {
    pub sequence: u32,
    pub streaming: bool,
}

/// Everything the rules have done for them. No call blocks, and each does
/// one thing; the order and the meaning are the rules'.
pub trait World {
    /// Sends the agent's answer to the app, on the bridge.
    fn answer(&mut self, answer: Answer);

    /// Mounts the camera share read-only with `dax=always`, checks the
    /// parent directory, the mount and the frame file, and maps the file.
    /// A mount already there is reused when it passes the check, and
    /// replaced when it does not. The error is in words the app may show.
    fn open_share(&mut self) -> Result<(), String>;

    /// Unmaps the frame file and unmounts the share. Nothing if neither
    /// is there.
    fn close_share(&mut self);

    /// Copies the frame out of the mapping into the world's own buffer.
    /// True only when the file held `sequence` before the copy and after
    /// it; [`World::write_frame`] writes that copy.
    fn copy_frame(&mut self, sequence: u64) -> bool;

    /// Loads the module with no device of its own. Nothing if it is
    /// loaded.
    fn load_module(&mut self) -> Result<(), String>;

    /// Unloads the module, unless a loopback device is left or the scan
    /// cannot tell. Nothing if it is not loaded.
    fn unload_module_if_empty(&mut self);

    /// The loopback device at `node`. `None` if there is none, or the
    /// module is not loaded.
    fn query(&mut self, node: u32) -> Option<Device>;

    /// Creates [`Device::underlays`] of `label` at [`NODE`], with
    /// [`OPENERS`]. Returns the node the kernel gave it, which is another
    /// when a different driver holds [`NODE`].
    fn add(&mut self, label: &str) -> Result<u32, AddError>;

    /// Removes the loopback device at `node`.
    fn remove(&mut self, node: u32) -> Result<(), RemoveError>;

    /// Sets how many programs may hold the device at [`NODE`] open. False
    /// if the driver refuses, which it does when more hold it already.
    fn set_max_openers(&mut self, openers: u32) -> bool;

    /// Has udev look at the device at [`NODE`] again.
    fn announce(&mut self);

    /// Opens the device at [`NODE`] as its producer, sets the format and
    /// the rate, and subscribes to the usage event with its current value
    /// sent first. On an error nothing stays open.
    fn open_producer(&mut self) -> Result<(), String>;

    /// Closes the producer. Nothing if it is not open.
    fn close_producer(&mut self);

    /// Writes one black frame into the device. False if it was not
    /// written whole.
    fn write_black(&mut self) -> bool;

    /// Writes the frame [`World::copy_frame`] last copied into the
    /// device. False if it was not written whole.
    fn write_frame(&mut self) -> bool;

    /// The producer's next usage event, or `None` when none waits.
    fn usage_event(&mut self) -> Option<Usage>;

    /// Listens on the camera port. Nothing if it listens already.
    fn listen(&mut self) -> Result<(), String>;

    /// Stops listening. Connections already accepted stay.
    fn stop_listening(&mut self);

    /// Sends `bytes` on a connection. False if it did not take them all;
    /// the rules then close it.
    fn send(&mut self, conn: Conn, bytes: &[u8]) -> bool;

    /// Closes a connection. The world reports nothing more of it.
    fn close(&mut self, conn: Conn);
}
