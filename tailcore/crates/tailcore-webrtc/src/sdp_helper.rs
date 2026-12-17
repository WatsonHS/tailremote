use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

use tailcore_proto::VideoCodec;

/// Parsed metadata from an SDP offer or answer.
#[derive(Debug, Clone, Default)]
pub struct SdpMediaSummary {
    pub video_mid: Option<String>,
    pub video_codec_order: Vec<VideoCodec>,
    pub video_pt: Option<u8>,
    pub video_codec: Option<VideoCodec>,
    pub video_profile_level_id: Option<String>,
    pub video_fmtp: Option<String>,
    pub video_has_flexfec: bool,
    pub video_has_ulpfec: bool,
    pub video_has_red: bool,
    pub video_red_pt: Option<u8>,
    pub video_red_rtx_pt: Option<u8>,
    pub video_ulpfec_pt: Option<u8>,
    pub video_has_rtx: bool,
    pub video_extmap_ast_id: Option<u8>,
    pub video_extmap_tcc_id: Option<u8>,
    pub video_extmap_mid_id: Option<u8>,
    pub video_extmap_needs_two_byte: bool,

    pub audio_mid: Option<String>,
    pub audio_pt: Option<u8>,
    pub audio_active: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Section {
    Session,
    Video,
    Audio,
    Application,
    Other,
}

/// Inspect an SDP string (Offer or Answer) to extract codec preference order, negotiated PT,
/// `profile-level-id`, raw `fmtp`, FEC capability flags, and audio m-line presence.
pub fn inspect_sdp(sdp: &str) -> SdpMediaSummary {
    let mut summary = SdpMediaSummary::default();
    let mut section = Section::Session;

    let mut video_m_pts: Vec<u8> = Vec::new();
    let mut video_rtpmap: HashMap<u8, String> = HashMap::new();
    let mut video_fmtp: HashMap<u8, String> = HashMap::new();
    let mut video_disabled = false;

    let mut audio_m_pts: Vec<u8> = Vec::new();
    let mut audio_rtpmap: HashMap<u8, String> = HashMap::new();
    let mut audio_disabled = false;
    let mut audio_inactive = false;

    for raw_line in sdp.lines() {
        let line = raw_line.trim();
        if line.is_empty() {
            continue;
        }
        if let Some(rest) = line.strip_prefix("m=") {
            let mut parts = rest.split_whitespace();
            let kind = parts.next().unwrap_or("");
            let port: u16 = parts.next().and_then(|p| p.parse().ok()).unwrap_or(0);
            let _proto = parts.next();
            match kind {
                "video" => {
                    section = Section::Video;
                    video_disabled = port == 0 && video_m_pts.is_empty();
                    if video_m_pts.is_empty() {
                        video_m_pts = parts.filter_map(|p| p.parse::<u8>().ok()).collect();
                    }
                }
                "audio" => {
                    section = Section::Audio;
                    audio_disabled = port == 0;
                    audio_m_pts = parts.filter_map(|p| p.parse::<u8>().ok()).collect();
                    audio_inactive = false;
                }
                "application" => {
                    section = Section::Application;
                }
                _ => {
                    section = Section::Other;
                }
            }
            continue;
        }

        match section {
            Section::Video => {
                if let Some(mid) = line.strip_prefix("a=mid:") {
                    if summary.video_mid.is_none() {
                        summary.video_mid = Some(mid.trim().to_string());
                    }
                } else if let Some(rtpmap) = line.strip_prefix("a=rtpmap:") {
                    if let Some((pt_str, codec_str)) = rtpmap.split_once(' ') {
                        if let Ok(pt) = pt_str.parse::<u8>() {
                            let name = codec_str
                                .split('/')
                                .next()
                                .unwrap_or("")
                                .trim()
                                .to_ascii_lowercase();
                            if name == "flexfec-03" {
                                summary.video_has_flexfec = true;
                            } else if name == "ulpfec" {
                                summary.video_has_ulpfec = true;
                                if summary.video_ulpfec_pt.is_none() {
                                    summary.video_ulpfec_pt = Some(pt);
                                }
                            } else if name == "red" {
                                summary.video_has_red = true;
                                if summary.video_red_pt.is_none() {
                                    summary.video_red_pt = Some(pt);
                                }
                            }
                            video_rtpmap.insert(pt, name);
                        }
                    }
                } else if let Some(extmap) = line.strip_prefix("a=extmap:") {
                    if let Some((id_part, uri_part)) = extmap.split_once(' ') {
                        let id_str = id_part.split('/').next().unwrap_or(id_part);
                        if let Ok(id) = id_str.trim().parse::<u8>() {
                            let uri = uri_part.trim();
                            if id > 14 || uri.contains("color-space") {
                                summary.video_extmap_needs_two_byte = true;
                            }
                            if uri.contains("abs-send-time") {
                                summary.video_extmap_ast_id = Some(id);
                            } else if uri.contains("transport-wide-cc-extensions-01") {
                                summary.video_extmap_tcc_id = Some(id);
                            } else if uri.ends_with("sdes:mid") {
                                summary.video_extmap_mid_id = Some(id);
                            }
                        }
                    }
                } else if let Some(fmtp) = line.strip_prefix("a=fmtp:") {
                    if let Some((pt_str, params)) = fmtp.split_once(' ') {
                        if let Ok(pt) = pt_str.parse::<u8>() {
                            video_fmtp.insert(pt, params.trim().to_string());
                        }
                    }
                } else if line == "a=inactive" {
                    video_disabled = true;
                }
            }
            Section::Audio => {
                if let Some(mid) = line.strip_prefix("a=mid:") {
                    summary.audio_mid = Some(mid.trim().to_string());
                } else if let Some(rtpmap) = line.strip_prefix("a=rtpmap:") {
                    if let Some((pt_str, codec_str)) = rtpmap.split_once(' ') {
                        if let Ok(pt) = pt_str.parse::<u8>() {
                            let name = codec_str
                                .split('/')
                                .next()
                                .unwrap_or("")
                                .trim()
                                .to_ascii_lowercase();
                            audio_rtpmap.insert(pt, name);
                        }
                    }
                } else if line == "a=inactive" {
                    audio_inactive = true;
                }
            }
            _ => {}
        }
    }

    if !video_disabled {
        for &pt in &video_m_pts {
            let Some(name) = video_rtpmap.get(&pt) else {
                continue;
            };
            let codec = match name.as_str() {
                "h264" => Some(VideoCodec::H264),
                "h265" | "hevc" => Some(VideoCodec::H265),
                _ => None,
            };
            if let Some(c) = codec {
                if !summary.video_codec_order.contains(&c) {
                    summary.video_codec_order.push(c);
                }
                if summary.video_pt.is_none() {
                    summary.video_pt = Some(pt);
                    summary.video_codec = Some(c);
                    if let Some(fmtp) = video_fmtp.get(&pt) {
                        summary.video_fmtp = Some(fmtp.clone());
                        if let Some(plid) = extract_fmtp_param(fmtp, "profile-level-id") {
                            summary.video_profile_level_id = Some(plid);
                        }
                    }
                }
            }
        }
        summary.video_has_rtx = video_rtpmap.values().any(|n| n == "rtx");
        if let Some(red_pt) = summary.video_red_pt {
            for (&pt, name) in &video_rtpmap {
                if name == "rtx" {
                    if let Some(fmtp) = video_fmtp.get(&pt) {
                        if extract_fmtp_param(fmtp, "apt")
                            .and_then(|v| v.parse::<u8>().ok())
                            == Some(red_pt)
                        {
                            summary.video_red_rtx_pt = Some(pt);
                            break;
                        }
                    }
                }
            }
        }
    }

    if !audio_disabled && !audio_inactive && summary.audio_mid.is_some() {
        for &pt in &audio_m_pts {
            if let Some(name) = audio_rtpmap.get(&pt) {
                if name == "opus" {
                    summary.audio_pt = Some(pt);
                    summary.audio_active = true;
                    break;
                }
            }
        }
    }

    summary
}

pub fn extract_fmtp_param(fmtp: &str, key: &str) -> Option<String> {
    let key_lower = key.to_ascii_lowercase();
    for pair in fmtp.split(';') {
        if let Some((k, v)) = pair.split_once('=') {
            if k.trim().to_ascii_lowercase() == key_lower {
                let val = v.trim();
                if !val.is_empty() {
                    return Some(val.to_string());
                }
            }
        }
    }
    None
}

/// Rewrite video `a=rtpmap:<red_pt> red/90000` to `H266/90000` in an internal offer copy so
/// str0m negotiates RED (and its `apt=<red_pt>` RTX PT) on the video StreamTx in RTP mode.
pub fn prepare_offer_for_video_red(offer_sdp: &str, red_pt: u8) -> String {
    let target_prefix = format!("a=rtpmap:{red_pt} ");
    let mut in_video = false;
    let mut out = String::with_capacity(offer_sdp.len() + 32);
    for raw_line in offer_sdp.lines() {
        let line = raw_line.trim_end_matches('\r');
        if line.starts_with("m=") {
            in_video = line.starts_with("m=video ");
        }
        if in_video && line.starts_with(&target_prefix) {
            let rest = &line[target_prefix.len()..];
            if rest.to_ascii_lowercase().starts_with("red/") {
                out.push_str(&format!("a=rtpmap:{red_pt} H266/90000\r\n"));
                continue;
            }
        }
        out.push_str(line);
        out.push_str("\r\n");
    }
    out
}

/// Restore `a=rtpmap:<red_pt> red/90000` and advertise `a=rtpmap:<ulpfec_pt> ulpfec/90000`
/// in str0m's generated SDP answer for RFC 2198 RED + RFC 5109 ULPFEC video FEC.
pub fn restore_answer_video_red_ulpfec(answer_sdp: &str, red_pt: u8, ulpfec_pt: u8) -> String {
    let rtpmap_prefix = format!("a=rtpmap:{red_pt} ");
    let rtcpfb_prefix = format!("a=rtcp-fb:{red_pt} ");
    let fmtp_prefix = format!("a=fmtp:{red_pt} ");
    let red_pt_str = red_pt.to_string();
    let ulp_pt_str = ulpfec_pt.to_string();

    let mut in_video = false;
    let mut saw_red_in_video = false;
    let mut inserted_ulpfec = false;
    let mut out = String::with_capacity(answer_sdp.len() + 64);

    for raw_line in answer_sdp.lines() {
        let line = raw_line.trim_end_matches('\r');
        if line.starts_with("m=") {
            if in_video && saw_red_in_video && !inserted_ulpfec {
                out.push_str(&format!("a=rtpmap:{ulpfec_pt} ulpfec/90000\r\n"));
                inserted_ulpfec = true;
            }
            in_video = line.starts_with("m=video ");
            if in_video {
                let tokens: Vec<&str> = line.split_whitespace().collect();
                let has_red = tokens.iter().skip(3).any(|&t| t == red_pt_str);
                let has_ulp = tokens.iter().skip(3).any(|&t| t == ulp_pt_str);
                if has_red {
                    saw_red_in_video = true;
                    if !has_ulp {
                        out.push_str(line);
                        out.push(' ');
                        out.push_str(&ulp_pt_str);
                        out.push_str("\r\n");
                        continue;
                    }
                }
            }
        }
        if in_video {
            if line.starts_with(&rtpmap_prefix)
                && line[rtpmap_prefix.len()..].to_ascii_lowercase().starts_with("h266/")
            {
                saw_red_in_video = true;
                out.push_str(&format!("a=rtpmap:{red_pt} red/90000\r\n"));
                continue;
            }
            if line.starts_with(&rtcpfb_prefix) || line.starts_with(&fmtp_prefix) {
                continue;
            }
        }
        out.push_str(line);
        out.push_str("\r\n");
    }

    if in_video && saw_red_in_video && !inserted_ulpfec {
        out.push_str(&format!("a=rtpmap:{ulpfec_pt} ulpfec/90000\r\n"));
    }
    out
}

/// Build the exact RFC 5285 RTP header extension block written by str0m on outgoing video RTP
/// packets, with mutable extension values (`abs-send-time`, `transport-cc`) zeroed to match
/// Google libwebrtc `RtpPacket::ZeroMutableExtensions()`, while preserving immutable `sdes:mid`
/// bytes whenever str0m attaches MID (note: in str0m 0.26.0 with RTX enabled, `remote_acked_ssrc`
/// stays false so MID is attached on every primary video RTP packet).
pub fn build_str0m_zeroed_video_ext_header(
    ast_id: Option<u8>,
    tcc_id: Option<u8>,
    mid: Option<(u8, &str)>,
    two_byte: bool,
) -> Vec<u8> {
    let mut entries: Vec<(u8, Vec<u8>)> = Vec::with_capacity(3);
    if let Some(id) = ast_id {
        entries.push((id, vec![0u8; 3]));
    }
    if let Some(id) = tcc_id {
        entries.push((id, vec![0u8; 2]));
    }
    if let Some((id, mid_str)) = mid {
        if !mid_str.is_empty() && mid_str.len() <= 16 {
            entries.push((id, mid_str.as_bytes().to_vec()));
        }
    }
    if entries.is_empty() {
        return Vec::new();
    }
    // str0m's ExtensionMap::write_to iterates extension slots in strictly ascending ID order.
    entries.sort_by_key(|(id, _)| *id);

    let mut body = Vec::with_capacity(16);
    for (id, bytes) in entries {
        let len = bytes.len();
        if two_byte {
            body.push(id);
            body.push(len as u8);
        } else {
            body.push((id << 4) | ((len as u8) - 1));
        }
        body.extend_from_slice(&bytes);
    }
    while body.len() % 4 != 0 {
        body.push(0);
    }
    let words = (body.len() / 4) as u16;
    let mut out = Vec::with_capacity(4 + body.len());
    if two_byte {
        out.extend_from_slice(&[0x10, 0x00]);
    } else {
        out.extend_from_slice(&[0xBE, 0xDE]);
    }
    out.extend_from_slice(&words.to_be_bytes());
    out.extend_from_slice(&body);
    out
}

/// Extract a session/media SDP attribute value like `a=ice-ufrag:` or `a=ice-pwd:`.
pub fn extract_sdp_attr(sdp: &str, prefix: &str) -> Option<String> {
    for raw_line in sdp.lines() {
        let line = raw_line.trim();
        if let Some(val) = line.strip_prefix(prefix) {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_string());
            }
        }
    }
    None
}

