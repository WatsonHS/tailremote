package bridge

import (
	"bytes"
	"fmt"
	"net"
	"net/netip"
	"testing"
	"time"
)

func TestUDPRelayBidirectionalAndDynamicLocalLearn(t *testing.T) {
	// Simulated libwebrtc loopback socket
	webrtcSock, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatalf("listen webrtc mock: %v", err)
	}
	defer webrtcSock.Close()

	// Simulated remote host (TailRTC) socket
	hostSock, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatalf("listen host mock: %v", err)
	}
	defer hostSock.Close()

	// Relay local + simulated tsnet sockets
	relayLocal, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatalf("listen relay local: %v", err)
	}
	relayTS, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		relayLocal.Close()
		t.Fatalf("listen relay tsnet: %v", err)
	}

	hostAddr := hostSock.LocalAddr().(*net.UDPAddr)
	relay, err := NewUDPRelayFromConns(relayLocal, relayTS, netip.MustParseAddr("100.64.0.10"), nil, hostAddr)
	if err != nil {
		t.Fatalf("NewUDPRelayFromConns: %v", err)
	}
	defer relay.Close()

	relayLocalAddr := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: relay.LocalPort()}

	// 1. libwebrtc -> Host (relay should dynamically learn webrtcSock's port)
	stunReq := []byte("STUN-BINDING-REQ-001")
	if _, err := webrtcSock.WriteToUDP(stunReq, relayLocalAddr); err != nil {
		t.Fatalf("webrtc write: %v", err)
	}

	_ = hostSock.SetReadDeadline(time.Now().Add(2 * time.Second))
	buf := make([]byte, 2048)
	n, fromHostSide, err := hostSock.ReadFromUDP(buf)
	if err != nil {
		t.Fatalf("host read: %v", err)
	}
	if !bytes.Equal(buf[:n], stunReq) {
		t.Fatalf("host payload mismatch: got %q want %q", buf[:n], stunReq)
	}
	if fromHostSide.Port != relay.TSNetPort() {
		t.Fatalf("unexpected source port at host: got %d want %d", fromHostSide.Port, relay.TSNetPort())
	}

	// 2. Host -> libwebrtc (reverse path using learned local peer)
	srtpPkt := []byte("SRTP-VIDEO-FRAME-PAYLOAD-XYZ")
	if _, err := hostSock.WriteToUDP(srtpPkt, fromHostSide); err != nil {
		t.Fatalf("host write: %v", err)
	}
	_ = webrtcSock.SetReadDeadline(time.Now().Add(2 * time.Second))
	n, fromLocalSide, err := webrtcSock.ReadFromUDP(buf)
	if err != nil {
		t.Fatalf("webrtc read: %v", err)
	}
	if !bytes.Equal(buf[:n], srtpPkt) {
		t.Fatalf("webrtc payload mismatch: got %q want %q", buf[:n], srtpPkt)
	}
	if fromLocalSide.Port != relay.LocalPort() {
		t.Fatalf("unexpected source port at webrtc: got %d want %d", fromLocalSide.Port, relay.LocalPort())
	}

	// 3. Burst test: 200 packets Host -> libwebrtc
	const burstCount = 200
	for i := 0; i < burstCount; i++ {
		msg := []byte(fmt.Sprintf("pkt-%04d", i))
		if _, err := hostSock.WriteToUDP(msg, fromHostSide); err != nil {
			t.Fatalf("burst write %d: %v", i, err)
		}
	}
	received := 0
	_ = webrtcSock.SetReadDeadline(time.Now().Add(2 * time.Second))
	for received < burstCount {
		if _, _, err := webrtcSock.ReadFromUDP(buf); err != nil {
			break
		}
		received++
	}
	if received != burstCount {
		t.Fatalf("burst delivery incomplete: got %d/%d", received, burstCount)
	}

	counters := relay.Counters()
	if counters.TXPackets != 1 || counters.RXPackets != burstCount+1 {
		t.Fatalf("unexpected counters: %+v", counters)
	}
}
