import CoreMedia
import Foundation
import XCTest
@testable import TailRemote

extension MediaTransportTests {
    // MARK: - Test 5: Impaired Network (3% loss + 80ms RTT + burst/keyframe loss)

    @MainActor
    func test05_ImpairedNetworkLossAndBurstRecovery() async throws {
        let impaired = UDPImpairmentProxy.Profile(
            oneWayDelayMs: 40, // 80 ms RTT
            jitterMs: 5,
            lossRate: 0.03,
            forwardBandwidthMbps: nil,
            maxQueueDelayMs: 120,
            lossMediaOnly: true
        )
        let harness = try await makeConnectedHarness(codec: "H264", audio: false, fps: 30, profile: impaired, seed: 0xBEEF_0005)
        let keyframeTrigger = LockedFlag()
        let proxyRef = harness.proxy
        let feed = startVideoFeed(
            session: harness.session,
            width: 1280,
            height: 720,
            fps: 30,
            highEntropy: true,
            keyframeTrigger: keyframeTrigger,
            onBeforeForceKeyFrame: {
                // Let the previous delta frame finish encoding & reach the proxy before arming,
                // guaranteeing the very next primary-video RTP timestamp is the forced keyframe.
                try? await Task.sleep(for: .milliseconds(60))
                proxyRef.dropNextNewVideoRTPTimestamp(count: 18)
            }
        )
        defer {
            feed.cancel()
            harness.close()
        }

        // Wait for initial stream establishment under 3% loss + 80ms RTT
        let initialOK = await harness.receiver.waitForDecodedFrames(atLeast: 15, timeoutSeconds: 4.0)
        XCTAssertTrue(initialOK, "Failed to decode initial frames under 3% loss + 80ms RTT")

        // Pause random loss right before triggering the forced keyframe burst so post-burst
        // NACK/PLI/RTX deltas are isolated from 3% random loss, and drain in-flight delta/RTX packets.
        var burstOnlyProfile = impaired
        burstOnlyProfile.lossRate = 0.0
        harness.proxy.updateProfile(burstOnlyProfile)
        try? await Task.sleep(for: .milliseconds(250))

        // Snapshot sender/receiver feedback and keyframe counters right BEFORE injecting the targeted keyframe burst drop
        let outboundBefore = await harness.session.stats(includeExtended: true)
        let inboundBefore = await harness.receiver.readInboundStats()
        let nackBefore = (outboundBefore["nackCount"] as? NSNumber)?.intValue ?? 0
        let pliBefore = (outboundBefore["pliCount"] as? NSNumber)?.intValue ?? 0
        let rtxBefore = (outboundBefore["retransmittedPacketsSent"] as? NSNumber)?.intValue ?? 0
        let keyFramesEncodedBefore = (outboundBefore["keyFramesEncoded"] as? NSNumber)?.intValue ?? 0
        let keyFramesDecodedBefore = inboundBefore.videoKeyFramesDecoded

        // Trigger the forced keyframe (onBeforeForceKeyFrame drains and arms the proxy right before push)
        keyframeTrigger.set()

        // Wait until the targeted keyframe burst drop actually fires
        _ = await waitUntil(timeoutSeconds: 2.0) { harness.proxy.snapshotMetrics().lastBurstDroppedCount > 0 }

        // Let recovery feedback arrive, then verify continuous frame decode recovery without permanent freeze
        try? await Task.sleep(for: .milliseconds(400))
        let countAfterBurst = harness.receiver.videoCollector.snapshot().count
        let recovered = await harness.receiver.waitForDecodedFrames(atLeast: countAfterBurst + 25, timeoutSeconds: 4.0)
        XCTAssertTrue(recovered, "Receiver froze after 3% loss + burst/keyframe drop")

        let proxyStats = harness.proxy.snapshotMetrics()
        let inbound = await harness.receiver.readInboundStats()
        let outboundAfter = await harness.session.stats(includeExtended: true)
        let decodedCount = harness.receiver.videoCollector.snapshot().count
        let nackAfter = (outboundAfter["nackCount"] as? NSNumber)?.intValue ?? 0
        let pliAfter = (outboundAfter["pliCount"] as? NSNumber)?.intValue ?? 0
        let rtxAfter = (outboundAfter["retransmittedPacketsSent"] as? NSNumber)?.intValue ?? 0
        let keyFramesEncodedAfter = (outboundAfter["keyFramesEncoded"] as? NSNumber)?.intValue ?? 0
        let keyFramesDecodedAfter = inbound.videoKeyFramesDecoded
        let deltaNack = max(0, nackAfter - nackBefore)
        let deltaPli = max(0, pliAfter - pliBefore)
        let deltaRtx = max(0, rtxAfter - rtxBefore)

        feed.cancel()
        await feed.value
        harness.close()

        XCTAssertNotNil(proxyStats.lastBurstDroppedRTPTimestamp, "Expected burst drop to target a specific new primary-video RTP timestamp")
        XCTAssertNotNil(proxyStats.lastBurstDroppedSSRC, "Expected burst drop to record primary-video SSRC")
        XCTAssertGreaterThanOrEqual(proxyStats.lastBurstDroppedCount, 2, "Expected multi-packet forced keyframe burst drop (>= 2 packets), got \(proxyStats.lastBurstDroppedCount)")
        XCTAssertGreaterThan(
            keyFramesEncodedAfter,
            keyFramesEncodedBefore,
            "Expected forced keyframe to increment sender keyFramesEncoded (\(keyFramesEncodedBefore) -> \(keyFramesEncodedAfter))"
        )
        XCTAssertGreaterThan(
            keyFramesDecodedAfter,
            keyFramesDecodedBefore,
            "Expected receiver to decode a new keyframe after forced keyframe burst (\(keyFramesDecodedBefore) -> \(keyFramesDecodedAfter))"
        )
        XCTAssertGreaterThan(
            deltaNack + deltaPli + deltaRtx,
            0,
            "Expected isolated post-burst NACK/PLI/RTX recovery delta > 0 (dNACK=\(deltaNack) dPLI=\(deltaPli) dRTX=\(deltaRtx))"
        )

        recordScore(String(
            format: "[5] 3%% Loss+80ms+Burst   | decoded=%d | dropped(rnd=%d,kfBurst=%d@ts=%u) | kf=%d->%d/%d->%d | dNACK=%d dPLI=%d dRTX=%d | rxLost=%d",
            decodedCount,
            proxyStats.packetsDroppedRandomForward, proxyStats.lastBurstDroppedCount,
            proxyStats.lastBurstDroppedRTPTimestamp ?? 0,
            keyFramesEncodedBefore, keyFramesEncodedAfter,
            keyFramesDecodedBefore, keyFramesDecodedAfter,
            deltaNack, deltaPli, deltaRtx, inbound.videoPacketsLost
        ))
    }

    // MARK: - Test 6: Bandwidth Step (20 -> 2 -> 10 Mbps) Adaptation

