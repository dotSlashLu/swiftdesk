import AudioToolbox
import AVFAudio
import Foundation
import OSLog
import os

private let audioLogger = Logger(subsystem: "com.swiftdesk.mobile", category: "audio")

/// Ultra-low-latency Opus decoder and real-time CoreAudio player for iOS/iPadOS.
/// Decodes raw Opus packets via Apple's AudioToolbox (`kAudioFormatOpus`) on a
/// dedicated high-priority serial queue and feeds an `AVAudioSourceNode` via a
/// pre-allocated ring buffer with lock-free/try-lock reads and 5ms de-click transitions.
final class MobileAudioPlayer: @unchecked Sendable {
    private static let maxOpusFrameSamples = 2880 // 60ms @ 48kHz
    private static let bufferDurationMs = 300
    private static let highWaterMs = 120
    private static let targetWaterMs = 40
    private static let declickMs = 5

    private let decodeQueue = DispatchQueue(
        label: "com.swiftdesk.mobile.audio.decode",
        qos: .userInteractive
    )
    private let decodeQueueKey = DispatchSpecificKey<Void>()
    private let ring: FloatRingBuffer
    private var converter: AudioConverterRef?
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var configuredRate: UInt32 = 0
    private var configuredChannels: UInt16 = 0
    private var decodeScratch: [Float] = []
    private var lastTrimCheck: ContinuousClock.Instant?
    private var minWindowOccupied = Int.max
    private var isStopped = true
    private var observers: [NSObjectProtocol] = []
    private var engineConfigObserver: NSObjectProtocol?

    init() {
        self.ring = FloatRingBuffer(capacity: 48_000 * 2 * Self.bufferDurationMs / 1_000)
        decodeQueue.setSpecific(key: decodeQueueKey, value: ())
        installSessionObservers()
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
        stopSync()
    }

    func handlePacket(_ data: Data, sampleRate: UInt32, channels: UInt16) {
        guard sampleRate > 0, (1...2).contains(channels) else { return }
        decodeQueue.async { [weak self] in
            self?.processPacketOnQueue(data, sampleRate: sampleRate, channels: channels)
        }
    }

    func enqueuePCM(_ samples: [Float], sampleRate: UInt32 = 48_000, channels: UInt16 = 2) {
        guard !samples.isEmpty, sampleRate > 0, (1...2).contains(channels) else { return }
        decodeQueue.async { [weak self] in
            self?.processPCMOnQueue(samples, sampleRate: sampleRate, channels: channels)
        }
    }

    private func processPCMOnQueue(_ samples: [Float], sampleRate: UInt32, channels: UInt16) {
        isStopped = false
        if configuredRate != sampleRate || configuredChannels != channels || engine == nil {
            guard configureOnQueue(sampleRate: sampleRate, channels: channels) else { return }
        }
        if let engine, !engine.isRunning {
            try? engine.start()
        }
        let occupied = samples.withUnsafeBufferPointer { ptr in
            ring.push(ptr.baseAddress!, count: samples.count)
        }
        trimDriftIfNeeded(occupied: occupied, sampleRate: Int(sampleRate), channels: Int(channels))
    }

    func stop() {
        decodeQueue.async { [weak self] in
            self?.teardownOnQueue()
        }
    }

    private func stopSync() {
        // A queued callback can release the last reference to the player.
        if DispatchQueue.getSpecific(key: decodeQueueKey) != nil {
            teardownOnQueue()
        } else {
            decodeQueue.sync { teardownOnQueue() }
        }
    }

