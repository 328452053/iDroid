// SPDX-License-Identifier: GPL-3.0-or-later

#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#include <errno.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>

@protocol HomeClockIcon
- (CADisplayLink *)displayLink;
- (void)setDisplayLink:(CADisplayLink *)link;
- (void)_resetTickTimer;
- (BOOL)_shouldAnimateClock;
- (void)_reevaluateAnimationState;
- (void)updateUnanimated;
@end

struct PanelVisibleState {
    uint32_t generation;
    uint32_t visible;
};
_Static_assert(sizeof(struct PanelVisibleState) == 8, "kern.idroid.panel_visible.wait layout");

static void (*nativeClockDisplayLink)(id, SEL);
static BOOL (*nativeShouldAnimateClock)(id, SEL);
static _Atomic bool gPanelVisible = true;
static NSHashTable *gTrackedIcons;  // main thread only

static BOOL isPhoneOrPad(void) {
    // The graphics bundle also loads in processes that do not link UIKit.
    Class device = objc_lookUpClass("UIDevice");
    UIUserInterfaceIdiom idiom = device ? [[device currentDevice] userInterfaceIdiom]
                                        : UIUserInterfaceIdiomUnspecified;
    return idiom == UIUserInterfaceIdiomPhone || idiom == UIUserInterfaceIdiomPad;
}

static void trackClockIcon(id<HomeClockIcon> icon) {
    if (!icon || ![NSThread isMainThread]) return;
    if (!gTrackedIcons) gTrackedIcons = [NSHashTable weakObjectsHashTable];
    [gTrackedIcons addObject:icon];
}

static void resetClockIconDisplayLink(id<HomeClockIcon> icon, SEL selector) {
    if (!isPhoneOrPad()) {
        nativeClockDisplayLink(icon, selector);
        return;
    }
    trackClockIcon(icon);

    CADisplayLink *link = [icon displayLink];
    if (link) {
        [link invalidate];
        [icon setDisplayLink:nil];
    }
    if (!atomic_load_explicit(&gPanelVisible, memory_order_acquire)) return;
    // SpringBoardHome's tick timer updates the hands at the next whole second
    // and re-arms itself. SpringBoardHome still owns the icon's visibility,
    // clock-change notifications and animation teardown.
    [icon _resetTickTimer];
}

static BOOL shouldAnimateClockIcon(id<HomeClockIcon> icon, SEL selector) {
    if (!isPhoneOrPad()) return nativeShouldAnimateClock(icon, selector);
    trackClockIcon(icon);
    if (!atomic_load_explicit(&gPanelVisible, memory_order_acquire)) return NO;
    return nativeShouldAnimateClock(icon, selector);
}

static void applyPanelVisibilityOnMain(void) {
    if (!gTrackedIcons) return;
    const bool visible = atomic_load_explicit(&gPanelVisible, memory_order_acquire);
    for (id<HomeClockIcon> icon in [gTrackedIcons allObjects]) {
        if (visible) [icon updateUnanimated];
        [icon _reevaluateAnimationState];
    }
}

static void startPanelVisibilityWatcher(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        uint32_t seen = 0;
        for (;;) {
            struct PanelVisibleState state = {0, 0};
            uint32_t req[2] = {seen, (uint32_t)-1};
            size_t len = sizeof state;
            errno = 0;
            if (sysctlbyname("kern.idroid.panel_visible.wait", &state, &len, req, sizeof req) != 0) {
                if (errno == EAGAIN || errno == EINTR) continue;
                break;
            }
            // Older kernels treat unknown sysctlbyname writes as no-ops and leave state zeroed.
            if (len != sizeof state || state.generation == 0) break;
            if (state.generation == seen) continue;
            seen = state.generation;
            const bool vis = state.visible != 0;
            if (atomic_exchange_explicit(&gPanelVisible, vis, memory_order_acq_rel) != vis) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    applyPanelVisibilityOnMain();
                });
            }
        }
        // Leave the clock ticking if the watcher exits on an older kernel.
        if (!atomic_exchange_explicit(&gPanelVisible, true, memory_order_acq_rel)) {
            dispatch_async(dispatch_get_main_queue(), ^{
                applyPanelVisibilityOnMain();
            });
        }
    });
}

__attribute__((constructor)) static void installClockIconTicking(void) {
    if (strcmp(getprogname(), "SpringBoard")) return;

    Class clockIcon = objc_lookUpClass("SBHClockApplicationIconImageView");
    SEL resetDisplayLink = sel_registerName("_resetDisplayLink");
    Method method = class_getInstanceMethod(clockIcon, resetDisplayLink);
    const struct { SEL name; const char *type; } required[] = {
        {resetDisplayLink, "v16@0:8"},
        {@selector(_resetTickTimer), "v16@0:8"},
        {@selector(displayLink), "@16@0:8"},
        {@selector(setDisplayLink:), "v24@0:8@16"},
    };
    // Check the SpringBoardHome ABI before installing the clock icon hook.
    for (size_t i = 0; i < sizeof required / sizeof *required; ++i) {
        Method candidate = class_getInstanceMethod(clockIcon, required[i].name);
        if (!candidate || strcmp(method_getTypeEncoding(candidate), required[i].type)) return;
    }
    nativeClockDisplayLink = (void *)method_getImplementation(method);
    if (!class_addMethod(clockIcon, resetDisplayLink, (IMP)resetClockIconDisplayLink,
                         method_getTypeEncoding(method)))
        method_setImplementation(method, (IMP)resetClockIconDisplayLink);

    // Pause the 1 Hz Home Screen clock timer while no host panel client is attached,
    // and snap the hands to the current time when the panel returns.
    SEL shouldAnimate = @selector(_shouldAnimateClock);
    const struct { SEL name; const char *type; } pauseRequired[] = {
        {shouldAnimate, "B16@0:8"},
        {@selector(_reevaluateAnimationState), "v16@0:8"},
        {@selector(updateUnanimated), "v16@0:8"},
    };
    for (size_t i = 0; i < sizeof pauseRequired / sizeof *pauseRequired; ++i) {
        Method candidate = class_getInstanceMethod(clockIcon, pauseRequired[i].name);
        if (!candidate || strcmp(method_getTypeEncoding(candidate), pauseRequired[i].type)) return;
    }
    Method shouldMethod = class_getInstanceMethod(clockIcon, shouldAnimate);
    nativeShouldAnimateClock = (void *)method_getImplementation(shouldMethod);
    if (!class_addMethod(clockIcon, shouldAnimate, (IMP)shouldAnimateClockIcon,
                         method_getTypeEncoding(shouldMethod)))
        method_setImplementation(shouldMethod, (IMP)shouldAnimateClockIcon);
    startPanelVisibilityWatcher();
}
