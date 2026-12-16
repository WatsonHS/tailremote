import AVFoundation
import AudioToolbox
import Foundation

/// Zero-dependency iOS Opus audio player using Apple's native AudioToolbox kAudioFormatOpus decoder
/// feeding AVAudioEngine + AVAudioPlayerNode for low-latency 48kHz stereo desktop audio.
final class OpusAudioPlayer {
    private static let sampleRate: Double = 48_000.0
    private static let channels: UInt32 = 2
    private static let maxQueuedBuffers = 4

    private let audioQueue = DispatchQueue(label: "com.tailremote.ios.opus-audio", qos: .userInteractive)
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let pcmFormat: AVAudioFormat

    private var converter: AudioConverterRef?
    private var converterFramesPerPacket: UInt32 = 0
    private var running = false
    private var muted = false
    private var queuedBuffers = 0

    init() {
        self.pcmFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.sampleRate,
            channels: Self.channels,
            interleaved: false
        )!
        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: pcmFormat)
    }

    deinit {
        stop()
    }

    func setMuted(_ isMuted: Bool) {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.muted = isMuted
            self.playerNode.volume = isMuted ? 0.0 : 1.0
        }
    }

    func start() {
        audioQueue.async { [weak self] in
            self?.startLocked()
        }
    }

    func stop() {
        audioQueue.sync {
            stopLocked()
        }
    }

    func enqueueOpusPacket(bytes: UnsafePointer<UInt8>, length: Int) {
        guard length > 0 else { return }
        let packet = Data(bytes: bytes, count: length)
        audioQueue.async { [weak self] in
            self?.decodeAndSchedule(packet)
        }
    }

    private func startLocked() {
        guard !running else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setPreferredIOBufferDuration(0.01)
            try session.setActive(true)

            if !engine.isRunning {
                try engine.start()
            }
            playerNode.volume = muted ? 0.0 : 1.0
            if !playerNode.isPlaying {
                playerNode.play()
            }
            running = true
        } catch {
            // Audio is non-fatal; video session continues cleanly.
        }
    }

    private func stopLocked() {
        running = false
        queuedBuffers = 0
        playerNode.stop()
        if engine.isRunning {
            engine.stop()
        }
        if let conv = converter {
            AudioConverterDispose(conv)
            converter = nil
            converterFramesPerPacket = 0
        }
    }

    private func ensureConverter(framesPerPacket: UInt32) -> AudioConverterRef? {
        if let conv = converter, converterFramesPerPacket == framesPerPacket {
            return conv
        }
        if let old = converter {
            AudioConverterDispose(old)
            converter = nil
        }

        var inDesc = AudioStreamBasicDescription(
            mSampleRate: Self.sampleRate,
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: framesPerPacket,
            mBytesPerFrame: 0,
            mChannelsPerFrame: Self.channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var outDesc = AudioStreamBasicDescription(
            mSampleRate: Self.sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: Self.channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var conv: AudioConverterRef?
        let status = AudioConverterNew(&inDesc, &outDesc, &conv)
        guard status == noErr, let conv else { return nil }
        converter = conv
        converterFramesPerPacket = framesPerPacket
        return conv
    }

    /// Parses RFC 6716 Opus TOC byte to determine samples per packet at 48kHz.
    static func framesPerOpusPacket(_ packet: Data) -> UInt32 {
        guard let toc = packet.first else { return 960 }
        let config = toc >> 3
        let frameSize48k: UInt32
        switch config {
        case 0, 4, 8, 12, 14: frameSize48k = 480   // 10 ms
        case 1, 5, 9, 13, 15: frameSize48k = 960   // 20 ms
        case 2, 6, 10:        frameSize48k = 1920  // 40 ms
        case 3, 7, 11:        frameSize48k = 2880  // 60 ms
        case 16, 20, 24, 28:  frameSize48k = 120   // 2.5 ms
        case 17, 21, 25, 29:  frameSize48k = 240   // 5 ms
        case 18, 22, 26, 30:  frameSize48k = 480   // 10 ms
        case 19, 23, 27, 31:  frameSize48k = 960   // 20 ms
        default:              frameSize48k = 960
        }

        let code = toc & 0x03
        switch code {
        case 0:
            return frameSize48k
        case 1, 2:
            return frameSize48k * 2
        case 3:
            guard packet.count >= 2 else { return frameSize48k }
            let count = UInt32(packet[1] & 0x3F)
            return count > 0 ? frameSize48k * count : frameSize48k
        default:
            return frameSize48k
        }
    }

    private struct DecodeInputBox {
        var dataPtr: UnsafeMutableRawPointer
        var byteCount: UInt32
        var packetDesc: AudioStreamPacketDescription
        var consumed: Bool
    }

    private func decodeAndSchedule(_ packet: Data) {
        if !running {
            startLocked()
        }
        guard running, !muted else { return }
        // Drop excess queued audio frames to keep lip-sync tight under bursty network jitter.
        guard queuedBuffers < Self.maxQueuedBuffers else { return }

        let frameCount = Self.framesPerOpusPacket(packet)
        guard let conv = ensureConverter(framesPerPacket: frameCount),
              let pcmBuffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: frameCount) else {
            return
        }

        var ioOutputFrames = frameCount
        let status: OSStatus = packet.withUnsafeBytes { rawBuf in
            guard let baseAddr = rawBuf.baseAddress else { return OSStatus(-1) }
            var box = DecodeInputBox(
                dataPtr: UnsafeMutableRawPointer(mutating: baseAddr),
                byteCount: UInt32(packet.count),
                packetDesc: AudioStreamPacketDescription(
                    mStartOffset: 0,
                    mVariableFramesInPacket: frameCount,
                    mDataByteSize: UInt32(packet.count)
                ),
                consumed: false
            )

            return withUnsafeMutablePointer(to: &box) { boxPtr in
                AudioConverterFillComplexBuffer(
                    conv,
                    { _, ioNumberDataPackets, ioData, outDataPacketDescription, inUserData in
                        guard let inUserData else { return OSStatus(-1) }
                        let ctx = inUserData.assumingMemoryBound(to: DecodeInputBox.self)
                        if ctx.pointee.consumed {
                            ioNumberDataPackets.pointee = 0
                            return noErr
                        }
                        ctx.pointee.consumed = true
                        ioNumberDataPackets.pointee = 1
                        ioData.pointee.mNumberBuffers = 1
                        ioData.pointee.mBuffers.mNumberChannels = 2
                        ioData.pointee.mBuffers.mDataByteSize = ctx.pointee.byteCount
                        ioData.pointee.mBuffers.mData = ctx.pointee.dataPtr
                        if let outDesc = outDataPacketDescription {
                            outDesc.pointee = UnsafeMutablePointer(&ctx.pointee.packetDesc)
                        }
                        return noErr
                    },
                    boxPtr,
                    &ioOutputFrames,
                    pcmBuffer.mutableAudioBufferList,
                    nil
                )
            }
        }

        guard status == noErr, ioOutputFrames > 0 else { return }
        pcmBuffer.frameLength = ioOutputFrames
        queuedBuffers += 1
        playerNode.scheduleBuffer(pcmBuffer, completionCallbackType: .dataConsumed) { [weak self] _ in
            self?.audioQueue.async {
                guard let self else { return }
                self.queuedBuffers = max(0, self.queuedBuffers - 1)
            }
        }
    }
}
