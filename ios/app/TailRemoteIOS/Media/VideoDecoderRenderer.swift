import AVFoundation
import CoreMedia
import Foundation
import QuartzCore
import UIKit

enum VideoCodecType: Int32 {
    case h264 = 1
    case h265 = 2
}

struct ParsedNALSlice {
    let offset: Int
    let length: Int
    let nalType: UInt8
}

/// Pure, testable parser for Go's 4-byte big-endian length-prefixed NAL frames.
enum NALFrameParser {
    static func parseLengthPrefixed(_ bytes: UnsafeBufferPointer<UInt8>, codec: VideoCodecType) -> [ParsedNALSlice] {
        var result: [ParsedNALSlice] = []
        result.reserveCapacity(6)
        var off = 0
        let count = bytes.count
        while off + 4 <= count {
            let len = (Int(bytes[off]) << 24)
                | (Int(bytes[off + 1]) << 16)
                | (Int(bytes[off + 2]) << 8)
                | Int(bytes[off + 3])
            off += 4
            guard len > 0, off + len <= count else { break }
            let nalType: UInt8
            switch codec {
            case .h264:
                nalType = bytes[off] & 0x1F
            case .h265:
                nalType = (bytes[off] >> 1) & 0x3F
            }
            result.append(ParsedNALSlice(offset: off, length: len, nalType: nalType))
            off += len
        }
        return result
    }

    static func isKeyframe(nalType: UInt8, codec: VideoCodecType) -> Bool {
        switch codec {
        case .h264:
            return nalType == 5
        case .h265:
            return nalType >= 16 && nalType <= 21
        }
    }

    static func isVCL(nalType: UInt8, codec: VideoCodecType) -> Bool {
        switch codec {
        case .h264:
            return nalType >= 1 && nalType <= 5
        case .h265:
            return nalType <= 31
        }
    }
}

/// Low-latency hardware HEVC / H.264 decoder and display renderer backed by AVSampleBufferDisplayLayer.
final class VideoDecoderRenderer {
    let displayLayer: AVSampleBufferDisplayLayer
    var onVideoSizeChanged: ((CGSize) -> Void)?
    var onNeedsKeyframe: (() -> Void)?
    var onFirstFrameRendered: (() -> Void)?

    private let decodeQueue = DispatchQueue(label: "com.tailremote.ios.video-decode", qos: .userInteractive)
    private let synchronizer: AVSampleBufferRenderSynchronizer
    private var timebaseAnchored = false
    private var activeCodec: VideoCodecType?
    private var formatDescription: CMVideoFormatDescription?
    private var cachedVPS: Data?
    private var cachedSPS: Data?
    private var cachedPPS: Data?
    private var waitingForKeyframe = true
    private var hasRenderedFirstFrame = false
    private var currentVideoSize: CGSize = .zero

    /// 16ms target playout cushion (~1 frame at 60Hz): imperceptible for desktop control,
    /// absorbs 5G NR TDD jitter and prevents RTX frame bursts from colliding on one VSync.
    private static let ptsTimelineOffsetMicros: Int64 = 1_000_000
    private static let targetPlayoutMs: Double = 16.0

