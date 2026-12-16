//go:build darwin

package bridge

import (
	"context"
	"net"
	"strings"
	"testing"

	"golang.org/x/sys/unix"
	"tailscale.com/net/netmon"
	"tailscale.com/net/netns"
	"tailscale.com/util/eventbus"
)

func TestNetNSOverlayBindsOnlyUDPAndLeavesTCPUnbound(t *testing.T) {
	// Find an active non-loopback, non-utun IPv4 interface (typically en0 on macOS).
	ifaces, err := net.Interfaces()
	if err != nil {
		t.Fatalf("net.Interfaces: %v", err)
	}
	var phys *net.Interface
	for i := range ifaces {
		ifc := &ifaces[i]
		if ifc.Flags&net.FlagUp == 0 || ifc.Flags&net.FlagLoopback != 0 {
			continue
		}
		if strings.HasPrefix(ifc.Name, "utun") || strings.HasPrefix(ifc.Name, "awdl") || strings.HasPrefix(ifc.Name, "llw") {
			continue
		}
		addrs, _ := ifc.Addrs()
		for _, a := range addrs {
			if ipn, ok := a.(*net.IPNet); ok && ipn.IP.To4() != nil {
				phys = ifc
				break
			}
		}
		if phys != nil {
			break
		}
	}
	if phys == nil {
		t.Skip("no active physical IPv4 interface available")
	}

	SetDefaultInterface(phys.Name)
	SetUDPDirectBypass(true)
	defer SetUDPDirectBypass(true)

	bus := eventbus.New()
	defer bus.Close()
	nm, err := netmon.New(bus, t.Logf)
	if err != nil {
		t.Fatalf("netmon.New: %v", err)
	}
	defer nm.Close()

	// 1) With UDP bypass ON: UDP Listener MUST bind IP_BOUND_IF to phys.Index.
	lc := netns.Listener(t.Logf, nm)
	pc, err := lc.ListenPacket(context.Background(), "udp4", ":0")
	if err != nil {
		t.Fatalf("ListenPacket udp4: %v", err)
	}
	defer pc.Close()

	rawUDP, err := pc.(*net.UDPConn).SyscallConn()
	if err != nil {
		t.Fatalf("udp SyscallConn: %v", err)
	}
	var udpBound int
	var sockErr error
	if err := rawUDP.Control(func(fd uintptr) {
		udpBound, sockErr = unix.GetsockoptInt(int(fd), unix.IPPROTO_IP, unix.IP_BOUND_IF)
	}); err != nil || sockErr != nil {
		t.Fatalf("getsockopt UDP IP_BOUND_IF: err=%v sockErr=%v", err, sockErr)
	}
	if udpBound != phys.Index {
		t.Fatalf("expected UDP IP_BOUND_IF=%d (%s), got %d", phys.Index, phys.Name, udpBound)
	}

	// 2) With UDP bypass OFF (for overseas hosts via proxy): UDP Listener MUST stay unbound (0).
	SetUDPDirectBypass(false)
	pc2, err := netns.Listener(t.Logf, nm).ListenPacket(context.Background(), "udp4", ":0")
	if err != nil {
		t.Fatalf("ListenPacket udp4 (bypass off): %v", err)
	}
	defer pc2.Close()
	rawUDP2, err := pc2.(*net.UDPConn).SyscallConn()
	if err != nil {
		t.Fatalf("udp2 SyscallConn: %v", err)
	}
	var udpBoundOff int
	if err := rawUDP2.Control(func(fd uintptr) {
		udpBoundOff, sockErr = unix.GetsockoptInt(int(fd), unix.IPPROTO_IP, unix.IP_BOUND_IF)
	}); err != nil || sockErr != nil {
		t.Fatalf("getsockopt UDP2 IP_BOUND_IF: err=%v sockErr=%v", err, sockErr)
	}
	if udpBoundOff != 0 {
		t.Fatalf("expected UDP IP_BOUND_IF=0 when bypass disabled, got %d", udpBoundOff)
	}

	// 3) Re-enable UDP bypass and verify TCP Dialer STILL leaves IP_BOUND_IF == 0 (unbound).
	SetUDPDirectBypass(true)
	var tcpBound = -1
	d := &net.Dialer{}
	wrapped := netns.FromDialer(t.Logf, nm, d)
	if nd, ok := wrapped.(*net.Dialer); ok && nd.ControlContext != nil {
		// Create a raw TCP socket fd and invoke ControlContext directly with a non-localhost addr
		// (like a proxy Fake-IP 198.18.0.2:443) to assert netns leaves TCP completely unbound.
		ln, err := net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			t.Fatalf("tcp listen: %v", err)
		}
		defer ln.Close()
		tc, err := net.Dial("tcp4", ln.Addr().String())
		if err != nil {
			t.Fatalf("tcp dial: %v", err)
		}
		defer tc.Close()
		rawTCP, err := tc.(*net.TCPConn).SyscallConn()
		if err != nil {
			t.Fatalf("tcp SyscallConn: %v", err)
		}
		if err := nd.ControlContext(context.Background(), "tcp4", "198.18.0.2:443", rawTCP); err != nil {
			t.Fatalf("ControlContext tcp4: %v", err)
		}
		if err := rawTCP.Control(func(fd uintptr) {
			tcpBound, sockErr = unix.GetsockoptInt(int(fd), unix.IPPROTO_IP, unix.IP_BOUND_IF)
		}); err != nil || sockErr != nil {
			t.Fatalf("getsockopt TCP IP_BOUND_IF: err=%v sockErr=%v", err, sockErr)
		}
		if tcpBound != 0 {
			t.Fatalf("expected TCP IP_BOUND_IF=0 (unbound for Fake-IP proxy compatibility), got %d", tcpBound)
		}
	}
	t.Logf("verified overlay: phys=%s(%d), UDP IP_BOUND_IF=%d, TCP IP_BOUND_IF=%d", phys.Name, phys.Index, udpBound, tcpBound)
}
