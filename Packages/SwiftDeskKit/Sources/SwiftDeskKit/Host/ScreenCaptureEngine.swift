// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

#if os(macOS)
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import IOKit.pwr_mgt
@preconcurrency import ScreenCaptureKit

public enum ScreenCaptureError: Error, LocalizedError {
    case permissionDenied
    case noDisplayAvailable
    case streamFailed(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Screen Recording permission is required to share this Mac's screen."
        case .noDisplayAvailable:
            return "No active display is available for capture."
        case .streamFailed(let msg):
            return "ScreenCaptureKit stream failed: \(msg)"
        }
    }
}

/// Native macOS 14+ capture engine using `ScreenCaptureKit` for zero-copy GPU display frames
/// and built-in system audio capture, paired with `VirtualDisplayManager` for adaptive resolution.
public final class ScreenCaptureEngine: NSObject, HostFrameSource, @unchecked Sendable {
    private let stateLock = NSLock()
    private let videoQueue = DispatchQueue(label: "com.swiftdesk.capture.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "com.swiftdesk.capture.audio", qos: .userInteractive)

    private var stream: SCStream?
    private var virtualDisplayManager = VirtualDisplayManager()
    private let windowRelocator = WindowRelocator()
    private var currentDisplayID: CGDirectDisplayID?
    private var currentCaptureWidth: Int = 1920
    private var currentCaptureHeight: Int = 1080
    private var currentScalePercent: UInt16 = 200
    private var targetFPS: Int = 60
    private var lastVideoEmitNanos: UInt64 = 0
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastFramePTS: CMTime = .zero
    private var audioEnabled: Bool = true
    private var onVideoFrame: (@Sendable (CVPixelBuffer, CMTime, UInt16) -> Void)?
    private var onAudioPCM: (@Sendable ([Float], UInt64) -> Void)?
    private var audioAccumulator: [Float] = []
    var onDeferredResize: (@Sendable (ViewportResizeRequest) -> Void)?
    private var pendingResizeWhileLocked: ViewportResizeRequest?
    private var unlockMonitorTask: Task<Void, Never>?
    private var sleepAssertionID: IOPMAssertionID = 0

    public var onActiveDisplayChanged: (@Sendable (CGDirectDisplayID) -> Void)?

    public static func isScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return isScreenLocked(in: dict)
    }

    static func isScreenLocked(in session: [String: Any]) -> Bool {
        session["CGSSessionScreenIsLocked"] as? Bool == true
    }

    private typealias SACLockScreenImmediateFn = @convention(c) () -> Void

