use super::session::get_session;
use crate::common::input::{
    MOUSE_BUTTON_LEFT, MOUSE_BUTTON_RIGHT, MOUSE_BUTTON_WHEEL, MOUSE_TYPE_DOWN, MOUSE_TYPE_MASK,
    MOUSE_TYPE_MOVE, MOUSE_TYPE_TRACKPAD, MOUSE_TYPE_UP, MOUSE_TYPE_WHEEL,
};
use base::message_proto::{ControlKey, KeyEvent, KeyboardMode};
use hbb_common::{log, protobuf::EnumOrUnknown};
use serde_json::Value;

fn param_str<'a>(params: &'a Value, name: &str) -> Result<&'a str, String> {
    params
        .get(name)
        .and_then(|v| v.as_str())
        .ok_or_else(|| format!("missing `{name}`"))
}

fn num(params: &Value, name: &str) -> f64 {
    params.get(name).and_then(|v| v.as_f64()).unwrap_or(0.0)
}

fn flag(params: &Value, name: &str) -> bool {
    params.get(name).and_then(|v| v.as_bool()).unwrap_or(false)
}

pub fn handle(params: &Value) -> Result<Value, String> {
    let session_id = param_str(params, "session_id")?;
    let event = params.get("event").ok_or("missing `event`")?;
    let session = get_session(session_id).ok_or_else(|| format!("no session `{session_id}`"))?;
    let kind = event.get("type").and_then(|v| v.as_str()).unwrap_or("");

    match kind {
        "mouse_move" => {
            static FIRST: std::sync::Once = std::sync::Once::new();
            FIRST.call_once(|| {
                log::info!(
                    "RPC mouse_move: x={} y={} session={}",
                    num(event, "x"),
                    num(event, "y"),
                    session_id
                );
            });
            let mut mask = MOUSE_TYPE_MOVE;
            if flag(event, "down") {
                let button = match event.get("button").and_then(|v| v.as_str()) {
                    Some("right") => MOUSE_BUTTON_RIGHT,
                    Some("middle") => MOUSE_BUTTON_WHEEL,
                    _ => MOUSE_BUTTON_LEFT,
                };
                mask |= button << 3;
            }
            session.send_mouse(
                mask,
                num(event, "x") as i32,
                num(event, "y") as i32,
                flag(event, "alt"),
                flag(event, "ctrl"),
                flag(event, "shift"),
                flag(event, "command"),
            );
        }
        "mouse_button" => {
            let button = match event.get("button").and_then(|v| v.as_str()) {
                Some("right") => MOUSE_BUTTON_RIGHT,
                Some("middle") => MOUSE_BUTTON_WHEEL,
                _ => MOUSE_BUTTON_LEFT,
            };
            let ty = if flag(event, "down") {
                MOUSE_TYPE_DOWN
            } else {
                MOUSE_TYPE_UP
            };
            session.send_mouse(
                ty | (button << 3),
                num(event, "x") as i32,
                num(event, "y") as i32,
                flag(event, "alt"),
                flag(event, "ctrl"),
                flag(event, "shift"),
                flag(event, "command"),
            );
        }
        "mouse_wheel" => {
            let evt_type = if flag(event, "precise") {
                MOUSE_TYPE_TRACKPAD
            } else {
                MOUSE_TYPE_WHEEL
            };
            let mask = (evt_type & MOUSE_TYPE_MASK) | (MOUSE_BUTTON_WHEEL << 3);
            session.send_mouse(
                mask,
                num(event, "dx") as i32,
                num(event, "dy") as i32,
                flag(event, "alt"),
                flag(event, "ctrl"),
                flag(event, "shift"),
                flag(event, "command"),
            );
        }
        "key" => {
            session.send_key_event(&key_event(event)?);
        }
        "text" => {
            let text = event.get("text").and_then(|v| v.as_str()).unwrap_or("");
            for ch in text.chars() {
                let mut evt = KeyEvent::new();
                evt.down = true;
                evt.press = true;
                evt.set_unicode(ch as u32);
                session.send_key_event(&evt);
            }
        }
        other => return Err(format!("unknown input event `{other}`")),
    }

    Ok(Value::Null)
}

fn key_event(event: &Value) -> Result<KeyEvent, String> {
    let mut evt = KeyEvent::new();
    evt.down = event
        .get("down")
        .and_then(Value::as_bool)
        .ok_or("missing boolean `down`")?;
    evt.modifiers = modifiers(event);
    if let Some(code) = event.get("chr") {
        let code = code
            .as_u64()
            .filter(|code| *code <= 127)
            .ok_or("invalid macOS virtual keycode")?;
        // Map applies to EVERY raw key, including Return and modifiers. Map
        // events must carry Chr, not ControlKey (which would read as code 0).
        evt.mode = KeyboardMode::Map.into();
        evt.set_chr(code as u32);
    } else {
        let name = event.get("key").and_then(Value::as_str).unwrap_or("");
        if let Some(key) = control_key(name) {
            evt.set_control_key(key);
        } else {
            return Err(format!("unknown key `{name}`"));
        }
    }
    Ok(evt)
}

