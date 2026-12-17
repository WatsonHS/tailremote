use std::collections::{HashMap, VecDeque};
use std::io::ErrorKind;
use std::net::{IpAddr, Ipv4Addr, SocketAddr, SocketAddrV4, UdpSocket};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use str0m::bwe::{Bitrate, BweKind};
use str0m::change::SdpOffer;
use str0m::channel::ChannelId;
use str0m::format::{Codec, FormatParams};
use str0m::media::{Frequency, Mid, Pt};
use str0m::net::{Protocol, Receive};
use str0m::rtp::{RtpWrite, SeqNo};
use str0m::{Candidate, Event, IceConnectionState, Input, Output, Rtc, RtcConfig};

use tailcore_bwe::{BweConfig, BweController, PacerConfig, PacketPriority, TokenBucketPacer};
use tailcore_fec::{
    encode_ulpfec_group, wrap_red_single, FecConfig, FecController, SourcePacketRef,
};
use tailcore_proto::packetizer::{packetize_video_frame, DEFAULT_MAX_RTP_PAYLOAD};
use tailcore_proto::{
    DataChannelKind, FecMode, NetworkProfile, TransportMode, TransportStats, VideoCodec,
    VideoFrameInput,
};

use crate::sdp_helper::{
    build_str0m_zeroed_video_ext_header, extract_fmtp_param, extract_sdp_attr, filter_host_ips,
    find_fmtp_for_pt, inspect_sdp, is_fake_ip_v4, is_link_local_v4, is_routable_physical_v4,
    is_tailscale_ip, prepare_offer_for_video_red, restore_answer_video_red_ulpfec,
    LinkLocalAliasTable,
};
use crate::stun::{
    bind_socket_to_ip_interface, build_binding_indication, is_binding_indication,
    make_transaction_id, plan_punch_ports, probe_stun_socket, NatInfo, PunchHint,
    DEFAULT_STUN_SERVERS,
};
use crate::waiter::WakePipe;

pub struct SessionCallbacks {
    pub on_connected: Option<Box<dyn Fn() + Send + Sync>>,
    pub on_disconnected: Option<Box<dyn Fn(i32) + Send + Sync>>,
    pub on_keyframe_request: Option<Box<dyn Fn() + Send + Sync>>,
    pub on_target_bitrate: Option<Box<dyn Fn(u64, u32) + Send + Sync>>,
    pub on_dc_open: Option<Box<dyn Fn(&str) + Send + Sync>>,
    pub on_dc_message: Option<Box<dyn Fn(&str, &[u8], bool) + Send + Sync>>,
}

impl Default for SessionCallbacks {
    fn default() -> Self {
        Self {
            on_connected: None,
            on_disconnected: None,
            on_keyframe_request: None,
            on_target_bitrate: None,
            on_dc_open: None,
            on_dc_message: None,
        }
    }
}

#[derive(Debug, Clone)]
pub struct SessionConfig {
    pub mode: TransportMode,
    pub codec_pref: VideoCodec,
    pub fec_mode: FecMode,
    pub net_hint: NetworkProfile,
    pub tailscale_only: bool,
    pub min_bitrate_bps: u64,
    pub max_bitrate_bps: u64,
    pub initial_bitrate_bps: u64,
    pub target_fps: u32,
    pub mtu: u16,
    pub pacing_burst_bytes: u32,
    pub fec_max_overhead_pct: u32,
    pub host_ips: Vec<String>,
}

impl Default for SessionConfig {
    fn default() -> Self {
        Self {
            mode: TransportMode::WebRtc,
            codec_pref: VideoCodec::Auto,
            fec_mode: FecMode::Adaptive,
            net_hint: NetworkProfile::Auto,
            tailscale_only: false,
            min_bitrate_bps: 300_000,
            max_bitrate_bps: 30_000_000,
            initial_bitrate_bps: 6_000_000,
            target_fps: 60,
            mtu: DEFAULT_MAX_RTP_PAYLOAD as u16,
            pacing_burst_bytes: 0,
            fec_max_overhead_pct: 30,
            host_ips: Vec::new(),
        }
    }
}

enum Command {
    NegotiateOffer {
        offer_sdp: String,
        reply: mpsc::Sender<Result<String, String>>,
    },
    RenegotiateOffer {
        offer_sdp: String,
        reply: mpsc::Sender<Result<String, String>>,
    },
    SendVideo(VideoFrameInput),
    SendAudio {
        data: Arc<[u8]>,
        rtp_timestamp: u32,
    },
    SendDc {
        kind: DataChannelKind,
        data: Vec<u8>,
        is_binary: bool,
    },
    UpdateStream {
        max_bps: u64,
        fps: u32,
        hint: NetworkProfile,
    },
    SetFixedBitrate(Option<u64>),
    StartPunch(PunchHint),
    Shutdown,
}

struct SharedState {
    commands: Mutex<VecDeque<Command>>,
    stats: Mutex<TransportStats>,
    nat_info: Mutex<Option<NatInfo>>,
    closed: AtomicBool,
    wake: WakePipe,
}

impl SharedState {
    fn push_command(&self, cmd: Command) -> bool {
        if self.closed.load(Ordering::Acquire) {
            return false;
        }
        if let Ok(mut q) = self.commands.lock() {
            // Keep video queue bounded if producer outpaces I/O wakeups.
            if matches!(cmd, Command::SendVideo(_)) && q.len() > 64 {
                if let Some(pos) = q.iter().position(|c| {
                    matches!(c, Command::SendVideo(f) if !f.is_keyframe)
                }) {
                    q.remove(pos);
                }
            }
            q.push_back(cmd);
        }
        self.wake.wake();
        true
    }
}

pub struct TailCoreSession {
    shared: Arc<SharedState>,
    io_thread: Mutex<Option<JoinHandle<()>>>,
}

impl TailCoreSession {
    pub fn new(config: SessionConfig, callbacks: SessionCallbacks) -> Result<Self, String> {
        let wake = WakePipe::new().map_err(|e| format!("wake pipe failed: {e}"))?;
        let mut init_stats = TransportStats::default();
        init_stats.available_outgoing_bitrate_bps = config
            .initial_bitrate_bps
            .clamp(config.min_bitrate_bps.max(300_000), config.max_bitrate_bps.max(300_000));
        init_stats.target_bitrate_bps = init_stats.available_outgoing_bitrate_bps;
        init_stats.net_profile = config.net_hint;

        let shared = Arc::new(SharedState {
            commands: Mutex::new(VecDeque::with_capacity(64)),
            stats: Mutex::new(init_stats),
            nat_info: Mutex::new(None),
            closed: AtomicBool::new(false),
            wake,
        });

        let thread_shared = Arc::clone(&shared);
        let handle = thread::Builder::new()
            .name("tailcore-io".to_string())
            .spawn(move || {
                let mut runner = IoRunner::new(config, callbacks, thread_shared);
                runner.run();
            })
            .map_err(|e| format!("spawn tailcore-io failed: {e}"))?;

        Ok(Self {
            shared,
            io_thread: Mutex::new(Some(handle)),
        })
    }

    pub fn negotiate_offer(&self, offer_sdp: String) -> Result<String, String> {
        let (tx, rx) = mpsc::channel();
        if !self.shared.push_command(Command::NegotiateOffer {
            offer_sdp,
            reply: tx,
        }) {
            return Err("session closed".to_string());
        }
        rx.recv_timeout(Duration::from_secs(10))
            .map_err(|e| format!("negotiate_offer failed: {e}"))?
    }

    pub fn renegotiate_offer(&self, offer_sdp: String) -> Result<String, String> {
        let (tx, rx) = mpsc::channel();
        if !self.shared.push_command(Command::RenegotiateOffer {
            offer_sdp,
            reply: tx,
        }) {
            return Err("session closed".to_string());
        }
        rx.recv_timeout(Duration::from_secs(10))
            .map_err(|e| format!("renegotiate_offer failed: {e}"))?
    }

    pub fn send_video(&self, frame: VideoFrameInput) -> Result<(), String> {
        if self.shared.push_command(Command::SendVideo(frame)) {
            Ok(())
        } else {
            Err("session closed".to_string())
        }
    }

    pub fn send_audio(&self, opus_data: &[u8], rtp_timestamp: u32) -> Result<(), String> {
        if opus_data.is_empty() {
            return Ok(());
        }
        let data: Arc<[u8]> = Arc::from(opus_data);
        if self.shared.push_command(Command::SendAudio {
            data,
            rtp_timestamp,
        }) {
            Ok(())
        } else {
            Err("session closed".to_string())
        }
    }

    pub fn send_dc(
        &self,
        kind: DataChannelKind,
        data: &[u8],
        is_binary: bool,
    ) -> Result<(), String> {
        if self.shared.push_command(Command::SendDc {
            kind,
            data: data.to_vec(),
            is_binary,
        }) {
            Ok(())
        } else {
            Err("session closed".to_string())
        }
    }

    pub fn update_stream(&self, max_bps: u64, fps: u32, hint: NetworkProfile) -> Result<(), String> {
        if self.shared.push_command(Command::UpdateStream {
            max_bps,
            fps,
            hint,
        }) {
            Ok(())
        } else {
            Err("session closed".to_string())
        }
    }

    pub fn set_fixed_bitrate(&self, fixed_bps: Option<u64>) -> Result<(), String> {
        if self.shared.push_command(Command::SetFixedBitrate(fixed_bps)) {
            Ok(())
        } else {
            Err("session closed".to_string())
        }
    }

