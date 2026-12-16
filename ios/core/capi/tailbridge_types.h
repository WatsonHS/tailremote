#ifndef TAILBRIDGE_TYPES_H
#define TAILBRIDGE_TYPES_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#define TB_CODEC_H264 1
#define TB_CODEC_H265 2

typedef void (*tb_json_cb)(void *ctx, const char *json_utf8);
typedef void (*tb_string_cb)(void *ctx, const char *str_utf8);
typedef void (*tb_video_frame_cb)(void *ctx, int codec, const uint8_t *data, int len, int64_t pts_us, int is_keyframe);
typedef void (*tb_audio_frame_cb)(void *ctx, const uint8_t *opus_data, int len, int64_t pts_us);

typedef struct tb_callbacks {
    void *ctx;
    tb_json_cb on_node_status;
    tb_string_cb on_auth_url;
    tb_json_cb on_session_state;
    tb_json_cb on_session_stats;
    tb_json_cb on_control_event;
    tb_video_frame_cb on_video_frame;
    tb_audio_frame_cb on_audio_frame;
    tb_string_cb on_log;
} tb_callbacks_t;

#ifdef __cplusplus
}
#endif

#endif /* TAILBRIDGE_TYPES_H */
