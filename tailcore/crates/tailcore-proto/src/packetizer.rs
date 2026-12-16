use std::sync::Arc;

use crate::nal::{
    contains_h264_nal_type, contains_h265_nal_type, is_aud, split_annex_b, split_avcc,
    strip_start_code,
};
use crate::{RtpPayloadPacket, VideoCodec, VideoFrameInput};

/// Default safe RTP payload MTU for Tailscale/WireGuard tunnels (1280 MTU - IPv6/UDP/WG/SRTP/RTP).
pub const DEFAULT_MAX_RTP_PAYLOAD: usize = 1140;

/// Packetize an encoded H.264 or H.265 video frame into RFC 6184 / RFC 7798 RTP payloads.
pub fn packetize_video_frame(
    frame: &VideoFrameInput,
    frame_id: u64,
    max_payload: usize,
) -> Vec<RtpPayloadPacket> {
    let max_payload = max_payload.clamp(256, 1380);
    let codec = match frame.codec {
        VideoCodec::H265 => VideoCodec::H265,
        VideoCodec::H264 | VideoCodec::Auto => VideoCodec::H264,
    };

    let raw_nals = if frame.is_avcc {
        split_avcc(&frame.data)
    } else {
        split_annex_b(&frame.data)
    };

    let mut nals: Vec<&[u8]> = Vec::with_capacity(raw_nals.len() + 3);

    // Inject parameter sets on keyframes when supplied out-of-band (VideoToolbox AVCC/HVCC).
    if frame.is_keyframe {
        match codec {
            VideoCodec::H264 | VideoCodec::Auto => {
                if let Some(sps) = frame.sps.as_deref().map(strip_start_code) {
                    if !sps.is_empty() && !contains_h264_nal_type(&raw_nals, 7) {
                        nals.push(sps);
                    }
                }
                if let Some(pps) = frame.pps.as_deref().map(strip_start_code) {
                    if !pps.is_empty() && !contains_h264_nal_type(&raw_nals, 8) {
                        nals.push(pps);
                    }
                }
            }
            VideoCodec::H265 => {
                if let Some(vps) = frame.vps.as_deref().map(strip_start_code) {
                    if !vps.is_empty() && !contains_h265_nal_type(&raw_nals, 32) {
                        nals.push(vps);
                    }
                }
                if let Some(sps) = frame.sps.as_deref().map(strip_start_code) {
                    if !sps.is_empty() && !contains_h265_nal_type(&raw_nals, 33) {
                        nals.push(sps);
                    }
                }
                if let Some(pps) = frame.pps.as_deref().map(strip_start_code) {
                    if !pps.is_empty() && !contains_h265_nal_type(&raw_nals, 34) {
                        nals.push(pps);
                    }
                }
            }
        }
    }

    for nal in raw_nals {
        if !nal.is_empty() && !is_aud(codec, nal) {
            nals.push(nal);
        }
    }

    if nals.is_empty() {
        return Vec::new();
    }

    let payloads: Vec<Vec<u8>> = match codec {
        VideoCodec::H264 | VideoCodec::Auto => packetize_h264_nals(&nals, max_payload),
        VideoCodec::H265 => packetize_h265_nals(&nals, max_payload),
    };

    let count = payloads.len();
    let count_u16 = count.min(u16::MAX as usize) as u16;
    payloads
        .into_iter()
        .enumerate()
        .map(|(idx, bytes)| RtpPayloadPacket {
            payload: Arc::from(bytes.into_boxed_slice()),
            rtp_timestamp: frame.rtp_timestamp,
            marker: idx + 1 == count,
            is_keyframe: frame.is_keyframe,
            frame_id,
            packet_index: idx.min(u16::MAX as usize) as u16,
            frame_packet_count: count_u16,
        })
        .collect()
}

