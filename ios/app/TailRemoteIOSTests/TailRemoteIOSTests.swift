import AVFoundation
import CoreMedia
import CoreVideo
import UIKit
import VideoToolbox
import WebRTC
import XCTest
@testable import TailRemoteIOS

final class TailRemoteIOSTests: XCTestCase {
    func testAnnexBSplitHEVC() {
        let vps: [UInt8] = [32 << 1, 0x01, 0x0C, 0x01]
        let sps: [UInt8] = [33 << 1, 0x01, 0x01, 0x60]
        let pps: [UInt8] = [34 << 1, 0x01, 0xC1, 0x72]
        let idr: [UInt8] = [19 << 1, 0x01, 0xDE, 0xAD, 0xBE, 0xEF]

        var stream = Data()
        stream.append(contentsOf: [0, 0, 0, 1] + vps)
        stream.append(contentsOf: [0, 0, 1] + sps)
        stream.append(contentsOf: [0, 0, 0, 1] + pps)
        stream.append(contentsOf: [0, 0, 0, 1] + idr)

        let units = VideoToolboxHEVCDecoder.splitAnnexB(stream)
        XCTAssertEqual(units.count, 4)
        XCTAssertEqual(units[0], Data(vps))
        XCTAssertEqual(units[1], Data(sps))
        XCTAssertEqual(units[2], Data(pps))
        XCTAssertEqual(units[3], Data(idr))
    }

    func testInputBinaryEncoderMatchesWireProtocol() {
        let move = InputBinaryEncoder.encodeMouseMove(x: 0.5, y: 1.0, modifiers: 0x03, seq: 42)
        XCTAssertEqual(move.count, 10)
        XCTAssertEqual(move[0], 0x01)
        XCTAssertEqual(move[1], 0x03)
        // x = round(0.5 * 65535) = 32768 = 0x8000 (LE: 0x00, 0x80)
        XCTAssertEqual(move[2], 0x00)
        XCTAssertEqual(move[3], 0x80)
        // y = 65535 = 0xFFFF
        XCTAssertEqual(move[4], 0xFF)
        XCTAssertEqual(move[5], 0xFF)
        // seq = 42 LE
        XCTAssertEqual(move[6], 42)
        XCTAssertEqual(move[7], 0)

        let btn = InputBinaryEncoder.encodeMouseButton(down: true, button: 2, x: 0.0, y: 0.0, modifiers: 0x01, seq: 7)
        XCTAssertEqual(btn.count, 11)
        XCTAssertEqual(btn[0], 0x02)
        XCTAssertEqual(btn[1], 0x01)
        XCTAssertEqual(btn[2], 2)

        let key = InputBinaryEncoder.encodeKey(down: true, code: "KeyA", modifiers: 0x08, isRepeat: true)
        XCTAssertEqual(key, Data([0x05, 0x08, 0x01, 0x04, 0x4B, 0x65, 0x79, 0x41]))

        let wheel = InputBinaryEncoder.encodeWheel(x: 0.25, y: 0.75, dx: 0, dy: -12.5, isPixel: true, hasCoords: true, modifiers: 0)
        XCTAssertEqual(wheel.count, 15)
        XCTAssertEqual(wheel[0], 0x04)
        XCTAssertEqual(wheel[2], 0x03)
    }

    func testKeyCodeMapper() {
        XCTAssertEqual(KeyCodeMapper.w3cCode(for: .keyboardA), "KeyA")
        XCTAssertEqual(KeyCodeMapper.w3cCode(for: .keyboardReturnOrEnter), "Enter")
        XCTAssertEqual(KeyCodeMapper.w3cCode(for: .keyboardLeftGUI), "MetaLeft")
        let mapped = KeyCodeMapper.w3cCode(forASCIICharacter: "C")
        XCTAssertEqual(mapped?.code, "KeyC")
        XCTAssertEqual(mapped?.needsShift, true)
    }

