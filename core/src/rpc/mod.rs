//! The SwiftDesk core service.
//!
//! The Swift app never links Rust and never speaks the RustDesk wire protocol.
//! It connects to this service over a Unix socket and exchanges:
//!
//! * JSON control frames (requests with an `id`, responses, events), and
//! * binary video frames, one per decoded image.
//!
//! Frame layout on the wire:
//!
//! ```text
//! | u32 be length | u8 kind | payload (length bytes) |
//! ```
//!
//! `kind == 0` is UTF-8 JSON, `kind == 1` is a video frame:
//!
//! ```text
//! | 16B session uuid | u32 width | u32 height | u32 stride | u32 seq | u32 display |
//! | BGRA pixels (stride * height), treated as opaque |
//! | optional UTF-8 display name (remaining bytes) |
//! ```

use base::{
    config::keys::{
        OPTION_ALLOW_INSECURE_TLS_FALLBACK, OPTION_ALLOW_WEBSOCKET, OPTION_DIRECT_ACCESS_PORT,
        OPTION_DIRECT_SERVER, OPTION_DISABLE_UDP,
    },
    message_proto::*,
};
use hbb_common::{
    config::Config,
    log,
    rendezvous_proto::ConnType,
    tokio::{
        self,
        io::{AsyncReadExt, AsyncWrite, AsyncWriteExt},
        net::{UnixListener, UnixStream},
        sync::{mpsc, Notify},
    },
    ResultType,
};
use serde_json::{json, Value};
use std::{
    collections::VecDeque,
    num::NonZeroU16,
    path::PathBuf,
    sync::{Arc, Mutex},
    time::Duration,
};

mod handler;
mod input;
mod mock;
mod permissions;
mod session;
pub mod shm;

pub use handler::RpcHandler;
pub use session::{get_cur_session, CUR_SESSION};

const SOCKET_NAME: &str = "core.sock";
const MAX_CONTROL_FRAME: usize = 64 * 1024 * 1024;

pub enum VideoPayload {
    Inline(Vec<u8>),
    Shm {
        slot: u32,
        generation: u32,
        pixel_format: u32,
    },
}

pub struct VideoFrameOut {
    pub session: [u8; 16],
    pub display: u32,
    pub display_name: String,
    pub width: u32,
    pub height: u32,
    pub stride: u32,
    pub seq: u32,
    pub payload: VideoPayload,
}

#[derive(Default)]
struct PendingVideoFrames {
    frames: Mutex<VecDeque<VideoFrameOut>>,
    ready: Notify,
}

impl PendingVideoFrames {
    fn push(&self, frame: VideoFrameOut) {
        let mut frames = self.frames.lock().unwrap();
        // One pending frame per display. Preserve the ordering of displays
        // already waiting to write, even if one updates faster than another.
        if let Some(pending) = frames.iter_mut().find(|pending| {
            pending.session == frame.session && pending.display == frame.display
        }) {
            *pending = frame;
        } else {
            if frames.len() == 2 {
                frames.pop_front();
            }
            frames.push_back(frame);
        }
        drop(frames);
        self.ready.notify_one();
    }

    async fn next(&self) -> VideoFrameOut {
        loop {
            if let Some(frame) = self.frames.lock().unwrap().pop_front() {
                return frame;
            }
            self.ready.notified().await;
        }
    }
}

struct UiOutput {
    control: mpsc::UnboundedSender<String>,
    frames: Arc<PendingVideoFrames>,
    shm: Arc<Mutex<Option<Arc<shm::ShmVideoRing>>>>,
}

static OUT: Mutex<Option<UiOutput>> = Mutex::new(None);

/// True when another core already serves the UI socket. Used to make a duplicate launch exit
/// before it starts a second host server and races the first one for incoming connections.
pub fn is_running() -> bool {
    let path = socket_path();
    path.exists() && std::os::unix::net::UnixStream::connect(&path).is_ok()
}

pub fn socket_path() -> PathBuf {
    let dir = dirs_path();
    dir.join(SOCKET_NAME)
}

