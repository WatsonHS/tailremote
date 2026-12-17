use std::ffi::{CStr, CString};
use std::net::Ipv4Addr;
use std::os::raw::{c_char, c_int, c_void};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::slice;

use tailcore_proto::{
    DataChannelKind, FecMode, NetworkProfile, TransportMode, TransportStats, VideoCodec,
    VideoFrameInput,
};
use tailcore_webrtc::{PunchHint, SessionCallbacks, SessionConfig, TailCoreSession};

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TailcoreMode {
    WebRtc = 0,
    Quic = 1,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TailcoreCodec {
    Auto = 0,
    H264 = 1,
    H265 = 2,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TailcoreFecMode {
    Off = 0,
    Adaptive = 1,
    ForceFlex = 2,
    ForceUlp = 3,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TailcoreNetHint {
    Auto = 0,
    Lan = 1,
    Wan = 2,
    Cellular = 3,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TailcoreDcKind {
    Reliable = 0,
    Unreliable = 1,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct TailcoreCallbacks {
    pub user_data: *mut c_void,
    pub on_connected: Option<extern "C" fn(*mut c_void)>,
    pub on_disconnected: Option<extern "C" fn(*mut c_void, c_int)>,
    pub on_keyframe_request: Option<extern "C" fn(*mut c_void)>,
    pub on_target_bitrate: Option<extern "C" fn(*mut c_void, u64, u32)>,
    pub on_dc_open: Option<extern "C" fn(*mut c_void, *const c_char)>,
    pub on_dc_message:
        Option<extern "C" fn(*mut c_void, *const c_char, *const u8, usize, c_int)>,
}

#[repr(C)]
pub struct TailcoreConfig {
    pub mode: TailcoreMode,
    pub codec_pref: TailcoreCodec,
    pub fec_mode: TailcoreFecMode,
    pub net_hint: TailcoreNetHint,
    pub tailscale_only: c_int,

    pub min_bitrate_bps: u64,
    pub max_bitrate_bps: u64,
    pub initial_bitrate_bps: u64,
    pub target_fps: u32,
    pub mtu: u16,

    pub pacing_burst_bytes: u32,
    pub fec_max_overhead_pct: u32,

    pub host_ips: *const *const c_char,
    pub host_ip_count: usize,

    pub callbacks: TailcoreCallbacks,
}

#[repr(C)]
pub struct TailcoreVideoFrame {
    pub data: *const u8,
    pub len: usize,
    pub vps: *const u8,
    pub vps_len: usize,
    pub sps: *const u8,
    pub sps_len: usize,
    pub pps: *const u8,
    pub pps_len: usize,
    pub rtp_timestamp: u32,
    pub capture_time_us: u64,
    pub is_keyframe: c_int,
    pub is_avcc: c_int,
    pub codec: TailcoreCodec,
}

#[repr(C)]
pub struct TailcoreStats {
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
    pub connected: c_int,
    pub has_audio: c_int,
    pub negotiated_codec: TailcoreCodec,
    pub net_profile: TailcoreNetHint,
    pub negotiated_profile_level_id: [c_char; 16],
    pub negotiated_fmtp: [c_char; 128],
}

pub struct TailcoreSessionHandle {
    inner: TailCoreSession,
}

#[derive(Clone, Copy)]
struct SendPtr(*mut c_void);
unsafe impl Send for SendPtr {}
unsafe impl Sync for SendPtr {}

impl SendPtr {
    #[inline]
    fn as_ptr(self) -> *mut c_void {
        self.0
    }
}

fn map_codec(c: TailcoreCodec) -> VideoCodec {
    match c {
        TailcoreCodec::Auto => VideoCodec::Auto,
        TailcoreCodec::H264 => VideoCodec::H264,
        TailcoreCodec::H265 => VideoCodec::H265,
    }
}

fn unmap_codec(c: VideoCodec) -> TailcoreCodec {
    match c {
        VideoCodec::Auto => TailcoreCodec::Auto,
        VideoCodec::H264 => TailcoreCodec::H264,
        VideoCodec::H265 => TailcoreCodec::H265,
    }
}

fn map_fec_mode(m: TailcoreFecMode) -> FecMode {
    match m {
        TailcoreFecMode::Off => FecMode::Off,
        TailcoreFecMode::Adaptive => FecMode::Adaptive,
        TailcoreFecMode::ForceFlex => FecMode::ForceFlex,
        TailcoreFecMode::ForceUlp => FecMode::ForceUlp,
    }
}

fn map_net_hint(h: TailcoreNetHint) -> NetworkProfile {
    match h {
        TailcoreNetHint::Auto => NetworkProfile::Auto,
        TailcoreNetHint::Lan => NetworkProfile::Lan,
        TailcoreNetHint::Wan => NetworkProfile::Wan,
        TailcoreNetHint::Cellular => NetworkProfile::Cellular,
    }
}

fn unmap_net_profile(p: NetworkProfile) -> TailcoreNetHint {
    match p {
        NetworkProfile::Auto => TailcoreNetHint::Auto,
        NetworkProfile::Lan => TailcoreNetHint::Lan,
        NetworkProfile::Wan => TailcoreNetHint::Wan,
        NetworkProfile::Cellular => TailcoreNetHint::Cellular,
    }
}

fn copy_cstr_into<const N: usize>(src: &str, dst: &mut [c_char; N]) {
    dst.fill(0);
    let bytes = src.as_bytes();
    let n = bytes.len().min(N.saturating_sub(1));
    for (i, &b) in bytes[..n].iter().enumerate() {
        dst[i] = b as c_char;
    }
}

fn write_answer_buf(answer: &str, buf: *mut c_char, cap: usize) -> c_int {
    if buf.is_null() || cap == 0 {
        return -1;
    }
    let bytes = answer.as_bytes();
    if bytes.len() + 1 > cap {
        return -2;
    }
    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), buf as *mut u8, bytes.len());
        *buf.add(bytes.len()) = 0;
    }
    bytes.len() as c_int
}

fn fill_stats(src: &TransportStats, dst: &mut TailcoreStats) {
    dst.rtt_ms = src.rtt_ms;
    dst.jitter_ms = src.jitter_ms;
    dst.loss_rate = src.loss_rate;
    dst.available_outgoing_bitrate_bps = src.available_outgoing_bitrate_bps;
    dst.target_bitrate_bps = src.target_bitrate_bps;
    dst.pacing_bitrate_bps = src.pacing_bitrate_bps;
    dst.fec_bitrate_bps = src.fec_bitrate_bps;
    dst.fec_overhead_pct = src.fec_overhead_pct;
    dst.fec_packets_sent = src.fec_packets_sent;
    dst.fec_recovered_est = src.fec_recovered_est;
    dst.video_packets_sent = src.video_packets_sent;
    dst.video_bytes_sent = src.video_bytes_sent;
    dst.retransmitted_bytes_sent = src.retransmitted_bytes_sent;
    dst.audio_packets_sent = src.audio_packets_sent;
    dst.audio_bytes_sent = src.audio_bytes_sent;
    dst.rtx_packets_sent = src.rtx_packets_sent;
    dst.nack_count = src.nack_count;
    dst.pli_count = src.pli_count;
    dst.fir_count = src.fir_count;
    dst.rtcp_rr_received = src.rtcp_rr_received;
    dst.frames_dropped_pacer = src.frames_dropped_pacer;
    dst.pacer_queue_depth = src.pacer_queue_depth;
    dst.connected = if src.connected { 1 } else { 0 };
    dst.has_audio = if src.has_audio { 1 } else { 0 };
    dst.negotiated_codec = unmap_codec(src.negotiated_codec);
    dst.net_profile = unmap_net_profile(src.net_profile);
    copy_cstr_into(
        &src.negotiated_profile_level_id,
        &mut dst.negotiated_profile_level_id,
    );
    copy_cstr_into(&src.negotiated_fmtp, &mut dst.negotiated_fmtp);
}

#[no_mangle]
pub extern "C" fn tailcore_create(cfg: *const TailcoreConfig) -> *mut TailcoreSessionHandle {
    catch_unwind(AssertUnwindSafe(|| {
        if cfg.is_null() {
            return std::ptr::null_mut();
        }
        let c = unsafe { &*cfg };

        let mut host_ips = Vec::new();
        if !c.host_ips.is_null() && c.host_ip_count > 0 {
            let ptrs = unsafe { slice::from_raw_parts(c.host_ips, c.host_ip_count) };
            for &p in ptrs {
                if !p.is_null() {
                    if let Ok(s) = unsafe { CStr::from_ptr(p) }.to_str() {
                        if !s.is_empty() {
                            host_ips.push(s.to_string());
                        }
                    }
                }
            }
        }

        let scfg = SessionConfig {
            mode: match c.mode {
                TailcoreMode::WebRtc => TransportMode::WebRtc,
                TailcoreMode::Quic => TransportMode::Quic,
            },
            codec_pref: map_codec(c.codec_pref),
            fec_mode: map_fec_mode(c.fec_mode),
            net_hint: map_net_hint(c.net_hint),
            tailscale_only: c.tailscale_only != 0,
            min_bitrate_bps: if c.min_bitrate_bps > 0 {
                c.min_bitrate_bps
            } else {
                300_000
            },
            max_bitrate_bps: if c.max_bitrate_bps > 0 {
                c.max_bitrate_bps
            } else {
                30_000_000
            },
            initial_bitrate_bps: if c.initial_bitrate_bps > 0 {
                c.initial_bitrate_bps
            } else {
                6_000_000
            },
            target_fps: if c.target_fps > 0 { c.target_fps } else { 60 },
            mtu: c.mtu,
            pacing_burst_bytes: c.pacing_burst_bytes,
            fec_max_overhead_pct: c.fec_max_overhead_pct,
            host_ips,
        };

        let ud = SendPtr(c.callbacks.user_data);
        let cbs = SessionCallbacks {
            on_connected: c.callbacks.on_connected.map(|f| {
                let b: Box<dyn Fn() + Send + Sync> = Box::new(move || f(ud.as_ptr()));
                b
            }),
            on_disconnected: c.callbacks.on_disconnected.map(|f| {
                let b: Box<dyn Fn(i32) + Send + Sync> = Box::new(move |reason| f(ud.as_ptr(), reason));
                b
            }),
            on_keyframe_request: c.callbacks.on_keyframe_request.map(|f| {
                let b: Box<dyn Fn() + Send + Sync> = Box::new(move || f(ud.as_ptr()));
                b
            }),
            on_target_bitrate: c.callbacks.on_target_bitrate.map(|f| {
                let b: Box<dyn Fn(u64, u32) + Send + Sync> =
                    Box::new(move |bps, fec| f(ud.as_ptr(), bps, fec));
                b
            }),
            on_dc_open: c.callbacks.on_dc_open.map(|f| {
                let b: Box<dyn Fn(&str) + Send + Sync> = Box::new(move |label| {
                    if let Ok(cs) = CString::new(label) {
                        f(ud.as_ptr(), cs.as_ptr());
                    }
                });
                b
            }),
            on_dc_message: c.callbacks.on_dc_message.map(|f| {
                let b: Box<dyn Fn(&str, &[u8], bool) + Send + Sync> =
                    Box::new(move |label, data, is_bin| {
                        if let Ok(cs) = CString::new(label) {
                            f(
                                ud.as_ptr(),
                                cs.as_ptr(),
                                data.as_ptr(),
                                data.len(),
                                if is_bin { 1 } else { 0 },
                            );
                        }
                    });
                b
            }),
        };

        match TailCoreSession::new(scfg, cbs) {
            Ok(inner) => Box::into_raw(Box::new(TailcoreSessionHandle { inner })),
            Err(_) => std::ptr::null_mut(),
        }
    }))
    .unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub extern "C" fn tailcore_destroy(s: *mut TailcoreSessionHandle) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if s.is_null() {
            return;
        }
        let boxed = unsafe { Box::from_raw(s) };
        boxed.inner.shutdown();
        drop(boxed);
    }));
}

