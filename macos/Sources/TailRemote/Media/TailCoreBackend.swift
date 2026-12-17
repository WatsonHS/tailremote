import AudioToolbox
import CoreMedia
import CoreVideo
import CTailCore
import CTailRTC
import Foundation
import os
import ScreenCaptureKit
import VideoToolbox

final class TailCoreBackend: MediaTransportBackend {
    let kind: MediaTransportBackendKind = .tailcore
    private let useSystemAudioCapture: Bool

    var supportedCodecs: [String] {
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) {
            return ["H264", "H265"]
        }
        return ["H264"]
    }

    init(useSystemAudioCapture: Bool = true) {
        self.useSystemAudioCapture = useSystemAudioCapture
    }

    @MainActor
    func makeSession() throws -> any MediaTransportSession {
        TailCoreSession(useSystemAudioCapture: useSystemAudioCapture)
    }
}

private final class TailCoreCallbackBox {
    private let lock = OSAllocatedUnfairLock<TailCoreSession?>(initialState: nil)

    init(session: TailCoreSession) {
        lock.withLock { $0 = session }
    }

    var session: TailCoreSession? {
        lock.withLock { $0 }
    }

    func detach() {
        lock.withLock { $0 = nil }
    }
}

private func tailcoreOnConnected(_ ud: UnsafeMutableRawPointer?) {
    guard let ud else { return }
    let box = Unmanaged<TailCoreCallbackBox>.fromOpaque(ud).takeUnretainedValue()
    guard let session = box.session else { return }
    Task { @MainActor in
        session.handleConnectedFromRust()
    }
}

private func tailcoreOnDisconnected(_ ud: UnsafeMutableRawPointer?, _ reason: Int32) {
    guard let ud else { return }
    let box = Unmanaged<TailCoreCallbackBox>.fromOpaque(ud).takeUnretainedValue()
    guard let session = box.session else { return }
    Task { @MainActor in
        session.handleDisconnectedFromRust(reason: reason)
    }
}

private func tailcoreOnKeyframeRequest(_ ud: UnsafeMutableRawPointer?) {
    guard let ud else { return }
    let box = Unmanaged<TailCoreCallbackBox>.fromOpaque(ud).takeUnretainedValue()
    guard let session = box.session else { return }
    session.handleKeyframeRequestFromRust()
}

private func tailcoreOnTargetBitrate(_ ud: UnsafeMutableRawPointer?, _ videoBps: UInt64, _ fecOverheadPct: UInt32) {
    guard let ud else { return }
    let box = Unmanaged<TailCoreCallbackBox>.fromOpaque(ud).takeUnretainedValue()
    guard let session = box.session else { return }
    session.enqueueTargetBitrate(Int(min(videoBps, UInt64(Int.max))), fecOverheadPct: fecOverheadPct)
}

private func tailcoreOnDCOpen(_ ud: UnsafeMutableRawPointer?, _ labelPtr: UnsafePointer<CChar>?) {
    guard let ud else { return }
    let box = Unmanaged<TailCoreCallbackBox>.fromOpaque(ud).takeUnretainedValue()
    guard let session = box.session else { return }
    let label = labelPtr.map { String(cString: $0) } ?? "input"
    Task { @MainActor in
        session.handleDataChannelOpenFromRust(label)
    }
}

private func tailcoreOnDCMessage(
    _ ud: UnsafeMutableRawPointer?,
    _ labelPtr: UnsafePointer<CChar>?,
    _ dataPtr: UnsafePointer<UInt8>?,
    _ len: Int,
    _ isBinary: Int32
) {
    guard let ud else { return }
    let box = Unmanaged<TailCoreCallbackBox>.fromOpaque(ud).takeUnretainedValue()
    guard let session = box.session else { return }
    let payload: Data
    if let dataPtr, len > 0 {
        payload = Data(bytes: dataPtr, count: len)
    } else {
        payload = Data()
    }
    Task { @MainActor in
        session.handleDataChannelMessageFromRust(payload)
    }
}

private func tailcoreVTOutputCallback(
    outputCallbackRefCon: UnsafeMutableRawPointer?,
    sourceFrameRefCon: UnsafeMutableRawPointer?,
    status: OSStatus,
    infoFlags: VTEncodeInfoFlags,
    sampleBuffer: CMSampleBuffer?
) {
    guard let outputCallbackRefCon else { return }
    let box = Unmanaged<TailCoreCallbackBox>.fromOpaque(outputCallbackRefCon).takeUnretainedValue()
    guard let session = box.session else { return }
    let refconBits = UInt64(UInt(bitPattern: sourceFrameRefCon))
    let wasForcedKeyFrame = (refconBits & 1) != 0
    let encodeStartUs = refconBits >> 1
    if status == noErr, infoFlags.contains(.frameDropped) {
        if wasForcedKeyFrame {
            session.armKeyFrameAfterDrop()
        }
        session.notifyFrameDropped()
        return
    }
    guard status == noErr, let sampleBuffer else {
        session.armKeyFrame()
        return
    }
    let nowUs = DispatchTime.now().uptimeNanoseconds / 1_000
    let encodeDurationNs: UInt64 = (encodeStartUs > 0 && nowUs >= encodeStartUs)
        ? (nowUs - encodeStartUs) * 1_000
        : 0
    let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
    let rtpTs90k: UInt32
    if pts.isValid && pts.timescale > 0 {
        if pts.timescale == 1_000_000_000 {
            rtpTs90k = UInt32(truncatingIfNeeded: (UInt64(bitPattern: pts.value) &* 90) / 1_000_000)
        } else {
            let scaled = CMTimeConvertScale(pts, timescale: 90_000, method: .default)
            rtpTs90k = UInt32(truncatingIfNeeded: scaled.value)
        }
    } else {
        rtpTs90k = 0
    }
    session.handleEncodedSample(sampleBuffer, rtpTs90k: rtpTs90k, encodeDurationNs: encodeDurationNs)
}

private final class OwnedTailCoreVTEncoder {
    let session: VTCompressionSession
    let callbackBox: TailCoreCallbackBox
    let callbackBoxRef: Unmanaged<TailCoreCallbackBox>
    let isLowLatencyRateControl: Bool

