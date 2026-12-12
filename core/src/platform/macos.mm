#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/hidsystem/IOHIDLib.h>
#include <Security/Authorization.h>
#include <Security/AuthorizationTags.h>

#include <CoreGraphics/CoreGraphics.h>
#include <vector>
#include <map>
#include <set>
#include <mutex>
#include <string>
#include <fcntl.h>
#include <sys/file.h>
#include <unistd.h>

extern "C" bool CanUseNewApiForScreenCaptureCheck() {
    #ifdef NO_InputMonitoringAuthStatus
    return false;
    #else
    NSOperatingSystemVersion version = [[NSProcessInfo processInfo] operatingSystemVersion];
    return version.majorVersion >= 11;
    #endif
}

extern "C" uint32_t majorVersion() {
    NSOperatingSystemVersion version = [[NSProcessInfo processInfo] operatingSystemVersion];
    return version.majorVersion;
}

extern "C" bool IsCanScreenRecording(bool prompt) {
    #ifdef NO_InputMonitoringAuthStatus
    return false;
    #else
    bool res = CGPreflightScreenCaptureAccess();
    if (!res && prompt) {
        CGRequestScreenCaptureAccess();
    }
    return res;
    #endif
}


// https://github.com/codebytere/node-mac-permissions/blob/main/permissions.mm

extern "C" bool InputMonitoringAuthStatus(bool prompt) {
    #ifdef NO_InputMonitoringAuthStatus
    return true;
    #else
    if (floor(NSAppKitVersionNumber) >= NSAppKitVersionNumber10_15) {
        IOHIDAccessType theType = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent);
        NSLog(@"IOHIDCheckAccess = %d, kIOHIDAccessTypeGranted = %d", theType, kIOHIDAccessTypeGranted);
        switch (theType) {
            case kIOHIDAccessTypeGranted:
                return true;
                break;
            case kIOHIDAccessTypeDenied: {
                if (prompt) {
                    NSString *urlString = @"x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent";
                    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:urlString]];
                }
                break;
            }
            case kIOHIDAccessTypeUnknown: {
                if (prompt) {
                    bool result = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent);
                    NSLog(@"IOHIDRequestAccess result = %d", result);
                }
                break;
            }
            default:
                break;
        }
    } else {
        return true;
    }
    return false;
    #endif
}

extern "C" bool Elevate(char* process, char** args) {
    AuthorizationRef authRef;
    OSStatus status;

    status = AuthorizationCreate(NULL, kAuthorizationEmptyEnvironment,
                                kAuthorizationFlagDefaults, &authRef);
    if (status != errAuthorizationSuccess) {
        printf("Failed to create AuthorizationRef\n");
        return false;
    }

    AuthorizationItem authItem = {kAuthorizationRightExecute, 0, NULL, 0};
    AuthorizationRights authRights = {1, &authItem};
    AuthorizationFlags flags = kAuthorizationFlagDefaults |
                                kAuthorizationFlagInteractionAllowed |
                                kAuthorizationFlagPreAuthorize |
                                kAuthorizationFlagExtendRights;
    status = AuthorizationCopyRights(authRef, &authRights, kAuthorizationEmptyEnvironment, flags, NULL);
    if (status != errAuthorizationSuccess) {
        printf("Failed to authorize\n");
        return false;
    }

    if (process != NULL) {
        FILE *pipe = NULL;
        status = AuthorizationExecuteWithPrivileges(authRef, process, kAuthorizationFlagDefaults, args, &pipe);
        if (status != errAuthorizationSuccess) {
            printf("Failed to run as root\n");
            AuthorizationFree(authRef, kAuthorizationFlagDefaults);
            return false;
        }
    }

    AuthorizationFree(authRef, kAuthorizationFlagDefaults);
    return true;
}

extern "C" bool MacCheckAdminAuthorization() {
    return Elevate(NULL, NULL);
}

// https://gist.github.com/briankc/025415e25900750f402235dbf1b74e42
extern "C" float BackingScaleFactor(uint32_t display) {
    @autoreleasepool {
        NSArray<NSScreen *> *screens = [NSScreen screens];
        for (NSScreen *screen in screens) {
            NSDictionary *deviceDescription = [screen deviceDescription];
            NSNumber *screenNumber = [deviceDescription objectForKey:@"NSScreenNumber"];
            CGDirectDisplayID screenDisplayID = [screenNumber unsignedIntValue];
            if (screenDisplayID == display) {
                return [screen backingScaleFactor];
            }
        }
        return 1;
    }
}

// https://github.com/jhford/screenresolution/blob/master/cg_utils.c
// https://github.com/jdoupe/screenres/blob/master/setgetscreen.m

size_t bitDepth(CGDisplayModeRef mode) {
    size_t depth = 0;
    // Deprecated, same display same bpp? 
    // https://stackoverflow.com/questions/8210824/how-to-avoid-cgdisplaymodecopypixelencoding-to-get-bpp
    // https://github.com/libsdl-org/SDL/pull/6628
	CFStringRef pixelEncoding = CGDisplayModeCopyPixelEncoding(mode);	
    // my numerical representation for kIO16BitFloatPixels and kIO32bitFloatPixels	
    // are made up and possibly non-sensical	
    if (kCFCompareEqualTo == CFStringCompare(pixelEncoding, CFSTR(kIO32BitFloatPixels), kCFCompareCaseInsensitive)) {	
        depth = 96;	
    } else if (kCFCompareEqualTo == CFStringCompare(pixelEncoding, CFSTR(kIO64BitDirectPixels), kCFCompareCaseInsensitive)) {	
        depth = 64;	
    } else if (kCFCompareEqualTo == CFStringCompare(pixelEncoding, CFSTR(kIO16BitFloatPixels), kCFCompareCaseInsensitive)) {	
        depth = 48;	
    } else if (kCFCompareEqualTo == CFStringCompare(pixelEncoding, CFSTR(IO32BitDirectPixels), kCFCompareCaseInsensitive)) {	
        depth = 32;	
    } else if (kCFCompareEqualTo == CFStringCompare(pixelEncoding, CFSTR(kIO30BitDirectPixels), kCFCompareCaseInsensitive)) {	
        depth = 30;	
    } else if (kCFCompareEqualTo == CFStringCompare(pixelEncoding, CFSTR(IO16BitDirectPixels), kCFCompareCaseInsensitive)) {	
        depth = 16;	
    } else if (kCFCompareEqualTo == CFStringCompare(pixelEncoding, CFSTR(IO8BitIndexedPixels), kCFCompareCaseInsensitive)) {	
        depth = 8;	
    }	
    CFRelease(pixelEncoding);	
    return depth;	
}

static bool isHiDPIMode(CGDisplayModeRef mode) {
    // Check if the mode is HiDPI by comparing pixel width to width
    // If pixel width is greater than width, it's a HiDPI mode
    return CGDisplayModeGetPixelWidth(mode) > CGDisplayModeGetWidth(mode);
}

CFArrayRef getAllModes(CGDirectDisplayID display) {
    // Create options dictionary to include HiDPI modes
    CFMutableDictionaryRef options = CFDictionaryCreateMutable(
        kCFAllocatorDefault,
        0,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks);
    // Include HiDPI modes
    CFDictionarySetValue(options, kCGDisplayShowDuplicateLowResolutionModes, kCFBooleanTrue);
    CFArrayRef allModes = CGDisplayCopyAllDisplayModes(display, options);
    CFRelease(options);
    return allModes;
}

extern "C" bool MacGetModeNum(CGDirectDisplayID display, uint32_t *numModes) {
    CFArrayRef allModes = getAllModes(display);
    if (allModes == NULL) {
        return false;
    }
    *numModes = CFArrayGetCount(allModes);
    CFRelease(allModes);
    return true;
}

extern "C" bool MacGetModes(CGDirectDisplayID display, uint32_t *widths, uint32_t *heights, bool *hidpis, uint32_t max, uint32_t *numModes) {
    CGDisplayModeRef currentMode = CGDisplayCopyDisplayMode(display);
    if (currentMode == NULL) {
        return false;
    }
    CFArrayRef allModes = getAllModes(display);
    if (allModes == NULL) {
        CGDisplayModeRelease(currentMode);
        return false;
    }
    uint32_t allModeCount = CFArrayGetCount(allModes);
    uint32_t realNum = 0;
    for (uint32_t i = 0; i < allModeCount && realNum < max; i++) {
        CGDisplayModeRef mode = (CGDisplayModeRef)CFArrayGetValueAtIndex(allModes, i);
        if (CGDisplayModeGetRefreshRate(currentMode) == CGDisplayModeGetRefreshRate(mode) &&
            bitDepth(currentMode) == bitDepth(mode)) {
            widths[realNum] = (uint32_t)CGDisplayModeGetWidth(mode);
            heights[realNum] = (uint32_t)CGDisplayModeGetHeight(mode);
            hidpis[realNum] = isHiDPIMode(mode);
            realNum++;
        }
    }
    *numModes = realNum;
    CGDisplayModeRelease(currentMode);
    CFRelease(allModes);
    return true;
}

extern "C" bool MacGetMode(CGDirectDisplayID display, uint32_t *width, uint32_t *height) {
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display);
    if (mode == NULL) {
        return false;
    }
    *width = (uint32_t)CGDisplayModeGetWidth(mode);
    *height = (uint32_t)CGDisplayModeGetHeight(mode);
    CGDisplayModeRelease(mode);
    return true;
}

