package bridge

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const (
	directLegUSB = "usb"
	directLegLAN = "lan"
	directLegWAN = "wan"

	// ICE priorities ordered strictly above Tailscale fallback so libwebrtc auto-upgrades
	// whenever a direct physical path passes STUN connectivity checks.
	prioAnswerUSB       uint32 = 2122260223
	prioAnswerLAN       uint32 = 2122194687
	prioAnswerWAN       uint32 = 2122129151
	prioAnswerWANAlt    uint32 = 2122096383
	prioAnswerTailscale uint32 = 2122063615

	prioOfferUSB       uint32 = 2122260223
	prioOfferLAN       uint32 = 2122194687
	prioOfferWAN       uint32 = 1686052607 // srflx
	prioOfferWANAlt    uint32 = 1686019839 // secondary srflx
	prioOfferTailscale uint32 = 2122063615

	// Minimum payload size to treat a received packet on a direct leg as real DTLS/SRTP
	// media traffic (excludes 20-byte punch indications and small STUN consent checks).
	directMediaMinBytes = 100
)

// DirectRelayLeg forwards raw encrypted WebRTC UDP datagrams between a dedicated local
// 127.0.0.1:<localPort> socket (for libwebrtc) and an OS UDP socket bound directly to a
// physical interface (USB 169.254.x.x, Wi-Fi/Ethernet LAN, or STUN-probed WAN).
type DirectRelayLeg struct {
	kind    string
	ifName  string
	localIP netip.Addr
	osConn  *net.UDPConn
	osPort  int
	natHint *PunchHint

	mu          sync.Mutex
	localConn   *net.UDPConn
	localPort   int
	started     bool
	punchCancel context.CancelFunc

	localPeer  atomic.Pointer[net.UDPAddr]
	remotePeer atomic.Pointer[net.UDPAddr]

	txPackets       atomic.Uint64
	rxPackets       atomic.Uint64
	txBytes         atomic.Uint64
	rxBytes         atomic.Uint64
	txErrors        atomic.Uint64
	rxErrors        atomic.Uint64
	lastRxNano      atomic.Int64
	lastMediaRxNano atomic.Int64

	closeOnce sync.Once
	closed    atomic.Bool
	wg        sync.WaitGroup
}

func newDirectRelayLeg(kind, ifName string, bindAddr string, localIP netip.Addr) (*DirectRelayLeg, error) {
	osConn, err := listenUDP4OnInterface(bindAddr, ifName)
	if err != nil {
		return nil, err
	}
	tuneOSUDPBuffers(osConn, loopbackUDPRcvBufTarget, loopbackUDPSndBufTarget)
	u, ok := osConn.LocalAddr().(*net.UDPAddr)
	if !ok || u.Port <= 0 {
		_ = osConn.Close()
		return nil, fmt.Errorf("direct_relay: invalid OS UDP addr %v", osConn.LocalAddr())
	}
	return &DirectRelayLeg{
		kind:    kind,
		ifName:  ifName,
		localIP: localIP.Unmap(),
		osConn:  osConn,
		osPort:  u.Port,
	}, nil
}

// StartForwarding binds a 127.0.0.1 loopback endpoint for libwebrtc and starts bidirectional
// forwarding with the expected remote peer address.
func (l *DirectRelayLeg) StartForwarding(remote *net.UDPAddr, initialLocalPeer *net.UDPAddr) (int, error) {
	if remote == nil || remote.Port <= 0 || len(remote.IP) == 0 {
		return 0, errors.New("direct_relay: invalid remote address")
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.closed.Load() {
		return 0, errors.New("direct_relay: closed")
	}
	l.remotePeer.Store(cloneUDPAddr(remote))
	if initialLocalPeer != nil && initialLocalPeer.Port > 0 {
		l.localPeer.Store(cloneUDPAddr(initialLocalPeer))
	}
	if l.started {
		return l.localPort, nil
	}
	lc, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		return 0, err
	}
	tuneOSUDPBuffers(lc, loopbackUDPRcvBufTarget, loopbackUDPSndBufTarget)
	lu, ok := lc.LocalAddr().(*net.UDPAddr)
	if !ok || lu.Port <= 0 {
		_ = lc.Close()
		return 0, errors.New("direct_relay: invalid loopback addr")
	}
	l.localConn = lc
	l.localPort = lu.Port
	l.started = true
	l.wg.Add(2)
	go l.localToOSLoop()
	go l.osToLocalLoop()
	return l.localPort, nil
}

