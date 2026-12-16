pub mod nal;
pub mod packetizer;

use std::sync::Arc;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum TransportMode {
    #[default]
    WebRtc,
    Quic,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum VideoCodec {
    #[default]
    Auto,
    H264,
    H265,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum FecMode {
    Off,
    #[default]
    Adaptive,
    ForceFlex,
    ForceUlp,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum NetworkProfile {
    #[default]
    Auto,
    Lan,
    Wan,
    Cellular,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum DataChannelKind {
    #[default]
    Reliable,
    Unreliable,
}

#[derive(Debug, Clone)]
pub struct VideoFrameInput {
    pub data: Vec<u8>,
    pub vps: Option<Vec<u8>>,
    pub sps: Option<Vec<u8>>,
    pub pps: Option<Vec<u8>>,
    pub rtp_timestamp: u32,
    pub capture_time_us: u64,
    pub is_keyframe: bool,
    pub is_avcc: bool,
    pub codec: VideoCodec,
}

#[derive(Debug, Clone)]
pub struct RtpPayloadPacket {
    pub payload: Arc<[u8]>,
    pub rtp_timestamp: u32,
    pub marker: bool,
    pub is_keyframe: bool,
    pub frame_id: u64,
    pub packet_index: u16,
    pub frame_packet_count: u16,
}

#[derive(Debug, Clone, Default)]
pub struct TransportStats {
    pub rtt_ms: f64,
    pub jitter_ms: f64,
    pub loss_rate: f64,
    pub available_outgoing_bitrate_bps: u64,
    pub target_bitrate_bps: u64,
    pub pacing_bitrate_bps: u64,
    pub fec_bitrate_bps: u64,
    pub fec_overhead_pct: u32,
    pub fec_packets_sent: u64,
    pub fec_recovered_est: u64,
    pub video_packets_sent: u64,
    pub video_bytes_sent: u64,
    pub retransmitted_bytes_sent: u64,
    pub audio_packets_sent: u64,
    pub audio_bytes_sent: u64,
    pub rtx_packets_sent: u64,
    pub nack_count: u64,
    pub pli_count: u64,
    pub fir_count: u64,
    pub rtcp_rr_received: u64,
    pub frames_dropped_pacer: u64,
    pub pacer_queue_depth: u32,
    pub connected: bool,
    pub has_audio: bool,
    pub negotiated_codec: VideoCodec,
    pub net_profile: NetworkProfile,
    pub negotiated_profile_level_id: String,
    pub negotiated_fmtp: String,
}