static bool setDisplayToMode(CGDirectDisplayID display, CGDisplayModeRef mode) {
    CGError rc;
    CGDisplayConfigRef config;
    rc = CGBeginDisplayConfiguration(&config);
    if (rc != kCGErrorSuccess) {
        return false;
    }
    rc = CGConfigureDisplayWithDisplayMode(config, display, mode, NULL);
    if (rc != kCGErrorSuccess) {
        return false;
    }
    rc = CGCompleteDisplayConfiguration(config, kCGConfigureForSession);
    if (rc != kCGErrorSuccess) {
        return false;
    }
    return true;
}

// Set the display to a specific mode based on width and height.
// Returns true if the display mode was successfully changed, false otherwise.
// If no such mode is available, it will not change the display mode.
//
// If `tryHiDPI` is true, it will try to set the display to a HiDPI mode if available.
// If no HiDPI mode is available, it will fall back to a non-HiDPI mode with the same resolution.
// If `tryHiDPI` is false, it sets the display to the first mode with the same resolution, no matter if it's HiDPI or not.
extern "C" bool MacSetMode(CGDirectDisplayID display, uint32_t width, uint32_t height, bool tryHiDPI)
{
    bool ret = false;
    CGDisplayModeRef currentMode = CGDisplayCopyDisplayMode(display);
    if (currentMode == NULL) {
        return ret;
    }
    CFArrayRef allModes = getAllModes(display);

    if (allModes == NULL) {
        CGDisplayModeRelease(currentMode);
        return ret;
    }
    int numModes = CFArrayGetCount(allModes);
    CGDisplayModeRef preferredHiDPIMode = NULL;
    CGDisplayModeRef fallbackMode = NULL;
    for (int i = 0; i < numModes; i++) {
        CGDisplayModeRef mode = (CGDisplayModeRef)CFArrayGetValueAtIndex(allModes, i);
        if (width == CGDisplayModeGetWidth(mode) &&
            height == CGDisplayModeGetHeight(mode) && 
            CGDisplayModeGetRefreshRate(currentMode) == CGDisplayModeGetRefreshRate(mode) &&
            bitDepth(currentMode) == bitDepth(mode)) {

            if (isHiDPIMode(mode)) {
                preferredHiDPIMode = mode;
                break;
            } else {
                fallbackMode = mode;
                if (!tryHiDPI) {
                    break;
                }
            }
        }
    }

    if (preferredHiDPIMode) {
        ret = setDisplayToMode(display, preferredHiDPIMode);
    } else if (fallbackMode) {
        ret = setDisplayToMode(display, fallbackMode);
    }

    CGDisplayModeRelease(currentMode);
    CFRelease(allModes);
    return ret;
}

static CFMachPortRef g_eventTap = NULL;
static CFRunLoopSourceRef g_runLoopSource = NULL;
static std::mutex g_privacyModeMutex;
static bool g_privacyModeActive = false;

// Flag to request asynchronous shutdown of privacy mode.
// This is set by DisplayReconfigurationCallback when an error occurs, instead of calling
// TurnOffPrivacyModeInternal() directly from within the callback. This avoids potential
// issues with unregistering a callback from within itself, which is not explicitly
// guaranteed to be safe by Apple documentation.
static bool g_privacyModeShutdownRequested = false;

// Timestamp of the last display reconfiguration event (in milliseconds).
// Used for debouncing rapid successive changes (e.g., multiple resolution changes).
static uint64_t g_lastReconfigTimestamp = 0;

// Flag indicating whether a delayed blackout reapplication is already scheduled.
// Prevents multiple concurrent delayed tasks from being created.
static bool g_blackoutReapplicationScheduled = false;

// Use CFStringRef (UUID) as key instead of CGDirectDisplayID for stability across reconnections
// CGDirectDisplayID can change when displays are reconnected, but UUID remains stable
static std::map<std::string, std::vector<CGGammaValue>> g_originalGammas;

// The event source user data value used by enigo library for injected events.
// This allows us to distinguish remote input (which should be allowed) from local physical input.
// See: libs/enigo/src/macos/macos_impl.rs - ENIGO_INPUT_EXTRA_VALUE
static const int64_t ENIGO_INPUT_EXTRA_VALUE = 100;

// Duration in milliseconds to monitor and enforce blackout after display reconfiguration.
// macOS may restore default gamma (via ColorSync) at unpredictable times after display changes,
// so we need to actively monitor and reapply blackout during this period.
static const int64_t DISPLAY_RECONFIG_MONITOR_DURATION_MS = 5000;

// Interval in milliseconds between gamma checks during the monitoring period.
static const int64_t GAMMA_CHECK_INTERVAL_MS = 200;

// Helper function to get UUID string from DisplayID
static std::string GetDisplayUUID(CGDirectDisplayID displayId) {
    CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(displayId);
    if (uuid == NULL) {
        return "";
    }
    CFStringRef uuidStr = CFUUIDCreateString(kCFAllocatorDefault, uuid);
    CFRelease(uuid);
    if (uuidStr == NULL) {
        return "";
    }
    char buffer[128];
    if (CFStringGetCString(uuidStr, buffer, sizeof(buffer), kCFStringEncodingUTF8)) {
        CFRelease(uuidStr);
        return std::string(buffer);
    }
    CFRelease(uuidStr);
    return "";
}

// Helper function to find DisplayID by UUID from current online displays
static CGDirectDisplayID FindDisplayIdByUUID(const std::string& targetUuid) {
    uint32_t count = 0;
    CGGetOnlineDisplayList(0, NULL, &count);
    if (count == 0) return kCGNullDirectDisplay;
    
    std::vector<CGDirectDisplayID> displays(count);
    CGGetOnlineDisplayList(count, displays.data(), &count);
    
    for (uint32_t i = 0; i < count; i++) {
        std::string uuid = GetDisplayUUID(displays[i]);
        if (uuid == targetUuid) {
            return displays[i];
        }
    }
    return kCGNullDirectDisplay;
}

// Helper function to restore gamma values for all displays in g_originalGammas.
// Returns true if all displays were restored successfully, false if any failed.
// Note: This function does NOT clear g_originalGammas - caller should do that if needed.
static bool RestoreAllGammas() {
    bool allSuccess = true;
    for (auto const& [uuid, gamma] : g_originalGammas) {
        CGDirectDisplayID d = FindDisplayIdByUUID(uuid);
        if (d == kCGNullDirectDisplay) {
            NSLog(@"Display with UUID %s no longer online, skipping gamma restore", uuid.c_str());
            continue;
        }
        
        uint32_t sampleCount = gamma.size() / 3;
        if (sampleCount > 0) {
            const CGGammaValue* red = gamma.data();
            const CGGammaValue* green = red + sampleCount;
            const CGGammaValue* blue = green + sampleCount;
            CGError error = CGSetDisplayTransferByTable(d, sampleCount, red, green, blue);
            if (error != kCGErrorSuccess) {
                NSLog(@"Failed to restore gamma for display (ID: %u, UUID: %s, error: %d)", (unsigned)d, uuid.c_str(), error);
                allSuccess = false;
            }
        }
    }
    return allSuccess;
}

// Helper function to apply blackout to a single display
static bool ApplyBlackoutToDisplay(CGDirectDisplayID display) {
    uint32_t capacity = CGDisplayGammaTableCapacity(display);
    if (capacity > 0) {
        std::vector<CGGammaValue> zeros(capacity, 0.0f);
        CGError error = CGSetDisplayTransferByTable(display, capacity, zeros.data(), zeros.data(), zeros.data());
        if (error != kCGErrorSuccess) {
            NSLog(@"ApplyBlackoutToDisplay: Failed to set gamma for display %u (error %d)", (unsigned)display, error);
            return false;
        }
        return true;
    }
    NSLog(@"ApplyBlackoutToDisplay: Display %u has zero gamma table capacity, blackout not supported", (unsigned)display);
    return false;
}

// Forward declaration - defined later in the file
// Must be called while holding g_privacyModeMutex
static bool TurnOffPrivacyModeInternal();

// Helper function to schedule asynchronous shutdown of privacy mode.
// This is called from DisplayReconfigurationCallback when an error occurs,
// instead of calling TurnOffPrivacyModeInternal() directly. This avoids
// potential issues with unregistering a callback from within itself.
// Note: This function should be called while holding g_privacyModeMutex.
static void ScheduleAsyncPrivacyModeShutdown(const char* reason) {
    if (g_privacyModeShutdownRequested) {
        // Already requested, no need to schedule again
        return;
    }
    g_privacyModeShutdownRequested = true;
    NSLog(@"Privacy mode shutdown requested: %s", reason);
    
    // Schedule the actual shutdown on the main queue asynchronously
    // This ensures we're outside the callback when we unregister it
    dispatch_async(dispatch_get_main_queue(), ^{
        std::lock_guard<std::mutex> lock(g_privacyModeMutex);
        if (g_privacyModeShutdownRequested && g_privacyModeActive) {
            NSLog(@"Executing deferred privacy mode shutdown");
            TurnOffPrivacyModeInternal();
        }
        g_privacyModeShutdownRequested = false;
    });
}

