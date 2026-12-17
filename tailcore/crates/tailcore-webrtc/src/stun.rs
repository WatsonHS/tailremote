use std::net::{Ipv4Addr, SocketAddr, SocketAddrV4, UdpSocket};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const STUN_MAGIC_COOKIE: u32 = 0x2112_A442;
const STUN_TYPE_BINDING_REQUEST: u16 = 0x0001;
const STUN_TYPE_BINDING_INDICATION: u16 = 0x0011;
const STUN_TYPE_BINDING_SUCCESS: u16 = 0x0101;
const STUN_ATTR_MAPPED_ADDRESS: u16 = 0x0001;
const STUN_ATTR_XOR_MAPPED_ADDRESS: u16 = 0x0020;

/// Verified literal IPv4 STUN servers (domestic CN low-latency first, global fallbacks last).
/// Using literal IPv4 avoids proxy Fake-IP DNS pollution (198.18.0.0/15) on macOS/iOS.
pub const DEFAULT_STUN_SERVERS: &[SocketAddrV4] = &[
    SocketAddrV4::new(Ipv4Addr::new(58, 215, 252, 240), 18000), // stun.douyucdn.cn
    SocketAddrV4::new(Ipv4Addr::new(106, 12, 71, 140), 3478),   // stun.chat.bilibili.com
    SocketAddrV4::new(Ipv4Addr::new(175, 6, 157, 101), 3478),   // stun.hitv.com
    SocketAddrV4::new(Ipv4Addr::new(111, 206, 174, 3), 3478),   // stun.miwifi.com
    SocketAddrV4::new(Ipv4Addr::new(162, 159, 207, 0), 3478),   // stun.cloudflare.com
    SocketAddrV4::new(Ipv4Addr::new(74, 125, 250, 129), 19302), // stun.l.google.com
];

/// NAT mapping observation gathered by probing multiple STUN servers from the same UDP socket.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct NatInfo {
    pub public_ip: Ipv4Addr,
    pub base_port: u16,
    pub stride: i32,
    pub is_symmetric: bool,
}

/// Peer NAT hint exchanged over the encrypted Tailscale signaling channel to coordinate
/// low-rate bidirectional NAT hole punching.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PunchHint {
    pub public_ip: Ipv4Addr,
    pub base_port: u16,
    pub stride: i32,
    pub is_symmetric: bool,
}

/// Deterministic-enough unique 96-bit transaction ID without adding an external RNG crate.
pub fn make_transaction_id(seed: u64) -> [u8; 12] {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0);
    let mut x = nanos ^ seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) ^ 0xA076_1D64_78BD_642F;
    let mut out = [0u8; 12];
    for chunk in out.chunks_mut(4) {
        // SplitMix64 mixing step
        x = x.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = x;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^= z >> 31;
        chunk.copy_from_slice(&(z as u32).to_be_bytes());
    }
    out
}

pub fn build_binding_request(tid: [u8; 12]) -> [u8; 20] {
    let mut pkt = [0u8; 20];
    pkt[0..2].copy_from_slice(&STUN_TYPE_BINDING_REQUEST.to_be_bytes());
    pkt[2..4].copy_from_slice(&0u16.to_be_bytes());
    pkt[4..8].copy_from_slice(&STUN_MAGIC_COOKIE.to_be_bytes());
    pkt[8..20].copy_from_slice(&tid);
    pkt
}

/// Minimal 20-byte RFC 5389 STUN Binding Indication (triggers no response, safe for NAT pinholes).
pub fn build_binding_indication(tid: [u8; 12]) -> [u8; 20] {
    let mut pkt = [0u8; 20];
    pkt[0..2].copy_from_slice(&STUN_TYPE_BINDING_INDICATION.to_be_bytes());
    pkt[2..4].copy_from_slice(&0u16.to_be_bytes());
    pkt[4..8].copy_from_slice(&STUN_MAGIC_COOKIE.to_be_bytes());
    pkt[8..20].copy_from_slice(&tid);
    pkt
}

#[inline]
pub fn is_binding_indication(pkt: &[u8]) -> bool {
    pkt.len() == 20
        && pkt[0] == 0x00
        && pkt[1] == 0x11
        && pkt[2] == 0x00
        && pkt[3] == 0x00
        && pkt[4..8] == STUN_MAGIC_COOKIE.to_be_bytes()
}