    private static let lockScreenFn: SACLockScreenImmediateFn? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
              let sym = dlsym(handle, "SACLockScreenImmediate") else {
            return nil
        }
        return unsafeBitCast(sym, to: SACLockScreenImmediateFn.self)
    }()

    /// Immediately locks the macOS desktop session (used after a remote viewer disconnects and
    /// physical displays have been restored).
    public static func lockScreen() {
        guard !isScreenLocked() else { return }
        lockScreenFn?()
    }

    public static func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    public static func requestScreenRecordingPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    public func availableDisplays() async -> [DisplayDescriptor] {
        Self.wakeDisplaysIfNeeded()
        let mainID = virtualDisplayManager.physicalMainID ?? CGMainDisplayID()
        let active = stateLock.withLock { currentDisplayID } ?? mainID
        let virtualID = virtualDisplayManager.activeDisplayID

        func showsLockScreen(_ id: CGDirectDisplayID) -> Bool? {
            guard id == mainID, id == active, id != virtualID, Self.isScreenLocked() else { return nil }
            return true
        }

        if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
           !content.displays.isEmpty {
            let disabledPhysical = virtualDisplayManager.disabledPhysicalDisplays
            var descriptors: [DisplayDescriptor] = []

            let ordered = content.displays.sorted { lhs, rhs in
                func rank(_ id: UInt32) -> (Int, UInt32) {
                    (id == mainID ? 0 : id == virtualID ? 2 : 1, id)
                }
                return rank(lhs.displayID) < rank(rhs.displayID)
            }
            let liveIDs = Set(ordered.map(\.displayID))

            // Include temporarily disabled physical monitors so the viewer's display picker
            // can still switch back to any physical display and reflect disabled status.
            let sortedDisabled = disabledPhysical
                .filter { !liveIDs.contains($0.displayID) }
                .sorted { lhs, rhs in
                    (lhs.isPrimary ? 0 : 1, lhs.displayID) < (rhs.isPrimary ? 0 : 1, rhs.displayID)
                }

            var physicalIndex = 0
            for phys in sortedDisabled {
                physicalIndex += 1
                let (pixelW, pixelH) = Self.clampCaptureSize(width: phys.pixelWidth, height: phys.pixelHeight)
                descriptors.append(DisplayDescriptor(
                    id: phys.displayID,
                    name: "Display \(physicalIndex)",
                    width: pixelW,
                    height: pixelH,
                    scaleFactor: max(1.0, phys.scaleFactor),
                    isVirtual: false,
                    isPrimary: phys.isPrimary,
                    isActive: false,
                    isDisabled: true
                ))
            }

            for scDisplay in ordered {
                let mode = CGDisplayCopyDisplayMode(scDisplay.displayID)
                let rawW = mode?.pixelWidth ?? scDisplay.width
                let rawH = mode?.pixelHeight ?? scDisplay.height
                let (pixelW, pixelH) = Self.clampCaptureSize(width: rawW, height: rawH)
                let scale = scDisplay.width > 0 ? Double(pixelW) / Double(scDisplay.width) : 2.0
                let isVirtual = (virtualID != nil && scDisplay.displayID == virtualID)
                let name: String
                if isVirtual {
                    name = "ScreenSwoop Adaptive Display"
                } else {
                    physicalIndex += 1
                    name = "Display \(physicalIndex)"
                }
                descriptors.append(DisplayDescriptor(
                    id: scDisplay.displayID,
                    name: name,
                    width: pixelW,
                    height: pixelH,
                    scaleFactor: max(1.0, scale),
                    isVirtual: isVirtual,
                    isPrimary: scDisplay.displayID == mainID,
                    isActive: scDisplay.displayID == active,
                    showsLockScreen: showsLockScreen(scDisplay.displayID)
                ))
            }
            return descriptors
        }

        // Fallback to CoreGraphics active display list if ScreenCaptureKit is still waking up
        // so the viewer always receives a valid primary display descriptor during handshake.
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        guard count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return ids.prefix(Int(count)).enumerated().map { idx, id in
            let bounds = CGDisplayBounds(id)
            let mode = CGDisplayCopyDisplayMode(id)
            let rawW = mode?.pixelWidth ?? Int(bounds.width)
            let rawH = mode?.pixelHeight ?? Int(bounds.height)
            let (pixelW, pixelH) = Self.clampCaptureSize(width: max(64, rawW), height: max(64, rawH))
            let scale = bounds.width > 0 ? Double(pixelW) / Double(bounds.width) : 2.0
            let isVirtual = (virtualID != nil && id == virtualID)
            return DisplayDescriptor(
                id: id,
                name: isVirtual ? "ScreenSwoop Adaptive Display" : "Display \(idx + 1)",
                width: pixelW,
                height: pixelH,
                scaleFactor: max(1.0, scale),
                isVirtual: isVirtual,
                isPrimary: id == mainID,
                isActive: id == active,
                showsLockScreen: showsLockScreen(id)
            )
        }
    }

    public func start(
        displayID: UInt32?,
        targetFPS: Int,
        audioEnabled: Bool,
        onVideoFrame: @escaping @Sendable (CVPixelBuffer, CMTime, UInt16) -> Void,
        onAudioPCM: @escaping @Sendable ([Float], UInt64) -> Void
    ) async throws {
        guard Self.hasScreenRecordingPermission() else {
            throw ScreenCaptureError.permissionDenied
        }
        await stop()

        stateLock.withLock {
            self.targetFPS = max(15, min(targetFPS, 120))
            self.lastVideoEmitNanos = 0
            self.audioEnabled = audioEnabled
            self.onVideoFrame = onVideoFrame
            self.onAudioPCM = onAudioPCM
            self.audioAccumulator.removeAll(keepingCapacity: true)
        }

        try await startCaptureStream(displayID: displayID)
    }

    public func selectPhysicalDisplay(_ id: UInt32) async throws {
        // A display selection sent before locking can arrive after loginwindow takes over.
        let target = id == 0 || Self.isScreenLocked() ? (virtualDisplayManager.physicalMainID ?? CGMainDisplayID()) : id
        let wasDisabled = virtualDisplayManager.physicalDisplaysDisabled
        let isKnownDisabled = virtualDisplayManager.disabledPhysicalDisplays.contains { $0.displayID == target }
        guard target != virtualDisplayManager.activeDisplayID,
              (CGDisplayIsActive(target) != 0 || isKnownDisabled) else {
            throw ScreenCaptureError.noDisplayAvailable
        }
        let watcher = stateLock.withLock {
            pendingResizeWhileLocked = nil
            defer { unlockMonitorTask = nil }
            return unlockMonitorTask
        }
        watcher?.cancel()

        if wasDisabled {
            // Re-enable physical monitors first so WindowServer & ScreenCaptureKit bring target online.
            virtualDisplayManager.restorePhysicalDisplayLayout()
            try? await Task.sleep(nanoseconds: 250_000_000)
            try await startCaptureStream(displayID: target, waitForRequestedDisplay: true)
            await windowRelocator.restoreWindows()
            virtualDisplayManager.teardown()
            return
        }

        // Move capture off the virtual screen before destroying its WindowServer object.
        try await startCaptureStream(displayID: target)
        await restorePhysicalDesktop()
    }

    var isShowingLockScreenDisplay: Bool {
        let mainID = virtualDisplayManager.physicalMainID ?? CGMainDisplayID()
        let active = stateLock.withLock { currentDisplayID }
        let virtualID = virtualDisplayManager.activeDisplayID
        return active == mainID && active != virtualID && !virtualDisplayManager.physicalDisplaysDisabled
    }

    func showLockScreenDisplayIfNeeded() async {
        for attempt in 0..<4 {
            guard Self.isScreenLocked() else { return }
            if isShowingLockScreenDisplay { return }
            do {
                try await selectPhysicalDisplay(0)
                return
            } catch {
                guard attempt < 3 else { return }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    public func resizeViewport(_ request: ViewportResizeRequest) async -> ViewportResizeAck {
        // On macOS lock screen, the login password field only appears on the physical Main Display.
        // Creating or switching to a virtual display while locked shows only a bare wallpaper.
        // Defer adaptive virtual-display creation until the Mac unlocks.
        if Self.isScreenLocked() {
            // A previously promoted virtual display can still be the system main display.
            try? await selectPhysicalDisplay(0)
            let (curW, curH, curScale) = stateLock.withLock { () -> (Int, Int, Double) in
                self.pendingResizeWhileLocked = request
                return (self.currentCaptureWidth, self.currentCaptureHeight, Double(self.currentScalePercent) / 100.0)
            }
            startUnlockWatcherIfNeeded()
            return ViewportResizeAck(
                requestID: request.requestID,
                accepted: true,
                actualWidth: curW,
                actualHeight: curH,
                actualScaleFactor: curScale
            )
        }

        stateLock.withLock { self.pendingResizeWhileLocked = nil }
        return await applyVirtualDisplayResize(request)
    }

    private func applyVirtualDisplayResize(_ request: ViewportResizeRequest) async -> ViewportResizeAck {
        do {
            let result = try virtualDisplayManager.ensureDisplay(
                widthPoints: request.widthPoints,
                heightPoints: request.heightPoints,
                scaleFactor: request.scaleFactor
            )
            // Wait for WindowServer + ScreenCaptureKit to publish the newly created virtual display.
            try await startCaptureStream(displayID: result.displayID, waitForRequestedDisplay: true)

            // Snapshot exact physical-display window frames BEFORE disabling physical displays or
            // promoting the virtual display to (0, 0), so disconnect restores original coordinates.
            if !virtualDisplayManager.hasPromotedPrimary {
                await windowRelocator.snapshotOriginalFrames(excluding: result.displayID)
            }
            _ = virtualDisplayManager.isolateToVirtualDisplay(
                virtualID: result.displayID,
                logicalWidth: result.logicalWidth,
                disablePhysicalDisplays: true
            )
            try? await Task.sleep(nanoseconds: 180_000_000)

            // Fit any oversized 4K/2K windows cleanly inside the virtual display viewport.
            await windowRelocator.relocateWindows(to: result.displayID)
            return ViewportResizeAck(
                requestID: request.requestID,
                accepted: true,
                actualWidth: result.pixelWidth,
                actualHeight: result.pixelHeight,
                actualScaleFactor: result.scaleFactor
            )
        } catch {
            return ViewportResizeAck(
                requestID: request.requestID,
                accepted: false,
                actualWidth: 0,
                actualHeight: 0,
                actualScaleFactor: request.scaleFactor,
                errorMessage: error.localizedDescription
            )
        }
    }

    private func startUnlockWatcherIfNeeded() {
        let alreadyRunning = stateLock.withLock { unlockMonitorTask != nil }
        guard !alreadyRunning else { return }
        let task = Task<Void, Never> { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self else { return }
                if Task.isCancelled { return }
                if !Self.isScreenLocked() {
                    let pending = self.stateLock.withLock { () -> ViewportResizeRequest? in
                        let req = self.pendingResizeWhileLocked
                        self.pendingResizeWhileLocked = nil
                        self.unlockMonitorTask = nil
                        return req
                    }
                    if let pending {
                        self.onDeferredResize?(pending)
                    }
                    return
                }
            }
        }
        stateLock.withLock { unlockMonitorTask = task }
    }

    public func updateTargetFPS(_ fps: Int) async {
        let clamped = max(15, min(fps, 120))
        let snapshot = stateLock.withLock { () -> (SCStream?, Int, Int, Bool) in
            self.targetFPS = clamped
            self.lastVideoEmitNanos = 0
            return (self.stream, self.currentCaptureWidth, self.currentCaptureHeight, self.audioEnabled)
        }
        guard let activeStream = snapshot.0 else { return }
        let config = SCStreamConfiguration()
        config.width = snapshot.1
        config.height = snapshot.2
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(clamped))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 3
        config.showsCursor = false
        config.capturesAudio = snapshot.3
        config.sampleRate = Int(AudioToolboxEncoder.sampleRate)
        config.channelCount = Int(AudioToolboxEncoder.channels)
        try? await activeStream.updateConfiguration(config)
    }

    public func reemitLastFrame() {
        let snapshot = stateLock.withLock { () -> (CVPixelBuffer?, CMTime, UInt16, (@Sendable (CVPixelBuffer, CMTime, UInt16) -> Void)?) in
            (lastPixelBuffer, lastFramePTS, currentScalePercent, onVideoFrame)
        }
        guard let pb = snapshot.0, let cb = snapshot.3 else { return }
        videoQueue.async {
            let bumpedPTS = CMTimeAdd(snapshot.1, CMTime(value: 1, timescale: 1000))
            cb(pb, bumpedPTS, snapshot.2)
        }
    }

    public func stop() async {
        let (active, watcher, assertion) = stateLock.withLock { () -> (SCStream?, Task<Void, Never>?, IOPMAssertionID) in
            let s = stream
            let w = unlockMonitorTask
            let a = sleepAssertionID
            stream = nil
            currentDisplayID = nil
            unlockMonitorTask = nil
            pendingResizeWhileLocked = nil
            lastPixelBuffer = nil
            sleepAssertionID = 0
            return (s, w, a)
        }
        watcher?.cancel()
        if assertion != 0 {
            IOPMAssertionRelease(assertion)
        }
        if let active {
            try? await active.stopCapture()
        }
        await restorePhysicalDesktop()
    }

    private func restorePhysicalDesktop() async {
        if virtualDisplayManager.activeDisplayID != nil {
            let wasDisabled = virtualDisplayManager.physicalDisplaysDisabled
            // Restore physical display arrangement first so original 4K/2K coordinates are valid,
            // then return moved windows to their saved physical frames, then destroy virtual display.
            virtualDisplayManager.restorePhysicalDisplayLayout()
            try? await Task.sleep(nanoseconds: wasDisabled ? 350_000_000 : 150_000_000)
            await windowRelocator.restoreWindows()
            virtualDisplayManager.teardown()
        }
    }

    // MARK: - Private

    private static func wakeDisplaysIfNeeded() {
        var assertionID: IOPMAssertionID = 0
        IOPMAssertionDeclareUserActivity(
            "ScreenSwoop remote session" as CFString,
            kIOPMUserActiveLocal,
            &assertionID
        )
    }

    /// Caps capture resolution to Apple Silicon hardware HEVC encoder limits (max 3840px on the
    /// longest side, even dimensions) while preserving exact aspect ratio (e.g. 6016x3384 -> 3840x2160).
    private static func clampCaptureSize(width: Int, height: Int, maxLongestSide: Int = 3840) -> (Int, Int) {
        let w = max(64, width)
        let h = max(64, height)
        let longest = max(w, h)
        if longest <= maxLongestSide {
            return (w & ~1, h & ~1)
        }
        let ratio = Double(maxLongestSide) / Double(longest)
        let scaledW = max(64, Int((Double(w) * ratio).rounded()) & ~1)
        let scaledH = max(64, Int((Double(h) * ratio).rounded()) & ~1)
        return (scaledW, scaledH)
    }

    private func startCaptureStream(displayID: UInt32?, waitForRequestedDisplay: Bool = false) async throws {
        Self.wakeDisplaysIfNeeded()
        // Keep the display awake for the duration of the active remote session.
        stateLock.withLock {
            if self.sleepAssertionID == 0 {
                var id: IOPMAssertionID = 0
                if IOPMAssertionCreateWithName(
                    kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                    "ScreenSwoop active remote session" as CFString,
                    &id
                ) == kIOReturnSuccess {
                    self.sleepAssertionID = id
                }
            }
        }

        var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        if waitForRequestedDisplay, let requested = displayID,
           !content.displays.contains(where: { $0.displayID == requested }) {
            for _ in 0..<15 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if let refreshed = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) {
                    content = refreshed
                    if refreshed.displays.contains(where: { $0.displayID == requested }) {
                        break
                    }
                }
            }
        }
        let selected: SCDisplay
        if let requested = displayID, let match = content.displays.first(where: { $0.displayID == requested }) {
            selected = match
        } else if displayID != nil && displayID != 0 {
            throw ScreenCaptureError.noDisplayAvailable
        } else if let primary = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) {
            selected = primary
        } else if let first = content.displays.first {
            selected = first
        } else {
            throw ScreenCaptureError.noDisplayAvailable
        }

        let mode = CGDisplayCopyDisplayMode(selected.displayID)
        let (pixelW, pixelH) = Self.clampCaptureSize(
            width: mode?.pixelWidth ?? selected.width,
            height: mode?.pixelHeight ?? selected.height
        )
        let scale = selected.width > 0 ? Double(pixelW) / Double(selected.width) : 2.0

        let (fps, wantAudio, existing) = stateLock.withLock { (targetFPS, audioEnabled, stream) }
        func commitSelection() {
            stateLock.withLock {
                self.lastPixelBuffer = nil
                self.lastVideoEmitNanos = 0
                self.currentDisplayID = selected.displayID
                self.currentCaptureWidth = pixelW
                self.currentCaptureHeight = pixelH
                self.currentScalePercent = UInt16((max(1.0, scale) * 100.0).rounded())
            }
            onActiveDisplayChanged?(selected.displayID)
        }

        let filter = SCContentFilter(display: selected, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = pixelW
        config.height = pixelH
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 3
        // Keep the video stream free of a laggy baked-in remote cursor; the client renders
        // a zero-latency local hardware cursor synchronized via CursorMonitor shapes.
        config.showsCursor = false
        config.capturesAudio = wantAudio
        config.sampleRate = Int(AudioToolboxEncoder.sampleRate)
        config.channelCount = Int(AudioToolboxEncoder.channels)

        if let existing {
            try await existing.updateContentFilter(filter)
            try await existing.updateConfiguration(config)
            commitSelection()
            return
        }

        let newStream = SCStream(filter: filter, configuration: config, delegate: self)
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        if wantAudio {
            try newStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        }
        commitSelection()
        try await newStream.startCapture()

        stateLock.withLock {
            self.stream = newStream
        }
    }
}

