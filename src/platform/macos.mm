#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <IOKit/hidsystem/IOHIDLib.h>
#include <Security/Authorization.h>
#include <Security/AuthorizationTags.h>

#include <CoreGraphics/CoreGraphics.h>
#include <dlfcn.h>
#include <vector>
#include <map>
#include <set>
#include <mutex>
#include <string>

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

// True while privacy mode covers the screens with the chosen image instead of the gamma blackout.
static bool g_privacyOverlayMode = false;
// Flag indicating whether a delayed overlay layout after display reconfiguration is already scheduled.
static bool g_privacyOverlayLayoutScheduled = false;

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
        
        if (!g_privacyModeActive || g_privacyOverlayMode) {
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

// ---- Privacy mode image overlay ----
// One borderless window per screen shows the chosen image above everything else. Capture leaves the
// windows out (ScreenCaptureKit with these window IDs excluded), so the remote side still sees the desktop.
// Alpha stays just below 1: a fully opaque window marks the windows it covers as occluded, and apps such as
// browsers stop drawing then, which would leave the remote side with a stale picture.
static const CGFloat kPrivacyOverlayAlpha = 0.99;
static NSMutableArray *g_privacyOverlayWindows = nil;
static CGImageRef g_privacyOverlayImage = NULL;

// Returns a retained image, or NULL if the file cannot be read as an image.
static CGImageRef PrivacyOverlayLoadImage(const char *path) {
    if (path == NULL || path[0] == '\0') {
        return NULL;
    }
    CGImageRef result = NULL;
    @autoreleasepool {
        NSString *p = [NSString stringWithUTF8String:path];
        NSImage *image = p == nil ? nil : [[NSImage alloc] initWithContentsOfFile:p];
        if (image != nil) {
            CGImageRef cg = [image CGImageForProposedRect:NULL context:nil hints:nil];
            if (cg != NULL) {
                result = CGImageRetain(cg);
            }
            [image release];
        }
    }
    return result;
}

static void PrivacyOverlayApplyImage(NSWindow *window) {
    CALayer *layer = [[window contentView] layer];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    layer.contents = (id)g_privacyOverlayImage;
    [CATransaction commit];
}

// Returns a window owned by the caller (+1).
static NSWindow *PrivacyOverlayCreateWindow(NSRect frame) {
    NSWindow *window = [[NSWindow alloc] initWithContentRect:frame
                                                   styleMask:NSWindowStyleMaskBorderless
                                                     backing:NSBackingStoreBuffered
                                                       defer:NO];
    [window setReleasedWhenClosed:NO];
    [window setLevel:CGShieldingWindowLevel()];
    [window setOpaque:NO];
    [window setBackgroundColor:[NSColor blackColor]];
    [window setAlphaValue:kPrivacyOverlayAlpha];
    [window setHasShadow:NO];
    [window setIgnoresMouseEvents:YES];
    [window setSharingType:NSWindowSharingNone];
    [window setCollectionBehavior:NSWindowCollectionBehaviorCanJoinAllSpaces |
                                  NSWindowCollectionBehaviorStationary |
                                  NSWindowCollectionBehaviorFullScreenAuxiliary |
                                  NSWindowCollectionBehaviorIgnoresCycle];
    // A layer-hosting view: AppKit leaves the layer contents alone. NSImageView cannot aspect-fill.
    NSView *view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, frame.size.width, frame.size.height)];
    CALayer *layer = [CALayer layer];
    CGColorRef black = CGColorCreateGenericRGB(0, 0, 0, 1);
    layer.backgroundColor = black;
    CGColorRelease(black);
    layer.contentsGravity = kCAGravityResizeAspectFill;
    layer.masksToBounds = YES;
    [view setLayer:layer];
    [view setWantsLayer:YES];
    [view setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];
    [window setContentView:view];
    [view release];
    PrivacyOverlayApplyImage(window);
    return window;
}

