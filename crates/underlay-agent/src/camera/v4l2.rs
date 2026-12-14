//! Everything that talks to the v4l2loopback driver: the module, its
//! control device, the device's sysfs files, and the producer that writes
//! frames into `/dev/video63`. The rules in `machine` decide, and the
//! world in `world` calls these functions to carry the decisions out.
//!
//! The structs and numbers are the driver's, as the v4l2loopback 0.15.4
//! source and the kernel's `videodev2.h` define them. The sizes are checked
//! at build time, so a wrong layout does not build.

use super::world::{AddError, BUFFERS, Device, LABEL_MAX, NODE, OPENERS, RemoveError, Usage};
use std::fs::{self, File, OpenOptions};
use std::io;
use std::os::fd::{AsFd, AsRawFd, BorrowedFd};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use std::process::Command;
use underlay_proto::camera::{FRAME_LEN, HEIGHT, WIDTH};

const MODULE: &str = "v4l2loopback";
const CONTROL: &str = "/dev/v4l2loopback";
const DRIVER_NAME: &str = "v4l2 loopback";

fn node_path() -> String {
    format!("/dev/video{NODE}")
}

/// A file of the device's sysfs directory, such as `max_openers`.
fn sysfs(name: &str) -> String {
    format!("/sys/class/video4linux/video{NODE}/{name}")
}

const IOC_WRITE: u32 = 1;
const IOC_READ: u32 = 2;

/// A request number as Linux's `_IOC` macro packs it: the direction, the
/// size of the argument, the magic byte and the command.
const fn ioc(dir: u32, magic: u8, nr: u8, size: usize) -> libc::Ioctl {
    ((dir << 30) | ((size as u32) << 16) | ((magic as u32) << 8) | nr as u32) as libc::Ioctl
}

const CTL_ADD: libc::Ioctl = ioc(IOC_WRITE, b'~', 1, size_of::<LoopbackConfig>());
/// Takes the node number itself as its argument, not a pointer.
const CTL_REMOVE: libc::Ioctl = ioc(IOC_WRITE, b'~', 2, size_of::<u32>());
const CTL_QUERY: libc::Ioctl = ioc(IOC_READ | IOC_WRITE, b'~', 3, size_of::<LoopbackConfig>());
const VIDIOC_QUERYCAP: libc::Ioctl = ioc(IOC_READ, b'V', 0, size_of::<Capability>());
const VIDIOC_S_FMT: libc::Ioctl = ioc(IOC_READ | IOC_WRITE, b'V', 5, size_of::<Format>());
const VIDIOC_S_PARM: libc::Ioctl = ioc(IOC_READ | IOC_WRITE, b'V', 22, size_of::<StreamParm>());
const VIDIOC_DQEVENT: libc::Ioctl = ioc(IOC_READ, b'V', 89, size_of::<Event>());
const VIDIOC_SUBSCRIBE_EVENT: libc::Ioctl = ioc(IOC_WRITE, b'V', 90, size_of::<EventSubscription>());

const BUF_TYPE_VIDEO_OUTPUT: u32 = 2;
/// The fourcc `YU12`: I420, planar 4:2:0.
const PIX_FMT_YUV420: u32 = 0x3231_5559;
const FIELD_NONE: u32 = 1;
const COLORSPACE_JPEG: u32 = 7;
const FRAME_RATE: u32 = 30;
const EVENT_SUB_FL_SEND_INITIAL: u32 = 1;
/// The usage event: `V4L2_EVENT_PRIVATE_START` plus the driver's offset
/// plus one.
const EVENT_USAGE: u32 = 0x10E0_0001;

/// `struct v4l2_loopback_config`: what the driver makes a device from, and
/// what it reports of one.
#[repr(C)]
#[derive(Default)]
struct LoopbackConfig {
    output_nr: i32,
    unused: i32,
    card_label: [u8; 32],
    min_width: u32,
    max_width: u32,
    min_height: u32,
    max_height: u32,
    max_buffers: i32,
    max_openers: i32,
    debug: i32,
    announce_all_caps: i32,
}

