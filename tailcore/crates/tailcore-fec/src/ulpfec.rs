/// Minimal metadata + payload slice of a source RTP packet entering an FEC protection group.
#[derive(Debug, Clone, Copy)]
pub struct SourcePacketRef<'a> {
    pub seq_no: u16,
    pub timestamp: u32,
    pub payload_type: u8,
    pub marker: bool,
    /// True when the wire RTP packet carries an RTP header extension block (`X = 1`),
    /// which must be XORed into RFC 5109 `X_recovery` (bit 4 of FEC header byte 0)
    /// and prepended (with mutable extension values zeroed) to `payload`.
    pub has_extension: bool,
    pub payload: &'a [u8],
}

/// Generated RFC 5109 ULPFEC Level-0 parity packet.
#[derive(Debug, Clone)]
pub struct UlpFecPacket {
    pub sn_base: u16,
    pub mask: u64,
    pub long_mask: bool,
    pub bytes: Vec<u8>,
}

/// Wrap a single RTP payload (primary media or ULPFEC) in an RFC 2198 RED block header.
///
/// Format: 1-byte header `(F=0 << 7) | (block_pt & 0x7F)` followed by payload bytes.
pub fn wrap_red_single(block_pt: u8, payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(1 + payload.len());
    out.push(block_pt & 0x7F);
    out.extend_from_slice(payload);
    out
}