pub fn parse_binding_response(pkt: &[u8], expected_tid: &[u8; 12]) -> Option<SocketAddrV4> {
    if pkt.len() < 20 {
        return None;
    }
    let msg_type = u16::from_be_bytes([pkt[0], pkt[1]]);
    let msg_len = u16::from_be_bytes([pkt[2], pkt[3]]) as usize;
    let cookie = u32::from_be_bytes([pkt[4], pkt[5], pkt[6], pkt[7]]);
    if msg_type != STUN_TYPE_BINDING_SUCCESS
        || cookie != STUN_MAGIC_COOKIE
        || &pkt[8..20] != expected_tid
    {
        return None;
    }
    let end = (20 + msg_len).min(pkt.len());
    let mut pos = 20usize;
    let mut fallback_mapped = None;
    while pos + 4 <= end {
        let attr_type = u16::from_be_bytes([pkt[pos], pkt[pos + 1]]);
        let attr_len = u16::from_be_bytes([pkt[pos + 2], pkt[pos + 3]]) as usize;
        let val_start = pos + 4;
        let val_end = val_start + attr_len;
        if val_end > end {
            break;
        }
        let val = &pkt[val_start..val_end];
        if attr_len >= 8 && val[1] == 0x01 {
            if attr_type == STUN_ATTR_XOR_MAPPED_ADDRESS {
                let xport = u16::from_be_bytes([val[2], val[3]]) ^ ((STUN_MAGIC_COOKIE >> 16) as u16);
                let xip = u32::from_be_bytes([val[4], val[5], val[6], val[7]]) ^ STUN_MAGIC_COOKIE;
                if xport > 0 {
                    return Some(SocketAddrV4::new(Ipv4Addr::from(xip), xport));
                }
            } else if attr_type == STUN_ATTR_MAPPED_ADDRESS && fallback_mapped.is_none() {
                let port = u16::from_be_bytes([val[2], val[3]]);
                let ip = Ipv4Addr::new(val[4], val[5], val[6], val[7]);
                if port > 0 {
                    fallback_mapped = Some(SocketAddrV4::new(ip, port));
                }
            }
        }
        pos = val_start + ((attr_len + 3) & !3);
    }
    fallback_mapped
}

/// Analyze STUN mapped endpoints collected from the same local UDP socket across distinct servers.
pub fn analyze_mapped_addrs(addrs: &[SocketAddrV4]) -> Option<NatInfo> {
    if addrs.is_empty() {
        return None;
    }
    // Choose the most frequently reported public IPv4 (first seen breaks ties).
    let mut best_ip = *addrs[0].ip();
    let mut best_count = 0usize;
    for a in addrs {
        let ip = *a.ip();
        if ip.is_unspecified() || ip.is_loopback() || ip.is_link_local() {
            continue;
        }
        let count = addrs.iter().filter(|x| *x.ip() == ip).count();
        if count > best_count {
            best_count = count;
            best_ip = ip;
        }
    }
    if best_count == 0 {
        return None;
    }

    let mut ports: Vec<u16> = addrs
        .iter()
        .filter(|a| *a.ip() == best_ip && a.port() > 0)
        .map(|a| a.port())
        .collect();
    if ports.is_empty() {
        return None;
    }
    ports.sort_unstable();
    ports.dedup();

    if ports.len() == 1 {
        return Some(NatInfo {
            public_ip: best_ip,
            base_port: ports[0],
            stride: 0,
            is_symmetric: false,
        });
    }

    // Multiple distinct external ports from the same local socket => symmetric NAT (EIM=false).
    let mut diffs: Vec<i32> = Vec::with_capacity(ports.len() - 1);
    for w in ports.windows(2) {
        let d = (w[1] as i32) - (w[0] as i32);
        if d > 0 && d <= 256 {
            diffs.push(d);
        }
    }
    let stride = if diffs.is_empty() {
        0
    } else {
        diffs.sort_unstable();
        let med = diffs[diffs.len() / 2];
        if (1..=64).contains(&med) {
            med
        } else {
            0
        }
    };
    let base_port = *ports.last().unwrap();
    Some(NatInfo {
        public_ip: best_ip,
        base_port,
        stride,
        is_symmetric: true,
    })
}