    @MainActor
    func test06_BandwidthStepAdaptation20to2to10Mbps() async throws {
        var profile = UDPImpairmentProxy.Profile(
            oneWayDelayMs: 10, // 20 ms RTT
            jitterMs: 1,
            lossRate: 0,
            forwardBandwidthMbps: 20.0,
            maxQueueDelayMs: 120,
            lossMediaOnly: true
        )
        let harness = try await makeConnectedHarness(codec: "H264", audio: false, fps: 30, maxBitrateMbps: 25, profile: profile, seed: 0xBEEF_0006)
        let feed = startVideoFeed(
            session: harness.session,
            width: 1280,
            height: 720,
            fps: 30,
            highEntropy: true,
            collector: harness.receiver.videoCollector
        )
        defer {
            feed.cancel()
            harness.close()
        }

        // Helper to measure settled offered sender primary-video bitrate (entering proxy before drops),
        // receiver-side throughput, continuous render progress (tracked across both settle & measure
        // windows so a multi-second transition freeze can't hide), and sender BWE over a phase.
        func runPhase(
            settleTicks: Int,
            maxSettleTicks: Int? = nil,
            settleTargetAvail: Double? = nil,
            measureTicks: Int,
            tickMs: Int = 250
        ) async -> (
            maxAvail: Double,
            minAvail: Double,
            lastAvail: Double,
            offeredMbps: Double,
            rxMbps: Double,
            renderedFps: Double,
            maxFrozenTicks: Int
        ) {
            var maxAvail = 0.0
            var minAvail = Double.greatestFiniteMagnitude
            var lastAvail = 0.0
            var prevDistinct = harness.receiver.videoCollector.snapshot().distinctMatchedCount
            var frozenRun = 0
            var maxFrozenTicks = 0

            func sampleTick() async {
                try? await Task.sleep(for: .milliseconds(tickMs))
                let s = await harness.session.stats(includeExtended: true)
                let avail = (s["availableOutgoingBitrate"] as? NSNumber)?.doubleValue ?? 0
                if avail > 0 {
                    maxAvail = max(maxAvail, avail)
                    minAvail = min(minAvail, avail)
                    lastAvail = avail
                }
                let currDistinct = harness.receiver.videoCollector.snapshot().distinctMatchedCount
                if currDistinct > prevDistinct {
                    frozenRun = 0
                    prevDistinct = currDistinct
                } else {
                    frozenRun += 1
                    maxFrozenTicks = max(maxFrozenTicks, frozenRun)
                }
            }

            let settleCap = max(settleTicks, maxSettleTicks ?? settleTicks)
            for tick in 0..<settleCap {
                await sampleTick()
                if tick + 1 >= settleTicks, let target = settleTargetAvail, lastAvail >= target {
                    break
                }
            }
            let startNs = DispatchTime.now().uptimeNanoseconds
            let startRx = await harness.receiver.readInboundStats()
            let startProxy = harness.proxy.snapshotMetrics()
            let startDistinct = harness.receiver.videoCollector.snapshot().distinctMatchedCount
            for _ in 0..<measureTicks { await sampleTick() }
            let endNs = DispatchTime.now().uptimeNanoseconds
            let endRx = await harness.receiver.readInboundStats()
            let endProxy = harness.proxy.snapshotMetrics()
            let endDistinct = harness.receiver.videoCollector.snapshot().distinctMatchedCount
            let dt = max(0.001, Double(endNs - startNs) / 1e9)
            let dOfferedBytes = max(0, endProxy.senderToReceiverPrimaryVideoBytes - startProxy.senderToReceiverPrimaryVideoBytes)
            let offeredMbps = (Double(dOfferedBytes) * 8.0) / (dt * 1e6)
            let dBytes = max(0, endRx.videoBytesReceived - startRx.videoBytesReceived)
            let rxMbps = (Double(dBytes) * 8.0) / (dt * 1e6)
            let renderedFps = Double(max(0, endDistinct - startDistinct)) / dt
            return (maxAvail, minAvail.isFinite ? minAvail : 0, lastAvail, offeredMbps, rxMbps, renderedFps, maxFrozenTicks)
        }

        // Phase 1: 20 Mbps warm-up (1.0s settle + 2.0s settled measurement)
        let p1 = await runPhase(settleTicks: 4, measureTicks: 8)

        // Phase 2: Step down to 2 Mbps bottleneck (2.0s settle + 2.5s settled measurement)
        profile.forwardBandwidthMbps = 2.0
        harness.proxy.updateProfile(profile)
        let p2 = await runPhase(settleTicks: 8, measureTicks: 10)
        let p2Proxy = harness.proxy.snapshotMetrics()

        // Phase 3: Step up to 10 Mbps recovery (2.0s-8.0s settle until BWE >= 3 Mbps + 2.5s settled measurement)
        profile.forwardBandwidthMbps = 10.0
        harness.proxy.updateProfile(profile)
        let p3 = await runPhase(settleTicks: 8, maxSettleTicks: 32, settleTargetAvail: 3_000_000, measureTicks: 10)
        let p3Proxy = harness.proxy.snapshotMetrics()

        feed.cancel()
        await feed.value
        harness.close()

        // Assert sender-side availableOutgoingBitrate adaptation across all 3 phases.
        XCTAssertGreaterThan(p1.maxAvail, 2_500_000, "Phase 1 (20 Mbps) availBwe should exceed 2.5 Mbps, got \(p1.maxAvail)")
        XCTAssertLessThan(p2.minAvail, 2_000_000, "Phase 2 (2 Mbps) availBwe should drop below 2.0 Mbps cap, min was \(p2.minAvail)")
        XCTAssertLessThan(p2.minAvail, p1.maxAvail * 0.75, "Phase 2 (2 Mbps) availBwe should adapt downward from \(p1.maxAvail), min was \(p2.minAvail)")
        XCTAssertGreaterThan(p3.maxAvail, 2_000_000, "Phase 3 (10 Mbps) availBwe should recover above 2.0 Mbps, max was \(p3.maxAvail)")
        XCTAssertGreaterThan(p3.maxAvail, p2.minAvail * 1.25, "Phase 3 (10 Mbps) availBwe should recover upward from \(p2.minAvail), max was \(p3.maxAvail)")

        // Assert offered sender primary-video traffic entering proxy (before rate-limit drops) actually adapts.
        XCTAssertGreaterThan(p1.offeredMbps, 2.0, "Phase 1 offered sender primary-video bitrate should exceed 2.0 Mbps, got \(p1.offeredMbps)")
        XCTAssertLessThan(p2.offeredMbps, 2.2, "Phase 2 offered sender primary-video bitrate should drop under 2 Mbps cap, got \(p2.offeredMbps)")
        XCTAssertLessThan(p2.offeredMbps, p1.offeredMbps * 0.85, "Phase 2 offered sender bitrate should drop substantially from Phase 1 (\(p1.offeredMbps) -> \(p2.offeredMbps) Mbps)")
        XCTAssertGreaterThan(p3.offeredMbps, 2.0, "Phase 3 offered sender bitrate should recover above 2.0 Mbps, got \(p3.offeredMbps)")
        XCTAssertGreaterThan(p3.offeredMbps, p2.offeredMbps * 1.25, "Phase 3 offered sender bitrate should recover upward from Phase 2 (\(p2.offeredMbps) -> \(p3.offeredMbps) Mbps)")

        // Assert receiver-side settled throughput & continuous render progress (no freeze) across all 3 phases.
        XCTAssertGreaterThan(p1.rxMbps, 2.0, "Phase 1 settled receiver bitrate should exceed 2.0 Mbps, got \(p1.rxMbps)")
        XCTAssertLessThan(p2.rxMbps, 2.2, "Phase 2 settled receiver bitrate should drop to <= 2.2 Mbps under 2 Mbps cap, got \(p2.rxMbps)")
        XCTAssertLessThan(p2.rxMbps, p1.rxMbps * 0.85, "Phase 2 receiver bitrate should drop substantially from Phase 1 (\(p1.rxMbps) -> \(p2.rxMbps) Mbps)")
        XCTAssertGreaterThan(p3.rxMbps, 2.0, "Phase 3 settled receiver bitrate should recover above 2.0 Mbps, got \(p3.rxMbps)")
        XCTAssertGreaterThan(p3.rxMbps, p2.rxMbps * 1.25, "Phase 3 receiver bitrate should recover upward from Phase 2 (\(p2.rxMbps) -> \(p3.rxMbps) Mbps)")
        XCTAssertGreaterThanOrEqual(p1.renderedFps, 15.0, "Phase 1 settled distinct rendered FPS should be >= 15, got \(p1.renderedFps)")
        XCTAssertGreaterThanOrEqual(p2.renderedFps, 10.0, "Phase 2 settled distinct rendered FPS should be >= 10, got \(p2.renderedFps)")
        XCTAssertGreaterThanOrEqual(p3.renderedFps, 10.0, "Phase 3 settled distinct rendered FPS should be >= 10, got \(p3.renderedFps)")
        XCTAssertLessThanOrEqual(p1.maxFrozenTicks, 2, "Phase 1 distinct render froze (maxFrozenTicks=\(p1.maxFrozenTicks))")
        XCTAssertLessThanOrEqual(p2.maxFrozenTicks, 3, "Phase 2 distinct render froze (maxFrozenTicks=\(p2.maxFrozenTicks))")
        XCTAssertLessThanOrEqual(p3.maxFrozenTicks, 3, "Phase 3 distinct render froze (maxFrozenTicks=\(p3.maxFrozenTicks))")

        recordScore(String(
            format: "[6] BW 20->2->10 Mbps    | avail=%.2f->%.2f(end %.2f)->%.2f | offered=%.2f->%.2f->%.2f | rx=%.2f->%.2f->%.2f Mbps | distinctFps=%.1f/%.1f/%.1f | avgQ=%.1fms qDrop=%d",
            p1.maxAvail / 1e6, p2.minAvail / 1e6, p2.lastAvail / 1e6, p3.maxAvail / 1e6,
            p1.offeredMbps, p2.offeredMbps, p3.offeredMbps,
            p1.rxMbps, p2.rxMbps, p3.rxMbps,
            p1.renderedFps, p2.renderedFps, p3.renderedFps,
            p3Proxy.avgQueueDelayMs,
            p2Proxy.packetsDroppedQueueForward
        ))
    }