#[no_mangle]
pub extern "C" fn tailcore_negotiate_offer(
    s: *mut TailcoreSessionHandle,
    offer_sdp: *const c_char,
    answer_buf: *mut c_char,
    answer_cap: usize,
) -> c_int {
    catch_unwind(AssertUnwindSafe(|| {
        if s.is_null() || offer_sdp.is_null() || answer_buf.is_null() || answer_cap == 0 {
            return -1;
        }
        let handle = unsafe { &*s };
        let Ok(offer) = unsafe { CStr::from_ptr(offer_sdp) }.to_str() else {
            return -1;
        };
        match handle.inner.negotiate_offer(offer.to_string()) {
            Ok(answer) => write_answer_buf(&answer, answer_buf, answer_cap),
            Err(_) => -1,
        }
    }))
    .unwrap_or(-1)
}

#[no_mangle]
pub extern "C" fn tailcore_renegotiate_offer(
    s: *mut TailcoreSessionHandle,
    offer_sdp: *const c_char,
    answer_buf: *mut c_char,
    answer_cap: usize,
) -> c_int {
    catch_unwind(AssertUnwindSafe(|| {
        if s.is_null() || offer_sdp.is_null() || answer_buf.is_null() || answer_cap == 0 {
            return -1;
        }
        let handle = unsafe { &*s };
        let Ok(offer) = unsafe { CStr::from_ptr(offer_sdp) }.to_str() else {
            return -1;
        };
        match handle.inner.renegotiate_offer(offer.to_string()) {
            Ok(answer) => write_answer_buf(&answer, answer_buf, answer_cap),
            Err(_) => -1,
        }
    }))
    .unwrap_or(-1)
}

