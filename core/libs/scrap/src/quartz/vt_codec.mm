#include <CoreFoundation/CoreFoundation.h>
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <IOSurface/IOSurface.h>
#include <VideoToolbox/VideoToolbox.h>

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <vector>

namespace {

constexpr uint8_t kStartCode[4] = {0x00, 0x00, 0x00, 0x01};

struct VtEncodedPacket {
    std::vector<uint8_t> data;
    int64_t pts_ms = 0;
    bool key = false;
};

struct VtEncoder {
    VTCompressionSessionRef session = nullptr;
    CMVideoCodecType codec_type = kCMVideoCodecType_HEVC;
    int width = 0;
    int height = 0;
    int bitrate_kbps = 2000;
    int fps = 60;
    std::vector<VtEncodedPacket> pending;
    OSStatus last_status = noErr;

    ~VtEncoder() {
        if (session) {
            VTCompressionSessionInvalidate(session);
            CFRelease(session);
            session = nullptr;
        }
    }
};

static void SetCFNumberInt32(VTCompressionSessionRef session, CFStringRef key, int32_t value) {
    CFNumberRef num = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &value);
    if (num) {
        VTSessionSetProperty(session, key, num);
        CFRelease(num);
    }
}

static void SetBitrateProperties(VTCompressionSessionRef session, int bitrate_kbps) {
    int32_t bps = std::max<int32_t>(500000, std::min<int32_t>(100000000, bitrate_kbps * 1000));
    CFNumberRef avg = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &bps);
    if (avg) {
        VTSessionSetProperty(session, kVTCompressionPropertyKey_AverageBitRate, avg);
        CFRelease(avg);
    }
}

static void AppendParameterSets(
    CMFormatDescriptionRef fmt,
    CMVideoCodecType codec_type,
    std::vector<uint8_t> &out
) {
    if (!fmt) return;
    if (codec_type == kCMVideoCodecType_HEVC) {
        size_t count = 0;
        if (CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, 0, nullptr, nullptr, &count, nullptr) != noErr) {
            return;
        }
        for (size_t i = 0; i < count; ++i) {
            const uint8_t *ps = nullptr;
            size_t ps_size = 0;
            if (CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, i, &ps, &ps_size, nullptr, nullptr) == noErr &&
                ps && ps_size > 0) {
                out.insert(out.end(), kStartCode, kStartCode + 4);
                out.insert(out.end(), ps, ps + ps_size);
            }
        }
    } else {
        size_t count = 0;
        if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, 0, nullptr, nullptr, &count, nullptr) != noErr) {
            return;
        }
        for (size_t i = 0; i < count; ++i) {
            const uint8_t *ps = nullptr;
            size_t ps_size = 0;
            if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, i, &ps, &ps_size, nullptr, nullptr) == noErr &&
                ps && ps_size > 0) {
                out.insert(out.end(), kStartCode, kStartCode + 4);
                out.insert(out.end(), ps, ps + ps_size);
            }
        }
    }
}

