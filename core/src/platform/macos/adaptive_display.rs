use crate::platform::ResultType;
use core_foundation::{
    array::CFArray, base::TCFType, boolean::CFBoolean, dictionary::CFDictionary, string::CFString,
};
use core_graphics::display::{
    kCGDisplayShowDuplicateLowResolutionModes, CGDisplay, CGDisplayCopyAllDisplayModes,
    CGDisplayMode, CGDisplayModeRef,
};
use foreign_types::ForeignTypeRef;
use hbb_common::{bail, log};
use scrap::quartz::{
    ffi::{CGDisplayIsActive, CGDisplayIsOnline},
    Capturer, Display, PixelFormat,
};
use std::{
    ffi::c_void,
    process::Child,
    sync::{mpsc, Mutex},
    thread,
    time::{Duration, Instant},
};

#[repr(C)]
#[derive(Default, Debug)]
struct MacDisplayOpTimings {
    total_ms: u64,
    lock_ms: u64,
    wake_ms: u64,
    enumerate_ms: u64,
    write_ms: u64,
    config_complete_ms: u64,
    display_count: u32,
    asleep_before: u32,
    asleep_after: u32,
    cg_error: i32,
    fail_stage: i32,
}

extern "C" {
    fn MacCreateAdaptiveVirtualDisplay(
        width: u32,
        height: u32,
        widths: *const u32,
        heights: *const u32,
        count: u32,
    ) -> *mut c_void;
    fn MacAdaptiveVirtualDisplayID(handle: *mut c_void) -> u32;
    fn MacResizeAdaptiveVirtualDisplay(handle: *mut c_void, width: u32, height: u32) -> bool;
    fn MacReleaseAdaptiveVirtualDisplay(handle: *mut c_void);
    fn MacIsAdaptiveVirtualDisplay(id: u32) -> bool;
    fn MacDisablePhysicalDisplaysWithTimings(
        keep_display: u32,
        timings: *mut MacDisplayOpTimings,
    ) -> bool;
    fn MacRestorePhysicalDisplays(owner_pid: u32, restore_layout: bool) -> i32;
    fn MacRestorePhysicalDisplaysWithTimings(
        owner_pid: u32,
        restore_layout: bool,
        timings: *mut MacDisplayOpTimings,
    ) -> i32;
    fn MacHasActivePhysicalDisplay() -> bool;
    fn MacSecondsSinceLastUserInput() -> f64;
}

struct Active {
    handle: *mut c_void,
    id: u32,
}

// The opaque object is created, accessed and dropped under the display state mutex.
unsafe impl Send for Active {}

impl Drop for Active {
    fn drop(&mut self) {
        unsafe { MacReleaseAdaptiveVirtualDisplay(self.handle) }
    }
}

struct DisplayState {
    owner: Option<i32>,
    active: Option<Active>,
    cleanup_at: Option<Instant>,
    disconnected_while_locked: Option<Instant>,
    guard: Option<Child>,
}

static STATE: Mutex<DisplayState> = Mutex::new(DisplayState {
    owner: None,
    active: None,
    cleanup_at: None,
    disconnected_while_locked: None,
    guard: None,
});

const RECONNECT_GRACE: Duration = Duration::from_secs(90);
const RECOVERY_RETRY: Duration = Duration::from_secs(5);
const DISPLAY_READY_TIMEOUT: Duration = Duration::from_secs(6);
const FIRST_FRAME_TIMEOUT: Duration = Duration::from_secs(3);
const RETIRE_TIMEOUT: Duration = Duration::from_secs(2);
const LOCK_SCREEN_SIZE: (u32, u32) = (1024, 640);
const MAX_SIDE: u32 = 8192;
const MAX_PIXELS: u64 = 33_554_432;
const RESTORE_COMPLETE: i32 = 2;

#[derive(Clone, Copy, Debug)]
pub struct AppliedViewport {
    pub id: u32,
    pub deferred: bool,
}

