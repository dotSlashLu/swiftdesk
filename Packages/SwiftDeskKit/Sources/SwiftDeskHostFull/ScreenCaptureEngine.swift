// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

#if os(macOS)
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
@preconcurrency import ScreenCaptureKit
import SwiftDeskCore
import SwiftDeskHostBasic
import SwiftDeskHostCore

/// Full macOS capture engine composing `PublicScreenCaptureSource` with `VirtualDisplayManager`,
/// `WindowRelocator`, and `LockScreenController` for adaptive Retina virtual displays and
/// physical-display management.
///
/// Isolated inside `SwiftDeskHostFull` and never compiled into App Store or Mobile targets.
public final class ScreenCaptureEngine: HostFrameSource, @unchecked Sendable {
    private let stateLock = NSLock()
    private let publicCapture = PublicScreenCaptureSource(showsCursor: false)
    private let virtualDisplayManager = VirtualDisplayManager()
    private let windowRelocator = WindowRelocator()

    public var onDeferredResize: (@Sendable (ViewportResizeRequest) -> Void)?
    private var previousPhysicalDisplay: CGDirectDisplayID?
    private var pendingResizeWhileLocked: ViewportResizeRequest?
    private var unlockMonitorTask: Task<Void, Never>?

    public var onActiveDisplayChanged: (@Sendable (CGDirectDisplayID) -> Void)? {
        get { publicCapture.onActiveDisplayChanged }
        set { publicCapture.onActiveDisplayChanged = newValue }
    }

    public init() {}

    public static func isScreenLocked() -> Bool {
        LockScreenController.isScreenLocked()
    }

    public static func isScreenLocked(in session: [String: Any]) -> Bool {
        LockScreenController.isScreenLocked(in: session)
    }

    public static func lockScreen() {
        LockScreenController.lockScreen()
    }

    public static func hasScreenRecordingPermission() -> Bool {
        PublicScreenCaptureSource.hasScreenRecordingPermission()
    }

    @discardableResult
    public static func requestScreenRecordingPermission() -> Bool {
        PublicScreenCaptureSource.requestScreenRecordingPermission()
    }