// Helper function to apply blackout to all online displays.
// Must be called while holding g_privacyModeMutex.
static void ApplyBlackoutToAllDisplays() {
    uint32_t onlineCount = 0;
    CGGetOnlineDisplayList(0, NULL, &onlineCount);
    std::vector<CGDirectDisplayID> onlineDisplays(onlineCount);
    CGGetOnlineDisplayList(onlineCount, onlineDisplays.data(), &onlineCount);
    
    for (uint32_t i = 0; i < onlineCount; i++) {
        ApplyBlackoutToDisplay(onlineDisplays[i]);
    }
}

// Helper function to get current timestamp in milliseconds
static uint64_t GetCurrentTimestampMs() {
    return (uint64_t)(CFAbsoluteTimeGetCurrent() * 1000.0);
}

// Helper function to check if a display's gamma is currently blacked out (all zeros).
// Returns true if gamma appears to be blacked out, false otherwise.
static bool IsDisplayBlackedOut(CGDirectDisplayID display) {
    uint32_t capacity = CGDisplayGammaTableCapacity(display);
    if (capacity == 0) {
        return true; // Can't check, assume it's fine
    }
    
    std::vector<CGGammaValue> red(capacity), green(capacity), blue(capacity);
    uint32_t sampleCount = 0;
    if (CGGetDisplayTransferByTable(display, capacity, red.data(), green.data(), blue.data(), &sampleCount) != kCGErrorSuccess) {
        return true; // Can't read, assume it's fine
    }
    
    // Check if all values are zero (or very close to zero)
    for (uint32_t i = 0; i < sampleCount; i++) {
        if (red[i] > 0.01f || green[i] > 0.01f || blue[i] > 0.01f) {
            return false; // Not blacked out
        }
    }
    return true;
}

// Internal function that monitors and enforces blackout for a period after display reconfiguration.
// This function checks gamma values periodically and reapplies blackout if needed.
// Must NOT be called while holding g_privacyModeMutex (it acquires the lock internally).
static void RunBlackoutMonitor() {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(GAMMA_CHECK_INTERVAL_MS * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        std::lock_guard<std::mutex> lock(g_privacyModeMutex);
        
        if (!g_privacyModeActive) {
            g_blackoutReapplicationScheduled = false;
            return;
        }
        
        uint64_t now = GetCurrentTimestampMs();
        
        // Calculate effective end time based on the last reconfig event
        uint64_t effectiveEndTime = g_lastReconfigTimestamp + DISPLAY_RECONFIG_MONITOR_DURATION_MS;
        
        // Check all displays and reapply blackout if any has been restored
        uint32_t onlineCount = 0;
        CGGetOnlineDisplayList(0, NULL, &onlineCount);
        std::vector<CGDirectDisplayID> onlineDisplays(onlineCount);
        CGGetOnlineDisplayList(onlineCount, onlineDisplays.data(), &onlineCount);
        
        bool needsReapply = false;
        for (uint32_t i = 0; i < onlineCount; i++) {
            if (!IsDisplayBlackedOut(onlineDisplays[i])) {
                needsReapply = true;
                break;
            }
        }
        
        if (needsReapply) {
            NSLog(@"Gamma was restored by system, reapplying blackout");
            ApplyBlackoutToAllDisplays();
        }
        
        // Continue monitoring if we haven't reached the end time
        if (now < effectiveEndTime) {
            RunBlackoutMonitor();
        } else {
            NSLog(@"Blackout monitoring period ended");
            g_blackoutReapplicationScheduled = false;
        }
    });
}

// Helper function to start monitoring and enforcing blackout after display reconfiguration.
// This is used after display reconfiguration events because macOS may restore
// default gamma (via ColorSync) at unpredictable times after display changes.
// Note: This function should be called while holding g_privacyModeMutex.
static void ScheduleDelayedBlackoutReapplication(const char* reason) {
    // Update timestamp to current time
    g_lastReconfigTimestamp = GetCurrentTimestampMs();
    
    NSLog(@"Starting blackout monitor: %s", reason);
    
    // Only schedule if not already scheduled
    if (!g_blackoutReapplicationScheduled) {
        g_blackoutReapplicationScheduled = true;
        RunBlackoutMonitor();
    }
    // If already scheduled, the running monitor will see the updated timestamp
    // and extend its monitoring period
}

// Display reconfiguration callback to handle display connect/disconnect events
//
// IMPORTANT: When errors occur in this callback, we use ScheduleAsyncPrivacyModeShutdown()
// instead of calling TurnOffPrivacyModeInternal() directly. This is because:
// 1. TurnOffPrivacyModeInternal() calls CGDisplayRemoveReconfigurationCallback to unregister
//    this callback, and unregistering a callback from within itself is not explicitly
//    guaranteed to be safe by Apple documentation.
// 2. Using async dispatch ensures we're completely outside the callback context when
//    performing the cleanup, avoiding any potential undefined behavior.
static void DisplayReconfigurationCallback(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void *userInfo) {
    (void)userInfo;
    
    // Note: We need to handle the callback carefully because:
    // 1. macOS may call this callback multiple times during display reconfiguration
    // 2. The system may restore ColorSync settings after our gamma change
    // 3. We should not hold the lock for too long in the callback
    
    // Skip begin configuration flag - wait for the actual change
    if (flags & kCGDisplayBeginConfigurationFlag) {
        return;
    }
    
    std::lock_guard<std::mutex> lock(g_privacyModeMutex);
    
    if (!g_privacyModeActive) {
        return;
    }
    
    if (flags & kCGDisplayAddFlag) {
        // A display was added - apply blackout to it
        NSLog(@"Display %u added during privacy mode, applying blackout", (unsigned)display);
        std::string uuid = GetDisplayUUID(display);
        if (uuid.empty()) {
            NSLog(@"Failed to get UUID for newly added display %u, exiting privacy mode", (unsigned)display);
            ScheduleAsyncPrivacyModeShutdown("Failed to get UUID for newly added display");
            return;
        }
        
        // Save original gamma if not already saved for this UUID
        if (g_originalGammas.find(uuid) == g_originalGammas.end()) {
            uint32_t capacity = CGDisplayGammaTableCapacity(display);
            if (capacity > 0) {
                std::vector<CGGammaValue> red(capacity), green(capacity), blue(capacity);
                uint32_t sampleCount = 0;
                if (CGGetDisplayTransferByTable(display, capacity, red.data(), green.data(), blue.data(), &sampleCount) == kCGErrorSuccess) {
                    std::vector<CGGammaValue> all;
                    all.insert(all.end(), red.begin(), red.begin() + sampleCount);
                    all.insert(all.end(), green.begin(), green.begin() + sampleCount);
                    all.insert(all.end(), blue.begin(), blue.begin() + sampleCount);
                    g_originalGammas[uuid] = all;
                } else {
                    NSLog(@"DisplayReconfigurationCallback: Failed to get gamma table for display %u (UUID: %s), exiting privacy mode", (unsigned)display, uuid.c_str());
                    ScheduleAsyncPrivacyModeShutdown("Failed to get gamma table for newly added display");
                    return;
                }
            } else {
                NSLog(@"DisplayReconfigurationCallback: Display %u (UUID: %s) has zero gamma table capacity, exiting privacy mode", (unsigned)display, uuid.c_str());
                ScheduleAsyncPrivacyModeShutdown("Newly added display has zero gamma table capacity");
                return;
            }
        }
        
        // Apply blackout to the new display immediately
        if (!ApplyBlackoutToDisplay(display)) {
            NSLog(@"DisplayReconfigurationCallback: Failed to blackout display %u (UUID: %s), exiting privacy mode", (unsigned)display, uuid.c_str());
            ScheduleAsyncPrivacyModeShutdown("Failed to blackout newly added display");
            return;
        }
        
        // Schedule a delayed re-application to handle ColorSync restoration
        // macOS may restore default gamma for ALL displays after a new display is added,
        // so we need to reapply blackout to all online displays, not just the new one
        ScheduleDelayedBlackoutReapplication("after new display added");
    } else if (flags & kCGDisplayRemoveFlag) {
        // A display was removed - update our mapping and reapply blackout to remaining displays
        NSLog(@"Display %u removed during privacy mode", (unsigned)display);
        std::string uuid = GetDisplayUUID(display);
        (void)uuid; // UUID retrieved for potential future use or logging
        
        // When a display is removed, macOS may reconfigure other displays and restore their gamma.
        // Schedule a delayed re-application of blackout to all remaining online displays.
        ScheduleDelayedBlackoutReapplication("after display removal");
    } else if (flags & kCGDisplaySetModeFlag) {
        // Display mode changed (resolution change, ColorSync/Night Shift interference, etc.)
        // macOS resets gamma to default when display mode changes, so we need to reapply blackout.
        // Schedule a delayed re-application because ColorSync restoration happens asynchronously.
        NSLog(@"Display %u mode changed during privacy mode, reapplying blackout", (unsigned)display);
        ScheduleDelayedBlackoutReapplication("after display mode change");
    }
}

CGEventRef MyEventTapCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon) {
    (void)proxy;
    (void)refcon;
    
    // Handle EventTap being disabled by system timeout
    if (type == kCGEventTapDisabledByTimeout) {
        NSLog(@"EventTap was disabled by timeout, re-enabling");
        if (g_eventTap) {
            CGEventTapEnable(g_eventTap, true);
        }
        return event;
    }
    
    // Handle EventTap being disabled by user input
    if (type == kCGEventTapDisabledByUserInput) {
        NSLog(@"EventTap was disabled by user input, re-enabling");
        if (g_eventTap) {
            CGEventTapEnable(g_eventTap, true);
        }
        return event;
    }
    
    // Allow events explicitly injected by enigo (remote input), identified via custom user data.
    int64_t userData = CGEventGetIntegerValueField(event, kCGEventSourceUserData);
    if (userData == ENIGO_INPUT_EXTRA_VALUE) {
        return event;
    }
    // Block local physical HID input.
    if (CGEventGetIntegerValueField(event, kCGEventSourceStateID) == kCGEventSourceStateHIDSystemState) {
        return NULL;
    }
    return event;
}