/// Fit the viewport to the supported pixel budget while preserving its aspect ratio.
pub fn viewport_size(width: i32, height: i32) -> ResultType<(u32, u32)> {
    if width <= 0 || height <= 0 {
        bail!("The viewport dimensions must be positive");
    }
    let width = f64::from(width);
    let height = f64::from(height);
    let min_scale = (640.0 / width).max(480.0 / height);
    let max_scale = (f64::from(MAX_SIDE) / width.max(height))
        .min((MAX_PIXELS as f64 / (width * height)).sqrt());
    if min_scale > max_scale {
        bail!("The viewport aspect ratio is outside the supported display sizes");
    }
    let scale = 1.0f64.clamp(min_scale, max_scale);
    let width = ((width * scale).floor() as u32).max(640);
    let height = ((height * scale).floor() as u32).max(480);
    if u64::from(width) * u64::from(height) > MAX_PIXELS {
        bail!("The viewport exceeds the display pixel budget");
    }
    Ok((width, height))
}

pub fn screen_locked() -> bool {
    use std::os::unix::fs::MetadataExt;
    crate::login_helper::status().locked
        || std::fs::metadata("/dev/console").is_ok_and(|metadata| metadata.uid() == 0)
}

/// Called only by an authenticated remote desktop connection with input permission.
/// Reserving before entering a blocking task lets disconnect invalidate queued work.
pub fn reserve(conn_id: i32) -> ResultType<()> {
    let mut state = STATE.lock().unwrap();
    if state.owner.is_some_and(|owner| owner != conn_id) {
        bail!("Another remote desktop session owns the virtual display");
    }
    state.owner = Some(conn_id);
    state.cleanup_at = None;
    state.disconnected_while_locked = None;
    Ok(())
}

pub fn is_owner(conn_id: i32) -> bool {
    STATE.lock().unwrap().owner == Some(conn_id)
}

fn find_active_display(id: u32) -> Option<Display> {
    Display::online()
        .ok()?
        .into_iter()
        .find(|d| d.id() == id && d.is_active())
}

fn display_mode_snapshot(id: u32) -> String {
    fn describe(mode: &CGDisplayMode) -> String {
        format!(
            "{}:{}x{}/{}x{}px@{}Hz flags=0x{:x}",
            mode.mode_id(),
            mode.width(),
            mode.height(),
            mode.pixel_width(),
            mode.pixel_height(),
            mode.refresh_rate(),
            mode.io_flags()
        )
    }

    let cg = CGDisplay::new(id);
    let bounds = cg.bounds();
    let (online, active) = unsafe { (CGDisplayIsOnline(id) != 0, CGDisplayIsActive(id) != 0) };
    let asleep = cg.is_asleep();
    let pixels_w = cg.pixels_wide();
    let pixels_h = cg.pixels_high();
    let current = cg.display_mode().as_ref().map(describe);
    let available = unsafe {
        let show_duplicates =
            CFString::wrap_under_get_rule(kCGDisplayShowDuplicateLowResolutionModes);
        let options =
            CFDictionary::from_CFType_pairs(&[(show_duplicates, CFBoolean::true_value())]);
        let array = CGDisplayCopyAllDisplayModes(id, options.as_concrete_TypeRef());
        (!array.is_null()).then(|| {
            let modes = CFArray::<*const c_void>::wrap_under_create_rule(array);
            modes
                .iter()
                .map(|entry| {
                    let mode = CGDisplayModeRef::from_ptr((*entry).cast_mut().cast());
                    describe(&mode.to_owned())
                })
                .collect::<Vec<_>>()
        })
    };
    format!(
        "online={online} active={active} asleep={asleep} bounds=({:.0},{:.0},{:.0}x{:.0}) pixels={pixels_w}x{pixels_h} current_mode={current:?} available_modes={available:?}",
        bounds.origin.x, bounds.origin.y, bounds.size.width, bounds.size.height
    )
}

fn retire_display(display: Active) {
    let id = display.id;
    drop(display);
    // Give WindowServer a chance to retire the old slot before publishing the
    // new layout. The capturer still verifies identity if removal is deferred.
    let deadline = Instant::now() + RETIRE_TIMEOUT;
    while find_active_display(id).is_some() && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(30));
    }
}