/// Encode `repair_count` RFC 5109 ULPFEC Level-0 parity packets protecting `sources`.
///
/// For `repair_count >= 3`, splits parity budget between interleaved stride groups (burst resilience)
/// and orthogonal contiguous row blocks (2D iterative peeling recovery).
pub fn encode_ulpfec_group(sources: &[SourcePacketRef<'_>], repair_count: usize) -> Vec<UlpFecPacket> {
    if sources.is_empty() || repair_count == 0 {
        return Vec::new();
    }
    let count = sources.len().min(48);
    let slice = &sources[..count];
    let sn_base = slice[0].seq_no;
    let max_delta = slice
        .iter()
        .map(|p| p.seq_no.wrapping_sub(sn_base) as usize)
        .max()
        .unwrap_or(0);
    let long_mask = max_delta >= 16;
    let repair_count = repair_count.min(count).max(1);

    // Build protection index sets: interleaved stride groups + orthogonal row blocks when repair_count >= 3.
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
        let mut byte0_xor: u8 = 0;
        let mut byte1_xor: u8 = 0;
        let mut ts_xor: u32 = 0;
        let mut len_xor: u16 = 0;

        for &idx in &idxs {
            let pkt = &slice[idx];
            let delta = pkt.seq_no.wrapping_sub(sn_base) as usize;
            if delta >= if long_mask { 48 } else { 16 } {
                continue;
            }
            if long_mask {
                mask |= 1u64 << (47 - delta);
            } else {
                mask |= 1u64 << (15 - delta);
            }
            max_len = max_len.max(pkt.payload.len());
            byte0_xor ^= (pkt.has_extension as u8) << 4;
            byte1_xor ^= ((pkt.marker as u8) << 7) | (pkt.payload_type & 0x7F);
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

        let level0_hdr_len = if long_mask { 8 } else { 4 };
        let mut bytes = Vec::with_capacity(10 + level0_hdr_len + max_len);
        // RFC 5109 FEC Header (10 bytes)
        let b0 = ((long_mask as u8) << 6) | (byte0_xor & 0x3F);
        bytes.push(b0);
        bytes.push(byte1_xor);
        bytes.extend_from_slice(&sn_base.to_be_bytes());
        bytes.extend_from_slice(&ts_xor.to_be_bytes());
        bytes.extend_from_slice(&len_xor.to_be_bytes());

        // RFC 5109 ULP Level 0 Header
        bytes.extend_from_slice(&(max_len as u16).to_be_bytes());
        if long_mask {
            let m16 = ((mask >> 32) & 0xFFFF) as u16;
            let m32 = (mask & 0xFFFF_FFFF) as u32;
            bytes.extend_from_slice(&m16.to_be_bytes());
            bytes.extend_from_slice(&m32.to_be_bytes());
        } else {
            bytes.extend_from_slice(&(mask as u16).to_be_bytes());
        }
        bytes.extend_from_slice(&xor_payload);

        out.push(UlpFecPacket {
            sn_base,
            mask,
            long_mask,
            bytes,
        });
    }

    out
}

/// Recover a single missing source packet from a ULPFEC Level-0 packet and the remaining received packets.
/// Returns `Some((seq_no, timestamp, payload_type, marker, recovered_payload))` if exactly 1 protected packet is missing.
pub fn recover_single_ulpfec(
    fec_bytes: &[u8],
    received: &[SourcePacketRef<'_>],
) -> Option<(u16, u32, u8, bool, Vec<u8>)> {
    if fec_bytes.len() < 14 {
        return None;
    }
    let long_mask = (fec_bytes[0] & 0x40) != 0;
    let byte1_rec = fec_bytes[1];
    let sn_base = u16::from_be_bytes([fec_bytes[2], fec_bytes[3]]);
    let ts_rec = u32::from_be_bytes([fec_bytes[4], fec_bytes[5], fec_bytes[6], fec_bytes[7]]);
    let len_rec = u16::from_be_bytes([fec_bytes[8], fec_bytes[9]]);

    let prot_len = u16::from_be_bytes([fec_bytes[10], fec_bytes[11]]) as usize;
    let (mask, mask_bits, payload_offset) = if long_mask {
        if fec_bytes.len() < 18 {
            return None;
        }
        let hi = u16::from_be_bytes([fec_bytes[12], fec_bytes[13]]) as u64;
        let lo = u32::from_be_bytes([fec_bytes[14], fec_bytes[15], fec_bytes[16], fec_bytes[17]]) as u64;
        ((hi << 32) | lo, 48usize, 18usize)
    } else {
        let m = u16::from_be_bytes([fec_bytes[12], fec_bytes[13]]) as u64;
        (m, 16usize, 14usize)
    };

    if fec_bytes.len() < payload_offset + prot_len {
        return None;
    }
    let fec_payload = &fec_bytes[payload_offset..payload_offset + prot_len];

    let mut missing_seq: Option<u16> = None;
    let mut rec_b1 = byte1_rec;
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
                return None; // > 1 packet missing in this parity group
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
    let marker = (rec_b1 & 0x80) != 0;
    let pt = rec_b1 & 0x7F;
    Some((seq, rec_ts, pt, marker, rec_buf))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_ulpfec_interleaved_recovers_2_packet_burst_loss() {
        let payloads: Vec<Vec<u8>> = (0..10)
            .map(|i| vec![(i * 17 + 5) as u8; 800 + i * 23])
            .collect();
        let sources: Vec<SourcePacketRef<'_>> = payloads
            .iter()
            .enumerate()
            .map(|(i, p)| SourcePacketRef {
                seq_no: 1000 + i as u16,
                timestamp: 90_000,
                payload_type: 96,
                marker: i == 9,
                has_extension: true,
                payload: p.as_slice(),
            })
            .collect();

        // 2 interleaved parity packets => recovers 2 consecutive lost packets (seq 1003 & 1004)!
        let fecs = encode_ulpfec_group(&sources, 2);
        assert_eq!(fecs.len(), 2);
        // Each parity group protects 5 (odd) packets with has_extension=true => X_recovery bit (0x10) must be set.
        assert_eq!(fecs[0].bytes[0] & 0x10, 0x10);
        assert_eq!(fecs[1].bytes[0] & 0x10, 0x10);

        let received: Vec<SourcePacketRef<'_>> = sources
            .iter()
            .copied()
            .filter(|p| p.seq_no != 1003 && p.seq_no != 1004)
            .collect();

        let r0 = recover_single_ulpfec(&fecs[0].bytes, &received).expect("recover 1004");
        let r1 = recover_single_ulpfec(&fecs[1].bytes, &received).expect("recover 1003");
        assert_eq!(r0.0, 1004);
        assert_eq!(r0.4, payloads[4]);
        assert_eq!(r1.0, 1003);
        assert_eq!(r1.4, payloads[3]);
    }
}