fn dirs_path() -> PathBuf {
    if let Some(home) = std::env::var_os("HOME") {
        PathBuf::from(home)
            .join("Library")
            .join("Application Support")
            .join("SwiftDesk")
    } else {
        std::env::temp_dir().join("SwiftDesk")
    }
}

/// Sends an event to the connected UI. Silent when nobody is listening: the
/// core keeps running for unattended access.
pub fn emit(event: &str, data: Value) {
    let msg = json!({ "event": event, "data": data }).to_string();
    send_text(msg);
}

pub fn send_text(text: String) {
    if let Some(out) = OUT.lock().unwrap().as_ref() {
        let _ = out.control.send(text);
    }
}

pub fn send_frame(frame: VideoFrameOut) {
    use std::sync::atomic::{AtomicBool, Ordering};
    static NO_UI_LOGGED: AtomicBool = AtomicBool::new(false);

    let Some(frames) = OUT.lock().unwrap().as_ref().map(|out| out.frames.clone()) else {
        if !NO_UI_LOGGED.swap(true, Ordering::Relaxed) {
            log::warn!("dropping video frame: no UI socket connected");
        }
        return;
    };
    frames.push(frame);
}

/// Sends a BGRA frame using the negotiated zero-copy shared-memory ring buffer
/// when available, falling back seamlessly to inline socket frames (`kind == 1`)
/// for clients that did not opt in to SHM.
pub fn send_frame_bgra(
    session: [u8; 16],
    display: u32,
    display_name: &str,
    width: u32,
    height: u32,
    stride: u32,
    seq: u32,
    bgra: &[u8],
) {
    use std::sync::atomic::{AtomicBool, Ordering};
    static NO_UI_LOGGED: AtomicBool = AtomicBool::new(false);

    let target = {
        let guard = OUT.lock().unwrap();
        guard
            .as_ref()
            .map(|out| (out.frames.clone(), out.shm.lock().unwrap().clone()))
    };
    let Some((frames, shm)) = target else {
        if !NO_UI_LOGGED.swap(true, Ordering::Relaxed) {
            log::warn!("dropping video frame: no UI socket connected");
        }
        return;
    };

    if let Some(ring) = shm {
        if let Some((slot, aligned_stride)) = ring.write_bgra(bgra, width, height, stride) {
            frames.push(VideoFrameOut {
                session,
                display,
                display_name: display_name.to_owned(),
                width,
                height,
                stride: aligned_stride,
                seq,
                payload: VideoPayload::Shm {
                    slot,
                    generation: ring.generation(),
                    pixel_format: 0,
                },
            });
            return;
        }
    }

    let expected = (stride as usize).saturating_mul(height as usize);
    if bgra.len() < expected {
        return;
    }
    frames.push(VideoFrameOut {
        session,
        display,
        display_name: display_name.to_owned(),
        width,
        height,
        stride,
        seq,
        payload: VideoPayload::Inline(bgra[..expected].to_vec()),
    });
}

static LISTENER: Mutex<Option<std::os::unix::net::UnixListener>> = Mutex::new(None);
static SHUTDOWN: Notify = Notify::const_new();

/// Binds the UI socket before the host server starts. Returns false when another core already
/// owns it, so a duplicate launch exits without starting a second host server.
pub fn acquire_listener() -> ResultType<bool> {
    let dir = dirs_path();
    std::fs::create_dir_all(&dir)?;
    shm::cleanup_stale_files(&dir);
    let path = dir.join(SOCKET_NAME);
    if path.exists() {
        if std::os::unix::net::UnixStream::connect(&path).is_ok() {
            return Ok(false);
        }
        // A stale socket from a previous run: nothing answers on it.
        let _ = std::fs::remove_file(&path);
    }
    let listener = std::os::unix::net::UnixListener::bind(&path)?;
    let _ = std::fs::set_permissions(
        &path,
        std::os::unix::fs::PermissionsExt::from_mode(0o600),
    );
    *LISTENER.lock().unwrap() = Some(listener);
    Ok(true)
}

