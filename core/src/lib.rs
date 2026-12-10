mod audio_resampler;
mod keyboard;
/// cbindgen:ignore
pub mod platform;
pub use platform::{
    clip_cursor, get_cursor, get_cursor_data, get_cursor_pos, get_focused_display,
    set_cursor_pos, start_os_service,
};
/// cbindgen:ignore
mod server;
pub use self::server::*;
mod client;
mod lan;
mod rendezvous_mediator;
pub use self::rendezvous_mediator::*;
/// cbindgen:ignore
pub mod common;
pub mod ipc;
pub(crate) mod update_metadata;
pub(crate) mod update_hash;
mod manual_update;
mod version;
pub use version::*;

/// RustDesk wire-protocol version this core is compatible with.
///
/// Peers gate features (multi-UI session, cursor naming, relative mouse mode, ...) on this
/// string, so protocol messages must carry a RustDesk-style version even though the product
/// `VERSION` above is SwiftDesk's own 0.x number. Kept outside `version.rs` because
/// `hbb_common::gen_version()` regenerates that file on every build.
pub const PROTOCOL_VERSION: &str = "1.5.4";
use common::*;
mod auth_2fa;
mod trusted_devices;
mod clipboard;
pub mod core_main;
mod custom_server;
mod lang;
mod port_forward;
mod port_forward_mux;
mod updater;
mod ui_cm_interface;
mod ui_interface;
mod ui_session_interface;
pub mod clipboard_file;
pub mod privacy_mode;
mod kcp_stream;
mod hbbs_http;
pub mod login_helper;
pub mod rpc;
