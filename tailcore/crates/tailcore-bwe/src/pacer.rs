use std::collections::VecDeque;
use std::sync::Arc;
use std::time::{Duration, Instant};

use tailcore_proto::{NetworkProfile, RtpPayloadPacket};

use crate::profile::ProfileParams;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PacketPriority {
    Audio = 0,
    Control = 1,
    Fec = 2,
    Video = 3,
}

#[derive(Debug, Clone)]
pub struct PacedPacket {
    pub priority: PacketPriority,
    pub payload: Arc<[u8]>,
    pub rtp_timestamp: u32,
    pub marker: bool,
    pub is_keyframe: bool,
    pub frame_id: u64,
    pub enqueued_at: Instant,
    pub release_at: Instant,
}

#[derive(Debug, Clone)]
pub struct PacerConfig {
    pub pacing_bps: u64,
    pub target_fps: u32,
    pub profile: ProfileParams,
}

impl Default for PacerConfig {
    fn default() -> Self {
        Self {
            pacing_bps: 10_000_000,
            target_fps: 60,
            profile: ProfileParams::for_profile(NetworkProfile::Wan, 0),
        }
    }
}

/// Token-Bucket Pacer with IDR Sub-frame Slicing and Frame-Boundary Drop Policy.
///
/// Prevents unpaced 4K/keyframe micro-burst avalanches on 5G/WAN uplinks while keeping
/// Audio completely unpaced at highest priority.
#[derive(Debug)]
pub struct TokenBucketPacer {
    cfg: PacerConfig,
    audio_queue: VecDeque<PacedPacket>,
    fec_queue: VecDeque<PacedPacket>,
    video_queue: VecDeque<PacedPacket>,

    tokens_bytes: f64,
    last_refill: Instant,

    in_flight_frame_id: Option<u64>,
    frames_dropped: u64,
}

impl TokenBucketPacer {
    pub fn new(cfg: PacerConfig, now: Instant) -> Self {
        let initial_tokens = cfg.profile.max_burst_bytes as f64;
        Self {
            cfg,
            audio_queue: VecDeque::with_capacity(16),
            fec_queue: VecDeque::with_capacity(64),
            video_queue: VecDeque::with_capacity(512),
            tokens_bytes: initial_tokens,
            last_refill: now,
            in_flight_frame_id: None,
            frames_dropped: 0,
        }
    }

    pub fn update_config(&mut self, pacing_bps: u64, target_fps: u32, profile: ProfileParams) {
        self.cfg.pacing_bps = pacing_bps.max(300_000);
        self.cfg.target_fps = target_fps.clamp(1, 240);
        self.cfg.profile = profile;
        let cap = self.cfg.profile.max_burst_bytes as f64;
        if self.tokens_bytes > cap {
            self.tokens_bytes = cap;
        }
    }

    pub fn pacing_bps(&self) -> u64 {
        self.cfg.pacing_bps
    }

    pub fn frames_dropped(&self) -> u64 {
        self.frames_dropped
    }

    pub fn queue_depth(&self) -> usize {
        self.audio_queue.len() + self.fec_queue.len() + self.video_queue.len()
    }

    pub fn video_queue_len(&self) -> usize {
        self.video_queue.len()
    }

    /// Enqueue an audio packet (unpaced, highest priority).
    pub fn enqueue_audio(&mut self, payload: Arc<[u8]>, rtp_timestamp: u32, now: Instant) {
        if self.audio_queue.len() >= 32 {
            self.audio_queue.pop_front();
        }
        self.audio_queue.push_back(PacedPacket {
            priority: PacketPriority::Audio,
            payload,
            rtp_timestamp,
            marker: false,
            is_keyframe: false,
            frame_id: 0,
            enqueued_at: now,
            release_at: now,
        });
    }

