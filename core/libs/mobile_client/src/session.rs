use crate::{Callbacks, SDMobileFrame};
use base::{message_proto::*, DEFAULT_DIRECT_ACCESS_PORT, PROTOCOL_VERSION};
use hbb_common::{
    anyhow::{anyhow, ensure, Context},
    bail,
    base64::Engine as _,
    bytes::Bytes,
    config::{RELAY_PORT, RENDEZVOUS_PORT, RENDEZVOUS_SERVERS, RS_PUB_KEY},
    protobuf::{EnumOrUnknown, Message as _, MessageField},
    rendezvous_proto::*,
    sha2::{Digest, Sha256},
    socket_client::check_port,
    sodiumoxide::crypto::{box_, secretbox, sign},
    tcp::{kx_version_for, FramedStream, KxTranscript},
    tokio::{
        self,
        sync::{mpsc, watch},
        time::{Duration, Instant},
    },
    uuid::Uuid,
    AddrMangle, ResultType,
};
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, BTreeSet},
    ffi::c_void,
    net::{IpAddr, SocketAddr},
    ptr::{self, NonNull},
    time::{SystemTime, UNIX_EPOCH},
};

const MAX_LOGIN_PACKET: usize = 256 * 1024;
const MAX_MEDIA_PACKET: usize = 24 * 1024 * 1024;
const READ_TIMEOUT: Duration = Duration::from_secs(40);
const CONNECT_TIMEOUT_MS: u64 = 8_000;
const PRESERVE_PHYSICAL_DISPLAYS: bool = cfg!(target_abi = "sim");

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Target {
    Direct(String),
    PeerId(String),
}

impl Target {
    pub(crate) fn parse(value: &str) -> ResultType<Self> {
        let address = value.trim();
        let invalid =
            "Enter a Mac ID (e.g. 123 456 789) or a direct address (e.g. mac-mini.local).";
        ensure!(!address.is_empty() && address.len() <= 253, invalid);

        if let Ok(socket) = address.parse::<SocketAddr>() {
            ensure!(socket.port() > 0, "Enter a port between 1 and 65535.");
            return Ok(Self::Direct(socket.to_string()));
        }
        let bare_ip = address
            .strip_prefix('[')
            .and_then(|ip| ip.strip_suffix(']'))
            .unwrap_or(address);
        if let Ok(ip) = bare_ip.parse::<IpAddr>() {
            return Ok(Self::Direct(
                SocketAddr::new(ip, DEFAULT_DIRECT_ACCESS_PORT).to_string(),
            ));
        }

        // Anything containing a dot or colon (e.g. mac-mini.local or host:21120) is a direct address.
        if address.contains('.') || address.contains(':') {
            let (host, port) = match address.rsplit_once(':') {
                Some((host, port)) => (host, port.parse::<u16>().unwrap_or(0)),
                None => (address, DEFAULT_DIRECT_ACCESS_PORT),
            };
            ensure!(port > 0, "Enter a port between 1 and 65535.");
            ensure!(
                hbb_common::is_domain_port_str(&format!("{host}:{port}")),
                invalid
            );
            return Ok(Self::Direct(format!("{host}:{port}")));
        }

        // Otherwise treat as a RustDesk Peer ID (strip visual grouping spaces).
        let compact: String = address.chars().filter(|c| !c.is_whitespace()).collect();
        ensure!(
            !compact.is_empty()
                && compact.len() <= 64
                && compact
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_'),
            invalid
        );
        Ok(Self::PeerId(compact))
    }

    fn username(&self) -> String {
        match self {
            Self::Direct(addr) => addr.clone(),
            Self::PeerId(id) => id.clone(),
        }
    }
}

#[derive(Clone, Debug, Default)]
pub(crate) struct SessionOptions {
    pub(crate) rendezvous_server: String,
    pub(crate) relay_server: String,
    pub(crate) key: String,
    pub(crate) force_relay: bool,
    pub(crate) fps: i32,
    pub(crate) quality: i32,
}

impl SessionOptions {
    fn effective_fps(&self) -> i32 {
        if self.fps > 0 {
            self.fps.clamp(1, 120)
        } else {
            60
        }
    }

    fn image_quality_enum(code: i32) -> ImageQuality {
        match code {
            1 => ImageQuality::Best,
            2 => ImageQuality::Low,
            _ => ImageQuality::Balanced,
        }
    }
}

pub(crate) enum Command {
    Mouse {
        kind: i32,
        button: i32,
        x: i32,
        y: i32,
        modifiers: u8,
    },
    Click {
        button: i32,
        x: i32,
        y: i32,
        count: u8,
        modifiers: u8,
    },
    Scroll {
        dx: i32,
        dy: i32,
        modifiers: u8,
    },
    Key {
        code: u16,
        down: bool,
        modifiers: u8,
    },
    Text(String),
    Focus {
        request_id: u64,
        display: i32,
    },
    Fit {
        request_id: u64,
        width: i32,
        height: i32,
    },
    Display {
        request_id: u64,
        display: i32,
        name: String,
    },
    Options {
        fps: i32,
        quality: i32,
    },
    Verify(String),
}

pub(crate) fn failure(error: &hbb_common::anyhow::Error) -> Value {
    json!({ "type": "error", "message": error.to_string() })
}

pub(crate) struct Connection<'a> {
    target: Target,
    password: Option<String>,
    client_id: String,
    device_name: String,
    options: SessionOptions,
    callbacks: &'a Callbacks,
    session_id: u64,
    transport: String,
    secured: bool,
    ready: bool,
    verification_required: bool,
    can_input: bool,
    text_focus: bool,
    adaptive_display: bool,
    fit_available: bool,
    virtual_display: String,
    display_locked: bool,
    display_deferred: bool,
    displays: BTreeMap<i32, DisplayInfo>,
    display: i32,
    display_revision: u64,
    decoder: Option<Vp9>,
    decoder_reset_at: Option<Instant>,
    refresh_at: Option<Instant>,
    first_frame_logged_revision: u64,
    frames_in_window: u32,
    last_rtt_ms: Option<i64>,
    pressed_keys: BTreeSet<u16>,
    held_mouse: Option<(i32, i32, i32)>,
}