    private func installSessionObservers() {
        let center = NotificationCenter.default
        observers.append(
            center.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil,
                queue: nil
            ) { [weak self] note in
                guard let self,
                      let info = note.userInfo,
                      let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: rawType)
                else { return }
                self.decodeQueue.async {
                    guard !self.isStopped else { return }
                    if type == .began {
                        self.engine?.pause()
                    } else if type == .ended {
                        try? AVAudioSession.sharedInstance().setActive(true)
                        try? self.engine?.start()
                    }
                }
            }
        )
        observers.append(
            center.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                self.decodeQueue.async {
                    guard !self.isStopped else { return }
                    if let engine = self.engine, !engine.isRunning {
                        try? engine.start()
                    }
                }
            }
        )
    }

    private func processPacketOnQueue(_ data: Data, sampleRate: UInt32, channels: UInt16) {
        isStopped = false
        if configuredRate != sampleRate || configuredChannels != channels || converter == nil || engine == nil {
            guard configureOnQueue(sampleRate: sampleRate, channels: channels) else { return }
        }
        if let engine, !engine.isRunning {
            try? engine.start()
        }
        guard !data.isEmpty, let converter else { return }

        let channelCount = Int(channels)
        let maxFrames = Self.maxOpusFrameSamples
        let requiredScratch = maxFrames * channelCount
        if decodeScratch.count < requiredScratch {
            decodeScratch = [Float](repeating: 0, count: requiredScratch)
        }

        let decodedFrames: Int = data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress, rawBuffer.count > 0 else { return 0 }
            var packetDesc = AudioStreamPacketDescription(
                mStartOffset: 0,
                mVariableFramesInPacket: 0,
                mDataByteSize: UInt32(rawBuffer.count)
            )
            var inputState = OpusInputState(
                data: baseAddress,
                byteSize: UInt32(rawBuffer.count),
                packetDesc: packetDesc,
                consumed: false
            )
            var ioOutputDataPacketSize = UInt32(maxFrames)
            let status: OSStatus = decodeScratch.withUnsafeMutableBytes { outBytes in
                var outBufferList = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: UInt32(channelCount),
                        mDataByteSize: UInt32(outBytes.count),
                        mData: outBytes.baseAddress
                    )
                )
                return withUnsafeMutablePointer(to: &inputState) { statePtr in
                    AudioConverterFillComplexBuffer(
                        converter,
                        opusInputDataProc,
                        statePtr,
                        &ioOutputDataPacketSize,
                        &outBufferList,
                        nil
                    )
                }
            }
            // AudioConverter returns noErr or our sentinel end-of-packet status (1) once the single packet is consumed.
            if status != noErr && status != opusPacketConsumedStatus {
                return 0
            }
            return Int(ioOutputDataPacketSize)
        }

        guard decodedFrames > 0 else { return }
        let sampleCount = decodedFrames * channelCount
        let occupied = decodeScratch.withUnsafeBufferPointer { ptr in
            ring.push(ptr.baseAddress!, count: sampleCount)
        }
        trimDriftIfNeeded(occupied: occupied, sampleRate: Int(sampleRate), channels: channelCount)
    }

    private func trimDriftIfNeeded(occupied: Int, sampleRate: Int, channels: Int) {
        minWindowOccupied = min(minWindowOccupied, occupied)
        let now = ContinuousClock.now
        guard let last = lastTrimCheck else {
            lastTrimCheck = now
            return
        }
        guard now - last >= .seconds(2) else { return }
        lastTrimCheck = now
        let observedMin = minWindowOccupied
        minWindowOccupied = Int.max

        let samplesPerSec = sampleRate * channels
        let highWater = samplesPerSec * Self.highWaterMs / 1_000
        let targetWater = samplesPerSec * Self.targetWaterMs / 1_000
        guard observedMin > highWater, channels > 0 else { return }
        let skip = ((observedMin - targetWater) / channels) * channels
        if skip > 0 {
            ring.skip(skip, minRemaining: targetWater)
        }
    }

    private func configureOnQueue(sampleRate: UInt32, channels: UInt16) -> Bool {
        teardownOnQueue(deactivateSession: false)
        isStopped = false

        do {
            let session = AVAudioSession.sharedInstance()
            // Use a non-mixable primary playback session so iOS/iPadOS triggers
            // AirPods Automatic Switching instead of staying on the built-in speaker.
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setPreferredIOBufferDuration(0.0053)
            try session.setActive(true)
        } catch {
            audioLogger.error("AVAudioSession activation failed: \(error.localizedDescription)")
        }

        var inDesc = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate),
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 0,
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 0,
            mReserved: 0
        )
        var outDesc = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(channels) * 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(channels) * 4,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var newConverter: AudioConverterRef?
        let status = AudioConverterNew(&inDesc, &outDesc, &newConverter)
        guard status == noErr, let newConverter else {
            audioLogger.error("AudioConverterNew(Opus) failed: \(status)")
            return false
        }

        let capacity = Int(sampleRate) * Int(channels) * Self.bufferDurationMs / 1_000
        ring.reset(capacity: capacity)

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: AVAudioChannelCount(channels),
            interleaved: false
        ) else {
            AudioConverterDispose(newConverter)
            return false
        }

        let channelCount = Int(channels)
        let declickFrames = max(1, Int(sampleRate) * Self.declickMs / 1_000)
        let ringRef = self.ring
        let renderState = RenderState(channels: channelCount, declickFrames: declickFrames)

        let node = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            renderState.render(
                into: UnsafeMutableAudioBufferListPointer(audioBufferList),
                frameCount: Int(frameCount),
                ring: ringRef
            )
            return noErr
        }

        let newEngine = AVAudioEngine()
        newEngine.attach(node)
        newEngine.connect(node, to: newEngine.mainMixerNode, format: format)
        newEngine.prepare()
        do {
            try newEngine.start()
        } catch {
            audioLogger.error("AVAudioEngine start failed: \(error.localizedDescription)")
            AudioConverterDispose(newConverter)
            return false
        }

        converter = newConverter
        engine = newEngine
        sourceNode = node
        engineConfigObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: newEngine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.decodeQueue.async {
                guard !self.isStopped, self.configuredRate > 0, self.configuredChannels > 0 else { return }
                // Hardware route/format changed (e.g., AirPods connected/disconnected); rebuild cleanly.
                _ = self.configureOnQueue(sampleRate: self.configuredRate, channels: self.configuredChannels)
            }
        }
        configuredRate = sampleRate
        configuredChannels = channels
        lastTrimCheck = nil
        minWindowOccupied = Int.max
        audioLogger.info("Mobile audio started: \(sampleRate) Hz, \(channels) ch")
        return true
    }

    private func teardownOnQueue(deactivateSession: Bool = true) {
        isStopped = true
        if let engineConfigObserver {
            NotificationCenter.default.removeObserver(engineConfigObserver)
            self.engineConfigObserver = nil
        }
        if let engine {
            engine.stop()
            if let sourceNode {
                engine.detach(sourceNode)
            }
        }
        engine = nil
        sourceNode = nil
        if let converter {
            AudioConverterDispose(converter)
            self.converter = nil
        }
        ring.clear()
        configuredRate = 0
        configuredChannels = 0
        lastTrimCheck = nil
        minWindowOccupied = Int.max
        if deactivateSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }
}

