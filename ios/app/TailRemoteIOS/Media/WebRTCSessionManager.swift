import AVFoundation
import CoreGraphics
import Foundation
import WebRTC

/// Manages Google official libwebrtc (`WebRTC.xcframework`) PeerConnection, dual DataChannels
/// (`input` reliable + `mouse` unreliable), VideoToolbox HEVC/H.264 decoding, zero-copy
/// `AVSampleBufferDisplayLayer` rendering, playback-only RemoteIO Opus audio, and live stats.
final class WebRTCSessionManager: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate {
    private static let sharedAudioDevice = PlaybackOnlyAudioDevice()

    private static let sharedFactory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        let factory = RTCPeerConnectionFactory(
            encoderFactory: nil,
            decoderFactory: TailRemoteVideoDecoderFactory(),
            audioDevice: sharedAudioDevice
        )
        let opts = RTCPeerConnectionFactoryOptions()
        opts.ignoreLoopbackNetworkAdapter = false
        opts.ignoreVPNNetworkAdapter = false
        factory.setOptions(opts)
        return factory
    }()

    let videoRenderer = PixelBufferVideoRenderer()

    var onStateChanged: ((SessionStateEvent) -> Void)?
    var onStatsUpdated: ((SessionStats) -> Void)?
    var onControlEvent: ((String) -> Void)?
    var onVideoSizeChanged: ((CGSize) -> Void)?
    var onFirstFrameRendered: (() -> Void)?
    /// Fired when connected media stops decoding frames (`isHardStall == false` at 5s -> rebind/keyframe,
    /// `isHardStall == true` at 10s -> clean reconnect).
    var onMediaStalled: ((Bool) -> Void)?
    var onLog: ((String) -> Void)?

    private let lock = NSLock()
    private var peer: RTCPeerConnection?
    private var inputDC: RTCDataChannel?
    private var mouseDC: RTCDataChannel?
    private var remoteVideoTrack: RTCVideoTrack?
    private var remoteAudioTrack: RTCAudioTrack?

    private var activeSessionID: String = ""
    private var negotiatedCodec: String = ""
    private var audioMuted: Bool = false
    private var pointerSeq: UInt32 = 0
    private var videoReadySent: Bool = false

    private var gatheringComplete = false
    private var gatherWaiters: [CheckedContinuation<Void, Never>] = []
    private var isRestartingICE = false
    private var statsTask: Task<Void, Never>?

    // Rolling deltas for 1-second FPS / bitrate computation from RTCStatisticsReport
    private var prevBytesReceived: UInt64 = 0
    private var prevFramesDecoded: UInt64 = 0
    private var prevRenderedFrames: UInt64 = 0
    private var prevStatsTimestamp: TimeInterval = 0
    private var prevJitterDelaySum: Double = 0
    private var prevJitterEmittedCount: UInt64 = 0
    private var statsTickCount: Int = 0
    private var consecutiveStallTicks: Int = 0

    override init() {
        super.init()
        videoRenderer.onVideoSizeChanged = { [weak self] size in
            self?.onVideoSizeChanged?(size)
        }
        videoRenderer.onFirstFrameRendered = { [weak self] in
            guard let self else { return }
            let shouldSendReady: Bool = self.lock.withLock {
                if self.videoReadySent { return false }
                self.videoReadySent = true
                return true
            }
            if shouldSendReady {
                self.sendControlText("video-ready")
            }
            self.onFirstFrameRendered?()
        }
        videoRenderer.onLog = { [weak self] line in
            self?.onLog?(line)
        }
    }

    var displayLayer: AVSampleBufferDisplayLayer {
        videoRenderer.displayLayer
    }

    func setAudioMuted(_ muted: Bool) {
        let track: RTCAudioTrack? = lock.withLock {
            audioMuted = muted
            return remoteAudioTrack
        }
        track?.isEnabled = !muted
    }

    // MARK: - Session Connect & Disconnect

    func connect(
        preferredCodec: String,
        audioEnabled: Bool,
        negotiateOffer: @escaping (_ localOfferSDP: String) async throws -> NegotiateOfferResponse,
        fetchRelayStats: @escaping () async -> RelayStatsPayload?
    ) async throws {
        disconnect()

        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.tcpCandidatePolicy = .disabled
        config.bundlePolicy = .maxBundle
        config.rtcpMuxPolicy = .require
        config.continualGatheringPolicy = .gatherOnce
        config.iceServers = []

        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = Self.sharedFactory.peerConnection(with: config, constraints: constraints, delegate: self) else {
            throw NSError(domain: "WebRTCSessionManager", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to create RTCPeerConnection"
            ])
        }

        // Create TailRemote's two DataChannels: reliable ordered "input" and unordered unreliable "mouse".
        let inputCfg = RTCDataChannelConfiguration()
        inputCfg.isOrdered = true
        guard let inDC = pc.dataChannel(forLabel: "input", configuration: inputCfg) else {
            pc.close()
            throw NSError(domain: "WebRTCSessionManager", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Failed to create input DataChannel"
            ])
        }
        inDC.delegate = self

        let mouseCfg = RTCDataChannelConfiguration()
        mouseCfg.isOrdered = false
        mouseCfg.maxRetransmits = 0
        guard let mDC = pc.dataChannel(forLabel: "mouse", configuration: mouseCfg) else {
            pc.close()
            throw NSError(domain: "WebRTCSessionManager", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "Failed to create mouse DataChannel"
            ])
        }
        mDC.delegate = self

        // Video recvonly transceiver with codec preference ordering (keeping RTX / RED / ULPFEC / FlexFEC).
        let videoInit = RTCRtpTransceiverInit()
        videoInit.direction = .recvOnly
        guard let videoTransceiver = pc.addTransceiver(of: .video, init: videoInit) else {
            pc.close()
            throw NSError(domain: "WebRTCSessionManager", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "Failed to add video transceiver"
            ])
        }
        applyVideoCodecPreferences(transceiver: videoTransceiver, preferredCodec: preferredCodec)

        if audioEnabled {
            let audioInit = RTCRtpTransceiverInit()
            audioInit.direction = .recvOnly
            _ = pc.addTransceiver(of: .audio, init: audioInit)
        }

        videoRenderer.reset()
        lock.withLock {
            self.peer = pc
            self.inputDC = inDC
            self.mouseDC = mDC
            self.remoteVideoTrack = nil
            self.remoteAudioTrack = nil
            self.activeSessionID = ""
            self.negotiatedCodec = ""
            self.audioMuted = !audioEnabled
            self.videoReadySent = false
            self.gatheringComplete = false
            self.isRestartingICE = false
            self.prevBytesReceived = 0
            self.prevFramesDecoded = 0
            self.prevRenderedFrames = 0
            self.prevStatsTimestamp = 0
            self.prevJitterDelaySum = 0
            self.prevJitterEmittedCount = 0
            self.statsTickCount = 0
            self.consecutiveStallTicks = 0
        }

        let offer = try await pc.offer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        try await pc.setLocalDescription(offer)
        await waitForICEGathering(peer: pc, timeoutSeconds: 2.0)

        guard let localSDP = pc.localDescription?.sdp, !localSDP.isEmpty else {
            disconnect()
            throw NSError(domain: "WebRTCSessionManager", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "Missing local offer SDP after ICE gathering"
            ])
        }

        let answerResp: NegotiateOfferResponse
        do {
            answerResp = try await negotiateOffer(localSDP)
        } catch {
            disconnect()
            throw error
        }

        // Guard against caller disconnecting while HTTP /api/offer was in flight.
        let stillCurrent: Bool = lock.withLock {
            guard self.peer === pc else { return false }
            self.activeSessionID = answerResp.sessionID
            self.negotiatedCodec = answerResp.codec
            return true
        }
        guard stillCurrent else { return }

        let remoteDesc = RTCSessionDescription(type: .answer, sdp: answerResp.answerSDP)
        do {
            try await pc.setRemoteDescription(remoteDesc)
        } catch {
            disconnect()
            throw error
        }

        onLog?("[webrtc] libwebrtc SDP applied (codec=\(answerResp.codec), relay=127.0.0.1:\(answerResp.relayLocalPort) <-> \(answerResp.remoteCandidate))")
        startStatsLoop(for: pc, fetchRelayStats: fetchRelayStats)
    }

    func disconnect() {
        let (oldPeer, oldInDC, oldMouseDC, oldTrack, waiters, oldStatsTask): (
            RTCPeerConnection?,
            RTCDataChannel?,
            RTCDataChannel?,
            RTCVideoTrack?,
            [CheckedContinuation<Void, Never>],
            Task<Void, Never>?
        ) = lock.withLock {
            let p = peer
            let inDC = inputDC
            let mDC = mouseDC
            let tr = remoteVideoTrack
            let w = gatherWaiters
            let st = statsTask
            peer = nil
            inputDC = nil
            mouseDC = nil
            remoteVideoTrack = nil
            remoteAudioTrack = nil
            activeSessionID = ""
            negotiatedCodec = ""
            videoReadySent = false
            gatheringComplete = true
            isRestartingICE = false
            gatherWaiters.removeAll()
            statsTask = nil
            return (p, inDC, mDC, tr, w, st)
        }

        oldStatsTask?.cancel()
        for w in waiters { w.resume() }

        oldTrack?.remove(videoRenderer)
        oldInDC?.delegate = nil
        oldInDC?.close()
        oldMouseDC?.delegate = nil
        oldMouseDC?.close()
        oldPeer?.delegate = nil
        oldPeer?.close()
        videoRenderer.reset()
    }

    func recoverFromBackground() {
        videoRenderer.recoverFromBackground()
        let muted = lock.withLock { audioMuted }
        if !muted {
            Self.sharedAudioDevice.recoverFromBackground()
        }
        requestKeyframe()
    }

    /// Triggers an in-place WebRTC ICE restart without tearing down the session or video renderer.
    func restartICE(
        renegotiateOffer: @escaping (_ localOfferSDP: String) async throws -> String
    ) async throws {
        let activePC: RTCPeerConnection? = lock.withLock {
            guard !isRestartingICE, let pc = peer else { return nil }
            isRestartingICE = true
            gatheringComplete = false
            return pc
        }
        guard let pc = activePC else { return }
        defer {
            lock.withLock {
                if self.peer === pc {
                    self.isRestartingICE = false
                }
            }
        }

        let constraints = RTCMediaConstraints(
            mandatoryConstraints: ["IceRestart": "true"],
            optionalConstraints: nil
        )
        let offer = try await pc.offer(for: constraints)
        try await pc.setLocalDescription(offer)
        await waitForICEGathering(peer: pc, timeoutSeconds: 1.2, ignoreAlreadyComplete: true)

        guard let localSDP = pc.localDescription?.sdp, !localSDP.isEmpty else {
            throw NSError(domain: "WebRTCSessionManager", code: 6, userInfo: [
                NSLocalizedDescriptionKey: "Missing local ICE restart offer SDP"
            ])
        }

        let answerSDP = try await renegotiateOffer(localSDP)
        let stillCurrent = lock.withLock { self.peer === pc }
        guard stillCurrent else { return }

        try await pc.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: answerSDP))
        lock.withLock {
            if self.peer === pc {
                self.consecutiveStallTicks = 0
            }
        }
        requestKeyframe()
        onLog?("[webrtc] mid-session ICE restart completed without session teardown")
    }

    // MARK: - Low-Latency Input & Control Forwarding (Zero CGO)

    func requestKeyframe() {
        sendControlText("request-keyframe")
    }

    func sendMouseMove(x: Double, y: Double, modifiers: UInt8, dragging: Bool) {
        let (dc, seq): (RTCDataChannel?, UInt32) = lock.withLock {
            pointerSeq &+= 1
            if pointerSeq == 0 { pointerSeq = 1 }
            let target: RTCDataChannel?
            if dragging || mouseDC == nil || mouseDC?.readyState != .open {
                target = inputDC
            } else {
                target = mouseDC
            }
            return (target, pointerSeq)
        }
        guard let dc, dc.readyState == .open else { return }
        let frame = InputBinaryEncoder.encodeMouseMove(x: x, y: y, modifiers: modifiers, seq: seq)
        _ = dc.sendData(RTCDataBuffer(data: frame, isBinary: true))
    }

    func sendMouseButton(down: Bool, button: UInt8, x: Double, y: Double, modifiers: UInt8) {
        let (dc, seq): (RTCDataChannel?, UInt32) = lock.withLock {
            pointerSeq &+= 1
            if pointerSeq == 0 { pointerSeq = 1 }
            return (inputDC, pointerSeq)
        }
        guard let dc, dc.readyState == .open else { return }
        let frame = InputBinaryEncoder.encodeMouseButton(down: down, button: button, x: x, y: y, modifiers: modifiers, seq: seq)
        _ = dc.sendData(RTCDataBuffer(data: frame, isBinary: true))
    }

    func sendWheel(x: Double, y: Double, dx: Float, dy: Float, isPixel: Bool, hasCoords: Bool, modifiers: UInt8) {
        let dc = lock.withLock { inputDC }
        guard let dc, dc.readyState == .open else { return }
        let frame = InputBinaryEncoder.encodeWheel(
            x: x, y: y, dx: dx, dy: dy, isPixel: isPixel, hasCoords: hasCoords, modifiers: modifiers
        )
        _ = dc.sendData(RTCDataBuffer(data: frame, isBinary: true))
    }

    func sendKey(down: Bool, code: String, modifiers: UInt8, isRepeat: Bool) {
        let dc = lock.withLock { inputDC }
        guard let dc, dc.readyState == .open,
              let frame = InputBinaryEncoder.encodeKey(down: down, code: code, modifiers: modifiers, isRepeat: isRepeat) else {
            return
        }
        _ = dc.sendData(RTCDataBuffer(data: frame, isBinary: true))
    }

    func sendText(_ text: String) {
        guard !text.isEmpty, let json = InputBinaryEncoder.encodeText(text) else { return }
        sendControlText(json)
    }

    func sendMagnify(phase: String, x: Double, y: Double, amount: Double) {
        guard let json = InputBinaryEncoder.encodeMagnify(phase: phase, x: x, y: y, amount: amount) else { return }
        sendControlText(json)
    }

    private func sendControlText(_ text: String) {
        let dc = lock.withLock { inputDC }
        guard let dc, dc.readyState == .open else { return }
        _ = dc.sendData(RTCDataBuffer(data: Data(text.utf8), isBinary: false))
    }

    // MARK: - Codec Preference & ICE Gathering Helpers

    private func applyVideoCodecPreferences(transceiver: RTCRtpTransceiver, preferredCodec: String) {
        let pref = preferredCodec.uppercased()
        let targetName = (pref == "H264") ? "H264" : "H265"
        let fallbackName = (targetName == "H265") ? "H264" : "H265"

        let caps = Self.sharedFactory.rtpReceiverCapabilities(forKind: "video").codecs
        let primary = caps.filter { $0.name.uppercased() == targetName }
        let secondary = caps.filter { $0.name.uppercased() == fallbackName }
        let auxNames: Set<String> = ["rtx", "red", "ulpfec", "flexfec-03"]
        let aux = caps.filter { auxNames.contains($0.name.lowercased()) }
        let rest = caps.filter { !primary.contains($0) && !secondary.contains($0) && !aux.contains($0) }
        let ordered = primary + secondary + aux + rest
        guard !ordered.isEmpty else { return }
        do {
            try transceiver.setCodecPreferences(ordered, error: ())
        } catch {
            onLog?("[webrtc] setCodecPreferences warning: \(error.localizedDescription)")
        }
    }

    private func finishGathering() {
        let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            gatheringComplete = true
            let w = gatherWaiters
            gatherWaiters.removeAll()
            return w
        }
        for w in waiters { w.resume() }
    }

    private func waitForICEGathering(
        peer: RTCPeerConnection,
        timeoutSeconds: Double,
        ignoreAlreadyComplete: Bool = false
    ) async {
        if lock.withLock({ gatheringComplete }) || (!ignoreAlreadyComplete && peer.iceGatheringState == .complete) {
            return
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await withCheckedContinuation { cont in
                    let alreadyDone: Bool = self.lock.withLock {
                        if self.gatheringComplete { return true }
                        self.gatherWaiters.append(cont)
                        return false
                    }
                    if alreadyDone { cont.resume() }
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                self.finishGathering()
            }
            await group.next()
            group.cancelAll()
        }
    }

    // MARK: - Live Statistics Polling (libwebrtc RTCStatisticsReport + Go tsnet Path Stats)

    private func startStatsLoop(
        for pc: RTCPeerConnection,
        fetchRelayStats: @escaping () async -> RelayStatsPayload?
    ) {
        let task = Task.detached(priority: .utility) { [weak self, weak pc] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
                guard let self, let pc else { return }
                let stillActive = self.lock.withLock { self.peer === pc }
                if !stillActive { return }

                let report = await pc.statistics()
                let relayStats = await fetchRelayStats()
                self.processStatistics(report: report, peer: pc, relayStats: relayStats)
            }
        }
        lock.withLock {
            statsTask?.cancel()
            statsTask = task
        }
    }

    private func processStatistics(
        report: RTCStatisticsReport,
        peer: RTCPeerConnection,
        relayStats: RelayStatsPayload?
    ) {
        var bytesReceived: UInt64 = 0
        var framesDecoded: UInt64 = 0
        var keyFramesDecoded: UInt64 = 0
        var packetsLost: UInt64 = 0
        var nackCount: UInt64 = 0
        var pliCount: UInt64 = 0
        var rtxRecovered: UInt64 = 0
        var reportedFPS: Double = 0
        var jitterDelaySum: Double = 0
        var jitterEmittedCount: UInt64 = 0
        var codecMime: String = ""

        var bestVideoBytes: UInt64 = 0
        var bestVideoFrames: UInt64 = 0
        var foundVideoStat = false

        for stat in report.statistics.values where stat.type == "inbound-rtp" {
            let kind = (stat.values["kind"] as? String) ?? (stat.values["mediaType"] as? String)
            guard kind == "video" else { continue }
            // Skip unsignaled ssrc=0 TWCC allocation probe streams emitted by str0m/tailcore.
            let ssrc = Self.uint64Value(stat.values["ssrc"])
            if ssrc == 0 { continue }

            let candBytes = Self.uint64Value(stat.values["bytesReceived"])
            let candFrames = Self.uint64Value(stat.values["framesDecoded"])
            if foundVideoStat && candBytes < bestVideoBytes && candFrames <= bestVideoFrames {
                continue
            }
            foundVideoStat = true
            bestVideoBytes = candBytes
            bestVideoFrames = candFrames

            bytesReceived = candBytes
            framesDecoded = candFrames
            keyFramesDecoded = Self.uint64Value(stat.values["keyFramesDecoded"])
            let rawLost = Self.int64Value(stat.values["packetsLost"])
            packetsLost = rawLost > 0 ? UInt64(rawLost) : 0
            nackCount = Self.uint64Value(stat.values["nackCount"])
            pliCount = Self.uint64Value(stat.values["pliCount"])
            rtxRecovered = Self.uint64Value(stat.values["retransmittedPacketsReceived"])
            if rtxRecovered == 0 {
                // Some WebRTC versions report FEC/repaired packets separately or via total vs lost
                rtxRecovered = Self.uint64Value(stat.values["fecPacketsDiscarded"])
            }
            reportedFPS = Self.doubleValue(stat.values["framesPerSecond"])
            jitterDelaySum = Self.doubleValue(stat.values["jitterBufferDelay"])
            jitterEmittedCount = Self.uint64Value(stat.values["jitterBufferEmittedCount"])

            if let codecId = stat.values["codecId"] as? String,
               let mime = report.statistics[codecId]?.values["mimeType"] as? String {
                codecMime = mime
            }
        }

        let now = Date().timeIntervalSinceReferenceDate
        let renderedNow = videoRenderer.renderedFrameCount()

        let (fps, bitrateKbps, jbDelayMs, codecLabel, tickCount, stallAction): (Double, Double, Double, String, Int, Int) = lock.withLock {
            let dt = prevStatsTimestamp > 0 ? max(0.1, now - prevStatsTimestamp) : 1.0
            let deltaBytes = bytesReceived >= prevBytesReceived ? (bytesReceived - prevBytesReceived) : 0
            let deltaDecoded = framesDecoded >= prevFramesDecoded ? (framesDecoded - prevFramesDecoded) : 0
            let deltaRendered = renderedNow >= prevRenderedFrames ? (renderedNow - prevRenderedFrames) : 0
            let deltaJB = jitterDelaySum >= prevJitterDelaySum ? (jitterDelaySum - prevJitterDelaySum) : 0
            let deltaJBCount = jitterEmittedCount >= prevJitterEmittedCount ? (jitterEmittedCount - prevJitterEmittedCount) : 0

            prevBytesReceived = bytesReceived
            prevFramesDecoded = framesDecoded
            prevRenderedFrames = renderedNow
            prevStatsTimestamp = now
            prevJitterDelaySum = jitterDelaySum
            prevJitterEmittedCount = jitterEmittedCount
            statsTickCount += 1

            var action = 0 // 0=none, 1=keyframe, 2=soft-stall, 3=hard-stall
            if peer.connectionState == .connected {
                if deltaDecoded > 0 || deltaRendered > 0 {
                    consecutiveStallTicks = 0
                } else {
                    consecutiveStallTicks += 1
                    if consecutiveStallTicks == 3 {
                        action = 1
                    } else if consecutiveStallTicks == 5 {
                        action = 2
                    } else if consecutiveStallTicks == 10 {
                        action = 3
                        consecutiveStallTicks = 0
                    }
                }
            } else {
                consecutiveStallTicks = 0
            }

            let computedFPS: Double
            if reportedFPS > 0 {
                computedFPS = reportedFPS
            } else if deltaDecoded > 0 {
                computedFPS = Double(deltaDecoded) / dt
            } else {
                computedFPS = Double(deltaRendered) / dt
            }
            let kbps = (Double(deltaBytes) * 8.0) / (dt * 1000.0)
            let jbMs = deltaJBCount > 0 ? (deltaJB / Double(deltaJBCount)) * 1000.0 : 0.0

            if !codecMime.isEmpty {
                let upper = codecMime.uppercased()
                if upper.contains("H265") || upper.contains("HEVC") {
                    negotiatedCodec = "H265"
                } else if upper.contains("H264") {
                    negotiatedCodec = "H264"
                }
            }
            return (computedFPS, kbps, jbMs, negotiatedCodec, statsTickCount, action)
        }

        if stallAction == 1 {
            onLog?("[webrtc] media stalled 3s -> requesting keyframe")
            requestKeyframe()
        } else if stallAction == 2 {
            onLog?("[webrtc] media stalled 5s -> requesting rebind + keyframe")
            requestKeyframe()
            onMediaStalled?(false)
        } else if stallAction == 3 {
            onLog?("[webrtc] media stalled 10s -> triggering auto-reconnect")
            onMediaStalled?(true)
        }

        var selectedPairId: String?
        for stat in report.statistics.values where stat.type == "transport" {
            if let pid = stat.values["selectedCandidatePairId"] as? String, !pid.isEmpty {
                selectedPairId = pid
                break
            }
        }

        var iceRttMs: Double = 0
        if let pid = selectedPairId, let pair = report.statistics[pid] {
            let rttSec = Self.doubleValue(pair.values["currentRoundTripTime"])
            if rttSec > 0 {
                iceRttMs = rttSec * 1000.0
            }
        }
        if iceRttMs <= 0 {
            var bestTraffic: UInt64 = 0
            for stat in report.statistics.values where stat.type == "candidate-pair" {
                guard (stat.values["state"] as? String) == "succeeded",
                      (stat.values["nominated"] as? Bool) == true else { continue }
                let rttSec = Self.doubleValue(stat.values["currentRoundTripTime"])
                guard rttSec > 0 else { continue }
                let traffic = Self.uint64Value(stat.values["bytesReceived"])
                    + Self.uint64Value(stat.values["bytesSent"])
                if iceRttMs <= 0 || traffic > bestTraffic || (traffic == bestTraffic && rttSec * 1000.0 < iceRttMs) {
                    bestTraffic = traffic
                    iceRttMs = rttSec * 1000.0
                }
            }
        }

        let netPath = relayStats?.networkPath ?? ""
        let displayRttMs: Double
        if netPath.hasPrefix("direct:") {
            if iceRttMs > 0 {
                displayRttMs = max(1.0, iceRttMs)
            } else {
                displayRttMs = relayStats?.rttMs ?? 0
            }
        } else {
            displayRttMs = relayStats?.rttMs ?? iceRttMs
        }

        let stats = SessionStats(
            codec: codecLabel,
            fps: fps,
            bitrateKbps: bitrateKbps,
            framesReceived: max(framesDecoded, renderedNow),
            packetsLost: packetsLost,
            rtxRecovered: rtxRecovered,
            keyframesReceived: keyFramesDecoded,
            direct: relayStats?.direct ?? false,
            networkPath: netPath,
            endpoint: relayStats?.endpoint,
            rttMs: displayRttMs,
            iceState: Self.iceStateString(peer.iceConnectionState),
            connState: Self.connStateString(peer.connectionState),
            nackCount: nackCount,
            pliCount: pliCount,
            jitterBufferDelayMs: jbDelayMs,
            hostTransportBackend: relayStats?.hostTransportBackend ?? "",
            hostEncoder: relayStats?.hostEncoder ?? "",
            hostFecOverheadPct: relayStats?.hostFecOverheadPct ?? 0,
            hostFecPacketsSent: relayStats?.hostFecPacketsSent ?? 0
        )

        if tickCount % 5 == 0 && stats.connState == "connected" {
            let txPkts = relayStats?.counters.txPackets ?? 0
            let rxPkts = relayStats?.counters.rxPackets ?? 0
            onLog?(String(
                format: "[webrtc] stats fps=%.0f kbps=%.0f dec=%llu ren=%llu lost=%llu nack=%llu pli=%llu kf=%llu jb=%.1fms path=%@ rtt=%.0fms relayPkts=%llu/%llu",
                stats.fps, stats.bitrateKbps, framesDecoded, renderedNow, stats.packetsLost, stats.nackCount, stats.pliCount,
                stats.keyframesReceived, stats.jitterBufferDelayMs,
                stats.networkPath.isEmpty ? "unknown" : stats.networkPath,
                stats.rttMs, txPkts, rxPkts
            ))
        }

        onStatsUpdated?(stats)
    }

    // MARK: - RTCPeerConnectionDelegate

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {
        if let vTrack = stream.videoTracks.first {
            attachRemoteVideoTrack(vTrack)
        }
        if let aTrack = stream.audioTracks.first {
            attachRemoteAudioTrack(aTrack)
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}

    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        onLog?("[webrtc] ICE state: \(Self.iceStateString(newState))")
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        if newState == .complete {
            finishGathering()
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        dataChannel.delegate = self
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams mediaStreams: [RTCMediaStream]) {
        if let vTrack = rtpReceiver.track as? RTCVideoTrack {
            attachRemoteVideoTrack(vTrack)
        } else if let aTrack = rtpReceiver.track as? RTCAudioTrack {
            attachRemoteAudioTrack(aTrack)
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        let stateStr = Self.connStateString(newState)
        onLog?("[webrtc] connection state: \(stateStr)")
        let (isCurrent, sid, codec): (Bool, String, String) = lock.withLock {
            (self.peer === peerConnection, self.activeSessionID, self.negotiatedCodec)
        }
        guard isCurrent else { return }

        switch newState {
        case .connected:
            onStateChanged?(SessionStateEvent(state: "connected", sessionID: sid, codec: codec, error: nil, errorCode: nil))
        case .disconnected:
            onStateChanged?(SessionStateEvent(state: "disconnected", sessionID: sid, codec: codec, error: nil, errorCode: nil))
        case .failed:
            onStateChanged?(SessionStateEvent(state: "failed", sessionID: sid, codec: codec, error: "WebRTC peer connection failed", errorCode: nil))
        case .closed:
            onStateChanged?(SessionStateEvent(state: "closed", sessionID: sid, codec: codec, error: nil, errorCode: nil))
        default:
            break
        }
    }

    private func attachRemoteVideoTrack(_ track: RTCVideoTrack) {
        let (shouldAttach, oldTrack): (Bool, RTCVideoTrack?) = lock.withLock {
            if remoteVideoTrack?.trackId == track.trackId {
                return (false, nil)
            }
            let old = remoteVideoTrack
            remoteVideoTrack = track
            return (true, old)
        }
        guard shouldAttach else { return }
        oldTrack?.remove(videoRenderer)
        track.isEnabled = true
        track.add(videoRenderer)
        onLog?("[webrtc] remote video track attached (id=\(track.trackId))")
    }

    private func attachRemoteAudioTrack(_ track: RTCAudioTrack) {
        let (shouldAttach, muted): (Bool, Bool) = lock.withLock {
            if remoteAudioTrack?.trackId == track.trackId {
                return (false, audioMuted)
            }
            remoteAudioTrack = track
            return (true, audioMuted)
        }
        guard shouldAttach else { return }
        track.isEnabled = !muted
        onLog?("[webrtc] remote audio track attached (muted=\(muted))")
    }

    // MARK: - RTCDataChannelDelegate

    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        if dataChannel.label == "input" && dataChannel.readyState == .open {
            onLog?("[webrtc] input DataChannel open")
            sendControlText("request-keyframe")
        } else if dataChannel.label == "mouse" && dataChannel.readyState == .open {
            onLog?("[webrtc] mouse DataChannel open (unreliable)")
        }
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard !buffer.isBinary, let text = String(data: buffer.data, encoding: .utf8) else { return }
        if text == "display-configuration-changed" || text == "direction-switched" {
            if let data = try? JSONSerialization.data(withJSONObject: ["type": text]),
               let json = String(data: data, encoding: .utf8) {
                onControlEvent?(json)
            }
            return
        }
        if text.hasPrefix("{") {
            onControlEvent?(text)
        }
    }

    // MARK: - Helpers

    private static func uint64Value(_ raw: Any?) -> UInt64 {
        (raw as? NSNumber)?.uint64Value ?? 0
    }

    private static func int64Value(_ raw: Any?) -> Int64 {
        (raw as? NSNumber)?.int64Value ?? 0
    }

    private static func doubleValue(_ raw: Any?) -> Double {
        (raw as? NSNumber)?.doubleValue ?? 0
    }

    private static func iceStateString(_ s: RTCIceConnectionState) -> String {
        switch s {
        case .new: return "new"
        case .checking: return "checking"
        case .connected: return "connected"
        case .completed: return "completed"
        case .failed: return "failed"
        case .disconnected: return "disconnected"
        case .closed: return "closed"
        case .count: return "unknown"
        @unknown default: return "unknown"
        }
    }

    private static func connStateString(_ s: RTCPeerConnectionState) -> String {
        switch s {
        case .new: return "new"
        case .connecting: return "connecting"
        case .connected: return "connected"
        case .disconnected: return "disconnected"
        case .failed: return "failed"
        case .closed: return "closed"
        @unknown default: return "unknown"
        }
    }
}
