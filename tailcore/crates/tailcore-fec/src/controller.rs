use tailcore_proto::{FecMode, NetworkProfile};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FecScheme {
    Disabled,
    FlexFec03,
    UlpFecRed,
}

#[derive(Debug, Clone)]
pub struct FecConfig {
    pub mode: FecMode,
    pub max_overhead_pct: u32,
    pub peer_supports_flexfec: bool,
    pub peer_supports_ulpfec: bool,
}

impl Default for FecConfig {
    fn default() -> Self {
        Self {
            mode: FecMode::Adaptive,
            max_overhead_pct: 30,
            peer_supports_flexfec: false,
            peer_supports_ulpfec: false,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FecDecision {
    pub scheme: FecScheme,
    pub overhead_pct: u32,
    pub keyframe_overhead_pct: u32,
}

/// Adaptive FEC overhead controller.
///
/// Rules (aligned with DESIGN_TAILCORE_RS.md):
/// - Clean LAN (`loss == 0`, `rtt < 12ms`): 0% overhead (zero wasted bandwidth).
/// - 5G Cellular jitter baseline: 8–12% steady, 20–25% keyframe protection.
/// - Loss tracking: tracks `1.5 * loss_rate + jitter_margin`, clamped to `max_overhead_pct`.
/// - High-RTT / severe congestion circuit breaker: caps or disables FEC if RTT > 140ms & loss > 20%.
#[derive(Debug, Clone)]
pub struct FecController {
    cfg: FecConfig,
    ewma_loss: f64,
    last_decision: FecDecision,
}

impl FecController {
    pub fn new(cfg: FecConfig) -> Self {
        let mut s = Self {
            cfg,
            ewma_loss: 0.0,
            last_decision: FecDecision {
                scheme: FecScheme::Disabled,
                overhead_pct: 0,
                keyframe_overhead_pct: 0,
            },
        };
        s.last_decision.scheme = s.negotiated_scheme();
        s
    }

    pub fn set_peer_capabilities(&mut self, flexfec: bool, ulpfec: bool) {
        self.cfg.peer_supports_flexfec = flexfec;
        self.cfg.peer_supports_ulpfec = ulpfec;
        self.last_decision.scheme = self.negotiated_scheme();
    }

    pub fn negotiated_scheme(&self) -> FecScheme {
        match self.cfg.mode {
            FecMode::Off => FecScheme::Disabled,
            FecMode::ForceFlex => {
                if self.cfg.peer_supports_flexfec {
                    FecScheme::FlexFec03
                } else {
                    FecScheme::Disabled
                }
            }
            FecMode::ForceUlp => {
                if self.cfg.peer_supports_ulpfec {
                    FecScheme::UlpFecRed
                } else {
                    FecScheme::Disabled
                }
            }
            FecMode::Adaptive => {
                if self.cfg.peer_supports_flexfec {
                    FecScheme::FlexFec03
                } else if self.cfg.peer_supports_ulpfec {
                    FecScheme::UlpFecRed
                } else {
                    FecScheme::Disabled
                }
            }
        }
    }

    pub fn update(
        &mut self,
        profile: NetworkProfile,
        rtt_ms: f64,
        jitter_ms: f64,
        loss_rate: f64,
    ) -> FecDecision {
        let scheme = self.negotiated_scheme();
        let clamped_loss = loss_rate.clamp(0.0, 1.0);
        self.ewma_loss = self.ewma_loss * 0.7 + clamped_loss * 0.3;

        if scheme == FecScheme::Disabled || self.cfg.max_overhead_pct == 0 {
            self.last_decision = FecDecision {
                scheme: FecScheme::Disabled,
                overhead_pct: 0,
                keyframe_overhead_pct: 0,
            };
            return self.last_decision;
        }

        // Severe relay congestion guard: avoid amplifying queue bloat on high-RTT congested links.
        if rtt_ms > 140.0 && self.ewma_loss > 0.20 {
            self.last_decision = FecDecision {
                scheme,
                overhead_pct: 0,
                keyframe_overhead_pct: 8.min(self.cfg.max_overhead_pct),
            };
            return self.last_decision;
        }

        let max_pct = self.cfg.max_overhead_pct.min(50);

        let (base_pct, kf_pct) = match profile {
            NetworkProfile::Lan => {
                if self.ewma_loss < 0.005 {
                    (0, 0)
                } else {
                    let p = ((self.ewma_loss * 150.0).ceil() as u32).clamp(4, max_pct);
                    (p, (p + 8).min(max_pct))
                }
            }
            NetworkProfile::Wan | NetworkProfile::Auto => {
                if self.ewma_loss < 0.003 && jitter_ms < 8.0 {
                    (0, 8.min(max_pct))
                } else {
                    let loss_term = (self.ewma_loss * 180.0).ceil() as u32;
                    let jitter_term = if jitter_ms > 12.0 { 4 } else { 0 };
                    let p = (loss_term + jitter_term).clamp(4, max_pct);
                    (p, (p + 10).min(max_pct))
                }
            }
            NetworkProfile::Cellular => {
                // 5G direct: proactive 8-12% baseline + 20-25% keyframe protection.
                let baseline = if jitter_ms > 20.0 { 12 } else { 8 };
                let loss_term = (self.ewma_loss * 180.0).ceil() as u32;
                let p = baseline.max(loss_term + 4).min(max_pct);
                let kf = (p + 12).max(20).min(max_pct);
                (p, kf)
            }
        };

        self.last_decision = FecDecision {
            scheme,
            overhead_pct: base_pct,
            keyframe_overhead_pct: kf_pct,
        };
        self.last_decision
    }

    pub fn current_decision(&self) -> FecDecision {
        self.last_decision
    }

    /// Number of FEC repair packets to emit for a group of `source_packets` media packets.
    pub fn repair_packet_count(&self, source_packets: usize, is_keyframe: bool) -> usize {
        if self.last_decision.scheme == FecScheme::Disabled || source_packets == 0 {
            return 0;
        }
        let pct = if is_keyframe {
            self.last_decision.keyframe_overhead_pct
        } else {
            self.last_decision.overhead_pct
        };
        if pct == 0 {
            return 0;
        }
        let raw = ((source_packets as u64) * (pct as u64)).div_ceil(100) as usize;
        raw.clamp(1, source_packets.min(12))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_clean_lan_has_zero_overhead_and_5g_has_proactive_protection() {
        let mut ctrl = FecController::new(FecConfig {
            mode: FecMode::Adaptive,
            max_overhead_pct: 30,
            peer_supports_flexfec: true,
            peer_supports_ulpfec: true,
        });

        let lan = ctrl.update(NetworkProfile::Lan, 2.0, 0.5, 0.0);
        assert_eq!(lan.scheme, FecScheme::FlexFec03);
        assert_eq!(lan.overhead_pct, 0);
        assert_eq!(ctrl.repair_packet_count(10, false), 0);

        let cell = ctrl.update(NetworkProfile::Cellular, 38.0, 24.0, 0.02);
        assert!(cell.overhead_pct >= 8 && cell.overhead_pct <= 30);
        assert!(cell.keyframe_overhead_pct >= 20);
        assert!(ctrl.repair_packet_count(10, true) >= 2);
    }
}