fn wait_for_capture(
    id: u32,
    size: Option<(u32, u32)>,
    require_frame: bool,
    phase: &str,
) -> ResultType<()> {
    let started = Instant::now();
    let deadline = started + DISPLAY_READY_TIMEOUT;
    let mut stream_started = false;
    let mut attempts: u32 = 0;
    let mut display_ready_ms: Option<u128> = None;
    let mut last_capturer_start_ms: Option<u128> = None;
    let mut last_frame_wait_ms: Option<u128> = None;
    let mut grace_retry_used = false;
    loop {
        attempts += 1;
        let mut transient_stop = false;
        let issue = if let Some(display) = find_active_display(id) {
            let width = display.width();
            let height = display.height();
            if width > 0
                && height > 0
                && size.map_or(true, |size| size == (width as u32, height as u32))
            {
                if display_ready_ms.is_none() {
                    display_ready_ms = Some(started.elapsed().as_millis());
                }
                let (send, receive) = mpsc::sync_channel(1);
                let start_call = Instant::now();
                match Capturer::new(
                    display,
                    width,
                    height,
                    PixelFormat::Argb8888,
                    Default::default(),
                    move |_| {
                        let _ = send.try_send(());
                    },
                ) {
                    Ok(stream) => {
                        let start_ms = start_call.elapsed().as_millis();
                        last_capturer_start_ms = Some(start_ms);
                        if !stream_started {
                            log::info!(
                                "Display {id} capture started phase={phase:?} mode={width}x{height} first_frame_required={require_frame} attempt={attempts} display_ready_ms={display_ready_ms:?} capturer_start_ms={start_ms} elapsed_ms={}",
                                started.elapsed().as_millis()
                            );
                            stream_started = true;
                        }
                        // Starting the stream can block during display reconfiguration.
                        // Always allow a full first-frame budget after startup returns.
                        let frame_wait = Instant::now();
                        let ready =
                            !require_frame || receive.recv_timeout(FIRST_FRAME_TIMEOUT).is_ok();
                        let frame_ms = frame_wait.elapsed().as_millis();
                        last_frame_wait_ms = Some(frame_ms);
                        if stream.is_stopped() {
                            transient_stop = true;
                            format!("capture stream stopped at {width}×{height} (attempt {attempts})")
                        } else if ready {
                            log::info!(
                                "Display {id} capture ready phase={phase:?} first_frame_checked={require_frame} attempt={attempts} display_ready_ms={display_ready_ms:?} capturer_start_ms={start_ms} first_frame_ms={frame_ms} elapsed_ms={}",
                                started.elapsed().as_millis()
                            );
                            return Ok(());
                        } else {
                            format!(
                                "capture stream at {width}×{height} produced no live frame within {}ms (attempt {attempts})",
                                FIRST_FRAME_TIMEOUT.as_millis()
                            )
                        }
                    }
                    Err(err) => {
                        last_capturer_start_ms = Some(start_call.elapsed().as_millis());
                        format!("could not start Quartz capture at {width}×{height}: {err:?}")
                    }
                }
            } else {
                format!("WindowServer reported {width}×{height} for requested mode {size:?}")
            }
        } else {
            "the display is absent from the active display list".into()
        };
        if Instant::now() >= deadline {
            // If CGDisplayStreamStart blocked past the deadline and transiently stopped
            // while WindowServer settled, allow one clean retry before failing.
            if transient_stop && !grace_retry_used {
                grace_retry_used = true;
                log::info!(
                    "Display {id} capture stopped transiently during reconfiguration phase={phase:?} attempt={attempts} elapsed_ms={}; retrying once",
                    started.elapsed().as_millis()
                );
                thread::sleep(Duration::from_millis(120));
                continue;
            }
            let online_displays = Display::online().map(|displays| {
                displays
                    .into_iter()
                    .map(|display| {
                        (
                            display.id(),
                            display.is_active(),
                            display.is_primary(),
                            display.width(),
                            display.height(),
                        )
                    })
                    .collect::<Vec<_>>()
            });
            log::warn!(
                "Display {id} capture timed out phase={phase:?} requested_mode={size:?} first_frame_required={require_frame} stream_started={stream_started} attempts={attempts} display_ready_ms={display_ready_ms:?} capturer_start_ms={last_capturer_start_ms:?} first_frame_ms={last_frame_wait_ms:?} elapsed_ms={} snapshot=[{}] online_displays(id,active,primary,w,h)={online_displays:?} reason={issue}",
                started.elapsed().as_millis(),
                display_mode_snapshot(id)
            );
            bail!("Display {id} did not become ready: {issue}");
        }
        thread::sleep(Duration::from_millis(50));
    }
}

