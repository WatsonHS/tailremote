package bridge

import (
	"encoding/binary"
	"sync"
	"time"

	"github.com/pion/rtp"
)

const (
	VideoCodecH264 = 1
	VideoCodecH265 = 2

	reorderMaxPackets = 1024
	reorderWaitP2P    = 140 * time.Millisecond
	reorderWaitRelay  = 200 * time.Millisecond
)

// VideoFrame is a complete assembled access unit formatted as consecutive
// 4-byte big-endian length-prefixed NAL units ([uint32_be len][NAL bytes]...).
// This matches Apple VideoToolbox AVCC / HVCC framing directly with zero rescanning.
type VideoFrame struct {
	Codec      int
	Data       []byte
	PTSMicros  int64
	IsKeyframe bool
}

type bufferedRTP struct {
	pkt        *rtp.Packet
	receivedAt time.Time
	isPadding  bool
}

// LossEvent describes one real unrecoverable packet loss event (never double-counted per FU fragment).
type LossEvent struct {
	MissingCount int
	FromSeq      uint16
	ToSeq        uint16
	WaitedMs     int64
	PendingCount int
}

// VideoDepacketizer reassembles RTP packets from TailRTC (RFC 6184 H.264 or RFC 7798 HEVC)
// with:
//   - Thread-safe sequence reorder buffer (absorbs Wi-Fi/WireGuard jitter & RFC 4588 RTX retransmissions)
//   - Zero-payload RTP padding awareness (never mistakes BWE probe/padding packets for packet loss)
//   - Strict keyframe gating on unrecoverable loss (never feeds corrupted P-frames to VideoToolbox)
type VideoDepacketizer struct {
	mu    sync.Mutex
	codec int

	// Reorder queue indexed by RTP sequence number
	initialized bool
	nextSeq     uint16
	pending     map[uint16]bufferedRTP
	gapSince    time.Time
	reorderWait time.Duration

	// Strict keyframe gate: true at startup and after any unrecoverable frame loss
	awaitingKeyframe bool

	// Timestamp wrap tracking (90kHz clock -> monotonic microseconds)
	baseTSInit bool
	baseTS     uint32
	lastTS     uint32
	wrapOffset uint64

	// In-progress fragmented NAL unit (FU-A for H.264, FU for HEVC)
	inFU       bool
	fuCorrupt  bool
	fuBuf      []byte
	fuExpected uint16

	// Current access unit accumulator (4-byte BE length-prefixed NALs)
	auTS       uint32
	auActive   bool
	auCorrupt  bool
	auKey      bool
	auBuf      []byte
	lastAURxAt time.Time
	lastLoss   *LossEvent
}

func NewVideoDepacketizer(codec int) *VideoDepacketizer {
	return &VideoDepacketizer{
		codec:            codec,
		pending:          make(map[uint16]bufferedRTP, 64),
		reorderWait:      reorderWaitP2P,
		awaitingKeyframe: true,
		fuBuf:            make([]byte, 0, 64*1024),
		auBuf:            make([]byte, 0, 128*1024),
	}
}

// SetReorderWait dynamically tunes the reorder/RTX wait window (shorter on low-RTT P2P,
// slightly longer on jittery WAN/5G or relay links). Adds 0ms when packets arrive in order.
func (d *VideoDepacketizer) SetReorderWait(wait time.Duration) {
	if wait < 35*time.Millisecond {
		wait = 35 * time.Millisecond
	}
	if wait > 260*time.Millisecond {
		wait = 260 * time.Millisecond
	}
	d.mu.Lock()
	d.reorderWait = wait
	d.mu.Unlock()
}

// AwaitingKeyframe reports whether the depacketizer is currently gating P-frames until
// the next clean IDR keyframe arrives (at startup or after unrecoverable packet loss).
func (d *VideoDepacketizer) AwaitingKeyframe() bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.awaitingKeyframe
}

// HasPendingGap reports whether packets are currently waiting behind a missing sequence number.
func (d *VideoDepacketizer) HasPendingGap() bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	return len(d.pending) > 0
}

// NeedsRTXPoll reports whether the reader should poll Pion's RTX channel (either packets are
// queued behind a gap, or an incomplete access unit stalled mid-frame waiting for its tail packet).
func (d *VideoDepacketizer) NeedsRTXPoll(now time.Time) bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	if len(d.pending) > 0 {
		return true
	}
	if !d.initialized || !d.auActive || d.lastAURxAt.IsZero() {
		return false
	}
	elapsed := now.Sub(d.lastAURxAt)
	return elapsed >= 12*time.Millisecond && elapsed <= 300*time.Millisecond
}

