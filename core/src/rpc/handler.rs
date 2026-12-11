use super::{emit, send_frame_bgra};
use crate::client::{Data, Interface, QualityStatus};
use crate::ui_session_interface::{InvokeUiSession, Session};
use base::message_proto::*;
use hbb_common::{log, rendezvous_proto::ConnType};
use serde_json::json;
use std::sync::{
    atomic::{AtomicI32, AtomicU32, AtomicU64, Ordering},
    Arc, Mutex, RwLock,
};

/// The UI half of a remote session: every callback RustDesk would hand to the
/// Flutter or Sciter UI lands here and is forwarded to the Swift app.
#[derive(Clone, Default)]
pub struct RpcHandler {
    session_id: Arc<Mutex<String>>,
    session_uuid_hi: Arc<AtomicU64>,
    session_uuid_lo: Arc<AtomicU64>,
    peer_id: Arc<Mutex<String>>,
    peer_info: Arc<RwLock<PeerInfo>>,
    displays: Arc<RwLock<Vec<DisplayInfo>>>,
    current_display: Arc<AtomicI32>,
    frame_seq: Arc<AtomicU32>,
}

impl RpcHandler {
    pub fn set_session_id(&self, id: &str) {
        *self.session_id.lock().unwrap() = id.to_owned();
        if let Ok(uuid) = id.parse::<uuid::Uuid>() {
            let bytes = uuid.as_bytes();
            let hi = u64::from_be_bytes(bytes[0..8].try_into().unwrap());
            let lo = u64::from_be_bytes(bytes[8..16].try_into().unwrap());
            self.session_uuid_hi.store(hi, Ordering::Release);
            self.session_uuid_lo.store(lo, Ordering::Release);
        }
    }

    #[inline]
    fn session_uuid_bytes(&self) -> [u8; 16] {
        let hi = self.session_uuid_hi.load(Ordering::Acquire).to_be_bytes();
        let lo = self.session_uuid_lo.load(Ordering::Acquire).to_be_bytes();
        let mut out = [0u8; 16];
        out[0..8].copy_from_slice(&hi);
        out[8..16].copy_from_slice(&lo);
        out
    }

    pub fn set_peer_id(&self, id: &str) {
        *self.peer_id.lock().unwrap() = id.to_owned();
    }

    pub fn session_id(&self) -> String {
        self.session_id.lock().unwrap().clone()
    }

    pub fn peer_id(&self) -> String {
        self.peer_id.lock().unwrap().clone()
    }

    pub fn displays_snapshot(&self) -> Vec<DisplayInfo> {
        self.displays.read().unwrap().clone()
    }

    pub fn current_display_snapshot(&self) -> i32 {
        self.current_display
            .load(std::sync::atomic::Ordering::Relaxed)
    }

    pub fn supports_adaptive_display(&self) -> bool {
        self.peer_info.read().unwrap().features.swiftdesk_adaptive_display
    }
}

fn event_target(handler: &RpcHandler) -> serde_json::Value {
    json!({
        "session_id": handler.session_id(),
        "peer_id": handler.peer_id(),
    })
}

macro_rules! session_event {
    ($handler:expr, $name:expr, $data:expr) => {{
        let mut data = $data;
        if let (Some(obj), Some(target)) = (data.as_object_mut(), event_target($handler).as_object().cloned()) {
            for (k, v) in target {
                obj.insert(k, v);
            }
        }
        emit($name, data);
    }};
}

impl InvokeUiSession for RpcHandler {
    fn set_cursor_data(&self, _cd: CursorData) {}
    fn set_cursor_id(&self, _id: String) {}
    fn set_cursor_position(&self, _cp: CursorPosition) {}
    fn set_display(&self, _x: i32, _y: i32, _w: i32, _h: i32, _cursor_embedded: bool, _scale: f64) {}

    fn switch_display(&self, display: &SwitchDisplay) {
        self.current_display.store(display.display, std::sync::atomic::Ordering::Relaxed);
        {
            let mut displays = self.displays.write().unwrap();
            if let Some(selected) = displays
                .get_mut(display.display as usize)
                .filter(|selected| {
                    display.width > 0
                        && display.height > 0
                        && (display.swiftdesk_display_name.is_empty()
                            || display.swiftdesk_display_name == selected.name)
                })
            {
                // A stream can restart with a new origin or size in the same
                // slot. Use the geometry that arrived with the capture switch.
                selected.x = display.x;
                selected.y = display.y;
                selected.width = display.width;
                selected.height = display.height;
                selected.cursor_embedded = display.cursor_embedded;
            }
        }
        session_event!(
            self,
            "session.switch_display",
            json!({ "display": display.display, "displays": self.displays() })
        );
    }