private let opusPacketConsumedStatus: OSStatus = 1

private struct OpusInputState {
    let data: UnsafeRawPointer
    let byteSize: UInt32
    var packetDesc: AudioStreamPacketDescription
    var consumed: Bool
}

private let opusInputDataProc: AudioConverterComplexInputDataProc = { _, ioNumberDataPackets, ioData, outDataPacketDescription, inUserData in
    guard let inUserData else {
        ioNumberDataPackets.pointee = 0
        return opusPacketConsumedStatus
    }
    let state = inUserData.assumingMemoryBound(to: OpusInputState.self)
    if state.pointee.consumed {
        ioNumberDataPackets.pointee = 0
        return opusPacketConsumedStatus
    }
    state.pointee.consumed = true
    ioNumberDataPackets.pointee = 1
    ioData.pointee.mNumberBuffers = 1
    ioData.pointee.mBuffers.mNumberChannels = 0
    ioData.pointee.mBuffers.mDataByteSize = state.pointee.byteSize
    ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: state.pointee.data)
    if let outDataPacketDescription {
        outDataPacketDescription.pointee = withUnsafeMutablePointer(to: &state.pointee.packetDesc) { $0 }
    }
    return noErr
}

private final class FloatRingBuffer: @unchecked Sendable {
    private var lock = os_unfair_lock_s()
    private var storage: [Float]
    private var readIndex = 0
    private var writeIndex = 0
    private var count = 0
    private var discontinuityGen: UInt64 = 0

    init(capacity: Int) {
        self.storage = [Float](repeating: 0, count: max(1, capacity))
    }

    func reset(capacity: Int) {
        os_unfair_lock_lock(&lock)
        if storage.count != capacity {
            storage = [Float](repeating: 0, count: max(1, capacity))
        }
        readIndex = 0
        writeIndex = 0
        count = 0
        discontinuityGen &+= 1
        os_unfair_lock_unlock(&lock)
    }

    func clear() {
        os_unfair_lock_lock(&lock)
        readIndex = 0
        writeIndex = 0
        count = 0
        discontinuityGen &+= 1
        os_unfair_lock_unlock(&lock)
    }

