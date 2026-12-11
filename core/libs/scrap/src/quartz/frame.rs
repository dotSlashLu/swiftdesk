use std::{
    cell::Cell,
    ops, ptr, slice,
};

use super::ffi::*;

/// Zero-copy wrapper around a captured `IOSurfaceRef`.
///
/// The surface is only locked for CPU reading if pixel bytes are actually read
/// (e.g. software codecs or screenshots). Hardware VideoToolbox encoding passes
/// `iosurface()` straight to `CVPixelBufferCreateWithIOSurface` without any CPU
/// lock, mapping, or pixel copy.
pub struct Frame {
    surface: IOSurfaceRef,
    height: usize,
    stride: usize,
    locked: Cell<bool>,
    base_ptr: Cell<*const u8>,
    byte_len: Cell<usize>,
}

unsafe impl Send for Frame {}

impl Frame {
    pub unsafe fn new(surface: IOSurfaceRef, height: usize) -> Frame {
        CFRetain(surface);
        IOSurfaceIncrementUseCount(surface);

        let plane_stride = IOSurfaceGetBytesPerRowOfPlane(surface, 0);
        let stride = if plane_stride > 0 {
            plane_stride
        } else {
            IOSurfaceGetBytesPerRow(surface)
        };

        Frame {
            surface,
            height,
            stride,
            locked: Cell::new(false),
            base_ptr: Cell::new(ptr::null()),
            byte_len: Cell::new(0),
        }
    }

    #[inline]
    pub fn iosurface(&self) -> IOSurfaceRef {
        self.surface
    }

    #[inline]
    pub fn stride(&self) -> usize {
        self.stride
    }

    #[inline]
    fn ensure_locked(&self) {
        if !self.locked.get() {
            unsafe {
                IOSurfaceLock(self.surface, SURFACE_LOCK_READ_ONLY, ptr::null_mut());
                let plane0 = IOSurfaceGetBaseAddressOfPlane(self.surface, 0);
                let ptr = if !plane0.is_null() {
                    plane0 as *const u8
                } else {
                    IOSurfaceGetBaseAddress(self.surface) as *const u8
                };
                let alloc = IOSurfaceGetAllocSize(self.surface);
                let expected = self.stride.saturating_mul(self.height);
                let len = if expected > 0 && expected <= alloc {
                    expected
                } else {
                    alloc
                };
                self.base_ptr.set(ptr);
                self.byte_len.set(len);
            }
            self.locked.set(true);
        }
    }

    #[inline]
    pub fn inner(&self) -> &[u8] {
        self.ensure_locked();
        let ptr = self.base_ptr.get();
        let len = self.byte_len.get();
        if ptr.is_null() || len == 0 {
            &[]
        } else {
            unsafe { slice::from_raw_parts(ptr, len) }
        }
    }
}

impl ops::Deref for Frame {
    type Target = [u8];
    fn deref(&self) -> &[u8] {
        self.inner()
    }
}

impl Drop for Frame {
    fn drop(&mut self) {
        unsafe {
            if self.locked.get() {
                IOSurfaceUnlock(self.surface, SURFACE_LOCK_READ_ONLY, ptr::null_mut());
            }
            IOSurfaceDecrementUseCount(self.surface);
            CFRelease(self.surface);
        }
    }
}
