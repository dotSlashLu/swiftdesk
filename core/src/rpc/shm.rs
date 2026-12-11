//! Triple-buffered, page-aligned shared-memory ring buffer for zero-copy
//! video frame handoff between `swiftdesk-core` and `SwiftDesk.app`.
//!
//! Each slot is 16 KB page-aligned and each pixel row is 256-byte aligned so
//! the Swift client can wrap the entire ring in a single `MTLBuffer(bytesNoCopy:)`
//! and bind slots directly as linear Metal textures with zero CPU copies.

use hbb_common::libc;
use std::{
    fs::{File, OpenOptions},
    os::unix::{fs::OpenOptionsExt, io::AsRawFd},
    path::PathBuf,
    ptr,
    sync::atomic::{fence, AtomicU32, Ordering},
};

pub const SHM_NUM_SLOTS: usize = 3;
/// 64 MiB per slot (virtual): covers up to 5K Retina BGRA with 256B row stride.
/// macOS allocates physical RAM pages lazily only up to the active frame size.
pub const SHM_SLOT_SIZE: usize = 64 * 1024 * 1024;
pub const SHM_ROW_ALIGN: usize = 256;

static NEXT_GENERATION: AtomicU32 = AtomicU32::new(1);

pub struct ShmVideoRing {
    path: PathBuf,
    _file: File,
    base: *mut u8,
    total_size: usize,
    generation: u32,
    next_slot: AtomicU32,
}

unsafe impl Send for ShmVideoRing {}
unsafe impl Sync for ShmVideoRing {}

impl ShmVideoRing {
    pub fn create(dir: &PathBuf) -> std::io::Result<Self> {
        std::fs::create_dir_all(dir)?;
        let generation = NEXT_GENERATION.fetch_add(1, Ordering::Relaxed);
        let pid = std::process::id();
        let path = dir.join(format!("video-shm-{pid}-{generation}.bin"));
        let _ = std::fs::remove_file(&path);

        let total_size = SHM_NUM_SLOTS * SHM_SLOT_SIZE;
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&path)?;
        file.set_len(total_size as u64)?;

        let ptr = unsafe {
            libc::mmap(
                ptr::null_mut(),
                total_size,
                libc::PROT_READ | libc::PROT_WRITE,
                libc::MAP_SHARED,
                file.as_raw_fd(),
                0,
            )
        };
        if ptr == libc::MAP_FAILED {
            let err = std::io::Error::last_os_error();
            let _ = std::fs::remove_file(&path);
            return Err(err);
        }

        Ok(Self {
            path,
            _file: file,
            base: ptr as *mut u8,
            total_size,
            generation,
            next_slot: AtomicU32::new(0),
        })
    }

    pub fn path(&self) -> &PathBuf {
        &self.path
    }

    pub fn generation(&self) -> u32 {
        self.generation
    }

    pub fn slot_size(&self) -> usize {
        SHM_SLOT_SIZE
    }

    pub fn num_slots(&self) -> usize {
        SHM_NUM_SLOTS
    }

    /// Writes BGRA pixel rows into the next triple-buffered slot with 256-byte row
    /// alignment for zero-copy Metal linear texture binding.
    ///
    /// Returns `(slot_index, aligned_stride)` or `None` if the frame exceeds `SHM_SLOT_SIZE`.
    pub fn write_bgra(
        &self,
        src: &[u8],
        width: u32,
        height: u32,
        src_stride: u32,
    ) -> Option<(u32, u32)> {
        let row_bytes = (width as usize).checked_mul(4)?;
        let src_stride = src_stride as usize;
        let height = height as usize;
        if row_bytes == 0 || height == 0 || src_stride < row_bytes {
            return None;
        }
        let src_needed = src_stride.checked_mul(height)?;
        if src.len() < src_needed {
            return None;
        }

        let dst_stride = (row_bytes + SHM_ROW_ALIGN - 1) & !(SHM_ROW_ALIGN - 1);
        let dst_needed = dst_stride.checked_mul(height)?;
        if dst_needed > SHM_SLOT_SIZE {
            return None;
        }

        let slot = self.next_slot.fetch_add(1, Ordering::Relaxed) % (SHM_NUM_SLOTS as u32);
        let slot_offset = (slot as usize) * SHM_SLOT_SIZE;

        unsafe {
            let dst_base = self.base.add(slot_offset);
            if src_stride == dst_stride {
                ptr::copy_nonoverlapping(src.as_ptr(), dst_base, dst_needed);
            } else {
                let src_ptr = src.as_ptr();
                for y in 0..height {
                    ptr::copy_nonoverlapping(
                        src_ptr.add(y * src_stride),
                        dst_base.add(y * dst_stride),
                        row_bytes,
                    );
                }
            }
        }
        // Ensure all pixel writes are globally visible before the 48B socket
        // notification lets the UI read this slot.
        fence(Ordering::Release);

        Some((slot, dst_stride as u32))
    }
}

impl Drop for ShmVideoRing {
    fn drop(&mut self) {
        if !self.base.is_null() {
            unsafe {
                libc::munmap(self.base as *mut libc::c_void, self.total_size);
            }
            self.base = ptr::null_mut();
        }
        let _ = std::fs::remove_file(&self.path);
    }
}

/// Remove any leftover `video-shm-*.bin` files from dead processes.
pub fn cleanup_stale_files(dir: &PathBuf) {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    let my_pid = std::process::id();
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name) = name.to_str() else { continue };
        if let Some(rest) = name.strip_prefix("video-shm-") {
            if let Some(pid_str) = rest.split('-').next() {
                if let Ok(pid) = pid_str.parse::<u32>() {
                    if pid != my_pid {
                        let alive = unsafe { libc::kill(pid as libc::pid_t, 0) == 0 };
                        if !alive {
                            let _ = std::fs::remove_file(entry.path());
                        }
                    }
                }
            }
        }
    }
}
