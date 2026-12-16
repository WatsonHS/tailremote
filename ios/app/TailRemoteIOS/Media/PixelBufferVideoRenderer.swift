import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import QuartzCore
import UIKit
import WebRTC

/// Zero-copy hardware `RTCVideoRenderer` backed by Apple's `AVSampleBufferDisplayLayer`.
///
/// Consumes `RTCCVPixelBuffer` frames directly from Google `libwebrtc` (both our hardware
/// `VideoToolboxHEVCDecoder` for H.265 and `libwebrtc`'s built-in VideoToolbox H.264 decoder),
/// wrapping each IOSurface-backed `CVPixelBuffer` into a `CMSampleBuffer` with
/// `DisplayImmediately` so Apple's display compositor handles BT.709/P3 color conversion and
/// ProMotion 120Hz presentation natively without `RTCMTLVideoView` / `MTKView` black-screen quirks.
final class PixelBufferVideoRenderer: NSObject, RTCVideoRenderer {
    let displayLayer: AVSampleBufferDisplayLayer

    var onFirstFrameRendered: (() -> Void)?
    var onVideoSizeChanged: ((CGSize) -> Void)?
    var onLog: ((String) -> Void)?

    private let renderQueue = DispatchQueue(label: "com.tailremote.ios.webrtc-display", qos: .userInteractive)
    private let lock = NSLock()
    private var hasRenderedFirst = false
    private var lastSize: CGSize = .zero
    private var renderedFrames: UInt64 = 0
    private var droppedEnqueueErrors: UInt64 = 0
    private var lastMeanLuma: Double = 0
    private var formatDesc: CMVideoFormatDescription?
    private var formatWidth: Int = 0
    private var formatHeight: Int = 0
    private var formatPixelType: OSType = 0
    private var i420Pool: CVPixelBufferPool?
    private var i420PoolWidth: Int = 0
    private var i420PoolHeight: Int = 0

    override init() {
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
        layer.preventsDisplaySleepDuringVideoPlayback = true
        self.displayLayer = layer
        super.init()
    }

    func reset() {
        lock.withLock {
            hasRenderedFirst = false
            lastSize = .zero
            renderedFrames = 0
            droppedEnqueueErrors = 0
            lastMeanLuma = 0
        }
        renderQueue.async { [weak self] in
            guard let self else { return }
            self.formatDesc = nil
            self.formatWidth = 0
            self.formatHeight = 0
            self.formatPixelType = 0
            self.flushLayer()
        }
    }

    func recoverFromBackground() {
        renderQueue.async { [weak self] in
            self?.flushLayer()
        }
    }

    func renderedFrameCount() -> UInt64 {
        lock.withLock { renderedFrames }
    }

    func lastRenderedFrameMeanLuma() -> Double {
        lock.withLock { lastMeanLuma }
    }

    func enqueueErrorCount() -> UInt64 {
        lock.withLock { droppedEnqueueErrors }
    }

    func waitForPendingRender() {
        renderQueue.sync {}
    }

    // MARK: - RTCVideoRenderer

