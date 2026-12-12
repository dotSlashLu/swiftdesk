use base::message_proto::*;
use hbb_common::{
    anyhow::{ensure, Context},
    protobuf::{Message as _, MessageField},
    sha2::{Digest, Sha256},
    tcp::FramedStream,
    tokio::{self, net::TcpListener},
    ResultType,
};

const PASSWORD: &str = "mobile-test";
const DISPLAY: &str = "test-display";
const FIT_DISPLAY: &str = "fit-display";
const WIDTH: i32 = 1200;
const HEIGHT: i32 = 750;

fn video(path: &str) -> ResultType<Message> {
    packet(&std::fs::read(path)?, DISPLAY)
}

fn packet(data: &[u8], display: &str) -> ResultType<Message> {
    ensure!(
        data.starts_with(b"DKIF") && data.len() > 44,
        "Expected a single-frame IVF file"
    );
    let length = u32::from_le_bytes(data[32..36].try_into()?) as usize;
    ensure!(data.len() == length + 44, "Expected one IVF packet");
    let mut frame = VideoFrame::new();
    frame.swiftdesk_display_name = display.into();
    frame.set_vp9s(EncodedVideoFrames {
        frames: vec![EncodedVideoFrame {
            key: true,
            data: data[44..].to_vec().into(),
            ..Default::default()
        }],
        ..Default::default()
    });
    let mut message = Message::new();
    message.set_video_frame(frame);
    Ok(message)
}

fn fitted_video(size: &Resolution) -> ResultType<Message> {
    let source = format!("color=c=0x36E6BA:s={}x{}:d=1", size.width, size.height);
    let result = std::process::Command::new("ffmpeg")
        .args([
            "-hide_banner",
            "-loglevel",
            "error",
            "-f",
            "lavfi",
            "-i",
            &source,
            "-frames:v",
            "1",
            "-c:v",
            "libvpx-vp9",
            "-pix_fmt",
            "yuv420p",
            "-f",
            "ivf",
            "pipe:1",
        ])
        .output()?;
    ensure!(
        result.status.success(),
        "Could not encode the fitted display"
    );
    packet(&result.stdout, FIT_DISPLAY)
}

fn display(name: &str, width: i32, height: i32) -> DisplayInfo {
    DisplayInfo {
        name: name.into(),
        width,
        height,
        online: true,
        ..Default::default()
    }
}

fn display_state(request_id: u64, displays: Vec<DisplayInfo>, fitted: bool) -> Message {
    let mut message = Message::new();
    let mut misc = Misc::new();
    misc.set_swiftdesk_display_state(SwiftDeskDisplayState {
        request_id,
        displays,
        virtual_display: if fitted {
            FIT_DISPLAY.into()
        } else {
            String::new()
        },
        ..Default::default()
    });
    message.set_misc(misc);
    message
}

fn switch_display(display: &DisplayInfo) -> Message {
    let mut misc = Misc::new();
    misc.set_switch_display(SwitchDisplay {
        width: display.width,
        height: display.height,
        swiftdesk_display_name: display.name.clone(),
        ..Default::default()
    });
    let mut message = Message::new();
    message.set_misc(misc);
    message
}

