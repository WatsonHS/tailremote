use std::collections::VecDeque;
use std::time::{Duration, Instant};

use tailcore_proto::NetworkProfile;

use crate::profile::{ProfileClassifier, ProfileParams};

#[derive(Debug, Clone)]
pub struct BweConfig {
    pub min_bitrate_bps: u64,
    pub max_bitrate_bps: u64,
    pub initial_bitrate_bps: u64,
    pub net_hint: NetworkProfile,
    pub custom_burst_bytes: usize,
}

impl Default for BweConfig {
    fn default() -> Self {
        Self {
            min_bitrate_bps: 300_000,
            max_bitrate_bps: 30_000_000,
            initial_bitrate_bps: 6_000_000,
            net_hint: NetworkProfile::Auto,
            custom_burst_bytes: 0,
        }
    }
}

/// Delay observation for standalone GCC / simulator tests.
#[derive(Debug, Clone, Copy)]
pub struct DelaySample {
    pub send_delta_ms: f64,
    pub recv_delta_ms: f64,
    pub acked_bps: u64,
    pub loss_rate: f64,
}

#[derive(Debug, Clone, Copy)]
pub struct BweDecision {
    pub available_bps: u64,
    pub video_target_bps: u64,
    pub pacing_bps: u64,
    pub fec_bps: u64,
    pub profile: NetworkProfile,
    pub idle_guarded: bool,
}

/// 5G-Jitter-Aware GCC Bandwidth Controller.
///
/// Operates both as:
/// 1. A supervisor over str0m's wire TWCC estimate (adding idle/occluded-Space jitter protection,
///    5G TDD jitter filtering, RTCP loss guard, and FEC headroom deduction), and
/// 2. A standalone delay+loss GCC estimator for deterministic simulation (`tailcore-sim`).
#[derive(Debug)]
pub struct BweController {
    cfg: BweConfig,
    classifier: ProfileClassifier,

    available_bps: u64,
    last_active_confirmed_bps: u64,
    fixed_bitrate_bps: Option<u64>,

    // Sliding 1-second media send window to detect idle / static desktop keepalive.
    sent_history: VecDeque<(Instant, usize)>,
    sent_bytes_window: usize,

    // Idle protection state (prevents occluded-Space / App Nap delay ramp from collapsing BWE).
    idle_since: Option<Instant>,
    transport_dipped_while_idle: bool,
    pending_transport_reset_bps: Option<u64>,

    // Latest RTCP RR feedback.
    rtt_ms: f64,
    jitter_ms: f64,
    loss_rate: f64,
    fec_overhead_pct: u32,

    // Standalone delay-gradient / trendline state (used in simulator & secondary check).
    accumulated_delay_ms: f64,
    smoothed_delay_ms: f64,
    delay_history: VecDeque<(f64, f64)>, // (time_ms, smoothed_delay_ms)
    trend_threshold_ms: f64,
    overuse_streak: u32,
    sim_clock_ms: f64,
    last_decrease_at: Option<Instant>,
    last_increase_at: Option<Instant>,
}

impl BweController {
    const SEND_WINDOW: Duration = Duration::from_millis(1000);
    const IDLE_SEND_THRESHOLD_BPS: u64 = 450_000;
    const ACTIVE_RESUME_THRESHOLD_BPS: u64 = 650_000;

    pub fn new(cfg: BweConfig) -> Self {
        let initial = cfg
            .initial_bitrate_bps
            .clamp(cfg.min_bitrate_bps, cfg.max_bitrate_bps);
        let classifier = ProfileClassifier::new(cfg.net_hint);
        Self {
            cfg,
            classifier,
            available_bps: initial,
            last_active_confirmed_bps: initial,
            fixed_bitrate_bps: None,
            sent_history: VecDeque::with_capacity(256),
            sent_bytes_window: 0,
            idle_since: None,
            transport_dipped_while_idle: false,
            pending_transport_reset_bps: None,
            rtt_ms: 0.0,
            jitter_ms: 0.0,
            loss_rate: 0.0,
            fec_overhead_pct: 0,
            accumulated_delay_ms: 0.0,
            smoothed_delay_ms: 0.0,
            delay_history: VecDeque::with_capacity(24),
            trend_threshold_ms: 12.5,
            overuse_streak: 0,
            sim_clock_ms: 0.0,
            last_decrease_at: None,
            last_increase_at: None,
        }
    }