impl<'a> Connection<'a> {
    pub(crate) fn new(
        target: Target,
        password: String,
        client_id: String,
        device_name: String,
        options: SessionOptions,
        callbacks: &'a Callbacks,
    ) -> Self {
        Self {
            target,
            password: Some(password),
            client_id,
            device_name,
            options,
            callbacks,
            session_id: hbb_common::rand::random::<u64>().max(1),
            transport: "Direct IP".into(),
            secured: false,
            ready: false,
            verification_required: false,
            can_input: true,
            text_focus: false,
            adaptive_display: false,
            fit_available: false,
            virtual_display: String::new(),
            display_locked: false,
            display_deferred: false,
            displays: BTreeMap::new(),
            display: 0,
            display_revision: 0,
            decoder: None,
            decoder_reset_at: Some(Instant::now()),
            refresh_at: None,
            first_frame_logged_revision: u64::MAX,
            frames_in_window: 0,
            last_rtt_ms: None,
            pressed_keys: BTreeSet::new(),
            held_mouse: None,
        }
    }

    fn debug(&self, message: impl AsRef<str>) {
        self.callbacks.event(json!({
            "type": "debug",
            "message": message.as_ref(),
        }));
    }

    pub(crate) async fn run(
        mut self,
        mut commands: mpsc::Receiver<Command>,
        mut stop: watch::Receiver<bool>,
    ) -> ResultType<()> {
        let mut peer = match self.target.clone() {
            Target::Direct(address) => {
                self.transport = "Direct IP".into();
                self.secured = false;
                self.debug(format!("connect direct addr={address}"));
                tokio::select! {
                    _ = stop.changed() => return Ok(()),
                    connection = FramedStream::new(address.as_str(), None, CONNECT_TIMEOUT_MS) => connection,
                }
                .context("Couldn’t reach the Mac. Check its address, Direct IP Access and the local network permission.")?
            }
            Target::PeerId(peer_id) => {
                let (stream, transport, secured) = tokio::select! {
                    _ = stop.changed() => return Ok(()),
                    res = self.connect_via_rendezvous(&peer_id) => res?,
                };
                self.transport = transport;
                self.secured = secured;
                stream
            }
        };
        peer.0.codec_mut().set_max_packet_length(MAX_LOGIN_PACKET);
        peer.3 = 2500;
        let mut deadline = Instant::now() + READ_TIMEOUT;
        let mut first_frame_deadline = None;
        let mut stats_interval = tokio::time::interval(Duration::from_secs(2));
        stats_interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let mut stats_window_start = Instant::now();
        loop {
            let wake_at =
                first_frame_deadline.map_or(deadline, |first: Instant| first.min(deadline));
            tokio::select! {
                _ = stop.changed() => break,
                _ = tokio::time::sleep_until(wake_at) => {
                    if first_frame_deadline.is_some_and(|first| first <= Instant::now()) {
                        bail!("The Mac connected but did not send a picture. Check its Screen Recording permission.");
                    }
                    bail!("The Mac stopped responding.");
                }
                _ = stats_interval.tick(), if self.ready => {
                    let elapsed = stats_window_start.elapsed().as_secs_f64().max(0.1);
                    let fps = (f64::from(self.frames_in_window) / elapsed).round() as u32;
                    self.frames_in_window = 0;
                    stats_window_start = Instant::now();
                    self.callbacks.event(json!({
                        "type": "stats",
                        "fps": fps,
                        "rttMs": self.last_rtt_ms,
                        "transport": self.transport,
                        "secured": self.secured,
                    }));
                    let mut probe = Message::new();
                    probe.set_test_delay(TestDelay {
                        time: now_millis(),
                        from_client: true,
                        ..Default::default()
                    });
                    let _ = peer.send(&probe).await;
                }
                command = commands.recv() => {
                    let Some(command) = command else { break; };
                    self.command(&mut peer, command).await?;
                }
                packet = peer.next() => {
                    let data = packet.context("The Mac closed the connection.")??;
                    deadline = Instant::now() + if self.verification_required { Duration::from_secs(75) } else { READ_TIMEOUT };
                    if data.is_empty() { continue; }
                    let was_ready = self.ready;
                    let displayed = self.receive(&mut peer, Message::parse_from_bytes(&data)?).await?;
                    if !was_ready && self.ready { first_frame_deadline = Some(Instant::now() + READ_TIMEOUT); }
                    if displayed {
                        first_frame_deadline = None;
                        self.frames_in_window = self.frames_in_window.saturating_add(1);
                    }
                }
            }
        }
        let _ =
            tokio::time::timeout(Duration::from_millis(300), self.release_input(&mut peer)).await;
        Ok(())
    }

