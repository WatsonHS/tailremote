import CoreGraphics
import Foundation

/// Tracks normalized cursor coordinates (0...1), latched modifier keys, trackpad acceleration,
/// and viewport zoom math for the remote desktop stage.
@MainActor
final class InputController: ObservableObject {
    @Published var cursorNormalized: CGPoint = CGPoint(x: 0.5, y: 0.5)
    @Published var cursorPressed: Bool = false
    @Published var latchedModifiers: ModifierMask = []
    @Published var zoomScale: CGFloat = 1.0
    @Published var zoomOffset: CGSize = .zero

    private var activeDragButton: UInt8?
    private weak var bridge: TailBridgeClient?

    init(bridge: TailBridgeClient) {
        self.bridge = bridge
    }

    /// Computes the aspect-fitted video rectangle inside a container viewport, accounting for zoom.
    static func videoFrame(in viewport: CGSize, videoSize: CGSize, zoomScale: CGFloat = 1.0, zoomOffset: CGSize = .zero) -> CGRect {
        guard viewport.width > 0, viewport.height > 0 else { return .zero }
        let aspect: CGFloat
        if videoSize.width > 0, videoSize.height > 0 {
            aspect = videoSize.width / videoSize.height
        } else {
            aspect = 16.0 / 9.0
        }
        let viewAspect = viewport.width / viewport.height
        let baseSize: CGSize
        if viewAspect > aspect {
            baseSize = CGSize(width: viewport.height * aspect, height: viewport.height)
        } else {
            baseSize = CGSize(width: viewport.width, height: viewport.width / aspect)
        }
        let scaledW = baseSize.width * zoomScale
        let scaledH = baseSize.height * zoomScale
        let originX = (viewport.width - scaledW) * 0.5 + zoomOffset.width
        let originY = (viewport.height - scaledH) * 0.5 + zoomOffset.height
        return CGRect(x: originX, y: originY, width: scaledW, height: scaledH)
    }

    static func clampNormalized(_ p: CGPoint) -> CGPoint {
        CGPoint(x: min(max(p.x, 0), 1), y: min(max(p.y, 0), 1))
    }

    /// TailRemote's exact trackpad acceleration curve from web/input-touch.js.
    static func trackpadGain(frameWidth: CGFloat, stepPx: CGFloat) -> CGFloat {
        guard frameWidth.isFinite, stepPx.isFinite, frameWidth > 0 else { return 1.0 }
        let c1 = min(max((frameWidth - 450.0) / 650.0, 0.0), 1.0)
        let maxGain = 1.0 + 0.45 * c1
        let c2 = min(max((stepPx - 3.0) / 9.0, 0.0), 1.0)
        return 1.0 + (maxGain - 1.0) * c2
    }

    func normalizedPoint(from viewPoint: CGPoint, viewport: CGSize, videoSize: CGSize) -> CGPoint {
        let frame = Self.videoFrame(in: viewport, videoSize: videoSize, zoomScale: zoomScale, zoomOffset: zoomOffset)
        guard frame.width > 0, frame.height > 0 else { return cursorNormalized }
        return Self.clampNormalized(CGPoint(
            x: (viewPoint.x - frame.minX) / frame.width,
            y: (viewPoint.y - frame.minY) / frame.height
        ))
    }

    func cursorViewPoint(in viewport: CGSize, videoSize: CGSize) -> CGPoint {
        let frame = Self.videoFrame(in: viewport, videoSize: videoSize, zoomScale: zoomScale, zoomOffset: zoomOffset)
        return CGPoint(
            x: frame.minX + cursorNormalized.x * frame.width,
            y: frame.minY + cursorNormalized.y * frame.height
        )
    }

    func toggleModifier(_ mod: ModifierMask) {
        if latchedModifiers.contains(mod) {
            latchedModifiers.remove(mod)
        } else {
            latchedModifiers.insert(mod)
        }
    }

    func clearModifiers() {
        latchedModifiers = []
    }

    func moveCursorByTrackpadDelta(dx: CGFloat, dy: CGFloat, frameSize: CGSize, sensitivity: Double) {
        guard frameSize.width > 0, frameSize.height > 0 else { return }
        let step = hypot(dx, dy)
        let gain = Self.trackpadGain(frameWidth: frameSize.width, stepPx: step) * CGFloat(sensitivity)
        let next = Self.clampNormalized(CGPoint(
            x: cursorNormalized.x + (dx * gain) / frameSize.width,
            y: cursorNormalized.y + (dy * gain) / frameSize.height
        ))
        cursorNormalized = next
        bridge?.sendMouseMove(
            x: next.x,
            y: next.y,
            modifiers: latchedModifiers.rawValue,
            dragging: activeDragButton != nil
        )
    }

    func moveCursorTo(normalized: CGPoint, dragging: Bool = false) {
        let clamped = Self.clampNormalized(normalized)
        cursorNormalized = clamped
        bridge?.sendMouseMove(
            x: clamped.x,
            y: clamped.y,
            modifiers: latchedModifiers.rawValue,
            dragging: dragging || activeDragButton != nil
        )
    }

    func mouseDown(button: UInt8, at normalized: CGPoint? = nil) {
        if let normalized {
            cursorNormalized = Self.clampNormalized(normalized)
        }
        activeDragButton = button
        cursorPressed = true
        bridge?.sendMouseButton(
            down: true,
            button: button,
            x: cursorNormalized.x,
            y: cursorNormalized.y,
            modifiers: latchedModifiers.rawValue
        )
    }

