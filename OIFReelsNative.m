#import "OIFFullscreenLayout.h"
#import "OIFReelsNative.h"
#import "OIFReelsOverlay.h"

#include <mach/mach.h>
#include <math.h>
#include <objc/message.h>
#include <objc/runtime.h>

#define ReelsLog(...) do { if (0) (void)[NSString stringWithFormat:__VA_ARGS__]; } while (0)

static double OIFResidentMB(void) {
    struct mach_task_basic_info info;
    mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
        return (double)info.resident_size / (1024.0 * 1024.0);
    }
    return -1.0;
}

static id OIFReadIvar(id obj, const char *name) {
    if (!obj || !name) return nil;
    Ivar iv = class_getInstanceVariable([obj class], name);
    return iv ? object_getIvar(obj, iv) : nil;
}

static BOOL OIFReadBoolIvar(id obj, const char *name) {
    if (!obj || !name) return NO;
    Ivar iv = class_getInstanceVariable([obj class], name);
    if (!iv) return NO;
    const char *enc = ivar_getTypeEncoding(iv);
    if (!enc) return NO;
    ptrdiff_t off = ivar_getOffset(iv);
    const uint8_t *base = (const uint8_t *)(__bridge void *)obj;
    if (enc[0] == 'B') return *(const bool *)(base + off);
    if (enc[0] == 'c' || enc[0] == 'C') return (*(const char *)(base + off)) != 0;
    return NO;
}

static void OIFWriteBoolIvar(id obj, const char *name, BOOL val) {
    if (!obj || !name) return;
    Ivar iv = class_getInstanceVariable([obj class], name);
    if (!iv) return;
    const char *enc = ivar_getTypeEncoding(iv);
    if (!enc) return;
    ptrdiff_t off = ivar_getOffset(iv);
    uint8_t *base = (uint8_t *)(__bridge void *)obj;
    if (enc[0] == 'B') *(bool *)(base + off) = (val ? true : false);
    else if (enc[0] == 'c' || enc[0] == 'C') *(char *)(base + off) = (val ? 1 : 0);
}

static id OIFInvokeObj(id target, const char *selName) {
    if (!target || !selName) return nil;
    SEL sel = sel_registerName(selName);
    return [target respondsToSelector:sel] ? ((id (*)(id, SEL))objc_msgSend)(target, sel) : nil;
}

static void OIFInvokeVoid(id target, const char *selName) {
    if (!target || !selName) return;
    SEL sel = sel_registerName(selName);
    if ([target respondsToSelector:sel]) ((void (*)(id, SEL))objc_msgSend)(target, sel);
}

static UIViewController *OIFTopViewController(void) {
    UIWindow *win = [UIApplication sharedApplication].keyWindow;
    if (!win) {
        for (UIWindow *w in [UIApplication sharedApplication].windows) {
            if (!w.hidden && w.alpha > 0.01) { win = w; break; }
        }
    }
    UIViewController *vc = win.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    if ([vc isKindOfClass:[UINavigationController class]]) {
        vc = [(UINavigationController *)vc topViewController] ?: vc;
    }
    return vc;
}

static UINavigationController *OIFNearestNavController(UIViewController *vc) {
    if ([vc isKindOfClass:[UINavigationController class]]) return (UINavigationController *)vc;
    if (vc.navigationController) return vc.navigationController;
    UIViewController *p = vc.parentViewController;
    while (p) {
        if ([p isKindOfClass:[UINavigationController class]]) return (UINavigationController *)p;
        if (p.navigationController) return p.navigationController;
        p = p.parentViewController;
    }
    return nil;
}

static void OIFPresentReelsViewer(NSString *mediaPK, id userSession, UIView *fromView, UIViewController *hostVC, BOOL useZoom) {
    Class tvCls = objc_getClass("IGTVImpl");
    if (!tvCls || !mediaPK.length) return;
    if (!userSession) {
        id appDel = [UIApplication sharedApplication].delegate;
        userSession = OIFInvokeObj(appDel, "userSession") ?: OIFReadIvar(appDel, "_userSession");
    }
    if (!userSession) {
        ReelsLog(@"REELS_OPEN_SKIP no userSession pk=%@", mediaPK);
        return;
    }
    UIViewController *presenter = hostVC ?: OIFTopViewController();
    if (!presenter) {
        ReelsLog(@"REELS_OPEN_SKIP no presenter pk=%@", mediaPK);
        return;
    }

    UIViewController *viewer = nil;
    if (useZoom && fromView) {
        SEL s = sel_registerName("tvViewerViewControllerForMediaPK:mediaSeekTime:userSession:fromView:analyticsModule:");
        if ([tvCls respondsToSelector:s]) {
            viewer = ((id (*)(id, SEL, id, id, id, id, id))objc_msgSend)(
                tvCls, s, mediaPK, nil, userSession, fromView, @"igtv_direct");
        }
    } else {
        SEL s = sel_registerName("tvViewerViewControllerForMediaPK:mediaSeekTime:userSession:fromView:analyticsModule:transitionController:");
        if ([tvCls respondsToSelector:s]) {
            viewer = ((id (*)(id, SEL, id, id, id, id, id, id))objc_msgSend)(
                tvCls, s, mediaPK, nil, userSession, nil, @"igtv_tab", nil);
        }
    }
    if (!viewer) {
        SEL fb = sel_registerName("tvViewerViewControllerForMediaPK:mediaSeekTime:userSession:fromView:analyticsModule:");
        if ([tvCls respondsToSelector:fb]) {
            viewer = ((id (*)(id, SEL, id, id, id, id, id))objc_msgSend)(
                tvCls, fb, mediaPK, nil, userSession, fromView, @"igtv_direct");
        }
    }
    if (!viewer) {
        ReelsLog(@"REELS_OPEN_FAIL nil viewer pk=%@", mediaPK);
        return;
    }
    viewer.transitioningDelegate = nil;
    viewer.modalPresentationStyle = UIModalPresentationFullScreen;
    ReelsLog(@"REELS_PRESENT pk=%@ zoom=%d on=%@", mediaPK, (useZoom && fromView != nil), NSStringFromClass([presenter class]));
    [presenter presentViewController:viewer animated:NO completion:nil];
}

// === 1. IGTVViewerViewController hooks ===
static void (*origTVViewerViewDidLoad)(id, SEL) = NULL;
static BOOL (*origTVViewerCanAutoAdvance)(id, SEL, id) = NULL;
static void (*origTVViewerDidTapUser)(id, SEL, id, id) = NULL;

static void HookedTVViewerViewDidLoad(id self, SEL cmd) {
    if (origTVViewerViewDidLoad) origTVViewerViewDidLoad(self, cmd);

    id guideContainer = OIFReadIvar(self, "_tvGuideContainerViewController");
    if (guideContainer) {
        const char *gSels[] = {"presentationPanGesture", "dismissPanGesture", NULL};
        for (int i = 0; gSels[i]; i++) {
            id g = OIFInvokeObj(guideContainer, gSels[i]) ?: OIFReadIvar(guideContainer, gSels[i]);
            if ([g isKindOfClass:[UIGestureRecognizer class]]) {
                ((UIGestureRecognizer *)g).enabled = NO;
            }
        }
    }
    id dismissTap = OIFReadIvar(self, "_tvGuideDismissTapGesture");
    if ([dismissTap isKindOfClass:[UIGestureRecognizer class]]) {
        ((UIGestureRecognizer *)dismissTap).enabled = NO;
    }
    id tooltip = OIFReadIvar(self, "_channelTooltipView");
    if ([tooltip isKindOfClass:[UIView class]]) {
        ((UIView *)tooltip).hidden = YES;
    }
    UIView *v = ((UIViewController *)self).view;
    if (v && ![v viewWithTag:99182]) {
        UIView *dock = OIFCreateReelsFloatingDock((UIViewController *)self);
        dock.tag = 99182;
        dock.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin;
        CGFloat offset = OIFFloatingDockOffset(OIFGetFeedDockBottomOffset());
        dock.center = CGPointMake(v.bounds.size.width * 0.5, v.bounds.size.height - offset);
        [v addSubview:dock];
    }
}

static BOOL HookedTVViewerCanAutoAdvance(id self, SEL cmd, id feedVC) {
    (void)self; (void)cmd; (void)feedVC;
    return NO;
}

static void HookedTVViewerDidTapUser(id self, SEL cmd, id feedVC, id user) {
    (void)feedVC;
    if (!user) {
        if (origTVViewerDidTapUser) origTVViewerDidTapUser(self, cmd, feedVC, user);
        return;
    }
    id userSession = OIFReadIvar(self, "_userSession");
    Class cfgCls = objc_getClass("IGUserDetailConfiguration");
    Class tgtCls = objc_getClass("IGProfileIntentTarget");
    Class intCls = objc_getClass("IGIntent");
    UINavigationController *nav = OIFNearestNavController((UIViewController *)self);

    if (cfgCls && tgtCls && intCls && userSession && nav) {
        id feedVCiv = OIFReadIvar(self, "_videoFeedViewController");
        OIFInvokeVoid(feedVCiv, "pause");

        SEL cfgInit = sel_registerName("initWithUser:userSession:previousAnalyticsModule:");
        id cfgAlloc = [cfgCls alloc];
        id cfg = [cfgAlloc respondsToSelector:cfgInit]
            ? ((id (*)(id, SEL, id, id, id))objc_msgSend)(cfgAlloc, cfgInit, user, userSession, @"igtv_profile")
            : nil;
        SEL tgtInit = sel_registerName("initWithConfiguration:ctaPresenterContextVCProviding:isMainProfileSurface:");
        id tgtAlloc = cfg ? [tgtCls alloc] : nil;
        id tgt = (tgtAlloc && [tgtAlloc respondsToSelector:tgtInit])
            ? ((id (*)(id, SEL, id, id, BOOL))objc_msgSend)(tgtAlloc, tgtInit, cfg, nil, NO)
            : nil;
        SEL intSel = sel_registerName("intentWithTarget:handleWithAnimation:");
        id intent = (tgt && [intCls respondsToSelector:intSel])
            ? ((id (*)(id, SEL, id, BOOL))objc_msgSend)(intCls, intSel, tgt, YES)
            : nil;
        SEL handleSel = sel_registerName("ig_handleIntent:");
        if (intent && [nav respondsToSelector:handleSel]) {
            ReelsLog(@"REELS_TAP_USER -> profile");
            ((void (*)(id, SEL, id))objc_msgSend)(nav, handleSel, intent);
            return;
        }
    }
    if (origTVViewerDidTapUser) origTVViewerDidTapUser(self, cmd, feedVC, user);
}

// === 2. IGTVVideoFeedActionsBarView hook ===
static void (*origActionsBarConfigure)(id, SEL, BOOL, BOOL) = NULL;
static void HookedActionsBarConfigure(id self, SEL cmd, BOOL showsOverflow, BOOL showsBrowse) {
    (void)showsBrowse;
    if (origActionsBarConfigure) origActionsBarConfigure(self, cmd, showsOverflow, NO);
}

// === 3. IGTVVideoFeedViewController vertical pager & single-decoder smooth hooks ===
static void (*origTVFeedViewDidLoad)(id, SEL) = NULL;
static void (*origTVFeedViewWillDisappear)(id, SEL, BOOL) = NULL;
static id (*origTVFeedMostVisibleItem)(id, SEL) = NULL;
static void (*origTVFeedLoadMoreForOffset)(id, SEL, CGPoint) = NULL;
static void (*origTVFeedBeginFocus)(id, SEL, id, BOOL) = NULL;
static void (*origTVFeedSetFocusedItem)(id, SEL, id) = NULL;
static void (*origTVFeedWillBeginDragging)(id, SEL, UIScrollView *) = NULL;
static void (*origTVFeedWillEndDragging)(id, SEL, UIScrollView *, CGPoint, CGPoint *) = NULL;
static void (*origTVFeedDidEndDragging)(id, SEL, UIScrollView *, BOOL) = NULL;
static void (*origTVFeedDidEndDecelerating)(id, SEL, UIScrollView *) = NULL;
static void (*origTVFeedDidEndScrollingAnimation)(id, SEL, UIScrollView *) = NULL;
static void (*origTVFeedDidScroll)(id, SEL, UIScrollView *) = NULL;
static void (*origTVFeedChannelDidUpdate)(id, SEL, id, NSInteger) = NULL;