func (l *DirectRelayLeg) SetLocalPeerAddr(addr *net.UDPAddr) {
	if addr != nil && addr.Port > 0 {
		l.localPeer.Store(cloneUDPAddr(addr))
	}
}

func (l *DirectRelayLeg) SetRemoteAddr(addr *net.UDPAddr) {
	if addr != nil && addr.Port > 0 {
		l.remotePeer.Store(cloneUDPAddr(addr))
	}
}

func (l *DirectRelayLeg) LocalPort() int {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.localPort
}

func (l *DirectRelayLeg) RemoteAddr() *net.UDPAddr {
	if p := l.remotePeer.Load(); p != nil {
		return cloneUDPAddr(p)
	}
	return nil
}

func (l *DirectRelayLeg) HasRecentMedia(within time.Duration) bool {
	mediaTS := l.lastMediaRxNano.Load()
	if mediaTS <= 0 {
		return false
	}
	if time.Since(time.Unix(0, mediaTS)) <= within {
		return true
	}
	// On a completely static screen with no large video frames for several seconds, keep
	// treating this leg as active while STUN consent / RTCP packets are still arriving.
	rxTS := l.lastRxNano.Load()
	return rxTS > 0 && time.Since(time.Unix(0, rxTS)) <= within
}

func (l *DirectRelayLeg) Counters() UDPRelayCounters {
	return UDPRelayCounters{
		TXPackets: l.txPackets.Load(),
		RXPackets: l.rxPackets.Load(),
		TXBytes:   l.txBytes.Load(),
		RXBytes:   l.rxBytes.Load(),
		TXErrors:  l.txErrors.Load(),
		RXErrors:  l.rxErrors.Load(),
	}
}

// StartPunch fires a bounded, low-rate sequence of 20-byte STUN Binding Indications from
// this leg's OS UDP socket toward the peer's public NAT endpoint to coordinate hole punching.
func (l *DirectRelayLeg) StartPunch(parentCtx context.Context, hint *PunchHint, logf func(string, ...any)) {
	if l == nil || hint == nil || hint.BasePort <= 0 || hint.BasePort > 65535 {
		return
	}
	ip, err := netip.ParseAddr(strings.TrimSpace(hint.PublicIP))
	if err != nil {
		return
	}
	ip = ip.Unmap()
	if !ip.Is4() || ip.IsLoopback() || ip.IsUnspecified() || ip.IsLinkLocalUnicast() ||
		ip.IsMulticast() || isTailscaleAddr(ip) || isFakeIPv4(ip) {
		return
	}
	var ports []int
	var interval time.Duration
	if hint.IsSymmetric {
		ports = PlanPunchPorts(hint, 36)
		interval = 25 * time.Millisecond
	} else {
		ports = []int{hint.BasePort, hint.BasePort, hint.BasePort}
		interval = 50 * time.Millisecond
	}
	if len(ports) == 0 {
		return
	}

	l.mu.Lock()
	if l.closed.Load() {
		l.mu.Unlock()
		return
	}
	if l.punchCancel != nil {
		l.punchCancel()
	}
	ctx, cancel := context.WithCancel(parentCtx)
	l.punchCancel = cancel
	l.mu.Unlock()

	startNano := time.Now().UnixNano()
	if logf != nil {
		logf("[direct] start %s[%s] punch -> %s:%d (sym=%v stride=%d probes=%d)",
			l.kind, l.ifName, ip, hint.BasePort, hint.IsSymmetric, hint.Stride, len(ports))
	}
	l.wg.Add(1)
	go func() {
		defer l.wg.Done()
		defer cancel()
		for i, port := range ports {
			if l.closed.Load() || l.lastRxNano.Load() > startNano {
				return
			}
			pkt := BuildSTUNBindingIndication(randomSTUNTID())
			dst := &net.UDPAddr{IP: net.IP(ip.AsSlice()), Port: port}
			_, _ = l.osConn.WriteToUDP(pkt, dst)
			if i+1 >= len(ports) {
				return
			}
			t := time.NewTimer(interval)
			select {
			case <-ctx.Done():
				t.Stop()
				return
			case <-t.C:
			}
		}
	}()
}