static void EncoderOutputCallback(
    void *outputCallbackRefCon,
    void * /*sourceFrameRefCon*/,
    OSStatus status,
    VTEncodeInfoFlags infoFlags,
    CMSampleBufferRef sampleBuffer
) {
    auto *enc = static_cast<VtEncoder *>(outputCallbackRefCon);
    if (!enc) return;
    if (status != noErr) {
        enc->last_status = status;
        return;
    }
    if (!sampleBuffer || !CMSampleBufferDataIsReady(sampleBuffer)) return;
    if (infoFlags & kVTEncodeInfo_FrameDropped) return;

    bool is_key = true;
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
    if (attachments && CFArrayGetCount(attachments) > 0) {
        auto dict = static_cast<CFDictionaryRef>(CFArrayGetValueAtIndex(attachments, 0));
        if (dict) {
            CFBooleanRef not_sync = static_cast<CFBooleanRef>(
                CFDictionaryGetValue(dict, kCMSampleAttachmentKey_NotSync)
            );
            if (not_sync && CFBooleanGetValue(not_sync)) {
                is_key = false;
            }
        }
    }

    CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sampleBuffer);
    int nal_len_size = 4;
    if (fmt) {
        if (enc->codec_type == kCMVideoCodecType_HEVC) {
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, 0, nullptr, nullptr, nullptr, &nal_len_size);
        } else {
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, 0, nullptr, nullptr, nullptr, &nal_len_size);
        }
        if (nal_len_size <= 0 || nal_len_size > 4) nal_len_size = 4;
    }

    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sampleBuffer);
    if (!block) return;

    size_t length_at_offset = 0;
    size_t total_len = 0;
    char *data_ptr = nullptr;
    std::vector<uint8_t> contiguous;
    if (CMBlockBufferIsRangeContiguous(block, 0, 0) &&
        CMBlockBufferGetDataPointer(block, 0, &length_at_offset, &total_len, &data_ptr) == noErr &&
        data_ptr && length_at_offset >= total_len) {
        // Contiguous zero-copy view.
    } else {
        total_len = CMBlockBufferGetDataLength(block);
        contiguous.resize(total_len);
        if (CMBlockBufferCopyDataBytes(block, 0, total_len, contiguous.data()) != noErr) {
            return;
        }
        data_ptr = reinterpret_cast<char *>(contiguous.data());
    }

    VtEncodedPacket pkt;
    pkt.key = is_key;
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    if (CMTIME_IS_VALID(pts) && pts.timescale > 0) {
        pkt.pts_ms = (pts.value * 1000) / pts.timescale;
    }
    pkt.data.reserve(total_len + (is_key ? 256 : 32));

    if (is_key) {
        AppendParameterSets(fmt, enc->codec_type, pkt.data);
    }

    const uint8_t *src = reinterpret_cast<const uint8_t *>(data_ptr);
    size_t offset = 0;
    while (offset + static_cast<size_t>(nal_len_size) <= total_len) {
        uint32_t nal_len = 0;
        for (int i = 0; i < nal_len_size; ++i) {
            nal_len = (nal_len << 8) | src[offset + i];
        }
        offset += static_cast<size_t>(nal_len_size);
        if (nal_len == 0 || offset + nal_len > total_len) break;
        pkt.data.insert(pkt.data.end(), kStartCode, kStartCode + 4);
        pkt.data.insert(pkt.data.end(), src + offset, src + offset + nal_len);
        offset += nal_len;
    }

    if (!pkt.data.empty()) {
        enc->pending.push_back(std::move(pkt));
    }
}

struct VtDecoder {
    VTDecompressionSessionRef session = nullptr;
    CMVideoFormatDescriptionRef format_desc = nullptr;
    CMVideoCodecType codec_type = kCMVideoCodecType_HEVC;

    std::vector<uint8_t> vps;
    std::vector<uint8_t> sps;
    std::vector<uint8_t> pps;

    // Decoded output frame buffer (BGRA, 256-byte row alignment for Metal zero-copy).
    std::vector<uint8_t> bgra;
    int out_width = 0;
    int out_height = 0;
    int out_stride = 0;
    bool has_frame = false;
    OSStatus last_status = noErr;

    void reset_session() {
        if (session) {
            VTDecompressionSessionInvalidate(session);
            CFRelease(session);
            session = nullptr;
        }
        if (format_desc) {
            CFRelease(format_desc);
            format_desc = nullptr;
        }
    }

    ~VtDecoder() {
        reset_session();
    }
};