// MissingSeqs returns sequence numbers currently missing between nextSeq and the highest
// buffered packet in the reorder queue (after merging both primary RTP and unwrapped RTX packets).
// A 1-packet gap younger than 4ms is skipped briefly so tiny UDP reordering doesn't trigger bogus NACKs.
// If an incomplete AU went silent mid-frame for 15ms..300ms (tail packet lost at idle animation end),
// it also reports nextSeq so RTX recovers the missing final packet.
func (d *VideoDepacketizer) MissingSeqs(now time.Time, maxCount int) []uint16 {
	d.mu.Lock()
	defer d.mu.Unlock()
	if !d.initialized {
		return nil
	}
	if len(d.pending) == 0 {
		if d.auActive && !d.lastAURxAt.IsZero() {
			elapsed := now.Sub(d.lastAURxAt)
			if elapsed >= 15*time.Millisecond && elapsed <= 300*time.Millisecond {
				return []uint16{d.nextSeq}
			}
		}
		return nil
	}
	var maxSeq uint16
	first := true
	for seq := range d.pending {
		if first || int16(seq-maxSeq) > 0 {
			maxSeq = seq
			first = false
		}
	}
	if first {
		return nil
	}
	span := int(uint16(maxSeq - d.nextSeq))
	if span <= 0 {
		return nil
	}
	if span > reorderMaxPackets {
		span = reorderMaxPackets
	}
	if maxCount <= 0 || maxCount > span {
		maxCount = span
	}

	missing := make([]uint16, 0, min(maxCount, 32))
	for i := 0; i < span && len(missing) < maxCount; i++ {
		seq := d.nextSeq + uint16(i)
		if _, exists := d.pending[seq]; exists {
			continue
		}
		if uint16(maxSeq-seq) == 1 {
			if nextPkt, ok := d.pending[maxSeq]; ok && !nextPkt.receivedAt.IsZero() && now.Sub(nextPkt.receivedAt) < 4*time.Millisecond {
				continue
			}
		}
		missing = append(missing, seq)
	}
	return missing
}

// TakeLastLoss returns and clears the most recent structured LossEvent, if any.
func (d *VideoDepacketizer) TakeLastLoss() *LossEvent {
	d.mu.Lock()
	defer d.mu.Unlock()
	ev := d.lastLoss
	d.lastLoss = nil
	return ev
}

// FlushExpired drains stalled packets if a gap has exceeded reorderWait even when no new
// RTP packets are arriving (critical at the tail end of short desktop UI animations).
func (d *VideoDepacketizer) FlushExpired(now time.Time) (frames []*VideoFrame, lost bool) {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.drainExpiredLocked(now)
}

func (d *VideoDepacketizer) Reset() {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.initialized = false
	clear(d.pending)
	d.gapSince = time.Time{}
	d.awaitingKeyframe = true
	d.inFU = false
	d.fuCorrupt = false
	d.fuBuf = d.fuBuf[:0]
	d.auActive = false
	d.auCorrupt = false
	d.auKey = false
	d.auBuf = d.auBuf[:0]
	d.lastAURxAt = time.Time{}
}

// Push feeds one RTP packet (primary or unwrapped RFC 4588 RTX).
// Returns zero or more completed clean VideoFrames and whether unrecoverable loss occurred
// (in which case caller should immediately request PLI / keyframe).
func (d *VideoDepacketizer) Push(pkt *rtp.Packet) (frames []*VideoFrame, lost bool) {
	frames, lost, _ = d.PushDetailed(pkt, time.Now())
	return frames, lost
}

// PushAt is the deterministic-clock version used by unit tests.
func (d *VideoDepacketizer) PushAt(pkt *rtp.Packet, now time.Time) (frames []*VideoFrame, lost bool) {
	frames, lost, _ = d.PushDetailed(pkt, now)
	return frames, lost
}

