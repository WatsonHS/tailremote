package bridge

import (
	"bytes"
	"encoding/binary"
	"testing"
	"time"

	"github.com/pion/rtp"
)

func unpackLengthPrefixed(t *testing.T, buf []byte) [][]byte {
	t.Helper()
	var nals [][]byte
	off := 0
	for off < len(buf) {
		if off+4 > len(buf) {
			t.Fatalf("truncated length header at offset %d (len=%d)", off, len(buf))
		}
		n := int(binary.BigEndian.Uint32(buf[off : off+4]))
		off += 4
		if off+n > len(buf) {
			t.Fatalf("truncated NAL payload: want %d bytes at %d, len=%d", n, off, len(buf))
		}
		nals = append(nals, buf[off:off+n])
		off += n
	}
	return nals
}

func TestVideoDepacketizer_H264_STAPA_And_FUA(t *testing.T) {
	d := NewVideoDepacketizer(VideoCodecH264)
	t0 := time.Now()

	sps := []byte{0x67, 0x64, 0x00, 0x34, 0xAA}
	pps := []byte{0x68, 0xEE, 0x3C, 0x80}

	var stap []byte
	stap = append(stap, 0x60|24)
	var lb [2]byte
	binary.BigEndian.PutUint16(lb[:], uint16(len(sps)))
	stap = append(stap, lb[:]...)
	stap = append(stap, sps...)
	binary.BigEndian.PutUint16(lb[:], uint16(len(pps)))
	stap = append(stap, lb[:]...)
	stap = append(stap, pps...)

	frames, lost := d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 1, Timestamp: 90000, Marker: false},
		Payload: stap,
	}, t0)
	if len(frames) != 0 || lost {
		t.Fatalf("unexpected result after STAP-A: frames=%d lost=%v", len(frames), lost)
	}

	idrBody := []byte{0x11, 0x22, 0x33, 0x44, 0x55, 0x66}
	fu1 := []byte{0x60 | 28, 0x80 | 5, 0x11, 0x22, 0x33}
	fu2 := []byte{0x60 | 28, 0x40 | 5, 0x44, 0x55, 0x66}

	frames, lost = d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 2, Timestamp: 90000, Marker: false},
		Payload: fu1,
	}, t0)
	if len(frames) != 0 || lost {
		t.Fatalf("unexpected result after FU-A start: frames=%d lost=%v", len(frames), lost)
	}

	frames, lost = d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 3, Timestamp: 90000, Marker: true},
		Payload: fu2,
	}, t0)
	if lost || len(frames) != 1 {
		t.Fatalf("expected 1 completed IDR frame, got frames=%d lost=%v", len(frames), lost)
	}
	f := frames[0]
	if !f.IsKeyframe {
		t.Fatalf("expected IsKeyframe=true for H.264 IDR")
	}

	nals := unpackLengthPrefixed(t, f.Data)
	if len(nals) != 3 {
		t.Fatalf("want 3 NALs (SPS, PPS, IDR), got %d", len(nals))
	}
	if !bytes.Equal(nals[0], sps) || !bytes.Equal(nals[1], pps) {
		t.Fatalf("SPS/PPS mismatch")
	}
	wantIDR := append([]byte{0x65}, idrBody...)
	if !bytes.Equal(nals[2], wantIDR) {
		t.Fatalf("IDR mismatch: %x vs %x", nals[2], wantIDR)
	}
}