static void DecoderOutputCallback(
    void *decompressionOutputRefCon,
    void * /*sourceFrameRefCon*/,
    OSStatus status,
    VTDecodeInfoFlags /*infoFlags*/,
    CVImageBufferRef imageBuffer,
    CMTime /*presentationTimeStamp*/,
    CMTime /*presentationDuration*/
) {
    auto *dec = static_cast<VtDecoder *>(decompressionOutputRefCon);
    if (!dec) return;
    if (status != noErr || !imageBuffer) {
        dec->last_status = status;
        return;
    }

    CVPixelBufferLockBaseAddress(imageBuffer, kCVPixelBufferLock_ReadOnly);
    const size_t width = CVPixelBufferGetWidth(imageBuffer);
    const size_t height = CVPixelBufferGetHeight(imageBuffer);
    const size_t src_stride = CVPixelBufferGetBytesPerRow(imageBuffer);
    const uint8_t *src = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddress(imageBuffer));

    if (src && width > 0 && height > 0 && src_stride >= width * 4) {
        // Align stride to 256 bytes so Metal linear textures can bind zero-copy.
        const size_t dst_stride = ((width * 4) + 255) & ~static_cast<size_t>(255);
        dec->bgra.resize(dst_stride * height);
        if (src_stride == dst_stride) {
            std::memcpy(dec->bgra.data(), src, dst_stride * height);
        } else {
            const size_t row_bytes = width * 4;
            for (size_t y = 0; y < height; ++y) {
                std::memcpy(dec->bgra.data() + y * dst_stride, src + y * src_stride, row_bytes);
            }
        }
        dec->out_width = static_cast<int>(width);
        dec->out_height = static_cast<int>(height);
        dec->out_stride = static_cast<int>(dst_stride);
        dec->has_frame = true;
    }

    CVPixelBufferUnlockBaseAddress(imageBuffer, kCVPixelBufferLock_ReadOnly);
}

static bool RebuildDecoderSession(VtDecoder *dec) {
    CMVideoFormatDescriptionRef new_fmt = nullptr;
    OSStatus st = noErr;
    if (dec->codec_type == kCMVideoCodecType_HEVC) {
        if (dec->vps.empty() || dec->sps.empty() || dec->pps.empty()) return false;
        const uint8_t *sets[3] = {dec->vps.data(), dec->sps.data(), dec->pps.data()};
        const size_t sizes[3] = {dec->vps.size(), dec->sps.size(), dec->pps.size()};
        st = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            kCFAllocatorDefault, 3, sets, sizes, 4, nullptr, &new_fmt
        );
    } else {
        if (dec->sps.empty() || dec->pps.empty()) return false;
        const uint8_t *sets[2] = {dec->sps.data(), dec->pps.data()};
        const size_t sizes[2] = {dec->sps.size(), dec->pps.size()};
        st = CMVideoFormatDescriptionCreateFromH264ParameterSets(
            kCFAllocatorDefault, 2, sets, sizes, 4, &new_fmt
        );
    }
    if (st != noErr || !new_fmt) {
        return false;
    }

    if (dec->session && VTDecompressionSessionCanAcceptFormatDescription(dec->session, new_fmt)) {
        if (dec->format_desc) CFRelease(dec->format_desc);
        dec->format_desc = new_fmt;
        return true;
    }

    dec->reset_session();
    dec->format_desc = new_fmt;

    CFMutableDictionaryRef dst_attrs = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 3, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks
    );
    uint32_t bgra_fmt = kCVPixelFormatType_32BGRA;
    CFNumberRef fmt_num = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &bgra_fmt);
    CFDictionarySetValue(dst_attrs, kCVPixelBufferPixelFormatTypeKey, fmt_num);
    CFRelease(fmt_num);

    int32_t align = 256;
    CFNumberRef align_num = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &align);
    CFDictionarySetValue(dst_attrs, kCVPixelBufferBytesPerRowAlignmentKey, align_num);
    CFRelease(align_num);

    CFDictionaryRef empty_iosurface = CFDictionaryCreate(
        kCFAllocatorDefault, nullptr, nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks
    );
    CFDictionarySetValue(dst_attrs, kCVPixelBufferIOSurfacePropertiesKey, empty_iosurface);
    CFRelease(empty_iosurface);

    CFMutableDictionaryRef dec_spec = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks
    );
    CFDictionarySetValue(
        dec_spec, kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder, kCFBooleanTrue
    );

    VTDecompressionOutputCallbackRecord cb{};
    cb.decompressionOutputCallback = DecoderOutputCallback;
    cb.decompressionOutputRefCon = dec;

    st = VTDecompressionSessionCreate(
        kCFAllocatorDefault, dec->format_desc, dec_spec, dst_attrs, &cb, &dec->session
    );
    CFRelease(dst_attrs);
    CFRelease(dec_spec);

    if (st != noErr || !dec->session) {
        dec->reset_session();
        return false;
    }

    VTSessionSetProperty(dec->session, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
    return true;
}