// Switching spaces (entering or leaving full screen, switching to an app in another space, Mission
// Control) animates the spaces, and windows that join all spaces are not drawn meanwhile, so the desktop
// showed for half a second each time. A space of their own, kept above the others, holds the windows
// through it. SkyLight is private: without it the windows stay where AppKit put them.
typedef int PrivacySLSConnectionID;
typedef uint64_t PrivacySLSSpaceID;
static const int kPrivacyOverlaySpaceLevel = 100;
static PrivacySLSSpaceID g_privacyOverlaySpace = 0;
static struct {
    bool loaded;
    PrivacySLSConnectionID (*mainConnectionID)(void);
    PrivacySLSSpaceID (*spaceCreate)(PrivacySLSConnectionID, int, CFDictionaryRef);
    void (*spaceSetAbsoluteLevel)(PrivacySLSConnectionID, PrivacySLSSpaceID, int);
    void (*showSpaces)(PrivacySLSConnectionID, CFArrayRef);
    void (*hideSpaces)(PrivacySLSConnectionID, CFArrayRef);
    void (*spaceDestroy)(PrivacySLSConnectionID, PrivacySLSSpaceID);
    void (*spaceAddWindowsAndRemoveFromSpaces)(PrivacySLSConnectionID, PrivacySLSSpaceID, CFArrayRef, int);
} g_privacySLS;

static bool PrivacyOverlayLoadSkyLight(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
        if (h == NULL) {
            return;
        }
        g_privacySLS.mainConnectionID = (PrivacySLSConnectionID (*)(void))dlsym(h, "SLSMainConnectionID");
        g_privacySLS.spaceCreate = (PrivacySLSSpaceID (*)(PrivacySLSConnectionID, int, CFDictionaryRef))dlsym(h, "SLSSpaceCreate");
        g_privacySLS.spaceSetAbsoluteLevel = (void (*)(PrivacySLSConnectionID, PrivacySLSSpaceID, int))dlsym(h, "SLSSpaceSetAbsoluteLevel");
        g_privacySLS.showSpaces = (void (*)(PrivacySLSConnectionID, CFArrayRef))dlsym(h, "SLSShowSpaces");
        g_privacySLS.hideSpaces = (void (*)(PrivacySLSConnectionID, CFArrayRef))dlsym(h, "SLSHideSpaces");
        g_privacySLS.spaceDestroy = (void (*)(PrivacySLSConnectionID, PrivacySLSSpaceID))dlsym(h, "SLSSpaceDestroy");
        g_privacySLS.spaceAddWindowsAndRemoveFromSpaces = (void (*)(PrivacySLSConnectionID, PrivacySLSSpaceID, CFArrayRef, int))dlsym(h, "SLSSpaceAddWindowsAndRemoveFromSpaces");
        g_privacySLS.loaded = g_privacySLS.mainConnectionID && g_privacySLS.spaceCreate && g_privacySLS.spaceSetAbsoluteLevel &&
                              g_privacySLS.showSpaces && g_privacySLS.hideSpaces && g_privacySLS.spaceDestroy &&
                              g_privacySLS.spaceAddWindowsAndRemoveFromSpaces;
        if (!g_privacySLS.loaded) {
            NSLog(@"Privacy mode: SkyLight space functions missing, the image may hide while spaces switch");
        }
    });
    return g_privacySLS.loaded;
}

// Main thread only. Creates the space on first use and moves every overlay window into it.
static void PrivacyOverlayMoveToOwnSpace(void) {
    if ([g_privacyOverlayWindows count] == 0 || !PrivacyOverlayLoadSkyLight()) {
        return;
    }
    PrivacySLSConnectionID cid = g_privacySLS.mainConnectionID();
    if (g_privacyOverlaySpace == 0) {
        PrivacySLSSpaceID space = g_privacySLS.spaceCreate(cid, 1, NULL);
        if (space == 0) {
            NSLog(@"Privacy mode: cannot create a space for the image");
            return;
        }
        g_privacySLS.spaceSetAbsoluteLevel(cid, space, kPrivacyOverlaySpaceLevel);
        g_privacySLS.showSpaces(cid, (CFArrayRef)@[ @(space) ]);
        g_privacyOverlaySpace = space;
    }
    NSMutableArray *ids = [NSMutableArray array];
    for (NSWindow *window in g_privacyOverlayWindows) {
        [ids addObject:@([window windowNumber])];
    }
    g_privacySLS.spaceAddWindowsAndRemoveFromSpaces(cid, g_privacyOverlaySpace, (CFArrayRef)ids, 7);
}