    async fn connect_via_rendezvous(
        &self,
        peer_id: &str,
    ) -> ResultType<(FramedStream, String, bool)> {
        let custom_rs = self.options.rendezvous_server.trim();
        let is_public = custom_rs.is_empty();
        let servers: Vec<String> = if is_public {
            RENDEZVOUS_SERVERS
                .iter()
                .map(|s| check_port(*s, RENDEZVOUS_PORT))
                .collect()
        } else {
            vec![check_port(custom_rs, RENDEZVOUS_PORT)]
        };
        let effective_key = if !self.options.key.trim().is_empty() {
            self.options.key.trim().to_owned()
        } else if is_public {
            RS_PUB_KEY.to_owned()
        } else {
            String::new()
        };

        let mut rendezvous_server = String::new();
        let mut socket = None;
        let mut last_err = None;
        for server in &servers {
            self.debug(format!("connect rendezvous server={server} peer={peer_id}"));
            match FramedStream::new(server.as_str(), None, CONNECT_TIMEOUT_MS).await {
                Ok(conn) => {
                    rendezvous_server = server.clone();
                    socket = Some(conn);
                    break;
                }
                Err(err) => {
                    last_err = Some(err);
                }
            }
        }
        let mut socket = socket.ok_or_else(|| {
            anyhow!(
                "Couldn’t reach the ID server ({}). {}",
                servers.first().map(String::as_str).unwrap_or("public"),
                last_err.map(|e| e.to_string()).unwrap_or_default()
            )
        })?;
        let local_addr = socket.local_addr();
        let mut msg_out = RendezvousMessage::new();
        msg_out.set_punch_hole_request(PunchHoleRequest {
            id: peer_id.to_owned(),
            nat_type: if self.options.force_relay {
                NatType::SYMMETRIC.into()
            } else {
                NatType::UNKNOWN_NAT.into()
            },
            licence_key: effective_key.clone(),
            conn_type: ConnType::DEFAULT_CONN.into(),
            version: PROTOCOL_VERSION.into(),
            udp_port: 0,
            force_relay: self.options.force_relay,
            ..Default::default()
        });

        let mut signed_id_pk = Vec::new();
        let mut relay_server = String::new();
        let mut peer_addr: Option<SocketAddr> = None;
        let mut is_local = false;

        'attempts: for attempt in 1..=3u64 {
            self.debug(format!(
                "tx PunchHoleRequest attempt={attempt} peer={peer_id} force_relay={}",
                self.options.force_relay
            ));
            socket.send(&msg_out).await?;
            let attempt_deadline = Instant::now() + Duration::from_secs(attempt * 3);
            while let Some(remaining) = attempt_deadline.checked_duration_since(Instant::now()) {
                let Some(msg_in) = next_rendezvous_msg(&mut socket, remaining).await else {
                    break;
                };
                match msg_in.union {
                    Some(rendezvous_message::Union::RelayResponse(rr)) => {
                        if !rr.refuse_reason.is_empty() {
                            bail!("{}", rr.refuse_reason);
                        }
                        let chosen_relay = resolve_relay_server(
                            &self.options.relay_server,
                            &rr.relay_server,
                            &rendezvous_server,
                        );
                        self.debug(format!(
                            "rx RelayResponse relay={chosen_relay} uuid_len={}",
                            rr.uuid.len()
                        ));
                        let rr_pk = rr.pk().to_vec();
                        let rr_uuid = rr.uuid;
                        drop(socket);
                        let mut stream =
                            create_relay_stream(peer_id, rr_uuid, &chosen_relay, &effective_key)
                                .await?;
                        let secured =
                            secure_connection(peer_id, rr_pk, &effective_key, &mut stream).await?;
                        return Ok((stream, "Relay".into(), secured));
                    }
                    Some(rendezvous_message::Union::PunchHoleResponse(ph)) => {
                        if ph.socket_addr.is_empty() {
                            if !ph.other_failure.is_empty() {
                                bail!("{}", ph.other_failure);
                            }
                            match ph.failure.enum_value() {
                                Ok(punch_hole_response::Failure::ID_NOT_EXIST) => {
                                    bail!("Mac ID “{peer_id}” does not exist on this ID server.");
                                }
                                Ok(punch_hole_response::Failure::OFFLINE) => {
                                    bail!("The remote Mac is offline.");
                                }
                                Ok(punch_hole_response::Failure::LICENSE_MISMATCH) => {
                                    bail!("Server key mismatch. Check the Public Key in Server Settings.");
                                }
                                Ok(punch_hole_response::Failure::LICENSE_OVERUSE) => {
                                    bail!("Server license limit reached.");
                                }
                                _ => bail!("Couldn’t locate the remote Mac via the ID server."),
                            }
                        }
                        is_local = ph.is_local();
                        peer_addr = Some(AddrMangle::decode(&ph.socket_addr));
                        signed_id_pk = ph.pk.to_vec();
                        relay_server = ph.relay_server;
                        self.debug(format!(
                            "rx PunchHoleResponse peer_addr={peer_addr:?} is_local={is_local} relay={relay_server:?}"
                        ));
                        break 'attempts;
                    }
                    _ => {}
                }
            }
        }
        drop(socket);

        let peer_addr = peer_addr.filter(|a| a.port() > 0).context(
            "Timed out waiting for the ID server. Check your server address and internet connection.",
        )?;
        let chosen_relay =
            resolve_relay_server(&self.options.relay_server, &relay_server, &rendezvous_server);

        // Try direct TCP punch first unless relay is forced.
        if !self.options.force_relay {
            let direct_timeout = if is_local { 1500 } else { 2000 };
            self.debug(format!(
                "attempt direct TCP peer_addr={peer_addr} is_local={is_local}"
            ));
            let direct = match FramedStream::new(peer_addr, Some(local_addr), direct_timeout).await
            {
                Ok(conn) => Ok(conn),
                Err(_) => FramedStream::new(peer_addr, None, direct_timeout).await,
            };
            if let Ok(mut stream) = direct {
                let secured =
                    secure_connection(peer_id, signed_id_pk, &effective_key, &mut stream).await?;
                let label = if is_local { "Direct LAN" } else { "Direct P2P" };
                return Ok((stream, label.into(), secured));
            }
            self.debug("direct TCP failed; falling back to relay");
        }