/// `struct v4l2_capability`.
#[repr(C)]
#[derive(Default)]
struct Capability {
    driver: [u8; 16],
    card: [u8; 32],
    bus_info: [u8; 32],
    version: u32,
    capabilities: u32,
    device_caps: u32,
    reserved: [u32; 3],
}

/// `struct v4l2_pix_format`.
#[repr(C)]
#[derive(Default)]
struct PixFormat {
    width: u32,
    height: u32,
    pixelformat: u32,
    field: u32,
    bytesperline: u32,
    sizeimage: u32,
    colorspace: u32,
    private: u32,
    flags: u32,
    ycbcr_enc: u32,
    quantization: u32,
    xfer_func: u32,
}

/// `struct v4l2_format`. Its union is 200 bytes and 8-aligned, so `pix`
/// sits at 8, after `type` and the padding that aligns the union.
#[repr(C)]
struct Format {
    type_: u32,
    _pad: u32,
    pix: PixFormat,
    _rest: [u8; 152],
}

#[repr(C)]
#[derive(Default)]
struct Fract {
    numerator: u32,
    denominator: u32,
}

/// `struct v4l2_streamparm`. The output half of its union is what the
/// producer sets: the rate sits at 12.
#[repr(C)]
struct StreamParm {
    type_: u32,
    capability: u32,
    outputmode: u32,
    timeperframe: Fract,
    _rest: [u8; 184],
}

/// `struct v4l2_event_subscription`.
#[repr(C)]
#[derive(Default)]
struct EventSubscription {
    type_: u32,
    id: u32,
    flags: u32,
    _reserved: [u32; 5],
}

/// `struct v4l2_event`. Its union is 64 bytes and 8-aligned, so `_pad`
/// puts `u` at 8. The first word of `u` is a usage event's count.
#[repr(C)]
#[derive(Default)]
struct Event {
    type_: u32,
    _pad: u32,
    u: [u32; 16],
    pending: u32,
    sequence: u32,
    timestamp: [i64; 2],
    id: u32,
    _reserved: [u32; 8],
}

const _: () = assert!(size_of::<LoopbackConfig>() == 72);
const _: () = assert!(size_of::<Capability>() == 104);
const _: () = assert!(size_of::<Format>() == 208);
const _: () = assert!(size_of::<StreamParm>() == 204);
const _: () = assert!(size_of::<EventSubscription>() == 32);
const _: () = assert!(size_of::<Event>() == 136);

/// Whether the module is loaded: the kernel keeps a directory for it.
fn loaded() -> bool {
    Path::new("/sys/module/v4l2loopback").exists()
}

