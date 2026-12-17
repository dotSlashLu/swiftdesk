// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

#if os(macOS)
import CoreGraphics
import Darwin
import Foundation

/// Full-Host-only lock screen detection and optional disconnect lock controller.
/// Isolated inside `SwiftDeskHostFull` and never compiled into App Store or Mobile targets.
public enum LockScreenController {
    private typealias SACLockScreenImmediateFn = @convention(c) () -> Void

    private static let lockScreenFn: SACLockScreenImmediateFn? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
              let sym = dlsym(handle, "SACLockScreenImmediate") else {
            return nil
        }
        return unsafeBitCast(sym, to: SACLockScreenImmediateFn.self)
    }()

    /// True if the private immediate-lock symbol is present on this macOS version.
    public static var isLockScreenAvailable: Bool {
        lockScreenFn != nil
    }

    public static func isScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return isScreenLocked(in: dict)
    }

    public static func isScreenLocked(in session: [String: Any]) -> Bool {
        session["CGSSessionScreenIsLocked"] as? Bool == true
    }

    /// Immediately locks the macOS desktop session when supported.
    /// No-op if the screen is already locked or if the OS symbol is unavailable.
    public static func lockScreen() {
        guard !isScreenLocked() else { return }
        lockScreenFn?()
    }
}
#endif
