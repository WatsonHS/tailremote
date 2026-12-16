import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import WebRTC

/// Hardware VideoToolbox HEVC (H.265) decoder plugged into Google libwebrtc (`stasel/WebRTC`)
/// so iOS negotiates and hardware-decodes 4K60/120 HEVC directly into Metal-compatible
/// `CVPixelBuffer` surfaces for zero-copy rendering in `RTCMTLVideoView`.
final class VideoToolboxHEVCDecoder: NSObject, RTCVideoDecoder {
    private var callback: RTCVideoDecoderCallback?
    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var vps: Data?
    private var sps: Data?
    private var pps: Data?
    private var decodedCount: UInt64 = 0

    func setCallback(_ callback: @escaping RTCVideoDecoderCallback) {
        self.callback = callback
    }

    func startDecode(withNumberOfCores numberOfCores: Int32) -> Int {
        0
    }

    func release() -> Int {
        invalidateSession()
        vps = nil
        sps = nil
        pps = nil
        callback = nil
        return 0
    }

    func implementationName() -> String {
        "VideoToolbox HEVC Decoder"
    }

    func decode(
        _ encodedImage: RTCEncodedImage,
        missingFrames: Bool,
        codecSpecificInfo info: RTCCodecSpecificInfo?,
        renderTimeMs: Int64
    ) -> Int {
        let nalUnits = Self.splitAnnexB(encodedImage.buffer)
        guard !nalUnits.isEmpty else { return 0 }

        var paramSetsChanged = false
        var vclUnits: [Data] = []
        vclUnits.reserveCapacity(nalUnits.count)

        for nal in nalUnits {
            guard !nal.isEmpty else { continue }
            let nalType = (nal[0] >> 1) & 0x3F
            switch nalType {
            case 32: // VPS
                if vps != nal {
                    vps = nal
                    paramSetsChanged = true
                }
            case 33: // SPS
                if sps != nal {
                    sps = nal
                    paramSetsChanged = true
                }
            case 34: // PPS
                if pps != nal {
                    pps = nal
                    paramSetsChanged = true
                }
            case 39, 40: // Prefix/Suffix SEI
                continue
            default:
                vclUnits.append(nal)
            }
        }

        if paramSetsChanged || session == nil {
            guard let vps, let sps, let pps else {
                // Return error on missing parameter sets so libwebrtc requests a keyframe if needed.
                return -1
            }
            if !configureSession(vps: vps, sps: sps, pps: pps) {
                return -1
            }
        }

        guard let session, let formatDescription, !vclUnits.isEmpty else { return 0 }

        var totalLen = 0
        for nal in vclUnits {
            totalLen += 4 + nal.count
        }
        var hvcc = Data()
        hvcc.reserveCapacity(totalLen)
        for nal in vclUnits {
            var lenBE = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &lenBE) { hvcc.append(contentsOf: $0) }
            hvcc.append(nal)
        }

        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: totalLen,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: totalLen,
            flags: 0,
            blockBufferOut: &blockBuffer
        ) == kCMBlockBufferNoErr, let blockBuffer else {
            return -1
        }

        let copyStatus = hvcc.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: totalLen
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return -1 }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = totalLen
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(encodedImage.timeStamp), timescale: 90_000),
            decodeTimeStamp: .invalid
        )
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        ) == noErr, let sampleBuffer else {
            return -1
        }

        let rtpTimestamp = Int32(bitPattern: encodedImage.timeStamp)
        let timestampNs = Int64(encodedImage.timeStamp) * 1_000_000 / 90
        let cb = callback
        var flagsOut = VTDecodeInfoFlags()

        let status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [],
            infoFlagsOut: &flagsOut
        ) { [weak self] decodeStatus, _, imageBuffer, _, _ in
            guard decodeStatus == noErr, let imageBuffer, let cb else {
                if decodeStatus != noErr {
                    NSLog("[TailRemoteIOS] VideoToolboxHEVCDecoder async error: %d", decodeStatus)
                }
                return
            }
            if let self {
                self.decodedCount += 1
                if self.decodedCount == 1 {
                    NSLog("[TailRemoteIOS] VideoToolboxHEVCDecoder first decoded frame: %zux%zu fmt=0x%08X",
                          CVPixelBufferGetWidth(imageBuffer),
                          CVPixelBufferGetHeight(imageBuffer),
                          CVPixelBufferGetPixelFormatType(imageBuffer))
                }
            }
            let frame = RTCVideoFrame(
                buffer: RTCCVPixelBuffer(pixelBuffer: imageBuffer),
                rotation: ._0,
                timeStampNs: timestampNs
            )
            frame.timeStamp = rtpTimestamp
            cb(frame)
        }

        if status == kVTInvalidSessionErr || status == kVTVideoDecoderMalfunctionErr {
            // iOS invalidates VTDecompressionSession across app backgrounding; rebuild on next frame.
            NSLog("[TailRemoteIOS] VideoToolboxHEVCDecoder session invalidated (%d); rebuilding", status)
            invalidateSession()
            if let vps, let sps, let pps {
                _ = configureSession(vps: vps, sps: sps, pps: pps)
            }
            return -1
        }
        if status != noErr {
            NSLog("[TailRemoteIOS] VideoToolboxHEVCDecoder decode error: %d", status)
            return -1
        }
        return 0
    }

    private func invalidateSession() {
        if let old = session {
            VTDecompressionSessionWaitForAsynchronousFrames(old)
            VTDecompressionSessionInvalidate(old)
            session = nil
        }
        formatDescription = nil
    }

    private func configureSession(vps: Data, sps: Data, pps: Data) -> Bool {
        invalidateSession()

        var formatDesc: CMVideoFormatDescription?
        let status: OSStatus = vps.withUnsafeBytes { vPtr in
            sps.withUnsafeBytes { sPtr in
                pps.withUnsafeBytes { pPtr in
                    guard let vBase = vPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                          let sBase = sPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                          let pBase = pPtr.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                        return -1
                    }
                    let pointers: [UnsafePointer<UInt8>] = [vBase, sBase, pBase]
                    let sizes: [Int] = [vps.count, sps.count, pps.count]
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 3,
                        parameterSetPointers: pointers,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &formatDesc
                    )
                }
            }
        }
        guard status == noErr, let formatDesc else {
            NSLog("[TailRemoteIOS] VideoToolboxHEVCDecoder formatDesc failed: %d", status)
            return false
        }

        let destAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]

        var newSession: VTDecompressionSession?
        let createStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDesc,
            decoderSpecification: nil,
            imageBufferAttributes: destAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )
        guard createStatus == noErr, let newSession else {
            NSLog("[TailRemoteIOS] VideoToolboxHEVCDecoder session create failed: %d", createStatus)
            return false
        }

        _ = VTSessionSetProperty(newSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        self.formatDescription = formatDesc
        self.session = newSession
        return true
    }

    static func splitAnnexB(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        let n = bytes.count
        var starts: [(offset: Int, prefixLen: Int)] = []
        var i = 0
        while i + 2 < n {
            if bytes[i] == 0 && bytes[i + 1] == 0 {
                if bytes[i + 2] == 1 {
                    starts.append((i, 3))
                    i += 3
                    continue
                } else if i + 3 < n && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                    starts.append((i, 4))
                    i += 4
                    continue
                }
            }
            i += 1
        }
        guard !starts.isEmpty else { return [] }
        var units: [Data] = []
        units.reserveCapacity(starts.count)
        for idx in 0..<starts.count {
            let start = starts[idx].offset + starts[idx].prefixLen
            let end = idx + 1 < starts.count ? starts[idx + 1].offset : n
            if end > start {
                units.append(Data(bytes[start..<end]))
            }
        }
        return units
    }
}