/// Extract the exact raw fmtp string for a given payload type from an SDP (preserves peer's exact
/// H.264 profile-level-id or H.265 profile-id/tier-flag/level-id values).
pub fn find_fmtp_for_pt(sdp: &str, target_pt: u8) -> Option<String> {
    let prefix = format!("a=fmtp:{target_pt} ");
    for raw_line in sdp.lines() {
        let line = raw_line.trim();
        if let Some(params) = line.strip_prefix(&prefix) {
            let trimmed = params.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_string());
            }
        }
    }
    None
}

/// Returns true if `ip` is in Tailscale's CGNAT IPv4 range (`100.64.0.0/10`) or Tailscale ULA IPv6 (`fd7a:115c:a1e0::/48`).
pub fn is_tailscale_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => is_tailscale_v4(v4),
        IpAddr::V6(v6) => is_tailscale_v6(v6),
    }
}

fn is_tailscale_v4(v4: Ipv4Addr) -> bool {
    let oct = v4.octets();
    oct[0] == 100 && (oct[1] & 0xC0) == 64
}

fn is_tailscale_v6(v6: Ipv6Addr) -> bool {
    let seg = v6.segments();
    seg[0] == 0xfd7a && seg[1] == 0x115c && seg[2] == 0xa1e0
}