// Helper function to set up EventTap on the main thread
// Returns true if EventTap was successfully created and enabled
static bool SetupEventTapOnMainThread() {
    __block bool success = false;
    
    void (^setupBlock)(void) = ^{
        if (g_eventTap) {
            // Already set up
            success = true;
            return;
        }
        
        // Note: kCGEventTapDisabledByTimeout and kCGEventTapDisabledByUserInput are special
        // notification types (0xFFFFFFFE and 0xFFFFFFFF) that are delivered via the callback's
        // type parameter, not through the event mask. They should NOT be included in eventMask
        // as bit-shifting by these values causes undefined behavior.
        CGEventMask eventMask = (1 << kCGEventKeyDown) | (1 << kCGEventKeyUp) |
                                (1 << kCGEventLeftMouseDown) | (1 << kCGEventLeftMouseUp) |
                                (1 << kCGEventRightMouseDown) | (1 << kCGEventRightMouseUp) |
                                (1 << kCGEventOtherMouseDown) | (1 << kCGEventOtherMouseUp) |
                                (1 << kCGEventLeftMouseDragged) | (1 << kCGEventRightMouseDragged) |
                                (1 << kCGEventOtherMouseDragged) |
                                (1 << kCGEventMouseMoved) | (1 << kCGEventScrollWheel);
        
        g_eventTap = CGEventTapCreate(kCGHIDEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault,
                                      eventMask, MyEventTapCallback, NULL);
        if (g_eventTap) {
            g_runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, g_eventTap, 0);
            CFRunLoopAddSource(CFRunLoopGetMain(), g_runLoopSource, kCFRunLoopCommonModes);
            CGEventTapEnable(g_eventTap, true);
            success = true;
        } else {
            NSLog(@"MacSetPrivacyMode: Failed to create CGEventTap; input blocking not enabled.");
            success = false;
        }
    };
    
    // Execute on main thread to ensure CFRunLoop operations are safe.
    // Use dispatch_sync if not on main thread, otherwise execute directly to avoid deadlock.
    //
    // IMPORTANT: Potential deadlock consideration:
    // Using dispatch_sync while holding g_privacyModeMutex could deadlock if the main thread
    // tries to acquire g_privacyModeMutex. Currently this is safe because:
    // 1. MacSetPrivacyMode (which holds the mutex) is only called from background threads
    // 2. The main thread never directly calls MacSetPrivacyMode
    // If this assumption changes in the future, consider releasing the mutex before dispatch_sync
    // or restructuring the locking strategy.
    if ([NSThread isMainThread]) {
        setupBlock();
    } else {
        dispatch_sync(dispatch_get_main_queue(), setupBlock);
    }
    
    return success;
}

// Helper function to tear down EventTap on the main thread
static void TeardownEventTapOnMainThread() {
    void (^teardownBlock)(void) = ^{
        if (g_eventTap) {
            CGEventTapEnable(g_eventTap, false);
            CFRunLoopRemoveSource(CFRunLoopGetMain(), g_runLoopSource, kCFRunLoopCommonModes);
            CFRelease(g_runLoopSource);
            CFRelease(g_eventTap);
            g_eventTap = NULL;
            g_runLoopSource = NULL;
        }
    };
    
    // Execute on main thread to ensure CFRunLoop operations are safe.
    //
    // NOTE: We use dispatch_sync here instead of dispatch_async because:
    // 1. TurnOffPrivacyModeInternal() expects EventTap to be fully torn down before
    //    proceeding with gamma restoration - using async would cause race conditions.
    // 2. The caller (MacSetPrivacyMode) needs deterministic cleanup order.
    //
    // IMPORTANT: Potential deadlock consideration (same as SetupEventTapOnMainThread):
    // Using dispatch_sync while holding g_privacyModeMutex could deadlock if the main thread
    // tries to acquire g_privacyModeMutex. Currently this is safe because:
    // 1. MacSetPrivacyMode (which holds the mutex) is only called from background threads
    // 2. The main thread never directly calls MacSetPrivacyMode
    // If this assumption changes in the future, consider releasing the mutex before dispatch_sync
    // or restructuring the locking strategy.
    if ([NSThread isMainThread]) {
        teardownBlock();
    } else {
        dispatch_sync(dispatch_get_main_queue(), teardownBlock);
    }
}

// Internal function to turn off privacy mode without acquiring the mutex
// Must be called while holding g_privacyModeMutex
static bool TurnOffPrivacyModeInternal() {
    if (!g_privacyModeActive) {
        return true;
    }
    
    // 1. Unregister display reconfiguration callback
    CGDisplayRemoveReconfigurationCallback(DisplayReconfigurationCallback, NULL);
    
    // 2. Input - restore (tear down EventTap on main thread)
    TeardownEventTapOnMainThread();

    // 3. Gamma - restore using UUID to find current DisplayID
    bool restoreSuccess = RestoreAllGammas();
    
    // 4. Fallback: Always call CGDisplayRestoreColorSyncSettings as a safety net
    // This ensures displays return to normal even if our restoration failed or
    // if the system (ColorSync/Night Shift) modified gamma during privacy mode
    CGDisplayRestoreColorSyncSettings();
    
    // Clean up
    g_originalGammas.clear();
    g_privacyModeActive = false;
    g_privacyModeShutdownRequested = false;
    g_lastReconfigTimestamp = 0;
    g_blackoutReapplicationScheduled = false;
    
    return restoreSuccess;
}

extern "C" bool MacSetPrivacyMode(bool on) {
    if (!on && ![NSThread isMainThread]) {
        {
            std::lock_guard<std::mutex> lock(g_privacyModeMutex);
            if (!g_privacyModeActive) {
                return true;
            }
        }
        // The blackout monitor, the reconfiguration callback and the deferred shutdown lock
        // g_privacyModeMutex on the main thread, so the teardown must not wait for the main
        // queue while holding the mutex. Turn privacy mode off on the main queue instead.
        __block bool result = true;
        dispatch_sync(dispatch_get_main_queue(), ^{
            result = MacSetPrivacyMode(false);
        });
        return result;
    }
    std::lock_guard<std::mutex> lock(g_privacyModeMutex);
    if (on) {
        // Already in privacy mode
        if (g_privacyModeActive) {
            return true;
        }
        
        // 1. Input Blocking - set up EventTap on main thread
        if (!SetupEventTapOnMainThread()) {
            return false;
        }

        // 2. Register display reconfiguration callback to handle hot-plug events
        CGDisplayRegisterReconfigurationCallback(DisplayReconfigurationCallback, NULL);

        // 3. Gamma Blackout
        uint32_t count = 0;
        CGGetOnlineDisplayList(0, NULL, &count);
        std::vector<CGDirectDisplayID> displays(count);
        CGGetOnlineDisplayList(count, displays.data(), &count);

        uint32_t blackoutSuccessCount = 0;
        uint32_t blackoutAttemptCount = 0;

        for (uint32_t i = 0; i < count; i++) {
            CGDirectDisplayID d = displays[i];
            std::string uuid = GetDisplayUUID(d);
            
            if (uuid.empty()) {
                NSLog(@"MacSetPrivacyMode: Failed to get UUID for display %u, privacy mode requires all displays", (unsigned)d);
                // Privacy mode requires ALL connected displays to be successfully blacked out 
                // to ensure user privacy. If we can't identify a display (no UUID), 
                // we can't safely manage its state or restore it later.
                // Therefore, we must abort the entire operation and clean up any resources
                // already allocated (like event taps and reconfiguration callbacks).
                CGDisplayRemoveReconfigurationCallback(DisplayReconfigurationCallback, NULL);
                TeardownEventTapOnMainThread();
                // Restore gamma for displays that were already blacked out before this failure
                if (!RestoreAllGammas()) {
                    // If any display failed to restore, use system reset as fallback
                    CGDisplayRestoreColorSyncSettings();
                }
                g_originalGammas.clear();
                return false;
            }
            
            // Save original gamma using UUID as key (stable across reconnections)
            if (g_originalGammas.find(uuid) == g_originalGammas.end()) {
                uint32_t capacity = CGDisplayGammaTableCapacity(d);
                if (capacity > 0) {
                    std::vector<CGGammaValue> red(capacity), green(capacity), blue(capacity);
                    uint32_t sampleCount = 0;
                    if (CGGetDisplayTransferByTable(d, capacity, red.data(), green.data(), blue.data(), &sampleCount) == kCGErrorSuccess) {
                        std::vector<CGGammaValue> all;
                        all.insert(all.end(), red.begin(), red.begin() + sampleCount);
                        all.insert(all.end(), green.begin(), green.begin() + sampleCount);
                        all.insert(all.end(), blue.begin(), blue.begin() + sampleCount);
                        g_originalGammas[uuid] = all;
                    } else {
                        NSLog(@"MacSetPrivacyMode: Failed to get gamma table for display %u (UUID: %s)", (unsigned)d, uuid.c_str());
                    }
                } else {
                    NSLog(@"MacSetPrivacyMode: Display %u (UUID: %s) has zero gamma table capacity, not supported", (unsigned)d, uuid.c_str());
                }
            }

            // Set to black only if we have saved original gamma for this display
            if (g_originalGammas.find(uuid) != g_originalGammas.end()) {
                uint32_t capacity = CGDisplayGammaTableCapacity(d);
                if (capacity > 0) {
                    std::vector<CGGammaValue> zeros(capacity, 0.0f);
                    blackoutAttemptCount++;
                    CGError error = CGSetDisplayTransferByTable(d, capacity, zeros.data(), zeros.data(), zeros.data());
                    if (error != kCGErrorSuccess) {
                        NSLog(@"MacSetPrivacyMode: Failed to blackout display (ID: %u, UUID: %s, error: %d)", (unsigned)d, uuid.c_str(), error);
                    } else {
                        blackoutSuccessCount++;
                    }
                } else {
                    NSLog(@"MacSetPrivacyMode: Display %u (UUID: %s) has zero gamma table capacity for blackout", (unsigned)d, uuid.c_str());
                }
            }
        }
        
        // Return false if any display failed to blackout - privacy mode requires ALL displays to be blacked out
        if (blackoutAttemptCount > 0 && blackoutSuccessCount < blackoutAttemptCount) {
            NSLog(@"MacSetPrivacyMode: Failed to blackout all displays (%u/%u succeeded)", blackoutSuccessCount, blackoutAttemptCount);
            // Clean up: unregister callback and disable event tap since we're failing
            CGDisplayRemoveReconfigurationCallback(DisplayReconfigurationCallback, NULL);
            TeardownEventTapOnMainThread();
            // Restore gamma for displays that were successfully blacked out
            if (!RestoreAllGammas()) {
                // If any display failed to restore, use system reset as fallback
                NSLog(@"Some displays failed to restore gamma during cleanup, using CGDisplayRestoreColorSyncSettings as fallback");
                CGDisplayRestoreColorSyncSettings();
            }
            g_originalGammas.clear();
            return false;
        }
        
        g_privacyModeActive = true;
        return true;

    } else {
        return TurnOffPrivacyModeInternal();
    }
}



