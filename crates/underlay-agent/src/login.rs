//! The saved Linux account password offered to the display manager's
//! autologin PAM keyring modules. The app releases it only after the user
//! authorized this boot, and underlayd hands it to this agent in memory.
//!
//! The password is validated against the account's current shadow hash
//! before anything is installed. A valid credential becomes a root `user`
//! key named `underlay-login-<uid>` in root's user keyring; the display
//! manager's PAM stack reads it with `pam_systemd_loadkey.so` before
//! `pam_gnome_keyring`/`pam_oo7`/`pam_kwallet5` stash it. The key has a
//! bounded kernel timeout and is also revoked by a timer thread.

use std::ffi::{CStr, CString, c_char, c_void};
use std::fs::File;
use std::io::{BufRead, BufReader, Read, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};
use underlay_proto::agent::Msg;
use underlay_proto::{Login, LoginStatus};

const SOCKET: &str = "/run/underlay/login.sock";
/// Root's bounded offer window for an autologin display manager.
const KEY_TIMEOUT: Duration = Duration::from_secs(300);
/// A display manager starts promptly after the readiness unit. A short
/// grace covers a host frame already in flight after the agent hello.
const IN_FLIGHT_GRACE: Duration = Duration::from_millis(250);
const HOST_WAIT: Duration = Duration::from_secs(3);

#[derive(Default)]
struct State {
    pending: Option<Login>,
    host: Option<File>,
    host_version: u32,
    armed_until: Option<Instant>,
}

static STATE: OnceLock<Mutex<State>> = OnceLock::new();

fn state() -> &'static Mutex<State> {
    STATE.get_or_init(Mutex::default)
}

/// Holds the connection result for the agent's host channel.
pub fn set_host(host: Option<File>, version: u32) {
    let mut s = state().lock().unwrap();
    if host.is_none() || version < 12 {
        s.pending = None;
        s.armed_until = None;
    }
    s.host = host;
    s.host_version = version;
}

/// A [`Msg::Login`] from the host. Keep it only in memory until the
/// display-manager readiness unit asks for it.
pub fn received(login: Login) {
    let mut s = state().lock().unwrap();
    if s.host_version < 12 {
        return;
    }
    s.pending = Some(login);
    s.armed_until = None;
}

fn send_result(status: LoginStatus) {
    let host = state().lock().unwrap().host.as_ref().and_then(|h| h.try_clone().ok());
    let Some(mut host) = host else { return };
    let mut out = Vec::new();
    Msg::LoginResult(status).encode(&mut out);
    let _ = host.write_all(&out);
}

/// A root-owned account with a normal login UID, not a system account.
fn account_uid(name: &str) -> Option<u32> {
    let passwd = std::fs::read_to_string("/etc/passwd").ok()?;
    for line in passwd.lines() {
        let mut fields = line.split(':');
        if fields.next() != Some(name) {
            continue;
        }
        let _password = fields.next()?;
        let uid = fields.next()?.parse::<u32>().ok()?;
        return (1000..60000).contains(&uid).then_some(uid);
    }
    None
}

fn shadow_hash(name: &str) -> Option<String> {
    let shadow = std::fs::read_to_string("/etc/shadow").ok()?;
    for line in shadow.lines() {
        let mut fields = line.split(':');
        if fields.next() != Some(name) {
            continue;
        }
        let hash = fields.next()?;
        if hash.is_empty() || hash.starts_with('!') || hash.starts_with('*') {
            return None;
        }
        return Some(hash.to_owned());
    }
    None
}

#[cfg(target_os = "linux")]
type CryptFn = unsafe extern "C" fn(*const c_char, *const c_char) -> *mut c_char;

#[cfg(target_os = "linux")]
fn crypt_password(password: &[u8], hash: &[u8]) -> Result<Option<Vec<u8>>, ()> {
    static LIB: OnceLock<Option<CryptFn>> = OnceLock::new();
    static LOCK: Mutex<()> = Mutex::new(());
    let lib = *LIB.get_or_init(|| {
        // LINK: libxcrypt is libcrypt.so.2 on Fedora and libcrypt.so.1 on
        // other glibc systems. Load it at runtime so the agent package does
        // not need a link-time libcrypt development dependency.
        let mut found = None;
        for name in [c"libcrypt.so.2", c"libcrypt.so.1", c"libcrypt.so"] {
            let handle = unsafe { libc::dlopen(name.as_ptr(), libc::RTLD_NOW | libc::RTLD_LOCAL) };
            if handle.is_null() {
                continue;
            }
            let symbol = unsafe { libc::dlsym(handle, c"crypt".as_ptr()) };
            if !symbol.is_null() {
                found = Some(unsafe { std::mem::transmute::<*mut c_void, CryptFn>(symbol) });
                break;
            }
        }
        found
    });
    let Some(lib) = lib else { return Err(()) };
    let key = CString::new(password).map_err(|_| ())?;
    let salt = CString::new(hash).map_err(|_| ())?;
    let _guard = LOCK.lock().unwrap();
    // SAFETY: lib points to libcrypt's crypt(3), key and salt are NUL-terminated
    // and live for the call; its static result is copied before unlocking.
    let result = unsafe { lib(key.as_ptr(), salt.as_ptr()) };
    if result.is_null() {
        return Ok(None);
    }
    let value = unsafe { CStr::from_ptr(result) }.to_bytes().to_vec();
    Ok(Some(value))
}

