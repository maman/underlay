//! The guest's side of the camera's frame file: mounts the share the Mac
//! writes the file in, checks the mount and the file, and copies frames out
//! of the file. The names and sizes are in `underlay_proto::camera`.
//!
//! The mount point's parent is root's directory with mode 0700, so only root
//! can reach the frame file through it.

use std::ffi::{CString, OsStr};
use std::fs::{self, DirBuilder, File};
use std::io;
use std::os::fd::AsRawFd;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{DirBuilderExt, MetadataExt};
use std::path::Path;
use std::ptr;
use std::sync::atomic::{AtomicU64, Ordering::SeqCst, fence};

use underlay_proto::camera::{FILE_LEN, FILE_NAME, FRAME_LEN, SEQUENCE_OFFSET, SHARE_TAG};

/// Where the share is mounted.
const MOUNT: &str = "/run/underlay-camera/share";

/// The `statx` attribute that says a file is on DAX.
const STATX_ATTR_DAX: u64 = 0x0020_0000;

/// A mapping of the frame file, and a private copy of the last frame copied
/// out of it. Dropping it unmaps the file.
pub struct Share {
    map: *const u8,
    frame: Vec<u8>,
}

impl Share {
    /// Mounts the share unless it is already mounted as it should be, checks
    /// the mount and the frame file, and maps the file.
    ///
    /// The error is a reason a person can read. After an error the caller
    /// calls [`unmount`].
    pub fn open() -> Result<Share, String> {
        let at = Path::new(MOUNT);
        make_dirs(at)?;
        if !verdict(&mount_table()?, at) {
            unmount()?;
            mount(at)?;
            if !verdict(&mount_table()?, at) {
                return Err("the camera share is not mounted read-only with DAX".into());
            }
        }
        map(&frame_file(at)?)
    }

    /// Copies frame `sequence` into [`Share::frame`]. Returns `false` if the
    /// file does not hold that frame before the copy or no longer holds it
    /// after, which means the copy may be torn.
    pub fn copy_frame(&mut self, sequence: u64) -> bool {
        if self.stored() != sequence {
            return false;
        }
        fence(SeqCst);
        // SAFETY: FRAME_LEN bytes at the start of the mapping, copied into
        // `frame`, which is another allocation of FRAME_LEN bytes. The Mac
        // may rewrite the file during the copy; the bytes are then a mix of
        // two frames, and the second look at the number says so.
        unsafe { ptr::copy_nonoverlapping(self.map, self.frame.as_mut_ptr(), FRAME_LEN) };
        fence(SeqCst);
        self.stored() == sequence
    }

    /// The last frame copied out: `FRAME_LEN` bytes of I420.
    pub fn frame(&self) -> &[u8] {
        &self.frame
    }

    /// The sequence number in the file now. The file holds it little-endian.
    fn stored(&self) -> u64 {
        // SAFETY: SEQUENCE_OFFSET is inside the mapping, at a multiple of 8
        // from its page-aligned start, and the mapping lives as long as
        // `self`. The mapping is read-only, so the atomic is only loaded.
        let number = unsafe { AtomicU64::from_ptr(self.map.add(SEQUENCE_OFFSET).cast_mut().cast()) };
        u64::from_le(number.load(SeqCst))
    }
}

impl Drop for Share {
    fn drop(&mut self) {
        // SAFETY: the mapping `map` made, of FILE_LEN bytes, unmapped once.
        unsafe { libc::munmap(self.map.cast_mut().cast(), FILE_LEN as usize) };
    }
}

/// Unmounts whatever is mounted on the share's mount point. Does nothing when
/// nothing is.
pub fn unmount() -> Result<(), String> {
    let at = Path::new(MOUNT);
    while top_mount(&mount_table()?, at).is_some() {
        let target = cstr(at);
        // SAFETY: a C string that outlives the call.
        if unsafe { libc::umount(target.as_ptr()) } != 0 {
            return Err(format!(
                "cannot unmount the camera share: {}",
                io::Error::last_os_error()
            ));
        }
    }
    Ok(())
}