fn modifiers(event: &Value) -> Vec<EnumOrUnknown<ControlKey>> {
    let mut out = Vec::new();
    for (name, key) in [
        ("command", ControlKey::Meta),
        ("ctrl", ControlKey::Control),
        ("alt", ControlKey::Alt),
        ("shift", ControlKey::Shift),
        ("capslock", ControlKey::CapsLock),
    ] {
        if flag(event, name) {
            out.push(EnumOrUnknown::new(key));
        }
    }
    out
}

fn control_key(name: &str) -> Option<ControlKey> {
    let lower = name.to_ascii_lowercase();
    Some(match lower.as_str() {
        "alt" => ControlKey::Alt,
        "backspace" => ControlKey::Backspace,
        "capslock" => ControlKey::CapsLock,
        "control" | "ctrl" => ControlKey::Control,
        "delete" => ControlKey::Delete,
        "downarrow" => ControlKey::DownArrow,
        "end" => ControlKey::End,
        "enter" | "return" => ControlKey::Return,
        "escape" => ControlKey::Escape,
        "home" => ControlKey::Home,
        "leftarrow" => ControlKey::LeftArrow,
        "meta" | "command" => ControlKey::Meta,
        "pagedown" => ControlKey::PageDown,
        "pageup" => ControlKey::PageUp,
        "rightarrow" => ControlKey::RightArrow,
        "shift" => ControlKey::Shift,
        "rshift" => ControlKey::RShift,
        "rcontrol" => ControlKey::RControl,
        "ralt" => ControlKey::RAlt,
        "rmeta" => ControlKey::RWin,
        "space" => ControlKey::Space,
        "tab" => ControlKey::Tab,
        "uparrow" => ControlKey::UpArrow,
        "insert" => ControlKey::Insert,
        "numpad0" => ControlKey::Numpad0,
        "numpad1" => ControlKey::Numpad1,
        "numpad2" => ControlKey::Numpad2,
        "numpad3" => ControlKey::Numpad3,
        "numpad4" => ControlKey::Numpad4,
        "numpad5" => ControlKey::Numpad5,
        "numpad6" => ControlKey::Numpad6,
        "numpad7" => ControlKey::Numpad7,
        "numpad8" => ControlKey::Numpad8,
        "numpad9" => ControlKey::Numpad9,
        "f1" => ControlKey::F1,
        "f2" => ControlKey::F2,
        "f3" => ControlKey::F3,
        "f4" => ControlKey::F4,
        "f5" => ControlKey::F5,
        "f6" => ControlKey::F6,
        "f7" => ControlKey::F7,
        "f8" => ControlKey::F8,
        "f9" => ControlKey::F9,
        "f10" => ControlKey::F10,
        "f11" => ControlKey::F11,
        "f12" => ControlKey::F12,
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use base::message_proto::key_event::Union;
    use serde_json::json;

    #[test]
    fn raw_mac_keys_use_map_including_a_return_and_modifiers() {
        for code in [0, 36, 54, 55, 56, 63, 127] {
            for down in [true, false] {
                let evt = key_event(&json!({"chr":code,"down":down,"shift":true,"capslock":true}))
                    .unwrap();
                assert_eq!(evt.mode.enum_value().unwrap(), KeyboardMode::Map);
                assert_eq!(evt.union, Some(Union::Chr(code)));
                assert_eq!(evt.down, down);
                assert!(!evt.press);
                assert!(evt.modifiers.contains(&ControlKey::Shift.into()));
                assert!(evt.modifiers.contains(&ControlKey::CapsLock.into()));
            }
        }
    }
    #[test]
    fn invalid_raw_keys_and_missing_down_fail_instead_of_becoming_a() {
        for event in [
            json!({"chr":128,"down":true}),
            json!({"chr":-1,"down":true}),
            json!({"chr":65536,"down":true}),
            json!({"chr":"0","down":true}),
            json!({"chr":0}),
        ] {
            assert!(key_event(&event).is_err());
        }
    }
    #[test]
    fn named_legacy_keys_remain_compatible() {
        let evt = key_event(&json!({"key":"Return","down":true})).unwrap();
        assert_eq!(evt.control_key(), ControlKey::Return);
        assert_eq!(evt.mode.enum_value().unwrap(), KeyboardMode::Legacy);
        assert!(key_event(&json!({"key":"not-a-key","down":true})).is_err());
    }
}
