use super::{emit, handler::RpcHandler};
use crate::{
    client::{Data, Interface},
    ui_session_interface::{io_loop, Session},
};
use base::message_proto::{
    swift_desk_display_request::Target, Message, Misc, Resolution, SwiftDeskDisplayRequest,
};
use hbb_common::{config::LocalConfig, rendezvous_proto::ConnType, SessionID};
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    sync::{Arc, Mutex, RwLock},
};

lazy_static::lazy_static! {
    static ref SESSIONS: RwLock<HashMap<SessionID, Arc<Session<RpcHandler>>>> =
        RwLock::new(HashMap::new());

    /// Session the keyboard shortcut layer and gesture helpers act on.
    pub static ref CUR_SESSION: Arc<Mutex<Option<Session<RpcHandler>>>> =
        Arc::new(Mutex::new(None));
}

pub fn get_cur_session() -> Option<Session<RpcHandler>> {
    CUR_SESSION.lock().unwrap().clone()
}

pub fn get_session(id: &str) -> Option<Arc<Session<RpcHandler>>> {
    let id: SessionID = id.parse().ok()?;
    SESSIONS.read().unwrap().get(&id).cloned()
}

fn param_str<'a>(params: &'a Value, name: &str) -> Result<&'a str, String> {
    params
        .get(name)
        .and_then(|v| v.as_str())
        .ok_or_else(|| format!("missing `{name}`"))
}

fn param_i32(params: &Value, name: &str) -> Result<i32, String> {
    params
        .get(name)
        .and_then(|v| v.as_i64())
        .and_then(|v| i32::try_from(v).ok())
        .ok_or_else(|| format!("invalid `{name}`"))
}

pub fn start(params: &Value) -> Result<Value, String> {
    let peer_id = param_str(params, "peer_id")?.to_owned();
    let password = params
        .get("password")
        .and_then(|v| v.as_str())
        .unwrap_or_default()
        .to_owned();
    let force_relay = params
        .get("force_relay")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let session_id: SessionID = uuid::Uuid::new_v4();
    if peer_id == "mock" {
        emit(
            "session.opened",
            json!({ "session_id": session_id.to_string(), "peer_id": peer_id }),
        );
        super::mock::start(session_id);
        emit(
            "session.connected",
            json!({ "session_id": session_id.to_string(), "conn_type": "Mock" }),
        );
        return Ok(json!({ "session_id": session_id.to_string() }));
    }

    LocalConfig::set_remote_id(&peer_id);

    let mut session: Session<RpcHandler> = Session::default();
    session.password = password;
    session.ui_handler.set_session_id(&session_id.to_string());
    session.ui_handler.set_peer_id(&peer_id);
    session.lc.write().unwrap().initialize(
        peer_id.clone(),
        ConnType::DEFAULT_CONN,
        None,
        force_relay,
        None,
        None,
        None,
        "",
    );

    let session = Arc::new(session);
    SESSIONS
        .write()
        .unwrap()
        .insert(session_id.clone(), session.clone());
    *CUR_SESSION.lock().unwrap() = Some((*session).clone());

    emit(
        "session.opened",
        json!({ "session_id": session_id.to_string(), "peer_id": peer_id }),
    );

    std::thread::spawn(move || {
        let round = session.connection_round_state.lock().unwrap().new_round();
        io_loop((*session).clone(), round);
    });

    Ok(json!({ "session_id": session_id.to_string() }))
}

fn session_from(params: &Value) -> Result<Arc<Session<RpcHandler>>, String> {
    let session_id = param_str(params, "session_id")?;
    get_session(session_id).ok_or_else(|| format!("no session `{session_id}`"))
}

pub fn continue_insecure(params: &Value) -> Result<Value, String> {
    session_from(params)?.continue_insecure_connection(true);
    Ok(json!({}))
}

pub fn reject_insecure(params: &Value) -> Result<Value, String> {
    session_from(params)?.continue_insecure_connection(false);
    Ok(json!({}))
}

/// Closes every UI session. Called when the controlling UI goes away, so the core does not
/// keep streaming a desktop nobody is watching.
pub fn close_all() {
    super::mock::close_all();
    let sessions: Vec<_> = SESSIONS
        .write()
        .unwrap()
        .drain()
        .map(|(_, session)| session)
        .collect();
    for session in sessions {
        session.close();
    }
    *CUR_SESSION.lock().unwrap() = None;
}

pub fn close(params: &Value) -> Result<Value, String> {
    let session_id = param_str(params, "session_id")?;
    let key: SessionID = session_id
        .parse()
        .map_err(|_| format!("invalid session id `{session_id}`"))?;
    let Some(session) = SESSIONS.write().unwrap().remove(&key) else {
        super::mock::close(key);
        emit("session.closed", json!({ "session_id": session_id }));
        return Ok(json!({}));
    };
    session.close();
    let mut cur = CUR_SESSION.lock().unwrap();
    if cur.as_ref().map(|s| s.ui_handler.session_id()).as_deref() == Some(session_id) {
        *cur = None;
    }
    Ok(json!({}))
}