/// Returns true if `v4` is in RFC 2544 benchmark space (`198.18.0.0/15`), commonly used by
/// macOS/iOS proxy VPN Fake-IP TUN interfaces (e.g. Clash/Surge).
pub fn is_fake_ip_v4(v4: Ipv4Addr) -> bool {
    let oct = v4.octets();
    oct[0] == 198 && (oct[1] == 18 || oct[1] == 19)
}

/// Returns true if `v4` is an RFC 3927 link-local address (`169.254.0.0/16`, e.g. USB-C Ethernet).
pub fn is_link_local_v4(v4: Ipv4Addr) -> bool {
    v4.is_link_local()
}

/// Bidirectional alias table mapping RFC 3927 link-local IPv4 (`169.254.x.y`, e.g. USB-C NCM)
/// to RFC 5737 TEST-NET-1 (`192.0.2.k`) inside `str0m`, whose `is-0.12.1` ICE crate rejects
/// `Ipv4Addr::is_link_local()`. The real OS UDP socket always binds and sends on `169.254.x.y`.
#[derive(Debug, Default, Clone)]
pub struct LinkLocalAliasTable {
    entries: Vec<(Ipv4Addr, Ipv4Addr)>,
}

impl LinkLocalAliasTable {
    pub fn to_ice_ip(&mut self, ip: IpAddr) -> IpAddr {
        let IpAddr::V4(v4) = ip else {
            return ip;
        };
        if !v4.is_link_local() {
            return ip;
        }
        if let Some((_, alias)) = self.entries.iter().find(|(real, _)| *real == v4) {
            return IpAddr::V4(*alias);
        }
        if self.entries.len() >= 250 {
            return ip;
        }
        let alias = Ipv4Addr::new(192, 0, 2, (self.entries.len() + 1) as u8);
        self.entries.push((v4, alias));
        IpAddr::V4(alias)
    }