struct NaluSpan {
    const uint8_t *data;
    size_t len;
};

static std::vector<NaluSpan> ParseAnnexB(const uint8_t *buf, size_t len) {
    std::vector<NaluSpan> nalus;
    size_t i = 0;
    auto find_start = [&](size_t pos, size_t &sc_len) -> size_t {
        while (pos + 2 < len) {
            if (buf[pos] == 0 && buf[pos + 1] == 0) {
                if (buf[pos + 2] == 1) {
                    sc_len = 3;
                    return pos;
                }
                if (pos + 3 < len && buf[pos + 2] == 0 && buf[pos + 3] == 1) {
                    sc_len = 4;
                    return pos;
                }
            }
            ++pos;
        }
        sc_len = 0;
        return len;
    };

    size_t sc_len = 0;
    i = find_start(0, sc_len);
    while (i < len) {
        size_t nalu_start = i + sc_len;
        size_t next_sc_len = 0;
        size_t next_start = find_start(nalu_start, next_sc_len);
        size_t nalu_end = next_start;
        while (nalu_end > nalu_start && buf[nalu_end - 1] == 0) {
            --nalu_end;
        }
        if (nalu_end > nalu_start) {
            nalus.push_back({buf + nalu_start, nalu_end - nalu_start});
        }
        i = next_start;
        sc_len = next_sc_len;
    }
    return nalus;
}

} // namespace

