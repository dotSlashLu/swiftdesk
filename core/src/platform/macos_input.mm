#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/IOKitLib.h>
#import <Security/AuthSession.h>
#import <Security/SecCode.h>
#include <bsm/libbsm.h>
#include <dispatch/dispatch.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>
#include <atomic>
#include <initializer_list>
#include <cstdio>
#include <os/log.h>

extern "C" void MacInputLog(const char *message) {
    static os_log_t log = os_log_create("com.swiftdesk.input", "helper");
    os_log_with_type(log, OS_LOG_TYPE_DEFAULT, "%{public}s", message);
}

// Kept in sync with login_helper.rs. No password or character data is logged.
struct SwiftDeskInputStatus {
    uint32_t pid;
    uint32_t uid;
    uint32_t session;
    bool graphical;
    bool on_console;
    bool locked;
    bool accessibility;
    bool post_event_access;
};

struct SwiftDeskInputPeer {
    uint32_t pid;
    uint32_t uid;
    uint32_t session;
};

static bool DictionaryBool(CFDictionaryRef dictionary, CFStringRef key) {
    return dictionary && CFEqual(CFDictionaryGetValue(dictionary, key) ?: kCFBooleanFalse,
                                  kCFBooleanTrue);
}

extern "C" void MacInputGetStatus(SwiftDeskInputStatus *status) {
    *status = {};
    status->pid = getpid();
    status->uid = geteuid();
    SessionAttributeBits attributes = 0;
    if (SessionGetInfo(callerSecuritySession, &status->session, &attributes) == errSecSuccess) {
        status->graphical = (attributes & sessionHasGraphicAccess) != 0;
    }
    CFDictionaryRef session = CGSessionCopyCurrentDictionary();
    status->on_console = DictionaryBool(session, kCGSessionOnConsoleKey);
    status->locked = DictionaryBool(session, CFSTR("CGSSessionScreenIsLocked"));
    // Before login CGSessionCopyCurrentDictionary can be unavailable. A root
    // security session with graphical access is different from a LaunchDaemon.
    struct stat console = {};
    if (!session && status->graphical && status->uid == 0 &&
        stat("/dev/console", &console) == 0 && console.st_uid == 0) {
        status->on_console = true;
    }
    if (session) CFRelease(session);

    // Read the same IOConsoleUsers data as `ioreg -n Root -d1`, without
    // spawning ioreg for every keystroke. Consider only the foreground seat.
    io_registry_entry_t root = IORegistryGetRootEntry(kIOMainPortDefault);
    if (root) {
        CFTypeRef users = IORegistryEntryCreateCFProperty(root, CFSTR("IOConsoleUsers"),
                                                        kCFAllocatorDefault, 0);
        if (users && CFGetTypeID(users) == CFArrayGetTypeID()) {
            for (CFIndex i = 0; i < CFArrayGetCount((CFArrayRef)users); ++i) {
                CFTypeRef user = CFArrayGetValueAtIndex((CFArrayRef)users, i);
                if (CFGetTypeID(user) == CFDictionaryGetTypeID() &&
                    DictionaryBool((CFDictionaryRef)user, kCGSessionOnConsoleKey)) {
                    status->locked |= DictionaryBool((CFDictionaryRef)user,
                                                     CFSTR("CGSSessionScreenIsLocked"));
                }
            }
        }
        if (users) CFRelease(users);
        IOObjectRelease(root);
    }
    status->accessibility = AXIsProcessTrusted();
    status->post_event_access = CGPreflightPostEventAccess();
}

extern "C" void MacInputRequestPostEventAccess() {
    static std::atomic<bool> requesting{false};
    if (requesting.exchange(true)) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        SwiftDeskInputStatus status;
        // The console can change after the authenticated request is queued.
        MacInputGetStatus(&status);
        if (status.uid != 0 && status.session != 0 && status.graphical && status.on_console && !status.locked
            && !status.post_event_access) {
            CGRequestPostEventAccess();
        }
        requesting.store(false);
    });
}