    pub fn stats(&self) -> TransportStats {
        self.shared
            .stats
            .lock()
            .map(|s| s.clone())
            .unwrap_or_default()
    }

    pub fn nat_info(&self) -> Option<NatInfo> {
        self.shared.nat_info.lock().ok().and_then(|g| *g)
    }

    pub fn start_symmetric_punch(&self, hint: PunchHint) -> Result<(), String> {
        if self.shared.push_command(Command::StartPunch(hint)) {
            Ok(())
        } else {
            Err("session closed".to_string())
        }
    }

    pub fn shutdown(&self) {
        if !self.shared.closed.swap(true, Ordering::AcqRel) {
            if let Ok(mut q) = self.shared.commands.lock() {
                q.push_back(Command::Shutdown);
            }
            self.shared.wake.wake();
        }
        if let Ok(mut guard) = self.io_thread.lock() {
            if let Some(handle) = guard.take() {
                let _ = handle.join();
            }
        }
    }
}

impl Drop for TailCoreSession {
    fn drop(&mut self) {
        self.shutdown();
    }
}

struct BoundSocket {
    socket: UdpSocket,
    local_addr: SocketAddr,
    ice_addr: SocketAddr,
    srflx_addr: Option<SocketAddr>,
}

struct PunchState {
    target_ip: Ipv4Addr,
    ports: Vec<u16>,
    cursor: usize,
    next_send_at: Instant,
    interval: Duration,
    source_idx: usize,
    seq: u64,
}

struct ProtectedVideoPacket {
    seq_no: u16,
    timestamp: u32,
    payload_type: u8,
    marker: bool,
    has_extension: bool,
    /// `[zeroed_ext_header..., raw_media_payload...]` matching libwebrtc `ZeroMutableExtensions()`.
    after_rtp12: Vec<u8>,
}

struct IoRunner {
    config: SessionConfig,
    callbacks: SessionCallbacks,
    shared: Arc<SharedState>,

    sockets: Vec<BoundSocket>,
    ll_aliases: LinkLocalAliasTable,
    punches: Vec<PunchState>,
    rtc: Option<Rtc>,

    bwe: BweController,
    pacer: TokenBucketPacer,
    fec: FecController,

    negotiated: bool,
    connected: bool,
    disconnected_notified: bool,

    video_mid: Option<Mid>,
    video_pt: Option<Pt>,
    video_red_pt: Option<Pt>,
    video_ulpfec_pt: Option<u8>,
    video_has_rtx: bool,
    video_zeroed_ext_header: Vec<u8>,
    video_zeroed_ext_header_no_mid: Vec<u8>,
    remote_acked_video_ssrc: bool,
    fec_frame_active: bool,
    fec_frame_is_keyframe: bool,
    fec_frame_packets: Vec<ProtectedVideoPacket>,
    video_codec: VideoCodec,
    video_seq: u64,
    video_frame_counter: u64,
    video_profile_level_id: String,
    video_fmtp: String,
    awaiting_keyframe_after_drop: bool,

    audio_mid: Option<Mid>,
    audio_pt: Option<Pt>,
    audio_seq: u64,

    dc_labels: HashMap<ChannelId, String>,
    reliable_dc: Option<ChannelId>,
    unreliable_dc: Option<ChannelId>,
    pending_unreliable_dc: VecDeque<(Vec<u8>, bool)>,
    pending_reliable_dc: VecDeque<(Vec<u8>, bool)>,

    remote_ice_ufrag: String,
    remote_ice_pwd: String,
    ice_restarting_until: Option<Instant>,

    target_fps: u32,
    last_reported_bitrate: (u64, u32),
    last_inbound_udp_at: Option<Instant>,
    connected_at: Option<Instant>,
    last_stun_responses: u64,

    // Active allocation-probe state: adapts str0m's desired_bitrate so recovered capacity
    // (e.g. 5G leaving a dead zone or 2->10 Mbps step-up) is discovered within ~2s via real
    // TWCC probes instead of waiting 15s for str0m's stagnant probe timer.
    current_str0m_desired_bps: u64,
    last_bwe_raw_bps: u64,
    last_bwe_decrease_at: Option<Instant>,
    last_alloc_probe_at: Option<Instant>,

    // Counters for stats snapshot
    video_packets_sent: u64,
    video_bytes_sent: u64,
    fec_packets_sent: u64,
    audio_packets_sent: u64,
    audio_bytes_sent: u64,
    str0m_video_bytes_total: u64,
    str0m_video_packets_total: u64,
    nack_count: u64,
    pli_count: u64,
    fir_count: u64,
    rtcp_rr_received: u64,
    last_rr_max_seq: Option<u64>,
    last_rr_packets_lost: u64,
    last_stats_publish: Instant,
}

impl IoRunner {
    const ABRUPT_DISCONNECT_SILENCE: Duration = Duration::from_millis(7500);

    fn new(config: SessionConfig, callbacks: SessionCallbacks, shared: Arc<SharedState>) -> Self {
        let now = Instant::now();
        let min_bps = config.min_bitrate_bps.max(300_000);
        let max_bps = config.max_bitrate_bps.max(min_bps);
        let init_bps = config.initial_bitrate_bps.clamp(min_bps, max_bps);
        let target_fps = config.target_fps.clamp(1, 240);

        let bwe = BweController::new(BweConfig {
            min_bitrate_bps: min_bps,
            max_bitrate_bps: max_bps,
            initial_bitrate_bps: init_bps,
            net_hint: config.net_hint,
            custom_burst_bytes: config.pacing_burst_bytes as usize,
        });
        let initial_dec = bwe.decision(now);
        let pacer = TokenBucketPacer::new(
            PacerConfig {
                pacing_bps: initial_dec.pacing_bps,
                target_fps,
                profile: bwe.profile_params(),
            },
            now,
        );
        let fec = FecController::new(FecConfig {
            mode: config.fec_mode,
            max_overhead_pct: config.fec_max_overhead_pct.min(50),
            peer_supports_flexfec: false,
            peer_supports_ulpfec: false,
        });

        Self {
            config,
            callbacks,
            shared,
            sockets: Vec::new(),
            ll_aliases: LinkLocalAliasTable::default(),
            punches: Vec::new(),
            rtc: None,
            bwe,
            pacer,
            fec,
            negotiated: false,
            connected: false,
            disconnected_notified: false,
            video_mid: None,
            video_pt: None,
            video_red_pt: None,
            video_ulpfec_pt: None,
            video_has_rtx: false,
            video_zeroed_ext_header: Vec::new(),
            video_zeroed_ext_header_no_mid: Vec::new(),
            remote_acked_video_ssrc: false,
            fec_frame_active: false,
            fec_frame_is_keyframe: false,
            fec_frame_packets: Vec::with_capacity(48),
            video_codec: VideoCodec::H264,
            video_seq: 1,
            video_frame_counter: 0,
            video_profile_level_id: String::new(),
            video_fmtp: String::new(),
            awaiting_keyframe_after_drop: false,
            audio_mid: None,
            audio_pt: None,
            audio_seq: 1,
            dc_labels: HashMap::new(),
            reliable_dc: None,
            unreliable_dc: None,
            pending_unreliable_dc: VecDeque::new(),
            pending_reliable_dc: VecDeque::new(),
            remote_ice_ufrag: String::new(),
            remote_ice_pwd: String::new(),
            ice_restarting_until: None,
            target_fps,
            last_reported_bitrate: (0, 0),
            last_inbound_udp_at: None,
            connected_at: None,
            last_stun_responses: 0,
            current_str0m_desired_bps: max_bps,
            last_bwe_raw_bps: init_bps,
            last_bwe_decrease_at: None,
            last_alloc_probe_at: None,
            video_packets_sent: 0,
            video_bytes_sent: 0,
            fec_packets_sent: 0,
            audio_packets_sent: 0,
            audio_bytes_sent: 0,
            str0m_video_bytes_total: 0,
            str0m_video_packets_total: 0,
            nack_count: 0,
            pli_count: 0,
            fir_count: 0,
            rtcp_rr_received: 0,
            last_rr_max_seq: None,
            last_rr_packets_lost: 0,
            last_stats_publish: now,
        }
    }

