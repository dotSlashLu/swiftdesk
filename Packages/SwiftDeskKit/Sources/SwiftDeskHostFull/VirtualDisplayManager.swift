// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

#if os(macOS)
import AppKit
import CoreGraphics
import Darwin
import Foundation
import ObjectiveC

public enum VirtualDisplayError: Error, LocalizedError {
    case apiUnavailable
    case creationFailed
    case settingsRejected

    public var errorDescription: String? {
        switch self {
        case .apiUnavailable:
            return "macOS CGVirtualDisplay runtime API is not available on this system."
        case .creationFailed:
            return "Failed to instantiate macOS virtual display."
        case .settingsRejected:
            return "macOS rejected the requested virtual display resolution."
        }
    }
}

public struct VirtualDisplayGeometry: Sendable, Equatable {
    public let displayID: CGDirectDisplayID
    public let logicalWidth: Int
    public let logicalHeight: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let scaleFactor: Double
}

public struct SavedPhysicalDisplay: Sendable, Equatable {
    public let displayID: CGDirectDisplayID
    public let origin: CGPoint
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let scaleFactor: Double
    public let isPrimary: Bool
}

/// Clean-room Swift/ObjC runtime wrapper around macOS `CGVirtualDisplay` to create and resize
/// a Retina virtual display in place so remote sessions match the viewer window's exact aspect ratio.
public final class VirtualDisplayManager: @unchecked Sendable {
    private typealias CGSConfigureDisplayEnabledFn = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError

    private static let configureDisplayEnabledFn: CGSConfigureDisplayEnabledFn? = {
        for path in [
            "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",
            "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
        ] {
            if let handle = dlopen(path, RTLD_LAZY),
               let sym = dlsym(handle, "CGSConfigureDisplayEnabled") {
                return unsafeBitCast(sym, to: CGSConfigureDisplayEnabledFn.self)
            }
        }
        return nil
    }()

    public static var isVirtualDisplayAPIAvailable: Bool {
        guard let descriptorClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let displayClass = NSClassFromString("CGVirtualDisplay") as? NSObject.Type,
              let _ = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let _ = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type else {
            return false
        }
        let initSel = NSSelectorFromString("initWithDescriptor:")
        let applySel = NSSelectorFromString("applySettings:")
        return descriptorClass.instancesRespond(to: NSSelectorFromString("init"))
            && displayClass.instancesRespond(to: initSel)
            && displayClass.instancesRespond(to: applySel)
    }

    public static var isPhysicalDisplayDisablingAvailable: Bool {
        configureDisplayEnabledFn != nil
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.swiftdesk.virtualdisplay")
    private var activeDisplay: NSObject?
    private var _activeDisplayID: CGDirectDisplayID?
    private var savedPhysicalDisplays: [SavedPhysicalDisplay] = []
    private var _physicalDisplaysDisabled = false
    private var terminateObserver: NSObjectProtocol?

    public var activeDisplayID: CGDirectDisplayID? {
        lock.lock()
        defer { lock.unlock() }
        return _activeDisplayID
    }

    public var physicalDisplaysDisabled: Bool {
        lock.withLock { _physicalDisplaysDisabled }
    }

    public var disabledPhysicalDisplays: [SavedPhysicalDisplay] {
        lock.withLock { _physicalDisplaysDisabled ? savedPhysicalDisplays : [] }
    }

    public init() {
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.teardown()
        }
    }

    deinit {
        if let observer = terminateObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        teardown()
    }

