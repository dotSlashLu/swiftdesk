pub mod config;
pub mod fs;
pub mod keyboard;
pub mod platform;
pub mod protos;

pub use protos::message as message_proto;

/// RustDesk peer version advertised by SwiftDesk controllers and hosts.
pub const PROTOCOL_VERSION: &str = "1.5.4";
pub const DEFAULT_DIRECT_ACCESS_PORT: u16 = (hbb_common::config::RELAY_PORT + 1) as u16;
