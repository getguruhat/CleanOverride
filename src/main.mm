// CleanOverride — Hide macOS 27.3+ Protection Override Live Activities and
// persistent fallback menu bar indicator natively in Objective-C++.

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <notify.h>
#include <spawn.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#include <string>
#include <vector>

extern char **environ;

namespace {

constexpr const char *kVersion = "0.3.0";
constexpr const char *kDefaultExcludedBundleID = "com.apple.accessibility.AXVisualSupportAgent";
constexpr const char *kAgentLabel = "io.cleanoverride.agent";

using GetHiddenFn = bool (*)(CFStringRef);
using SetHiddenFn = bool (*)(CFStringRef, bool);

static CFStringRef const kUniversalAccessDomain = CFSTR("com.apple.universalaccess");
static CFStringRef const kDisplayInUseStateKey = CFSTR("DisplayInUseState");
static CFStringRef const kHiddenClientsKey = CFSTR("APIUsageLiveActivityHiddenClients");

static NSString *const kMenuBarClientCorePath =
    @"/System/Library/PrivateFrameworks/MenuBarClientCore.framework/MenuBarClientCore";
static NSString *const kConfigClassName = @"MBAssessmentModeConfiguration";
static NSString *const kAssertionClassName = @"MBAssessmentModeAssertion";

struct LibAccessibilityAPI {
    void *handle = nullptr;
    GetHiddenFn get_hidden = nullptr;
    SetHiddenFn set_hidden = nullptr;
};

static const LibAccessibilityAPI &lib_accessibility_api() {
    static LibAccessibilityAPI api;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        api.handle = dlopen("/usr/lib/libAccessibility.dylib", RTLD_LAZY);
        if (api.handle) {
            api.get_hidden = reinterpret_cast<GetHiddenFn>(
                dlsym(api.handle, "_AXAPIUsageLiveActivityHiddenForClient"));
            api.set_hidden = reinterpret_cast<SetHiddenFn>(
                dlsym(api.handle, "_AXAPIUsageSetLiveActivityHiddenForClient"));
        }
    });
    return api;
}

static NSString *normalize_identity_key(NSString *key) {
    if ([key hasPrefix:@"bundle:"]) {
        return [key substringFromIndex:7];
    }
    if ([key hasPrefix:@"path:"]) {
        return [key substringFromIndex:5];
    }
    return key;
}

static NSString *friendly_name_for_client(NSString *clientID) {
    if ([clientID hasPrefix:@"/"]) {
        return clientID.lastPathComponent ?: clientID;
    }
    NSURL *appURL =
        [[NSWorkspace sharedWorkspace] URLForApplicationWithBundleIdentifier:clientID];
    if (appURL) {
        NSString *name = appURL.URLByDeletingPathExtension.lastPathComponent;
        if (name.length > 0) {
            return name;
        }
    }
    return clientID;
}

static NSDictionary<NSString *, NSString *> *collect_detected_clients() {
    CFPreferencesAppSynchronize(kUniversalAccessDomain);
    NSMutableDictionary<NSString *, NSString *> *clientsByID = [NSMutableDictionary dictionary];

    // 1. Parse DisplayInUseState written by AXVisualSupportAgent.
    id rawState = CFBridgingRelease(CFPreferencesCopyValue(
        kDisplayInUseStateKey,
        kUniversalAccessDomain,
        kCFPreferencesCurrentUser,
        kCFPreferencesAnyHost));
    if ([rawState isKindOfClass:[NSData class]]) {
        id plist = [NSPropertyListSerialization propertyListWithData:(NSData *)rawState
                                                             options:NSPropertyListImmutable
                                                              format:nil
                                                               error:nil];
        if ([plist isKindOfClass:[NSDictionary class]]) {
            id entries = ((NSDictionary *)plist)[@"clients"];
            if ([entries isKindOfClass:[NSArray class]]) {
                for (id entry in (NSArray *)entries) {
                    if (![entry isKindOfClass:[NSDictionary class]]) continue;
                    id clientObj = ((NSDictionary *)entry)[@"client"];
                    if (![clientObj isKindOfClass:[NSDictionary class]]) continue;
                    NSDictionary *clientDict = (NSDictionary *)clientObj;
                    id identityObj = clientDict[@"identityKey"];
                    if (![identityObj isKindOfClass:[NSString class]]) continue;
                    NSString *clientID = normalize_identity_key((NSString *)identityObj);
                    if (clientID.length == 0) continue;
                    id nameObj = clientDict[@"displayName"];
                    NSString *displayName =
                        ([nameObj isKindOfClass:[NSString class]] && ((NSString *)nameObj).length > 0)
                            ? (NSString *)nameObj
                            : friendly_name_for_client(clientID);
                    clientsByID[clientID] = displayName;
                }
            }
        }
    }

    // 2. Include any already-hidden clients from APIUsageLiveActivityHiddenClients.
    id rawHidden = CFBridgingRelease(CFPreferencesCopyValue(
        kHiddenClientsKey,
        kUniversalAccessDomain,
        kCFPreferencesCurrentUser,
        kCFPreferencesAnyHost));
    if ([rawHidden isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)rawHidden) {
            if (![item isKindOfClass:[NSString class]]) continue;
            NSString *hiddenID = (NSString *)item;
            if (hiddenID.length == 0) continue;
            if (!clientsByID[hiddenID]) {
                clientsByID[hiddenID] = friendly_name_for_client(hiddenID);
            }
        }
    }

    return clientsByID;
}

} // namespace

// Informal protocols so ARC manages private MenuBarClientCore object lifetimes cleanly.
@protocol CleanOverrideMBAssessmentModeConfiguration <NSObject>
- (instancetype)initWithAllowedSystemItems:(NSArray<NSNumber *> *)allowedSystemItems
                  allowedBundleIdentifiers:(NSArray<NSString *> *)allowedBundleIdentifiers;
@end

@protocol CleanOverrideMBAssessmentModeAssertion <NSObject>
- (void)activateWithConfiguration:(id)configuration
                completionHandler:(void (^)(NSError * _Nullable error))completionHandler;
- (void)invalidate;
@end

static BOOL menubar_framework_available() {
    static BOOL loaded = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        loaded = dlopen(kMenuBarClientCorePath.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL) != nullptr;
    });
    if (!loaded) return NO;

    Class configClass = NSClassFromString(kConfigClassName);
    Class assertionClass = NSClassFromString(kAssertionClassName);
    return configClass != nil && assertionClass != nil &&
           [configClass instancesRespondToSelector:@selector(initWithAllowedSystemItems:allowedBundleIdentifiers:)] &&
           [assertionClass instancesRespondToSelector:@selector(activateWithConfiguration:completionHandler:)] &&
           [assertionClass instancesRespondToSelector:@selector(invalidate)];
}

// ---------------------------------------------------------------------------
// Clock Geometry & Notification Center Detection
// ---------------------------------------------------------------------------

static BOOL point_in_any_menu_bar(CGPoint point) {
    NSArray<NSScreen *> *screens = [NSScreen screens];
    if (screens.count == 0) return NO;
    CGFloat primaryHeight = screens.firstObject.frame.size.height;

    for (NSScreen *screen in screens) {
        NSRect frame = screen.frame;
        NSRect visible = screen.visibleFrame;
        CGFloat minX = NSMinX(frame);
        CGFloat maxX = NSMaxX(frame);
        CGFloat topY = primaryHeight - NSMaxY(frame);
        CGFloat barHeight = MAX(38.0, NSMaxY(frame) - NSMaxY(visible));
        if (point.x >= minX && point.x <= maxX && point.y >= topY && point.y <= topY + barHeight) {
            return YES;
        }
    }
    return NO;
}

static BOOL point_on_clock(CGPoint point, CGRect frame) {
    BOOL isLTR = (NSApp.userInterfaceLayoutDirection != NSUserInterfaceLayoutDirectionRightToLeft);
    CGFloat leftPad = isLTR ? 6.0 : 24.0;
    CGFloat rightPad = isLTR ? 24.0 : 6.0;
    CGFloat verticalPad = 6.0;
    return point.x >= CGRectGetMinX(frame) - leftPad &&
           point.x <= CGRectGetMaxX(frame) + rightPad &&
           point.y >= CGRectGetMinY(frame) - verticalPad &&
           point.y <= CGRectGetMaxY(frame) + verticalPad;
}

static void walk_menubar_elements(AXUIElementRef element,
                                  int depth,
                                  NSString *exactID,
                                  NSString *prefixID,
                                  NSMutableArray<NSDictionary *> *matches,
                                  NSMutableSet<NSString *> *seen) {
    if (!element || depth > 5) return;

    CFTypeRef idVal = nullptr;
    if (AXUIElementCopyAttributeValue(element, CFSTR("AXIdentifier"), &idVal) == kAXErrorSuccess && idVal) {
        id idObj = CFBridgingRelease(idVal);
        if ([idObj isKindOfClass:[NSString class]]) {
            NSString *idStr = (NSString *)idObj;
            BOOL matched = (exactID && [idStr isEqualToString:exactID]) ||
                           (prefixID && [idStr hasPrefix:prefixID]);
            if (matched) {
                CFTypeRef posVal = nullptr;
                CFTypeRef sizeVal = nullptr;
                AXError posErr = AXUIElementCopyAttributeValue(element, kAXPositionAttribute, &posVal);
                AXError sizeErr = AXUIElementCopyAttributeValue(element, kAXSizeAttribute, &sizeVal);
                if (posErr == kAXErrorSuccess && sizeErr == kAXErrorSuccess && posVal && sizeVal) {
                    CGPoint pt = CGPointZero;
                    CGSize sz = CGSizeZero;
                    if (CFGetTypeID(posVal) == AXValueGetTypeID() &&
                        CFGetTypeID(sizeVal) == AXValueGetTypeID() &&
                        AXValueGetValue(static_cast<AXValueRef>(posVal), kAXValueTypeCGPoint, &pt) &&
                        AXValueGetValue(static_cast<AXValueRef>(sizeVal), kAXValueTypeCGSize, &sz) &&
                        sz.width > 0 && sz.height > 0) {
                        NSString *key = [NSString stringWithFormat:@"%d_%d_%d",
                                         (int)pt.x, (int)pt.y, (int)sz.width];
                        if (![seen containsObject:key]) {
                            [seen addObject:key];
                            CGRect rect = CGRectMake(pt.x, pt.y, sz.width, sz.height);
                            [matches addObject:@{
                                @"element": (__bridge id)element,
                                @"frame": [NSValue valueWithBytes:&rect objCType:@encode(CGRect)],
                            }];
                        }
                    }
                }
                if (posVal) CFRelease(posVal);
                if (sizeVal) CFRelease(sizeVal);
                return;
            }
        }
    }

    CFTypeRef childrenVal = nullptr;
    if (AXUIElementCopyAttributeValue(element, kAXChildrenAttribute, &childrenVal) == kAXErrorSuccess &&
        childrenVal) {
        NSArray *children = CFBridgingRelease(childrenVal);
        if ([children isKindOfClass:[NSArray class]]) {
            for (id child in children) {
                walk_menubar_elements((__bridge AXUIElementRef)child,
                                      depth + 1,
                                      exactID,
                                      prefixID,
                                      matches,
                                      seen);
            }
        }
    }
}

static NSArray<NSDictionary *> *find_menubar_elements(NSString *exactID, NSString *prefixID) {
    NSRunningApplication *agent = nil;
    for (NSRunningApplication *app in [NSWorkspace sharedWorkspace].runningApplications) {
        if ([app.bundleIdentifier isEqualToString:@"com.apple.MenuBarAgent"]) {
            agent = app;
            break;
        }
    }
    if (!agent) return @[];

    AXUIElementRef appEl = AXUIElementCreateApplication(agent.processIdentifier);
    if (!appEl) return @[];
    AXUIElementSetMessagingTimeout(appEl, 0.3f);

    NSMutableArray<NSDictionary *> *matches = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    walk_menubar_elements(appEl, 0, exactID, prefixID, matches, seen);
    CFRelease(appEl);
    return matches;
}

static NSArray<NSValue *> *menu_bar_clock_frames() {
    NSArray<NSDictionary *> *matches = find_menubar_elements(@"com.apple.menuextra.clock", nil);
    NSMutableArray<NSValue *> *frames = [NSMutableArray arrayWithCapacity:matches.count];
    for (NSDictionary *m in matches) {
        NSValue *val = m[@"frame"];
        if (val) [frames addObject:val];
    }
    return frames;
}