        let mut stream = request_relay_stream(
            peer_id,
            &chosen_relay,
            &rendezvous_server,
            !signed_id_pk.is_empty(),
            &effective_key,
        )
        .await?;
        let secured = secure_connection(peer_id, signed_id_pk, &effective_key, &mut stream).await?;
        Ok((stream, "Relay".into(), secured))
    }

    async fn receive(&mut self, peer: &mut FramedStream, message: Message) -> ResultType<bool> {
        match message.union {
            Some(message::Union::Hash(hash)) if !self.ready => {
                let password = self
                    .password
                    .take()
                    .context("The Mac sent another login challenge.")?;
                ensure!(
                    !hash.challenge.is_empty(),
                    "The Mac sent an invalid login challenge."
                );
                peer.send(&self.login(&password, &hash)).await?;
            }
            Some(message::Union::LoginResponse(response)) if !self.ready => match response.union {
                Some(login_response::Union::PeerInfo(info)) => {
                    self.ready = true;
                    self.verification_required = false;
                    peer.0.codec_mut().set_max_packet_length(MAX_MEDIA_PACKET);
                    self.text_focus = info.features.swiftdesk_text_focus;
                    self.adaptive_display = info.features.swiftdesk_adaptive_display;
                    self.fit_available = self.adaptive_display
                        && (!PRESERVE_PHYSICAL_DISPLAYS
                            || info.features.swiftdesk_preserve_physical_displays);
                    self.set_display_snapshot(info.current_display, info.displays);
                    self.callbacks.event(json!({
                        "type": "connected", "name": info.hostname, "input": self.can_input,
                        "textFocus": self.text_focus, "adaptiveDisplay": self.adaptive_display,
                        "fitAvailable": self.fit_available,
                        "transport": self.transport, "secured": self.secured,
                    }));
                    self.send_displays(0, "");
                }
                Some(login_response::Union::Error(error))
                    if error == "2FA Required" || error == "Wrong 2FA Code" =>
                {
                    self.verification_required = true;
                    self.callbacks.event(json!({ "type": "verification", "message": (error != "2FA Required").then_some(error) }));
                }
                Some(login_response::Union::Error(error)) if error == "No Password Access" => {
                    bail!("This Mac requires an approval mode that accepts a connection password.");
                }
                Some(login_response::Union::Error(error)) => bail!("{error}"),
                _ => bail!("The Mac sent an invalid login response."),
            },
            Some(message::Union::TestDelay(probe)) if !probe.from_client => {
                let mut reply = Message::new();
                reply.set_test_delay(probe);
                peer.send(&reply).await?;
            }
            Some(message::Union::TestDelay(probe)) if probe.from_client => {
                let rtt = now_millis() - probe.time;
                if (0..=60_000).contains(&rtt) {
                    self.last_rtt_ms = Some(rtt);
                }
            }
            Some(message::Union::PeerInfo(info)) if self.ready => {
                if !info.displays.is_empty() {
                    let count = info.displays.len();
                    let index = self
                        .active_display()
                        .filter(|display| !display.name.is_empty())
                        .and_then(|active| {
                            info.displays
                                .iter()
                                .position(|display| display.name == active.name)
                        })
                        .map(|index| index as i32)
                        .unwrap_or_else(|| {
                            if self.display >= 0 && (self.display as usize) < info.displays.len() {
                                self.display
                            } else {
                                info.current_display
                            }
                        });
                    self.set_display_snapshot(index, info.displays);
                    self.debug(format!(
                        "rx PeerInfo displays={count} selected={index} rev={}",
                        self.display_revision
                    ));
                    self.send_displays(0, "");
                }
            }
            Some(message::Union::Misc(misc)) => match misc.union {
                Some(misc::Union::CloseReason(reason)) => bail!(
                    "{}",
                    if reason.is_empty() {
                        "Mac disconnected"
                    } else {
                        &reason
                    }
                ),
                Some(misc::Union::PermissionInfo(permission))
                    if permission.permission == permission_info::Permission::Keyboard.into() =>
                {
                    self.can_input = permission.enabled;
                    self.callbacks
                        .event(json!({ "type": "permission", "input": self.can_input }));
                }
                Some(misc::Union::SwitchDisplay(display)) if self.ready => {
                    self.switch_display(display)
                }
                Some(misc::Union::SwiftdeskDisplayState(state))
                    if self.ready && self.adaptive_display =>
                {
                    let req = state.request_id;
                    let cur = state.current_display;
                    let count = state.displays.len();
                    let vdisp = state.virtual_display.clone();
                    let err = state.error.clone();
                    self.virtual_display = state.virtual_display;
                    self.display_locked = state.locked;
                    self.display_deferred = state.deferred;
                    if state.displays.get(state.current_display as usize).is_some() {
                        self.set_display_snapshot(state.current_display, state.displays);
                    }
                    self.debug(format!(
                        "rx DisplayState req={req} cur={cur} displays={count} virtual={vdisp:?} rev={} locked={} deferred={} err={err:?}",
                        self.display_revision, self.display_locked, self.display_deferred
                    ));
                    self.send_displays(state.request_id, &state.error);
                }
                Some(misc::Union::SwiftdeskTextFocus(focus)) if self.ready && self.can_input => {
                    self.send_focus(focus)
                }
                _ => {}
            },
            Some(message::Union::VideoFrame(frame)) if self.ready => {
                if let Some(display) = self.active_display() {
                    if frame.display != self.display
                        || (!frame.swiftdesk_display_name.is_empty()
                            && frame.swiftdesk_display_name != display.name)
                    {
                        return Ok(false);
                    }
                    let origin = (display.x, display.y);
                    let fit_size = (!self.virtual_display.is_empty()
                        && display.name == self.virtual_display)
                        .then_some((display.width as u32, display.height as u32));
                    match self.decode(&frame, origin, fit_size) {
                        Ok(DecodeOutcome::Displayed) => return Ok(true),
                        Ok(DecodeOutcome::Skipped) => return Ok(false),
                        Ok(DecodeOutcome::AwaitingKeyframe) => {
                            if self
                                .decoder_reset_at
                                .is_none_or(|time| time.elapsed() >= Duration::from_millis(1500))
                                && self
                                    .refresh_at
                                    .is_none_or(|time| time.elapsed() >= Duration::from_secs(2))
                            {
                                self.refresh_at = Some(Instant::now());
                                self.debug(format!(
                                    "tx refresh_video reason=awaiting_keyframe rev={}",
                                    self.display_revision
                                ));
                                peer.send(&misc_message(|misc| misc.set_refresh_video(true)))
                                    .await?;
                            }
                            return Ok(false);
                        }
                        Err(error) if frame.has_vp9s() => {
                            if self
                                .refresh_at
                                .is_none_or(|time| time.elapsed() >= Duration::from_secs(2))
                            {
                                self.decoder = None;
                                self.decoder_reset_at = Some(Instant::now());
                                self.refresh_at = Some(Instant::now());
                                self.debug(format!(
                                    "tx refresh_video reason=decode_error err={error} rev={}",
                                    self.display_revision
                                ));
                                peer.send(&misc_message(|misc| misc.set_refresh_video(true)))
                                    .await?;
                            }
                            hbb_common::log::debug!("Mobile VP9 frame skipped: {error}");
                        }
                        Err(error) => return Err(error),
                    }
                }
            }
            _ => {}
        }
        Ok(false)
    }

    fn login(&self, password: &str, hash: &Hash) -> Message {
        let mut message = Message::new();
        message.set_login_request(LoginRequest {
            username: self.target.username(),
            password: challenge_response(password, hash).into(),
            session_id: self.session_id,
            my_id: self.client_id.clone(),
            my_name: self.device_name.clone(),
            my_platform: "iOS".into(),
            version: PROTOCOL_VERSION.into(),
            option: MessageField::some(OptionMessage {
                image_quality: SessionOptions::image_quality_enum(self.options.quality).into(),
                custom_fps: self.options.effective_fps(),
                disable_audio: option_message::BoolOption::Yes.into(),
                disable_clipboard: option_message::BoolOption::Yes.into(),
                enable_file_transfer: option_message::BoolOption::No.into(),
                supported_decoding: MessageField::some(SupportedDecoding {
                    ability_vp9: 1,
                    prefer: supported_decoding::PreferCodec::VP9.into(),
                    ..Default::default()
                }),
                ..Default::default()
            }),
            ..Default::default()
        });
        message
    }

    async fn command(&mut self, peer: &mut FramedStream, command: Command) -> ResultType<()> {
        if let Command::Verify(code) = command {
            if self.verification_required && !self.ready {
                let mut msg = Message::new();
                msg.set_auth_2fa(Auth2FA {
                    code,
                    ..Default::default()
                });
                peer.send(&msg).await?;
            }
            return Ok(());
        }
        if !self.ready {
            return Ok(());
        }
        match command {
            Command::Fit {
                request_id,
                width,
                height,
            } => {
                if self.fit_available && self.can_input {
                    use swift_desk_display_request::Target;
                    let viewport = Resolution {
                        width,
                        height,
                        ..Default::default()
                    };
                    let target = if PRESERVE_PHYSICAL_DISPLAYS {
                        Target::ViewportWithPhysicalDisplays(viewport)
                    } else {
                        Target::Viewport(viewport)
                    };
                    self.request_display(peer, request_id, target).await?;
                } else {
                    self.send_displays(
                        request_id,
                        "Fit to Window is unavailable for this Mac session.",
                    );
                }
            }
            Command::Display {
                request_id,
                display,
                name,
            } => {
                self.request_physical_display(peer, request_id, display, name)
                    .await?;
            }
            Command::Options { fps, quality } => {
                let mut option = OptionMessage::default();
                if fps > 0 {
                    let clamped = fps.clamp(1, 120);
                    self.options.fps = clamped;
                    option.custom_fps = clamped;
                }
                if quality >= 0 {
                    self.options.quality = quality;
                    option.image_quality = SessionOptions::image_quality_enum(quality).into();
                }
                self.debug(format!("tx options fps={} quality={}", option.custom_fps, quality));
                peer.send(&misc_message(|misc| misc.set_option(option)))
                    .await?;
            }
            Command::Focus {
                request_id,
                display,
            } if self.can_input && self.text_focus && display == self.display => {
                if let Some(info) = self.active_display() {
                    let display_name = info.name.clone();
                    peer.send(&misc_message(|misc| {
                        misc.set_swiftdesk_text_focus_request(SwiftDeskTextFocusRequest {
                            request_id,
                            display,
                            display_name,
                            ..Default::default()
                        })
                    }))
                    .await?;
                }
            }
            _ if !self.can_input => {}
            Command::Mouse {
                kind,
                button,
                x,
                y,
                modifiers,
            } => {
                peer.send(&mouse(kind, button, x, y, modifiers)).await?;
                if kind == 1 {
                    self.held_mouse = Some((button, x, y));
                } else if let Some((held, _, _)) = self.held_mouse {
                    self.held_mouse = (kind != 2 || held != button).then_some((held, x, y));
                }
            }
            Command::Click {
                button,
                x,
                y,
                count,
                modifiers,
            } => {
                peer.send(&mouse(0, 0, x, y, modifiers)).await?;
                for _ in 0..count {
                    peer.send(&mouse(1, button, x, y, modifiers)).await?;
                    peer.send(&mouse(2, button, x, y, modifiers)).await?;
                }
            }
            Command::Scroll { dx, dy, modifiers } => {
                peer.send(&mouse(3, 4, dx, dy, modifiers)).await?
            }
            Command::Key {
                code,
                down,
                modifiers,
            } => {
                peer.send(&key(code, down, modifiers)).await?;
                if down {
                    self.pressed_keys.insert(code);
                } else {
                    self.pressed_keys.remove(&code);
                }
            }
            Command::Text(text) => {
                let mut key = KeyEvent {
                    down: true,
                    press: true,
                    ..Default::default()
                };
                key.set_seq(text);
                let mut message = Message::new();
                message.set_key_event(key);
                peer.send(&message).await?;
            }
            _ => {}
        }
        Ok(())
    }

    async fn release_input(&mut self, peer: &mut FramedStream) -> ResultType<()> {
        if let Some((button, x, y)) = self.held_mouse.take() {
            peer.send(&mouse(2, button, x, y, 0)).await?;
        }
        for code in std::mem::take(&mut self.pressed_keys) {
            peer.send(&key(code, false, 0)).await?;
        }
        Ok(())
    }

    fn active_display(&self) -> Option<&DisplayInfo> {
        self.displays.get(&self.display)
    }

    fn update_display_revision(&mut self, index: i32, display: Option<&DisplayInfo>) {
        fn geometry(display: &DisplayInfo) -> (&str, i32, i32, i32, i32) {
            (
                &display.name,
                display.x,
                display.y,
                display.width,
                display.height,
            )
        }
        if self.display != index || self.active_display().map(geometry) != display.map(geometry) {
            self.decoder = None;
            self.decoder_reset_at = Some(Instant::now());
            self.refresh_at = None;
            self.display_revision += 1;
        }
        self.display = index;
    }

    fn set_display_snapshot(&mut self, index: i32, displays: Vec<DisplayInfo>) {
        let displays: BTreeMap<_, _> = displays
            .into_iter()
            .enumerate()
            .map(|(index, display)| (index as i32, display))
            .collect();
        let index = if displays.contains_key(&index) {
            index
        } else {
            0
        };
        self.update_display_revision(index, displays.get(&index));
        self.displays = displays;
    }

    fn switch_display(&mut self, switch: SwitchDisplay) {
        if switch.display < 0 || switch.width <= 0 || switch.height <= 0 {
            return;
        }
        let mut display = self
            .displays
            .get(&switch.display)
            .cloned()
            .unwrap_or_default();
        display.x = switch.x;
        display.y = switch.y;
        display.width = switch.width;
        display.height = switch.height;
        if !switch.swiftdesk_display_name.is_empty() {
            display.name = switch.swiftdesk_display_name;
        }
        self.update_display_revision(switch.display, Some(&display));
        self.debug(format!(
            "rx SwitchDisplay idx={} name={:?} {}x{} rev={}",
            self.display, display.name, display.width, display.height, self.display_revision
        ));
        self.displays.insert(self.display, display);
        self.send_displays(0, "");
    }

    async fn request_display(
        &mut self,
        peer: &mut FramedStream,
        request_id: u64,
        target: swift_desk_display_request::Target,
    ) -> ResultType<()> {
        self.release_input(peer).await?;
        peer.send(&misc_message(|misc| {
            misc.set_swiftdesk_display_request(SwiftDeskDisplayRequest {
                request_id,
                target: Some(target),
                ..Default::default()
            })
        }))
        .await
    }

    async fn request_physical_display(
        &mut self,
        peer: &mut FramedStream,
        request_id: u64,
        index: i32,
        name: String,
    ) -> ResultType<()> {
        if self.adaptive_display && (index == -1 || !name.is_empty()) {
            return self
                .request_display(
                    peer,
                    request_id,
                    swift_desk_display_request::Target::PhysicalDisplay(name),
                )
                .await;
        }
        let target = if name.is_empty() {
            self.displays.contains_key(&index).then_some(index)
        } else {
            self.displays
                .iter()
                .find_map(|(&index, display)| (display.name == name).then_some(index))
        };
        let Some(display) = target else {
            self.send_displays(request_id, "That display is no longer available.");
            return Ok(());
        };
        if display == self.display {
            return Ok(());
        }
        self.release_input(peer).await?;
        peer.send(&misc_message(|misc| {
            misc.set_switch_display(SwitchDisplay {
                display,
                ..Default::default()
            })
        }))
        .await?;
        peer.send(&misc_message(|misc| {
            misc.set_capture_displays(CaptureDisplays {
                set: vec![display],
                ..Default::default()
            })
        }))
        .await
    }

    fn send_displays(&self, request_id: u64, message: &str) {
        let displays: Vec<_> = self.displays.iter().map(|(index, display)| {
            json!({ "id": index, "name": display.name, "width": display.width, "height": display.height })
        }).collect();
        self.callbacks.event(json!({
            "type": "displays", "displays": displays, "display": self.display,
            "displayRevision": self.display_revision, "virtualDisplay": self.virtual_display,
            "displayLocked": self.display_locked, "displayDeferred": self.display_deferred,
            "request": request_id, "message": message,
        }));
    }

    fn send_focus(&self, focus: SwiftDeskTextFocus) {
        if focus.display != self.display
            || self
                .active_display()
                .is_none_or(|display| display.name != focus.display_name)
        {
            return;
        }
        let rect = |rect: &swift_desk_text_focus::Rect| json!({ "x": rect.x, "y": rect.y, "width": rect.width, "height": rect.height });
        self.callbacks.event(json!({
            "type": "focus", "request": focus.request_id, "display": focus.display,
            "field": focus.field.as_ref().map(rect), "caret": focus.caret.as_ref().map(rect), "secure": focus.secure,
        }));
    }

    fn decode(
        &mut self,
        frame: &VideoFrame,
        (origin_x, origin_y): (i32, i32),
        fit_size: Option<(u32, u32)>,
    ) -> ResultType<DecodeOutcome> {
        ensure!(
            frame.has_vp9s(),
            "The Mac chose a video codec this preview cannot display."
        );
        if self.decoder.is_none() {
            self.decoder = Some(Vp9::new()?);
            if self.decoder_reset_at.is_none() {
                self.decoder_reset_at = Some(Instant::now());
            }
        }
        let decoder = self.decoder.as_mut().unwrap();
        let mut displayed = false;
        let mut awaiting_keyframe = false;
        for packet in &frame.vp9s().frames {
            match decoder.decode(&packet.data)? {
                Vp9Frame::Image(image) => {
                    if fit_size.is_some_and(|size| size != (image.source_width, image.source_height))
                    {
                        continue;
                    }
                    let stride = image.width * 4;
                    if self.first_frame_logged_revision != self.display_revision {
                        self.first_frame_logged_revision = self.display_revision;
                        self.callbacks.event(json!({
                            "type": "debug",
                            "message": format!(
                                "rx first frame rev={} display={} source={}x{} decoded={}x{}",
                                self.display_revision,
                                frame.display,
                                image.source_width,
                                image.source_height,
                                image.width,
                                image.height
                            ),
                        }));
                    }
                    self.callbacks.frame(&SDMobileFrame {
                        data: image.data,
                        length: stride as usize * image.height as usize,
                        width: image.width,
                        height: image.height,
                        source_width: image.source_width,
                        source_height: image.source_height,
                        stride,
                        origin_x,
                        origin_y,
                        display: frame.display,
                        display_revision: self.display_revision,
                    });
                    displayed = true;
                }
                Vp9Frame::AwaitingKeyframe => {
                    awaiting_keyframe = true;
                }
                Vp9Frame::Pending => {}
            }
        }
        if displayed {
            Ok(DecodeOutcome::Displayed)
        } else if awaiting_keyframe {
            Ok(DecodeOutcome::AwaitingKeyframe)
        } else {
            Ok(DecodeOutcome::Skipped)
        }
    }
}