    init(
        session: VTCompressionSession,
        callbackBox: TailCoreCallbackBox,
        callbackBoxRef: Unmanaged<TailCoreCallbackBox>,
        isLowLatencyRateControl: Bool
    ) {
        self.session = session
        self.callbackBox = callbackBox
        self.callbackBoxRef = callbackBoxRef
        self.isLowLatencyRateControl = isLowLatencyRateControl
    }

    func invalidateAndRelease() {
        callbackBox.detach()
        VTCompressionSessionInvalidate(session)
        callbackBoxRef.release()
    }
}

final class TailCoreSession: MediaTransportSession {
    private struct EncoderStatsState {
        var width: Int = 0
        var height: Int = 0
        var framesEncoded: Int = 0
        var keyframesSent: Int = 0
        var firstFrameUptimeNs: UInt64 = 0
        var lastFrameUptimeNs: UInt64 = 0
        var totalEncodeNs: UInt64 = 0
        var encoderDisplayName: String = "VideoToolbox Low Latency"
    }

    private let useSystemAudioCapture: Bool

    @MainActor var hasAudio: Bool = false
    @MainActor var onConnected: (() -> Void)?
    @MainActor var onDisconnected: (() -> Void)?
    @MainActor var onDataChannelOpen: ((String) -> Void)?
    @MainActor var onDataChannelMessage: ((Data) -> Void)?

    private let keyFrameLock = NSLock()
    private var _onFrameDropped: (() -> Void)?
    private var _onKeyframeRequest: (() -> Void)?
    private var pendingKeyFrame = true
    private var keyFrameDropCount = 0
    private var lastKeyframeRequestCallbackNs: UInt64 = 0
    private var cachedRttMs: Double = 0.0

    var onFrameDropped: (() -> Void)? {
        get { keyFrameLock.withLock { _onFrameDropped } }
        set { keyFrameLock.withLock { _onFrameDropped = newValue } }
    }

    var onKeyframeRequest: (() -> Void)? {
        get { keyFrameLock.withLock { _onKeyframeRequest } }
        set { keyFrameLock.withLock { _onKeyframeRequest = newValue } }
    }

    @MainActor private var coreHandle: OpaquePointer?
    @MainActor private var callbackBox: TailCoreCallbackBox?
    @MainActor private var callbackBoxPtr: Unmanaged<TailCoreCallbackBox>?
    @MainActor private var closed = false
    @MainActor private var connected = false
    @MainActor private var negotiationComplete = false
    @MainActor private var pendingConnectedCallback = false
    @MainActor private var systemAudioStream: SCStream?
    @MainActor private var systemAudioOutput: TailRTCSystemAudioOutput?
    @MainActor private var systemAudioCaptureTask: Task<Void, Never>?

    private let sendLock = NSLock()
    private var activeCore: OpaquePointer?
    private var contiguousScratch: [UInt8] = []

    private let encodeLock = NSLock()
    private var vtEncoder: OwnedTailCoreVTEncoder?
    private var vtWidth: Int32 = 0
    private var vtHeight: Int32 = 0
    private var isHEVC = false
    private var targetFps = 60
    private var appliedExpectedFps = 60
    private var isPostStopSettle = false
    private var appliedSettleActive = false
    private var profileLevel: CFString = kVTProfileLevel_H264_High_AutoLevel
    private var lastEncodeTimestampNs: Int64 = 0
    private var isClosed = false

    private let bitrateLock = NSLock()
    private var targetBitrateBps: Int = 6_000_000
    private var pendingBitrateBps: Int? = nil
    private var maxBitrateCapBps: Int = 25_000_000
    private var fixedBenchmarkBitrateBps: Int? = nil

    private let audioLock = NSLock()
    private var opusEncoder: AudioToolboxOpusEncoder?
    private var audioCore: OpaquePointer?
    private var audioRtpTimestamp: UInt32 = 0
    private var lastAudioHostTimeNs: UInt64 = 0

    private let statsLock = OSAllocatedUnfairLock<EncoderStatsState>(initialState: EncoderStatsState())
    private let pacerActive = OSAllocatedUnfairLock<Bool>(initialState: true)

    private static let forceKeyFrameProps: CFDictionary = [
        kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!
    ] as CFDictionary

    init(useSystemAudioCapture: Bool) {
        self.useSystemAudioCapture = useSystemAudioCapture
        HTTPTransferPacer.shared.sessionStarted()
    }

    deinit {
        endPacerSessionIfNeeded()
        let enc = encodeLock.withLock { () -> OwnedTailCoreVTEncoder? in
            isClosed = true
            let e = vtEncoder
            vtEncoder = nil
            return e
        }
        enc?.invalidateAndRelease()
        let handle = sendLock.withLock { () -> OpaquePointer? in
            let h = activeCore
            activeCore = nil
            return h
        }
        audioLock.withLock {
            audioCore = nil
            opusEncoder = nil
        }
        if let handle {
            tailcore_destroy(handle)
        }
    }

    private func endPacerSessionIfNeeded() {
        let shouldEnd = pacerActive.withLock { active -> Bool in
            guard active else { return false }
            active = false
            return true
        }
        if shouldEnd {
            HTTPTransferPacer.shared.sessionEnded()
        }
    }

    func armKeyFrame() {
        keyFrameLock.withLock { pendingKeyFrame = true }
    }

    func armKeyFrameAfterDrop() {
        keyFrameLock.withLock {
            pendingKeyFrame = true
            keyFrameDropCount += 1
        }
    }

    func notifyFrameDropped() {
        let cb = keyFrameLock.withLock { _onFrameDropped }
        cb?()
    }

    func handleKeyframeRequestFromRust() {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let cb: (() -> Void)? = keyFrameLock.withLock {
            let minIntervalNs = max(
                150_000_000,
                min(400_000_000, UInt64(max(0.0, cachedRttMs) * 1.5) * 1_000_000)
            )
            guard lastKeyframeRequestCallbackNs == 0 ||
                  nowNs &- lastKeyframeRequestCallbackNs >= minIntervalNs else { return nil }
            pendingKeyFrame = true
            lastKeyframeRequestCallbackNs = nowNs
            return _onKeyframeRequest
        }
        cb?()
    }