    pub fn set_max_bitrate(&mut self, max_bps: u64) {
        self.cfg.max_bitrate_bps = max_bps.max(self.cfg.min_bitrate_bps);
        if self.available_bps > self.cfg.max_bitrate_bps {
            self.available_bps = self.cfg.max_bitrate_bps;
        }
        if self.last_active_confirmed_bps > self.cfg.max_bitrate_bps {
            self.last_active_confirmed_bps = self.cfg.max_bitrate_bps;
        }
    }

    pub fn set_net_hint(&mut self, hint: NetworkProfile) {
        self.cfg.net_hint = hint;
        self.classifier.set_hint(hint);
    }

    pub fn set_fixed_bitrate(&mut self, fixed_bps: Option<u64>) {
        self.fixed_bitrate_bps = fixed_bps.map(|b| b.max(self.cfg.min_bitrate_bps));
        if let Some(b) = self.fixed_bitrate_bps {
            self.available_bps = b;
            self.last_active_confirmed_bps = b;
        }
    }

    pub fn set_fec_overhead_pct(&mut self, pct: u32) {
        self.fec_overhead_pct = pct.min(50);
    }

    pub fn max_bitrate_bps(&self) -> u64 {
        self.cfg.max_bitrate_bps
    }

    pub fn min_bitrate_bps(&self) -> u64 {
        self.cfg.min_bitrate_bps
    }

    pub fn profile(&self) -> NetworkProfile {
        self.classifier.current()
    }

    pub fn profile_params(&self) -> ProfileParams {
        ProfileParams::for_profile(self.profile(), self.cfg.custom_burst_bytes)
    }

    pub fn rtt_ms(&self) -> f64 {
        self.rtt_ms
    }

    pub fn jitter_ms(&self) -> f64 {
        self.jitter_ms
    }

    pub fn loss_rate(&self) -> f64 {
        self.loss_rate
    }

    /// Record media bytes actually queued/transmitted (excluding padding/probes).
    pub fn on_media_sent(&mut self, bytes: usize, now: Instant) {
        self.prune_send_window(now);
        self.sent_history.push_back((now, bytes));
        self.sent_bytes_window = self.sent_bytes_window.saturating_add(bytes);

        let send_bps = self.media_send_bps(now);
        if send_bps >= Self::ACTIVE_RESUME_THRESHOLD_BPS {
            if self.idle_since.is_some() {
                self.idle_since = None;
                if self.transport_dipped_while_idle {
                    self.transport_dipped_while_idle = false;
                    self.pending_transport_reset_bps = Some(
                        self.last_active_confirmed_bps
                            .clamp(self.cfg.min_bitrate_bps, self.cfg.max_bitrate_bps),
                    );
                }
            }
        }
    }

    pub fn media_send_bps(&self, now: Instant) -> u64 {
        let Some(&(first_at, _)) = self.sent_history.front() else {
            return 0;
        };
        let elapsed = now
            .saturating_duration_since(first_at)
            .as_secs_f64()
            .clamp(0.25, Self::SEND_WINDOW.as_secs_f64());
        ((self.sent_bytes_window as f64) * 8.0 / elapsed) as u64
    }

    /// Take a pending transport-level BWE reset (e.g., resuming from idle occluded Space).
    pub fn take_transport_bwe_reset(&mut self) -> Option<u64> {
        self.pending_transport_reset_bps.take()
    }

    pub fn is_idle_guarded(&self, now: Instant) -> bool {
        if self.fixed_bitrate_bps.is_some() {
            return false;
        }
        let send_bps = self.media_send_bps(now);
        send_bps < Self::IDLE_SEND_THRESHOLD_BPS && self.loss_rate < 0.02
    }