static BOOL gOIFReelsIsScrolling = NO;
static NSInteger gOIFDragStartIdx = 0;
static NSInteger gOIFPendingTargetIdx = -1;
static CGFloat gOIFPendingTargetY = -1.0f;
static uint32_t gOIFScrollCommitGen = 0;
static NSString *gOIFLastCommittedPK = nil;

static void OIFForceReleaseSectionPlayer(id sc);
static void OIFSetSectionCoverHidden(id sc, BOOL hidden);
static void OIFCommitFocusedReelAtIndex(id feedVC, NSInteger targetIdx, id explicitFeedItem);

static BOOL OIFIsFeedScrollViewMoving(id feedVC) {
    if (!gOIFReelsIsScrolling) return NO;
    id cvObj = feedVC ? OIFReadIvar(feedVC, "_collectionView") : nil;
    if ([cvObj isKindOfClass:[UIScrollView class]]) {
        UIScrollView *sv = (UIScrollView *)cvObj;
        if (!sv.isDragging && !sv.isDecelerating && !sv.isTracking) {
            gOIFReelsIsScrolling = NO;
            return NO;
        }
    }
    return YES;
}

static BOOL HookedCVTouchesShouldCancel(id self, SEL cmd, UIView *view) {
    (void)self; (void)cmd; (void)view;
    return YES;
}

static BOOL HookedTVFeedGestureShouldBegin(id self, SEL cmd, id gr) {
    (void)cmd; (void)gr;
    OIFWriteBoolIvar(self, "_isTransitioningBetweenVideos", NO);
    id cvObj = OIFReadIvar(self, "_collectionView");
    if ([cvObj isKindOfClass:[UIView class]]) {
        ((UIView *)cvObj).userInteractionEnabled = YES;
        ((UIScrollView *)cvObj).scrollEnabled = YES;
    }
    return YES;
}

static NSString *OIFExtractFeedItemCoverURL(id feedItem) {
    if (!feedItem) return nil;
    NSString *pk = [OIFInvokeObj(feedItem, "pk") description];
    if (pk.length) {
        NSString *mapped = OIFReelCoverURLForPK(pk);
        if (mapped.length) return mapped;
    }
    id photo = OIFInvokeObj(feedItem, "photo") ?: OIFReadIvar(feedItem, "_photo");
    if (photo) {
        SEL urlSel = sel_registerName("imageURLForWidth:");
        if ([photo respondsToSelector:urlSel]) {
            NSURL *u = ((NSURL *(*)(id, SEL, CGFloat))objc_msgSend)(photo, urlSel, 720.0f);
            if ([u isKindOfClass:[NSURL class]] && u.absoluteString.length) return u.absoluteString;
        }
    }
    return nil;
}

static void HookedTVFeedViewWillDisappear(id self, SEL cmd, BOOL animated) {
    gOIFScrollCommitGen++;
    gOIFReelsIsScrolling = NO;
    gOIFPendingTargetY = -1.0f;
    gOIFLastCommittedPK = nil;
    OIFCancelAllCDNVideoTasks();
    NSArray *objs = OIFInvokeObj(self, "_listAdapterObjects");
    SEL scSel = sel_registerName("_videoSectionControllerForItem:");
    if ([objs isKindOfClass:[NSArray class]] && [self respondsToSelector:scSel]) {
        for (id obj in objs) {
            id sc = ((id (*)(id, SEL, id))objc_msgSend)(self, scSel, obj);
            if (sc && OIFReadIvar(sc, "_videoPlayer")) {
                OIFForceReleaseSectionPlayer(sc);
            }
        }
    }
    if (origTVFeedViewWillDisappear) origTVFeedViewWillDisappear(self, cmd, animated);
}

static void HookedTVFeedWillBeginDragging(id self, SEL cmd, UIScrollView *sv) {
    gOIFReelsIsScrolling = YES;
    gOIFPendingTargetY = -1.0f;
    gOIFScrollCommitGen++;
    OIFWriteBoolIvar(self, "_isTransitioningBetweenVideos", NO);
    if (sv) {
        sv.userInteractionEnabled = YES;
        sv.scrollEnabled = YES;
    }
    CGFloat h = sv ? sv.bounds.size.height : 0.0f;
    if (h > 10.0f) {
        gOIFDragStartIdx = (NSInteger)llroundf((float)(sv.contentOffset.y / h));
        if (gOIFDragStartIdx < 0) gOIFDragStartIdx = 0;
    }
    id focused = OIFInvokeObj(self, "focusedFeedItem") ?: OIFReadIvar(self, "_focusedFeedItem");
    if (focused) {
        SEL vidItemSel = sel_registerName("_videoItemForFeedItem:");
        SEL scSel = sel_registerName("_videoSectionControllerForItem:");
        if ([self respondsToSelector:vidItemSel] && [self respondsToSelector:scSel]) {
            id vItem = ((id (*)(id, SEL, id))objc_msgSend)(self, vidItemSel, focused);
            id sc = vItem ? ((id (*)(id, SEL, id))objc_msgSend)(self, scSel, vItem) : nil;
            id p = sc ? OIFReadIvar(sc, "_videoPlayer") : nil;
            if (p) {
                dispatch_async(dispatch_get_main_queue(), ^{ OIFInvokeVoid(p, "pause"); });
            }
        }
    }
    if (origTVFeedWillBeginDragging) origTVFeedWillBeginDragging(self, cmd, sv);
}

static void HookedTVFeedWillEndDragging(id self, SEL cmd, UIScrollView *sv, CGPoint velocity, CGPoint *targetContentOffset) {
    (void)cmd;
    if (!sv || !targetContentOffset) {
        if (origTVFeedWillEndDragging) origTVFeedWillEndDragging(self, cmd, sv, velocity, targetContentOffset);
        return;
    }
    CGFloat h = sv.bounds.size.height;
    if (h < 10.0f) return;
    NSArray *objs = OIFInvokeObj(self, "_listAdapterObjects");
    NSInteger count = [objs isKindOfClass:[NSArray class]] ? (NSInteger)objs.count : 0;
    if (count <= 0) return;

    CGFloat curY = sv.contentOffset.y;
    CGFloat pageFloat = curY / h;
    NSInteger startIdx = gOIFDragStartIdx;
    if (startIdx < 0 || startIdx >= count) startIdx = (NSInteger)llroundf((float)pageFloat);
    CGFloat delta = pageFloat - (CGFloat)startIdx;
    NSInteger targetIdx = startIdx;

    if (velocity.y > 0.08f || (delta > 0.11f && velocity.y >= -0.04f)) {
        targetIdx = startIdx + 1;
    } else if (velocity.y < -0.08f || (delta < -0.11f && velocity.y <= 0.04f)) {
        targetIdx = startIdx - 1;
    }
    if (targetIdx < 0) targetIdx = 0;
    if (targetIdx >= count) targetIdx = count - 1;
    CGFloat destY = (CGFloat)targetIdx * h;
    targetContentOffset->y = destY;
    gOIFPendingTargetIdx = targetIdx;
    gOIFPendingTargetY = destY;
}

static void HookedTVFeedDidScroll(id self, SEL cmd, UIScrollView *sv) {
    if (gOIFReelsIsScrolling && sv && !sv.isDragging && gOIFPendingTargetY >= 0.0f) {
        if (fabs(sv.contentOffset.y - gOIFPendingTargetY) <= 120.0f) {
            NSInteger idx = gOIFPendingTargetIdx;
            gOIFPendingTargetY = -1.0f;
            gOIFReelsIsScrolling = NO;
            OIFWriteBoolIvar(self, "_isTransitioningBetweenVideos", NO);
            OIFCommitFocusedReelAtIndex(self, idx, nil);
            return;
        }
    }
    if (OIFIsFeedScrollViewMoving(self)) return;
    if (origTVFeedDidScroll) origTVFeedDidScroll(self, cmd, sv);
}

static void HookedTVFeedDidEndDragging(id self, SEL cmd, UIScrollView *sv, BOOL decelerate) {
    if (origTVFeedDidEndDragging) origTVFeedDidEndDragging(self, cmd, sv, decelerate);
    if (!decelerate) {
        gOIFScrollCommitGen++;
        gOIFPendingTargetY = -1.0f;
        gOIFReelsIsScrolling = NO;
        OIFWriteBoolIvar(self, "_isTransitioningBetweenVideos", NO);
        if (origTVFeedDidScroll && sv) origTVFeedDidScroll(self, @selector(scrollViewDidScroll:), sv);
        OIFCommitFocusedReelAtIndex(self, gOIFPendingTargetIdx, nil);
    }
}

static void HookedTVFeedDidEndDecelerating(id self, SEL cmd, UIScrollView *sv) {
    gOIFScrollCommitGen++;
    gOIFPendingTargetY = -1.0f;
    gOIFReelsIsScrolling = NO;
    OIFWriteBoolIvar(self, "_isTransitioningBetweenVideos", NO);
    if (origTVFeedDidScroll && sv) origTVFeedDidScroll(self, @selector(scrollViewDidScroll:), sv);
    if (origTVFeedDidEndDecelerating) origTVFeedDidEndDecelerating(self, cmd, sv);
    OIFCommitFocusedReelAtIndex(self, -1, nil);
}

static void HookedTVFeedDidEndScrollingAnimation(id self, SEL cmd, UIScrollView *sv) {
    gOIFScrollCommitGen++;
    gOIFPendingTargetY = -1.0f;
    gOIFReelsIsScrolling = NO;
    OIFWriteBoolIvar(self, "_isTransitioningBetweenVideos", NO);
    if (origTVFeedDidScroll && sv) origTVFeedDidScroll(self, @selector(scrollViewDidScroll:), sv);
    if (origTVFeedDidEndScrollingAnimation) origTVFeedDidEndScrollingAnimation(self, cmd, sv);
    OIFCommitFocusedReelAtIndex(self, -1, nil);
}

static void HookedTVFeedChannelDidUpdate(id self, SEL cmd, id ds, NSInteger action) {
    if (origTVFeedChannelDidUpdate) origTVFeedChannelDidUpdate(self, cmd, ds, action);
    OIFWriteBoolIvar(self, "_isTransitioningBetweenVideos", NO);
}