// PushDetailed feeds one RTP packet and also reports stale=true when the packet's sequence
// number is older than nextSeq (duplicate or RTX that arrived after reorderWait expired).
func (d *VideoDepacketizer) PushDetailed(pkt *rtp.Packet, now time.Time) (frames []*VideoFrame, lost bool, stale bool) {
	if pkt == nil {
		return nil, false, false
	}

	d.mu.Lock()
	defer d.mu.Unlock()

	seq := pkt.SequenceNumber
	if !d.initialized {
		if len(pkt.Payload) == 0 {
			return nil, false, false
		}
		d.initialized = true
		d.nextSeq = seq
	}

	diff := int16(seq - d.nextSeq)
	if diff < 0 {
		// Stale duplicate or packet already skipped past.
		return nil, false, true
	}

	if _, exists := d.pending[seq]; !exists {
		if len(pkt.Payload) == 0 {
			// Zero-payload RTP padding / BWE probe packet: MUST occupy its sequence slot
			// so nextSeq advances cleanly without triggering false packet loss!
			d.pending[seq] = bufferedRTP{receivedAt: now, isPadding: true}
		} else {
			// Copy packet payload so pooled pion buffers can never alias.
			pktCopy := *pkt
			payloadCopy := make([]byte, len(pkt.Payload))
			copy(payloadCopy, pkt.Payload)
			pktCopy.Payload = payloadCopy
			d.pending[seq] = bufferedRTP{pkt: &pktCopy, receivedAt: now}
		}
	}

	// Drain all contiguous packets starting at nextSeq.
	for {
		entry, ok := d.pending[d.nextSeq]
		if !ok {
			break
		}
		delete(d.pending, d.nextSeq)
		d.nextSeq++
		d.gapSince = time.Time{}

		if entry.isPadding {
			continue
		}
		if f, l := d.consumeOrdered(entry.pkt, now); l {
			lost = true
		} else if f != nil {
			frames = append(frames, f)
		}
	}

	// If packets are waiting behind a gap, check the earliest queued packet's actual arrival
	// timestamp (never resetting the clock on consecutive gaps from the same burst!).
	if len(d.pending) > 0 {
		f2, l2 := d.drainExpiredLocked(now)
		frames = append(frames, f2...)
		if l2 {
			lost = true
		}
	}

	return frames, lost, false
}

// drainExpiredLocked skips any gap whose earliest buffered successor packet has waited at
// least reorderWait (or whenever pending hits reorderMaxPackets), looping until the head
// gap is still within its wait budget. Using each packet's real receivedAt prevents
// stacked N*reorderWait delays when one burst drops several non-contiguous packets.
func (d *VideoDepacketizer) drainExpiredLocked(now time.Time) (frames []*VideoFrame, lost bool) {
	if len(d.pending) == 0 {
		d.gapSince = time.Time{}
		return nil, false
	}
	wait := d.reorderWait
	if wait <= 0 {
		wait = reorderWaitP2P
	}

	var aggEv *LossEvent
	for len(d.pending) > 0 {
		minSeq, earliestRx := d.findEarliestPendingLocked()
		gapStart := earliestRx
		if gapStart.IsZero() {
			gapStart = now
		}
		d.gapSince = gapStart
		overCap := len(d.pending) >= reorderMaxPackets
		waited := now.Sub(gapStart)
		if !overCap && waited < wait {
			break
		}

		fromSeq := d.nextSeq
		missingCount := int(uint16(minSeq - fromSeq))
		if missingCount < 1 {
			missingCount = 1
		}
		waitedMs := waited.Milliseconds()
		if waitedMs < 0 {
			waitedMs = 0
		}
		if aggEv == nil {
			aggEv = &LossEvent{
				MissingCount: missingCount,
				FromSeq:      fromSeq,
				ToSeq:        minSeq - 1,
				WaitedMs:     waitedMs,
				PendingCount: len(d.pending),
			}
		} else {
			aggEv.MissingCount += missingCount
			aggEv.ToSeq = minSeq - 1
			if len(d.pending) > aggEv.PendingCount {
				aggEv.PendingCount = len(d.pending)
			}
		}

		d.nextSeq = minSeq
		d.markLossLocked()
		lost = true

		for {
			entry, ok := d.pending[d.nextSeq]
			if !ok {
				break
			}
			delete(d.pending, d.nextSeq)
			d.nextSeq++
			if entry.isPadding {
				continue
			}
			if f, l := d.consumeOrdered(entry.pkt, now); l {
				lost = true
			} else if f != nil {
				frames = append(frames, f)
			}
		}
	}

	if len(d.pending) == 0 {
		d.gapSince = time.Time{}
	} else {
		_, earliestRx := d.findEarliestPendingLocked()
		d.gapSince = earliestRx
	}
	if aggEv != nil {
		d.lastLoss = aggEv
	}
	return frames, lost
}

func (d *VideoDepacketizer) findEarliestPendingLocked() (uint16, time.Time) {
	var best uint16
	var bestRx time.Time
	first := true
	for seq, entry := range d.pending {
		if first || int16(seq-best) < 0 {
			best = seq
			bestRx = entry.receivedAt
			first = false
		}
	}
	return best, bestRx
}