static NSSet<NSNumber *> *snapshot_popover_window_numbers() {
    NSMutableSet<NSNumber *> *pids = [NSMutableSet set];
    for (NSRunningApplication *app in [NSWorkspace sharedWorkspace].runningApplications) {
        NSString *bid = app.bundleIdentifier;
        if ([bid isEqualToString:@"com.apple.controlcenter"] ||
            [bid isEqualToString:@"com.apple.MediaRemoteUIService"] ||
            [bid isEqualToString:@"com.apple.MenuBarAgent"]) {
            [pids addObject:@(app.processIdentifier)];
        }
    }
    if (pids.count == 0) return [NSSet set];

    NSArray *windows = CFBridgingRelease(
        CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
    if (![windows isKindOfClass:[NSArray class]]) return [NSSet set];

    NSMutableSet<NSNumber *> *ids = [NSMutableSet set];
    for (id obj in windows) {
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *info = (NSDictionary *)obj;
        NSNumber *pidNum = info[(__bridge NSString *)kCGWindowOwnerPID];
        if (!pidNum || ![pids containsObject:pidNum]) continue;
        NSNumber *alpha = info[(__bridge NSString *)kCGWindowAlpha];
        if (alpha && alpha.doubleValue <= 0.01) continue;
        NSDictionary *bounds = info[(__bridge NSString *)kCGWindowBounds];
        NSNumber *width = bounds[@"Width"];
        NSNumber *height = bounds[@"Height"];
        if (!width || !height) continue;
        if (width.doubleValue >= 120.0 && height.doubleValue >= 80.0) {
            NSNumber *winNum = info[(__bridge NSString *)kCGWindowNumber];
            if (winNum) [ids addObject:winNum];
        }
    }
    return ids;
}

static NSArray<NSNumber *> *enumerate_audio_output_devices() {
    AudioObjectPropertyAddress devicesAddr = {
        kAudioHardwarePropertyDevices,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain,
    };
    UInt32 dataSize = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &devicesAddr, 0, nullptr, &dataSize) != noErr ||
        dataSize < sizeof(AudioDeviceID)) {
        return @[];
    }

    UInt32 count = dataSize / sizeof(AudioDeviceID);
    NSMutableData *buf = [NSMutableData dataWithLength:dataSize];
    AudioDeviceID *devs = static_cast<AudioDeviceID *>(buf.mutableBytes);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &devicesAddr, 0, nullptr, &dataSize, devs) != noErr) {
        return @[];
    }

    AudioObjectPropertyAddress streamsAddr = {
        kAudioDevicePropertyStreams,
        kAudioObjectPropertyScopeOutput,
        kAudioObjectPropertyElementMain,
    };
    NSMutableArray<NSNumber *> *outDevices = [NSMutableArray array];
    for (UInt32 i = 0; i < count; ++i) {
        UInt32 streamSize = 0;
        if (AudioObjectGetPropertyDataSize(devs[i], &streamsAddr, 0, nullptr, &streamSize) == noErr &&
            streamSize > 0) {
            [outDevices addObject:@(devs[i])];
        }
    }
    return outDevices;
}

static BOOL is_any_audio_output_running() {
    AudioObjectPropertyAddress runningAddr = {
        kAudioDevicePropertyDeviceIsRunningSomewhere,
        kAudioObjectPropertyScopeOutput,
        kAudioObjectPropertyElementMain,
    };
    for (NSNumber *devNum in enumerate_audio_output_devices()) {
        AudioDeviceID devID = static_cast<AudioDeviceID>(devNum.unsignedIntValue);
        UInt32 running = 0;
        UInt32 sz = sizeof(running);
        if (AudioObjectGetPropertyData(devID, &runningAddr, 0, nullptr, &sz, &running) == noErr &&
            running != 0) {
            return YES;
        }
    }
    return NO;
}

static NSDictionary * _Nullable pick_closest_match(NSArray<NSDictionary *> *matches, CGPoint nearPoint) {
    if (matches.count == 0) return nil;
    NSDictionary *best = matches.firstObject;
    double bestDist = 1e18;
    for (NSDictionary *m in matches) {
        CGRect r = CGRectZero;
        [(NSValue *)m[@"frame"] getValue:&r];
        double dx = CGRectGetMidX(r) - nearPoint.x;
        double dy = CGRectGetMidY(r) - nearPoint.y;
        double d = dx * dx + dy * dy;
        if (d < bestDist) {
            bestDist = d;
            best = m;
        }
    }
    return best;
}

static BOOL contains_widget_editor_button(AXUIElementRef element, int depth) {
    if (!element || depth > 5) return NO;

    CFTypeRef idVal = nullptr;
    if (AXUIElementCopyAttributeValue(element, CFSTR("AXIdentifier"), &idVal) == kAXErrorSuccess && idVal) {
        id idObj = CFBridgingRelease(idVal);
        if ([idObj isKindOfClass:[NSString class]] &&
            [(NSString *)idObj isEqualToString:@"widget-editor-button"]) {
            return YES;
        }
    }

    CFTypeRef childrenVal = nullptr;
    if (AXUIElementCopyAttributeValue(element, kAXChildrenAttribute, &childrenVal) == kAXErrorSuccess &&
        childrenVal) {
        NSArray *children = CFBridgingRelease(childrenVal);
        if ([children isKindOfClass:[NSArray class]]) {
            for (id child in children) {
                if (contains_widget_editor_button((__bridge AXUIElementRef)child, depth + 1)) {
                    return YES;
                }
            }
        }
    }
    return NO;
}

static BOOL is_notification_center_open() {
    NSRunningApplication *ncApp = nil;
    for (NSRunningApplication *app in [NSWorkspace sharedWorkspace].runningApplications) {
        if ([app.bundleIdentifier isEqualToString:@"com.apple.notificationcenterui"]) {
            ncApp = app;
            break;
        }
    }
    if (!ncApp) return NO;

    CGFloat minScreenHeight = 800.0;
    NSArray<NSScreen *> *screens = [NSScreen screens];
    if (screens.count > 0) {
        minScreenHeight = screens.firstObject.frame.size.height;
        for (NSScreen *s in screens) {
            if (s.frame.size.height < minScreenHeight) {
                minScreenHeight = s.frame.size.height;
            }
        }
    }
    CGFloat minHeight = minScreenHeight / 2.0;

    NSArray *windows = CFBridgingRelease(
        CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
    if (![windows isKindOfClass:[NSArray class]]) return NO;

    BOOL hasTallWindow = NO;
    for (id obj in windows) {
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *info = (NSDictionary *)obj;
        NSNumber *pidNum = info[(__bridge NSString *)kCGWindowOwnerPID];
        if (!pidNum || pidNum.intValue != ncApp.processIdentifier) continue;
        NSDictionary *bounds = info[(__bridge NSString *)kCGWindowBounds];
        NSNumber *height = bounds[@"Height"];
        if (height && height.doubleValue >= minHeight) {
            hasTallWindow = YES;
            break;
        }
    }
    if (!hasTallWindow) return NO;

    AXUIElementRef axApp = AXUIElementCreateApplication(ncApp.processIdentifier);
    if (!axApp) return YES;
    AXUIElementSetMessagingTimeout(axApp, 0.2f);

    CFTypeRef windowsVal = nullptr;
    if (AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute, &windowsVal) != kAXErrorSuccess ||
        !windowsVal) {
        CFRelease(axApp);
        return YES;
    }

    NSArray *axWindows = CFBridgingRelease(windowsVal);
    BOOL found = NO;
    if ([axWindows isKindOfClass:[NSArray class]]) {
        for (id win in axWindows) {
            if (contains_widget_editor_button((__bridge AXUIElementRef)win, 0)) {
                found = YES;
                break;
            }
        }
    }
    CFRelease(axApp);
    return found;
}

static void post_synthetic_left_click(CGPoint point) {
    CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStatePrivate);
    if (!source) return;

    CGEventRef down =
        CGEventCreateMouseEvent(source, kCGEventLeftMouseDown, point, kCGMouseButtonLeft);
    CGEventRef up =
        CGEventCreateMouseEvent(source, kCGEventLeftMouseUp, point, kCGMouseButtonLeft);
    if (down && up) {
        CGEventSetFlags(down, 0);
        CGEventSetFlags(up, 0);
        CGEventSetIntegerValueField(down, kCGMouseEventClickState, 1);
        CGEventSetIntegerValueField(up, kCGMouseEventClickState, 1);
        CGEventPost(kCGHIDEventTap, down);
        CGEventPost(kCGHIDEventTap, up);
    }
    if (down) CFRelease(down);
    if (up) CFRelease(up);
    CFRelease(source);
}

// ---------------------------------------------------------------------------
// Daemon Controller
// ---------------------------------------------------------------------------

struct DaemonConfig {
    bool hide_menubar = true;
    bool auto_hide_live_activity = true;
    bool clock_passthrough = true;
    bool now_playing_proxy = false;
    bool verbose = false;
    std::vector<std::string> excluded_bundles = {kDefaultExcludedBundleID};
    std::vector<std::string> allowed_bundles;
};

// The running agent records its own Accessibility permission here. Asking AXIsProcessTrusted()
// from `status` or the window answers for that process (or the Terminal), not for the agent.
static NSString *agent_state_path() {
    return [NSHomeDirectory() stringByAppendingPathComponent:
            @"Library/Application Support/CleanOverride/agent-state.plist"];
}

// nil when no live agent has recorded its state.
static NSDictionary * _Nullable read_agent_state() {
    NSDictionary *state = [NSDictionary dictionaryWithContentsOfFile:agent_state_path()];
    pid_t pid = [state[@"pid"] intValue];
    if (pid <= 0 || kill(pid, 0) != 0) return nil;
    return state;
}

// True when the agent is keeping the icon visible until it gets the permission.
static BOOL agent_needs_permission() {
    NSDictionary *state = read_agent_state();
    return [state[@"needs_permission"] boolValue];
}

static void open_permission_settings() {
    NSDictionary *opts = @{(__bridge id)kAXTrustedCheckOptionPrompt : @YES};
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
    NSURL *url = [NSURL URLWithString:
        @"x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"];
    if (url) {
        [[NSWorkspace sharedWorkspace] openURL:url];
    }
}

@interface CleanOverrideDaemonController : NSObject <NSApplicationDelegate>
@property (nonatomic, assign) BOOL hideMenubar;
@property (nonatomic, assign) BOOL autoHideLiveActivity;
@property (nonatomic, assign) BOOL clockPassthrough;
@property (nonatomic, assign) BOOL nowPlayingProxy;
@property (nonatomic, assign) BOOL verbose;
@property (nonatomic, copy) NSSet<NSString *> *excludedBundles;
@property (nonatomic, copy) NSSet<NSString *> *extraAllowedBundles;
@property (nonatomic, strong) NSArray<NSNumber *> *systemItemsToKeep;

@property (nonatomic, strong, nullable) id<CleanOverrideMBAssessmentModeAssertion> activeAssertion;
@property (nonatomic, copy) NSArray<NSString *> *currentBundles;
@property (nonatomic, assign) uint64_t generation;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, assign) BOOL temporarilyLifted;
@property (nonatomic, assign) BOOL replayingClockClick;
@property (nonatomic, assign) BOOL hasClickedClockFrame;
@property (nonatomic, assign) CGRect clickedClockFrame;

@property (nonatomic, strong, nullable) NSStatusItem *nowPlayingStatusItem;
@property (nonatomic, assign) BOOL liftedForNowPlaying;
@property (nonatomic, assign) BOOL sawNowPlayingPopover;
@property (nonatomic, assign) BOOL triedNowPlayingFallbackClick;
@property (nonatomic, assign) BOOL hasNowPlayingTargetPoint;
@property (nonatomic, assign) CGPoint nowPlayingTargetPoint;
@property (nonatomic, assign) uint64_t nowPlayingSessionID;
@property (nonatomic, assign) CFAbsoluteTime nowPlayingLiftStart;
@property (nonatomic, copy) NSSet<NSNumber *> *nowPlayingBaselineWindows;
@property (nonatomic, strong, nullable) dispatch_source_t nowPlayingWatchTimer;
@property (nonatomic, strong, nullable) dispatch_source_t nowPlayingShowDebounceTimer;
@property (nonatomic, strong, nullable) dispatch_source_t nowPlayingHideDelayTimer;
@property (nonatomic, copy) NSArray<NSNumber *> *watchedAudioDevices;
@property (nonatomic, copy, nullable) AudioObjectPropertyListenerBlock audioSystemListenerBlock;
@property (nonatomic, copy, nullable) AudioObjectPropertyListenerBlock audioDeviceListenerBlock;

@property (nonatomic, strong) NSMutableArray<id> *workspaceObservers;
@property (nonatomic, assign) BOOL observingRunningApps;
@property (nonatomic, strong, nullable) id clockMonitor;
@property (nonatomic, strong, nullable) NSTimer *permissionTimer;
@property (nonatomic, strong, nullable) NSDictionary *writtenState;
@property (nonatomic, assign) int eventTapNotifyToken;
@property (nonatomic, strong, nullable) dispatch_source_t liveSweepTimer;
@property (nonatomic, strong, nullable) dispatch_source_t sigintSource;
@property (nonatomic, strong, nullable) dispatch_source_t sigtermSource;
@end