    /// Feed RTCP Receiver Report / PeerStats telemetry.
    pub fn on_rtcp_stats(&mut self, rtt_ms: f64, loss_rate: f64, jitter_ms: f64, now: Instant) {
        if rtt_ms.is_finite() && rtt_ms > 0.0 {
            self.rtt_ms = rtt_ms;
        }
        if jitter_ms.is_finite() && jitter_ms >= 0.0 {
            self.jitter_ms = jitter_ms;
        }
        if loss_rate.is_finite() && loss_rate >= 0.0 {
            self.loss_rate = loss_rate.clamp(0.0, 1.0);
        }
        self.classifier.record_sample(self.rtt_ms, self.jitter_ms);

        // Emergency loss backoff when active and severe loss occurs (> 10%).
        if self.fixed_bitrate_bps.is_none()
            && !self.is_idle_guarded(now)
            && self.loss_rate > 0.10
            && self.can_decrease(now, Duration::from_millis(300))
        {
            let factor = (1.0 - 0.5 * self.loss_rate).clamp(0.60, 0.90);
            let reduced = ((self.available_bps as f64) * factor) as u64;
            self.available_bps = reduced.clamp(self.cfg.min_bitrate_bps, self.cfg.max_bitrate_bps);
            self.last_decrease_at = Some(now);
        }
    }

    /// Feed a raw TWCC/REMB bandwidth estimate from the WebRTC transport (`str0m`).
    pub fn on_transport_bwe_estimate(&mut self, raw_estimate_bps: u64, now: Instant) -> BweDecision {
        self.prune_send_window(now);
        if self.fixed_bitrate_bps.is_some() {
            return self.decision(now);
        }

        let clamped_raw = raw_estimate_bps.clamp(self.cfg.min_bitrate_bps, self.cfg.max_bitrate_bps);
        let send_bps = self.media_send_bps(now);

        if send_bps < Self::IDLE_SEND_THRESHOLD_BPS && self.loss_rate < 0.02 {
            // Application-limited / idle static screen keepalive:
            // Do NOT allow scheduling jitter / occluded-Space delay ramps to collapse BWE!
            if self.idle_since.is_none() {
                self.idle_since = Some(now);
            }
            if clamped_raw < (self.last_active_confirmed_bps as f64 * 0.75) as u64 {
                self.transport_dipped_while_idle = true;
            }
            // Allow upward discovery even while idle, but hold the protected floor on dips.
            let floor = self
                .last_active_confirmed_bps
                .clamp(self.cfg.min_bitrate_bps, self.cfg.max_bitrate_bps);
            self.available_bps = self.available_bps.max(floor).max(clamped_raw);
        } else {
            // Active video transmission.
            if self.idle_since.is_some() {
                self.idle_since = None;
                if self.transport_dipped_while_idle
                    && clamped_raw < (self.last_active_confirmed_bps as f64 * 0.75) as u64
                {
                    // Resume guard: reset transport BWE back to pre-idle confirmed capacity once.
                    self.transport_dipped_while_idle = false;
                    self.pending_transport_reset_bps = Some(
                        self.last_active_confirmed_bps
                            .clamp(self.cfg.min_bitrate_bps, self.cfg.max_bitrate_bps),
                    );
                    self.available_bps = self
                        .last_active_confirmed_bps
                        .clamp(self.cfg.min_bitrate_bps, self.cfg.max_bitrate_bps);
                    return self.decision(now);
                }
                self.transport_dipped_while_idle = false;
            }

            // On 5G cellular, damp isolated single-sample downward spikes when there is zero loss.
            let profile = self.profile();
            if profile == NetworkProfile::Cellular
                && clamped_raw < self.available_bps
                && self.loss_rate < 0.015
            {
                let blended = ((self.available_bps as f64) * 0.45 + (clamped_raw as f64) * 0.55) as u64;
                self.available_bps = blended.clamp(self.cfg.min_bitrate_bps, self.cfg.max_bitrate_bps);
            } else {
                self.available_bps = clamped_raw;
            }

            if self.loss_rate < 0.03 {
                self.last_active_confirmed_bps = self.available_bps;
            }
        }

        self.decision(now)
    }