    pub fn from_ice_ip(&self, ip: IpAddr) -> IpAddr {
        let IpAddr::V4(v4) = ip else {
            return ip;
        };
        let oct = v4.octets();
        if oct[0] != 192 || oct[1] != 0 || oct[2] != 2 {
            return ip;
        }
        if let Some((real, _)) = self.entries.iter().find(|(_, alias)| *alias == v4) {
            return IpAddr::V4(*real);
        }
        ip
    }

    /// Rewrite any `169.254.x.y` address in SDP `a=candidate:` / `c=IN IP4` lines to its
    /// `192.0.2.k` alias before passing the offer into `str0m`.
    pub fn rewrite_sdp_to_ice(&mut self, sdp: &str) -> String {
        if !sdp.contains("169.254.") {
            return sdp.to_string();
        }
        let mut out = String::with_capacity(sdp.len());
        for raw_line in sdp.lines() {
            let line = raw_line.trim_end_matches('\r');
            if line.contains("169.254.")
                && (line.starts_with("a=candidate:") || line.starts_with("c=IN IP4 "))
            {
                let mut first = true;
                for tok in line.split(' ') {
                    if !first {
                        out.push(' ');
                    }
                    first = false;
                    if let Ok(v4) = tok.parse::<Ipv4Addr>() {
                        if v4.is_link_local() {
                            out.push_str(&self.to_ice_ip(IpAddr::V4(v4)).to_string());
                            continue;
                        }
                    }
                    out.push_str(tok);
                }
            } else {
                out.push_str(line);
            }
            out.push_str("\r\n");
        }
        out
    }