func (d *VideoDepacketizer) markLossLocked() {
	d.auCorrupt = true
	d.awaitingKeyframe = true
	d.inFU = false
	d.fuCorrupt = true
	d.fuBuf = d.fuBuf[:0]
}

func (d *VideoDepacketizer) consumeOrdered(pkt *rtp.Packet, now time.Time) (*VideoFrame, bool) {
	var completed *VideoFrame
	var lost bool

	if d.auActive && pkt.Timestamp != d.auTS {
		// Previous AU ended without seeing its marker bit.
		if !d.auCorrupt && len(d.auBuf) > 0 {
			completed = d.tryEmitAU()
		} else {
			// Only signal a new loss if this AU wasn't already marked corrupt by an earlier gap.
			if !d.auCorrupt {
				d.markLossLocked()
				lost = true
			}
			d.resetAU()
		}
		d.inFU = false
		d.fuCorrupt = false
		d.fuBuf = d.fuBuf[:0]
	}

	if !d.auActive {
		d.auActive = true
		d.auTS = pkt.Timestamp
		d.auCorrupt = false
		d.auKey = false
		d.auBuf = d.auBuf[:0]
	}
	d.lastAURxAt = now

	// If this AU is already corrupt (e.g. a gap occurred earlier inside this 4K frame),
	// silently discard its remaining fragments without counting each fragment as another loss!
	if d.auCorrupt {
		if pkt.Marker {
			d.resetAU()
			d.inFU = false
			d.fuCorrupt = false
			d.fuBuf = d.fuBuf[:0]
		}
		return completed, lost
	}

	seq := pkt.SequenceNumber
	switch d.codec {
	case VideoCodecH265:
		if !d.processHEVC(pkt.Payload, seq) {
			wasCorrupt := d.auCorrupt
			d.markLossLocked()
			if !wasCorrupt {
				lost = true
			}
		}
	default:
		if !d.processH264(pkt.Payload, seq) {
			wasCorrupt := d.auCorrupt
			d.markLossLocked()
			if !wasCorrupt {
				lost = true
			}
		}
	}

	if pkt.Marker {
		if !d.auCorrupt && len(d.auBuf) > 0 {
			completed = d.tryEmitAU()
		} else {
			if !d.auCorrupt {
				d.markLossLocked()
				lost = true
			}
			d.resetAU()
		}
	}

	return completed, lost
}

func (d *VideoDepacketizer) tryEmitAU() *VideoFrame {
	if d.awaitingKeyframe {
		if !d.auKey {
			// Gate out dependent P-frames after packet loss so VideoToolbox never smears artifacts.
			d.resetAU()
			return nil
		}
		d.awaitingKeyframe = false
	}
	return d.emitAU()
}

func (d *VideoDepacketizer) appendNAL(nal []byte) {
	if len(nal) == 0 {
		return
	}
	var hdr [4]byte
	binary.BigEndian.PutUint32(hdr[:], uint32(len(nal)))
	d.auBuf = append(d.auBuf, hdr[:]...)
	d.auBuf = append(d.auBuf, nal...)

	if d.codec == VideoCodecH265 {
		nalType := (nal[0] >> 1) & 0x3F
		// IDR_W_RADL (19), IDR_N_LP (20), CRA_NUT (21), BLA_* (16..18)
		if nalType >= 16 && nalType <= 21 {
			d.auKey = true
		}
	} else {
		nalType := nal[0] & 0x1F
		if nalType == 5 { // IDR slice
			d.auKey = true
		}
	}
}

func (d *VideoDepacketizer) ptsMicros(ts uint32) int64 {
	if !d.baseTSInit {
		d.baseTSInit = true
		d.baseTS = ts
		d.lastTS = ts
		return 0
	}
	if ts < d.lastTS && (d.lastTS-ts) > 0x80000000 {
		d.wrapOffset += 1 << 32
	}
	d.lastTS = ts
	delta90k := d.wrapOffset + uint64(ts-d.baseTS)
	return int64((delta90k * 100) / 9)
}

func (d *VideoDepacketizer) emitAU() *VideoFrame {
	data := make([]byte, len(d.auBuf))
	copy(data, d.auBuf)
	f := &VideoFrame{
		Codec:      d.codec,
		Data:       data,
		PTSMicros:  d.ptsMicros(d.auTS),
		IsKeyframe: d.auKey,
	}
	d.resetAU()
	return f
}