    func push(_ samples: UnsafePointer<Float>, count incoming: Int) -> Int {
        guard incoming > 0 else { return 0 }
        os_unfair_lock_lock(&lock)
        let cap = storage.count
        var srcOffset = 0
        var remaining = incoming
        if remaining >= cap {
            srcOffset = remaining - cap
            remaining = cap
            readIndex = 0
            writeIndex = 0
            count = 0
            discontinuityGen &+= 1
        } else if count + remaining > cap {
            let dropCount = count + remaining - cap
            readIndex = (readIndex + dropCount) % cap
            count -= dropCount
            discontinuityGen &+= 1
        }
        let firstChunk = min(remaining, cap - writeIndex)
        storage.withUnsafeMutableBufferPointer { dst in
            dst.baseAddress!.advanced(by: writeIndex).update(from: samples.advanced(by: srcOffset), count: firstChunk)
            let secondChunk = remaining - firstChunk
            if secondChunk > 0 {
                dst.baseAddress!.update(from: samples.advanced(by: srcOffset + firstChunk), count: secondChunk)
            }
        }
        writeIndex = (writeIndex + remaining) % cap
        count += remaining
        let occupied = count
        os_unfair_lock_unlock(&lock)
        return occupied
    }

    func skip(_ samples: Int, minRemaining: Int) {
        os_unfair_lock_lock(&lock)
        if count > minRemaining + samples {
            readIndex = (readIndex + samples) % storage.count
            count -= samples
            discontinuityGen &+= 1
        }
        os_unfair_lock_unlock(&lock)
    }

    func tryPop(into dest: UnsafeMutablePointer<Float>, maxSamples: Int, channels: Int) -> (Int, UInt64) {
        guard os_unfair_lock_trylock(&lock) else { return (0, 0) }
        let aligned = (min(count, maxSamples) / channels) * channels
        let gen = discontinuityGen
        if aligned > 0 {
            let cap = storage.count
            let firstChunk = min(aligned, cap - readIndex)
            storage.withUnsafeBufferPointer { src in
                dest.update(from: src.baseAddress!.advanced(by: readIndex), count: firstChunk)
                let secondChunk = aligned - firstChunk
                if secondChunk > 0 {
                    dest.advanced(by: firstChunk).update(from: src.baseAddress!, count: secondChunk)
                }
            }
            readIndex = (readIndex + aligned) % cap
            count -= aligned
        }
        os_unfair_lock_unlock(&lock)
        return (aligned, gen)
    }
}

private final class RenderState: @unchecked Sendable {
    private let channels: Int
    private let declickFrames: Int
    private var scratch: [Float]
    private var transitionStart: [Float]
    private var lastOutput: [Float]
    private var transitionFrame: Int
    private var hadInput = false
    private var observedGen: UInt64 = 0

    init(channels: Int, declickFrames: Int) {
        self.channels = channels
        self.declickFrames = max(1, declickFrames)
        self.scratch = [Float](repeating: 0, count: 4096 * channels)
        self.transitionStart = [Float](repeating: 0, count: channels)
        self.lastOutput = [Float](repeating: 0, count: channels)
        self.transitionFrame = self.declickFrames
    }

    func render(into buffers: UnsafeMutableAudioBufferListPointer, frameCount: Int, ring: FloatRingBuffer) {
        let wantedSamples = min(frameCount * channels, scratch.count)
        let (popped, gen) = scratch.withUnsafeMutableBufferPointer { ptr in
            ring.tryPop(into: ptr.baseAddress!, maxSamples: wantedSamples, channels: channels)
        }
        if gen != 0 && gen != observedGen {
            observedGen = gen
            for c in 0..<channels { transitionStart[c] = lastOutput[c] }
            transitionFrame = 0
        }
        let availableFrames = popped / channels
        let bufferCount = min(buffers.count, channels)

        for frame in 0..<frameCount {
            let hasInput = frame < availableFrames
            if hasInput != hadInput {
                for c in 0..<channels { transitionStart[c] = lastOutput[c] }
                transitionFrame = 0
                hadInput = hasInput
            }
            let weight: Float
            if transitionFrame < declickFrames {
                transitionFrame += 1
                weight = Float(transitionFrame) / Float(declickFrames)
            } else {
                weight = 1.0
            }
            let invWeight = 1.0 - weight
            let srcBase = frame * channels
            for c in 0..<bufferCount {
                let target: Float = hasInput ? scratch[srcBase + c] : 0.0
                let sample = transitionStart[c] * invWeight + target * weight
                lastOutput[c] = sample
                if let ptr = buffers[c].mData?.assumingMemoryBound(to: Float.self) {
                    ptr[frame] = sample
                }
            }
        }
    }
}