fn now_millis() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn resolve_relay_server(configured: &str, advertised: &str, rendezvous: &str) -> String {
    let configured = configured.trim();
    if !configured.is_empty() {
        return check_port(configured, RELAY_PORT);
    }
    let advertised = advertised.trim();
    if !advertised.is_empty() {
        return check_port(advertised, RELAY_PORT);
    }
    let host = if let Some(rest) = rendezvous.strip_prefix('[') {
        rest.split(']').next().unwrap_or(rendezvous)
    } else {
        rendezvous.rsplit_once(':').map(|(h, _)| h).unwrap_or(rendezvous)
    };
    check_port(host, RELAY_PORT)
}

async fn next_rendezvous_msg(
    socket: &mut FramedStream,
    timeout: Duration,
) -> Option<RendezvousMessage> {
    let deadline = Instant::now() + timeout;
    while let Some(remaining) = deadline.checked_duration_since(Instant::now()) {
        match tokio::time::timeout(remaining, socket.next()).await {
            Ok(Some(Ok(bytes))) => {
                if let Ok(msg) = RendezvousMessage::parse_from_bytes(&bytes) {
                    if !matches!(msg.union, Some(rendezvous_message::Union::KeyExchange(_))) {
                        return Some(msg);
                    }
                }
            }
            _ => return None,
        }
    }
    None
}