    func enqueueTargetBitrate(_ bps: Int, fecOverheadPct _: UInt32) {
        guard bps > 0 else { return }
        let dropped = bitrateLock.withLock { () -> Bool in
            guard fixedBenchmarkBitrateBps == nil else { return false }
            let effectivePrev = min(targetBitrateBps, maxBitrateCapBps)
            let clamped = min(max(bps, 300_000), maxBitrateCapBps)
            targetBitrateBps = clamped
            pendingBitrateBps = clamped
            return tr_pacer_bitrate_dropped(Int64(effectivePrev), Int64(clamped))
        }
        if dropped {
            HTTPTransferPacer.shared.noteCongestion()
        }
    }

    @MainActor
    func handleConnectedFromRust() {
        guard !closed else { return }
        connected = true
        keyFrameLock.withLock { pendingKeyFrame = true }
        if negotiationComplete {
            onConnected?()
        } else {
            pendingConnectedCallback = true
        }
    }

    @MainActor
    func handleDisconnectedFromRust(reason _: Int32) {
        guard !closed else { return }
        connected = false
        pendingConnectedCallback = false
        onDisconnected?()
    }

    @MainActor
    func handleDataChannelOpenFromRust(_ label: String) {
        guard !closed else { return }
        onDataChannelOpen?(label)
    }

    @MainActor
    func handleDataChannelMessageFromRust(_ data: Data) {
        guard !closed else { return }
        onDataChannelMessage?(data)
    }

    // MARK: - Negotiation & Lifecycle