// Opens the settings window in its own process. The background agent is the same app bundle, so
// double-clicking the app while the agent runs reaches the agent as a "reopen" event.
static void spawn_window_process() {
    NSString *exe = NSBundle.mainBundle.executablePath;
    if (exe.length == 0) return;
    signal(SIGCHLD, SIG_IGN);
    const char *path = exe.UTF8String;
    char *args[] = {const_cast<char *>(path), const_cast<char *>("gui"), nullptr};
    pid_t pid = 0;
    posix_spawn(&pid, path, nullptr, nullptr, args, environ);
}

static void *kRunningAppsContext = &kRunningAppsContext;

@implementation CleanOverrideDaemonController

- (instancetype)initWithConfig:(const DaemonConfig &)cfg {
    self = [super init];
    if (!self) return nil;

    _hideMenubar = cfg.hide_menubar ? YES : NO;
    _autoHideLiveActivity = cfg.auto_hide_live_activity ? YES : NO;
    _clockPassthrough = cfg.clock_passthrough ? YES : NO;
    _nowPlayingProxy = cfg.now_playing_proxy ? YES : NO;
    _verbose = cfg.verbose ? YES : NO;

    NSMutableSet<NSString *> *excluded = [NSMutableSet set];
    for (const auto &s : cfg.excluded_bundles) {
        if (!s.empty()) {
            [excluded addObject:[NSString stringWithUTF8String:s.c_str()]];
        }
    }
    _excludedBundles = [excluded copy];

    NSMutableSet<NSString *> *allowed = [NSMutableSet set];
    for (const auto &s : cfg.allowed_bundles) {
        if (!s.empty()) {
            [allowed addObject:[NSString stringWithUTF8String:s.c_str()]];
        }
    }
    _extraAllowedBundles = [allowed copy];

    NSMutableArray<NSNumber *> *sysItems = [NSMutableArray arrayWithCapacity:64];
    for (NSInteger i = 0; i < 64; ++i) {
        [sysItems addObject:@(i)];
    }
    _systemItemsToKeep = [sysItems copy];
    _currentBundles = @[];
    _watchedAudioDevices = @[];
    _workspaceObservers = [NSMutableArray array];
    _eventTapNotifyToken = NOTIFY_TOKEN_INVALID;
    return self;
}

- (void)logInfo:(NSString *)msg {
    if (self.verbose) {
        fprintf(stderr, "[cleanoverride] %s\n", msg.UTF8String);
        fflush(stderr);
    }
}

- (void)logError:(NSString *)msg {
    fprintf(stderr, "[cleanoverride] error: %s\n", msg.UTF8String);
    fflush(stderr);
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    (void)sender; (void)flag;
    spawn_window_process();
    return NO;
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    self.running = YES;
    [self installSignalHandlers];

    if (self.hideMenubar || self.autoHideLiveActivity) {
        [self installWorkspaceObservers];
    }

    if (self.autoHideLiveActivity) {
        if (lib_accessibility_api().get_hidden && lib_accessibility_api().set_hidden) {
            [self sweepLiveActivitiesWithReason:@"startup"];
            [self installLiveActivityWatchers];
        } else {
            [self logError:@"libAccessibility private Live Activity API is unavailable on this macOS version."];
        }
    }

    if (self.hideMenubar) {
        if (menubar_framework_available()) {
            if (self.clockPassthrough) {
                [self installClockClickMonitor];
            }
            if (self.nowPlayingProxy) {
                [self installNowPlayingStatusItem];
            }
            [self applyRestrictionForce:YES];
        } else {
            [self logError:@"MenuBarClientCore is unavailable on this macOS version."];
        }
    }

    [self refreshPermissionState];
    self.permissionTimer = [NSTimer scheduledTimerWithTimeInterval:2.0
                                                            target:self
                                                          selector:@selector(refreshPermissionState)
                                                          userInfo:nil
                                                           repeats:YES];
    if (self.hideMenubar && ![self mayHideMenubar]) {
        [self logError:@"no Accessibility permission: keeping the menu bar icon so the clock still opens Notification Center. Run `cleanoverride grant`."];
    }

    if (self.verbose) {
        [self logInfo:[NSString stringWithFormat:@"daemon active (live_auto_hide=%d, hide_menubar=%d, clock_passthrough=%d, now_playing=%d, ax_trusted=%d)",
                       self.autoHideLiveActivity,
                       self.hideMenubar,
                       self.clockPassthrough,
                       self.nowPlayingProxy,
                       AXIsProcessTrusted()]];
    }
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    (void)notification;
    [self stop];
}

- (void)stop {
    if (!self.running) return;
    self.running = NO;
    self.generation += 1;
    self.temporarilyLifted = NO;
    self.replayingClockClick = NO;
    self.hasClickedClockFrame = NO;
    self.liftedForNowPlaying = NO;

    [self.permissionTimer invalidate];
    self.permissionTimer = nil;
    [[NSFileManager defaultManager] removeItemAtPath:agent_state_path() error:nil];

    [self cancelNowPlayingAudioTimers];
    [self removeAudioOutputListeners];

    if (self.nowPlayingWatchTimer) {
        dispatch_source_cancel(self.nowPlayingWatchTimer);
        self.nowPlayingWatchTimer = nil;
    }
    if (self.nowPlayingStatusItem) {
        [[NSStatusBar systemStatusBar] removeStatusItem:self.nowPlayingStatusItem];
        self.nowPlayingStatusItem = nil;
    }

    if (self.liveSweepTimer) {
        dispatch_source_cancel(self.liveSweepTimer);
        self.liveSweepTimer = nil;
    }
    if (self.eventTapNotifyToken != NOTIFY_TOKEN_INVALID) {
        notify_cancel(self.eventTapNotifyToken);
        self.eventTapNotifyToken = NOTIFY_TOKEN_INVALID;
    }
    if (self.clockMonitor) {
        [NSEvent removeMonitor:self.clockMonitor];
        self.clockMonitor = nil;
    }

    if (self.observingRunningApps) {
        [[NSWorkspace sharedWorkspace] removeObserver:self
                                           forKeyPath:@"runningApplications"
                                              context:kRunningAppsContext];
        self.observingRunningApps = NO;
    }

    NSNotificationCenter *ws = [NSWorkspace sharedWorkspace].notificationCenter;
    for (id obs in self.workspaceObservers) {
        [ws removeObserver:obs];
    }
    [self.workspaceObservers removeAllObjects];

    if (self.activeAssertion) {
        [self invalidateAssertion:self.activeAssertion];
        self.activeAssertion = nil;
    }
    self.currentBundles = @[];
    [self logInfo:@"daemon stopped cleanly; menu bar restriction released."];
}

- (void)installSignalHandlers {
    signal(SIGINT, SIG_IGN);
    signal(SIGTERM, SIG_IGN);

    __weak CleanOverrideDaemonController *weakSelf = self;
    auto makeHandler = ^dispatch_source_t(int sig) {
        dispatch_source_t src =
            dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, (uintptr_t)sig, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(src, ^{
            CleanOverrideDaemonController *strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf logInfo:[NSString stringWithFormat:@"received signal %d, shutting down...", sig]];
            [strongSelf stop];
            [NSApp terminate:nil];
        });
        dispatch_resume(src);
        return src;
    };

    self.sigintSource = makeHandler(SIGINT);
    self.sigtermSource = makeHandler(SIGTERM);
}

// MARK: - Stage 1 Auto-Hide Watchers

- (void)sweepLiveActivitiesWithReason:(NSString *)reason {
    const auto &api = lib_accessibility_api();
    if (!api.get_hidden || !api.set_hidden) return;

    NSDictionary<NSString *, NSString *> *clients = collect_detected_clients();
    NSUInteger hiddenNow = 0;

    for (NSString *clientID in clients) {
        CFStringRef cfID = (__bridge CFStringRef)clientID;
        if (!api.get_hidden(cfID)) {
            if (api.set_hidden(cfID, true)) {
                hiddenNow += 1;
                [self logInfo:[NSString stringWithFormat:@"auto-hid Live Activity for %@ (%@) [%@]",
                               clients[clientID], clientID, reason]];
            }
        }
    }

    NSString *selfID = NSBundle.mainBundle.bundleIdentifier;
    if (selfID.length > 0) {
        CFStringRef cfSelf = (__bridge CFStringRef)selfID;
        if (!api.get_hidden(cfSelf)) {
            if (api.set_hidden(cfSelf, true)) {
                hiddenNow += 1;
                [self logInfo:[NSString stringWithFormat:@"auto-hid Live Activity for self (%@)", selfID]];
            }
        }
    }

    if (hiddenNow == 0 && [reason isEqualToString:@"startup"]) {
        [self logInfo:[NSString stringWithFormat:@"all %lu detected Live Activity client(s) already hidden",
                       (unsigned long)clients.count]];
    }
}

- (void)scheduleDebouncedLiveSweep:(NSString *)reason {
    __weak CleanOverrideDaemonController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        CleanOverrideDaemonController *strongSelf = weakSelf;
        if (strongSelf && strongSelf.running) {
            [strongSelf sweepLiveActivitiesWithReason:reason];
        }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        CleanOverrideDaemonController *strongSelf = weakSelf;
        if (strongSelf && strongSelf.running) {
            [strongSelf sweepLiveActivitiesWithReason:reason];
        }
    });
}

- (void)installLiveActivityWatchers {
    __weak CleanOverrideDaemonController *weakSelf = self;
    int token = NOTIFY_TOKEN_INVALID;
    if (notify_register_dispatch("com.apple.coregraphics.eventTapAdded",
                                 &token,
                                 dispatch_get_main_queue(),
                                 ^(int t) {
                                     (void)t;
                                     CleanOverrideDaemonController *strongSelf = weakSelf;
                                     if (strongSelf && strongSelf.running) {
                                         [strongSelf scheduleDebouncedLiveSweep:@"eventTapAdded"];
                                     }
                                 }) == NOTIFY_STATUS_OK) {
        self.eventTapNotifyToken = token;
    }

    // Low-power coalesced fallback timer for apps using AX APIs without event taps.
    dispatch_source_t timer =
        dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)),
                              10 * NSEC_PER_SEC,
                              2 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer, ^{
        CleanOverrideDaemonController *strongSelf = weakSelf;
        if (strongSelf && strongSelf.running) {
            [strongSelf sweepLiveActivitiesWithReason:@"periodic"];
        }
    });
    dispatch_resume(timer);
    self.liveSweepTimer = timer;
}

// MARK: - Stage 2 MenuBarClientCore Restriction

- (NSArray<NSString *> *)buildAllowedBundleIdentifiers {
    NSMutableSet<NSString *> *ids = [NSMutableSet set];
    for (NSRunningApplication *app in [NSWorkspace sharedWorkspace].runningApplications) {
        NSString *bid = app.bundleIdentifier;
        if (bid.length > 0 && ![self.excludedBundles containsObject:bid]) {
            [ids addObject:bid];
        }
    }
    for (NSString *extra in self.extraAllowedBundles) {
        if (![self.excludedBundles containsObject:extra]) {
            [ids addObject:extra];
        }
    }
    NSString *selfID = NSBundle.mainBundle.bundleIdentifier;
    if (selfID.length > 0 && ![self.excludedBundles containsObject:selfID]) {
        [ids addObject:selfID];
    }
    return [ids.allObjects sortedArrayUsingSelector:@selector(compare:)];
}

- (void)invalidateAssertion:(id<CleanOverrideMBAssessmentModeAssertion>)assertion {
    if (!assertion) return;
    @try {
        [assertion invalidate];
    } @catch (NSException *ex) {
        [self logError:[NSString stringWithFormat:@"invalidate raised %@: %@", ex.name, ex.reason]];
    }
}

// Hiding the icon stops the clock from opening Notification Center, and only the click replay
// (which needs Accessibility) makes up for it. --no-clock-passthrough opts out of that.
- (BOOL)mayHideMenubar {
    return !self.clockPassthrough || AXIsProcessTrusted();
}