async fn request_relay_stream(
    peer_id: &str,
    relay_server: &str,
    rendezvous_server: &str,
    secure: bool,
    key: &str,
) -> ResultType<FramedStream> {
    let mut uuid = String::new();
    let mut chosen_relay = relay_server.to_owned();
    let mut accepted = false;
    for _ in 1..=3 {
        let mut socket = FramedStream::new(rendezvous_server, None, CONNECT_TIMEOUT_MS)
            .await
            .context("Couldn’t reconnect to the ID server to request a relay.")?;
        uuid = Uuid::new_v4().to_string();
        let mut msg = RendezvousMessage::new();
        msg.set_request_relay(RequestRelay {
            id: peer_id.to_owned(),
            uuid: uuid.clone(),
            relay_server: chosen_relay.clone(),
            secure,
            ..Default::default()
        });
        socket.send(&msg).await?;
        if let Some(reply) =
            next_rendezvous_msg(&mut socket, Duration::from_millis(CONNECT_TIMEOUT_MS)).await
        {
            if let Some(rendezvous_message::Union::RelayResponse(rr)) = reply.union {
                if !rr.refuse_reason.is_empty() {
                    bail!("{}", rr.refuse_reason);
                }
                if !rr.relay_server.is_empty() {
                    chosen_relay = check_port(rr.relay_server, RELAY_PORT);
                }
                accepted = true;
                break;
            }
        }
    }
    ensure!(accepted, "Timed out requesting a relay session from the ID server.");
    create_relay_stream(peer_id, uuid, &chosen_relay, key).await
}