#[cfg(not(target_os = "linux"))]
fn crypt_password(_password: &[u8], _hash: &[u8]) -> Result<Option<Vec<u8>>, ()> {
    Err(())
}

fn constant_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b) {
        diff |= x ^ y;
    }
    diff == 0
}

fn key_description(uid: u32) -> String {
    format!("underlay-login-{uid}")
}

#[cfg(target_os = "linux")]
fn install_key(uid: u32, password: &[u8]) -> bool {
    // Linux keyctl constants (stable UAPI); libc does not expose all of them.
    const KEY_SPEC_USER_KEYRING: i32 = -4;
    const KEYCTL_SET_TIMEOUT: libc::c_ulong = 15;
    const KEYCTL_INVALIDATE: libc::c_ulong = 21;

    let Ok(description) = CString::new(key_description(uid)) else {
        return false;
    };
    if password.contains(&0) {
        return false;
    }
    // SAFETY: pointers are valid for the call; add_key copies the payload.
    let serial = unsafe {
        libc::syscall(
            libc::SYS_add_key,
            c"user".as_ptr(),
            description.as_ptr(),
            password.as_ptr().cast::<c_void>(),
            password.len(),
            KEY_SPEC_USER_KEYRING,
        )
    };
    if serial < 0 {
        eprintln!(
            "login: adding the keyring entry failed: {}",
            std::io::Error::last_os_error()
        );
        return false;
    }
    // SAFETY: serial is a key ID returned by add_key in this process.
    let timed = unsafe {
        libc::syscall(
            libc::SYS_keyctl,
            KEYCTL_SET_TIMEOUT,
            serial as libc::c_long,
            KEY_TIMEOUT.as_secs() as libc::c_long,
        )
    };
    if timed < 0 {
        eprintln!(
            "login: timing out the keyring entry failed: {}",
            std::io::Error::last_os_error()
        );
    }
    let serial = serial as libc::c_long;
    std::thread::spawn(move || {
        std::thread::sleep(KEY_TIMEOUT + Duration::from_secs(5));
        // SAFETY: invalidating an already-expired key is harmless; keyctl
        // operates on this process's root user keyring.
        unsafe {
            libc::syscall(libc::SYS_keyctl, KEYCTL_INVALIDATE, serial);
        }
    });
    true
}

#[cfg(not(target_os = "linux"))]
fn install_key(_uid: u32, _password: &[u8]) -> bool {
    false
}

fn validate(name: &str, password: &str) -> (LoginStatus, Option<u32>) {
    let Some(uid) = account_uid(name) else {
        return (LoginStatus::NotFound, None);
    };
    let Some(hash) = shadow_hash(name) else {
        return (LoginStatus::Mismatch, Some(uid));
    };
    match crypt_password(password.as_bytes(), hash.as_bytes()) {
        Ok(Some(candidate)) if constant_eq(&candidate, hash.as_bytes()) => (LoginStatus::Ok, Some(uid)),
        Ok(_) => (LoginStatus::Mismatch, Some(uid)),
        Err(()) => (LoginStatus::Unsupported, Some(uid)),
    }
}