/// Decoder factory combining Apple VideoToolbox HEVC (H.265) with libwebrtc's default decoders
/// (hardware H.264 High Level 5.2, VP8, VP9, AV1).
final class TailRemoteVideoDecoderFactory: NSObject, RTCVideoDecoderFactory {
    private let base = RTCDefaultVideoDecoderFactory()

    func createDecoder(_ info: RTCVideoCodecInfo) -> RTCVideoDecoder? {
        if info.name.uppercased() == "H265" {
            return VideoToolboxHEVCDecoder()
        }
        return base.createDecoder(info)
    }

    func supportedCodecs() -> [RTCVideoCodecInfo] {
        var codecs = base.supportedCodecs()
        let h264High = RTCVideoCodecInfo(name: "H264", parameters: [
            "profile-level-id": "640034",
            "packetization-mode": "1",
            "level-asymmetry-allowed": "1"
        ])
        if !codecs.contains(where: {
            $0.name.uppercased() == "H264" &&
            $0.parameters["profile-level-id"]?.lowercased() == "640034" &&
            $0.parameters["packetization-mode"] == "1"
        }) {
            codecs.insert(h264High, at: 0)
        }
        if !codecs.contains(where: { $0.name.uppercased() == "H265" }) {
            codecs.insert(RTCVideoCodecInfo(name: "H265", parameters: [
                "profile-id": "1",
                "level-id": "156",
                "tier-flag": "0",
                "tx-mode": "SRST"
            ]), at: 0)
        }
        return codecs
    }
}
