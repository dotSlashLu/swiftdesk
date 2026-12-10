//! Session-scoped keyboard bridge for the macOS lock/login window.
//! Both ends verify the socket peer's audit token and code signature.
//! An ACK confirms a Quartz post, not consumption by a password field.
use base::message_proto::{key_event, ControlKey, KeyEvent, KeyboardMode};
use hbb_common::{libc, log};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeSet,
    fs::{self, File, OpenOptions},
    io::{self, BufRead, BufReader, Read, Write},
    os::unix::{
        fs::{FileTypeExt, MetadataExt, OpenOptionsExt, PermissionsExt},
        io::AsRawFd,
        net::{UnixListener, UnixStream},
    },
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering},
        Arc, Mutex,
    },
    time::{Duration, Instant},
};
const VERSION: u32 = 1;
const MAX_FRAME: usize = 4096;
const FLAGS_MASK: u64 = 0x00ff_0000;
const PREFIX: &str = "swiftdesk-input-";
static STOP: AtomicBool = AtomicBool::new(false);
static WORKERS: AtomicUsize = AtomicUsize::new(0);

extern "C" fn stop_helper(_: i32) {
    STOP.store(true, Ordering::Relaxed);
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, Deserialize, Serialize)]
pub struct Status {
    pub pid: u32,
    pub uid: u32,
    pub session: u32,
    pub graphical: bool,
    pub on_console: bool,
    pub locked: bool,
    pub accessibility: bool,
    pub post_event_access: bool,
}

impl Status {
    fn can_request_post_event_access(self) -> bool {
        self.uid != 0 && self.session != 0 && self.graphical && self.on_console && !self.locked
    }
}
#[repr(C)]
#[derive(Default)]
struct Peer {
    pid: u32,
    uid: u32,
    session: u32,
}
extern "C" {
    fn MacInputGetStatus(status: *mut Status);
    fn MacInputRequestPostEventAccess();
    fn MacInputTrustPeer(fd: i32, peer: *mut Peer) -> bool;
    fn MacInputPostKey(code: u16, down: bool, flags: u64, repeat: bool) -> i32;
    fn MacInputEventSelfTest() -> bool;
    fn MacInputLog(message: *const libc::c_char);
}

fn helper_log(message: &str) {
    eprintln!("login helper: {message}");
    if let Ok(message) = std::ffi::CString::new(message) {
        unsafe { MacInputLog(message.as_ptr()) };
    }
}
pub fn status() -> Status {
    let mut s = Status::default();
    unsafe { MacInputGetStatus(&mut s) };
    s
}

pub(crate) fn request_local_input_permission() {
    unsafe { MacInputRequestPostEventAccess() };
}
fn trusted_peer(stream: &UnixStream) -> io::Result<Peer> {
    let mut peer = Peer::default();
    if unsafe { MacInputTrustPeer(stream.as_raw_fd(), &mut peer) } {
        Ok(peer)
    } else {
        Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "peer signing requirement mismatch; reinstall helper after an ad-hoc rebuild",
        ))
    }
}
fn session_dir(uid: u32, session: u32) -> PathBuf {
    PathBuf::from("/tmp").join(format!("{PREFIX}{uid}-{session}"))
}
pub fn socket_path() -> PathBuf {
    let s = status();
    session_dir(s.uid, s.session).join("keyboard.sock")
}
#[derive(Debug, Deserialize, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum Command {
    Status,
    RequestPostEventAccess,
    Key { code: u16, down: bool, flags: u64 },
    Reset,
}
#[derive(Debug, Deserialize, Serialize)]
struct Request {
    version: u32,
    id: u64,
    #[serde(flatten)]
    command: Command,
}
#[derive(Debug, Deserialize, Serialize)]
struct Reply {
    version: u32,
    id: u64,
    posted: bool,
    error: Option<String>,
    status: Status,
    events_posted: u64,
    #[serde(default)]
    supports_permission_request: bool,
}
fn read_frame<R: BufRead>(reader: &mut R) -> io::Result<Option<Vec<u8>>> {
    let mut line = Vec::new();
    let n = reader
        .take((MAX_FRAME + 1) as u64)
        .read_until(b'\n', &mut line)?;
    if n == 0 {
        return Ok(None);
    }
    if n > MAX_FRAME || line.last() != Some(&b'\n') {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "oversize or truncated helper frame",
        ));
    }
    Ok(Some(line))
}
trait Backend: Send {
    fn status(&self) -> Status;
    fn post(&mut self, code: u16, down: bool, flags: u64, repeat: bool) -> Result<(), String>;
    fn request_post_event_access(&mut self);
}
struct Native;
impl Backend for Native {
    fn status(&self) -> Status {
        status()
    }