/// Keep the host's native main run loop alive while RPC runs on its own thread.
#[cfg(target_os = "macos")]
pub fn serve_with_main_run_loop() -> ResultType<()> {
    let (send, receive) = std::sync::mpsc::sync_channel(1);
    let worker = std::thread::spawn(move || {
        let _ = send.send(serve());
    });
    loop {
        match receive.try_recv() {
            Ok(result) => {
                let _ = worker.join();
                return result;
            }
            Err(std::sync::mpsc::TryRecvError::Disconnected) => {
                let _ = worker.join();
                hbb_common::bail!("The core control service stopped unexpectedly");
            }
            Err(std::sync::mpsc::TryRecvError::Empty) => {}
        }
        let started = std::time::Instant::now();
        unsafe {
            extern "C" { fn MacPumpMainRunLoop(); }
            MacPumpMainRunLoop();
        }
        // A run loop with no sources can return immediately during startup.
        std::thread::sleep(Duration::from_millis(50).saturating_sub(started.elapsed()));
    }
}

/// Runs the local control service on the listener acquired by [`acquire_listener`].
pub fn serve() -> ResultType<()> {
    let listener = LISTENER
        .lock()
        .unwrap()
        .take()
        .ok_or_else(|| hbb_common::anyhow::anyhow!("core socket was not acquired"))?;
    listener.set_nonblocking(true)?;
    let path = socket_path();

    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()?;
    rt.block_on(async move {
        let listener = UnixListener::from_std(listener)?;
        log::info!("core service listening on {}", path.display());

        // The host side is started by `core_main` for a plain launch; this
        // service only owns the UI-facing socket.

        loop {
            let accepted = tokio::select! {
                _ = SHUTDOWN.notified() => break,
                accepted = listener.accept() => accepted,
            };
            match accepted {
                Ok((stream, _)) => {
                    tokio::spawn(async move {
                        if let Err(err) = handle_client(stream).await {
                            log::warn!("core client disconnected: {}", err);
                        }
                        *OUT.lock().unwrap() = None;
                    });
                }
                Err(err) => {
                    log::warn!("core accept failed: {}", err);
                    tokio::time::sleep(Duration::from_millis(200)).await;
                }
            }
        }
        session::close_all();
        let _ = tokio::task::spawn_blocking(|| {
            crate::server::input_service::fix_key_down_timeout_at_exit();
            crate::login_helper::reset();
            crate::platform::macos::adaptive_display::force_hide()
        }).await;
        Ok::<(), hbb_common::anyhow::Error>(())
    })?;
    Ok(())
}

async fn handle_client(stream: UnixStream) -> ResultType<()> {
    let (mut reader, mut writer) = stream.into_split();
    let (control, mut control_rx) = mpsc::unbounded_channel();
    let frames = Arc::new(PendingVideoFrames::default());
    let shm = Arc::new(Mutex::new(None));
    *OUT.lock().unwrap() = Some(UiOutput {
        control,
        frames: Arc::clone(&frames),
        shm: Arc::clone(&shm),
    });

    let writer_task = tokio::spawn(async move {
        // Send display state and RPC replies ahead of pending video.
        loop {
            let result = tokio::select! {
                biased;
                text = control_rx.recv() => match text {
                    Some(text) => writer.write_all(&encode_frame(0, text.as_bytes())).await,
                    None => break,
                },
                frame = frames.next() => write_video_frame(&mut writer, &frame).await,
            };
            if result.is_err() {
                break;
            }
        }
        let _ = writer.shutdown().await;
    });

    loop {
        let mut len_buf = [0u8; 4];
        if reader.read_exact(&mut len_buf).await.is_err() {
            break;
        }
        let len = u32::from_be_bytes(len_buf) as usize;
        if len == 0 || len > MAX_CONTROL_FRAME {
            log::warn!("core client sent an invalid frame length {}", len);
            break;
        }
        let mut kind = [0u8; 1];
        reader.read_exact(&mut kind).await?;
        let mut payload = vec![0u8; len];
        reader.read_exact(&mut payload).await?;
        if kind[0] != 0 {
            continue;
        }
        let text = match String::from_utf8(payload) {
            Ok(text) => text,
            Err(_) => continue,
        };
        let msg: Value = match serde_json::from_str(&text) {
            Ok(msg) => msg,
            Err(err) => {
                log::warn!("core client sent invalid JSON: {}", err);
                continue;
            }
        };
        dispatch(msg).await;
    };

    writer_task.abort();
    session::close_all();
    Ok(())
}