// Main thread only, after the windows are gone.
static void PrivacyOverlayReleaseSpace(void) {
    if (g_privacyOverlaySpace == 0) {
        return;
    }
    PrivacySLSConnectionID cid = g_privacySLS.mainConnectionID();
    g_privacySLS.hideSpaces(cid, (CFArrayRef)@[ @(g_privacyOverlaySpace) ]);
    g_privacySLS.spaceDestroy(cid, g_privacyOverlaySpace);
    g_privacyOverlaySpace = 0;
}

// Main thread only. Matches the windows to the current screens, creating or resizing them in place.
static void PrivacyOverlayLayout(void) {
    @autoreleasepool {
        if (g_privacyOverlayWindows == nil) {
            g_privacyOverlayWindows = [[NSMutableArray alloc] init];
        }
        NSArray *screens = [NSScreen screens];
        NSUInteger count = [screens count];
        for (NSUInteger i = 0; i < count; i++) {
            NSRect frame = [[screens objectAtIndex:i] frame];
            NSWindow *window = nil;
            if (i < [g_privacyOverlayWindows count]) {
                window = [g_privacyOverlayWindows objectAtIndex:i];
                [window setFrame:frame display:YES];
                PrivacyOverlayApplyImage(window);
            } else {
                window = PrivacyOverlayCreateWindow(frame);
                [g_privacyOverlayWindows addObject:window];
                [window release];
            }
            [window orderFrontRegardless];
        }
        while ([g_privacyOverlayWindows count] > count) {
            NSWindow *window = [g_privacyOverlayWindows lastObject];
            [window orderOut:nil];
            [window close];
            [g_privacyOverlayWindows removeLastObject];
        }
        PrivacyOverlayMoveToOwnSpace();
    }
}

// Main thread only.
static void PrivacyOverlayDestroy(void) {
    @autoreleasepool {
        for (NSWindow *window in g_privacyOverlayWindows) {
            [window orderOut:nil];
            [window close];
        }
        [g_privacyOverlayWindows removeAllObjects];
        PrivacyOverlayReleaseSpace();
    }
    if (g_privacyOverlayImage != NULL) {
        CGImageRelease(g_privacyOverlayImage);
        g_privacyOverlayImage = NULL;
    }
}

// Main thread only. Writes up to cap window IDs, returns how many there are.
static size_t PrivacyOverlayWindowIds(uint32_t *out, size_t cap) {
    size_t n = 0;
    for (NSWindow *window in g_privacyOverlayWindows) {
        if (n < cap && out != NULL) {
            out[n] = (uint32_t)[window windowNumber];
        }
        n++;
    }
    return n;
}

// Overlay window IDs for capture to leave out, readable from any thread.
static std::mutex g_privacyOverlayIdsMutex;
static std::vector<uint32_t> g_privacyOverlayIds;

// Main thread only.
static void PrivacyOverlayPublishIds() {
    std::vector<uint32_t> ids(PrivacyOverlayWindowIds(NULL, 0));
    PrivacyOverlayWindowIds(ids.data(), ids.size());
    std::lock_guard<std::mutex> lock(g_privacyOverlayIdsMutex);
    g_privacyOverlayIds = ids;
}

