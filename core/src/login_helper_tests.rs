use super::*;

#[derive(Clone, Debug, PartialEq)]
struct Posted(u16, bool, u64, bool);
struct Fake {
    events: Arc<Mutex<Vec<Posted>>>,
    fail: bool,
    locked: bool,
    permission_requests: usize,
}
impl Backend for Fake {
    fn status(&self) -> Status {
        Status {
            pid: 123,
            uid: 501,
            session: 1001,
            graphical: true,
            on_console: true,
            locked: self.locked,
            post_event_access: !self.fail,
            ..Status::default()
        }
    }
    fn post(&mut self, code: u16, down: bool, flags: u64, repeat: bool) -> Result<(), String> {
        if self.fail {
            return Err("permission denied".into());
        }
        self.events
            .lock()
            .unwrap()
            .push(Posted(code, down, flags, repeat));
        Ok(())
    }

    fn request_post_event_access(&mut self) {
        self.permission_requests += 1;
    }
}
fn fake_server() -> (Server<Fake>, Arc<Mutex<Vec<Posted>>>) {
    let events = Arc::new(Mutex::new(Vec::new()));
    (
        Server {
            keyboard: Keyboard::new(Fake {
                events: events.clone(),
                fail: false,
                locked: false,
                permission_requests: 0,
            }),
            owner: None,
        },
        events,
    )
}
fn request(id: u64, command: Command) -> Request {
    Request {
        version: VERSION,
        id,
        command,
    }
}
fn key(code: u16, down: bool, flags: u64) -> Command {
    Command::Key { code, down, flags }
}

#[test]
fn raw_map_preserves_zero_keycode_and_modifiers() {
    let mut event = KeyEvent::new();
    event.mode = KeyboardMode::Map.into();
    event.set_chr(0);
    event.modifiers = vec![ControlKey::Shift.into(), ControlKey::CapsLock.into()];
    assert_eq!(raw_key(&event), Some((0, (1 << 17) | (1 << 16))));
    event.mode = KeyboardMode::Legacy.into();
    assert_eq!(raw_key(&event), None);
    event.mode = KeyboardMode::Map.into();
    event.set_chr(65536);
    assert_eq!(raw_key(&event), None);
}
#[test]
fn invalid_key_or_flags_cannot_be_acknowledged_as_posted() {
    let (mut server, events) = fake_server();
    for command in [key(128, true, 0), key(0, true, 1 << 40)] {
        let reply = server.reply(&Peer::default(), 1, request(3, command));
        assert!(!reply.posted);
        assert!(reply.error.is_some());
    }
    assert!(events.lock().unwrap().is_empty());
    assert!(server.owner.is_none());
}
#[test]
fn failed_permission_does_not_record_a_held_key() {
    let (mut server, events) = fake_server();
    server.keyboard.backend.fail = true;
    assert!(server
        .reply(&Peer::default(), 1, request(1, key(0, true, 0)))
        .error
        .is_some());
    assert!(events.lock().unwrap().is_empty());
    assert!(server.keyboard.held.is_empty());
}
#[test]
fn explicit_flags_clear_lock_shortcut_and_preserve_shift() {
    let (mut server, events) = fake_server();
    for (i, (code, down, flags)) in [
        (55, true, 1 << 20),
        (55, false, 0),
        (56, true, 1 << 17),
        (0, true, 1 << 17),
        (0, false, 1 << 17),
        (56, false, 0),
        (1, true, 0),
        (1, false, 0),
    ]
    .into_iter()
    .enumerate()
    {
        let reply = server.reply(
            &Peer::default(),
            1,
            request(i as u64, key(code, down, flags)),
        );
        assert!(reply.posted);
        assert_eq!(reply.events_posted, i as u64 + 1);
    }
    assert_eq!(events.lock().unwrap()[6], Posted(1, true, 0, false));
    assert!(server.keyboard.held.is_empty());
}
#[test]
fn autorepeat_requires_an_existing_keydown() {
    let (mut server, events) = fake_server();
    server.reply(&Peer::default(), 1, request(1, key(0, true, 0)));
    server.reply(&Peer::default(), 1, request(2, key(0, true, 0)));
    server.reply(&Peer::default(), 1, request(3, key(0, false, 0)));
    assert_eq!(
        *events.lock().unwrap(),
        vec![
            Posted(0, true, 0, false),
            Posted(0, true, 0, true),
            Posted(0, false, 0, false)
        ]
    );
}
#[test]
fn diagnostic_connections_cannot_reset_the_input_owner() {
    let (mut server, events) = fake_server();
    server.reply(&Peer::default(), 1, request(1, key(56, true, 1 << 17)));
    assert!(server
        .reply(&Peer::default(), 2, request(2, Command::Status))
        .error
        .is_none());
    assert!(server
        .reply(&Peer::default(), 2, request(3, Command::Reset))
        .error
        .is_some());
    assert!(server
        .reply(&Peer::default(), 2, request(4, key(0, true, 0)))
        .error
        .is_some());
    server.disconnected(2);
    assert_eq!(events.lock().unwrap().len(), 1);
    server.disconnected(1);
    assert_eq!(
        events.lock().unwrap().last(),
        Some(&Posted(56, false, 0, false))
    );
}
#[test]
fn disconnect_releases_letters_before_modifiers() {
    let (mut server, events) = fake_server();
    server.reply(&Peer::default(), 1, request(1, key(55, true, 1 << 20)));
    server.reply(&Peer::default(), 1, request(2, key(0, true, 1 << 20)));
    server.disconnected(1);
    let events = events.lock().unwrap();
    assert_eq!(
        &events[2..],
        &[
            Posted(0, false, 1 << 20, false),
            Posted(55, false, 0, false)
        ]
    );
    assert!(server.keyboard.held.is_empty());
}
#[test]
fn incompatible_protocol_does_not_inject() {
    let (mut server, events) = fake_server();
    let mut req = request(1, key(0, true, 0));
    req.version += 1;
    assert!(server.reply(&Peer::default(), 1, req).error.is_some());
    assert!(events.lock().unwrap().is_empty());
}