    /// Enqueue an FEC repair packet (higher priority than queued video P-frames).
    pub fn enqueue_fec(&mut self, payload: Arc<[u8]>, rtp_timestamp: u32, now: Instant) {
        if self.fec_queue.len() >= 128 {
            self.fec_queue.pop_front();
        }
        self.fec_queue.push_back(PacedPacket {
            priority: PacketPriority::Fec,
            payload,
            rtp_timestamp,
            marker: false,
            is_keyframe: false,
            frame_id: 0,
            enqueued_at: now,
            release_at: now,
        });
    }

    /// Enqueue all RTP packets of a single encoded video frame with IDR sub-frame slicing.
    ///
    /// Returns `true` if one or more stale non-keyframe P-frames were dropped to relieve
    /// congestion (caller should request a clean IDR keyframe so the decoder never stalls
    /// on a broken reference chain).
    pub fn enqueue_video_frame(&mut self, packets: Vec<RtpPayloadPacket>, now: Instant) -> bool {
        if packets.is_empty() {
            return false;
        }

        let is_keyframe = packets[0].is_keyframe;
        let frame_bytes: usize = packets.iter().map(|p| p.payload.len()).sum();

        // Frame-boundary drop policy: if stale unstarted P-frames are piling up, drop whole
        // unstarted P-frames BEFORE adding the new frame. Never corrupt an in-flight frame!
        let dropped_before = self.frames_dropped;
        self.drop_stale_unstarted_pframes(now, is_keyframe);
        let dropped_pframe = !is_keyframe && self.frames_dropped > dropped_before;

        // Compute IDR sub-frame spread window so huge keyframes don't burst onto 5G/WAN.
        let frame_interval_ms = 1000.0 / (self.cfg.target_fps.max(1) as f64);
        let spread_ms = if is_keyframe
            && self.cfg.profile.max_idr_spread_ms > 0.0
            && frame_bytes > self.cfg.profile.max_burst_bytes
        {
            let by_rate_ms = (frame_bytes as f64 * 8.0 * 1000.0) / (self.cfg.pacing_bps as f64);
            let target_spread = (frame_interval_ms * self.cfg.profile.idr_spread_frames).max(by_rate_ms);
            target_spread.min(self.cfg.profile.max_idr_spread_ms)
        } else if self.cfg.profile.max_idr_spread_ms > 0.0 && frame_bytes > self.cfg.profile.max_burst_bytes {
            // Large P-frame on WAN/5G: mild sub-frame smoothing within 0.5 frame interval.
            (frame_interval_ms * 0.5).min(12.0)
        } else {
            0.0
        };

        let n = packets.len();
        for (idx, pkt) in packets.into_iter().enumerate() {
            let offset_us = if spread_ms > 0.0 && n > 1 {
                ((spread_ms * 1000.0) * (idx as f64) / ((n - 1) as f64)) as u64
            } else {
                0
            };
            self.video_queue.push_back(PacedPacket {
                priority: PacketPriority::Video,
                payload: pkt.payload,
                rtp_timestamp: pkt.rtp_timestamp,
                marker: pkt.marker,
                is_keyframe: pkt.is_keyframe,
                frame_id: pkt.frame_id,
                enqueued_at: now,
                release_at: now + Duration::from_micros(offset_us),
            });
        }
        dropped_pframe
    }

    /// Pop the next packet eligible for transmission at `now`.
    pub fn poll_packet(&mut self, now: Instant) -> Option<PacedPacket> {
        self.refill(now);

        // Priority 0: Audio is always unpaced and immediate.
        if let Some(pkt) = self.audio_queue.pop_front() {
            return Some(pkt);
        }

        // Priority 1: FEC repair packets.
        if let Some(front) = self.fec_queue.front() {
            let cost = (front.payload.len() + 32) as f64;
            if self.tokens_bytes >= cost || self.tokens_bytes >= 1200.0 {
                self.tokens_bytes = (self.tokens_bytes - cost).max(-(cost));
                return self.fec_queue.pop_front();
            }
        }

        // Priority 2: Video packets (respect both IDR slice release_at and token bucket).
        if let Some(front) = self.video_queue.front() {
            if now < front.release_at {
                return None;
            }
            let cost = (front.payload.len() + 32) as f64;
            if self.tokens_bytes >= cost {
                self.tokens_bytes -= cost;
                let pkt = self.video_queue.pop_front().unwrap();
                if pkt.marker {
                    self.in_flight_frame_id = None;
                } else {
                    self.in_flight_frame_id = Some(pkt.frame_id);
                }
                return Some(pkt);
            }
        }

        None
    }

