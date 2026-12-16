package bridge

import (
	"errors"
	"fmt"
	"log"
	"net"
	"net/netip"
	"reflect"
	"sync"
	"sync/atomic"
	"unsafe"

	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"tailscale.com/tsnet"
)

const (
	// gVisor defaults UDP SO_RCVBUF to 32 KiB (~8-12 packets), which overflows immediately
	// on 4K HEVC keyframe bursts (up to 256-350 KiB). Raise to 4 MiB (gVisor's ceiling).
	gvisorUDPReceiveBufferBytes = 4 << 20
	gvisorUDPSendBufferBytes    = 1 << 20

	// Loopback lo0 socket buffers on iOS/macOS also benefit from multi-megabyte headroom
	// so bursts forwarded to libwebrtc never trigger silent kernel ENOBUFS drops.
	loopbackUDPRcvBufTarget = 4 << 20
	loopbackUDPSndBufTarget = 4 << 20

	udpRelayBufferSize = 65536
)

// UDPRelayCounters exposes packet/byte counters for diagnostics.
type UDPRelayCounters struct {
	TXPackets uint64 `json:"txPackets"`
	RXPackets uint64 `json:"rxPackets"`
	TXBytes   uint64 `json:"txBytes"`
	RXBytes   uint64 `json:"rxBytes"`
	TXErrors  uint64 `json:"txErrors"`
	RXErrors  uint64 `json:"rxErrors"`
}

// UDPRelay transparently forwards raw encrypted WebRTC UDP datagrams (STUN/DTLS/SRTP/SRTCP)
// between Google libwebrtc bound on 127.0.0.1 and a Tailscale tsnet userspace UDP socket
// (100.x.y.z / fd7a:...) without claiming an iOS system VPN.
type UDPRelay struct {
	localConn *net.UDPConn
	tsnetConn net.PacketConn
	tsnetIP   netip.Addr
	tsnetPort int
	localPort int

	localPeer  atomic.Pointer[net.UDPAddr]
	remotePeer atomic.Pointer[net.UDPAddr]

	txPackets atomic.Uint64
	rxPackets atomic.Uint64
	txBytes   atomic.Uint64
	rxBytes   atomic.Uint64
	txErrors  atomic.Uint64
	rxErrors  atomic.Uint64

	closeOnce sync.Once
	closed    atomic.Bool
	wg        sync.WaitGroup
}

// NewTSNetUDPRelay binds a loopback IPv4 UDP socket and a tsnet UDP socket and starts
// bidirectional zero-allocation forwarding loops.
func NewTSNetUDPRelay(srv *tsnet.Server, initialLocalPeer *net.UDPAddr) (*UDPRelay, error) {
	if srv == nil {
		return nil, errors.New("udp_relay: tailscale node is not running")
	}
	v4, v6 := srv.TailscaleIPs()
	var tsIP netip.Addr
	var tsNet string
	if v4.IsValid() {
		tsIP = v4
		tsNet = "udp4"
	} else if v6.IsValid() {
		tsIP = v6
		tsNet = "udp6"
	} else {
		return nil, errors.New("udp_relay: tailscale node has no tailnet IP yet")
	}

	localConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		return nil, fmt.Errorf("udp_relay: listen loopback: %w", err)
	}
	tuneOSUDPBuffers(localConn, loopbackUDPRcvBufTarget, loopbackUDPSndBufTarget)

	tsConn, err := srv.ListenPacket(tsNet, net.JoinHostPort(tsIP.String(), "0"))
	if err != nil {
		_ = localConn.Close()
		return nil, fmt.Errorf("udp_relay: listen tsnet (%s): %w", tsIP, err)
	}
	tuned := tuneGVisorUDPBuffers(tsConn, gvisorUDPReceiveBufferBytes, gvisorUDPSendBufferBytes)
	log.Printf("udp_relay: opened local=%s <-> tsnet=%s (gVisor 4MiB tuned=%v)", localConn.LocalAddr(), tsConn.LocalAddr(), tuned)

	relay, err := NewUDPRelayFromConns(localConn, tsConn, tsIP, initialLocalPeer, nil)
	if err != nil {
		_ = localConn.Close()
		_ = tsConn.Close()
		return nil, err
	}
	return relay, nil
}