// The pointer is drawn above every window, so the image cannot cover it: hide it while the image is up.
// The system shows it again whenever its shape changes, so a timer hides it again. A background process
// can hide it only with the private SetsCursorInBackground connection property. The Dock still brings it
// back while the pointer is over the Dock. Showing and hiding leave CGSCurrentCursorSeed alone, so capture
// does not resend the shape.
typedef int PrivacyCGSConnectionID;
static struct {
    bool loaded;
    PrivacyCGSConnectionID (*defaultConnection)(void);
    CGError (*setConnectionProperty)(PrivacyCGSConnectionID, PrivacyCGSConnectionID, CFStringRef, CFTypeRef);
    int (*currentCursorSeed)(void);
} g_privacyCGS;
static dispatch_queue_t g_cursorHideQueue = NULL;
static dispatch_source_t g_cursorHideTimer = NULL;
static int g_cursorHideLastSeed = 0;

static bool PrivacyCursorLoad(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_privacyCGS.defaultConnection = (PrivacyCGSConnectionID (*)(void))dlsym(RTLD_DEFAULT, "_CGSDefaultConnection");
        g_privacyCGS.setConnectionProperty = (CGError (*)(PrivacyCGSConnectionID, PrivacyCGSConnectionID, CFStringRef, CFTypeRef))dlsym(RTLD_DEFAULT, "CGSSetConnectionProperty");
        g_privacyCGS.currentCursorSeed = (int (*)(void))dlsym(RTLD_DEFAULT, "CGSCurrentCursorSeed");
        g_privacyCGS.loaded = g_privacyCGS.defaultConnection && g_privacyCGS.setConnectionProperty && g_privacyCGS.currentCursorSeed;
        if (!g_privacyCGS.loaded) {
            NSLog(@"Privacy mode: cursor functions missing, the pointer stays visible");
        }
    });
    return g_privacyCGS.loaded;
}

static void PrivacyCursorSetHideInBackground(bool on) {
    PrivacyCGSConnectionID cid = g_privacyCGS.defaultConnection();
    g_privacyCGS.setConnectionProperty(cid, cid, CFSTR("SetsCursorInBackground"), on ? kCFBooleanTrue : kCFBooleanFalse);
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
// Main thread only.
static void StartPrivacyCursorHide(void) {
    if (g_cursorHideTimer != NULL || !PrivacyCursorLoad()) {
        return;
    }
    if (g_cursorHideQueue == NULL) {
        g_cursorHideQueue = dispatch_queue_create("com.carriez.rustdesk.privacy-cursor", DISPATCH_QUEUE_SERIAL);
    }
    dispatch_sync(g_cursorHideQueue, ^{
        PrivacyCursorSetHideInBackground(true);
        CGDisplayHideCursor(kCGNullDirectDisplay);
        g_cursorHideLastSeed = g_privacyCGS.currentCursorSeed();
    });
    g_cursorHideTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, g_cursorHideQueue);
    dispatch_source_set_timer(g_cursorHideTimer, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_MSEC),
                              10 * NSEC_PER_MSEC, 2 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(g_cursorHideTimer, ^{
        int seed = g_privacyCGS.currentCursorSeed();
        if (!CGCursorIsVisible() && seed == g_cursorHideLastSeed) {
            return;
        }
        g_cursorHideLastSeed = seed;
        // Show, then hide: the hide count stays at one, where hiding alone would stack it.
        PrivacyCursorSetHideInBackground(true);
        CGDisplayShowCursor(kCGNullDirectDisplay);
        CGDisplayHideCursor(kCGNullDirectDisplay);
    });
    dispatch_resume(g_cursorHideTimer);
}

// Main thread only.
static void StopPrivacyCursorHide(void) {
    if (g_cursorHideTimer == NULL) {
        return;
    }
    dispatch_source_cancel(g_cursorHideTimer);
    dispatch_release(g_cursorHideTimer);
    g_cursorHideTimer = NULL;
    dispatch_sync(g_cursorHideQueue, ^{
        CGDisplayShowCursor(kCGNullDirectDisplay);
        PrivacyCursorSetHideInBackground(false);
    });
}
#pragma clang diagnostic pop