    @MainActor
    func testVideoFrameAspectFit() {
        // Standard landscape iPhone
        let rect = InputController.videoFrame(
            in: CGSize(width: 844, height: 390),
            videoSize: CGSize(width: 1920, height: 1080)
        )
        XCTAssertEqual(rect.height, 390, accuracy: 0.5)
        XCTAssertEqual(rect.width, 390 * (16.0 / 9.0), accuracy: 0.5)
        XCTAssertEqual(rect.midX, 422, accuracy: 0.5)

        // iPhone Duo unfolded inner landscape (951 x 669 points, ~1.42 aspect)
        let duoRect = InputController.videoFrame(
            in: CGSize(width: 951, height: 669),
            videoSize: CGSize(width: 2560, height: 1440)
        )
        XCTAssertEqual(duoRect.width, 951, accuracy: 0.5)
        XCTAssertEqual(duoRect.height, 951 / (16.0 / 9.0), accuracy: 0.5)
    }

    func testDuoTabletopLaptopModeDetection() {
        // iPhone Duo unfolded landscape with horizontal hinge division at y=330..338
        let metrics = DuoLayoutMetrics.resolve(
            containerSize: CGSize(width: 951, height: 669),
            divisionRects: [CGRect(x: 0, y: 330, width: 951, height: 8)],
            occlusionRects: [CGRect(x: 440, y: 8, width: 32, height: 32)],
            autoTabletopEnabled: true,
            manualLaptopMode: false
        )
        XCTAssertTrue(metrics.isUnfoldedWide)
        XCTAssertTrue(metrics.posture.isTabletop)
        if case .tabletop(let topH, let hingeH, let bottomH) = metrics.posture {
            XCTAssertEqual(topH, 330, accuracy: 0.1)
            XCTAssertEqual(hingeH, 8, accuracy: 0.1)
            XCTAssertEqual(bottomH, 331, accuracy: 0.1)
        } else {
            XCTFail("Expected .tabletop posture for horizontal hinge division")
        }
        XCTAssertEqual(metrics.topOcclusionClearance(baseSafeTop: 0), 46, accuracy: 0.1)
    }

    func testDuoFoldedCoverScreenIsCompactFlat() {
        // iPhone Duo folded outer cover display (466 x 678 points)
        let metrics = DuoLayoutMetrics.resolve(
            containerSize: CGSize(width: 466, height: 678),
            divisionRects: [],
            occlusionRects: [],
            autoTabletopEnabled: true,
            manualLaptopMode: false
        )
        XCTAssertFalse(metrics.isUnfoldedWide)
        XCTAssertEqual(metrics.posture, .flat)
    }

    func testDuoBookVerticalDivisionAndManualLaptopMode() {
        let bookMetrics = DuoLayoutMetrics.resolve(
            containerSize: CGSize(width: 669, height: 951),
            divisionRects: [CGRect(x: 330, y: 0, width: 8, height: 951)],
            occlusionRects: [],
            autoTabletopEnabled: true,
            manualLaptopMode: false
        )
        XCTAssertTrue(bookMetrics.isUnfoldedWide)
        if case .book(let leftW, let hingeW, let rightW) = bookMetrics.posture {
            XCTAssertEqual(leftW, 330, accuracy: 0.1)
            XCTAssertEqual(hingeW, 8, accuracy: 0.1)
            XCTAssertEqual(rightW, 331, accuracy: 0.1)
        } else {
            XCTFail("Expected .book posture for vertical hinge division")
        }

        let manual = DuoLayoutMetrics.resolve(
            containerSize: CGSize(width: 669, height: 951),
            divisionRects: [],
            occlusionRects: [],
            autoTabletopEnabled: true,
            manualLaptopMode: true
        )
        XCTAssertTrue(manual.posture.isTabletop)
    }

    func testNodeStatusAndHostStatusDecodeNullArraysSafely() throws {
        let nodeJSON = #"{"state":"starting","tailscaleIPs":null,"selfDNSName":"","selfName":"","tailnetName":"","loginName":""}"#
        let status = try JSONDecoder().decode(NodeStatus.self, from: Data(nodeJSON.utf8))
        XCTAssertEqual(status.state, "starting")
        XCTAssertEqual(status.tailscaleIPs, [])

        let hostJSON = #"{"name":"Mac","platform":"darwin","url":"https://mac:7443","connections":0,"displays":null,"codecs":null,"screenRecording":true,"accessibility":true}"#
        let host = try JSONDecoder().decode(HostStatus.self, from: Data(hostJSON.utf8))
        XCTAssertEqual(host.displays, [])
        XCTAssertEqual(host.codecs, [])
    }

