//! Native macOS VideoToolbox hardware encoder and decoder (H.265 / H.264).
//!
//! Uses Apple's built-in VideoToolbox, CoreMedia, and CoreVideo frameworks directly
//! with zero FFmpeg or third-party codec dependencies, ultra-low-latency real-time
//! rate control, zero B-frame reordering, and direct IOSurface GPU-memory input.

use crate::{
    codec::{base_bitrate, EncoderApi, EncoderCfg},
    CodecFormat, EncodeInput, EncodeYuvFormat, ImageRgb, Pixfmt,
};
use base::message_proto::{EncodedVideoFrame, EncodedVideoFrames, VideoFrame};
use hbb_common::{
    anyhow::{anyhow, bail},
    bytes::Bytes,
    log, ResultType,
};
use std::{
    ffi::c_void,
    ptr, slice,
    sync::atomic::{AtomicBool, Ordering},
};

extern "C" {
    fn scrap_vt_is_supported(is_hevc: i32) -> bool;
    fn scrap_vt_encoder_create(
        is_hevc: i32,
        width: i32,
        height: i32,
        bitrate_kbps: i32,
        fps: i32,
        keyframe_interval: i32,
    ) -> *mut c_void;
    fn scrap_vt_encoder_destroy(handle: *mut c_void);
    fn scrap_vt_encoder_set_bitrate(handle: *mut c_void, bitrate_kbps: i32) -> i32;
    fn scrap_vt_encoder_encode_iosurface(
        handle: *mut c_void,
        iosurface_ref: *mut c_void,
        pts_ms: i64,
        force_key: bool,
    ) -> i32;
    fn scrap_vt_encoder_encode_nv12(
        handle: *mut c_void,
        y_ptr: *const u8,
        y_stride: i32,
        uv_ptr: *const u8,
        uv_stride: i32,
        pts_ms: i64,
        force_key: bool,
    ) -> i32;
    fn scrap_vt_encoder_get_packet(
        handle: *mut c_void,
        index: i32,
        out_ptr: *mut *const u8,
        out_len: *mut usize,
        out_pts: *mut i64,
        out_key: *mut bool,
    ) -> i32;
    fn scrap_vt_decoder_create(is_hevc: i32) -> *mut c_void;
    fn scrap_vt_decoder_destroy(handle: *mut c_void);
    fn scrap_vt_decoder_decode(
        handle: *mut c_void,
        annexb_data: *const u8,
        annexb_len: usize,
        out_bgra: *mut *const u8,
        out_width: *mut i32,
        out_height: *mut i32,
        out_stride: *mut i32,
    ) -> i32;
}

static VT_H265_DISABLED: AtomicBool = AtomicBool::new(false);
static VT_H264_DISABLED: AtomicBool = AtomicBool::new(false);

pub fn is_available(format: CodecFormat) -> bool {
    match format {
        CodecFormat::H265 => {
            !VT_H265_DISABLED.load(Ordering::Relaxed) && unsafe { scrap_vt_is_supported(1) }
        }
        CodecFormat::H264 => {
            !VT_H264_DISABLED.load(Ordering::Relaxed) && unsafe { scrap_vt_is_supported(0) }
        }
        _ => false,
    }
}

#[derive(Debug, Clone)]
pub struct VtEncoderConfig {
    pub codec: CodecFormat,
    pub width: usize,
    pub height: usize,
    pub quality: f32,
    pub keyframe_interval: Option<usize>,
}

pub struct VtEncoder {
    handle: *mut c_void,
    codec: CodecFormat,
    width: usize,
    height: usize,
    bitrate: u32,
    yuvfmt: EncodeYuvFormat,
    first_frame: bool,
}

unsafe impl Send for VtEncoder {}

impl VtEncoder {
    fn calc_bitrate(width: usize, height: usize, ratio: f32, codec: CodecFormat) -> u32 {
        let base = base_bitrate(width as u32, height as u32) as f32 * ratio;
        let factor = if codec == CodecFormat::H264 { 1.5 } else { 1.15 };
        ((base * factor) as u32).max(400)
    }

    fn make_yuvfmt(width: usize, height: usize) -> EncodeYuvFormat {
        let stride = (width + 63) & !63;
        let uv_offset = stride * ((height + 1) & !1);
        EncodeYuvFormat {
            pixfmt: Pixfmt::NV12,
            w: width,
            h: height,
            stride: vec![stride, stride],
            u: uv_offset,
            v: 0,
        }
    }
}

impl Drop for VtEncoder {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            unsafe { scrap_vt_encoder_destroy(self.handle) };
            self.handle = ptr::null_mut();
        }
    }
}