- (void)refreshPermissionState {
    if (!self.running) return;
    BOOL trusted = AXIsProcessTrusted() ? YES : NO;
    BOOL needs = self.hideMenubar && ![self mayHideMenubar];
    NSDictionary *state = @{ @"pid": @(getpid()), @"ax_trusted": @(trusted), @"needs_permission": @(needs) };
    if (![state isEqualToDictionary:self.writtenState]) {
        NSString *path = agent_state_path();
        [[NSFileManager defaultManager] createDirectoryAtPath:path.stringByDeletingLastPathComponent
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
        if ([state writeToFile:path atomically:YES]) self.writtenState = state;
    }
    // Apply once permission arrives, lift if it is taken away.
    if (self.hideMenubar && menubar_framework_available() && (needs ? self.activeAssertion != nil : self.activeAssertion == nil)) {
        [self applyRestrictionForce:YES];
    }
}

- (void)applyRestrictionForce:(BOOL)force {
    if (!self.running || !self.hideMenubar || self.temporarilyLifted) return;
    if (![self mayHideMenubar]) {
        self.generation += 1;
        if (self.activeAssertion) {
            [self invalidateAssertion:self.activeAssertion];
            self.activeAssertion = nil;
        }
        return;
    }

    NSArray<NSString *> *bundles = [self buildAllowedBundleIdentifiers];
    if (!force && self.activeAssertion != nil && [bundles isEqualToArray:self.currentBundles]) {
        return;
    }

    self.generation += 1;
    uint64_t expectedGen = self.generation;
    id<CleanOverrideMBAssessmentModeAssertion> previousAssertion = self.activeAssertion;

    Class configClass = NSClassFromString(kConfigClassName);
    Class assertionClass = NSClassFromString(kAssertionClassName);
    if (!configClass || !assertionClass) {
        [self logError:@"MenuBarClientCore classes not found."];
        return;
    }

    @try {
        id<CleanOverrideMBAssessmentModeConfiguration> config =
            [(id<CleanOverrideMBAssessmentModeConfiguration>)[configClass alloc]
                initWithAllowedSystemItems:[self.systemItemsToKeep copy]
                  allowedBundleIdentifiers:[bundles copy]];
        id<CleanOverrideMBAssessmentModeAssertion> assertion = [[assertionClass alloc] init];
        if (!config || !assertion) {
            [self logError:@"failed to allocate MenuBarClientCore assertion objects."];
            return;
        }

        __weak CleanOverrideDaemonController *weakSelf = self;
        [assertion activateWithConfiguration:config
                           completionHandler:^(NSError * _Nullable error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                CleanOverrideDaemonController *strongSelf = weakSelf;
                if (!strongSelf || !strongSelf.running || strongSelf.temporarilyLifted ||
                    strongSelf.generation != expectedGen) {
                    if (!error) {
                        @try {
                            [assertion invalidate];
                        } @catch (NSException *) {
                        }
                    }
                    return;
                }

                if (error) {
                    [strongSelf logError:[NSString stringWithFormat:@"MenuBarClientCore activation failed: %@",
                                          error.localizedDescription]];
                    return;
                }

                strongSelf.activeAssertion = assertion;
                strongSelf.currentBundles = bundles;
                if (previousAssertion && previousAssertion != assertion) {
                    [strongSelf invalidateAssertion:previousAssertion];
                }
                [strongSelf logInfo:[NSString stringWithFormat:@"menu bar restriction updated (%lu allowed bundles, %lu excluded)",
                                     (unsigned long)bundles.count,
                                     (unsigned long)strongSelf.excludedBundles.count]];
            });
        }];
    } @catch (NSException *ex) {
        [self logError:[NSString stringWithFormat:@"MenuBarClientCore exception %@: %@", ex.name, ex.reason]];
    }
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
    if (context != kRunningAppsContext) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    __weak CleanOverrideDaemonController *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        [weakSelf applyRestrictionForce:NO];
    });
}

- (void)installWorkspaceObservers {
    // The launch and quit notifications below are not posted for menu-bar-only (LSUIElement)
    // apps. Observing runningApplications catches those too, so their icons get allowed.
    [[NSWorkspace sharedWorkspace] addObserver:self
                                    forKeyPath:@"runningApplications"
                                       options:0
                                       context:kRunningAppsContext];
    self.observingRunningApps = YES;

    NSNotificationCenter *ws = [NSWorkspace sharedWorkspace].notificationCenter;
    __weak CleanOverrideDaemonController *weakSelf = self;

    NSArray<NSNotificationName> *names = @[
        NSWorkspaceDidLaunchApplicationNotification,
        NSWorkspaceDidTerminateApplicationNotification,
        NSWorkspaceDidWakeNotification
    ];

    for (NSNotificationName name in names) {
        id obs = [ws addObserverForName:name
                                 object:nil
                                  queue:[NSOperationQueue mainQueue]
                             usingBlock:^(NSNotification *note) {
            CleanOverrideDaemonController *strongSelf = weakSelf;
            if (!strongSelf || !strongSelf.running) return;
            if (strongSelf.hideMenubar) {
                [strongSelf applyRestrictionForce:NO];
            }
            if (strongSelf.autoHideLiveActivity &&
                [note.name isEqualToString:NSWorkspaceDidLaunchApplicationNotification]) {
                [strongSelf scheduleDebouncedLiveSweep:@"appLaunch"];
            }
        }];
        [self.workspaceObservers addObject:obs];
    }
}

// MARK: - Stage 3 Clock Click → Notification Center Passthrough

- (void)installClockClickMonitor {
    if (self.clockMonitor) return;
    __weak CleanOverrideDaemonController *weakSelf = self;
    NSEventMask mask = NSEventMaskLeftMouseDown | NSEventMaskLeftMouseUp;
    self.clockMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:mask
                                                               handler:^(NSEvent *event) {
        dispatch_async(dispatch_get_main_queue(), ^{
            CleanOverrideDaemonController *strongSelf = weakSelf;
            if (strongSelf) {
                [strongSelf handleGlobalMouseEvent:event];
            }
        });
    }];
}

- (void)handleGlobalMouseEvent:(NSEvent *)event {
    if (!self.running || !self.hideMenubar || !self.activeAssertion || self.replayingClockClick) {
        return;
    }
    if (!AXIsProcessTrusted()) return;
    CGEventRef cgEvent = event.CGEvent;
    if (!cgEvent) return;
    CGPoint location = CGEventGetLocation(cgEvent);

    if (event.type == NSEventTypeLeftMouseDown) {
        NSEventModifierFlags blocked = NSEventModifierFlagCommand | NSEventModifierFlagControl;
        if ((event.modifierFlags & blocked) != 0) {
            self.hasClickedClockFrame = NO;
            return;
        }
        if (!point_in_any_menu_bar(location)) {
            self.hasClickedClockFrame = NO;
            return;
        }

        NSArray<NSValue *> *clocks = menu_bar_clock_frames();
        CGRect matched = CGRectZero;
        BOOL found = NO;
        for (NSValue *val in clocks) {
            CGRect r = CGRectZero;
            [val getValue:&r];
            if (point_on_clock(location, r)) {
                matched = r;
                found = YES;
                break;
            }
        }
        if (!found) {
            self.hasClickedClockFrame = NO;
            return;
        }

        if (is_notification_center_open()) {
            self.hasClickedClockFrame = NO;
            return;
        }

        self.clickedClockFrame = matched;
        self.hasClickedClockFrame = YES;
    } else if (event.type == NSEventTypeLeftMouseUp) {
        if (!self.hasClickedClockFrame) return;
        CGRect frame = self.clickedClockFrame;
        self.hasClickedClockFrame = NO;
        if (!point_on_clock(location, frame)) return;
        [self replayClockClickWithFrame:frame];
    }
}

- (void)replayClockClickWithFrame:(CGRect)clockFrame {
    if (self.replayingClockClick) return;
    self.replayingClockClick = YES;
    self.temporarilyLifted = YES;
    self.generation += 1;

    if (self.activeAssertion) {
        [self invalidateAssertion:self.activeAssertion];
        self.activeAssertion = nil;
    }

    CGPoint targetPoint = CGPointMake(CGRectGetMidX(clockFrame), CGRectGetMidY(clockFrame));
    CGEventRef probe = CGEventCreate(nullptr);
    if (probe) {
        CGPoint current = CGEventGetLocation(probe);
        CFRelease(probe);
        if (point_on_clock(current, clockFrame)) {
            targetPoint = current;
        }
    }

    __weak CleanOverrideDaemonController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(35 * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
        CleanOverrideDaemonController *strongSelf = weakSelf;
        if (!strongSelf) return;

        if (!is_notification_center_open()) {
            post_synthetic_left_click(targetPoint);
        }

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(45 * NSEC_PER_MSEC)),
                       dispatch_get_main_queue(), ^{
            CleanOverrideDaemonController *innerSelf = weakSelf;
            if (!innerSelf) return;
            innerSelf.temporarilyLifted = NO;
            innerSelf.replayingClockClick = NO;
            if (innerSelf.running && innerSelf.hideMenubar) {
                [innerSelf applyRestrictionForce:YES];
            }
        });
    });
}

// MARK: - Stage 4 Now Playing Menu Bar Proxy

- (void)installNowPlayingStatusItem {
    if (self.nowPlayingStatusItem) return;
    NSStatusItem *item =
        [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    NSStatusBarButton *button = item.button;
    if (button) {
        NSImage *img = [NSImage imageWithSystemSymbolName:@"play.circle"
                                 accessibilityDescription:@"Now Playing"];
        if (img) {
            NSImageSymbolConfiguration *cfg =
                [NSImageSymbolConfiguration configurationWithPointSize:14.0
                                                                weight:NSFontWeightRegular];
            img = [img imageWithSymbolConfiguration:cfg] ?: img;
            [img setTemplate:YES];
            button.image = img;
        } else {
            button.title = @"▶";
        }
        button.toolTip = @"Now Playing (CleanOverride)";
        button.target = self;
        button.action = @selector(handleNowPlayingButtonAction:);
        [button sendActionOn:(NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp)];
    }
    item.visible = is_any_audio_output_running();
    self.nowPlayingStatusItem = item;
    [self installAudioOutputListeners];
}

- (void)cancelNowPlayingShowTimer {
    if (self.nowPlayingShowDebounceTimer) {
        dispatch_source_cancel(self.nowPlayingShowDebounceTimer);
        self.nowPlayingShowDebounceTimer = nil;
    }
}

- (void)cancelNowPlayingHideTimer {
    if (self.nowPlayingHideDelayTimer) {
        dispatch_source_cancel(self.nowPlayingHideDelayTimer);
        self.nowPlayingHideDelayTimer = nil;
    }
}

- (void)cancelNowPlayingAudioTimers {
    [self cancelNowPlayingShowTimer];
    [self cancelNowPlayingHideTimer];
}

- (void)installAudioOutputListeners {
    if (self.audioSystemListenerBlock) return;
    __weak CleanOverrideDaemonController *weakSelf = self;

    self.audioDeviceListenerBlock = ^(UInt32 inNumberAddresses, const AudioObjectPropertyAddress *inAddresses) {
        (void)inNumberAddresses;
        (void)inAddresses;
        CleanOverrideDaemonController *strongSelf = weakSelf;
        if (strongSelf && strongSelf.running) {
            [strongSelf handleAudioOutputStateChanged];
        }
    };

    self.audioSystemListenerBlock = ^(UInt32 inNumberAddresses, const AudioObjectPropertyAddress *inAddresses) {
        (void)inNumberAddresses;
        (void)inAddresses;
        CleanOverrideDaemonController *strongSelf = weakSelf;
        if (strongSelf && strongSelf.running) {
            [strongSelf refreshAudioDeviceListeners];
            [strongSelf handleAudioOutputStateChanged];
        }
    };

    AudioObjectPropertyAddress devicesAddr = {
        kAudioHardwarePropertyDevices,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain,
    };
    AudioObjectPropertyAddress defaultOutAddr = {
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain,
    };
    AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject,
                                        &devicesAddr,
                                        dispatch_get_main_queue(),
                                        self.audioSystemListenerBlock);
    AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject,
                                        &defaultOutAddr,
                                        dispatch_get_main_queue(),
                                        self.audioSystemListenerBlock);

    [self refreshAudioDeviceListeners];
}

- (void)refreshAudioDeviceListeners {
    if (!self.audioDeviceListenerBlock) return;
    AudioObjectPropertyAddress runningAddr = {
        kAudioDevicePropertyDeviceIsRunningSomewhere,
        kAudioObjectPropertyScopeWildcard,
        kAudioObjectPropertyElementMain,
    };
    for (NSNumber *oldDev in self.watchedAudioDevices) {
        AudioObjectRemovePropertyListenerBlock(static_cast<AudioDeviceID>(oldDev.unsignedIntValue),
                                               &runningAddr,
                                               dispatch_get_main_queue(),
                                               self.audioDeviceListenerBlock);
    }

    NSArray<NSNumber *> *currentDevices = enumerate_audio_output_devices();
    for (NSNumber *dev in currentDevices) {
        AudioObjectAddPropertyListenerBlock(static_cast<AudioDeviceID>(dev.unsignedIntValue),
                                            &runningAddr,
                                            dispatch_get_main_queue(),
                                            self.audioDeviceListenerBlock);
    }
    self.watchedAudioDevices = currentDevices;
}