/// Offer the saved password to root's keyring for PAM. Called only by the
/// `underlay-login-key.service` readiness helper at the login boundary.
fn arm() -> &'static str {
    let started = Instant::now();
    let mut host_seen = None;
    loop {
        let (pending, host, version, armed) = {
            let mut s = state().lock().unwrap();
            if let Some(l) = s.pending.take() {
                (Some(l), s.host.is_some(), s.host_version, false)
            } else {
                let armed = s.armed_until.is_some_and(|until| until > Instant::now());
                if s.armed_until.is_some() && !armed {
                    s.armed_until = None;
                }
                (None, s.host.is_some(), s.host_version, armed)
            }
        };
        if let Some(login) = pending {
            if !(host && version >= 12) {
                return "none";
            }
            let (status, uid) = validate(&login.name, &login.password);
            let status = if status == LoginStatus::Ok {
                let Some(uid) = uid else { return "mismatch" };
                let mut bytes = login.password.into_bytes();
                let installed = install_key(uid, &bytes);
                bytes.fill(0);
                if installed {
                    state().lock().unwrap().armed_until = Some(Instant::now() + KEY_TIMEOUT);
                    LoginStatus::Ok
                } else {
                    LoginStatus::Unsupported
                }
            } else {
                status
            };
            send_result(status);
            return match status {
                LoginStatus::Ok => "ready",
                LoginStatus::Mismatch => "mismatch",
                LoginStatus::NotFound => "notfound",
                _ => "unavailable",
            };
        }
        if armed {
            return "ready";
        }
        if host {
            if version < 12 {
                return "none";
            }
            let since = *host_seen.get_or_insert_with(Instant::now);
            if since.elapsed() >= IN_FLIGHT_GRACE {
                return "none";
            }
        } else {
            host_seen = None;
            if started.elapsed() >= HOST_WAIT {
                return "none";
            }
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

fn serve_arm(mut conn: UnixStream) {
    let _ = conn.set_read_timeout(Some(Duration::from_secs(2)));
    let Ok(clone) = conn.try_clone() else { return };
    let mut line = String::new();
    if BufReader::new(clone.take(16)).read_line(&mut line).is_err() {
        return;
    }
    if line.trim() != "arm" {
        return;
    }
    let answer = arm();
    let _ = conn.write_all(format!("{answer}\n").as_bytes());
}

pub fn start() {
    let listen = || -> std::io::Result<UnixListener> {
        std::fs::create_dir_all("/run/underlay")?;
        let _ = std::fs::remove_file(SOCKET);
        let listener = UnixListener::bind(SOCKET)?;
        std::fs::set_permissions(SOCKET, std::fs::Permissions::from_mode(0o600))?;
        Ok(listener)
    };
    let listener = match listen() {
        Ok(l) => l,
        Err(e) => return eprintln!("login: {SOCKET}: {e}"),
    };
    let spawned = std::thread::Builder::new().name("login".into()).spawn(move || {
        for conn in listener.incoming().flatten() {
            std::thread::spawn(move || serve_arm(conn));
        }
    });
    if let Err(e) = spawned {
        eprintln!("starting the login thread: {e}");
    }
}

/// `underlay-agent login-arm`, run by the bounded readiness unit before the
/// display manager starts. It never blocks display-manager startup for long
/// and never carries the password on the wire or in its arguments.
pub fn arm_cli() -> ! {
    let answer = (|| -> std::io::Result<String> {
        // The readiness unit is ordered after underlay-agent.service, which
        // is considered started as soon as it is forked. Give the agent a
        // bounded moment to bind its socket before asking for a key.
        let started = Instant::now();
        let mut conn = loop {
            match UnixStream::connect(SOCKET) {
                Ok(conn) => break conn,
                Err(_) if started.elapsed() < HOST_WAIT => {
                    std::thread::sleep(Duration::from_millis(50));
                }
                Err(e) => return Err(e),
            }
        };
        conn.set_read_timeout(Some(Duration::from_secs(6)))?;
        conn.set_write_timeout(Some(Duration::from_secs(2)))?;
        conn.write_all(b"arm\n")?;
        let mut answer = String::new();
        BufReader::new(conn).read_line(&mut answer)?;
        Ok(answer.trim().to_owned())
    })()
    .unwrap_or_else(|_| "none".to_owned());
    println!("{answer}");
    std::process::exit(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn key_names_are_plain() {
        assert_eq!(key_description(1000), "underlay-login-1000");
    }

    #[test]
    fn crypt_matches_only_the_right_password() {
        // Generated by libxcrypt with the traditional SHA-512 scheme.
        let hash =
            b"$6$underlay$dJ0nJclXkfcE.fHZ8K1D8n9ApkgtV.YK/Gncaa9aKN30hL/6pAmn8A3V0CkyzQU0mDiRxw3k/bhHFHx1kUHwr.";
        let candidate = crypt_password(b"underlay-test", hash).unwrap_or(None);
        assert!(candidate.is_some_and(|candidate| constant_eq(&candidate, hash)));
        let wrong = crypt_password(b"not-the-password", hash).unwrap_or(None);
        assert!(wrong.is_some_and(|wrong| !constant_eq(&wrong, hash)));
        assert!(!constant_eq(b"abc", b"abd"));
        assert!(constant_eq(b"abc", b"abc"));
    }
}