func (l *DirectRelayLeg) Close() {
	if l == nil {
		return
	}
	l.closeOnce.Do(func() {
		l.closed.Store(true)
		l.mu.Lock()
		pc := l.punchCancel
		l.punchCancel = nil
		lc := l.localConn
		l.mu.Unlock()
		if pc != nil {
			pc()
		}
		if lc != nil {
			_ = lc.Close()
		}
		if l.osConn != nil {
			_ = l.osConn.Close()
		}
		l.wg.Wait()
	})
}

func (l *DirectRelayLeg) localToOSLoop() {
	defer l.wg.Done()
	buf := make([]byte, udpRelayBufferSize)
	for {
		n, from, err := l.localConn.ReadFromUDP(buf)
		if err != nil {
			if l.closed.Load() || errors.Is(err, net.ErrClosed) {
				return
			}
			l.txErrors.Add(1)
			continue
		}
		if n <= 0 || from == nil || !from.IP.IsLoopback() {
			continue
		}
		curLocal := l.localPeer.Load()
		if curLocal == nil || curLocal.Port != from.Port || !curLocal.IP.Equal(from.IP) {
			l.localPeer.Store(cloneUDPAddr(from))
		}
		remote := l.remotePeer.Load()
		if remote == nil {
			continue
		}
		written, werr := l.osConn.WriteToUDP(buf[:n], remote)
		if werr != nil {
			if l.closed.Load() || errors.Is(werr, net.ErrClosed) {
				return
			}
			l.txErrors.Add(1)
			continue
		}
		l.txPackets.Add(1)
		l.txBytes.Add(uint64(written))
	}
}

func (l *DirectRelayLeg) osToLocalLoop() {
	defer l.wg.Done()
	buf := make([]byte, udpRelayBufferSize)
	for {
		n, from, err := l.osConn.ReadFromUDP(buf)
		if err != nil {
			if l.closed.Load() || errors.Is(err, net.ErrClosed) {
				return
			}
			l.rxErrors.Add(1)
			continue
		}
		if n <= 0 || from == nil {
			continue
		}
		if IsSTUNBindingIndication(buf[:n]) {
			continue
		}
		// Security guard: only accept datagrams matching the expected remote peer IP exchanged
		// over the authenticated Tailscale signaling channel (allows NAT-shifted port updates).
		curRemote := l.remotePeer.Load()
		if curRemote == nil || !curRemote.IP.Equal(from.IP) {
			continue
		}
		if curRemote.Port != from.Port {
			l.remotePeer.Store(cloneUDPAddr(from))
		}
		nowNano := time.Now().UnixNano()
		l.lastRxNano.Store(nowNano)
		if n >= directMediaMinBytes {
			l.lastMediaRxNano.Store(nowNano)
		}
		local := l.localPeer.Load()
		if local == nil {
			continue
		}
		written, werr := l.localConn.WriteToUDP(buf[:n], local)
		if werr != nil {
			if l.closed.Load() || errors.Is(werr, net.ErrClosed) {
				return
			}
			l.rxErrors.Add(1)
			continue
		}
		l.rxPackets.Add(1)
		l.rxBytes.Add(uint64(written))
	}
}

type discoveredDirectIfaces struct {
	usbIf      string
	usbIP      netip.Addr
	wifiIf     string
	wifiIP     netip.Addr
	cellIf     string
	cellIP     netip.Addr
	physIf     string
	physIP     netip.Addr
	isCellular bool
	summary    string
}

func isIgnoredUSBInterface(name string) bool {
	return name == "en0" ||
		strings.HasPrefix(name, "lo") ||
		strings.HasPrefix(name, "utun") ||
		strings.HasPrefix(name, "awdl") ||
		strings.HasPrefix(name, "llw") ||
		strings.HasPrefix(name, "pdp_ip") ||
		strings.HasPrefix(name, "ipsec") ||
		strings.HasPrefix(name, "ap") ||
		strings.HasPrefix(name, "gif") ||
		strings.HasPrefix(name, "stf") ||
		strings.HasPrefix(name, "XHC")
}