func TestVideoDepacketizer_HEVC_OutOfOrder_And_RTX_Recovery(t *testing.T) {
	d := NewVideoDepacketizer(VideoCodecH265)
	t0 := time.Now()

	vps := []byte{byte(32 << 1), 0x01, 0x0C, 0x01}
	sps := []byte{byte(33 << 1), 0x01, 0x01, 0x60}
	pps := []byte{byte(34 << 1), 0x01, 0xC1, 0x72}

	var ap []byte
	ap = append(ap, byte(48<<1), 0x01)
	for _, ps := range [][]byte{vps, sps, pps} {
		var lb [2]byte
		binary.BigEndian.PutUint16(lb[:], uint16(len(ps)))
		ap = append(ap, lb[:]...)
		ap = append(ap, ps...)
	}

	fuHdr0 := byte(49 << 1)
	fuHdr1 := byte(0x01)
	pkt1 := []byte{fuHdr0, fuHdr1, 0x80 | 19, 0xDE, 0xAD}
	pkt2 := []byte{fuHdr0, fuHdr1, 0x40 | 19, 0xBE, 0xEF}

	// Deliver seq 10 (AP)
	frames, lost := d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 10, Timestamp: 180000, Marker: false},
		Payload: ap,
	}, t0)
	if len(frames) != 0 || lost {
		t.Fatalf("unexpected after seq 10")
	}

	// Deliver seq 12 OUT OF ORDER before seq 11 (simulating Wi-Fi reorder or waiting for RTX!)
	frames, lost = d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 12, Timestamp: 180000, Marker: true},
		Payload: pkt2,
	}, t0.Add(5*time.Millisecond))
	if len(frames) != 0 || lost {
		t.Fatalf("expected buffering seq 12 without declaring loss, got frames=%d lost=%v", len(frames), lost)
	}

	// Now seq 11 arrives 10ms later (e.g. via RTX retransmission or reordered UDP) -> should assemble cleanly!
	frames, lost = d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 11, Timestamp: 180000, Marker: false},
		Payload: pkt1,
	}, t0.Add(15*time.Millisecond))
	if lost || len(frames) != 1 {
		t.Fatalf("expected cleanly recovered HEVC IDR frame, got frames=%d lost=%v", len(frames), lost)
	}
	f := frames[0]
	if !f.IsKeyframe || f.Codec != VideoCodecH265 {
		t.Fatalf("expected HEVC keyframe")
	}
	nals := unpackLengthPrefixed(t, f.Data)
	if len(nals) != 4 {
		t.Fatalf("want 4 NALs (VPS, SPS, PPS, IDR), got %d", len(nals))
	}
	wantIDR := []byte{byte(19 << 1), 0x01, 0xDE, 0xAD, 0xBE, 0xEF}
	if !bytes.Equal(nals[3], wantIDR) {
		t.Fatalf("HEVC IDR mismatch: %x vs %x", nals[3], wantIDR)
	}
}

func TestVideoDepacketizer_UnrecoverableLossGatesSubsequentPFramesUntilKeyframe(t *testing.T) {
	d := NewVideoDepacketizer(VideoCodecH265)
	t0 := time.Now()
	fuHdr0 := byte(49 << 1)
	fuHdr1 := byte(0x01)

	// 1. Deliver initial keyframe (seq 1)
	idr := []byte{byte(19 << 1), 0x01, 0xAA, 0xBB}
	frames, lost := d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 1, Timestamp: 90000, Marker: true},
		Payload: idr,
	}, t0)
	if lost || len(frames) != 1 || !frames[0].IsKeyframe {
		t.Fatalf("expected initial keyframe")
	}

	// 2. Deliver start of P-frame #1 (seq 2), drop seq 3, deliver end of P-frame #1 (seq 4) after reorder timeout
	_, _ = d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 2, Timestamp: 93000, Marker: false},
		Payload: []byte{fuHdr0, fuHdr1, 0x80 | 1, 0x11},
	}, t0.Add(10*time.Millisecond))

	frames, lost = d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 4, Timestamp: 93000, Marker: true},
		Payload: []byte{fuHdr0, fuHdr1, 0x40 | 1, 0x22},
	}, t0.Add(20*time.Millisecond))
	if len(frames) != 0 || lost {
		t.Fatalf("expected seq 4 to wait in reorder window first")
	}

	// 3. Deliver P-frame #2 (seq 5) past the reorder window (140ms default) -> triggers unrecoverable loss AND gates P-frame #2!
	pFrame2 := []byte{byte(1 << 1), 0x01, 0x33, 0x44}
	frames, lost = d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 5, Timestamp: 96000, Marker: true},
		Payload: pFrame2,
	}, t0.Add(170*time.Millisecond))
	if !lost {
		t.Fatalf("expected lost=true after reorder window expired")
	}
	if len(frames) != 0 {
		t.Fatalf("dependent P-frame after loss must be gated out to prevent artifacts, got %d frames", len(frames))
	}

	// 4. Next clean keyframe (seq 6) must pass through and resume decoding cleanly!
	frames, lost = d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 6, Timestamp: 99000, Marker: true},
		Payload: idr,
	}, t0.Add(180*time.Millisecond))
	if lost || len(frames) != 1 || !frames[0].IsKeyframe {
		t.Fatalf("expected recovery IDR keyframe to pass gate, got frames=%d lost=%v", len(frames), lost)
	}
}