    /// Standalone 5G-jitter-aware GCC update step (for unit tests and `tailcore-sim`).
    pub fn on_delay_sample(&mut self, sample: DelaySample, now: Instant) -> BweDecision {
        self.prune_send_window(now);
        if self.fixed_bitrate_bps.is_some() {
            return self.decision(now);
        }

        self.loss_rate = sample.loss_rate.clamp(0.0, 1.0);
        let send_bps = self.media_send_bps(now).max(sample.acked_bps);

        // Idle guard: static screen keepalive must not collapse BWE on delay ramp.
        if send_bps < Self::IDLE_SEND_THRESHOLD_BPS && self.loss_rate < 0.02 {
            if self.idle_since.is_none() {
                self.idle_since = Some(now);
            }
            return self.decision(now);
        }
        self.idle_since = None;

        // Inter-arrival delay gradient & smoothed trendline slope.
        let delta_ms = sample.recv_delta_ms - sample.send_delta_ms;
        self.sim_clock_ms += sample.recv_delta_ms.max(1.0);
        self.accumulated_delay_ms = (self.accumulated_delay_ms + delta_ms).clamp(-500.0, 2000.0);
        self.smoothed_delay_ms = 0.85 * self.smoothed_delay_ms + 0.15 * self.accumulated_delay_ms;

        if self.delay_history.len() >= 20 {
            self.delay_history.pop_front();
        }
        self.delay_history
            .push_back((self.sim_clock_ms, self.smoothed_delay_ms));

        let slope = self.linear_regression_slope();
        let params = self.profile_params();
        let effective_threshold = self.trend_threshold_ms.max(params.overuse_threshold_ms);
        let modified_trend = (self.delay_history.len() as f64).min(20.0) * slope * 4.0;

        // Adapt threshold slowly so persistent 5G TDD jitter doesn't trigger false overuse.
        let k = if modified_trend.abs() < self.trend_threshold_ms {
            0.0087
        } else {
            0.039
        };
        let dt_ms = sample.recv_delta_ms.clamp(1.0, 200.0);
        self.trend_threshold_ms = (self.trend_threshold_ms
            + k * (modified_trend.abs() - self.trend_threshold_ms) * dt_ms / 1000.0)
            .clamp(6.0, 60.0);

        let is_overuse = modified_trend > effective_threshold;
        if is_overuse {
            self.overuse_streak += 1;
        } else {
            self.overuse_streak = 0;
        }

        // Require 2+ consecutive overuse samples on Cellular/5G to reject single TDD slot jitter.
        let required_streak = match params.profile {
            NetworkProfile::Cellular => 3,
            NetworkProfile::Wan | NetworkProfile::Auto => 2,
            NetworkProfile::Lan => 1,
        };

        if (self.overuse_streak >= required_streak || self.loss_rate > 0.08)
            && self.can_decrease(now, Duration::from_millis(200))
        {
            let target_base = if sample.acked_bps > 0 {
                (sample.acked_bps as f64 * 0.85) as u64
            } else {
                (self.available_bps as f64 * 0.85) as u64
            };
            let capped = target_base.min((self.available_bps as f64 * 0.85) as u64);
            self.available_bps = capped.clamp(self.cfg.min_bitrate_bps, self.cfg.max_bitrate_bps);
            self.accumulated_delay_ms *= 0.25;
            self.smoothed_delay_ms *= 0.25;
            self.overuse_streak = 0;
            self.last_decrease_at = Some(now);
        } else if modified_trend < effective_threshold * 0.5
            && self.loss_rate < 0.02
            && self.can_increase(now, Duration::from_millis(100))
        {
            // Multiplicative + additive AIMD recovery.
            let mult_inc = ((self.available_bps as f64) * 1.08) as u64;
            let add_inc = self.available_bps.saturating_add(150_000);
            let next = mult_inc.max(add_inc);
            // Bound growth relative to acked throughput so we don't overshoot wildly when app-limited.
            let ack_cap = if sample.acked_bps > 0 {
                (sample.acked_bps as f64 * 1.65) as u64 + 600_000
            } else {
                self.cfg.max_bitrate_bps
            };
            self.available_bps = next
                .min(ack_cap)
                .clamp(self.cfg.min_bitrate_bps, self.cfg.max_bitrate_bps);
            self.last_active_confirmed_bps = self.available_bps;
            self.last_increase_at = Some(now);
        }

        self.decision(now)
    }