/// Makes the directories of the mount point that are missing, and checks that
/// the parent is root's, with mode 0700.
fn make_dirs(at: &Path) -> Result<(), String> {
    let parent = at.parent().expect("the mount point has a parent");
    for (dir, mode) in [(parent, 0o700), (at, 0o755)] {
        match DirBuilder::new().mode(mode).create(dir) {
            Err(e) if e.kind() != io::ErrorKind::AlreadyExists => {
                return Err(format!("cannot create {}: {e}", dir.display()));
            }
            _ => {}
        }
    }
    let meta = fs::metadata(parent).map_err(|e| format!("cannot look at {}: {e}", parent.display()))?;
    let mode = meta.mode() & 0o7777;
    if meta.uid() != 0 || mode != 0o700 {
        return Err(format!(
            "{} is not root's with mode 700 (it has uid {} and mode {mode:o})",
            parent.display(),
            meta.uid()
        ));
    }
    Ok(())
}

/// Mounts the share at `at`, read-only, with DAX.
fn mount(at: &Path) -> Result<(), String> {
    // SAFETY: C strings that outlive the call.
    let r = unsafe {
        libc::mount(
            cstr(SHARE_TAG).as_ptr(),
            cstr(at).as_ptr(),
            c"virtiofs".as_ptr(),
            libc::MS_RDONLY,
            c"dax=always".as_ptr().cast(),
        )
    };
    if r != 0 {
        return Err(format!("cannot mount the camera share: {}", io::Error::last_os_error()));
    }
    Ok(())
}

/// The frame file in the mounted share, if `statx` says it is on DAX and is
/// `FILE_LEN` bytes long, opened read-only.
fn frame_file(at: &Path) -> Result<File, String> {
    let path = at.join(FILE_NAME);
    // SAFETY: a zeroed statx, which the kernel fills in.
    let mut st: libc::statx = unsafe { std::mem::zeroed() };
    // SAFETY: a C string that outlives the call, and a statx to fill in.
    let r = unsafe {
        libc::statx(
            libc::AT_FDCWD,
            cstr(&path).as_ptr(),
            0,
            libc::STATX_BASIC_STATS,
            &mut st,
        )
    };
    if r != 0 {
        return Err(format!(
            "cannot look at the camera's frame file: {}",
            io::Error::last_os_error()
        ));
    }
    if st.stx_attributes & STATX_ATTR_DAX == 0 || st.stx_size != FILE_LEN {
        return Err("the camera's frame file is not on DAX, or has the wrong size".into());
    }
    File::open(&path).map_err(|e| format!("cannot open the camera's frame file: {e}"))
}

/// Maps the frame file read-only, with a buffer for the frames copied out.
fn map(file: &File) -> Result<Share, String> {
    // SAFETY: a new mapping at no fixed address, of FILE_LEN bytes of an open
    // file. It stays valid after the file is closed.
    let p = unsafe {
        libc::mmap(
            ptr::null_mut(),
            FILE_LEN as usize,
            libc::PROT_READ,
            libc::MAP_SHARED,
            file.as_raw_fd(),
            0,
        )
    };
    if p == libc::MAP_FAILED {
        return Err(format!(
            "cannot map the camera's frame file: {}",
            io::Error::last_os_error()
        ));
    }
    Ok(Share {
        map: p.cast::<u8>().cast_const(),
        frame: vec![0; FRAME_LEN],
    })
}

/// The text of the mount table of this process.
fn mount_table() -> Result<String, String> {
    fs::read_to_string("/proc/self/mountinfo").map_err(|e| format!("cannot read the mount table: {e}"))
}

/// The fields, before and after " - ", of the mountinfo line of the mount on
/// top at `at`: the last line for that path.
fn top_mount<'a>(mountinfo: &'a str, at: &Path) -> Option<(Vec<&'a str>, Vec<&'a str>)> {
    mountinfo.lines().rev().find_map(|line| {
        let (left, right) = line.split_once(" - ")?;
        let left: Vec<&str> = left.split(' ').collect();
        (Path::new(left.get(4)?) == at).then(|| (left, right.split(' ').collect()))
    })
}

