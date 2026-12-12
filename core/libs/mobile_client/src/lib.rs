//! RustDesk controller embedded in the mobile app. The C API owns a single
//! outgoing TCP session and delivers frame data synchronously to Swift.

mod session;

use hbb_common::tokio::{
    self,
    sync::{mpsc, watch},
};
use session::{Command, Connection, SessionOptions, Target};
use std::{
    ffi::{c_char, c_void, CStr},
    ptr, slice,
};

#[repr(C)]
pub struct SDMobileFrame {
    pub data: *const u8,
    pub length: usize,
    pub width: u32,
    pub height: u32,
    pub source_width: u32,
    pub source_height: u32,
    pub stride: u32,
    pub origin_x: i32,
    pub origin_y: i32,
    pub display: i32,
    pub display_revision: u64,
}

type Event = extern "C" fn(*mut c_void, *const u8, usize);
type Video = extern "C" fn(*mut c_void, *const SDMobileFrame);
type Release = extern "C" fn(*mut c_void);

struct Callbacks {
    context: usize,
    event: Event,
    video: Video,
    release: Release,
}

impl Callbacks {
    fn event(&self, value: serde_json::Value) {
        if let Ok(json) = serde_json::to_vec(&value) {
            (self.event)(self.context as *mut c_void, json.as_ptr(), json.len());
        }
    }

    fn frame(&self, frame: &SDMobileFrame) {
        (self.video)(self.context as *mut c_void, frame);
    }
}

impl Drop for Callbacks {
    fn drop(&mut self) {
        (self.release)(self.context as *mut c_void);
    }
}

pub struct SDMobileSession {
    commands: mpsc::Sender<Command>,
    stop: watch::Sender<bool>,
}

#[repr(C)]
pub struct SDMobileOptions {
    pub rendezvous_server: *const c_char,
    pub relay_server: *const c_char,
    pub key: *const c_char,
    pub force_relay: bool,
    pub fps: i32,
    pub quality: i32,
}

#[no_mangle]
pub unsafe extern "C" fn sd_mobile_start(
    address: *const c_char,
    password: *const c_char,
    client_id: *const c_char,
    device_name: *const c_char,
    context: *mut c_void,
    event: Event,
    video: Video,
    release: Release,
) -> *mut SDMobileSession {
    sd_mobile_start_ex(
        address,
        password,
        client_id,
        device_name,
        ptr::null(),
        context,
        event,
        video,
        release,
    )
}

#[no_mangle]
pub unsafe extern "C" fn sd_mobile_start_ex(
    address: *const c_char,
    password: *const c_char,
    client_id: *const c_char,
    device_name: *const c_char,
    options: *const SDMobileOptions,
    context: *mut c_void,
    event: Event,
    video: Video,
    release: Release,
) -> *mut SDMobileSession {
    let callbacks = Callbacks {
        context: context as usize,
        event,
        video,
        release,
    };
    let config = (|| {
        let target = Target::parse(c_string(address)?)?;
        let password = c_string(password)?;
        hbb_common::anyhow::ensure!(
            !password.is_empty() && password.len() <= 512,
            "Enter the Mac's connection password."
        );
        let session_options = if let Some(opts) = options.as_ref() {
            SessionOptions {
                rendezvous_server: opt_c_string(opts.rendezvous_server),
                relay_server: opt_c_string(opts.relay_server),
                key: opt_c_string(opts.key),
                force_relay: opts.force_relay,
                fps: opts.fps,
                quality: opts.quality,
            }
        } else {
            SessionOptions::default()
        };
        Ok((
            target,
            password.to_owned(),
            c_string(client_id)?.to_owned(),
            c_string(device_name)?.to_owned(),
            session_options,
        ))
    })();
    let (target, password, client_id, device_name, session_options) = match config {
        Ok(value) => value,
        Err(error) => {
            callbacks.event(session::failure(&error));
            return ptr::null_mut();
        }
    };
    let (commands, command_rx) = mpsc::channel(128);
    let (stop, stop_rx) = watch::channel(false);
    let worker = std::thread::Builder::new()
        .name("SwiftDesk Client".into())
        .spawn(move || {
            let result = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .map_err(hbb_common::anyhow::Error::from)
                .and_then(|runtime| {
                    let session = Connection::new(
                        target,
                        password,
                        client_id,
                        device_name,
                        session_options,
                        &callbacks,
                    );
                    runtime.block_on(session.run(command_rx, stop_rx))
                });
            if let Err(error) = result {
                callbacks.event(session::failure(&error));
            }
        });
    if worker.is_err() {
        return ptr::null_mut();
    }
    Box::into_raw(Box::new(SDMobileSession { commands, stop }))
}