    fn request_post_event_access(&mut self) {
        unsafe { MacInputRequestPostEventAccess() };
    }

    fn post(&mut self, code: u16, down: bool, flags: u64, repeat: bool) -> Result<(), String> {
        match unsafe { MacInputPostKey(code, down, flags, repeat) } {
            0 => Ok(()),
            1 => Err("injector is not in the foreground graphical session".into()),
            2 => Err("injector lacks PostEvent/Accessibility permission".into()),
            _ => Err("CGEventCreateKeyboardEvent failed".into()),
        }
    }
}
struct Keyboard<B> {
    backend: B,
    held: BTreeSet<u16>,
    flags: u64,
    posted: u64,
}
impl<B: Backend> Keyboard<B> {
    fn new(backend: B) -> Self {
        Self {
            backend,
            held: BTreeSet::new(),
            flags: 0,
            posted: 0,
        }
    }
    fn key(&mut self, code: u16, down: bool, flags: u64) -> Result<(), String> {
        if code > 127 || flags & !FLAGS_MASK != 0 {
            return Err("invalid macOS virtual keycode or modifier flags".into());
        }
        // Fn has no modifier enum in the RustDesk protocol. Its raw keycode
        // supplies the state for subsequent keys on this connection.
        let flags = flags
            | if code != 63 && self.held.contains(&63) {
                1 << 23
            } else {
                0
            };
        self.backend
            .post(code, down, flags, down && self.held.contains(&code))?;
        if down {
            self.held.insert(code);
        } else {
            self.held.remove(&code);
        }
        self.flags = flags;
        self.posted += 1;
        Ok(())
    }
    fn reset(&mut self) -> Result<(), String> {
        let mut error = None;
        // Release ordinary keys before modifiers. Only release our own keys.
        let mut keys: Vec<_> = self.held.iter().copied().collect();
        keys.sort_by_key(|code| (modifier_flag(*code) != 0, *code));
        for code in keys {
            self.flags &= !modifier_flag(code);
            match self.backend.post(code, false, self.flags, false) {
                Ok(()) => {
                    self.held.remove(&code);
                    self.posted += 1;
                }
                Err(e) => error = Some(e),
            }
        }
        if let Some(e) = error {
            Err(e)
        } else {
            self.flags = 0;
            Ok(())
        }
    }
}
fn modifier_flag(code: u16) -> u64 {
    match code {
        54 | 55 => 1 << 20,
        56 | 60 => 1 << 17,
        57 => 1 << 16,
        58 | 61 => 1 << 19,
        59 | 62 => 1 << 18,
        63 => 1 << 23,
        _ => 0,
    }
}
struct Server<B> {
    keyboard: Keyboard<B>,
    owner: Option<u64>,
}
impl<B: Backend> Server<B> {
    fn reply(&mut self, peer: &Peer, connection: u64, req: Request) -> Reply {
        let mut posted = false;
        let result = if STOP.load(Ordering::Relaxed) {
            Err("helper is shutting down".into())
        } else if req.version != VERSION {
            Err("unsupported helper protocol version".into())
        } else {
            match req.command {
                Command::Status => Ok(()),
                Command::RequestPostEventAccess => {
                    let current = self.keyboard.backend.status();
                    if !current.can_request_post_event_access()
                        || peer.uid != current.uid
                        || peer.session != current.session
                    {
                        Err("Request permission from SwiftDesk on the unlocked Mac".into())
                    } else {
                        if !current.post_event_access {
                            self.keyboard.backend.request_post_event_access();
                        }
                        Ok(())
                    }
                }
                _ if self.owner.is_some_and(|owner| owner != connection) => {
                    Err("another core owns this keyboard connection".into())
                }
                Command::Key { code, down, flags } => {
                    // A session switch can temporarily prevent cleanup. Finish
                    // deferred releases before a new connection takes over.
                    let cleanup = if self.owner.is_none() {
                        self.keyboard.reset()
                    } else {
                        Ok(())
                    };
                    let result = cleanup.and_then(|()| self.keyboard.key(code, down, flags));
                    if result.is_ok() {
                        self.owner = Some(connection);
                        posted = true;
                    }
                    result
                }
                Command::Reset => {
                    let result = self.keyboard.reset();
                    if result.is_ok() {
                        self.owner = None;
                    }
                    result
                }
            }
        };
        Reply {
            version: VERSION,
            id: req.id,
            posted,
            error: result.err(),
            status: self.keyboard.backend.status(),
            events_posted: self.keyboard.posted,
            supports_permission_request: true,
        }
    }
    fn disconnected(&mut self, connection: u64) {
        if self.owner == Some(connection) {
            if let Err(e) = self.keyboard.reset() {
                helper_log(&format!("key release deferred: {e}"));
            }
            self.owner = None;
        }
    }
}
fn handle_stream<B: Backend>(
    stream: UnixStream,
    peer: Peer,
    id: u64,
    server: Arc<Mutex<Server<B>>>,
) {
    // Do not expire an idle input connection: losing the first character after
    // a quiet minute is particularly harmful when entering a password.
    let _ = stream.set_write_timeout(Some(Duration::from_secs(1)));
    let mut reader = BufReader::new(stream);
    while let Ok(Some(line)) = read_frame(&mut reader) {
        let Ok(req) = serde_json::from_slice::<Request>(&line) else {
            break;
        };
        let reply = server.lock().unwrap().reply(&peer, id, req);
        if serde_json::to_writer(reader.get_mut(), &reply).is_err()
            || reader.get_mut().write_all(b"\n").is_err()
        {
            break;
        }
    }
    server.lock().unwrap().disconnected(id);
}
struct ListenerGuard {
    path: PathBuf,
    _lock: File,
}
impl Drop for ListenerGuard {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.path);
    }
}
fn bind_listener(dir: &Path, uid: u32) -> io::Result<(UnixListener, ListenerGuard)> {
    match fs::create_dir(dir) {
        Ok(()) => fs::set_permissions(
            dir,
            fs::Permissions::from_mode(if uid == 0 { 0o755 } else { 0o700 }),
        )?,
        Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
        Err(e) => return Err(e),
    }
    let meta = fs::symlink_metadata(dir)?;
    if !meta.is_dir() || meta.uid() != uid || meta.mode() & 0o022 != 0 {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "unsafe helper directory",
        ));
    }
    let lock = OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open(dir.join("listener.lock"))?;
    if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        return Err(io::Error::new(
            io::ErrorKind::AddrInUse,
            "helper already serves this session",
        ));
    }
    let path = dir.join("keyboard.sock");
    if let Ok(meta) = fs::symlink_metadata(&path) {
        if !meta.file_type().is_socket() || meta.uid() != uid {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "unsafe helper socket",
            ));
        }
        fs::remove_file(&path)?;
    }
    let listener = UnixListener::bind(&path)?;
    // Root LoginWindow agents accept signed user cores. Both ends authenticate
    // before reading requests; group staff is not an authentication mechanism.
    fs::set_permissions(
        &path,
        fs::Permissions::from_mode(if uid == 0 { 0o666 } else { 0o600 }),
    )?;
    Ok((listener, ListenerGuard { path, _lock: lock }))
}
pub fn serve() -> std::process::ExitCode {
    let current = status();
    if !current.graphical || current.session == 0 {
        helper_log(&format!(
            "launch in LoginWindow/Aqua, not a system daemon: {current:?}"
        ));
        return std::process::ExitCode::FAILURE;
    }
    let (listener, _guard) =
        match bind_listener(&session_dir(current.uid, current.session), current.uid) {
            Ok(v) => v,
            Err(e) => {
                helper_log(&e.to_string());
                return std::process::ExitCode::FAILURE;
            }
        };
    helper_log(&format!(
        "listening at {}; status={}",
        socket_path().display(),
        serde_json::to_string(&current).unwrap()
    ));
    STOP.store(false, Ordering::Relaxed);
    unsafe {
        libc::signal(
            libc::SIGTERM,
            stop_helper as *const () as libc::sighandler_t,
        );
        libc::signal(libc::SIGINT, stop_helper as *const () as libc::sighandler_t);
    }
    if let Err(e) = listener.set_nonblocking(true) {
        helper_log(&e.to_string());
        return std::process::ExitCode::FAILURE;
    }
    let server = Arc::new(Mutex::new(Server {
        keyboard: Keyboard::new(Native),
        owner: None,
    }));
    static CONNECTION: AtomicU64 = AtomicU64::new(1);
    while !STOP.load(Ordering::Relaxed) {
        let mut poll = libc::pollfd {
            fd: listener.as_raw_fd(),
            events: libc::POLLIN,
            revents: 0,
        };
        if unsafe { libc::poll(&mut poll, 1, 500) } <= 0 {
            continue;
        }
        let Ok((stream, _)) = listener.accept() else {
            continue;
        };
        // BSD accept() inherits O_NONBLOCK from the listener. Each worker uses
        // blocking framed I/O; otherwise a normal scheduling gap becomes EOF.
        if let Err(e) = stream.set_nonblocking(false) {
            helper_log(&e.to_string());
            continue;
        }
        match trusted_peer(&stream) {
            Ok(peer) if peer.uid == 0 || peer.uid == current.uid || current.uid == 0 => {
                if WORKERS.fetch_add(1, Ordering::Relaxed) >= 16 {
                    WORKERS.fetch_sub(1, Ordering::Relaxed);
                    continue;
                }
                let server = server.clone();
                let id = CONNECTION.fetch_add(1, Ordering::Relaxed);
                std::thread::spawn(move || {
                    handle_stream(stream, peer, id, server);
                    WORKERS.fetch_sub(1, Ordering::Relaxed);
                });
            }
            _ => helper_log("rejected unauthenticated peer"),
        }
    }
    let _ = server.lock().unwrap().keyboard.reset();
    std::process::ExitCode::SUCCESS
}
struct Client {
    stream: Option<BufReader<UnixStream>>,
    next_id: u64,
    retry_at: Instant,
}
enum Forward {
    Posted,
    Unavailable(String),
    Uncertain(String),
}
impl Client {
    fn new() -> Self {
        Self {
            stream: None,
            next_id: 1,
            retry_at: Instant::now(),
        }
    }
    fn exchange(&mut self, command: Command) -> io::Result<Reply> {
        let id = self.next_id;
        self.next_id = self.next_id.wrapping_add(1);
        let reader = self.stream.as_mut().ok_or(io::ErrorKind::NotConnected)?;
        serde_json::to_writer(
            reader.get_mut(),
            &Request {
                version: VERSION,
                id,
                command,
            },
        )?;
        reader.get_mut().write_all(b"\n")?;
        let line = read_frame(reader)?.ok_or(io::ErrorKind::UnexpectedEof)?;
        let reply: Reply = serde_json::from_slice(&line)?;
        if reply.version != VERSION || reply.id != id {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "helper ACK does not match request",
            ));
        }
        Ok(reply)
    }
    fn connect_at(&mut self, path: &Path, local: Status) -> io::Result<Reply> {
        let stream = UnixStream::connect(path)?;
        stream.set_read_timeout(Some(Duration::from_millis(300)))?;
        stream.set_write_timeout(Some(Duration::from_millis(300)))?;
        let peer = trusted_peer(&stream)?;
        if peer.uid != 0 && peer.uid != local.uid {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "helper belongs to another user",
            ));
        }
        self.stream = Some(BufReader::new(stream));
        let reply = self.exchange(Command::Status)?;
        if reply.status.pid != peer.pid
            || reply.status.uid != peer.uid
            || reply.status.session != peer.session
            || !reply.status.graphical
            || !reply.status.on_console
            || reply.error.is_some()
        {
            self.stream = None;
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "helper is not the foreground session",
            ));
        }
        Ok(reply)
    }
    fn connect(&mut self, local: Status) -> io::Result<Reply> {
        let own = session_dir(local.uid, local.session).join("keyboard.sock");
        let mut candidates = vec![own.clone()];
        for entry in fs::read_dir("/tmp")?.flatten() {
            if !entry.file_name().to_string_lossy().starts_with(PREFIX) {
                continue;
            }
            let Ok(meta) = fs::symlink_metadata(entry.path()) else {
                continue;
            };
            if !meta.is_dir()
                || meta.mode() & 0o022 != 0
                || (meta.uid() != 0 && meta.uid() != local.uid)
            {
                continue;
            }
            let path = entry.path().join("keyboard.sock");
            if path != own && candidates.len() < 16 {
                candidates.push(path);
            }
        }
        let mut last = io::Error::new(io::ErrorKind::NotFound, "no session helper installed");
        for path in candidates {
            match self.connect_at(&path, local) {
                Ok(reply) => return Ok(reply),
                Err(e) => {
                    self.stream = None;
                    last = e;
                }
            }
        }
        Err(last)
    }
    fn send_key(&mut self, local: Status, code: u16, down: bool, flags: u64) -> Forward {
        if self.stream.is_none() {
            if Instant::now() < self.retry_at {
                return Forward::Unavailable("helper reconnect backoff".into());
            }
            match self.connect(local) {
                Ok(reply) => log::info!(
                    "keyboard helper pid={} uid={} session={} post_access={}",
                    reply.status.pid,
                    reply.status.uid,
                    reply.status.session,
                    reply.status.post_event_access
                ),
                Err(e) => {
                    self.retry_at = Instant::now() + Duration::from_secs(1);
                    return Forward::Unavailable(e.to_string());
                }
            }
        }
        match self.exchange(Command::Key { code, down, flags }) {
            Ok(reply) if reply.posted && reply.error.is_none() => Forward::Posted,
            Ok(reply) => {
                self.stream = None;
                Forward::Unavailable(
                    reply
                        .error
                        .unwrap_or_else(|| "helper did not post event".into()),
                )
            }
            Err(e) => {
                self.stream = None;
                // An event with a lost ACK may already have been posted. Never
                // replay it through another backend and duplicate a character.
                Forward::Uncertain(e.to_string())
            }
        }
    }
    fn reset(&mut self) {
        if self.stream.is_some() {
            let _ = self.exchange(Command::Reset);
        }
        self.stream = None;
        self.retry_at = Instant::now();
    }
}
struct Router<B = Native> {
    client: Client,
    local: Keyboard<B>,
    active: bool,
    warned_at: Instant,
}
impl Router<Native> {
    fn new() -> Self {
        Self {
            client: Client::new(),
            local: Keyboard::new(Native),
            active: false,
            warned_at: Instant::now() - Duration::from_secs(10),
        }
    }
}
impl<B: Backend> Router<B> {
    fn warn(&mut self, error: &str, local: Status) {
        if self.warned_at.elapsed() >= Duration::from_secs(5) {
            log::warn!("keyboard helper: {error}; injector={local:?}");
            self.warned_at = Instant::now();
        }
    }
    fn key(&mut self, local: Status, code: u16, down: bool, flags: u64) {
        // The headless core has no AppKit main loop. Even unlocked raw input
        // must use the thread-safe Quartz backend rather than Queue::main().
        if !self.active
            && !local.locked
            && local.graphical
            && local.on_console
            && local.post_event_access
        {
            if let Err(e) = self.local.key(code, down, flags) {
                self.warn(&e, local);
            }
            return;
        }
        self.active = true;
        if self.client.stream.is_none() && Instant::now() >= self.client.retry_at {
            // Release the local fallback before establishing a helper connection.
            // Its modifier state must not survive a backend transition.
            let _ = self.local.reset();
        }
        match self.client.send_key(local, code, down, flags) {
            Forward::Posted => {}
            Forward::Unavailable(e) => {
                self.warn(&e, local);
                if let Err(e) = self.local.key(code, down, flags) {
                    self.warn(&e, local);
                }
            }
            Forward::Uncertain(e) => {
                self.warn(&format!("ACK lost; event not replayed: {e}"), local)
            }
        }
    }
}
lazy_static::lazy_static! { static ref ROUTER: Mutex<Router> = Mutex::new(Router::new()); }
/// Called on the input receiver thread, before any AppKit main-queue dispatch.
/// Once the helper route is selected, keep it until disconnect so modifiers
/// held across unlock use the same state table.
pub(crate) fn handle_key(event: &KeyEvent) -> bool {
    let Some((code, flags)) = raw_key(event) else {
        return false;
    };
    ROUTER
        .lock()
        .unwrap()
        .key(status(), code, event.down, flags);
    true
}
pub(crate) fn reset() {
    let mut router = ROUTER.lock().unwrap();
    router.client.reset();
    let _ = router.local.reset();
    router.active = false;
}
fn raw_key(event: &KeyEvent) -> Option<(u16, u64)> {
    let code = match event.union.as_ref()? {
        key_event::Union::Chr(code)
            if event.mode.enum_value().ok() == Some(KeyboardMode::Map) && *code <= 127 =>
        {
            *code as u16
        }
        _ => return None,
    };
    let mut flags = 0;
    for modifier in &event.modifiers {
        flags |= match modifier.enum_value().ok()? {
            ControlKey::CapsLock => 1 << 16,
            ControlKey::Shift | ControlKey::RShift => 1 << 17,
            ControlKey::Control | ControlKey::RControl => 1 << 18,
            ControlKey::Alt | ControlKey::RAlt => 1 << 19,
            ControlKey::Meta | ControlKey::RWin => 1 << 20,
            ControlKey::NumLock => 1 << 21,
            _ => 0,
        };
    }
    if code == 63 && event.down {
        flags |= 1 << 23;
    }
    Some((code, flags))
}
#[derive(Default, Serialize)]
pub(crate) struct PermissionReport {
    helper_available: bool,
    ready: bool,
    can_request: bool,
    message: Option<String>,
}