async fn write_video_frame(
    writer: &mut (impl AsyncWrite + Unpin),
    frame: &VideoFrameOut,
) -> std::io::Result<()> {
    match &frame.payload {
        VideoPayload::Inline(data) => {
            let length = (36 + data.len() + frame.display_name.len()) as u32;
            let mut header = [0u8; 5 + 36];
            header[0..4].copy_from_slice(&length.to_be_bytes());
            header[4] = 1;
            header[5..21].copy_from_slice(&frame.session);
            header[21..25].copy_from_slice(&frame.width.to_be_bytes());
            header[25..29].copy_from_slice(&frame.height.to_be_bytes());
            header[29..33].copy_from_slice(&frame.stride.to_be_bytes());
            header[33..37].copy_from_slice(&frame.seq.to_be_bytes());
            header[37..41].copy_from_slice(&frame.display.to_be_bytes());
            writer.write_all(&header).await?;
            writer.write_all(data).await?;
            if !frame.display_name.is_empty() {
                writer.write_all(frame.display_name.as_bytes()).await?;
            }
            Ok(())
        }
        VideoPayload::Shm {
            slot,
            generation,
            pixel_format,
        } => {
            let name_bytes = frame.display_name.as_bytes();
            let length = (48 + name_bytes.len()) as u32;
            let mut buf = Vec::with_capacity(5 + 48 + name_bytes.len());
            buf.extend_from_slice(&length.to_be_bytes());
            buf.push(2);
            buf.extend_from_slice(&frame.session);
            for field in [
                frame.width,
                frame.height,
                frame.stride,
                frame.seq,
                frame.display,
                *slot,
                *generation,
                *pixel_format,
            ] {
                buf.extend_from_slice(&field.to_be_bytes());
            }
            buf.extend_from_slice(name_bytes);
            writer.write_all(&buf).await
        }
    }
}

fn encode_frame(kind: u8, payload: &[u8]) -> Vec<u8> {
    let mut buf = Vec::with_capacity(5 + payload.len());
    buf.extend_from_slice(&(payload.len() as u32).to_be_bytes());
    buf.push(kind);
    buf.extend_from_slice(payload);
    buf
}