fn create_ready_display(size: (u32, u32), require_frame: bool) -> ResultType<Active> {
    let (width, height) = size;
    let create_started = Instant::now();
    let handle = unsafe { MacCreateAdaptiveVirtualDisplay(width, height, &width, &height, 1) };
    if handle.is_null() {
        bail!("Failed to create the virtual display");
    }
    let display = Active {
        handle,
        id: unsafe { MacAdaptiveVirtualDisplayID(handle) },
    };
    if display.id == 0 {
        bail!("The virtual display has no display ID");
    }
    log::info!(
        "Created virtual display {} mode={width}x{height} create_ms={} snapshot=[{}]",
        display.id,
        create_started.elapsed().as_millis(),
        display_mode_snapshot(display.id)
    );
    wait_for_capture(display.id, Some(size), require_frame, "initial capture")?;
    Ok(display)
}

impl DisplayState {
    fn start_guard(&mut self) -> ResultType<()> {
        if let Some(guard) = self.guard.as_mut() {
            if guard.try_wait()?.is_none() {
                return Ok(());
            }
        }
        self.guard = Some(
            std::process::Command::new(std::env::current_exe()?)
                .arg("--display-guard")
                .arg(std::process::id().to_string())
                .spawn()?,
        );
        Ok(())
    }

    fn finish_restore(&mut self) -> bool {
        if let Some(display) = self.active.take() {
            retire_display(display);
        }
        let complete = unsafe { MacRestorePhysicalDisplays(0, true) } == RESTORE_COMPLETE;
        self.cleanup_at = (!complete).then(|| Instant::now() + RECOVERY_RETRY);
        complete
    }

    fn restore(&mut self) -> ResultType<()> {
        self.disconnected_while_locked = None;
        if self.active.is_some() && unsafe { MacRestorePhysicalDisplays(0, false) } == 0 {
            self.cleanup_at = Some(Instant::now() + RECOVERY_RETRY);
            bail!("No physical display was restored; keeping the virtual display active");
        }
        if !self.finish_restore() {
            bail!("Physical display layout recovery is still pending");
        }
        Ok(())
    }
}

fn lock_screen_virtual_display_usable(locked: bool, isolated: bool, is_primary: bool) -> bool {
    !locked || isolated || is_primary
}