#[no_mangle]
pub unsafe extern "C" fn sd_mobile_set_options(
    session: *mut SDMobileSession,
    fps: i32,
    quality: i32,
) -> bool {
    enqueue(session, Command::Options { fps, quality })
}

#[no_mangle]
pub unsafe extern "C" fn sd_mobile_close(session: *mut SDMobileSession) {
    if !session.is_null() {
        let session = Box::from_raw(session);
        let _ = session.stop.send(true);
    }
}

#[no_mangle]
pub unsafe extern "C" fn sd_mobile_key(
    session: *mut SDMobileSession,
    code: u16,
    down: bool,
    modifiers: u8,
) -> bool {
    code <= 127
        && enqueue(
            session,
            Command::Key {
                code,
                down,
                modifiers,
            },
        )
}

#[no_mangle]
pub unsafe extern "C" fn sd_mobile_text(
    session: *mut SDMobileSession,
    data: *const u8,
    length: usize,
) -> bool {
    if data.is_null() || length == 0 || length > 16 * 1024 {
        return false;
    }
    let Ok(text) = std::str::from_utf8(slice::from_raw_parts(data, length)) else {
        return false;
    };
    enqueue(session, Command::Text(text.into()))
}

#[no_mangle]
pub unsafe extern "C" fn sd_mobile_mouse(
    session: *mut SDMobileSession,
    kind: i32,
    button: i32,
    x: i32,
    y: i32,
    modifiers: u8,
) -> bool {
    (0..=2).contains(&kind)
        && (0..=2).contains(&button)
        && enqueue(
            session,
            Command::Mouse {
                kind,
                button,
                x,
                y,
                modifiers,
            },
        )
}

#[no_mangle]
pub unsafe extern "C" fn sd_mobile_click(
    session: *mut SDMobileSession,
    button: i32,
    x: i32,
    y: i32,
    count: u8,
    modifiers: u8,
) -> bool {
    (1..=2).contains(&button)
        && (1..=2).contains(&count)
        && enqueue(
            session,
            Command::Click {
                button,
                x,
                y,
                count,
                modifiers,
            },
        )
}

#[no_mangle]
pub unsafe extern "C" fn sd_mobile_scroll(
    session: *mut SDMobileSession,
    dx: i32,
    dy: i32,
    modifiers: u8,
) -> bool {
    enqueue(
        session,
        Command::Scroll {
            dx: dx.clamp(-120, 120),
            dy: dy.clamp(-120, 120),
            modifiers,
        },
    )
}

#[no_mangle]
pub unsafe extern "C" fn sd_mobile_focus(
    session: *mut SDMobileSession,
    request_id: u64,
    display: i32,
) -> bool {
    enqueue(
        session,
        Command::Focus {
            request_id,
            display,
        },
    )
}

#[no_mangle]
pub unsafe extern "C" fn sd_mobile_fit(
    session: *mut SDMobileSession,
    request_id: u64,
    width: i32,
    height: i32,
) -> bool {
    width > 0
        && height > 0
        && enqueue(
            session,
            Command::Fit {
                request_id,
                width,
                height,
            },
        )
}

#[no_mangle]
pub unsafe extern "C" fn sd_mobile_display(
    session: *mut SDMobileSession,
    request_id: u64,
    display: i32,
    name: *const c_char,
) -> bool {
    let Ok(name) = c_string(name) else {
        return false;
    };
    enqueue(
        session,
        Command::Display {
            request_id,
            display,
            name: name.to_owned(),
        },
    )
}

#[no_mangle]
pub unsafe extern "C" fn sd_mobile_verify(
    session: *mut SDMobileSession,
    code: *const c_char,
) -> bool {
    let Ok(code) = c_string(code) else {
        return false;
    };
    code.len() == 6
        && code.bytes().all(|byte| byte.is_ascii_digit())
        && enqueue(session, Command::Verify(code.into()))
}

unsafe fn c_string<'a>(pointer: *const c_char) -> hbb_common::ResultType<&'a str> {
    hbb_common::anyhow::ensure!(!pointer.is_null(), "Missing connection information.");
    Ok(CStr::from_ptr(pointer).to_str()?)
}

unsafe fn opt_c_string(pointer: *const c_char) -> String {
    if pointer.is_null() {
        return String::new();
    }
    CStr::from_ptr(pointer)
        .to_str()
        .map(|s| s.trim().to_owned())
        .unwrap_or_default()
}

unsafe fn enqueue(session: *mut SDMobileSession, message: Command) -> bool {
    session
        .as_ref()
        .is_some_and(|session| session.commands.try_send(message).is_ok())
}