extern "C" {

bool scrap_vt_is_supported(int is_hevc) {
    CMVideoCodecType codec = is_hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264;
    if (VTIsHardwareDecodeSupported(codec)) {
        return true;
    }
    // Fallback probe (e.g. headless VM or sandboxed test without AppleAVD Mach access).
    VTCompressionSessionRef probe = nullptr;
    OSStatus st = VTCompressionSessionCreate(
        kCFAllocatorDefault, 64, 64, codec, nullptr, nullptr, nullptr, nullptr, nullptr, &probe
    );
    if (st == noErr && probe) {
        VTCompressionSessionInvalidate(probe);
        CFRelease(probe);
        return true;
    }
    return false;
}

void *scrap_vt_encoder_create(int is_hevc, int width, int height, int bitrate_kbps, int fps, int keyframe_interval) {
    if (width <= 0 || height <= 0) return nullptr;
    auto *enc = new VtEncoder();
    enc->codec_type = is_hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264;
    enc->width = width;
    enc->height = height;
    enc->bitrate_kbps = bitrate_kbps;
    enc->fps = std::max(1, fps);

    CFMutableDictionaryRef spec = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks
    );
    CFDictionarySetValue(
        spec, kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder, kCFBooleanTrue
    );

    CFMutableDictionaryRef src_attrs = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks
    );
    uint32_t nv12 = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    CFNumberRef nv12_num = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &nv12);
    CFDictionarySetValue(src_attrs, kCVPixelBufferPixelFormatTypeKey, nv12_num);
    CFRelease(nv12_num);
    CFDictionaryRef empty_io = CFDictionaryCreate(
        kCFAllocatorDefault, nullptr, nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks
    );
    CFDictionarySetValue(src_attrs, kCVPixelBufferIOSurfacePropertiesKey, empty_io);
    CFRelease(empty_io);

    OSStatus st = VTCompressionSessionCreate(
        kCFAllocatorDefault,
        width,
        height,
        enc->codec_type,
        spec,
        src_attrs,
        nullptr,
        EncoderOutputCallback,
        enc,
        &enc->session
    );
    CFRelease(spec);
    CFRelease(src_attrs);

    if (st != noErr || !enc->session) {
        delete enc;
        return nullptr;
    }

    VTSessionSetProperty(enc->session, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(enc->session, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    SetCFNumberInt32(enc->session, kVTCompressionPropertyKey_MaxFrameDelayCount, 1);
    if (__builtin_available(macOS 11.0, *)) {
        VTSessionSetProperty(enc->session, kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue);
    }

    if (is_hevc) {
        VTSessionSetProperty(enc->session, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel);
    } else {
        VTSessionSetProperty(enc->session, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel);
        VTSessionSetProperty(enc->session, kVTCompressionPropertyKey_H264EntropyMode, kVTH264EntropyMode_CABAC);
    }

    VTSessionSetProperty(enc->session, kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2);
    VTSessionSetProperty(enc->session, kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2);
    VTSessionSetProperty(enc->session, kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2);

    SetCFNumberInt32(enc->session, kVTCompressionPropertyKey_ExpectedFrameRate, enc->fps);
    if (keyframe_interval > 0) {
        SetCFNumberInt32(enc->session, kVTCompressionPropertyKey_MaxKeyFrameInterval, keyframe_interval);
    }
    SetBitrateProperties(enc->session, enc->bitrate_kbps);

    st = VTCompressionSessionPrepareToEncodeFrames(enc->session);
    if (st != noErr) {
        delete enc;
        return nullptr;
    }
    return enc;
}

void scrap_vt_encoder_destroy(void *handle) {
    delete static_cast<VtEncoder *>(handle);
}

int scrap_vt_encoder_set_bitrate(void *handle, int bitrate_kbps) {
    auto *enc = static_cast<VtEncoder *>(handle);
    if (!enc || !enc->session) return -1;
    enc->bitrate_kbps = bitrate_kbps;
    SetBitrateProperties(enc->session, bitrate_kbps);
    return 0;
}

static int EncodePixelBuffer(VtEncoder *enc, CVPixelBufferRef pb, int64_t pts_ms, bool force_key) {
    enc->pending.clear();
    enc->last_status = noErr;

    CFDictionaryRef frame_props = nullptr;
    if (force_key) {
        const void *keys[1] = {kVTEncodeFrameOptionKey_ForceKeyFrame};
        const void *vals[1] = {kCFBooleanTrue};
        frame_props = CFDictionaryCreate(
            kCFAllocatorDefault, keys, vals, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks
        );
    }

    CMTime pts = CMTimeMake(pts_ms, 1000);
    CMTime duration = CMTimeMake(1000 / std::max(1, enc->fps), 1000);
    VTEncodeInfoFlags info_flags = 0;

    OSStatus st = VTCompressionSessionEncodeFrame(
        enc->session, pb, pts, duration, frame_props, nullptr, &info_flags
    );
    if (frame_props) CFRelease(frame_props);
    if (st != noErr) return static_cast<int>(st);

    // Pass kCMTimeInvalid to synchronously flush all pending frames before reading `pending`.
    st = VTCompressionSessionCompleteFrames(enc->session, kCMTimeInvalid);
    if (st != noErr) return static_cast<int>(st);
    if (enc->last_status != noErr) return static_cast<int>(enc->last_status);
    return static_cast<int>(enc->pending.size());
}

int scrap_vt_encoder_encode_iosurface(void *handle, void *iosurface_ref, int64_t pts_ms, bool force_key) {
    auto *enc = static_cast<VtEncoder *>(handle);
    if (!enc || !enc->session || !iosurface_ref) return -1;

    CVPixelBufferRef pb = nullptr;
    OSStatus st = CVPixelBufferCreateWithIOSurface(
        kCFAllocatorDefault, static_cast<IOSurfaceRef>(iosurface_ref), nullptr, &pb
    );
    if (st != noErr || !pb) return static_cast<int>(st ? st : -2);

    int res = EncodePixelBuffer(enc, pb, pts_ms, force_key);
    CVPixelBufferRelease(pb);
    return res;
}

int scrap_vt_encoder_encode_nv12(
    void *handle,
    const uint8_t *y_ptr,
    int y_stride,
    const uint8_t *uv_ptr,
    int uv_stride,
    int64_t pts_ms,
    bool force_key
) {
    auto *enc = static_cast<VtEncoder *>(handle);
    if (!enc || !enc->session || !y_ptr || !uv_ptr) return -1;

    CVPixelBufferRef pb = nullptr;
    CVPixelBufferPoolRef pool = VTCompressionSessionGetPixelBufferPool(enc->session);
    CVReturn cr = kCVReturnError;
    if (pool) {
        cr = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb);
    }
    if (cr != kCVReturnSuccess || !pb) {
        cr = CVPixelBufferCreate(
            kCFAllocatorDefault,
            static_cast<size_t>(enc->width),
            static_cast<size_t>(enc->height),
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            nullptr,
            &pb
        );
    }
    if (cr != kCVReturnSuccess || !pb) return static_cast<int>(cr);

    CVPixelBufferLockBaseAddress(pb, 0);
    uint8_t *dst_y = static_cast<uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb, 0));
    const size_t dst_y_stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
    const size_t w = static_cast<size_t>(enc->width);
    const size_t h = static_cast<size_t>(enc->height);
    if (dst_y) {
        for (size_t row = 0; row < h; ++row) {
            std::memcpy(dst_y + row * dst_y_stride, y_ptr + row * static_cast<size_t>(y_stride), w);
        }
    }
    uint8_t *dst_uv = static_cast<uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb, 1));
    const size_t dst_uv_stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    const size_t uv_h = (h + 1) / 2;
    const size_t uv_w = ((w + 1) / 2) * 2;
    if (dst_uv) {
        for (size_t row = 0; row < uv_h; ++row) {
            std::memcpy(dst_uv + row * dst_uv_stride, uv_ptr + row * static_cast<size_t>(uv_stride), uv_w);
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);

    int res = EncodePixelBuffer(enc, pb, pts_ms, force_key);
    CVPixelBufferRelease(pb);
    return res;
}