func TestVideoDepacketizer_ZeroPayloadPaddingDoesNotCauseLoss(t *testing.T) {
	d := NewVideoDepacketizer(VideoCodecH265)
	t0 := time.Now()
	idr := []byte{byte(19 << 1), 0x01, 0xAA, 0xBB}
	pFrame := []byte{byte(1 << 1), 0x01, 0x11, 0x22}

	// seq 10: keyframe
	frames, lost := d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 10, Timestamp: 90000, Marker: true},
		Payload: idr,
	}, t0)
	if lost || len(frames) != 1 {
		t.Fatalf("expected initial keyframe, got frames=%d lost=%v", len(frames), lost)
	}

	// seq 11: zero-payload RTP BWE/padding packet (common in WebRTC streams)
	frames, lost = d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 11, Timestamp: 90000, Padding: true},
		Payload: nil,
	}, t0.Add(5*time.Millisecond))
	if lost || len(frames) != 0 {
		t.Fatalf("padding packet should not trigger loss or emit frame, got frames=%d lost=%v", len(frames), lost)
	}

	// seq 12: P-frame immediately following padding MUST emit cleanly without 60ms stall or loss!
	frames, lost = d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 12, Timestamp: 91500, Marker: true},
		Payload: pFrame,
	}, t0.Add(10*time.Millisecond))
	if lost || len(frames) != 1 {
		t.Fatalf("expected P-frame right after padding packet with zero loss, got frames=%d lost=%v", len(frames), lost)
	}
}

func TestVideoDepacketizer_FlushExpiredDrainsTailGap(t *testing.T) {
	d := NewVideoDepacketizer(VideoCodecH265)
	d.SetReorderWait(35 * time.Millisecond)
	t0 := time.Now()
	idr := []byte{byte(19 << 1), 0x01, 0xAA, 0xBB}

	// seq 1: keyframe
	_, _ = d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 1, Timestamp: 90000, Marker: true},
		Payload: idr,
	}, t0)

	// seq 2 lost; seq 3 arrives (tail of animation burst, no further packets arrive)
	_, _ = d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 3, Timestamp: 91500, Marker: true},
		Payload: []byte{byte(1 << 1), 0x01, 0xCC},
	}, t0.Add(5*time.Millisecond))
	if !d.HasPendingGap() {
		t.Fatalf("expected pending gap before deadline")
	}

	// Too early: should still wait for RTX
	frames, lost := d.FlushExpired(t0.Add(25 * time.Millisecond))
	if lost || len(frames) != 0 || !d.HasPendingGap() {
		t.Fatalf("expected FlushExpired before deadline to keep waiting")
	}

	// Past deadline: FlushExpired drains and signals loss so PLI fires immediately
	_, lost = d.FlushExpired(t0.Add(45 * time.Millisecond))
	if !lost || d.HasPendingGap() {
		t.Fatalf("expected FlushExpired past deadline to signal loss and clear pending gap")
	}
}

