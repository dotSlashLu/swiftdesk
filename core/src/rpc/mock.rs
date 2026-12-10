//! A synthetic peer used to exercise the whole UI pipeline without a second
//! machine, a network, or screen-recording permission:
//!
//!     session.start { peer_id: "mock" }
//!
//! It streams a test pattern at the size last requested by `session.viewport`,
//! so resizing the viewer visibly resizes the "remote" display.

use super::{emit, send_frame, VideoFrameOut};
use hbb_common::SessionID;
use serde_json::json;
use std::collections::HashMap;
use std::sync::Mutex;
use std::time::Duration;

lazy_static::lazy_static! {
    static ref SIZES: Mutex<HashMap<SessionID, (u32, u32)>> = Mutex::new(HashMap::new());
}

pub fn set_size(id: SessionID, size: (u32, u32), request_id: u64) -> bool {
    let mut sizes = SIZES.lock().unwrap();
    let Some(current) = sizes.get_mut(&id) else {
        return false;
    };
    *current = size;
    emit(
        "session.display_state",
        json!({
            "session_id": id.to_string(),
            "request_id": request_id,
            "current": 0,
            "virtual_display_id": "mock",
            "displays": [{ "name": "mock", "width": size.0, "height": size.1, "x": 0, "y": 0, "scale": 1.0 }],
        }),
    );
    true
}

pub fn close(id: SessionID) {
    SIZES.lock().unwrap().remove(&id);
}

pub fn close_all() {
    SIZES.lock().unwrap().clear();
}

pub fn start(session_id: SessionID) {
    SIZES.lock().unwrap().insert(session_id, (1280, 800));
    set_size(session_id, (1280, 800), 0);
    std::thread::spawn(move || {
        let mut seq = 0u32;
        let mut tick = 0u32;
        loop {
            let size = SIZES.lock().unwrap().get(&session_id).copied();
            let Some((width, height)) = size else { break };
            let stride = width * 4;
            let mut data = vec![0u8; (stride * height) as usize];
            // Vertical gradient background plus a drifting marker, so a frozen
            // image is obvious at a glance.
            let marker_x = (tick as u64 * 7) % width.max(1) as u64;
            for y in 0..height {
                let row = (y * stride) as usize;
                for x in 0..width {
                    let i = row + (x * 4) as usize;
                    let near_marker =
                        (x as u64).abs_diff(marker_x) < 6 && y > height / 8 && y < height * 7 / 8;
                    // Match the decoder's BGRA byte order on the UI socket.
                    if near_marker {
                        data[i] = 0;
                        data[i + 1] = 200;
                        data[i + 2] = 255;
                    } else {
                        data[i] = 96;
                        data[i + 1] = (y * 255 / height.max(1)) as u8;
                        data[i + 2] = (x * 255 / width.max(1)) as u8;
                    }
                    data[i + 3] = 255;
                }
            }
            send_frame(VideoFrameOut {
                session: *session_id.as_bytes(),
                display: 0,
                display_name: "mock".into(),
                width,
                height,
                stride,
                seq,
                data,
            });
            seq = seq.wrapping_add(1);
            tick = tick.wrapping_add(1);
            std::thread::sleep(Duration::from_millis(33));
        }
    });
}