#[no_mangle]
pub extern "C" fn tailcore_send_video(
    s: *mut TailcoreSessionHandle,
    frame: *const TailcoreVideoFrame,
) -> c_int {
    catch_unwind(AssertUnwindSafe(|| {
        if s.is_null() || frame.is_null() {
            return -1;
        }
        let handle = unsafe { &*s };
        let f = unsafe { &*frame };
        if f.data.is_null() || f.len == 0 {
            return -1;
        }
        let data = unsafe { slice::from_raw_parts(f.data, f.len) }.to_vec();
        let vps = if !f.vps.is_null() && f.vps_len > 0 {
            Some(unsafe { slice::from_raw_parts(f.vps, f.vps_len) }.to_vec())
        } else {
            None
        };
        let sps = if !f.sps.is_null() && f.sps_len > 0 {
            Some(unsafe { slice::from_raw_parts(f.sps, f.sps_len) }.to_vec())
        } else {
            None
        };
        let pps = if !f.pps.is_null() && f.pps_len > 0 {
            Some(unsafe { slice::from_raw_parts(f.pps, f.pps_len) }.to_vec())
        } else {
            None
        };

        let input = VideoFrameInput {
            data,
            vps,
            sps,
            pps,
            rtp_timestamp: f.rtp_timestamp,
            capture_time_us: f.capture_time_us,
            is_keyframe: f.is_keyframe != 0,
            is_avcc: f.is_avcc != 0,
            codec: map_codec(f.codec),
        };
        match handle.inner.send_video(input) {
            Ok(()) => 0,
            Err(_) => -1,
        }
    }))
    .unwrap_or(-1)
}

