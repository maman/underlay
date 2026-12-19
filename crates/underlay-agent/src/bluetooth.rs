//! A Bluetooth controller for passkeys on a phone (FIDO hybrid, the QR
//! code a browser shows). The phone proves it is nearby with a BLE
//! advertisement; everything else goes over the internet. The Mac hears
//! the advertisement and Linux gets it through this controller, which
//! exists only for that: it scans and reports what the app forwards, and
//! cannot advertise, connect or pair.
//!
//! The kernel's `hci_vhci` driver carries HCI packets between this module
//! and the Linux Bluetooth stack, so BlueZ and browsers see an ordinary
//! LE-only adapter. When the kernel enables scanning, the app is asked to
//! scan (`bluetooth-v1`: `scan`, `on` or `off`); while it does, it sends
//! `adv`, an address, a 16-bit service UUID, the service data and the RSSI,
//! for the FIDO hybrid services only (see [`SERVICES`]).
//!
//! The controller is created when an app that can scan says `on`, and
//! lasts as long as the agent: an app without this support never makes
//! an adapter appear that would hear nothing.

use crate::desk::Desks;
use std::fs::File;
use std::io::{Read, Write};
use std::sync::{Mutex, OnceLock};
use underlay_proto::Bridge;

const TOPIC: &str = "bluetooth-v1";
/// FIDO hybrid's assigned UUID and Google's earlier caBLE one.
const SERVICES: [u16; 2] = [0xfff9, 0xfde2];
/// A legacy advertisement holds 31 bytes: the flags' three, the service
/// list's four and the service data's own four leave this much for its
/// value, the 20 bytes of a hybrid advertisement.
const MAX_SERVICE_DATA: usize = 31 - 3 - 4 - 4;
/// The adapter's public address, 02:55:4C:00:00:01 (little-endian), the
/// same on every boot so BlueZ keeps one adapter's settings.
const ADDRESS: [u8; 6] = [0x01, 0x00, 0x00, 0x4c, 0x55, 0x02];

const COMMAND: u8 = 0x01;
const EVENT: u8 = 0x04;
const VENDOR: u8 = 0xff;
const COMMAND_COMPLETE: u8 = 0x0e;
const LE_META: u8 = 0x3e;
const LE_ADVERTISING_REPORT: u8 = 0x02;
const UNKNOWN_COMMAND: u8 = 0x01;

const RESET: u16 = 0x0c03;
const LE_SET_SCAN_ENABLE: u16 = 0x200c;

/// The supported commands bitmap (Core 5.4, Vol 4, Part E, 6.27). The
/// kernel only sends optional commands that are listed, so this is the
/// whole of what [`reply`] answers beyond reads it always makes.
fn supported_commands() -> [u8; 64] {
    let mut c = [0; 64];
    c[5] = 0xc0; // Set Event Mask, Reset
    c[14] = 0x28; // Read Local Version, Read Local Supported Features
    c[15] = 0x02; // Read BD_ADDR
    // LE Set Event Mask, LE Read Buffer Size, LE Read Local Supported
    // Features, LE Set Random Address, LE Set Advertising Parameters,
    // LE Set Advertising Data.
    c[25] = 0xb7;
    // LE Set Scan Response Data, LE Set Advertising Enable, LE Set Scan
    // Parameters, LE Set Scan Enable, LE Read/Clear Filter Accept List.
    c[26] = 0xcf;
    c[27] = 0x83; // LE Add/Remove Filter Accept List, LE Rand
    c[28] = 0x08; // LE Read Supported States
    c
}

/// The return parameters after the status, for each command answered.
fn returns(opcode: u16) -> Option<Vec<u8>> {
    Some(match opcode {
        // Set Event Mask, Reset, LE Set Event Mask, LE Set Random
        // Address, advertising (accepted, never sent), LE Set Scan
        // Parameters/Enable and the filter accept list.
        0x0c01 | RESET | 0x2001 | 0x2005 | 0x2006 | 0x2008 | 0x2009 | 0x200a | 0x200b | LE_SET_SCAN_ENABLE | 0x2010
        | 0x2011 | 0x2012 => Vec::new(),
        // Read Local Version: Bluetooth 4.0, the Linux Foundation.
        0x1001 => vec![0x06, 0, 0, 0x06, 0xf1, 0x05, 0, 0],
        0x1002 => supported_commands().to_vec(),
        // Read Local Supported Features: LE, without BR/EDR.
        0x1003 => vec![0, 0, 0, 0, 0x60, 0, 0, 0],
        0x1009 => ADDRESS.to_vec(),
        // LE Read Buffer Size: the minimum, unused without connections.
        0x2002 => vec![27, 0, 1],
        // LE Read Local Supported Features: none beyond scanning.
        0x2003 => vec![0; 8],
        0x200f => vec![1], // LE Read Filter Accept List Size
        0x2018 => {
            let mut r = [0u8; 8];
            // SAFETY: getrandom(2) writes at most r.len() bytes into r.
            unsafe { libc::getrandom(r.as_mut_ptr().cast(), r.len(), 0) };
            r.to_vec()
        }
        // LE Read Supported States: scanning, alone.
        0x201c => vec![0x10, 0, 0, 0, 0, 0, 0, 0],
        _ => return None,
    })
}