// ---------------------------------------------------------------------------
// Single-display mode for remote sessions.
//
// A CGVirtualDisplay is a desktop of its own. Existing app windows and the
// login window stay on the physical display. For remote access we make the
// virtual display the only active display: save the physical layout, disable
// the physical displays, and restore them when the session ends.
// ---------------------------------------------------------------------------

extern "C" CGError CGSConfigureDisplayEnabled(CGDisplayConfigRef config,
                                              CGDirectDisplayID display,
                                              bool enabled);

static NSString *SwiftDeskDisplayStatePath(void) {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(
        NSApplicationSupportDirectory, NSUserDomainMask, YES);
    NSString *base = paths.count > 0 ? paths[0] : @"/tmp";
    NSString *dir = [base stringByAppendingPathComponent:@"SwiftDesk"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    return [dir stringByAppendingPathComponent:@"disabled-displays.plist"];
}

// The crash guard and a newly launched core may both be restoring this layout.
class DisplayStateLock {
    int fd = -1;
public:
    explicit DisplayStateLock(NSString *statePath) {
        NSString *path = [statePath stringByAppendingPathExtension:@"lock"];
        fd = open(path.fileSystemRepresentation, O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_RDWR, 0600);
        if (fd >= 0 && flock(fd, LOCK_EX) != 0) {
            close(fd);
            fd = -1;
        }
    }
    ~DisplayStateLock() {
        if (fd >= 0) close(fd);
    }
    explicit operator bool() const { return fd >= 0; }
};

static bool ListDisplays(bool active, std::vector<CGDirectDisplayID> &ids) {
    auto list = active ? CGGetActiveDisplayList : CGGetOnlineDisplayList;
    uint32_t count = 0;
    if (list(0, NULL, &count) != kCGErrorSuccess) return false;
    ids.resize(count);
    if (count > 0 && list(count, ids.data(), &count) != kCGErrorSuccess) return false;
    ids.resize(count);
    return true;
}

static bool IsSwiftDeskDisplay(CGDirectDisplayID id) {
    return CGDisplayVendorNumber(id) == 0x5244 && CGDisplayModelNumber(id) == 0x5644;
}

extern "C" bool MacIsAdaptiveVirtualDisplay(CGDirectDisplayID id) {
    return IsSwiftDeskDisplay(id);
}

extern "C" bool MacHasActivePhysicalDisplay(void) {
    std::vector<CGDirectDisplayID> ids;
    if (!ListDisplays(true, ids)) return false;
    for (CGDirectDisplayID id : ids) {
        if (!IsSwiftDeskDisplay(id)) return true;
    }
    return false;
}

extern "C" double MacSecondsSinceLastUserInput(void) {
    return CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateHIDSystemState, kCGAnyInputEventType);
}

typedef struct {
    uint64_t total_ms;
    uint64_t lock_ms;
    uint64_t wake_ms;
    uint64_t enumerate_ms;
    uint64_t write_ms;
    uint64_t config_complete_ms;
    uint32_t display_count;
    uint32_t asleep_before;
    uint32_t asleep_after;
    int32_t cg_error;
    int32_t fail_stage;
} MacDisplayOpTimings;

static uint64_t ElapsedMs(CFAbsoluteTime since) {
    double delta = (CFAbsoluteTimeGetCurrent() - since) * 1000.0;
    return delta > 0.0 ? (uint64_t)delta : 0;
}

static uint32_t CountAsleepDisplays(void) {
    uint32_t asleep = 0;
    std::vector<CGDirectDisplayID> ids;
    if (ListDisplays(false, ids)) {
        for (CGDirectDisplayID id : ids) {
            if (CGDisplayIsAsleep(id)) {
                asleep++;
            }
        }
    }
    return asleep;
}

static void WakeDisplays(MacDisplayOpTimings *timings) {
    CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    bool startedTask = false;
    uint32_t initialAsleep = CountAsleepDisplays();
    if (timings) timings->asleep_before = initialAsleep;
    if (initialAsleep == 0) {
        if (timings) {
            timings->asleep_after = 0;
            timings->wake_ms = 0;
        }
        return;
    }
    for (int i = 0; i < 30; i++) {
        uint32_t asleep = CountAsleepDisplays();
        if (asleep == 0) {
            if (timings) {
                timings->asleep_after = 0;
                timings->wake_ms = ElapsedMs(started);
            }
            return;
        }
        if (!startedTask) {
            startedTask = true;
            NSTask *task = [[NSTask alloc] init];
            task.launchPath = @"/usr/bin/caffeinate";
            task.arguments = @[@"-u", @"-t", @"8"];
            @try {
                [task launch];
            } @catch (NSException *exception) {
                NSLog(@"SwiftDesk: failed to wake displays: %@", exception);
            }
            [task release];
        }
        usleep(100 * 1000);
    }
    if (timings) {
        timings->asleep_after = CountAsleepDisplays();
        timings->wake_ms = ElapsedMs(started);
    }
}