    func testLibWebRTCOfferNegotiatesHEVCAndGathersLoopbackCandidate() async throws {
        let manager = WebRTCSessionManager()
        defer { manager.disconnect() }

        var capturedOfferSDP = ""
        struct AbortAfterOffer: Error {}

        do {
            try await manager.connect(
                preferredCodec: "auto",
                audioEnabled: true,
                negotiateOffer: { offerSDP in
                    capturedOfferSDP = offerSDP
                    throw AbortAfterOffer()
                },
                fetchRelayStats: { nil }
            )
            XCTFail("Expected AbortAfterOffer")
        } catch is AbortAfterOffer {
            // Expected short-circuit right after ICE gathering
        }

        XCTAssertTrue(capturedOfferSDP.contains("H265/90000"), "Offer SDP should advertise H265/90000 via VideoToolboxHEVCDecoder")
        XCTAssertTrue(capturedOfferSDP.contains("H264/90000"), "Offer SDP should retain H264/90000 fallback")
        XCTAssertTrue(capturedOfferSDP.contains("rtx/90000"), "Offer SDP should include RTX")
        XCTAssertTrue(capturedOfferSDP.contains("webrtc-datachannel"), "Offer SDP should include DataChannel m-section")
        XCTAssertTrue(capturedOfferSDP.contains(" 127.0.0.1 "), "Offer SDP must gather a 127.0.0.1 loopback UDP candidate for tsnet UDP relay")
    }

    // MARK: - Automated Regression Gates (Audio TCC, Non-Black Video Render, HEVC Codec, E2E WebRTC, Wi-Fi -> Cellular)

    func testPlaybackOnlyAudioDeviceStartsWithoutMicAndPlistHasUsageDescription() {
        let appBundle = Bundle(for: TailBridgeClient.self)
        let micUsage = appBundle.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") as? String
        XCTAssertNotNil(micUsage, "Info.plist must keep NSMicrophoneUsageDescription belt-and-suspenders key")
        XCTAssertFalse((micUsage ?? "").isEmpty)

        let device = PlaybackOnlyAudioDevice()
        XCTAssertFalse(device.isRecording)
        XCTAssertEqual(device.outputNumberOfChannels, 2)
        XCTAssertTrue(device.initializePlayout(), "PlaybackOnlyAudioDevice must initialize RemoteIO output without mic access")
        XCTAssertTrue(device.startPlayout(), "PlaybackOnlyAudioDevice must start playout cleanly")
        XCTAssertEqual(AVAudioSession.sharedInstance().category, .playback)
        XCTAssertFalse(device.isRecording, "PlaybackOnlyAudioDevice must never enable recording")
        XCTAssertTrue(device.stopPlayout())
        XCTAssertTrue(device.terminateDevice())
    }

    @MainActor
    func testPixelBufferVideoRendererRendersNonBlackFramesWithoutFailure() throws {
        let renderer = PixelBufferVideoRenderer()
        let hostView = UIView(frame: CGRect(x: 0, y: 0, width: 400, height: 225))
        renderer.displayLayer.frame = hostView.bounds
        hostView.layer.addSublayer(renderer.displayLayer)

        var firstFrameFired = false
        var reportedSize: CGSize = .zero
        renderer.onFirstFrameRendered = { firstFrameFired = true }
        renderer.onVideoSizeChanged = { reportedSize = $0 }

        let pb = try Self.makeBrightNV12PixelBuffer(width: 640, height: 360, luma: 185)
        let rtcBuf = RTCCVPixelBuffer(pixelBuffer: pb)

        for i in 0..<5 {
            let frame = RTCVideoFrame(buffer: rtcBuf, rotation: ._0, timeStampNs: Int64(i) * 33_333_333)
            renderer.renderFrame(frame)
        }
        renderer.waitForPendingRender()

        XCTAssertTrue(firstFrameFired, "onFirstFrameRendered must fire on first frame")
        XCTAssertEqual(renderer.renderedFrameCount(), 5)
        XCTAssertEqual(reportedSize, CGSize(width: 640, height: 360))
        XCTAssertNotEqual(renderer.displayLayer.status, .failed, "AVSampleBufferDisplayLayer must not fail")
        XCTAssertEqual(renderer.enqueueErrorCount(), 0)
        XCTAssertGreaterThan(renderer.lastRenderedFrameMeanLuma(), 150.0, "Rendered pixel buffer must be non-black")
    }