pub fn apply_viewport(
    conn_id: i32,
    wanted: (u32, u32),
    preserve_physical_displays: bool,
) -> ResultType<AppliedViewport> {
    let mut state = STATE.lock().unwrap();
    if state.owner != Some(conn_id) {
        bail!("The display request no longer belongs to an active session");
    }
    let locked = screen_locked();
    if let Some(display) = state
        .active
        .as_ref()
        .and_then(|active| find_active_display(active.id))
    {
        let matches = (display.width() as u32, display.height() as u32) == wanted;
        if locked {
            if !lock_screen_virtual_display_usable(
                true,
                !unsafe { MacHasActivePhysicalDisplay() },
                display.is_primary(),
            ) {
                bail!("The virtual display is not primary on the locked Mac; use the physical display to unlock");
            }
            return Ok(AppliedViewport {
                id: display.id(),
                deferred: !matches,
            });
        }
        if matches {
            return Ok(AppliedViewport {
                id: display.id(),
                deferred: false,
            });
        }
        // Replacing the entire display for every drag can strand a new display
        // in the previous login/desktop configuration. Keep the active display's
        // identity, desktop and capture subscription, and only change its mode.
        let active = state.active.as_ref().unwrap();
        let previous_size = (display.width() as u32, display.height() as u32);
        let id = active.id;
        log::info!(
            "Adaptive resize before apply connection={conn_id} display={id} requested={wanted:?} {}",
            display_mode_snapshot(id)
        );
        let started = Instant::now();
        let applied = unsafe { MacResizeAdaptiveVirtualDisplay(active.handle, wanted.0, wanted.1) };
        log::info!(
            "Adaptive resize after apply connection={conn_id} display={id} requested={wanted:?} applied={applied} elapsed_ms={} {}",
            started.elapsed().as_millis(),
            display_mode_snapshot(id)
        );
        if !applied {
            bail!("The host could not apply the requested screen size");
        }
        if let Err(err) = wait_for_capture(id, Some(wanted), true, "resized capture") {
            log::warn!(
                "Adaptive resize before rollback connection={conn_id} display={id} requested={wanted:?} {}",
                display_mode_snapshot(id)
            );
            let restored = unsafe {
                MacResizeAdaptiveVirtualDisplay(active.handle, previous_size.0, previous_size.1)
            };
            log::warn!(
                "Adaptive resize failed display={id} requested={wanted:?} previous={previous_size:?} restored={restored}: {err:#} {}",
                display_mode_snapshot(id)
            );
            return Err(err);
        }
        log::info!("Resized virtual display {id} mode={}x{}", wanted.0, wanted.1);
        return Ok(AppliedViewport { id, deferred: false });
    }
    let size = if locked { LOCK_SCREEN_SIZE } else { wanted };
    let isolate = !preserve_physical_displays
        && state.active.is_none()
        && std::env::var("SWIFTDESK_SINGLE_DISPLAY").as_deref() != Ok("0");
    if locked && !isolate && unsafe { MacHasActivePhysicalDisplay() } {
        bail!("Cannot switch to a secondary virtual display while the Mac is locked");
    }
    log::info!(
        "Preparing virtual display connection={conn_id} requested={wanted:?} mode={size:?} locked={locked} isolate={isolate} previous={:?}",
        state.active.as_ref().map(|display| display.id)
    );
    // LoginWindow can leave a secondary virtual display idle until it becomes
    // the primary display. Start its stream first, then require an actual frame
    // after the topology change while the saved physical layout can be recovered.
    let candidate = create_ready_display(size, !(locked && isolate))?;
    if !locked && screen_locked() {
        if let Some(active) = &state.active {
            if let Some(display) = find_active_display(active.id) {
                if lock_screen_virtual_display_usable(
                    true,
                    !unsafe { MacHasActivePhysicalDisplay() },
                    display.is_primary(),
                ) {
                    return Ok(AppliedViewport {
                        id: active.id,
                        deferred: true,
                    });
                }
            }
        }
        if !isolate && unsafe { MacHasActivePhysicalDisplay() } {
            retire_display(candidate);
            bail!("Cannot switch to a secondary virtual display while the Mac is locked");
        }
    }

    if isolate {
        let mut disable_timings = MacDisplayOpTimings::default();
        let mut isolated = false;
        if let Err(err) = state.start_guard() {
            log::warn!("Leaving physical displays active: {err:#}");
        } else if !unsafe {
            MacDisablePhysicalDisplaysWithTimings(candidate.id, &mut disable_timings)
        } {
            let mut restore_timings = MacDisplayOpTimings::default();
            let restore_rc = unsafe {
                MacRestorePhysicalDisplaysWithTimings(0, true, &mut restore_timings)
            };
            log::warn!(
                "Failed to disable physical displays for virtual display {} timings={disable_timings:?} rollback_rc={restore_rc} rollback_timings={restore_timings:?}",
                candidate.id
            );
        } else {
            let physical_active = unsafe { MacHasActivePhysicalDisplay() };
            isolated = !physical_active;
            log::info!(
                "Configured physical displays for virtual display {} physical_active={physical_active} timings={disable_timings:?}",
                candidate.id
            );
        }
        let is_primary = find_active_display(candidate.id).is_some_and(|display| display.is_primary());
        if !lock_screen_virtual_display_usable(locked || screen_locked(), isolated, is_primary) {
            log::warn!(
                "Refusing non-primary virtual display {} while the Mac is locked; falling back to physical display",
                candidate.id
            );
            retire_display(candidate);
            bail!("Could not isolate the virtual display for the lock screen");
        }
        if let Err(err) = wait_for_capture(candidate.id, None, true, "capture after isolation") {
            let mut restore_timings = MacDisplayOpTimings::default();
            if unsafe { MacRestorePhysicalDisplaysWithTimings(0, false, &mut restore_timings) }
                == 0
            {
                log::warn!(
                    "Isolation capture failed and physical restore is still pending timings={restore_timings:?}"
                );
                // The live handle is needed until the recovery monitor can restore a display.
                state.active = Some(candidate);
            } else {
                log::info!(
                    "Isolation capture failed; restored physical display timings={restore_timings:?}"
                );
                retire_display(candidate);
                let _ = state.finish_restore();
            }
            return Err(err);
        }
    }

    let id = candidate.id;
    let previous = state.active.replace(candidate);
    if let Some(previous) = previous {
        retire_display(previous);
    }
    Ok(AppliedViewport {
        id,
        deferred: locked && size != wanted,
    })
}