    fn run(&mut self) {
        let mut recv_buf = vec![0u8; 2048];
        let mut next_rtc_timeout: Option<Instant> = None;

        loop {
            // 1. Drain commands from caller threads.
            if self.process_commands(&mut next_rtc_timeout) {
                break;
            }

            let now = Instant::now();

            // 2. Drain any pending pacer packets into str0m (and drain str0m output after each).
            self.drain_pacer(now, &mut next_rtc_timeout);

            // 3. Flush queued backpressured DataChannel messages.
            self.flush_pending_dc(&mut next_rtc_timeout);

            // 4. Advance str0m timers while immediately due (prevents 1-packet-per-poll-syscall
            //    latency and keeps str0m LeakyBucketPacer + BWE probes microsecond-accurate).
            for _ in 0..64 {
                let tick_now = Instant::now();
                let Some(deadline) = next_rtc_timeout else {
                    break;
                };
                if tick_now < deadline {
                    break;
                }
                let ok = if let Some(rtc) = self.rtc.as_mut() {
                    rtc.is_alive() && rtc.handle_input(Input::Timeout(tick_now)).is_ok()
                } else {
                    false
                };
                if !ok {
                    break;
                }
                next_rtc_timeout = self.drain_rtc_output();
            }

            // 5. Abrupt disconnect liveness guard (fast teardown when UDP dies, zero false
            //    disconnect on idle static screen because STUN consent / RTCP RR keep arriving).
            self.check_abrupt_disconnect(now);

            // 5a. Advance low-rate coordinated NAT hole-punching (if active).
            self.tick_punch(now);

            // 5b. Active recovery allocation-probe scheduler: if bandwidth dropped earlier and
            //     the link is now clean & active, nudge str0m's desired_bitrate upward to emit
            //     a genuine TWCC allocation probe.
            self.maybe_schedule_recovery_probe(now, &mut next_rtc_timeout);

            // 6. Publish stats snapshot periodically (~100ms).
            if now.saturating_duration_since(self.last_stats_publish) >= Duration::from_millis(80) {
                self.publish_stats(now);
            }

            // 7. Compute next poll wait duration.
            let wait_ms = self.compute_poll_timeout_ms(now, next_rtc_timeout);

            // 8. Cross-platform poll on wake channel + all bound UDP sockets.
            let mut ready_sockets = Vec::with_capacity(self.sockets.len());
            {
                let sock_refs: Vec<&UdpSocket> = self.sockets.iter().map(|s| &s.socket).collect();
                self.shared
                    .wake
                    .poll_ready(&sock_refs, wait_ms, &mut ready_sockets);
            }

            // Receive all available datagrams from every ready UDP socket.
            for idx in ready_sockets {
                loop {
                    let res = self.sockets[idx].socket.recv_from(&mut recv_buf);
                    match res {
                        Ok((n, source)) => {
                            let rx_now = Instant::now();
                            let dest = self.sockets[idx].local_addr;
                            self.handle_udp_packet(
                                rx_now,
                                source,
                                dest,
                                &recv_buf[..n],
                                &mut next_rtc_timeout,
                            );
                        }
                        Err(e) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::Interrupted) => {
                            break;
                        }
                        Err(_) => break,
                    }
                }
            }
        }