    func mouseUp(button: UInt8, at normalized: CGPoint? = nil) {
        if let normalized {
            cursorNormalized = Self.clampNormalized(normalized)
        }
        if activeDragButton == button {
            activeDragButton = nil
        }
        cursorPressed = false
        bridge?.sendMouseButton(
            down: false,
            button: button,
            x: cursorNormalized.x,
            y: cursorNormalized.y,
            modifiers: latchedModifiers.rawValue
        )
        clearModifiers()
    }

    func click(button: UInt8, at normalized: CGPoint? = nil) {
        if let normalized {
            cursorNormalized = Self.clampNormalized(normalized)
        }
        cursorPressed = true
        let mods = latchedModifiers.rawValue
        bridge?.sendMouseButton(down: true, button: button, x: cursorNormalized.x, y: cursorNormalized.y, modifiers: mods)
        bridge?.sendMouseButton(down: false, button: button, x: cursorNormalized.x, y: cursorNormalized.y, modifiers: mods)
        clearModifiers()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) { [weak self] in
            if self?.activeDragButton == nil {
                self?.cursorPressed = false
            }
        }
    }

    func doubleClickLeft(at normalized: CGPoint? = nil) {
        if let normalized {
            cursorNormalized = Self.clampNormalized(normalized)
        }
        let mods = latchedModifiers.rawValue
        let p = cursorNormalized
        bridge?.sendMouseButton(down: true, button: 0, x: p.x, y: p.y, modifiers: mods)
        bridge?.sendMouseButton(down: false, button: 0, x: p.x, y: p.y, modifiers: mods)
        bridge?.sendMouseButton(down: true, button: 0, x: p.x, y: p.y, modifiers: mods)
        bridge?.sendMouseButton(down: false, button: 0, x: p.x, y: p.y, modifiers: mods)
        clearModifiers()
    }

    func scroll(dx: Float, dy: Float, natural: Bool) {
        let sign: Float = natural ? -1.0 : 1.0
        bridge?.sendWheel(
            x: cursorNormalized.x,
            y: cursorNormalized.y,
            dx: dx * sign,
            dy: dy * sign,
            isPixel: true,
            hasCoords: true,
            modifiers: latchedModifiers.rawValue
        )
    }

    func tapKey(code: String, extraModifiers: ModifierMask = []) {
        let mods = latchedModifiers.union(extraModifiers)
        sendModifierKeys(mods, down: true)
        bridge?.sendKey(down: true, code: code, modifiers: mods.rawValue, isRepeat: false)
        bridge?.sendKey(down: false, code: code, modifiers: mods.rawValue, isRepeat: false)
        sendModifierKeys(mods, down: false)
        clearModifiers()
    }

    func handleSoftKeyboardText(_ text: String) {
        if text == "\n" {
            tapKey(code: "Enter")
            return
        }
        if !latchedModifiers.isEmpty, text.count == 1, let ch = text.first,
           let mapped = KeyCodeMapper.w3cCode(forASCIICharacter: ch) {
            var mods = latchedModifiers
            if mapped.needsShift { mods.insert(.shift) }
            sendModifierKeys(mods, down: true)
            bridge?.sendKey(down: true, code: mapped.code, modifiers: mods.rawValue, isRepeat: false)
            bridge?.sendKey(down: false, code: mapped.code, modifiers: mods.rawValue, isRepeat: false)
            sendModifierKeys(mods, down: false)
            clearModifiers()
            return
        }
        bridge?.sendText(text)
    }

    func handleSoftKeyboardBackspace() {
        tapKey(code: "Backspace")
    }

    func handleHardwareKey(code: String, down: Bool, flags: ModifierMask) {
        let combined = flags.union(latchedModifiers)
        bridge?.sendKey(down: down, code: code, modifiers: combined.rawValue, isRepeat: false)
    }

    func updateZoom(scale: CGFloat, panDelta: CGSize, viewport: CGSize) {
        let clampedScale = min(max(scale, 1.0), 4.0)
        zoomScale = clampedScale
        if clampedScale <= 1.01 {
            zoomScale = 1.0
            zoomOffset = .zero
            return
        }
        let maxX = (viewport.width * (clampedScale - 1.0)) * 0.5
        let maxY = (viewport.height * (clampedScale - 1.0)) * 0.5
        let nextX = min(max(zoomOffset.width + panDelta.width, -maxX), maxX)
        let nextY = min(max(zoomOffset.height + panDelta.height, -maxY), maxY)
        zoomOffset = CGSize(width: nextX, height: nextY)
    }

    func resetZoom() {
        zoomScale = 1.0
        zoomOffset = .zero
    }

    private func sendModifierKeys(_ mods: ModifierMask, down: Bool) {
        let mask = down ? mods.rawValue : 0
        if mods.contains(.control) { bridge?.sendKey(down: down, code: "ControlLeft", modifiers: mask) }
        if mods.contains(.alt)     { bridge?.sendKey(down: down, code: "AltLeft", modifiers: mask) }
        if mods.contains(.shift)   { bridge?.sendKey(down: down, code: "ShiftLeft", modifiers: mask) }
        if mods.contains(.meta)    { bridge?.sendKey(down: down, code: "MetaLeft", modifiers: mask) }
    }
}