    // MARK: - Test 7: Lifecycle, Concurrent Sessions & Clean Teardown + Env Switch

    @MainActor
    func test07_LifecycleSequentialConcurrentAndEnvSwitch() async throws {
        // Verify runtime env switch hook defaults to tailrtc and recognizes tailcore & lite aliases.
        XCTAssertEqual(MediaTransportRegistry.configuredKind(environment: [:]), .tailcore)
        XCTAssertEqual(MediaTransportRegistry.configuredKind(environment: ["TAILREMOTE_MEDIA_BACKEND": "tailrtc"]), .tailrtc)
        XCTAssertEqual(MediaTransportRegistry.configuredKind(environment: ["TAILREMOTE_MEDIA_BACKEND": "tailcore"]), .tailcore)
        XCTAssertEqual(MediaTransportRegistry.configuredKind(environment: ["TAILREMOTE_MEDIA_BACKEND": "lite"]), .tailrtc)
        XCTAssertEqual(MediaTransportRegistry.configuredKind(environment: ["TAILREMOTE_MEDIA_BACKEND": "invalid"]), .tailcore)

        // Verify requesting an unregistered backend throws rather than silently falling back,
        // without assuming `.tailrtc` must remain unregistered once M1 registers it.
        let activeBackend = try XCTUnwrap(Self.backend)
        if !MediaTransportRegistry.isRegistered(.tailrtc) {
            XCTAssertThrowsError(try MediaTransportRegistry.makeBackend(kind: .tailrtc, useSystemAudioCapture: false))
        }

        // Verify HTTP 404 parity: unnegotiated session returns false for updateStream and nil for renegotiateAudio.
        let pendingSession = try activeBackend.makeSession()
        XCTAssertFalse(pendingSession.updateStream(maxBitrateMbps: 10, updateBitrate: true, fps: 30))
        let pendingAudioAnswer = try await pendingSession.renegotiateAudio(offerSDP: "")
        XCTAssertNil(pendingAudioAnswer)
        pendingSession.close()

        // 3 sequential sessions
        for i in 1...3 {
            let harness = try await makeConnectedHarness(codec: "H264", audio: false, fps: 30, profile: .cleanLAN, seed: UInt64(100 + i))
            let feed = startVideoFeed(session: harness.session, width: 640, height: 360, fps: 30)
            let ok = await harness.receiver.waitForDecodedFrames(atLeast: 5, timeoutSeconds: 3.0)
            feed.cancel()
            await feed.value
            harness.close()
            XCTAssertTrue(ok, "Sequential session \(i) failed to decode frames")
        }

        // 2 concurrent sessions with distinct dimensions (1280x720 vs 640x360)
        let h1 = try await makeConnectedHarness(codec: "H264", audio: false, fps: 30, profile: .cleanLAN, seed: 201)
        let h2 = try await makeConnectedHarness(codec: "H264", audio: false, fps: 30, profile: .cleanLAN, seed: 202)
        let f1 = startVideoFeed(session: h1.session, width: 1280, height: 720, fps: 30)
        let f2 = startVideoFeed(session: h2.session, width: 640, height: 360, fps: 30)
        defer {
            f1.cancel()
            f2.cancel()
            h1.close()
            h2.close()
        }

        async let ok1 = h1.receiver.waitForDecodedFrames(atLeast: 8, timeoutSeconds: 4.0)
        async let ok2 = h2.receiver.waitForDecodedFrames(atLeast: 8, timeoutSeconds: 4.0)
        let (r1, r2) = await (ok1, ok2)
        let s1 = h1.receiver.videoCollector.snapshot()
        let s2 = h2.receiver.videoCollector.snapshot()

        f1.cancel()
        f2.cancel()
        await f1.value
        await f2.value
        h1.close()
        h2.close()

        XCTAssertTrue(r1, "Concurrent session 1 failed to decode frames")
        XCTAssertTrue(r2, "Concurrent session 2 failed to decode frames")
        XCTAssertEqual(s1.width, 1280, "Concurrent session 1 expected width 1280, got \(s1.width)")
        XCTAssertEqual(s1.height, 720, "Concurrent session 1 expected height 720, got \(s1.height)")
        XCTAssertEqual(s2.width, 640, "Concurrent session 2 expected width 640, got \(s2.width)")
        XCTAssertEqual(s2.height, 360, "Concurrent session 2 expected height 360, got \(s2.height)")

        recordScore(String(
            format: "[7] Lifecycle & Teardown | seq=3/3 OK | concurrent=2/2 OK (s1=%d@%dx%d, s2=%d@%dx%d) | envSwitch=OK",
            s1.count, s1.width, s1.height,
            s2.count, s2.width, s2.height
        ))
    }