    pub fn decision(&self, now: Instant) -> BweDecision {
        let params = self.profile_params();
        let avail = self
            .fixed_bitrate_bps
            .unwrap_or(self.available_bps)
            .clamp(self.cfg.min_bitrate_bps, self.cfg.max_bitrate_bps);

        let fec_pct = if self.fixed_bitrate_bps.is_some() {
            0
        } else {
            self.fec_overhead_pct
        };
        let video_target = ((avail as u128 * 100) / (100 + fec_pct as u128)) as u64;
        let video_target = video_target.clamp(self.cfg.min_bitrate_bps, self.cfg.max_bitrate_bps);
        let fec_bps = avail.saturating_sub(video_target);

        let pacing_bps = ((avail as f64) * params.pacing_multiplier) as u64;
        let pacing_bps = pacing_bps.max(avail.saturating_add(500_000));

        BweDecision {
            available_bps: avail,
            video_target_bps: video_target,
            pacing_bps,
            fec_bps,
            profile: params.profile,
            idle_guarded: self.is_idle_guarded(now),
        }
    }

    fn prune_send_window(&mut self, now: Instant) {
        while let Some(&(ts, bytes)) = self.sent_history.front() {
            if now.saturating_duration_since(ts) > Self::SEND_WINDOW {
                self.sent_history.pop_front();
                self.sent_bytes_window = self.sent_bytes_window.saturating_sub(bytes);
            } else {
                break;
            }
        }
    }

    fn can_decrease(&self, now: Instant, min_gap: Duration) -> bool {
        self.last_decrease_at
            .map(|t| now.saturating_duration_since(t) >= min_gap)
            .unwrap_or(true)
    }

    fn can_increase(&self, now: Instant, min_gap: Duration) -> bool {
        self.last_increase_at
            .map(|t| now.saturating_duration_since(t) >= min_gap)
            .unwrap_or(true)
    }