int scrap_vt_encoder_get_packet(
    void *handle,
    int index,
    const uint8_t **out_ptr,
    size_t *out_len,
    int64_t *out_pts,
    bool *out_key
) {
    auto *enc = static_cast<VtEncoder *>(handle);
    if (!enc || index < 0 || static_cast<size_t>(index) >= enc->pending.size()) return -1;
    const auto &pkt = enc->pending[static_cast<size_t>(index)];
    *out_ptr = pkt.data.data();
    *out_len = pkt.data.size();
    *out_pts = pkt.pts_ms;
    *out_key = pkt.key;
    return 0;
}

void *scrap_vt_decoder_create(int is_hevc) {
    auto *dec = new VtDecoder();
    dec->codec_type = is_hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264;
    return dec;
}

void scrap_vt_decoder_destroy(void *handle) {
    delete static_cast<VtDecoder *>(handle);
}

int scrap_vt_decoder_decode(
    void *handle,
    const uint8_t *annexb_data,
    size_t annexb_len,
    const uint8_t **out_bgra,
    int *out_width,
    int *out_height,
    int *out_stride
) {
    auto *dec = static_cast<VtDecoder *>(handle);
    if (!dec || !annexb_data || annexb_len == 0) return -1;
    dec->has_frame = false;
    dec->last_status = noErr;

    auto nalus = ParseAnnexB(annexb_data, annexb_len);
    if (nalus.empty()) return 0;

    bool params_changed = false;
    std::vector<uint8_t> avcc;
    avcc.reserve(annexb_len + 16);

    for (const auto &nalu : nalus) {
        if (nalu.len == 0) continue;
        if (dec->codec_type == kCMVideoCodecType_HEVC) {
            uint8_t nalu_type = (nalu.data[0] >> 1) & 0x3F;
            if (nalu_type == 32) {
                if (dec->vps.size() != nalu.len || std::memcmp(dec->vps.data(), nalu.data, nalu.len) != 0) {
                    dec->vps.assign(nalu.data, nalu.data + nalu.len);
                    params_changed = true;
                }
                continue;
            }
            if (nalu_type == 33) {
                if (dec->sps.size() != nalu.len || std::memcmp(dec->sps.data(), nalu.data, nalu.len) != 0) {
                    dec->sps.assign(nalu.data, nalu.data + nalu.len);
                    params_changed = true;
                }
                continue;
            }
            if (nalu_type == 34) {
                if (dec->pps.size() != nalu.len || std::memcmp(dec->pps.data(), nalu.data, nalu.len) != 0) {
                    dec->pps.assign(nalu.data, nalu.data + nalu.len);
                    params_changed = true;
                }
                continue;
            }
            if (nalu_type == 35 || nalu_type == 39 || nalu_type == 40) {
                // Skip AUD / SEI NALUs.
                continue;
            }
        } else {
            uint8_t nalu_type = nalu.data[0] & 0x1F;
            if (nalu_type == 7) {
                if (dec->sps.size() != nalu.len || std::memcmp(dec->sps.data(), nalu.data, nalu.len) != 0) {
                    dec->sps.assign(nalu.data, nalu.data + nalu.len);
                    params_changed = true;
                }
                continue;
            }
            if (nalu_type == 8) {
                if (dec->pps.size() != nalu.len || std::memcmp(dec->pps.data(), nalu.data, nalu.len) != 0) {
                    dec->pps.assign(nalu.data, nalu.data + nalu.len);
                    params_changed = true;
                }
                continue;
            }
            if (nalu_type == 6 || nalu_type == 9) {
                // Skip SEI / AUD.
                continue;
            }
        }

        const uint32_t nal_len = static_cast<uint32_t>(nalu.len);
        avcc.push_back(static_cast<uint8_t>((nal_len >> 24) & 0xFF));
        avcc.push_back(static_cast<uint8_t>((nal_len >> 16) & 0xFF));
        avcc.push_back(static_cast<uint8_t>((nal_len >> 8) & 0xFF));
        avcc.push_back(static_cast<uint8_t>(nal_len & 0xFF));
        avcc.insert(avcc.end(), nalu.data, nalu.data + nalu.len);
    }

    if (params_changed || !dec->session) {
        if (!RebuildDecoderSession(dec)) {
            return 0;
        }
    }
    if (avcc.empty() || !dec->session || !dec->format_desc) {
        return 0;
    }

    CMBlockBufferRef block = nullptr;
    OSStatus st = CMBlockBufferCreateWithMemoryBlock(
        kCFAllocatorDefault,
        avcc.data(),
        avcc.size(),
        kCFAllocatorNull,
        nullptr,
        0,
        avcc.size(),
        0,
        &block
    );
    if (st != noErr || !block) return -2;

    CMSampleBufferRef sample = nullptr;
    const size_t sample_size = avcc.size();
    st = CMSampleBufferCreateReady(
        kCFAllocatorDefault,
        block,
        dec->format_desc,
        1,
        0,
        nullptr,
        1,
        &sample_size,
        &sample
    );
    CFRelease(block);
    if (st != noErr || !sample) return -3;

    VTDecodeFrameFlags flags = 0; // Synchronous zero-latency decode
    VTDecodeInfoFlags out_flags = 0;
    st = VTDecompressionSessionDecodeFrame(dec->session, sample, flags, nullptr, &out_flags);
    CFRelease(sample);

    if (st != noErr) return static_cast<int>(st);
    if (dec->last_status != noErr) return static_cast<int>(dec->last_status);
    if (!dec->has_frame) return 0;

    *out_bgra = dec->bgra.data();
    *out_width = dec->out_width;
    *out_height = dec->out_height;
    *out_stride = dec->out_stride;
    return 1;
}

} // extern "C"
