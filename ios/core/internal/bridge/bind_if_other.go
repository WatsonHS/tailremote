//go:build !darwin

package bridge

import "net"

func listenUDP4OnInterface(laddr string, _ string) (*net.UDPConn, error) {
	if laddr == "" {
		laddr = "0.0.0.0:0"
	}
	addr, err := net.ResolveUDPAddr("udp4", laddr)
	if err != nil {
		return nil, err
	}
	return net.ListenUDP("udp4", addr)
}
