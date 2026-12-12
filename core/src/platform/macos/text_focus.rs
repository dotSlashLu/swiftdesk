use base::message_proto::{swift_desk_text_focus::Rect, DisplayInfo, SwiftDeskTextFocus};
use hbb_common::tokio::sync::Semaphore;

// AX requests cross process boundaries. Bound concurrent work independently of
// the number of sessions so an unresponsive app cannot exhaust the thread pool.
pub(crate) static AX_QUERY: Semaphore = Semaphore::const_new(1);

#[derive(Default)]
#[repr(C)]
struct FocusRect {
    x: i32,
    y: i32,
    width: i32,
    height: i32,
}

impl From<FocusRect> for Rect {
    fn from(rect: FocusRect) -> Self {
        Self {
            x: rect.x,
            y: rect.y,
            width: rect.width,
            height: rect.height,
            ..Default::default()
        }
    }
}

#[derive(Default)]
#[repr(C)]
struct FocusGeometry {
    field: FocusRect,
    caret: FocusRect,
    has_caret: bool,
    secure: bool,
}

extern "C" {
    fn SwiftDeskTextFocusGeometry(
        display: u32,
        width: i32,
        height: i32,
        out: *mut FocusGeometry,
    ) -> bool;
}

pub(crate) fn snapshot(request_id: u64, index: i32, display: DisplayInfo) -> SwiftDeskTextFocus {
    let mut focus = SwiftDeskTextFocus {
        request_id,
        display: index,
        display_name: display.name,
        ..Default::default()
    };
    let Ok(id) = focus.display_name.parse::<u32>() else {
        return focus;
    };
    let mut geometry = FocusGeometry::default();
    if unsafe { SwiftDeskTextFocusGeometry(id, display.width, display.height, &mut geometry) } {
        focus.field = Some(geometry.field.into()).into();
        focus.caret = geometry.has_caret.then_some(geometry.caret.into()).into();
        focus.secure = geometry.secure;
    }
    focus
}