    @MainActor
    func negotiateOffer(
        _ options: MediaTransportOfferOptions,
        onNegotiated: ((CaptureLimits) async throws -> Void)?
    ) async throws -> MediaTransportAnswerResult {
        guard !closed else { throw MediaError("Session closed.") }
        guard !options.hostIPs.isEmpty else {
            throw MediaError("No host IP available for TailCore negotiation.")
        }

        let capMbps = min(max(options.maxBitrateMbps ?? 25, 1), 50)
        let capBps = capMbps * 1_000_000
        let fixedBps = options.fixedBenchmarkBitrateBps
        let initialBitrateBps = fixedBps ?? min(capBps, 6_000_000)

        let requestedRaw = (options.codec ?? "auto").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let preferredRaw = (options.preferredCodec ?? "H264").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let codecPref: tailcore_codec_t
        if requestedRaw == "H265" || requestedRaw == "HEVC" {
            codecPref = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) ? TAILCORE_CODEC_H265 : TAILCORE_CODEC_H264
        } else if requestedRaw == "H264" {
            codecPref = TAILCORE_CODEC_H264
        } else if preferredRaw == "H265" || preferredRaw == "HEVC" {
            codecPref = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) ? TAILCORE_CODEC_H265 : TAILCORE_CODEC_H264
        } else {
            codecPref = TAILCORE_CODEC_AUTO
        }

        let box = TailCoreCallbackBox(session: self)
        let boxRef = Unmanaged.passRetained(box)

        let cStrings: [UnsafeMutablePointer<CChar>] = options.hostIPs.compactMap { strdup($0) }
        defer {
            for ptr in cStrings { free(ptr) }
        }
        let cConstPtrs: [UnsafePointer<CChar>?] = cStrings.map { UnsafePointer($0) }

        let created: OpaquePointer? = cConstPtrs.withUnsafeBufferPointer { ipsBuf in
            var cfg = tailcore_config_t()
            cfg.mode = TAILCORE_MODE_WEBRTC
            cfg.codec_pref = codecPref
            cfg.fec_mode = TAILCORE_FEC_ADAPTIVE
            cfg.net_hint = TAILCORE_NET_AUTO
            cfg.tailscale_only = (options.direct || options.allowDirectCandidates) ? 0 : 1
            cfg.min_bitrate_bps = UInt64(fixedBps ?? 300_000)
            cfg.max_bitrate_bps = UInt64(fixedBps ?? capBps)
            cfg.initial_bitrate_bps = UInt64(initialBitrateBps)
            cfg.target_fps = UInt32(max(1, options.fps))
            cfg.mtu = 1140
            cfg.pacing_burst_bytes = 0
            cfg.fec_max_overhead_pct = 30
            cfg.host_ips = ipsBuf.baseAddress
            cfg.host_ip_count = ipsBuf.count
            cfg.callbacks = tailcore_callbacks_t(
                user_data: boxRef.toOpaque(),
                on_connected: tailcoreOnConnected,
                on_disconnected: tailcoreOnDisconnected,
                on_keyframe_request: tailcoreOnKeyframeRequest,
                on_target_bitrate: tailcoreOnTargetBitrate,
                on_dc_open: tailcoreOnDCOpen,
                on_dc_message: tailcoreOnDCMessage
            )
            return tailcore_create(&cfg)
        }

        guard let handle = created else {
            box.detach()
            boxRef.release()
            throw MediaError("Failed to create TailCore Rust transport session.")
        }

        if let fixedBps {
            _ = tailcore_set_fixed_bitrate(handle, UInt64(fixedBps))
        }

        self.coreHandle = handle
        self.callbackBox = box
        self.callbackBoxPtr = boxRef
        sendLock.withLock { activeCore = handle }
        audioLock.withLock { audioCore = handle }

        var answerBuf = [CChar](repeating: 0, count: 32_768)
        let rc: Int32 = options.sdp.withCString { offerPtr in
            tailcore_negotiate_offer(handle, offerPtr, &answerBuf, answerBuf.count)
        }
        guard rc > 0 else {
            throw MediaError("TailCore failed to negotiate SDP offer (rc=\(rc)).")
        }
        let answerSDP = String(cString: answerBuf)

        var hostNatInfo: DirectNatInfo?
        if options.direct || options.allowDirectCandidates {
            var rawNat = tailcore_nat_info_t()
            if tailcore_get_nat_info(handle, &rawNat) == 0, rawNat.valid != 0, rawNat.base_port > 0 {
                let pubIP = withUnsafePointer(to: &rawNat.public_ip) { ptr -> String in
                    ptr.withMemoryRebound(to: CChar.self, capacity: 46) { String(cString: $0) }
                }
                if !pubIP.isEmpty {
                    hostNatInfo = DirectNatInfo(
                        publicIP: pubIP,
                        basePort: Int(rawNat.base_port),
                        stride: Int(rawNat.stride),
                        isSymmetric: rawNat.is_symmetric != 0
                    )
                }
            }
            for hint in options.peerPunchHints.prefix(2) {
                _ = hint.publicIP.withCString { ipPtr in
                    tailcore_start_symmetric_punch(
                        handle,
                        ipPtr,
                        UInt16(clamping: hint.basePort),
                        Int32(clamping: hint.stride),
                        hint.isSymmetric ? 1 : 0
                    )
                }
            }
        }

        var st = tailcore_stats_t()
        _ = tailcore_get_stats(handle, &st)

        let negotiatedHEVC = (st.negotiated_codec == TAILCORE_CODEC_H265)
        let resolvedProfile: CFString
        let limits: CaptureLimits
        let encName: String

        if negotiatedHEVC {
            resolvedProfile = kVTProfileLevel_HEVC_Main_AutoLevel
            encName = "VideoToolbox HEVC"
            let fmtpStr = withUnsafePointer(to: &st.negotiated_fmtp) { ptr -> String in
                ptr.withMemoryRebound(to: CChar.self, capacity: 128) { String(cString: $0) }
            }
            limits = TailRTCSession.resolveHEVCLimits(fmtp: fmtpStr, verifiedClientLevel: options.hevcLevel)
        } else {
            let profileID = withUnsafePointer(to: &st.negotiated_profile_level_id) { ptr -> String in
                ptr.withMemoryRebound(to: CChar.self, capacity: 16) { String(cString: $0).lowercased() }
            }
            (resolvedProfile, limits) = TailRTCSession.resolveH264ProfileAndLimits(profileID)
            encName = "VideoToolbox Low Latency"
        }

        bitrateLock.withLock {
            self.maxBitrateCapBps = capBps
            self.fixedBenchmarkBitrateBps = fixedBps
            self.targetBitrateBps = initialBitrateBps
            self.pendingBitrateBps = nil
        }
        encodeLock.withLock {
            self.isHEVC = negotiatedHEVC
            self.targetFps = max(1, options.fps)
            self.profileLevel = resolvedProfile
        }
        statsLock.withLock { s in
            s.encoderDisplayName = encName
        }
        keyFrameLock.withLock {
            self.pendingKeyFrame = true
        }

        try await onNegotiated?(limits)
        guard !closed else { throw MediaError("Session closed.") }

        if st.has_audio != 0 {
            enableAudioPipeline()
        }

        negotiationComplete = true
        let fireConnected = pendingConnectedCallback && connected
        pendingConnectedCallback = false
        if fireConnected {
            onConnected?()
        }

        return MediaTransportAnswerResult(sdp: answerSDP, captureLimits: limits, natInfo: hostNatInfo)
    }

    @MainActor
    func renegotiateAudio(offerSDP: String) async throws -> String? {
        guard !closed, negotiationComplete, let handle = coreHandle else {
            return nil
        }

        var answerBuf = [CChar](repeating: 0, count: 32_768)
        let rc: Int32 = offerSDP.withCString { offerPtr in
            tailcore_renegotiate_offer(handle, offerPtr, &answerBuf, answerBuf.count)
        }
        guard rc > 0 else {
            throw MediaError("TailCore failed to renegotiate audio offer (rc=\(rc)).")
        }
        let answerSDP = String(cString: answerBuf)

        var st = tailcore_stats_t()
        _ = tailcore_get_stats(handle, &st)
        if st.has_audio != 0 {
            enableAudioPipeline()
        } else {
            disableAudioPipeline()
        }

        return answerSDP
    }

    @MainActor
    func updateStream(maxBitrateMbps: Int?, updateBitrate: Bool, fps: Int?) -> Bool {
        guard !closed, negotiationComplete, let handle = coreHandle else { return false }
        var effectiveFps: UInt32 = 0
        if let fps, fps > 0 {
            encodeLock.withLock { targetFps = fps }
            effectiveFps = UInt32(fps)
        }
        var newCapBps: UInt64 = 0
        bitrateLock.withLock {
            if updateBitrate {
                let capMbps = min(max(maxBitrateMbps ?? 25, 1), 50)
                let cap = capMbps * 1_000_000
                maxBitrateCapBps = cap
                if targetBitrateBps > cap {
                    targetBitrateBps = cap
                    pendingBitrateBps = cap
                }
                if fixedBenchmarkBitrateBps == nil {
                    newCapBps = UInt64(cap)
                }
            }
        }
        _ = tailcore_update_stream(handle, newCapBps, effectiveFps, TAILCORE_NET_AUTO)
        return true
    }

    @MainActor
    @discardableResult
    func sendDataChannelText(_ text: String) -> Bool {
        sendDataChannelData(Data(text.utf8), unreliable: false, isBinary: false)
    }

    @MainActor
    @discardableResult
    func sendDataChannelData(_ data: Data, unreliable: Bool, isBinary: Bool) -> Bool {
        guard !closed, let handle = coreHandle else { return false }
        let kind: tailcore_dc_kind_t = unreliable ? TAILCORE_DC_UNRELIABLE : TAILCORE_DC_RELIABLE
        let binFlag: Int32 = isBinary ? 1 : 0
        if data.isEmpty {
            return tailcore_send_dc(handle, kind, nil, 0, binFlag) == 0
        }
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return false
            }
            return tailcore_send_dc(handle, kind, base, raw.count, binFlag) == 0
        }
    }

    private func encoderSnapshot() -> (width: Int, height: Int, frames: Int, keyframes: Int, fps: Double, totalEncodeSec: Double, avgEncodeMs: Double, name: String) {
        statsLock.withLock { s in
            let elapsedSec = s.lastFrameUptimeNs > s.firstFrameUptimeNs
                ? Double(s.lastFrameUptimeNs - s.firstFrameUptimeNs) / 1_000_000_000.0
                : 0.0
            let avgFps = elapsedSec > 0.05 ? Double(s.framesEncoded) / elapsedSec : 0.0
            let totalEncodeSec = Double(s.totalEncodeNs) / 1_000_000_000.0
            let avgEncodeMs = s.framesEncoded > 0
                ? (Double(s.totalEncodeNs) / 1_000_000.0) / Double(s.framesEncoded)
                : 0.0
            return (s.width, s.height, s.framesEncoded, s.keyframesSent, avgFps, totalEncodeSec, avgEncodeMs, s.encoderDisplayName)
        }
    }

    @MainActor
    func snapshot() async -> MediaTransportSessionSnapshot {
        guard !closed, let handle = coreHandle else {
            return MediaTransportSessionSnapshot(
                connectionState: "closed",
                iceState: "closed",
                encoder: nil,
                width: nil,
                height: nil,
                framesEncoded: nil,
                fps: nil
            )
        }
        var st = tailcore_stats_t()
        _ = tailcore_get_stats(handle, &st)
        if st.rtt_ms > 0 {
            keyFrameLock.withLock { cachedRttMs = st.rtt_ms }
        }
        let enc = encoderSnapshot()
        return MediaTransportSessionSnapshot(
            connectionState: st.connected != 0 ? "connected" : "connecting",
            iceState: st.connected != 0 ? "connected" : "checking",
            encoder: enc.name,
            width: enc.width > 0 ? enc.width : nil,
            height: enc.height > 0 ? enc.height : nil,
            framesEncoded: enc.frames,
            fps: enc.fps
        )
    }

    @MainActor
    func stats(includeExtended: Bool) async -> [String: Any] {
        guard !closed, let handle = coreHandle else { return [:] }
        var st = tailcore_stats_t()
        _ = tailcore_get_stats(handle, &st)
        if st.rtt_ms > 0 {
            keyFrameLock.withLock { cachedRttMs = st.rtt_ms }
        }
        let enc = encoderSnapshot()
        let currentTargetBps = bitrateLock.withLock { targetBitrateBps }

        var result: [String: Any] = [
            "encoderImplementation": enc.name,
            "powerEfficientEncoder": true,
            "framesPerSecond": enc.fps,
            "frameWidth": enc.width,
            "frameHeight": enc.height,
            "framesEncoded": enc.frames,
            "totalEncodeTime": enc.totalEncodeSec,
            "avgEncodeMs": enc.avgEncodeMs,
            "qualityLimitationReason": "none",
            "transportBackend": "tailcore",
            "fecOverheadPct": Int(st.fec_overhead_pct),
            "fecPacketsSent": Int(st.fec_packets_sent)
        ]
        if includeExtended {
            result["framesSent"] = enc.frames
            result["keyFramesEncoded"] = enc.keyframes
            result["packetsSent"] = Int(st.video_packets_sent)
            result["bytesSent"] = Int(st.video_bytes_sent)
            result["pliCount"] = Int(st.pli_count)
            result["nackCount"] = Int(st.nack_count)
            result["retransmittedPacketsSent"] = Int(st.rtx_packets_sent)
            result["retransmittedBytesSent"] = Int(st.retransmitted_bytes_sent)
            result["currentRoundTripTime"] = st.rtt_ms / 1000.0
            result["availableOutgoingBitrate"] = Double(st.available_outgoing_bitrate_bps)
            result["targetBitrate"] = Int(st.target_bitrate_bps > 0 ? st.target_bitrate_bps : UInt64(currentTargetBps))
            result["pacingBitrate"] = Int(st.pacing_bitrate_bps)
            result["framesDroppedPacer"] = Int(st.frames_dropped_pacer)
            result["pacerQueueDepth"] = Int(st.pacer_queue_depth)
            if st.has_audio != 0 || st.audio_packets_sent > 0 {
                result["audioPacketsSent"] = Int(st.audio_packets_sent)
                result["audioBytesSent"] = Int(st.audio_bytes_sent)
            }
        }
        return result
    }

    @MainActor
    func close() {
        guard !closed else { return }
        closed = true
        endPacerSessionIfNeeded()
        connected = false
        pendingConnectedCallback = false
        disableAudioPipeline()

        audioLock.withLock { audioCore = nil }
        let enc = encodeLock.withLock { () -> OwnedTailCoreVTEncoder? in
            isClosed = true
            let e = vtEncoder
            vtEncoder = nil
            return e
        }
        enc?.invalidateAndRelease()

        sendLock.withLock { activeCore = nil }
        let handle = coreHandle
        coreHandle = nil
        callbackBox?.detach()
        keyFrameLock.withLock {
            _onFrameDropped = nil
            _onKeyframeRequest = nil
        }
        if let handle {
            tailcore_destroy(handle)
        }
        if let ptr = callbackBoxPtr {
            callbackBoxPtr = nil
            callbackBox = nil
            ptr.release()
        }
    }

    // MARK: - Video Encoding & Submission

    func setPostStopSettle(_ active: Bool) {
        encodeLock.withLock { isPostStopSettle = active }
    }

    private func applyBitrateProperties(
        _ vtSession: VTCompressionSession,
        bps: Int,
        isFixed: Bool = false,
        isSettle: Bool = false,
        isKeyFrame: Bool = false,
        pixels: Int = 0,
        lowLatency: Bool
    ) {
        let effectiveBps: Int
        if isFixed {
            effectiveBps = bps
        } else if isSettle && !isKeyFrame {
            let floorBps: Int
            if pixels > 2560 * 1440 {
                floorBps = 5_000_000
            } else if pixels > 1920 * 1080 {
                floorBps = 3_500_000
            } else {
                floorBps = 2_500_000
            }
            let capBps = bitrateLock.withLock { maxBitrateCapBps }
            effectiveBps = min(capBps, max(bps, floorBps))
        } else if isSettle {
            effectiveBps = bps
        } else {
            effectiveBps = Int(Double(bps) * 0.80)
        }
        let clamped = max(300_000, effectiveBps)
        _ = VTSessionSetProperty(
            vtSession,
            key: kVTCompressionPropertyKey_AverageBitRate,
            value: NSNumber(value: clamped)
        )
        if !lowLatency {
            let windowSec = 0.5
            let burstMultiplier = isSettle ? 2.0 : 1.50
            let bytesLimit = max(30_000, Int(Double(clamped) / 8.0 * burstMultiplier * windowSec))
            let dataRateLimits: [NSNumber] = [NSNumber(value: bytesLimit), NSNumber(value: windowSec)]
            _ = VTSessionSetProperty(
                vtSession,
                key: kVTCompressionPropertyKey_DataRateLimits,
                value: dataRateLimits as CFArray
            )
        }
    }

    private func ensureEncoderLocked(
        width: Int32,
        height: Int32
    ) -> (session: VTCompressionSession?, oldEncoder: OwnedTailCoreVTEncoder?, lowLatency: Bool) {
        if let vtEncoder, vtWidth == width, vtHeight == height {
            return (vtEncoder.session, nil, vtEncoder.isLowLatencyRateControl)
        }
        let oldEncoder = vtEncoder
        vtEncoder = nil
        vtWidth = 0
        vtHeight = 0

        let codecType: CMVideoCodecType = isHEVC ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        let is4K = Int(width) * Int(height) > 2560 * 1440
        let useLowLatencyRateControl = !isHEVC
        let lowLatencySpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true
        ]
        let fallbackSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true
        ]
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]

        let encBox = TailCoreCallbackBox(session: self)
        let encBoxRef = Unmanaged.passRetained(encBox)
        let refcon = encBoxRef.toOpaque()
        var newSession: VTCompressionSession?
        var lowLatencyRateControl = useLowLatencyRateControl
        var status: OSStatus = -1
        if useLowLatencyRateControl {
            status = VTCompressionSessionCreate(
                allocator: nil,
                width: width,
                height: height,
                codecType: codecType,
                encoderSpecification: lowLatencySpec as CFDictionary,
                imageBufferAttributes: attrs as CFDictionary,
                compressedDataAllocator: nil,
                outputCallback: tailcoreVTOutputCallback,
                refcon: refcon,
                compressionSessionOut: &newSession
            )
        }
        if status != noErr || newSession == nil {
            lowLatencyRateControl = false
            newSession = nil
            status = VTCompressionSessionCreate(
                allocator: nil,
                width: width,
                height: height,
                codecType: codecType,
                encoderSpecification: fallbackSpec as CFDictionary,
                imageBufferAttributes: attrs as CFDictionary,
                compressedDataAllocator: nil,
                outputCallback: tailcoreVTOutputCallback,
                refcon: refcon,
                compressionSessionOut: &newSession
            )
        }
        if status != noErr || newSession == nil {
            lowLatencyRateControl = false
            newSession = nil
            status = VTCompressionSessionCreate(
                allocator: nil,
                width: width,
                height: height,
                codecType: codecType,
                encoderSpecification: nil,
                imageBufferAttributes: attrs as CFDictionary,
                compressedDataAllocator: nil,
                outputCallback: tailcoreVTOutputCallback,
                refcon: refcon,
                compressionSessionOut: &newSession
            )
        }
        guard status == noErr, let created = newSession else {
            fputs("[TailCore] VTCompressionSessionCreate failed status=\(status) \(width)x\(height)\n", stderr)
            encBox.detach()
            encBoxRef.release()
            return (nil, oldEncoder, false)
        }

        let initExpectedFps = max(1, targetFps)
        let coreProps: [(CFString, CFTypeRef)] = [
            (kVTCompressionPropertyKey_RealTime, kCFBooleanTrue),
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
            (kVTCompressionPropertyKey_ProfileLevel, profileLevel),
            (kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2),
            (kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2),
            (kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
            (kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: initExpectedFps)),
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: 7200)),
            (kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 240))
        ]
        for (key, value) in coreProps {
            _ = VTSessionSetProperty(created, key: key, value: value)
        }
        let (initBps, initFixed) = bitrateLock.withLock { (targetBitrateBps, fixedBenchmarkBitrateBps != nil) }
        applyBitrateProperties(created, bps: initBps, isFixed: initFixed, lowLatency: lowLatencyRateControl)

        let maxDelayCount = (isHEVC && is4K) ? 1 : 0
        var optionalProps: [(CFString, CFTypeRef)] = [
            (kVTCompressionPropertyKey_MaxFrameDelayCount, NSNumber(value: maxDelayCount)),
            (kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)
        ]
        if #available(macOS 12.0, *) {
            optionalProps.append((kVTCompressionPropertyKey_MaxAllowedFrameQP, NSNumber(value: 51)))
        }
        for (key, value) in optionalProps {
            _ = VTSessionSetProperty(created, key: key, value: value)
        }

        VTCompressionSessionPrepareToEncodeFrames(created)

        vtEncoder = OwnedTailCoreVTEncoder(
            session: created,
            callbackBox: encBox,
            callbackBoxRef: encBoxRef,
            isLowLatencyRateControl: lowLatencyRateControl
        )
        vtWidth = width
        vtHeight = height
        lastEncodeTimestampNs = 0
        appliedExpectedFps = initExpectedFps
        appliedSettleActive = false
        statsLock.withLock { s in
            s.width = Int(width)
            s.height = Int(height)
        }
        return (created, oldEncoder, lowLatencyRateControl)
    }

    func pushVideoFrame(_ pixelBuffer: CVPixelBuffer, timestampNs: Int64, forceKeyFrame: Bool) {
        let width = Int32(CVPixelBufferGetWidth(pixelBuffer))
        let height = Int32(CVPixelBufferGetHeight(pixelBuffer))
        guard width > 0, height > 0 else { return }

        let (session, oldEncoder, lowLatency, shouldForceKF, frameDurationNs, expectedFpsUpdate, settleActive): (VTCompressionSession?, OwnedTailCoreVTEncoder?, Bool, Bool, Int64, Int?, Bool) = encodeLock.withLock {
            guard !isClosed else { return (nil, nil, false, false, 0, nil, false) }
            let (enc, old, isLL) = ensureEncoderLocked(width: width, height: height)
            let (kf, kfDropped): (Bool, Bool) = keyFrameLock.withLock {
                let r = forceKeyFrame || pendingKeyFrame
                pendingKeyFrame = false
                return (r, keyFrameDropCount > 0)
            }
            guard enc != nil else { return (nil, old, false, kf, 0, nil, false) }

            let settleMode = isPostStopSettle && !kf
            let encFps = max(1, targetFps)
            let minDeltaNs = Int64(1_000_000_000 / encFps)
            let maxDeltaNs = settleMode ? max(minDeltaNs, 250_000_000) : minDeltaNs * 2
            let clampedDeltaNs: Int64
            if lastEncodeTimestampNs > 0 && timestampNs > lastEncodeTimestampNs {
                clampedDeltaNs = min(max(timestampNs - lastEncodeTimestampNs, minDeltaNs), maxDeltaNs)
            } else {
                clampedDeltaNs = minDeltaNs
            }
            if timestampNs > lastEncodeTimestampNs {
                lastEncodeTimestampNs = timestampNs
            }
            let desiredExpectedFps: Int
            let settleActiveResult: Bool
            if settleMode {
                desiredExpectedFps = min(encFps, 12)
                settleActiveResult = true
            } else if kf {
                let currentBps = bitrateLock.withLock { targetBitrateBps }
                if isPostStopSettle || kfDropped || currentBps < 1_500_000 {
                    desiredExpectedFps = min(encFps, currentBps < 2_000_000 ? 6 : 12)
                    settleActiveResult = true
                } else {
                    desiredExpectedFps = encFps
                    settleActiveResult = false
                }
            } else {
                desiredExpectedFps = encFps
                settleActiveResult = false
            }
            let fpsUpdate: Int? = (desiredExpectedFps != appliedExpectedFps) ? desiredExpectedFps : nil
            if let fpsUpdate { appliedExpectedFps = fpsUpdate }
            if fpsUpdate != nil || settleActiveResult != appliedSettleActive {
                appliedSettleActive = settleActiveResult
                bitrateLock.withLock {
                    if fixedBenchmarkBitrateBps == nil && pendingBitrateBps == nil {
                        pendingBitrateBps = targetBitrateBps
                    }
                }
            }
            return (enc, old, isLL, kf, clampedDeltaNs, fpsUpdate, settleActiveResult)
        }
        oldEncoder?.invalidateAndRelease()
        guard let session else { return }

        if let expectedFpsUpdate {
            _ = VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_ExpectedFrameRate,
                value: NSNumber(value: expectedFpsUpdate)
            )
        }

        let (pendingBps, isFixed): (Int?, Bool) = bitrateLock.withLock {
            let v = pendingBitrateBps
            pendingBitrateBps = nil
            return (v, fixedBenchmarkBitrateBps != nil)
        }
        if let pendingBps {
            applyBitrateProperties(
                session,
                bps: pendingBps,
                isFixed: isFixed,
                isSettle: settleActive,
                isKeyFrame: shouldForceKF,
                pixels: Int(width) * Int(height),
                lowLatency: lowLatency
            )
        }

        let pts = CMTime(value: timestampNs, timescale: 1_000_000_000)
        let dur = CMTime(value: frameDurationNs, timescale: 1_000_000_000)
        let encodeStartUs = DispatchTime.now().uptimeNanoseconds / 1_000
        let refconBits = (encodeStartUs << 1) | (shouldForceKF ? 1 : 0)
        let sourceRefCon = UnsafeMutableRawPointer(bitPattern: UInt(truncatingIfNeeded: refconBits))
        var infoFlags = VTEncodeInfoFlags()
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: dur,
            frameProperties: shouldForceKF ? Self.forceKeyFrameProps : nil,
            sourceFrameRefcon: sourceRefCon,
            infoFlagsOut: &infoFlags
        )
        if status != noErr {
            armKeyFrame()
        }
    }

    fileprivate func handleEncodedSample(_ sample: CMSampleBuffer, rtpTs90k: UInt32, encodeDurationNs: UInt64) {
        guard let block = CMSampleBufferGetDataBuffer(sample),
              let format = CMSampleBufferGetFormatDescription(sample) else { return }

        let isKeyframe: Bool = {
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false),
                  CFArrayGetCount(attachments) > 0,
                  let dictPtr = CFArrayGetValueAtIndex(attachments, 0) else {
                return true
            }
            let dict = Unmanaged<CFDictionary>.fromOpaque(dictPtr).takeUnretainedValue()
            let keyPtr = Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque()
            guard let valPtr = CFDictionaryGetValue(dict, keyPtr) else { return true }
            let cfBool = Unmanaged<CFBoolean>.fromOpaque(valPtr).takeUnretainedValue()
            return !CFBooleanGetValue(cfBool)
        }()

        let sampleIsHEVC = CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC

        var vpsPtr: UnsafePointer<UInt8>? = nil
        var vpsLen = 0
        var spsPtr: UnsafePointer<UInt8>? = nil
        var spsLen = 0
        var ppsPtr: UnsafePointer<UInt8>? = nil
        var ppsLen = 0

        if isKeyframe {
            if sampleIsHEVC {
                var paramCount = 0
                _ = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    format, parameterSetIndex: 0,
                    parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                    parameterSetCountOut: &paramCount, nalUnitHeaderLengthOut: nil
                )
                for idx in 0..<min(paramCount, 8) {
                    var p: UnsafePointer<UInt8>? = nil
                    var l = 0
                    if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                        format, parameterSetIndex: idx,
                        parameterSetPointerOut: &p, parameterSetSizeOut: &l,
                        parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                    ) == noErr, let p, l >= 2 {
                        let nalType = (p[0] >> 1) & 0x3F
                        if nalType == 32 && vpsPtr == nil { vpsPtr = p; vpsLen = l }
                        else if nalType == 33 && spsPtr == nil { spsPtr = p; spsLen = l }
                        else if nalType == 34 && ppsPtr == nil { ppsPtr = p; ppsLen = l }
                    }
                }
            } else {
                _ = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: 0,
                    parameterSetPointerOut: &spsPtr, parameterSetSizeOut: &spsLen,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                )
                _ = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: 1,
                    parameterSetPointerOut: &ppsPtr, parameterSetSizeOut: &ppsLen,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                )
            }
        }

        var lengthAtOffset = 0
        var totalLen = 0
        var dataPtr: UnsafeMutablePointer<CChar>? = nil
        let ptrStatus = CMBlockBufferGetDataPointer(
            block, atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLen,
            dataPointerOut: &dataPtr
        )
        let isContiguous = (ptrStatus == kCMBlockBufferNoErr && dataPtr != nil && lengthAtOffset == totalLen && totalLen > 0)
        if !isContiguous {
            totalLen = CMBlockBufferGetDataLength(block)
            guard totalLen > 0 else { return }
        }

        let nowNs = DispatchTime.now().uptimeNanoseconds
        let sentOK: Bool = sendLock.withLock {
            guard let handle = activeCore else { return false }
            var frame = tailcore_video_frame_t()
            frame.len = totalLen
            frame.vps = vpsPtr
            frame.vps_len = vpsLen
            frame.sps = spsPtr
            frame.sps_len = spsLen
            frame.pps = ppsPtr
            frame.pps_len = ppsLen
            frame.rtp_timestamp = rtpTs90k
            frame.capture_time_us = nowNs / 1_000
            frame.is_keyframe = isKeyframe ? 1 : 0
            frame.is_avcc = 1
            frame.codec = sampleIsHEVC ? TAILCORE_CODEC_H265 : TAILCORE_CODEC_H264

            let rc: Int32
            if isContiguous, let dataPtr {
                rc = dataPtr.withMemoryRebound(to: UInt8.self, capacity: totalLen) { u8Ptr in
                    frame.data = UnsafePointer(u8Ptr)
                    return tailcore_send_video(handle, &frame)
                }
            } else {
                if contiguousScratch.count < totalLen {
                    contiguousScratch = [UInt8](repeating: 0, count: totalLen)
                }
                let copyStatus = contiguousScratch.withUnsafeMutableBytes { dst in
                    CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: totalLen, destination: dst.baseAddress!)
                }
                guard copyStatus == kCMBlockBufferNoErr else { return false }
                rc = contiguousScratch.withUnsafeBufferPointer { buf in
                    frame.data = buf.baseAddress
                    return tailcore_send_video(handle, &frame)
                }
            }
            return rc == 0
        }

        if sentOK {
            if isKeyframe {
                keyFrameLock.withLock { keyFrameDropCount = 0 }
            }
            statsLock.withLock { s in
                if s.firstFrameUptimeNs == 0 { s.firstFrameUptimeNs = nowNs }
                s.lastFrameUptimeNs = nowNs
                s.totalEncodeNs &+= encodeDurationNs
                s.framesEncoded += 1
                if isKeyframe { s.keyframesSent += 1 }
            }
        }
    }

    // MARK: - Audio Pipeline

    private static func samples48k(forNanoseconds ns: UInt64) -> UInt32 {
        let wholeMs = ns / 1_000_000
        let remNs = ns % 1_000_000
        return UInt32(truncatingIfNeeded: (wholeMs &* 48) &+ ((remNs &* 48) / 1_000_000))
    }

    @MainActor
    private func enableAudioPipeline() {
        audioLock.withLock {
            if opusEncoder == nil {
                if lastAudioHostTimeNs != 0 {
                    let nowNs = DispatchTime.now().uptimeNanoseconds
                    if nowNs > lastAudioHostTimeNs {
                        audioRtpTimestamp &+= Self.samples48k(forNanoseconds: nowNs - lastAudioHostTimeNs)
                        lastAudioHostTimeNs = nowNs
                    }
                }
                opusEncoder = AudioToolboxOpusEncoder()
            }
        }
        hasAudio = true
        guard useSystemAudioCapture, systemAudioCaptureTask == nil else { return }
        let output = TailRTCSystemAudioOutput { [weak self] pcm in
            self?.pushAudioPCM(pcm, hostTime: 0)
        }
        systemAudioOutput = output
        systemAudioCaptureTask = Task { @MainActor [weak self] in
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard let self, !self.closed, self.hasAudio, let display = content.displays.first else { return }
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let cfg = SCStreamConfiguration()
                cfg.capturesAudio = true
                cfg.excludesCurrentProcessAudio = true
                cfg.sampleRate = 48_000
                cfg.channelCount = 2
                cfg.width = 2
                cfg.height = 2
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
                let stream = SCStream(filter: filter, configuration: cfg, delegate: nil)
                try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: output.queue)
                try await stream.startCapture()
                if self.closed || !self.hasAudio {
                    try? await stream.stopCapture()
                    return
                }
                self.systemAudioStream = stream
            } catch {
                // System audio capture unavailable (e.g. headless test); external pushAudioPCM still works.
            }
        }
    }

    @MainActor
    private func disableAudioPipeline() {
        hasAudio = false
        systemAudioCaptureTask?.cancel()
        systemAudioCaptureTask = nil
        let stream = systemAudioStream
        systemAudioStream = nil
        systemAudioOutput = nil
        if let stream {
            Task { try? await stream.stopCapture() }
        }
        audioLock.withLock {
            opusEncoder = nil
        }
    }

    func pushAudioPCM(_ interleavedInt16: UnsafeBufferPointer<Int16>, hostTime _: UInt64) {
        audioLock.withLock {
            guard let enc = opusEncoder, let handle = audioCore else { return }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if lastAudioHostTimeNs == 0 {
                lastAudioHostTimeNs = nowNs
            }
            enc.pushPCM(interleavedInt16) { opusPtr, opusLen in
                let ts = self.audioRtpTimestamp
                self.audioRtpTimestamp &+= UInt32(AudioToolboxOpusEncoder.frameCountPerPacket)
                self.lastAudioHostTimeNs = nowNs
                _ = tailcore_send_audio(handle, opusPtr, opusLen, ts)
            }
        }
    }
}