    /// Rewrite `192.0.2.k` aliases back to their original `169.254.x.y` addresses in an SDP
    /// generated by `str0m` (token-exact so `192.0.2.1` never collides with `192.0.2.10`).
    pub fn rewrite_sdp_from_ice(&self, sdp: &str) -> String {
        if self.entries.is_empty() || !sdp.contains("192.0.2.") {
            return sdp.to_string();
        }
        let mut out = String::with_capacity(sdp.len() + 16);
        for raw_line in sdp.lines() {
            let line = raw_line.trim_end_matches('\r');
            if line.contains("192.0.2.") {
                let mut first = true;
                for tok in line.split(' ') {
                    if !first {
                        out.push(' ');
                    }
                    first = false;
                    if let Ok(v4) = tok.parse::<Ipv4Addr>() {
                        let mapped = self.from_ice_ip(IpAddr::V4(v4));
                        if mapped != IpAddr::V4(v4) {
                            out.push_str(&mapped.to_string());
                            continue;
                        }
                    }
                    out.push_str(tok);
                }
            } else {
                out.push_str(line);
            }
            out.push_str("\r\n");
        }
        out
    }
}

/// Returns true if `v4` is a routable physical-interface IPv4 eligible for STUN probing
/// (RFC 1918 LAN or public IPv4; excludes loopback, link-local, Tailscale CGNAT, and Fake-IP).
pub fn is_routable_physical_v4(v4: Ipv4Addr) -> bool {
    !v4.is_loopback()
        && !v4.is_unspecified()
        && !v4.is_link_local()
        && !v4.is_multicast()
        && !v4.is_broadcast()
        && !is_tailscale_v4(v4)
        && !is_fake_ip_v4(v4)
}

