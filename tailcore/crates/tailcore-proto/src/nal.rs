use crate::VideoCodec;

/// Split a buffer of AVCC/HVCC (4-byte big-endian length-prefixed) NAL units.
pub fn split_avcc(data: &[u8]) -> Vec<&[u8]> {
    let mut nals = Vec::new();
    let mut i = 0;
    while i + 4 <= data.len() {
        let len = u32::from_be_bytes([data[i], data[i + 1], data[i + 2], data[i + 3]]) as usize;
        i += 4;
        if len == 0 || i + len > data.len() {
            break;
        }
        nals.push(&data[i..i + len]);
        i += len;
    }
    nals
}

/// Split a buffer of Annex-B (0x000001 or 0x00000001 start-code prefixed) NAL units.
pub fn split_annex_b(data: &[u8]) -> Vec<&[u8]> {
    let mut nals = Vec::new();
    let len = data.len();

    let find_start_code = |buf: &[u8], mut pos: usize| -> Option<(usize, usize)> {
        while pos + 3 <= buf.len() {
            if buf[pos] == 0 && buf[pos + 1] == 0 {
                if buf[pos + 2] == 1 {
                    return Some((pos, 3));
                }
                if pos + 3 < buf.len() && buf[pos + 2] == 0 && buf[pos + 3] == 1 {
                    return Some((pos, 4));
                }
            }
            pos += 1;
        }
        None
    };

    let Some((first_pos, first_len)) = find_start_code(data, 0) else {
        if !data.is_empty() {
            nals.push(data);
        }
        return nals;
    };

    let mut i = first_pos + first_len;
    while i < len {
        match find_start_code(data, i) {
            Some((next_pos, next_len)) => {
                let mut end = next_pos;
                while end > i && data[end - 1] == 0 {
                    end -= 1;
                }
                if end > i {
                    nals.push(&data[i..end]);
                }
                i = next_pos + next_len;
            }
            None => {
                if i < len {
                    nals.push(&data[i..len]);
                }
                break;
            }
        }
    }
    nals
}

/// Strip leading Annex-B start code if present on a single parameter-set NAL (VPS/SPS/PPS).
pub fn strip_start_code(nal: &[u8]) -> &[u8] {
    if nal.len() >= 4 && nal[0] == 0 && nal[1] == 0 && nal[2] == 0 && nal[3] == 1 {
        &nal[4..]
    } else if nal.len() >= 3 && nal[0] == 0 && nal[1] == 0 && nal[2] == 1 {
        &nal[3..]
    } else {
        nal
    }
}

#[inline]
pub fn h264_nal_type(nal: &[u8]) -> u8 {
    nal.first().map(|b| b & 0x1F).unwrap_or(0)
}

#[inline]
pub fn h265_nal_type(nal: &[u8]) -> u8 {
    nal.first().map(|b| (b >> 1) & 0x3F).unwrap_or(0)
}

pub fn is_aud(codec: VideoCodec, nal: &[u8]) -> bool {
    match codec {
        VideoCodec::H265 => h265_nal_type(nal) == 35,
        VideoCodec::H264 | VideoCodec::Auto => h264_nal_type(nal) == 9,
    }
}

pub fn contains_h264_nal_type(nals: &[&[u8]], ty: u8) -> bool {
    nals.iter().any(|n| h264_nal_type(n) == ty)
}

pub fn contains_h265_nal_type(nals: &[&[u8]], ty: u8) -> bool {
    nals.iter().any(|n| h265_nal_type(n) == ty)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_split_avcc() {
        let mut buf = Vec::new();
        buf.extend_from_slice(&3u32.to_be_bytes());
        buf.extend_from_slice(&[0x67, 0x64, 0x00]);
        buf.extend_from_slice(&2u32.to_be_bytes());
        buf.extend_from_slice(&[0x68, 0xEE]);
        buf.extend_from_slice(&4u32.to_be_bytes());
        buf.extend_from_slice(&[0x65, 0x88, 0x84, 0x01]);

        let nals = split_avcc(&buf);
        assert_eq!(nals.len(), 3);
        assert_eq!(h264_nal_type(nals[0]), 7);
        assert_eq!(h264_nal_type(nals[1]), 8);
        assert_eq!(h264_nal_type(nals[2]), 5);
    }

    #[test]
    fn test_split_annex_b() {
        let buf = [
            0, 0, 0, 1, 0x40, 0x01, 0xAA, // HEVC VPS (32)
            0, 0, 1, 0x42, 0x01, 0xBB, 0xCC, // HEVC SPS (33)
            0, 0, 0, 1, 0x26, 0x01, 0xDD, // HEVC IDR (19)
        ];
        let nals = split_annex_b(&buf);
        assert_eq!(nals.len(), 3);
        assert_eq!(h265_nal_type(nals[0]), 32);
        assert_eq!(h265_nal_type(nals[1]), 33);
        assert_eq!(h265_nal_type(nals[2]), 19);
    }
}