    public func availableDisplays() async -> [DisplayDescriptor] {
        PublicScreenCaptureSource.wakeDisplaysIfNeeded()
        let mainID = virtualDisplayManager.physicalMainID ?? CGMainDisplayID()
        let active = publicCapture.activeDisplayID ?? mainID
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

            let sortedDisabled = disabledPhysical
                .filter { !liveIDs.contains($0.displayID) }
                .sorted { lhs, rhs in
                    (lhs.isPrimary ? 0 : 1, lhs.displayID) < (rhs.isPrimary ? 0 : 1, rhs.displayID)
                }

            var physicalIndex = 0
            for phys in sortedDisabled {
                physicalIndex += 1
                let (pixelW, pixelH) = PublicScreenCaptureSource.clampCaptureSize(width: phys.pixelWidth, height: phys.pixelHeight)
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
                let (pixelW, pixelH) = PublicScreenCaptureSource.clampCaptureSize(width: rawW, height: rawH)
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
            let (pixelW, pixelH) = PublicScreenCaptureSource.clampCaptureSize(width: max(64, rawW), height: max(64, rawH))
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
        await stop()
        try await publicCapture.start(
            displayID: displayID,
            targetFPS: targetFPS,
            audioEnabled: audioEnabled,
            onVideoFrame: onVideoFrame,
            onAudioPCM: onAudioPCM
        )
    }

    public func selectPhysicalDisplay(_ id: UInt32) async throws {
        let target = id == 0 || Self.isScreenLocked() ? (virtualDisplayManager.physicalMainID ?? CGMainDisplayID()) : id
        let wasDisabled = virtualDisplayManager.physicalDisplaysDisabled
        let isKnownDisabled = virtualDisplayManager.disabledPhysicalDisplays.contains { $0.displayID == target }
        guard target != virtualDisplayManager.activeDisplayID,
              (CGDisplayIsActive(target) != 0 || isKnownDisabled) else {
            throw ScreenCaptureError.noDisplayAvailable
        }
        let watcher = stateLock.withLock { () -> Task<Void, Never>? in
            pendingResizeWhileLocked = nil
            defer { unlockMonitorTask = nil }
            return unlockMonitorTask
        }
        watcher?.cancel()

        if wasDisabled {
            virtualDisplayManager.restorePhysicalDisplayLayout()
            try? await Task.sleep(for: .milliseconds(250))
        }
        do {
            try await publicCapture.startCaptureStream(displayID: target, waitForRequestedDisplay: wasDisabled)
        } catch {
            if virtualDisplayManager.activeDisplayID != nil {
                await rollbackVirtualDisplay()
            }
            throw error
        }
        await restorePhysicalDesktop()
    }

    public var isShowingLockScreenDisplay: Bool {
        let mainID = virtualDisplayManager.physicalMainID ?? CGMainDisplayID()
        let active = publicCapture.activeDisplayID
        let virtualID = virtualDisplayManager.activeDisplayID
        return active == mainID && active != virtualID && !virtualDisplayManager.physicalDisplaysDisabled
    }

    public func showLockScreenDisplayIfNeeded() async {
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
        guard VirtualDisplayManager.isVirtualDisplayAPIAvailable else {
            return ViewportResizeAck(
                requestID: request.requestID,
                accepted: false,
                actualWidth: 0,
                actualHeight: 0,
                actualScaleFactor: request.scaleFactor,
                errorMessage: VirtualDisplayError.apiUnavailable.localizedDescription
            )
        }

        if Self.isScreenLocked() {
            try? await selectPhysicalDisplay(0)
            let metrics = publicCapture.currentCaptureMetrics
            stateLock.withLock {
                self.pendingResizeWhileLocked = request
            }
            startUnlockWatcherIfNeeded()
            return ViewportResizeAck(
                requestID: request.requestID,
                accepted: true,
                actualWidth: metrics.width,
                actualHeight: metrics.height,
                actualScaleFactor: metrics.scaleFactor
            )
        }

        stateLock.withLock { self.pendingResizeWhileLocked = nil }
        return await applyVirtualDisplayResize(request)
    }

    private func applyVirtualDisplayResize(_ request: ViewportResizeRequest) async -> ViewportResizeAck {
        if previousPhysicalDisplay == nil {
            previousPhysicalDisplay = publicCapture.activeDisplayID ?? CGMainDisplayID()
        }
        do {
            let result = try virtualDisplayManager.ensureDisplay(
                widthPoints: request.widthPoints,
                heightPoints: request.heightPoints,
                scaleFactor: request.scaleFactor
            )
            try await publicCapture.startCaptureStream(displayID: result.displayID, waitForRequestedDisplay: true)

            if !virtualDisplayManager.hasPromotedPrimary {
                await windowRelocator.snapshotOriginalFrames(excluding: result.displayID)
            }
            guard virtualDisplayManager.isolateToVirtualDisplay(
                virtualID: result.displayID,
                logicalWidth: result.logicalWidth,
                disablePhysicalDisplays: true
            ) else { throw VirtualDisplayError.settingsRejected }
            try? await Task.sleep(nanoseconds: 180_000_000)
            await windowRelocator.relocateWindows(to: result.displayID)

            return ViewportResizeAck(
                requestID: request.requestID,
                accepted: true,
                actualWidth: result.pixelWidth,
                actualHeight: result.pixelHeight,
                actualScaleFactor: result.scaleFactor
            )
        } catch {
            let resumed = await rollbackVirtualDisplay()
            let detail = resumed ? error.localizedDescription :
                "Could not resume capture on a physical display. Reconnect to the Mac."
            return ViewportResizeAck(
                requestID: request.requestID,
                accepted: false,
                actualWidth: 0,
                actualHeight: 0,
                actualScaleFactor: request.scaleFactor,
                errorMessage: detail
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
        await publicCapture.updateTargetFPS(fps)
    }

    public func reemitLastFrame() {
        publicCapture.reemitLastFrame()
    }

    public func stop() async {
        let watcher = stateLock.withLock { () -> Task<Void, Never>? in
            let w = unlockMonitorTask
            unlockMonitorTask = nil
            pendingResizeWhileLocked = nil
            return w
        }
        watcher?.cancel()
        await publicCapture.stop()
        await restorePhysicalDesktop()
    }

    // SCStream may have accepted a new filter but rejected its configuration.
    // Stop it before tearing down its display, then rebuild the stream with the
    // existing media callbacks. A successful start also rebinds the input injector.
    @discardableResult
    private func rollbackVirtualDisplay() async -> Bool {
        let previous = previousPhysicalDisplay
        let primary = virtualDisplayManager.physicalMainID
        return await Self.recoverCapture(
            stopStream: { await self.publicCapture.stop() },
            restoreDesktop: { await self.restorePhysicalDesktop() },
            candidates: { [previous, primary, CGMainDisplayID()].compactMap { $0 } },
            bind: { try await self.publicCapture.startCaptureStream(displayID: $0, waitForRequestedDisplay: true) }
        )
    }

    static func recoverCapture(
        stopStream: () async -> Void, restoreDesktop: () async -> Void,
        candidates: () -> [CGDirectDisplayID], bind: (CGDirectDisplayID) async throws -> Void
    ) async -> Bool {
        await stopStream()
        await restoreDesktop()
        var attempted = Set<CGDirectDisplayID>()
        for id in candidates() where id != 0 && attempted.insert(id).inserted {
            do {
                try await bind(id)
                return true
            } catch { continue }
        }
        await stopStream()
        return false
    }

    private func restorePhysicalDesktop() async {
        previousPhysicalDisplay = nil
        if virtualDisplayManager.activeDisplayID != nil {
            let wasDisabled = virtualDisplayManager.physicalDisplaysDisabled
            virtualDisplayManager.restorePhysicalDisplayLayout()
            try? await Task.sleep(nanoseconds: wasDisabled ? 350_000_000 : 150_000_000)
            await windowRelocator.restoreWindows()
        }
        // Creation can fail after allocating the object but before assigning its ID.
        virtualDisplayManager.teardown()
    }
}
#endif
