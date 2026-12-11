use crate::{quartz, Frame, Pixfmt};
use std::ffi::c_void;
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;
use std::io;

struct FrameSlot {
    frame: Option<quartz::Frame>,
    stopped: bool,
}

pub struct Capturer {
    inner: quartz::Capturer,
    slot: Arc<(Mutex<FrameSlot>, Condvar)>,
}

impl Capturer {
    pub fn new(display: Display) -> io::Result<Capturer> {
        let slot = Arc::new((
            Mutex::new(FrameSlot {
                frame: None,
                stopped: false,
            }),
            Condvar::new(),
        ));

        let slot_cb = slot.clone();
        let inner = quartz::Capturer::new(
            display.0,
            display.width(),
            display.height(),
            quartz::PixelFormat::Argb8888,
            Default::default(),
            move |maybe_frame| {
                let (lock, cvar) = &*slot_cb;
                if let Ok(mut guard) = lock.lock() {
                    match maybe_frame {
                        Some(frame) => guard.frame = Some(frame),
                        None => guard.stopped = true,
                    }
                    cvar.notify_one();
                }
            },
        )
        .map_err(|_| io::Error::from(io::ErrorKind::Other))?;

        Ok(Capturer { inner, slot })
    }

    pub fn width(&self) -> usize {
        self.inner.width()
    }

    pub fn height(&self) -> usize {
        self.inner.height()
    }
}

impl crate::TraitCapturer for Capturer {
    fn frame<'a>(&'a mut self, timeout: Duration) -> io::Result<Frame<'a>> {
        if self.inner.is_stopped() {
            return Err(io::Error::new(
                io::ErrorKind::BrokenPipe,
                "Quartz display stream stopped",
            ));
        }
        let (lock, cvar) = &*self.slot;
        let mut guard = lock.lock().map_err(|_| io::Error::from(io::ErrorKind::Other))?;
        if guard.frame.is_none() && !guard.stopped && !timeout.is_zero() {
            let wait = timeout.min(Duration::from_millis(50));
            let (g, _) = cvar
                .wait_timeout_while(guard, wait, |state| state.frame.is_none() && !state.stopped)
                .map_err(|_| io::Error::from(io::ErrorKind::Other))?;
            guard = g;
        }
        if guard.stopped {
            return Err(io::Error::new(
                io::ErrorKind::BrokenPipe,
                "Quartz display stream stopped",
            ));
        }
        match guard.frame.take() {
            Some(frame) => Ok(Frame::PixelBuffer(PixelBuffer {
                source: PixelSource::Screen(frame),
                width: self.width(),
                height: self.height(),
            })),
            None => Err(io::ErrorKind::WouldBlock.into()),
        }
    }
}

enum PixelSource<'a> {
    Screen(quartz::Frame),
    Bytes {
        data: &'a [u8],
        pixfmt: Pixfmt,
        stride: usize,
    },
}

pub struct PixelBuffer<'a> {
    source: PixelSource<'a>,
    width: usize,
    height: usize,
}

impl<'a> PixelBuffer<'a> {
    /// Wraps tightly packed data (e.g. RGBA from a camera).
    pub fn new(data: &'a [u8], pixfmt: Pixfmt, width: usize, height: usize) -> Self {
        let stride = width * pixfmt.bytes_per_pixel();
        PixelBuffer {
            source: PixelSource::Bytes {
                data,
                pixfmt,
                stride,
            },
            width,
            height,
        }
    }

    #[inline]
    pub fn iosurface(&self) -> Option<*mut c_void> {
        match &self.source {
            PixelSource::Screen(frame) => {
                let surface = frame.iosurface();
                if surface.is_null() {
                    None
                } else {
                    Some(surface)
                }
            }
            PixelSource::Bytes { .. } => None,
        }
    }
}

impl<'a> crate::TraitPixelBuffer for PixelBuffer<'a> {
    fn data(&self) -> &[u8] {
        match &self.source {
            PixelSource::Screen(frame) => &**frame,
            PixelSource::Bytes { data, .. } => data,
        }
    }

    fn width(&self) -> usize {
        self.width
    }

    fn height(&self) -> usize {
        self.height
    }

    fn stride(&self) -> Vec<usize> {
        match &self.source {
            PixelSource::Screen(frame) => vec![frame.stride()],
            PixelSource::Bytes { stride, .. } => vec![*stride],
        }
    }

    fn pixfmt(&self) -> Pixfmt {
        match &self.source {
            PixelSource::Screen(_) => Pixfmt::BGRA,
            PixelSource::Bytes { pixfmt, .. } => *pixfmt,
        }
    }
}

pub struct Display(quartz::Display);

impl Display {
    pub fn primary() -> io::Result<Display> {
        Ok(Display(quartz::Display::primary()))
    }

    pub fn all() -> io::Result<Vec<Display>> {
        Ok(quartz::Display::online()
            .map_err(|_| io::Error::from(io::ErrorKind::Other))?
            .into_iter()
            .map(Display)
            .collect())
    }

    pub fn width(&self) -> usize {
        self.0.width()
    }

    pub fn height(&self) -> usize {
        self.0.height()
    }

    pub fn scale(&self) -> f64 {
        self.0.scale()
    }

    pub fn name(&self) -> String {
        self.0.id().to_string()
    }

    pub fn is_online(&self) -> bool {
        self.0.is_online()
    }

    pub fn origin(&self) -> (i32, i32) {
        let o = self.0.bounds().origin;
        (o.x as _, o.y as _)
    }

    pub fn is_primary(&self) -> bool {
        self.0.is_primary()
    }
}