// Authenticate the socket's kernel-provided audit token, not a PID supplied by
// the client. The peer must satisfy this core executable's designated signing
// requirement (same identifier and signing identity, or same ad-hoc build).
extern "C" bool MacInputTrustPeer(int fd, SwiftDeskInputPeer *peer) {
    audit_token_t token = {};
    socklen_t size = sizeof(token);
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) != 0 || size != sizeof(token)) {
        return false;
    }
    peer->pid = audit_token_to_pid(token);
    peer->uid = audit_token_to_euid(token);
    peer->session = audit_token_to_asid(token);
    CFDataRef audit = CFDataCreate(kCFAllocatorDefault, (const UInt8 *)&token, sizeof(token));
    const void *keys[] = {kSecGuestAttributeAudit};
    const void *values[] = {audit};
    CFDictionaryRef attrs = CFDictionaryCreate(kCFAllocatorDefault, keys, values, 1,
                                              &kCFTypeDictionaryKeyCallBacks,
                                              &kCFTypeDictionaryValueCallBacks);
    SecCodeRef self = nullptr;
    SecCodeRef guest = nullptr;
    SecRequirementRef requirement = nullptr;
    bool trusted = SecCodeCopySelf(kSecCSDefaultFlags, &self) == errSecSuccess &&
        SecCodeCopyDesignatedRequirement(self, kSecCSDefaultFlags, &requirement) == errSecSuccess &&
        SecCodeCopyGuestWithAttributes(nullptr, attrs, kSecCSDefaultFlags, &guest) == errSecSuccess &&
        SecCodeCheckValidity(guest, kSecCSDefaultFlags, requirement) == errSecSuccess;
    if (requirement) CFRelease(requirement);
    if (guest) CFRelease(guest);
    if (self) CFRelease(self);
    CFRelease(attrs);
    CFRelease(audit);
    return trusted;
}

static CGEventRef CreateInputKey(uint16_t code, bool down, uint64_t flags, bool repeat) {
    CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStatePrivate);
    if (!source) return nullptr;
    CGEventRef event = CGEventCreateKeyboardEvent(source, code, down);
    CFRelease(source);
    if (!event) return nullptr;
    // Inherit neither the physical keyboard nor the previous lock shortcut's
    // Command/Control flags. Preserve the remote keyboard's complete state.
    if (code == 103) flags |= kCGEventFlagMaskSecondaryFn | 0x20000000; // F11
    CGEventSetFlags(event, flags);
    CGEventSetIntegerValueField(event, kCGKeyboardEventAutorepeat, down && repeat);
    CGEventSetIntegerValueField(event, kCGEventSourceUserData, 100); // Enigo marker
    return event;
}

// An ACK confirms that a Quartz event was posted, not that a password field
// consumed it. Check the foreground session again immediately before posting.
extern "C" int MacInputPostKey(uint16_t code, bool down, uint64_t flags, bool repeat) {
    SwiftDeskInputStatus status;
    MacInputGetStatus(&status);
    if (!status.on_console || !status.graphical) return 1;
    if (!status.post_event_access) return 2;
    CGEventRef event = CreateInputKey(code, down, flags, repeat);
    if (!event) return 3;
    CGEventPost(kCGHIDEventTap, event);
    CFRelease(event);
    return 0;
}

// Construct and inspect production events without posting anything to the OS.
extern "C" bool MacInputEventSelfTest() {
    for (bool down : {true, false}) {
        for (uint64_t flags : {uint64_t(0), uint64_t(kCGEventFlagMaskShift),
                              uint64_t(kCGEventFlagMaskCommand | kCGEventFlagMaskControl)}) {
            CGEventRef event = CreateInputKey(0, down, flags, false);
            if (!event) {
                fprintf(stderr, "input self-test: cannot construct Quartz event in this execution context\n");
                return false;
            }
            bool ok = CGEventGetFlags(event) == flags &&
                CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode) == 0 &&
                CGEventGetType(event) == (down ? kCGEventKeyDown : kCGEventKeyUp) &&
                CGEventGetIntegerValueField(event, kCGEventSourceUserData) == 100;
            if (!ok) fprintf(stderr, "input self-test: flags expected=%llu actual=%llu type=%u\n",
                             (unsigned long long)flags, (unsigned long long)CGEventGetFlags(event),
                             (unsigned)CGEventGetType(event));
            CFRelease(event);
            if (!ok) return false;
        }
    }
    return true;
}