    /// Next `Instant` when a queued packet will become eligible to send.
    pub fn next_send_at(&self, now: Instant) -> Option<Instant> {
        if !self.audio_queue.is_empty() {
            return Some(now);
        }

        let mut soonest: Option<Instant> = None;

        if let Some(front) = self.fec_queue.front() {
            let cost = (front.payload.len() + 32) as f64;
            let t = self.time_for_tokens(cost, now);
            soonest = Some(t);
        }

        if let Some(front) = self.video_queue.front() {
            let cost = (front.payload.len() + 32) as f64;
            let token_ready = self.time_for_tokens(cost, now);
            let ready = token_ready.max(front.release_at);
            soonest = Some(match soonest {
                Some(s) => s.min(ready),
                None => ready,
            });
        }

        soonest
    }

    fn time_for_tokens(&self, cost: f64, now: Instant) -> Instant {
        if self.tokens_bytes >= cost {
            return now;
        }
        let deficit = cost - self.tokens_bytes;
        let bytes_per_sec = (self.cfg.pacing_bps as f64 / 8.0).max(37_500.0);
        let wait_secs = (deficit / bytes_per_sec).clamp(0.0002, 0.25);
        now + Duration::from_secs_f64(wait_secs)
    }

    fn refill(&mut self, now: Instant) {
        if now <= self.last_refill {
            return;
        }
        let dt = now.duration_since(self.last_refill).as_secs_f64();
        self.last_refill = now;
        let bytes_per_sec = (self.cfg.pacing_bps as f64) / 8.0;
        let cap = self.cfg.profile.max_burst_bytes as f64;
        self.tokens_bytes = (self.tokens_bytes + bytes_per_sec * dt).min(cap);
    }