// Main thread, holding g_privacyModeMutex. Returns false if there is no readable image or no screen,
// so the caller falls back to the gamma blackout.
static bool ShowPrivacyOverlay(const char *imagePath) {
    CGImageRef image = PrivacyOverlayLoadImage(imagePath);
    if (image == NULL) {
        if (imagePath != NULL && imagePath[0] != '\0') {
            NSLog(@"Privacy mode: cannot read image %s, using blackout", imagePath);
        }
        return false;
    }
    if (g_privacyOverlayImage != NULL) {
        CGImageRelease(g_privacyOverlayImage);
    }
    g_privacyOverlayImage = image;
    PrivacyOverlayLayout();
    if ([g_privacyOverlayWindows count] == 0) {
        PrivacyOverlayDestroy();
        return false;
    }
    PrivacyOverlayPublishIds();
    StartPrivacyCursorHide();
    return true;
}

// Main thread, holding g_privacyModeMutex.
static void HidePrivacyOverlay() {
    StopPrivacyCursorHide();
    PrivacyOverlayDestroy();
    PrivacyOverlayPublishIds();
    g_privacyOverlayMode = false;
}

// Must be called while holding g_privacyModeMutex. NSScreen catches up with display changes a little
// after the reconfiguration callback, so lay the windows out shortly afterwards, coalescing events.
static void SchedulePrivacyOverlayLayout() {
    if (g_privacyOverlayLayoutScheduled) {
        return;
    }
    g_privacyOverlayLayoutScheduled = true;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(500 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        std::lock_guard<std::mutex> lock(g_privacyModeMutex);
        g_privacyOverlayLayoutScheduled = false;
        if (g_privacyModeActive && g_privacyOverlayMode) {
            PrivacyOverlayLayout();
            PrivacyOverlayPublishIds();
        }
    });
}

// Saves the original gamma of every online display and sets it to black.
// Must be called while holding g_privacyModeMutex. On failure, restores what was changed and returns false.
static bool EnableGammaBlackout() {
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
        // Restore gamma for displays that were successfully blacked out
        if (!RestoreAllGammas()) {
            // If any display failed to restore, use system reset as fallback
            NSLog(@"Some displays failed to restore gamma during cleanup, using CGDisplayRestoreColorSyncSettings as fallback");
            CGDisplayRestoreColorSyncSettings();
        }
        g_originalGammas.clear();
        return false;
    }
    return true;
}