func discoverDirectInterfaces(preferredIf string) discoveredDirectIfaces {
	var out discoveredDirectIfaces
	preferredIf = strings.TrimSpace(preferredIf)
	if strings.HasPrefix(preferredIf, "utun") || strings.HasPrefix(preferredIf, "lo") {
		preferredIf = ""
	}
	ifaces, err := net.Interfaces()
	if err != nil {
		return out
	}

	firstRoutableV4 := func(iface net.Interface) (netip.Addr, bool) {
		addrs, err := iface.Addrs()
		if err != nil {
			return netip.Addr{}, false
		}
		for _, a := range addrs {
			ipNet, ok := a.(*net.IPNet)
			if !ok {
				continue
			}
			addr, ok := netip.AddrFromSlice(ipNet.IP)
			if !ok {
				continue
			}
			addr = addr.Unmap()
			if addr.Is4() && !addr.IsLoopback() && !addr.IsLinkLocalUnicast() &&
				!addr.IsUnspecified() && !isTailscaleAddr(addr) && !isFakeIPv4(addr) {
				return addr, true
			}
		}
		return netip.Addr{}, false
	}

	var diagParts []string
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		name := iface.Name
		var v4List []string
		if addrs, err := iface.Addrs(); err == nil {
			for _, a := range addrs {
				ipNet, ok := a.(*net.IPNet)
				if !ok {
					continue
				}
				addr, ok := netip.AddrFromSlice(ipNet.IP)
				if !ok {
					continue
				}
				addr = addr.Unmap()
				if !addr.Is4() {
					continue
				}
				v4List = append(v4List, addr.String())
				// Accept any non-virtual UP interface carrying 169.254.x.x (iOS USB-C NCM may
				// appear as en1..en9, anpi*, or ncm* depending on OS version).
				if !out.usbIP.IsValid() && isLinkLocalV4(addr) && !isIgnoredUSBInterface(name) {
					out.usbIf = name
					out.usbIP = addr
				}
			}
		}
		if len(v4List) > 0 {
			diagParts = append(diagParts, fmt.Sprintf("%s=%s", name, strings.Join(v4List, ",")))
		}
		if preferredIf != "" && name == preferredIf {
			out.physIf = name
			out.isCellular = strings.HasPrefix(name, "pdp_ip")
			if ip, ok := firstRoutableV4(iface); ok {
				out.physIP = ip
			}
		}
		if name == "en0" && out.wifiIf == "" {
			if ip, ok := firstRoutableV4(iface); ok {
				out.wifiIf = name
				out.wifiIP = ip
			}
		} else if strings.HasPrefix(name, "pdp_ip") && out.cellIf == "" {
			if ip, ok := firstRoutableV4(iface); ok {
				out.cellIf = name
				out.cellIP = ip
			}
		}
	}

	if out.physIf == "" {
		if preferredIf != "" {
			out.physIf = preferredIf
			out.isCellular = strings.HasPrefix(preferredIf, "pdp_ip")
		} else if out.wifiIf != "" {
			out.physIf = out.wifiIf
			out.physIP = out.wifiIP
		} else if out.cellIf != "" {
			out.physIf = out.cellIf
			out.physIP = out.cellIP
			out.isCellular = true
		}
	}
	out.summary = strings.Join(diagParts, " ")
	return out
}

type preparedDirectLegs struct {
	usb *DirectRelayLeg
	lan *DirectRelayLeg
	wan []*DirectRelayLeg // ordered with Cone NAT first, then preferred interface
}

func (p *preparedDirectLegs) closeAll() {
	if p == nil {
		return
	}
	if p.usb != nil {
		p.usb.Close()
		p.usb = nil
	}
	if p.lan != nil {
		p.lan.Close()
		p.lan = nil
	}
	for _, w := range p.wan {
		if w != nil {
			w.Close()
		}
	}
	p.wan = nil
}

func formatRawAddrPorts(raw []netip.AddrPort) string {
	parts := make([]string, 0, len(raw))
	for _, ap := range raw {
		parts = append(parts, ap.String())
	}
	return "[" + strings.Join(parts, ",") + "]"
}

