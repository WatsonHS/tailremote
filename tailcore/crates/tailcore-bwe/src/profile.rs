use std::collections::VecDeque;

use tailcore_proto::NetworkProfile;

/// Tuning parameters derived from the active network profile (LAN / WAN / 5G Cellular).
#[derive(Debug, Clone, Copy)]
pub struct ProfileParams {
    pub profile: NetworkProfile,
    /// Pacing rate multiplier relative to target bitrate.
    pub pacing_multiplier: f64,
    /// Hard upper bound on a single token-bucket micro-burst (bytes).
    pub max_burst_bytes: usize,
    /// Number of frame intervals over which an oversized IDR keyframe is spread.
    pub idr_spread_frames: f64,
    /// Maximum time (ms) an IDR keyframe may be spread across.
    pub max_idr_spread_ms: f64,
    /// Overuse delay-gradient tolerance (ms) to distinguish 5G TDD jitter from real queuing.
    pub overuse_threshold_ms: f64,
    /// Queue drop horizon for unstarted P-frames (ms).
    pub max_pframe_queue_ms: u64,
}

impl ProfileParams {
    pub fn for_profile(profile: NetworkProfile, custom_burst_bytes: usize) -> Self {
        let mut p = match profile {
            NetworkProfile::Lan => Self {
                profile: NetworkProfile::Lan,
                pacing_multiplier: 2.5,
                max_burst_bytes: 64 * 1024,
                idr_spread_frames: 0.0,
                max_idr_spread_ms: 0.0,
                overuse_threshold_ms: 8.0,
                max_pframe_queue_ms: 140,
            },
            NetworkProfile::Wan | NetworkProfile::Auto => Self {
                profile: NetworkProfile::Wan,
                pacing_multiplier: 1.6,
                max_burst_bytes: 24 * 1024,
                idr_spread_frames: 1.5,
                max_idr_spread_ms: 48.0,
                overuse_threshold_ms: 14.0,
                max_pframe_queue_ms: 220,
            },
            NetworkProfile::Cellular => Self {
                profile: NetworkProfile::Cellular,
                pacing_multiplier: 1.25,
                max_burst_bytes: 16 * 1024,
                idr_spread_frames: 2.0,
                max_idr_spread_ms: 65.0,
                overuse_threshold_ms: 28.0,
                max_pframe_queue_ms: 240,
            },
        };
        if custom_burst_bytes > 0 {
            p.max_burst_bytes = custom_burst_bytes.clamp(4 * 1024, 128 * 1024);
        }
        p
    }
}

/// Sliding-window RTT/jitter classifier that infers LAN vs WAN vs Cellular (5G) when hint == Auto.
#[derive(Debug, Clone)]
pub struct ProfileClassifier {
    hint: NetworkProfile,
    rtt_samples_ms: VecDeque<f64>,
    jitter_ewma_ms: f64,
    inferred: NetworkProfile,
}

impl ProfileClassifier {
    const WINDOW: usize = 32;

    pub fn new(hint: NetworkProfile) -> Self {
        let inferred = match hint {
            NetworkProfile::Auto => NetworkProfile::Lan,
            explicit => explicit,
        };
        Self {
            hint,
            rtt_samples_ms: VecDeque::with_capacity(Self::WINDOW),
            jitter_ewma_ms: 0.0,
            inferred,
        }
    }

    pub fn set_hint(&mut self, hint: NetworkProfile) {
        self.hint = hint;
        if hint != NetworkProfile::Auto {
            self.inferred = hint;
        } else {
            self.recompute();
        }
    }

    pub fn record_sample(&mut self, rtt_ms: f64, jitter_ms: f64) {
        if rtt_ms.is_finite() && rtt_ms > 0.0 {
            if self.rtt_samples_ms.len() >= Self::WINDOW {
                self.rtt_samples_ms.pop_front();
            }
            self.rtt_samples_ms.push_back(rtt_ms);
        }
        if jitter_ms.is_finite() && jitter_ms >= 0.0 {
            if self.jitter_ewma_ms == 0.0 {
                self.jitter_ewma_ms = jitter_ms;
            } else {
                self.jitter_ewma_ms = self.jitter_ewma_ms * 0.8 + jitter_ms * 0.2;
            }
        }
        self.recompute();
    }

    pub fn current(&self) -> NetworkProfile {
        if self.hint != NetworkProfile::Auto {
            self.hint
        } else {
            self.inferred
        }
    }

    pub fn rtt_p10_p50_p90(&self) -> (f64, f64, f64) {
        if self.rtt_samples_ms.is_empty() {
            return (0.0, 0.0, 0.0);
        }
        let mut sorted: Vec<f64> = self.rtt_samples_ms.iter().copied().collect();
        sorted.sort_by(|a, b| a.total_cmp(b));
        let n = sorted.len();
        let p10 = sorted[(n - 1) / 10];
        let p50 = sorted[n / 2];
        let p90 = sorted[((n - 1) * 9) / 10];
        (p10, p50, p90)
    }

    pub fn jitter_spread_ms(&self) -> f64 {
        let (p10, _, p90) = self.rtt_p10_p50_p90();
        (p90 - p10).max(self.jitter_ewma_ms)
    }

    fn recompute(&mut self) {
        if self.hint != NetworkProfile::Auto {
            self.inferred = self.hint;
            return;
        }
        if self.rtt_samples_ms.is_empty() {
            return;
        }
        let (p10, p50, p90) = self.rtt_p10_p50_p90();
        let spread = (p90 - p10).max(self.jitter_ewma_ms);

        self.inferred = if p50 < 12.0 && spread < 6.0 {
            NetworkProfile::Lan
        } else if spread >= 18.0 || (p50 >= 25.0 && spread >= 12.0) {
            NetworkProfile::Cellular
        } else {
            NetworkProfile::Wan
        };
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_auto_classifier_lan_wan_cellular() {
        let mut c = ProfileClassifier::new(NetworkProfile::Auto);
        for _ in 0..10 {
            c.record_sample(2.0, 0.5);
        }
        assert_eq!(c.current(), NetworkProfile::Lan);

        let mut wan = ProfileClassifier::new(NetworkProfile::Auto);
        for _ in 0..10 {
            wan.record_sample(32.0, 2.0);
        }
        assert_eq!(wan.current(), NetworkProfile::Wan);

        let mut cell = ProfileClassifier::new(NetworkProfile::Auto);
        for rtt in [28.0, 35.0, 62.0, 31.0, 74.0, 38.0, 55.0, 30.0] {
            cell.record_sample(rtt, 18.0);
        }
        assert_eq!(cell.current(), NetworkProfile::Cellular);
    }
}