async fn dispatch(msg: Value) {
    let id = msg.get("id").and_then(|v| v.as_u64());
    let method = msg.get("method").and_then(|v| v.as_str()).unwrap_or("");
    let params = msg.get("params").cloned().unwrap_or(Value::Null);

    let result = match method {
        "hello" | "status" => Ok(status()),
        "video.enable_shm" => enable_shm_video(),
        "core.shutdown" => {
            // Give the response a chance to flush before closing the control listener.
            tokio::spawn(async {
                tokio::time::sleep(Duration::from_millis(150)).await;
                SHUTDOWN.notify_one();
            });
            Ok(json!({ "ok": true }))
        }
        "host.permissions" => tokio::task::spawn_blocking(|| permissions::report(None))
            .await
            .map_err(|err| err.to_string()),
        "host.request_permission" => match permissions::Permission::parse(
            params.get("permission").and_then(Value::as_str),
        ) {
            Ok(permission) => tokio::task::spawn_blocking(move || permissions::report(Some(permission)))
                .await
                .map_err(|err| err.to_string()),
            Err(err) => Err(err),
        },
        "session.start" => session::start(&params),
        "session.close" => session::close(&params),
        "session.continue_insecure" => session::continue_insecure(&params),
        "session.reject_insecure" => session::reject_insecure(&params),
        "session.input" => input::handle(&params),
        "session.viewport" => session::viewport(&params),
        "session.physical_display" => session::physical_display(&params),
        "session.displays" => session::displays(&params),
        "session.capture_displays" => session::capture_displays(&params),
        "session.toggle_option" => session::toggle_option(&params),
        "session.set_fps" => session::set_fps(&params),
        "session.switch_display" => session::switch_display(&params),
        "host.keyboard_permission" | "host.request_keyboard_permission" => {
            let request = method == "host.request_keyboard_permission";
            tokio::task::spawn_blocking(move || crate::login_helper::permission_report(request))
                .await
                .map(|report| json!(report))
                .map_err(|err| err.to_string())
        }
        "host.debug_click" => {
            #[cfg(target_os = "macos")]
            unsafe {
                unsafe extern "C" {
                    fn MacDebugClick(x: f64, y: f64);
                }
                MacDebugClick(
                    params.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0),
                    params.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0),
                );
            }
            Ok(json!({ "ok": true }))
        }
        "host.debug_key" => {
            #[cfg(target_os = "macos")]
            unsafe {
                unsafe extern "C" {
                    fn MacDebugKey(code: u16);
                }
                MacDebugKey(params.get("code").and_then(|v| v.as_u64()).unwrap_or(0) as u16);
            }
            Ok(json!({ "ok": true }))
        }
        "host.restore_displays" => {
            #[cfg(target_os = "macos")]
            match tokio::task::spawn_blocking(crate::platform::macos::adaptive_display::force_hide).await {
                Ok(Ok(())) => Ok(json!({ "ok": true })),
                Ok(Err(err)) => Err(err.to_string()),
                Err(err) => Err(err.to_string()),
            }
            #[cfg(not(target_os = "macos"))]
            Err("Physical display recovery is only available on macOS".into())
        }
        "settings.get" => Ok(json!({
            "custom-rendezvous-server": Config::get_option("custom-rendezvous-server"),
            "relay-server": Config::get_option("relay-server"),
            "api-server": Config::get_option("api-server"),
            "key": Config::get_option("key"),
            (OPTION_ALLOW_WEBSOCKET): Config::get_option(OPTION_ALLOW_WEBSOCKET),
            (OPTION_ALLOW_INSECURE_TLS_FALLBACK): Config::get_option(OPTION_ALLOW_INSECURE_TLS_FALLBACK),
            (OPTION_DISABLE_UDP): Config::get_option(OPTION_DISABLE_UDP),
            (OPTION_DIRECT_SERVER): Config::get_option(OPTION_DIRECT_SERVER),
            (OPTION_DIRECT_ACCESS_PORT): crate::rendezvous_mediator::configured_direct_access_port()
                .map(|port| port.to_string()).unwrap_or_default(),
        })),
        "settings.set" => set_network_settings(&params).await,
        "host.set_password" => match params.get("password").and_then(|value| value.as_str()) {
            Some(password) if Config::set_permanent_password(password) => Ok(json!({ "ok": true })),
            Some(_) => Err("failed to set the permanent password".to_owned()),
            None => Err("password is required".to_owned()),
        },
        "host.use_password_approval" => {
            let mut options = Config::get_options();
            options.insert("approve-mode".into(), "password".into());
            match crate::ipc::set_options_async(options).await {
                Ok(()) => Ok(json!({ "ok": true })),
                Err(err) => Err(format!("failed to enable password approval: {err}")),
            }
        }
        _ => Err(format!("unknown method `{method}`")),
    };

    let response = match (id, result) {
        (Some(id), Ok(value)) => json!({ "id": id, "result": value }),
        (Some(id), Err(err)) => json!({ "id": id, "error": { "message": err } }),
        (None, Err(err)) => {
            log::warn!("core request failed: {}", err);
            return;
        }
        (None, Ok(_)) => return,
    };
    send_text(response.to_string());
}