/// Probe up to `servers` concurrently from an already-bound non-blocking IPv4 UDP socket.
/// Stops early once >= 3 replies arrive (or >= 2 replies after 120ms) so negotiation stays fast.
pub fn probe_stun_socket(
    sock: &UdpSocket,
    servers: &[SocketAddrV4],
    timeout: Duration,
) -> Option<NatInfo> {
    if servers.is_empty() || timeout.is_zero() {
        return None;
    }
    let mut pending: Vec<([u8; 12], bool)> = Vec::with_capacity(servers.len());
    for (i, srv) in servers.iter().enumerate() {
        let tid = make_transaction_id((i as u64).wrapping_add(1) << 16);
        let pkt = build_binding_request(tid);
        if sock.send_to(&pkt, SocketAddr::V4(*srv)).is_ok() {
            pending.push((tid, false));
        }
    }
    if pending.is_empty() {
        return None;
    }

    let start = Instant::now();
    let mut buf = [0u8; 512];
    let mut mapped: Vec<SocketAddrV4> = Vec::with_capacity(pending.len());
    let early_two_wait = Duration::from_millis(120).min(timeout);

    while start.elapsed() < timeout {
        loop {
            match sock.recv_from(&mut buf) {
                Ok((n, _from)) => {
                    for (tid, done) in &mut pending {
                        if *done {
                            continue;
                        }
                        if let Some(addr) = parse_binding_response(&buf[..n], tid) {
                            *done = true;
                            mapped.push(addr);
                            break;
                        }
                    }
                }
                Err(_) => break,
            }
        }
        if mapped.len() >= 3 || (mapped.len() >= 2 && start.elapsed() >= early_two_wait) {
            break;
        }
        if pending.iter().all(|(_, done)| *done) {
            break;
        }
        std::thread::sleep(Duration::from_millis(3));
    }

    analyze_mapped_addrs(&mapped)
}

/// Build a bounded, IPS-safe target port list for coordinated NAT hole punching.
pub fn plan_punch_ports(hint: &PunchHint, max_ports: usize) -> Vec<u16> {
    if hint.base_port == 0 || max_ports == 0 {
        return Vec::new();
    }
    if !hint.is_symmetric {
        return vec![hint.base_port];
    }

    let mut out = Vec::with_capacity(max_ports.min(64));
    let mut push_port = |p: i32| {
        if out.len() < max_ports && (1..=65535).contains(&p) {
            let pu = p as u16;
            if !out.contains(&pu) {
                out.push(pu);
            }
        }
    };

    let base = hint.base_port as i32;
    let stride = hint.stride;

    if stride != 0 && stride.abs() <= 64 {
        // 1. Exact predicted next linear steps first (highest hit probability).
        for k in 1..=8 {
            push_port(base + k * stride);
        }
        // 2. ±1 tolerance around the first few predicted steps for concurrent CGNAT allocations.
        for k in 1..=4 {
            push_port(base + k * stride + 1);
            push_port(base + k * stride - 1);
        }
        // 3. Compact contiguous tail from base in the allocation direction.
        let dir = if stride > 0 { 1 } else { -1 };
        for offset in 1..=16 {
            push_port(base + offset * dir);
        }
        // 4. Include observed base port as fallback in case NAT reused it.
        push_port(base);
    } else {
        // Unknown / noisy stride: compact interleaved window centered on base_port.
        push_port(base);
        let half = (max_ports as i32 / 2).min(24);
        for d in 1..=half {
            push_port(base + d);
            push_port(base - d);
        }
    }

    out
}

/// On macOS/iOS, bind an IPv4 UDP socket to the kernel interface owning `local_ip` via
/// `IP_BOUND_IF` so packets bypass third-party proxy TUNs (e.g. Clash/Surge auto-route).
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub fn bind_socket_to_ip_interface(sock: &UdpSocket, local_ip: Ipv4Addr) -> bool {
    use std::ffi::CStr;
    use std::os::fd::AsRawFd;

    let target_be = u32::from_ne_bytes(local_ip.octets());
    let mut ifap: *mut libc::ifaddrs = std::ptr::null_mut();
    if unsafe { libc::getifaddrs(&mut ifap) } != 0 || ifap.is_null() {
        return false;
    }

    let mut matched_idx: libc::c_uint = 0;
    let mut cur = ifap;
    while !cur.is_null() {
        let ifa = unsafe { &*cur };
        if !ifa.ifa_addr.is_null() && !ifa.ifa_name.is_null() {
            let sa_family = unsafe { (*ifa.ifa_addr).sa_family } as i32;
            if sa_family == libc::AF_INET {
                let sin = unsafe { &*(ifa.ifa_addr as *const libc::sockaddr_in) };
                if sin.sin_addr.s_addr == target_be {
                    let name = unsafe { CStr::from_ptr(ifa.ifa_name) };
                    let idx = unsafe { libc::if_nametoindex(name.as_ptr()) };
                    if idx != 0 {
                        matched_idx = idx;
                        break;
                    }
                }
            }
        }
        cur = ifa.ifa_next;
    }
    unsafe { libc::freeifaddrs(ifap) };

    if matched_idx == 0 {
        return false;
    }
    const IP_BOUND_IF: libc::c_int = 25;
    let rc = unsafe {
        libc::setsockopt(
            sock.as_raw_fd(),
            libc::IPPROTO_IP,
            IP_BOUND_IF,
            (&matched_idx as *const libc::c_uint) as *const libc::c_void,
            std::mem::size_of::<libc::c_uint>() as libc::socklen_t,
        )
    };
    rc == 0
}