    func setSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let changed: Bool = lock.withLock {
            guard size != lastSize else { return false }
            lastSize = size
            return true
        }
        if changed {
            onVideoSizeChanged?(size)
        }
    }

    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }
        let pixelBuffer: CVPixelBuffer?
        if let cvBuf = frame.buffer as? RTCCVPixelBuffer {
            pixelBuffer = cvBuf.pixelBuffer
        } else {
            pixelBuffer = convertToNV12PixelBuffer(frame.buffer.toI420())
        }
        guard let pb = pixelBuffer else { return }

        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        guard w > 0, h > 0 else { return }

        let size = CGSize(width: CGFloat(w), height: CGFloat(h))
        let (isFirst, sizeChanged, frameNum): (Bool, Bool, UInt64) = lock.withLock {
            renderedFrames += 1
            let first = !hasRenderedFirst
            if first { hasRenderedFirst = true }
            var changed = false
            if size != lastSize {
                lastSize = size
                changed = true
            }
            return (first, changed, renderedFrames)
        }

        // Sample a tiny 16x16 luma grid on early frames & periodically (<20µs) so live diagnostics
        // and automated E2E tests can immediately catch black-frame regressions.
        if frameNum <= 5 || frameNum % 60 == 0 {
            let luma = Self.sampleMeanLuma(pb)
            lock.withLock { lastMeanLuma = luma }
            if isFirst {
                onLog?(String(format: "[render] first frame arrived: %dx%d pixFmt=0x%08X meanLuma=%.1f", w, h, fmt, luma))
            }
        } else if isFirst {
            onLog?(String(format: "[render] first frame arrived: %dx%d pixFmt=0x%08X", w, h, fmt))
        }
        if sizeChanged {
            onVideoSizeChanged?(size)
        }

        renderQueue.async { [weak self] in
            guard let self else { return }
            self.enqueuePixelBuffer(pb, width: w, height: h, pixelFormat: fmt, isFirst: isFirst)
        }

        if isFirst {
            onFirstFrameRendered?()
        }
    }

    // MARK: - Internal Enqueue

    private func enqueuePixelBuffer(
        _ pb: CVPixelBuffer,
        width: Int,
        height: Int,
        pixelFormat: OSType,
        isFirst: Bool
    ) {
        if displayLayer.status == .failed {
            onLog?("[render] displayLayer failed (\(displayLayer.error?.localizedDescription ?? "unknown")); flushing")
            flushLayer()
        }

        if formatDesc == nil || formatWidth != width || formatHeight != height || formatPixelType != pixelFormat {
            var newDesc: CMVideoFormatDescription?
            let st = CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pb,
                formatDescriptionOut: &newDesc
            )
            guard st == noErr, let newDesc else {
                onLog?("[render] CMVideoFormatDescriptionCreateForImageBuffer failed: \(st)")
                return
            }
            formatDesc = newDesc
            formatWidth = width
            formatHeight = height
            formatPixelType = pixelFormat
        }
        guard let desc = formatDesc else { return }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescription: desc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else {
            let errs = lock.withLock { () -> UInt64 in
                droppedEnqueueErrors += 1
                return droppedEnqueueErrors
            }
            if errs <= 3 {
                onLog?("[render] CMSampleBufferCreateReadyWithImageBuffer failed: \(status)")
            }
            return
        }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        if #available(iOS 17.0, *) {
            let renderer = displayLayer.sampleBufferRenderer
            if renderer.status == .failed {
                renderer.flush()
            }
            renderer.enqueue(sampleBuffer)
        } else {
            displayLayer.enqueue(sampleBuffer)
        }

        if isFirst {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.onLog?("[render] enqueued first frame to AVSampleBufferDisplayLayer (bounds=\(self.displayLayer.bounds), superlayer=\(self.displayLayer.superlayer != nil))")
            }
        }
    }

    private func flushLayer() {
        let doFlush = {
            if #available(iOS 17.0, *) {
                self.displayLayer.sampleBufferRenderer.flush()
            } else {
                self.displayLayer.flush()
            }
        }
        if Thread.isMainThread {
            doFlush()
        } else {
            DispatchQueue.main.sync(execute: doFlush)
        }
    }

    private func convertToNV12PixelBuffer(_ i420: RTCI420BufferProtocol) -> CVPixelBuffer? {
        let w = Int(i420.width)
        let h = Int(i420.height)
        guard w > 0, h > 0 else { return nil }

        if i420Pool == nil || i420PoolWidth != w || i420PoolHeight != h {
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey: w,
                kCVPixelBufferHeightKey: h,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
            ]
            var pool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool)
            i420Pool = pool
            i420PoolWidth = w
            i420PoolHeight = h
        }
        guard let pool = i420Pool else { return nil }
        var pbOut: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pbOut) == kCVReturnSuccess,
              let pb = pbOut else { return nil }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        if let yDst = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self) {
            let yDstStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            let ySrcStride = Int(i420.strideY)
            for row in 0..<h {
                memcpy(yDst.advanced(by: row * yDstStride), i420.dataY.advanced(by: row * ySrcStride), w)
            }
        }
        if let uvDst = CVPixelBufferGetBaseAddressOfPlane(pb, 1)?.assumingMemoryBound(to: UInt8.self) {
            let uvDstStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            let uStride = Int(i420.strideU)
            let vStride = Int(i420.strideV)
            let ch = h / 2
            let cw = w / 2
            for row in 0..<ch {
                let dstRow = uvDst.advanced(by: row * uvDstStride)
                let uRow = i420.dataU.advanced(by: row * uStride)
                let vRow = i420.dataV.advanced(by: row * vStride)
                for col in 0..<cw {
                    dstRow[col * 2] = uRow[col]
                    dstRow[col * 2 + 1] = vRow[col]
                }
            }
        }
        return pb
    }

    /// Samples a lightweight 16x16 grid of luminance values from a decoded CVPixelBuffer (<20µs)
    /// to detect all-black frames in live diagnostics and automated E2E tests.
    static func sampleMeanLuma(_ pb: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        let planeCount = CVPixelBufferGetPlaneCount(pb)
        if planeCount >= 1 {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self) else {
                return 0
            }
            let w = CVPixelBufferGetWidthOfPlane(pb, 0)
            let h = CVPixelBufferGetHeightOfPlane(pb, 0)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            guard w > 0, h > 0, stride >= w else { return 0 }
            let stepX = max(1, w / 16)
            let stepY = max(1, h / 16)
            var sum: Double = 0
            var count: Int = 0
            var y = stepY / 2
            while y < h {
                let row = base.advanced(by: y * stride)
                var x = stepX / 2
                while x < w {
                    sum += Double(row[x])
                    count += 1
                    x += stepX
                }
                y += stepY
            }
            return count > 0 ? (sum / Double(count)) : 0
        }

        // Packed BGRA/RGBA fallback
        guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else {
            return 0
        }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let stride = CVPixelBufferGetBytesPerRow(pb)
        guard w > 0, h > 0, stride >= w * 4 else { return 0 }
        let stepX = max(1, w / 16)
        let stepY = max(1, h / 16)
        var sum: Double = 0
        var count: Int = 0
        var y = stepY / 2
        while y < h {
            let row = base.advanced(by: y * stride)
            var x = stepX / 2
            while x < w {
                let off = x * 4
                let luma = 0.114 * Double(row[off]) + 0.587 * Double(row[off + 1]) + 0.299 * Double(row[off + 2])
                sum += luma
                count += 1
                x += stepX
            }
            y += stepY
        }
        return count > 0 ? (sum / Double(count)) : 0
    }
}