    // MARK: - Test 8: Idle / Occluded Space Jitter Must Not Collapse BWE

    @MainActor
    func test08_IdleOccludedSpaceJitterNoBWECollapse() async throws {
        var profile = UDPImpairmentProxy.Profile(
            oneWayDelayMs: 30, // 60 ms WAN RTT
            jitterMs: 1,
            lossRate: 0,
            forwardBandwidthMbps: 20.0,
            maxQueueDelayMs: 250,
            lossMediaOnly: true
        )
        let harness = try await makeConnectedHarness(
            codec: "H264",
            audio: false,
            fps: 30,
            maxBitrateMbps: 25,
            profile: profile,
            seed: 0xBEEF_0008
        )

        let idleMode = LockedFlag()
        let keyframeTrigger = LockedFlag()
        let generator = SyntheticVideoGenerator(width: 1280, height: 720)
        let staticFrame = try XCTUnwrap(generator.nextTaggedFrame(highEntropy: false)?.pixelBuffer)
        let session = harness.session
        let collector = harness.receiver.videoCollector

        let feed = Task.detached(priority: .userInitiated) {
            var frameNo = 0
            while !Task.isCancelled {
                let isIdle = idleMode.get()
                let triggeredKF = keyframeTrigger.take()
                let nowNs = CMTimeConvertScale(
                    CMClockGetTime(CMClockGetHostTimeClock()),
                    timescale: 1_000_000_000,
                    method: .default
                ).value
                if isIdle {
                    // Static keepalive frames mimicking idle/occluded desktop (~50-200 kbps).
                    session.pushVideoFrame(staticFrame, timestampNs: nowNs, forceKeyFrame: false)
                    try? await Task.sleep(for: .milliseconds(50))
                } else {
                    if let tagged = generator.nextTaggedFrame(highEntropy: true) {
                        collector.recordCaptureTime(frameID: tagged.frameID, uptimeNs: DispatchTime.now().uptimeNanoseconds)
                        session.pushVideoFrame(tagged.pixelBuffer, timestampNs: nowNs, forceKeyFrame: frameNo == 0 || triggeredKF)
                        frameNo += 1
                    }
                    try? await Task.sleep(for: .milliseconds(33))
                }
            }
        }
        defer {
            feed.cancel()
            harness.close()
        }

        // Phase 1: Active high-entropy desktop (~2.5s) so BWE ramps up to high bitrate.
        var availBeforeIdle = 0.0
        for _ in 0..<10 {
            try? await Task.sleep(for: .milliseconds(250))
            let s = await harness.session.stats(includeExtended: true)
            let avail = (s["availableOutgoingBitrate"] as? NSNumber)?.doubleValue ?? 0
            availBeforeIdle = max(availBeforeIdle, avail)
        }

        // Phase 2: Switch to static keepalive so acked_bps drops to ~50-200 kbps,
        // then inject occluded-Space / App Nap scheduling delay ramp (+30 -> +350 ms one-way).
        idleMode.set()
        try? await Task.sleep(for: .milliseconds(1000))

        var minAvailDuringIdle = availBeforeIdle
        for step in 1...20 {
            profile.oneWayDelayMs = 30.0 + Double(step) * 16.0
            harness.proxy.updateProfile(profile)
            try? await Task.sleep(for: .milliseconds(50))
            let s = await harness.session.stats(includeExtended: true)
            let avail = (s["availableOutgoingBitrate"] as? NSNumber)?.doubleValue ?? 0
            if avail > 0 {
                minAvailDuringIdle = min(minAvailDuringIdle, avail)
            }
        }
        profile.oneWayDelayMs = 30.0
        harness.proxy.updateProfile(profile)
        // Let delayed feedback packets arrive.
        try? await Task.sleep(for: .milliseconds(500))
        let resumeStats = await harness.session.stats(includeExtended: true)
        let availAtResume = (resumeStats["availableOutgoingBitrate"] as? NSNumber)?.doubleValue ?? 0
        if availAtResume > 0 {
            minAvailDuringIdle = min(minAvailDuringIdle, availAtResume)
        }

        // Phase 3: Switch back to active desktop + request keyframe, measure recovery.
        _ = idleMode.take()
        keyframeTrigger.set()
        let recoverGoal = max(3_000_000.0, availBeforeIdle * 0.5)
        var timeToRecoverMs: Int? = (availAtResume >= recoverGoal) ? 0 : nil
        var availAfter1s = availAtResume
        var availAfter2s = availAtResume
        for tick in 1...20 {
            try? await Task.sleep(for: .milliseconds(100))
            let s = await harness.session.stats(includeExtended: true)
            let avail = (s["availableOutgoingBitrate"] as? NSNumber)?.doubleValue ?? 0
            if timeToRecoverMs == nil && avail >= recoverGoal {
                timeToRecoverMs = tick * 100
            }
            if tick == 10 { availAfter1s = avail }
            if tick == 20 { availAfter2s = avail }
        }

        feed.cancel()
        await feed.value
        harness.close()

        let recoverStr = timeToRecoverMs.map { "\($0)ms" } ?? ">2000ms"
        recordScore(String(
            format: "[8] Idle Space Jitter    | before=%.2f | minIdle=%.2f | resume=%.2f -> +1s=%.2f -> +2s=%.2f Mbps | recover=%@",
            availBeforeIdle / 1e6,
            minAvailDuringIdle / 1e6,
            availAtResume / 1e6,
            availAfter1s / 1e6,
            availAfter2s / 1e6,
            recoverStr
        ))

        XCTAssertGreaterThan(availBeforeIdle, 3_000_000, "Phase 1 BWE should exceed 3 Mbps before idle, got \(availBeforeIdle)")
        XCTAssertGreaterThan(minAvailDuringIdle, availBeforeIdle * 0.70, "Idle occluded-Space jitter collapsed BWE from \(availBeforeIdle) to \(minAvailDuringIdle)")
        XCTAssertGreaterThan(availAtResume, 3_000_000, "BWE at resume should remain > 3 Mbps, got \(availAtResume)")
    }