/// Filter candidate host IPs according to `tailscale_only` policy while deduplicating.
pub fn filter_host_ips(raw_ips: &[String], tailscale_only: bool) -> Vec<IpAddr> {
    let mut parsed = Vec::new();
    for s in raw_ips {
        let trimmed = s.trim();
        if let Ok(ip) = trimmed.parse::<IpAddr>() {
            if ip.is_unspecified() {
                continue;
            }
            if let IpAddr::V4(v4) = ip {
                if is_fake_ip_v4(v4) {
                    continue;
                }
            }
            if tailscale_only && !is_tailscale_ip(ip) {
                continue;
            }
            if !parsed.contains(&ip) {
                parsed.push(ip);
            }
        }
    }
    parsed
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_inspect_h265_preferred_offer() {
        let sdp = "\
v=0\r\n\
o=- 1 2 IN IP4 127.0.0.1\r\n\
s=-\r\n\
t=0 0\r\n\
m=video 9 UDP/TLS/RTP/SAVPF 102 103 96 97 116 117 49\r\n\
a=mid:0\r\n\
a=recvonly\r\n\
a=rtpmap:102 H265/90000\r\n\
a=fmtp:102 level-id=180;profile-id=1;tier-flag=0;tx-mode=SRST\r\n\
a=rtpmap:103 rtx/90000\r\n\
a=rtpmap:96 H264/90000\r\n\
a=fmtp:96 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=640032\r\n\
a=rtpmap:97 rtx/90000\r\n\
a=rtpmap:116 red/90000\r\n\
a=rtpmap:117 ulpfec/90000\r\n\
a=rtpmap:49 flexfec-03/90000\r\n\
m=audio 9 UDP/TLS/RTP/SAVPF 111\r\n\
a=mid:1\r\n\
a=recvonly\r\n\
a=rtpmap:111 opus/48000/2\r\n";

        let info = inspect_sdp(sdp);
        assert_eq!(info.video_mid.as_deref(), Some("0"));
        assert_eq!(info.video_codec_order, vec![VideoCodec::H265, VideoCodec::H264]);
        assert_eq!(info.video_pt, Some(102));
        assert_eq!(info.video_codec, Some(VideoCodec::H265));
        assert!(info.video_has_flexfec);
        assert!(info.video_has_ulpfec);
        assert!(info.video_has_red);
        assert_eq!(info.audio_mid.as_deref(), Some("1"));
        assert_eq!(info.audio_pt, Some(111));
        assert!(info.audio_active);
    }

    #[test]
    fn test_tailscale_ip_filter() {
        let ips = vec![
            "192.168.100.10".to_string(),
            "100.101.202.5".to_string(),
            "fd7a:115c:a1e0::1234".to_string(),
            "127.0.0.1".to_string(),
        ];
        let ts_only = filter_host_ips(&ips, true);
        assert_eq!(ts_only.len(), 2);
        assert!(ts_only.contains(&"100.101.202.5".parse::<IpAddr>().unwrap()));
        assert!(ts_only.contains(&"fd7a:115c:a1e0::1234".parse::<IpAddr>().unwrap()));

        let all = filter_host_ips(&ips, false);
        assert_eq!(all.len(), 4);

        // USB link-local and LAN stay when tailscale_only=false; proxy Fake-IP is always dropped.
        let mixed = vec![
            "169.254.92.243".to_string(),
            "172.22.0.250".to_string(),
            "198.18.0.1".to_string(),
            "198.19.255.10".to_string(),
            "100.70.38.113".to_string(),
        ];
        let direct = filter_host_ips(&mixed, false);
        assert_eq!(direct.len(), 3);
        assert!(direct.contains(&"169.254.92.243".parse::<IpAddr>().unwrap()));
        assert!(direct.contains(&"172.22.0.250".parse::<IpAddr>().unwrap()));
        assert!(!direct.contains(&"198.18.0.1".parse::<IpAddr>().unwrap()));
        assert!(is_routable_physical_v4("172.22.0.250".parse().unwrap()));
        assert!(!is_routable_physical_v4("169.254.92.243".parse().unwrap()));
        assert!(!is_routable_physical_v4("127.0.0.1".parse().unwrap()));
        assert!(!is_routable_physical_v4("100.70.38.113".parse().unwrap()));

        let mut aliases = LinkLocalAliasTable::default();
        let local_ice = aliases.to_ice_ip("169.254.112.17".parse().unwrap());
        assert_eq!(local_ice, "192.0.2.1".parse::<IpAddr>().unwrap());
        let offer = "v=0\r\na=candidate:1 1 udp 2122260223 169.254.3.100 5000 typ host\r\n";
        let to_ice = aliases.rewrite_sdp_to_ice(offer);
        assert!(to_ice.contains("192.0.2.2 5000 typ host"));
        let fake_ans = "v=0\r\nc=IN IP4 192.0.2.1\r\na=candidate:1 1 udp 2122260223 192.0.2.1 6000 typ host\r\na=candidate:2 1 udp 1 192.0.2.10 6001 typ host\r\n";
        let restored = aliases.rewrite_sdp_from_ice(fake_ans);
        assert!(restored.contains("c=IN IP4 169.254.112.17"));
        assert!(restored.contains("169.254.112.17 6000 typ host"));
        assert!(restored.contains("192.0.2.10 6001 typ host"));
    }

    #[test]
    fn test_video_red_ulpfec_rewrite_and_zeroed_ext_header() {
        let offer = "\
v=0\r\n\
m=video 9 UDP/TLS/RTP/SAVPF 96 97 120 121 122\r\n\
a=mid:0\r\n\
a=extmap:2 http://www.webrtc.org/experiments/rtp-hdrext/abs-send-time\r\n\
a=extmap:3 http://www.ietf.org/id/draft-holmer-rmcat-transport-wide-cc-extensions-01\r\n\
a=rtpmap:96 H264/90000\r\n\
a=rtpmap:97 rtx/90000\r\n\
a=fmtp:97 apt=96\r\n\
a=rtpmap:120 red/90000\r\n\
a=rtpmap:121 rtx/90000\r\n\
a=fmtp:121 apt=120\r\n\
a=rtpmap:122 ulpfec/90000\r\n";

        let info = inspect_sdp(offer);
        assert_eq!(info.video_red_pt, Some(120));
        assert_eq!(info.video_red_rtx_pt, Some(121));
        assert_eq!(info.video_ulpfec_pt, Some(122));
        assert_eq!(info.video_extmap_ast_id, Some(2));
        assert_eq!(info.video_extmap_tcc_id, Some(3));
        assert!(!info.video_extmap_needs_two_byte);

        let rewritten = prepare_offer_for_video_red(offer, 120);
        assert!(rewritten.contains("a=rtpmap:120 H266/90000\r\n"));

        let fake_answer = "\
v=0\r\n\
m=video 9 UDP/TLS/RTP/SAVPF 96 97 120 121\r\n\
a=mid:0\r\n\
a=rtpmap:96 H264/90000\r\n\
a=rtpmap:97 rtx/90000\r\n\
a=fmtp:97 apt=96\r\n\
a=rtpmap:120 H266/90000\r\n\
a=rtcp-fb:120 nack\r\n\
a=rtpmap:121 rtx/90000\r\n\
a=fmtp:121 apt=120\r\n";

        let restored = restore_answer_video_red_ulpfec(fake_answer, 120, 122);
        assert!(restored.contains("m=video 9 UDP/TLS/RTP/SAVPF 96 97 120 121 122\r\n"));
        assert!(restored.contains("a=rtpmap:120 red/90000\r\n"));
        assert!(restored.contains("a=rtpmap:122 ulpfec/90000\r\n"));
        assert!(!restored.contains("a=rtcp-fb:120"));

        let ext = build_str0m_zeroed_video_ext_header(Some(2), Some(4), Some((9, "0")), false);
        assert_eq!(
            ext,
            vec![
                0xBE, 0xDE, 0x00, 0x03, 0x22, 0x00, 0x00, 0x00, 0x41, 0x00, 0x00, 0x90, b'0',
                0x00, 0x00, 0x00,
            ]
        );
    }
}