    func testVideoToolboxHEVCDecoderRealEncodeDecodeNonBlack() throws {
        let width = 640
        let height = 360
        let srcPB = try Self.makeBrightNV12PixelBuffer(width: width, height: height, luma: 175)
        let annexB = try Self.encodeSingleHEVCKeyframeAnnexB(pixelBuffer: srcPB)
        XCTAssertGreaterThan(annexB.count, 32, "Encoded HEVC Annex-B keyframe must be non-empty")

        let decoder = VideoToolboxHEVCDecoder()
        defer { _ = decoder.release() }

        let decodedExp = expectation(description: "VideoToolboxHEVCDecoder emits decoded CVPixelBuffer")
        var decodedLuma: Double = 0
        var decodedSize: CGSize = .zero
        decoder.setCallback { frame in
            if let cvBuf = frame.buffer as? RTCCVPixelBuffer {
                let pb = cvBuf.pixelBuffer
                decodedSize = CGSize(width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb))
                decodedLuma = PixelBufferVideoRenderer.sampleMeanLuma(pb)
                decodedExp.fulfill()
            }
        }
        XCTAssertEqual(decoder.startDecode(withNumberOfCores: 2), 0)

        let img = RTCEncodedImage()
        img.buffer = annexB
        img.encodedWidth = Int32(width)
        img.encodedHeight = Int32(height)
        img.frameType = .videoFrameKey
        img.timeStamp = 90_000

        let status = decoder.decode(img, missingFrames: false, codecSpecificInfo: nil, renderTimeMs: 0)
        XCTAssertEqual(status, 0, "VideoToolboxHEVCDecoder.decode must succeed on real HEVC Annex-B keyframe")
        wait(for: [decodedExp], timeout: 5.0)