    @MainActor
    func test09_StatsReportsAvgEncodeMsAndTotalEncodeTime() async throws {
        try XCTSkipIf(Self.backend?.kind != .tailrtc && Self.backend?.kind != .tailcore, "avgEncodeMs is emitted by TailRTC/TailCore backends")
        let harness = try await makeConnectedHarness(codec: "H264", fps: 30, maxBitrateMbps: 10)
        let feed = startVideoFeed(session: harness.session, width: 1280, height: 720, fps: 30)
        defer {
            feed.cancel()
            harness.close()
        }

        let gotFrames = await harness.receiver.waitForDecodedFrames(atLeast: 15, timeoutSeconds: 4.0)
        XCTAssertTrue(gotFrames, "Expected receiver to decode at least 15 frames")

        let stats = await harness.session.stats(includeExtended: false)
        let framesEncoded = (stats["framesEncoded"] as? NSNumber)?.intValue ?? 0
        let avgEncodeMs = (stats["avgEncodeMs"] as? NSNumber)?.doubleValue
        let totalEncodeTime = (stats["totalEncodeTime"] as? NSNumber)?.doubleValue

        XCTAssertGreaterThanOrEqual(framesEncoded, 15)
        XCTAssertNotNil(avgEncodeMs, "stats payload must include avgEncodeMs")
        XCTAssertNotNil(totalEncodeTime, "stats payload must include totalEncodeTime")
        XCTAssertGreaterThan(avgEncodeMs ?? -1, 0.0, "avgEncodeMs must be > 0 after encoding frames")
        XCTAssertLessThan(avgEncodeMs ?? 1000.0, 250.0, "avgEncodeMs should be a realistic hardware encode duration")
        XCTAssertGreaterThan(totalEncodeTime ?? -1, 0.0, "totalEncodeTime must be > 0 after encoding frames")
    }

    @MainActor
    func test10_AbruptDisconnectTearsDownFastWhileIdleStaticScreenStaysAlive() async throws {
        try XCTSkipIf(Self.backend?.kind != .tailrtc && Self.backend?.kind != .tailcore, "liveness watchdog is TailRTC/TailCore-specific")
        let harness = try await makeConnectedHarness(codec: "H264", fps: 30, maxBitrateMbps: 10)
        let disconnected = LockedFlag()
        harness.session.onDisconnected = {
            disconnected.set()
        }

        // Send initial frames, then hold the stream idle with no video frames for 9s.
        let feed = startVideoFeed(session: harness.session, width: 1280, height: 720, fps: 30)
        let gotFrames = await harness.receiver.waitForDecodedFrames(atLeast: 15, timeoutSeconds: 4.0)
        feed.cancel()
        await feed.value
        XCTAssertTrue(gotFrames, "Expected initial frames before idle phase")

        try? await Task.sleep(for: .seconds(9))
        XCTAssertFalse(disconnected.get(), "Idle static-screen session must stay connected while peer is alive")

        // Drop all UDP traffic without sending DELETE or DTLS close.
        let dropStart = Date()
        harness.proxy.stop()
        let toreDown = await waitUntil(timeoutSeconds: 11.5) { disconnected.get() }
        let elapsed = Date().timeIntervalSince(dropStart)
        harness.close()

        XCTAssertTrue(toreDown, "Expected abrupt disconnect to fire within 11.5s, elapsed=\(String(format: "%.2f", elapsed))s")
        XCTAssertLessThan(elapsed, 11.5, "Expected abrupt disconnect teardown well under 30s, got \(elapsed)s")
    }