    /// Creates a virtual display if none is active, or resizes the active virtual display in place
    /// so desktop windows and ScreenCaptureKit subscriptions remain stable.
    public func ensureDisplay(
        widthPoints: Int,
        heightPoints: Int,
        scaleFactor: Double
    ) throws -> VirtualDisplayGeometry {
        let clampedScale = scaleFactor >= 1.5 ? 2.0 : 1.0
        let logicalW = max(640, min(widthPoints & ~1, 3840))
        let logicalH = max(480, min(heightPoints & ~1, 2160))
        let pixelW = Int(Double(logicalW) * clampedScale)
        let pixelH = Int(Double(logicalH) * clampedScale)

        guard let descriptorClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let displayClass = NSClassFromString("CGVirtualDisplay") as? NSObject.Type,
              let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let modeClass = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type else {
            throw VirtualDisplayError.apiUnavailable
        }

        lock.lock()
        defer { lock.unlock() }

        let display: NSObject
        if let existing = activeDisplay {
            display = existing
        } else {
            let descriptor = descriptorClass.init()
            descriptor.setValue("ScreenSwoop Adaptive Display", forKey: "name")
            descriptor.setValue(NSNumber(value: 0x5344), forKey: "vendorID")
            descriptor.setValue(NSNumber(value: 0x0001), forKey: "productID")
            descriptor.setValue(NSNumber(value: 0x0001), forKey: "serialNum")
            descriptor.setValue(NSNumber(value: UInt32(5120)), forKey: "maxPixelsWide")
            descriptor.setValue(NSNumber(value: UInt32(2880)), forKey: "maxPixelsHigh")
            descriptor.setValue(NSValue(size: NSSize(width: 600, height: 340)), forKey: "sizeInMillimeters")
            descriptor.setValue(queue, forKey: "queue")

            let initSel = NSSelectorFromString("initWithDescriptor:")
            guard displayClass.instancesRespond(to: initSel) else {
                throw VirtualDisplayError.apiUnavailable
            }
            // Use ObjC perform on freshly allocated instance via runtime helper.
            guard let created = Self.allocateAndInit(displayClass, selector: initSel, arg: descriptor) else {
                throw VirtualDisplayError.creationFailed
            }
            activeDisplay = created
            display = created
        }

        // Build CGVirtualDisplayMode(width:height:refreshRate:)
        let modeSel = NSSelectorFromString("initWithWidth:height:refreshRate:")
        guard let mode = Self.createMode(modeClass, selector: modeSel, width: UInt32(logicalW), height: UInt32(logicalH), refreshRate: 60.0) else {
            throw VirtualDisplayError.settingsRejected
        }

        let settings = settingsClass.init()
        settings.setValue(NSNumber(value: clampedScale > 1.0 ? 1 : 0), forKey: "hiDPI")
        settings.setValue([mode], forKey: "modes")

        let applySel = NSSelectorFromString("applySettings:")
        guard display.responds(to: applySel),
              Self.applySettings(display, selector: applySel, settings: settings) else {
            throw VirtualDisplayError.settingsRejected
        }

        let idVal = (display.value(forKey: "displayID") as? NSNumber)?.uint32Value ?? 0
        guard idVal != 0 else {
            throw VirtualDisplayError.creationFailed
        }
        _activeDisplayID = idVal

        return VirtualDisplayGeometry(
            displayID: idVal,
            logicalWidth: logicalW,
            logicalHeight: logicalH,
            pixelWidth: pixelW,
            pixelHeight: pixelH,
            scaleFactor: clampedScale
        )
    }

    var physicalMainID: CGDirectDisplayID? {
        lock.withLock {
            savedPhysicalDisplays.first(where: { $0.isPrimary })?.displayID
                ?? savedPhysicalDisplays.first(where: { $0.origin == .zero })?.displayID
        }
    }

    public var hasPromotedPrimary: Bool {
        lock.withLock { !savedPhysicalDisplays.isEmpty }
    }

    /// Isolates the desktop to the active virtual display by promoting it to `(0, 0)` and
    /// disabling physical monitors for the duration of the session (`.forSession`, never
    /// `.permanently`). Falls back to shifting physical monitors to the right if macOS rejects
    /// disabling them. Returns `true` when either layout was applied.
    @discardableResult
    public func isolateToVirtualDisplay(
        virtualID: CGDirectDisplayID,
        logicalWidth: Int,
        disablePhysicalDisplays: Bool = true
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isolateToVirtualDisplayLocked(
            virtualID: virtualID,
            logicalWidth: logicalWidth,
            disablePhysicalDisplays: disablePhysicalDisplays
        )
    }

