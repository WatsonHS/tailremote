package bridge

import (
	"net/netip"
	"strings"
	"testing"
)

const sampleLibWebRTCOffer = "" +
	"v=0\r\n" +
	"o=- 4611731400430051336 2 IN IP4 127.0.0.1\r\n" +
	"s=-\r\n" +
	"t=0 0\r\n" +
	"a=group:BUNDLE 0 1 2\r\n" +
	"m=video 54321 UDP/TLS/RTP/SAVPF 98 99 96 97 100 101\r\n" +
	"c=IN IP4 192.168.1.50\r\n" +
	"a=mid:0\r\n" +
	"a=recvonly\r\n" +
	"a=ice-ufrag:clientUfrag\r\n" +
	"a=ice-pwd:clientPasswordLongEnough1234\r\n" +
	"a=fingerprint:sha-256 AA:BB:CC:DD\r\n" +
	"a=setup:actpass\r\n" +
	"a=rtpmap:98 H265/90000\r\n" +
	"a=rtpmap:99 rtx/90000\r\n" +
	"a=rtpmap:100 red/90000\r\n" +
	"a=rtpmap:101 ulpfec/90000\r\n" +
	"a=candidate:101 1 udp 2122260223 192.168.1.50 54321 typ host\r\n" +
	"a=candidate:102 1 udp 2122194687 127.0.0.1 55555 typ host\r\n" +
	"a=candidate:103 1 tcp 1518280447 192.168.1.50 9 typ host tcptype active\r\n" +
	"a=end-of-candidates\r\n" +
	"m=audio 9 UDP/TLS/RTP/SAVPF 111\r\n" +
	"c=IN IP4 0.0.0.0\r\n" +
	"a=mid:1\r\n" +
	"a=recvonly\r\n" +
	"a=rtpmap:111 opus/48000/2\r\n" +
	"m=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n" +
	"c=IN IP4 0.0.0.0\r\n" +
	"a=mid:2\r\n" +
	"a=sctp-port:5000\r\n"

const sampleTailRTCAnswer = "" +
	"v=0\r\n" +
	"o=- 4219847261 2 IN IP4 127.0.0.1\r\n" +
	"s=-\r\n" +
	"t=0 0\r\n" +
	"a=group:BUNDLE 0 1 2\r\n" +
	"m=video 41234 UDP/TLS/RTP/SAVPF 98 99\r\n" +
	"c=IN IP4 100.88.12.34\r\n" +
	"a=mid:0\r\n" +
	"a=sendonly\r\n" +
	"a=ice-ufrag:hostUfrag\r\n" +
	"a=ice-pwd:hostPasswordLongEnough5678\r\n" +
	"a=fingerprint:sha-256 11:22:33:44\r\n" +
	"a=setup:passive\r\n" +
	"a=rtpmap:98 H265/90000\r\n" +
	"a=rtpmap:99 rtx/90000\r\n" +
	"a=candidate:1 1 udp 2122260223 100.88.12.34 41234 typ host\r\n" +
	"a=candidate:2 1 udp 2122194687 fd7a:115c:a1e0::1234 41234 typ host\r\n" +
	"m=audio 41234 UDP/TLS/RTP/SAVPF 111\r\n" +
	"c=IN IP4 100.88.12.34\r\n" +
	"a=mid:1\r\n" +
	"a=sendonly\r\n" +
	"a=rtpmap:111 opus/48000/2\r\n" +
	"m=application 41234 UDP/DTLS/SCTP webrtc-datachannel\r\n" +
	"c=IN IP4 100.88.12.34\r\n" +
	"a=mid:2\r\n" +
	"a=sctp-port:5000\r\n"

func TestExtractLoopbackCandidate(t *testing.T) {
	addr, err := ExtractLoopbackCandidate(sampleLibWebRTCOffer)
	if err != nil {
		t.Fatalf("ExtractLoopbackCandidate failed: %v", err)
	}
	if addr.IP.String() != "127.0.0.1" || addr.Port != 55555 {
		t.Fatalf("got %s want 127.0.0.1:55555", addr.String())
	}
}

func TestRewriteOfferSDP(t *testing.T) {
	rewritten, err := RewriteOfferSDP(sampleLibWebRTCOffer, netip.MustParseAddr("100.77.88.99"), 61001)
	if err != nil {
		t.Fatalf("RewriteOfferSDP failed: %v", err)
	}
	if strings.Contains(rewritten, "192.168.1.50") {
		t.Fatalf("rewritten offer still leaks LAN candidate:\n%s", rewritten)
	}
	if strings.Contains(rewritten, "a=candidate:102") {
		t.Fatalf("rewritten offer still contains loopback candidate:\n%s", rewritten)
	}
	if !strings.Contains(rewritten, "a=candidate:1 1 udp 2122260223 100.77.88.99 61001 typ host") {
		t.Fatalf("missing tsnet host candidate:\n%s", rewritten)
	}
	if !strings.Contains(rewritten, "a=rtpmap:101 ulpfec/90000") || !strings.Contains(rewritten, "a=fingerprint:sha-256 AA:BB:CC:DD") {
		t.Fatalf("rewritten offer dropped codec/fingerprint lines:\n%s", rewritten)
	}
}

func TestExtractRemoteCandidatesAndRewriteAnswerSDP(t *testing.T) {
	cands := ExtractRemoteCandidates(sampleTailRTCAnswer)
	if len(cands) != 2 {
		t.Fatalf("expected 2 candidates, got %d", len(cands))
	}
	bestV4 := SelectRemoteCandidate(cands, true)
	if bestV4 == nil || bestV4.IP.String() != "100.88.12.34" || bestV4.Port != 41234 {
		t.Fatalf("unexpected best IPv4 candidate: %v", bestV4)
	}
	bestV6 := SelectRemoteCandidate(cands, false)
	if bestV6 == nil || bestV6.IP.String() != "fd7a:115c:a1e0::1234" || bestV6.Port != 41234 {
		t.Fatalf("unexpected best IPv6 candidate: %v", bestV6)
	}

	if got := DetectAnswerVideoCodec(sampleTailRTCAnswer); got != "H265" {
		t.Fatalf("expected H265 codec, got %q", got)
	}

	rewritten, err := RewriteAnswerSDP(sampleTailRTCAnswer, "127.0.0.1", 59002)
	if err != nil {
		t.Fatalf("RewriteAnswerSDP failed: %v", err)
	}
	if strings.Contains(rewritten, "100.88.12.34") || strings.Contains(rewritten, "fd7a:115c:a1e0::1234") {
		t.Fatalf("rewritten answer still exposes unreachable Tailnet candidates:\n%s", rewritten)
	}
	if !strings.Contains(rewritten, "a=candidate:1 1 udp 2122260223 127.0.0.1 59002 typ host") {
		t.Fatalf("missing loopback relay candidate:\n%s", rewritten)
	}
	if !strings.Contains(rewritten, "m=video 59002 UDP/TLS/RTP/SAVPF 98 99") {
		t.Fatalf("m=video port not rewritten to relay port:\n%s", rewritten)
	}
	if !strings.Contains(rewritten, "a=fingerprint:sha-256 11:22:33:44") {
		t.Fatalf("lost DTLS fingerprint:\n%s", rewritten)
	}
}