    init() {
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
        layer.preventsDisplaySleepDuringVideoPlayback = true
        self.displayLayer = layer

        let sync = AVSampleBufferRenderSynchronizer()
        sync.delaysRateChangeUntilHasSufficientMediaData = false
        if #available(iOS 17.0, *) {
            sync.addRenderer(layer.sampleBufferRenderer)
        } else {
            sync.addRenderer(layer)
        }
        self.synchronizer = sync
    }

    func reset() {
        decodeQueue.async { [weak self] in
            guard let self else { return }
            self.activeCodec = nil
            self.formatDescription = nil
            self.cachedVPS = nil
            self.cachedSPS = nil
            self.cachedPPS = nil
            self.waitingForKeyframe = true
            self.hasRenderedFirstFrame = false
            self.timebaseAnchored = false
            self.flushLayer()
        }
    }

    func recoverFromBackground() {
        decodeQueue.async { [weak self] in
            guard let self else { return }
            self.waitingForKeyframe = true
            self.timebaseAnchored = false
            self.flushLayer()
            self.onNeedsKeyframe?()
        }
    }

    /// Receives a 4-byte BE length-prefixed frame directly from the Go C callback thread.
    /// Copies the bytes immediately so the Go C scratch buffer can be reused right away.
    func enqueueFrame(codecRaw: Int32, bytes: UnsafePointer<UInt8>, length: Int, ptsMicros: Int64, isKeyframe: Bool) {
        guard length >= 5, let codec = VideoCodecType(rawValue: codecRaw) else { return }
        let frameCopy = Data(bytes: bytes, count: length)
        decodeQueue.async { [weak self] in
            self?.processFrame(codec: codec, data: frameCopy, ptsMicros: ptsMicros, hintKeyframe: isKeyframe)
        }
    }

    /// Synchronously flushes the sample buffer renderer on decodeQueue so a deferred main-thread
    /// flush can NEVER race ahead and wipe out a newly enqueued keyframe.
    private func flushLayer() {
        if #available(iOS 17.0, *) {
            displayLayer.sampleBufferRenderer.flush()
        } else {
            DispatchQueue.main.sync {
                displayLayer.flush()
            }
        }
    }

    private func processFrame(codec: VideoCodecType, data: Data, ptsMicros: Int64, hintKeyframe: Bool) {
        if activeCodec != codec {
            activeCodec = codec
            formatDescription = nil
            cachedVPS = nil
            cachedSPS = nil
            cachedPPS = nil
            waitingForKeyframe = true
        }

        // Check if display layer errored or needs flush after backgrounding / hardware decode reset.
        let layerNeedsFlush: Bool
        if #available(iOS 17.0, *) {
            let r = displayLayer.sampleBufferRenderer
            layerNeedsFlush = (r.status == .failed) || r.requiresFlushToResumeDecoding
        } else {
            layerNeedsFlush = (displayLayer.status == .failed)
        }
        if layerNeedsFlush {
            waitingForKeyframe = true
            timebaseAnchored = false
            flushLayer()
            onNeedsKeyframe?()
            return
        }

        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            let bufPtr = UnsafeBufferPointer(start: base, count: data.count)
            let slices = NALFrameParser.parseLengthPrefixed(bufPtr, codec: codec)
            guard !slices.isEmpty else { return }

            var paramsChanged = false
            var containsKeyframe = hintKeyframe
            var vclSlices: [ParsedNALSlice] = []
            vclSlices.reserveCapacity(slices.count)

            for s in slices {
                switch codec {
                case .h264:
                    if s.nalType == 7 {
                        let sps = Data(bytes: base.advanced(by: s.offset), count: s.length)
                        if cachedSPS != sps {
                            cachedSPS = sps
                            paramsChanged = true
                        }
                    } else if s.nalType == 8 {
                        let pps = Data(bytes: base.advanced(by: s.offset), count: s.length)
                        if cachedPPS != pps {
                            cachedPPS = pps
                            paramsChanged = true
                        }
                    } else if NALFrameParser.isVCL(nalType: s.nalType, codec: .h264) {
                        if NALFrameParser.isKeyframe(nalType: s.nalType, codec: .h264) {
                            containsKeyframe = true
                        }
                        vclSlices.append(s)
                    }
                case .h265:
                    if s.nalType == 32 {
                        let vps = Data(bytes: base.advanced(by: s.offset), count: s.length)
                        if cachedVPS != vps {
                            cachedVPS = vps
                            paramsChanged = true
                        }
                    } else if s.nalType == 33 {
                        let sps = Data(bytes: base.advanced(by: s.offset), count: s.length)
                        if cachedSPS != sps {
                            cachedSPS = sps
                            paramsChanged = true
                        }
                    } else if s.nalType == 34 {
                        let pps = Data(bytes: base.advanced(by: s.offset), count: s.length)
                        if cachedPPS != pps {
                            cachedPPS = pps
                            paramsChanged = true
                        }
                    } else if NALFrameParser.isVCL(nalType: s.nalType, codec: .h265) {
                        if NALFrameParser.isKeyframe(nalType: s.nalType, codec: .h265) {
                            containsKeyframe = true
                        }
                        vclSlices.append(s)
                    }
                }
            }

            if paramsChanged || formatDescription == nil {
                rebuildFormatDescription(for: codec)
            }

            guard let fmtDesc = formatDescription, !vclSlices.isEmpty else {
                if waitingForKeyframe {
                    onNeedsKeyframe?()
                }
                return
            }

            if waitingForKeyframe {
                guard containsKeyframe else {
                    return
                }
                waitingForKeyframe = false
            }

            // Pack VCL slices (already 4-byte length prefixed in the original buffer) into a CMBlockBuffer.
            let totalBytes = vclSlices.reduce(0) { $0 + 4 + $1.length }
            var blockBuffer: CMBlockBuffer?
            let createStatus = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: totalBytes,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: totalBytes,
                flags: 0,
                blockBufferOut: &blockBuffer
            )
            guard createStatus == kCMBlockBufferNoErr, let blockBuffer else { return }

            var writeOffset = 0
            for s in vclSlices {
                // Copy [4-byte BE length][NAL bytes] directly from source buffer at (s.offset - 4).
                let chunkLen = 4 + s.length
                let status = CMBlockBufferReplaceDataBytes(
                    with: base.advanced(by: s.offset - 4),
                    blockBuffer: blockBuffer,
                    offsetIntoDestination: writeOffset,
                    dataLength: chunkLen
                )
                guard status == kCMBlockBufferNoErr else { return }
                writeOffset += chunkLen
            }

            let adjustedPTSMicros = max(0, ptsMicros) + Self.ptsTimelineOffsetMicros
            let ptsTime = CMTime(value: adjustedPTSMicros, timescale: 1_000_000)

            var sampleSize = totalBytes
            var timing = CMSampleTimingInfo(
                duration: .invalid,
                presentationTimeStamp: ptsTime,
                decodeTimeStamp: .invalid
            )

            var sampleBuffer: CMSampleBuffer?
            let sbStatus = CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault,
                dataBuffer: blockBuffer,
                formatDescription: fmtDesc,
                sampleCount: 1,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleSizeEntryCount: 1,
                sampleSizeArray: &sampleSize,
                sampleBufferOut: &sampleBuffer
            )
            guard sbStatus == noErr, let sampleBuffer else { return }

            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
                let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
                if !containsKeyframe {
                    CFDictionarySetValue(
                        dict,
                        Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                        Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
                    )
                }
            }

            updateSynchronizer(for: ptsTime, isFirstFrame: !hasRenderedFirstFrame)

            if #available(iOS 17.0, *) {
                displayLayer.sampleBufferRenderer.enqueue(sampleBuffer)
            } else {
                displayLayer.enqueue(sampleBuffer)
            }

            if !hasRenderedFirstFrame {
                hasRenderedFirstFrame = true
                DispatchQueue.main.async { [weak self] in
                    self?.onFirstFrameRendered?()
                }
            }
        }
    }

    /// Keeps AVSampleBufferRenderSynchronizer smoothly locked ~16ms behind incoming frame PTS
    /// so 5G jitter and RTX frame bursts pace evenly across consecutive VSyncs without latency drift.
    private func updateSynchronizer(for pts: CMTime, isFirstFrame: Bool) {
        let targetOffset = CMTime(value: Int64(Self.targetPlayoutMs * 1000.0), timescale: 1_000_000)
        if !timebaseAnchored || synchronizer.rate == 0 {
            let anchor = isFirstFrame ? pts : CMTimeMaximum(.zero, CMTimeSubtract(pts, targetOffset))
            synchronizer.setRate(1.0, time: anchor)
            timebaseAnchored = true
            return
        }

        let nowTB = synchronizer.currentTime()
        let leadMs = CMTimeSubtract(pts, nowTB).seconds * 1000.0

        if !leadMs.isFinite || leadMs > 65.0 || leadMs < -45.0 {
            let anchor = CMTimeMaximum(.zero, CMTimeSubtract(pts, targetOffset))
            synchronizer.setRate(1.0, time: anchor)
            return
        }

        let desiredRate: Float
        if leadMs > Self.targetPlayoutMs + 10.0 {
            desiredRate = 1.03
        } else if leadMs < Self.targetPlayoutMs - 8.0 {
            desiredRate = 0.97
        } else {
            desiredRate = 1.0
        }
        if abs(synchronizer.rate - desiredRate) > 0.005 {
            synchronizer.setRate(desiredRate, time: .invalid)
        }
    }

    private func rebuildFormatDescription(for codec: VideoCodecType) {
        var desc: CMVideoFormatDescription?
        let status: OSStatus

        switch codec {
        case .h264:
            guard let sps = cachedSPS, let pps = cachedPPS else { return }
            status = sps.withUnsafeBytes { spsRaw in
                pps.withUnsafeBytes { ppsRaw in
                    guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                        return OSStatus(-1)
                    }
                    let pointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                    let sizes: [Int] = [sps.count, pps.count]
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 2,
                        parameterSetPointers: pointers,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        formatDescriptionOut: &desc
                    )
                }
            }

        case .h265:
            guard let vps = cachedVPS, let sps = cachedSPS, let pps = cachedPPS else { return }
            status = vps.withUnsafeBytes { vpsRaw in
                sps.withUnsafeBytes { spsRaw in
                    pps.withUnsafeBytes { ppsRaw in
                        guard let vpsPtr = vpsRaw.bindMemory(to: UInt8.self).baseAddress,
                              let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                              let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                            return OSStatus(-1)
                        }
                        let pointers: [UnsafePointer<UInt8>] = [vpsPtr, spsPtr, ppsPtr]
                        let sizes: [Int] = [vps.count, sps.count, pps.count]
                        return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 3,
                            parameterSetPointers: pointers,
                            parameterSetSizes: sizes,
                            nalUnitHeaderLength: 4,
                            extensions: nil,
                            formatDescriptionOut: &desc
                        )
                    }
                }
            }
        }

        guard status == noErr, let desc else { return }
        formatDescription = desc

        // Use CleanAperture + PixelAspectRatio presentation dimensions (e.g. 3024x1964 instead of
        // macroblock-padded 3024x1968) so touch/cursor coordinates align pixel-accurately.
        let presSize = CMVideoFormatDescriptionGetPresentationDimensions(
            desc,
            usePixelAspectRatio: true,
            useCleanAperture: true
        )
        let newSize: CGSize
        if presSize.width > 0 && presSize.height > 0 {
            newSize = presSize
        } else {
            let dims = CMVideoFormatDescriptionGetDimensions(desc)
            newSize = CGSize(width: Int(dims.width), height: Int(dims.height))
        }
        if newSize.width > 0 && newSize.height > 0 && newSize != currentVideoSize {
            currentVideoSize = newSize
            DispatchQueue.main.async { [weak self] in
                self?.onVideoSizeChanged?(newSize)
            }
        }
    }
}