func (d *VideoDepacketizer) resetAU() {
	d.auActive = false
	d.auCorrupt = false
	d.auKey = false
	d.auBuf = d.auBuf[:0]
	d.lastAURxAt = time.Time{}
}

// RFC 6184 H.264 depacketizer (Single NAL, STAP-A=24, FU-A=28).
func (d *VideoDepacketizer) processH264(payload []byte, seq uint16) bool {
	if len(payload) < 1 {
		return true
	}
	nalType := payload[0] & 0x1F

	switch {
	case nalType >= 1 && nalType <= 23:
		d.inFU = false
		d.appendNAL(payload)
		return true

	case nalType == 24: // STAP-A
		d.inFU = false
		off := 1
		for off+2 <= len(payload) {
			nlen := int(binary.BigEndian.Uint16(payload[off : off+2]))
			off += 2
			if nlen == 0 || off+nlen > len(payload) {
				d.auCorrupt = true
				return false
			}
			d.appendNAL(payload[off : off+nlen])
			off += nlen
		}
		return true

	case nalType == 28: // FU-A
		if len(payload) < 2 {
			d.auCorrupt = true
			return false
		}
		fuIndicator := payload[0]
		fuHeader := payload[1]
		isStart := (fuHeader & 0x80) != 0
		isEnd := (fuHeader & 0x40) != 0
		origType := fuHeader & 0x1F

		if isStart {
			d.inFU = true
			d.fuCorrupt = false
			d.fuExpected = seq + 1
			d.fuBuf = d.fuBuf[:0]
			reconstructedHdr := (fuIndicator & 0xE0) | origType
			d.fuBuf = append(d.fuBuf, reconstructedHdr)
			d.fuBuf = append(d.fuBuf, payload[2:]...)
		} else {
			if !d.inFU || d.fuCorrupt || seq != d.fuExpected {
				d.inFU = false
				d.fuCorrupt = true
				d.auCorrupt = true
				d.fuBuf = d.fuBuf[:0]
				return false
			}
			d.fuExpected = seq + 1
			d.fuBuf = append(d.fuBuf, payload[2:]...)
		}

		if isEnd && d.inFU {
			d.appendNAL(d.fuBuf)
			d.inFU = false
			d.fuBuf = d.fuBuf[:0]
		}
		return true

	default:
		return true
	}
}

// RFC 7798 HEVC (H.265) depacketizer (Single NAL <48, AP=48, FU=49).
func (d *VideoDepacketizer) processHEVC(payload []byte, seq uint16) bool {
	if len(payload) < 2 {
		return true
	}
	nalType := (payload[0] >> 1) & 0x3F

	switch {
	case nalType < 48:
		d.inFU = false
		d.appendNAL(payload)
		return true

	case nalType == 48: // AP (Aggregation Packet)
		d.inFU = false
		off := 2
		for off+2 <= len(payload) {
			nlen := int(binary.BigEndian.Uint16(payload[off : off+2]))
			off += 2
			if nlen == 0 || off+nlen > len(payload) {
				d.auCorrupt = true
				return false
			}
			d.appendNAL(payload[off : off+nlen])
			off += nlen
		}
		return true

	case nalType == 49: // FU (Fragmentation Unit)
		if len(payload) < 3 {
			d.auCorrupt = true
			return false
		}
		hdr0 := payload[0]
		hdr1 := payload[1]
		fuHeader := payload[2]
		isStart := (fuHeader & 0x80) != 0
		isEnd := (fuHeader & 0x40) != 0
		fuType := fuHeader & 0x3F

		if isStart {
			d.inFU = true
			d.fuCorrupt = false
			d.fuExpected = seq + 1
			d.fuBuf = d.fuBuf[:0]
			reconstructed0 := (hdr0 & 0x81) | (fuType << 1)
			d.fuBuf = append(d.fuBuf, reconstructed0, hdr1)
			d.fuBuf = append(d.fuBuf, payload[3:]...)
		} else {
			if !d.inFU || d.fuCorrupt || seq != d.fuExpected {
				d.inFU = false
				d.fuCorrupt = true
				d.auCorrupt = true
				d.fuBuf = d.fuBuf[:0]
				return false
			}
			d.fuExpected = seq + 1
			d.fuBuf = append(d.fuBuf, payload[3:]...)
		}

		if isEnd && d.inFU {
			d.appendNAL(d.fuBuf)
			d.inFU = false
			d.fuBuf = d.fuBuf[:0]
		}
		return true

	default:
		return true
	}
}