#[cfg(not(any(target_os = "macos", target_os = "ios")))]
pub fn bind_socket_to_ip_interface(_sock: &UdpSocket, _local_ip: Ipv4Addr) -> bool {
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    fn make_xor_mapped_response(tid: [u8; 12], ip: Ipv4Addr, port: u16) -> Vec<u8> {
        let mut pkt = Vec::with_capacity(32);
        pkt.extend_from_slice(&STUN_TYPE_BINDING_SUCCESS.to_be_bytes());
        pkt.extend_from_slice(&12u16.to_be_bytes());
        pkt.extend_from_slice(&STUN_MAGIC_COOKIE.to_be_bytes());
        pkt.extend_from_slice(&tid);
        pkt.extend_from_slice(&STUN_ATTR_XOR_MAPPED_ADDRESS.to_be_bytes());
        pkt.extend_from_slice(&8u16.to_be_bytes());
        pkt.push(0);
        pkt.push(1); // IPv4
        let xport = port ^ ((STUN_MAGIC_COOKIE >> 16) as u16);
        let xip = u32::from(ip) ^ STUN_MAGIC_COOKIE;
        pkt.extend_from_slice(&xport.to_be_bytes());
        pkt.extend_from_slice(&xip.to_be_bytes());
        pkt
    }

    #[test]
    fn test_parse_xor_mapped_and_indication() {
        let tid = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12];
        let resp = make_xor_mapped_response(tid, Ipv4Addr::new(222, 72, 128, 122), 58624);
        assert_eq!(
            parse_binding_response(&resp, &tid),
            Some(SocketAddrV4::new(Ipv4Addr::new(222, 72, 128, 122), 58624))
        );
        let wrong_tid = [9u8; 12];
        assert_eq!(parse_binding_response(&resp, &wrong_tid), None);

        let ind = build_binding_indication(tid);
        assert!(is_binding_indication(&ind));
        assert!(!is_binding_indication(&build_binding_request(tid)));
    }

    #[test]
    fn test_analyze_cone_and_symmetric_stride() {
        let ip = Ipv4Addr::new(101, 82, 114, 155);
        let cone = analyze_mapped_addrs(&[
            SocketAddrV4::new(ip, 16681),
            SocketAddrV4::new(ip, 16681),
            SocketAddrV4::new(ip, 16681),
        ])
        .unwrap();
        assert!(!cone.is_symmetric);
        assert_eq!(cone.base_port, 16681);
        assert_eq!(cone.stride, 0);

        let sym = analyze_mapped_addrs(&[
            SocketAddrV4::new(ip, 16397),
            SocketAddrV4::new(ip, 16391),
            SocketAddrV4::new(ip, 16403),
        ])
        .unwrap();
        assert!(sym.is_symmetric);
        assert_eq!(sym.base_port, 16403);
        assert_eq!(sym.stride, 6);
    }

    #[test]
    fn test_plan_punch_ports_bounded() {
        let hint = PunchHint {
            public_ip: Ipv4Addr::new(101, 82, 114, 155),
            base_port: 16403,
            stride: 6,
            is_symmetric: true,
        };
        let ports = plan_punch_ports(&hint, 36);
        assert!(ports.len() <= 36);
        assert_eq!(ports[0], 16409);
        assert_eq!(ports[1], 16415);
        assert!(ports.contains(&16408));
        assert!(ports.contains(&16410));

        let cone = PunchHint {
            is_symmetric: false,
            stride: 0,
            ..hint
        };
        assert_eq!(plan_punch_ports(&cone, 36), vec![16403]);
    }
}