/// Whether the mount on top at `at` in `mountinfo` is the read-only DAX share.
fn verdict(mountinfo: &str, at: &Path) -> bool {
    let Some((left, right)) = top_mount(mountinfo, at) else {
        return false;
    };
    let (Some(options), [fstype, source, superblock, ..]) = (left.get(5), right.as_slice()) else {
        return false;
    };
    let has = |list: &str, word: &str| list.split(',').any(|o| o == word);
    *fstype == "virtiofs" && *source == SHARE_TAG && has(options, "ro") && has(superblock, "dax=always")
}

/// A path or name as a C string.
fn cstr(s: impl AsRef<OsStr>) -> CString {
    CString::new(s.as_ref().as_bytes()).expect("a path or name has no NUL byte")
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    const LINE: &str =
        "123 45 0:67 / /run/underlay-camera/share ro,relatime shared:89 - virtiofs underlay-camera ro,dax=always";

    fn at() -> &'static Path {
        Path::new(MOUNT)
    }

    #[test]
    fn verdict_accepts_the_read_only_dax_share() {
        assert!(verdict(LINE, at()));
    }

    #[test]
    fn verdict_refuses_a_mount_without_dax() {
        let line = "123 45 0:67 / /run/underlay-camera/share ro,relatime shared:89 - virtiofs underlay-camera ro";
        assert!(!verdict(line, at()));
    }

    #[test]
    fn verdict_refuses_a_read_write_mount() {
        let line =
            "123 45 0:67 / /run/underlay-camera/share rw,relatime shared:89 - virtiofs underlay-camera rw,dax=always";
        assert!(!verdict(line, at()));
    }

    #[test]
    fn verdict_refuses_another_source() {
        let line =
            "123 45 0:67 / /run/underlay-camera/share ro,relatime shared:89 - virtiofs other-share ro,dax=always";
        assert!(!verdict(line, at()));
    }

    #[test]
    fn verdict_refuses_another_file_system_type() {
        let line =
            "123 45 0:67 / /run/underlay-camera/share ro,relatime shared:89 - tmpfs underlay-camera ro,dax=always";
        assert!(!verdict(line, at()));
    }

    #[test]
    fn verdict_judges_the_mount_on_top() {
        let stacked = format!(
            "{LINE}\n124 123 0:68 / /run/underlay-camera/share rw,relatime - virtiofs underlay-camera rw,dax=always"
        );
        assert!(!verdict(&stacked, at()));
    }

    /// Writes a frame file of `FILE_LEN` bytes that holds `SEQUENCE` after its
    /// frame, and returns its path and its bytes.
    fn write_frame_file(name: &str) -> (PathBuf, Vec<u8>) {
        const SEQUENCE: u64 = 0x0102_0304_0506_0708;
        let path = std::env::temp_dir().join(format!("underlay-share-{}-{name}", std::process::id()));
        let mut bytes: Vec<u8> = (0..FILE_LEN as usize).map(|i| (i % 251) as u8).collect();
        bytes[SEQUENCE_OFFSET..SEQUENCE_OFFSET + 8].copy_from_slice(&SEQUENCE.to_le_bytes());
        fs::write(&path, &bytes).unwrap();
        (path, bytes)
    }

    #[test]
    fn copy_frame_copies_the_frame_the_file_holds() {
        let (path, bytes) = write_frame_file("holds");
        let mut share = map(&File::open(&path).unwrap()).unwrap();
        assert!(share.copy_frame(0x0102_0304_0506_0708));
        assert_eq!(share.frame(), &bytes[..FRAME_LEN]);
        fs::remove_file(path).unwrap();
    }

    #[test]
    fn copy_frame_refuses_another_sequence() {
        let (path, _) = write_frame_file("other");
        let mut share = map(&File::open(&path).unwrap()).unwrap();
        assert!(!share.copy_frame(0x0102_0304_0506_0709));
        fs::remove_file(path).unwrap();
    }
}
