// SPDX-License-Identifier: GPL-3.0-or-later
// Opt-in SpringBoard experiment. Private selectors and their signatures are
// from the Objective-C metadata in QuartzCore and SpringBoardHome (24B156).
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#include "FramePlan.h"

static unsigned (*startFrame)(id, SEL, int, double, double);
static void (*setDeadline)(id, SEL, double);
static void (*setTime)(id, SEL, double);
static void (*didScroll)(id, SEL, UIScrollView *);
static void (*setVisibility)(id, SEL, NSUInteger);
static Class rootFolder, iconModel;
static SEL visibilitySelector;

// Main thread only. The observer is passive and follows the actual Home
// scroll view, so there is no window guessing, polling or forced refresh.
static __weak UIScrollView *home;
static UIUpdateLink *updates;
static FramePlan plan;
static BOOL dispatching, inScroll, nested;

// SpringBoard can keep isDragging set during the snap after a cancelled
// pan. The gesture ends before that animation starts.
static BOOL trackingPan(UIScrollView *view) {
  if (!view.isDragging || !view.window) return NO;
  UIGestureRecognizerState state = view.panGestureRecognizer.state;
  return state == UIGestureRecognizerStateBegan || state == UIGestureRecognizerStateChanged;
}

static unsigned beginFrame(id object, SEL cmd, int reason, double model, double deadline) {
  if (!pthread_main_np() || !updates.enabled)
    return startFrame(object, cmd, reason, model, deadline);
  double shift = startPlan(&plan, reason, model, deadline, CACurrentMediaTime(), trackingPan(home));
  return startFrame(object, cmd, reason, model - shift, deadline - shift);
}

static void deadlineForUpdate(id object, SEL cmd, double value) {
  setDeadline(object, cmd, pthread_main_np() ? updateDeadline(&plan, value) : value);
}

static void timeForCommit(id object, SEL cmd, double value) {
  setTime(object, cmd, pthread_main_np() ? commitTime(&plan, value) : value);
}

// On 24B156 the expensive Home transitions were 3 -> 2 as the widget
// went offscreen, then 2 -> 3 on a reversal. A single transition can
// outlast the time left after commit at 120 Hz. Keep a nearby widget's
// scene alive across a reversal within the same drag. Never replay a
// superseded state or apply it to a reused view.
@protocol HomeIcon <NSObject>
- (BOOL)isWidgetIcon;
- (BOOL)isWidgetStackIcon;
@end

@protocol HomeIconView
- (id<HomeIcon>)icon;
- (NSUInteger)contentVisibility;
- (BOOL)isEditing;
@end

typedef UIView<HomeIconView> IconView;
enum { kLeaving = 2, kShowing = 3, kMaxWidgets = 8 };
typedef struct {
  __weak IconView *view;
  __weak id model;
} Widget;
static Widget held[kMaxWidgets];
static unsigned heldCount;

enum Position { Outside, Nearby, Visible };
static enum Position position(IconView *icon, UIScrollView *view) {
  if (!icon.window || icon.window != view.window || ![icon isDescendantOfView:view])
    return Outside;
  CGRect rect = [icon convertRect:icon.bounds toView:view];
  CGRect screen = view.bounds;
  if (CGRectIsEmpty(rect)) return Outside;
  if (CGRectIntersectsRect(screen, rect)) return Visible;
  return CGRectIntersectsRect(CGRectInset(screen, -screen.size.width / 2, 0), rect)
             ? Nearby : Outside;
}

static void forgetWidget(unsigned i) {
  --heldCount;
  if (i != heldCount) held[i] = held[heldCount];
  held[heldCount] = (Widget){0};
}

static void releaseWidgets(BOOL all) {
  for (unsigned i = 0; i < heldCount;) {
    IconView *icon = held[i].view;
    id model = held[i].model;
    BOOL valid = icon && model && icon.icon == model && icon.contentVisibility == kShowing;
    enum Position where = valid ? position(icon, home) : Outside;
    if (!all && where == Nearby && !icon.isEditing) {
      ++i;
      continue;
    }
    forgetWidget(i);
    if (valid && where != Visible) setVisibility(icon, visibilitySelector, kLeaving);
  }
}

static void visibilityChanged(IconView *icon, SEL cmd, NSUInteger value) {
  if (!pthread_main_np()) return setVisibility(icon, cmd, value);
  for (unsigned i = 0; i < heldCount; ++i) {
    if (held[i].view == icon) {
      forgetWidget(i);
      break;
    }
  }
  if (inScroll && heldCount < kMaxWidgets && value == kLeaving &&
      icon.contentVisibility == kShowing && !icon.isEditing) {
    id<HomeIcon> model = icon.icon;
    if ([model isKindOfClass:iconModel] && (model.isWidgetIcon || model.isWidgetStackIcon) &&
        position(icon, home) == Nearby) {
      held[heldCount++] = (Widget){icon, model};
      return;
    }
  }
  setVisibility(icon, cmd, value);
}

static BOOL sameUpdate(UIUpdateInfo *info) {
  return !info.isImmediatePresentationExpected && !info.isPerformingLowLatencyPhases &&
         matchesUpdate(&plan, info.modelTime, info.completionDeadlineTime,
                       info.estimatedPresentationTime);
}

static void endCallbacks(void) {
  if (!nested) return;
  nested = NO;
  [CATransaction commit];
}