    @MainActor
    func test11_RapidSessionBurstDoesNotLeakFileDescriptors() async throws {
        func openFDCount() -> Int {
            (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0
        }

        let activeBackend = try XCTUnwrap(Self.backend)
        do {
            let warm = try activeBackend.makeSession()
            warm.close()
        }
        try? await Task.sleep(for: .milliseconds(100))
        let baseline = openFDCount()

        for _ in 0..<25 {
            let session = try activeBackend.makeSession()
            session.close()
        }
        try? await Task.sleep(for: .milliseconds(200))
        let after = openFDCount()
        XCTAssertLessThanOrEqual(after - baseline, 1, "Rapid 25-session burst leaked FDs: baseline=\(baseline) after=\(after)")
    }

    // MARK: - Test 12: Phase 2B Dual DataChannel Isolation & Hot Stream Update

    @MainActor
    func test12_DualDataChannelIsolationAndHotStreamUpdate() async throws {
        try XCTSkipIf(Self.backend?.kind != .tailcore, "Dual unreliable/reliable DataChannel isolation is TailCore-specific")

        let harness = try await makeConnectedHarness(
            codec: "H264",
            audio: false,
            fps: 30,
            maxBitrateMbps: 15,
            profile: .cleanLAN,
            seed: 0xBEEF_0012,
            unreliableMouseChannel: true
        )
        let feed = startVideoFeed(session: harness.session, width: 1280, height: 720, fps: 30)
        defer {
            feed.cancel()
            harness.close()
        }

        let inputOpen = await harness.receiver.waitUntilDataChannelOpen(timeoutSeconds: 4.0)
        let mouseOpen = await harness.receiver.waitUntilMouseChannelOpen(timeoutSeconds: 4.0)
        XCTAssertTrue(inputOpen, "Expected reliable 'input' DataChannel to open")
        XCTAssertTrue(mouseOpen, "Expected unreliable 'mouse' DataChannel to open")

        let senderSawBoth = await waitUntil(timeoutSeconds: 3.0) {
            let labels = Set(harness.senderOpenedChannels.snapshot())
            return labels.contains("input") && labels.contains("mouse")
        }
        XCTAssertTrue(senderSawBoth, "Expected TailCore to report both 'input' and 'mouse' DC open, got \(harness.senderOpenedChannels.snapshot())")

        // Blast a large 64 KiB clipboard payload on reliable 'input' concurrently with rapid binary packets on unreliable 'mouse'.
        let largeClipboard = "CLIP:" + String(repeating: "A", count: 60_000) + ":END"
        XCTAssertTrue(harness.session.sendDataChannelText(largeClipboard), "Failed to queue 64 KiB reliable DC payload")

        var expectedMousePackets: [Data] = []
        for i in 0..<12 {
            let pkt = Data([0x01, UInt8(i), 0x10, 0x20, 0x30, 0x40])
            expectedMousePackets.append(pkt)
            XCTAssertTrue(
                harness.session.sendDataChannelData(pkt, unreliable: true, isBinary: true),
                "Failed to queue unreliable mouse packet #\(i)"
            )
        }

        let receivedMouse = await waitUntil(timeoutSeconds: 4.0) {
            harness.receiver.receivedMouseMessages.count >= 8
        }
        XCTAssertTrue(receivedMouse, "Expected unreliable 'mouse' channel to receive rapid packets without HoL block, got \(harness.receiver.receivedMouseMessages.count)")

        let receivedClipboard = await harness.receiver.waitForMessage(
            where: { $0.hasPrefix("CLIP:") && $0.hasSuffix(":END") && $0.count == largeClipboard.count },
            timeoutSeconds: 5.0
        )
        XCTAssertNotNil(receivedClipboard, "Expected full 64 KiB reliable clipboard payload to arrive intact on 'input'")

        // Reverse direction: receiver sends binary mouse packet on unreliable 'mouse' channel.
        let reverseMouse = Data([0x02, 0x7F, 0x00, 0x01, 0xAA, 0xBB])
        XCTAssertTrue(harness.receiver.sendMouseData(reverseMouse, isBinary: true))
        let senderGotReverseMouse = await waitUntil(timeoutSeconds: 3.0) {
            harness.senderReceivedRawMessages.snapshot().contains(reverseMouse)
        }
        XCTAssertTrue(senderGotReverseMouse, "Expected TailCore to deliver reverse unreliable 'mouse' binary packet")

        // Verify hot updateStream mid-session (step down cap to 4 Mbps, then raise to 20 Mbps @ 60 fps) keeps video decoding smoothly.
        let initialDecoded = await harness.receiver.waitForDecodedFrames(atLeast: 15, timeoutSeconds: 4.0)
        XCTAssertTrue(initialDecoded, "Expected initial video frames before updateStream")

        XCTAssertTrue(harness.session.updateStream(maxBitrateMbps: 4, updateBitrate: true, fps: 30))
        try? await Task.sleep(for: .milliseconds(350))
        let countAfterDown = harness.receiver.videoCollector.snapshot().count
        let progressedDown = await harness.receiver.waitForDecodedFrames(atLeast: countAfterDown + 10, timeoutSeconds: 3.0)
        XCTAssertTrue(progressedDown, "Video stalled after updateStream(maxBitrateMbps: 4)")

        XCTAssertTrue(harness.session.updateStream(maxBitrateMbps: 20, updateBitrate: true, fps: 60))
        let countAfterUp = harness.receiver.videoCollector.snapshot().count
        let progressedUp = await harness.receiver.waitForDecodedFrames(atLeast: countAfterUp + 12, timeoutSeconds: 3.0)
        XCTAssertTrue(progressedUp, "Video stalled after updateStream(maxBitrateMbps: 20, fps: 60)")

        feed.cancel()
        await feed.value
        harness.close()

        recordScore(String(
            format: "[12] Dual-DC + StreamUpd | mouseRx=%d/12 | clipBytes=%d | revMouse=ok | decoded=%d",
            harness.receiver.receivedMouseMessages.count,
            receivedClipboard?.count ?? 0,
            harness.receiver.videoCollector.snapshot().count
        ))
    }

    // MARK: - Test 13: Phase 2B Mid-Session Real ICE Restart Recovery

    @MainActor
    func test13_MidSessionIceRestartRecovery() async throws {
        try XCTSkipIf(Self.backend?.kind != .tailcore, "Mid-session ICE restart recovery is TailCore-specific")

        func extractSDPAttr(_ sdp: String, prefix: String) -> String? {
            for line in sdp.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix(prefix) {
                    return String(trimmed.dropFirst(prefix.count))
                }
            }
            return nil
        }

        let harness = try await makeConnectedHarness(
            codec: "H264",
            audio: false,
            fps: 30,
            maxBitrateMbps: 12,
            profile: .cleanLAN,
            seed: 0xBEEF_0013
        )
        let disconnected = LockedFlag()
        harness.session.onDisconnected = {
            disconnected.set()
        }

        let feed = startVideoFeed(session: harness.session, width: 1280, height: 720, fps: 30)
        defer {
            feed.cancel()
            harness.close()
        }

        let dcOpen = await harness.receiver.waitUntilDataChannelOpen(timeoutSeconds: 4.0)
        XCTAssertTrue(dcOpen, "Expected initial DataChannel open before ICE restart")
        let initialDecoded = await harness.receiver.waitForDecodedFrames(atLeast: 20, timeoutSeconds: 4.0)
        XCTAssertTrue(initialDecoded, "Expected >= 20 decoded frames before ICE restart")

        let initialOfferUfrag = extractSDPAttr(harness.initialOfferSDP, prefix: "a=ice-ufrag:")
        let initialAnswerUfrag = extractSDPAttr(harness.initialAnswerSDP, prefix: "a=ice-ufrag:")

        // Trigger a genuine libwebrtc ICE restart offer (rotates ice-ufrag/ice-pwd and re-gathers candidates).
        let rawRestartOffer = try await harness.receiver.createIceRestartOffer()
        let restartOfferUfrag = extractSDPAttr(rawRestartOffer, prefix: "a=ice-ufrag:")
        XCTAssertNotNil(restartOfferUfrag)
        XCTAssertNotEqual(restartOfferUfrag, initialOfferUfrag, "Expected libwebrtc ICE restart offer to rotate ice-ufrag")

        let proxiedRestartOffer = harness.proxy.rewriteOfferForSender(rawRestartOffer)
        let rawRestartAnswer = try await harness.session.renegotiateAudio(offerSDP: proxiedRestartOffer)
        let restartAnswer = try XCTUnwrap(rawRestartAnswer, "TailCore returned nil answer for ICE restart offer")

        let restartAnswerUfrag = extractSDPAttr(restartAnswer, prefix: "a=ice-ufrag:")
        XCTAssertNotNil(restartAnswerUfrag)
        XCTAssertNotEqual(restartAnswerUfrag, initialAnswerUfrag, "Expected TailCore ICE restart answer to rotate local ice-ufrag")

        let proxiedRestartAnswer = harness.proxy.rewriteAnswerForReceiver(restartAnswer)
        try await harness.receiver.applyAnswer(proxiedRestartAnswer)

        // Video must keep decoding smoothly past the ICE restart without triggering a disconnect.
        let countAtRestart = harness.receiver.videoCollector.snapshot().count
        let recoveredVideo = await harness.receiver.waitForDecodedFrames(atLeast: countAtRestart + 30, timeoutSeconds: 5.0)
        XCTAssertTrue(recoveredVideo, "Video failed to continue decoding after mid-session ICE restart (stuck at \(harness.receiver.videoCollector.snapshot().count))")
        XCTAssertFalse(disconnected.get(), "Session must NOT fire onDisconnected during a clean mid-session ICE restart")

        // Verify bidirectional DataChannel remains alive after ICE restart.
        let pingToken = "post-ice-restart-ping"
        let pongToken = "post-ice-restart-pong"
        XCTAssertTrue(harness.session.sendDataChannelText(pingToken), "Sender DC send failed after ICE restart")
        let gotPing = await harness.receiver.waitForMessage(where: { $0 == pingToken }, timeoutSeconds: 3.0)
        XCTAssertEqual(gotPing, pingToken, "Receiver did not receive DC message after ICE restart")

        XCTAssertTrue(harness.receiver.sendDataChannelText(pongToken), "Receiver DC send failed after ICE restart")
        let gotPong = await waitUntil(timeoutSeconds: 3.0) {
            harness.senderReceivedMessages.snapshot().contains(pongToken)
        }
        XCTAssertTrue(gotPong, "Sender did not receive DC message after ICE restart")

        let finalDecoded = harness.receiver.videoCollector.snapshot().count
        feed.cancel()
        await feed.value
        harness.close()

        recordScore(String(
            format: "[13] Mid-Session ICE Rst | ufrag=%@->%@ | decoded=%d->%d | dc=bidir-ok | disc=%@",
            initialAnswerUfrag ?? "?",
            restartAnswerUfrag ?? "?",
            countAtRestart,
            finalDecoded,
            disconnected.get() ? "YES" : "no"
        ))
    }

    // MARK: - Test 14: Real Wire-Level RED + ULPFEC Interop & Recovery with Google libwebrtc