pub fn use_physical_display(conn_id: i32, requested: Option<u32>) -> ResultType<u32> {
    let mut state = STATE.lock().unwrap();
    let owns_display = state.owner == Some(conn_id);
    if screen_locked()
        && owns_display
        && state.active.is_some()
        && !unsafe { MacHasActivePhysicalDisplay() }
    {
        bail!("The adaptive display is in use by the locked Mac");
    }
    if owns_display {
        let mut restore_timings = MacDisplayOpTimings::default();
        let restore_rc =
            unsafe { MacRestorePhysicalDisplaysWithTimings(0, false, &mut restore_timings) };
        log::info!(
            "Physical display switch restore connection={conn_id} requested={requested:?} rc={restore_rc} timings={restore_timings:?}"
        );
        if restore_rc == 0 {
            bail!("No physical display was restored; keeping the virtual display active");
        }
    }
    let mut displays: Vec<_> = Display::online()
        .map_err(|err| hbb_common::anyhow::anyhow!("Failed to enumerate displays: {err:?}"))?
        .into_iter()
        .filter(|d| d.is_active() && !unsafe { MacIsAdaptiveVirtualDisplay(d.id()) })
        .collect();
    displays.sort_by_key(|d| !d.is_primary());
    let target = displays
        .into_iter()
        .find(|d| requested.map_or(true, |id| d.id() == id));
    let Some(target) = target else {
        bail!("The requested physical display is unavailable");
    };
    if owns_display {
        wait_for_capture(target.id(), None, true, "physical display switch")?;
        state.owner = None;
        if !state.finish_restore() {
            log::warn!(
                "Continuing on display {}; the remaining layout will be restored when available",
                target.id()
            );
        }
    }
    Ok(target.id())
}

pub fn release(conn_id: i32) {
    let mut state = STATE.lock().unwrap();
    if state.owner != Some(conn_id) {
        return;
    }
    state.owner = None;
    let now = Instant::now();
    let locked = state.active.is_some() && screen_locked();
    state.disconnected_while_locked = locked.then_some(now);
    state.cleanup_at = Some(
        now + if locked {
            RECONNECT_GRACE
        } else {
            Duration::ZERO
        },
    );
}

pub fn abandon(conn_id: i32) {
    let mut state = STATE.lock().unwrap();
    if state.owner == Some(conn_id) {
        state.owner = None;
        state.disconnected_while_locked = None;
        state.cleanup_at = Some(Instant::now());
    }
}

fn cleanup_due(owner: Option<i32>, deadline: Option<Instant>, now: Instant) -> bool {
    owner.is_none() && deadline.is_some_and(|deadline| now >= deadline)
}

pub fn start_lock_monitor() {
    thread::spawn(|| loop {
        {
            let mut state = STATE.lock().unwrap();
            let now = Instant::now();
            // Only hardware input newer than the disconnect can reclaim a
            // locked Mac early. Check ownership and restore under the same lock.
            let local_reclaim = state.owner.is_none()
                && state.disconnected_while_locked.is_some_and(|since| {
                    let idle = unsafe { MacSecondsSinceLastUserInput() };
                    idle > 0.0 && idle < now.duration_since(since).as_secs_f64()
                });
            if local_reclaim || cleanup_due(state.owner, state.cleanup_at, now) {
                if let Err(err) = state.restore() {
                    log::warn!("Display recovery will retry: {err:#}");
                }
            }
        }
        thread::sleep(Duration::from_millis(500));
    });
}

