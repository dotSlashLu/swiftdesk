#include <Accelerate/Accelerate.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <vpx/vp8dx.h>
#include <vpx/vpx_decoder.h>

typedef struct {
    vpx_codec_ctx_t codec;
    uint8_t *pixels;
    size_t capacity;
    uint8_t *scaled_planes;
    size_t scaled_capacity;
    vImage_YpCbCrToARGB conversion;
    int color_space;
    int color_range;
    bool got_keyframe;
} Decoder;

typedef struct {
    const uint8_t *data;
    uint32_t width;
    uint32_t height;
    uint32_t source_width;
    uint32_t source_height;
} DecodedImage;

void *sd_vp9_create(void) {
    Decoder *decoder = calloc(1, sizeof(*decoder));
    if (!decoder) return NULL;
    vpx_codec_dec_cfg_t config = { .threads = 4 };
    if (vpx_codec_dec_init(&decoder->codec, vpx_codec_vp9_dx(), &config, 0) != VPX_CODEC_OK) {
        free(decoder);
        return NULL;
    }
    (void)vpx_codec_control(&decoder->codec, VP9D_SET_ROW_MT, 1);
    decoder->color_space = -1;
    decoder->color_range = -1;
    return decoder;
}

void sd_vp9_destroy(void *opaque) {
    Decoder *decoder = opaque;
    if (!decoder) return;
    vpx_codec_destroy(&decoder->codec);
    free(decoder->pixels);
    free(decoder->scaled_planes);
    free(decoder);
}

static bool valid_size(unsigned int width, unsigned int height) {
    return width > 0 && height > 0 && width <= 8192 && height <= 8192 &&
           (size_t)width * height <= 32 * 1024 * 1024;
}

static bool reserve(uint8_t **buffer, size_t *capacity, size_t length) {
    if (length <= *capacity) return true;
    uint8_t *pixels = realloc(*buffer, length);
    if (!pixels) return false;
    *buffer = pixels;
    *capacity = length;
    return true;
}

static bool scale_planes(Decoder *decoder, vImage_Buffer planes[3], size_t width, size_t height) {
    size_t chroma_width = (width + 1) / 2, chroma_height = (height + 1) / 2;
    size_t luma_size = width * height, chroma_size = chroma_width * chroma_height;
    if (!reserve(&decoder->scaled_planes, &decoder->scaled_capacity, luma_size + 2 * chroma_size)) return false;
    uint8_t *buffer = decoder->scaled_planes;
    vImage_Buffer scaled[3] = {
        { buffer, height, width, width },
        { buffer + luma_size, chroma_height, chroma_width, chroma_width },
        { buffer + luma_size + chroma_size, chroma_height, chroma_width, chroma_width },
    };
    for (size_t plane = 0; plane < 3; plane++) {
        if (vImageScale_Planar8(&planes[plane], &scaled[plane], NULL, kvImageNoFlags) != kvImageNoError) return false;
        planes[plane] = scaled[plane];
    }
    return true;
}

// 1 returns the newest BGRA image, 0 means decoder delay, -2 means a non-keyframe
// was skipped while awaiting the initial keyframe after reset, and -1 means error.
int sd_vp9_decode(void *opaque, const uint8_t *data, uint32_t length, DecodedImage *out) {
    Decoder *decoder = opaque;
    vpx_codec_stream_info_t stream = { .sz = sizeof(stream) };
    vpx_codec_err_t peek = vpx_codec_peek_stream_info(vpx_codec_vp9_dx(), data, length, &stream);
    if (peek == VPX_CODEC_OK) {
        if (!decoder->got_keyframe && !stream.is_kf) return -2;
        if (stream.is_kf && !valid_size(stream.w, stream.h)) return -1;
    }
    if (vpx_codec_decode(&decoder->codec, data, length, NULL, 0) != VPX_CODEC_OK) return -1;
    vpx_codec_iter_t iterator = NULL;
    vpx_image_t *image = NULL;
    vpx_image_t *next;
    while ((next = vpx_codec_get_frame(&decoder->codec, &iterator))) image = next;
    if (!image) return 0;
    if (image->fmt != VPX_IMG_FMT_I420 || !valid_size(image->d_w, image->d_h)) return -1;
    decoder->got_keyframe = true;

    unsigned int width = image->d_w, height = image->d_h;
    vImage_Buffer planes[3] = {
        { image->planes[0], height, width, (size_t)image->stride[0] },
        { image->planes[1], (height + 1) / 2, (width + 1) / 2, (size_t)image->stride[1] },
        { image->planes[2], (height + 1) / 2, (width + 1) / 2, (size_t)image->stride[2] },
    };
    // Keep large Retina streams within mobile rendering bandwidth while
    // preserving their capture-pixel coordinate space for remote input.
    if (width > 4096 || height > 4096 || (size_t)width * height > 8 * 1024 * 1024) {
        width = (width + 1) / 2;
        height = (height + 1) / 2;
        if (!scale_planes(decoder, planes, width, height)) return -1;
    }
    if (!reserve(&decoder->pixels, &decoder->capacity, (size_t)width * height * 4)) return -1;

    if (decoder->color_space != (int)image->cs || decoder->color_range != (int)image->range) {
        const vImage_YpCbCrToARGBMatrix *matrix = image->cs == VPX_CS_BT_709
            ? kvImage_YpCbCrToARGBMatrix_ITU_R_709_2 : kvImage_YpCbCrToARGBMatrix_ITU_R_601_4;
        vImage_YpCbCrPixelRange range = image->range == VPX_CR_FULL_RANGE
            ? (vImage_YpCbCrPixelRange){0, 128, 255, 255, 255, 1, 255, 0}
            : (vImage_YpCbCrPixelRange){16, 128, 235, 240, 255, 0, 255, 1};
        if (vImageConvert_YpCbCrToARGB_GenerateConversion(matrix, &range, &decoder->conversion,
                kvImage420Yp8_Cb8_Cr8, kvImageARGB8888, kvImageNoFlags) != kvImageNoError) return -1;
        decoder->color_space = image->cs;
        decoder->color_range = image->range;
    }

    vImage_Buffer dest = { decoder->pixels, height, width, (size_t)width * 4 };
    const uint8_t bgra[4] = { 3, 2, 1, 0 };
    if (vImageConvert_420Yp8_Cb8_Cr8ToARGB8888(&planes[0], &planes[1], &planes[2], &dest, &decoder->conversion,
            bgra, 255, kvImageNoFlags) != kvImageNoError) return -1;
    *out = (DecodedImage){decoder->pixels, width, height, image->d_w, image->d_h};
    return 1;
}