pub(crate) fn permission_report(request: bool) -> PermissionReport {
    let local = status();
    if !local.can_request_post_event_access() {
        return PermissionReport {
            message: Some("Open SwiftDesk on the unlocked Mac to set up keyboard access.".into()),
            ..Default::default()
        };
    }

    // Permission setup targets the logged-in user's agent. Normal input may
    // also route to LoginWindow, which must never show a permission prompt.
    let mut client = Client::new();
    let path = session_dir(local.uid, local.session).join("keyboard.sock");
    let reply = match client.connect_at(&path, local) {
        Ok(reply) if reply.status.uid == local.uid && reply.status.session == local.session => {
            reply
        }
        _ => {
            return PermissionReport {
                message: Some(
                    "The login helper is unavailable in your current desktop session.".into(),
                ),
                ..Default::default()
            };
        }
    };

    let mut report = PermissionReport {
        helper_available: true,
        ready: reply.status.post_event_access,
        can_request: reply.supports_permission_request && !reply.status.post_event_access,
        message: None,
    };
    if report.ready {
        return report;
    }
    if !reply.supports_permission_request {
        report.message = Some(
            "Update the login helper for in-app requests, or allow it in System Settings.".into(),
        );
    } else if request {
        match client.exchange(Command::RequestPostEventAccess) {
            Ok(reply) => {
                report.ready = reply.status.post_event_access;
                report.can_request = !report.ready;
                report.message = reply.error.or_else(|| {
                    (!report.ready).then(|| {
                        "Approve the login helper in System Settings, then return to SwiftDesk."
                            .into()
                    })
                });
            }
            Err(err) => {
                report.message = Some(format!("Could not confirm the permission request: {err}"))
            }
        }
    }
    report
}

/// Read-only diagnostics: never sends a key or changes the lock state.
pub fn diagnose() -> std::process::ExitCode {
    let local = status();
    let reply = Client::new().connect(local);
    let event_ok = unsafe { MacInputEventSelfTest() };
    let ready = event_ok
        && reply
            .as_ref()
            .is_ok_and(|reply| reply.status.post_event_access);
    println!("{}", serde_json::to_string_pretty(&serde_json::json!({
        "injector": local, "socket": socket_path(), "event_construction_ok": event_ok, "ready": ready,
        "helper": reply.as_ref().ok(), "helper_error": reply.as_ref().err().map(ToString::to_string),
        "note": "No input was posted. ACKs confirm Quartz posts, not consumption by a password field."
    })).unwrap());
    if ready {
        std::process::ExitCode::SUCCESS
    } else {
        std::process::ExitCode::FAILURE
    }
}
#[cfg(test)]
#[path = "login_helper_tests.rs"]
mod tests;
