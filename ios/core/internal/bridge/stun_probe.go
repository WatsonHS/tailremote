package bridge

import (
	"crypto/rand"
	"encoding/binary"
	"net"
	"net/netip"
	"sort"
	"time"
)

const (
	stunMagicCookie        uint32 = 0x2112A442
	stunTypeBindingRequest uint16 = 0x0001
	stunTypeBindingInd     uint16 = 0x0011
	stunTypeBindingSuccess uint16 = 0x0101
	stunAttrMappedAddr     uint16 = 0x0001
	stunAttrXorMappedAddr  uint16 = 0x0020
)

// DefaultSTUNServers lists verified literal IPv4 STUN servers (low-latency domestic CN first,
// global fallbacks last) to bypass proxy Fake-IP DNS (198.18.0.0/15).
var DefaultSTUNServers = []netip.AddrPort{
	netip.MustParseAddrPort("58.215.252.240:18000"), // stun.douyucdn.cn
	netip.MustParseAddrPort("106.12.71.140:3478"),   // stun.chat.bilibili.com
	netip.MustParseAddrPort("175.6.157.101:3478"),   // stun.hitv.com
	netip.MustParseAddrPort("111.206.174.3:3478"),   // stun.miwifi.com
	netip.MustParseAddrPort("162.159.207.0:3478"),   // stun.cloudflare.com
	netip.MustParseAddrPort("74.125.250.129:19302"), // stun.l.google.com
}

// PunchHint carries a peer's STUN-observed NAT mapping and linear port stride over the
// encrypted Tailscale /api/offer channel to coordinate low-rate NAT hole punching.
type PunchHint struct {
	PublicIP    string `json:"publicIP"`
	BasePort    int    `json:"basePort"`
	Stride      int    `json:"stride"`
	IsSymmetric bool   `json:"isSymmetric"`
}

func randomSTUNTID() [12]byte {
	var tid [12]byte
	_, _ = rand.Read(tid[:])
	return tid
}

func BuildSTUNBindingRequest(tid [12]byte) []byte {
	pkt := make([]byte, 20)
	binary.BigEndian.PutUint16(pkt[0:2], stunTypeBindingRequest)
	binary.BigEndian.PutUint16(pkt[2:4], 0)
	binary.BigEndian.PutUint32(pkt[4:8], stunMagicCookie)
	copy(pkt[8:20], tid[:])
	return pkt
}

// BuildSTUNBindingIndication returns a minimal 20-byte RFC 5389 Binding Indication used to
// open NAT pinholes safely without triggering STUN error responses.
func BuildSTUNBindingIndication(tid [12]byte) []byte {
	pkt := make([]byte, 20)
	binary.BigEndian.PutUint16(pkt[0:2], stunTypeBindingInd)
	binary.BigEndian.PutUint16(pkt[2:4], 0)
	binary.BigEndian.PutUint32(pkt[4:8], stunMagicCookie)
	copy(pkt[8:20], tid[:])
	return pkt
}

func IsSTUNBindingIndication(pkt []byte) bool {
	return len(pkt) == 20 &&
		pkt[0] == 0x00 && pkt[1] == 0x11 &&
		pkt[2] == 0x00 && pkt[3] == 0x00 &&
		binary.BigEndian.Uint32(pkt[4:8]) == stunMagicCookie
}