- (void)removeAudioOutputListeners {
    if (self.audioDeviceListenerBlock) {
        AudioObjectPropertyAddress runningAddr = {
            kAudioDevicePropertyDeviceIsRunningSomewhere,
            kAudioObjectPropertyScopeWildcard,
            kAudioObjectPropertyElementMain,
        };
        for (NSNumber *dev in self.watchedAudioDevices) {
            AudioObjectRemovePropertyListenerBlock(static_cast<AudioDeviceID>(dev.unsignedIntValue),
                                                   &runningAddr,
                                                   dispatch_get_main_queue(),
                                                   self.audioDeviceListenerBlock);
        }
        self.watchedAudioDevices = @[];
        self.audioDeviceListenerBlock = nil;
    }

    if (self.audioSystemListenerBlock) {
        AudioObjectPropertyAddress devicesAddr = {
            kAudioHardwarePropertyDevices,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain,
        };
        AudioObjectPropertyAddress defaultOutAddr = {
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain,
        };
        AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject,
                                               &devicesAddr,
                                               dispatch_get_main_queue(),
                                               self.audioSystemListenerBlock);
        AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject,
                                               &defaultOutAddr,
                                               dispatch_get_main_queue(),
                                               self.audioSystemListenerBlock);
        self.audioSystemListenerBlock = nil;
    }
}

- (void)handleAudioOutputStateChanged {
    if (!self.running || !self.nowPlayingStatusItem) return;

    BOOL running = is_any_audio_output_running();
    __weak CleanOverrideDaemonController *weakSelf = self;

    if (running) {
        [self cancelNowPlayingHideTimer];
        if (!self.nowPlayingStatusItem.visible && !self.nowPlayingShowDebounceTimer) {
            dispatch_source_t timer =
                dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
            dispatch_source_set_timer(timer,
                                      dispatch_time(DISPATCH_TIME_NOW, 600 * NSEC_PER_MSEC),
                                      DISPATCH_TIME_FOREVER,
                                      50 * NSEC_PER_MSEC);
            dispatch_source_set_event_handler(timer, ^{
                CleanOverrideDaemonController *strongSelf = weakSelf;
                if (!strongSelf) return;
                [strongSelf cancelNowPlayingShowTimer];
                if (strongSelf.running && strongSelf.nowPlayingStatusItem &&
                    is_any_audio_output_running()) {
                    strongSelf.nowPlayingStatusItem.visible = YES;
                    [strongSelf logInfo:@"audio output active; showing Now Playing icon"];
                }
            });
            dispatch_resume(timer);
            self.nowPlayingShowDebounceTimer = timer;
        }
    } else {
        [self cancelNowPlayingShowTimer];
        if (self.nowPlayingStatusItem.visible && !self.liftedForNowPlaying &&
            !self.nowPlayingHideDelayTimer) {
            dispatch_source_t timer =
                dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
            dispatch_source_set_timer(timer,
                                      dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)),
                                      DISPATCH_TIME_FOREVER,
                                      500 * NSEC_PER_MSEC);
            dispatch_source_set_event_handler(timer, ^{
                CleanOverrideDaemonController *strongSelf = weakSelf;
                if (!strongSelf) return;
                [strongSelf cancelNowPlayingHideTimer];
                if (strongSelf.running && strongSelf.nowPlayingStatusItem &&
                    !strongSelf.liftedForNowPlaying && !is_any_audio_output_running()) {
                    strongSelf.nowPlayingStatusItem.visible = NO;
                    [strongSelf logInfo:@"audio output idle; hiding Now Playing icon"];
                }
            });
            dispatch_resume(timer);
            self.nowPlayingHideDelayTimer = timer;
        }
    }
}

- (void)handleNowPlayingButtonAction:(id)sender {
    (void)sender;
    NSEvent *event = NSApp.currentEvent;
    BOOL isRightClick = event && (event.type == NSEventTypeRightMouseUp ||
                                  (event.modifierFlags & NSEventModifierFlagControl) != 0);
    if (isRightClick || !AXIsProcessTrusted()) {
        [self showNowPlayingFallbackMenu];
        return;
    }

    if (self.liftedForNowPlaying) {
        [self finishNowPlayingSessionWithReason:@"toggled"];
        return;
    }

    CGPoint clickPt = CGPointZero;
    CGEventRef probe = CGEventCreate(nullptr);
    if (probe) {
        clickPt = CGEventGetLocation(probe);
        CFRelease(probe);
    }
    [self beginNowPlayingPassthroughNearPoint:clickPt];
}

- (void)showNowPlayingFallbackMenu {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"CleanOverride Now Playing"];
    if (AXIsProcessTrusted()) {
        NSMenuItem *openItem =
            [[NSMenuItem alloc] initWithTitle:@"Open Now Playing"
                                       action:@selector(menuOpenNowPlaying:)
                                keyEquivalent:@""];
        openItem.target = self;
        [menu addItem:openItem];
    } else {
        NSMenuItem *grantItem =
            [[NSMenuItem alloc] initWithTitle:@"Grant Access for 1-Click Now Playing…"
                                       action:@selector(menuGrantAccess:)
                                keyEquivalent:@""];
        grantItem.target = self;
        [menu addItem:grantItem];
    }

    NSMenuItem *revealItem =
        [[NSMenuItem alloc] initWithTitle:@"Reveal Native Menu Bar (10s)"
                                   action:@selector(menuRevealNativeBarTemporarily:)
                            keyEquivalent:@""];
    revealItem.target = self;
    [menu addItem:revealItem];

    if (self.nowPlayingStatusItem) {
        self.nowPlayingStatusItem.menu = menu;
        [self.nowPlayingStatusItem.button performClick:nil];
        self.nowPlayingStatusItem.menu = nil;
    }
}

- (void)menuOpenNowPlaying:(id)sender {
    (void)sender;
    CGPoint clickPt = CGPointZero;
    CGEventRef probe = CGEventCreate(nullptr);
    if (probe) {
        clickPt = CGEventGetLocation(probe);
        CFRelease(probe);
    }
    [self beginNowPlayingPassthroughNearPoint:clickPt];
}

- (void)menuGrantAccess:(id)sender {
    (void)sender;
    open_permission_settings();
}

- (void)menuRevealNativeBarTemporarily:(id)sender {
    (void)sender;
    if (!self.running || !self.hideMenubar) return;
    [self cancelNowPlayingWatchTimer];
    self.nowPlayingSessionID += 1;
    uint64_t sid = self.nowPlayingSessionID;
    self.liftedForNowPlaying = YES;
    self.temporarilyLifted = YES;
    self.generation += 1;

    if (self.activeAssertion) {
        [self invalidateAssertion:self.activeAssertion];
        self.activeAssertion = nil;
    }
    [self logInfo:@"temporarily revealed native menu bar for 10s"];

    __weak CleanOverrideDaemonController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        CleanOverrideDaemonController *strongSelf = weakSelf;
        if (strongSelf && strongSelf.nowPlayingSessionID == sid) {
            [strongSelf finishNowPlayingSessionWithReason:@"reveal-timeout"];
        }
    });
}

- (void)cancelNowPlayingWatchTimer {
    if (self.nowPlayingWatchTimer) {
        dispatch_source_cancel(self.nowPlayingWatchTimer);
        self.nowPlayingWatchTimer = nil;
    }
}

- (void)finishNowPlayingSessionWithReason:(NSString *)reason {
    [self cancelNowPlayingWatchTimer];
    if (!self.liftedForNowPlaying) return;
    self.liftedForNowPlaying = NO;
    self.sawNowPlayingPopover = NO;
    self.triedNowPlayingFallbackClick = NO;
    self.hasNowPlayingTargetPoint = NO;
    self.temporarilyLifted = NO;
    [self logInfo:[NSString stringWithFormat:@"restoring menu bar hiding after Now Playing (%@)", reason]];
    if (self.running && self.hideMenubar) {
        [self applyRestrictionForce:YES];
    }
    [self handleAudioOutputStateChanged];
}

- (void)beginNowPlayingPassthroughNearPoint:(CGPoint)nearPoint {
    if (!self.running || !self.hideMenubar) return;
    [self cancelNowPlayingWatchTimer];

    self.nowPlayingSessionID += 1;
    uint64_t sid = self.nowPlayingSessionID;
    self.nowPlayingBaselineWindows = snapshot_popover_window_numbers();
    self.nowPlayingLiftStart = CFAbsoluteTimeGetCurrent();
    self.liftedForNowPlaying = YES;
    self.sawNowPlayingPopover = NO;
    self.triedNowPlayingFallbackClick = NO;
    self.hasNowPlayingTargetPoint = NO;
    self.temporarilyLifted = YES;
    self.generation += 1;

    if (self.activeAssertion) {
        [self invalidateAssertion:self.activeAssertion];
        self.activeAssertion = nil;
    }

    [self attemptOpenNowPlayingForSession:sid nearPoint:nearPoint attempt:0];
}

- (void)attemptOpenNowPlayingForSession:(uint64_t)sid
                              nearPoint:(CGPoint)nearPoint
                                attempt:(int)attempt {
    if (!self.running || !self.liftedForNowPlaying || self.nowPlayingSessionID != sid) return;

    int64_t delayMs = (attempt == 0) ? 55 : ((attempt == 1) ? 75 : 100);
    __weak CleanOverrideDaemonController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayMs * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        CleanOverrideDaemonController *strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.running || !strongSelf.liftedForNowPlaying ||
            strongSelf.nowPlayingSessionID != sid) {
            return;
        }

        NSArray<NSDictionary *> *matches =
            find_menubar_elements(@"com.apple.menuextra.now-playing", nil);
        BOOL usedFallback = NO;

        if (matches.count == 0 && attempt < 2) {
            [strongSelf attemptOpenNowPlayingForSession:sid
                                              nearPoint:nearPoint
                                                attempt:attempt + 1];
            return;
        }

        if (matches.count == 0) {
            matches = find_menubar_elements(@"com.apple.menuextra.controlcenter",
                                            @"com.apple.menuextra.controlcenter-");
            usedFallback = YES;
        }

        NSDictionary *chosen = pick_closest_match(matches, nearPoint);
        if (!chosen) {
            [strongSelf finishNowPlayingSessionWithReason:@"item-not-found"];
            return;
        }

        CGRect targetFrame = CGRectZero;
        [(NSValue *)chosen[@"frame"] getValue:&targetFrame];
        CGPoint center = CGPointMake(CGRectGetMidX(targetFrame), CGRectGetMidY(targetFrame));
        strongSelf.nowPlayingTargetPoint = center;
        strongSelf.hasNowPlayingTargetPoint = YES;

        AXUIElementRef targetEl = (__bridge AXUIElementRef)chosen[@"element"];
        AXError pressErr = AXUIElementPerformAction(targetEl, kAXPressAction);
        if (pressErr != kAXErrorSuccess) {
            strongSelf.triedNowPlayingFallbackClick = YES;
            post_synthetic_left_click(center);
        }

        [strongSelf logInfo:[NSString stringWithFormat:@"triggered %@ (AXPress=%d)",
                             usedFallback ? @"Control Center (fallback)" : @"Now Playing",
                             (int)pressErr]];
        [strongSelf startNowPlayingPopoverWatcherForSession:sid];
    });
}

- (void)startNowPlayingPopoverWatcherForSession:(uint64_t)sid {
    [self cancelNowPlayingWatchTimer];
    __weak CleanOverrideDaemonController *weakSelf = self;
    dispatch_source_t timer =
        dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_MSEC),
                              120 * NSEC_PER_MSEC,
                              25 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        CleanOverrideDaemonController *strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.running || !strongSelf.liftedForNowPlaying ||
            strongSelf.nowPlayingSessionID != sid) {
            if (strongSelf) [strongSelf cancelNowPlayingWatchTimer];
            return;
        }

        NSSet<NSNumber *> *current = snapshot_popover_window_numbers();
        BOOL hasNewPopover = NO;
        for (NSNumber *winNum in current) {
            if (![strongSelf.nowPlayingBaselineWindows containsObject:winNum]) {
                hasNewPopover = YES;
                break;
            }
        }

        CFTimeInterval elapsed = CFAbsoluteTimeGetCurrent() - strongSelf.nowPlayingLiftStart;
        if (hasNewPopover) {
            strongSelf.sawNowPlayingPopover = YES;
            if (elapsed > 600.0) {
                [strongSelf finishNowPlayingSessionWithReason:@"max-duration"];
            }
            return;
        }

        if (strongSelf.sawNowPlayingPopover) {
            [strongSelf finishNowPlayingSessionWithReason:@"popover-closed"];
            return;
        }

        if (!strongSelf.triedNowPlayingFallbackClick &&
            strongSelf.hasNowPlayingTargetPoint &&
            elapsed >= 0.35) {
            strongSelf.triedNowPlayingFallbackClick = YES;
            post_synthetic_left_click(strongSelf.nowPlayingTargetPoint);
            return;
        }

        if (elapsed >= 2.2) {
            [strongSelf finishNowPlayingSessionWithReason:@"no-popover-opened"];
        }
    });
    dispatch_resume(timer);
    self.nowPlayingWatchTimer = timer;
}

