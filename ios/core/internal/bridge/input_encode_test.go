package bridge

import (
	"encoding/binary"
	"math"
	"testing"
)

func TestEncodeMouseMove(t *testing.T) {
	frame := EncodeMouseMove(0.5, 1.0, 0x09, 42)
	if len(frame) != 10 {
		t.Fatalf("want 10 bytes, got %d", len(frame))
	}
	if frame[0] != 0x01 || frame[1] != 0x09 {
		t.Fatalf("unexpected header: %x %x", frame[0], frame[1])
	}
	x := binary.LittleEndian.Uint16(frame[2:4])
	y := binary.LittleEndian.Uint16(frame[4:6])
	seq := binary.LittleEndian.Uint32(frame[6:10])
	if x != 32768 || y != 65535 || seq != 42 {
		t.Fatalf("unexpected values: x=%d y=%d seq=%d", x, y, seq)
	}
}

func TestEncodeMouseButton(t *testing.T) {
	down := EncodeMouseButton(true, 2, 0.0, 0.25, 0x02, 7)
	if len(down) != 11 || down[0] != 0x02 || down[1] != 0x02 || down[2] != 2 {
		t.Fatalf("unexpected down frame: %x", down)
	}
	up := EncodeMouseButton(false, 0, 1.5, -0.5, 0x00, 8)
	if len(up) != 11 || up[0] != 0x03 || binary.LittleEndian.Uint16(up[3:5]) != 65535 || binary.LittleEndian.Uint16(up[5:7]) != 0 {
		t.Fatalf("unexpected clamped up frame: %x", up)
	}
}

func TestEncodeWheel(t *testing.T) {
	w := EncodeWheel(0.5, 0.5, -12.5, 24.25, true, true, 0x04)
	if len(w) != 15 || w[0] != 0x04 || w[1] != 0x04 || w[2] != 0x03 {
		t.Fatalf("unexpected wheel header: %x", w)
	}
	dx := math.Float32frombits(binary.LittleEndian.Uint32(w[7:11]))
	dy := math.Float32frombits(binary.LittleEndian.Uint32(w[11:15]))
	if dx != -12.5 || dy != 24.25 {
		t.Fatalf("unexpected wheel deltas: dx=%v dy=%v", dx, dy)
	}
}

func TestEncodeKey(t *testing.T) {
	k := EncodeKey(true, "KeyA", 0x08, false)
	if len(k) != 8 || k[0] != 0x05 || k[1] != 0x08 || k[2] != 0 || k[3] != 4 || string(k[4:]) != "KeyA" {
		t.Fatalf("unexpected key frame: %x", k)
	}
	ku := EncodeKey(false, "Enter", 0x01, true)
	if len(ku) != 9 || ku[0] != 0x06 || ku[2] != 1 || ku[3] != 5 || string(ku[4:]) != "Enter" {
		t.Fatalf("unexpected keyup frame: %x", ku)
	}
}