fn digest(salt: &str, challenge: &str) -> Vec<u8> {
    let first = Sha256::digest([PASSWORD.as_bytes(), salt.as_bytes()].concat());
    Sha256::digest([first.as_slice(), challenge.as_bytes()].concat()).to_vec()
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> ResultType<()> {
    let mut args = std::env::args().skip(1);
    let before = video(&args.next().context("Missing initial IVF frame")?)?;
    let after = video(&args.next().context("Missing updated IVF frame")?)?;
    let listener = TcpListener::bind("127.0.0.1:51118").await?;
    println!("Ready");
    let (stream, addr) = listener.accept().await?;
    let mut peer = FramedStream::from(stream, addr);
    let salt = "ui-test-salt";
    let challenge = "ui-test-challenge";
    let mut message = Message::new();
    message.set_hash(Hash {
        salt: salt.into(),
        challenge: challenge.into(),
        ..Default::default()
    });
    peer.send(&message).await?;
    let request = Message::parse_from_bytes(&peer.next().await.context("Expected login")??)?;
    let login = request.login_request();
    ensure!(
        login.password.as_ref() == digest(salt, challenge),
        "Incorrect challenge response"
    );
    ensure!(login.my_platform == "iOS", "Expected iOS client");
    let mut response = LoginResponse::new();
    let physical = display(DISPLAY, WIDTH, HEIGHT);
    response.set_peer_info(PeerInfo {
        hostname: "SwiftDesk Test Mac".into(),
        platform: "macOS".into(),
        displays: vec![physical.clone()],
        features: MessageField::some(Features {
            swiftdesk_adaptive_display: true,
            swiftdesk_preserve_physical_displays: true,
            swiftdesk_text_focus: true,
            ..Default::default()
        }),
        ..Default::default()
    });
    message.set_login_response(response);
    peer.send(&message).await?;
    peer.send(&before).await?;
    println!("Authenticated and sent VP9 frame");

    let mut clicked = false;
    let mut focus_reported = false;
    let mut typed = String::new();
    let mut deleted = false;
    let mut tabbed = false;
    let mut last_fitted_frame = None;
    let mut fit_requests = 0;
    let mut returned_to_physical = false;
    while let Some(packet) = peer.next().await {
        match Message::parse_from_bytes(&packet?)?.union {
            Some(message::Union::MouseEvent(event)) if event.mask == 10 => {
                clicked |= (104..1096).contains(&event.x) && (616..682).contains(&event.y);
            }
            Some(message::Union::Misc(misc)) if misc.has_swiftdesk_text_focus_request() => {
                let query = misc.swiftdesk_text_focus_request();
                if last_fitted_frame.is_some() && !returned_to_physical {
                    continue;
                }
                ensure!(
                    query.display == 0 && query.display_name == DISPLAY,
                    "Wrong focus display"
                );
                let mut focus = SwiftDeskTextFocus {
                    request_id: query.request_id,
                    display: 0,
                    display_name: DISPLAY.into(),
                    ..Default::default()
                };
                if clicked {
                    focus.field = MessageField::some(swift_desk_text_focus::Rect {
                        x: 104,
                        y: 616,
                        width: 992,
                        height: 66,
                        ..Default::default()
                    });
                    focus.caret = MessageField::some(swift_desk_text_focus::Rect {
                        x: 146,
                        y: 636,
                        width: 2,
                        height: 28,
                        ..Default::default()
                    });
                    focus_reported = true;
                }
                let mut misc = Misc::new();
                misc.set_swiftdesk_text_focus(focus);
                message.set_misc(misc);
                peer.send(&message).await?;
            }
            Some(message::Union::Misc(misc)) if misc.has_swiftdesk_display_request() => {
                use swift_desk_display_request::Target;
                let request = misc.swiftdesk_display_request();
                match &request.target {
                    Some(Target::ViewportWithPhysicalDisplays(size)) => {
                        fit_requests += 1;
                        if fit_requests == 1 {
                            ensure!(size.width > size.height, "Expected the landscape window");
                        } else {
                            ensure!(
                                fit_requests == 2 && size.height > size.width,
                                "Expected one resize for the portrait window"
                            );
                        }
                        let fitted = display(FIT_DISPLAY, size.width, size.height);
                        let state = display_state(
                            request.request_id,
                            vec![fitted.clone(), physical.clone()],
                            true,
                        );
                        let frame = fitted_video(size)?;
                        if let Some(stale) = last_fitted_frame.as_ref() {
                            // A resize can announce geometry before queued frames from the old mode.
                            peer.send(&state).await?;
                            peer.send(stale).await?;
                            peer.send(&switch_display(&fitted)).await?;
                        } else {
                            peer.send(&switch_display(&fitted)).await?;
                            peer.send(&state).await?;
                            // The virtual monitor can reuse the old physical monitor's index.
                            peer.send(&before).await?;
                        }
                        peer.send(&frame).await?;
                        last_fitted_frame = Some(frame);
                        println!(
                            "Fitted viewport {} × {} with physical display preserved",
                            size.width, size.height
                        );
                    }
                    Some(Target::PhysicalDisplay(name)) => {
                        ensure!(
                            name == DISPLAY && fit_requests == 2,
                            "Expected a return to the original display by name"
                        );
                        peer.send(&switch_display(&physical)).await?;
                        peer.send(&display_state(
                            request.request_id,
                            vec![physical.clone()],
                            false,
                        ))
                        .await?;
                        peer.send(&after).await?;
                        returned_to_physical = true;
                    }
                    _ => hbb_common::bail!("Unexpected display request from the simulator"),
                }
            }
            Some(message::Union::KeyEvent(event)) if event.has_seq() => typed.push_str(event.seq()),
            Some(message::Union::KeyEvent(event)) if event.down && event.chr() == 51 => {
                deleted = typed.pop().is_some();
                if typed == "123" {
                    peer.send(&after).await?;
                }
            }
            Some(message::Union::KeyEvent(event)) if event.down && event.chr() == 48 => {
                tabbed = true
            }
            _ => {}
        }
    }
    ensure!(
        clicked && focus_reported,
        "Expected a click and a focused field report"
    );
    ensure!(
        typed == "123" && deleted && tabbed,
        "Expected remote 123 after typing, Delete and Tab"
    );
    println!("Verified remote tap, focus, text, Delete, Tab and disconnect");
    ensure!(
        fit_requests == 2 && returned_to_physical,
        "Expected Fit, rotation and return to the physical screen"
    );
    println!("Verified Fit to Window, rotation and return to the physical display");
    Ok(())
}