/// RFC 6184 H.264 packetization (Single NAL, STAP-A aggregation for small NALs, FU-A fragmentation).
fn packetize_h264_nals(nals: &[&[u8]], max_payload: usize) -> Vec<Vec<u8>> {
    let mut out = Vec::new();
    let mut i = 0;

    while i < nals.len() {
        let nal = nals[i];
        if nal.is_empty() {
            i += 1;
            continue;
        }

        if nal.len() <= max_payload {
            // Try STAP-A aggregation when consecutive small NALs (e.g. SPS + PPS) fit together.
            if i + 1 < nals.len() && 1 + 2 + nal.len() + 2 + nals[i + 1].len() <= max_payload {
                let mut stap = Vec::with_capacity(max_payload);
                stap.push(0); // placeholder STAP-A header
                let mut max_nri: u8 = 0;
                let mut agg_count = 0usize;

                while i < nals.len() {
                    let cur = nals[i];
                    if cur.is_empty() {
                        i += 1;
                        continue;
                    }
                    if cur.len() > u16::MAX as usize || stap.len() + 2 + cur.len() > max_payload {
                        break;
                    }
                    max_nri = max_nri.max(cur[0] & 0x60);
                    stap.extend_from_slice(&(cur.len() as u16).to_be_bytes());
                    stap.extend_from_slice(cur);
                    agg_count += 1;
                    i += 1;
                }

                if agg_count == 1 {
                    // Single NAL without STAP-A overhead.
                    out.push(stap[3..].to_vec());
                } else {
                    stap[0] = max_nri | 24; // F=0, NRI=max, Type=24 (STAP-A)
                    out.push(stap);
                }
            } else {
                out.push(nal.to_vec());
                i += 1;
            }
        } else {
            // RFC 6184 FU-A fragmentation.
            let nal_hdr = nal[0];
            let fu_indicator = (nal_hdr & 0xE0) | 28;
            let nal_type = nal_hdr & 0x1F;
            let body = &nal[1..];
            let chunk_cap = max_payload - 2;
            let mut offset = 0;

            while offset < body.len() {
                let end = (offset + chunk_cap).min(body.len());
                let is_start = offset == 0;
                let is_end = end == body.len();
                let mut fu_hdr = nal_type;
                if is_start {
                    fu_hdr |= 0x80;
                }
                if is_end {
                    fu_hdr |= 0x40;
                }
                let mut pkt = Vec::with_capacity(2 + (end - offset));
                pkt.push(fu_indicator);
                pkt.push(fu_hdr);
                pkt.extend_from_slice(&body[offset..end]);
                out.push(pkt);
                offset = end;
            }
            i += 1;
        }
    }

    out
}