#[no_mangle]
pub extern "C" fn tailcore_send_audio(
    s: *mut TailcoreSessionHandle,
    opus_data: *const u8,
    len: usize,
    rtp_ts: u32,
) -> c_int {
    catch_unwind(AssertUnwindSafe(|| {
        if s.is_null() || opus_data.is_null() || len == 0 {
            return -1;
        }
        let handle = unsafe { &*s };
        let data = unsafe { slice::from_raw_parts(opus_data, len) };
        match handle.inner.send_audio(data, rtp_ts) {
            Ok(()) => 0,
            Err(_) => -1,
        }
    }))
    .unwrap_or(-1)
}

#[no_mangle]
pub extern "C" fn tailcore_send_dc(
    s: *mut TailcoreSessionHandle,
    kind: TailcoreDcKind,
    data: *const u8,
    len: usize,
    is_binary: c_int,
) -> c_int {
    catch_unwind(AssertUnwindSafe(|| {
        if s.is_null() || (data.is_null() && len > 0) {
            return -1;
        }
        let handle = unsafe { &*s };
        let slice_data = if len == 0 {
            &[]
        } else {
            unsafe { slice::from_raw_parts(data, len) }
        };
        let dc_kind = match kind {
            TailcoreDcKind::Reliable => DataChannelKind::Reliable,
            TailcoreDcKind::Unreliable => DataChannelKind::Unreliable,
        };
        match handle.inner.send_dc(dc_kind, slice_data, is_binary != 0) {
            Ok(()) => 0,
            Err(_) => -1,
        }
    }))
    .unwrap_or(-1)
}

#[no_mangle]
pub extern "C" fn tailcore_update_stream(
    s: *mut TailcoreSessionHandle,
    max_bps: u64,
    fps: u32,
    hint: TailcoreNetHint,
) -> c_int {
    catch_unwind(AssertUnwindSafe(|| {
        if s.is_null() {
            return -1;
        }
        let handle = unsafe { &*s };
        match handle.inner.update_stream(max_bps, fps, map_net_hint(hint)) {
            Ok(()) => 0,
            Err(_) => -1,
        }
    }))
    .unwrap_or(-1)
}