extern "C" bool MacDisablePhysicalDisplaysWithTimings(CGDirectDisplayID keepDisplay,
                                                      MacDisplayOpTimings *timings) {
    if (timings) memset(timings, 0, sizeof(*timings));
    CFAbsoluteTime totalStart = CFAbsoluteTimeGetCurrent();
    auto finish = [&](bool ok, int32_t stage, CGError err) {
        if (timings) {
            timings->total_ms = ElapsedMs(totalStart);
            timings->fail_stage = ok ? 0 : stage;
            timings->cg_error = (int32_t)err;
        }
        return ok;
    };
    @autoreleasepool {
        NSString *path = SwiftDeskDisplayStatePath();
        CFAbsoluteTime lockStart = CFAbsoluteTimeGetCurrent();
        DisplayStateLock lock(path);
        if (timings) timings->lock_ms = ElapsedMs(lockStart);
        if (!lock) return finish(false, 1, kCGErrorFailure);
        if ([[NSFileManager defaultManager] fileExistsAtPath:path]) return finish(false, 2, kCGErrorFailure);
        if (!CGDisplayIsActive(keepDisplay)) return finish(false, 3, kCGErrorFailure);

        WakeDisplays(timings);
        CFAbsoluteTime enumStart = CFAbsoluteTimeGetCurrent();
        std::vector<CGDirectDisplayID> ids;
        if (!ListDisplays(true, ids)) return finish(false, 4, kCGErrorFailure);
        NSMutableArray *items = [NSMutableArray array];
        for (CGDirectDisplayID id : ids) {
            if (id == keepDisplay || IsSwiftDeskDisplay(id)) continue;
            CGDisplayModeRef mode = CGDisplayCopyDisplayMode(id);
            if (!mode) return finish(false, 5, kCGErrorFailure);
            CGRect bounds = CGDisplayBounds(id);
            [items addObject:@{
                @"owner": @(getpid()),
                @"id": @(id),
                @"uuid": @(GetDisplayUUID(id).c_str()),
                @"width": @(CGDisplayModeGetWidth(mode)),
                @"height": @(CGDisplayModeGetHeight(mode)),
                @"pixelWidth": @(CGDisplayModeGetPixelWidth(mode)),
                @"pixelHeight": @(CGDisplayModeGetPixelHeight(mode)),
                @"refreshRate": @(CGDisplayModeGetRefreshRate(mode)),
                @"x": @(bounds.origin.x),
                @"y": @(bounds.origin.y),
            }];
            CGDisplayModeRelease(mode);
        }
        if (timings) {
            timings->enumerate_ms = ElapsedMs(enumStart);
            timings->display_count = (uint32_t)items.count;
        }
        if (items.count == 0) return finish(true, 0, kCGErrorSuccess);

        CFAbsoluteTime writeStart = CFAbsoluteTimeGetCurrent();
        if (![items writeToFile:path atomically:YES]) return finish(false, 6, kCGErrorFailure);
        if (timings) timings->write_ms = ElapsedMs(writeStart);

        auto removeStaleRecord = [&]() {
            bool allStillActive = true;
            for (NSDictionary *item in items) {
                CGDirectDisplayID id = [item[@"id"] unsignedIntValue];
                if (!CGDisplayIsActive(id)) {
                    allStillActive = false;
                    break;
                }
            }
            if (allStillActive) {
                [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
            }
        };

        CFAbsoluteTime configStart = CFAbsoluteTimeGetCurrent();
        CGDisplayConfigRef config = NULL;
        CGError cgErr = CGBeginDisplayConfiguration(&config);
        if (cgErr != kCGErrorSuccess) {
            removeStaleRecord();
            return finish(false, 7, cgErr);
        }
        for (NSDictionary *item in items) {
            CGDirectDisplayID id = [item[@"id"] unsignedIntValue];
            cgErr = CGSConfigureDisplayEnabled(config, id, false);
            if (cgErr != kCGErrorSuccess) {
                CGCancelDisplayConfiguration(config);
                if (timings) timings->config_complete_ms = ElapsedMs(configStart);
                removeStaleRecord();
                return finish(false, 8, cgErr);
            }
        }
        cgErr = CGCompleteDisplayConfiguration(config, kCGConfigureForSession);
        if (timings) timings->config_complete_ms = ElapsedMs(configStart);
        if (cgErr != kCGErrorSuccess) {
            removeStaleRecord();
            return finish(false, 9, cgErr);
        }
        return finish(true, 0, kCGErrorSuccess);
    }
}

extern "C" bool MacDisablePhysicalDisplays(CGDirectDisplayID keepDisplay) {
    return MacDisablePhysicalDisplaysWithTimings(keepDisplay, NULL);
}

static CGDirectDisplayID SavedDisplayID(NSDictionary *item, bool forEnable = false) {
    CGDirectDisplayID saved = [item[@"id"] unsignedIntValue];
    NSString *uuid = item[@"uuid"];
    std::string currentUuid = GetDisplayUUID(saved);
    if (uuid.length == 0 || currentUuid == uuid.UTF8String) return saved;
    std::vector<CGDirectDisplayID> ids;
    if (ListDisplays(false, ids)) {
        for (CGDirectDisplayID id : ids) {
            if (GetDisplayUUID(id) == uuid.UTF8String) return id;
        }
    }
    // A disabled display may not expose its identity until it is enabled.
    return forEnable && currentUuid.empty() ? saved : kCGNullDirectDisplay;
}

static void EnableDisplay(CGDirectDisplayID id) {
    for (int attempt = 0; attempt < 3 && !CGDisplayIsActive(id); attempt++) {
        CGDisplayConfigRef config = NULL;
        if (CGBeginDisplayConfiguration(&config) == kCGErrorSuccess) {
            if (CGSConfigureDisplayEnabled(config, id, true) != kCGErrorSuccess) {
                CGCancelDisplayConfiguration(config);
            } else if (CGCompleteDisplayConfiguration(config, kCGConfigureForSession) == kCGErrorSuccess) {
                for (int i = 0; i < 10 && !CGDisplayIsActive(id); ++i) usleep(30 * 1000);
            }
        }
        if (!CGDisplayIsActive(id)) usleep(150 * 1000);
    }
}

static bool ModeMatches(CGDisplayModeRef mode, NSDictionary *item) {
    return mode && CGDisplayModeGetWidth(mode) == [item[@"width"] unsignedIntValue]
        && CGDisplayModeGetHeight(mode) == [item[@"height"] unsignedIntValue]
        && (!item[@"pixelWidth"] || CGDisplayModeGetPixelWidth(mode) == [item[@"pixelWidth"] unsignedIntValue])
        && (!item[@"pixelHeight"] || CGDisplayModeGetPixelHeight(mode) == [item[@"pixelHeight"] unsignedIntValue])
        && (!item[@"refreshRate"] || CGDisplayModeGetRefreshRate(mode) == [item[@"refreshRate"] doubleValue]);
}

static bool RestoreDisplayLayout(CGDirectDisplayID id, NSDictionary *item) {
    CFArrayRef modes = NULL;
    CGDisplayModeRef preferred = NULL;
    if ([item[@"width"] unsignedIntValue] != 0) {
        CGDisplayModeRef current = CGDisplayCopyDisplayMode(id);
        bool matches = ModeMatches(current, item);
        if (current) CGDisplayModeRelease(current);
        if (!matches) {
            modes = getAllModes(id);
            if (!modes) return false;
            for (CFIndex i = 0; i < CFArrayGetCount(modes); ++i) {
                CGDisplayModeRef candidate = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
                if (ModeMatches(candidate, item)) {
                    preferred = candidate;
                    break;
                }
            }
        }
    }
    int32_t targetX = [item[@"x"] intValue];
    int32_t targetY = [item[@"y"] intValue];
    CGRect bounds = CGDisplayBounds(id);
    bool originMatches = (int32_t)llround(bounds.origin.x) == targetX
        && (int32_t)llround(bounds.origin.y) == targetY;
    if (!modes && originMatches) {
        return true;
    }
    CGDisplayConfigRef config = NULL;
    bool restored = false;
    if ((!modes || preferred) && CGBeginDisplayConfiguration(&config) == kCGErrorSuccess) {
        if ((!preferred || CGConfigureDisplayWithDisplayMode(config, id, preferred, NULL) == kCGErrorSuccess)
            && (originMatches || CGConfigureDisplayOrigin(config, id, targetX, targetY) == kCGErrorSuccess)) {
            restored = CGCompleteDisplayConfiguration(config, kCGConfigureForSession) == kCGErrorSuccess;
        } else {
            CGCancelDisplayConfiguration(config);
        }
    }
    if (modes) CFRelease(modes);
    return restored;
}

// 0: recovery pending, no physical display confirmed. 1: a physical display
// is active, but the layout is still pending. 2: no recovery record remains.
extern "C" int MacRestorePhysicalDisplaysWithTimings(uint32_t owner,
                                                     bool restoreLayout,
                                                     MacDisplayOpTimings *timings) {
    if (timings) memset(timings, 0, sizeof(*timings));
    CFAbsoluteTime totalStart = CFAbsoluteTimeGetCurrent();
    auto finish = [&](int result, int32_t stage) {
        if (timings) {
            timings->total_ms = ElapsedMs(totalStart);
            timings->fail_stage = stage;
        }
        return result;
    };
    @autoreleasepool {
        NSString *path = SwiftDeskDisplayStatePath();
        CFAbsoluteTime lockStart = CFAbsoluteTimeGetCurrent();
        DisplayStateLock lock(path);
        if (timings) timings->lock_ms = ElapsedMs(lockStart);
        if (!lock) return finish(0, 1);
        if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return finish(2, 0);
        NSArray *items = [NSArray arrayWithContentsOfFile:path];
        if (!items) return finish(0, 2);
        if (timings) timings->display_count = (uint32_t)items.count;
        if (owner != 0 && items.count > 0 && [items[0][@"owner"] unsignedIntValue] != owner) return finish(2, 0);

        WakeDisplays(timings);
        CFAbsoluteTime configStart = CFAbsoluteTimeGetCurrent();
        for (NSDictionary *item in items) {
            CGDirectDisplayID id = SavedDisplayID(item, true);
            if (id != kCGNullDirectDisplay) EnableDisplay(id);
        }
        if (restoreLayout) {
            NSMutableArray *pending = [NSMutableArray array];
            for (NSDictionary *item in items) {
                CGDirectDisplayID id = SavedDisplayID(item);
                if (id == kCGNullDirectDisplay || !CGDisplayIsActive(id) || !RestoreDisplayLayout(id, item)) {
                    [pending addObject:item];
                }
            }
            if (timings) timings->config_complete_ms = ElapsedMs(configStart);
            if (pending.count == 0 && [[NSFileManager defaultManager] removeItemAtPath:path error:nil]) {
                return finish(2, 0);
            }
            if (pending.count > 0 && pending.count < items.count) {
                [pending writeToFile:path atomically:YES];
            }
            return finish(MacHasActivePhysicalDisplay() ? 1 : 0, 3);
        }
        if (timings) timings->config_complete_ms = ElapsedMs(configStart);
        return finish(MacHasActivePhysicalDisplay() ? 1 : 0, 0);
    }
}

extern "C" int MacRestorePhysicalDisplays(uint32_t owner, bool restoreLayout) {
    return MacRestorePhysicalDisplaysWithTimings(owner, restoreLayout, NULL);
}

extern "C" void MacInjectMouse(int32_t mask, int32_t x, int32_t y) {
    int32_t event_type = mask & 0x7;
    int32_t buttons = mask >> 3;
    CGPoint point = CGPointMake(x, y);
    CGMouseButton button = kCGMouseButtonLeft;
    CGEventType type = kCGEventMouseMoved;
    if (event_type == 1 || event_type == 2) {
        bool down = event_type == 1;
        if (buttons & 2) {
            button = kCGMouseButtonRight;
            type = down ? kCGEventRightMouseDown : kCGEventRightMouseUp;
        } else if (buttons & 4) {
            button = kCGMouseButtonCenter;
            type = down ? kCGEventOtherMouseDown : kCGEventOtherMouseUp;
        } else {
            type = down ? kCGEventLeftMouseDown : kCGEventLeftMouseUp;
        }
    } else if (event_type == 0) {
        if (buttons & 2) {
            type = kCGEventRightMouseDragged;
            button = kCGMouseButtonRight;
        } else if (buttons & 4) {
            type = kCGEventOtherMouseDragged;
            button = kCGMouseButtonCenter;
        } else if (buttons & 1) {
            type = kCGEventLeftMouseDragged;
        } else {
            type = kCGEventMouseMoved;
        }
    } else if (event_type == 3 || event_type == 4) {
        CGScrollEventUnit unit = event_type == 4 ? kCGScrollEventUnitPixel : kCGScrollEventUnitLine;
        CGEventRef event = CGEventCreateScrollWheelEvent(
            NULL, unit, 2, y, x);
        if (event != NULL) {
            CGEventPost(kCGHIDEventTap, event);
            CFRelease(event);
        }
        return;
    } else {
        return;
    }
    CGEventRef event = CGEventCreateMouseEvent(NULL, type, point, button);
    if (event != NULL) {
        CGEventPost(kCGHIDEventTap, event);
        CFRelease(event);
    }
}

extern "C" void MacDebugClick(double x, double y) {
    CGEventRef move = CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, CGPointMake(x, y), kCGMouseButtonLeft);
    CGEventPost(kCGHIDEventTap, move);
    CFRelease(move);
    usleep(100 * 1000);
    CGEventRef down = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseDown, CGPointMake(x, y), kCGMouseButtonLeft);
    CGEventPost(kCGHIDEventTap, down);
    CFRelease(down);
    usleep(100 * 1000);
    CGEventRef up = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseUp, CGPointMake(x, y), kCGMouseButtonLeft);
    CGEventPost(kCGHIDEventTap, up);
    CFRelease(up);
}