        // Graceful shutdown: send RTCP BYE / DTLS close_notify if connected, then drop sockets synchronously.
        if let Some(rtc) = self.rtc.as_mut() {
            if rtc.is_alive() {
                let _ = rtc.close();
                let _ = self.drain_rtc_output();
            }
        }
        self.rtc = None;
        self.sockets.clear();
    }

    fn compute_poll_timeout_ms(&self, now: Instant, next_rtc_timeout: Option<Instant>) -> i32 {
        let mut soonest = now + Duration::from_millis(250);
        if let Some(t) = next_rtc_timeout {
            soonest = soonest.min(t);
        }
        if let Some(t) = self.pacer.next_send_at(now) {
            soonest = soonest.min(t);
        }
        for p in &self.punches {
            soonest = soonest.min(p.next_send_at);
        }
        if soonest <= now {
            0
        } else {
            let ms = soonest.duration_since(now).as_millis();
            (ms.max(1).min(250)) as i32
        }
    }

    fn process_commands(&mut self, next_rtc_timeout: &mut Option<Instant>) -> bool {
        let mut batch = VecDeque::new();
        if let Ok(mut q) = self.shared.commands.lock() {
            std::mem::swap(&mut batch, &mut *q);
        }

        for cmd in batch {
            match cmd {
                Command::Shutdown => return true,
                Command::NegotiateOffer { offer_sdp, reply } => {
                    let res = self.handle_negotiate_offer(&offer_sdp, next_rtc_timeout);
                    let _ = reply.send(res);
                }
                Command::RenegotiateOffer { offer_sdp, reply } => {
                    let res = self.handle_renegotiate_offer(&offer_sdp, next_rtc_timeout);
                    let _ = reply.send(res);
                }
                Command::SendVideo(frame) => {
                    self.handle_send_video(frame);
                }
                Command::SendAudio {
                    data,
                    rtp_timestamp,
                } => {
                    if self.audio_mid.is_some() && self.audio_pt.is_some() {
                        self.pacer.enqueue_audio(data, rtp_timestamp, Instant::now());
                    }
                }
                Command::SendDc {
                    kind,
                    data,
                    is_binary,
                } => match kind {
                    DataChannelKind::Unreliable => {
                        // Cap unreliable queue so mouse moves always deliver fresh state.
                        if self.pending_unreliable_dc.len() >= 32 {
                            self.pending_unreliable_dc.pop_front();
                        }
                        self.pending_unreliable_dc.push_back((data, is_binary));
                    }
                    DataChannelKind::Reliable => {
                        self.pending_reliable_dc.push_back((data, is_binary));
                    }
                },
                Command::UpdateStream { max_bps, fps, hint } => {
                    let now = Instant::now();
                    if max_bps > 0 {
                        self.bwe.set_max_bitrate(max_bps);
                    }
                    if fps > 0 {
                        self.target_fps = fps.clamp(1, 240);
                    }
                    if hint != NetworkProfile::Auto {
                        self.bwe.set_net_hint(hint);
                    }
                    let dec = self.bwe.decision(now);
                    self.pacer
                        .update_config(dec.pacing_bps, self.target_fps, self.bwe.profile_params());
                    if let Some(rtc) = self.rtc.as_mut() {
                        rtc.bwe().set_bitrate(
                            Bitrate::bps(self.bwe.min_bitrate_bps()),
                            Bitrate::bps(self.bwe.max_bitrate_bps()),
                        );
                        *next_rtc_timeout = self.drain_rtc_output();
                    }
                    self.publish_stats(now);
                }
                Command::SetFixedBitrate(fixed_bps) => {
                    let now = Instant::now();
                    self.bwe.set_fixed_bitrate(fixed_bps);
                    let dec = self.bwe.decision(now);
                    self.pacer
                        .update_config(dec.pacing_bps, self.target_fps, self.bwe.profile_params());
                    self.notify_target_bitrate(dec.video_target_bps, 0);
                    self.publish_stats(now);
                }
                Command::StartPunch(hint) => {
                    self.handle_start_punch(hint);
                }
            }
        }

        false
    }

    fn bind_sockets(&mut self) -> Result<(), String> {
        if !self.sockets.is_empty() {
            return Ok(());
        }
        let mut ips = filter_host_ips(&self.config.host_ips, self.config.tailscale_only);
        if ips.is_empty() {
            // Fallback: use loopback or wildcard IPv4.
            ips.push(IpAddr::V4(Ipv4Addr::LOCALHOST));
        }
        // Cap socket count to avoid excessive FDs on multi-homed hosts.
        ips.truncate(6);

        for ip in ips {
            if let Ok(sock) = UdpSocket::bind(SocketAddr::new(ip, 0)) {
                let _ = sock.set_nonblocking(true);
                if !self.config.tailscale_only {
                    if let IpAddr::V4(v4) = ip {
                        if is_routable_physical_v4(v4) || is_link_local_v4(v4) {
                            let _ = bind_socket_to_ip_interface(&sock, v4);
                        }
                    }
                }
                if let Ok(local_addr) = sock.local_addr() {
                    let ice_ip = self.ll_aliases.to_ice_ip(local_addr.ip());
                    self.sockets.push(BoundSocket {
                        socket: sock,
                        local_addr,
                        ice_addr: SocketAddr::new(ice_ip, local_addr.port()),
                        srflx_addr: None,
                    });
                }
            }
        }

        if self.sockets.is_empty() {
            let sock = UdpSocket::bind(SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0))
                .map_err(|e| format!("failed to bind fallback UDP socket: {e}"))?;
            let _ = sock.set_nonblocking(true);
            let local_addr = sock
                .local_addr()
                .map_err(|e| format!("failed to query local_addr: {e}"))?;
            self.sockets.push(BoundSocket {
                socket: sock,
                local_addr,
                ice_addr: local_addr,
                srflx_addr: None,
            });
        }

        Ok(())
    }

    fn build_rtc(&self, offer_sdp: &str, now: Instant) -> Rtc {
        let offer_summary = inspect_sdp(offer_sdp);

        // Determine desired video codec order respecting both config.codec_pref and Offer order.
        let offer_has_h265 = offer_summary.video_codec_order.contains(&VideoCodec::H265);
        let offer_has_h264 = offer_summary.video_codec_order.contains(&VideoCodec::H264);

        let enable_h265_first = match self.config.codec_pref {
            VideoCodec::H265 => offer_has_h265,
            VideoCodec::H264 => false,
            VideoCodec::Auto => {
                offer_summary.video_codec_order.first().copied() == Some(VideoCodec::H265)
            }
        };

        let init_bps = self.bwe.decision(now).available_bps;

        let mut cfg = RtcConfig::new()
            .clear_codecs()
            .set_rtp_mode(true)
            .set_send_buffer_video(4096)
            .set_send_buffer_audio(128)
            .set_sctp_max_buffered_amount(2 * 1024 * 1024)
            .set_sctp_max_message_size(1024 * 1024)
            .set_stats_interval(Some(Duration::from_millis(250)))
            .enable_bwe(Some(Bitrate::bps(init_bps)))
            .set_bwe_smoothing(false);

        // Configure tight STUN consent keepalive intervals so idle static screens stay alive
        // while abrupt disconnects are detected quickly.
        cfg.set_initial_stun_rto(Duration::from_millis(200));
        cfg.set_max_stun_rto(Duration::from_millis(1500));
        cfg.set_max_stun_retransmits(5);

        // Configure stereo Opus (48kHz, 2ch, stereo=1;sprop-stereo=1;useinbandfec=1).
        cfg.codec_config().add_config(
            Pt::new_with_value(111),
            None,
            Codec::Opus,
            Frequency::FORTY_EIGHT_KHZ,
            Some(2),
            FormatParams {
                min_p_time: Some(10),
                stereo: Some(true),
                sprop_stereo: Some(true),
                use_inband_fec: Some(true),
                ..Default::default()
            },
        );

        // Helper to register H.264 profiles prioritizing High (CABAC, ~3x better compression
        // than Baseline CAVLC) -> Main -> Constrained Baseline -> Baseline.
        let add_h264_profiles = |cfg: &mut RtcConfig| {
            let cc = cfg.codec_config();
            cc.add_h264(Pt::new_with_value(114), Some(Pt::new_with_value(115)), true, 0x64001f);
            cc.add_h264(Pt::new_with_value(123), Some(Pt::new_with_value(119)), true, 0x4d001f);
            cc.add_h264(Pt::new_with_value(108), Some(Pt::new_with_value(109)), true, 0x42e01f);
            cc.add_h264(Pt::new_with_value(127), Some(Pt::new_with_value(121)), true, 0x42001f);
            cc.add_h264(Pt::new_with_value(124), Some(Pt::new_with_value(120)), false, 0x42e01f);
            cc.add_h264(Pt::new_with_value(125), Some(Pt::new_with_value(107)), false, 0x42001f);
        };

        // Register video codecs in preferred priority order.
        if enable_h265_first {
            cfg = cfg.enable_h265(true);
            if self.config.codec_pref == VideoCodec::Auto && offer_has_h264 {
                add_h264_profiles(&mut cfg);
            }
        } else if self.config.codec_pref == VideoCodec::H264 || offer_has_h264 {
            add_h264_profiles(&mut cfg);
            if self.config.codec_pref == VideoCodec::Auto && offer_has_h265 {
                cfg = cfg.enable_h265(true);
            }
        } else {
            add_h264_profiles(&mut cfg);
            cfg = cfg.enable_h265(true);
        }

        // Register a trailing H266 alias slot when the remote peer offers video RED+ULPFEC so
        // str0m negotiates the peer's RED PT (and optional RED-RTX PT) on the primary video SSRC.
        // Note: Upstream Google libwebrtc's RtpVideoStreamReceiver2::ParseAndHandleEncapsulatingHeader
        // passes GetCodecFromPayloadType(red_payload_type_) (not H.265) to NotifyReceiverOfEmptyPacket,
        // skipping H26xPacketBuffer::InsertPadding(seq) and permanently stalling all subsequent H.265
        // P-frames (dec == keyframes even at 0% loss). Skip in-band RED+ULPFEC when selecting H.265;
        // H.265 relies on separate-SSRC RTX/NACK until separate-SSRC FlexFEC-03 is wired.
        if !enable_h265_first
            && self.config.fec_mode != FecMode::Off
            && self.config.fec_max_overhead_pct > 0
            && offer_summary.video_red_pt.is_some()
            && offer_summary.video_ulpfec_pt.is_some()
        {
            let red_rtx_slot = offer_summary
                .video_red_rtx_pt
                .map(|_| Pt::new_with_value(101));
            cfg.codec_config().add_config(
                Pt::new_with_value(100),
                red_rtx_slot,
                Codec::H266,
                Frequency::NINETY_KHZ,
                None,
                FormatParams::default(),
            );
        }

        cfg.build(now)
    }

    fn handle_negotiate_offer(
        &mut self,
        offer_sdp: &str,
        next_rtc_timeout: &mut Option<Instant>,
    ) -> Result<String, String> {
        let now = Instant::now();
        self.bind_sockets()?;

        let offer_info = inspect_sdp(offer_sdp);
        let offer_has_h265 = offer_info.video_codec_order.contains(&VideoCodec::H265);
        let selecting_h265 = match self.config.codec_pref {
            VideoCodec::H265 => offer_has_h265,
            VideoCodec::H264 => false,
            VideoCodec::Auto => offer_info.video_codec_order.first().copied() == Some(VideoCodec::H265),
        };
        let enable_red_ulpfec = !selecting_h265
            && self.config.fec_mode != FecMode::Off
            && self.config.fec_max_overhead_pct > 0
            && offer_info.video_red_pt.is_some()
            && offer_info.video_ulpfec_pt.is_some();

        // Probe STUN on the primary routable physical IPv4 socket when direct candidates are
        // allowed (skips loopback-only unit tests in 0ms and avoids Tailscale/Fake-IP sockets).
        if !self.config.tailscale_only {
            if let Some(bs) = self.sockets.iter_mut().find(|s| match s.local_addr.ip() {
                IpAddr::V4(v4) => is_routable_physical_v4(v4),
                IpAddr::V6(_) => false,
            }) {
                if let Some(info) =
                    probe_stun_socket(&bs.socket, DEFAULT_STUN_SERVERS, Duration::from_millis(280))
                {
                    let srflx = SocketAddr::V4(SocketAddrV4::new(info.public_ip, info.base_port));
                    bs.srflx_addr = Some(srflx);
                    if let Ok(mut guard) = self.shared.nat_info.lock() {
                        *guard = Some(info);
                    }
                }
            }
        }

        let mut rtc = self.build_rtc(offer_sdp, now);
        for bs in &self.sockets {
            if let Ok(cand) = Candidate::host(bs.ice_addr, "udp") {
                rtc.add_local_candidate(cand);
            }
            if let Some(srflx) = bs.srflx_addr {
                if let Ok(cand) = Candidate::server_reflexive(srflx, bs.ice_addr, "udp") {
                    rtc.add_local_candidate(cand);
                }
            }
        }

        let str0m_offer_sdp = if let (true, Some(red_pt)) = (enable_red_ulpfec, offer_info.video_red_pt) {
            prepare_offer_for_video_red(offer_sdp, red_pt)
        } else {
            offer_sdp.to_string()
        };
        let str0m_offer_sdp = self.ll_aliases.rewrite_sdp_to_ice(&str0m_offer_sdp);

        let offer = SdpOffer::from_sdp_string(&str0m_offer_sdp)
            .map_err(|e| format!("invalid offer SDP: {e}"))?;
        let answer = rtc
            .sdp_api()
            .accept_offer(offer)
            .map_err(|e| format!("accept_offer failed: {e}"))?;
        let raw_answer_str = self.ll_aliases.rewrite_sdp_from_ice(&answer.to_sdp_string());
        let answer_str = if let (true, Some(red_pt), Some(ulp_pt)) = (
            enable_red_ulpfec,
            offer_info.video_red_pt,
            offer_info.video_ulpfec_pt,
        ) {
            restore_answer_video_red_ulpfec(&raw_answer_str, red_pt, ulp_pt)
        } else {
            raw_answer_str
        };

        // Configure BWE min/desired range (allows probing up to max_bitrate_bps).
        rtc.bwe().set_bitrate(
            Bitrate::bps(self.bwe.min_bitrate_bps()),
            Bitrate::bps(self.bwe.max_bitrate_bps()),
        );

        // Extract negotiated video/audio MID, PT, codec, profile-level-id, fmtp, RED+ULPFEC, and extmaps.
        let ans_info = inspect_sdp(&answer_str);
        self.video_has_rtx = ans_info.video_has_rtx;
        if let (Some(red_pt), Some(ulp_pt)) = (ans_info.video_red_pt, ans_info.video_ulpfec_pt) {
            self.video_red_pt = Some(Pt::new_with_value(red_pt));
            self.video_ulpfec_pt = Some(ulp_pt);
            let mid_pair = ans_info
                .video_extmap_mid_id
                .zip(ans_info.video_mid.as_deref());
            self.video_zeroed_ext_header = build_str0m_zeroed_video_ext_header(
                ans_info.video_extmap_ast_id,
                ans_info.video_extmap_tcc_id,
                mid_pair,
                ans_info.video_extmap_needs_two_byte,
            );
            self.video_zeroed_ext_header_no_mid = build_str0m_zeroed_video_ext_header(
                ans_info.video_extmap_ast_id,
                ans_info.video_extmap_tcc_id,
                None,
                ans_info.video_extmap_needs_two_byte,
            );
            // Wire FEC transport currently uses universal RFC 2198 RED + RFC 5109 ULPFEC.
            self.fec.set_peer_capabilities(false, true);
        } else {
            self.video_red_pt = None;
            self.video_ulpfec_pt = None;
            self.video_zeroed_ext_header.clear();
            self.video_zeroed_ext_header_no_mid.clear();
            self.fec.set_peer_capabilities(false, false);
        }

        if let (Some(mid_s), Some(pt_u8)) = (&ans_info.video_mid, ans_info.video_pt) {
            let mid = Mid::from(mid_s.as_str());
            self.video_mid = Some(mid);
            self.video_pt = Some(Pt::new_with_value(pt_u8));
            self.video_codec = ans_info.video_codec.unwrap_or(VideoCodec::H264);

            // Preserve the remote offer's exact fmtp/profile-level-id for the negotiated PT
            // (so H.264 High 5.0 / HEVC Main Level 5.1/6.0 limits match accurately).
            let raw_fmtp = find_fmtp_for_pt(offer_sdp, pt_u8)
                .or_else(|| ans_info.video_fmtp.clone())
                .unwrap_or_default();
            self.video_fmtp = raw_fmtp.clone();
            self.video_profile_level_id = extract_fmtp_param(&raw_fmtp, "profile-level-id")
                .or(ans_info.video_profile_level_id)
                .unwrap_or_default();

            if let Some(tx) = rtc.direct_api().stream_tx_by_mid(mid, None) {
                // Large 4096-packet RTX cache with 35% ratio brake: comfortably recovers
                // 18-packet keyframe burst drops (test05) while breaking congestion-induced
                // NACK/RTX storms during severe 20->2 Mbps bottleneck drops (test06)!
                tx.set_rtx_cache(4096, Duration::from_millis(1500), Some(0.35));
                // Keep str0m LeakyBucketPacer active on video so BOTH RTX resends and BWE
                // allocation probes are paced cleanly without causing queue-drop avalanches.
                tx.set_unpaced(false);
            }
        }

        if ans_info.audio_active {
            if let (Some(mid_s), Some(pt_u8)) = (&ans_info.audio_mid, ans_info.audio_pt) {
                let mid = Mid::from(mid_s.as_str());
                self.audio_mid = Some(mid);
                self.audio_pt = Some(Pt::new_with_value(pt_u8));
                if let Some(tx) = rtc.direct_api().stream_tx_by_mid(mid, None) {
                    tx.set_unpaced(true);
                }
            }
        }

        self.remote_ice_ufrag = extract_sdp_attr(offer_sdp, "a=ice-ufrag:").unwrap_or_default();
        self.remote_ice_pwd = extract_sdp_attr(offer_sdp, "a=ice-pwd:").unwrap_or_default();

        self.rtc = Some(rtc);
        self.negotiated = true;
        *next_rtc_timeout = self.drain_rtc_output();
        self.publish_stats(now);

        Ok(answer_str)
    }

    fn handle_renegotiate_offer(
        &mut self,
        offer_sdp: &str,
        next_rtc_timeout: &mut Option<Instant>,
    ) -> Result<String, String> {
        let now = Instant::now();
        let Some(rtc) = self.rtc.as_mut() else {
            return Err("session not negotiated".to_string());
        };
        if !rtc.is_alive() {
            return Err("session closed".to_string());
        }

        let new_ufrag = extract_sdp_attr(offer_sdp, "a=ice-ufrag:").unwrap_or_default();
        let new_pwd = extract_sdp_attr(offer_sdp, "a=ice-pwd:").unwrap_or_default();
        let is_ice_restart = (!self.remote_ice_ufrag.is_empty()
            && !new_ufrag.is_empty()
            && new_ufrag != self.remote_ice_ufrag)
            || (!self.remote_ice_pwd.is_empty()
                && !new_pwd.is_empty()
                && new_pwd != self.remote_ice_pwd);

        let offer_info = inspect_sdp(offer_sdp);
        let preserve_red_ulpfec = self.video_red_pt.is_some()
            && offer_info.video_red_pt.is_some()
            && offer_info.video_ulpfec_pt.is_some();
        let str0m_offer_sdp = if let (true, Some(red_pt)) = (preserve_red_ulpfec, offer_info.video_red_pt) {
            prepare_offer_for_video_red(offer_sdp, red_pt)
        } else {
            offer_sdp.to_string()
        };
        let str0m_offer_sdp = self.ll_aliases.rewrite_sdp_to_ice(&str0m_offer_sdp);

        let offer = SdpOffer::from_sdp_string(&str0m_offer_sdp)
            .map_err(|e| format!("invalid renegotiation offer SDP: {e}"))?;
        let answer = rtc
            .sdp_api()
            .accept_offer(offer)
            .map_err(|e| format!("renegotiate accept_offer failed: {e}"))?;
        let raw_answer_str = self.ll_aliases.rewrite_sdp_from_ice(&answer.to_sdp_string());
        let answer_str = if let (true, Some(red_pt), Some(ulp_pt)) = (
            preserve_red_ulpfec,
            offer_info.video_red_pt,
            offer_info.video_ulpfec_pt,
        ) {
            restore_answer_video_red_ulpfec(&raw_answer_str, red_pt, ulp_pt)
        } else {
            raw_answer_str
        };

        if is_ice_restart {
            self.remote_ice_ufrag = new_ufrag;
            self.remote_ice_pwd = new_pwd;
            // Give the restarted ICE path a clean liveness grace window and trigger an immediate IDR
            // so the peer renders fresh frames the moment the switched path completes checks.
            self.last_inbound_udp_at = Some(now);
            self.ice_restarting_until = Some(now + Duration::from_secs(6));
            self.awaiting_keyframe_after_drop = false;
        }

        let ans_info = inspect_sdp(&answer_str);
        if ans_info.audio_active {
            if let (Some(mid_s), Some(pt_u8)) = (&ans_info.audio_mid, ans_info.audio_pt) {
                let mid = Mid::from(mid_s.as_str());
                self.audio_mid = Some(mid);
                self.audio_pt = Some(Pt::new_with_value(pt_u8));
                if let Some(tx) = rtc.direct_api().stream_tx_by_mid(mid, None) {
                    tx.set_unpaced(true);
                }
            }
        }

        *next_rtc_timeout = self.drain_rtc_output();
        if is_ice_restart {
            if let Some(cb) = &self.callbacks.on_keyframe_request {
                cb();
            }
        }
        self.publish_stats(now);
        Ok(answer_str)
    }

    fn handle_send_video(&mut self, mut frame: VideoFrameInput) {
        if !self.negotiated || self.video_mid.is_none() || self.video_pt.is_none() {
            return;
        }
        if self.awaiting_keyframe_after_drop {
            if frame.is_keyframe {
                self.awaiting_keyframe_after_drop = false;
            } else {
                return;
            }
        }
        if frame.codec == VideoCodec::Auto {
            frame.codec = self.video_codec;
        }
        self.video_frame_counter = self.video_frame_counter.wrapping_add(1);
        let max_payload = if self.config.mtu >= 512 {
            (self.config.mtu as usize).min(1200)
        } else {
            DEFAULT_MAX_RTP_PAYLOAD
        };
        let packets = packetize_video_frame(&frame, self.video_frame_counter, max_payload);
        if packets.is_empty() {
            return;
        }
        let dropped_pframe = self.pacer.enqueue_video_frame(packets, Instant::now());
        if dropped_pframe {
            // A P-frame was dropped before entering RTP: request a fresh IDR immediately so
            // the decoder never stalls waiting on a missing reference frame.
            self.awaiting_keyframe_after_drop = true;
            if let Some(cb) = &self.callbacks.on_keyframe_request {
                cb();
            }
        }
    }

    fn drain_pacer(&mut self, now: Instant, next_rtc_timeout: &mut Option<Instant>) {
        if !self.connected {
            return;
        }
        // Check if BWE wants a transport reset upon resuming from idle occluded Space.
        if let Some(reset_bps) = self.bwe.take_transport_bwe_reset() {
            if let Some(rtc) = self.rtc.as_mut() {
                rtc.bwe().reset(Bitrate::bps(reset_bps));
                rtc.bwe().set_bitrate(
                    Bitrate::bps(self.bwe.min_bitrate_bps()),
                    Bitrate::bps(self.bwe.max_bitrate_bps()),
                );
                *next_rtc_timeout = self.drain_rtc_output();
            }
        }

        // Send up to 32 ready packets per loop iteration, upholding str0m's single-mutation invariant.
        for _ in 0..32 {
            let Some(pkt) = self.pacer.poll_packet(now) else {
                break;
            };
            let payload_len = pkt.payload.len();
            let written = match pkt.priority {
                PacketPriority::Audio => self.write_audio_rtp(pkt.payload, pkt.rtp_timestamp, now),
                PacketPriority::Video => self.write_video_rtp(
                    pkt.payload,
                    pkt.rtp_timestamp,
                    pkt.marker,
                    pkt.is_keyframe,
                    now,
                ),
                PacketPriority::Fec | PacketPriority::Control => false,
            };
            if written {
                self.bwe.on_media_sent(payload_len, now);
                *next_rtc_timeout = self.drain_rtc_output();
                // Immediately flush ready paced packets from str0m without waiting for poll().
                if let Some(deadline) = *next_rtc_timeout {
                    if deadline <= now {
                        if let Some(rtc) = self.rtc.as_mut() {
                            if rtc.is_alive() && rtc.handle_input(Input::Timeout(now)).is_ok() {
                                *next_rtc_timeout = self.drain_rtc_output();
                            }
                        }
                    }
                }
            }
        }
    }

    fn fec_wire_ready(&self) -> bool {
        self.video_codec != VideoCodec::H265
            && self.video_red_pt.is_some()
            && self.video_ulpfec_pt.is_some()
            && (self.video_has_rtx || self.remote_acked_video_ssrc)
    }

    fn flush_ulpfec_group(&mut self, now: Instant) {
        if self.fec_frame_packets.is_empty() {
            return;
        }
        let (Some(red_pt), Some(ulpfec_pt), Some(mid)) =
            (self.video_red_pt, self.video_ulpfec_pt, self.video_mid)
        else {
            self.fec_frame_packets.clear();
            return;
        };
        let repair_n = self
            .fec
            .repair_packet_count(self.fec_frame_packets.len(), self.fec_frame_is_keyframe);
        if repair_n == 0 {
            self.fec_frame_packets.clear();
            return;
        }
        let last_ts = self
            .fec_frame_packets
            .last()
            .map(|p| p.timestamp)
            .unwrap_or(0);
        let refs: Vec<SourcePacketRef<'_>> = self
            .fec_frame_packets
            .iter()
            .map(|p| SourcePacketRef {
                seq_no: p.seq_no,
                timestamp: p.timestamp,
                payload_type: p.payload_type,
                marker: p.marker,
                has_extension: p.has_extension,
                payload: p.after_rtp12.as_slice(),
            })
            .collect();
        let fec_packets = encode_ulpfec_group(&refs, repair_n);
        self.fec_frame_packets.clear();

        let Some(rtc) = self.rtc.as_mut() else {
            return;
        };
        if !rtc.is_alive() {
            return;
        }
        if let Some(tx) = rtc.direct_api().stream_tx_by_mid(mid, None) {
            for fec_pkt in fec_packets {
                let red_fec = wrap_red_single(ulpfec_pt, &fec_pkt.bytes);
                let fec_len = red_fec.len();
                let seq = SeqNo::from(self.video_seq);
                self.video_seq += 1;
                // Keep ULPFEC packets nackable so if an FEC packet itself is dropped on an
                // H.264/H.265 stream (which uses RtpSeqNumOnlyRefFinder without PictureID),
                // libwebrtc's NACK fills the sequence-number gap instead of stalling for 3s.
                let write = RtpWrite::new(red_pt, seq, last_ts, now, red_fec)
                    .marker(false)
                    .nackable(true);
                tx.write_rtp(write);
                self.fec_packets_sent += 1;
                self.video_packets_sent += 1;
                self.video_bytes_sent += fec_len as u64;
                self.bwe.on_media_sent(fec_len, now);
            }
        }
    }

    fn write_video_rtp(
        &mut self,
        payload: Arc<[u8]>,
        rtp_timestamp: u32,
        marker: bool,
        is_keyframe: bool,
        now: Instant,
    ) -> bool {
        let (Some(mid), Some(inner_pt)) = (self.video_mid, self.video_pt) else {
            return false;
        };

        // Decide RED+ULPFEC protection at the start of each frame so every packet in the frame
        // uses a consistent PT and contiguous sequence-number protection mask.
        if !self.fec_frame_active && self.fec_frame_packets.is_empty() {
            let dec = self.fec.current_decision();
            let want_fec = self.fec_wire_ready()
                && (dec.overhead_pct > 0 || (is_keyframe && dec.keyframe_overhead_pct > 0));
            self.fec_frame_active = want_fec;
            self.fec_frame_is_keyframe = is_keyframe;
        }

        let use_red = self.fec_frame_active && self.video_red_pt.is_some();
        let write_pt = if use_red {
            self.video_red_pt.unwrap()
        } else {
            inner_pt
        };

        let seq_u64 = self.video_seq;
        let written = {
            let Some(rtc) = self.rtc.as_mut() else {
                return false;
            };
            if !rtc.is_alive() {
                return false;
            }
            if let Some(tx) = rtc.direct_api().stream_tx_by_mid(mid, None) {
                let seq = SeqNo::from(seq_u64);
                self.video_seq += 1;
                if use_red {
                    let red_payload = wrap_red_single(*inner_pt, &payload);
                    let len = red_payload.len() as u64;
                    let write = RtpWrite::new(write_pt, seq, rtp_timestamp, now, red_payload)
                        .marker(marker)
                        .nackable(true);
                    tx.write_rtp(write);
                    self.video_packets_sent += 1;
                    self.video_bytes_sent += len;
                } else {
                    let len = payload.len() as u64;
                    let write = RtpWrite::new(write_pt, seq, rtp_timestamp, now, payload.clone())
                        .marker(marker)
                        .nackable(true);
                    tx.write_rtp(write);
                    self.video_packets_sent += 1;
                    self.video_bytes_sent += len;
                }
                true
            } else {
                false
            }
        };

        if !written {
            return false;
        }

        if use_red {
            // In str0m 0.26.0, when video RTX is negotiated, `remote_acked_ssrc` stays false so
            // MID is always attached on outgoing primary video packets; without RTX, MID is omitted
            // once `remote_acked_video_ssrc` becomes true.
            let ext = if self.video_has_rtx || !self.remote_acked_video_ssrc {
                &self.video_zeroed_ext_header
            } else {
                &self.video_zeroed_ext_header_no_mid
            };
            let mut after_rtp12 = Vec::with_capacity(ext.len() + payload.len());
            after_rtp12.extend_from_slice(ext);
            after_rtp12.extend_from_slice(&payload);
            self.fec_frame_packets.push(ProtectedVideoPacket {
                seq_no: seq_u64 as u16,
                timestamp: rtp_timestamp,
                payload_type: *inner_pt,
                marker,
                has_extension: !ext.is_empty(),
                after_rtp12,
            });
            if marker || self.fec_frame_packets.len() >= 48 {
                self.flush_ulpfec_group(now);
            }
        }
        if marker {
            self.fec_frame_active = false;
            self.fec_frame_is_keyframe = false;
        }

        true
    }

    fn write_audio_rtp(&mut self, payload: Arc<[u8]>, rtp_timestamp: u32, now: Instant) -> bool {
        let (Some(rtc), Some(mid), Some(pt)) = (self.rtc.as_mut(), self.audio_mid, self.audio_pt)
        else {
            return false;
        };
        if !rtc.is_alive() {
            return false;
        }
        let len = payload.len() as u64;
        if let Some(tx) = rtc.direct_api().stream_tx_by_mid(mid, None) {
            let seq = SeqNo::from(self.audio_seq);
            self.audio_seq += 1;
            let write = RtpWrite::new(pt, seq, rtp_timestamp, now, payload).nackable(false);
            tx.write_rtp(write);
            self.audio_packets_sent += 1;
            self.audio_bytes_sent += len;
            true
        } else {
            false
        }
    }

    fn flush_pending_dc(&mut self, next_rtc_timeout: &mut Option<Instant>) {
        // Priority 1: Unreliable ("mouse") channel drains BEFORE large reliable ("input") messages
        // to eliminate head-of-line blocking during 64 KiB+ clipboard transfers.
        while let Some((data, is_binary)) = self.pending_unreliable_dc.front() {
            let Some(cid) = self.unreliable_dc.or(self.reliable_dc) else {
                break;
            };
            let Some(rtc) = self.rtc.as_mut() else {
                break;
            };
            if !rtc.is_alive() {
                self.pending_unreliable_dc.clear();
                break;
            }
            let write_res = if let Some(mut ch) = rtc.channel(cid) {
                ch.write(*is_binary, data)
            } else {
                break;
            };
            match write_res {
                Ok(true) => {
                    self.pending_unreliable_dc.pop_front();
                    *next_rtc_timeout = self.drain_rtc_output();
                }
                Ok(false) => {
                    // Unreliable packet: drop stale head if SCTP buffer is momentarily saturated.
                    self.pending_unreliable_dc.pop_front();
                    break;
                }
                Err(_) => {
                    self.pending_unreliable_dc.pop_front();
                }
            }
        }

        // Priority 2: Reliable ordered ("input") channel preserves strict FIFO ordering.
        while let Some((data, is_binary)) = self.pending_reliable_dc.front() {
            let Some(cid) = self.reliable_dc.or(self.unreliable_dc) else {
                break;
            };
            let Some(rtc) = self.rtc.as_mut() else {
                break;
            };
            if !rtc.is_alive() {
                self.pending_reliable_dc.clear();
                break;
            }
            let write_res = if let Some(mut ch) = rtc.channel(cid) {
                ch.write(*is_binary, data)
            } else {
                break;
            };
            match write_res {
                Ok(true) => {
                    self.pending_reliable_dc.pop_front();
                    *next_rtc_timeout = self.drain_rtc_output();
                }
                Ok(false) => {
                    // SCTP send window temporarily full; wait for ACK / BufferedAmountLow.
                    break;
                }
                Err(_) => {
                    self.pending_reliable_dc.pop_front();
                }
            }
        }
    }

    fn handle_udp_packet(
        &mut self,
        now: Instant,
        source: SocketAddr,
        destination: SocketAddr,
        bytes: &[u8],
        next_rtc_timeout: &mut Option<Instant>,
    ) {
        if is_binding_indication(bytes) {
            // Minimal RFC 5389 pinhole probe from peer's puncher; ignore without feeding str0m.
            return;
        }
        let ice_source = SocketAddr::new(self.ll_aliases.to_ice_ip(source.ip()), source.port());
        let ice_dest = SocketAddr::new(self.ll_aliases.to_ice_ip(destination.ip()), destination.port());
        let Some(rtc) = self.rtc.as_mut() else {
            return;
        };
        if !rtc.is_alive() {
            return;
        }
        let Ok(contents) = bytes.try_into() else {
            return;
        };
        let recv = Receive {
            proto: Protocol::Udp,
            source: ice_source,
            destination: ice_dest,
            contents,
        };
        let input = Input::Receive(now, recv);
        if rtc.accepts(&input) {
            if !self.punches.is_empty() {
                if matches!(destination.ip(), IpAddr::V4(v4) if is_link_local_v4(v4)) {
                    // USB-C link-local peer is already active; drop all pending WAN punches.
                    self.punches.clear();
                } else {
                    self.punches.retain(|p| source.ip() != IpAddr::V4(p.target_ip));
                }
            }
            self.last_inbound_udp_at = Some(now);
            if rtc.handle_input(input).is_ok() {
                *next_rtc_timeout = self.drain_rtc_output();
            }
        }
    }

    fn drain_rtc_output(&mut self) -> Option<Instant> {
        let mut events = Vec::new();
        let mut timeout = None;

        loop {
            let output = {
                let Some(rtc) = self.rtc.as_mut() else {
                    break;
                };
                if !rtc.is_alive() {
                    break;
                }
                match rtc.poll_output() {
                    Ok(out) => out,
                    Err(_) => break,
                }
            };

            match output {
                Output::Timeout(t) => {
                    timeout = Some(t);
                    break;
                }
                Output::Transmit(tx) => {
                    self.send_udp(tx.source, tx.destination, &tx.contents);
                }
                Output::Event(ev) => {
                    events.push(ev);
                }
            }
        }

        for ev in events {
            self.handle_rtc_event(ev);
        }

        timeout
    }

    fn handle_start_punch(&mut self, hint: PunchHint) {
        if self.config.tailscale_only || hint.base_port == 0 {
            return;
        }
        let ip = hint.public_ip;
        if ip.is_loopback()
            || ip.is_unspecified()
            || ip.is_link_local()
            || ip.is_multicast()
            || is_fake_ip_v4(ip)
            || is_tailscale_ip(IpAddr::V4(ip))
        {
            return;
        }
        let Some(source_idx) = self.sockets.iter().position(|s| match s.local_addr.ip() {
            IpAddr::V4(v4) => is_routable_physical_v4(v4),
            IpAddr::V6(_) => false,
        }) else {
            return;
        };
        let (ports, interval) = if hint.is_symmetric {
            // Strictly bounded & low-rate (~40 pkt/s, <=36 packets total) to avoid firewall IPS.
            (plan_punch_ports(&hint, 36), Duration::from_millis(25))
        } else {
            // Cone peer: send 3 spaced pinhole probes to the advertised port.
            (
                vec![hint.base_port, hint.base_port, hint.base_port],
                Duration::from_millis(50),
            )
        };
        if ports.is_empty() {
            return;
        }
        if let Some(existing) = self.punches.iter_mut().find(|p| p.target_ip == ip) {
            existing.ports = ports;
            existing.cursor = 0;
            existing.next_send_at = Instant::now();
            existing.interval = interval;
            existing.source_idx = source_idx;
            return;
        }
        // Cap concurrent punch targets to 2 (e.g. Wi-Fi cone + 5G symmetric) for IPS safety.
        if self.punches.len() >= 2 {
            return;
        }
        self.punches.push(PunchState {
            target_ip: ip,
            ports,
            cursor: 0,
            next_send_at: Instant::now(),
            interval,
            source_idx,
            seq: 1,
        });
    }

    fn tick_punch(&mut self, now: Instant) {
        if self.punches.is_empty() {
            return;
        }
        let sock_len = self.sockets.len();
        self.punches.retain_mut(|punch| {
            if punch.cursor >= punch.ports.len() || punch.source_idx >= sock_len {
                return false;
            }
            if now < punch.next_send_at {
                return true;
            }
            let port = punch.ports[punch.cursor];
            let tid = make_transaction_id(punch.seq.wrapping_add((port as u64) << 24));
            let pkt = build_binding_indication(tid);
            let dst = SocketAddr::V4(SocketAddrV4::new(punch.target_ip, port));
            let _ = self.sockets[punch.source_idx].socket.send_to(&pkt, dst);
            punch.cursor += 1;
            punch.seq = punch.seq.wrapping_add(1);
            punch.next_send_at = now + punch.interval;
            punch.cursor < punch.ports.len()
        });
    }

    fn send_udp(&self, source: SocketAddr, destination: SocketAddr, data: &[u8]) {
        let real_source = SocketAddr::new(self.ll_aliases.from_ice_ip(source.ip()), source.port());
        let destination = SocketAddr::new(
            self.ll_aliases.from_ice_ip(destination.ip()),
            destination.port(),
        );
        // Match socket by exact local_addr, aliased ice_addr, or STUN-mapped srflx_addr.
        if let Some(bs) = self.sockets.iter().find(|s| {
            s.local_addr == real_source || s.ice_addr == source || s.srflx_addr == Some(source)
        }) {
            let _ = bs.socket.send_to(data, destination);
            return;
        }
        // Scope-aware fallback: avoid leaking direct physical packets onto Tailscale sockets
        // (and vice versa) when str0m chooses a fallback source address.
        let want_v4 = destination.is_ipv4();
        let dst_ts = is_tailscale_ip(destination.ip());
        let dst_ll = match destination.ip() {
            IpAddr::V4(v4) => is_link_local_v4(v4),
            IpAddr::V6(_) => false,
        };
        if let Some(bs) = self.sockets.iter().find(|s| {
            s.local_addr.is_ipv4() == want_v4
                && is_tailscale_ip(s.local_addr.ip()) == dst_ts
                && match s.local_addr.ip() {
                    IpAddr::V4(v4) => is_link_local_v4(v4) == dst_ll,
                    IpAddr::V6(_) => !dst_ll,
                }
        }) {
            let _ = bs.socket.send_to(data, destination);
            return;
        }
        if let Some(bs) = self
            .sockets
            .iter()
            .find(|s| s.local_addr.is_ipv4() == want_v4)
        {
            let _ = bs.socket.send_to(data, destination);
        } else if let Some(bs) = self.sockets.first() {
            let _ = bs.socket.send_to(data, destination);
        }
    }

    fn handle_rtc_event(&mut self, ev: Event) {
        let now = Instant::now();
        match ev {
            Event::Connected => {
                if !self.connected {
                    self.connected = true;
                    self.connected_at = Some(now);
                    self.last_inbound_udp_at = Some(now);
                    self.publish_stats(now);
                    if let Some(cb) = &self.callbacks.on_connected {
                        cb();
                    }
                    // Notify initial target bitrate right after connect.
                    let dec = self.bwe.decision(now);
                    self.notify_target_bitrate(dec.video_target_bps, 0);
                }
            }
            Event::IceConnectionStateChange(state) => {
                match state {
                    IceConnectionState::Connected | IceConnectionState::Completed => {
                        if self.ice_restarting_until.take().is_some() {
                            self.last_inbound_udp_at = Some(now);
                            if let Some(cb) = &self.callbacks.on_keyframe_request {
                                cb();
                            }
                        }
                    }
                    IceConnectionState::Disconnected if self.connected => {
                        let in_restart_grace = self
                            .ice_restarting_until
                            .is_some_and(|until| now < until);
                        if !in_restart_grace {
                            self.fire_disconnected(1);
                        }
                    }
                    _ => {}
                }
            }
            Event::Closed => {
                self.fire_disconnected(0);
            }
            Event::KeyframeRequest(_) => {
                self.pli_count += 1;
                if let Some(cb) = &self.callbacks.on_keyframe_request {
                    cb();
                }
            }
            Event::ChannelOpen(cid, label) => {
                let lower = label.to_ascii_lowercase();
                if lower == "mouse" || lower.contains("unreliable") {
                    self.unreliable_dc = Some(cid);
                } else if lower == "input" || self.reliable_dc.is_none() {
                    self.reliable_dc = Some(cid);
                }
                self.dc_labels.insert(cid, label.clone());
                if let Some(cb) = &self.callbacks.on_dc_open {
                    cb(&label);
                }
            }
            Event::ChannelData(cd) => {
                let label = self
                    .dc_labels
                    .get(&cd.id)
                    .map(|s| s.as_str())
                    .unwrap_or("input");
                if let Some(cb) = &self.callbacks.on_dc_message {
                    cb(label, &cd.data, cd.binary);
                }
            }
            Event::ChannelClose(cid) => {
                self.dc_labels.remove(&cid);
                if self.reliable_dc == Some(cid) {
                    self.reliable_dc = None;
                }
                if self.unreliable_dc == Some(cid) {
                    self.unreliable_dc = None;
                }
            }
            Event::EgressBitrateEstimate(kind) => {
                let raw_bps = match kind {
                    BweKind::Twcc { estimate, .. } => estimate.as_u64(),
                    BweKind::Remb { estimate, .. } => estimate.as_u64(),
                    _ => return,
                };
                if raw_bps + 150_000 < self.last_bwe_raw_bps {
                    self.last_bwe_decrease_at = Some(now);
                    // Track str0m desired_bitrate downward on congestion drops so a later
                    // increase can genuinely fire str0m's ProbeControl::maybe_allocation().
                    let lowered = ((raw_bps as f64) * 1.05) as u64;
                    let lowered = lowered.clamp(self.bwe.min_bitrate_bps(), self.bwe.max_bitrate_bps());
                    if lowered < self.current_str0m_desired_bps {
                        self.current_str0m_desired_bps = lowered;
                        if let Some(rtc) = self.rtc.as_mut() {
                            rtc.bwe().set_bitrate(
                                Bitrate::bps(self.bwe.min_bitrate_bps()),
                                Bitrate::bps(lowered),
                            );
                        }
                    }
                }
                self.last_bwe_raw_bps = raw_bps;

                let dec = self.bwe.on_transport_bwe_estimate(raw_bps, now);
                self.pacer
                    .update_config(dec.pacing_bps, self.target_fps, self.bwe.profile_params());
                let fec_pct = self.fec.current_decision().overhead_pct;
                self.notify_target_bitrate(dec.video_target_bps, fec_pct);
            }
            Event::MediaEgressStats(ms) => {
                if Some(ms.mid) == self.video_mid {
                    self.str0m_video_bytes_total = ms.bytes;
                    self.str0m_video_packets_total = ms.packets;
                    self.nack_count = ms.nacks;
                    self.pli_count = self.pli_count.max(ms.plis);
                    self.fir_count = ms.firs;

                    let rtt_ms = ms.rtt.map(|d| d.as_secs_f64() * 1000.0).unwrap_or(0.0);
                    let jitter_ms = ms
                        .remote
                        .as_ref()
                        .map(|r| (r.jitter as f64) / 90.0)
                        .unwrap_or(self.bwe.jitter_ms());
                    // Compute exact RFC 3550 loss fraction from Receiver Report sequence/loss deltas
                    // (immune to TWCC jitter false-positives and sub-interval ms.loss == None gaps).
                    let mut loss = ms.loss.map(|l| l as f64).unwrap_or(self.bwe.loss_rate());
                    if let Some(ref r) = ms.remote {
                        self.remote_acked_video_ssrc = true;
                        let max_seq = *r.maximum_sequence_number;
                        if let Some(prev_seq) = self.last_rr_max_seq {
                            if max_seq > prev_seq {
                                let expected = max_seq - prev_seq;
                                let delta_lost =
                                    r.packets_lost.saturating_sub(self.last_rr_packets_lost);
                                loss = (delta_lost as f64 / expected as f64).clamp(0.0, 1.0);
                                self.last_rr_max_seq = Some(max_seq);
                                self.last_rr_packets_lost = r.packets_lost;
                            }
                        } else {
                            self.last_rr_max_seq = Some(max_seq);
                            self.last_rr_packets_lost = r.packets_lost;
                        }
                    }
                    if ms.remote.is_some() || ms.rtt.is_some() || ms.loss.is_some() {
                        self.rtcp_rr_received += 1;
                    }
                    self.bwe.on_rtcp_stats(rtt_ms, loss, jitter_ms, now);
                    let fec_dec = self.fec.update(
                        self.bwe.profile(),
                        self.bwe.rtt_ms(),
                        self.bwe.jitter_ms(),
                        self.bwe.loss_rate(),
                    );
                    let active_fec_pct = if self.fec_wire_ready() {
                        fec_dec.overhead_pct
                    } else {
                        0
                    };
                    self.bwe.set_fec_overhead_pct(active_fec_pct);
                    let dec = self.bwe.decision(now);
                    self.pacer
                        .update_config(dec.pacing_bps, self.target_fps, self.bwe.profile_params());
                    self.notify_target_bitrate(dec.video_target_bps, fec_dec.overhead_pct);
                }
            }
            Event::PeerStats(ps) => {
                if let Some(pair) = ps.selected_candidate_pair {
                    if pair.responses_received > self.last_stun_responses {
                        self.last_stun_responses = pair.responses_received;
                        self.last_inbound_udp_at = Some(now);
                    }
                    if let Some(rtt) = pair.current_round_trip_time.or(ps.rtt) {
                        let rtt_ms = rtt.as_secs_f64() * 1000.0;
                        // Keep exact RTCP RR loss rate once RR telemetry is flowing; do not let
                        // jitter-sensitive TWCC egress_loss_fraction inflate FEC overhead.
                        let loss = if self.rtcp_rr_received > 0 {
                            self.bwe.loss_rate()
                        } else {
                            ps.egress_loss_fraction
                                .map(|l| l as f64)
                                .unwrap_or(self.bwe.loss_rate())
                        };
                        self.bwe.on_rtcp_stats(rtt_ms, loss, self.bwe.jitter_ms(), now);
                    }
                }
            }
            _ => {}
        }
    }

    fn maybe_schedule_recovery_probe(
        &mut self,
        now: Instant,
        next_rtc_timeout: &mut Option<Instant>,
    ) {
        if !self.connected || self.bwe.is_idle_guarded(now) {
            return;
        }
        // Only probe after a prior drop when we are actively sending below max capacity and loss is clean.
        let Some(drop_at) = self.last_bwe_decrease_at else {
            return;
        };
        if now.saturating_duration_since(drop_at) < Duration::from_millis(1800) {
            return;
        }
        if self.bwe.loss_rate() >= 0.015 {
            return;
        }
        let max_bps = self.bwe.max_bitrate_bps();
        let avail = self.bwe.decision(now).available_bps;
        if avail >= (max_bps as f64 * 0.75) as u64 {
            return;
        }
        if let Some(last_probe) = self.last_alloc_probe_at {
            if now.saturating_duration_since(last_probe) < Duration::from_millis(1600) {
                return;
            }
        }

        let probe_desired = ((avail as f64) * 2.2) as u64;
        let probe_desired = probe_desired.clamp(self.bwe.min_bitrate_bps(), max_bps);
        if let Some(rtc) = self.rtc.as_mut() {
            if !rtc.is_alive() {
                return;
            }
            // Ensure strictly increasing `desired` so str0m's ProbeControl::maybe_allocation fires.
            if probe_desired <= self.current_str0m_desired_bps {
                let step_down = avail.max(self.bwe.min_bitrate_bps());
                rtc.bwe().set_bitrate(
                    Bitrate::bps(self.bwe.min_bitrate_bps()),
                    Bitrate::bps(step_down),
                );
                let _ = rtc.handle_input(Input::Timeout(now));
                *next_rtc_timeout = self.drain_rtc_output();
            }
            if let Some(rtc) = self.rtc.as_mut() {
                rtc.bwe().set_bitrate(
                    Bitrate::bps(self.bwe.min_bitrate_bps()),
                    Bitrate::bps(probe_desired),
                );
                self.current_str0m_desired_bps = probe_desired;
                self.last_alloc_probe_at = Some(now);
                *next_rtc_timeout = self.drain_rtc_output();
            }
        }
    }

    fn check_abrupt_disconnect(&mut self, now: Instant) {
        if !self.connected || self.disconnected_notified {
            return;
        }
        let Some(last_rx) = self.last_inbound_udp_at else {
            return;
        };
        if now.saturating_duration_since(last_rx) >= Self::ABRUPT_DISCONNECT_SILENCE {
            self.fire_disconnected(2);
        }
    }

    fn fire_disconnected(&mut self, reason: i32) {
        if self.disconnected_notified {
            return;
        }
        self.disconnected_notified = true;
        self.connected = false;
        self.publish_stats(Instant::now());
        if let Some(cb) = &self.callbacks.on_disconnected {
            cb(reason);
        }
    }

    fn notify_target_bitrate(&mut self, video_bps: u64, fec_pct: u32) {
        let (prev_bps, prev_fec) = self.last_reported_bitrate;
        let diff = video_bps.abs_diff(prev_bps);
        if prev_bps == 0 || diff >= 50_000 || fec_pct != prev_fec {
            self.last_reported_bitrate = (video_bps, fec_pct);
            if let Some(cb) = &self.callbacks.on_target_bitrate {
                cb(video_bps, fec_pct);
            }
        }
    }

    fn publish_stats(&mut self, now: Instant) {
        self.last_stats_publish = now;
        let dec = self.bwe.decision(now);
        let rtx_bytes = self
            .str0m_video_bytes_total
            .saturating_sub(self.video_bytes_sent);
        let rtx_packets = self
            .str0m_video_packets_total
            .saturating_sub(self.video_packets_sent);

        if let Ok(mut st) = self.shared.stats.lock() {
            st.rtt_ms = self.bwe.rtt_ms();
            st.jitter_ms = self.bwe.jitter_ms();
            st.loss_rate = self.bwe.loss_rate();
            st.available_outgoing_bitrate_bps = dec.available_bps;
            st.target_bitrate_bps = dec.video_target_bps;
            st.pacing_bitrate_bps = dec.pacing_bps;
            st.fec_bitrate_bps = dec.fec_bps;
            st.fec_overhead_pct = self.fec.current_decision().overhead_pct;
            st.fec_packets_sent = self.fec_packets_sent;
            st.fec_recovered_est = 0;
            st.video_packets_sent = self.video_packets_sent;
            st.video_bytes_sent = self.video_bytes_sent;
            st.retransmitted_bytes_sent = rtx_bytes;
            st.audio_packets_sent = self.audio_packets_sent;
            st.audio_bytes_sent = self.audio_bytes_sent;
            st.rtx_packets_sent = rtx_packets;
            st.nack_count = self.nack_count;
            st.pli_count = self.pli_count;
            st.fir_count = self.fir_count;
            st.rtcp_rr_received = self.rtcp_rr_received;
            st.frames_dropped_pacer = self.pacer.frames_dropped();
            st.pacer_queue_depth = self.pacer.queue_depth() as u32;
            st.connected = self.connected;
            st.has_audio = self.audio_mid.is_some() && self.audio_pt.is_some();
            st.negotiated_codec = self.video_codec;
            st.net_profile = dec.profile;
            st.negotiated_profile_level_id = self.video_profile_level_id.clone();
            st.negotiated_fmtp = self.video_fmtp.clone();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(unix)]
    #[test]
    fn test_rapid_create_destroy_zero_fd_leak() {
        let fd_count = || {
            std::fs::read_dir("/dev/fd")
                .map(|it| it.count())
                .unwrap_or(0)
        };
        // Warm up
        let s = TailCoreSession::new(SessionConfig::default(), SessionCallbacks::default()).unwrap();
        s.shutdown();
        drop(s);
        let base = fd_count();

        for _ in 0..25 {
            let sess =
                TailCoreSession::new(SessionConfig::default(), SessionCallbacks::default()).unwrap();
            sess.shutdown();
            drop(sess);
        }
        let after = fd_count();
        assert!(
            after <= base + 1,
            "FD leak detected: base={base}, after={after}"
        );
    }

    #[test]
    fn test_extract_ice_credentials_detects_restart() {
        let sdp1 = "v=0\r\na=ice-ufrag:aaaa\r\na=ice-pwd:1111111111111111111111\r\n";
        let sdp2 = "v=0\r\na=ice-ufrag:bbbb\r\na=ice-pwd:2222222222222222222222\r\n";
        assert_ne!(
            extract_sdp_attr(sdp1, "a=ice-ufrag:"),
            extract_sdp_attr(sdp2, "a=ice-ufrag:")
        );
    }
}