        XCTAssertEqual(decodedSize, CGSize(width: width, height: height))
        XCTAssertGreaterThan(decodedLuma, 120.0, "Decoded HEVC frame must preserve bright non-black luminance")
    }

    func testEndToEndWebRTCLoopbackVideoDecodeRenderAndDataChannels() async throws {
        let manager = WebRTCSessionManager()
        defer { manager.disconnect() }

        // Attach the manager's AVSampleBufferDisplayLayer to an offscreen UIView just like VideoLayerView.
        await MainActor.run {
            let hostView = UIView(frame: CGRect(x: 0, y: 0, width: 480, height: 270))
            manager.displayLayer.frame = hostView.bounds
            hostView.layer.addSublayer(manager.displayLayer)
        }

        let sender = LoopbackWebRTCSender()
        defer { sender.stop() }

        let firstFrameExp = expectation(description: "WebRTCSessionManager renders first decoded remote frame")
        var firstFrameFulfilled = false
        manager.onFirstFrameRendered = {
            if !firstFrameFulfilled {
                firstFrameFulfilled = true
                firstFrameExp.fulfill()
            }
        }

        let connectedExp = expectation(description: "WebRTCSessionManager reaches connected state")
        var connectedFulfilled = false
        manager.onStateChanged = { ev in
            if ev.state == "connected" && !connectedFulfilled {
                connectedFulfilled = true
                connectedExp.fulfill()
            }
        }

        try await manager.connect(
            preferredCodec: "H264",
            audioEnabled: false,
            negotiateOffer: { offerSDP in
                let answerSDP = try await sender.acceptOfferAndCreateAnswer(offerSDP: offerSDP)
                let rawObj: [String: Any] = [
                    "sessionID": "e2e-loopback",
                    "answerSDP": answerSDP,
                    "codec": "H264",
                    "displayID": "sim-0",
                    "relayLocalPort": 0,
                    "relayTSPort": 0,
                    "remoteCandidate": "127.0.0.1"
                ]
                let data = try JSONSerialization.data(withJSONObject: rawObj)
                return try JSONDecoder().decode(NegotiateOfferResponse.self, from: data)
            },
            fetchRelayStats: { nil }
        )

        sender.startPushingBrightFrames(width: 320, height: 180, luma: 180)
        await fulfillment(of: [connectedExp, firstFrameExp], timeout: 10.0)

        // Wait briefly for several frames and for DataChannels to open on both peers.
        let dcDeadline = Date().addingTimeInterval(4.0)
        while !sender.hasBothDataChannelsOpen && Date() < dcDeadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(sender.hasBothDataChannelsOpen, "Both 'input' and 'mouse' DataChannels must open end-to-end")

        // Verify binary input wire protocol over live WebRTC DataChannels.
        manager.sendMouseMove(x: 0.5, y: 0.5, modifiers: 0, dragging: false)
        manager.sendKey(down: true, code: "KeyA", modifiers: 0, isRepeat: false)

        let msgDeadline = Date().addingTimeInterval(3.0)
        while (!sender.receivedMousePacket || !sender.receivedInputPacket) && Date() < msgDeadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(sender.receivedMousePacket, "Sender must receive binary mouse move frame over 'mouse' DataChannel")
        XCTAssertTrue(sender.receivedInputPacket, "Sender must receive binary key frame over 'input' DataChannel")

        // Verify real non-black decoded pixels arrived in PixelBufferVideoRenderer without displayLayer errors.
        try? await Task.sleep(nanoseconds: 350_000_000)
        manager.videoRenderer.waitForPendingRender()
        XCTAssertGreaterThanOrEqual(manager.videoRenderer.renderedFrameCount(), 2)
        XCTAssertGreaterThan(manager.videoRenderer.lastRenderedFrameMeanLuma(), 100.0,
                             "E2E WebRTC decoded frame must be non-black (guards against black-screen regressions)")
        XCTAssertNotEqual(manager.displayLayer.status, .failed)
        XCTAssertEqual(manager.videoRenderer.enqueueErrorCount(), 0)
    }

    func testPhysicalInterfaceSelectorWiFiToCellularWithProxyVPN() {
        // 1) Normal Wi-Fi + Cellular + proxy utun5 -> prefer Wi-Fi en0.
        let wifiAndCell = NetworkInterfaceSnapshot(
            defaultPathSatisfied: true,
            defaultUsesWifi: true,
            defaultUsesCellular: false,
            defaultPhysicalInterfaces: [
                .init(name: "en0", kind: .wifi),
                .init(name: "pdp_ip0", kind: .cellular)
            ],
            wifiMonitorKnown: true,
            wifiMonitorSatisfied: true,
            wifiMonitorInterface: "en0",
            cellularMonitorKnown: true,
            cellularMonitorSatisfied: true,
            cellularMonitorInterface: "pdp_ip0"
        )
        let s1 = PhysicalInterfaceSelector.select(
            snapshot: wifiAndCell,
            linkPolicy: .autoSmart,
            directUDPBypassProxy: true,
            smartFailoverActive: false
        )
        XCTAssertEqual(s1.selectedInterface, "en0")
        XCTAssertTrue(s1.wifiAvailable)
        XCTAssertTrue(s1.cellularAvailable)
        XCTAssertFalse(s1.needsCellularKeepAwake)

        // 2) CRITICAL: Wi-Fi turned OFF while proxy utun5 keeps default path satisfied with STALE en0!
        // Dedicated wifiMonitor is unsatisfied -> MUST immediately switch to pdp_ip0.
        let wifiOffStaleDefault = NetworkInterfaceSnapshot(
            defaultPathSatisfied: true,
            defaultUsesWifi: false,
            defaultUsesCellular: true,
            defaultPhysicalInterfaces: [
                .init(name: "en0", kind: .wifi),
                .init(name: "pdp_ip0", kind: .cellular)
            ],
            wifiMonitorKnown: true,
            wifiMonitorSatisfied: false,
            wifiMonitorInterface: nil,
            cellularMonitorKnown: true,
            cellularMonitorSatisfied: true,
            cellularMonitorInterface: "pdp_ip0"
        )
        let s2 = PhysicalInterfaceSelector.select(
            snapshot: wifiOffStaleDefault,
            linkPolicy: .autoSmart,
            directUDPBypassProxy: true,
            smartFailoverActive: true
        )
        XCTAssertEqual(s2.selectedInterface, "pdp_ip0", "Must switch to pdp_ip0 immediately when Wi-Fi monitor drops")
        XCTAssertFalse(s2.wifiAvailable)
        XCTAssertTrue(s2.cellularAvailable)
        XCTAssertTrue(s2.shouldClearSmartFailover)
        XCTAssertFalse(s2.needsCellularKeepAwake)

        // 3) Wi-Fi Assist / degraded Wi-Fi: iOS demotes en0 and routes default path via cellular.
        let wifiAssist = NetworkInterfaceSnapshot(
            defaultPathSatisfied: true,
            defaultUsesWifi: false,
            defaultUsesCellular: true,
            defaultPhysicalInterfaces: [
                .init(name: "pdp_ip0", kind: .cellular),
                .init(name: "en0", kind: .wifi)
            ],
            wifiMonitorKnown: true,
            wifiMonitorSatisfied: true,
            wifiMonitorInterface: "en0",
            cellularMonitorKnown: true,
            cellularMonitorSatisfied: true,
            cellularMonitorInterface: "pdp_ip0"
        )
        let s3 = PhysicalInterfaceSelector.select(
            snapshot: wifiAssist,
            linkPolicy: .autoSmart,
            directUDPBypassProxy: true,
            smartFailoverActive: false
        )
        XCTAssertEqual(s3.selectedInterface, "pdp_ip0")

        // 4) Force 5G while Wi-Fi remains connected -> selects Dual-SIM pdp_ip1 and activates PDP keep-awake.
        let dualSIM = NetworkInterfaceSnapshot(
            defaultPathSatisfied: true,
            defaultUsesWifi: true,
            defaultUsesCellular: false,
            defaultPhysicalInterfaces: [.init(name: "en0", kind: .wifi)],
            wifiMonitorKnown: true,
            wifiMonitorSatisfied: true,
            wifiMonitorInterface: "en0",
            cellularMonitorKnown: true,
            cellularMonitorSatisfied: true,
            cellularMonitorInterface: "pdp_ip1"
        )
        let s4 = PhysicalInterfaceSelector.select(
            snapshot: dualSIM,
            linkPolicy: .forceCellular,
            directUDPBypassProxy: true,
            smartFailoverActive: false
        )
        XCTAssertEqual(s4.selectedInterface, "pdp_ip1")
        XCTAssertTrue(s4.needsCellularKeepAwake)

        // 5) Proxy / virtual interface names are strictly filtered out.
        XCTAssertTrue(NetworkInterfaceSnapshot.isIgnoredInterfaceName("utun5"))
        XCTAssertTrue(NetworkInterfaceSnapshot.isIgnoredInterfaceName("awdl0"))
        XCTAssertTrue(NetworkInterfaceSnapshot.isIgnoredInterfaceName("lo0"))
        XCTAssertFalse(NetworkInterfaceSnapshot.isIgnoredInterfaceName("en0"))
        XCTAssertFalse(NetworkInterfaceSnapshot.isIgnoredInterfaceName("pdp_ip0"))
    }

    func testDebugLogStorePersistsLogsToDisk() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = DebugLogStore(directory: tmpDir)
        store.write("[netns] physical interface switched en0 -> pdp_ip0")
        store.flushSync()

        let contents = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertTrue(contents.contains("en0 -> pdp_ip0"))
    }

    // MARK: - Test Helpers (Synthetic Non-Black NV12, Real HEVC Encode, Real Loopback WebRTC Sender)

    static func makeBrightNV12PixelBuffer(width: Int, height: Int, luma: UInt8) throws -> CVPixelBuffer {
        var pbOut: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        let st = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attrs as CFDictionary,
            &pbOut
        )
        guard st == kCVReturnSuccess, let pb = pbOut else {
            throw NSError(domain: "TestHelper", code: Int(st), userInfo: [NSLocalizedDescriptionKey: "CVPixelBufferCreate failed"])
        }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        if let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self) {
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            for row in 0..<height {
                memset(yBase.advanced(by: row * yStride), Int32(luma), width)
            }
        }
        if let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1)?.assumingMemoryBound(to: UInt8.self) {
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            for row in 0..<(height / 2) {
                memset(uvBase.advanced(by: row * uvStride), 128, width)
            }
        }
        return pb
    }

    static func encodeSingleHEVCKeyframeAnnexB(pixelBuffer: CVPixelBuffer) throws -> Data {
        let width = Int32(CVPixelBufferGetWidth(pixelBuffer))
        let height = Int32(CVPixelBufferGetHeight(pixelBuffer))

        var sessionOut: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &sessionOut
        )
        guard createStatus == noErr, let session = sessionOut else {
            throw NSError(domain: "HEVCTest", code: Int(createStatus), userInfo: [NSLocalizedDescriptionKey: "VTCompressionSessionCreate(HEVC) failed: \(createStatus)"])
        }
        defer { VTCompressionSessionInvalidate(session) }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTCompressionSessionPrepareToEncodeFrames(session)

        var encodedAnnexB = Data()
        let pts = CMTime(value: 0, timescale: 90_000)
        let frameProps: [CFString: Any] = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue]
        let encodeStatus = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: CMTime(value: 3000, timescale: 90_000),
            frameProperties: frameProps as CFDictionary,
            infoFlagsOut: nil
        ) { status, _, sampleBuffer in
            guard status == noErr, let sampleBuffer else { return }
            let startCode: [UInt8] = [0, 0, 0, 1]
            if let desc = CMSampleBufferGetFormatDescription(sampleBuffer) {
                var paramCount = 0
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    desc, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                    parameterSetCountOut: &paramCount, nalUnitHeaderLengthOut: nil
                )
                for idx in 0..<paramCount {
                    var ptr: UnsafePointer<UInt8>?
                    var len = 0
                    if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                        desc, parameterSetIndex: idx, parameterSetPointerOut: &ptr, parameterSetSizeOut: &len,
                        parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                    ) == noErr, let ptr, len > 0 {
                        encodedAnnexB.append(contentsOf: startCode)
                        encodedAnnexB.append(ptr, count: len)
                    }
                }
            }
            guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
            var totalLen = 0
            var dataPtr: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLen, dataPointerOut: &dataPtr) == kCMBlockBufferNoErr,
                  let dataPtr else { return }
            let raw = UnsafeRawPointer(dataPtr).assumingMemoryBound(to: UInt8.self)
            var offset = 0
            while offset + 4 <= totalLen {
                let nalLen = (Int(raw[offset]) << 24)
                    | (Int(raw[offset + 1]) << 16)
                    | (Int(raw[offset + 2]) << 8)
                    | Int(raw[offset + 3])
                offset += 4
                guard nalLen > 0, offset + nalLen <= totalLen else { break }
                encodedAnnexB.append(contentsOf: startCode)
                encodedAnnexB.append(raw.advanced(by: offset), count: nalLen)
                offset += nalLen
            }
        }
        guard encodeStatus == noErr else {
            throw NSError(domain: "HEVCTest", code: Int(encodeStatus), userInfo: [NSLocalizedDescriptionKey: "VTCompressionSessionEncodeFrame failed: \(encodeStatus)"])
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        return encodedAnnexB
    }
}