extension ScreenCaptureEngine: SCStreamOutput, SCStreamDelegate {
    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard CMSampleBufferIsValid(sampleBuffer) else { return }

        switch type {
        case .screen:
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let nowNanos = DispatchTime.now().uptimeNanoseconds
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let (cb, scale, shouldEmit): ((@Sendable (CVPixelBuffer, CMTime, UInt16) -> Void)?, UInt16, Bool) = stateLock.withLock {
                self.lastPixelBuffer = pixelBuffer
                self.lastFramePTS = pts
                let minIntervalNanos = UInt64(900_000_000 / max(15, self.targetFPS))
                if self.lastVideoEmitNanos > 0, nowNanos >= self.lastVideoEmitNanos,
                   (nowNanos - self.lastVideoEmitNanos) < minIntervalNanos {
                    return (nil, 0, false)
                }
                self.lastVideoEmitNanos = nowNanos
                return (self.onVideoFrame, self.currentScalePercent, true)
            }
            guard shouldEmit, let cb else { return }
            cb(pixelBuffer, pts, scale)

        case .audio:
            handleAudioSampleBuffer(sampleBuffer)

        default:
            break
        }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        // Session layer observes stream lifecycle through frame watchdog or explicit stop.
    }

    private func handleAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else { return }
        let asbd = asbdPtr.pointee
        let channels = Int(asbd.mChannelsPerFrame)
        guard channels >= 1 else { return }

        var blockBuffer: CMBlockBuffer?
        var bufferListSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &bufferListSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard bufferListSize > 0 else { return }

        let rawList = UnsafeMutableRawPointer.allocate(byteCount: bufferListSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawList.deallocate() }
        let ablPtr = rawList.bindMemory(to: AudioBufferList.self, capacity: 1)

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: bufferListSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        var interleaved: [Float] = []

        if isNonInterleaved, buffers.count >= 2,
           let leftRaw = buffers[0].mData,
           let rightRaw = buffers[1].mData {
            let frames = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size
            let left = leftRaw.bindMemory(to: Float.self, capacity: frames)
            let right = rightRaw.bindMemory(to: Float.self, capacity: frames)
            interleaved.reserveCapacity(frames * 2)
            for i in 0..<frames {
                interleaved.append(left[i])
                interleaved.append(right[i])
            }
        } else if let first = buffers.first, let dataPtr = first.mData {
            let count = Int(first.mDataByteSize) / MemoryLayout<Float>.size
            let floats = dataPtr.bindMemory(to: Float.self, capacity: count)
            if channels == 1 {
                interleaved.reserveCapacity(count * 2)
                for i in 0..<count {
                    interleaved.append(floats[i])
                    interleaved.append(floats[i])
                }
            } else {
                interleaved = Array(UnsafeBufferPointer(start: floats, count: count))
            }
        }

        guard !interleaved.isEmpty else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsMicros: UInt64 = pts.isValid && pts.seconds.isFinite && pts.seconds >= 0
            ? UInt64(pts.seconds * 1_000_000)
            : 0

        let chunkSize = AudioToolboxEncoder.framesPerPacket * Int(AudioToolboxEncoder.channels)
        var chunksToEmit: [[Float]] = []

        stateLock.lock()
        let cb = onAudioPCM
        audioAccumulator.append(contentsOf: interleaved)
        while audioAccumulator.count >= chunkSize {
            chunksToEmit.append(Array(audioAccumulator.prefix(chunkSize)))
            audioAccumulator.removeFirst(chunkSize)
        }
        stateLock.unlock()

        for chunk in chunksToEmit {
            cb?(chunk, ptsMicros)
        }
    }
}
#endif
