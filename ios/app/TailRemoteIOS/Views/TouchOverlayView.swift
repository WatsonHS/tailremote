import AVFoundation
import SwiftUI
import UIKit

/// Hosts the zero-copy `AVSampleBufferDisplayLayer` driven by Google `libwebrtc`'s
/// `PixelBufferVideoRenderer` with crisp aspect-fit scaling and zoom transforms.
struct VideoLayerView: UIViewRepresentable {
    let webrtcSession: WebRTCSessionManager
    let videoSize: CGSize
    let zoomScale: CGFloat
    let zoomOffset: CGSize

    func makeUIView(context: Context) -> VideoContainerUIView {
        VideoContainerUIView(displayLayer: webrtcSession.displayLayer)
    }

    func updateUIView(_ uiView: VideoContainerUIView, context: Context) {
        uiView.ensureLayerAttached()
        uiView.updateLayout(videoSize: videoSize, zoomScale: zoomScale, zoomOffset: zoomOffset)
    }
}

final class VideoContainerUIView: UIView {
    private let displayLayer: AVSampleBufferDisplayLayer
    private var videoSize: CGSize = .zero
    private var zoomScale: CGFloat = 1.0
    private var zoomOffset: CGSize = .zero

    init(displayLayer: AVSampleBufferDisplayLayer) {
        self.displayLayer = displayLayer
        super.init(frame: .zero)
        backgroundColor = .black
        clipsToBounds = true
        layer.addSublayer(displayLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func ensureLayerAttached() {
        if displayLayer.superlayer !== layer {
            displayLayer.removeFromSuperlayer()
            layer.addSublayer(displayLayer)
            setNeedsLayout()
        }
    }

    func updateLayout(videoSize: CGSize, zoomScale: CGFloat, zoomOffset: CGSize) {
        self.videoSize = videoSize
        self.zoomScale = zoomScale
        self.zoomOffset = zoomOffset
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        ensureLayerAttached()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let rect = InputController.videoFrame(
            in: bounds.size,
            videoSize: videoSize,
            zoomScale: zoomScale,
            zoomOffset: zoomOffset
        )
        displayLayer.frame = rect
        CATransaction.commit()
    }
}

/// Precision multi-touch + soft keyboard + hardware keyboard/pointer surface.
struct TouchOverlayView: UIViewRepresentable {
    let input: InputController
    let touchMode: TouchInputMode
    let sensitivity: Double
    let naturalScroll: Bool
    let videoSize: CGSize
    var referenceViewportSize: CGSize? = nil
    @Binding var keyboardVisible: Bool

    func makeUIView(context: Context) -> RemoteTouchUIView {
        let view = RemoteTouchUIView()
        view.configure(
            input: input,
            touchMode: touchMode,
            sensitivity: sensitivity,
            naturalScroll: naturalScroll,
            videoSize: videoSize,
            referenceViewportSize: referenceViewportSize
        )
        view.onKeyboardVisibilityChanged = { visible in
            if keyboardVisible != visible {
                DispatchQueue.main.async {
                    keyboardVisible = visible
                }
            }
        }
        return view
    }

    func updateUIView(_ uiView: RemoteTouchUIView, context: Context) {
        uiView.configure(
            input: input,
            touchMode: touchMode,
            sensitivity: sensitivity,
            naturalScroll: naturalScroll,
            videoSize: videoSize,
            referenceViewportSize: referenceViewportSize
        )
        uiView.setKeyboardActive(keyboardVisible)
    }
}

final class RemoteTouchUIView: UIView, UIKeyInput, UIGestureRecognizerDelegate {
    private var input: InputController?
    private var touchMode: TouchInputMode = .trackpad
    private var sensitivity: Double = 1.0
    private var naturalScroll: Bool = true
    private var videoSize: CGSize = .zero
    private var referenceViewportSize: CGSize?
    var onKeyboardVisibilityChanged: ((Bool) -> Void)?

    private var lastPanPoint: CGPoint = .zero
    private var lastScrollPoint: CGPoint = .zero
    private var pinchStartScale: CGFloat = 1.0
    private var lastPinchCenter: CGPoint = .zero
    private var isHoldingDrag = false
    private var wantsKeyboard = false

    // UIKeyInput text traits
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var keyboardAppearance: UIKeyboardAppearance = .dark

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isMultipleTouchEnabled = true
        installGestures()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        input: InputController,
        touchMode: TouchInputMode,
        sensitivity: Double,
        naturalScroll: Bool,
        videoSize: CGSize,
        referenceViewportSize: CGSize? = nil
    ) {
        self.input = input
        self.touchMode = touchMode
        self.sensitivity = sensitivity
        self.naturalScroll = naturalScroll
        self.videoSize = videoSize
        self.referenceViewportSize = referenceViewportSize
    }

    func setKeyboardActive(_ active: Bool) {
        wantsKeyboard = active
        if active && !isFirstResponder {
            becomeFirstResponder()
        } else if !active && isFirstResponder {
            resignFirstResponder()
        }
    }

    // MARK: - UIKeyInput & Hardware Keyboard

    override var canBecomeFirstResponder: Bool { true }

    var hasText: Bool { true }

    func insertText(_ text: String) {
        guard let input else { return }
        Task { @MainActor in
            input.handleSoftKeyboardText(text)
        }
    }

    func deleteBackward() {
        guard let input else { return }
        Task { @MainActor in
            input.handleSoftKeyboardBackspace()
        }
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok && wantsKeyboard {
            wantsKeyboard = false
            onKeyboardVisibilityChanged?(false)
        }
        return ok
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            guard let key = press.key,
                  let code = KeyCodeMapper.w3cCode(for: key.keyCode) else { continue }
            let mods = ModifierMask(uiFlags: key.modifierFlags)
            Task { @MainActor [weak self] in
                self?.input?.handleHardwareKey(code: code, down: true, flags: mods)
            }
            handled = true
        }
        if !handled {
            super.pressesBegan(presses, with: event)
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            guard let key = press.key,
                  let code = KeyCodeMapper.w3cCode(for: key.keyCode) else { continue }
            let mods = ModifierMask(uiFlags: key.modifierFlags)
            Task { @MainActor [weak self] in
                self?.input?.handleHardwareKey(code: code, down: false, flags: mods)
            }
            handled = true
        }
        if !handled {
            super.pressesEnded(presses, with: event)
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        pressesEnded(presses, with: event)
    }

    // MARK: - Multi-Touch & Hardware Pointer Gestures

    private func installGestures() {
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(onSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.numberOfTouchesRequired = 1

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(onDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.numberOfTouchesRequired = 1

        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(onTwoFingerTap(_:)))
        twoFingerTap.numberOfTapsRequired = 1
        twoFingerTap.numberOfTouchesRequired = 2

        let oneFingerPan = UIPanGestureRecognizer(target: self, action: #selector(onOneFingerPan(_:)))
        oneFingerPan.minimumNumberOfTouches = 1
        oneFingerPan.maximumNumberOfTouches = 1
        oneFingerPan.delegate = self

        let longPressDrag = UILongPressGestureRecognizer(target: self, action: #selector(onLongPressDrag(_:)))
        longPressDrag.minimumPressDuration = 0.28
        longPressDrag.allowableMovement = 14
        longPressDrag.delegate = self

        let twoFingerScroll = UIPanGestureRecognizer(target: self, action: #selector(onTwoFingerScroll(_:)))
        twoFingerScroll.minimumNumberOfTouches = 2
        twoFingerScroll.maximumNumberOfTouches = 2
        twoFingerScroll.delegate = self

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(onPinch(_:)))
        pinch.delegate = self

        let hover = UIHoverGestureRecognizer(target: self, action: #selector(onHover(_:)))

        addGestureRecognizer(singleTap)
        addGestureRecognizer(doubleTap)
        addGestureRecognizer(twoFingerTap)
        addGestureRecognizer(oneFingerPan)
        addGestureRecognizer(longPressDrag)
        addGestureRecognizer(twoFingerScroll)
        addGestureRecognizer(pinch)
        addGestureRecognizer(hover)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // Allow pinch + two-finger pan to cooperate cleanly, and long-press drag + pan.
        if (gestureRecognizer is UIPinchGestureRecognizer && otherGestureRecognizer is UIPanGestureRecognizer) ||
           (gestureRecognizer is UIPanGestureRecognizer && otherGestureRecognizer is UIPinchGestureRecognizer) {
            return false
        }
        return false
    }

    @objc private func onSingleTap(_ g: UITapGestureRecognizer) {
        guard let input else { return }
        let pt = g.location(in: self)
        let size = bounds.size
        let vSize = videoSize
        let mode = touchMode
        Task { @MainActor in
            if mode == .direct {
                let norm = input.normalizedPoint(from: pt, viewport: size, videoSize: vSize)
                input.click(button: 0, at: norm)
            } else {
                input.click(button: 0)
            }
        }
    }

    @objc private func onDoubleTap(_ g: UITapGestureRecognizer) {
        guard let input else { return }
        let pt = g.location(in: self)
        let size = bounds.size
        let vSize = videoSize
        let mode = touchMode
        Task { @MainActor in
            if mode == .direct {
                let norm = input.normalizedPoint(from: pt, viewport: size, videoSize: vSize)
                input.doubleClickLeft(at: norm)
            } else {
                input.doubleClickLeft()
            }
        }
    }

    @objc private func onTwoFingerTap(_ g: UITapGestureRecognizer) {
        guard let input else { return }
        let pt = g.location(in: self)
        let size = bounds.size
        let vSize = videoSize
        let mode = touchMode
        Task { @MainActor in
            if mode == .direct {
                let norm = input.normalizedPoint(from: pt, viewport: size, videoSize: vSize)
                input.click(button: 2, at: norm)
            } else {
                input.click(button: 2)
            }
        }
    }

    @objc private func onOneFingerPan(_ g: UIPanGestureRecognizer) {
        guard let input else { return }
        let pt = g.location(in: self)
        let size = bounds.size
        let vSize = videoSize
        let mode = touchMode
        let sens = sensitivity

        switch g.state {
        case .began:
            lastPanPoint = pt
            if mode == .direct {
                Task { @MainActor in
                    let norm = input.normalizedPoint(from: pt, viewport: size, videoSize: vSize)
                    input.mouseDown(button: 0, at: norm)
                }
            }
        case .changed:
            let dx = pt.x - lastPanPoint.x
            let dy = pt.y - lastPanPoint.y
            lastPanPoint = pt
            let trackpadViewport = referenceViewportSize ?? size
            Task { @MainActor in
                if mode == .direct {
                    let norm = input.normalizedPoint(from: pt, viewport: size, videoSize: vSize)
                    input.moveCursorTo(normalized: norm, dragging: true)
                } else {
                    let frame = InputController.videoFrame(
                        in: trackpadViewport,
                        videoSize: vSize,
                        zoomScale: input.zoomScale,
                        zoomOffset: input.zoomOffset
                    )
                    input.moveCursorByTrackpadDelta(dx: dx, dy: dy, frameSize: frame.size, sensitivity: sens)
                }
            }
        case .ended, .cancelled, .failed:
            if mode == .direct {
                Task { @MainActor in
                    let norm = input.normalizedPoint(from: pt, viewport: size, videoSize: vSize)
                    input.mouseUp(button: 0, at: norm)
                }
            }
        default:
            break
        }
    }

    @objc private func onLongPressDrag(_ g: UILongPressGestureRecognizer) {
        guard let input else { return }
        let pt = g.location(in: self)
        let size = bounds.size
        let vSize = videoSize
        let mode = touchMode
        let sens = sensitivity

        switch g.state {
        case .began:
            isHoldingDrag = true
            lastPanPoint = pt
            let generator = UIImpactFeedbackGenerator(style: .light)
            generator.impactOccurred()
            Task { @MainActor in
                if mode == .direct {
                    let norm = input.normalizedPoint(from: pt, viewport: size, videoSize: vSize)
                    input.mouseDown(button: 0, at: norm)
                } else {
                    input.mouseDown(button: 0)
                }
            }
        case .changed:
            guard isHoldingDrag else { return }
            let dx = pt.x - lastPanPoint.x
            let dy = pt.y - lastPanPoint.y
            lastPanPoint = pt
            let trackpadViewport = referenceViewportSize ?? size
            Task { @MainActor in
                if mode == .direct {
                    let norm = input.normalizedPoint(from: pt, viewport: size, videoSize: vSize)
                    input.moveCursorTo(normalized: norm, dragging: true)
                } else {
                    let frame = InputController.videoFrame(
                        in: trackpadViewport,
                        videoSize: vSize,
                        zoomScale: input.zoomScale,
                        zoomOffset: input.zoomOffset
                    )
                    input.moveCursorByTrackpadDelta(dx: dx, dy: dy, frameSize: frame.size, sensitivity: sens)
                }
            }
        case .ended, .cancelled, .failed:
            guard isHoldingDrag else { return }
            isHoldingDrag = false
            Task { @MainActor in
                input.mouseUp(button: 0)
            }
        default:
            break
        }
    }

    @objc private func onTwoFingerScroll(_ g: UIPanGestureRecognizer) {
        guard let input else { return }
        let pt = g.location(in: self)
        switch g.state {
        case .began:
            lastScrollPoint = pt
        case .changed:
            let dx = Float(pt.x - lastScrollPoint.x) * 2.2
            let dy = Float(pt.y - lastScrollPoint.y) * 2.2
            lastScrollPoint = pt
            let nat = naturalScroll
            Task { @MainActor in
                input.scroll(dx: dx, dy: dy, natural: nat)
            }
        default:
            break
        }
    }

    @objc private func onPinch(_ g: UIPinchGestureRecognizer) {
        guard let input else { return }
        let center = g.location(in: self)
        let size = bounds.size
        switch g.state {
        case .began:
            pinchStartScale = input.zoomScale
            lastPinchCenter = center
        case .changed:
            let targetScale = pinchStartScale * g.scale
            let panDelta = CGSize(width: center.x - lastPinchCenter.x, height: center.y - lastPinchCenter.y)
            lastPinchCenter = center
            Task { @MainActor in
                input.updateZoom(scale: targetScale, panDelta: panDelta, viewport: size)
            }
        default:
            break
        }
    }

    @objc private func onHover(_ g: UIHoverGestureRecognizer) {
        guard let input, g.state == .began || g.state == .changed else { return }
        let pt = g.location(in: self)
        let size = bounds.size
        let vSize = videoSize
        Task { @MainActor in
            let norm = input.normalizedPoint(from: pt, viewport: size, videoSize: vSize)
            input.moveCursorTo(normalized: norm, dragging: false)
        }
    }
}