async fn create_relay_stream(
    peer_id: &str,
    uuid: String,
    relay_server: &str,
    key: &str,
) -> ResultType<FramedStream> {
    let relay_addr = check_port(relay_server, RELAY_PORT);
    let mut conn = FramedStream::new(relay_addr.as_str(), None, CONNECT_TIMEOUT_MS)
        .await
        .with_context(|| format!("Couldn’t reach the relay server ({relay_addr})."))?;
    let mut msg = RendezvousMessage::new();
    msg.set_request_relay(RequestRelay {
        licence_key: key.to_owned(),
        id: peer_id.to_owned(),
        uuid,
        conn_type: ConnType::DEFAULT_CONN.into(),
        ..Default::default()
    });
    conn.send(&msg).await?;
    Ok(conn)
}

fn decode_rs_pk(key_b64: &str) -> Option<sign::PublicKey> {
    let bytes = hbb_common::base64::engine::general_purpose::STANDARD
        .decode(key_b64.trim())
        .ok()?;
    let arr: [u8; 32] = bytes.try_into().ok()?;
    Some(sign::PublicKey(arr))
}

fn decode_signed_id_pk(signed: &[u8], key: &sign::PublicKey) -> ResultType<(String, [u8; 32], u32)> {
    let verified = sign::verify(signed, key).map_err(|_| anyhow!("Peer signature verification failed"))?;
    let id_pk = IdPk::parse_from_bytes(&verified)?;
    let pk: [u8; 32] = id_pk
        .pk
        .as_ref()
        .try_into()
        .map_err(|_| anyhow!("Invalid peer public key length"))?;
    Ok((id_pk.id, pk, id_pk.kx_version))
}

fn create_symmetric_key(their_pk: [u8; 32]) -> (Bytes, Bytes, secretbox::Key) {
    let their_pk = box_::PublicKey(their_pk);
    let (our_pk, our_sk) = box_::gen_keypair();
    let key = secretbox::gen_key();
    let nonce = box_::Nonce([0u8; box_::NONCEBYTES]);
    let sealed = box_::seal(&key.0, &nonce, &their_pk, &our_sk);
    (Vec::from(our_pk.0).into(), sealed.into(), key)
}

