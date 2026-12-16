package bridge

import (
	"encoding/binary"
	"encoding/json"
	"math"
)

// Exact binary opcodes matching TailRemote's web/input-sender.js and PlatformInput.swift.
const (
	binMouseMove = 0x01
	binMouseDown = 0x02
	binMouseUp   = 0x03
	binWheel     = 0x04
	binKeyDown   = 0x05
	binKeyUp     = 0x06
)

func normToU16(v float64) uint16 {
	if math.IsNaN(v) || v <= 0 {
		return 0
	}
	if v >= 1 {
		return 65535
	}
	return uint16(math.Round(v * 65535.0))
}

// EncodeMouseMove builds the 10-byte TailRemote mouse move binary frame.
func EncodeMouseMove(x, y float64, modifiers uint8, seq uint32) []byte {
	buf := make([]byte, 10)
	buf[0] = binMouseMove
	buf[1] = modifiers
	binary.LittleEndian.PutUint16(buf[2:4], normToU16(x))
	binary.LittleEndian.PutUint16(buf[4:6], normToU16(y))
	binary.LittleEndian.PutUint32(buf[6:10], seq)
	return buf
}

// EncodeMouseButton builds the 11-byte TailRemote mouse down/up binary frame.
// button uses DOM MouseEvent.button numbering: 0=left, 1=middle, 2=right, 3=back, 4=forward.
func EncodeMouseButton(down bool, button uint8, x, y float64, modifiers uint8, seq uint32) []byte {
	buf := make([]byte, 11)
	if down {
		buf[0] = binMouseDown
	} else {
		buf[0] = binMouseUp
	}
	buf[1] = modifiers
	buf[2] = button
	binary.LittleEndian.PutUint16(buf[3:5], normToU16(x))
	binary.LittleEndian.PutUint16(buf[5:7], normToU16(y))
	binary.LittleEndian.PutUint32(buf[7:11], seq)
	return buf
}

// EncodeWheel builds the 15-byte TailRemote scroll wheel binary frame.
func EncodeWheel(x, y float64, dx, dy float32, isPixel, hasCoords bool, modifiers uint8) []byte {
	buf := make([]byte, 15)
	buf[0] = binWheel
	buf[1] = modifiers
	var flags uint8
	if isPixel {
		flags |= 1
	}
	if hasCoords {
		flags |= 2
	}
	buf[2] = flags
	binary.LittleEndian.PutUint16(buf[3:5], normToU16(x))
	binary.LittleEndian.PutUint16(buf[5:7], normToU16(y))
	binary.LittleEndian.PutUint32(buf[7:11], math.Float32bits(dx))
	binary.LittleEndian.PutUint32(buf[11:15], math.Float32bits(dy))
	return buf
}

// EncodeKey builds the variable-length TailRemote key down/up binary frame.
// code is W3C KeyboardEvent.code (e.g., "KeyA", "Enter", "MetaLeft", "Escape").
func EncodeKey(down bool, code string, modifiers uint8, isRepeat bool) []byte {
	codeBytes := []byte(code)
	if len(codeBytes) == 0 || len(codeBytes) > 255 {
		return nil
	}
	buf := make([]byte, 4+len(codeBytes))
	if down {
		buf[0] = binKeyDown
	} else {
		buf[0] = binKeyUp
	}
	buf[1] = modifiers
	if isRepeat {
		buf[2] = 1
	}
	buf[3] = uint8(len(codeBytes))
	copy(buf[4:], codeBytes)
	return buf
}

// EncodeText builds the JSON Unicode text input message accepted by TailRemote hosts.
func EncodeText(text string) []byte {
	b, _ := json.Marshal(map[string]any{
		"type": "text",
		"text": text,
	})
	return b
}

// EncodeMagnify builds the JSON pinch-to-magnify message (phase: "begin" | "change" | "end").
func EncodeMagnify(phase string, x, y, amount float64) []byte {
	b, _ := json.Marshal(map[string]any{
		"type":   "magnify",
		"phase":  phase,
		"x":      x,
		"y":      y,
		"amount": amount,
	})
	return b
}
