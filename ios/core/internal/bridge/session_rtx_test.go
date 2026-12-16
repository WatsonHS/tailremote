package bridge

import (
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pion/interceptor"
	"github.com/pion/interceptor/pkg/twcc"
	"github.com/pion/rtp"
	"github.com/pion/transport/v5/packetio"
	"github.com/pion/webrtc/v4"
)

// TestTailRTCOfferIncludesRTXAndTWCC verifies that our Session's exact MediaEngine +
// Interceptor + SetCodecPreferences configuration produces an SDP offer that TailRTC's
// sdp.c parser negotiates RTX (apt=98/96), NACK, PLI, and TWCC on.
func TestTailRTCOfferIncludesRTXAndTWCC(t *testing.T) {
	me := &webrtc.MediaEngine{}
	rtcpFeedback := []webrtc.RTCPFeedback{
		{Type: "nack"},
		{Type: "nack", Parameter: "pli"},
		{Type: "ccm", Parameter: "fir"},
		{Type: "transport-cc"},
	}
	h265Codec := webrtc.RTPCodecParameters{
		RTPCodecCapability: webrtc.RTPCodecCapability{
			MimeType:     webrtc.MimeTypeH265,
			ClockRate:    90000,
			SDPFmtpLine:  "profile-id=1;tier-flag=0;level-id=153;tx-mode=SRST",
			RTCPFeedback: rtcpFeedback,
		},
		PayloadType: 98,
	}
	h265RTX := webrtc.RTPCodecParameters{
		RTPCodecCapability: webrtc.RTPCodecCapability{
			MimeType:    webrtc.MimeTypeRTX,
			ClockRate:   90000,
			SDPFmtpLine: "apt=98",
		},
		PayloadType: 99,
	}
	h264Codec := webrtc.RTPCodecParameters{
		RTPCodecCapability: webrtc.RTPCodecCapability{
			MimeType:     webrtc.MimeTypeH264,
			ClockRate:    90000,
			SDPFmtpLine:  "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=640034",
			RTCPFeedback: rtcpFeedback,
		},
		PayloadType: 96,
	}
	h264RTX := webrtc.RTPCodecParameters{
		RTPCodecCapability: webrtc.RTPCodecCapability{
			MimeType:    webrtc.MimeTypeRTX,
			ClockRate:   90000,
			SDPFmtpLine: "apt=96",
		},
		PayloadType: 97,
	}
	for _, c := range []webrtc.RTPCodecParameters{h265Codec, h265RTX, h264Codec, h264RTX} {
		if err := me.RegisterCodec(c, webrtc.RTPCodecTypeVideo); err != nil {
			t.Fatalf("RegisterCodec: %v", err)
		}
	}

	ir := &interceptor.Registry{}
	if err := webrtc.ConfigureRTCPReports(ir); err != nil {
		t.Fatal(err)
	}
	if err := webrtc.ConfigureSimulcastExtensionHeaders(me); err != nil {
		t.Fatal(err)
	}
	if err := webrtc.ConfigureStatsInterceptor(ir); err != nil {
		t.Fatal(err)
	}
	if err := webrtc.ConfigureTWCCSenderWithOptions(me, ir, twcc.SendInterval(25*time.Millisecond)); err != nil {
		t.Fatal(err)
	}

	api := webrtc.NewAPI(webrtc.WithMediaEngine(me), webrtc.WithInterceptorRegistry(ir))
	pc, err := api.NewPeerConnection(webrtc.Configuration{})
	if err != nil {
		t.Fatal(err)
	}
	defer pc.Close()

	tr, err := pc.AddTransceiverFromKind(webrtc.RTPCodecTypeVideo, webrtc.RTPTransceiverInit{
		Direction: webrtc.RTPTransceiverDirectionRecvonly,
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := tr.SetCodecPreferences([]webrtc.RTPCodecParameters{h265Codec, h265RTX, h264Codec, h264RTX}); err != nil {
		t.Fatalf("SetCodecPreferences: %v", err)
	}

	offer, err := pc.CreateOffer(nil)
	if err != nil {
		t.Fatal(err)
	}

	t.Logf("OFFER SDP:\n%s", offer.SDP)

	for _, want := range []string{
		"a=rtpmap:98 H265/90000",
		"a=rtpmap:99 rtx/90000",
		"a=fmtp:99 apt=98",
		"a=rtcp-fb:98 nack\r\n",
		"a=rtcp-fb:98 nack pli\r\n",
		"a=rtcp-fb:98 transport-cc\r\n",
		"http://www.ietf.org/id/draft-holmer-rmcat-transport-wide-cc-extensions-01",
	} {
		if !strings.Contains(offer.SDP, want) {
			t.Errorf("offer SDP missing required line %q", want)
		}
	}
}

// TestVideoDepacketizer_SingleLostPacketDoesNotInflateLossCount verifies that one dropped
// packet in a 50-packet 4K FU frame reports exactly 1 loss event (not +49 fake fragment errors).
func TestVideoDepacketizer_SingleLostPacketDoesNotInflateLossCount(t *testing.T) {
	d := NewVideoDepacketizer(VideoCodecH265)
	d.SetReorderWait(40 * time.Millisecond)
	t0 := time.Now()
	fuHdr0 := byte(49 << 1)
	fuHdr1 := byte(0x01)

	// Keyframe seq 1
	_, _ = d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 1, Timestamp: 90000, Marker: true},
		Payload: []byte{byte(19 << 1), 0x01, 0xAA},
	}, t0)

	// Start of 50-packet P-frame: seq 2 arrives, seq 3 drops, seq 4..51 arrive!
	_, _ = d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 2, Timestamp: 91500, Marker: false},
		Payload: []byte{fuHdr0, fuHdr1, 0x80 | 1, 0x01},
	}, t0.Add(10*time.Millisecond))

	lossSignals := 0
	totalMissing := 0
	for s := uint16(4); s <= 51; s++ {
		hdr2 := byte(0x00 | 1)
		marker := false
		if s == 51 {
			hdr2 = byte(0x40 | 1)
			marker = true
		}
		// Cross the 40ms reorder deadline around seq 20
		ts := t0.Add(15 * time.Millisecond)
		if s >= 20 {
			ts = t0.Add(70 * time.Millisecond)
		}
		_, lost := d.PushAt(&rtp.Packet{
			Header:  rtp.Header{SequenceNumber: s, Timestamp: 91500, Marker: marker},
			Payload: []byte{fuHdr0, fuHdr1, hdr2, byte(s)},
		}, ts)
		if lost {
			lossSignals++
			if ev := d.TakeLastLoss(); ev != nil {
				totalMissing += ev.MissingCount
			}
		}
	}

	if lossSignals != 1 {
		t.Fatalf("expected exactly 1 loss signal for 1 dropped packet across 50-pkt FU, got %d", lossSignals)
	}
	if totalMissing != 1 {
		t.Fatalf("expected MissingCount=1, got %d", totalMissing)
	}
}