/// RFC 7798 H.265/HEVC packetization (Single NAL, AP aggregation, FU fragmentation, no DONL).
fn packetize_h265_nals(nals: &[&[u8]], max_payload: usize) -> Vec<Vec<u8>> {
    let mut out = Vec::new();
    let mut i = 0;

    while i < nals.len() {
        let nal = nals[i];
        if nal.len() < 2 {
            i += 1;
            continue;
        }

        if nal.len() <= max_payload {
            // Try AP (type 48) aggregation for small parameter sets (VPS+SPS+PPS).
            if i + 1 < nals.len()
                && nals[i + 1].len() >= 2
                && 2 + 2 + nal.len() + 2 + nals[i + 1].len() <= max_payload
            {
                let mut ap = Vec::with_capacity(max_payload);
                ap.push(0);
                ap.push(0);
                let mut min_layer_id: u8 = 0x3F;
                let mut min_tid: u8 = 0x07;
                let mut f_bit: u8 = 0;
                let mut agg_count = 0usize;

                while i < nals.len() {
                    let cur = nals[i];
                    if cur.len() < 2 {
                        i += 1;
                        continue;
                    }
                    if cur.len() > u16::MAX as usize || ap.len() + 2 + cur.len() > max_payload {
                        break;
                    }
                    f_bit |= cur[0] & 0x80;
                    let layer_id = ((cur[0] & 0x01) << 5) | ((cur[1] >> 3) & 0x1F);
                    let tid = cur[1] & 0x07;
                    min_layer_id = min_layer_id.min(layer_id);
                    min_tid = min_tid.min(tid);
                    ap.extend_from_slice(&(cur.len() as u16).to_be_bytes());
                    ap.extend_from_slice(cur);
                    agg_count += 1;
                    i += 1;
                }

                if agg_count == 1 {
                    out.push(ap[4..].to_vec());
                } else {
                    if min_tid == 0 {
                        min_tid = 1;
                    }
                    ap[0] = f_bit | (48 << 1) | ((min_layer_id >> 5) & 0x01);
                    ap[1] = ((min_layer_id & 0x1F) << 3) | (min_tid & 0x07);
                    out.push(ap);
                }
            } else {
                out.push(nal.to_vec());
                i += 1;
            }
        } else {
            // RFC 7798 FU (type 49) fragmentation.
            let b0 = (nal[0] & 0x81) | (49 << 1);
            let b1 = nal[1];
            let nal_type = (nal[0] >> 1) & 0x3F;
            let body = &nal[2..];
            let chunk_cap = max_payload - 3;
            let mut offset = 0;

            while offset < body.len() {
                let end = (offset + chunk_cap).min(body.len());
                let is_start = offset == 0;
                let is_end = end == body.len();
                let mut fu_hdr = nal_type;
                if is_start {
                    fu_hdr |= 0x80;
                }
                if is_end {
                    fu_hdr |= 0x40;
                }
                let mut pkt = Vec::with_capacity(3 + (end - offset));
                pkt.push(b0);
                pkt.push(b1);
                pkt.push(fu_hdr);
                pkt.extend_from_slice(&body[offset..end]);
                out.push(pkt);
                offset = end;
            }
            i += 1;
        }
    }

    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_h264_keyframe_stap_and_fua() {
        let mut idr = vec![0x65]; // IDR NAL header (NRI=3, Type=5)
        idr.resize(2500, 0xAB);
        let mut avcc = Vec::new();
        avcc.extend_from_slice(&(idr.len() as u32).to_be_bytes());
        avcc.extend_from_slice(&idr);

        let frame = VideoFrameInput {
            data: avcc,
            vps: None,
            sps: Some(vec![0x67, 0x64, 0x00, 0x1F, 0xAC]),
            pps: Some(vec![0x68, 0xEE, 0x3C, 0x80]),
            rtp_timestamp: 90_000,
            capture_time_us: 1_000,
            is_keyframe: true,
            is_avcc: true,
            codec: VideoCodec::H264,
        };

        let pkts = packetize_video_frame(&frame, 1, 1140);
        // Packet 0: STAP-A (SPS + PPS); Packets 1..=3: FU-A of 2499 body bytes across 1138-byte chunks
        assert_eq!(pkts.len(), 4);
        assert_eq!(pkts[0].payload[0] & 0x1F, 24); // STAP-A
        assert!(!pkts[0].marker);

        assert_eq!(pkts[1].payload[0] & 0x1F, 28); // FU-A
        assert_eq!(pkts[1].payload[1], 0x80 | 5); // S=1, E=0, IDR
        assert!(!pkts[1].marker);

        assert_eq!(pkts[2].payload[1], 5); // S=0, E=0, IDR
        assert!(!pkts[2].marker);

        assert_eq!(pkts[3].payload[1], 0x40 | 5); // S=0, E=1, IDR
        assert!(pkts[3].marker);

        for p in &pkts {
            assert!(p.payload.len() <= 1140);
            assert_eq!(p.rtp_timestamp, 90_000);
        }
    }

    #[test]
    fn test_h265_keyframe_ap_and_fu() {
        let mut idr = vec![0x26, 0x01]; // HEVC IDR_W_RADL (type=19, layer=0, tid=1)
        idr.resize(2600, 0xCD);
        let mut hvcc = Vec::new();
        hvcc.extend_from_slice(&(idr.len() as u32).to_be_bytes());
        hvcc.extend_from_slice(&idr);

        let frame = VideoFrameInput {
            data: hvcc,
            vps: Some(vec![0x40, 0x01, 0x0C, 0x01]),
            sps: Some(vec![0x42, 0x01, 0x01, 0x01, 0x60]),
            pps: Some(vec![0x44, 0x01, 0xC1, 0x72]),
            rtp_timestamp: 180_000,
            capture_time_us: 2_000,
            is_keyframe: true,
            is_avcc: true,
            codec: VideoCodec::H265,
        };

        let pkts = packetize_video_frame(&frame, 2, 1140);
        assert_eq!(pkts.len(), 4);
        // Packet 0: AP (type 48) containing VPS + SPS + PPS
        assert_eq!((pkts[0].payload[0] >> 1) & 0x3F, 48);
        assert!(!pkts[0].marker);

        // Packets 1..=3: FU (type 49) of IDR
        assert_eq!((pkts[1].payload[0] >> 1) & 0x3F, 49);
        assert_eq!(pkts[1].payload[2], 0x80 | 19); // S=1
        assert!(!pkts[1].marker);
        assert_eq!(pkts[2].payload[2], 19); // middle
        assert!(!pkts[2].marker);
        assert_eq!(pkts[3].payload[2], 0x40 | 19); // E=1
        assert!(pkts[3].marker);

        // Reconstruct IDR body and verify exact roundtrip
        let mut reconstructed = Vec::new();
        for p in &pkts[1..] {
            reconstructed.extend_from_slice(&p.payload[3..]);
        }
        assert_eq!(reconstructed, &idr[2..]);
    }
}