// NewUDPRelayFromConns constructs a UDPRelay from pre-created sockets (used directly in unit tests).
func NewUDPRelayFromConns(
	localConn *net.UDPConn,
	tsnetConn net.PacketConn,
	tsIP netip.Addr,
	initialLocalPeer *net.UDPAddr,
	initialRemotePeer *net.UDPAddr,
) (*UDPRelay, error) {
	if localConn == nil || tsnetConn == nil {
		return nil, errors.New("udp_relay: nil connection")
	}
	localUDP, ok := localConn.LocalAddr().(*net.UDPAddr)
	if !ok || localUDP.Port <= 0 {
		return nil, errors.New("udp_relay: invalid local UDP address")
	}
	tsPort := 0
	if u, ok := tsnetConn.LocalAddr().(*net.UDPAddr); ok {
		tsPort = u.Port
		if !tsIP.IsValid() {
			if addr, ok := netip.AddrFromSlice(u.IP); ok {
				tsIP = addr.Unmap()
			}
		}
	} else if _, portStr, err := net.SplitHostPort(tsnetConn.LocalAddr().String()); err == nil {
		_, _ = fmt.Sscanf(portStr, "%d", &tsPort)
	}
	if tsPort <= 0 {
		return nil, fmt.Errorf("udp_relay: invalid tsnet UDP address %v", tsnetConn.LocalAddr())
	}

	r := &UDPRelay{
		localConn: localConn,
		tsnetConn: tsnetConn,
		tsnetIP:   tsIP,
		tsnetPort: tsPort,
		localPort: localUDP.Port,
	}
	if initialLocalPeer != nil && initialLocalPeer.Port > 0 {
		cp := cloneUDPAddr(initialLocalPeer)
		r.localPeer.Store(cp)
	}
	if initialRemotePeer != nil && initialRemotePeer.Port > 0 {
		cp := cloneUDPAddr(initialRemotePeer)
		r.remotePeer.Store(cp)
	}

	r.wg.Add(2)
	go r.localToTSNetLoop()
	go r.tsnetToLocalLoop()
	return r, nil
}

func (r *UDPRelay) LocalPort() int {
	return r.localPort
}

func (r *UDPRelay) TSNetIP() netip.Addr {
	return r.tsnetIP
}

func (r *UDPRelay) TSNetPort() int {
	return r.tsnetPort
}

// SetRemoteAddr updates the target remote host Tailnet UDP endpoint extracted from SDP Answer.
func (r *UDPRelay) SetRemoteAddr(addr *net.UDPAddr) {
	if addr == nil || addr.Port <= 0 {
		return
	}
	r.remotePeer.Store(cloneUDPAddr(addr))
}

// SetLocalPeerAddr sets or updates libwebrtc's loopback UDP endpoint (127.0.0.1:<port>).
func (r *UDPRelay) SetLocalPeerAddr(addr *net.UDPAddr) {
	if addr == nil || addr.Port <= 0 {
		return
	}
	r.localPeer.Store(cloneUDPAddr(addr))
}

func (r *UDPRelay) RemoteAddr() *net.UDPAddr {
	if p := r.remotePeer.Load(); p != nil {
		return cloneUDPAddr(p)
	}
	return nil
}

func (r *UDPRelay) LocalPeerAddr() *net.UDPAddr {
	if p := r.localPeer.Load(); p != nil {
		return cloneUDPAddr(p)
	}
	return nil
}

func (r *UDPRelay) Counters() UDPRelayCounters {
	return UDPRelayCounters{
		TXPackets: r.txPackets.Load(),
		RXPackets: r.rxPackets.Load(),
		TXBytes:   r.txBytes.Load(),
		RXBytes:   r.rxBytes.Load(),
		TXErrors:  r.txErrors.Load(),
		RXErrors:  r.rxErrors.Load(),
	}
}

func (r *UDPRelay) Close() {
	r.closeOnce.Do(func() {
		r.closed.Store(true)
		_ = r.localConn.Close()
		_ = r.tsnetConn.Close()
		r.wg.Wait()
	})
}

func (r *UDPRelay) localToTSNetLoop() {
	defer r.wg.Done()
	buf := make([]byte, udpRelayBufferSize)
	for {
		n, from, err := r.localConn.ReadFromUDP(buf)
		if err != nil {
			if r.closed.Load() || errors.Is(err, net.ErrClosed) {
				return
			}
			r.txErrors.Add(1)
			continue
		}
		if n <= 0 || from == nil {
			continue
		}
		// Security guard: only accept packets from local loopback (same iOS device).
		if !from.IP.IsLoopback() {
			continue
		}
		curLocal := r.localPeer.Load()
		if curLocal == nil || curLocal.Port != from.Port || !curLocal.IP.Equal(from.IP) {
			r.localPeer.Store(cloneUDPAddr(from))
		}
		remote := r.remotePeer.Load()
		if remote == nil {
			continue
		}
		written, werr := r.tsnetConn.WriteTo(buf[:n], remote)
		if werr != nil {
			if r.closed.Load() || errors.Is(werr, net.ErrClosed) {
				return
			}
			r.txErrors.Add(1)
			continue
		}
		r.txPackets.Add(1)
		r.txBytes.Add(uint64(written))
	}
}