    @MainActor
    func test14_RealLibwebrtcRedUlpfecPacketRecovery() async throws {
        try XCTSkipIf(Self.backend?.kind != .tailcore, "Wire-level RED+ULPFEC is TailCore-specific")

        // Realistic 5G / WAN impaired profile: 80ms RTT, 12ms jitter, 4% random media loss.
        let profile5G = UDPImpairmentProxy.Profile(
            oneWayDelayMs: 40,
            jitterMs: 12,
            lossRate: 0.04,
            forwardBandwidthMbps: nil,
            maxQueueDelayMs: 140,
            lossMediaOnly: true
        )
        let harness = try await makeConnectedHarness(
            codec: "H264",
            audio: false,
            fps: 30,
            maxBitrateMbps: 10,
            profile: profile5G,
            seed: 0xBEEF_0014
        )
        let feed = startVideoFeed(
            session: harness.session,
            width: 1280,
            height: 720,
            fps: 30,
            highEntropy: true
        )
        defer {
            feed.cancel()
            harness.close()
        }

        // Verify SDP answer actually negotiated RFC 2198 RED + RFC 5109 ULPFEC with libwebrtc.
        let lowerAnswer = harness.initialAnswerSDP.lowercased()
        XCTAssertTrue(lowerAnswer.contains("red/90000"), "Expected TailCore answer SDP to negotiate red/90000")
        XCTAssertTrue(lowerAnswer.contains("ulpfec/90000"), "Expected TailCore answer SDP to negotiate ulpfec/90000")

        // Stream for ~4.5s so RTCP RR triggers adaptive ULPFEC and libwebrtc receives & decodes FEC packets.
        let gotInitial = await harness.receiver.waitForDecodedFrames(atLeast: 20, timeoutSeconds: 4.0)
        XCTAssertTrue(gotInitial, "Expected receiver to decode initial frames under 4% loss + 80ms RTT")
        try? await Task.sleep(for: .milliseconds(3200))

        let outbound = await harness.session.stats(includeExtended: true)
        let inbound = await harness.receiver.readInboundStats()
        let proxyStats = harness.proxy.snapshotMetrics()
        let decoded = harness.receiver.videoCollector.snapshot().count

        let fecSent = (outbound["fecPacketsSent"] as? NSNumber)?.intValue ?? 0
        let fecOverheadPct = (outbound["fecOverheadPct"] as? NSNumber)?.intValue ?? 0
        let txNack = (outbound["nackCount"] as? NSNumber)?.intValue ?? 0
        let txPli = (outbound["pliCount"] as? NSNumber)?.intValue ?? 0
        let txRtx = (outbound["retransmittedPacketsSent"] as? NSNumber)?.intValue ?? 0

        feed.cancel()
        await feed.value
        harness.close()

        recordScore(String(
            format: "[14] Wire RED+ULPFEC 4%% | decoded=%d | dropRnd=%d | fecTx=%d (%d%%) | nack=%d pli=%d rtx=%d | rxLost=%d",
            decoded,
            proxyStats.packetsDroppedRandomForward,
            fecSent,
            fecOverheadPct,
            txNack,
            txPli,
            txRtx,
            inbound.videoPacketsLost
        ))

        XCTAssertGreaterThan(decoded, 90, "Expected smooth ~30fps decoding under 4% loss + 80ms RTT, got \(decoded)")
        XCTAssertGreaterThan(fecSent, 20, "Expected adaptive ULPFEC controller to emit FEC parity packets under 4% loss")
        XCTAssertLessThanOrEqual(txPli, 2, "Expected ULPFEC bit-exact packet recovery without VideoToolbox decode failures (pli=\(txPli))")
        // Verify real ULPFEC recovery lowers receiver-perceived packetsLost below raw forward drops.
        XCTAssertLessThan(inbound.videoPacketsLost, proxyStats.packetsDroppedRandomForward, "Expected ULPFEC to reduce receiver-perceived packetsLost below raw dropped packets (rxLost=\(inbound.videoPacketsLost) dropRnd=\(proxyStats.packetsDroppedRandomForward))")

        // Part 2: Pure ULPFEC bit-exact recovery proof with ZERO RTX (no rtx/90000 in SDP).
        // Inject 6 targeted single-packet media drops (1st packet of 6 distinct frames, never dropping
        // FEC packets) under 50ms RTT + 14ms jitter so adaptive ULPFEC activates with 0 RTX available.
        // Every dropped media packet MUST be bit-for-bit reconstructed by libwebrtc's UlpfecReceiver
        // or decoding stalls for 3s and fires PLI!
        let pureProxy = try UDPImpairmentProxy(
            profile: UDPImpairmentProxy.Profile(
                oneWayDelayMs: 25,
                jitterMs: 22,
                lossRate: 0.0,
                forwardBandwidthMbps: nil,
                maxQueueDelayMs: 140,
                lossMediaOnly: true
            ),
            seed: 0xFEC0_0014
        )
        let pureReceiver = BlackBoxReceiverPeer()
        let pureSession = try XCTUnwrap(Self.backend).makeSession()
        let pureConnected = LockedFlag()
        pureSession.onConnected = { pureConnected.set() }

        let rawPureOffer = try await pureReceiver.createInitialOffer(preferredCodec: "H264", audio: false)
        let noRtxOffer = Self.stripVideoRTXFromSDP(rawPureOffer)
        let proxiedPureOffer = pureProxy.rewriteOfferForSender(noRtxOffer)
        let pureAns = try await pureSession.negotiateOffer(
            MediaTransportOfferOptions(
                sdp: proxiedPureOffer,
                fps: 30,
                maxBitrateMbps: 10,
                codec: "H264",
                preferredCodec: "H264",
                audio: false,
                hostIPs: ["127.0.0.1"],
                direct: true
            ),
            onNegotiated: nil
        )
        XCTAssertTrue(pureAns.sdp.lowercased().contains("red/90000"), "Expected RED in no-RTX answer")
        XCTAssertTrue(pureAns.sdp.lowercased().contains("ulpfec/90000"), "Expected ULPFEC in no-RTX answer")
        XCTAssertFalse(pureAns.sdp.lowercased().contains("rtx/90000"), "Expected zero RTX in pure-ULPFEC answer")

        try await pureReceiver.applyAnswer(pureProxy.rewriteAnswerForReceiver(pureAns.sdp))
        let pureReady = await pureReceiver.waitUntilConnected(timeoutSeconds: 5.0)
        XCTAssertTrue(pureReady, "Pure ULPFEC receiver failed to connect")

        let pureFeed = startVideoFeed(session: pureSession, width: 1280, height: 720, fps: 30, highEntropy: true)
        let pureInit = await pureReceiver.waitForDecodedFrames(atLeast: 20, timeoutSeconds: 4.0)
        XCTAssertTrue(pureInit, "Pure ULPFEC receiver failed initial decode")

        // Wait briefly for initial RTCP RR so adaptive FEC sees WAN jitter and engages ULPFEC.
        for _ in 0..<25 {
            let st = await pureSession.stats(includeExtended: true)
            if ((st["fecPacketsSent"] as? NSNumber)?.intValue ?? 0) > 0 { break }
            try? await Task.sleep(for: .milliseconds(120))
        }
        // Trigger 6 targeted single-packet media drops spaced 350ms apart with ZERO RTX!
        let decodedBeforeDrops = pureReceiver.videoCollector.snapshot().count
        let outBeforeDrops = await pureSession.stats(includeExtended: true)
        let pliBeforeDrops = (outBeforeDrops["pliCount"] as? NSNumber)?.intValue ?? 0
        for _ in 0..<6 {
            pureProxy.dropNextNewVideoRTPTimestamp(count: 1)
            try? await Task.sleep(for: .milliseconds(350))
        }
        try? await Task.sleep(for: .milliseconds(900))

        let pureOut = await pureSession.stats(includeExtended: true)
        let pureIn = await pureReceiver.readInboundStats()
        let pureProxyStats = pureProxy.snapshotMetrics()
        let pureDecoded = pureReceiver.videoCollector.snapshot().count
        let pureDeltaDecoded = pureDecoded - decodedBeforeDrops
        let pureFecSent = (pureOut["fecPacketsSent"] as? NSNumber)?.intValue ?? 0
        let pureRtxSent = (pureOut["retransmittedPacketsSent"] as? NSNumber)?.intValue ?? 0
        let purePli = (pureOut["pliCount"] as? NSNumber)?.intValue ?? 0
        let pureDeltaPli = max(0, purePli - pliBeforeDrops)

        pureFeed.cancel()
        await pureFeed.value
        pureSession.close()
        pureReceiver.close()
        pureProxy.stop()

        recordScore(String(
            format: "[14b] Pure ULPFEC (0 RTX)| dDecoded=%d (tot=%d) | drop1Pkt=%d | fecTx=%d | rtx=%d | dPLI=%d | rxLost=%d",
            pureDeltaDecoded,
            pureDecoded,
            pureProxyStats.packetsDroppedBurstForward,
            pureFecSent,
            pureRtxSent,
            pureDeltaPli,
            pureIn.videoPacketsLost
        ))

        XCTAssertEqual(pureRtxSent, 0, "Expected zero RTX packets in pure-ULPFEC proof")
        XCTAssertEqual(pureProxyStats.packetsDroppedBurstForward, 6, "Expected all 6 targeted single-packet media drops to fire")
        XCTAssertGreaterThan(pureFecSent, 15, "Expected ULPFEC parity packets emitted in pure-ULPFEC mode")
        XCTAssertEqual(pureDeltaPli, 0, "Expected ZERO PLI across 6 dropped media packets with 0 RTX (proving bit-exact libwebrtc ULPFEC recovery!)")
        XCTAssertGreaterThanOrEqual(pureDeltaDecoded, 60, "Expected continuous ~30fps decoding across 6 dropped media packets with 0 RTX, got \(pureDeltaDecoded)")
    }