@end

// ---------------------------------------------------------------------------
// LaunchAgent & CLI Helpers
// ---------------------------------------------------------------------------

namespace {

static int run_subprocess(const std::vector<std::string> &args, bool quiet) {
    if (args.empty()) return -1;
    std::vector<char *> argv;
    argv.reserve(args.size() + 1);
    for (const auto &a : args) {
        argv.push_back(const_cast<char *>(a.c_str()));
    }
    argv.push_back(nullptr);

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    if (quiet) {
        posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    }

    pid_t pid = 0;
    int rc = posix_spawn(&pid, argv[0], &actions, nullptr, argv.data(), environ);
    posix_spawn_file_actions_destroy(&actions);
    if (rc != 0) return -1;

    int status = 0;
    if (waitpid(pid, &status, 0) < 0) return -1;
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    return -1;
}

static NSString *launchagent_plist_path() {
    NSString *home = NSHomeDirectory();
    return [home stringByAppendingPathComponent:
            [NSString stringWithFormat:@"Library/LaunchAgents/%s.plist", kAgentLabel]];
}

static NSString *launchagent_log_path() {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/CleanOverride.log"];
}

static BOOL launchagent_is_installed() {
    return [[NSFileManager defaultManager] fileExistsAtPath:launchagent_plist_path()];
}

static BOOL launchagent_is_loaded() {
    NSString *target = [NSString stringWithFormat:@"gui/%u/%s", getuid(), kAgentLabel];
    return run_subprocess({"/bin/launchctl", "print", target.UTF8String}, true) == 0;
}

static NSString *xml_escape(NSString *input) {
    NSMutableString *out = [input mutableCopy];
    [out replaceOccurrencesOfString:@"&" withString:@"&amp;" options:0 range:NSMakeRange(0, out.length)];
    [out replaceOccurrencesOfString:@"<" withString:@"&lt;" options:0 range:NSMakeRange(0, out.length)];
    [out replaceOccurrencesOfString:@">" withString:@"&gt;" options:0 range:NSMakeRange(0, out.length)];
    [out replaceOccurrencesOfString:@"\"" withString:@"&quot;" options:0 range:NSMakeRange(0, out.length)];
    [out replaceOccurrencesOfString:@"'" withString:@"&apos;" options:0 range:NSMakeRange(0, out.length)];
    return out;
}

static NSString *render_launchagent_plist(NSString *execPath,
                                          const std::vector<std::string> &daemonArgs,
                                          NSString *logFile) {
    NSMutableString *programArgs = [NSMutableString string];
    [programArgs appendFormat:@"        <string>%@</string>\n", xml_escape(execPath)];
    [programArgs appendString:@"        <string>daemon</string>\n"];
    for (const auto &arg : daemonArgs) {
        NSString *nsArg = [NSString stringWithUTF8String:arg.c_str()];
        [programArgs appendFormat:@"        <string>%@</string>\n", xml_escape(nsArg)];
    }

    return [NSString stringWithFormat:
        @"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        @"<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
        @"<plist version=\"1.0\">\n"
        @"<dict>\n"
        @"    <key>Label</key>\n"
        @"    <string>%s</string>\n"
        @"    <key>ProgramArguments</key>\n"
        @"    <array>\n"
        @"%@    </array>\n"
        @"    <key>LimitLoadToSessionType</key>\n"
        @"    <array>\n"
        @"        <string>Aqua</string>\n"
        @"    </array>\n"
        @"    <key>RunAtLoad</key>\n"
        @"    <true/>\n"
        @"    <key>KeepAlive</key>\n"
        @"    <dict>\n"
        @"        <key>SuccessfulExit</key>\n"
        @"        <false/>\n"
        @"    </dict>\n"
        @"    <key>StandardErrorPath</key>\n"
        @"    <string>%@</string>\n"
        @"    <key>StandardOutPath</key>\n"
        @"    <string>%@</string>\n"
        @"</dict>\n"
        @"</plist>\n",
        kAgentLabel, programArgs, xml_escape(logFile), xml_escape(logFile)];
}

static NSString *resolve_install_executable() {
    NSArray<NSString *> *candidates = @[
        @"/Applications/CleanOverride.app/Contents/MacOS/cleanoverride",
        [NSHomeDirectory() stringByAppendingPathComponent:@"Applications/CleanOverride.app/Contents/MacOS/cleanoverride"]
    ];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in candidates) {
        if ([fm isExecutableFileAtPath:path]) {
            return path;
        }
    }
    NSString *exe = NSBundle.mainBundle.executablePath;
    if (exe.length > 0) {
        return [exe stringByResolvingSymlinksInPath];
    }
    return nil;
}

static bool install_launchagent(NSString *execPath, const std::vector<std::string> &daemonArgs, NSString **outPlist) {
    NSString *plist = launchagent_plist_path();
    NSString *log = launchagent_log_path();
    NSFileManager *fm = [NSFileManager defaultManager];

    NSError *err = nil;
    [fm createDirectoryAtPath:[plist stringByDeletingLastPathComponent]
  withIntermediateDirectories:YES
                   attributes:nil
                        error:&err];
    if (err) {
        fprintf(stderr, "error: failed to create LaunchAgents dir: %s\n", err.localizedDescription.UTF8String);
        return false;
    }
    [fm createDirectoryAtPath:[log stringByDeletingLastPathComponent]
  withIntermediateDirectories:YES
                   attributes:nil
                        error:nil];

    NSString *content = render_launchagent_plist(execPath, daemonArgs, log);
    NSString *tmp = [plist stringByAppendingString:@".tmp"];
    if (![content writeToFile:tmp atomically:YES encoding:NSUTF8StringEncoding error:&err]) {
        fprintf(stderr, "error: failed to write %s: %s\n", tmp.UTF8String, err.localizedDescription.UTF8String);
        return false;
    }
    [fm removeItemAtPath:plist error:nil];
    if (![fm moveItemAtPath:tmp toPath:plist error:&err]) {
        fprintf(stderr, "error: failed to install %s: %s\n", plist.UTF8String, err.localizedDescription.UTF8String);
        return false;
    }

    uid_t uid = getuid();
    std::string domain = "gui/" + std::to_string(uid);
    std::string service = domain + "/" + kAgentLabel;

    run_subprocess({"/bin/launchctl", "bootout", service}, true);
    int rc = run_subprocess({"/bin/launchctl", "bootstrap", domain, plist.UTF8String}, false);
    if (rc != 0) {
        fprintf(stderr, "error: launchctl bootstrap failed with status %d (plist written to %s)\n",
                rc, plist.UTF8String);
        return false;
    }
    if (outPlist) *outPlist = plist;
    return true;
}

static bool uninstall_launchagent(NSString **removedPlist) {
    NSString *plist = launchagent_plist_path();
    std::string service = "gui/" + std::to_string(getuid()) + "/" + kAgentLabel;
    run_subprocess({"/bin/launchctl", "bootout", service}, true);

    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:plist]) {
        NSError *err = nil;
        if (![fm removeItemAtPath:plist error:&err]) {
            fprintf(stderr, "error: failed to remove %s: %s\n", plist.UTF8String, err.localizedDescription.UTF8String);
            return false;
        }
        if (removedPlist) *removedPlist = plist;
    } else {
        if (removedPlist) *removedPlist = nil;
    }
    return true;
}

static std::string json_escape(const std::string &s) {
    std::string out = "\"";
    for (unsigned char c : s) {
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    char buf[8];
                    snprintf(buf, sizeof(buf), "\\u%04x", c);
                    out += buf;
                } else {
                    out.push_back(static_cast<char>(c));
                }
        }
    }
    out.push_back('"');
    return out;
}

static int verify_persisted_hidden(const char *client_id) {
    NSString *exe = NSBundle.mainBundle.executablePath;
    if (!exe) return -1;
    int rc = run_subprocess({exe.UTF8String, "--_verify-hidden", client_id}, true);
    if (rc == 0) return 1;
    if (rc == 10) return 0;
    return -1;
}

static void print_cfprefsd_denied_hint() {
    fprintf(stderr,
            "error: macOS System Policy (cfprefsd) rejected writing com.apple.universalaccess.\n"
            "  This usually happens when running inside an IDE/terminal without App Data / Full Disk Access.\n"
            "  Fix: run from Terminal.app, or install `/Applications/CleanOverride.app` via `./cleanoverride.sh enable`.\n");
}

static int cmd_set_live_activity(const std::vector<std::string> &clients, bool hidden, bool quiet_if_empty) {
    const auto &api = lib_accessibility_api();
    if (!api.get_hidden || !api.set_hidden) {
        fprintf(stderr, "error: libAccessibility private Live Activity API is unavailable on this macOS version.\n");
        return 1;
    }

    const char *verb = hidden ? "Hidden" : "Shown";
    bool had_failure = false;
    struct Mutated { std::string id; std::string name; };
    std::vector<Mutated> mutated;

    if (clients.empty()) {
        NSDictionary<NSString *, NSString *> *detected = collect_detected_clients();
        if (detected.count == 0) {
            if (!quiet_if_empty) {
                printf("No Protection Override clients detected.\n");
            }
            return 0;
        }
        NSArray<NSString *> *sorted = [detected.allKeys sortedArrayUsingSelector:@selector(compare:)];
        for (NSString *clientID in sorted) {
            CFStringRef cfID = (__bridge CFStringRef)clientID;
            if ((bool)api.get_hidden(cfID) == hidden) {
                continue;
            }
            if (api.set_hidden(cfID, hidden)) {
                mutated.push_back({clientID.UTF8String, detected[clientID].UTF8String});
            } else {
                had_failure = true;
                fprintf(stderr, "  error: failed to update %s (%s)\n",
                        detected[clientID].UTF8String, clientID.UTF8String);
            }
        }
        if (mutated.empty() && !had_failure) {
            if (!quiet_if_empty) {
                printf("All %lu detected client(s) already %s.\n",
                       (unsigned long)detected.count, hidden ? "hidden" : "visible");
            }
            return 0;
        }
    } else {
        for (const auto &id : clients) {
            NSString *nsID = [NSString stringWithUTF8String:id.c_str()];
            CFStringRef cfID = (__bridge CFStringRef)nsID;
            if ((bool)api.get_hidden(cfID) == hidden) {
                printf("  Unchanged: %s (already %s)\n", id.c_str(), hidden ? "hidden" : "visible");
                continue;
            }
            if (api.set_hidden(cfID, hidden)) {
                mutated.push_back({id, ""});
            } else {
                had_failure = true;
                fprintf(stderr, "  error: failed to update %s\n", id.c_str());
            }
        }
    }

    if (!mutated.empty()) {
        int persisted = verify_persisted_hidden(mutated[0].id.c_str());
        if (persisted == (hidden ? 0 : 1)) {
            print_cfprefsd_denied_hint();
            return 1;
        }
    }

    for (const auto &m : mutated) {
        if (!m.name.empty()) {
            printf("  %s: %s (%s)\n", verb, m.name.c_str(), m.id.c_str());
        } else {
            printf("  %s: %s\n", verb, m.id.c_str());
        }
    }

    return had_failure ? 1 : 0;
}