/// Real local Google libwebrtc sender peer used by `testEndToEndWebRTCLoopbackVideoDecodeRenderAndDataChannels`
/// to push live encoded video frames and receive binary DataChannel input packets over loopback UDP.
private final class LoopbackWebRTCSender: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate {
    private static let senderAudioDevice = PlaybackOnlyAudioDevice()
    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        let f = RTCPeerConnectionFactory(
            encoderFactory: RTCDefaultVideoEncoderFactory(),
            decoderFactory: RTCDefaultVideoDecoderFactory(),
            audioDevice: senderAudioDevice
        )
        let opts = RTCPeerConnectionFactoryOptions()
        opts.ignoreLoopbackNetworkAdapter = false
        opts.ignoreVPNNetworkAdapter = false
        f.setOptions(opts)
        return f
    }()

    private let lock = NSLock()
    private var pc: RTCPeerConnection?
    private var videoSource: RTCVideoSource?
    private var capturer: RTCVideoCapturer?
    private var inputDC: RTCDataChannel?
    private var mouseDC: RTCDataChannel?
    private var frameTask: Task<Void, Never>?
    private var gatheringComplete = false
    private var gatherWaiters: [CheckedContinuation<Void, Never>] = []

    private(set) var receivedInputPacket = false
    private(set) var receivedMousePacket = false

    var hasBothDataChannelsOpen: Bool {
        lock.withLock {
            inputDC?.readyState == .open && mouseDC?.readyState == .open
        }
    }

    func acceptOfferAndCreateAnswer(offerSDP: String) async throws -> String {
        let cfg = RTCConfiguration()
        cfg.sdpSemantics = .unifiedPlan
        cfg.tcpCandidatePolicy = .disabled
        cfg.bundlePolicy = .maxBundle
        cfg.rtcpMuxPolicy = .require
        cfg.iceServers = []

        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let peer = Self.factory.peerConnection(with: cfg, constraints: constraints, delegate: self) else {
            throw NSError(domain: "LoopbackSender", code: 1)
        }

        let source = Self.factory.videoSource()
        let cap = RTCVideoCapturer(delegate: source)
        let track = Self.factory.videoTrack(with: source, trackId: "sim-video-0")

        lock.withLock {
            self.pc = peer
            self.videoSource = source
            self.capturer = cap
            self.gatheringComplete = false
        }

        try await peer.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: offerSDP))
        if let videoTransceiver = peer.transceivers.first(where: { $0.mediaType == .video }) {
            videoTransceiver.sender.track = track
            videoTransceiver.setDirection(.sendOnly, error: nil)
        } else {
            _ = peer.add(track, streamIds: ["sim-stream"])
        }

        let answer = try await peer.answer(for: constraints)
        try await peer.setLocalDescription(answer)
        await waitForGathering(peer: peer, timeoutSeconds: 2.0)

        guard let sdp = peer.localDescription?.sdp, !sdp.isEmpty else {
            throw NSError(domain: "LoopbackSender", code: 2)
        }
        return sdp
    }

    func startPushingBrightFrames(width: Int, height: Int, luma: UInt8) {
        frameTask?.cancel()
        frameTask = Task.detached(priority: .userInitiated) { [weak self] in
            var idx: Int64 = 0
            while !Task.isCancelled {
                guard let self else { return }
                let (src, cap): (RTCVideoSource?, RTCVideoCapturer?) = self.lock.withLock {
                    (self.videoSource, self.capturer)
                }
                if let src, let cap, let pb = try? TailRemoteIOSTests.makeBrightNV12PixelBuffer(width: width, height: height, luma: luma) {
                    let frame = RTCVideoFrame(
                        buffer: RTCCVPixelBuffer(pixelBuffer: pb),
                        rotation: ._0,
                        timeStampNs: idx * 33_333_333
                    )
                    src.capturer(cap, didCapture: frame)
                    idx += 1
                }
                try? await Task.sleep(nanoseconds: 33_000_000)
            }
        }
    }

    func stop() {
        frameTask?.cancel()
        frameTask = nil
        let (peer, waiters): (RTCPeerConnection?, [CheckedContinuation<Void, Never>]) = lock.withLock {
            let p = pc
            let w = gatherWaiters
            pc = nil
            inputDC = nil
            mouseDC = nil
            videoSource = nil
            capturer = nil
            gatheringComplete = true
            gatherWaiters.removeAll()
            return (p, w)
        }
        for w in waiters { w.resume() }
        peer?.delegate = nil
        peer?.close()
    }

    private func waitForGathering(peer: RTCPeerConnection, timeoutSeconds: Double) async {
        if lock.withLock({ gatheringComplete }) || peer.iceGatheringState == .complete { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await withCheckedContinuation { cont in
                    let done: Bool = self.lock.withLock {
                        if self.gatheringComplete { return true }
                        self.gatherWaiters.append(cont)
                        return false
                    }
                    if done { cont.resume() }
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

    private func finishGathering() {
        let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            gatheringComplete = true
            let w = gatherWaiters
            gatherWaiters.removeAll()
            return w
        }
        for w in waiters { w.resume() }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        if newState == .complete { finishGathering() }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        dataChannel.delegate = self
        lock.withLock {
            if dataChannel.label == "input" { inputDC = dataChannel }
            if dataChannel.label == "mouse" { mouseDC = dataChannel }
        }
    }
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {}
    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        if dataChannel.label == "mouse", buffer.isBinary, buffer.data.first == 0x01 {
            receivedMousePacket = true
        } else if dataChannel.label == "input", buffer.isBinary, buffer.data.first == 0x05 {
            receivedInputPacket = true
        }
    }
}