/// The kernel's command and the event that answers it, plus the scanning
/// state the command leaves when it changes it.
fn reply(packet: &[u8]) -> Option<(Vec<u8>, Option<bool>)> {
    let (&kind, rest) = packet.split_first()?;
    if kind != COMMAND || rest.len() < 3 || rest.len() != 3 + usize::from(rest[2]) {
        return None;
    }
    let opcode = u16::from_le_bytes([rest[0], rest[1]]);
    let params = &rest[3..];
    let (status, data) = match returns(opcode) {
        Some(data) => (0, data),
        None => (UNKNOWN_COMMAND, Vec::new()),
    };
    let scanning = match opcode {
        RESET => Some(false),
        LE_SET_SCAN_ENABLE => params.first().map(|&on| on != 0),
        _ => None,
    };
    let mut event = vec![
        EVENT,
        COMMAND_COMPLETE,
        (4 + data.len()) as u8,
        1,
        rest[0],
        rest[1],
        status,
    ];
    event.extend(data);
    Some((event, scanning))
}

fn hex(s: &str) -> Option<Vec<u8>> {
    if !s.len().is_multiple_of(2) {
        return None;
    }
    (0..s.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(s.get(i..i + 2)?, 16).ok())
        .collect()
}

/// An `adv` from the Mac as an LE Advertising Report, or `None` for
/// anything that is not one of [`SERVICES`]' advertisements.
fn advertisement(f: &[&str]) -> Option<Vec<u8>> {
    let [address, service, data, rssi] = f else { return None };
    let address: [u8; 6] = hex(address)?.try_into().ok()?;
    let service = u16::from_str_radix(service, 16).ok().filter(|s| SERVICES.contains(s))?;
    let data = hex(data).filter(|d| d.len() <= MAX_SERVICE_DATA)?;
    // 127 is "not available"; anything else above 20 dBm is not a reading.
    let rssi = rssi.parse::<i8>().ok().filter(|r| *r <= 20)?;
    let [lo, hi] = service.to_le_bytes();
    // The phone's address rotates; CoreBluetooth hides it. A static
    // random address (top two bits set) made from the Mac's name for the
    // phone keeps one device per advertiser.
    let mut address = address;
    address.reverse();
    address[5] |= 0xc0;
    // CoreBluetooth hides the phone's flags. BlueZ makes a device of an
    // advertisement only if it says it is discoverable, unless a client
    // filters by service, which browsers do not: say LE General
    // Discoverable, without BR/EDR.
    let mut ad = vec![2, 0x01, 0x06, 3, 0x03, lo, hi, (3 + data.len()) as u8, 0x16, lo, hi];
    ad.extend(data);
    // Non-connectable, so the kernel reports it without waiting for a
    // scan response.
    let mut report = vec![LE_ADVERTISING_REPORT, 1, 0x03, 0x01];
    report.extend(address);
    report.push(ad.len() as u8);
    report.extend(ad);
    report.push(rssi as u8);
    let mut event = vec![EVENT, LE_META, report.len() as u8];
    event.extend(report);
    Some(event)
}

struct Controller {
    /// For reports; the reading thread has its own handle.
    vhci: File,
    scanning: bool,
}

static CONTROLLER: OnceLock<Mutex<Option<Controller>>> = OnceLock::new();

fn controller() -> &'static Mutex<Option<Controller>> {
    CONTROLLER.get_or_init(Mutex::default)
}

/// A `bluetooth-v1` message; false for any other topic.
pub fn from_mac(b: &Bridge, desks: &Desks) -> bool {
    if b.topic != TOPIC {
        return false;
    }
    let f = b.fields();
    match f.split_first() {
        Some((&"on", _)) => start(desks),
        Some((&"adv", rest)) => {
            let mut c = controller().lock().unwrap();
            if let Some(c) = c.as_mut().filter(|c| c.scanning)
                && let Some(event) = advertisement(rest)
                && let Err(e) = c.vhci.write_all(&event)
            {
                eprintln!("bluetooth: reporting an advertisement: {e}");
            }
        }
        _ => {}
    }
    true
}

fn start(desks: &Desks) {
    let mut c = controller().lock().unwrap();
    if let Some(c) = c.as_ref() {
        // A new app does not know Linux is already scanning.
        if c.scanning {
            desks.send(Bridge::new(TOPIC, "scan\0on"));
        }
        return;
    }
    let open = || File::options().read(true).write(true).open("/dev/vhci");
    // The node comes with the module. Systemd makes it in advance from the
    // module list, except on the boot that unpacks a new kernel's modules.
    let opened = open()
        .or_else(|e| {
            if e.kind() != std::io::ErrorKind::NotFound {
                return Err(e);
            }
            std::process::Command::new("modprobe").arg("hci_vhci").status()?;
            open()
        })
        .and_then(|mut f| {
            // A primary controller, configured by the kernel.
            f.write_all(&[VENDOR, 0x00])?;
            Ok((f.try_clone()?, f))
        });
    let (reader, vhci) = match opened {
        Ok(f) => f,
        Err(e) => return eprintln!("bluetooth: /dev/vhci: {e}"),
    };
    let desks = desks.clone();
    let spawned = std::thread::Builder::new()
        .name("bluetooth".into())
        .spawn(move || serve(reader, &desks));
    match spawned {
        Ok(_) => *c = Some(Controller { vhci, scanning: false }),
        Err(e) => eprintln!("starting the bluetooth thread: {e}"),
    }
}