    /// Re-enables any disabled physical monitors (in a dedicated enable-only CoreGraphics
    /// transaction, polling until WindowServer brings them active) and then restores their saved
    /// primary/secondary origins in a second transaction before destroying the virtual display.
    public func restorePhysicalDisplayLayout() {
        lock.lock()
        let saved = savedPhysicalDisplays
        let wasDisabled = _physicalDisplaysDisabled
        let virtualID = _activeDisplayID
        savedPhysicalDisplays.removeAll()
        _physicalDisplaysDisabled = false
        lock.unlock()

        guard !saved.isEmpty else { return }

        // Phase 1: Re-enable disabled physical displays ONLY. Mixing CGSConfigureDisplayEnabled
        // and CGConfigureDisplayOrigin on still-disabled displays in one transaction causes
        // WindowServer to reject the entire configuration.
        if wasDisabled, let configureEnabled = Self.configureDisplayEnabledFn {
            var enableCfg: CGDisplayConfigRef?
            var batchSucceeded = false
            if CGBeginDisplayConfiguration(&enableCfg) == .success, let enableCfg {
                var allCallsOK = true
                for entry in saved {
                    if configureEnabled(enableCfg, entry.displayID, true) != .success {
                        allCallsOK = false
                    }
                }
                if allCallsOK {
                    batchSucceeded = CGCompleteDisplayConfiguration(enableCfg, .forSession) == .success
                } else {
                    CGCancelDisplayConfiguration(enableCfg)
                }
            }

            if !batchSucceeded {
                // Retry each physical monitor individually so an unplugged/sleeping display
                // cannot block the remaining displays from lighting back up.
                for entry in saved {
                    var singleCfg: CGDisplayConfigRef?
                    if CGBeginDisplayConfiguration(&singleCfg) == .success, let singleCfg {
                        if configureEnabled(singleCfg, entry.displayID, true) == .success {
                            _ = CGCompleteDisplayConfiguration(singleCfg, .forSession)
                        } else {
                            CGCancelDisplayConfiguration(singleCfg)
                        }
                    }
                }
            }

            // Wait for WindowServer to bring physical displays active before restoring origins
            // or tearing down the virtual display.
            let deadline = Date().addingTimeInterval(1.5)
            while Date() < deadline {
                if saved.allSatisfy({ CGDisplayIsActive($0.displayID) != 0 }) {
                    break
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
        }

        // Phase 2: Restore exact saved multi-monitor origins on now-active physical displays.
        var originCfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&originCfg) == .success, let originCfg else { return }
        for entry in saved {
            guard CGDisplayIsActive(entry.displayID) != 0 else { continue }
            CGConfigureDisplayOrigin(
                originCfg,
                entry.displayID,
                Int32(entry.origin.x.rounded()),
                Int32(entry.origin.y.rounded())
            )
        }
        if let virtualID, CGDisplayIsActive(virtualID) != 0 {
            let vBounds = CGDisplayBounds(virtualID)
            let offsetX = Int32(-max(1920.0, vBounds.width).rounded())
            CGConfigureDisplayOrigin(originCfg, virtualID, offsetX, 0)
        }
        _ = CGCompleteDisplayConfiguration(originCfg, .forSession)
    }

    public func teardown() {
        restorePhysicalDisplayLayout()
        lock.lock()
        activeDisplay = nil
        _activeDisplayID = nil
        lock.unlock()
    }

    private func isolateToVirtualDisplayLocked(
        virtualID: CGDirectDisplayID,
        logicalWidth: Int,
        disablePhysicalDisplays: Bool
    ) -> Bool {
        // Safety guard: never disable physical monitors unless the virtual display is confirmed online.
        guard CGDisplayIsOnline(virtualID) != 0, CGDisplayIsActive(virtualID) != 0 else {
            return false
        }

        if savedPhysicalDisplays.isEmpty {
            let mainID = CGMainDisplayID()
            var count: UInt32 = 0
            CGGetActiveDisplayList(0, nil, &count)
            if count > 0 {
                var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
                CGGetActiveDisplayList(count, &ids, &count)
                savedPhysicalDisplays = ids.prefix(Int(count))
                    .filter { $0 != virtualID }
                    .map { id in
                        let bounds = CGDisplayBounds(id)
                        let mode = CGDisplayCopyDisplayMode(id)
                        let pxW = mode?.pixelWidth ?? max(64, Int(bounds.width))
                        let pxH = mode?.pixelHeight ?? max(64, Int(bounds.height))
                        let scale = bounds.width > 0 ? max(1.0, Double(pxW) / Double(bounds.width)) : 2.0
                        return SavedPhysicalDisplay(
                            displayID: id,
                            origin: bounds.origin,
                            pixelWidth: pxW,
                            pixelHeight: pxH,
                            scaleFactor: scale,
                            isPrimary: id == mainID
                        )
                    }
            }
        }
        guard !savedPhysicalDisplays.isEmpty else { return false }

        if _physicalDisplaysDisabled {
            return true
        }

        if disablePhysicalDisplays, let configureEnabled = Self.configureDisplayEnabledFn {
            var config: CGDisplayConfigRef?
            if CGBeginDisplayConfiguration(&config) == .success, let config {
                var allSucceeded = CGConfigureDisplayOrigin(config, virtualID, 0, 0) == .success
                for entry in savedPhysicalDisplays {
                    if configureEnabled(config, entry.displayID, false) != .success {
                        allSucceeded = false
                        break
                    }
                }
                if allSucceeded {
                    if CGCompleteDisplayConfiguration(config, .forSession) == .success {
                        _physicalDisplaysDisabled = true
                        return true
                    }
                } else {
                    CGCancelDisplayConfiguration(config)
                }
            }
        }

        // Fallback: keep physical displays enabled but shift them right so virtual display owns (0, 0).
        let minPhysicalX = savedPhysicalDisplays.map { $0.origin.x }.min() ?? 0
        let shiftX = Double(logicalWidth) - minPhysicalX

        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        guard CGConfigureDisplayOrigin(config, virtualID, 0, 0) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        for entry in savedPhysicalDisplays {
            let newX = Int32((entry.origin.x + shiftX).rounded())
            let newY = Int32(entry.origin.y.rounded())
            guard CGConfigureDisplayOrigin(config, entry.displayID, newX, newY) == .success else {
                CGCancelDisplayConfiguration(config)
                return false
            }
        }
        return CGCompleteDisplayConfiguration(config, .forSession) == .success
    }

    // MARK: - Safe Typed ObjC Runtime Invokers

    private static func allocateAndInit(
        _ cls: AnyClass,
        selector: Selector,
        arg: NSObject
    ) -> NSObject? {
        typealias AllocFn = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
        typealias InitFn = @convention(c) (Unmanaged<AnyObject>, Selector, NSObject) -> Unmanaged<AnyObject>?

        let allocSel = NSSelectorFromString("alloc")
        guard let allocIMP = class_getMethodImplementation(object_getClass(cls), allocSel),
              let initIMP = class_getMethodImplementation(cls, selector) else {
            return nil
        }
        let allocFn = unsafeBitCast(allocIMP, to: AllocFn.self)
        let initFn = unsafeBitCast(initIMP, to: InitFn.self)
        guard let rawObj = allocFn(cls, allocSel) else { return nil }
        guard let initialized = initFn(rawObj, selector, arg) else { return nil }
        return initialized.takeRetainedValue() as? NSObject
    }

    private static func createMode(
        _ cls: AnyClass,
        selector: Selector,
        width: UInt32,
        height: UInt32,
        refreshRate: Double
    ) -> NSObject? {
        typealias AllocFn = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
        typealias InitModeFn = @convention(c) (Unmanaged<AnyObject>, Selector, UInt32, UInt32, Double) -> Unmanaged<AnyObject>?

        let allocSel = NSSelectorFromString("alloc")
        guard let allocIMP = class_getMethodImplementation(object_getClass(cls), allocSel),
              let initIMP = class_getMethodImplementation(cls, selector) else {
            return nil
        }
        let allocFn = unsafeBitCast(allocIMP, to: AllocFn.self)
        let initFn = unsafeBitCast(initIMP, to: InitModeFn.self)
        guard let rawObj = allocFn(cls, allocSel) else { return nil }
        guard let initialized = initFn(rawObj, selector, width, height, refreshRate) else { return nil }
        return initialized.takeRetainedValue() as? NSObject
    }

    private static func applySettings(
        _ target: NSObject,
        selector: Selector,
        settings: NSObject
    ) -> Bool {
        typealias ApplyFn = @convention(c) (AnyObject, Selector, NSObject) -> ObjCBool
        guard let imp = class_getMethodImplementation(type(of: target), selector) else {
            return false
        }
        let fn = unsafeBitCast(imp, to: ApplyFn.self)
        return fn(target, selector, settings).boolValue
    }
}
#endif