impl EncoderApi for VtEncoder {
    fn new(cfg: EncoderCfg, _i444: bool) -> ResultType<Self>
    where
        Self: Sized,
    {
        let EncoderCfg::VideoToolbox(config) = cfg else {
            bail!("encoder type mismatch");
        };
        let is_hevc = match config.codec {
            CodecFormat::H265 => 1,
            CodecFormat::H264 => 0,
            other => bail!("VideoToolbox does not support {:?}", other),
        };
        let bitrate = Self::calc_bitrate(config.width, config.height, config.quality, config.codec);
        let kf = config.keyframe_interval.unwrap_or(0) as i32;
        let handle = unsafe {
            scrap_vt_encoder_create(
                is_hevc,
                config.width as i32,
                config.height as i32,
                bitrate as i32,
                60,
                kf,
            )
        };
        if handle.is_null() {
            bail!(
                "Failed to create VideoToolbox {:?} encoder ({}x{})",
                config.codec,
                config.width,
                config.height
            );
        }
        log::info!(
            "Created native VideoToolbox {:?} encoder: {}x{} @ {} kbps",
            config.codec,
            config.width,
            config.height,
            bitrate
        );
        Ok(Self {
            handle,
            codec: config.codec,
            width: config.width,
            height: config.height,
            bitrate,
            yuvfmt: Self::make_yuvfmt(config.width, config.height),
            first_frame: true,
        })
    }

    fn encode_to_message(&mut self, frame: EncodeInput, ms: i64) -> ResultType<VideoFrame> {
        let force_key = self.first_frame;
        let count = match frame {
            EncodeInput::IOSurface(surface) => unsafe {
                scrap_vt_encoder_encode_iosurface(self.handle, surface, ms, force_key)
            },
            EncodeInput::YUV(yuv) => {
                let y_stride = self.yuvfmt.stride[0];
                let uv_stride = self.yuvfmt.stride[1];
                let uv_offset = self.yuvfmt.u;
                if yuv.len() < uv_offset + uv_stride * ((self.height + 1) / 2) {
                    bail!("NV12 buffer too small for VideoToolbox encode");
                }
                unsafe {
                    scrap_vt_encoder_encode_nv12(
                        self.handle,
                        yuv.as_ptr(),
                        y_stride as i32,
                        yuv.as_ptr().add(uv_offset),
                        uv_stride as i32,
                        ms,
                        force_key,
                    )
                }
            }
            _ => bail!("Unsupported input type for VideoToolbox encoder"),
        };

        if count < 0 {
            bail!("VideoToolbox encode failed with status {}", count);
        }
        if count == 0 {
            bail!("VideoToolbox produced no output frame");
        }
        self.first_frame = false;

        let mut frames = Vec::with_capacity(count as usize);
        for i in 0..count {
            let mut ptr: *const u8 = ptr::null();
            let mut len: usize = 0;
            let mut pts: i64 = 0;
            let mut key = false;
            let rc = unsafe {
                scrap_vt_encoder_get_packet(
                    self.handle,
                    i,
                    &mut ptr,
                    &mut len,
                    &mut pts,
                    &mut key,
                )
            };
            if rc == 0 && !ptr.is_null() && len > 0 {
                let slice = unsafe { slice::from_raw_parts(ptr, len) };
                frames.push(EncodedVideoFrame {
                    data: Bytes::copy_from_slice(slice),
                    key,
                    pts,
                    ..Default::default()
                });
            }
        }
        if frames.is_empty() {
            bail!("VideoToolbox returned empty packet");
        }

        let mut vf = VideoFrame::new();
        let encoded = EncodedVideoFrames {
            frames: frames.into(),
            ..Default::default()
        };
        match self.codec {
            CodecFormat::H265 => vf.set_h265s(encoded),
            CodecFormat::H264 => vf.set_h264s(encoded),
            _ => bail!("Unsupported codec {:?}", self.codec),
        }
        Ok(vf)
    }

    fn yuvfmt(&self) -> EncodeYuvFormat {
        self.yuvfmt.clone()
    }

    fn accepts_iosurface(&self) -> bool {
        true
    }

    #[cfg(feature = "vram")]
    fn input_texture(&self) -> bool {
        false
    }

    fn set_quality(&mut self, ratio: f32) -> ResultType<()> {
        let bitrate = Self::calc_bitrate(self.width, self.height, ratio, self.codec);
        let rc = unsafe { scrap_vt_encoder_set_bitrate(self.handle, bitrate as i32) };
        if rc != 0 {
            bail!("VideoToolbox set_bitrate failed: {}", rc);
        }
        self.bitrate = bitrate;
        Ok(())
    }

    fn bitrate(&self) -> u32 {
        self.bitrate
    }

    fn support_changing_quality(&self) -> bool {
        true
    }

    fn latency_free(&self) -> bool {
        true
    }

    fn is_hardware(&self) -> bool {
        true
    }

    fn disable(&self) {
        match self.codec {
            CodecFormat::H265 => VT_H265_DISABLED.store(true, Ordering::Relaxed),
            CodecFormat::H264 => VT_H264_DISABLED.store(true, Ordering::Relaxed),
            _ => {}
        }
    }
}