// TestVideoDepacketizer_BurstGapsDoNotStackTimeouts reproduces the exact multi-gap burst
// observed on 5G (5547, 5549..5556, 5558..5561, 5563..5567 dropped in one 5ms radio blip)
// and proves all gaps from the same burst expire together after ONE reorderWait instead of
// stacking 4*reorderWait and overflowing pending into a 0ms-eviction avalanche.
func TestVideoDepacketizer_BurstGapsDoNotStackTimeouts(t *testing.T) {
	d := NewVideoDepacketizer(VideoCodecH265)
	d.SetReorderWait(120 * time.Millisecond)
	t0 := time.Now()
	pSlice := []byte{byte(1 << 1), 0x01, 0xAB}

	// Establish seq 5546
	_, _ = d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 5546, Timestamp: 90000, Marker: true},
		Payload: []byte{byte(19 << 1), 0x01, 0xAA},
	}, t0)

	// Surviving packets from the same 5ms burst around dropped ranges:
	// dropped: 5547 (1), 5549..5556 (8), 5558..5561 (4), 5563..5567 (5) => total 18 missing.
	arrived := []struct {
		seq uint16
		dt  time.Duration
	}{
		{5548, 1 * time.Millisecond},
		{5557, 2 * time.Millisecond},
		{5562, 3 * time.Millisecond},
		{5568, 4 * time.Millisecond},
		{5569, 5 * time.Millisecond},
	}
	for _, a := range arrived {
		_, lost := d.PushAt(&rtp.Packet{
			Header:  rtp.Header{SequenceNumber: a.seq, Timestamp: 91500, Marker: a.seq == 5569},
			Payload: pSlice,
		}, t0.Add(a.dt))
		if lost {
			t.Fatalf("unexpected premature loss at seq %d", a.seq)
		}
	}

	// At t0 + 115ms: still waiting for RTX (no loss yet).
	if _, lost := d.FlushExpired(t0.Add(115 * time.Millisecond)); lost {
		t.Fatalf("expected no expiry before 120ms wait")
	}

	// At t0 + 126ms (just ONE reorderWait past all burst arrivals): ALL 4 gaps drain in one pass!
	_, lost := d.FlushExpired(t0.Add(126 * time.Millisecond))
	if !lost {
		t.Fatalf("expected FlushExpired at +126ms to drain expired burst gaps")
	}
	if d.HasPendingGap() {
		t.Fatalf("expected pending gap fully cleared after single reorderWait, not stacked")
	}
	ev := d.TakeLastLoss()
	if ev == nil || ev.MissingCount != 18 || ev.FromSeq != 5547 || ev.ToSeq != 5567 {
		t.Fatalf("unexpected aggregated LossEvent: %+v (want 5547..5567, 18 pkts)", ev)
	}
}

