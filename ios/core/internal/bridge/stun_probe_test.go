package bridge

import (
	"context"
	"encoding/binary"
	"net"
	"net/netip"
	"strings"
	"testing"
	"time"
)

func makeTestXorMappedResp(tid [12]byte, ip [4]byte, port uint16) []byte {
	pkt := make([]byte, 32)
	binary.BigEndian.PutUint16(pkt[0:2], stunTypeBindingSuccess)
	binary.BigEndian.PutUint16(pkt[2:4], 12)
	binary.BigEndian.PutUint32(pkt[4:8], stunMagicCookie)
	copy(pkt[8:20], tid[:])
	binary.BigEndian.PutUint16(pkt[20:22], stunAttrXorMappedAddr)
	binary.BigEndian.PutUint16(pkt[22:24], 8)
	pkt[24] = 0
	pkt[25] = 1
	binary.BigEndian.PutUint16(pkt[26:28], port^uint16(stunMagicCookie>>16))
	rawIP := binary.BigEndian.Uint32(ip[:]) ^ stunMagicCookie
	binary.BigEndian.PutUint32(pkt[28:32], rawIP)
	return pkt
}

func TestSTUNParseAnalyzeAndPlan(t *testing.T) {
	tid := [12]byte{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12}
	resp := makeTestXorMappedResp(tid, [4]byte{101, 82, 114, 155}, 16681)
	ap, ok := ParseSTUNBindingResponse(resp, tid)
	if !ok || ap.String() != "101.82.114.155:16681" {
		t.Fatalf("unexpected STUN parse: ok=%v ap=%v", ok, ap)
	}
	var badTID [12]byte
	if _, ok := ParseSTUNBindingResponse(resp, badTID); ok {
		t.Fatalf("expected mismatch TID to fail")
	}
	if !IsSTUNBindingIndication(BuildSTUNBindingIndication(tid)) {
		t.Fatalf("expected binding indication to match")
	}
	if IsSTUNBindingIndication(BuildSTUNBindingRequest(tid)) {
		t.Fatalf("binding request must not match indication")
	}

	cone := AnalyzeSTUNMappings([]netip.AddrPort{
		netip.MustParseAddrPort("222.72.128.122:58000"),
		netip.MustParseAddrPort("222.72.128.122:58000"),
	})
	if cone == nil || cone.IsSymmetric || cone.BasePort != 58000 || cone.Stride != 0 {
		t.Fatalf("unexpected cone analysis: %+v", cone)
	}

	sym := AnalyzeSTUNMappings([]netip.AddrPort{
		netip.MustParseAddrPort("101.90.175.4:16397"),
		netip.MustParseAddrPort("101.90.175.4:16391"),
		netip.MustParseAddrPort("101.90.175.4:16403"),
	})
	if sym == nil || !sym.IsSymmetric || sym.BasePort != 16403 || sym.Stride != 6 {
		t.Fatalf("unexpected sym analysis: %+v", sym)
	}

	ports := PlanPunchPorts(sym, 36)
	if len(ports) == 0 || len(ports) > 36 {
		t.Fatalf("unexpected punch port count: %d", len(ports))
	}
	if ports[0] != 16409 || ports[1] != 16415 {
		t.Fatalf("expected predicted stride steps first, got %v", ports[:4])
	}
}

func TestSTUNProbeConnLocalServer(t *testing.T) {
	srvConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer srvConn.Close()

	go func() {
		buf := make([]byte, 256)
		for {
			n, from, err := srvConn.ReadFromUDP(buf)
			if err != nil || n < 20 {
				return
			}
			var tid [12]byte
			copy(tid[:], buf[8:20])
			_, _ = srvConn.WriteToUDP(makeTestXorMappedResp(tid, [4]byte{222, 72, 128, 122}, 54321), from)
		}
	}()

	cliConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer cliConn.Close()

	srvAP := srvConn.LocalAddr().(*net.UDPAddr).AddrPort()
	hint := ProbeSTUNConn(cliConn, []netip.AddrPort{srvAP}, 300*time.Millisecond)
	if hint == nil || hint.PublicIP != "222.72.128.122" || hint.BasePort != 54321 || hint.IsSymmetric {
		t.Fatalf("unexpected probe result: %+v", hint)
	}
}

