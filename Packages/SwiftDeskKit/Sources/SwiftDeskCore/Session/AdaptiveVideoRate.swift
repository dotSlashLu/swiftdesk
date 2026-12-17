// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import Foundation

/// One observation window per second. Never change the user's quality or FPS ceiling.
public struct VideoRatePolicy {
    public private(set) var level = 0
    private var stableSeconds = 0
    private var baselineMs: Double?

    public init() {}

    public var qualityReduction: Double { Double(level) * 0.065 }

    public func effectiveFPS(_ requested: Int) -> Int {
        let fractions = [100, 100, 100, 80, 65, 50, 35, 25, 15, 12]
        return max(15, min(120, requested) * fractions[level] / 100)
    }

    public mutating func sample(sent: Int, dropped: Int, sendSeconds: Double, rttMs: Double?, overdue: Bool) {
        var highLatency = overdue
        if let rttMs {
            let baseline = baselineMs ?? rttMs
            highLatency = highLatency || rttMs > max(baseline * 1.65, baseline + 60)
            baselineMs = min(rttMs, baseline + 0.5)
        }
        let loss = Double(dropped) / Double(max(1, sent + dropped))
        if highLatency || loss >= 0.05 || sendSeconds >= 0.80 {
            level = min(9, level + ((overdue || loss > 0.25) ? 2 : 1))
            stableSeconds = 0
        } else if dropped == 0, sendSeconds < 0.55, rttMs != nil {
            stableSeconds += 1
            if stableSeconds >= 4 {
                level = max(0, level - 1)
                stableSeconds = 0
            }
        } else {
            stableSeconds = 0
        }
    }
}

public final class AdaptiveVideoRate: @unchecked Sendable {
    private let lock = NSLock()
    private var policy = VideoRatePolicy()
    private var sent = 0
    private var dropped = 0
    private var sendSeconds = 0.0
    private var probe: UInt64?
    private var rtt: Double?
    private var ceiling = 60
    private var lastFPS = 60
    private var lastReduction = 0.0

    public init() {}

    public func setFPS(_ requested: Int) -> Int {
        lock.withLock {
            ceiling = max(15, min(120, requested))
            lastFPS = policy.effectiveFPS(ceiling)
            return lastFPS
        }
    }

    public func recordDrop() { lock.withLock { dropped += 1 } }

    public func recordSend(since start: UInt64) {
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        lock.withLock {
            sent += 1
            sendSeconds += Double(elapsed) / 1e9
        }
    }

    public func pong(_ timestamp: UInt64) {
        lock.withLock {
            guard timestamp == probe else { return }
            rtt = Double(DispatchTime.now().uptimeNanoseconds / 1000 - timestamp) / 1000
            probe = nil
        }
    }

    public func monitor(encoder: HardwareVideoEncoder, updateFPS: (Int) -> Void,
                        send: (ControlMessage) async throws -> Void) async {
        while !Task.isCancelled {
            let now = DispatchTime.now().uptimeNanoseconds / 1000
            let changes = lock.withLock { () -> (Double?, Int?) in
                let overdue = probe.map { now >= $0 + 950_000 } ?? false
                policy.sample(sent: sent, dropped: dropped, sendSeconds: sendSeconds, rttMs: rtt, overdue: overdue)
                sent = 0
                dropped = 0
                sendSeconds = 0
                rtt = nil
                probe = now
                let fps = policy.effectiveFPS(ceiling)
                let reduction = policy.qualityReduction
                defer { lastFPS = fps; lastReduction = reduction }
                return (lastReduction == reduction ? nil : reduction, lastFPS == fps ? nil : fps)
            }
            if let reduction = changes.0 { encoder.setQualityReduction(reduction) }
            if let fps = changes.1 { updateFPS(fps) }
            do {
                try await send(.ping(timestampMicros: now))
                try await Task.sleep(for: .seconds(1))
            } catch { return }
        }
    }
}