static int cmd_status(bool json) {
    NSString *macosVer = [NSProcessInfo processInfo].operatingSystemVersionString ?: @"unknown";
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    const auto &api = lib_accessibility_api();
    bool liveAPI = (api.get_hidden != nullptr && api.set_hidden != nullptr);
    bool menubarAPI = menubar_framework_available() ? true : false;
    NSDictionary *agentState = read_agent_state();
    bool axKnown = agentState != nil;
    bool axTrusted = [agentState[@"ax_trusted"] boolValue];
    bool agentInstalled = launchagent_is_installed() ? true : false;
    bool agentLoaded = launchagent_is_loaded() ? true : false;

    NSDictionary<NSString *, NSString *> *clients = collect_detected_clients();
    NSArray<NSString *> *sortedIDs = [clients.allKeys
        sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            NSComparisonResult cmp = [clients[a] localizedCaseInsensitiveCompare:clients[b]];
            if (cmp != NSOrderedSame) return cmp;
            return [a compare:b];
        }];

    if (json) {
        std::string items;
        for (NSUInteger i = 0; i < sortedIDs.count; ++i) {
            NSString *cid = sortedIDs[i];
            NSString *name = clients[cid] ?: cid;
            bool hidden = api.get_hidden ? api.get_hidden((__bridge CFStringRef)cid) : false;
            if (i > 0) items += ",";
            items += "{\"id\":" + json_escape(cid.UTF8String) +
                     ",\"display_name\":" + json_escape(name.UTF8String) +
                     ",\"hidden\":" + (hidden ? "true" : "false") + "}";
        }
        printf("{\"version\":%s,\"macos\":%s,\"bundle_id\":%s,\"live_activity_api\":%s,"
               "\"menubar_api\":%s,\"ax_trusted\":%s,\"launchagent_installed\":%s,"
               "\"launchagent_running\":%s,\"clients\":[%s]}\n",
               json_escape(kVersion).c_str(),
               json_escape(macosVer.UTF8String).c_str(),
               json_escape(bundleID.UTF8String).c_str(),
               liveAPI ? "true" : "false",
               menubarAPI ? "true" : "false",
               !axKnown ? "null" : (axTrusted ? "true" : "false"),
               agentInstalled ? "true" : "false",
               agentLoaded ? "true" : "false",
               items.c_str());
        return 0;
    }

    printf("CleanOverride %s\n", kVersion);
    printf("  macOS:                %s\n", macosVer.UTF8String);
    printf("  Bundle ID:            %s\n", bundleID.length > 0 ? bundleID.UTF8String : "(none)");
    printf("  Live Activity API:    %s\n", liveAPI ? "available" : "unavailable");
    printf("  MenuBarClientCore:    %s\n", menubarAPI ? "available" : "unavailable");
    const char *axText = "unknown (the agent is not running)";
    if (axKnown && axTrusted) {
        axText = "granted";
    } else if (axKnown) {
        axText = [agentState[@"needs_permission"] boolValue]
            ? "not granted: the menu bar icon stays visible (run `cleanoverride grant`)"
            : "not granted";
    }
    printf("  Agent Accessibility:  %s\n", axText);
    printf("  LaunchAgent:          %s (%s)\n\n",
           agentInstalled ? "installed" : "not installed",
           agentLoaded ? "running" : "stopped");

    if (sortedIDs.count == 0) {
        printf("Detected Protection Override clients: none\n");
    } else {
        NSUInteger hiddenCount = 0;
        for (NSString *cid in sortedIDs) {
            if (api.get_hidden && api.get_hidden((__bridge CFStringRef)cid)) {
                hiddenCount += 1;
            }
        }
        printf("Detected Protection Override clients (%lu/%lu hidden):\n",
               (unsigned long)hiddenCount, (unsigned long)sortedIDs.count);
        for (NSString *cid in sortedIDs) {
            bool hidden = api.get_hidden ? api.get_hidden((__bridge CFStringRef)cid) : false;
            printf("  [%s] %-24s (%s)\n",
                   hidden ? "HIDDEN " : "VISIBLE",
                   (clients[cid] ?: cid).UTF8String,
                   cid.UTF8String);
        }
    }
    return 0;
}

static bool parse_daemon_flags(const std::vector<std::string> &args, DaemonConfig &cfg) {
    for (size_t i = 0; i < args.size(); ++i) {
        const std::string &a = args[i];
        if (a == "--now-playing") {
            cfg.now_playing_proxy = true;
        } else if (a == "--live-only") {
            cfg.hide_menubar = false;
            cfg.auto_hide_live_activity = true;
        } else if (a == "--menubar-only") {
            cfg.hide_menubar = true;
            cfg.auto_hide_live_activity = false;
        } else if (a == "--no-clock-passthrough") {
            cfg.clock_passthrough = false;
        } else if (a == "--verbose" || a == "-v") {
            cfg.verbose = true;
        } else if (a == "--exclude") {
            if (i + 1 >= args.size()) {
                fprintf(stderr, "error: --exclude requires a bundle identifier\n");
                return false;
            }
            const std::string &val = args[++i];
            if (std::find(cfg.excluded_bundles.begin(), cfg.excluded_bundles.end(), val) ==
                cfg.excluded_bundles.end()) {
                cfg.excluded_bundles.push_back(val);
            }
        } else if (a == "--allow") {
            if (i + 1 >= args.size()) {
                fprintf(stderr, "error: --allow requires a bundle identifier\n");
                return false;
            }
            const std::string &val = args[++i];
            if (std::find(cfg.allowed_bundles.begin(), cfg.allowed_bundles.end(), val) ==
                cfg.allowed_bundles.end()) {
                cfg.allowed_bundles.push_back(val);
            }
        } else {
            fprintf(stderr, "error: unknown daemon option: %s\n", a.c_str());
            return false;
        }
    }
    return true;
}

static void print_usage() {
    printf(
        "CleanOverride %s — Hide macOS 27.3+ Live Activities and fallback menu bar icon\n\n"
        "USAGE:\n"
        "    cleanoverride <COMMAND> [OPTIONS]\n\n"
        "COMMANDS:\n"
        "    enable [DAEMON_OPTS]      Enable: install & start LaunchAgent and hide Live Activities\n"
        "    disable                   Disable: stop & remove LaunchAgent and restore Live Activities\n"
        "    status [--json]           Show macOS API status, LaunchAgent state, and detected apps\n"
        "    hide [CLIENT_ID ...]      Hide Live Activity for all detected apps (or specified IDs)\n"
        "    show [CLIENT_ID ...]      Restore Live Activity for all detected apps (or specified IDs)\n"
        "    daemon [OPTIONS]          Run invisible background agent (auto-hide + menu bar hider)\n"
        "    grant                     Open System Settings to allow CleanOverride (needed to hide the icon)\n"
        "    install [DAEMON_OPTS]     Install and start LaunchAgent (~/Library/LaunchAgents/%s.plist)\n"
        "    uninstall                 Stop and remove LaunchAgent\n\n"
        "DAEMON OPTIONS:\n"
        "    --now-playing             Show a Now Playing play icon to open Apple's native music popover\n"
        "    --live-only               Only auto-hide Live Activities (do not hide menu bar icon)\n"
        "    --menubar-only            Only hide fallback menu bar icon (do not auto-hide new Live Activities)\n"
        "    --exclude <BUNDLE_ID>     Hide an additional menu bar bundle ID (repeatable)\n"
        "    --allow <BUNDLE_ID>       Force-keep a background helper's menu bar icon (repeatable)\n"
        "    --no-clock-passthrough    Hide the icon without permission (the clock stops opening Notification Center)\n"
        "    --verbose                 Print daemon events to stderr\n",
        kVersion, kAgentLabel);
}

} // namespace

// ---------------------------------------------------------------------------
// Settings window: a simple on/off switch for people who do not use the Terminal.
// ---------------------------------------------------------------------------
static NSString *const kGuideURL = @"https://guruhat.com/guides/hide-macos-27-3-menu-bar-icon/";

@interface AboutLinkTarget : NSObject
+ (instancetype)shared;
- (void)openDonation:(id)sender;
- (void)showAbout:(id)sender;
@end

@interface CleanOverrideWindowController : NSObject <NSApplicationDelegate, NSWindowDelegate>
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) NSSwitch *toggle;
@property (nonatomic, strong) NSTextField *statusTitle;
@property (nonatomic, strong) NSTextField *statusDetail;
@property (nonatomic, strong) NSTextField *note;
@property (nonatomic, strong) NSView *dot;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, strong) NSButton *installButton;
@property (nonatomic, strong) NSButton *allowButton;
@property (nonatomic, assign) BOOL busy;
@end

static NSTextField *make_label(NSString *text, CGFloat size, NSFontWeight weight, NSColor *color, NSRect frame) {
    NSTextField *l = [NSTextField wrappingLabelWithString:text];
    l.font = [NSFont systemFontOfSize:size weight:weight];
    l.textColor = color;
    l.frame = frame;
    return l;
}

@implementation CleanOverrideWindowController

- (void)applicationDidFinishLaunching:(NSNotification *)n {
    (void)n;
    NSRect frame = NSMakeRect(0, 0, 460, 440);
    self.window = [[NSWindow alloc] initWithContentRect:frame
        styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable)
        backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"CleanOverride";
    self.window.delegate = self;
    self.window.releasedWhenClosed = NO;
    NSView *v = self.window.contentView;

    NSImageView *icon = [[NSImageView alloc] initWithFrame:NSMakeRect(32, 352, 64, 64)];
    icon.image = NSApp.applicationIconImage;
    [v addSubview:icon];
    [v addSubview:make_label(@"CleanOverride", 24, NSFontWeightBold, NSColor.labelColor, NSMakeRect(108, 382, 280, 30))];
    [v addSubview:make_label(@"Hide the blue pill that macOS 27.3 adds to your menu bar.", 13,
        NSFontWeightRegular, NSColor.secondaryLabelColor, NSMakeRect(108, 350, 280, 34))];

    NSBox *card = [[NSBox alloc] initWithFrame:NSMakeRect(32, 214, 396, 106)];
    card.boxType = NSBoxCustom;
    card.cornerRadius = 14;
    card.borderWidth = 1;
    card.borderColor = NSColor.separatorColor;
    card.fillColor = NSColor.controlBackgroundColor;
    card.titlePosition = NSNoTitle;
    card.contentViewMargins = NSZeroSize;
    [v addSubview:card];

    self.dot = [[NSView alloc] initWithFrame:NSMakeRect(22, 72, 14, 14)];
    self.dot.wantsLayer = YES;
    self.dot.layer.cornerRadius = 7;
    [card.contentView addSubview:self.dot];
    self.statusTitle = make_label(@"", 17, NSFontWeightSemibold, NSColor.labelColor, NSMakeRect(44, 66, 250, 24));
    [card.contentView addSubview:self.statusTitle];
    self.statusDetail = make_label(@"", 12, NSFontWeightRegular, NSColor.secondaryLabelColor, NSMakeRect(22, 14, 350, 44));
    [card.contentView addSubview:self.statusDetail];

    self.toggle = [[NSSwitch alloc] initWithFrame:NSMakeRect(324, 62, 50, 28)];
    self.toggle.target = self;
    self.toggle.action = @selector(toggled:);
    [card.contentView addSubview:self.toggle];

    self.note = make_label(@"", 12, NSFontWeightRegular, NSColor.secondaryLabelColor, NSMakeRect(32, 126, 396, 70));
    [v addSubview:self.note];

    NSButton *info = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"info" accessibilityDescription:@"About CleanOverride"]
        target:[AboutLinkTarget shared] action:@selector(showAbout:)];
    info.frame = NSMakeRect(396, 384, 32, 28);
    info.bezelStyle = NSBezelStyleRounded;
    info.toolTip = @"About CleanOverride";
    [v addSubview:info];
    self.installButton = [NSButton buttonWithTitle:@"Install in Applications" target:self action:@selector(installInApplications:)];
    self.installButton.frame = NSMakeRect(28, 100, 190, 30);
    self.installButton.bezelStyle = NSBezelStyleRounded;
    self.installButton.keyEquivalent = @"\r";
    [v addSubview:self.installButton];
    self.allowButton = [NSButton buttonWithTitle:@"Allow CleanOverride…" target:self action:@selector(allowAccess:)];
    self.allowButton.frame = self.installButton.frame;
    self.allowButton.bezelStyle = NSBezelStyleRounded;
    self.allowButton.hidden = YES;
    [v addSubview:self.allowButton];
    NSButton *guide = [NSButton buttonWithTitle:@"How it works" target:self action:@selector(openGuide:)];
    guide.frame = NSMakeRect(28, 64, 130, 28);
    [v addSubview:guide];
    [v addSubview:make_label([NSString stringWithFormat:@"Version %s · Free and open source", kVersion], 11,
        NSFontWeightRegular, NSColor.tertiaryLabelColor, NSMakeRect(32, 20, 396, 16))];

    [self refresh];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:2.0 target:self selector:@selector(refresh) userInfo:nil repeats:YES];
    [self.window center];
    [NSApp activateIgnoringOtherApps:YES];
    [self.window makeKeyAndOrderFront:nil];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app { (void)app; return YES; }

- (BOOL)isInstalledLocation {
    NSString *p = NSBundle.mainBundle.bundlePath;
    return [p hasPrefix:@"/Applications/"] || [p hasPrefix:[NSHomeDirectory() stringByAppendingPathComponent:@"Applications/"]];
}

