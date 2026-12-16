import Foundation

/// Zero-CGO Swift encoder matching TailRemote's binary DataChannel wire protocol
/// (`web/input-sender.js`, `macos/.../PlatformInput.swift`, and `windows/host/rtc/Input.cpp`).
enum InputBinaryEncoder {
    private static let binMouseMove: UInt8 = 0x01
    private static let binMouseDown: UInt8 = 0x02
    private static let binMouseUp: UInt8 = 0x03
    private static let binWheel: UInt8 = 0x04
    private static let binKeyDown: UInt8 = 0x05
    private static let binKeyUp: UInt8 = 0x06

    private static func normToU16(_ v: Double) -> UInt16 {
        if v.isNaN || v <= 0 { return 0 }
        if v >= 1 { return 65535 }
        return UInt16((v * 65535.0).rounded())
    }

    private static func appendLE16(_ v: UInt16, to data: inout Data) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendLE32(_ v: UInt32, to data: inout Data) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    /// 10-byte TailRemote mouse move binary frame.
    static func encodeMouseMove(x: Double, y: Double, modifiers: UInt8, seq: UInt32) -> Data {
        var data = Data()
        data.reserveCapacity(10)
        data.append(binMouseMove)
        data.append(modifiers)
        appendLE16(normToU16(x), to: &data)
        appendLE16(normToU16(y), to: &data)
        appendLE32(seq, to: &data)
        return data
    }

    /// 11-byte TailRemote mouse down/up binary frame (button: 0=left, 1=middle, 2=right, 3=back, 4=forward).
    static func encodeMouseButton(down: Bool, button: UInt8, x: Double, y: Double, modifiers: UInt8, seq: UInt32) -> Data {
        var data = Data()
        data.reserveCapacity(11)
        data.append(down ? binMouseDown : binMouseUp)
        data.append(modifiers)
        data.append(button)
        appendLE16(normToU16(x), to: &data)
        appendLE16(normToU16(y), to: &data)
        appendLE32(seq, to: &data)
        return data
    }

    /// 15-byte TailRemote scroll wheel binary frame.
    static func encodeWheel(
        x: Double,
        y: Double,
        dx: Float,
        dy: Float,
        isPixel: Bool,
        hasCoords: Bool,
        modifiers: UInt8
    ) -> Data {
        var flags: UInt8 = 0
        if isPixel { flags |= 1 }
        if hasCoords { flags |= 2 }

        var data = Data()
        data.reserveCapacity(15)
        data.append(binWheel)
        data.append(modifiers)
        data.append(flags)
        appendLE16(normToU16(x), to: &data)
        appendLE16(normToU16(y), to: &data)
        appendLE32(dx.bitPattern, to: &data)
        appendLE32(dy.bitPattern, to: &data)
        return data
    }

    /// Variable-length TailRemote key down/up binary frame (W3C KeyboardEvent.code).
    static func encodeKey(down: Bool, code: String, modifiers: UInt8, isRepeat: Bool) -> Data? {
        let codeBytes = Array(code.utf8)
        guard !codeBytes.isEmpty, codeBytes.count <= 255 else { return nil }
        var data = Data()
        data.reserveCapacity(4 + codeBytes.count)
        data.append(down ? binKeyDown : binKeyUp)
        data.append(modifiers)
        data.append(isRepeat ? 1 : 0)
        data.append(UInt8(codeBytes.count))
        data.append(contentsOf: codeBytes)
        return data
    }

    /// JSON Unicode text input message accepted by TailRemote hosts.
    static func encodeText(_ text: String) -> String? {
        let payload: [String: Any] = ["type": "text", "text": text]
        guard let raw = try? JSONSerialization.data(withJSONObject: payload),
              let str = String(data: raw, encoding: .utf8) else {
            return nil
        }
        return str
    }

    /// JSON pinch-to-magnify message (phase: "begin" | "change" | "end").
    static func encodeMagnify(phase: String, x: Double, y: Double, amount: Double) -> String? {
        let payload: [String: Any] = [
            "type": "magnify",
            "phase": phase,
            "x": x,
            "y": y,
            "amount": amount
        ]
        guard let raw = try? JSONSerialization.data(withJSONObject: payload),
              let str = String(data: raw, encoding: .utf8) else {
            return nil
        }
        return str
    }
}