static BOOL gOIFCVTouchCancelHooked = NO;
static void HookedTVFeedViewDidLoad(id self, SEL cmd) {
    if (origTVFeedViewDidLoad) origTVFeedViewDidLoad(self, cmd);
    id cvObj = OIFReadIvar(self, "_collectionView");
    if ([cvObj isKindOfClass:[UICollectionView class]]) {
        UICollectionView *cv = (UICollectionView *)cvObj;
        if (!gOIFCVTouchCancelHooked) {
            gOIFCVTouchCancelHooked = YES;
            Class cvCls = [cv class];
            SEL tcSel = @selector(touchesShouldCancelInContentView:);
            Method m = class_getInstanceMethod(cvCls, tcSel);
            if (m) method_setImplementation(m, (IMP)HookedCVTouchesShouldCancel);
            else class_addMethod(cvCls, tcSel, (IMP)HookedCVTouchesShouldCancel, "B@:@");
        }
        UICollectionViewFlowLayout *flow = [[UICollectionViewFlowLayout alloc] init];
        flow.scrollDirection = UICollectionViewScrollDirectionVertical;
        flow.minimumLineSpacing = 0;
        flow.minimumInteritemSpacing = 0;
        flow.sectionInset = UIEdgeInsetsZero;
        [cv setCollectionViewLayout:flow animated:NO];
        cv.pagingEnabled = NO;
        cv.decelerationRate = UIScrollViewDecelerationRateFast;
        cv.showsVerticalScrollIndicator = NO;
        cv.showsHorizontalScrollIndicator = NO;
        cv.alwaysBounceVertical = YES;
        cv.alwaysBounceHorizontal = NO;
        cv.delaysContentTouches = NO;
        cv.canCancelContentTouches = YES;
        ReelsLog(@"REELS_FEED vertical layout bounds=%.0fx%.0f", cv.bounds.size.width, cv.bounds.size.height);
    }
    Ivar preIv = class_getInstanceVariable([self class], "_preloadController");
    if (preIv) { object_setIvar(self, preIv, nil); ReelsLog(@"REELS_FEED disabled _preloadController"); }
    Ivar wrIv = class_getInstanceVariable([self class], "_videoPlayerWorkingRangeController");
    if (wrIv) { object_setIvar(self, wrIv, nil); ReelsLog(@"REELS_FEED disabled _videoPlayerWorkingRangeController"); }
}

static id HookedTVFeedMostVisibleItem(id self, SEL cmd) {
    (void)cmd;
    NSArray *objs = OIFInvokeObj(self, "_listAdapterObjects");
    if (![objs isKindOfClass:[NSArray class]] || !objs.count) return nil;
    id cvObj = OIFReadIvar(self, "_collectionView");
    if (![cvObj isKindOfClass:[UICollectionView class]]) return objs.firstObject;
    UICollectionView *cv = (UICollectionView *)cvObj;
    CGFloat h = cv.bounds.size.height;
    if (h < 1.0f) return objs.firstObject;
    NSInteger idx = (NSInteger)llroundf((float)(cv.contentOffset.y / h));
    if (idx < 0) idx = 0;
    if (idx >= (NSInteger)objs.count) idx = (NSInteger)objs.count - 1;
    return objs[(NSUInteger)idx];
}

static double gOIFLastReelsLoadMoreTS = 0;
static void HookedTVFeedLoadMoreForOffset(id self, SEL cmd, CGPoint offset) {
    (void)cmd;
    if (gOIFReelsIsScrolling) return;
    double now = CFAbsoluteTimeGetCurrent();
    if (now - gOIFLastReelsLoadMoreTS < 2.0) return;
    id cvObj = OIFReadIvar(self, "_collectionView");
    id ds = OIFReadIvar(self, "_selectedChannelDataSource");
    if (![cvObj isKindOfClass:[UICollectionView class]] || !ds) return;
    UICollectionView *cv = (UICollectionView *)cvObj;
    CGFloat h = cv.bounds.size.height;
    CGFloat totalH = cv.contentSize.height;
    if (h > 1.0f && totalH > h && (offset.y + h * 3.0f) >= totalH) {
        gOIFLastReelsLoadMoreTS = now;
        OIFInvokeVoid(ds, "fetchIfNeeded");
    }
}

static void HookedTVFeedBeginFocus(id self, SEL cmd, id videoItem, BOOL animated) {
    (void)cmd;
    if (!videoItem) return;
    OIFWriteBoolIvar(self, "_isTransitioningBetweenVideos", NO);
    id cvObj = OIFReadIvar(self, "_collectionView");
    if ([cvObj isKindOfClass:[UICollectionView class]]) {
        ((UICollectionView *)cvObj).userInteractionEnabled = YES;
    }
    OIFInvokeVoid(self, "_didEndTransitionBetweenItems");
    id adapter = OIFReadIvar(self, "_listAdapter");
    SEL scrollSel = sel_registerName("scrollToObject:supplementaryKinds:scrollDirection:scrollPosition:animated:");
    if (adapter && [adapter respondsToSelector:scrollSel]) {
        ((void (*)(id, SEL, id, id, NSInteger, NSUInteger, BOOL))objc_msgSend)(
            adapter, scrollSel, videoItem, nil, 0, 2, animated);
    }
}

static void OIFCommitFocusedReelAtIndex(id self, NSInteger targetIdx, id explicitFeedItem) {
    if (!self) return;
    OIFWriteBoolIvar(self, "_isTransitioningBetweenVideos", NO);
    NSArray *objs = OIFInvokeObj(self, "_listAdapterObjects");
    if (![objs isKindOfClass:[NSArray class]] || !objs.count) return;

    id curObj = nil;
    id feedItem = explicitFeedItem;
    SEL vidItemSel = sel_registerName("_videoItemForFeedItem:");
    if (feedItem && [self respondsToSelector:vidItemSel]) {
        curObj = ((id (*)(id, SEL, id))objc_msgSend)(self, vidItemSel, feedItem);
    }
    if (!curObj && targetIdx >= 0 && targetIdx < (NSInteger)objs.count) {
        curObj = objs[(NSUInteger)targetIdx];
    }
    if (!curObj) {
        curObj = HookedTVFeedMostVisibleItem(self, sel_registerName("_mostVisibleItem"));
    }
    if (!curObj) return;

    NSUInteger curIdx = [objs indexOfObject:curObj];
    if (curIdx == NSNotFound) return;

    SEL scSel = sel_registerName("_videoSectionControllerForItem:");
    if (![self respondsToSelector:scSel]) return;

    id curSC = ((id (*)(id, SEL, id))objc_msgSend)(self, scSel, objs[curIdx]);
    if (!feedItem || feedItem == curObj) {
        feedItem = (curSC ? OIFInvokeObj(curSC, "_feedItem") : nil)
                ?: OIFInvokeObj(curObj, "feedItem")
                ?: OIFReadIvar(curObj, "_feedItem")
                ?: curObj;
    }
    if (origTVFeedSetFocusedItem && feedItem) {
        origTVFeedSetFocusedItem(self, sel_registerName("setFocusedFeedItem:"), feedItem);
    }
    NSString *curPK = [OIFInvokeObj(feedItem, "pk") description];

    NSMutableArray *toClean = [NSMutableArray array];
    NSUInteger lo = (curIdx > 3) ? (curIdx - 3) : 0;
    NSUInteger hi = MIN(objs.count, curIdx + 4);
    for (NSUInteger i = lo; i < hi; i++) {
        if (i == curIdx) continue;
        id sc = ((id (*)(id, SEL, id))objc_msgSend)(self, scSel, objs[i]);
        if (sc && OIFReadIvar(sc, "_videoPlayer")) {
            id p = OIFReadIvar(sc, "_videoPlayer");
            if (p) OIFInvokeVoid(p, "pause");
            [toClean addObject:sc];
        }
    }

    if (curSC && OIFReadIvar(curSC, "_videoPlayer") && curPK.length && [gOIFLastCommittedPK isEqualToString:curPK] && toClean.count == 0) {
        OIFInvokeVoid(curSC, "tryResumePlayback");
        return;
    }
    gOIFLastCommittedPK = [curPK copy];

    uint32_t commitGen = ++gOIFScrollCommitGen;
    BOOL started = (curSC && !OIFReadIvar(curSC, "_videoPlayer"));
    if (curSC && started) {
        OIFSetSectionCoverHidden(curSC, NO);
    }
    __weak id weakCurSC = curSC;
    NSArray *cleanCopy = [toClean copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (commitGen != gOIFScrollCommitGen || gOIFReelsIsScrolling) return;
        for (id oldSC in cleanCopy) {
            OIFForceReleaseSectionPlayer(oldSC);
        }
        id strongSC = weakCurSC;
        if (!strongSC) return;
        if (!OIFReadIvar(strongSC, "_videoPlayer")) {
            OIFCancelAllCDNVideoTasks();
            OIFSetSectionCoverHidden(strongSC, NO);
            SEL cfgSel = sel_registerName("_configureVideoPlayerIfNeededWithVideoLoadType:");
            if ([strongSC respondsToSelector:cfgSel]) {
                ((void (*)(id, SEL, int))objc_msgSend)(strongSC, cfgSel, 0);
            }
        }
        OIFInvokeVoid(strongSC, "tryResumePlayback");
    });

    if (curIdx + 5 >= objs.count) {
        id ds = OIFReadIvar(self, "_selectedChannelDataSource");
        if (ds) OIFInvokeVoid(ds, "fetchIfNeeded");
    }
    if (curPK.length) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            [[NSNotificationCenter defaultCenter] postNotificationName:@"OIFReelSeenNotification" object:curPK];
        });
    }
    ReelsLog(@"REELS_FOCUS cur=%lu total=%lu cleaned=%lu started=%d mem=%.1fMB",
             (unsigned long)curIdx, (unsigned long)objs.count, (unsigned long)toClean.count, started, OIFResidentMB());
}

static void HookedTVFeedSetFocusedItem(id self, SEL cmd, id feedItem) {
    (void)cmd;
    if (!feedItem) {
        if (origTVFeedSetFocusedItem) origTVFeedSetFocusedItem(self, cmd, nil);
        return;
    }
    if (OIFIsFeedScrollViewMoving(self)) return;
    OIFCommitFocusedReelAtIndex(self, -1, feedItem);
}

// === 4. IGTVVideoSectionController & Cell Cover/Chrome hooks ===
static const void *kOIFSecRestartedPKKey = &kOIFSecRestartedPKKey;
static const void *kOIFCellOverlayKey = &kOIFCellOverlayKey;
static const void *kOIFCellChromeHiddenKey = &kOIFCellChromeHiddenKey;
static const void *kOIFCellCoverURLKey = &kOIFCellCoverURLKey;
static const void *kOIFSecPlayingKey = &kOIFSecPlayingKey;

static void (*origTVSecOnFeedItemUpdated)(id, SEL, id) = NULL;
static void (*origTVSecConfigPlayer)(id, SEL, int) = NULL;
static void (*origTVSecDidEndDisplay)(id, SEL, id, id, id, NSInteger) = NULL;
static id (*origTVSecCellForItemAtIndex)(id, SEL, NSInteger) = NULL;
static void (*origTVSecVideoDidLoadInView)(id, SEL, id, id) = NULL;
static void (*origTVSecVideoDidPlay)(id, SEL, id) = NULL;
static void (*origTVSecDidScroll)(id, SEL, id, id) = NULL;
static void (*origTVSecConfigVisibility)(id, SEL, CGFloat) = NULL;
static void (*origTVCellLayoutSubviews)(id, SEL) = NULL;
static BOOL gOIFCellLayoutHooked = NO;

static void *HookedStaticLoadingInit(void *self, SEL cmd, CGRect frame) {
    IMP uiInit = class_getMethodImplementation([UIView class], @selector(initWithFrame:));
    void *res = uiInit ? ((void *(*)(void *, SEL, CGRect))uiInit)(self, cmd, frame) : NULL;
    if (res) {
        UIView *v = (__bridge UIView *)res;
        v.hidden = YES;
        v.alpha = 0.0f;
        v.userInteractionEnabled = NO;
    }
    return res;
}

static void HookedStaticLoadingNoop(id self, SEL cmd) { (void)self; (void)cmd; }
static void HookedStaticLoadingNoopWin(id self, SEL cmd, id win) { (void)self; (void)cmd; (void)win; }

static void HookedFullscreenLoadingSetLoading(id self, SEL cmd, BOOL loading) {
    (void)cmd; (void)loading;
    id sp = OIFReadIvar(self, "_spinner");
    if ([sp respondsToSelector:@selector(stopAnimating)]) [(UIActivityIndicatorView *)sp stopAnimating];
    if ([self isKindOfClass:[UIView class]]) {
        ((UIView *)self).hidden = YES;
        ((UIView *)self).alpha = 0.0f;
    }
}

static BOOL HookedTVSecCanSwipeAway(id self, SEL cmd) {
    (void)self; (void)cmd;
    return YES;
}