#[test]
fn permission_request_does_not_claim_or_reset_the_keyboard() {
    let (mut server, events) = fake_server();
    let peer = Peer {
        uid: 501,
        session: 1001,
        ..Peer::default()
    };
    assert!(server.reply(&peer, 1, request(1, key(0, true, 0))).posted);
    server.keyboard.backend.fail = true;
    let server = Arc::new(Mutex::new(server));
    let (a, b) = UnixStream::pair().unwrap();
    let worker = {
        let server = Arc::clone(&server);
        std::thread::spawn(move || handle_stream(b, peer, 2, server))
    };
    let mut client = Client::new();
    client.stream = Some(BufReader::new(a));

    let status = client.exchange(Command::Status).unwrap();
    assert!(status.supports_permission_request);
    assert!(!status.status.post_event_access);
    assert_eq!(
        server.lock().unwrap().keyboard.backend.permission_requests,
        0
    );

    let reply = client.exchange(Command::RequestPostEventAccess).unwrap();
    assert!(reply.error.is_none());
    assert!(!reply.posted);
    assert!(!reply.status.post_event_access);
    assert_eq!(
        server.lock().unwrap().keyboard.backend.permission_requests,
        1
    );

    server.lock().unwrap().keyboard.backend.fail = false;
    let reply = client.exchange(Command::RequestPostEventAccess).unwrap();
    assert!(reply.status.post_event_access);
    assert!(reply.error.is_none());
    drop(client);
    worker.join().unwrap();
    let server = server.lock().unwrap();
    assert_eq!(server.keyboard.backend.permission_requests, 1);
    assert_eq!(server.owner, Some(1));
    assert_eq!(*events.lock().unwrap(), vec![Posted(0, true, 0, false)]);
}

#[test]
fn permission_requests_require_the_unlocked_helper_session() {
    let (mut server, _) = fake_server();
    server.keyboard.backend.fail = true;
    for (uid, session, locked) in [(502, 1001, false), (501, 1002, false), (501, 1001, true)] {
        server.keyboard.backend.locked = locked;
        let peer = Peer {
            pid: 101,
            uid,
            session,
        };
        let reply = server.reply(&peer, 1, request(1, Command::RequestPostEventAccess));
        assert!(reply.error.is_some());
        assert!(!reply.posted);
    }
    assert_eq!(server.keyboard.backend.permission_requests, 0);
}

