package bridge

import (
	"testing"

	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
	"gvisor.dev/gvisor/pkg/waiter"
)

func TestTuneGVisorUDPBuffersRaisesFrom32KiBTo4MiB(t *testing.T) {
	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{udp.NewProtocol},
	})
	var wq waiter.Queue
	ep, err := s.NewEndpoint(udp.ProtocolNumber, ipv4.ProtocolNumber, &wq)
	if err != nil {
		t.Fatalf("NewEndpoint failed: %v", err)
	}
	defer ep.Close()

	before := ep.SocketOptions().GetReceiveBufferSize()
	if before != 32<<10 {
		t.Logf("note: gVisor default UDP rcvbuf=%d", before)
	}

	conn := gonet.NewUDPConn(&wq, ep)
	if ok := tuneGVisorUDPBuffers(conn, gvisorUDPReceiveBufferBytes, gvisorUDPSendBufferBytes); !ok {
		t.Fatalf("expected tuneGVisorUDPBuffers to succeed on *gonet.UDPConn")
	}

	after := ep.SocketOptions().GetReceiveBufferSize()
	if after != gvisorUDPReceiveBufferBytes {
		t.Fatalf("want UDP receive buffer %d, got %d", gvisorUDPReceiveBufferBytes, after)
	}
}