func (r *UDPRelay) tsnetToLocalLoop() {
	defer r.wg.Done()
	buf := make([]byte, udpRelayBufferSize)
	for {
		n, from, err := r.tsnetConn.ReadFrom(buf)
		if err != nil {
			if r.closed.Load() || errors.Is(err, net.ErrClosed) {
				return
			}
			r.rxErrors.Add(1)
			continue
		}
		if n <= 0 {
			continue
		}
		// If remote host replies from the expected IP on a re-bound port (or before SetRemoteAddr),
		// keep forwarding smoothly if IP matches expected remote peer (or if remote wasn't set yet).
		if fromUDP := toUDPAddr(from); fromUDP != nil {
			curRemote := r.remotePeer.Load()
			if curRemote == nil {
				r.remotePeer.Store(cloneUDPAddr(fromUDP))
			} else if curRemote.IP.Equal(fromUDP.IP) && curRemote.Port != fromUDP.Port {
				r.remotePeer.Store(cloneUDPAddr(fromUDP))
			}
		}
		local := r.localPeer.Load()
		if local == nil {
			continue
		}
		written, werr := r.localConn.WriteToUDP(buf[:n], local)
		if werr != nil {
			if r.closed.Load() || errors.Is(werr, net.ErrClosed) {
				return
			}
			r.rxErrors.Add(1)
			continue
		}
		r.rxPackets.Add(1)
		r.rxBytes.Add(uint64(written))
	}
}

func cloneUDPAddr(a *net.UDPAddr) *net.UDPAddr {
	if a == nil {
		return nil
	}
	ipCopy := make(net.IP, len(a.IP))
	copy(ipCopy, a.IP)
	return &net.UDPAddr{IP: ipCopy, Port: a.Port, Zone: a.Zone}
}

func toUDPAddr(addr net.Addr) *net.UDPAddr {
	if addr == nil {
		return nil
	}
	if u, ok := addr.(*net.UDPAddr); ok {
		return u
	}
	if parsed, err := net.ResolveUDPAddr("udp", addr.String()); err == nil {
		return parsed
	}
	return nil
}

func tuneOSUDPBuffers(conn *net.UDPConn, rcvTarget, sndTarget int) {
	if conn == nil {
		return
	}
	candidates := []int{4 << 20, 2 << 20, 1 << 20, 512 << 10}
	for _, sz := range candidates {
		if sz <= rcvTarget && conn.SetReadBuffer(sz) == nil {
			break
		}
	}
	for _, sz := range candidates {
		if sz <= sndTarget && conn.SetWriteBuffer(sz) == nil {
			break
		}
	}
}

// tuneGVisorUDPBuffers raises gVisor's UDP SO_RCVBUF / SO_SNDBUF from the tiny 32 KiB default
// to 4 MiB / 1 MiB so 4K/120fps WebRTC bursts never overflow gVisor's receive queue.
func tuneGVisorUDPBuffers(pc net.PacketConn, rcvBytes, sndBytes int64) bool {
	if pc == nil {
		return false
	}

	var gonetConn *gonet.UDPConn
	switch v := pc.(type) {
	case *gonet.UDPConn:
		gonetConn = v
	default:
		rv := reflect.ValueOf(pc)
		if rv.Kind() == reflect.Ptr && !rv.IsNil() {
			elem := rv.Elem()
			if elem.Kind() == reflect.Struct {
				if f := elem.FieldByName("PacketConn"); f.IsValid() && !f.IsNil() {
					if g, ok := f.Interface().(*gonet.UDPConn); ok {
						gonetConn = g
					}
				}
			}
		}
	}
	if gonetConn == nil {
		return false
	}

	rv := reflect.ValueOf(gonetConn).Elem()
	epField := rv.FieldByName("ep")
	if !epField.IsValid() || !epField.CanAddr() {
		return false
	}
	epVal := reflect.NewAt(epField.Type(), unsafe.Pointer(epField.UnsafeAddr())).Elem()
	ep, ok := epVal.Interface().(tcpip.Endpoint)
	if !ok || ep == nil {
		return false
	}

	if rcvBytes > 0 {
		ep.SocketOptions().SetReceiveBufferSize(rcvBytes, false)
	}
	if sndBytes > 0 {
		ep.SocketOptions().SetSendBufferSize(sndBytes, false)
	}
	return true
}