- (void)refresh {
    if (self.busy) return;
    const auto &api = lib_accessibility_api();
    BOOL apiOK = (api.get_hidden != nullptr && api.set_hidden != nullptr);
    BOOL on = launchagent_is_installed() && launchagent_is_loaded();
    self.toggle.state = on ? NSControlStateValueOn : NSControlStateValueOff;
    self.toggle.enabled = apiOK;
    NSString *detail = nil;
    NSString *note = @"Turn it on and the pill stays hidden, even after you restart your Mac. Turn it off and everything goes back to normal. Your apps keep all their permissions either way.";
    if (!apiOK) {
        self.statusTitle.stringValue = @"Not available on this Mac";
        self.dot.layer.backgroundColor = NSColor.systemGrayColor.CGColor;
        detail = @"CleanOverride needs macOS 27.3 or later.";
    } else if (on && agent_needs_permission()) {
        self.statusTitle.stringValue = @"Permission needed";
        self.dot.layer.backgroundColor = NSColor.systemOrangeColor.CGColor;
        detail = @"The extra menu bar icon stays until you allow CleanOverride, so your clock keeps working.";
        note = @"Click Allow CleanOverride, then add it with the + button under System & App Protection Override. If it is already listed, remove it and add it again.";
    } else if (on) {
        self.statusTitle.stringValue = @"The pill is hidden";
        self.dot.layer.backgroundColor = NSColor.systemGreenColor.CGColor;
        NSUInteger n = collect_detected_clients().count;
        detail = [NSString stringWithFormat:@"CleanOverride is running in the background. %lu app%@ detected with this permission.",
                  (unsigned long)n, n == 1 ? @"" : @"s"];
    } else {
        self.statusTitle.stringValue = @"The pill is showing";
        self.dot.layer.backgroundColor = NSColor.systemOrangeColor.CGColor;
        detail = @"Turn the switch on to hide the blue pill and the extra menu bar icon.";
    }
    if (![self isInstalledLocation]) {
        note = @"First install CleanOverride in your Applications folder. It will reopen from there, ready to use.";
        self.toggle.enabled = NO;
    }
    self.installButton.hidden = [self isInstalledLocation];
    self.allowButton.hidden = !([self isInstalledLocation] && on && agent_needs_permission());
    BOOL buttonRow = !self.installButton.hidden || !self.allowButton.hidden;
    self.note.frame = NSMakeRect(32, buttonRow ? 140 : 126, 396, buttonRow ? 60 : 70);
    self.statusDetail.stringValue = detail;
    self.note.stringValue = note;
}

- (void)toggled:(NSSwitch *)sender {
    BOOL wantOn = sender.state == NSControlStateValueOn;
    self.busy = YES;
    self.toggle.enabled = NO;
    self.statusTitle.stringValue = wantOn ? @"Hiding…" : @"Restoring…";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        int rc = 0;
        if (wantOn) {
            NSString *exec = resolve_install_executable();
            NSString *plist = nil;
            if (!exec || !install_launchagent(exec, {}, &plist)) rc = 1;
            else cmd_set_live_activity({}, true, true);
        } else {
            NSString *removed = nil;
            if (!uninstall_launchagent(&removed)) rc = 1;
            cmd_set_live_activity({}, false, true);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.busy = NO;
            [self refresh];
            if (rc != 0) {
                NSAlert *a = [NSAlert new];
                a.messageText = @"Something went wrong";
                a.informativeText = @"CleanOverride could not change this setting. Try again, or restart your Mac and open the app once more.";
                [a runModal];
            }
        });
    });
}

- (void)installInApplications:(id)sender {
    (void)sender;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dest = @"/Applications/CleanOverride.app";
    NSError *err = nil;
    if ([fm fileExistsAtPath:dest]) [fm removeItemAtPath:dest error:&err];
    if (![fm copyItemAtPath:NSBundle.mainBundle.bundlePath toPath:dest error:&err]) {
        NSAlert *a = [NSAlert new];
        a.messageText = @"Could not install in Applications";
        a.informativeText = @"Drag CleanOverride into your Applications folder yourself, then open it from there.";
        [a runModal];
        return;
    }
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:dest]];
    [NSApp terminate:nil];
}

- (void)allowAccess:(id)sender {
    (void)sender;
    open_permission_settings();
}

- (void)openGuide:(id)sender {
    (void)sender;
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:kGuideURL]];
}

@end

// About window, laid out like the other GuruHat apps: icon, name, version, tagline, support link.
static NSWindow *g_aboutWindow = nil;

static NSTextField *centered_label(NSString *text, CGFloat size, NSFontWeight weight, NSColor *color) {
    NSTextField *l = [NSTextField wrappingLabelWithString:text];
    l.font = [NSFont systemFontOfSize:size weight:weight];
    l.textColor = color;
    l.alignment = NSTextAlignmentCenter;
    l.preferredMaxLayoutWidth = 334;
    return l;
}

static void show_about_window() {
    if (g_aboutWindow) {
        [g_aboutWindow makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];
        return;
    }
    NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 390, 372)
        styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
        backing:NSBackingStoreBuffered defer:NO];
    w.title = @"About CleanOverride";
    w.releasedWhenClosed = NO;

    NSImageView *icon = [NSImageView imageViewWithImage:NSApp.applicationIconImage];
    icon.imageScaling = NSImageScaleProportionallyUpOrDown;
    [icon.widthAnchor constraintEqualToConstant:88].active = YES;
    [icon.heightAnchor constraintEqualToConstant:88].active = YES;

    NSTextField *name = centered_label(@"CleanOverride", 22, NSFontWeightBold, NSColor.labelColor);
    NSTextField *version = centered_label([NSString stringWithFormat:@"Version %s", kVersion], 13,
        NSFontWeightRegular, NSColor.secondaryLabelColor);
    NSTextField *summary = centered_label(@"Hides the blue Protection Override pill and the extra menu bar icon that macOS 27.3 adds.",
        15, NSFontWeightSemibold, NSColor.labelColor);
    NSTextField *tagline = centered_label(@"A GuruHat tool", 13, NSFontWeightRegular, NSColor.secondaryLabelColor);

    NSBox *divider = [NSBox new];
    divider.boxType = NSBoxSeparator;
    [divider.widthAnchor constraintEqualToConstant:334].active = YES;

    NSButton *support = [NSButton buttonWithTitle:@"Support CleanOverride" target:nil action:nil];
    support.image = [NSImage imageWithSystemSymbolName:@"heart.fill" accessibilityDescription:nil];
    support.imagePosition = NSImageLeft;
    support.bezelStyle = NSBezelStyleRounded;
    support.target = [AboutLinkTarget shared];
    support.action = @selector(openDonation:);
    [support.widthAnchor constraintEqualToConstant:334].active = YES;

    NSTextField *thanks = centered_label(@"Thank you for supporting this project!", 11,
        NSFontWeightRegular, NSColor.secondaryLabelColor);

    NSStackView *stack = [NSStackView stackViewWithViews:@[icon, name, version, summary, tagline, divider, support, thanks]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeCenterX;
    stack.spacing = 12;
    stack.edgeInsets = NSEdgeInsetsMake(28, 28, 28, 28);
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    NSView *content = w.contentView;
    [content addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
        [stack.topAnchor constraintEqualToAnchor:content.topAnchor],
        [stack.widthAnchor constraintEqualToConstant:390]]];

    g_aboutWindow = w;
    [w center];
    [w makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

@implementation AboutLinkTarget
+ (instancetype)shared {
    static AboutLinkTarget *t; static dispatch_once_t once;
    dispatch_once(&once, ^{ t = [AboutLinkTarget new]; });
    return t;
}
- (void)openDonation:(id)sender {
    (void)sender;
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:
        @"https://www.paypal.com/donate/?hosted_button_id=FHGYWD46722JS"]];
}
- (void)showAbout:(id)sender { (void)sender; show_about_window(); }
@end

static int run_window() {
    NSApplication *app = [NSApplication sharedApplication];
    [app setActivationPolicy:NSApplicationActivationPolicyRegular];
    CleanOverrideWindowController *controller = [CleanOverrideWindowController new];
    app.delegate = controller;
    NSMenu *bar = [NSMenu new];
    NSMenuItem *appItem = [NSMenuItem new];
    [bar addItem:appItem];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"CleanOverride"];
    NSMenuItem *aboutItem = [appMenu addItemWithTitle:@"About CleanOverride" action:@selector(showAbout:) keyEquivalent:@""];
    aboutItem.target = [AboutLinkTarget shared];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"Hide CleanOverride" action:@selector(hide:) keyEquivalent:@"h"];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"Quit CleanOverride" action:@selector(terminate:) keyEquivalent:@"q"];
    appItem.submenu = appMenu;
    NSMenuItem *winItem = [NSMenuItem new];
    [bar addItem:winItem];
    NSMenu *winMenu = [[NSMenu alloc] initWithTitle:@"Window"];
    [winMenu addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
    [winMenu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    winItem.submenu = winMenu;
    app.mainMenu = bar;
    app.windowsMenu = winMenu;
    [app run];
    return 0;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        // Double-clicked from Finder (no arguments, no Terminal): open the window.
        bool finderLaunch = argc < 2 || (argc == 2 && strncmp(argv[1], "-psn_", 5) == 0);
        if (finderLaunch && !isatty(STDOUT_FILENO)) {
            return run_window();
        }
        if (argc < 2) {
            print_usage();
            return 0;
        }
        if (std::string(argv[1]) == "gui") {
            return run_window();
        }

        std::string cmd = argv[1];
        std::vector<std::string> rest;
        for (int i = 2; i < argc; ++i) {
            rest.emplace_back(argv[i]);
        }

        if (cmd == "-h" || cmd == "--help" || cmd == "help") {
            print_usage();
            return 0;
        }
        if (cmd == "-V" || cmd == "--version" || cmd == "version") {
            printf("cleanoverride %s\n", kVersion);
            return 0;
        }
        if (cmd == "status") {
            bool json = false;
            for (const auto &a : rest) {
                if (a == "--json") {
                    json = true;
                } else {
                    fprintf(stderr, "error: unknown status option: %s\n", a.c_str());
                    return 2;
                }
            }
            return cmd_status(json);
        }
        if (cmd == "hide") {
            return cmd_set_live_activity(rest, true, false);
        }
        if (cmd == "show") {
            return cmd_set_live_activity(rest, false, false);
        }
        if (cmd == "daemon") {
            DaemonConfig cfg;
            if (!parse_daemon_flags(rest, cfg)) return 2;
            NSApplication *app = [NSApplication sharedApplication];
            [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
            CleanOverrideDaemonController *controller =
                [[CleanOverrideDaemonController alloc] initWithConfig:cfg];
            app.delegate = controller;
            [app run];
            return 0;
        }
        if (cmd == "grant") {
            if (!rest.empty()) {
                fprintf(stderr, "error: unexpected arguments for grant\n");
                return 2;
            }
            if ([read_agent_state()[@"ax_trusted"] boolValue]) {
                printf("The CleanOverride agent already has this permission.\n");
                return 0;
            }
            open_permission_settings();
            printf("Opened System Settings -> Privacy & Security -> System & App Protection Override.\n");
            printf("Add CleanOverride with the + button (if it is already listed, remove it and add it again).\n");
            return 0;
        }
        if (cmd == "install" || cmd == "enable") {
            DaemonConfig dummy;
            if (!parse_daemon_flags(rest, dummy)) return 2;
            NSString *execPath = resolve_install_executable();
            if (!execPath) {
                fprintf(stderr, "error: failed to resolve executable path\n");
                return 1;
            }
            NSString *plist = nil;
            if (!install_launchagent(execPath, rest, &plist)) {
                return 1;
            }
            printf("Enabled CleanOverride LaunchAgent: %s\n", plist.UTF8String);
            printf("  Executable: %s\n", execPath.UTF8String);
            if (cmd == "enable") {
                cmd_set_live_activity({}, true, true);
            }
            printf("The menu bar icon is hidden once CleanOverride has permission: run `cleanoverride grant`.\n");
            return 0;
        }
        if (cmd == "uninstall" || cmd == "disable") {
            if (!rest.empty()) {
                fprintf(stderr, "error: unexpected arguments for %s\n", cmd.c_str());
                return 2;
            }
            NSString *removed = nil;
            if (!uninstall_launchagent(&removed)) {
                return 1;
            }
            if (removed) {
                printf("Stopped and removed LaunchAgent: %s\n", removed.UTF8String);
            } else {
                printf("LaunchAgent was not installed.\n");
            }
            if (cmd == "disable") {
                return cmd_set_live_activity({}, false, true);
            }
            return 0;
        }
        if (cmd == "--_verify-hidden") {
            if (rest.empty()) return 2;
            const auto &api = lib_accessibility_api();
            if (!api.get_hidden) return 2;
            NSString *nsID = [NSString stringWithUTF8String:rest[0].c_str()];
            return api.get_hidden((__bridge CFStringRef)nsID) ? 0 : 10;
        }

        fprintf(stderr, "error: unknown command: %s (run `cleanoverride --help`)\n", cmd.c_str());
        return 2;
    }
}
