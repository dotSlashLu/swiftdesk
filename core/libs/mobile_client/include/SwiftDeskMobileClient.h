#ifndef SWIFTDESK_MOBILE_CLIENT_H
#define SWIFTDESK_MOBILE_CLIENT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct SDMobileSession SDMobileSession;

typedef struct {
    const uint8_t *data;
    size_t length;
    uint32_t width;
    uint32_t height;
    uint32_t source_width;
    uint32_t source_height;
    uint32_t stride;
    int32_t origin_x;
    int32_t origin_y;
    int32_t display;
    uint64_t display_revision;
} SDMobileFrame;

typedef void (*SDMobileEvent)(void *context, const uint8_t *json, size_t length);
typedef void (*SDMobileVideo)(void *context, const SDMobileFrame *frame);
typedef void (*SDMobileRelease)(void *context);

typedef struct {
    const char *rendezvous_server;
    const char *relay_server;
    const char *key;
    bool force_relay;
    int32_t fps;
    int32_t quality;
} SDMobileOptions;

// Callbacks run on the session worker. Frame and JSON buffers are borrowed
// only for the callback. start takes ownership of context, even on failure.
SDMobileSession *sd_mobile_start(const char *address, const char *password,
                                const char *client_id, const char *device_name,
                                void *context, SDMobileEvent event,
                                SDMobileVideo video, SDMobileRelease release);
SDMobileSession *sd_mobile_start_ex(const char *address, const char *password,
                                    const char *client_id, const char *device_name,
                                    const SDMobileOptions *options,
                                    void *context, SDMobileEvent event,
                                    SDMobileVideo video, SDMobileRelease release);
void sd_mobile_close(SDMobileSession *session);

// Live stream options: fps (0=unchanged, 1..=120), quality (-1=unchanged, 0=balanced, 1=best, 2=low).
bool sd_mobile_set_options(SDMobileSession *session, int32_t fps, int32_t quality);

// Modifier bits in order: Shift, Control, Option, Command, Caps Lock.
bool sd_mobile_key(SDMobileSession *session, uint16_t mac_keycode, bool down, uint8_t modifiers);
bool sd_mobile_text(SDMobileSession *session, const uint8_t *utf8, size_t length);
// Button 1 is left, 2 right. Mouse types 0, 1 and 2 mean move, down and up.
bool sd_mobile_mouse(SDMobileSession *session, int32_t type, int32_t button,
                     int32_t x, int32_t y, uint8_t modifiers);
bool sd_mobile_click(SDMobileSession *session, int32_t button, int32_t x, int32_t y,
                     uint8_t count, uint8_t modifiers);
bool sd_mobile_scroll(SDMobileSession *session, int32_t dx, int32_t dy, uint8_t modifiers);
bool sd_mobile_focus(SDMobileSession *session, uint64_t request_id, int32_t display);
bool sd_mobile_fit(SDMobileSession *session, uint64_t request_id, int32_t width, int32_t height);
// Pass -1 and an empty name to return to the host's main physical display.
bool sd_mobile_display(SDMobileSession *session, uint64_t request_id, int32_t display, const char *name);
bool sd_mobile_verify(SDMobileSession *session, const char *code);

#endif