#[no_mangle]
pub extern "C" fn tailcore_set_fixed_bitrate(
    s: *mut TailcoreSessionHandle,
    fixed_bps: u64,
) -> c_int {
    catch_unwind(AssertUnwindSafe(|| {
        if s.is_null() {
            return -1;
        }
        let handle = unsafe { &*s };
        let opt = if fixed_bps > 0 { Some(fixed_bps) } else { None };
        match handle.inner.set_fixed_bitrate(opt) {
            Ok(()) => 0,
            Err(_) => -1,
        }
    }))
    .unwrap_or(-1)
}

#[no_mangle]
pub extern "C" fn tailcore_get_stats(
    s: *mut TailcoreSessionHandle,
    out: *mut TailcoreStats,
) -> c_int {
    catch_unwind(AssertUnwindSafe(|| {
        if s.is_null() || out.is_null() {
            return -1;
        }
        let handle = unsafe { &*s };
        let stats = handle.inner.stats();
        let out_ref = unsafe { &mut *out };
        fill_stats(&stats, out_ref);
        0
    }))
    .unwrap_or(-1)
}

#[repr(C)]
pub struct TailcoreNatInfo {
    pub public_ip: [c_char; 46],
    pub base_port: u16,
    pub stride: i32,
    pub is_symmetric: c_int,
    pub valid: c_int,
}

#[no_mangle]
pub extern "C" fn tailcore_get_nat_info(
    s: *mut TailcoreSessionHandle,
    out: *mut TailcoreNatInfo,
) -> c_int {
    catch_unwind(AssertUnwindSafe(|| {
        if s.is_null() || out.is_null() {
            return -1;
        }
        let handle = unsafe { &*s };
        let out_ref = unsafe { &mut *out };
        out_ref.public_ip.fill(0);
        out_ref.base_port = 0;
        out_ref.stride = 0;
        out_ref.is_symmetric = 0;
        out_ref.valid = 0;
        if let Some(info) = handle.inner.nat_info() {
            let ip_str = info.public_ip.to_string();
            copy_cstr_into(&ip_str, &mut out_ref.public_ip);
            out_ref.base_port = info.base_port;
            out_ref.stride = info.stride;
            out_ref.is_symmetric = if info.is_symmetric { 1 } else { 0 };
            out_ref.valid = 1;
        }
        0
    }))
    .unwrap_or(-1)
}

#[no_mangle]
pub extern "C" fn tailcore_start_symmetric_punch(
    s: *mut TailcoreSessionHandle,
    public_ip: *const c_char,
    base_port: u16,
    stride: i32,
    is_symmetric: c_int,
) -> c_int {
    catch_unwind(AssertUnwindSafe(|| {
        if s.is_null() || public_ip.is_null() || base_port == 0 {
            return -1;
        }
        let Ok(ip_str) = (unsafe { CStr::from_ptr(public_ip) }).to_str() else {
            return -1;
        };
        let Ok(v4) = ip_str.trim().parse::<Ipv4Addr>() else {
            return -1;
        };
        let handle = unsafe { &*s };
        match handle.inner.start_symmetric_punch(PunchHint {
            public_ip: v4,
            base_port,
            stride,
            is_symmetric: is_symmetric != 0,
        }) {
            Ok(()) => 0,
            Err(_) => -1,
        }
    }))
    .unwrap_or(-1)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_ffi_create_stats_destroy() {
        let cfg = TailcoreConfig {
            mode: TailcoreMode::WebRtc,
            codec_pref: TailcoreCodec::Auto,
            fec_mode: TailcoreFecMode::Adaptive,
            net_hint: TailcoreNetHint::Auto,
            tailscale_only: 0,
            min_bitrate_bps: 300_000,
            max_bitrate_bps: 20_000_000,
            initial_bitrate_bps: 6_000_000,
            target_fps: 60,
            mtu: 1140,
            pacing_burst_bytes: 0,
            fec_max_overhead_pct: 30,
            host_ips: std::ptr::null(),
            host_ip_count: 0,
            callbacks: TailcoreCallbacks {
                user_data: std::ptr::null_mut(),
                on_connected: None,
                on_disconnected: None,
                on_keyframe_request: None,
                on_target_bitrate: None,
                on_dc_open: None,
                on_dc_message: None,
            },
        };
        let handle = tailcore_create(&cfg);
        assert!(!handle.is_null());
        let mut st = unsafe { std::mem::zeroed::<TailcoreStats>() };
        assert_eq!(tailcore_get_stats(handle, &mut st), 0);
        assert_eq!(st.available_outgoing_bitrate_bps, 6_000_000);
        tailcore_destroy(handle);
    }
}
