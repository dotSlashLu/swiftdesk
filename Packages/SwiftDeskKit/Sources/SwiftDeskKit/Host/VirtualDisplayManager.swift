// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

#if os(macOS)
import CoreGraphics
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

/// Clean-room Swift/ObjC runtime wrapper around macOS `CGVirtualDisplay` to create and resize
/// a Retina virtual display in place so remote sessions match the viewer window's exact aspect ratio.
public final class VirtualDisplayManager: @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.swiftdesk.virtualdisplay")
    private var activeDisplay: NSObject?
    private var _activeDisplayID: CGDirectDisplayID?
    private var savedPhysicalOrigins: [(displayID: CGDirectDisplayID, origin: CGPoint)] = []

    public var activeDisplayID: CGDirectDisplayID? {
        lock.lock()
        defer { lock.unlock() }
        return _activeDisplayID
    }

    public init() {}

    deinit {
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
            descriptor.setValue("SwiftDesk Adaptive Display", forKey: "name")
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
        lock.withLock { savedPhysicalOrigins.first { $0.origin == .zero }?.displayID }
    }

    public var hasPromotedPrimary: Bool {
        lock.withLock { !savedPhysicalOrigins.isEmpty }
    }

    /// Promotes the active virtual display to Main Display at `(0, 0)` and shifts physical displays
    /// to its right without overlap so Menu Bar, Dock, Spotlight, and new windows land on it.
    public func promoteToPrimary(virtualID: CGDirectDisplayID, logicalWidth: Int) {
        lock.lock()
        defer { lock.unlock() }
        promoteVirtualDisplayToPrimaryLocked(virtualID: virtualID, logicalWidth: logicalWidth)
    }

    /// Restores the physical monitors' saved primary/secondary origins before restoring windows
    /// and destroying the virtual display.
    public func restorePhysicalDisplayLayout() {
        lock.lock()
        let saved = savedPhysicalOrigins
        let virtualID = _activeDisplayID
        savedPhysicalOrigins.removeAll()
        lock.unlock()

        guard !saved.isEmpty else { return }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return }
        for entry in saved {
            CGConfigureDisplayOrigin(config, entry.displayID, Int32(entry.origin.x.rounded()), Int32(entry.origin.y.rounded()))
        }
        if let virtualID {
            let vBounds = CGDisplayBounds(virtualID)
            let offsetX = Int32(-max(1920.0, vBounds.width).rounded())
            CGConfigureDisplayOrigin(config, virtualID, offsetX, 0)
        }
        CGCompleteDisplayConfiguration(config, .forSession)
    }

    public func teardown() {
        restorePhysicalDisplayLayout()
        lock.lock()
        activeDisplay = nil
        _activeDisplayID = nil
        lock.unlock()
    }

    private func promoteVirtualDisplayToPrimaryLocked(virtualID: CGDirectDisplayID, logicalWidth: Int) {
        if savedPhysicalOrigins.isEmpty {
            var count: UInt32 = 0
            CGGetActiveDisplayList(0, nil, &count)
            if count > 0 {
                var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
                CGGetActiveDisplayList(count, &ids, &count)
                savedPhysicalOrigins = ids.prefix(Int(count))
                    .filter { $0 != virtualID }
                    .map { ($0, CGDisplayBounds($0).origin) }
            }
        }
        guard !savedPhysicalOrigins.isEmpty else { return }

        let minPhysicalX = savedPhysicalOrigins.map { $0.origin.x }.min() ?? 0
        let shiftX = Double(logicalWidth) - minPhysicalX

        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return }
        CGConfigureDisplayOrigin(config, virtualID, 0, 0)
        for entry in savedPhysicalOrigins {
            let newX = Int32((entry.origin.x + shiftX).rounded())
            let newY = Int32(entry.origin.y.rounded())
            CGConfigureDisplayOrigin(config, entry.displayID, newX, newY)
        }
        CGCompleteDisplayConfiguration(config, .forSession)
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