    fn linear_regression_slope(&self) -> f64 {
        let n = self.delay_history.len();
        if n < 4 {
            return 0.0;
        }
        let mut sum_x = 0.0;
        let mut sum_y = 0.0;
        for &(x, y) in &self.delay_history {
            sum_x += x;
            sum_y += y;
        }
        let mean_x = sum_x / n as f64;
        let mean_y = sum_y / n as f64;
        let mut num = 0.0;
        let mut den = 0.0;
        for &(x, y) in &self.delay_history {
            let dx = x - mean_x;
            num += dx * (y - mean_y);
            den += dx * dx;
        }
        if den <= 1e-6 { 0.0 } else { num / den }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_idle_occluded_space_jitter_does_not_collapse_bwe() {
        let start = Instant::now();
        let mut bwe = BweController::new(BweConfig {
            min_bitrate_bps: 300_000,
            max_bitrate_bps: 25_000_000,
            initial_bitrate_bps: 6_000_000,
            net_hint: NetworkProfile::Wan,
            custom_burst_bytes: 0,
        });

        // Phase 1: Active high-entropy stream (~8 Mbps)
        for i in 0..30 {
            let t = start + Duration::from_millis(i * 33);
            bwe.on_media_sent(32_000, t);
            bwe.on_transport_bwe_estimate(12_000_000, t);
        }
        let before_idle = bwe.decision(start + Duration::from_secs(1)).available_bps;
        assert!(before_idle >= 10_000_000);

        // Phase 2: Idle static screen (~100 kbps) + severe transport BWE dip from occluded delay ramp
        let t_idle_start = start + Duration::from_millis(2200);
        for i in 0..20 {
            let t = t_idle_start + Duration::from_millis(i * 50);
            bwe.on_media_sent(600, t); // ~96 kbps
            let dec = bwe.on_transport_bwe_estimate(400_000, t);
            assert!(
                dec.available_bps >= (before_idle as f64 * 0.70) as u64,
                "Idle jitter collapsed BWE from {before_idle} to {}",
                dec.available_bps
            );
        }

        // Phase 3: Active desktop resumes -> should emit a transport BWE reset to pre-idle capacity!
        let t_resume = t_idle_start + Duration::from_millis(1200);
        for i in 0..10 {
            bwe.on_media_sent(30_000, t_resume + Duration::from_millis(i * 33));
        }
        assert!(bwe.take_transport_bwe_reset().is_some());
    }

    #[test]
    fn test_active_step_down_and_recovery_20_2_10() {
        let start = Instant::now();
        let mut bwe = BweController::new(BweConfig {
            min_bitrate_bps: 300_000,
            max_bitrate_bps: 25_000_000,
            initial_bitrate_bps: 8_000_000,
            net_hint: NetworkProfile::Wan,
            custom_burst_bytes: 0,
        });

        // Active 20 Mbps
        let mut now = start;
        for _ in 0..40 {
            now += Duration::from_millis(50);
            bwe.on_media_sent(60_000, now);
            bwe.on_delay_sample(
                DelaySample {
                    send_delta_ms: 50.0,
                    recv_delta_ms: 50.0,
                    acked_bps: 10_000_000,
                    loss_rate: 0.0,
                },
                now,
            );
        }
        let p1 = bwe.decision(now).available_bps;
        assert!(p1 > 8_000_000, "p1={p1}");

        // Step down to 2 Mbps bottleneck (queuing delay increases + acked drops to 1.9 Mbps)
        for _ in 0..30 {
            now += Duration::from_millis(100);
            bwe.on_media_sent(25_000, now);
            bwe.on_delay_sample(
                DelaySample {
                    send_delta_ms: 50.0,
                    recv_delta_ms: 85.0,
                    acked_bps: 1_800_000,
                    loss_rate: 0.05,
                },
                now,
            );
        }
        let p2 = bwe.decision(now).available_bps;
        assert!(p2 < 2_000_000, "p2 should drop < 2 Mbps, got {p2}");

        // Step up to 10 Mbps recovery (no delay growth, 0% loss)
        for _ in 0..50 {
            now += Duration::from_millis(100);
            let cur = bwe.decision(now).available_bps;
            bwe.on_media_sent((cur / 80) as usize, now);
            bwe.on_delay_sample(
                DelaySample {
                    send_delta_ms: 50.0,
                    recv_delta_ms: 49.5,
                    acked_bps: cur.min(9_500_000),
                    loss_rate: 0.0,
                },
                now,
            );
        }
        let p3 = bwe.decision(now).available_bps;
        assert!(p3 > 4_000_000, "p3 should recover > 4 Mbps, got {p3}");
    }

    #[test]
    fn test_fec_headroom_deduction() {
        let now = Instant::now();
        let mut bwe = BweController::new(BweConfig {
            min_bitrate_bps: 300_000,
            max_bitrate_bps: 20_000_000,
            initial_bitrate_bps: 10_000_000,
            net_hint: NetworkProfile::Cellular,
            custom_burst_bytes: 0,
        });
        bwe.set_fec_overhead_pct(25);
        let d = bwe.decision(now);
        assert_eq!(d.available_bps, 10_000_000);
        assert_eq!(d.video_target_bps, 8_000_000);
        assert_eq!(d.fec_bps, 2_000_000);
    }
}