func TestVideoDepacketizer_MissingSeqs_RTXClearsGap_AndTailRecovery(t *testing.T) {
	d := NewVideoDepacketizer(VideoCodecH265)
	t0 := time.Now()
	fuHdr0 := byte(49 << 1)
	fuHdr1 := byte(0x01)

	// Initial keyframe seq 100
	_, _ = d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 100, Timestamp: 90000, Marker: true},
		Payload: []byte{byte(19 << 1), 0x01, 0xAA},
	}, t0)

	// Start of next frame: seq 101 arrives, seq 102 drops, seq 103 arrives 2ms later
	_, _ = d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 101, Timestamp: 91500, Marker: false},
		Payload: []byte{fuHdr0, fuHdr1, 0x80 | 1, 0x11},
	}, t0.Add(10*time.Millisecond))
	_, _ = d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 103, Timestamp: 91500, Marker: false},
		Payload: []byte{fuHdr0, fuHdr1, 0x00 | 1, 0x33},
	}, t0.Add(12*time.Millisecond))

	// Within 4ms of a 1-packet gap, reorder immunity suppresses premature NACK.
	if m := d.MissingSeqs(t0.Add(14*time.Millisecond), 16); len(m) != 0 {
		t.Fatalf("expected 1-pkt jitter immunity <4ms, got %v", m)
	}
	// After 5ms, MissingSeqs reports exact seq 102.
	m := d.MissingSeqs(t0.Add(17*time.Millisecond), 16)
	if len(m) != 1 || m[0] != 102 {
		t.Fatalf("expected missing [102], got %v", m)
	}

	// RTX delivers seq 102 -> gap clears immediately (no ghost NACKs!).
	_, lost := d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 102, Timestamp: 91500, Marker: false},
		Payload: []byte{fuHdr0, fuHdr1, 0x00 | 1, 0x22},
	}, t0.Add(25*time.Millisecond))
	if lost {
		t.Fatalf("unexpected loss when RTX delivered 102")
	}
	if m := d.MissingSeqs(t0.Add(26*time.Millisecond), 16); len(m) != 0 {
		t.Fatalf("expected missing cleared immediately after RTX, got %v", m)
	}

	// Now tail packet seq 104 (Marker=1) is lost and desktop goes idle -> after 15ms silent
	// mid-frame, MissingSeqs reports tail seq 104 for RTX recovery!
	m = d.MissingSeqs(t0.Add(42*time.Millisecond), 16)
	if len(m) != 1 || m[0] != 104 {
		t.Fatalf("expected tail recovery NACK for [104], got %v", m)
	}
	if !d.NeedsRTXPoll(t0.Add(42 * time.Millisecond)) {
		t.Fatalf("expected NeedsRTXPoll=true for stalled incomplete AU")
	}

	// RTX delivers tail packet 104 -> frame completes cleanly with zero loss!
	frames, lost := d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 104, Timestamp: 91500, Marker: true},
		Payload: []byte{fuHdr0, fuHdr1, 0x40 | 1, 0x44},
	}, t0.Add(60*time.Millisecond))
	if lost || len(frames) != 1 {
		t.Fatalf("expected clean frame completion on tail RTX, got frames=%d lost=%v", len(frames), lost)
	}
	if d.NeedsRTXPoll(t0.Add(90 * time.Millisecond)) {
		t.Fatalf("expected NeedsRTXPoll=false once frame completed")
	}
}

func TestVideoDepacketizer_4KLargeKeyframeBurstDoesNotOverflowReorderBuffer(t *testing.T) {
	d := NewVideoDepacketizer(VideoCodecH265)
	t0 := time.Now()
	fuHdr0 := byte(49 << 1)
	fuHdr1 := byte(0x01)

	// Simulate a 220-packet 4K HEVC IDR keyframe where packet #1 (seq 2) is delayed 40ms for RTX.
	const totalPkts = 220
	// seq 1: FU start
	_, lost := d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 1, Timestamp: 90000, Marker: false},
		Payload: []byte{fuHdr0, fuHdr1, 0x80 | 19, 0x01},
	}, t0)
	if lost {
		t.Fatalf("unexpected loss on seq 1")
	}
	// seq 3..220 arrive before seq 2 (218 buffered packets > old 128 limit!)
	for s := uint16(3); s <= totalPkts; s++ {
		hdr2 := byte(0x00 | 19)
		marker := false
		if s == totalPkts {
			hdr2 = byte(0x40 | 19)
			marker = true
		}
		frames, lost := d.PushAt(&rtp.Packet{
			Header:  rtp.Header{SequenceNumber: s, Timestamp: 90000, Marker: marker},
			Payload: []byte{fuHdr0, fuHdr1, hdr2, byte(s)},
		}, t0.Add(15*time.Millisecond))
		if lost || len(frames) != 0 {
			t.Fatalf("4K burst overflowed prematurely at seq %d: frames=%d lost=%v", s, len(frames), lost)
		}
	}
	// RTX delivers seq 2 at 40ms -> full 220-packet 4K IDR assembles cleanly with ZERO loss!
	frames, lost := d.PushAt(&rtp.Packet{
		Header:  rtp.Header{SequenceNumber: 2, Timestamp: 90000, Marker: false},
		Payload: []byte{fuHdr0, fuHdr1, 0x00 | 19, 0x02},
	}, t0.Add(40*time.Millisecond))
	if lost || len(frames) != 1 || !frames[0].IsKeyframe {
		t.Fatalf("expected clean 220-pkt 4K keyframe recovery, got frames=%d lost=%v", len(frames), lost)
	}
}