pub fn force_hide() -> ResultType<()> {
    let mut state = STATE.lock().unwrap();
    state.owner = None;
    state.restore()
}

pub fn restore_at_startup() {
    if let Err(err) = force_hide() {
        log::warn!("Physical display recovery will retry: {err:#}");
    }
}

pub fn restore_after_crash(parent: u32) {
    for _ in 0..3 {
        if unsafe { MacRestorePhysicalDisplays(parent, true) } == RESTORE_COMPLETE {
            return;
        }
        thread::sleep(RECOVERY_RETRY);
    }
    eprintln!("SwiftDesk display recovery is still pending");
}

pub fn status() -> (Option<u32>, bool) {
    let state = STATE.lock().unwrap();
    let id = state.active.as_ref().map(|active| active.id);
    (
        id,
        id.is_some() && !unsafe { MacHasActivePhysicalDisplay() },
    )
}

pub fn current_id() -> Option<u32> {
    STATE
        .lock()
        .unwrap()
        .active
        .as_ref()
        .map(|active| active.id)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalizes_viewports_within_the_display_budget() {
        assert_eq!(viewport_size(1024, 640).unwrap(), (1024, 640));
        assert_eq!(viewport_size(1024, 384).unwrap(), (1280, 480));
        let (width, height) = viewport_size(i32::MAX, i32::MAX).unwrap();
        assert_eq!(width, height);
        assert!(u64::from(width) * u64::from(height) <= MAX_PIXELS);
        assert!(viewport_size(0, 640).is_err());
        assert!(viewport_size(i32::MAX, 1).is_err());
    }

    #[test]
    fn reconnect_ownership_prevents_expired_cleanup() {
        let now = Instant::now();
        assert!(!cleanup_due(None, Some(now + RECONNECT_GRACE), now));
        assert!(cleanup_due(None, Some(now), now));
        assert!(!cleanup_due(Some(42), Some(now), now));
    }

    #[test]
    fn lock_screen_rejects_secondary_non_isolated_virtual_display() {
        assert!(!lock_screen_virtual_display_usable(true, false, false));
        assert!(lock_screen_virtual_display_usable(true, true, false));
        assert!(lock_screen_virtual_display_usable(true, false, true));
        assert!(lock_screen_virtual_display_usable(false, false, false));
    }

    #[test]
    #[ignore = "creates a real virtual display"]
    fn creates_display_with_arbitrary_aspect_ratio() {
        assert!(
            crate::platform::macos::is_can_screen_recording(false),
            "The test runner needs Screen Recording access"
        );
        let require_frame = !screen_locked();
        if !require_frame {
            eprintln!("Console is locked; checking registration, mode and stream startup without promoting either virtual display");
        }
        let first = create_ready_display((1234, 777), require_frame)
            .expect("start the first virtual display");
        let replacement = create_ready_display((1280, 800), require_frame)
            .expect("start the replacement without releasing the first display");
        assert_ne!(first.id, replacement.id);
        assert!(find_active_display(first.id).is_some());
        retire_display(first);
        wait_for_capture(
            replacement.id,
            Some((1280, 800)),
            require_frame,
            "replacement capture",
        )
        .unwrap();
        retire_display(replacement);
    }

    #[test]
    #[ignore = "changes a real virtual display's mode and checks live frames"]
    fn resizes_one_display_in_landscape_and_portrait_without_replacing_it() {
        assert!(crate::platform::macos::is_can_screen_recording(false));
        assert!(!screen_locked(), "Run the resize check in an unlocked desktop session");
        let active = create_ready_display((1024, 640), true).unwrap();
        let id = active.id;
        for size in [(1440, 982), (1440, 795), (900, 1400), (2560, 1440), (1024, 640)] {
            assert!(unsafe { MacResizeAdaptiveVirtualDisplay(active.handle, size.0, size.1) });
            wait_for_capture(id, Some(size), true, "resize regression").unwrap();
            assert_eq!(unsafe { MacAdaptiveVirtualDisplayID(active.handle) }, id);
            eprintln!("PASS: display {id} live frame at {}x{}", size.0, size.1);
        }
        retire_display(active);
    }
}