/// Loads the module with no device of its own. Nothing if it is loaded.
pub fn load_module() -> Result<(), String> {
    if loaded() {
        return Ok(());
    }
    let out = Command::new("modprobe")
        .args([MODULE, "devices=0"])
        .output()
        .map_err(|e| format!("running modprobe: {e}"))?;
    if out.status.success() {
        Ok(())
    } else {
        Err(format!(
            "loading {MODULE}: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        ))
    }
}

/// Unloads the module unless a loopback device is left, or the scan cannot
/// tell. Unloading removes every loopback device, other programs' too, so
/// it runs only when the scan shows there is none. Nothing if the module is
/// not loaded.
pub fn unload_module_if_empty() {
    if !loaded() {
        return;
    }
    match any_loopback() {
        Ok(false) => {}
        Ok(true) => return,
        Err(e) => return eprintln!("not unloading {MODULE}: {e}"),
    }
    match Command::new("modprobe").args(["-r", MODULE]).output() {
        Ok(out) if out.status.success() => {}
        Ok(out) => eprintln!("unloading {MODULE}: {}", String::from_utf8_lossy(&out.stderr).trim()),
        Err(e) => eprintln!("running modprobe: {e}"),
    }
}

/// Whether a loopback device exists at any video node, or why the scan
/// cannot tell. The nodes are the `videoN` entries of the video class in
/// sysfs.
fn any_loopback() -> Result<bool, String> {
    const CLASS: &str = "/sys/class/video4linux";
    let entries = fs::read_dir(CLASS).map_err(|e| format!("reading {CLASS}: {e}"))?;
    for entry in entries {
        let name = entry.map_err(|e| format!("reading {CLASS}: {e}"))?.file_name();
        let Some(node) = name.to_str().and_then(|n| n.strip_prefix("video")?.parse::<u32>().ok()) else {
            continue;
        };
        if look(node).map_err(|e| format!("querying video{node}: {e}"))?.is_some() {
            return Ok(true);
        }
    }
    Ok(false)
}

/// The control device, which the module's ioctls go through. Absent while
/// the module is not loaded.
fn control() -> io::Result<File> {
    OpenOptions::new().read(true).write(true).open(CONTROL)
}

/// Calls `ioctl` with a pointer to `arg`, which the driver reads and writes
/// in place. `arg` must be the struct the request number was made for. The
/// result is the ioctl's return value, or its error.
fn ioctl<T>(fd: BorrowedFd<'_>, request: libc::Ioctl, arg: &mut T) -> io::Result<i32> {
    // SAFETY: `arg` is a live, exclusively borrowed struct of the size the
    // request names, and the driver reads and writes no more than that.
    let r = unsafe { libc::ioctl(fd.as_raw_fd(), request, arg as *mut T) };
    if r < 0 { Err(io::Error::last_os_error()) } else { Ok(r) }
}

/// The name in a NUL-terminated field of a driver struct.
fn label_of(field: &[u8]) -> String {
    let end = field.iter().position(|&b| b == 0).unwrap_or(field.len());
    String::from_utf8_lossy(&field[..end]).into_owned()
}

/// The loopback device at `node`, or `None` if there is none or the module
/// is not loaded.
pub fn query(node: u32) -> Option<Device> {
    look(node).ok().flatten()
}

/// The loopback device at `node`, `None` when the driver says there is none
/// (`ENODEV`), and the error when the look failed and cannot say.
fn look(node: u32) -> io::Result<Option<Device>> {
    let control = control()?;
    let mut config = LoopbackConfig {
        output_nr: node as i32,
        ..Default::default()
    };
    match ioctl(control.as_fd(), CTL_QUERY, &mut config) {
        Ok(_) => {}
        Err(e) if e.raw_os_error() == Some(libc::ENODEV) => return Ok(None),
        Err(e) => return Err(e),
    }
    Ok(Some(Device {
        label: label_of(&config.card_label),
        min_width: config.min_width,
        max_width: config.max_width,
        min_height: config.min_height,
        max_height: config.max_height,
        max_buffers: config.max_buffers,
        announce_all_caps: config.announce_all_caps != 0,
    }))
}

/// Creates a device labeled `label` at [`NODE`], with Underlay's sizes,
/// buffers and openers. Returns the node the driver gives it.
///
/// A label longer than [`LABEL_MAX`] bytes, or one with a NUL, is refused
/// here: the driver would keep a shorter name, and the device would no
/// longer match [`Device::underlays`].
pub fn add(label: &str) -> Result<u32, AddError> {
    if label.len() > LABEL_MAX || label.contains('\0') {
        return Err(AddError::Other(format!(
            "{label:?} does not fit the driver's {LABEL_MAX}-byte name"
        )));
    }
    let control = control().map_err(|e| AddError::Other(e.to_string()))?;
    let mut config = LoopbackConfig {
        output_nr: NODE as i32,
        min_width: WIDTH,
        max_width: WIDTH,
        min_height: HEIGHT,
        max_height: HEIGHT,
        max_buffers: BUFFERS,
        max_openers: OPENERS as i32,
        ..Default::default()
    };
    config.card_label[..label.len()].copy_from_slice(label.as_bytes());
    match ioctl(control.as_fd(), CTL_ADD, &mut config) {
        Ok(node) => Ok(node as u32),
        Err(e) if e.raw_os_error() == Some(libc::EEXIST) => Err(AddError::Exists),
        Err(e) => Err(AddError::Other(e.to_string())),
    }
}

/// Removes the loopback device at `node`.
pub fn remove(node: u32) -> Result<(), RemoveError> {
    let control = match control() {
        Ok(control) => control,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Err(RemoveError::Gone),
        Err(e) => return Err(RemoveError::Other(e.to_string())),
    };
    // SAFETY: REMOVE reads its argument as the node number itself. It
    // takes no pointer, so nothing here is lent to the driver.
    let r = unsafe { libc::ioctl(control.as_raw_fd(), CTL_REMOVE, libc::c_ulong::from(node)) };
    if r >= 0 {
        return Ok(());
    }
    let err = io::Error::last_os_error();
    Err(match err.raw_os_error() {
        Some(libc::EBUSY) => RemoveError::Busy,
        Some(libc::ENODEV) => RemoveError::Gone,
        _ => RemoveError::Other(err.to_string()),
    })
}

/// Sets how many programs may hold the device at [`NODE`] open. False if
/// the driver refuses, which it does when more hold it open already.
pub fn set_max_openers(openers: u32) -> bool {
    fs::write(sysfs("max_openers"), openers.to_string()).is_ok()
}

/// Has udev look at the device at [`NODE`] again.
pub fn announce() {
    if let Err(e) = fs::write(sysfs("uevent"), "change") {
        eprintln!("announcing /dev/video{NODE}: {e}");
    }
}

/// The producer of `/dev/video63`: the one descriptor that writes frames
/// into the device and reads its usage events. Dropping it closes the
/// device.
pub struct Producer(File);

impl Producer {
    /// Opens the device at [`NODE`] as its producer, with the I420 frame
    /// format at 30 frames a second, and subscribes to usage events with
    /// the current one sent first. Nothing stays open on an error.
    pub fn open() -> Result<Producer, String> {
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .custom_flags(libc::O_NONBLOCK)
            .open(node_path())
            .map_err(|e| format!("opening {}: {e}", node_path()))?;
        let fd = file.as_fd();
        let mut cap = Capability::default();
        ioctl(fd, VIDIOC_QUERYCAP, &mut cap).map_err(|e| format!("querying {}: {e}", node_path()))?;
        if label_of(&cap.driver) != DRIVER_NAME {
            return Err(format!("{} is not a v4l2loopback device", node_path()));
        }
        let mut format = Format {
            type_: BUF_TYPE_VIDEO_OUTPUT,
            _pad: 0,
            pix: PixFormat {
                width: WIDTH,
                height: HEIGHT,
                pixelformat: PIX_FMT_YUV420,
                field: FIELD_NONE,
                colorspace: COLORSPACE_JPEG,
                ..Default::default()
            },
            _rest: [0; 152],
        };
        ioctl(fd, VIDIOC_S_FMT, &mut format).map_err(|e| format!("setting the frame format: {e}"))?;
        let pix = &format.pix;
        if pix.pixelformat != PIX_FMT_YUV420 || pix.sizeimage as usize != FRAME_LEN || pix.bytesperline != WIDTH {
            return Err("the driver did not take the frame format".to_owned());
        }
        let mut rate = StreamParm {
            type_: BUF_TYPE_VIDEO_OUTPUT,
            capability: 0,
            outputmode: 0,
            timeperframe: Fract {
                numerator: 1,
                denominator: FRAME_RATE,
            },
            _rest: [0; 184],
        };
        ioctl(fd, VIDIOC_S_PARM, &mut rate).map_err(|e| format!("setting the frame rate: {e}"))?;
        let mut sub = EventSubscription {
            type_: EVENT_USAGE,
            flags: EVENT_SUB_FL_SEND_INITIAL,
            ..Default::default()
        };
        ioctl(fd, VIDIOC_SUBSCRIBE_EVENT, &mut sub).map_err(|e| format!("subscribing to usage: {e}"))?;
        Ok(Producer(file))
    }

    /// Writes one frame, which must be [`FRAME_LEN`] bytes. False unless
    /// the device took all of it.
    pub fn write_frame(&self, frame: &[u8]) -> bool {
        assert_eq!(frame.len(), FRAME_LEN, "a frame is FRAME_LEN bytes");
        // SAFETY: the pointer and length are those of `frame`, which lives
        // through the call.
        let n = unsafe { libc::write(self.0.as_raw_fd(), frame.as_ptr().cast(), frame.len()) };
        n == FRAME_LEN as isize
    }

    /// Writes one black frame. False unless the device took all of it.
    pub fn write_black(&self) -> bool {
        self.write_frame(&black_frame())
    }

    /// The next usage event, or `None` when none waits. Events of other
    /// types are read and skipped, since only usage is subscribed.
    pub fn usage_event(&self) -> Option<Usage> {
        loop {
            let mut event = Event::default();
            match ioctl(self.0.as_fd(), VIDIOC_DQEVENT, &mut event) {
                Ok(_) if event.type_ == EVENT_USAGE => {
                    return Some(Usage {
                        sequence: event.sequence,
                        streaming: event.u[0] != 0,
                    });
                }
                Ok(_) => {}
                Err(e) => {
                    if e.raw_os_error() != Some(libc::ENOENT) {
                        eprintln!("reading usage events of {}: {e}", node_path());
                    }
                    return None;
                }
            }
        }
    }
}

impl AsFd for Producer {
    fn as_fd(&self) -> BorrowedFd<'_> {
        self.0.as_fd()
    }
}

/// One I420 frame of black: luma 0, and chroma 128, the middle of the full
/// range the device declares.
fn black_frame() -> Vec<u8> {
    let mut frame = vec![0u8; WIDTH as usize * HEIGHT as usize];
    frame.resize(FRAME_LEN, 128);
    frame
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::mem::offset_of;

    #[test]
    fn structs_have_the_driver_sizes() {
        assert_eq!(size_of::<LoopbackConfig>(), 72);
        assert_eq!(size_of::<Capability>(), 104);
        assert_eq!(size_of::<Format>(), 208);
        assert_eq!(size_of::<StreamParm>(), 204);
        assert_eq!(size_of::<EventSubscription>(), 32);
        assert_eq!(size_of::<Event>(), 136);
    }

    #[test]
    fn fields_sit_at_the_driver_offsets() {
        assert_eq!(offset_of!(LoopbackConfig, card_label), 8);
        assert_eq!(offset_of!(LoopbackConfig, min_width), 40);
        assert_eq!(offset_of!(LoopbackConfig, max_buffers), 56);
        assert_eq!(offset_of!(LoopbackConfig, max_openers), 60);
        assert_eq!(offset_of!(LoopbackConfig, announce_all_caps), 68);
        assert_eq!(offset_of!(Format, pix), 8);
        assert_eq!(offset_of!(StreamParm, timeperframe), 12);
        assert_eq!(offset_of!(Event, u), 8);
        assert_eq!(offset_of!(Event, pending), 72);
        assert_eq!(offset_of!(Event, sequence), 76);
        assert_eq!(offset_of!(Event, timestamp), 80);
        assert_eq!(offset_of!(Event, id), 96);
    }

    #[test]
    fn requests_are_the_drivers_numbers() {
        assert_eq!(CTL_ADD, 0x4048_7e01);
        assert_eq!(CTL_REMOVE, 0x4004_7e02);
        assert_eq!(CTL_QUERY, 0xc048_7e03);
        assert_eq!(VIDIOC_QUERYCAP, 0x8068_5600);
        assert_eq!(VIDIOC_S_FMT, 0xc0d0_5605);
        assert_eq!(VIDIOC_S_PARM, 0xc0cc_5616);
        assert_eq!(VIDIOC_DQEVENT, 0x8088_5659);
        assert_eq!(VIDIOC_SUBSCRIBE_EVENT, 0x4020_565a);
    }

    #[test]
    fn usage_event_type_is_the_driver_private_one() {
        assert_eq!(EVENT_USAGE, 0x10e0_0001);
    }

    #[test]
    fn black_frame_is_luma_zero_and_chroma_128() {
        let frame = black_frame();
        assert_eq!(frame.len(), 1_382_400);
        assert!(frame[..921_600].iter().all(|&b| b == 0));
        assert!(frame[921_600..].iter().all(|&b| b == 128));
    }
}