    fn set_peer_info(&self, peer_info: &PeerInfo) {
        *self.peer_info.write().unwrap() = peer_info.clone();
        self.current_display.store(peer_info.current_display, std::sync::atomic::Ordering::Relaxed);
        session_event!(
            self,
            "session.peer_info",
            json!({
                "username": peer_info.username,
                "hostname": peer_info.hostname,
                "platform": peer_info.platform,
                "version": peer_info.version,
                "current_display": peer_info.current_display,
                "adaptive_display": peer_info.features.swiftdesk_adaptive_display,
            })
        );
        self.set_displays(&peer_info.displays);
    }

    fn set_displays(&self, displays: &Vec<DisplayInfo>) {
        *self.displays.write().unwrap() = displays.clone();
        let list: Vec<_> = displays
            .iter()
            .map(|d| {
                json!({
                    "x": d.x,
                    "y": d.y,
                    "width": d.width,
                    "height": d.height,
                    "scale": d.scale,
                    "name": d.name,
                })
            })
            .collect();
        session_event!(self, "session.displays", json!({ "displays": list }));
    }

    fn set_platform_additions(&self, _data: &str) {}

    fn set_swiftdesk_display_state(&self, state: SwiftDeskDisplayState) {
        self.current_display.store(state.current_display, std::sync::atomic::Ordering::Relaxed);
        *self.displays.write().unwrap() = state.displays;
        session_event!(self, "session.display_state", json!({
            "request_id": state.request_id,
            "current": state.current_display,
            "virtual_display_id": state.virtual_display,
            "screen_locked": state.locked,
            "physical_displays_disabled": state.physical_displays_disabled,
            "deferred": state.deferred,
            "error": state.error,
            "displays": self.displays(),
        }));
    }

    fn on_connected(&self, conn_type: ConnType) {
        session_event!(
            self,
            "session.connected",
            json!({ "conn_type": format!("{:?}", conn_type) })
        );
    }

    fn update_privacy_mode(&self) {}

    fn set_permission(&self, name: &str, value: bool) {
        session_event!(
            self,
            "session.permission",
            json!({ "name": name, "value": value })
        );
    }

    fn close_success(&self) {
        // RustDesk's historical name: this fires on the first video frame, not on close.
        // The Swift UI treats session.closed as a real disconnect, so keep them separate.
        session_event!(self, "session.first_frame", json!({}));
    }

    fn session_closed(&self) {
        session_event!(self, "session.closed", json!({}));
    }

    fn update_quality_status(&self, status: QualityStatus) {
        session_event!(
            self,
            "session.quality",
            json!({
                "speed": status.speed,
                "fps": status.fps,
                "delay": status.delay,
                "codec": status.codec_format.map(|codec| format!("{codec:?}")),
            })
        );
    }

    fn set_connection_type(&self, is_secured: bool, direct: bool, stream_type: &str) {
        session_event!(
            self,
            "session.connection_type",
            json!({ "secured": is_secured, "direct": direct, "stream": stream_type })
        );
    }

    fn set_fingerprint(&self, fingerprint: String) {
        session_event!(
            self,
            "session.fingerprint",
            json!({ "fingerprint": fingerprint })
        );
    }

    fn job_error(&self, _id: i32, _err: String, _file_num: i32) {}
    fn job_done(&self, _id: i32, _file_num: i32) {}
    fn clear_all_jobs(&self) {}
    fn update_transfer_list(&self) {}
    fn load_last_job(&self, _cnt: i32, _job_json: &str, _auto_start: bool) {}
    fn update_folder_files(
        &self,
        _id: i32,
        _entries: &Vec<FileEntry>,
        _path: String,
        _is_local: bool,
        _only_count: bool,
    ) {
    }
    fn confirm_delete_files(&self, _id: i32, _i: i32, _name: String) {}
    fn override_file_confirm(
        &self,
        _id: i32,
        _file_num: i32,
        _to: String,
        _is_upload: bool,
        _is_identical: bool,
    ) {
    }
    fn job_progress(&self, _id: i32, _file_num: i32, _speed: f64, _finished_size: f64) {}

    fn update_block_input_state(&self, on: bool) {
        session_event!(
            self,
            "session.block_input",
            json!({ "blocked": on })
        );
    }

    fn adapt_size(&self) {}