async fn set_network_settings(params: &Value) -> Result<Value, String> {
    const NETWORK_KEYS: &[&str] = &[
        "custom-rendezvous-server",
        "relay-server",
        "api-server",
        "key",
        OPTION_ALLOW_WEBSOCKET,
        OPTION_ALLOW_INSECURE_TLS_FALLBACK,
        OPTION_DISABLE_UDP,
        OPTION_DIRECT_SERVER,
        OPTION_DIRECT_ACCESS_PORT,
    ];
    let values = params
        .get("values")
        .and_then(Value::as_object)
        .ok_or("values is required")?;
    if let Some(port) = values.get(OPTION_DIRECT_ACCESS_PORT) {
        match port {
            Value::Null => {}
            Value::String(port) if port.is_empty() || port.parse::<NonZeroU16>().is_ok() => {}
            _ => return Err("Enter a TCP port between 1 and 65535.".to_owned()),
        }
    }

    let mut options = Config::get_options();
    for (key, value) in values {
        if !NETWORK_KEYS.contains(&key.as_str()) {
            continue;
        }
        match value.as_str() {
            Some("") | None => {
                options.remove(key);
            }
            Some(value) => {
                options.insert(key.clone(), value.to_owned());
            }
        }
    }
    crate::ipc::set_options_async(options)
        .await
        .map_err(|error| format!("failed to apply settings: {error}"))?;
    Ok(json!({ "ok": true }))
}

fn enable_shm_video() -> Result<Value, String> {
    let shm_slot = {
        let guard = OUT.lock().unwrap();
        guard
            .as_ref()
            .map(|out| Arc::clone(&out.shm))
            .ok_or_else(|| "no UI client connected".to_owned())?
    };
    let ring = shm::ShmVideoRing::create(&dirs_path())
        .or_else(|_| shm::ShmVideoRing::create(&std::env::temp_dir().join("SwiftDesk")))
        .map_err(|err| format!("failed to create shared-memory video ring: {err}"))?;
    let ring = Arc::new(ring);
    let info = json!({
        "path": ring.path().to_string_lossy(),
        "slots": ring.num_slots(),
        "slot_size": ring.slot_size(),
        "generation": ring.generation(),
    });
    *shm_slot.lock().unwrap() = Some(ring);
    Ok(info)
}

fn status() -> Value {
    let (virtual_display, physical_displays_disabled) = crate::platform::macos::adaptive_display::status();
    let temporary_password = hbb_common::password_security::temporary_enabled()
        .then(hbb_common::password_security::temporary_password)
        .unwrap_or_default();
    json!({
        "app": "SwiftDesk",
        "version": crate::VERSION,
        "id": Config::get_id(),
        "platform": "macOS",
        "host_running": crate::common::is_server_running(),
        "screen_locked": cfg!(target_os = "macos") && crate::platform::is_locked(),
        "single_display": physical_displays_disabled,
        "virtual_display_id": virtual_display.map(|id| id.to_string()).unwrap_or_default(),
        "temporary_password": temporary_password,
        "permanent_password_set": Config::has_permanent_password(),
        "approve_mode": format!("{:?}", hbb_common::password_security::approve_mode()).to_lowercase(),
    })
}

impl Drop for VideoFrameOut {
    fn drop(&mut self) {}
}

#[allow(dead_code)]
fn _assert_send() {
    fn assert_send<T: Send>() {}
    assert_send::<ConnType>();
    assert_send::<PeerInfo>();
}

#[cfg(test)]
mod viewport_tests {
    use super::*;
    static UI_TEST: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

    #[tokio::test]
    async fn slow_ui_gets_the_latest_frame_for_each_display() {
        let frames = PendingVideoFrames::default();
        let frame = |display, seq| VideoFrameOut {
            session: [0; 16],
            display,
            display_name: display.to_string(),
            width: 1,
            height: 1,
            stride: 4,
            seq,
            payload: VideoPayload::Inline(vec![0; 4]),
        };
        frames.push(frame(0u32, 1));
        frames.push(frame(1, 2));
        frames.push(frame(0, 3));
        frames.push(frame(0, 4));

        let first = frames.next().await;
        assert_eq!((first.display, first.seq), (0, 4));
        let second = frames.next().await;
        assert_eq!((second.display, second.seq), (1, 2));
        assert!(frames.frames.lock().unwrap().is_empty());
    }