// Main thread, holding g_privacyModeMutex. Undoes EnableGammaBlackout.
static void DisableGammaBlackout() {
    RestoreAllGammas();
    CGDisplayRestoreColorSyncSettings();
    g_originalGammas.clear();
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
    
    if (g_privacyOverlayMode) {
        // Gamma is untouched while the image covers the screens; just follow the screen layout.
        SchedulePrivacyOverlayLayout();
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

    // 3. Screens - remove the image overlay, or restore gamma using UUID to find current DisplayID
    bool restoreSuccess = true;
    if (g_privacyOverlayMode) {
        HidePrivacyOverlay();
    } else {
        restoreSuccess = RestoreAllGammas();

        // 4. Fallback: Always call CGDisplayRestoreColorSyncSettings as a safety net
        // This ensures displays return to normal even if our restoration failed or
        // if the system (ColorSync/Night Shift) modified gamma during privacy mode
        CGDisplayRestoreColorSyncSettings();
    }
    
    // Clean up
    g_originalGammas.clear();
    g_privacyModeActive = false;
    g_privacyModeShutdownRequested = false;
    g_lastReconfigTimestamp = 0;
    g_blackoutReapplicationScheduled = false;
    
    return restoreSuccess;
}

extern "C" bool MacSetPrivacyMode(bool on, const char *imagePath) {
    if (![NSThread isMainThread]) {
        if (!on) {
            std::lock_guard<std::mutex> lock(g_privacyModeMutex);
            if (!g_privacyModeActive) {
                return true;
            }
        }
        // The blackout monitor, the reconfiguration callback, the overlay layout and the deferred
        // shutdown lock g_privacyModeMutex on the main thread, and the overlay windows must be created
        // there, so do the work on the main queue without waiting for it while holding the mutex.
        __block bool result = true;
        dispatch_sync(dispatch_get_main_queue(), ^{
            result = MacSetPrivacyMode(on, imagePath);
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

        // 3. Cover the screens: the chosen image, or the gamma blackout if there is none,
        //    it cannot be read, or capture cannot leave its windows out (imagePath is NULL then).
        if (ShowPrivacyOverlay(imagePath)) {
            g_privacyOverlayMode = true;
        } else if (!EnableGammaBlackout()) {
            // Clean up: unregister callback and disable event tap since we're failing
            CGDisplayRemoveReconfigurationCallback(DisplayReconfigurationCallback, NULL);
            TeardownEventTapOnMainThread();
            return false;
        }

        g_privacyModeActive = true;
        return true;

    } else {
        return TurnOffPrivacyModeInternal();
    }
}

// Applies a new image while privacy mode is on (NULL or empty: the blackout).
// Returns 1 if the screens switched between the image and the blackout, so capture must be recreated
// (only the image needs ScreenCaptureKit), otherwise 0.
extern "C" int MacPrivacyModeSetImage(const char *imagePath) {
    if (![NSThread isMainThread]) {
        __block int result = 0;
        dispatch_sync(dispatch_get_main_queue(), ^{
            result = MacPrivacyModeSetImage(imagePath);
        });
        return result;
    }
    std::lock_guard<std::mutex> lock(g_privacyModeMutex);
    if (!g_privacyModeActive) {
        return 0;
    }
    if (g_privacyOverlayMode) {
        CGImageRef image = PrivacyOverlayLoadImage(imagePath);
        if (image != NULL) {
            CGImageRelease(g_privacyOverlayImage);
            g_privacyOverlayImage = image;
            PrivacyOverlayLayout();
            return 0;
        }
        HidePrivacyOverlay();
        if (!EnableGammaBlackout()) {
            ScheduleAsyncPrivacyModeShutdown("Failed to black out the screens after the image was removed");
        }
        return 1;
    }
    if (imagePath == NULL || imagePath[0] == '\0') {
        return 0;
    }
    if (!ShowPrivacyOverlay(imagePath)) {
        return 0;
    }
    g_privacyOverlayMode = true;
    DisableGammaBlackout();
    return 1;
}

// Called when capture could not use ScreenCaptureKit: the remote side would see only the image, so
// cover the screens with the gamma blackout instead. Returns false if privacy mode has to be turned off.
extern "C" bool MacPrivacyModeFallbackToBlackout() {
    if (![NSThread isMainThread]) {
        __block bool result = true;
        dispatch_sync(dispatch_get_main_queue(), ^{
            result = MacPrivacyModeFallbackToBlackout();
        });
        return result;
    }
    std::lock_guard<std::mutex> lock(g_privacyModeMutex);
    if (!g_privacyModeActive || !g_privacyOverlayMode) {
        return true;
    }
    HidePrivacyOverlay();
    if (EnableGammaBlackout()) {
        return true;
    }
    ScheduleAsyncPrivacyModeShutdown("Failed to black out the screens after ScreenCaptureKit failed");
    return false;
}

// Window IDs of the image overlay, for capture to leave out. Any thread.
// Writes up to cap IDs and returns how many there are.
extern "C" size_t MacPrivacyModeOverlayWindowIds(uint32_t *out, size_t cap) {
    std::lock_guard<std::mutex> lock(g_privacyOverlayIdsMutex);
    size_t n = g_privacyOverlayIds.size();
    for (size_t i = 0; i < n && i < cap; i++) {
        out[i] = g_privacyOverlayIds[i];
    }
    return n;
}
