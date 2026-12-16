use std::sync::Arc;
use std::time::{Duration, Instant};

use tailcore_bwe::{BweConfig, BweController, DelaySample, PacerConfig, ProfileParams, TokenBucketPacer};
use tailcore_fec::{
    encode_flexfec_group, encode_ulpfec_group, recover_single_flexfec, recover_single_ulpfec,
    FecConfig, FecController, SourcePacketRef,
};
use tailcore_proto::{FecMode, NetworkProfile, RtpPayloadPacket};

/// Deterministic PRNG (xorshift64*) for reproducible 5G chaos benchmarks.
pub struct Rng64(u64);

impl Rng64 {
    pub fn new(seed: u64) -> Self {
        Self(seed.max(1))
    }

    pub fn next_u64(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.0 = x;
        x.wrapping_mul(0x2545_F491_4F6C_DD1D)
    }

    pub fn next_f64(&mut self) -> f64 {
        ((self.next_u64() >> 11) as f64) / ((1u64 << 53) as f64)
    }
}

/// Simulated 5G uplink token-bucket bottleneck with shallow queue (models home/cellular router).
pub struct BottleneckLink {
    pub rate_bps: u64,
    pub queue_cap_bytes: usize,
    queue_bytes: f64,
    last_ts: Instant,
    pub dropped_packets: usize,
    pub forwarded_packets: usize,
}

impl BottleneckLink {
    pub fn new(rate_bps: u64, queue_cap_bytes: usize, start: Instant) -> Self {
        Self {
            rate_bps,
            queue_cap_bytes,
            queue_bytes: 0.0,
            last_ts: start,
            dropped_packets: 0,
            forwarded_packets: 0,
        }
    }

    pub fn submit(&mut self, pkt_bytes: usize, now: Instant) -> bool {
        if now > self.last_ts {
            let dt = now.duration_since(self.last_ts).as_secs_f64();
            self.last_ts = now;
            let drained = (self.rate_bps as f64 / 8.0) * dt;
            self.queue_bytes = (self.queue_bytes - drained).max(0.0);
        }
        if self.queue_bytes + pkt_bytes as f64 > self.queue_cap_bytes as f64 {
            self.dropped_packets += 1;
            false
        } else {
            self.queue_bytes += pkt_bytes as f64;
            self.forwarded_packets += 1;
            true
        }
    }
}

#[derive(Debug, Clone)]
pub struct ChaosBenchmarkReport {
    pub unpaced_idr_drop_rate: f64,
    pub paced_idr_drop_rate: f64,
    pub flexfec_recovery_rate: f64,
    pub ulpfec_recovery_rate: f64,
    pub bwe_5g_jitter_min_bps: u64,
}

