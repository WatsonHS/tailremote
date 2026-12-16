package bridge

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net"
	"net/netip"
	"os"
	"reflect"
	"strconv"
	"sync"
	"sync/atomic"
	"time"
	"unsafe"

	"github.com/pion/transport/v5"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"tailscale.com/tsnet"
)

const (
	// gVisor defaults UDP SO_RCVBUF to 32 KiB (~8-12 packets), which overflows immediately
	// on high-DPI Retina WebRTC frame bursts (up to 256 KiB). Bump to 4 MiB (gVisor's max).
	gvisorUDPReceiveBufferBytes = 4 << 20
	gvisorUDPSendBufferBytes    = 1 << 20
	udpDrainQueueCapacity       = 2048
)

// TSNetTransport adapts a tailscale.com/tsnet.Server into a pion/transport/v5.Net
// so pion/ice binds UDP sockets and advertises ICE host candidates exclusively on
// the in-process Tailscale userspace network stack (zero OS VPN / TUN required).
type TSNetTransport struct {
	srv      *tsnet.Server
	rxDrops  *atomic.Uint64
}

func NewTSNetTransport(srv *tsnet.Server) *TSNetTransport {
	return &TSNetTransport{srv: srv}
}

func (t *TSNetTransport) SetDropCounter(counter *atomic.Uint64) {
	t.rxDrops = counter
}

func (t *TSNetTransport) tailscaleIPs() []netip.Addr {
	v4, v6 := t.srv.TailscaleIPs()
	var out []netip.Addr
	if v4.IsValid() {
		out = append(out, v4)
	}
	if v6.IsValid() {
		out = append(out, v6)
	}
	return out
}

func (t *TSNetTransport) resolveBindAddr(network string, addr string) (string, string, error) {
	host, port, err := net.SplitHostPort(addr)
	if err != nil {
		return "", "", err
	}
	if port == "" {
		port = "0"
	}

	var targetIP netip.Addr
	if host != "" {
		if parsed, err := netip.ParseAddr(host); err == nil && !parsed.IsUnspecified() {
			targetIP = parsed
		}
	}

	if !targetIP.IsValid() {
		v4, v6 := t.srv.TailscaleIPs()
		switch network {
		case "udp6", "tcp6":
			if !v6.IsValid() {
				return "", "", errors.New("tsnet: no Tailscale IPv6 address available")
			}
			targetIP = v6
		default:
			if v4.IsValid() {
				targetIP = v4
			} else if v6.IsValid() {
				targetIP = v6
			} else {
				return "", "", errors.New("tsnet: no Tailscale IP available")
			}
		}
	}

	resolvedNet := network
	if network == "udp" {
		if targetIP.Is4() {
			resolvedNet = "udp4"
		} else {
			resolvedNet = "udp6"
		}
	}
	return resolvedNet, net.JoinHostPort(targetIP.String(), port), nil
}

func (t *TSNetTransport) ListenPacket(network, address string) (net.PacketConn, error) {
	netName, bindAddr, err := t.resolveBindAddr(network, address)
	if err != nil {
		return nil, err
	}
	pc, err := t.srv.ListenPacket(netName, bindAddr)
	if err != nil {
		return nil, err
	}
	return newTSNetUDPConn(pc, t.rxDrops), nil
}

func (t *TSNetTransport) ListenUDP(network string, locAddr *net.UDPAddr) (transport.UDPConn, error) {
	var addrStr string
	if locAddr == nil {
		addrStr = ":0"
	} else {
		host := ""
		if locAddr.IP != nil && !locAddr.IP.IsUnspecified() {
			host = locAddr.IP.String()
		}
		addrStr = net.JoinHostPort(host, strconv.Itoa(locAddr.Port))
	}
	netName, bindAddr, err := t.resolveBindAddr(network, addrStr)
	if err != nil {
		return nil, err
	}
	pc, err := t.srv.ListenPacket(netName, bindAddr)
	if err != nil {
		return nil, err
	}
	return newTSNetUDPConn(pc, t.rxDrops), nil
}

func (t *TSNetTransport) ListenTCP(network string, laddr *net.TCPAddr) (transport.TCPListener, error) {
	return nil, transport.ErrNotSupported
}