#[test]
fn legacy_helper_reply_reports_no_permission_request_support() {
    let (mut server, _) = fake_server();
    let mut reply =
        serde_json::to_value(server.reply(&Peer::default(), 1, request(1, Command::Status)))
            .unwrap();
    reply
        .as_object_mut()
        .unwrap()
        .remove("supports_permission_request");
    let reply: Reply = serde_json::from_value(reply).unwrap();
    assert!(!reply.supports_permission_request);
    assert!(reply.status.post_event_access);
}
#[test]
fn frame_limit_and_truncation_are_enforced() {
    assert!(read_frame(&mut io::Cursor::new(vec![b'x'; MAX_FRAME + 1])).is_err());
    assert!(read_frame(&mut io::Cursor::new(b"{}".to_vec())).is_err());
    let mut reader = io::Cursor::new(b"{}\n{}\n".to_vec());
    assert_eq!(read_frame(&mut reader).unwrap().unwrap(), b"{}\n");
    assert_eq!(read_frame(&mut reader).unwrap().unwrap(), b"{}\n");
    assert!(read_frame(&mut reader).unwrap().is_none());
    assert!(serde_json::from_str::<Request>(
        r#"{"version":1,"id":1,"type":"key","code":65536,"down":true,"flags":0}"#
    )
    .is_err());
}
#[test]
fn persistent_socket_roundtrip_acknowledges_in_order_and_cleans_up() {
    let (server, events) = fake_server();
    let server = Arc::new(Mutex::new(server));
    let (a, b) = UnixStream::pair().unwrap();
    let worker = std::thread::spawn(move || handle_stream(b, Peer::default(), 1, server));
    let mut client = Client::new();
    client.stream = Some(BufReader::new(a));
    let status = client.exchange(Command::Status).unwrap();
    assert_eq!(status.id, 1);
    assert!(!status.posted);
    for code in [56, 0, 0, 56] {
        assert!(client.exchange(key(code, true, 1 << 17)).unwrap().posted);
    }
    drop(client);
    worker.join().unwrap();
    assert!(events
        .lock()
        .unwrap()
        .iter()
        .any(|e| *e == Posted(56, false, 0, false)));
}
#[test]
fn lost_ack_never_replays_an_uncertain_event() {
    let (a, b) = UnixStream::pair().unwrap();
    let worker = std::thread::spawn(move || {
        let mut reader = BufReader::new(b);
        assert!(read_frame(&mut reader).unwrap().is_some());
        // Simulate posting the event and dying before the ACK.
    });
    let mut client = Client::new();
    client.stream = Some(BufReader::new(a));
    assert!(matches!(
        client.send_key(Status::default(), 0, true, 0),
        Forward::Uncertain(_)
    ));
    assert!(client.stream.is_none());
    worker.join().unwrap();
}
struct Temp(PathBuf);
impl Temp {
    fn new() -> Self {
        // macOS sockaddr_un is only 104 bytes; TMPDIR can itself be 70+ bytes.
        let dir = PathBuf::from("/tmp").join(format!("sd-input-test-{}", uuid::Uuid::new_v4()));
        fs::create_dir(&dir).unwrap();
        Self(dir)
    }
}
impl Drop for Temp {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}
#[test]
fn session_paths_and_duplicate_listeners_do_not_collide() {
    assert_ne!(session_dir(501, 1), session_dir(501, 2));
    let tmp = Temp::new();
    let uid = unsafe { libc::geteuid() };
    let (listener, guard) = bind_listener(&tmp.0.join("session"), uid).unwrap();
    let inode = fs::metadata(&guard.path).unwrap().ino();
    assert!(bind_listener(&tmp.0.join("session"), uid).is_err());
    assert_eq!(fs::metadata(&guard.path).unwrap().ino(), inode);
    let _client = UnixStream::connect(&guard.path).unwrap();
    let _accepted = listener.accept().unwrap();
}
#[test]
fn symlink_directories_and_non_socket_files_are_rejected() {
    let tmp = Temp::new();
    let uid = unsafe { libc::geteuid() };
    let dir = tmp.0.join("link");
    std::os::unix::fs::symlink(&tmp.0, &dir).unwrap();
    assert!(bind_listener(&dir, uid).is_err());
    let dir = tmp.0.join("session");
    fs::create_dir(&dir).unwrap();
    fs::write(dir.join("keyboard.sock"), "keep").unwrap();
    assert!(bind_listener(&dir, uid).is_err());
    assert_eq!(
        fs::read_to_string(dir.join("keyboard.sock")).unwrap(),
        "keep"
    );
}
#[test]
fn native_event_construction_clears_flags_without_posting_input() {
    assert!(unsafe { MacInputEventSelfTest() });
}