// prepareDirectLegs opens best-effort USB, LAN, and WAN OS UDP sockets bound to physical
// interfaces. When both Wi-Fi (en0) and Cellular (pdp_ip*) are present, both WAN legs are
// STUN-probed in parallel (<=280ms total) so a Cone-NAT Wi-Fi interface can punch directly
// even while Tailscale failover prefers a symmetric-NAT 5G interface.
func prepareDirectLegs(preferredIf string, logf func(string, ...any)) *preparedDirectLegs {
	res := &preparedDirectLegs{}
	info := discoverDirectInterfaces(preferredIf)
	if logf != nil {
		logf("[direct] ifaces: pref=%s usb=%s(%v) wifi=%s(%v) cell=%s(%v) all={%s}",
			preferredIf, info.usbIf, info.usbIP, info.wifiIf, info.wifiIP, info.cellIf, info.cellIP, info.summary)
	}
	if info.usbIf != "" && info.usbIP.IsValid() {
		if leg, err := newDirectRelayLeg(directLegUSB, info.usbIf, net.JoinHostPort(info.usbIP.String(), "0"), info.usbIP); err == nil {
			res.usb = leg
		} else if logf != nil {
			logf("[direct] usb leg bind (%s %s) skipped: %v", info.usbIf, info.usbIP, err)
		}
	}
	if info.wifiIf != "" && info.wifiIP.IsValid() && info.wifiIP.IsPrivate() {
		if leg, err := newDirectRelayLeg(directLegLAN, info.wifiIf, net.JoinHostPort(info.wifiIP.String(), "0"), info.wifiIP); err == nil {
			res.lan = leg
		} else if logf != nil {
			logf("[direct] lan leg bind (%s %s) skipped: %v", info.wifiIf, info.wifiIP, err)
		}
	}

	type wanTarget struct {
		ifName string
		local  netip.Addr
		isPref bool
	}
	var targets []wanTarget
	addTarget := func(ifName string, ip netip.Addr) {
		if ifName == "" {
			return
		}
		for _, t := range targets {
			if t.ifName == ifName {
				return
			}
		}
		targets = append(targets, wanTarget{ifName: ifName, local: ip, isPref: ifName == info.physIf})
	}
	addTarget(info.physIf, info.physIP)
	addTarget(info.wifiIf, info.wifiIP)
	addTarget(info.cellIf, info.cellIP)
	if len(targets) > 2 {
		targets = targets[:2]
	}

	if len(targets) > 0 {
		results := make([]*DirectRelayLeg, len(targets))
		var wg sync.WaitGroup
		for i, tgt := range targets {
			wg.Add(1)
			go func(idx int, t wanTarget) {
				defer wg.Done()
				leg, err := newDirectRelayLeg(directLegWAN, t.ifName, "0.0.0.0:0", t.local)
				if err != nil {
					if logf != nil {
						logf("[direct] wan leg bind (%s) skipped: %v", t.ifName, err)
					}
					return
				}
				hint, raw := ProbeSTUNConnWithRaw(leg.osConn, DefaultSTUNServers, 280*time.Millisecond)
				if hint != nil {
					leg.natHint = hint
					results[idx] = leg
					if logf != nil {
						logf("[direct] STUN via %s -> %s:%d (sym=%v stride=%d) raw=%s",
							t.ifName, hint.PublicIP, hint.BasePort, hint.IsSymmetric, hint.Stride, formatRawAddrPorts(raw))
					}
				} else {
					if logf != nil {
						logf("[direct] STUN via %s -> timeout (0 replies)", t.ifName)
					}
					leg.Close()
				}
			}(i, tgt)
		}
		wg.Wait()

		// Order Cone NAT (!IsSymmetric) first so the primary punchHint targets deterministic ports.
		for _, leg := range results {
			if leg != nil && leg.natHint != nil && !leg.natHint.IsSymmetric {
				res.wan = append(res.wan, leg)
			}
		}
		for _, leg := range results {
			if leg != nil && leg.natHint != nil && leg.natHint.IsSymmetric {
				res.wan = append(res.wan, leg)
			}
		}
	}
	return res
}