func (t *TSNetTransport) Dial(network, address string) (net.Conn, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	return t.srv.Dial(ctx, network, address)
}

func (t *TSNetTransport) DialUDP(network string, laddr, raddr *net.UDPAddr) (transport.UDPConn, error) {
	if raddr == nil {
		return nil, errors.New("tsnet: DialUDP requires non-nil remote address")
	}
	uc, err := t.ListenUDP(network, laddr)
	if err != nil {
		return nil, err
	}
	conn := uc.(*tsnetUDPConn)
	conn.remote = raddr
	return conn, nil
}

func (t *TSNetTransport) DialTCP(network string, laddr, raddr *net.TCPAddr) (transport.TCPConn, error) {
	return nil, transport.ErrNotSupported
}

func (t *TSNetTransport) ResolveIPAddr(network, address string) (*net.IPAddr, error) {
	if ip := net.ParseIP(address); ip != nil {
		return &net.IPAddr{IP: ip}, nil
	}
	return net.ResolveIPAddr(network, address)
}

func (t *TSNetTransport) ResolveUDPAddr(network, address string) (*net.UDPAddr, error) {
	host, portStr, err := net.SplitHostPort(address)
	if err != nil {
		return nil, err
	}
	port, err := strconv.Atoi(portStr)
	if err != nil {
		return nil, err
	}
	if host == "" {
		return &net.UDPAddr{Port: port}, nil
	}
	if ip := net.ParseIP(host); ip != nil {
		return &net.UDPAddr{IP: ip, Port: port}, nil
	}
	return net.ResolveUDPAddr(network, address)
}

func (t *TSNetTransport) ResolveTCPAddr(network, address string) (*net.TCPAddr, error) {
	return net.ResolveTCPAddr(network, address)
}

func (t *TSNetTransport) Interfaces() ([]*transport.Interface, error) {
	ips := t.tailscaleIPs()
	if len(ips) == 0 {
		return nil, transport.ErrNoAddressAssigned
	}
	ifc := transport.NewInterface(net.Interface{
		Index: 1,
		MTU:   1280,
		Name:  "tsnet0",
		Flags: net.FlagUp | net.FlagRunning | net.FlagPointToPoint,
	})
	for _, addr := range ips {
		if addr.Is4() {
			ifc.AddAddress(&net.IPNet{
				IP:   net.IP(addr.AsSlice()),
				Mask: net.CIDRMask(32, 32),
			})
		}
	}
	if addrs, _ := ifc.Addrs(); len(addrs) == 0 {
		for _, addr := range ips {
			ifc.AddAddress(&net.IPNet{
				IP:   net.IP(addr.AsSlice()),
				Mask: net.CIDRMask(128, 128),
			})
		}
	}
	return []*transport.Interface{ifc}, nil
}

func (t *TSNetTransport) InterfaceByIndex(index int) (*transport.Interface, error) {
	ifcs, err := t.Interfaces()
	if err != nil {
		return nil, err
	}
	for _, ifc := range ifcs {
		if ifc.Index == index {
			return ifc, nil
		}
	}
	return nil, transport.ErrInterfaceNotFound
}

func (t *TSNetTransport) InterfaceByName(name string) (*transport.Interface, error) {
	ifcs, err := t.Interfaces()
	if err != nil {
		return nil, err
	}
	for _, ifc := range ifcs {
		if ifc.Name == name {
			return ifc, nil
		}
	}
	return nil, transport.ErrInterfaceNotFound
}

func (t *TSNetTransport) CreateDialer(dialer *net.Dialer) transport.Dialer {
	return &tsnetDialer{t: t, d: dialer}
}

func (t *TSNetTransport) CreateListenConfig(lc *net.ListenConfig) transport.ListenConfig {
	return &tsnetListenConfig{t: t}
}

type tsnetDialer struct {
	t *TSNetTransport
	d *net.Dialer
}

