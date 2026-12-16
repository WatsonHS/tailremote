import AudioToolbox
import AVFoundation
import Foundation
import WebRTC

/// Pure playback-only iOS `RTCAudioDevice` backed by `kAudioUnitSubType_RemoteIO` with input bus
/// explicitly disabled (`EnableIO = 0` on bus 1).
///
/// Why this replaces libwebrtc's default iOS VoiceProcessingIO ADM:
/// 1. Never touches the microphone hardware or triggers TCC `NSMicrophoneUsageDescription` crashes / prompts.
/// 2. Avoids iOS voice-call processing (mono downmix, volume ducking, AirPods HFP 8 kHz downgrade),
///    delivering true 48 kHz stereo Hi-Fi playout directly from libwebrtc's NetEq Opus decoder.
final class PlaybackOnlyAudioDevice: NSObject, RTCAudioDevice {
    private let lock = NSLock()
    private var delegate: RTCAudioDeviceDelegate?
    private var audioUnit: AudioUnit?
    private var playoutBlock: RTCAudioDeviceGetPlayoutDataBlock?

    private var _isInitialized = false
    private var _isPlayoutInitialized = false
    private var _isPlaying = false
    private var _outputSampleRate: Double = 48_000.0
    private var _outputIOBufferDuration: TimeInterval = 0.01
    private var _outputLatency: TimeInterval = 0.01

    private var observers: [NSObjectProtocol] = []

    // MARK: - RTCAudioDevice Properties

    var deviceInputSampleRate: Double { 48_000.0 }
    var inputIOBufferDuration: TimeInterval { 0.01 }
    var inputNumberOfChannels: Int { 1 }
    var inputLatency: TimeInterval { 0.0 }

    var deviceOutputSampleRate: Double { lock.withLock { _outputSampleRate } }
    var outputIOBufferDuration: TimeInterval { lock.withLock { _outputIOBufferDuration } }
    var outputNumberOfChannels: Int { 2 }
    var outputLatency: TimeInterval { lock.withLock { _outputLatency } }

    var isInitialized: Bool { lock.withLock { _isInitialized } }
    var isPlayoutInitialized: Bool { lock.withLock { _isPlayoutInitialized } }
    var isRecordingInitialized: Bool { true }
    var isPlaying: Bool { lock.withLock { _isPlaying } }
    var isRecording: Bool { false }

    // MARK: - Lifecycle

    func initialize(with delegate: RTCAudioDeviceDelegate) -> Bool {
        lock.withLock {
            self.delegate = delegate
            self.playoutBlock = delegate.getPlayoutData
            self._isInitialized = true
        }
        configureAudioSession()
        installNotifications()
        return true
    }

    func terminateDevice() -> Bool {
        _ = stopPlayout()
        removeNotifications()
        disposeAudioUnit()
        lock.withLock {
            self._isPlayoutInitialized = false
            self._isInitialized = false
            self.playoutBlock = nil
            self.delegate = nil
        }
        return true
    }

    func initializePlayout() -> Bool {
        if lock.withLock({ _isPlayoutInitialized && audioUnit != nil }) {
            return true
        }
        configureAudioSession()
        let ok = createAudioUnit()
        lock.withLock {
            _isPlayoutInitialized = ok
        }
        return ok
    }

    func startPlayout() -> Bool {
        if !isPlayoutInitialized && !initializePlayout() {
            return false
        }
        activateAudioSession()
        refreshAudioSessionMetrics(notifyIfChanged: true)

        guard let unit = lock.withLock({ audioUnit }) else { return false }
        let status = AudioOutputUnitStart(unit)
        if status != noErr {
            NSLog("[TailRemoteIOS] PlaybackOnlyAudioDevice AudioOutputUnitStart failed: %d", status)
            return false
        }
        lock.withLock { _isPlaying = true }
        NSLog("[TailRemoteIOS] PlaybackOnlyAudioDevice started (%.0fHz stereo RemoteIO, zero-mic)", deviceOutputSampleRate)
        return true
    }