    // MARK: - Test 15: Real H.265/HEVC + RED/ULPFEC under High-RTT Relay (320ms RTT, 2 Mbps)

    @MainActor
    func test15_RealLibwebrtcH265RedUlpfecUnderRelay() async throws {
        try XCTSkipIf(Self.backend?.kind != .tailcore, "H.265 RED+ULPFEC test is TailCore-specific")

        // Reproduce the exact real-device relay:lax profile (320ms RTT, 20ms jitter, 2 Mbps cap, H.265).
        let relayProfile = UDPImpairmentProxy.Profile(
            oneWayDelayMs: 160,
            jitterMs: 20,
            lossRate: 0.02,
            forwardBandwidthMbps: 2.5,
            maxQueueDelayMs: 220,
            lossMediaOnly: true
        )
        let harness = try await makeConnectedHarness(
            codec: "H265",
            audio: false,
            fps: 30,
            maxBitrateMbps: 2,
            profile: relayProfile,
            seed: 0xBEEF_0015
        )
        let feed = startVideoFeed(
            session: harness.session,
            width: 1110,
            height: 720,
            fps: 30,
            highEntropy: true
        )
        defer {
            feed.cancel()
            harness.close()
        }

        let gotInitial = await harness.receiver.waitForDecodedFrames(atLeast: 10, timeoutSeconds: 5.0)
        try? await Task.sleep(for: .milliseconds(3500))

        let outbound = await harness.session.stats(includeExtended: true)
        let inbound = await harness.receiver.readInboundStats()
        let decoded = harness.receiver.videoCollector.snapshot().count
        let encoded = (outbound["framesEncoded"] as? NSNumber)?.intValue ?? 0
        let fecSent = (outbound["fecPacketsSent"] as? NSNumber)?.intValue ?? 0
        let fecPct = (outbound["fecOverheadPct"] as? NSNumber)?.intValue ?? 0
        let txPli = (outbound["pliCount"] as? NSNumber)?.intValue ?? 0
        let txKf = (outbound["keyFramesEncoded"] as? NSNumber)?.intValue ?? 0
        let pacerDrop = (outbound["framesDroppedPacer"] as? NSNumber)?.intValue ?? 0
        let rxKf = inbound.videoKeyFramesDecoded

        feed.cancel()
        await feed.value
        harness.close()

        let line = String(
            format: "[15] H.265 Relay 320ms   | init=%@ | enc=%d dec=%d (txKf=%d rxKf=%d) | pacerDrop=%d | fecTx=%d (%d%%) | pli=%d rxLost=%d | hasRed=%@",
            gotInitial ? "Y" : "N",
            encoded,
            decoded,
            txKf,
            rxKf,
            pacerDrop,
            fecSent,
            fecPct,
            txPli,
            inbound.videoPacketsLost,
            harness.initialAnswerSDP.lowercased().contains("red/90000") ? "Y" : "N"
        )
        recordScore(line)
        print(line)

        XCTAssertTrue(gotInitial, "Expected H.265 to decode initial frames under 320ms relay: \(line)")
        XCTAssertGreaterThan(decoded, rxKf + 20, "Expected H.265 P-frames (not only keyframes!) to decode under 320ms relay: \(line)")
    }

    private static func stripVideoRTXFromSDP(_ sdp: String) -> String {
        let lines = sdp.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        var inVideo = false
        var rtxPTs = Set<String>()
        for line in lines {
            if line.hasPrefix("m=") { inVideo = line.hasPrefix("m=video ") }
            if inVideo, line.hasPrefix("a=rtpmap:"), line.lowercased().contains(" rtx/") {
                let rest = line.dropFirst("a=rtpmap:".count)
                if let pt = rest.split(separator: " ").first { rtxPTs.insert(String(pt)) }
            }
        }
        inVideo = false
        var out: [String] = []
        for line in lines {
            if line.hasPrefix("m=") {
                inVideo = line.hasPrefix("m=video ")
                if inVideo {
                    let parts = line.split(separator: " ").map(String.init)
                    if parts.count > 3 {
                        let filtered = parts[0..<3] + parts[3...].filter { !rtxPTs.contains($0) }
                        out.append(filtered.joined(separator: " "))
                        continue
                    }
                }
            }
            if inVideo {
                if line.hasPrefix("a=rtpmap:") || line.hasPrefix("a=fmtp:") || line.hasPrefix("a=rtcp-fb:") {
                    if let colon = line.firstIndex(of: ":") {
                        let rest = line[line.index(after: colon)...]
                        if let pt = rest.split(separator: " ").first, rtxPTs.contains(String(pt)) {
                            continue
                        }
                    }
                }
                if line.hasPrefix("a=rtcp-fb:") && line.lowercased().hasSuffix(" nack") {
                    continue
                }
            }
            out.append(line)
        }
        return out.joined(separator: "\r\n") + "\r\n"
    }
}