/// Run the full 5G chaos benchmark validating Pacer burst smoothing, FEC recovery, and BWE stability.
pub fn run_5g_chaos_benchmark() -> ChaosBenchmarkReport {
    let start = Instant::now();

    // 1. Unpaced vs Paced 90 KiB 4K IDR over 15 Mbps 5G uplink with 24 KiB router micro-burst cap.
    let mut unpaced_link = BottleneckLink::new(15_000_000, 24 * 1024, start);
    for _ in 0..80 {
        unpaced_link.submit(1140, start);
    }
    let unpaced_idr_drop_rate =
        unpaced_link.dropped_packets as f64 / (unpaced_link.dropped_packets + unpaced_link.forwarded_packets) as f64;

    let mut paced_link = BottleneckLink::new(15_000_000, 24 * 1024, start);
    let profile = ProfileParams::for_profile(NetworkProfile::Cellular, 0);
    let mut pacer = TokenBucketPacer::new(
        PacerConfig {
            pacing_bps: 10_000_000,
            target_fps: 60,
            profile,
        },
        start,
    );
    let idr_pkts: Vec<RtpPayloadPacket> = (0..80)
        .map(|i| RtpPayloadPacket {
            payload: Arc::from(vec![0x77u8; 1100].into_boxed_slice()),
            rtp_timestamp: 90_000,
            marker: i == 79,
            is_keyframe: true,
            frame_id: 1,
            packet_index: i as u16,
            frame_packet_count: 80,
        })
        .collect();
    pacer.enqueue_video_frame(idr_pkts, start);
    let mut t = start;
    for _ in 0..200 {
        while let Some(pkt) = pacer.poll_packet(t) {
            paced_link.submit(pkt.payload.len() + 40, t);
        }
        t += Duration::from_millis(1);
    }
    let paced_idr_drop_rate =
        paced_link.dropped_packets as f64 / (paced_link.dropped_packets + paced_link.forwarded_packets).max(1) as f64;

    // 2. FlexFEC-03 & ULPFEC recovery rate under 2.5% random loss across 120 frames (20 packets/frame).
    let mut rng = Rng64::new(0x56_CAFE_2026);
    let mut fec_ctrl = FecController::new(FecConfig {
        mode: FecMode::Adaptive,
        max_overhead_pct: 30,
        peer_supports_flexfec: true,
        peer_supports_ulpfec: true,
    });
    fec_ctrl.update(NetworkProfile::Cellular, 38.0, 25.0, 0.025);

    let mut flex_lost = 0usize;
    let mut flex_recovered = 0usize;
    let mut ulp_lost = 0usize;
    let mut ulp_recovered = 0usize;

    for frame in 0..120u32 {
        let is_kf = frame % 30 == 0;
        let k = if is_kf { 24 } else { 12 };
        let repair_n = fec_ctrl.repair_packet_count(k, is_kf).max(3);
        let payloads: Vec<Vec<u8>> = (0..k)
            .map(|i| vec![((frame as usize + i * 13) & 0xFF) as u8; 1050])
            .collect();
        let sources: Vec<SourcePacketRef<'_>> = payloads
            .iter()
            .enumerate()
            .map(|(i, p)| SourcePacketRef {
                seq_no: (frame as u16).wrapping_mul(32).wrapping_add(i as u16),
                timestamp: frame * 3000,
                payload_type: 96,
                marker: i + 1 == k,
                has_extension: false,
                payload: p.as_slice(),
            })
            .collect();

        let flex_fecs = encode_flexfec_group(0xABCD_1234, &sources, repair_n);
        let ulp_fecs = encode_ulpfec_group(&sources, repair_n);

        // Apply 2.5% random loss independently to source & repair packets.
        let mut received_owned: Vec<(u16, u32, u8, bool, Vec<u8>)> = Vec::with_capacity(k);
        let mut frame_lost = 0usize;
        for s in &sources {
            if rng.next_f64() < 0.025 {
                frame_lost += 1;
            } else {
                received_owned.push((s.seq_no, s.timestamp, s.payload_type, s.marker, s.payload.to_vec()));
            }
        }
        flex_lost += frame_lost;
        ulp_lost += frame_lost;

        let kept_flex: Vec<&[u8]> = flex_fecs
            .iter()
            .filter(|_| rng.next_f64() >= 0.025)
            .map(|f| f.bytes.as_slice())
            .collect();
        let kept_ulp: Vec<&[u8]> = ulp_fecs
            .iter()
            .filter(|_| rng.next_f64() >= 0.025)
            .map(|u| u.bytes.as_slice())
            .collect();

        // Iterative peeling recovery for FlexFEC-03
        let mut flex_pool = received_owned.clone();
        loop {
            let mut progress = false;
            let refs: Vec<SourcePacketRef<'_>> = flex_pool
                .iter()
                .map(|(s, ts, pt, m, b)| SourcePacketRef {
                    seq_no: *s,
                    timestamp: *ts,
                    payload_type: *pt,
                    marker: *m,
                    has_extension: false,
                    payload: b.as_slice(),
                })
                .collect();
            for &fb in &kept_flex {
                if let Some(r) = recover_single_flexfec(fb, &refs) {
                    if !flex_pool.iter().any(|x| x.0 == r.0) {
                        flex_pool.push(r);
                        flex_recovered += 1;
                        progress = true;
                        break;
                    }
                }
            }
            if !progress {
                break;
            }
        }

        // Iterative peeling recovery for ULPFEC
        let mut ulp_pool = received_owned;
        loop {
            let mut progress = false;
            let refs: Vec<SourcePacketRef<'_>> = ulp_pool
                .iter()
                .map(|(s, ts, pt, m, b)| SourcePacketRef {
                    seq_no: *s,
                    timestamp: *ts,
                    payload_type: *pt,
                    marker: *m,
                    has_extension: false,
                    payload: b.as_slice(),
                })
                .collect();
            for &ub in &kept_ulp {
                if let Some(r) = recover_single_ulpfec(ub, &refs) {
                    if !ulp_pool.iter().any(|x| x.0 == r.0) {
                        ulp_pool.push(r);
                        ulp_recovered += 1;
                        progress = true;
                        break;
                    }
                }
            }
            if !progress {
                break;
            }
        }
    }

    let flexfec_recovery_rate = flex_recovered as f64 / flex_lost.max(1) as f64;
    let ulpfec_recovery_rate = ulp_recovered as f64 / ulp_lost.max(1) as f64;

    // 3. 5G TDD jitter resilience test (zero-mean oscillatory 15-65ms TDD jitter at 8 Mbps, 0.5% loss).
    let mut bwe = BweController::new(BweConfig {
        min_bitrate_bps: 300_000,
        max_bitrate_bps: 20_000_000,
        initial_bitrate_bps: 8_000_000,
        net_hint: NetworkProfile::Cellular,
        custom_burst_bytes: 0,
    });
    let mut sim_t = start;
    let mut min_bps = u64::MAX;
    let jitter_pattern: [f64; 8] = [12.0, -11.0, 18.0, -17.0, 8.0, -9.0, 15.0, -15.0];
    for step in 0..80 {
        sim_t += Duration::from_millis(50);
        bwe.on_media_sent(50_000, sim_t);
        let j = jitter_pattern[step % jitter_pattern.len()];
        let dec = bwe.on_delay_sample(
            DelaySample {
                send_delta_ms: 50.0,
                recv_delta_ms: (50.0_f64 + j).max(10.0),
                acked_bps: 8_000_000,
                loss_rate: 0.005,
            },
            sim_t,
        );
        min_bps = min_bps.min(dec.available_bps);
    }

    ChaosBenchmarkReport {
        unpaced_idr_drop_rate,
        paced_idr_drop_rate,
        flexfec_recovery_rate,
        ulpfec_recovery_rate,
        bwe_5g_jitter_min_bps: min_bps,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_5g_chaos_benchmark_meets_phase2a_targets() {
        let rep = run_5g_chaos_benchmark();
        assert!(
            rep.unpaced_idr_drop_rate > 0.50,
            "Unpaced 4K IDR should overflow 24 KiB 5G buffer, got {:.1}%",
            rep.unpaced_idr_drop_rate * 100.0
        );
        assert_eq!(
            rep.paced_idr_drop_rate, 0.0,
            "Paced 4K IDR must achieve 0% overflow drops, got {:.1}%",
            rep.paced_idr_drop_rate * 100.0
        );
        assert!(
            rep.flexfec_recovery_rate >= 0.80,
            "FlexFEC-03 recovery rate should be >= 80%, got {:.1}%",
            rep.flexfec_recovery_rate * 100.0
        );
        assert!(
            rep.ulpfec_recovery_rate >= 0.80,
            "ULPFEC recovery rate should be >= 80%, got {:.1}%",
            rep.ulpfec_recovery_rate * 100.0
        );
        assert!(
            rep.bwe_5g_jitter_min_bps >= 5_000_000,
            "5G TDD jitter should not collapse 8 Mbps BWE below 5 Mbps, min={}",
            rep.bwe_5g_jitter_min_bps
        );
    }
}