extern "C" void MacDebugKey(uint16_t code) {
    CGEventRef down = CGEventCreateKeyboardEvent(NULL, code, true);
    CGEventPost(kCGHIDEventTap, down);
    CFRelease(down);
    usleep(50 * 1000);
    CGEventRef up = CGEventCreateKeyboardEvent(NULL, code, false);
    CGEventPost(kCGHIDEventTap, up);
    CFRelease(up);
}

// ---------------------------------------------------------------------------
// Window relocation for the adaptive virtual display.
//
// A CGVirtualDisplay adds an empty desktop. Existing app windows stay on the
// physical display, so the remote viewer would only see wallpaper. Move regular
// app windows onto the virtual display while it is in use, and put them back
// when it goes away.
// ---------------------------------------------------------------------------

static NSMutableArray *gSavedWindows = nil;

static void RestoreSavedWindows(void) {
    if (gSavedWindows == nil) {
        return;
    }
    for (NSDictionary *entry in gSavedWindows) {
        AXUIElementRef window = (AXUIElementRef)[[entry objectForKey:@"window"] pointerValue];
        NSPoint position = [[entry objectForKey:@"position"] pointValue];
        NSSize size = [[entry objectForKey:@"size"] sizeValue];
        if (window != NULL) {
            CGPoint p = CGPointMake(position.x, position.y);
            CGSize s = CGSizeMake(size.width, size.height);
            AXValueRef pv = AXValueCreate((AXValueType)kAXValueCGPointType, &p);
            AXValueRef sv = AXValueCreate((AXValueType)kAXValueCGSizeType, &s);
            if (pv != NULL) {
                AXUIElementSetAttributeValue(window, kAXPositionAttribute, pv);
                CFRelease(pv);
            }
            if (sv != NULL) {
                AXUIElementSetAttributeValue(window, kAXSizeAttribute, sv);
                CFRelease(sv);
            }
            CFRelease(window);
        }
    }
    [gSavedWindows removeAllObjects];
    [gSavedWindows release];
    gSavedWindows = nil;
}

extern "C" void MacRestoreWindowsFromDisplay(void) {
    RestoreSavedWindows();
}

extern "C" void MacMoveWindowsToDisplay(uint32_t displayID) {
    if (!AXIsProcessTrusted()) {
        NSLog(@"SwiftDesk: accessibility permission missing; not moving windows");
        return;
    }
    RestoreSavedWindows();
    CGRect bounds = CGDisplayBounds(displayID);
    if (bounds.size.width < 2 || bounds.size.height < 2) {
        return;
    }
    gSavedWindows = [[NSMutableArray alloc] init];
    NSArray<NSRunningApplication *> *apps =
        [[NSWorkspace sharedWorkspace] runningApplications];
    NSUInteger placed = 0;
        for (NSRunningApplication *app in apps) {
            if (app.activationPolicy != NSApplicationActivationPolicyRegular) {
                continue;
            }
            if (app.processIdentifier == getpid()) {
                continue;
            }
            if ([app.bundleIdentifier isEqualToString:@"com.apple.finder"]) {
                continue;
            }
            if ([app.bundleURL.path containsString:@"SwiftDesk.app"]) {
                continue;
            }
            AXUIElementRef appElement = AXUIElementCreateApplication(app.processIdentifier);
            if (appElement == NULL) {
                continue;
            }
            CFTypeRef windowsValue = NULL;
            AXError windowsError =
                AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute, &windowsValue);
            if (windowsError != kAXErrorSuccess) {
                NSLog(@"SwiftDesk: AX windows error %d for %@", (int)windowsError, app.localizedName);
            }
            if (windowsError == kAXErrorSuccess && windowsValue != NULL) {
                NSArray *windows = (NSArray *)windowsValue;
                NSLog(@"SwiftDesk: %@ pid %d windows %lu",
                      app.localizedName,
                      app.processIdentifier,
                      (unsigned long)windows.count);
                for (id item in windows) {
                    if (placed >= 24) {
                        break;
                    }
                    AXUIElementRef window = (AXUIElementRef)item;
                    if (placed == 0) {
                        CFTypeRef roleValue = NULL;
                        AXError roleError =
                            AXUIElementCopyAttributeValue(window, kAXRoleAttribute, &roleValue);
                        NSLog(@"SwiftDesk: item type %lu AX type %lu role error %d role %@",
                              (unsigned long)CFGetTypeID((CFTypeRef)item),
                              (unsigned long)AXUIElementGetTypeID(),
                              (int)roleError,
                              roleValue);
                        if (roleValue != NULL) CFRelease(roleValue);
                    }
                    CFTypeRef minimizedValue = NULL;
                    if (AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute, &minimizedValue) == kAXErrorSuccess
                        && minimizedValue != NULL) {
                        bool minimized = CFBooleanGetValue((CFBooleanRef)minimizedValue);
                        CFRelease(minimizedValue);
                        if (minimized) {
                            continue;
                        }
                    }
                    CGPoint position = CGPointZero;
                    CGSize size = CGSizeZero;
                    AXValueRef pv = NULL;
                    AXValueRef sv = NULL;
                    AXError positionError =
                        AXUIElementCopyAttributeValue(window, kAXPositionAttribute, (CFTypeRef *)&pv);
                    AXError sizeError =
                        AXUIElementCopyAttributeValue(window, kAXSizeAttribute, (CFTypeRef *)&sv);
                    if (positionError != kAXErrorSuccess || sizeError != kAXErrorSuccess) {
                        NSLog(@"SwiftDesk: AX pos/size error %d/%d for %@",
                              (int)positionError, (int)sizeError, app.localizedName);
                        if (pv != NULL) CFRelease(pv);
                        if (sv != NULL) CFRelease(sv);
                        continue;
                    }
                    bool hasPosition = AXValueGetValue(pv, (AXValueType)kAXValueCGPointType, &position);
                    bool hasSize = AXValueGetValue(sv, (AXValueType)kAXValueCGSizeType, &size);
                    CFRelease(pv);
                    CFRelease(sv);
                    if (placed < 4) {
                        NSLog(@"SwiftDesk: window %@ pos %.0f,%.0f size %.0fx%.0f virtual %.0f,%.0f %.0fx%.0f",
                              app.localizedName,
                              position.x, position.y, size.width, size.height,
                              bounds.origin.x, bounds.origin.y, bounds.size.width, bounds.size.height);
                    }
                    if (!hasPosition || !hasSize || size.width < 80 || size.height < 60) {
                        continue;
                    }
                    // Skip windows already on the virtual display.
                    if (position.x >= bounds.origin.x && position.y >= bounds.origin.y
                        && position.x < bounds.origin.x + bounds.size.width
                        && position.y < bounds.origin.y + bounds.size.height) {
                        continue;
                    }
                    NSDictionary *saved = @{
                        @"window": [NSValue valueWithPointer:window],
                        @"position": [NSValue valueWithPoint:NSMakePoint(position.x, position.y)],
                        @"size": [NSValue valueWithSize:NSMakeSize(size.width, size.height)],
                    };
                    CFRetain(window);
                    [gSavedWindows addObject:saved];

                    CGFloat margin = 24.0;
                    CGFloat cascade = (CGFloat)(placed % 8) * 28.0;
                    CGFloat maxWidth = MAX(200.0, bounds.size.width - margin * 2 - cascade);
                    CGFloat maxHeight = MAX(150.0, bounds.size.height - margin * 2 - cascade);
                    CGFloat scale = MIN(1.0, MIN(maxWidth / size.width, maxHeight / size.height));
                    CGSize newSize = CGSizeMake(floor(size.width * scale), floor(size.height * scale));
                    CGPoint newPosition = CGPointMake(
                        bounds.origin.x + margin + cascade,
                        bounds.origin.y + margin + cascade
                    );
                    AXValueRef newPositionValue = AXValueCreate((AXValueType)kAXValueCGPointType, &newPosition);
                    AXValueRef newSizeValue = AXValueCreate((AXValueType)kAXValueCGSizeType, &newSize);
                    if (newSizeValue != NULL) {
                        AXUIElementSetAttributeValue(window, kAXSizeAttribute, newSizeValue);
                        CFRelease(newSizeValue);
                    }
                    if (newPositionValue != NULL) {
                        AXUIElementSetAttributeValue(window, kAXPositionAttribute, newPositionValue);
                        CFRelease(newPositionValue);
                    }
                    placed++;
                }
                CFRelease(windowsValue);
            }
            CFRelease(appElement);
        }
        NSLog(@"SwiftDesk: moved %lu window(s) to adaptive display %u", (unsigned long)placed, displayID);
}