async fn secure_connection(
    peer_id: &str,
    signed_id_pk: Vec<u8>,
    key: &str,
    conn: &mut FramedStream,
) -> ResultType<bool> {
    let rs_pk = decode_rs_pk(if key.trim().is_empty() { RS_PUB_KEY } else { key });
    let mut peer_sign_pk = None;
    if !signed_id_pk.is_empty() {
        if let Some(rs_pk) = rs_pk {
            if let Ok((id, pk, _)) = decode_signed_id_pk(&signed_id_pk, &rs_pk) {
                if id == peer_id {
                    peer_sign_pk = Some(sign::PublicKey(pk));
                }
            }
        }
    }
    let Some(sign_pk) = peer_sign_pk else {
        conn.send(&Message::new()).await?;
        return Ok(false);
    };
    let packet = tokio::time::timeout(READ_TIMEOUT, conn.next())
        .await
        .context("Timed out during encrypted handshake.")?
        .context("The remote Mac closed the connection during handshake.")??;
    if let Ok(msg_in) = Message::parse_from_bytes(&packet) {
        if let Some(message::Union::SignedId(si)) = msg_in.union {
            if let Ok((id, their_pk, kx_version)) = decode_signed_id_pk(&si.id, &sign_pk) {
                if id == peer_id {
                    let (asymmetric_value, symmetric_value, sym_key) = create_symmetric_key(their_pk);
                    let picked = kx_version_for(kx_version);
                    let mut msg_out = Message::new();
                    msg_out.set_public_key(PublicKey {
                        asymmetric_value: asymmetric_value.clone(),
                        symmetric_value,
                        kx_version: picked,
                        ..Default::default()
                    });
                    tokio::time::timeout(
                        Duration::from_millis(CONNECT_TIMEOUT_MS),
                        conn.send(&msg_out),
                    )
                    .await
                    .context("Timed out sending encryption key.")??;
                    if picked == 0 {
                        conn.set_key(sym_key);
                    } else {
                        conn.set_key_split(
                            sym_key,
                            true,
                            &KxTranscript {
                                initiator_pk: &asymmetric_value,
                                responder_pk: &their_pk,
                                advertised: kx_version,
                                picked,
                            },
                        )?;
                    }
                    return Ok(true);
                }
            }
            let mut msg_out = Message::new();
            msg_out.set_public_key(PublicKey::new());
            conn.send(&msg_out).await?;
            return Ok(false);
        }
    }
    conn.send(&Message::new()).await?;
    Ok(false)
}

fn challenge_response(password: &str, hash: &Hash) -> Vec<u8> {
    let mut salted = Sha256::new();
    salted.update(password);
    salted.update(&hash.salt);
    let mut response = Sha256::new();
    response.update(salted.finalize());
    response.update(&hash.challenge);
    response.finalize().to_vec()
}

fn misc_message(set: impl FnOnce(&mut Misc)) -> Message {
    let mut message = Message::new();
    let mut misc = Misc::new();
    set(&mut misc);
    message.set_misc(misc);
    message
}

fn mouse(kind: i32, button: i32, x: i32, y: i32, modifiers: u8) -> Message {
    let mut message = Message::new();
    message.set_mouse_event(MouseEvent {
        mask: kind | (button << 3),
        x,
        y,
        modifiers: modifier_keys(modifiers),
        ..Default::default()
    });
    message
}

fn key(code: u16, down: bool, modifiers: u8) -> Message {
    let mut key = KeyEvent {
        down,
        mode: KeyboardMode::Map.into(),
        modifiers: modifier_keys(modifiers),
        ..Default::default()
    };
    key.set_chr(u32::from(code));
    let mut message = Message::new();
    message.set_key_event(key);
    message
}

fn modifier_keys(bits: u8) -> Vec<EnumOrUnknown<ControlKey>> {
    [
        ControlKey::Shift,
        ControlKey::Control,
        ControlKey::Alt,
        ControlKey::Meta,
        ControlKey::CapsLock,
    ]
    .into_iter()
    .enumerate()
    .filter(|(index, _)| bits & (1 << index) != 0)
    .map(|(_, key)| key.into())
    .collect()
}

#[repr(C)]
struct DecodedImage {
    data: *const u8,
    width: u32,
    height: u32,
    source_width: u32,
    source_height: u32,
}

extern "C" {
    fn sd_vp9_create() -> *mut c_void;
    fn sd_vp9_destroy(decoder: *mut c_void);
    fn sd_vp9_decode(
        decoder: *mut c_void,
        data: *const u8,
        length: u32,
        image: *mut DecodedImage,
    ) -> i32;
}

enum DecodeOutcome {
    Displayed,
    Skipped,
    AwaitingKeyframe,
}

enum Vp9Frame {
    Image(DecodedImage),
    Pending,
    AwaitingKeyframe,
}

struct Vp9(NonNull<c_void>);

impl Vp9 {
    fn new() -> ResultType<Self> {
        NonNull::new(unsafe { sd_vp9_create() })
            .map(Self)
            .context("Couldn’t initialize the VP9 decoder.")
    }

    fn decode(&mut self, data: &[u8]) -> ResultType<Vp9Frame> {
        ensure!(
            !data.is_empty() && data.len() <= MAX_MEDIA_PACKET,
            "Invalid VP9 frame length."
        );
        let mut image = DecodedImage {
            data: ptr::null(),
            width: 0,
            height: 0,
            source_width: 0,
            source_height: 0,
        };
        match unsafe {
            sd_vp9_decode(
                self.0.as_ptr(),
                data.as_ptr(),
                data.len() as u32,
                &mut image,
            )
        } {
            1 => Ok(Vp9Frame::Image(image)),
            0 => Ok(Vp9Frame::Pending),
            -2 => Ok(Vp9Frame::AwaitingKeyframe),
            _ => Err(anyhow!("Invalid VP9 frame")),
        }
    }
}

impl Drop for Vp9 {
    fn drop(&mut self) {
        unsafe { sd_vp9_destroy(self.0.as_ptr()) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn targets_support_both_direct_addresses_and_peer_ids() {
        for (input, output) in [
            ("172.16.0.1", Target::Direct("172.16.0.1:21118".into())),
            ("  mac-mini.local  ", Target::Direct("mac-mini.local:21118".into())),
            ("mac-mini.local:4500", Target::Direct("mac-mini.local:4500".into())),
            ("[::1]", Target::Direct("[::1]:21118".into())),
            ("fd00::1", Target::Direct("[fd00::1]:21118".into())),
            ("123456789", Target::PeerId("123456789".into())),
            ("123 456 789", Target::PeerId("123456789".into())),
            ("mac_studio-01", Target::PeerId("mac_studio-01".into())),
        ] {
            assert_eq!(Target::parse(input).unwrap(), output, "{input}");
        }
        for input in [
            "",
            "   ",
            "http://mac-mini.local",
            "mac-mini.local:0",
            "127.0.0.1:0",
            "example.com:65536",
        ] {
            assert!(Target::parse(input).is_err(), "{input}");
        }
    }
}