func TestCountedPacketBuffer_TracksErrFullDrops(t *testing.T) {
	var drops atomic.Uint64
	raw := packetio.NewBuffer()
	raw.SetLimitSize(128)
	buf := &countedPacketBuffer{Buffer: raw, drops: &drops}
	defer buf.Close()

	pkt := make([]byte, 80)
	if _, err := buf.WriteWithAttributes(pkt, nil); err != nil {
		t.Fatalf("first write failed: %v", err)
	}
	// Second 80-byte packet exceeds 128-byte limit -> ErrFull counted once.
	if _, err := buf.WriteWithAttributes(pkt, nil); err == nil {
		t.Fatalf("expected ErrFull on overflow")
	}
	if got := drops.Load(); got != 1 {
		t.Fatalf("expected drops=1, got %d", got)
	}
}

func TestVideoDepacketizer_LateRTXMarkedStaleAndAwaitingKeyframeTracksRecovery(t *testing.T) {
	d := NewVideoDepacketizer(VideoCodecH265)
	d.SetReorderWait(50 * time.Millisecond)
	t0 := time.Now()
	idr := []byte{byte(19 << 1), 0x01, 0xAA}
	pSlice := []byte{byte(1 << 1), 0x01, 0xBB}

	if !d.AwaitingKeyframe() {
		t.Fatalf("expected awaitingKeyframe=true at startup")
	}
	frames, lost, stale := d.PushDetailed(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 10, Timestamp: 90000, Marker: true},
		Payload: idr,
	}, t0)
	if lost || stale || len(frames) != 1 || d.AwaitingKeyframe() {
		t.Fatalf("expected clean keyframe to clear awaitingKeyframe")
	}

	// Drop seq 11; seq 12 arrives at t0+5ms and expires at t0+60ms -> awaitingKeyframe becomes true!
	_, _, _ = d.PushDetailed(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 12, Timestamp: 91500, Marker: true},
		Payload: pSlice,
	}, t0.Add(5*time.Millisecond))
	_, lost = d.FlushExpired(t0.Add(60 * time.Millisecond))
	if !lost || !d.AwaitingKeyframe() {
		t.Fatalf("expected awaitingKeyframe=true after unrecoverable loss")
	}

	// Late RTX for seq 11 arrives at t0+70ms -> must be reported stale=true (not counted as recovered).
	_, lost, stale = d.PushDetailed(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 11, Timestamp: 91500, Marker: false},
		Payload: pSlice,
	}, t0.Add(70*time.Millisecond))
	if lost || !stale {
		t.Fatalf("expected late RTX seq 11 to be flagged stale=true, got lost=%v stale=%v", lost, stale)
	}

	// Recovery IDR seq 13 clears awaitingKeyframe.
	frames, lost, stale = d.PushDetailed(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 13, Timestamp: 93000, Marker: true},
		Payload: idr,
	}, t0.Add(80*time.Millisecond))
	if lost || stale || len(frames) != 1 || d.AwaitingKeyframe() {
		t.Fatalf("expected IDR seq 13 to clear awaitingKeyframe and emit frame")
	}
}

func TestPeakRTTCalculationForReorderAndNACK(t *testing.T) {
	if got := computeReorderWait(15, false); got != 140*time.Millisecond {
		t.Fatalf("low-RTT P2P floor want 140ms, got %v", got)
	}
	if got := computeReorderWait(85, false); got != 237*time.Millisecond {
		t.Fatalf("jittery 85ms peak P2P want 237ms, got %v", got)
	}
	if got := computeNACKRetryInterval(14); got != 45*time.Millisecond {
		t.Fatalf("NACK retry floor want 45ms (no 25ms duplicate storm), got %v", got)
	}
	if got := computeNACKRetryInterval(60); got != 84*time.Millisecond {
		t.Fatalf("NACK retry at 60ms peak want 84ms, got %v", got)
	}
}