#[test]
fn fn_state_survives_on_subsequent_keys_until_released() {
    let (mut server, events) = fake_server();
    for (i, command) in [
        key(63, true, 1 << 23),
        key(0, true, 0),
        key(0, false, 0),
        key(63, false, 0),
        key(1, true, 0),
    ]
    .into_iter()
    .enumerate()
    {
        assert!(
            server
                .reply(&Peer::default(), 1, request(i as u64, command))
                .posted
        );
    }
    let events = events.lock().unwrap();
    assert_eq!(events[1].2, 1 << 23);
    assert_eq!(events[2].2, 1 << 23);
    assert_eq!(events[4].2, 0);
}
#[test]
fn deferred_releases_finish_before_another_client_posts() {
    let (mut server, events) = fake_server();
    server.reply(&Peer::default(), 1, request(1, key(55, true, 1 << 20)));
    server.keyboard.backend.fail = true;
    server.disconnected(1);
    assert!(server.keyboard.held.contains(&55));
    assert!(server
        .reply(&Peer::default(), 2, request(2, key(0, true, 0)))
        .error
        .is_some());
    server.keyboard.backend.fail = false;
    assert!(
        server
            .reply(&Peer::default(), 2, request(3, key(0, true, 0)))
            .posted
    );
    let events = events.lock().unwrap();
    assert_eq!(events[1], Posted(55, false, 0, false));
    assert_eq!(events[2], Posted(0, true, 0, false));
}

fn fake_router() -> (Router<Fake>, Arc<Mutex<Vec<Posted>>>) {
    let events = Arc::new(Mutex::new(Vec::new()));
    (
        Router {
            client: Client::new(),
            local: Keyboard::new(Fake {
                events: events.clone(),
                fail: false,
                locked: false,
                permission_requests: 0,
            }),
            active: false,
            warned_at: Instant::now(),
        },
        events,
    )
}

#[test]
fn unlocked_raw_input_uses_local_backend_synchronously() {
    let (mut router, events) = fake_router();
    let local = router.local.backend.status();
    router.key(local, 0, true, 0);
    router.key(local, 0, false, 0);
    assert_eq!(
        *events.lock().unwrap(),
        vec![Posted(0, true, 0, false), Posted(0, false, 0, false)]
    );
    assert!(!router.active);
    assert!(router.client.stream.is_none());
    assert!(router.local.held.is_empty());
}

#[test]
fn locked_helper_route_survives_unlock_and_releases_held_modifiers() {
    let (mut router, local_events) = fake_router();
    let (server, helper_events) = fake_server();
    let (a, b) = UnixStream::pair().unwrap();
    let worker = std::thread::spawn(move || {
        handle_stream(b, Peer::default(), 1, Arc::new(Mutex::new(server)))
    });
    router.client.stream = Some(BufReader::new(a));
    let mut local = router.local.backend.status();
    local.locked = true;
    router.key(local, 55, true, 1 << 20);
    local.locked = false;
    router.key(local, 0, true, 1 << 20);
    router.key(local, 0, false, 1 << 20);
    assert!(router.active);
    router.client.reset();
    drop(router);
    worker.join().unwrap();
    assert!(local_events.lock().unwrap().is_empty());
    assert_eq!(
        *helper_events.lock().unwrap(),
        vec![
            Posted(55, true, 1 << 20, false),
            Posted(0, true, 1 << 20, false),
            Posted(0, false, 1 << 20, false),
            Posted(55, false, 0, false),
        ]
    );
}

#[test]
fn unavailable_helper_uses_raw_local_fallback_with_held_key_cleanup() {
    let (mut router, events) = fake_router();
    router.client.retry_at = Instant::now() + Duration::from_secs(60);
    let mut local = router.local.backend.status();
    local.locked = true;
    router.key(local, 56, true, 1 << 17);
    router.key(local, 0, true, 1 << 17);
    router.local.reset().unwrap();
    assert!(router.active);
    assert!(router.local.held.is_empty());
    assert_eq!(
        *events.lock().unwrap(),
        vec![
            Posted(56, true, 1 << 17, false),
            Posted(0, true, 1 << 17, false),
            Posted(0, false, 1 << 17, false),
            Posted(56, false, 0, false),
        ]
    );
}

#[test]
fn router_does_not_fall_back_after_losing_a_key_ack() {
    let (mut router, events) = fake_router();
    let (a, b) = UnixStream::pair().unwrap();
    let worker = std::thread::spawn(move || {
        assert!(read_frame(&mut BufReader::new(b)).unwrap().is_some());
    });
    router.client.stream = Some(BufReader::new(a));
    let mut local = router.local.backend.status();
    local.locked = true;
    router.key(local, 0, true, 0);
    worker.join().unwrap();
    assert!(events.lock().unwrap().is_empty());
    assert!(router.client.stream.is_none());
}
