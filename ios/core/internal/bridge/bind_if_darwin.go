//go:build darwin

package bridge

import (
	"context"
	"fmt"
	"net"
	"syscall"
)

// IP_BOUND_IF on macOS and iOS (Darwin <netinet/in.h>).
const darwinIPBoundIF = 25

// listenUDP4OnInterface binds an IPv4 UDP socket and pins it to ifName via IP_BOUND_IF
// when non-empty, bypassing third-party proxy VPN TUNs (utun*) on iOS/macOS.
func listenUDP4OnInterface(laddr string, ifName string) (*net.UDPConn, error) {
	if laddr == "" {
		laddr = "0.0.0.0:0"
	}
	var ifIdx int
	if ifName != "" {
		iface, err := net.InterfaceByName(ifName)
		if err != nil {
			return nil, fmt.Errorf("direct_relay: interface %q: %w", ifName, err)
		}
		ifIdx = iface.Index
	}
	lc := net.ListenConfig{
		Control: func(network, address string, c syscall.RawConn) error {
			if ifIdx <= 0 {
				return nil
			}
			var sockErr error
			if err := c.Control(func(fd uintptr) {
				sockErr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, darwinIPBoundIF, ifIdx)
			}); err != nil {
				return err
			}
			return sockErr
		},
	}
	pc, err := lc.ListenPacket(context.Background(), "udp4", laddr)
	if err != nil {
		return nil, err
	}
	uc, ok := pc.(*net.UDPConn)
	if !ok {
		_ = pc.Close()
		return nil, fmt.Errorf("direct_relay: unexpected packet conn type %T", pc)
	}
	return uc, nil
}