    fn on_rgba(&self, display: usize, display_name: &str, rgba: &mut scrap::ImageRgb) {
        // libyuv's ARGB output is BGRA in memory on macOS. `align` is the byte
        // alignment of a row, so compute the stride from the aligned width.
        let align = rgba.align().max(1);
        let stride = (((rgba.w * 4 + align - 1) & !(align - 1)) as u32).max(rgba.w as u32 * 4);
        let rows = rgba.h as u32;
        let expected = stride as usize * rows as usize;
        if rgba.raw.len() < expected {
            return;
        }
        static FIRST: std::sync::Once = std::sync::Once::new();
        FIRST.call_once(|| {
            log::info!(
                "on_rgba first frame: display {} {}x{} stride {} bytes {}",
                display,
                rgba.w,
                rows,
                stride,
                expected
            );
        });
        let seq = self.frame_seq.fetch_add(1, Ordering::Relaxed);
        let session = self.session_uuid_bytes();
        send_frame_bgra(
            session,
            display as u32,
            display_name,
            rgba.w as u32,
            rows,
            stride,
            seq,
            &rgba.raw[..expected],
        );
    }

    fn msgbox(&self, msgtype: &str, title: &str, text: &str, link: &str, retry: bool) {
        session_event!(
            self,
            "session.msgbox",
            json!({
                "kind": msgtype,
                "title": title,
                "text": text,
                "link": link,
                "retry": retry,
            })
        );
    }

    fn cancel_msgbox(&self, tag: &str) {
        session_event!(self, "session.msgbox_cancel", json!({ "tag": tag }));
    }

    fn switch_back(&self, id: &str) {
        session_event!(self, "session.switch_back", json!({ "id": id }));
    }

    fn portable_service_running(&self, _running: bool) {}
    fn on_voice_call_started(&self) {}
    fn on_voice_call_closed(&self, _reason: &str) {}
    fn on_voice_call_waiting(&self) {}
    fn on_voice_call_incoming(&self) {}

    fn get_rgba(&self, _display: usize) -> *const u8 {
        std::ptr::null()
    }

    fn next_rgba(&self, _display: usize) {}

    fn set_multiple_windows_session(&self, _sessions: Vec<WindowsSession>) {}

    fn set_current_display(&self, disp_idx: i32) {
        self.current_display
            .store(disp_idx, std::sync::atomic::Ordering::Relaxed);
        session_event!(
            self,
            "session.current_display",
            json!({ "display": disp_idx })
        );
    }

    fn update_record_status(&self, _start: bool) {}

    fn printer_request(&self, _id: i32, _path: String) {}

    fn handle_screenshot_resp(&self, _sid: String, _msg: String) {}
}

/// Keeps the compiler honest about unused trait methods we may need later.
#[allow(dead_code)]
fn _session_is_clone<T: InvokeUiSession>(session: &Session<T>) -> Session<T> {
    session.clone()
}

#[allow(dead_code)]
fn _data_is_send(data: Data) -> Data {
    data
}

#[allow(dead_code)]
fn _interface_bound<T: Interface>(_t: &T) {}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn capture_switch_updates_pointer_geometry_for_the_same_display() {
        let handler = RpcHandler::default();
        handler.set_displays(&vec![DisplayInfo {
            name: "108".into(),
            x: -1024,
            y: 0,
            width: 1024,
            height: 640,
            scale: 1.0,
            ..Default::default()
        }]);

        handler.switch_display(&SwitchDisplay {
            swiftdesk_display_name: "108".into(),
            x: 0,
            y: 96,
            width: 1280,
            height: 800,
            ..Default::default()
        });

        let displays = handler.displays_snapshot();
        let selected = &displays[0];
        assert_eq!(
            (selected.x, selected.y, selected.width, selected.height),
            (0, 96, 1280, 800)
        );
        assert_eq!(selected.name, "108");
    }

    #[test]
    fn capture_switch_cannot_apply_a_retired_displays_geometry_to_its_replacement() {
        let handler = RpcHandler::default();
        let current = DisplayInfo {
            name: "109".into(),
            x: 0,
            y: 0,
            width: 1280,
            height: 800,
            ..Default::default()
        };
        handler.set_displays(&vec![current.clone()]);

        handler.switch_display(&SwitchDisplay {
            swiftdesk_display_name: "108".into(),
            x: -1024,
            width: 1024,
            height: 640,
            ..Default::default()
        });

        assert_eq!(handler.displays_snapshot(), vec![current]);
    }
}