/// Asks the peer to serve this session from a display that matches the
/// viewer's content area. Its acknowledgement arrives as session.display_state.
pub fn viewport(params: &Value) -> Result<Value, String> {
    let session_id = param_str(params, "session_id")?;
    let width = param_i32(params, "width")?;
    let height = param_i32(params, "height")?;
    let request_id = params.get("request_id").and_then(Value::as_u64).unwrap_or(0);
    if let Some(session) = get_session(session_id) {
        if session.ui_handler.supports_adaptive_display() {
            send_display_request(&session, request_id, Target::Viewport(Resolution {
                width,
                height,
                ..Default::default()
            }));
        } else if crate::common::is_support_multi_ui_session_num(session.lc.read().unwrap().version) {
            // Older SwiftDesk cores use the negative slot and never return a state message.
            session.change_resolution(-1, width, height);
        } else {
            return Err("Peer does not support adaptive displays".into());
        }
    } else {
        let id = session_id.parse().map_err(|_| "Invalid session ID".to_owned())?;
        let size = crate::platform::macos::adaptive_display::viewport_size(width, height).map_err(|err| err.to_string())?;
        if !super::mock::set_size(id, size, request_id) {
            return Err("Unknown session".into());
        }
    }
    Ok(json!({ "width": width, "height": height }))
}

pub fn physical_display(params: &Value) -> Result<Value, String> {
    let session = session_from(params)?;
    let name = param_str(params, "name")?;
    let request_id = params.get("request_id").and_then(Value::as_u64).unwrap_or(0);
    if session.ui_handler.supports_adaptive_display() {
        send_display_request(&session, request_id, Target::PhysicalDisplay(name.to_owned()));
    } else if let Some(index) = session.ui_handler.displays_snapshot().iter().position(|d| d.name == name) {
        session.switch_display(index as i32);
    } else {
        return Err("Peer does not support returning to the physical display".into());
    }
    Ok(json!({}))
}

fn send_display_request(session: &Session<RpcHandler>, request_id: u64, target: Target) {
    let mut misc = Misc::new();
    misc.set_swiftdesk_display_request(SwiftDeskDisplayRequest {
        request_id,
        target: Some(target),
        ..Default::default()
    });
    let mut msg = Message::new();
    msg.set_misc(misc);
    session.send(Data::Message(msg));
}

pub fn displays(params: &Value) -> Result<Value, String> {
    let session_id = param_str(params, "session_id")?;
    let session = get_session(session_id).ok_or_else(|| format!("no session `{session_id}`"))?;
    let displays = session.ui_handler.displays();
    Ok(json!({ "displays": displays, "current": session.ui_handler.current_display() }))
}

pub fn capture_displays(params: &Value) -> Result<Value, String> {
    let session_id = param_str(params, "session_id")?;
    let session = get_session(session_id).ok_or_else(|| format!("no session `{session_id}`"))?;
    let wanted: Vec<i32> = params
        .get("displays")
        .and_then(|v| v.as_array())
        .map(|list| list.iter().filter_map(|v| v.as_i64().map(|v| v as i32)).collect())
        .unwrap_or_default();
    session.capture_displays(wanted.clone(), vec![], vec![]);
    for display in &wanted {
        session.refresh_video(*display);
    }
    Ok(json!({ "displays": wanted }))
}

pub fn switch_display(params: &Value) -> Result<Value, String> {
    let session = session_from(params)?;
    let display = params
        .get("display")
        .and_then(|value| value.as_i64())
        .ok_or_else(|| "missing `display`".to_owned())? as i32;
    session.switch_display(display);
    Ok(json!({ "display": display }))
}

pub fn set_fps(params: &Value) -> Result<Value, String> {
    let session = session_from(params)?;
    let fps = params
        .get("fps")
        .and_then(|value| value.as_i64())
        .ok_or_else(|| "missing `fps`".to_owned())? as i32;
    session.set_custom_fps(fps.clamp(1, 120));
    Ok(json!({ "fps": fps }))
}

pub fn toggle_option(params: &Value) -> Result<Value, String> {
    let session_id = param_str(params, "session_id")?;
    let option = param_str(params, "option")?;
    let session = get_session(session_id).ok_or_else(|| format!("no session `{session_id}`"))?;
    session.toggle_option(option.to_owned());
    let value = session.get_toggle_option(option.to_owned());
    Ok(json!({ "option": option, "value": value }))
}

impl RpcHandler {
    pub fn displays(&self) -> Vec<Value> {
        self.displays_snapshot()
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
            .collect()
    }

    pub fn current_display(&self) -> i32 {
        self.current_display_snapshot()
    }
}