pub struct VtDecoder {
    handle: *mut c_void,
    codec: CodecFormat,
}

unsafe impl Send for VtDecoder {}

impl VtDecoder {
    pub fn new(codec: CodecFormat) -> ResultType<Self> {
        let is_hevc = match codec {
            CodecFormat::H265 => 1,
            CodecFormat::H264 => 0,
            other => bail!("VideoToolbox decoder does not support {:?}", other),
        };
        let handle = unsafe { scrap_vt_decoder_create(is_hevc) };
        if handle.is_null() {
            return Err(anyhow!("Failed to create VideoToolbox {:?} decoder", codec));
        }
        Ok(Self { handle, codec })
    }

    pub fn decode(&mut self, annexb: &[u8], rgb: &mut ImageRgb) -> ResultType<bool> {
        let mut out_ptr: *const u8 = ptr::null();
        let mut out_w: i32 = 0;
        let mut out_h: i32 = 0;
        let mut out_stride: i32 = 0;
        let rc = unsafe {
            scrap_vt_decoder_decode(
                self.handle,
                annexb.as_ptr(),
                annexb.len(),
                &mut out_ptr,
                &mut out_w,
                &mut out_h,
                &mut out_stride,
            )
        };
        if rc < 0 {
            bail!(
                "VideoToolbox {:?} decode failed with status {}",
                self.codec,
                rc
            );
        }
        if rc == 0 || out_ptr.is_null() || out_w <= 0 || out_h <= 0 || out_stride <= 0 {
            return Ok(false);
        }

        let w = out_w as usize;
        let h = out_h as usize;
        let stride = out_stride as usize;
        let total = stride * h;
        rgb.w = w;
        rgb.h = h;
        rgb.set_align(256);
        rgb.raw.resize(total, 0);
        unsafe {
            ptr::copy_nonoverlapping(out_ptr, rgb.raw.as_mut_ptr(), total);
        }
        Ok(true)
    }
}

impl Drop for VtDecoder {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            unsafe { scrap_vt_decoder_destroy(self.handle) };
            self.handle = ptr::null_mut();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ImageFormat;
    use std::time::Instant;

    fn make_test_nv12(width: usize, height: usize, yuvfmt: &EncodeYuvFormat, frame_idx: u8) -> Vec<u8> {
        let stride = yuvfmt.stride[0];
        let uv_offset = yuvfmt.u;
        let uv_h = (height + 1) / 2;
        let mut buf = vec![128u8; uv_offset + stride * uv_h];
        for y in 0..height {
            for x in 0..width {
                buf[y * stride + x] = ((x + y + frame_idx as usize * 7) % 220 + 16) as u8;
            }
        }
        buf
    }

    #[test]
    fn videotoolbox_hevc_and_h264_roundtrip_and_speed() {
        for codec in [CodecFormat::H265, CodecFormat::H264] {
            assert!(is_available(codec), "{codec:?} should be available on macOS");
            let width = 1280;
            let height = 720;
            let mut enc = VtEncoder::new(
                EncoderCfg::VideoToolbox(VtEncoderConfig {
                    codec,
                    width,
                    height,
                    quality: 1.0,
                    keyframe_interval: Some(60),
                }),
                false,
            )
            .expect("create VT encoder");
            let mut dec = VtDecoder::new(codec).expect("create VT decoder");
            let yuvfmt = enc.yuvfmt();
            let mut rgb = ImageRgb::new(ImageFormat::ARGB, 256);

            let start = Instant::now();
            let frames = 10;
            for i in 0..frames {
                let nv12 = make_test_nv12(width, height, &yuvfmt, i);
                let vf = enc
                    .encode_to_message(EncodeInput::YUV(&nv12), i as i64 * 16)
                    .expect("encode frame");
                let encoded = match &vf.union {
                    Some(base::message_proto::video_frame::Union::H265s(f)) => f,
                    Some(base::message_proto::video_frame::Union::H264s(f)) => f,
                    other => panic!("unexpected union: {other:?}"),
                };
                assert!(!encoded.frames.is_empty());
                if i == 0 {
                    assert!(encoded.frames[0].key, "first frame must be keyframe");
                }
                let mut decoded_any = false;
                for pkt in encoded.frames.iter() {
                    if dec.decode(&pkt.data, &mut rgb).expect("decode frame") {
                        decoded_any = true;
                    }
                }
                assert!(decoded_any, "frame {i} should decode synchronously");
                assert_eq!((rgb.w, rgb.h), (width, height));
                assert_eq!(rgb.raw.len(), ((width * 4 + 255) & !255) * height);
            }
            let elapsed = start.elapsed();
            eprintln!(
                "VideoToolbox {:?} 720p x{}: total={:?}, avg={:?}/frame",
                codec,
                frames,
                elapsed,
                elapsed / frames as u32
            );
        }
    }
}