    async fn next_message(client: &mut UnixStream) -> (u8, Vec<u8>) {
        let length = client.read_u32().await.unwrap() as usize;
        let kind = client.read_u8().await.unwrap();
        let mut payload = vec![0; length];
        client.read_exact(&mut payload).await.unwrap();
        (kind, payload)
    }

    async fn next_response(client: &mut UnixStream, id: u64) -> Value {
        loop {
            let (kind, payload) = next_message(client).await;
            if kind == 0 {
                let response: Value = serde_json::from_slice(&payload).unwrap();
                if response["id"] == id { return response; }
            }
        }
    }

    #[tokio::test]
    async fn mock_viewport_reports_applied_dimensions_and_matching_frames() {
        let _guard = UI_TEST.lock().await;
        let (mut client, server) = UnixStream::pair().unwrap();
        let task = tokio::spawn(handle_client(server));
        tokio::time::timeout(Duration::from_secs(5), async {
            let start = json!({ "id": 1, "method": "session.start", "params": { "peer_id": "mock" } });
            client.write_all(&encode_frame(0, start.to_string().as_bytes())).await.unwrap();
            let session_id = loop {
                let (kind, payload) = next_message(&mut client).await;
                if kind == 0 {
                    let message: Value = serde_json::from_slice(&payload).unwrap();
                    if message["id"] == 1 {
                        break message["result"]["session_id"].as_str().unwrap().to_owned();
                    }
                }
            };
            let viewport = json!({ "id": 2, "method": "session.viewport", "params": {
                "session_id": session_id, "request_id": 9, "width": 1024, "height": 384,
            }});
            client.write_all(&encode_frame(0, viewport.to_string().as_bytes())).await.unwrap();
            let mut received_state = false;
            loop {
                let (kind, payload) = next_message(&mut client).await;
                if kind == 0 {
                    let message: Value = serde_json::from_slice(&payload).unwrap();
                    if message["event"] == "session.display_state" && message["data"]["request_id"] == 9 {
                        assert_eq!(message["data"]["displays"][0]["width"], 1280);
                        assert_eq!(message["data"]["displays"][0]["height"], 480);
                        received_state = true;
                    }
                } else if u32::from_be_bytes(payload[16..20].try_into().unwrap()) == 1280
                    && u32::from_be_bytes(payload[20..24].try_into().unwrap()) == 480 {
                    assert!(received_state);
                    assert_eq!(&payload[36..40], &[96, 0, 0, 255]); // Top-left mock pixel in BGRA.
                    assert!(payload.ends_with(b"mock"));
                    break;
                }
            }
        }).await.unwrap();
        drop(client);
        task.await.unwrap().unwrap();
        *OUT.lock().unwrap() = None;
    }

    #[tokio::test]
    async fn control_transport_rejects_bulk_permission_requests_and_acknowledges_shutdown() {
        let _guard = UI_TEST.lock().await;
        let (mut client, server) = UnixStream::pair().unwrap();
        let task = tokio::spawn(handle_client(server));
        tokio::time::timeout(Duration::from_secs(5), async {
            // An invalid bulk request must fail without invoking any native permission API.
            let request = json!({ "id": 1, "method": "host.request_permission", "params": { "permission": "all" } });
            client.write_all(&encode_frame(0, request.to_string().as_bytes())).await.unwrap();
            let response = next_response(&mut client, 1).await;
            assert_eq!(response["id"], 1);
            assert!(response["error"]["message"].is_string());
            assert!(response.get("result").is_none());

            let request = json!({ "id": 2, "method": "core.shutdown" });
            client.write_all(&encode_frame(0, request.to_string().as_bytes())).await.unwrap();
            let response = next_response(&mut client, 2).await;
            assert_eq!(response["id"], 2);
            assert_eq!(response["result"]["ok"], true);
            // Consume the signal in the test; do not start or stop a real host service.
            SHUTDOWN.notified().await;
        }).await.unwrap();
        drop(client);
        task.await.unwrap().unwrap();
        *OUT.lock().unwrap() = None;
    }