func TestMultiCandidateSDPRewriteAndClassify(t *testing.T) {
	sample := strings.Join([]string{
		"v=0",
		"o=- 1 2 IN IP4 127.0.0.1",
		"s=-",
		"t=0 0",
		"m=video 9 UDP/TLS/RTP/SAVPF 96",
		"c=IN IP4 0.0.0.0",
		"a=mid:0",
		"a=candidate:1 1 udp 100 100.70.38.113 50000 typ host",
		"a=candidate:2 1 udp 100 169.254.92.243 50001 typ host",
		"a=candidate:3 1 udp 100 172.22.0.250 50002 typ host",
		"a=candidate:4 1 udp 100 198.18.0.1 50003 typ host",
		"a=candidate:5 1 udp 100 222.72.128.122 50002 typ srflx raddr 172.22.0.250 rport 50002",
	}, "\r\n") + "\r\n"

	usb, lan, wan := ClassifyDirectRemoteCandidates(sample)
	if usb == nil || usb.String() != "169.254.92.243:50001" {
		t.Fatalf("unexpected usb: %v", usb)
	}
	if lan == nil || lan.String() != "172.22.0.250:50002" {
		t.Fatalf("unexpected lan: %v", lan)
	}
	if wan == nil || wan.String() != "222.72.128.122:50002" {
		t.Fatalf("unexpected wan: %v", wan)
	}

	rewritten, err := RewriteOfferSDPMulti(sample, []SDPCandidate{
		{IP: netip.MustParseAddr("100.64.0.2"), Port: 41000, Priority: prioOfferTailscale, Type: "host"},
		{IP: netip.MustParseAddr("101.82.114.155"), Port: 16681, Priority: prioOfferWAN, Type: "srflx", RelIP: netip.MustParseAddr("172.23.3.123"), RelPort: 41001},
	})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(rewritten, "a=candidate:1 1 udp 2122063615 100.64.0.2 41000 typ host") ||
		!strings.Contains(rewritten, "a=candidate:2 1 udp 1686052607 101.82.114.155 16681 typ srflx raddr 172.23.3.123 rport 41001") {
		t.Fatalf("unexpected rewritten offer:\n%s", rewritten)
	}
}

func TestDirectRelayLegForwardAndDropIndication(t *testing.T) {
	libwebrtcSock, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer libwebrtcSock.Close()

	remoteHostSock, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer remoteHostSock.Close()

	leg, err := newDirectRelayLeg(directLegUSB, "", "127.0.0.1:0", netip.MustParseAddr("127.0.0.1"))
	if err != nil {
		t.Fatal(err)
	}
	defer leg.Close()

	lp, err := leg.StartForwarding(remoteHostSock.LocalAddr().(*net.UDPAddr), libwebrtcSock.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}

	// Send uplink libwebrtc -> remote host
	if _, err := libwebrtcSock.WriteToUDP([]byte("hello-host"), &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: lp}); err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, 512)
	_ = remoteHostSock.SetReadDeadline(time.Now().Add(time.Second))
	n, osFrom, err := remoteHostSock.ReadFromUDP(buf)
	if err != nil || string(buf[:n]) != "hello-host" {
		t.Fatalf("uplink mismatch: err=%v got=%q", err, string(buf[:n]))
	}

	// Send 20-byte STUN Binding Indication from remote -> must be dropped and NOT count as media.
	_, _ = remoteHostSock.WriteToUDP(BuildSTUNBindingIndication(randomSTUNTID()), osFrom)
	// Send real >=100 byte media payload -> must be forwarded and mark HasRecentMedia.
	media := make([]byte, 160)
	copy(media, "srtp-frame")
	_, _ = remoteHostSock.WriteToUDP(media, osFrom)

	_ = libwebrtcSock.SetReadDeadline(time.Now().Add(time.Second))
	n, _, err = libwebrtcSock.ReadFromUDP(buf)
	if err != nil || n != 160 || string(buf[:10]) != "srtp-frame" {
		t.Fatalf("downlink mismatch: err=%v n=%d", err, n)
	}
	if !leg.HasRecentMedia(2 * time.Second) {
		t.Fatalf("expected HasRecentMedia to be true after 160-byte packet")
	}

	// Ensure StartPunch ignores loopback cleanly without hanging or leaking goroutines.
	ctx, cancel := context.WithCancel(context.Background())
	leg.StartPunch(ctx, &PunchHint{PublicIP: "127.0.0.1", BasePort: 9999, IsSymmetric: true, Stride: 2}, nil)
	cancel()
}