/// Answers the kernel's commands for as long as the agent runs.
fn serve(mut vhci: File, desks: &Desks) {
    let mut buf = [0u8; 1024];
    loop {
        let n = match vhci.read(&mut buf) {
            Ok(0) => return eprintln!("bluetooth: the controller closed"),
            Ok(n) => n,
            Err(e) => return eprintln!("bluetooth: {e}"),
        };
        let packet = &buf[..n];
        if packet.first() == Some(&VENDOR) && n == 4 {
            eprintln!("bluetooth: created hci{}", u16::from_le_bytes([packet[2], packet[3]]));
            continue;
        }
        // Data packets need a connection, and there are none.
        let Some((event, scanning)) = reply(packet) else {
            continue;
        };
        let mut c = controller().lock().unwrap();
        let Some(c) = c.as_mut() else { return };
        if let Err(e) = c.vhci.write_all(&event) {
            return eprintln!("bluetooth: answering the kernel: {e}");
        }
        if let Some(on) = scanning.filter(|on| *on != c.scanning) {
            c.scanning = on;
            desks.send(Bridge::new(TOPIC, if on { "scan\0on" } else { "scan\0off" }));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn commands_are_answered_with_their_return_parameters() {
        // Read BD_ADDR: Command Complete, one command allowed, the opcode,
        // success and the address.
        let (event, scanning) = reply(&[COMMAND, 0x09, 0x10, 0]).unwrap();
        assert_eq!(
            event,
            [
                EVENT,
                COMMAND_COMPLETE,
                10,
                1,
                0x09,
                0x10,
                0,
                0x01,
                0,
                0,
                0x4c,
                0x55,
                0x02
            ]
        );
        assert_eq!(scanning, None);
        // An unlisted command is refused rather than left unanswered.
        let (event, _) = reply(&[COMMAND, 0x0d, 0x20, 0]).unwrap();
        assert_eq!(event, [EVENT, COMMAND_COMPLETE, 4, 1, 0x0d, 0x20, UNKNOWN_COMMAND]);
        // Scanning follows LE Set Scan Enable and stops on reset.
        assert_eq!(reply(&[COMMAND, 0x0c, 0x20, 2, 1, 1]).unwrap().1, Some(true));
        assert_eq!(reply(&[COMMAND, 0x0c, 0x20, 2, 0, 0]).unwrap().1, Some(false));
        assert_eq!(reply(&[COMMAND, 0x03, 0x0c, 0]).unwrap().1, Some(false));
        // A length that disagrees with the packet, or a data packet.
        assert_eq!(reply(&[COMMAND, 0x0c, 0x20, 2, 1]), None);
        assert_eq!(reply(&[0x02, 0, 0, 0, 0]), None);
    }

    #[test]
    fn only_hybrid_advertisements_become_reports() {
        let data = "00112233445566778899aabbccddeeff00112233";
        let event = advertisement(&["a1b2c3d4e5f6", "fff9", data, "-60"]).unwrap();
        let mut want = vec![EVENT, LE_META, 43, LE_ADVERTISING_REPORT, 1, 0x03, 0x01];
        // Little-endian, with the static random bits on the first byte.
        want.extend([0xf6, 0xe5, 0xd4, 0xc3, 0xb2, 0xe1]);
        want.extend([31, 2, 0x01, 0x06, 3, 0x03, 0xf9, 0xff, 23, 0x16, 0xf9, 0xff]);
        want.extend(hex(data).unwrap());
        want.push(-60i8 as u8);
        assert_eq!(event, want);
        assert_eq!(event.len(), 3 + usize::from(event[2]));
        for bad in [
            ["a1b2c3d4e5f6", "180f", data, "-60"],
            ["a1b2c3d4e5", "fff9", data, "-60"],
            ["a1b2c3d4e5f6", "fff9", "abc", "-60"],
            ["a1b2c3d4e5f6", "fff9", &"00".repeat(MAX_SERVICE_DATA + 1), "-60"],
            ["a1b2c3d4e5f6", "fff9", data, "127"],
        ] {
            assert_eq!(advertisement(&bad), None, "{bad:?}");
        }
        assert!(advertisement(&["a1b2c3d4e5f6", "fde2", &"00".repeat(MAX_SERVICE_DATA), "-128"]).is_some());
        assert_eq!(advertisement(&["a1b2c3d4e5f6", "fff9", data]), None);
    }
}
