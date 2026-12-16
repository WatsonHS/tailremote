import XCTest
@testable import TailRemoteIOS

final class TailRemoteIOSTests: XCTestCase {
    func testNALFrameParserHEVC() {
        let nals: [[UInt8]] = [
            [32 << 1, 0x01, 0x0C, 0x01],
            [33 << 1, 0x01, 0x01, 0x60],
            [34 << 1, 0x01, 0xC1, 0x72],
            [19 << 1, 0x01, 0xDE, 0xAD, 0xBE, 0xEF]
        ]
        var buf: [UInt8] = []
        for nal in nals {
            let l = UInt32(nal.count)
            buf.append(UInt8((l >> 24) & 0xFF))
            buf.append(UInt8((l >> 16) & 0xFF))
            buf.append(UInt8((l >> 8) & 0xFF))
            buf.append(UInt8(l & 0xFF))
            buf.append(contentsOf: nal)
        }

        let slices = buf.withUnsafeBufferPointer {
            NALFrameParser.parseLengthPrefixed($0, codec: .h265)
        }
        XCTAssertEqual(slices.count, 4)
        XCTAssertEqual(slices.map(\.nalType), [32, 33, 34, 19])
        XCTAssertTrue(NALFrameParser.isKeyframe(nalType: slices[3].nalType, codec: .h265))
        XCTAssertFalse(NALFrameParser.isVCL(nalType: slices[0].nalType, codec: .h265))
        XCTAssertTrue(NALFrameParser.isVCL(nalType: slices[3].nalType, codec: .h265))
    }

    func testNALFrameParserH264() {
        let sps: [UInt8] = [0x67, 0x64, 0x00, 0x34]
        let pps: [UInt8] = [0x68, 0xEE, 0x3C, 0x80]
        let idr: [UInt8] = [0x65, 0x88, 0x84]
        var buf: [UInt8] = []
        for nal in [sps, pps, idr] {
            let l = UInt32(nal.count)
            buf.append(contentsOf: [UInt8((l >> 24) & 0xFF), UInt8((l >> 16) & 0xFF), UInt8((l >> 8) & 0xFF), UInt8(l & 0xFF)])
            buf.append(contentsOf: nal)
        }

        let slices = buf.withUnsafeBufferPointer {
            NALFrameParser.parseLengthPrefixed($0, codec: .h264)
        }
        XCTAssertEqual(slices.count, 3)
        XCTAssertEqual(slices.map(\.nalType), [7, 8, 5])
        XCTAssertTrue(NALFrameParser.isKeyframe(nalType: 5, codec: .h264))
    }

    func testOpusFramesPerPacket() {
        XCTAssertEqual(OpusAudioPlayer.framesPerOpusPacket(Data([UInt8(31 << 3)])), 960)
        XCTAssertEqual(OpusAudioPlayer.framesPerOpusPacket(Data([UInt8(30 << 3)])), 480)
        XCTAssertEqual(OpusAudioPlayer.framesPerOpusPacket(Data([UInt8((31 << 3) | 1)])), 1920)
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
}
