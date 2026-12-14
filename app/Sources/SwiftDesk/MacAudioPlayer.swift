// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import AVFoundation
import Foundation

/// Low-latency real-time macOS audio player for decoded Float32 interleaved stereo PCM frames.
/// Uses an adaptive jitter buffer with pre-roll, stereo-aligned overflow trimming, and short
/// de-click fades so remote audio stays smooth over WAN relays with variable packet arrival.
final class MacAudioPlayer: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var ring: [Float]
    private var readIndex = 0
    private var writeIndex = 0
    private var available = 0
    private let capacity: Int
    private let preRollSamples: Int
    private let highWaterSamples: Int
    private let targetTrimSamples: Int
    private let fadeFrames: Int
    private var isBuffering = true
    private var fadeInRemaining = 0
    private var lastLeft: Float = 0
    private var lastRight: Float = 0
    private var isRunning = false
    private var _muted = false

    var muted: Bool {
        get { lock.withLock { _muted } }
        set {
            lock.withLock { _muted = newValue }
            if newValue { stop() }
        }
    }

    init(
        sampleRate: Double = 48_000,
        channels: Int = 2,
        bufferMs: Int = 320,
        preRollMs: Int = 60,
        highWaterMs: Int = 180,
        targetTrimMs: Int = 80
    ) {
        let samplesPerMs = Int(sampleRate) * channels / 1000
        let rawCap = max(4096, samplesPerMs * bufferMs)
        self.capacity = rawCap & ~1
        self.preRollSamples = (samplesPerMs * preRollMs) & ~1
        self.highWaterSamples = min(self.capacity - 2, (samplesPerMs * highWaterMs) & ~1)
        self.targetTrimSamples = min(self.highWaterSamples, (samplesPerMs * targetTrimMs) & ~1)
        self.fadeFrames = max(32, Int(sampleRate) * 5 / 1000) // 5ms de-click ramp
        self.ring = [Float](repeating: 0, count: self.capacity)
    }

    deinit {
        stop()
    }

    func enqueuePCM(_ interleaved: [Float]) {
        // Ensure stereo pair alignment so L/R channels can never swap.
        let count = interleaved.count & ~1
        guard count > 0, !muted else { return }
        startIfNeeded()

        lock.lock()
        defer { lock.unlock() }

        // Trim only when queued audio exceeds highWater, dropping back to targetTrim on stereo boundaries.
        if available + count > highWaterSamples {
            let excess = (available + count) - targetTrimSamples
            let drop = min(available, excess) & ~1
            if drop > 0 {
                readIndex = (readIndex + drop) % capacity
                available -= drop
                fadeInRemaining = fadeFrames
            }
        }

        for i in 0..<count {
            ring[writeIndex] = interleaved[i]
            writeIndex = (writeIndex + 1) % capacity
            if available < capacity {
                available += 1
            } else {
                // Overflow safety: advance by 2 on pair boundary.
                readIndex = (readIndex + 1) % capacity
            }
        }
        // Keep readIndex & available even after any edge wrap.
        if (available & 1) != 0 {
            readIndex = (readIndex + 1) % capacity
            available -= 1
        }
    }

    func stop() {
        lock.lock()
        let activeEngine = engine
        engine = nil
        sourceNode = nil
        isRunning = false
        isBuffering = true
        fadeInRemaining = 0
        lastLeft = 0
        lastRight = 0
        readIndex = 0
        writeIndex = 0
        available = 0
        lock.unlock()
        activeEngine?.stop()
    }

    private func startIfNeeded() {
        lock.lock()
        if isRunning {
            lock.unlock()
            return
        }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let newEngine = AVAudioEngine()
        let node = AVAudioSourceNode(format: format) { [weak self] _, _, frameCount, audioBufferList -> OSStatus in
            guard let self else { return noErr }
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard abl.count >= 2,
                  let leftPtr = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  let rightPtr = abl[1].mData?.assumingMemoryBound(to: Float.self)
            else { return noErr }

            let frames = Int(frameCount)
            self.lock.lock()
            defer { self.lock.unlock() }

            if self.isBuffering {
                if self.available >= self.preRollSamples {
                    self.isBuffering = false
                    self.fadeInRemaining = self.fadeFrames
                } else {
                    for i in 0..<frames {
                        leftPtr[i] = 0
                        rightPtr[i] = 0
                    }
                    self.lastLeft = 0
                    self.lastRight = 0
                    return noErr
                }
            }

            let availablePairs = self.available / 2
            let pairs = min(frames, availablePairs)
            for i in 0..<pairs {
                var l = self.ring[self.readIndex]
                self.readIndex = (self.readIndex + 1) % self.capacity
                var r = self.ring[self.readIndex]
                self.readIndex = (self.readIndex + 1) % self.capacity

                if self.fadeInRemaining > 0 {
                    let progress = Float(self.fadeFrames - self.fadeInRemaining + 1) / Float(self.fadeFrames)
                    l *= progress
                    r *= progress
                    self.fadeInRemaining -= 1
                }
                leftPtr[i] = l
                rightPtr[i] = r
                self.lastLeft = l
                self.lastRight = r
            }
            self.available -= pairs * 2

            if pairs < frames {
                // Smooth short fade-out into silence on underrun, then re-buffer pre-roll
                // to absorb WAN jitter instead of rapidly oscillating into choppy buzzes.
                let remaining = frames - pairs
                let decayLen = min(remaining, self.fadeFrames)
                for j in 0..<decayLen {
                    let gain = Float(decayLen - j - 1) / Float(max(1, decayLen))
                    leftPtr[pairs + j] = self.lastLeft * gain
                    rightPtr[pairs + j] = self.lastRight * gain
                }
                for j in (pairs + decayLen)..<frames {
                    leftPtr[j] = 0
                    rightPtr[j] = 0
                }
                self.lastLeft = 0
                self.lastRight = 0
                self.isBuffering = true
            }
            return noErr
        }
        newEngine.attach(node)
        newEngine.connect(node, to: newEngine.mainMixerNode, format: format)
        do {
            try newEngine.start()
            self.engine = newEngine
            self.sourceNode = node
            self.isRunning = true
        } catch {
            // Audio output unavailable (e.g., headless CI host)
        }
        lock.unlock()
    }
}