    #[tokio::test]
    async fn network_settings_expose_direct_access_and_reject_out_of_range_ports() {
        let _guard = UI_TEST.lock().await;
        let (mut client, server) = UnixStream::pair().unwrap();
        let task = tokio::spawn(handle_client(server));
        tokio::time::timeout(Duration::from_secs(5), async {
            let get = json!({ "id": 1, "method": "settings.get" });
            client
                .write_all(&encode_frame(0, get.to_string().as_bytes()))
                .await
                .unwrap();
            let settings = next_response(&mut client, 1).await;
            assert!(settings["result"][OPTION_DIRECT_SERVER].is_string());
            assert!(settings["result"][OPTION_DIRECT_ACCESS_PORT].is_string());

            for (id, port) in [(2, "0"), (3, "65536")] {
                let set = json!({ "id": id, "method": "settings.set", "params": { "values": {
                    (OPTION_DIRECT_SERVER): "Y", (OPTION_DIRECT_ACCESS_PORT): port,
                }}});
                client
                    .write_all(&encode_frame(0, set.to_string().as_bytes()))
                    .await
                    .unwrap();
                let response = next_response(&mut client, id).await;
                assert_eq!(
                    response["error"]["message"],
                    "Enter a TCP port between 1 and 65535."
                );
            }
        })
        .await
        .unwrap();
        drop(client);
        task.await.unwrap().unwrap();
        *OUT.lock().unwrap() = None;
    }

    #[tokio::test]
    async fn shm_video_delivers_compact_notifications_and_aligned_pixels() {
        let _guard = UI_TEST.lock().await;
        let (mut client, server) = UnixStream::pair().unwrap();
        let task = tokio::spawn(handle_client(server));
        tokio::time::timeout(Duration::from_secs(5), async {
            let enable = json!({ "id": 1, "method": "video.enable_shm" });
            client
                .write_all(&encode_frame(0, enable.to_string().as_bytes()))
                .await
                .unwrap();
            let resp = next_response(&mut client, 1).await;
            let shm_path = resp["result"]["path"].as_str().unwrap().to_owned();
            let slot_size = resp["result"]["slot_size"].as_u64().unwrap() as usize;
            let generation = resp["result"]["generation"].as_u64().unwrap() as u32;

            let start = json!({ "id": 2, "method": "session.start", "params": { "peer_id": "mock" } });
            client
                .write_all(&encode_frame(0, start.to_string().as_bytes()))
                .await
                .unwrap();
            let _ = next_response(&mut client, 2).await;

            loop {
                let (kind, payload) = next_message(&mut client).await;
                if kind == 2 {
                    assert!(payload.len() >= 48);
                    let width = u32::from_be_bytes(payload[16..20].try_into().unwrap());
                    let height = u32::from_be_bytes(payload[20..24].try_into().unwrap());
                    let stride = u32::from_be_bytes(payload[24..28].try_into().unwrap());
                    let slot = u32::from_be_bytes(payload[36..40].try_into().unwrap()) as usize;
                    let frame_gen = u32::from_be_bytes(payload[40..44].try_into().unwrap());
                    assert_eq!(width, 1280);
                    assert_eq!(height, 800);
                    assert_eq!(stride % 256, 0);
                    assert_eq!(frame_gen, generation);
                    assert!(payload.ends_with(b"mock"));
                    // Read top-left pixel directly from the mapped SHM file.
                    let mut file = std::fs::File::open(&shm_path).unwrap();
                    use std::io::{Read, Seek, SeekFrom};
                    file.seek(SeekFrom::Start((slot * slot_size) as u64)).unwrap();
                    let mut px = [0u8; 4];
                    file.read_exact(&mut px).unwrap();
                    assert_eq!(px, [96, 0, 0, 255]);
                    break;
                }
            }
        })
        .await
        .unwrap();
        drop(client);
        task.await.unwrap().unwrap();
        *OUT.lock().unwrap() = None;
    }
}
