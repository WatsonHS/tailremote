#ifndef TAILCORE_H
#define TAILCORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct tailcore_session tailcore_session_t;

typedef enum {
    TAILCORE_MODE_WEBRTC = 0,
    TAILCORE_MODE_QUIC   = 1,
} tailcore_mode_t;

typedef enum {
    TAILCORE_CODEC_AUTO = 0,
    TAILCORE_CODEC_H264 = 1,
    TAILCORE_CODEC_H265 = 2,
} tailcore_codec_t;

typedef enum {
    TAILCORE_FEC_OFF        = 0,
    TAILCORE_FEC_ADAPTIVE   = 1,
    TAILCORE_FEC_FORCE_FLEX = 2,
    TAILCORE_FEC_FORCE_ULP  = 3,
} tailcore_fec_mode_t;

typedef enum {
    TAILCORE_NET_AUTO     = 0,
    TAILCORE_NET_LAN      = 1,
    TAILCORE_NET_WAN      = 2,
    TAILCORE_NET_CELLULAR = 3,
} tailcore_net_hint_t;

typedef enum {
    TAILCORE_DC_RELIABLE   = 0,
    TAILCORE_DC_UNRELIABLE = 1,
} tailcore_dc_kind_t;

typedef struct {
    void *user_data;
    void (*on_connected)(void *ud);
    void (*on_disconnected)(void *ud, int reason);
    void (*on_keyframe_request)(void *ud);
    void (*on_target_bitrate)(void *ud, uint64_t video_bps, uint32_t fec_overhead_pct);
    void (*on_dc_open)(void *ud, const char *label);
    void (*on_dc_message)(void *ud, const char *label, const uint8_t *data, size_t len, int is_binary);
} tailcore_callbacks_t;

typedef struct {
    tailcore_mode_t     mode;
    tailcore_codec_t    codec_pref;
    tailcore_fec_mode_t fec_mode;
    tailcore_net_hint_t net_hint;
    int                 tailscale_only;

    uint64_t            min_bitrate_bps;
    uint64_t            max_bitrate_bps;
    uint64_t            initial_bitrate_bps;
    uint32_t            target_fps;
    uint16_t            mtu;

    uint32_t            pacing_burst_bytes;
    uint32_t            fec_max_overhead_pct;

    const char *const  *host_ips;
    size_t              host_ip_count;

    tailcore_callbacks_t callbacks;
} tailcore_config_t;

typedef struct {
    const uint8_t   *data;
    size_t           len;
    const uint8_t   *vps;
    size_t           vps_len;
    const uint8_t   *sps;
    size_t           sps_len;
    const uint8_t   *pps;
    size_t           pps_len;
    uint32_t         rtp_timestamp;
    uint64_t         capture_time_us;
    int              is_keyframe;
    int              is_avcc;
    tailcore_codec_t codec;
} tailcore_video_frame_t;

typedef struct {
    double              rtt_ms;
    double              jitter_ms;
    double              loss_rate;
    uint64_t            available_outgoing_bitrate_bps;
    uint64_t            target_bitrate_bps;
    uint64_t            pacing_bitrate_bps;
    uint64_t            fec_bitrate_bps;
    uint32_t            fec_overhead_pct;
    uint64_t            fec_packets_sent;
    uint64_t            fec_recovered_est;
    uint64_t            video_packets_sent;
    uint64_t            video_bytes_sent;
    uint64_t            retransmitted_bytes_sent;
    uint64_t            audio_packets_sent;
    uint64_t            audio_bytes_sent;
    uint64_t            rtx_packets_sent;
    uint64_t            nack_count;
    uint64_t            pli_count;
    uint64_t            fir_count;
    uint64_t            rtcp_rr_received;
    uint64_t            frames_dropped_pacer;
    uint32_t            pacer_queue_depth;
    int                 connected;
    int                 has_audio;
    tailcore_codec_t    negotiated_codec;
    tailcore_net_hint_t net_profile;
    char                negotiated_profile_level_id[16];
    char                negotiated_fmtp[128];
} tailcore_stats_t;

tailcore_session_t *tailcore_create(const tailcore_config_t *cfg);
void tailcore_destroy(tailcore_session_t *s);

int tailcore_negotiate_offer(
    tailcore_session_t *s,
    const char *offer_sdp,
    char *answer_buf,
    size_t answer_cap
);

int tailcore_renegotiate_offer(
    tailcore_session_t *s,
    const char *offer_sdp,
    char *answer_buf,
    size_t answer_cap
);

int tailcore_send_video(
    tailcore_session_t *s,
    const tailcore_video_frame_t *frame
);

int tailcore_send_audio(
    tailcore_session_t *s,
    const uint8_t *opus_data,
    size_t len,
    uint32_t rtp_ts
);

int tailcore_send_dc(
    tailcore_session_t *s,
    tailcore_dc_kind_t kind,
    const uint8_t *data,
    size_t len,
    int is_binary
);

int tailcore_update_stream(
    tailcore_session_t *s,
    uint64_t max_bps,
    uint32_t fps,
    tailcore_net_hint_t hint
);

int tailcore_set_fixed_bitrate(
    tailcore_session_t *s,
    uint64_t fixed_bps
);

int tailcore_get_stats(
    tailcore_session_t *s,
    tailcore_stats_t *out
);

typedef struct {
    char     public_ip[46];
    uint16_t base_port;
    int32_t  stride;
    int      is_symmetric;
    int      valid;
} tailcore_nat_info_t;

int tailcore_get_nat_info(
    tailcore_session_t *s,
    tailcore_nat_info_t *out
);

int tailcore_start_symmetric_punch(
    tailcore_session_t *s,
    const char *public_ip,
    uint16_t base_port,
    int32_t stride,
    int is_symmetric
);

#ifdef __cplusplus
}
#endif

#endif /* TAILCORE_H */
