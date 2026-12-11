use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};

use block::{Block, ConcreteBlock};
use hbb_common::libc::c_void;
use std::sync::{Arc, Mutex};

use super::config::Config;
use super::display::Display;
use super::ffi::*;
use super::frame::Frame;

// kCGDisplayStreamUpdateDirtyRects == 2
const CG_DISPLAY_STREAM_UPDATE_DIRTY_RECTS: i32 = 2;

pub struct Capturer {
    resources: Option<StreamResources>,

    width: usize,
    height: usize,
    format: PixelFormat,
    display: Display,
    stop: Arc<Mutex<StopState>>,
}

struct StreamResources {
    stream: CGDisplayStreamRef,
    queue: DispatchQueue,
}

// CoreGraphics streams and dispatch queues can be released by the callback thread.
unsafe impl Send for StreamResources {}

impl Drop for StreamResources {
    fn drop(&mut self) {
        unsafe {
            if !self.stream.is_null() {
                CFRelease(self.stream);
            }
            dispatch_release(self.queue);
        }
    }
}

#[derive(Default)]
struct StopState {
    stopped: bool,
    resources: Option<StreamResources>,
}

impl Capturer {
    pub fn new<F: Fn(Option<Frame>) + 'static>(
        display: Display,
        width: usize,
        height: usize,
        format: PixelFormat,
        config: Config,
        handler: F,
    ) -> Result<Capturer, CGError> {
        let stop = Arc::new(Mutex::new(StopState::default()));
        let callback_stop = stop.clone();
        let delivered_first = Arc::new(AtomicBool::new(false));
        let handler: FrameAvailableHandler =
            ConcreteBlock::new(move |status, _, surface: IOSurfaceRef, update_ref: CGDisplayStreamUpdateRef| {
                use self::CGDisplayStreamFrameStatus::*;
                if status == Stopped {
                    let resources = {
                        let mut state = callback_stop.lock().unwrap();
                        state.stopped = true;
                        state.resources.take()
                    };
                    handler(None);
                    drop(resources);
                    return;
                }
                if status == FrameComplete && !surface.is_null() {
                    // Skip frames with zero dirty rects after the initial frame in O(1)
                    // without locking or reading the IOSurface on CPU.
                    if delivered_first.load(Ordering::Relaxed) && !update_ref.is_null() {
                        let mut rect_count: usize = 0;
                        let rects = unsafe {
                            CGDisplayStreamUpdateGetRects(
                                update_ref,
                                CG_DISPLAY_STREAM_UPDATE_DIRTY_RECTS,
                                &mut rect_count,
                            )
                        };
                        if !rects.is_null() && rect_count == 0 {
                            return;
                        }
                    }
                    delivered_first.store(true, Ordering::Relaxed);
                    handler(Some(unsafe { Frame::new(surface, height) }));
                }
            })
            .copy();

        let queue = unsafe {
            dispatch_queue_create(
                b"quadrupleslap.scrap\0".as_ptr() as *const i8,
                ptr::null_mut(),
            )
        };
        if queue.is_null() {
            return Err(CGError::Failure);
        }

        let stream = unsafe {
            let config = config.build();
            let stream = CGDisplayStreamCreateWithDispatchQueue(
                display.id(),
                width,
                height,
                format,
                config,
                queue,
                &*handler as *const Block<_, _> as *const c_void,
            );
            CFRelease(config);
            stream
        };

        let resources = StreamResources { stream, queue };
        if stream.is_null() {
            return Err(CGError::Failure);
        }
        match unsafe { CGDisplayStreamStart(stream) } {
            CGError::Success => Ok(Capturer {
                resources: Some(resources),
                width,
                height,
                format,
                display,
                stop,
            }),
            x => Err(x),
        }
    }

    pub fn width(&self) -> usize {
        self.width
    }
    pub fn height(&self) -> usize {
        self.height
    }
    pub fn format(&self) -> PixelFormat {
        self.format
    }
    pub fn display(&self) -> Display {
        self.display
    }

    pub fn is_stopped(&self) -> bool {
        self.stop.lock().unwrap().stopped
    }
}

impl Drop for Capturer {
    fn drop(&mut self) {
        let Some(resources) = self.resources.take() else {
            return;
        };
        if self.is_stopped() {
            return;
        }
        let _ = unsafe { CGDisplayStreamStop(resources.stream) };
        let mut state = self.stop.lock().unwrap();
        if !state.stopped {
            // CoreGraphics still owns the callback. It releases our references
            // when the terminal status arrives, even if WindowServer is asleep.
            state.resources = Some(resources);
        }
    }
}
