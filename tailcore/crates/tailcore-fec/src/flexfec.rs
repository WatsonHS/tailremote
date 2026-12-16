use crate::ulpfec::SourcePacketRef;

/// Generated RFC 8627 FlexFEC-03 repair packet (R=0, F=0 flexible bitmask mode).
#[derive(Debug, Clone)]
pub struct FlexFecPacket {
    pub protected_ssrc: u32,
    pub sn_base: u16,
    pub mask_46: u64,
    pub long_mask: bool,
    pub bytes: Vec<u8>,
}

/// Encode `repair_count` RFC 8627 FlexFEC-03 packets for `sources` (up to 46 packets/group).
///
/// Uses interleaved stride groups plus orthogonal row blocks when `repair_count >= 3` for 2D peeling recovery.
pub fn encode_flexfec_group(
    protected_ssrc: u32,
    sources: &[SourcePacketRef<'_>],
    repair_count: usize,
) -> Vec<FlexFecPacket> {
    if sources.is_empty() || repair_count == 0 {
        return Vec::new();
    }
    let count = sources.len().min(46);
    let slice = &sources[..count];
    let sn_base = slice[0].seq_no;
    let long_mask = count > 15;
    let repair_count = repair_count.min(count).max(1);

    let mut groups: Vec<Vec<usize>> = Vec::with_capacity(repair_count);
    if repair_count <= 2 {
        for r in 0..repair_count {
            let idxs: Vec<usize> = (0..count).filter(|i| i % repair_count == r).collect();
            if !idxs.is_empty() {
                groups.push(idxs);
            }
        }
    } else {
        let col_groups = (repair_count + 1) / 2;
        let row_groups = repair_count - col_groups;
        for r in 0..col_groups {
            let idxs: Vec<usize> = (0..count).filter(|i| i % col_groups == r).collect();
            if !idxs.is_empty() {
                groups.push(idxs);
            }
        }
        let chunk = count.div_ceil(row_groups);
        for g in 0..row_groups {
            let start = g * chunk;
            let end = (start + chunk).min(count);
            if start < end {
                groups.push((start..end).collect());
            }
        }
    }

    let mut out = Vec::with_capacity(groups.len());
    for idxs in groups {
        let mut mask: u64 = 0;
        let mut max_len: usize = 0;
        let mut b1_xor: u8 = 0;
        let mut ts_xor: u32 = 0;
        let mut len_xor: u16 = 0;
        let mask_bits = if long_mask { 46 } else { 15 };

        for &idx in &idxs {
            let pkt = &slice[idx];
            let delta = pkt.seq_no.wrapping_sub(sn_base) as usize;
            if delta >= mask_bits {
                continue;
            }
            mask |= 1u64 << (mask_bits - 1 - delta);
            max_len = max_len.max(pkt.payload.len());
            b1_xor ^= ((pkt.marker as u8) << 7) | (pkt.payload_type & 0x7F);
            ts_xor ^= pkt.timestamp;
            len_xor ^= pkt.payload.len() as u16;
        }

        if mask == 0 {
            continue;
        }

        let mut xor_payload = vec![0u8; max_len];
        for &idx in &idxs {
            let pkt = &slice[idx];
            for (dst, &src) in xor_payload.iter_mut().zip(pkt.payload.iter()) {
                *dst ^= src;
            }
        }

        // RFC 8627 §4.2.2.1 (R=0, F=0):
        //  0: R(0)|F(0)|P|X|CC (1 byte)
        //  1: M|PT recovery (1 byte)
        //  2..4: Length recovery (u16 BE)
        //  4..8: TS recovery (u32 BE)
        //  8: SSRCCount (=1)
        //  9..12: Reserved (0)
        // 12..16: SSRC_0 (u32 BE)
        // 16..18: SN base_0 (u16 BE)
        // 18..20 (15-bit mask: K=1 | 15 bits) OR 18..24 (K=0 | 15 bits, K2=1 | 31 bits)
        let mask_len = if long_mask { 6 } else { 2 };
        let mut bytes = Vec::with_capacity(18 + mask_len + max_len);
        bytes.push(0x00); // R=0, F=0, P=0, X=0, CC=0
        bytes.push(b1_xor);
        bytes.extend_from_slice(&len_xor.to_be_bytes());
        bytes.extend_from_slice(&ts_xor.to_be_bytes());
        bytes.push(1); // SSRCCount = 1
        bytes.extend_from_slice(&[0, 0, 0]);
        bytes.extend_from_slice(&protected_ssrc.to_be_bytes());
        bytes.extend_from_slice(&sn_base.to_be_bytes());

        if long_mask {
            let hi15 = ((mask >> 31) & 0x7FFF) as u16; // K=0 (more mask follows)
            let lo31 = (mask & 0x7FFF_FFFF) as u32 | 0x8000_0000; // K2=1 (last mask word)
            bytes.extend_from_slice(&hi15.to_be_bytes());
            bytes.extend_from_slice(&lo31.to_be_bytes());
        } else {
            let w = (mask as u16 & 0x7FFF) | 0x8000; // K=1 (single 15-bit mask)
            bytes.extend_from_slice(&w.to_be_bytes());
        }
        bytes.extend_from_slice(&xor_payload);

        out.push(FlexFecPacket {
            protected_ssrc,
            sn_base,
            mask_46: mask,
            long_mask,
            bytes,
        });
    }

    out
}

/// Recover a single missing source packet from a FlexFEC-03 packet and the received source packets.
pub fn recover_single_flexfec(
    fec_bytes: &[u8],
    received: &[SourcePacketRef<'_>],
) -> Option<(u16, u32, u8, bool, Vec<u8>)> {
    if fec_bytes.len() < 20 {
        return None;
    }
    if (fec_bytes[0] & 0xC0) != 0 {
        return None; // Only R=0, F=0 flexible bitmask mode
    }
    let b1_rec = fec_bytes[1];
    let len_rec = u16::from_be_bytes([fec_bytes[2], fec_bytes[3]]);
    let ts_rec = u32::from_be_bytes([fec_bytes[4], fec_bytes[5], fec_bytes[6], fec_bytes[7]]);
    if fec_bytes[8] != 1 {
        return None;
    }
    let sn_base = u16::from_be_bytes([fec_bytes[16], fec_bytes[17]]);

    let first_word = u16::from_be_bytes([fec_bytes[18], fec_bytes[19]]);
    let k0 = (first_word & 0x8000) != 0;
    let (mask, mask_bits, payload_offset) = if k0 {
        ((first_word & 0x7FFF) as u64, 15usize, 20usize)
    } else {
        if fec_bytes.len() < 24 {
            return None;
        }
        let w2 = u32::from_be_bytes([fec_bytes[20], fec_bytes[21], fec_bytes[22], fec_bytes[23]]);
        let hi = (first_word & 0x7FFF) as u64;
        let lo = (w2 & 0x7FFF_FFFF) as u64;
        ((hi << 31) | lo, 46usize, 24usize)
    };

    let fec_payload = &fec_bytes[payload_offset..];
    let mut missing_seq: Option<u16> = None;
    let mut rec_b1 = b1_rec;
    let mut rec_ts = ts_rec;
    let mut rec_len = len_rec;
    let mut rec_buf = fec_payload.to_vec();

    for delta in 0..mask_bits {
        let bit = 1u64 << (mask_bits - 1 - delta);
        if (mask & bit) == 0 {
            continue;
        }
        let seq = sn_base.wrapping_add(delta as u16);
        if let Some(pkt) = received.iter().find(|p| p.seq_no == seq) {
            rec_b1 ^= ((pkt.marker as u8) << 7) | (pkt.payload_type & 0x7F);
            rec_ts ^= pkt.timestamp;
            rec_len ^= pkt.payload.len() as u16;
            for (dst, &src) in rec_buf.iter_mut().zip(pkt.payload.iter()) {
                *dst ^= src;
            }
        } else {
            if missing_seq.is_some() {
                return None;
            }
            missing_seq = Some(seq);
        }
    }

    let seq = missing_seq?;
    let final_len = rec_len as usize;
    if final_len > rec_buf.len() {
        return None;
    }
    rec_buf.truncate(final_len);
    Some((seq, rec_ts, rec_b1 & 0x7F, (rec_b1 & 0x80) != 0, rec_buf))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_flexfec_long_mask_recovers_3_packet_keyframe_burst() {
        let payloads: Vec<Vec<u8>> = (0..24)
            .map(|i| vec![(i * 31 + 7) as u8; 1050 + (i % 7) * 11])
            .collect();
        let sources: Vec<SourcePacketRef<'_>> = payloads
            .iter()
            .enumerate()
            .map(|(i, p)| SourcePacketRef {
                seq_no: 500 + i as u16,
                timestamp: 180_000,
                payload_type: 102,
                marker: i == 23,
                has_extension: false,
                payload: p.as_slice(),
            })
            .collect();

        // 5 2D FlexFEC packets over 24 keyframe packets (~20.8% overhead) -> recovers 3-packet burst via peeling!
        let fecs = encode_flexfec_group(0x1122_3344, &sources, 5);
        assert_eq!(fecs.len(), 5);
        assert!(fecs[0].long_mask);

        // Drop consecutive packets 509, 510, 511
        let received: Vec<SourcePacketRef<'_>> = sources
            .iter()
            .copied()
            .filter(|p| !(509..=511).contains(&p.seq_no))
            .collect();

        let mut owned: Vec<(u16, u32, u8, bool, Vec<u8>)> = received
            .iter()
            .map(|p| (p.seq_no, p.timestamp, p.payload_type, p.marker, p.payload.to_vec()))
            .collect();
        let mut recovered = Vec::new();
        loop {
            let mut progress = false;
            let refs: Vec<SourcePacketRef<'_>> = owned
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
            for f in &fecs {
                if let Some(r) = recover_single_flexfec(&f.bytes, &refs) {
                    if !owned.iter().any(|x| x.0 == r.0) {
                        recovered.push(r.clone());
                        owned.push(r);
                        progress = true;
                        break;
                    }
                }
            }
            if !progress {
                break;
            }
        }
        assert_eq!(recovered.len(), 3);
        for (seq, ts, pt, _, body) in recovered {
            let idx = (seq - 500) as usize;
            assert_eq!(ts, 180_000);
            assert_eq!(pt, 102);
            assert_eq!(body, payloads[idx]);
        }
    }
}