func ParseSTUNBindingResponse(pkt []byte, expectedTID [12]byte) (netip.AddrPort, bool) {
	if len(pkt) < 20 {
		return netip.AddrPort{}, false
	}
	if binary.BigEndian.Uint16(pkt[0:2]) != stunTypeBindingSuccess ||
		binary.BigEndian.Uint32(pkt[4:8]) != stunMagicCookie {
		return netip.AddrPort{}, false
	}
	for i := 0; i < 12; i++ {
		if pkt[8+i] != expectedTID[i] {
			return netip.AddrPort{}, false
		}
	}
	msgLen := int(binary.BigEndian.Uint16(pkt[2:4]))
	end := 20 + msgLen
	if end > len(pkt) {
		end = len(pkt)
	}
	var fallback netip.AddrPort
	for pos := 20; pos+4 <= end; {
		attrType := binary.BigEndian.Uint16(pkt[pos : pos+2])
		attrLen := int(binary.BigEndian.Uint16(pkt[pos+2 : pos+4]))
		valStart := pos + 4
		valEnd := valStart + attrLen
		if valEnd > end {
			break
		}
		val := pkt[valStart:valEnd]
		if attrLen >= 8 && val[1] == 0x01 {
			if attrType == stunAttrXorMappedAddr {
				xport := binary.BigEndian.Uint16(val[2:4]) ^ uint16(stunMagicCookie>>16)
				xip := binary.BigEndian.Uint32(val[4:8]) ^ stunMagicCookie
				var ipBytes [4]byte
				binary.BigEndian.PutUint32(ipBytes[:], xip)
				if xport > 0 {
					return netip.AddrPortFrom(netip.AddrFrom4(ipBytes), xport), true
				}
			} else if attrType == stunAttrMappedAddr && !fallback.IsValid() {
				port := binary.BigEndian.Uint16(val[2:4])
				var ipBytes [4]byte
				copy(ipBytes[:], val[4:8])
				if port > 0 {
					fallback = netip.AddrPortFrom(netip.AddrFrom4(ipBytes), port)
				}
			}
		}
		pos = valStart + ((attrLen + 3) & ^3)
	}
	if fallback.IsValid() {
		return fallback, true
	}
	return netip.AddrPort{}, false
}

// AnalyzeSTUNMappings classifies NAT mapping behavior and estimates linear port stride
// from responses received on a single local UDP socket.
func AnalyzeSTUNMappings(addrs []netip.AddrPort) *PunchHint {
	if len(addrs) == 0 {
		return nil
	}
	var bestIP netip.Addr
	bestCount := 0
	for _, a := range addrs {
		ip := a.Addr().Unmap()
		if !ip.Is4() || ip.IsUnspecified() || ip.IsLoopback() || ip.IsLinkLocalUnicast() {
			continue
		}
		cnt := 0
		for _, b := range addrs {
			if b.Addr().Unmap() == ip {
				cnt++
			}
		}
		if cnt > bestCount {
			bestCount = cnt
			bestIP = ip
		}
	}
	if bestCount == 0 {
		return nil
	}
	portSet := make(map[int]struct{}, len(addrs))
	for _, a := range addrs {
		if a.Addr().Unmap() == bestIP && a.Port() > 0 {
			portSet[int(a.Port())] = struct{}{}
		}
	}
	if len(portSet) == 0 {
		return nil
	}
	ports := make([]int, 0, len(portSet))
	for p := range portSet {
		ports = append(ports, p)
	}
	sort.Ints(ports)
	if len(ports) == 1 {
		return &PunchHint{
			PublicIP:    bestIP.String(),
			BasePort:    ports[0],
			Stride:      0,
			IsSymmetric: false,
		}
	}
	var diffs []int
	for i := 1; i < len(ports); i++ {
		d := ports[i] - ports[i-1]
		if d > 0 && d <= 256 {
			diffs = append(diffs, d)
		}
	}
	stride := 0
	if len(diffs) > 0 {
		sort.Ints(diffs)
		med := diffs[len(diffs)/2]
		if med >= 1 && med <= 64 {
			stride = med
		}
	}
	return &PunchHint{
		PublicIP:    bestIP.String(),
		BasePort:    ports[len(ports)-1],
		Stride:      stride,
		IsSymmetric: true,
	}
}

// ProbeSTUNConn sends STUN Binding Requests concurrently from conn and clears its read
// deadline before returning. Stops early once >=3 replies arrive (or >=2 after 120ms).
func ProbeSTUNConn(conn *net.UDPConn, servers []netip.AddrPort, timeout time.Duration) *PunchHint {
	hint, _ := ProbeSTUNConnWithRaw(conn, servers, timeout)
	return hint
}