static void observe(UIScrollView *view) {
  updates.enabled = NO;
  releaseWidgets(YES);
  home = view;
  plan = (FramePlan){0};
  updates = [UIUpdateLink updateLinkForView:view];
  // A replaced link can still finish its current update. Only the link
  // for the current scroll view may change the plan or close a transaction.
  [updates addActionToPhase:UIUpdateActionPhase.beforeEventDispatch
                    handler:^(UIUpdateLink *link, UIUpdateInfo *info) {
    if (link != updates) return;
    dispatching = plan.shift > 0 && sameUpdate(info);
  }];
  [updates addActionToPhase:UIUpdateActionPhase.beforeCADisplayLinkDispatch
                    handler:^(UIUpdateLink *link, UIUpdateInfo *info) {
    if (link != updates) return;
    dispatching = NO;
    if (!plan.shift || nested || !sameUpdate(info)) return;
    // Ensure a parent exists even if the input event did not edit a layer.
    // A DisplayLink's automatic commit constraint stays with the child.
    // Its layer edits still leave with the parent's single UIKit flush.
    [CATransaction setValue:@YES forKey:@"dev.idroid.frame.parent"];
    [CATransaction begin];
    nested = YES;
  }];
  [updates addActionToPhase:UIUpdateActionPhase.afterCADisplayLinkDispatch
                    handler:^(UIUpdateLink *link, __unused UIUpdateInfo *info) {
    if (link == updates) endCallbacks();
  }];
  [updates addActionToPhase:UIUpdateActionPhase.beforeCATransactionCommit
                    handler:^(UIUpdateLink *link, UIUpdateInfo *info) {
    if (link != updates) return;
    endCallbacks();
    plan.committing = sameUpdate(info);
    plan.sawDeadline = NO;
  }];
  [updates addActionToPhase:UIUpdateActionPhase.afterCATransactionCommit
                    handler:^(UIUpdateLink *link, __unused UIUpdateInfo *info) {
    if (link == updates) plan.committing = NO;
  }];
  [updates addActionToPhase:UIUpdateActionPhase.afterUpdateComplete
                    handler:^(UIUpdateLink *link, __unused UIUpdateInfo *info) {
    if (link != updates) return;
    plan.committing = dispatching = NO;
    endCallbacks();
    BOOL tracking = trackingPan(home);
    releaseWidgets(!tracking || !plan.shift);
    if (!tracking) {
      plan = (FramePlan){0};
      updates.enabled = NO;
    }
  }];
  updates.enabled = YES;
}

static void scroll(id folder, SEL cmd, UIScrollView *view) {
  if (!pthread_main_np() || ![folder isKindOfClass:rootFolder] || inScroll || !trackingPan(view))
    return didScroll(folder, cmd, view);
  if (view != home && !nested) observe(view);
  if (view == home && !updates.enabled) updates.enabled = YES;
  inScroll = view == home && dispatching;
  didScroll(folder, cmd, view);
  inScroll = NO;
}

// The signature lists the return type followed by self, _cmd and the
// explicit arguments. Reject inherited methods so installing a replacement
// cannot change the implementation on a superclass.
static Method checked(Class cls, SEL selector, const char *signature) {
  Method m = class_getInstanceMethod(cls, selector);
  if (!m || m == class_getInstanceMethod(class_getSuperclass(cls), selector) ||
      method_getNumberOfArguments(m) + 1 != strlen(signature)) return NULL;
  char type[32];
  method_getReturnType(m, type, sizeof(type));
  if (type[0] != signature[0]) return NULL;
  for (unsigned i = 0; i < method_getNumberOfArguments(m); ++i) {
    method_getArgumentType(m, i, type, sizeof(type));
    if (type[0] != signature[i + 1]) return NULL;
  }
  return m;
}

static void install(void) {
  Class transaction = object_getClass(CATransaction.class);
  Class icon = objc_lookUpClass("SBIconView");
  rootFolder = objc_lookUpClass("SBRootFolderView");
  visibilitySelector = sel_registerName("setContentVisibility:");
  SEL start = sel_registerName("startFrameWithReason:beginTime:commitDeadline:");
  Method begin = checked(transaction, start, "I@:idd");
  Method deadline = checked(transaction, sel_registerName("setUpdateDeadline:"), "v@:d");
  Method commit = checked(transaction, sel_registerName("setCommitTime:"), "v@:d");
  Method move = checked(objc_lookUpClass("SBFolderView"), @selector(scrollViewDidScroll:), "v@:@");
  Method visible = checked(icon, visibilitySelector, "v@:Q");
  iconModel = objc_lookUpClass("SBIcon");
  if (!rootFolder || ![icon isSubclassOfClass:UIView.class] || !begin || !deadline ||
      !commit || !move || !visible || !checked(icon, @selector(icon), "@@:") ||
      !checked(icon, @selector(contentVisibility), "Q@:") ||
      !checked(icon, @selector(isEditing), "B@:") ||
      !checked(iconModel, @selector(isWidgetIcon), "B@:") ||
      !checked(iconModel, @selector(isWidgetStackIcon), "B@:")) return;
  startFrame = (void *)method_getImplementation(begin);
  setDeadline = (void *)method_getImplementation(deadline);
  setTime = (void *)method_getImplementation(commit);
  didScroll = (void *)method_getImplementation(move);
  setVisibility = (void *)method_getImplementation(visible);
  method_setImplementation(begin, (IMP)beginFrame);
  method_setImplementation(deadline, (IMP)deadlineForUpdate);
  method_setImplementation(commit, (IMP)timeForCommit);
  method_setImplementation(move, (IMP)scroll);
  method_setImplementation(visible, (IMP)visibilityChanged);
  [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillResignActiveNotification
      object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
    releaseWidgets(YES);
  }];
}

__attribute__((constructor)) static void homeFrames(void) {
  if (strcmp(getprogname(), "SpringBoard")) return;
  [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidFinishLaunchingNotification
      object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ install(); });
  }];
}