    func stopPlayout() -> Bool {
        let unit = lock.withLock { () -> AudioUnit? in
            _isPlaying = false
            return audioUnit
        }
        if let unit {
            _ = AudioOutputUnitStop(unit)
        }
        return true
    }

    // Recv-only client: recording is intentionally a no-op so microphone is never accessed.
    func initializeRecording() -> Bool { true }
    func startRecording() -> Bool { true }
    func stopRecording() -> Bool { true }

    func recoverFromBackground() {
        let playing = lock.withLock { _isPlaying }
        guard playing else { return }
        activateAudioSession()
        if let unit = lock.withLock({ audioUnit }) {
            _ = AudioOutputUnitStart(unit)
        }
    }

    // MARK: - AVAudioSession & RemoteIO Setup

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setPreferredSampleRate(48_000.0)
            try session.setPreferredIOBufferDuration(0.01)
        } catch {
            NSLog("[TailRemoteIOS] PlaybackOnlyAudioDevice AVAudioSession configure warning: %@", error.localizedDescription)
        }
        refreshAudioSessionMetrics(notifyIfChanged: false)
    }

    private func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            NSLog("[TailRemoteIOS] PlaybackOnlyAudioDevice AVAudioSession activate warning: %@", error.localizedDescription)
        }
    }

    private func refreshAudioSessionMetrics(notifyIfChanged: Bool) {
        let session = AVAudioSession.sharedInstance()
        let sr = session.sampleRate > 0 ? session.sampleRate : 48_000.0
        let ioDur = session.ioBufferDuration > 0 ? session.ioBufferDuration : 0.01
        let lat = session.outputLatency

        let (changed, activeDelegate): (Bool, RTCAudioDeviceDelegate?) = lock.withLock {
            let srChanged = abs(sr - _outputSampleRate) > 1.0
            let durChanged = abs(ioDur - _outputIOBufferDuration) > 0.001
            _outputSampleRate = sr
            _outputIOBufferDuration = ioDur
            _outputLatency = lat
            return (srChanged || durChanged, delegate)
        }

        if changed && notifyIfChanged, let activeDelegate {
            activeDelegate.dispatchAsync { [weak self] in
                guard let self else { return }
                let wasPlaying = self.isPlaying
                if wasPlaying {
                    _ = self.stopPlayout()
                }
                self.disposeAudioUnit()
                _ = self.createAudioUnit()
                activeDelegate.notifyAudioOutputInterrupted()
                activeDelegate.notifyAudioOutputParametersChange()
                if wasPlaying {
                    _ = self.startPlayout()
                }
            }
        }
    }

    private func createAudioUnit() -> Bool {
        disposeAudioUnit()

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_RemoteIO,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let comp = AudioComponentFindNext(nil, &desc) else {
            NSLog("[TailRemoteIOS] PlaybackOnlyAudioDevice RemoteIO component not found")
            return false
        }

        var unitOpt: AudioUnit?
        var status = AudioComponentInstanceNew(comp, &unitOpt)
        guard status == noErr, let unit = unitOpt else {
            NSLog("[TailRemoteIOS] PlaybackOnlyAudioDevice AudioComponentInstanceNew failed: %d", status)
            return false
        }

        // Explicitly enable output bus 0 and disable input bus 1 (microphone).
        var enableOutput: UInt32 = 1
        var disableInput: UInt32 = 0
        status = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_EnableIO,
            kAudioUnitScope_Output,
            0,
            &enableOutput,
            UInt32(MemoryLayout<UInt32>.size)
        )
        if status != noErr {
            NSLog("[TailRemoteIOS] PlaybackOnlyAudioDevice enable output failed: %d", status)
            AudioComponentInstanceDispose(unit)
            return false
        }
        _ = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_EnableIO,
            kAudioUnitScope_Input,
            1,
            &disableInput,
            UInt32(MemoryLayout<UInt32>.size)
        )

        let sr = deviceOutputSampleRate
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sr,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        status = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            0,
            &asbd,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        if status != noErr {
            NSLog("[TailRemoteIOS] PlaybackOnlyAudioDevice set StreamFormat failed: %d", status)
            AudioComponentInstanceDispose(unit)
            return false
        }

        var cbStruct = AURenderCallbackStruct(
            inputProc: playbackOnlyRenderCallback,
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        status = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Input,
            0,
            &cbStruct,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        if status != noErr {
            NSLog("[TailRemoteIOS] PlaybackOnlyAudioDevice set RenderCallback failed: %d", status)
            AudioComponentInstanceDispose(unit)
            return false
        }

        status = AudioUnitInitialize(unit)
        if status != noErr {
            NSLog("[TailRemoteIOS] PlaybackOnlyAudioDevice AudioUnitInitialize failed: %d", status)
            AudioComponentInstanceDispose(unit)
            return false
        }

        lock.withLock {
            self.audioUnit = unit
        }
        return true
    }

    private func disposeAudioUnit() {
        let unit = lock.withLock { () -> AudioUnit? in
            let u = audioUnit
            audioUnit = nil
            return u
        }
        if let unit {
            _ = AudioOutputUnitStop(unit)
            _ = AudioUnitUninitialize(unit)
            _ = AudioComponentInstanceDispose(unit)
        }
    }

    fileprivate func renderPlayout(
        ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        inTimeStamp: UnsafePointer<AudioTimeStamp>,
        inBusNumber: UInt32,
        inNumberFrames: UInt32,
        ioData: UnsafeMutablePointer<AudioBufferList>?
    ) -> OSStatus {
        guard let ioData else { return noErr }
        guard let block = playoutBlock else {
            zeroBufferList(ioData)
            return noErr
        }
        let status = block(ioActionFlags, inTimeStamp, Int(inBusNumber), inNumberFrames, ioData)
        if status != noErr {
            zeroBufferList(ioData)
        }
        return noErr
    }

    private func zeroBufferList(_ list: UnsafeMutablePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        for i in 0..<buffers.count {
            if let ptr = buffers[i].mData {
                memset(ptr, 0, Int(buffers[i].mDataByteSize))
            }
        }
    }

    // MARK: - Route Change & Interruption Handling

    private func installNotifications() {
        removeNotifications()
        let nc = NotificationCenter.default
        let intr = nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            self?.handleInterruption(note)
        }
        let route = nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.refreshAudioSessionMetrics(notifyIfChanged: true)
        }
        lock.withLock {
            observers = [intr, route]
        }
    }

    private func removeNotifications() {
        let existing = lock.withLock { () -> [NSObjectProtocol] in
            let o = observers
            observers.removeAll()
            return o
        }
        for obs in existing {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    private func handleInterruption(_ note: Notification) {
        guard let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        guard let activeDelegate = lock.withLock({ delegate }) else { return }

        activeDelegate.dispatchAsync { [weak self] in
            guard let self else { return }
            switch type {
            case .began:
                if let unit = self.lock.withLock({ self.audioUnit }) {
                    _ = AudioOutputUnitStop(unit)
                }
                activeDelegate.notifyAudioOutputInterrupted()
            case .ended:
                if self.isPlaying {
                    self.activateAudioSession()
                    self.refreshAudioSessionMetrics(notifyIfChanged: false)
                    activeDelegate.notifyAudioOutputInterrupted()
                    if let unit = self.lock.withLock({ self.audioUnit }) {
                        _ = AudioOutputUnitStart(unit)
                    }
                }
            @unknown default:
                break
            }
        }
    }
}

private func playbackOnlyRenderCallback(
    inRefCon: UnsafeMutableRawPointer,
    ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    inTimeStamp: UnsafePointer<AudioTimeStamp>,
    inBusNumber: UInt32,
    inNumberFrames: UInt32,
    ioData: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    let device = Unmanaged<PlaybackOnlyAudioDevice>.fromOpaque(inRefCon).takeUnretainedValue()
    return device.renderPlayout(
        ioActionFlags: ioActionFlags,
        inTimeStamp: inTimeStamp,
        inBusNumber: inBusNumber,
        inNumberFrames: inNumberFrames,
        ioData: ioData
    )
}