    fn drop_stale_unstarted_pframes(&mut self, now: Instant, incoming_is_keyframe: bool) {
        let max_age = Duration::from_millis(self.cfg.profile.max_pframe_queue_ms);
        let max_packets = if self.cfg.profile.profile == NetworkProfile::Lan {
            512
        } else {
            320
        };

        // If a fresh keyframe arrives, purge queued unstarted P-frames behind the in-flight frame.
        if incoming_is_keyframe {
            let in_flight = self.in_flight_frame_id;
            let mut dropped_frames = std::collections::HashSet::new();
            self.video_queue.retain(|p| {
                let keep = Some(p.frame_id) == in_flight || p.is_keyframe;
                if !keep {
                    dropped_frames.insert(p.frame_id);
                }
                keep
            });
            self.frames_dropped += dropped_frames.len() as u64;
            return;
        }

        // Otherwise drop oldest complete unstarted P-frames if queue is backed up.
        while self.video_queue.len() > max_packets
            || self
                .video_queue
                .front()
                .is_some_and(|p| !p.is_keyframe && Some(p.frame_id) != self.in_flight_frame_id && now.saturating_duration_since(p.enqueued_at) > max_age)
        {
            let target_id = self
                .video_queue
                .iter()
                .find(|p| !p.is_keyframe && Some(p.frame_id) != self.in_flight_frame_id)
                .map(|p| p.frame_id);
            let Some(drop_id) = target_id else {
                break;
            };
            self.video_queue.retain(|p| p.frame_id != drop_id);
            self.frames_dropped += 1;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn make_frame(frame_id: u64, count: usize, pkt_size: usize, is_keyframe: bool) -> Vec<RtpPayloadPacket> {
        (0..count)
            .map(|i| RtpPayloadPacket {
                payload: Arc::from(vec![0x42u8; pkt_size].into_boxed_slice()),
                rtp_timestamp: (frame_id as u32) * 3000,
                marker: i + 1 == count,
                is_keyframe,
                frame_id,
                packet_index: i as u16,
                frame_packet_count: count as u16,
            })
            .collect()
    }

    #[test]
    fn test_audio_bypasses_video_keyframe_queue() {
        let now = Instant::now();
        let mut pacer = TokenBucketPacer::new(
            PacerConfig {
                pacing_bps: 4_000_000,
                target_fps: 30,
                profile: ProfileParams::for_profile(NetworkProfile::Cellular, 0),
            },
            now,
        );
        pacer.enqueue_video_frame(make_frame(1, 60, 1100, true), now);
        pacer.enqueue_audio(Arc::from(vec![1u8; 80].into_boxed_slice()), 960, now);

        let first = pacer.poll_packet(now).unwrap();
        assert_eq!(first.priority, PacketPriority::Audio);
    }

    #[test]
    fn test_idr_subframe_slicing_caps_microburst_on_5g() {
        let start = Instant::now();
        let profile = ProfileParams::for_profile(NetworkProfile::Cellular, 0);
        let max_burst = profile.max_burst_bytes;
        let mut pacer = TokenBucketPacer::new(
            PacerConfig {
                pacing_bps: 10_000_000, // 10 Mbps pacing
                target_fps: 30,
                profile,
            },
            start,
        );

        // 88 KiB 4K keyframe (80 x 1100B)
        pacer.enqueue_video_frame(make_frame(1, 80, 1100, true), start);

        // Measure bytes released in any 1 ms tick -> must stay well under max_burst!
        let mut sent = 0usize;
        let mut max_1ms_bytes = 0usize;
        let mut t = start;
        let mut last_sent_at = start;
        for _ in 0..300 {
            let mut tick_bytes = 0usize;
            while let Some(p) = pacer.poll_packet(t) {
                sent += 1;
                tick_bytes += p.payload.len();
                last_sent_at = t;
            }
            max_1ms_bytes = max_1ms_bytes.max(tick_bytes);
            if sent == 80 {
                break;
            }
            t += Duration::from_millis(1);
        }
        assert_eq!(sent, 80);
        assert!(
            max_1ms_bytes <= max_burst,
            "1ms burst {max_1ms_bytes} exceeded max_burst {max_burst}"
        );
        let spread = last_sent_at.duration_since(start).as_millis();
        assert!(spread >= 40, "IDR should be spread over >= 40ms on 5G, got {spread}ms");
    }

    #[test]
    fn test_frame_boundary_drop_never_corrupts_inflight_frame() {
        let start = Instant::now();
        let mut pacer = TokenBucketPacer::new(
            PacerConfig {
                pacing_bps: 2_000_000,
                target_fps: 30,
                profile: ProfileParams::for_profile(NetworkProfile::Wan, 0),
            },
            start,
        );

        // Start sending frame 1 (4 packets), send 1 packet so frame 1 is in-flight
        pacer.enqueue_video_frame(make_frame(1, 4, 1100, false), start);
        let p0 = pacer.poll_packet(start).unwrap();
        assert_eq!(p0.frame_id, 1);

        // Enqueue unstarted P-frame 2
        pacer.enqueue_video_frame(make_frame(2, 5, 1100, false), start);

        // Enqueue keyframe 3 -> must drop unstarted P-frame 2 completely, keep remaining packets of frame 1!
        pacer.enqueue_video_frame(make_frame(3, 4, 1100, true), start + Duration::from_millis(10));
        assert_eq!(pacer.frames_dropped(), 1);

        let mut remaining_ids = Vec::new();
        let mut t = start + Duration::from_millis(10);
        for _ in 0..200 {
            while let Some(p) = pacer.poll_packet(t) {
                remaining_ids.push(p.frame_id);
            }
            t += Duration::from_millis(2);
        }
        assert_eq!(remaining_ids, vec![1, 1, 1, 3, 3, 3, 3]);
    }
}