func (d *tsnetDialer) Dial(network, address string) (net.Conn, error) {
	timeout := 15 * time.Second
	if d.d != nil && d.d.Timeout > 0 {
		timeout = d.d.Timeout
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	return d.t.srv.Dial(ctx, network, address)
}

type tsnetListenConfig struct {
	t *TSNetTransport
}

func (c *tsnetListenConfig) Listen(ctx context.Context, network, address string) (net.Listener, error) {
	return nil, transport.ErrNotSupported
}

func (c *tsnetListenConfig) ListenPacket(ctx context.Context, network, address string) (net.PacketConn, error) {
	return c.t.ListenPacket(network, address)
}

// tuneGVisorUDPBuffers raises gVisor's UDP SO_RCVBUF / SO_SNDBUF from the tiny 32 KiB default
// to 4 MiB / 1 MiB so 120fps Retina WebRTC bursts never overflow gVisor's receive queue.
func tuneGVisorUDPBuffers(pc net.PacketConn, rcvBytes, sndBytes int64) bool {
	if pc == nil {
		return false
	}

	// Unwrap *tsnet.udpPacketConn -> *gonet.UDPConn if wrapped.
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

type udpDatagram struct {
	data []byte
	addr *net.UDPAddr
	err  error
}

// tsnetUDPConn wraps tsnet's net.PacketConn into pion/transport/v5.UDPConn with:
// 1. Enlarged 4 MiB gVisor UDP socket receive buffer.
// 2. A dedicated non-blocking drain goroutine feeding a 2048-packet ring channel
//    so gVisor's receive list is always emptied immediately even under heavy SRTP/UI load.
type tsnetUDPConn struct {
	pc      net.PacketConn
	remote  *net.UDPAddr
	rxDrops *atomic.Uint64

	rxCh         chan udpDatagram
	closeCh      chan struct{}
	mu           sync.Mutex
	closed       bool
	readDeadline time.Time
	deadlineWake chan struct{}
}

func newTSNetUDPConn(pc net.PacketConn, rxDrops *atomic.Uint64) *tsnetUDPConn {
	tuned := tuneGVisorUDPBuffers(pc, gvisorUDPReceiveBufferBytes, gvisorUDPSendBufferBytes)
	log.Printf("tsnet_udp: tuned gVisor UDP buffers ok=%v rcv=%d snd=%d", tuned, gvisorUDPReceiveBufferBytes, gvisorUDPSendBufferBytes)
	c := &tsnetUDPConn{
		pc:           pc,
		rxDrops:      rxDrops,
		rxCh:         make(chan udpDatagram, udpDrainQueueCapacity),
		closeCh:      make(chan struct{}),
		deadlineWake: make(chan struct{}),
	}
	go c.drainLoop()
	return c
}

func (c *tsnetUDPConn) drainLoop() {
	tmp := make([]byte, 4096)
	for {
		n, addr, err := c.pc.ReadFrom(tmp)
		if err != nil {
			select {
			case c.rxCh <- udpDatagram{err: err}:
			case <-c.closeCh:
			}
			return
		}
		if n <= 0 {
			continue
		}
		buf := make([]byte, n)
		copy(buf, tmp[:n])
		dg := udpDatagram{
			data: buf,
			addr: toUDPAddr(addr),
		}
		select {
		case c.rxCh <- dg:
		case <-c.closeCh:
			return
		default:
			// Queue completely full (2048 packets buffered); drop oldest to preserve low latency.
			if c.rxDrops != nil {
				c.rxDrops.Add(1)
			}
			select {
			case <-c.rxCh:
			default:
			}
			select {
			case c.rxCh <- dg:
			case <-c.closeCh:
				return
			default:
			}
		}
	}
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

func (c *tsnetUDPConn) Close() error {
	c.mu.Lock()
	if c.closed {
		c.mu.Unlock()
		return nil
	}
	c.closed = true
	close(c.closeCh)
	c.mu.Unlock()
	return c.pc.Close()
}

func (c *tsnetUDPConn) LocalAddr() net.Addr {
	if u := toUDPAddr(c.pc.LocalAddr()); u != nil {
		return u
	}
	return c.pc.LocalAddr()
}

func (c *tsnetUDPConn) RemoteAddr() net.Addr {
	return c.remote
}

func (c *tsnetUDPConn) SetDeadline(t time.Time) error {
	_ = c.SetReadDeadline(t)
	return c.SetWriteDeadline(t)
}

func (c *tsnetUDPConn) SetReadDeadline(t time.Time) error {
	c.mu.Lock()
	c.readDeadline = t
	oldWake := c.deadlineWake
	c.deadlineWake = make(chan struct{})
	close(oldWake)
	c.mu.Unlock()
	return nil
}

func (c *tsnetUDPConn) SetWriteDeadline(t time.Time) error {
	return c.pc.SetWriteDeadline(t)
}

func (c *tsnetUDPConn) SetReadBuffer(bytes int) error {
	if bytes > gvisorUDPReceiveBufferBytes {
		_ = tuneGVisorUDPBuffers(c.pc, int64(bytes), 0)
	}
	return nil
}

func (c *tsnetUDPConn) SetWriteBuffer(bytes int) error {
	if bytes > gvisorUDPSendBufferBytes {
		_ = tuneGVisorUDPBuffers(c.pc, 0, int64(bytes))
	}
	return nil
}

func (c *tsnetUDPConn) nextDatagram() (udpDatagram, error) {
	for {
		c.mu.Lock()
		dl := c.readDeadline
		wake := c.deadlineWake
		closed := c.closed
		c.mu.Unlock()

		if closed {
			return udpDatagram{}, net.ErrClosed
		}

		// Fast path: non-blocking check
		select {
		case dg := <-c.rxCh:
			if dg.err != nil {
				return udpDatagram{}, dg.err
			}
			return dg, nil
		default:
		}

		if dl.IsZero() {
			select {
			case dg := <-c.rxCh:
				if dg.err != nil {
					return udpDatagram{}, dg.err
				}
				return dg, nil
			case <-wake:
				continue
			case <-c.closeCh:
				return udpDatagram{}, net.ErrClosed
			}
		}

		wait := time.Until(dl)
		if wait <= 0 {
			return udpDatagram{}, os.ErrDeadlineExceeded
		}
		timer := time.NewTimer(wait)
		select {
		case dg := <-c.rxCh:
			timer.Stop()
			if dg.err != nil {
				return udpDatagram{}, dg.err
			}
			return dg, nil
		case <-timer.C:
			return udpDatagram{}, os.ErrDeadlineExceeded
		case <-wake:
			timer.Stop()
			continue
		case <-c.closeCh:
			timer.Stop()
			return udpDatagram{}, net.ErrClosed
		}
	}
}

func (c *tsnetUDPConn) Read(b []byte) (int, error) {
	dg, err := c.nextDatagram()
	if err != nil {
		return 0, err
	}
	return copy(b, dg.data), nil
}

func (c *tsnetUDPConn) ReadFrom(p []byte) (int, net.Addr, error) {
	dg, err := c.nextDatagram()
	if err != nil {
		return 0, nil, err
	}
	n := copy(p, dg.data)
	return n, dg.addr, nil
}

func (c *tsnetUDPConn) ReadFromUDP(b []byte) (int, *net.UDPAddr, error) {
	dg, err := c.nextDatagram()
	if err != nil {
		return 0, nil, err
	}
	if dg.addr == nil {
		return 0, nil, fmt.Errorf("tsnet: non-UDP remote addr")
	}
	n := copy(b, dg.data)
	return n, dg.addr, nil
}

func (c *tsnetUDPConn) ReadMsgUDP(b, oob []byte) (int, int, int, *net.UDPAddr, error) {
	n, addr, err := c.ReadFromUDP(b)
	return n, 0, 0, addr, err
}

func (c *tsnetUDPConn) Write(b []byte) (int, error) {
	if c.remote == nil {
		return 0, errors.New("tsnet: Write called on unconnected UDPConn")
	}
	return c.pc.WriteTo(b, c.remote)
}

func (c *tsnetUDPConn) WriteTo(p []byte, addr net.Addr) (int, error) {
	return c.pc.WriteTo(p, addr)
}

func (c *tsnetUDPConn) WriteToUDP(b []byte, addr *net.UDPAddr) (int, error) {
	return c.pc.WriteTo(b, addr)
}

func (c *tsnetUDPConn) WriteMsgUDP(b, oob []byte, addr *net.UDPAddr) (int, int, error) {
	target := addr
	if target == nil {
		target = c.remote
	}
	if target == nil {
		return 0, 0, errors.New("tsnet: WriteMsgUDP missing target addr")
	}
	n, err := c.pc.WriteTo(b, target)
	return n, 0, err
}

var (
	_ transport.Net     = (*TSNetTransport)(nil)
	_ transport.UDPConn = (*tsnetUDPConn)(nil)
)