static void OIFHideCellLegacyChromeFast(UICollectionViewCell *cell) {
    if (!cell || objc_getAssociatedObject(cell, kOIFCellChromeHiddenKey)) return;
    SEL qSel = sel_registerName("setQuickTapControlsEnabled:");
    if ([cell respondsToSelector:qSel]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(cell, qSel, NO);
    }
    static const char * const cellIvars[] = {
        "_titleButton", "_creatorView", "_descriptionView", "_thumbnailView",
        "_socialContextView", "_controlsView", "_actionsBarView", "_previewView", NULL
    };
    for (int i = 0; cellIvars[i]; i++) {
        id v = OIFReadIvar(cell, cellIvars[i]);
        if ([v isKindOfClass:[UIView class]]) {
            UIView *uv = (UIView *)v;
            uv.hidden = YES; uv.alpha = 0.0f; uv.userInteractionEnabled = NO;
        }
    }
    id baseView = OIFReadIvar(cell, "_baseView");
    if (baseView) {
        Ivar qsIv = class_getInstanceVariable([baseView class], "_quickSkipController");
        if (qsIv) object_setIvar(baseView, qsIv, nil);
        static const char * const baseIvars[] = {
            "_rewindGradientView", "_fastForwardGradientView", "_overlayContainerView",
            "_topGradientView", "_bottomGradientView", "_overlayContentView",
            "_quickTapActionView", "_staticView", "_loadingView", "_dimmingView",
            "_closeButton", "_blockedButton", NULL
        };
        for (int i = 0; baseIvars[i]; i++) {
            id v = OIFReadIvar(baseView, baseIvars[i]);
            if ([v isKindOfClass:[UIView class]]) {
                UIView *uv = (UIView *)v;
                uv.hidden = YES; uv.alpha = 0.0f; uv.userInteractionEnabled = NO;
            }
        }
    }
    objc_setAssociatedObject(cell, kOIFCellChromeHiddenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static const void *kOIFSecLoadTSKey = &kOIFSecLoadTSKey;
static const void *kOIFSecSawZeroKey = &kOIFSecSawZeroKey;

static void OIFSetSectionCoverHidden(id sc, BOOL hidden) {
    if (!sc) return;
    objc_setAssociatedObject(sc, kOIFSecPlayingKey, @(hidden), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!hidden) {
        objc_setAssociatedObject(sc, kOIFSecSawZeroKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(sc, kOIFSecLoadTSKey, @(CFAbsoluteTimeGetCurrent()), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    id cell = OIFInvokeObj(sc, "_fullscreenCell");
    if ([cell isKindOfClass:[UICollectionViewCell class]]) {
        UIView *cov = [((UICollectionViewCell *)cell).contentView viewWithTag:99188];
        if (!cov) return;
        cov.hidden = hidden;
        cov.alpha = 1.0f;
    }
}

static void OIFPollCoverHideUntilFrameRendered(id sc, int attempt) {
    if (!sc || attempt > 240) return;
    id player = OIFReadIvar(sc, "_videoPlayer");
    if (!player) return;
    if ([objc_getAssociatedObject(sc, kOIFSecPlayingKey) boolValue]) return;

    SEL ctSel = sel_registerName("currentTime");
    double cur = [player respondsToSelector:ctSel] ? ((double (*)(id, SEL))objc_msgSend)(player, ctSel) : 0.0;

    BOOL sawZero = [objc_getAssociatedObject(sc, kOIFSecSawZeroKey) boolValue];
    if (!sawZero && cur >= 0.0 && cur < 0.22) {
        sawZero = YES;
        objc_setAssociatedObject(sc, kOIFSecSawZeroKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    if (sawZero && cur >= 0.016 && cur < 1.50) {
        OIFSetSectionCoverHidden(sc, YES);
        return;
    }
    __weak id weakSC = sc;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.016 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        OIFPollCoverHideUntilFrameRendered(weakSC, attempt + 1);
    });
}

static void HookedTVCellLayoutSubviews(id self, SEL cmd) {
    if (origTVCellLayoutSubviews) origTVCellLayoutSubviews(self, cmd);
    if (![self isKindOfClass:[UICollectionViewCell class]]) return;
    UICollectionViewCell *cell = (UICollectionViewCell *)self;
    CGRect b = cell.contentView.bounds;
    UIView *cov = [cell.contentView viewWithTag:99188];
    if (cov) {
        cov.frame = b;
        if (!cov.hidden) [cell.contentView bringSubviewToFront:cov];
    }
    OIFReelsOverlayView *ov = objc_getAssociatedObject(cell, kOIFCellOverlayKey);
    if (ov) {
        ov.frame = b;
        [cell.contentView bringSubviewToFront:ov];
    }
}

static id HookedTVSecCellForItemAtIndex(id self, SEL cmd, NSInteger index) {
    id cell = origTVSecCellForItemAtIndex ? origTVSecCellForItemAtIndex(self, cmd, index) : nil;
    if (![cell isKindOfClass:[UICollectionViewCell class]]) return cell;

    if (!gOIFCellLayoutHooked) {
        gOIFCellLayoutHooked = YES;
        Method lm = class_getInstanceMethod([cell class], @selector(layoutSubviews));
        if (lm) origTVCellLayoutSubviews = (void (*)(id, SEL))method_setImplementation(lm, (IMP)HookedTVCellLayoutSubviews);
    }

    UICollectionViewCell *uCell = (UICollectionViewCell *)cell;
    OIFHideCellLegacyChromeFast(uCell);
    UIView *cv = uCell.contentView;

    UIImageView *coverView = (UIImageView *)[cv viewWithTag:99188];
    if (!coverView) {
        coverView = [[UIImageView alloc] initWithFrame:cv.bounds];
        coverView.tag = 99188;
        coverView.contentMode = OIFFullscreenLayoutEnabled() ? UIViewContentModeScaleAspectFit : UIViewContentModeScaleAspectFill;
        coverView.clipsToBounds = YES;
        coverView.userInteractionEnabled = NO;
        coverView.backgroundColor = [UIColor blackColor];
        coverView.opaque = YES;
        [cv addSubview:coverView];
    }
    coverView.frame = cv.bounds;

    id item = OIFInvokeObj(self, "_feedItem");
    NSString *covURL = OIFExtractFeedItemCoverURL(item);
    objc_setAssociatedObject(uCell, kOIFCellCoverURLKey, covURL, OBJC_ASSOCIATION_COPY_NONATOMIC);
    if (covURL.length) {
        UIImage *cached = OIFCachedImageForURL(covURL);
        if (cached) {
            coverView.image = cached;
        } else {
            coverView.image = nil;
            [[NSNotificationCenter defaultCenter] postNotificationName:@"OIFPreloadImageURLNotification" object:covURL];
            __weak UICollectionViewCell *weakCell = uCell;
            __weak UIImageView *weakCov = coverView;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                UICollectionViewCell *sc = weakCell;
                UIImageView *iv = weakCov;
                if (!sc || !iv) return;
                NSString *cur = objc_getAssociatedObject(sc, kOIFCellCoverURLKey);
                if ([cur isEqualToString:covURL] && !iv.image) iv.image = OIFCachedImageForURL(covURL);
            });
        }
    } else {
        coverView.image = nil;
    }

    BOOL isPlaying = (OIFReadIvar(self, "_videoPlayer") != nil) &&
                     [objc_getAssociatedObject(self, kOIFSecPlayingKey) boolValue];
    coverView.hidden = isPlaying;

    OIFReelsOverlayView *ov = objc_getAssociatedObject(cell, kOIFCellOverlayKey);
    if (!ov) {
        ov = [[OIFReelsOverlayView alloc] initWithFrame:cv.bounds];
        ov.tag = 99181;
        [cv addSubview:ov];
        objc_setAssociatedObject(cell, kOIFCellOverlayKey, ov, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    ov.frame = cv.bounds;
    ov.sectionController = self;
    [cv bringSubviewToFront:ov];

    BOOL audioOn = OIFReadBoolIvar(self, "_audioEnabled");
    BOOL paused = OIFReadBoolIvar(self, "_isPausedByUser");
    [ov configureWithFeedItem:item isMuted:!audioOn isPaused:paused];
    return cell;
}

static void HookedTVSecVideoDidLoadInView(id self, SEL cmd, id player, id view) {
    if (origTVSecVideoDidLoadInView) origTVSecVideoDidLoadInView(self, cmd, player, view);
    id cell = OIFInvokeObj(self, "_fullscreenCell");
    if ([cell isKindOfClass:[UICollectionViewCell class]]) {
        UIView *cv = ((UICollectionViewCell *)cell).contentView;
        UIView *cov = [cv viewWithTag:99188];
        OIFReelsOverlayView *ov = objc_getAssociatedObject(cell, kOIFCellOverlayKey);
        if (cov && !cov.hidden) [cv bringSubviewToFront:cov];
        if (ov) [cv bringSubviewToFront:ov];
    }
    OIFPollCoverHideUntilFrameRendered(self, 0);
}

static void HookedTVSecVideoDidPlay(id self, SEL cmd, id player) {
    if (origTVSecVideoDidPlay) origTVSecVideoDidPlay(self, cmd, player);
    OIFPollCoverHideUntilFrameRendered(self, 0);
}

static void HookedTVSecDidScroll(id self, SEL cmd, id adapter, id sc) {
    if (gOIFReelsIsScrolling) return;
    if (origTVSecDidScroll) origTVSecDidScroll(self, cmd, adapter, sc);
}

static void HookedTVSecConfigVisibility(id self, SEL cmd, CGFloat vis) {
    if (gOIFReelsIsScrolling) return;
    if (origTVSecConfigVisibility) origTVSecConfigVisibility(self, cmd, vis);
}

static void OIFForceReleaseSectionPlayer(id sc) {
    if (!sc) return;
    OIFSetSectionCoverHidden(sc, NO);
    id p = OIFReadIvar(sc, "_videoPlayer");
    if (p) {
        OIFInvokeVoid(p, "pause");
    }
    OIFInvokeVoid(sc, "_cleanupVideoPlayerIfNeeded");
}

static void HookedTVSecConfigPlayer(id self, SEL cmd, int loadType) {
    if (gOIFReelsIsScrolling) return;
    id del = OIFReadIvar(self, "_delegate");
    id focused = del ? (OIFInvokeObj(del, "focusedFeedItem") ?: OIFReadIvar(del, "_focusedFeedItem")) : nil;
    id item = OIFInvokeObj(self, "_feedItem");
    if (focused && item) {
        NSString *fpk = [OIFInvokeObj(focused, "pk") description] ?: @"";
        NSString *ipk = [OIFInvokeObj(item, "pk") description] ?: @"";
        if (fpk.length && ipk.length && ![fpk isEqualToString:ipk]) return;
    } else if (!focused) {
        SEL secSel = sel_registerName("section");
        if ([self respondsToSelector:secSel]) {
            NSInteger secIdx = ((NSInteger (*)(id, SEL))objc_msgSend)(self, secSel);
            if (secIdx > 0) return;
        }
    }
    if (origTVSecConfigPlayer) origTVSecConfigPlayer(self, cmd, loadType);
}

static void HookedTVSecDidEndDisplay(id self, SEL cmd, id adapter, id sc, id cell, NSInteger idx) {
    if (origTVSecDidEndDisplay) origTVSecDidEndDisplay(self, cmd, adapter, sc, cell, idx);
    OIFSetSectionCoverHidden(self, NO);
    id p = OIFReadIvar(self, "_videoPlayer");
    if (p) {
        OIFInvokeVoid(p, "pause");
        __weak id weakSC = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.20 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            id strongSC = weakSC;
            if (!strongSC) return;
            if (gOIFReelsIsScrolling) return;
            if (!OIFReadBoolIvar(strongSC, "_isVisible") && OIFReadIvar(strongSC, "_videoPlayer")) {
                OIFForceReleaseSectionPlayer(strongSC);
            }
        });
    }
}

static void HookedTVSecOnFeedItemUpdated(id self, SEL cmd, id updatedItem) {
    if (origTVSecOnFeedItemUpdated) origTVSecOnFeedItemUpdated(self, cmd, updatedItem);
    if (gOIFReelsIsScrolling) return;
    BOOL isVis = OIFReadBoolIvar(self, "_isVisible");
    if (!isVis) {
        id vidView = OIFReadIvar(self, "_videoView");
        if ([vidView isKindOfClass:[UIView class]]) {
            UIView *v = (UIView *)vidView;
            isVis = (v.window != nil && !v.hidden && v.alpha > 0.01f);
        }
    }
    if (!isVis) return;
    id item = updatedItem ?: OIFInvokeObj(self, "_feedItem");
    id vid = OIFInvokeObj(item, "video");
    if (!vid) return;
    NSString *pk = [OIFInvokeObj(item, "pk") description] ?: @"";
    NSString *prevPK = objc_getAssociatedObject(self, kOIFSecRestartedPKKey);
    if (pk.length && [prevPK isEqualToString:pk]) return;
    id player = OIFReadIvar(self, "_videoPlayer");
    id curVid = player ? (OIFInvokeObj(player, "video") ?: OIFReadIvar(player, "_video")) : nil;
    if (!player || !curVid) {
        if (pk.length) objc_setAssociatedObject(self, kOIFSecRestartedPKKey, pk, OBJC_ASSOCIATION_COPY_NONATOMIC);
        ReelsLog(@"REELS_SEC_UPDATE late video arrived pk=%@ hadPlayer=%d -> restart", pk, player != nil);
        OIFInvokeVoid(self, "_cleanupVideoPlayerIfNeeded");
        SEL cfgSel = sel_registerName("_configureVideoPlayerIfNeededWithVideoLoadType:");
        if ([self respondsToSelector:cfgSel]) ((void (*)(id, SEL, int))objc_msgSend)(self, cfgSel, 0);
        OIFInvokeVoid(self, "tryResumePlayback");
    }
}

// === 5. Direct entry on mediaType == 2 (xma_clip / video) ===
static void (*origDirectSingleTapContent)(id, SEL, id) = NULL;
static void HookedDirectSingleTapContent(id self, SEL cmd, id cell) {
    id vm = OIFInvokeObj(self, "viewModel") ?: OIFReadIvar(self, "_viewModel");
    id feedItem = OIFInvokeObj(vm, "feedItem");
    BOOL dispVid = NO;
    SEL dvSel = sel_registerName("displaysVideoIndicator");
    if (vm && [vm respondsToSelector:dvSel]) {
        dispVid = ((BOOL (*)(id, SEL))objc_msgSend)(vm, dvSel);
    }

    NSInteger mediaType = 0;
    SEL mtSel = sel_registerName("mediaType");
    if (feedItem && [feedItem respondsToSelector:mtSel]) {
        mediaType = ((NSInteger (*)(id, SEL))objc_msgSend)(feedItem, mtSel);
    }

    if (feedItem && (mediaType == 2 || dispVid)) {
        NSString *pk = [OIFInvokeObj(feedItem, "pk") description];
        if (pk.length) {
            id comps = OIFInvokeObj(self, "components") ?: OIFReadIvar(self, "_components");
            id userSession = OIFInvokeObj(comps, "userSession") ?: OIFReadIvar(comps, "_userSession");
            id contentView = OIFInvokeObj(cell, "messageContentView");
            UIView *fromView = [contentView isKindOfClass:[UIView class]] ? (UIView *)contentView : nil;
            UIViewController *hostVC = OIFInvokeObj(self, "viewController") ?: OIFReadIvar(self, "_viewController");
            ReelsLog(@"DIRECT_TAP_REEL pk=%@ mt=%ld", pk, (long)mediaType);
            OIFPresentReelsViewer(pk, userSession, fromView, hostVC, YES);
            return;
        }
    }
    if (origDirectSingleTapContent) origDirectSingleTapContent(self, cmd, cell);
}

// === 6. TabBar Reels button at index 1 + index mapping ===
static const void *kOIFReelsTabBtnKey = &kOIFReelsTabBtnKey;
static const void *kOIFReelsActionTargetKey = &kOIFReelsActionTargetKey;
static void (*origTabBarInitVCs)(id, SEL, id, NSInteger, id) = NULL;
static void (*origTabBarSetSelectedIdx)(id, SEL, NSInteger) = NULL;
// === Main Feed Top NavBar: (+) next to Camera on left, Heart on right ===
static __weak id gOIFTabBarController = nil;
@interface OIFMainNavHelper : NSObject
@end
@implementation OIFMainNavHelper
+ (instancetype)shared {
    static OIFMainNavHelper *h = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ h = [OIFMainNavHelper new]; });
    return h;
}
- (void)triggerHiddenTabAtIndex:(NSInteger)idx {
    id tbc = gOIFTabBarController;
    id tb = tbc ? (OIFReadIvar(tbc, "_tabBar") ?: OIFInvokeObj(tbc, "tabBar")) : nil;
    NSArray *btns = tb ? (OIFReadIvar(tb, "_tabButtons") ?: OIFInvokeObj(tb, "tabButtons")) : nil;
    if ([btns isKindOfClass:[NSArray class]] && idx < (NSInteger)btns.count) {
        id b = btns[idx];
        if ([b isKindOfClass:[UIControl class]]) {
            UIControl *ctrl = (UIControl *)b;
            dispatch_async(dispatch_get_main_queue(), ^{
                BOOL prevEn = ctrl.userInteractionEnabled;
                CGFloat prevAlpha = ctrl.alpha;
                ctrl.userInteractionEnabled = YES;
                ctrl.alpha = 0.01;
                [ctrl sendActionsForControlEvents:UIControlEventTouchUpInside];
                ctrl.alpha = prevAlpha;
                ctrl.userInteractionEnabled = prevEn;
            });
            return;
        }
    }
    NSInteger logicalIdx = (idx == 4) ? 3 : ((idx == 3) ? 2 : -1);
    SEL selTab = sel_registerName("setSelectedTabBarItemIndex:");
    if (logicalIdx >= 0 && tbc && [tbc respondsToSelector:selTab]) {
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(tbc, selTab, logicalIdx);
    }
}
- (void)onPlusTap {
    id tbc = gOIFTabBarController;
    if (!tbc) return;
    const char *voidSels[] = { "_cameraButtonPressed", "_cameraButtonTapped", "_presentCamera" };
    for (size_t i = 0; i < 3; i++) {
        SEL s = sel_registerName(voidSels[i]);
        if ([tbc respondsToSelector:s]) {
            ((void (*)(id, SEL))objc_msgSend)(tbc, s);
            return;
        }
    }
    const char *argSels[] = { "_didTapCameraButton:", "_didTapCamera:" };
    id camBtn = OIFReadIvar(tbc, "_cameraButton");
    for (size_t i = 0; i < 2; i++) {
        SEL s = sel_registerName(argSels[i]);
        if ([tbc respondsToSelector:s]) {
            ((void (*)(id, SEL, id))objc_msgSend)(tbc, s, camBtn);
            return;
        }
    }
    SEL openModeEP = sel_registerName("_openCameraWithMode:entryPoint:");
    if ([tbc respondsToSelector:openModeEP]) {
        ((void (*)(id, SEL, NSInteger, NSInteger))objc_msgSend)(tbc, openModeEP, 0, 0);
        return;
    }
    SEL openMode = sel_registerName("_openCameraWithMode:");
    if ([tbc respondsToSelector:openMode]) {
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(tbc, openMode, 0);
        return;
    }
}
- (void)onHeartTap { [self triggerHiddenTabAtIndex:4]; }
@end

static void OIFApplyMainFeedNavBar(UIViewController *vc);

static void (*origMainFeedViewWillAppear)(id, SEL, BOOL) = NULL;
static void HookedMainFeedViewWillAppear(id self, SEL cmd, BOOL animated) {
    if (origMainFeedViewWillAppear) origMainFeedViewWillAppear(self, cmd, animated);
    if ([self isKindOfClass:[UIViewController class]]) OIFApplyMainFeedNavBar((UIViewController *)self);
}

static void (*origMainFeedViewWillDisappear)(UIViewController *, SEL, BOOL) = NULL;
static void HookedMainFeedViewWillDisappear(UIViewController *screen, SEL cmd, BOOL animated) {
    if (OIFFullscreenLayoutEnabled()) {
        UINavigationBar *bar = screen.navigationController.navigationBar;
        [bar viewWithTag:99191].hidden = YES;
        [bar viewWithTag:99192].hidden = YES;
    }
    origMainFeedViewWillDisappear(screen, cmd, animated);
}

static void (*origMainFeedViewDidLayout)(id, SEL) = NULL;
static void HookedMainFeedViewDidLayout(id self, SEL cmd) {
    if (origMainFeedViewDidLayout) origMainFeedViewDidLayout(self, cmd);
    if ([self isKindOfClass:[UIViewController class]]) {
        OIFFullscreenLayoutMainFeed(self);
        OIFApplyMainFeedNavBar(self);
    }
}

static void (*origMainFeedViewDidAppear)(id, SEL, BOOL) = NULL;
static void HookedMainFeedViewDidAppear(id self, SEL cmd, BOOL animated) {
    if (origMainFeedViewDidAppear) origMainFeedViewDidAppear(self, cmd, animated);
    if ([self isKindOfClass:[UIViewController class]]) OIFApplyMainFeedNavBar((UIViewController *)self);
}

static void OIFApplyMainFeedNavBar(UIViewController *vc) {
    UINavigationBar *nb = vc.navigationController.navigationBar;
    if (!nb) return;
    UIColor *dark = [UIColor colorWithWhite:0.10 alpha:1.0];

    void (^applyNavBar)(void) = ^{
        UINavigationController *navigation = vc.navigationController;
        UINavigationBar *bar = navigation.navigationBar;
        if (!bar || (OIFFullscreenLayoutEnabled() && navigation.topViewController != vc)) return;
        CGFloat bw = bar.bounds.size.width;
        CGFloat bh = bar.bounds.size.height;

        // Capture & hide _headerController._directButton directly (prevents launch flash)
        id hdr = OIFReadIvar(vc, "_headerController");
        id dirBtn = hdr ? (OIFReadIvar(hdr, "_directButton") ?: OIFInvokeObj(hdr, "directButton")) : nil;
        if ([dirBtn isKindOfClass:[UIView class]]) {
            UIView *dv = (UIView *)dirBtn;
            if ([dv isKindOfClass:[UIControl class]]) {
                OIFRegisterNativeDirectAction(nil, NULL, (UIControl *)dv);
            }
            dv.hidden = YES;
            dv.alpha = 0.0;
            dv.userInteractionEnabled = NO;
        }

        // Capture & hide right-side Direct button recursively in navigationBar
        NSMutableArray *stack = [bar.subviews mutableCopy];
        NSMutableArray *dbg = [NSMutableArray array];
        while (stack.count > 0) {
            UIView *v = stack.lastObject;
            [stack removeLastObject];
            if (v.tag == 99191 || v.tag == 99192) continue;
            CGRect f = [v convertRect:v.bounds toView:bar];
            if (f.origin.x > bw * 0.65 && f.size.width > 8.0 && f.size.width < 110.0) {
                [dbg addObject:[NSString stringWithFormat:@"%@(%.0f,%.0f)", NSStringFromClass([v class]), f.origin.x, f.size.width]];
                if ([v isKindOfClass:[UIControl class]]) {
                    OIFRegisterNativeDirectAction(nil, NULL, (UIControl *)v);
                    v.hidden = YES;
                    v.alpha = 0.0;
                    v.userInteractionEnabled = NO;
                } else if ([NSStringFromClass([v class]) rangeOfString:@"Direct" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                           [NSStringFromClass([v class]) rangeOfString:@"Button" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                    v.hidden = YES;
                    v.alpha = 0.0;
                    v.userInteractionEnabled = NO;
                }
            }
            if (v.subviews.count > 0 && v.tag != 99191 && v.tag != 99192) {
                [stack addObjectsFromArray:v.subviews];
            }
        }
        static BOOL sNavDbgLogged = NO;
        if (!sNavDbgLogged && dbg.count > 0) {
            sNavDbgLogged = YES;
            ReelsLog(@"NAVBAR_RIGHT_DEBUG %@", [dbg componentsJoinedByString:@" "]);
        }

        // Top-left (+) button: slightly higher
        UIButton *plusBtn = (UIButton *)[bar viewWithTag:99191];
        if (!plusBtn) {
            plusBtn = [UIButton buttonWithType:UIButtonTypeCustom];
            plusBtn.tag = 99191;
            plusBtn.tintColor = dark;
            [plusBtn setImage:OIFIconPlusNav(dark) forState:UIControlStateNormal];
            [plusBtn addTarget:[OIFMainNavHelper shared] action:@selector(onPlusTap) forControlEvents:UIControlEventTouchUpInside];
            [bar addSubview:plusBtn];
        }
        plusBtn.hidden = NO;
        plusBtn.frame = CGRectMake(50.0, (bh - 32.0) * 0.5, 32.0, 32.0);
        [bar bringSubviewToFront:plusBtn];

        // Top-right Heart button cleanly replacing hidden Direct button
        UIButton *heartBtn = (UIButton *)[bar viewWithTag:99192];
        if (!heartBtn) {
            heartBtn = [UIButton buttonWithType:UIButtonTypeCustom];
            heartBtn.tag = 99192;
            heartBtn.tintColor = dark;
            [heartBtn setImage:OIFIconHeartNav(dark) forState:UIControlStateNormal];
            [heartBtn addTarget:[OIFMainNavHelper shared] action:@selector(onHeartTap) forControlEvents:UIControlEventTouchUpInside];
            [bar addSubview:heartBtn];
        }
        heartBtn.hidden = NO;
        heartBtn.frame = CGRectMake(bw - 42.0, (bh - 32.0) * 0.5, 32.0, 32.0);
        OIFFullscreenLayoutMainFeedButtons(vc, bar, plusBtn, heartBtn);
        [bar bringSubviewToFront:heartBtn];
    };
    applyNavBar();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), applyNavBar);
}


static void OIFZeroFloatIvar(id obj, const char *name) {
    if (!obj || !name) return;
    Ivar iv = class_getInstanceVariable([obj class], name);
    if (!iv) return;
    const char *enc = ivar_getTypeEncoding(iv);
    if (!enc) return;
    ptrdiff_t off = ivar_getOffset(iv);
    uint8_t *base = (uint8_t *)(__bridge void *)obj;
    if (enc[0] == 'f') *(float *)(base + off) = 0.0f;
    else if (enc[0] == 'd') *(double *)(base + off) = 0.0;
}

static id HookedDirectInboxCreateMessageBanner(id self, SEL cmd, NSInteger footerType) {
    (void)cmd; (void)footerType;
    OIFZeroFloatIvar(self, "_bottomBarHeight");
    return nil;
}

static void OIFLayoutDirectDockAndHideFooter(UIViewController *vc) {
    OIFZeroFloatIvar(vc, "_bottomBarHeight");

    id bannerObj = OIFReadIvar(vc, "_messageBanner");
    if ([bannerObj isKindOfClass:[UIView class]]) {
        UIView *mb = (UIView *)bannerObj;
        mb.hidden = YES;
        mb.alpha = 0.0;
        mb.userInteractionEnabled = NO;
        mb.frame = CGRectZero;
        [mb removeFromSuperview];
    }

    UIView *v = vc.view;
    if (!v) return;

    // Expand IGDirectInboxViewController's _collectionView to full height (eliminates the 45pt bottom white plate)
    id cvObj = OIFReadIvar(vc, "_collectionView");
    if ([cvObj isKindOfClass:[UIScrollView class]]) {
        UIScrollView *cv = (UIScrollView *)cvObj;
        CGRect vb = v.bounds;
        if (vb.size.height > 100.0 && fabs(cv.frame.size.height - vb.size.height) > 0.5) {
            if (OIFFullscreenLayoutEnabled() && cv.superview != v) {
                CGRect frame = cv.frame;
                if (cv.superview) frame.size.height = CGRectGetHeight(cv.superview.bounds);
                cv.frame = frame;
            } else {
                cv.frame = vb;
            }
        }
        OIFFullscreenLayoutDirectInbox(vc, cv);
        UIEdgeInsets ins = cv.contentInset;
        CGFloat bottomInset = OIFFullscreenLayoutEnabled() ? 76.0 : 58.0;
        if (ins.bottom < bottomInset) {
            ins.bottom = bottomInset;
            cv.contentInset = ins;
        }
    }

    for (UIView *sub in [v.subviews copy]) {
        if (sub.tag == 99195 || [sub isKindOfClass:[UICollectionView class]] || [sub isKindOfClass:[UITableView class]]) continue;
        NSString *cls = NSStringFromClass([sub class]);
        if ([cls rangeOfString:@"Footer" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [cls rangeOfString:@"Banner" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [sub isKindOfClass:[UITabBar class]]) {
            sub.hidden = YES;
            sub.alpha = 0.0;
            sub.userInteractionEnabled = NO;
            sub.frame = CGRectZero;
            [sub removeFromSuperview];
        }
    }

    UIView *host = vc.navigationController.view ?: v;
    UIView *dock = [host viewWithTag:99195] ?: [v viewWithTag:99195];
    if (!dock) {
        dock = OIFCreateDirectFloatingDock(vc);
        dock.tag = 99195;
        dock.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin;
        [host addSubview:dock];
    } else if (dock.superview != host) {
        [host addSubview:dock];
    }

    BOOL isInboxTop = (!vc.navigationController || vc.navigationController.topViewController == vc);
    dock.hidden = !isInboxTop;
    CGFloat hh = host.bounds.size.height;
    dock.layer.zPosition = 9999.0;
    CGFloat offset = OIFFloatingDockOffset(OIFGetFeedDockBottomOffset());
    dock.center = CGPointMake(host.bounds.size.width * 0.5, hh - offset);
    [host bringSubviewToFront:dock];
}

static void (*origDirectInboxViewDidLoad)(id, SEL) = NULL;
static void HookedDirectInboxViewDidLoad(id self, SEL cmd) {
    OIFZeroFloatIvar(self, "_bottomBarHeight");
    if (origDirectInboxViewDidLoad) origDirectInboxViewDidLoad(self, cmd);
    if ([self isKindOfClass:[UIViewController class]]) OIFLayoutDirectDockAndHideFooter((UIViewController *)self);
}

static void (*origDirectInboxViewWillAppear)(id, SEL, BOOL) = NULL;
static void HookedDirectInboxViewWillAppear(id self, SEL cmd, BOOL animated) {
    OIFZeroFloatIvar(self, "_bottomBarHeight");
    if (origDirectInboxViewWillAppear) origDirectInboxViewWillAppear(self, cmd, animated);
    if ([self isKindOfClass:[UIViewController class]]) {
        UIViewController *vc = (UIViewController *)self;
        OIFLayoutDirectDockAndHideFooter(vc);
        UIView *host = vc.navigationController.view ?: vc.view;
        UIView *dock = [host viewWithTag:99195] ?: [vc.view viewWithTag:99195];
        if (dock) OIFNotifyDirectDockAppeared(dock);
    }
}

static void (*origDirectInboxViewDidAppear)(id, SEL, BOOL) = NULL;
static void HookedDirectInboxViewDidAppear(id self, SEL cmd, BOOL animated) {
    if (origDirectInboxViewDidAppear) origDirectInboxViewDidAppear(self, cmd, animated);
    if ([self isKindOfClass:[UIViewController class]]) {
        UIViewController *vc = (UIViewController *)self;
        OIFLayoutDirectDockAndHideFooter(vc);
        UIView *host = vc.navigationController.view ?: vc.view;
        UIView *dock = [host viewWithTag:99195] ?: [vc.view viewWithTag:99195];
        if (dock) OIFNotifyDirectDockAppeared(dock);
    }
}

static void (*origDirectInboxViewDidLayout)(id, SEL) = NULL;
static void HookedDirectInboxViewDidLayout(id self, SEL cmd) {
    OIFZeroFloatIvar(self, "_bottomBarHeight");
    if (origDirectInboxViewDidLayout) origDirectInboxViewDidLayout(self, cmd);
    if ([self isKindOfClass:[UIViewController class]]) OIFLayoutDirectDockAndHideFooter((UIViewController *)self);
}

static void (*origDirectInboxViewWillDisappear)(id, SEL, BOOL) = NULL;
static void HookedDirectInboxViewWillDisappear(id self, SEL cmd, BOOL animated) {
    if (origDirectInboxViewWillDisappear) origDirectInboxViewWillDisappear(self, cmd, animated);
    if ([self isKindOfClass:[UIViewController class]]) {
        UIViewController *vc = (UIViewController *)self;
        UIView *host = vc.navigationController.view ?: vc.view;
        UIView *dock = [host viewWithTag:99195] ?: [vc.view viewWithTag:99195];
        if (dock) dock.hidden = YES;
    }
}

static void OIFScrollDirectThreadToBottom(UIViewController *vc) {
    if (!vc) return;
    SEL sbSel = sel_registerName("scrollToBottomAnimated:");
    if ([vc respondsToSelector:sbSel]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(vc, sbSel, NO);
        return;
    }
    id cvObj = OIFInvokeObj(vc, "collectionView") ?: OIFReadIvar(vc, "_collectionView");
    if ([cvObj isKindOfClass:[UIScrollView class]]) {
        UIScrollView *sv = (UIScrollView *)cvObj;
        if (sv.isDragging || sv.isTracking || sv.isDecelerating) return;
        CGFloat maxY = sv.contentSize.height - sv.bounds.size.height + sv.contentInset.bottom;
        CGFloat minY = -sv.contentInset.top;
        CGFloat targetY = MAX(minY, maxY);
        if (sv.contentOffset.y < targetY - 2.0) {
            [sv setContentOffset:CGPointMake(sv.contentOffset.x, targetY) animated:NO];
        }
    }
}

static void (*origDirectThreadViewDidAppear)(id, SEL, BOOL) = NULL;
static void HookedDirectThreadViewDidAppear(id self, SEL cmd, BOOL animated) {
    if (origDirectThreadViewDidAppear) origDirectThreadViewDidAppear(self, cmd, animated);
    if (![self isKindOfClass:[UIViewController class]]) return;
    UIViewController *vc = (UIViewController *)self;
    OIFScrollDirectThreadToBottom(vc);
    __weak UIViewController *weakVC = vc;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        OIFScrollDirectThreadToBottom(weakVC);
    });
}


static void (*origScrollViewSetOffset)(id, SEL, CGPoint, BOOL) = NULL;
static void HookedScrollViewSetOffset(id self, SEL cmd, CGPoint offset, BOOL animated) {
    if (animated && OIFShouldSuppressDirectSlide()) {
        animated = NO;
    }
    if (origScrollViewSetOffset) origScrollViewSetOffset(self, cmd, offset, animated);
}

static id (*origTabBarBtnAtIdx)(id, SEL, NSInteger) = NULL;
static void (*origTabBarLayoutSubviews)(id, SEL) = NULL;

static void HookedTabBarLayoutSubviews(id self, SEL cmd) {
    if (origTabBarLayoutSubviews) origTabBarLayoutSubviews(self, cmd);
    if (![self isKindOfClass:[UIView class]]) return;
    UIView *tb = (UIView *)self;
    tb.backgroundColor = [UIColor clearColor];
    tb.opaque = NO;

    id backdrop = OIFReadIvar(self, "_backdropTabBar");
    if ([backdrop isKindOfClass:[UIView class]]) {
        ((UIView *)backdrop).hidden = YES;
    }
    for (UIView *sub in tb.subviews) {
        if (sub.tag == 99183 || sub.tag == 99184) continue;
        if (![sub isKindOfClass:[UIControl class]] && sub.bounds.size.height <= 2.0) {
            sub.hidden = YES; // hide top hairline separator
        }
    }

    NSArray *btns = OIFReadIvar(self, "_tabButtons") ?: OIFInvokeObj(self, "tabButtons");
    NSInteger selIdx = 0;
    if ([btns isKindOfClass:[NSArray class]]) {
        for (NSUInteger i = 0; i < btns.count; i++) {
            if ([btns[i] isKindOfClass:[UIControl class]] && ((UIControl *)btns[i]).selected) {
                selIdx = (NSInteger)i;
                break;
            }
        }
        OIFUpdateFeedGlassDock(tb, btns, selIdx);
    }
}

@interface OIFReelsTabActionTarget : NSObject
@property (nonatomic, weak) UIViewController *tabBarVC;
@end

@implementation OIFReelsTabActionTarget
- (void)onReelsTabTapped:(id)sender {
    (void)sender;
    UIViewController *vc = self.tabBarVC;
    id userSession = OIFInvokeObj(vc, "userSession") ?: OIFReadIvar(vc, "_userSession");
    ReelsLog(@"TABBAR_REELS_TAP vc=%@", vc ? NSStringFromClass([vc class]) : @"nil");
    OIFPresentReelsViewer(@"reels_tab", userSession, nil, vc, NO);
}
@end

static UIImage *OIFMakeReelsIcon(BOOL selected) {
    CGSize sz = CGSizeMake(24.0f, 24.0f);
    UIGraphicsBeginImageContextWithOptions(sz, NO, 0.0f);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    UIColor *strokeCol = [UIColor blackColor];
    [strokeCol setStroke];
    [strokeCol setFill];

    CGRect box = CGRectInset(CGRectMake(2.0f, 2.0f, 20.0f, 20.0f), 0.5f, 0.5f);
    UIBezierPath *roundBox = [UIBezierPath bezierPathWithRoundedRect:box cornerRadius:5.0f];
    roundBox.lineWidth = selected ? 2.2f : 1.7f;
    [roundBox stroke];

    CGFloat topY = CGRectGetMinY(box) + 5.5f;
    CGContextMoveToPoint(ctx, CGRectGetMinX(box), topY);
    CGContextAddLineToPoint(ctx, CGRectGetMaxX(box), topY);
    CGContextSetLineWidth(ctx, 1.5f);
    CGContextStrokePath(ctx);

    for (CGFloat x = CGRectGetMinX(box) + 4.5f; x < CGRectGetMaxX(box) - 2.0f; x += 5.5f) {
        CGContextMoveToPoint(ctx, x, CGRectGetMinY(box));
        CGContextAddLineToPoint(ctx, x + 2.5f, topY);
        CGContextStrokePath(ctx);
    }

    UIBezierPath *tri = [UIBezierPath bezierPath];
    [tri moveToPoint:CGPointMake(10.0f, 11.0f)];
    [tri addLineToPoint:CGPointMake(10.0f, 17.5f)];
    [tri addLineToPoint:CGPointMake(16.0f, 14.25f)];
    [tri closePath];
    if (selected) [tri fill];
    else { tri.lineWidth = 1.6f; [tri stroke]; }

    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

static NSInteger OIFMapLogicalTabIndexToArray(id tabBar, NSInteger idx) {
    if (idx < 0) return idx;
    UIView *reelsBtn = objc_getAssociatedObject(tabBar, kOIFReelsTabBtnKey);
    NSArray *btns = OIFReadIvar(tabBar, "_tabButtons") ?: OIFInvokeObj(tabBar, "tabButtons");
    if (!reelsBtn || ![btns isKindOfClass:[NSArray class]]) return idx;
    NSUInteger reelsPos = [btns indexOfObject:reelsBtn];
    if (reelsPos != NSNotFound && (NSUInteger)idx >= reelsPos) {
        return idx + 1;
    }
    return idx;
}

static void HookedTabBarSetSelectedIdx(id self, SEL cmd, NSInteger idx) {
    NSInteger mapped = OIFMapLogicalTabIndexToArray(self, idx);
    if (origTabBarSetSelectedIdx) origTabBarSetSelectedIdx(self, cmd, mapped);
}

static id HookedTabBarBtnAtIdx(id self, SEL cmd, NSInteger idx) {
    NSInteger mapped = OIFMapLogicalTabIndexToArray(self, idx);
    return origTabBarBtnAtIdx ? origTabBarBtnAtIdx(self, cmd, mapped) : nil;
}

static void HookedTabBarInitVCs(id self, SEL cmd, id src, NSInteger origin, id surfaces) {
    if (origTabBarInitVCs) origTabBarInitVCs(self, cmd, src, origin, surfaces);
    gOIFTabBarController = self;
    OIFSetTabBarController(self);
    id sess = OIFInvokeObj(self, "userSession") ?: OIFReadIvar(self, "_userSession");
    if (sess) OIFSetCurrentUserSession(sess);

    id tabBarObj = OIFReadIvar(self, "_tabBar") ?: OIFInvokeObj(self, "tabBar");
    if (![tabBarObj isKindOfClass:[UIView class]]) return;
    UIView *tabBar = (UIView *)tabBarObj;

    if (objc_getAssociatedObject(tabBar, kOIFReelsTabBtnKey)) return;

    id rawBtns = OIFReadIvar(tabBar, "_tabButtons") ?: OIFInvokeObj(tabBar, "tabButtons");
    if (![rawBtns isKindOfClass:[NSMutableArray class]]) {
        ReelsLog(@"TABBAR_REELS_SKIP _tabButtons not mutable: %@", rawBtns ? NSStringFromClass([rawBtns class]) : @"nil");
        return;
    }
    NSMutableArray *btns = (NSMutableArray *)rawBtns;

    Class cfgCls = objc_getClass("IGTabBarButtonConfig");
    Class btnCls = objc_getClass("IGTabBarButton");
    if (!cfgCls || !btnCls) return;

    UIImage *normImg = OIFMakeReelsIcon(NO);
    UIImage *selImg = OIFMakeReelsIcon(YES);
    SEL cfgInit = sel_registerName("initWithImage:highlightedImage:accessibilityLabel:accessibilityIdentifier:clearsAttentionWhenSelected:");
    id cfgAlloc = [cfgCls alloc];
    id cfg = [cfgAlloc respondsToSelector:cfgInit]
        ? ((id (*)(id, SEL, id, id, id, id, BOOL))objc_msgSend)(cfgAlloc, cfgInit, normImg, selImg, @"Reels", @"reels-tab", NO)
        : nil;

    SEL btnSel = sel_registerName("_tabBarButtonWithConfig:customView:canShowNumberedBadge:");
    id reelsBtn = (cfg && [btnCls respondsToSelector:btnSel])
        ? ((id (*)(id, SEL, id, id, BOOL))objc_msgSend)(btnCls, btnSel, cfg, nil, NO)
        : nil;
    if (![reelsBtn isKindOfClass:[UIView class]]) return;

    OIFReelsTabActionTarget *actTarget = [OIFReelsTabActionTarget new];
    actTarget.tabBarVC = (UIViewController *)self;
    objc_setAssociatedObject(reelsBtn, kOIFReelsActionTargetKey, actTarget, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(tabBar, kOIFReelsTabBtnKey, reelsBtn, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    if ([reelsBtn isKindOfClass:[UIControl class]]) {
        [(UIControl *)reelsBtn addTarget:actTarget action:@selector(onReelsTabTapped:) forControlEvents:UIControlEventTouchUpInside];
    } else {
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:actTarget action:@selector(onReelsTabTapped:)];
        [(UIView *)reelsBtn addGestureRecognizer:tap];
    }

    NSUInteger insIdx = MIN((NSUInteger)1, btns.count);
    [btns insertObject:reelsBtn atIndex:insIdx];
    [tabBar addSubview:(UIView *)reelsBtn];
    [tabBar setNeedsLayout];
    ReelsLog(@"TABBAR_REELS_ADDED at=%lu total=%lu", (unsigned long)insIdx, (unsigned long)btns.count);
}

void OIFInstallReelsNative(void) {
    Class viewerCls = objc_getClass("IGTVViewerViewController");
    if (viewerCls) {
        Method m;
        if ((m = class_getInstanceMethod(viewerCls, @selector(viewDidLoad))))
            origTVViewerViewDidLoad = (void (*)(id, SEL))method_setImplementation(m, (IMP)HookedTVViewerViewDidLoad);
        if ((m = class_getInstanceMethod(viewerCls, sel_registerName("tvVideoFeedCanAutoAdvance:"))))
            origTVViewerCanAutoAdvance = (BOOL (*)(id, SEL, id))method_setImplementation(m, (IMP)HookedTVViewerCanAutoAdvance);
        if ((m = class_getInstanceMethod(viewerCls, sel_registerName("tvVideoFeed:didTapUser:"))))
            origTVViewerDidTapUser = (void (*)(id, SEL, id, id))method_setImplementation(m, (IMP)HookedTVViewerDidTapUser);
    }

    Class barCls = objc_getClass("IGTVVideoFeedActionsBarView");
    if (barCls) {
        Method m = class_getInstanceMethod(barCls, sel_registerName("configureWithShowsOverflow:showsBrowse:"));
        if (m) origActionsBarConfigure = (void (*)(id, SEL, BOOL, BOOL))method_setImplementation(m, (IMP)HookedActionsBarConfigure);
    }

    Class staticCls = objc_getClass("IGTVStaticLoadingView");
    if (staticCls) {
        Method m;
        if ((m = class_getInstanceMethod(staticCls, @selector(initWithFrame:))))
            method_setImplementation(m, (IMP)HookedStaticLoadingInit);
        if ((m = class_getInstanceMethod(staticCls, @selector(layoutSubviews))))
            method_setImplementation(m, (IMP)HookedStaticLoadingNoop);
        if ((m = class_getInstanceMethod(staticCls, @selector(willMoveToWindow:))))
            method_setImplementation(m, (IMP)HookedStaticLoadingNoopWin);
    }

    Class loadCls = objc_getClass("IGTVFullscreenLoadingView");
    if (loadCls) {
        Method m = class_getInstanceMethod(loadCls, sel_registerName("setLoading:"));
        if (m) method_setImplementation(m, (IMP)HookedFullscreenLoadingSetLoading);
    }

    Class feedCls = objc_getClass("IGTVVideoFeedViewController");
    if (feedCls) {
        Method m;
        if ((m = class_getInstanceMethod(feedCls, @selector(viewDidLoad))))
            origTVFeedViewDidLoad = (void (*)(id, SEL))method_setImplementation(m, (IMP)HookedTVFeedViewDidLoad);
        if ((m = class_getInstanceMethod(feedCls, @selector(viewWillDisappear:))))
            origTVFeedViewWillDisappear = (void (*)(id, SEL, BOOL))method_setImplementation(m, (IMP)HookedTVFeedViewWillDisappear);
        if ((m = class_getInstanceMethod(feedCls, sel_registerName("_mostVisibleItem"))))
            origTVFeedMostVisibleItem = (id (*)(id, SEL))method_setImplementation(m, (IMP)HookedTVFeedMostVisibleItem);
        if ((m = class_getInstanceMethod(feedCls, sel_registerName("_loadMoreIfNeededForContentOffset:"))))
            origTVFeedLoadMoreForOffset = (void (*)(id, SEL, CGPoint))method_setImplementation(m, (IMP)HookedTVFeedLoadMoreForOffset);
        if ((m = class_getInstanceMethod(feedCls, sel_registerName("_beginFocusWithVideoItem:animated:"))))
            origTVFeedBeginFocus = (void (*)(id, SEL, id, BOOL))method_setImplementation(m, (IMP)HookedTVFeedBeginFocus);
        if ((m = class_getInstanceMethod(feedCls, sel_registerName("setFocusedFeedItem:"))))
            origTVFeedSetFocusedItem = (void (*)(id, SEL, id))method_setImplementation(m, (IMP)HookedTVFeedSetFocusedItem);
        if ((m = class_getInstanceMethod(feedCls, @selector(scrollViewWillBeginDragging:)))) {
            origTVFeedWillBeginDragging = (void (*)(id, SEL, UIScrollView *))method_setImplementation(m, (IMP)HookedTVFeedWillBeginDragging);
        } else {
            class_addMethod(feedCls, @selector(scrollViewWillBeginDragging:), (IMP)HookedTVFeedWillBeginDragging, "v@:@");
        }
        if ((m = class_getInstanceMethod(feedCls, @selector(scrollViewWillEndDragging:withVelocity:targetContentOffset:)))) {
            origTVFeedWillEndDragging = (void (*)(id, SEL, UIScrollView *, CGPoint, CGPoint *))method_setImplementation(m, (IMP)HookedTVFeedWillEndDragging);
        } else {
            class_addMethod(feedCls, @selector(scrollViewWillEndDragging:withVelocity:targetContentOffset:), (IMP)HookedTVFeedWillEndDragging, "v@:@{CGPoint=ff}^{CGPoint=ff}");
        }
        if ((m = class_getInstanceMethod(feedCls, @selector(scrollViewDidScroll:))))
            origTVFeedDidScroll = (void (*)(id, SEL, UIScrollView *))method_setImplementation(m, (IMP)HookedTVFeedDidScroll);
        if ((m = class_getInstanceMethod(feedCls, @selector(scrollViewDidEndDragging:willDecelerate:))))
            origTVFeedDidEndDragging = (void (*)(id, SEL, UIScrollView *, BOOL))method_setImplementation(m, (IMP)HookedTVFeedDidEndDragging);
        if ((m = class_getInstanceMethod(feedCls, @selector(scrollViewDidEndDecelerating:))))
            origTVFeedDidEndDecelerating = (void (*)(id, SEL, UIScrollView *))method_setImplementation(m, (IMP)HookedTVFeedDidEndDecelerating);
        if ((m = class_getInstanceMethod(feedCls, @selector(scrollViewDidEndScrollingAnimation:))))
            origTVFeedDidEndScrollingAnimation = (void (*)(id, SEL, UIScrollView *))method_setImplementation(m, (IMP)HookedTVFeedDidEndScrollingAnimation);
        if ((m = class_getInstanceMethod(feedCls, sel_registerName("channelDataSourceDidUpdate:fromAction:"))))
            origTVFeedChannelDidUpdate = (void (*)(id, SEL, id, NSInteger))method_setImplementation(m, (IMP)HookedTVFeedChannelDidUpdate);
        if ((m = class_getInstanceMethod(feedCls, @selector(gestureRecognizerShouldBegin:))))
            method_setImplementation(m, (IMP)HookedTVFeedGestureShouldBegin);
    }

    Class secCls = objc_getClass("IGTVVideoSectionController");
    if (secCls) {
        Method m;
        if ((m = class_getInstanceMethod(secCls, sel_registerName("_onFeedItemUpdated:"))))
            origTVSecOnFeedItemUpdated = (void (*)(id, SEL, id))method_setImplementation(m, (IMP)HookedTVSecOnFeedItemUpdated);
        if ((m = class_getInstanceMethod(secCls, sel_registerName("_configureVideoPlayerIfNeededWithVideoLoadType:"))))
            origTVSecConfigPlayer = (void (*)(id, SEL, int))method_setImplementation(m, (IMP)HookedTVSecConfigPlayer);
        if ((m = class_getInstanceMethod(secCls, sel_registerName("listAdapter:didEndDisplayingSectionController:cell:atIndex:"))))
            origTVSecDidEndDisplay = (void (*)(id, SEL, id, id, id, NSInteger))method_setImplementation(m, (IMP)HookedTVSecDidEndDisplay);
        if ((m = class_getInstanceMethod(secCls, sel_registerName("cellForItemAtIndex:"))))
            origTVSecCellForItemAtIndex = (id (*)(id, SEL, NSInteger))method_setImplementation(m, (IMP)HookedTVSecCellForItemAtIndex);
        if ((m = class_getInstanceMethod(secCls, sel_registerName("videoPlayer:didLoadVideoInView:"))))
            origTVSecVideoDidLoadInView = (void (*)(id, SEL, id, id))method_setImplementation(m, (IMP)HookedTVSecVideoDidLoadInView);
        if ((m = class_getInstanceMethod(secCls, sel_registerName("videoPlayerDidPlay:"))))
            origTVSecVideoDidPlay = (void (*)(id, SEL, id))method_setImplementation(m, (IMP)HookedTVSecVideoDidPlay);
        if ((m = class_getInstanceMethod(secCls, sel_registerName("listAdapter:didScrollSectionController:"))))
            origTVSecDidScroll = (void (*)(id, SEL, id, id))method_setImplementation(m, (IMP)HookedTVSecDidScroll);
        if ((m = class_getInstanceMethod(secCls, sel_registerName("_configureForCellVisibility:"))))
            origTVSecConfigVisibility = (void (*)(id, SEL, CGFloat))method_setImplementation(m, (IMP)HookedTVSecConfigVisibility);
        if ((m = class_getInstanceMethod(secCls, sel_registerName("canSwipeAway"))))
            method_setImplementation(m, (IMP)HookedTVSecCanSwipeAway);
    }

    Class dirCls = objc_getClass("IGDirectPostMessageSectionController");
    if (dirCls) {
        Method m = class_getInstanceMethod(dirCls, sel_registerName("messageCellDidSingleTapContent:"));
        if (m) origDirectSingleTapContent = (void (*)(id, SEL, id))method_setImplementation(m, (IMP)HookedDirectSingleTapContent);
    }

    Class svCls = [UIScrollView class];
    if (svCls) {
        Method svM = class_getInstanceMethod(svCls, @selector(setContentOffset:animated:));
        if (svM) origScrollViewSetOffset = (void (*)(id, SEL, CGPoint, BOOL))method_setImplementation(svM, (IMP)HookedScrollViewSetOffset);
    }

    Class mfCls = objc_getClass("IGMainFeedViewController");
    if (mfCls) {
        Method mfW = class_getInstanceMethod(mfCls, @selector(viewWillAppear:));
        if (mfW) origMainFeedViewWillAppear = (void (*)(id, SEL, BOOL))method_setImplementation(mfW, (IMP)HookedMainFeedViewWillAppear);
        Method mfL = class_getInstanceMethod(mfCls, @selector(viewDidLayoutSubviews));
        if (mfL) origMainFeedViewDidLayout = (void (*)(id, SEL))method_setImplementation(mfL, (IMP)HookedMainFeedViewDidLayout);
        if (OIFFullscreenLayoutEnabled()) {
            SEL disappear = @selector(viewWillDisappear:);
            Method method = class_getInstanceMethod(mfCls, disappear);
            if (method) {
                origMainFeedViewWillDisappear = (void (*)(UIViewController *, SEL, BOOL))method_getImplementation(method);
                class_replaceMethod(mfCls, disappear, (IMP)HookedMainFeedViewWillDisappear, method_getTypeEncoding(method));
            }
        }
        Method mfM = class_getInstanceMethod(mfCls, @selector(viewDidAppear:));
        if (mfM) origMainFeedViewDidAppear = (void (*)(id, SEL, BOOL))method_setImplementation(mfM, (IMP)HookedMainFeedViewDidAppear);
    }

    Class dirInboxCls = objc_getClass("IGDirectInboxViewController");
    if (dirInboxCls) {
        Method mb = class_getInstanceMethod(dirInboxCls, sel_registerName("_createMessageBannerForFooterType:"));
        if (mb) method_setImplementation(mb, (IMP)HookedDirectInboxCreateMessageBanner);
        Method vd = class_getInstanceMethod(dirInboxCls, @selector(viewDidLoad));
        if (vd) origDirectInboxViewDidLoad = (void (*)(id, SEL))method_setImplementation(vd, (IMP)HookedDirectInboxViewDidLoad);
        Method vw = class_getInstanceMethod(dirInboxCls, @selector(viewWillAppear:));
        if (vw) origDirectInboxViewWillAppear = (void (*)(id, SEL, BOOL))method_setImplementation(vw, (IMP)HookedDirectInboxViewWillAppear);
        Method dm = class_getInstanceMethod(dirInboxCls, @selector(viewDidAppear:));
        if (dm) origDirectInboxViewDidAppear = (void (*)(id, SEL, BOOL))method_setImplementation(dm, (IMP)HookedDirectInboxViewDidAppear);
        Method dl = class_getInstanceMethod(dirInboxCls, @selector(viewDidLayoutSubviews));
        if (dl) origDirectInboxViewDidLayout = (void (*)(id, SEL))method_setImplementation(dl, (IMP)HookedDirectInboxViewDidLayout);
        Method vwd = class_getInstanceMethod(dirInboxCls, @selector(viewWillDisappear:));
        if (vwd) origDirectInboxViewWillDisappear = (void (*)(id, SEL, BOOL))method_setImplementation(vwd, (IMP)HookedDirectInboxViewWillDisappear);
    }

    Class dirThreadCls = objc_getClass("IGDirectThreadViewController");
    if (dirThreadCls) {
        Method tda = class_getInstanceMethod(dirThreadCls, @selector(viewDidAppear:));
        if (tda) origDirectThreadViewDidAppear = (void (*)(id, SEL, BOOL))method_setImplementation(tda, (IMP)HookedDirectThreadViewDidAppear);
    }

    Class tbCls = objc_getClass("IGTabBar");
    if (tbCls) {
        Method m1 = class_getInstanceMethod(tbCls, sel_registerName("setSelectedTabBarItemIndex:"));
        if (m1) origTabBarSetSelectedIdx = (void (*)(id, SEL, NSInteger))method_setImplementation(m1, (IMP)HookedTabBarSetSelectedIdx);
        Method m2 = class_getInstanceMethod(tbCls, sel_registerName("tabBarButtonForItemAtIndex:"));
        if (m2) origTabBarBtnAtIdx = (id (*)(id, SEL, NSInteger))method_setImplementation(m2, (IMP)HookedTabBarBtnAtIdx);
        Method m3 = class_getInstanceMethod(tbCls, @selector(layoutSubviews));
        if (m3) origTabBarLayoutSubviews = (void (*)(id, SEL))method_setImplementation(m3, (IMP)HookedTabBarLayoutSubviews);
    }

    Class tbcCls = objc_getClass("IGTabBarController");
    if (tbcCls) {
        Method m = class_getInstanceMethod(tbcCls, sel_registerName("initializeViewControllersWithMainFeedNetworkSource:startupOrigin:tabBarSurfaces:"));
        if (m) origTabBarInitVCs = (void (*)(id, SEL, id, NSInteger, id))method_setImplementation(m, (IMP)HookedTabBarInitVCs);
    }

    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        (void)note;
        [[NSURLCache sharedURLCache] removeAllCachedResponses];
        ReelsLog(@"REELS_MEM_WARN mem=%.1fMB", OIFResidentMB());
    }];

    ReelsLog(@"REELS_NATIVE_INSTALLED viewer=%d feed=%d sec=%d direct=%d tab=%d",
             origTVViewerViewDidLoad != NULL,
             origTVFeedViewDidLoad != NULL,
             origTVSecOnFeedItemUpdated != NULL,
             origDirectSingleTapContent != NULL,
             origTabBarInitVCs != NULL);
}
