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
	prioAnswerTailscale uint32 = 2122063615

	prioOfferUSB       uint32 = 2122260223
	prioOfferLAN       uint32 = 2122194687
	prioOfferWAN       uint32 = 1686052607 // srflx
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
	ts := l.lastMediaRxNano.Load()
	if ts <= 0 {
		return false
	}
	return time.Since(time.Unix(0, ts)) <= within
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
		logf("[direct] start %s punch -> %s:%d (sym=%v stride=%d probes=%d)",
			l.kind, ip, hint.BasePort, hint.IsSymmetric, hint.Stride, len(ports))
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
	physIf     string
	physIP     netip.Addr
	isCellular bool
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

	var fallbackWifiIf, fallbackCellIf string
	var fallbackWifiIP, fallbackCellIP netip.Addr

	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		name := iface.Name
		if strings.HasPrefix(name, "en") && name != "en0" && !out.usbIP.IsValid() {
			if addrs, err := iface.Addrs(); err == nil {
				for _, a := range addrs {
					if ipNet, ok := a.(*net.IPNet); ok {
						if addr, ok := netip.AddrFromSlice(ipNet.IP); ok {
							addr = addr.Unmap()
							if addr.Is4() && isLinkLocalV4(addr) {
								out.usbIf = name
								out.usbIP = addr
								break
							}
						}
					}
				}
			}
		}
		if preferredIf != "" && name == preferredIf {
			out.physIf = name
			out.isCellular = strings.HasPrefix(name, "pdp_ip")
			if ip, ok := firstRoutableV4(iface); ok {
				out.physIP = ip
			}
		}
		if name == "en0" && fallbackWifiIf == "" {
			if ip, ok := firstRoutableV4(iface); ok {
				fallbackWifiIf = name
				fallbackWifiIP = ip
			}
		} else if strings.HasPrefix(name, "pdp_ip") && fallbackCellIf == "" {
			fallbackCellIf = name
			if ip, ok := firstRoutableV4(iface); ok {
				fallbackCellIP = ip
			}
		}
	}

	if out.physIf == "" {
		if preferredIf != "" {
			out.physIf = preferredIf
			out.isCellular = strings.HasPrefix(preferredIf, "pdp_ip")
		} else if fallbackWifiIf != "" {
			out.physIf = fallbackWifiIf
			out.physIP = fallbackWifiIP
		} else if fallbackCellIf != "" {
			out.physIf = fallbackCellIf
			out.physIP = fallbackCellIP
			out.isCellular = true
		}
	}
	return out
}

// prepareDirectLegs opens best-effort USB, LAN, and WAN OS UDP sockets bound to physical
// interfaces and runs a fast STUN probe on the WAN socket (<=280ms). Never fails the session.
func prepareDirectLegs(preferredIf string, logf func(string, ...any)) (usbLeg, lanLeg, wanLeg *DirectRelayLeg) {
	info := discoverDirectInterfaces(preferredIf)
	if info.usbIf != "" && info.usbIP.IsValid() {
		if leg, err := newDirectRelayLeg(directLegUSB, info.usbIf, net.JoinHostPort(info.usbIP.String(), "0"), info.usbIP); err == nil {
			usbLeg = leg
		} else if logf != nil {
			logf("[direct] usb leg bind (%s %s) skipped: %v", info.usbIf, info.usbIP, err)
		}
	}
	if !info.isCellular && info.physIf != "" && info.physIP.IsValid() && info.physIP.IsPrivate() {
		if leg, err := newDirectRelayLeg(directLegLAN, info.physIf, net.JoinHostPort(info.physIP.String(), "0"), info.physIP); err == nil {
			lanLeg = leg
		} else if logf != nil {
			logf("[direct] lan leg bind (%s %s) skipped: %v", info.physIf, info.physIP, err)
		}
	}
	if info.physIf != "" {
		if leg, err := newDirectRelayLeg(directLegWAN, info.physIf, "0.0.0.0:0", info.physIP); err == nil {
			leg.natHint = ProbeSTUNConn(leg.osConn, DefaultSTUNServers, 280*time.Millisecond)
			if leg.natHint != nil {
				wanLeg = leg
				if logf != nil {
					logf("[direct] STUN via %s -> %s:%d (sym=%v stride=%d)",
						info.physIf, leg.natHint.PublicIP, leg.natHint.BasePort, leg.natHint.IsSymmetric, leg.natHint.Stride)
				}
			} else {
				leg.Close()
			}
		} else if logf != nil {
			logf("[direct] wan leg bind (%s) skipped: %v", info.physIf, err)
		}
	}
	return usbLeg, lanLeg, wanLeg
}