// ---------------------------------------------------------------------------
// Client-sized virtual display (adaptive display).
//
// CGVirtualDisplay* are private CoreGraphics classes: they are absent from the
// public SDK headers, so the interfaces are declared here. Creation can fail on
// any OS build that renames or drops one of them, which is why every entry
// point reports failure instead of raising and the caller falls back to the
// physical display.
// ---------------------------------------------------------------------------

@interface CGVirtualDisplayDescriptor : NSObject
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, copy) NSString *name;
@property(nonatomic) uint32_t maxPixelsWide;
@property(nonatomic) uint32_t maxPixelsHigh;
@property(nonatomic) CGSize sizeInMillimeters;
@property(nonatomic) uint32_t serialNum;
@property(nonatomic) uint32_t vendorID;
@property(nonatomic) uint32_t productID;
@property(nonatomic) CGPoint redPrimary;
@property(nonatomic) CGPoint greenPrimary;
@property(nonatomic) CGPoint bluePrimary;
@property(nonatomic) CGPoint whitePoint;
@property(nonatomic, copy) void (^terminationHandler)(id);
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(uint32_t)width
                       height:(uint32_t)height
                  refreshRate:(double)refreshRate;
@property(nonatomic, readonly) uint32_t width;
@property(nonatomic, readonly) uint32_t height;
@end

@interface CGVirtualDisplaySettings : NSObject
@property(nonatomic) BOOL hiDPI;
@property(nonatomic, copy) NSArray *modes;
@end

@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property(nonatomic, readonly) CGDirectDisplayID displayID;
@end

// Fixed 2-slot serial ring for adaptive virtual displays.
// macOS persists a ColorSync ICC profile and WindowServer display entry per
// unique (vendorID, productID, serialNum) tuple; random/monotonic serials leak
// profiles indefinitely and can drive colorsyncd / colorsync.useragent into a
// high-CPU loop. Using two fixed slots caps persisted system entries at 2 while
// still avoiding collisions if a previous virtual display is retiring
// asynchronously when a new one is created.
static constexpr uint32_t kAdaptiveDisplaySerials[2] = {0x53440001u, 0x53440002u};
static std::mutex gAdaptiveSerialMutex;
static uint32_t gNextAdaptiveSerialSlot = 0;

static uint32_t PickAdaptiveDisplaySerial(void) {
    std::lock_guard<std::mutex> lock(gAdaptiveSerialMutex);
    bool inUse[2] = {false, false};
    std::vector<CGDirectDisplayID> ids;
    if (ListDisplays(false, ids)) {
        for (CGDirectDisplayID id : ids) {
            if (!IsSwiftDeskDisplay(id)) {
                continue;
            }
            uint32_t serial = CGDisplaySerialNumber(id);
            if (serial == kAdaptiveDisplaySerials[0]) {
                inUse[0] = true;
            } else if (serial == kAdaptiveDisplaySerials[1]) {
                inUse[1] = true;
            }
        }
    }
    uint32_t preferred = gNextAdaptiveSerialSlot & 1u;
    uint32_t chosen = preferred;
    if (inUse[preferred] && !inUse[preferred ^ 1u]) {
        chosen = preferred ^ 1u;
    }
    gNextAdaptiveSerialSlot = chosen ^ 1u;
    return kAdaptiveDisplaySerials[chosen];
}

// Returns a retained handle, or NULL when the private API is unavailable or the
// display could not be brought online. The display is created with the given
// mode list; callers pass a single mode so it comes up at exactly that size.
extern "C" void *MacCreateAdaptiveVirtualDisplay(uint32_t width,
                                                 uint32_t height,
                                                 const uint32_t *widths,
                                                 const uint32_t *heights,
                                                 uint32_t count) {
    @autoreleasepool {
        CGVirtualDisplayDescriptor *descriptor = [CGVirtualDisplayDescriptor new];
        if (descriptor == nil) {
            return NULL;
        }
        descriptor.name = @"SwiftDesk Virtual Display";
        descriptor.queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
        // The same display is resized in place, including portrait viewports.
        descriptor.maxPixelsWide = MAX(8192u, width);
        descriptor.maxPixelsHigh = MAX(8192u, height);
        descriptor.sizeInMillimeters =
            CGSizeMake(width * 25.4 / 110.0, height * 25.4 / 110.0);
        descriptor.serialNum = PickAdaptiveDisplaySerial();
        descriptor.vendorID = 0x5244;
        descriptor.productID = 0x5644;
        descriptor.redPrimary = CGPointMake(0.64, 0.33);
        descriptor.greenPrimary = CGPointMake(0.30, 0.60);
        descriptor.bluePrimary = CGPointMake(0.15, 0.06);
        descriptor.whitePoint = CGPointMake(0.3127, 0.3290);
        uint32_t createdSerial = descriptor.serialNum;
        descriptor.terminationHandler = ^(id terminatedDisplay) {
            CGDirectDisplayID tid =
                terminatedDisplay ? [(CGVirtualDisplay *)terminatedDisplay displayID] : 0;
            NSLog(@"SwiftDesk: CGVirtualDisplay terminated id=%u serial=%u",
                  (unsigned)tid, (unsigned)createdSerial);
        };

        CGVirtualDisplay *display =
            [[CGVirtualDisplay alloc] initWithDescriptor:descriptor];
        [descriptor release];
        if (display == nil) {
            return NULL;
        }

        NSMutableArray *modes = [NSMutableArray arrayWithCapacity:count];
        for (uint32_t i = 0; i < count; i++) {
            if (widths[i] == 0 || heights[i] == 0) {
                continue;
            }
            CGVirtualDisplayMode *mode =
                [[CGVirtualDisplayMode alloc] initWithWidth:widths[i]
                                                    height:heights[i]
                                               refreshRate:60.0];
            if (mode != nil) {
                [modes addObject:mode];
                [mode release];
            }
        }
        CGVirtualDisplaySettings *settings = [CGVirtualDisplaySettings new];
        settings.hiDPI = NO;
        settings.modes = modes;
        BOOL applied = [settings.modes count] > 0 && [display applySettings:settings];
        [settings release];
        if (!applied) {
            [display release];
            return NULL;
        }
        // Retained on purpose: the handle keeps the display registered.
        return (void *)display;
    }
}

extern "C" uint32_t MacAdaptiveVirtualDisplayID(void *handle) {
    CGVirtualDisplay *display = (CGVirtualDisplay *)handle;
    return display == nil ? 0 : (uint32_t)display.displayID;
}

extern "C" bool MacResizeAdaptiveVirtualDisplay(void *handle, uint32_t width, uint32_t height) {
    if (handle == NULL || width == 0 || height == 0) return false;
    @autoreleasepool {
        CGVirtualDisplayMode *mode = [[CGVirtualDisplayMode alloc] initWithWidth:width
                                                                       height:height
                                                                  refreshRate:60.0];
        if (mode == nil) return false;
        CGVirtualDisplaySettings *settings = [CGVirtualDisplaySettings new];
        settings.hiDPI = NO;
        settings.modes = @[mode];
        BOOL applied = [(CGVirtualDisplay *)handle applySettings:settings];
        [settings release];
        [mode release];
        return applied;
    }
}

// Keep the bundled core binary inside SwiftDesk.app/Contents/MacOS out of the
// Dock and App Switcher when host services first touch AppKit (NSScreen,
// NSCursor, NSWorkspace, NSPasteboard).
extern "C" bool MacConfigureBackgroundProcess(void) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        if ([app setActivationPolicy:NSApplicationActivationPolicyProhibited]) {
            return true;
        }
        return [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
    }
}

// A CLI host still has a WindowServer connection. Service its main run loop so
// display reconfiguration and login/unlock notifications can refresh that connection.
extern "C" void MacPumpMainRunLoop(void) {
    @autoreleasepool {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
    }
}

// Detaches the display. The window server removes it asynchronously, and may
// defer the removal until the display subsystem is awake again.
extern "C" void MacReleaseAdaptiveVirtualDisplay(void *handle) {
    if (handle == NULL) {
        return;
    }
    [(id)handle release];
}