// ProbeSTUNConnWithRaw behaves like ProbeSTUNConn and also returns every raw mapped endpoint
// received, allowing diagnostics to inspect exact carrier CGNAT port jumps.
func ProbeSTUNConnWithRaw(conn *net.UDPConn, servers []netip.AddrPort, timeout time.Duration) (*PunchHint, []netip.AddrPort) {
	if conn == nil || len(servers) == 0 || timeout <= 0 {
		return nil, nil
	}
	defer func() { _ = conn.SetReadDeadline(time.Time{}) }()

	type pendingProbe struct {
		tid  [12]byte
		done bool
	}
	pending := make([]pendingProbe, 0, len(servers))
	for _, srv := range servers {
		tid := randomSTUNTID()
		pkt := BuildSTUNBindingRequest(tid)
		dst := net.UDPAddrFromAddrPort(srv)
		if _, err := conn.WriteToUDP(pkt, dst); err == nil {
			pending = append(pending, pendingProbe{tid: tid})
		}
	}
	if len(pending) == 0 {
		return nil, nil
	}

	start := time.Now()
	deadline := start.Add(timeout)
	earlyTwo := 120 * time.Millisecond
	if earlyTwo > timeout {
		earlyTwo = timeout
	}
	buf := make([]byte, 512)
	mapped := make([]netip.AddrPort, 0, len(pending))

	for time.Now().Before(deadline) {
		stepDeadline := time.Now().Add(20 * time.Millisecond)
		if stepDeadline.After(deadline) {
			stepDeadline = deadline
		}
		_ = conn.SetReadDeadline(stepDeadline)
		n, _, err := conn.ReadFromUDP(buf)
		if err == nil && n >= 20 {
			for i := range pending {
				if pending[i].done {
					continue
				}
				if ap, ok := ParseSTUNBindingResponse(buf[:n], pending[i].tid); ok {
					pending[i].done = true
					mapped = append(mapped, ap)
					break
				}
			}
		} else if err != nil {
			if ne, ok := err.(net.Error); !ok || !ne.Timeout() {
				break
			}
		}
		if len(mapped) >= 3 || (len(mapped) >= 2 && time.Since(start) >= earlyTwo) {
			break
		}
		if len(mapped) == len(pending) {
			break
		}
	}
	return AnalyzeSTUNMappings(mapped), mapped
}

// PlanPunchPorts returns a strictly bounded, IPS-safe target port sequence.
func PlanPunchPorts(hint *PunchHint, maxPorts int) []int {
	if hint == nil || hint.BasePort <= 0 || hint.BasePort > 65535 || maxPorts <= 0 {
		return nil
	}
	if !hint.IsSymmetric {
		return []int{hint.BasePort}
	}
	out := make([]int, 0, maxPorts)
	seen := make(map[int]struct{}, maxPorts)
	push := func(p int) {
		if len(out) >= maxPorts || p < 1 || p > 65535 {
			return
		}
		if _, ok := seen[p]; ok {
			return
		}
		seen[p] = struct{}{}
		out = append(out, p)
	}
	base := hint.BasePort
	stride := hint.Stride
	if stride != 0 && stride >= -64 && stride <= 64 {
		for k := 1; k <= 8; k++ {
			push(base + k*stride)
		}
		for k := 1; k <= 4; k++ {
			push(base + k*stride + 1)
			push(base + k*stride - 1)
		}
		dir := 1
		if stride < 0 {
			dir = -1
		}
		for off := 1; off <= 16; off++ {
			push(base + off*dir)
		}
		push(base)
	} else {
		push(base)
		half := maxPorts / 2
		if half > 24 {
			half = 24
		}
		for d := 1; d <= half; d++ {
			push(base + d)
			push(base - d)
		}
	}
	return out
}
