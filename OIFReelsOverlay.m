#import "OIFFullscreenLayout.h"
#import "OIFReelsOverlay.h"
#import "OIFReelsNative.h"
#import "WebFeedTransport.h"
#import <CoreImage/CoreImage.h>

#include <objc/message.h>
#include <objc/runtime.h>

static id OIFOvInvokeObj(id target, const char *selName) {
    if (!target || !selName) return nil;
    SEL sel = sel_registerName(selName);
    return [target respondsToSelector:sel] ? ((id (*)(id, SEL))objc_msgSend)(target, sel) : nil;
}

static void OIFOvInvokeVoid(id target, const char *selName) {
    if (!target || !selName) return;
    SEL sel = sel_registerName(selName);
    if ([target respondsToSelector:sel]) ((void (*)(id, SEL))objc_msgSend)(target, sel);
}

static NSInteger OIFOvInvokeInt(id target, const char *selName) {
    if (!target || !selName) return 0;
    SEL sel = sel_registerName(selName);
    if (![target respondsToSelector:sel]) return 0;
    return ((NSInteger (*)(id, SEL))objc_msgSend)(target, sel);
}

static BOOL OIFOvInvokeBool(id target, const char *selName) {
    if (!target || !selName) return NO;
    SEL sel = sel_registerName(selName);
    if (![target respondsToSelector:sel]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(target, sel);
}

static double OIFOvInvokeDouble(id target, const char *selName) {
    if (!target || !selName) return 0.0;
    SEL sel = sel_registerName(selName);
    if (![target respondsToSelector:sel]) return 0.0;
    return ((double (*)(id, SEL))objc_msgSend)(target, sel);
}

static id OIFOvReadIvar(id obj, const char *name) {
    if (!obj || !name) return nil;
    Ivar iv = class_getInstanceVariable([obj class], name);
    return iv ? object_getIvar(obj, iv) : nil;
}


static NSString *OIFFormatCount(NSInteger n) {
    if (n <= 0) return @"";
    if (n >= 1000000) return [NSString stringWithFormat:@"%.1f млн", (double)n / 1000000.0];
    if (n >= 10000) return [NSString stringWithFormat:@"%.1f тыс.", (double)n / 1000.0];
    if (n >= 1000) return [NSString stringWithFormat:@"%ld %03ld", (long)(n / 1000), (long)(n % 1000)];
    return [NSString stringWithFormat:@"%ld", (long)n];
}

static NSString *OIFFormatTime(double sec) {
    if (sec < 0 || isnan(sec) || isinf(sec)) sec = 0;
    int s = (int)round(sec);
    return [NSString stringWithFormat:@"%d:%02d", s / 60, s % 60];
}

// === Native Direct Action Bridge ===
static __weak id gOIFDirectTarget = nil;
static SEL gOIFDirectAction = NULL;
static __weak UIControl *gOIFDirectControl = nil;

void OIFRegisterNativeDirectAction(id target, SEL action, UIControl *control) {
    if (target && action) {
        gOIFDirectTarget = target;
        gOIFDirectAction = action;
    }
    if (control) gOIFDirectControl = control;
}

static __weak id gOIFCachedTabBarController = nil;
void OIFSetTabBarController(id tabBarController) {
    if (tabBarController) gOIFCachedTabBarController = tabBarController;
}

static id OIFFindScrollingContainerVC(void) {
    UIWindow *w = [UIApplication sharedApplication].keyWindow;
    UIViewController *root = w.rootViewController;
    if (!root) return nil;
    id mainApp = OIFOvReadIvar(root, "_mainAppViewController");
    NSMutableArray *queue = [NSMutableArray array];
    if (mainApp) [queue addObject:mainApp];
    [queue addObject:root];
    while (queue.count > 0) {
        id cur = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if ([NSStringFromClass([cur class]) isEqualToString:@"IGMainAppScrollingContainerViewController"] ||
            [cur respondsToSelector:sel_registerName("focusTabBarControllerAnimated:")]) {
            return cur;
        }
        if ([cur isKindOfClass:[UIViewController class]]) {
            NSArray *ch = ((UIViewController *)cur).childViewControllers;
            if (ch.count) [queue addObjectsFromArray:ch];
        }
    }
    return nil;
}

static id OIFFindTabBarController(void) {
    if (gOIFCachedTabBarController) return gOIFCachedTabBarController;
    id scrollVC = OIFFindScrollingContainerVC();
    id tbc = scrollVC ? (OIFOvInvokeObj(scrollVC, "tabBarController") ?: OIFOvReadIvar(scrollVC, "_tabBarController")) : nil;
    if (tbc) {
        gOIFCachedTabBarController = tbc;
        return tbc;
    }
    UIWindow *w = [UIApplication sharedApplication].keyWindow;
    UIViewController *root = w.rootViewController;
    if (!root) return nil;
    NSMutableArray *queue = [NSMutableArray arrayWithObject:root];
    while (queue.count > 0) {
        id cur = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if ([NSStringFromClass([cur class]) isEqualToString:@"IGTabBarController"] ||
            OIFOvReadIvar(cur, "_tabBar") != nil) {
            gOIFCachedTabBarController = cur;
            return cur;
        }
        if ([cur isKindOfClass:[UIViewController class]]) {
            NSArray *ch = ((UIViewController *)cur).childViewControllers;
            if (ch.count) [queue addObjectsFromArray:ch];
        }
    }
    return nil;
}

static NSInteger gOIFGlobalDockIdx = 0;
static NSInteger gOIFPendingDirectFromIdx = -1;
static __weak UIView *gOIFDirectDockView = nil;

static void OIFAnimatePillView(UIView *pill, CGRect targetFrame, NSInteger fromIdx, NSInteger toIdx, BOOL animated) {
    if (!pill) return;
    CGFloat radius = targetFrame.size.height * 0.5;
    if (!animated) {
        [pill.layer removeAllAnimations];
        pill.transform = CGAffineTransformIdentity;
        pill.frame = targetFrame;
        pill.layer.cornerRadius = radius;
        return;
    }
    NSInteger dist = labs(toIdx - fromIdx);
    if (dist < 1) dist = 1;
    NSTimeInterval dur = 0.52 + 0.065 * (double)dist; // 0.585s for 1 step .. 0.78s for 1->5
    BOOL prevEn = [UIView areAnimationsEnabled];
    [UIView setAnimationsEnabled:YES];
    [UIView animateWithDuration:dur
                          delay:0.0
         usingSpringWithDamping:0.88
          initialSpringVelocity:0.0
                        options:(UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionAllowUserInteraction)
                     animations:^{
        pill.transform = CGAffineTransformIdentity;
        pill.frame = targetFrame;
        pill.layer.cornerRadius = radius;
    } completion:nil];
    [UIView setAnimationsEnabled:prevEn];
}

static BOOL gOIFSuppressDirectSlide = NO;
BOOL OIFShouldSuppressDirectSlide(void) { return gOIFSuppressDirectSlide; }

void OIFTriggerNativeDirect(void) {
    NSInteger fromIdx = gOIFGlobalDockIdx;
    if (fromIdx == 2 || fromIdx < 0 || fromIdx > 4) {
        id tbc = OIFFindTabBarController();
        id tb = tbc ? (OIFOvReadIvar(tbc, "_tabBar") ?: OIFOvInvokeObj(tbc, "tabBar")) : nil;
        id feedTgt = tb ? objc_getAssociatedObject(tb, "OIFFeedDockTarget") : nil;
        if (feedTgt && [feedTgt respondsToSelector:sel_registerName("activeIdx")]) {
            fromIdx = ((NSInteger (*)(id, SEL))objc_msgSend)(feedTgt, sel_registerName("activeIdx"));
        } else {
            fromIdx = 0;
        }
    }
    if (fromIdx != 2) {
        gOIFPendingDirectFromIdx = fromIdx;
    }
    gOIFGlobalDockIdx = 2;
    {
        id tbc = OIFFindTabBarController();
        id tb = tbc ? (OIFOvReadIvar(tbc, "_tabBar") ?: OIFOvInvokeObj(tbc, "tabBar")) : nil;
        id feedTgt = tb ? objc_getAssociatedObject(tb, "OIFFeedDockTarget") : nil;
        SEL mvSel = sel_registerName("movePillToIndex:animated:");
        if (feedTgt && [feedTgt respondsToSelector:mvSel]) {
            ((void (*)(id, SEL, NSInteger, BOOL))objc_msgSend)(feedTgt, mvSel, 2, NO);
        }
    }

    if (gOIFDirectDockView && gOIFPendingDirectFromIdx >= 0 && gOIFPendingDirectFromIdx != 2) {
        id tgt = objc_getAssociatedObject(gOIFDirectDockView, "OIFDirectDockTarget");
        SEL mvSel = sel_registerName("moveDirectPillToIndex:fromIndex:animated:");
        if (tgt && [tgt respondsToSelector:mvSel]) {
            ((void (*)(id, SEL, NSInteger, NSInteger, BOOL))objc_msgSend)(
                tgt, mvSel, gOIFPendingDirectFromIdx, gOIFPendingDirectFromIdx, NO);
        }
    }

    gOIFSuppressDirectSlide = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        gOIFSuppressDirectSlide = NO;
    });
    id scrollVC = OIFFindScrollingContainerVC();
    SEL focusDirSel = sel_registerName("focusDirectInboxViewControllerAnimated:");
    if (scrollVC && [scrollVC respondsToSelector:focusDirSel]) {
        [UIView performWithoutAnimation:^{
            ((void (*)(id, SEL, BOOL))objc_msgSend)(scrollVC, focusDirSel, NO);
            if ([scrollVC isKindOfClass:[UIViewController class]]) {
                [((UIViewController *)scrollVC).view layoutIfNeeded];
            }
        }];
        dispatch_async(dispatch_get_main_queue(), ^{
            OIFNotifyDirectDockAppeared(gOIFDirectDockView);
        });
        return;
    }
    [UIView performWithoutAnimation:^{
        if (gOIFDirectControl) {
            [gOIFDirectControl sendActionsForControlEvents:UIControlEventTouchUpInside];
            return;
        }
        if (gOIFDirectTarget && gOIFDirectAction && [gOIFDirectTarget respondsToSelector:gOIFDirectAction]) {
            ((void (*)(id, SEL, id))objc_msgSend)(gOIFDirectTarget, gOIFDirectAction, nil);
            return;
        }
    }];
    dispatch_async(dispatch_get_main_queue(), ^{
        OIFNotifyDirectDockAppeared(gOIFDirectDockView);
    });
}

// === Current User Avatar Cache ===
static UIImage *gOIFMyAvatarImg = nil;
static BOOL gOIFMyAvatarLoading = NO;

static UIImage *OIFSharpenDockAvatar(UIImage *source, CGFloat size, CGRect crop) {
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(size, size), NO, 0.0);
    CGContextSetInterpolationQuality(UIGraphicsGetCurrentContext(), kCGInterpolationHigh);
    [source drawInRect:crop];
    UIImage *square = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    if (!square.CGImage) return nil;

    CIFilter *filter = [CIFilter filterWithName:@"CISharpenLuminance"];
    if (!filter) return square;
    CIImage *input = [CIImage imageWithCGImage:square.CGImage];
    [filter setValue:input forKey:kCIInputImageKey];
    [filter setValue:@0.32 forKey:@"inputSharpness"];
    CIImage *output = filter.outputImage;
    if (!output) return square;

    CIContext *context = [CIContext contextWithOptions:@{kCIContextUseSoftwareRenderer: @YES}];
    CGImageRef sharpened = [context createCGImage:output fromRect:input.extent];
    if (!sharpened) return square;
    UIImage *result = [UIImage imageWithCGImage:sharpened scale:square.scale orientation:UIImageOrientationUp];
    CGImageRelease(sharpened);
    return result;
}

static UIImage *OIFMakeCircularAvatar(UIImage *src, CGFloat size) {
    if (!src) return nil;
    BOOL expanded = OIFFullscreenLayoutEnabled();
    CGRect target = CGRectMake(0, 0, size, size);
    if (expanded && src.size.width > 0.0 && src.size.height > 0.0) {
        CGFloat scale = size / MIN(src.size.width, src.size.height);
        CGFloat width = src.size.width * scale;
        CGFloat height = src.size.height * scale;
        target = CGRectMake((size - width) * 0.5, (size - height) * 0.5, width, height);
        UIImage *sharpened = OIFSharpenDockAvatar(src, size, target);
        if (sharpened) {
            src = sharpened;
            target = CGRectMake(0, 0, size, size);
        }
    }
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(size, size), NO, expanded ? 0.0 : 2.0);
    CGContextSetInterpolationQuality(UIGraphicsGetCurrentContext(), kCGInterpolationHigh);
    UIBezierPath *clip = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(0.5, 0.5, size - 1.0, size - 1.0)];
    [clip addClip];
    [src drawInRect:target];
    if (!expanded) {
        [[UIColor colorWithWhite:1.0 alpha:0.35] setStroke];
        clip.lineWidth = 0.8;
        [clip stroke];
    }
    UIImage *res = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return [res imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}

static __weak id gOIFCachedUserSession = nil;
void OIFSetCurrentUserSession(id userSession) {
    if (userSession) gOIFCachedUserSession = userSession;
}

static id OIFFindCurrentUser(void) {
    id sess = gOIFCachedUserSession;
    if (!sess) {
        UIWindow *w = [UIApplication sharedApplication].keyWindow;
        id root = w.rootViewController;
        sess = OIFOvInvokeObj(root, "userSession") ?: OIFOvReadIvar(root, "_userSession");
    }
    if (!sess) {
        id appDel = [UIApplication sharedApplication].delegate;
        sess = OIFOvInvokeObj(appDel, "userSession") ?: OIFOvReadIvar(appDel, "_userSession");
    }
    id user = OIFOvInvokeObj(sess, "user");
    if (!user) {
        Class authCls = objc_getClass("IGAuthHelper");
        id shared = authCls ? OIFOvInvokeObj(authCls, "sharedAuthHelper") : nil;
        user = OIFOvInvokeObj(shared, "currentUser");
    }
    return user;
}

static NSURL *OIFDockAvatarURL(id value) {
    return [value isKindOfClass:[NSURL class]] ? value :
        ([value isKindOfClass:[NSString class]] ? [NSURL URLWithString:value] : nil);
}

static NSURL *OIFProfileHDImageURL(NSString *username) {
    if (!username.length) return nil;
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
        @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._"];
    if ([username rangeOfCharacterFromSet:[allowed invertedSet]].location != NSNotFound) return nil;

    NSString *path = [@"/api/v1/users/web_profile_info/?username=" stringByAppendingString:username];
    NSInteger status = 0;
    NSData *raw = OIFWebRequest(@"GET", path, nil, nil, nil, &status, NULL);
    if (status != 200 || !raw.length) return nil;
    id root = [NSJSONSerialization JSONObjectWithData:raw options:0 error:NULL];
    if (![root isKindOfClass:[NSDictionary class]]) return nil;
    id data = root[@"data"];
    id profile = [data isKindOfClass:[NSDictionary class]] ? data[@"user"] : nil;
    if (![profile isKindOfClass:[NSDictionary class]]) return nil;
    NSString *name = profile[@"username"];
    if (![name isKindOfClass:[NSString class]] || [name caseInsensitiveCompare:username] != NSOrderedSame) return nil;

    id info = profile[@"hd_profile_pic_url_info"];
    NSURL *url = OIFDockAvatarURL(profile[@"profile_pic_url_hd"]) ?:
        ([info isKindOfClass:[NSDictionary class]] ? OIFDockAvatarURL(info[@"url"]) : nil);
    return [url.scheme.lowercaseString isEqualToString:@"https"] ? url : nil;
}

static void OIFDownloadDockAvatar(NSURL *url, NSURL *fallback, CGFloat size, void (^completion)(UIImage *)) {
    if (!url) {
        completion(nil);
        return;
    }
    [[[NSURLSession sharedSession] dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        UIImage *source = data.length ? [UIImage imageWithData:data] : nil;
        if (!source && fallback && ![fallback isEqual:url]) {
            OIFDownloadDockAvatar(fallback, nil, size, completion);
            return;
        }
        completion(OIFMakeCircularAvatar(source, size));
    }] resume];
}

static void OIFLoadMyAvatarIfNeeded(void (^completion)(UIImage *img)) {
    static NSMutableArray *pending;
    if (gOIFMyAvatarImg) {
        if (completion) completion(gOIFMyAvatarImg);
        return;
    }
    if (gOIFMyAvatarLoading) {
        if (completion && pending.count < 12) [pending addObject:[completion copy]];
        return;
    }

    id user = OIFFindCurrentUser();
    NSURL *regular = OIFDockAvatarURL(OIFOvInvokeObj(user, "profilePicURL"));
    NSURL *hd = OIFDockAvatarURL(OIFOvInvokeObj(user, "HDProfilePicURL")) ?:
                 OIFDockAvatarURL(OIFOvInvokeObj(user, "hdProfilePicURL"));
    if (!regular && !hd) return;
    gOIFMyAvatarLoading = YES;
    pending = [NSMutableArray array];
    if (completion) [pending addObject:[completion copy]];
    BOOL fullscreen = OIFFullscreenLayoutEnabled();
    void (^finish)(UIImage *) = ^(UIImage *image) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSArray *callbacks = [pending copy];
            pending = nil;
            gOIFMyAvatarLoading = NO;
            if (!image) return;
            gOIFMyAvatarImg = image;
            for (void (^callback)(UIImage *) in callbacks) callback(image);
        });
    };
    CGFloat size = fullscreen ? 40.0 : 24.0;
    if (!fullscreen || hd) {
        OIFDownloadDockAvatar(hd ?: regular, regular, size, finish);
        return;
    }

    id value = OIFOvInvokeObj(user, "username");
    NSString *username = [value isKindOfClass:[NSString class]] ? [value copy] : nil;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        NSURL *preferred = OIFProfileHDImageURL(username);
        OIFDownloadDockAvatar(preferred ?: regular, regular, size, finish);
    });
}

// === Vector Icons ===
static void OIFBeginIconDrawing(CGFloat baseSide, CGFloat expandedSide) {
    CGFloat side = OIFFullscreenLayoutEnabled() ? expandedSide : baseSide;
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(side, side), NO, 0);
    CGFloat scale = side / baseSide;
    CGContextScaleCTM(UIGraphicsGetCurrentContext(), scale, scale);
}

UIImage *OIFIconHomeTab(BOOL filled, UIColor *tint) {
    OIFBeginIconDrawing(22.0, 34.0);
    UIColor *col = tint ?: [UIColor whiteColor];
    UIBezierPath *h = [UIBezierPath bezierPath];
    [h moveToPoint:CGPointMake(8.3, 19.2)];
    [h addLineToPoint:CGPointMake(5.3, 19.2)];
    [h addQuadCurveToPoint:CGPointMake(3.3, 17.2) controlPoint:CGPointMake(3.3, 19.2)];
    [h addLineToPoint:CGPointMake(3.3, 10.7)];
    [h addQuadCurveToPoint:CGPointMake(4.1, 9.1) controlPoint:CGPointMake(3.3, 9.8)];
    [h addLineToPoint:CGPointMake(9.7, 3.8)];
    [h addQuadCurveToPoint:CGPointMake(12.3, 3.8) controlPoint:CGPointMake(11.0, 2.6)];
    [h addLineToPoint:CGPointMake(17.9, 9.1)];
    [h addQuadCurveToPoint:CGPointMake(18.7, 10.7) controlPoint:CGPointMake(18.7, 9.8)];
    [h addLineToPoint:CGPointMake(18.7, 17.2)];
    [h addQuadCurveToPoint:CGPointMake(16.7, 19.2) controlPoint:CGPointMake(18.7, 19.2)];
    [h addLineToPoint:CGPointMake(13.7, 19.2)];
    [h addLineToPoint:CGPointMake(13.7, 14.3)];
    [h addArcWithCenter:CGPointMake(11.0, 14.3) radius:2.7 startAngle:0 endAngle:(CGFloat)M_PI clockwise:NO];
    [h addLineToPoint:CGPointMake(8.3, 19.2)];
    [h closePath];
    if (filled) {
        [col setFill];
        [h fill];
    } else {
        [col setStroke];
        h.lineWidth = 1.9;
        h.lineJoinStyle = kCGLineJoinRound;
        h.lineCapStyle = kCGLineCapRound;
        [h stroke];
    }
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

UIImage *OIFIconReelsTab(BOOL filled, UIColor *tint) {
    OIFBeginIconDrawing(22.0, 34.0);
    UIColor *col = tint ?: [UIColor whiteColor];
    UIBezierPath *r = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(3, 3, 16, 16) cornerRadius:4.5];
    if (filled) {
        [col setFill];
        [r fill];
        UIBezierPath *t = [UIBezierPath bezierPath];
        [t moveToPoint:CGPointMake(9, 7.5)];
        [t addLineToPoint:CGPointMake(15, 11)];
        [t addLineToPoint:CGPointMake(9, 14.5)];
        [t closePath];
        CGContextSetBlendMode(UIGraphicsGetCurrentContext(), kCGBlendModeClear);
        [t fill];
    } else {
        [col setStroke];
        r.lineWidth = 1.8;
        [r stroke];
        UIBezierPath *t = [UIBezierPath bezierPath];
        [t moveToPoint:CGPointMake(9, 7.8)];
        [t addLineToPoint:CGPointMake(14.5, 11)];
        [t addLineToPoint:CGPointMake(9, 14.2)];
        [t closePath];
        [col setFill];
        [t fill];
    }
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

static UIImage *OIFIconSearchTab(UIColor *tint) {
    OIFBeginIconDrawing(22.0, 34.0);
    UIColor *col = tint ?: [UIColor blackColor];
    [col setStroke];
    UIBezierPath *c = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(3.5, 3.5, 12.0, 12.0)];
    c.lineWidth = 1.9;
    [c stroke];
    UIBezierPath *h = [UIBezierPath bezierPath];
    [h moveToPoint:CGPointMake(14.0, 14.0)];
    [h addLineToPoint:CGPointMake(19.0, 19.0)];
    h.lineWidth = 1.9;
    h.lineCapStyle = kCGLineCapRound;
    [h stroke];
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

static UIImage *OIFDrawDirectIcon(UIColor *tint, CGFloat expandedSide) {
    OIFBeginIconDrawing(22.0, expandedSide);
    UIColor *col = tint ?: [UIColor whiteColor];
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(4.5, 4.8)];
    [p addLineToPoint:CGPointMake(17.5, 4.8)];
    [p addQuadCurveToPoint:CGPointMake(18.6, 6.8) controlPoint:CGPointMake(19.3, 4.8)];
    [p addLineToPoint:CGPointMake(11.6, 17.6)];
    [p addQuadCurveToPoint:CGPointMake(9.4, 17.3) controlPoint:CGPointMake(10.4, 19.2)];
    [p addLineToPoint:CGPointMake(7.8, 11.4)];
    [p addLineToPoint:CGPointMake(3.6, 6.7)];
    [p addQuadCurveToPoint:CGPointMake(4.5, 4.8) controlPoint:CGPointMake(2.7, 4.8)];
    [p closePath];
    [p moveToPoint:CGPointMake(7.9, 11.2)];
    [p addLineToPoint:CGPointMake(14.0, 8.2)];
    [col setStroke];
    p.lineWidth = 1.9;
    p.lineJoinStyle = kCGLineJoinRound;
    p.lineCapStyle = kCGLineCapRound;
    [p stroke];
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

UIImage *OIFIconDirectTab(UIColor *tint) {
    return OIFDrawDirectIcon(tint, 34.0);
}

UIImage *OIFIconHeartNav(UIColor *tint) {
    OIFBeginIconDrawing(24.0, 34.0);
    UIColor *col = tint ?: [UIColor blackColor];
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(12, 20.5)];
    [p addCurveToPoint:CGPointMake(2.8, 9.5) controlPoint1:CGPointMake(7.5, 17) controlPoint2:CGPointMake(2.8, 13.5)];
    [p addCurveToPoint:CGPointMake(12, 7.0) controlPoint1:CGPointMake(2.8, 4.8) controlPoint2:CGPointMake(8.5, 3.2)];
    [p addCurveToPoint:CGPointMake(21.2, 9.5) controlPoint1:CGPointMake(15.5, 3.2) controlPoint2:CGPointMake(21.2, 4.8)];
    [p addCurveToPoint:CGPointMake(12, 20.5) controlPoint1:CGPointMake(21.2, 13.5) controlPoint2:CGPointMake(16.5, 17)];
    [p closePath];
    [col setStroke];
    p.lineWidth = 1.9;
    p.lineJoinStyle = kCGLineJoinRound;
    [p stroke];
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

UIImage *OIFIconPlusNav(UIColor *tint) {
    OIFBeginIconDrawing(24.0, 34.0);
    UIColor *col = tint ?: [UIColor blackColor];
    UIBezierPath *r = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(3.5, 3.5, 17, 17) cornerRadius:4.5];
    [r moveToPoint:CGPointMake(12, 7.8)];
    [r addLineToPoint:CGPointMake(12, 16.2)];
    [r moveToPoint:CGPointMake(7.8, 12)];
    [r addLineToPoint:CGPointMake(16.2, 12)];
    [col setStroke];
    r.lineWidth = 1.8;
    r.lineCapStyle = kCGLineCapRound;
    [r stroke];
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

static UIImage *OIFIconVerifiedBadge(void) {
    return [UIImage imageNamed:@"verified_badge"]
        ?: [UIImage imageNamed:@"verified_badge_small"]
        ?: [UIImage imageNamed:@"verified_badge_white"];
}

static UIImage *OIFIconHeart(BOOL liked) {
    static UIImage *sLiked = nil, *sUnliked = nil;
    if (liked && sLiked) return sLiked;
    if (!liked && sUnliked) return sUnliked;
    OIFBeginIconDrawing(28.0, 46.0);
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(14, 24)];
    [p addCurveToPoint:CGPointMake(3, 11) controlPoint1:CGPointMake(9, 20) controlPoint2:CGPointMake(3, 16)];
    [p addCurveToPoint:CGPointMake(14, 8) controlPoint1:CGPointMake(3, 5.5) controlPoint2:CGPointMake(10, 3.5)];
    [p addCurveToPoint:CGPointMake(25, 11) controlPoint1:CGPointMake(18, 3.5) controlPoint2:CGPointMake(25, 5.5)];
    [p addCurveToPoint:CGPointMake(14, 24) controlPoint1:CGPointMake(25, 16) controlPoint2:CGPointMake(19, 20)];
    [p closePath];
    if (liked) {
        [[UIColor colorWithRed:1.0 green:0.19 blue:0.25 alpha:1.0] setFill];
        [p fill];
    } else {
        [[UIColor whiteColor] setStroke];
        p.lineWidth = 2.0;
        [p stroke];
    }
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    if (liked) sLiked = img; else sUnliked = img;
    return img;
}

static UIImage *OIFIconComment(void) {
    static UIImage *sImg = nil;
    if (sImg) return sImg;
    OIFBeginIconDrawing(28.0, 46.0);
    UIBezierPath *p = [UIBezierPath bezierPathWithArcCenter:CGPointMake(14, 13.5)
                                                     radius:9.5
                                                 startAngle:(CGFloat)(M_PI * 0.35)
                                                   endAngle:(CGFloat)(M_PI * 2.15)
                                                  clockwise:YES];
    [p addLineToPoint:CGPointMake(23, 23)];
    [p closePath];
    [[UIColor whiteColor] setStroke];
    p.lineWidth = 2.0;
    p.lineJoinStyle = kCGLineJoinRound;
    [p stroke];
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    sImg = img;
    return img;
}

static UIImage *OIFIconShare(void) {
    static UIImage *sImg = nil;
    if (!sImg) sImg = [OIFDrawDirectIcon([UIColor whiteColor], 49.0) imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    return sImg;
}

static UIImage *OIFIconBookmark(BOOL saved) {
    static UIImage *sSaved = nil, *sUnsaved = nil;
    if (saved && sSaved) return sSaved;
    if (!saved && sUnsaved) return sUnsaved;
    OIFBeginIconDrawing(28.0, 46.0);
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(6, 4)];
    [p addLineToPoint:CGPointMake(22, 4)];
    [p addLineToPoint:CGPointMake(22, 24)];
    [p addLineToPoint:CGPointMake(14, 18.5)];
    [p addLineToPoint:CGPointMake(6, 24)];
    [p closePath];
    [[UIColor whiteColor] setStroke];
    [[UIColor whiteColor] setFill];
    if (saved) [p fill];
    else { p.lineWidth = 2.0; p.lineJoinStyle = kCGLineJoinRound; [p stroke]; }
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    if (saved) sSaved = img; else sUnsaved = img;
    return img;
}

static UIImage *OIFIconMenuLines(void) {
    static UIImage *sImg = nil;
    if (sImg) return sImg;
    OIFBeginIconDrawing(28.0, 46.0);
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(6, 11)];
    [p addLineToPoint:CGPointMake(22, 11)];
    [p moveToPoint:CGPointMake(6, 17)];
    [p addLineToPoint:CGPointMake(22, 17)];
    [[UIColor whiteColor] setStroke];
    p.lineWidth = 2.1;
    p.lineCapStyle = kCGLineCapRound;
    [p stroke];
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    sImg = img;
    return img;
}

static UIImage *OIFIconPlayCenter(void) {
    static UIImage *sImg = nil;
    if (sImg) return sImg;
    CGSize sz = CGSizeMake(26, 26);
    UIGraphicsBeginImageContextWithOptions(sz, NO, 0);
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(7, 4)];
    [p addLineToPoint:CGPointMake(22, 13)];
    [p addLineToPoint:CGPointMake(7, 22)];
    [p closePath];
    [[UIColor whiteColor] setFill];
    [p fill];
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    sImg = img;
    return img;
}

static UIImage *OIFIconSpeaker(BOOL muted) {
    static UIImage *sMuted = nil, *sUnmuted = nil;
    if (muted && sMuted) return sMuted;
    if (!muted && sUnmuted) return sUnmuted;
    CGSize sz = CGSizeMake(22, 22);
    UIGraphicsBeginImageContextWithOptions(sz, NO, 0);
    UIBezierPath *sp = [UIBezierPath bezierPath];
    [sp moveToPoint:CGPointMake(3, 8.5)];
    [sp addLineToPoint:CGPointMake(7, 8.5)];
    [sp addLineToPoint:CGPointMake(12, 4.5)];
    [sp addLineToPoint:CGPointMake(12, 17.5)];
    [sp addLineToPoint:CGPointMake(7, 13.5)];
    [sp addLineToPoint:CGPointMake(3, 13.5)];
    [sp closePath];
    [[UIColor whiteColor] setFill];
    [sp fill];
    if (!muted) {
        UIBezierPath *w1 = [UIBezierPath bezierPathWithArcCenter:CGPointMake(12, 11) radius:3.5 startAngle:-0.75 endAngle:0.75 clockwise:YES];
        UIBezierPath *w2 = [UIBezierPath bezierPathWithArcCenter:CGPointMake(12, 11) radius:6.2 startAngle:-0.75 endAngle:0.75 clockwise:YES];
        [[UIColor whiteColor] setStroke];
        w1.lineWidth = 1.6; w1.lineCapStyle = kCGLineCapRound; [w1 stroke];
        w2.lineWidth = 1.6; w2.lineCapStyle = kCGLineCapRound; [w2 stroke];
    } else {
        UIBezierPath *slash = [UIBezierPath bezierPath];
        [slash moveToPoint:CGPointMake(4, 4)];
        [slash addLineToPoint:CGPointMake(18, 18)];
        [[UIColor whiteColor] setStroke];
        slash.lineWidth = 2.0;
        slash.lineCapStyle = kCGLineCapRound;
        [slash stroke];
    }
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    if (muted) sMuted = img; else sUnmuted = img;
    return img;
}

static UIImage *OIFIconDock(NSInteger idx) {
    if (idx == 0) return [OIFIconHomeTab(NO, [UIColor whiteColor]) imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    if (idx == 1) return [OIFIconReelsTab(YES, [UIColor whiteColor]) imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    if (idx == 2) return [OIFIconDirectTab([UIColor whiteColor]) imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    if (idx == 4 && gOIFMyAvatarImg) return gOIFMyAvatarImg;
    OIFBeginIconDrawing(22.0, 34.0);
    [[UIColor whiteColor] setStroke];
    if (idx == 3) {
        UIBezierPath *c = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(3.5, 3.5, 12, 12)];
        c.lineWidth = 1.8; [c stroke];
        UIBezierPath *h = [UIBezierPath bezierPath];
        [h moveToPoint:CGPointMake(14, 14)];
        [h addLineToPoint:CGPointMake(19, 19)];
        h.lineWidth = 1.8; h.lineCapStyle = kCGLineCapRound; [h stroke];
    } else {
        UIBezierPath *head = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(7.5, 3.5, 7, 7)];
        head.lineWidth = 1.7; [head stroke];
        UIBezierPath *body = [UIBezierPath bezierPathWithArcCenter:CGPointMake(11, 20) radius:7.5 startAngle:(CGFloat)(M_PI * 1.15) endAngle:(CGFloat)(M_PI * 1.85) clockwise:YES];
        body.lineWidth = 1.7; [body stroke];
    }
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;
}

// === Horizontal-Only Scrubber Control (Never blocks vertical swipes!) ===
@interface OIFScrubberControl : UIControl <UIGestureRecognizerDelegate>
@property (nonatomic, copy) void (^onScrub)(NSInteger phase, double frac, CGFloat viewX);
@property (nonatomic, strong) UIPanGestureRecognizer *scrubPan;
@end

@implementation OIFScrubberControl
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _scrubPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        _scrubPan.delegate = self;
        _scrubPan.cancelsTouchesInView = YES;
        [self addGestureRecognizer:_scrubPan];
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleTap:)];
        tap.cancelsTouchesInView = YES;
        [self addGestureRecognizer:tap];
    }
    return self;
}
- (void)handleTap:(UITapGestureRecognizer *)tap {
    CGFloat w = self.bounds.size.width;
    CGFloat x = [tap locationInView:self].x;
    double frac = (w > 1.0f) ? MIN(1.0, MAX(0.0, x / w)) : 0.0;
    CGFloat vx = [tap locationInView:self.superview].x;
    if (self.onScrub) self.onScrub(2, frac, vx);
}
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gr {
    if (gr == _scrubPan) {
        CGPoint vel = [_scrubPan velocityInView:self];
        return fabs(vel.x) > fabs(vel.y) * 1.35f;
    }
    return YES;
}
- (void)handlePan:(UIPanGestureRecognizer *)pan {
    CGFloat w = self.bounds.size.width;
    CGFloat x = [pan locationInView:self].x;
    double frac = (w > 1.0f) ? MIN(1.0, MAX(0.0, x / w)) : 0.0;
    CGFloat vx = [pan locationInView:self.superview].x;
    UIGestureRecognizerState st = pan.state;
    if (st == UIGestureRecognizerStateBegan) {
        if (self.onScrub) self.onScrub(0, frac, vx);
    } else if (st == UIGestureRecognizerStateChanged) {
        if (self.onScrub) self.onScrub(1, frac, vx);
    } else if (st == UIGestureRecognizerStateEnded) {
        if (self.onScrub) self.onScrub(2, frac, vx);
    } else if (st == UIGestureRecognizerStateCancelled || st == UIGestureRecognizerStateFailed) {
        if (self.onScrub) self.onScrub(2, -1.0, 0);
    }
}
@end

@interface OIFReelsOverlayView () <UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIView *bottomBlurView;
@property (nonatomic, strong) UIButton *likeBtn;
@property (nonatomic, strong) UILabel *likeLbl;
@property (nonatomic, strong) UIButton *commentBtn;
@property (nonatomic, strong) UILabel *commentLbl;
@property (nonatomic, strong) UIButton *shareBtn;
@property (nonatomic, strong) UIButton *saveBtn;
@property (nonatomic, strong) UIButton *menuBtn;

@property (nonatomic, strong) UIImageView *avatarView;
@property (nonatomic, strong) UIButton *userBtn;
@property (nonatomic, strong) UIImageView *verifiedBadge;
@property (nonatomic, strong) UIButton *followBtn;
@property (nonatomic, strong) UILabel *captionLbl;

@property (nonatomic, strong) UIButton *centerPlayBtn;
@property (nonatomic, strong) UIButton *centerMuteBtn;

@property (nonatomic, strong) OIFScrubberControl *scrubHitArea;
@property (nonatomic, strong) UIView *scrubTrack;
@property (nonatomic, strong) UIView *scrubFill;
@property (nonatomic, strong) UIView *scrubPreviewBox;
@property (nonatomic, strong) UIImageView *scrubPreviewImg;
@property (nonatomic, strong) UILabel *scrubTimeLbl;
@property (nonatomic, strong) NSTimer *progressTimer;

@property (nonatomic, assign) BOOL isLiked;
@property (nonatomic, assign) BOOL isSaved;
@property (nonatomic, assign) BOOL isMuted;
@property (nonatomic, assign) BOOL isPaused;
@property (nonatomic, assign) BOOL isScrubbing;
@property (nonatomic, assign) CGFloat scrubThumbX;
@property (nonatomic, assign) double curTime;
@property (nonatomic, assign) double durTime;
@property (nonatomic, copy) NSString *avatarURL;
@property (nonatomic, strong) UILongPressGestureRecognizer *hold2xGR;
@property (nonatomic, assign) BOOL isHolding2x;
@end

@implementation OIFReelsOverlayView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.backgroundColor = [UIColor clearColor];
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    _bottomBlurView = [[UIView alloc] init];
    _bottomBlurView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    _bottomBlurView.userInteractionEnabled = NO;
    [self addSubview:_bottomBlurView];

    _likeBtn = [self makeActionButtonWithIcon:OIFIconHeart(NO) action:@selector(onLikeTap)];
    _likeLbl = [self makeCountLabel];
    _commentBtn = [self makeActionButtonWithIcon:OIFIconComment() action:@selector(onCommentTap)];
    _commentLbl = [self makeCountLabel];
    _shareBtn = [self makeActionButtonWithIcon:OIFIconShare() action:@selector(onShareTap)];
    _saveBtn = [self makeActionButtonWithIcon:OIFIconBookmark(NO) action:@selector(onSaveTap)];
    _menuBtn = [self makeActionButtonWithIcon:OIFIconMenuLines() action:@selector(onMenuTap)];

    _avatarView = [[UIImageView alloc] init];
    _avatarView.contentMode = UIViewContentModeScaleAspectFill;
    _avatarView.clipsToBounds = YES;
    _avatarView.layer.cornerRadius = 15.0;
    _avatarView.layer.borderWidth = 0.8;
    _avatarView.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.4].CGColor;
    _avatarView.backgroundColor = [UIColor colorWithWhite:0.2 alpha:0.8];
    _avatarView.userInteractionEnabled = YES;
    [_avatarView addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onUserTap)]];
    [self addSubview:_avatarView];

    _userBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    _userBtn.titleLabel.font = [UIFont boldSystemFontOfSize:OIFFullscreenLayoutEnabled() ? 15.5 : 13.5];
    [_userBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _userBtn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    [_userBtn addTarget:self action:@selector(onUserTap) forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:_userBtn];

    _verifiedBadge = [[UIImageView alloc] initWithImage:OIFIconVerifiedBadge()];
    _verifiedBadge.hidden = YES;
    [self addSubview:_verifiedBadge];

    _followBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    [_followBtn setTitle:@"Подписаться" forState:UIControlStateNormal];
    _followBtn.titleLabel.font = [UIFont systemFontOfSize:OIFFullscreenLayoutEnabled() ? 13.5 : 11.5 weight:UIFontWeightSemibold];
    [_followBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _followBtn.layer.cornerRadius = 7.0;
    _followBtn.layer.borderWidth = 1.0;
    _followBtn.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.75].CGColor;
    _followBtn.contentEdgeInsets = UIEdgeInsetsMake(3, 8, 3, 8);
    [_followBtn addTarget:self action:@selector(onUserTap) forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:_followBtn];

    _captionLbl = [[UILabel alloc] init];
    _captionLbl.font = [UIFont systemFontOfSize:OIFFullscreenLayoutEnabled() ? 14.5 : 12.5];
    _captionLbl.textColor = [UIColor colorWithWhite:1 alpha:0.95];
    _captionLbl.numberOfLines = 2;
    [self addSubview:_captionLbl];

    _centerPlayBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    _centerPlayBtn.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.62];
    _centerPlayBtn.layer.cornerRadius = 28.0;
    [_centerPlayBtn setImage:OIFIconPlayCenter() forState:UIControlStateNormal];
    [_centerPlayBtn addTarget:self action:@selector(onCenterPlayTap) forControlEvents:UIControlEventTouchUpInside];
    _centerPlayBtn.alpha = 0.0;
    _centerPlayBtn.hidden = YES;
    [self addSubview:_centerPlayBtn];

    _centerMuteBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    _centerMuteBtn.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.62];
    _centerMuteBtn.layer.cornerRadius = 18.0;
    [_centerMuteBtn setImage:OIFIconSpeaker(NO) forState:UIControlStateNormal];
    [_centerMuteBtn addTarget:self action:@selector(onCenterMuteTap) forControlEvents:UIControlEventTouchUpInside];
    _centerMuteBtn.alpha = 0.0;
    _centerMuteBtn.hidden = YES;
    [self addSubview:_centerMuteBtn];

    _scrubHitArea = [[OIFScrubberControl alloc] init];
    _scrubHitArea.backgroundColor = [UIColor clearColor];
    _scrubHitArea.exclusiveTouch = NO;
    __weak typeof(self) ws = self;
    _scrubHitArea.onScrub = ^(NSInteger phase, double frac, CGFloat viewX) {
        [ws handleScrubPhase:phase frac:frac viewX:viewX];
    };
    [self addSubview:_scrubHitArea];

    _scrubTrack = [[UIView alloc] init];
    _scrubTrack.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.32];
    _scrubTrack.layer.cornerRadius = 0.0;
    _scrubTrack.userInteractionEnabled = NO;
    [_scrubHitArea addSubview:_scrubTrack];

    _scrubFill = [[UIView alloc] init];
    _scrubFill.backgroundColor = [UIColor whiteColor];
    _scrubFill.layer.cornerRadius = 0.0;
    _scrubFill.userInteractionEnabled = NO;
    [_scrubTrack addSubview:_scrubFill];

    _scrubPreviewBox = [[UIView alloc] init];
    _scrubPreviewBox.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.85];
    _scrubPreviewBox.layer.cornerRadius = 8.0;
    _scrubPreviewBox.layer.borderWidth = 1.0;
    _scrubPreviewBox.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
    _scrubPreviewBox.clipsToBounds = YES;
    _scrubPreviewBox.userInteractionEnabled = NO;
    _scrubPreviewBox.alpha = 0.0;
    [self addSubview:_scrubPreviewBox];

    _scrubPreviewImg = [[UIImageView alloc] init];
    _scrubPreviewImg.contentMode = UIViewContentModeScaleAspectFill;
    _scrubPreviewImg.clipsToBounds = YES;
    [_scrubPreviewBox addSubview:_scrubPreviewImg];

    _scrubTimeLbl = [[UILabel alloc] init];
    _scrubTimeLbl.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightSemibold];
    _scrubTimeLbl.textColor = [UIColor whiteColor];
    _scrubTimeLbl.backgroundColor = [UIColor colorWithWhite:0 alpha:0.65];
    _scrubTimeLbl.textAlignment = NSTextAlignmentCenter;
    _scrubTimeLbl.layer.cornerRadius = 5.0;
    _scrubTimeLbl.clipsToBounds = YES;
    _scrubTimeLbl.userInteractionEnabled = NO;
    _scrubTimeLbl.alpha = 0.0;
    [self addSubview:_scrubTimeLbl];

    UITapGestureRecognizer *doubleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onVideoDoubleTap)];
    doubleTap.numberOfTapsRequired = 2;
    doubleTap.delegate = self;
    [self addGestureRecognizer:doubleTap];

    UITapGestureRecognizer *singleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onVideoSingleTap)];
    singleTap.numberOfTapsRequired = 1;
    singleTap.delegate = self;
    [singleTap requireGestureRecognizerToFail:doubleTap];
    [self addGestureRecognizer:singleTap];

    _hold2xGR = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onHold2x:)];
    _hold2xGR.minimumPressDuration = 0.22;
    _hold2xGR.allowableMovement = 25.0;
    _hold2xGR.delegate = self;
    [self addGestureRecognizer:_hold2xGR];

    return self;
}

- (void)willMoveToWindow:(UIWindow *)newWindow {
    [super willMoveToWindow:newWindow];
    if (!newWindow && _isHolding2x) {
        _isHolding2x = NO;
        [self setPlayerPlaybackRate:1.0f];
        [self setOverlayChromeHiddenFor2x:NO animated:NO];
    }
    [_progressTimer invalidate];
    _progressTimer = nil;
    if (newWindow) {
        _progressTimer = [NSTimer scheduledTimerWithTimeInterval:0.25 target:self selector:@selector(pollPlayerProgress) userInfo:nil repeats:YES];
    }
}

- (void)dealloc { [_progressTimer invalidate]; _progressTimer = nil; }

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gr shouldReceiveTouch:(UITouch *)touch {
    CGPoint pt = [touch locationInView:self];
    if (CGRectContainsPoint(_scrubHitArea.frame, pt)) return NO;
    if ([touch.view isKindOfClass:[UIControl class]]) return NO;
    if (gr == _hold2xGR) {
        CGFloat w = self.bounds.size.width;
        if (w > 10.0 && pt.x > w * 0.25 && pt.x < w * 0.75) return NO;
    }
    return YES;
}

- (void)pollPlayerProgress {
    if (_isScrubbing || _isHolding2x || !self.window) return;
    id sc = self.sectionController;
    if (!sc) return;
    id player = OIFOvReadIvar(sc, "_videoPlayer") ?: OIFOvInvokeObj(sc, "videoPlayer");
    if (!player) return;
    double cur = OIFOvInvokeDouble(player, "currentTime");
    double dur = OIFOvInvokeDouble(player, "duration");
    if (dur <= 0.1) {
        id item = OIFOvInvokeObj(sc, "_feedItem");
        id vid = OIFOvInvokeObj(item, "video");
        dur = OIFOvInvokeDouble(vid, "videoDuration");
    }
    if (dur > 0.1) [self updateProgressCurrent:cur duration:dur];
}

- (UIButton *)makeActionButtonWithIcon:(UIImage *)img action:(SEL)sel {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    [b setImage:img forState:UIControlStateNormal];
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:b];
    return b;
}

- (UILabel *)makeCountLabel {
    UILabel *l = [[UILabel alloc] init];
    l.font = [UIFont systemFontOfSize:OIFFullscreenLayoutEnabled() ? 13 : 11 weight:UIFontWeightSemibold];
    l.textColor = [UIColor whiteColor];
    l.textAlignment = NSTextAlignmentCenter;
    [self addSubview:l];
    return l;
}

- (void)animateBounce:(UIView *)v {
    [UIView animateWithDuration:0.09 animations:^{
        v.transform = CGAffineTransformMakeScale(0.84, 0.84);
    } completion:^(BOOL fin) {
        (void)fin;
        [UIView animateWithDuration:0.18 delay:0 usingSpringWithDamping:0.55 initialSpringVelocity:0.8 options:0 animations:^{
            v.transform = CGAffineTransformIdentity;
        } completion:nil];
    }];
}

- (CGFloat)scrubTrackY {
    return CGRectGetHeight(self.bounds) - (OIFFullscreenLayoutEnabled() ? 74.0 : 62.0);
}

- (void)layoutScrubPopupAtX:(CGFloat)x {
    CGFloat w = self.bounds.size.width;
    CGFloat scrubY = [self scrubTrackY];
    CGFloat boxW = 62.0, boxH = 104.0;
    CGFloat cx = MIN(w - boxW * 0.5 - 10.0, MAX(boxW * 0.5 + 10.0, x));
    _scrubTimeLbl.frame = CGRectMake(cx - 44.0, scrubY - 34.0, 88.0, 20.0);
    _scrubPreviewBox.frame = CGRectMake(cx - boxW * 0.5, CGRectGetMinY(_scrubTimeLbl.frame) - boxH - 6.0, boxW, boxH);
    _scrubPreviewImg.frame = _scrubPreviewBox.bounds;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    CGFloat scrubY = [self scrubTrackY];
    _bottomBlurView.frame = CGRectMake(0, scrubY, w, h - scrubY);

    CGFloat scrubHitHeight = OIFFullscreenLayoutEnabled() ? 18.0 : 20.0;
    _scrubHitArea.frame = CGRectMake(8, scrubY - 12, w - 16, scrubHitHeight);
    CGFloat barH = _isScrubbing ? 4.5 : 2.2;
    _scrubTrack.frame = CGRectMake(2, 12 - barH * 0.5, _scrubHitArea.bounds.size.width - 4, barH);
    double frac = (_durTime > 0.1) ? MIN(1.0, MAX(0.0, _curTime / _durTime)) : 0.0;
    _scrubFill.frame = CGRectMake(0, 0, _scrubTrack.bounds.size.width * frac, barH);
    [self layoutScrubPopupAtX:(_scrubThumbX > 1 ? _scrubThumbX : (10 + _scrubTrack.bounds.size.width * frac))];

    BOOL expanded = OIFFullscreenLayoutEnabled() && w >= 600.0;
    CGFloat actionW = expanded ? 56.0 : 36.0;
    CGFloat actionH = expanded ? 50.0 : 30.0;
    CGFloat colX = w - actionW - (expanded ? 16.0 : 10.0);
    CGFloat y = scrubY - actionH - 4.0;
    CGFloat actionStep = expanded ? 52.0 : 42.0;
    CGFloat countStep = expanded ? 79.0 : 50.0;
    CGFloat shareStep = expanded ? actionStep + 15.0 : actionStep;
    CGFloat countW = actionW + 16.0;
    _menuBtn.frame = CGRectMake(colX, y, actionW, actionH);
    y -= actionStep;
    _saveBtn.frame = CGRectMake(colX, y, actionW, actionH);
    y -= shareStep;
    _shareBtn.frame = CGRectMake(colX, y, actionW, actionH);
    y -= countStep;
    _commentBtn.frame = CGRectMake(colX, y, actionW, actionH);
    _commentLbl.frame = CGRectMake(colX - 8.0, y + actionH - 1.0, countW, 14.0);
    y -= countStep;
    _likeBtn.frame = CGRectMake(colX, y, actionW, actionH);
    _likeLbl.frame = CGRectMake(colX - 8.0, y + actionH - 1.0, countW, 14.0);

    CGFloat leftW = colX - 20.0;
    CGFloat capH = _captionLbl.text.length ? (expanded ? 36.0 : 30.0) : 0.0;
    _captionLbl.frame = CGRectMake(12, scrubY - 12 - capH, leftW, capH);
    CGFloat avatarSide = expanded ? 36.0 : 30.0;
    CGFloat authorY = CGRectGetMinY(_captionLbl.frame) - avatarSide - 6.0;
    CGFloat authorBtnHeight = expanded ? 30.0 : 22.0;
    CGFloat authorBtnY = authorY + (avatarSide - authorBtnHeight) * 0.5;
    _avatarView.frame = CGRectMake(12, authorY, avatarSide, avatarSide);
    _avatarView.layer.cornerRadius = avatarSide * 0.5;
    [_userBtn sizeToFit];
    CGFloat uW = MIN(_userBtn.bounds.size.width, leftW - 140.0);
    _userBtn.frame = CGRectMake(18.0 + avatarSide, authorBtnY, uW, authorBtnHeight);
    CGFloat nextX = CGRectGetMaxX(_userBtn.frame) + 5.0;
    if (!_verifiedBadge.hidden && _verifiedBadge.image) {
        _verifiedBadge.frame = CGRectMake(nextX, authorY + (avatarSide - 14.0) * 0.5, 14, 14);
        nextX = CGRectGetMaxX(_verifiedBadge.frame) + 7.0;
    } else {
        nextX += 3.0;
    }
    [_followBtn sizeToFit];
    _followBtn.frame = CGRectMake(nextX, authorBtnY, _followBtn.bounds.size.width, authorBtnHeight);

    CGFloat playSide = expanded ? 78.0 : 56.0;
    CGFloat muteSide = expanded ? 52.0 : 36.0;
    CGFloat centerY = h * 0.5 - (expanded ? 11.0 : 0.0);
    _centerPlayBtn.frame = CGRectMake((w - playSide) * 0.5, centerY - playSide * 0.5, playSide, playSide);
    _centerMuteBtn.frame = CGRectMake((w - muteSide) * 0.5, CGRectGetMinY(_centerPlayBtn.frame) - muteSide - 12.0,
                                      muteSide, muteSide);
    if (expanded) {
        _centerPlayBtn.layer.cornerRadius = playSide * 0.5;
        _centerMuteBtn.layer.cornerRadius = muteSide * 0.5;
        OIFFullscreenScaleButtonIcon(_centerPlayBtn, 1.36);
        OIFFullscreenScaleButtonIcon(_centerMuteBtn, 1.36);
    }
}

static NSMutableDictionary<NSString *, NSNumber *> *OIFReelSavedCache(void) {
    static NSMutableDictionary *cache = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    return cache;
}

- (void)configureWithFeedItem:(id)feedItem isMuted:(BOOL)muted isPaused:(BOOL)paused {
    if (!feedItem) return;
    _isLiked = OIFOvInvokeBool(feedItem, "hasLiked");
    [_likeBtn setImage:OIFIconHeart(_isLiked) forState:UIControlStateNormal];

    NSString *rawPK = [OIFOvInvokeObj(feedItem, "pk") description] ?: @"";
    NSString *numPK = [[rawPK componentsSeparatedByString:@"_"] firstObject] ?: rawPK;
    NSNumber *cachedSave = numPK.length ? OIFReelSavedCache()[numPK] : nil;
    _isSaved = cachedSave ? [cachedSave boolValue] : OIFOvInvokeBool(feedItem, "hasSaved");
    [_saveBtn setImage:OIFIconBookmark(_isSaved) forState:UIControlStateNormal];

    NSInteger likes = OIFOvInvokeInt(feedItem, "likeCount");
    NSInteger comments = OIFOvInvokeInt(feedItem, "commentCount");
    if (comments <= 0) {
        NSString *pk = [OIFOvInvokeObj(feedItem, "pk") description];
        if (pk.length) comments = OIFReelCommentCountForPK(pk);
    }
    _likeLbl.text = OIFFormatCount(likes);
    _commentLbl.text = OIFFormatCount(comments);

    id user = OIFOvInvokeObj(feedItem, "user");
    NSString *uname = [OIFOvInvokeObj(user, "username") description] ?: @"";
    [_userBtn setTitle:uname forState:UIControlStateNormal];
    _verifiedBadge.hidden = !OIFOvInvokeBool(user, "isVerified");

    id picURLObj = OIFOvInvokeObj(user, "profilePicURL");
    NSString *picStr = [picURLObj isKindOfClass:[NSURL class]] ? ((NSURL *)picURLObj).absoluteString : [picURLObj description];
    if (picStr.length && ![picStr isEqualToString:_avatarURL]) {
        _avatarURL = [picStr copy];
        NSURL *u = [NSURL URLWithString:picStr];
        if (u) {
            __weak typeof(self) ws = self;
            [[[NSURLSession sharedSession] dataTaskWithURL:u completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
                (void)r; (void)e;
                UIImage *im = d.length ? [UIImage imageWithData:d] : nil;
                if (!im) return;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if ([ws.avatarURL isEqualToString:picStr]) ws.avatarView.image = im;
                });
            }] resume];
        }
    }

    id cap = OIFOvInvokeObj(feedItem, "caption");
    NSString *capText = [OIFOvInvokeObj(cap, "text") description] ?: [OIFOvInvokeObj(feedItem, "title") description] ?: @"";
    _captionLbl.text = capText;

    id vid = OIFOvInvokeObj(feedItem, "video");
    double d = OIFOvInvokeDouble(vid, "videoDuration");
    if (d > 0.1) _durTime = d;

    [self setMutedState:muted animated:NO];
    [self setPausedState:paused animated:NO];
    [self setNeedsLayout];
}

- (void)updateProgressCurrent:(double)cur duration:(double)dur {
    if (_isScrubbing) return;
    _curTime = cur;
    if (dur > 0.1) _durTime = dur;
    double frac = (_durTime > 0.1) ? MIN(1.0, MAX(0.0, _curTime / _durTime)) : 0.0;
    _scrubFill.frame = CGRectMake(0, 0, _scrubTrack.bounds.size.width * frac, _scrubTrack.bounds.size.height);
}

- (void)setPausedState:(BOOL)paused animated:(BOOL)animated {
    _isPaused = paused;
    if (paused) {
        _centerPlayBtn.hidden = NO;
        _centerMuteBtn.hidden = NO;
        if (animated) {
            _centerPlayBtn.transform = CGAffineTransformMakeScale(0.75, 0.75);
            _centerMuteBtn.transform = CGAffineTransformMakeScale(0.75, 0.75);
            [UIView animateWithDuration:0.20 delay:0 usingSpringWithDamping:0.65 initialSpringVelocity:0.8 options:0 animations:^{
                self.centerPlayBtn.alpha = 1.0;
                self.centerMuteBtn.alpha = 1.0;
                self.centerPlayBtn.transform = CGAffineTransformIdentity;
                self.centerMuteBtn.transform = CGAffineTransformIdentity;
            } completion:nil];
        } else {
            _centerPlayBtn.alpha = 1.0;
            _centerMuteBtn.alpha = 1.0;
        }
    } else {
        if (animated) {
            [UIView animateWithDuration:0.14 animations:^{
                self.centerPlayBtn.alpha = 0.0;
                self.centerMuteBtn.alpha = 0.0;
                self.centerPlayBtn.transform = CGAffineTransformMakeScale(0.85, 0.85);
            } completion:^(BOOL fin) {
                (void)fin;
                if (!self.isPaused) {
                    self.centerPlayBtn.hidden = YES;
                    self.centerMuteBtn.hidden = YES;
                    self.centerPlayBtn.transform = CGAffineTransformIdentity;
                }
            }];
        } else {
            _centerPlayBtn.alpha = 0.0;
            _centerMuteBtn.alpha = 0.0;
            _centerPlayBtn.hidden = YES;
            _centerMuteBtn.hidden = YES;
        }
    }
}

- (void)setMutedState:(BOOL)muted animated:(BOOL)animated {
    _isMuted = muted;
    [_centerMuteBtn setImage:OIFIconSpeaker(muted) forState:UIControlStateNormal];
    if (animated) [self animateBounce:_centerMuteBtn];
}

- (void)setOverlayChromeHiddenFor2x:(BOOL)hidden animated:(BOOL)animated {
    CGFloat a = hidden ? 0.0 : 1.0;
    NSArray<UIView *> *views = @[
        _bottomBlurView, _likeBtn, _likeLbl, _commentBtn, _commentLbl,
        _shareBtn, _saveBtn, _menuBtn, _avatarView, _userBtn,
        _verifiedBadge, _followBtn, _captionLbl, _scrubHitArea
    ];
    void (^apply)(void) = ^{
        for (UIView *v in views) v.alpha = a;
    };
    if (animated) [UIView animateWithDuration:0.16 animations:apply];
    else apply();
}

extern void OIFSetFNFAudioRate(float rate);

- (void)setPlayerPlaybackRate:(float)rate {
    OIFSetFNFAudioRate(rate);
    id sc = self.sectionController;
    id player = sc ? (OIFOvReadIvar(sc, "_videoPlayer") ?: OIFOvInvokeObj(sc, "videoPlayer")) : nil;
    if (!player) return;
    NSMutableArray *targets = [NSMutableArray arrayWithObject:player];
    const char *subIvars[] = {"_player", "_videoPlayer", "_fnfPlayer", "_synchronousPlayer", NULL};
    for (int i = 0; subIvars[i]; i++) {
        id sub = OIFOvReadIvar(player, subIvars[i]);
        if (sub && ![targets containsObject:sub]) [targets addObject:sub];
    }
    const char *sels[] = {"setPlaybackRate:", "setRate:", NULL};
    for (id tgt in targets) {
        for (int i = 0; sels[i]; i++) {
            SEL s = sel_registerName(sels[i]);
            if ([tgt respondsToSelector:s]) {
                Method m = class_getInstanceMethod([tgt class], s);
                char argType[16] = {0};
                if (m) method_getArgumentType(m, 2, argType, sizeof(argType));
                if (argType[0] == 'd') ((void (*)(id, SEL, double))objc_msgSend)(tgt, s, (double)rate);
                else ((void (*)(id, SEL, float))objc_msgSend)(tgt, s, rate);
                return;
            }
        }
    }
}

- (void)onHold2x:(UILongPressGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateBegan) {
        if (_isPaused || _isScrubbing) return;
        _isHolding2x = YES;
        [self setOverlayChromeHiddenFor2x:YES animated:YES];
        [self setPlayerPlaybackRate:2.0f];
    } else if (gr.state == UIGestureRecognizerStateEnded ||
               gr.state == UIGestureRecognizerStateCancelled ||
               gr.state == UIGestureRecognizerStateFailed) {
        if (!_isHolding2x) return;
        _isHolding2x = NO;
        [self setPlayerPlaybackRate:1.0f];
        [self setOverlayChromeHiddenFor2x:NO animated:YES];
    }
}

// === Actions ===
- (void)onVideoSingleTap {
    id sc = self.sectionController;
    if (!sc) return;
    id player = OIFOvReadIvar(sc, "_videoPlayer");
    if (_isPaused) {
        [self setPausedState:NO animated:YES];
        OIFOvInvokeVoid(sc, "tryResumePlayback");
        if (player) OIFOvInvokeVoid(player, "play");
    } else {
        [self setPausedState:YES animated:YES];
        OIFOvInvokeVoid(sc, "pause");
        if (player) OIFOvInvokeVoid(player, "pause");
    }
}

- (void)onVideoDoubleTap {
    [self animateBounce:_likeBtn];
    if (!_isLiked) {
        _isLiked = YES;
        [_likeBtn setImage:OIFIconHeart(YES) forState:UIControlStateNormal];
    }
    OIFOvInvokeVoid(self.sectionController, "_doubleTapLike");
}

- (void)onCenterPlayTap { [self animateBounce:_centerPlayBtn]; [self onVideoSingleTap]; }

- (void)onCenterMuteTap {
    BOOL nextMuted = !_isMuted;
    [self setMutedState:nextMuted animated:YES];
    id player = OIFOvReadIvar(self.sectionController, "_videoPlayer");
    SEL audSel = sel_registerName("setAudioEnabled:");
    if (player && [player respondsToSelector:audSel]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(player, audSel, !nextMuted);
    }
}

- (void)onLikeTap {
    _isLiked = !_isLiked;
    [_likeBtn setImage:OIFIconHeart(_isLiked) forState:UIControlStateNormal];
    [self animateBounce:_likeBtn];
    id sc = self.sectionController;
    SEL s = sel_registerName("videoFeedActionsBarViewDidTapLikeButton:");
    if (sc && [sc respondsToSelector:s]) ((void (*)(id, SEL, id))objc_msgSend)(sc, s, nil);
}

- (void)onCommentTap {
    [self animateBounce:_commentBtn];
    id sc = self.sectionController;
    SEL s = sel_registerName("videoFeedActionsBarViewDidTapCommentButton:");
    if (sc && [sc respondsToSelector:s]) ((void (*)(id, SEL, id))objc_msgSend)(sc, s, nil);
}

- (void)onShareTap {
    [self animateBounce:_shareBtn];
    id sc = self.sectionController;
    SEL s = sel_registerName("videoFeedActionsBarViewDidTapDirectButton:");
    if (sc && [sc respondsToSelector:s]) ((void (*)(id, SEL, id))objc_msgSend)(sc, s, nil);
}

- (void)onSaveTap {
    id sc = self.sectionController;
    id item = sc ? OIFOvInvokeObj(sc, "_feedItem") : nil;
    NSString *rawPK = [OIFOvInvokeObj(item, "pk") description] ?: @"";
    NSString *numPK = [[rawPK componentsSeparatedByString:@"_"] firstObject] ?: rawPK;
    if (!numPK.length) return;

    BOOL nextSaved = !_isSaved;
    _isSaved = nextSaved;
    OIFReelSavedCache()[numPK] = @(nextSaved);
    [_saveBtn setImage:OIFIconBookmark(nextSaved) forState:UIControlStateNormal];
    [self animateBounce:_saveBtn];

    SEL setSavedSel = sel_registerName("setHasSaved:");
    if (item && [item respondsToSelector:setSavedSel]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(item, setSavedSel, nextSaved);
    }

    NSString *action = nextSaved ? @"save" : @"unsave";
    NSString *urlStr = [NSString stringWithFormat:@"https://i.instagram.com/api/v1/media/%@/%@/", numPK, action];
    __weak typeof(self) ws = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSString *uid = @"", *sess = @"", *csrf = @"", *mid = @"";
        for (NSHTTPCookie *ck in [[NSHTTPCookieStorage sharedHTTPCookieStorage] cookies]) {
            if ([ck.domain rangeOfString:@"instagram.com" options:NSCaseInsensitiveSearch].location == NSNotFound || !ck.value.length) continue;
            if ([ck.name isEqualToString:@"ds_user_id"] && !uid.length) uid = ck.value;
            else if ([ck.name isEqualToString:@"sessionid"] && !sess.length) sess = ck.value;
            else if ([ck.name isEqualToString:@"csrftoken"] && !csrf.length) csrf = ck.value;
            else if ([ck.name isEqualToString:@"mid"] && !mid.length) mid = ck.value;
        }
        NSString *guid = [[[UIDevice currentDevice] identifierForVendor] UUIDString] ?: @"00000000-0000-0000-0000-000000000000";
        NSString *bearer = nil;
        if (uid.length && sess.length) {
            NSData *jb = [NSJSONSerialization dataWithJSONObject:@{@"ds_user_id": uid, @"sessionid": sess} options:0 error:nil];
            if (jb.length) bearer = [@"Bearer IGT:2:" stringByAppendingString:[jb base64EncodedStringWithOptions:0]];
        }

        NSMutableURLRequest *rq = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]];
        rq.HTTPMethod = @"POST";
        NSString *bodyStr = [NSString stringWithFormat:@"module_name=clips_viewer_clips_tab&media_id=%@&_uid=%@&_uuid=%@&_csrftoken=%@", numPK, uid, guid, csrf];
        rq.HTTPBody = [bodyStr dataUsingEncoding:NSUTF8StringEncoding];
        [rq setValue:@"application/x-www-form-urlencoded; charset=UTF-8" forHTTPHeaderField:@"Content-Type"];
        [rq setValue:@"Instagram 312.0.0.22.114 (iPhone14,3; iOS 17_2; en_US; en; scale=3.00; 1284x2778; 550915295)" forHTTPHeaderField:@"User-Agent"];
        [rq setValue:@"124024574287414" forHTTPHeaderField:@"X-IG-App-ID"];
        [rq setValue:@"3brTvw==" forHTTPHeaderField:@"X-IG-Capabilities"];
        [rq setValue:guid forHTTPHeaderField:@"X-IG-Device-ID"];
        if (uid.length) [rq setValue:uid forHTTPHeaderField:@"IG-U-DS-USER-ID"];
        if (mid.length) [rq setValue:mid forHTTPHeaderField:@"X-MID"];
        if (csrf.length) [rq setValue:csrf forHTTPHeaderField:@"X-CSRFToken"];
        if (bearer.length) [rq setValue:bearer forHTTPHeaderField:@"Authorization"];

        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.HTTPShouldSetCookies = NO;
        cfg.timeoutIntervalForRequest = 12.0;
        NSURLSession *sObj = [NSURLSession sessionWithConfiguration:cfg];
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block NSData *raw = nil;
        __block NSInteger code = 0;
        __block NSError *err = nil;
        [[sObj dataTaskWithRequest:rq completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            raw = d;
            code = [r isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)r).statusCode : 0;
            err = e;
            dispatch_semaphore_signal(sem);
        }] resume];
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12.0 * NSEC_PER_SEC)));
        [sObj finishTasksAndInvalidate];

        BOOL ok = NO;
        if (code == 200 && raw.length > 0) {
            id j = [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil];
            ok = ([j isKindOfClass:[NSDictionary class]] && [[j[@"status"] description] isEqualToString:@"ok"]);
        }
        if (!ok) {
            dispatch_async(dispatch_get_main_queue(), ^{
                OIFReelSavedCache()[numPK] = @(!nextSaved);
                OIFReelsOverlayView *st = ws;
                if (!st) return;
                id curItem = OIFOvInvokeObj(st.sectionController, "_feedItem");
                NSString *curPK = [[[OIFOvInvokeObj(curItem, "pk") description] componentsSeparatedByString:@"_"] firstObject] ?: @"";
                if ([curPK isEqualToString:numPK]) {
                    st.isSaved = !nextSaved;
                    [st.saveBtn setImage:OIFIconBookmark(!nextSaved) forState:UIControlStateNormal];
                }
            });
        }
    });
}

- (void)onMenuTap {
    [self animateBounce:_menuBtn];
    id sc = self.sectionController;
    SEL s = sel_registerName("videoFeedActionsBarViewDidTapOverflowButton:");
    if (sc && [sc respondsToSelector:s]) ((void (*)(id, SEL, id))objc_msgSend)(sc, s, nil);
}

- (void)onUserTap {
    id sc = self.sectionController;
    id item = OIFOvInvokeObj(sc, "_feedItem");
    id user = OIFOvInvokeObj(item, "user");
    id del = OIFOvReadIvar(sc, "_delegate");
    SEL s = sel_registerName("tvVideoSectionController:didTapUser:");
    if (del && user && [del respondsToSelector:s]) {
        ((void (*)(id, SEL, id, id))objc_msgSend)(del, s, sc, user);
    }
}

// === Direct Scrubber Handling ===
- (void)captureScrubPreview {
    UIView *vidView = OIFOvReadIvar(self.sectionController, "_videoView");
    if (![vidView isKindOfClass:[UIView class]] || vidView.bounds.size.width < 10) return;
    CGSize sz = CGSizeMake(62, 104);
    UIGraphicsBeginImageContextWithOptions(sz, YES, 1.0);
    CGContextSetInterpolationQuality(UIGraphicsGetCurrentContext(), kCGInterpolationHigh);
    [vidView drawViewHierarchyInRect:CGRectMake(0, 0, sz.width, sz.height) afterScreenUpdates:NO];
    UIImage *snap = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    if (snap) _scrubPreviewImg.image = snap;
}

- (void)performPlayerSeek:(double)target precise:(BOOL)precise {
    id sc = self.sectionController;
    id player = OIFOvReadIvar(sc, "_videoPlayer");
    if (!player) return;
    SEL s0 = sel_registerName("seekToTime:preciseTime:");
    if ([player respondsToSelector:s0]) {
        Method m = class_getInstanceMethod([player class], s0);
        char argType[16] = {0};
        if (m) method_getArgumentType(m, 2, argType, sizeof(argType));
        if (argType[0] == 'f') {
            ((void (*)(id, SEL, float, BOOL))objc_msgSend)(player, s0, (float)target, precise);
        } else {
            ((void (*)(id, SEL, double, BOOL))objc_msgSend)(player, s0, target, precise);
        }
    }
}

- (void)seekToFraction:(double)frac atViewX:(CGFloat)vx precise:(BOOL)precise allowSeek:(BOOL)allowSeek {
    id sc = self.sectionController;
    id player = OIFOvReadIvar(sc, "_videoPlayer");
    if (_durTime <= 0.1 && player) _durTime = OIFOvInvokeDouble(player, "duration");
    if (_durTime <= 0.1) _durTime = 15.0;

    double target = MIN(_durTime, MAX(0.0, frac * _durTime));
    _curTime = target;
    _scrubThumbX = vx;
    _scrubFill.frame = CGRectMake(0, 0, _scrubTrack.bounds.size.width * frac, _scrubTrack.bounds.size.height);
    _scrubTimeLbl.text = [NSString stringWithFormat:@"%@ / %@", OIFFormatTime(target), OIFFormatTime(_durTime)];
    [self layoutScrubPopupAtX:vx];

    if (allowSeek) {
        double seekTarget = target;
        if (!precise && !_isScrubbing && target >= 1.5 && _durTime > 3.0) {
            seekTarget = MIN(_durTime - 0.3, target + 1.2);
        }
        [self performPlayerSeek:seekTarget precise:precise];
        if (_isScrubbing) [self captureScrubPreview];
    }
}

- (void)handleScrubPhase:(NSInteger)phase frac:(double)frac viewX:(CGFloat)vx {
    static double sLastScrubSeekTS = 0;
    static double sLastScrubFrac = -1.0;
    double now = CFAbsoluteTimeGetCurrent();
    if (phase == 0) {
        _isScrubbing = YES;
        sLastScrubFrac = frac;
        sLastScrubSeekTS = now;
        id sc = self.sectionController;
        id player = OIFOvReadIvar(sc, "_videoPlayer");
        if (player) OIFOvInvokeVoid(player, "pause");
        [self setNeedsLayout];
        [self seekToFraction:frac atViewX:vx precise:NO allowSeek:NO];
        [UIView animateWithDuration:0.12 animations:^{
            self.scrubTimeLbl.alpha = 1.0;
            self.scrubPreviewBox.alpha = 1.0;
        }];
    } else if (phase == 1) {
        if (frac >= 0.0) sLastScrubFrac = frac;
        BOOL doSeek = (now - sLastScrubSeekTS >= 0.30);
        if (doSeek) sLastScrubSeekTS = now;
        [self seekToFraction:frac atViewX:vx precise:NO allowSeek:doSeek];
    } else {
        double finalFrac = (frac >= 0.0) ? frac : sLastScrubFrac;
        _isScrubbing = NO;
        if (finalFrac >= 0.0) {
            [self seekToFraction:finalFrac atViewX:vx precise:NO allowSeek:YES];
        }
        [self setNeedsLayout];
        [self setPausedState:NO animated:NO];
        __weak typeof(self) ws = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!ws || ws.isScrubbing || ws.isPaused) return;
            id sc2 = ws.sectionController;
            id p2 = OIFOvReadIvar(sc2, "_videoPlayer");
            if (sc2) OIFOvInvokeVoid(sc2, "tryResumePlayback");
            if (p2) OIFOvInvokeVoid(p2, "play");
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!ws || ws.isScrubbing || ws.isPaused) return;
            id sc2 = ws.sectionController;
            id p2 = OIFOvReadIvar(sc2, "_videoPlayer");
            BOOL playing = p2 && [p2 respondsToSelector:sel_registerName("isPlaying")]
                ? ((BOOL (*)(id, SEL))objc_msgSend)(p2, sel_registerName("isPlaying"))
                : NO;
            if (!playing) {
                if (sc2) OIFOvInvokeVoid(sc2, "tryResumePlayback");
                if (p2) OIFOvInvokeVoid(p2, "play");
            }
        });
        [UIView animateWithDuration:0.22 delay:0.35 options:0 animations:^{
            if (!self.isScrubbing) {
                self.scrubTimeLbl.alpha = 0.0;
                self.scrubPreviewBox.alpha = 0.0;
            }
        } completion:nil];
    }
}
@end

// === Draggable Glass Floating Dock (Reels) ===
@interface OIFDockActionTarget : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, weak) UIViewController *viewerVC;
@property (nonatomic, weak) UIView *dockView;
@property (nonatomic, weak) UIView *selPill;
@end

@implementation OIFDockActionTarget
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g1 shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)g2 {
    (void)g1; (void)g2;
    return NO;
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g1 shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer *)g2 {
    (void)g1;
    return [g2 isKindOfClass:[UIPanGestureRecognizer class]];
}

- (void)animateReelsPillTo:(NSInteger)idx from:(NSInteger)fromIdx animated:(BOOL)animated {
    UIView *dock = self.dockView;
    UIView *pill = self.selPill;
    if (!dock || !pill) return;
    CGFloat btnW = dock.bounds.size.width / 5.0;
    CGFloat dockH = dock.bounds.size.height;
    CGRect tf = CGRectMake(idx * btnW + 3.0, 3.0, btnW - 6.0, dockH - 6.0);
    OIFAnimatePillView(pill, tf, fromIdx, idx, animated);
}

- (void)switchToDockIndex:(NSInteger)idx {
    if (idx == 1) {
        [self animateReelsPillTo:1 from:1 animated:YES];
        return;
    }
    UIViewController *vc = self.viewerVC;
    if (!vc) return;
    id feedVC = OIFOvReadIvar(vc, "_videoFeedViewController");
    if (feedVC) OIFOvInvokeVoid(feedVC, "pause");

    id tbc = OIFFindTabBarController();
    id tb = tbc ? (OIFOvReadIvar(tbc, "_tabBar") ?: OIFOvInvokeObj(tbc, "tabBar")) : nil;
    NSArray *btns = tb ? (OIFOvReadIvar(tb, "_tabButtons") ?: OIFOvInvokeObj(tb, "tabButtons")) : nil;
    id feedTgt = tb ? objc_getAssociatedObject(tb, "OIFFeedDockTarget") : nil;

    if (idx != 2) {
        gOIFGlobalDockIdx = idx;
        NSInteger arrIdx = (idx == 0) ? 0 : (idx == 3 ? 2 : (idx == 4 ? 5 : 0));
        if ([btns isKindOfClass:[NSArray class]] && arrIdx < (NSInteger)btns.count) {
            id b = btns[arrIdx];
            if ([b isKindOfClass:[UIControl class]]) {
                [UIView performWithoutAnimation:^{
                    [(UIControl *)b sendActionsForControlEvents:UIControlEventTouchUpInside];
                }];
            }
        }
        if (feedTgt && [feedTgt respondsToSelector:sel_registerName("movePillToIndex:animated:")]) {
            ((void (*)(id, SEL, NSInteger, BOOL))objc_msgSend)(feedTgt, sel_registerName("movePillToIndex:animated:"), idx, NO);
        }
    }

    UIViewController *presenter = vc.presentingViewController ?: vc;
    [presenter dismissViewControllerAnimated:NO completion:^{
        if (idx == 2) {
            gOIFGlobalDockIdx = 1;
            OIFTriggerNativeDirect();
        }
    }];
}

- (void)onDockTap:(UIButton *)btn { [self switchToDockIndex:btn.tag]; }

- (void)onDockLongPress:(UILongPressGestureRecognizer *)gr {
    UIView *dock = self.dockView;
    UIView *pill = self.selPill;
    if (!dock || !pill) return;
    CGFloat btnW = dock.bounds.size.width / 5.0;
    CGFloat x = [gr locationInView:dock].x;
    NSInteger idx = (NSInteger)floor(x / btnW);
    if (idx < 0) idx = 0;
    if (idx > 4) idx = 4;

    if (gr.state == UIGestureRecognizerStateBegan) {
        [UIView animateWithDuration:0.14 animations:^{
            pill.transform = CGAffineTransformMakeScale(1.12, 1.08);
            pill.center = CGPointMake((idx + 0.5) * btnW, dock.bounds.size.height * 0.5);
        }];
    } else if (gr.state == UIGestureRecognizerStateChanged) {
        [UIView animateWithDuration:0.06 animations:^{
            pill.center = CGPointMake(MIN(dock.bounds.size.width - btnW * 0.5, MAX(btnW * 0.5, x)), dock.bounds.size.height * 0.5);
        }];
    } else {
        BOOL ended = (gr.state == UIGestureRecognizerStateEnded);
        [UIView animateWithDuration:0.16 animations:^{
            pill.transform = CGAffineTransformIdentity;
            pill.center = CGPointMake((idx + 0.5) * btnW, dock.bounds.size.height * 0.5);
        } completion:^(BOOL fin) {
            (void)fin;
            if (ended) [self switchToDockIndex:idx];
        }];
    }
}
@end

UIView *OIFCreateReelsFloatingDock(UIViewController *viewerVC) {
    CGFloat sw = [UIScreen mainScreen].bounds.size.width;
    CGSize dockSize = OIFFloatingDockSize(sw, 62.0);
    CGFloat dockW = dockSize.width, dockH = dockSize.height;
    UIView *dock = [[UIView alloc] initWithFrame:CGRectMake(0, 0, dockW, dockH)];
    dock.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.78];
    dock.layer.cornerRadius = dockH * 0.5;
    dock.layer.borderWidth = 0.9;
    dock.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.34].CGColor;
    dock.clipsToBounds = YES;

    // Subtle top specular glass sheen
    UIView *sheen = [[UIView alloc] initWithFrame:CGRectMake(14, 0.5, dockW - 28, 1.0)];
    sheen.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.35];
    sheen.userInteractionEnabled = NO;
    [dock addSubview:sheen];

    CGFloat btnW = dockW / 5.0;
    NSInteger startIdx = (gOIFGlobalDockIdx >= 0 && gOIFGlobalDockIdx <= 4) ? gOIFGlobalDockIdx : 1;
    UIView *selPill = [[UIView alloc] initWithFrame:CGRectMake(startIdx * btnW + 3.0, 3.0, btnW - 6.0, dockH - 6.0)];
    selPill.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.20];
    selPill.layer.cornerRadius = (dockH - 6) * 0.5;
    selPill.layer.borderWidth = 0.8;
    selPill.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.38].CGColor;
    selPill.userInteractionEnabled = NO;
    [dock addSubview:selPill];

    OIFDockActionTarget *tgt = [OIFDockActionTarget new];
    tgt.viewerVC = viewerVC;
    tgt.dockView = dock;
    tgt.selPill = selPill;
    objc_setAssociatedObject(dock, "OIFDockTarget", tgt, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:tgt action:@selector(onDockLongPress:)];
    lp.minimumPressDuration = 0.12;
    lp.allowableMovement = 40.0;
    lp.cancelsTouchesInView = YES;
    lp.delegate = tgt;
    [dock addGestureRecognizer:lp];

    UIButton *profBtn = nil;
    for (NSInteger i = 0; i < 5; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        b.tag = i;
        b.frame = CGRectMake(i * btnW, 0, btnW, dockH);
        [b setImage:OIFIconDock(i) forState:UIControlStateNormal];
        [b addTarget:tgt action:@selector(onDockTap:) forControlEvents:UIControlEventTouchUpInside];
        [dock addSubview:b];
        if (i == 4) profBtn = b;
    }
    if (profBtn) {
        __weak UIButton *wp = profBtn;
        OIFLoadMyAvatarIfNeeded(^(UIImage *img) {
            [wp setImage:img forState:UIControlStateNormal];
        });
    }
    NSInteger fromIdx = startIdx;
    gOIFGlobalDockIdx = 1;
    {
        id tbc = OIFFindTabBarController();
        id tb = tbc ? (OIFOvReadIvar(tbc, "_tabBar") ?: OIFOvInvokeObj(tbc, "tabBar")) : nil;
        id feedTgt = tb ? objc_getAssociatedObject(tb, "OIFFeedDockTarget") : nil;
        SEL mvSel = sel_registerName("movePillToIndex:animated:");
        if (feedTgt && [feedTgt respondsToSelector:mvSel]) {
            ((void (*)(id, SEL, NSInteger, BOOL))objc_msgSend)(feedTgt, mvSel, 1, NO);
        }
    }
    if (fromIdx != 1) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [tgt animateReelsPillTo:1 from:fromIdx animated:YES];
        });
    }
    return dock;
}

// === White Glass Draggable Dock (Main Feed IGTabBar: Home, Reels, Direct, Search, Profile) ===
@interface OIFFeedDockTarget : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, weak) UIView *tabBar;
@property (nonatomic, weak) UIView *pillBox;
@property (nonatomic, weak) UIView *selPill;
@property (nonatomic, strong) NSArray *orderedButtons;
@property (nonatomic, assign) NSInteger activeIdx;
@end

@implementation OIFFeedDockTarget
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g1 shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)g2 {
    (void)g1; (void)g2;
    return NO;
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g1 shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer *)g2 {
    (void)g1;
    return [g2 isKindOfClass:[UIPanGestureRecognizer class]];
}

- (void)movePillToIndex:(NSInteger)idx animated:(BOOL)animated {
    UIView *box = self.pillBox;
    UIView *sel = self.selPill;
    if (!box || !sel || self.orderedButtons.count == 0) return;
    if (idx < 0 || idx >= (NSInteger)self.orderedButtons.count) return;
    NSInteger fromIdx = self.activeIdx;
    self.activeIdx = idx;
    gOIFGlobalDockIdx = idx;
    CGFloat btnW = box.bounds.size.width / (CGFloat)self.orderedButtons.count;
    CGFloat pillH = box.bounds.size.height;
    CGRect targetFrame = CGRectMake(idx * btnW + 3.0, 3.0, btnW - 6.0, pillH - 6.0);
    OIFAnimatePillView(sel, targetFrame, fromIdx, idx, animated);
}

- (void)onAnyTabTap:(UIControl *)sender {
    NSUInteger idx = [self.orderedButtons indexOfObject:sender];
    if (idx == 1 && [sender isKindOfClass:[UIButton class]]) {
        // Hold filled dark Reels icon during modal transition so it never flashes hollow
        UIButton *rb = (UIButton *)sender;
        UIColor *darkTint = [UIColor colorWithWhite:0.10 alpha:1.0];
        UIImage *filled = OIFIconReelsTab(YES, darkTint);
        [rb setImage:filled forState:UIControlStateNormal];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [rb setImage:OIFIconReelsTab(NO, darkTint) forState:UIControlStateNormal];
        });
        return;
    }
    if (idx != NSNotFound && idx != 2 && !OIFShouldSuppressDirectSlide()) {
        [self movePillToIndex:(NSInteger)idx animated:YES];
    }
}

- (void)onDirectTap {
    OIFTriggerNativeDirect();
}

- (void)onLongPress:(UILongPressGestureRecognizer *)gr {
    UIView *box = self.pillBox;
    UIView *sel = self.selPill;
    NSArray *btns = self.orderedButtons;
    if (!box || !sel || btns.count == 0) return;
    CGFloat btnW = box.bounds.size.width / (CGFloat)btns.count;
    CGFloat x = [gr locationInView:box].x;
    NSInteger idx = (NSInteger)floor(x / btnW);
    if (idx < 0) idx = 0;
    if (idx >= (NSInteger)btns.count) idx = (NSInteger)btns.count - 1;

    if (gr.state == UIGestureRecognizerStateBegan) {
        [UIView animateWithDuration:0.14 animations:^{
            sel.transform = CGAffineTransformMakeScale(1.12, 1.08);
            sel.center = CGPointMake((idx + 0.5) * btnW, box.bounds.size.height * 0.5);
        }];
    } else if (gr.state == UIGestureRecognizerStateChanged) {
        [UIView animateWithDuration:0.06 animations:^{
            sel.center = CGPointMake(MIN(box.bounds.size.width - btnW * 0.5, MAX(btnW * 0.5, x)), box.bounds.size.height * 0.5);
        }];
    } else {
        BOOL ended = (gr.state == UIGestureRecognizerStateEnded);
        [UIView animateWithDuration:0.16 animations:^{
            sel.transform = CGAffineTransformIdentity;
            sel.center = CGPointMake((idx + 0.5) * btnW, box.bounds.size.height * 0.5);
        } completion:^(BOOL fin) {
            (void)fin;
            if (!ended) return;
            self.activeIdx = idx;
            id b = btns[idx];
            if ([b isKindOfClass:[UIControl class]]) {
                [(UIControl *)b sendActionsForControlEvents:UIControlEventTouchUpInside];
            }
        }];
    }
}
@end

static CGFloat gOIFDockBottomOffset = 26.5;
CGFloat OIFGetFeedDockBottomOffset(void) { return gOIFDockBottomOffset; }

static void OIFApplyLightDockGlass(UIView *dock, BOOL lightBackdrop) {
    BOOL useNeutralGlass = OIFFullscreenLayoutEnabled() && lightBackdrop;
    dock.backgroundColor = [UIColor colorWithWhite:useNeutralGlass ? 0.78 : 1.0
                                           alpha:useNeutralGlass ? 0.28 : 0.22];
    dock.layer.borderWidth = 0.9;
    dock.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.70].CGColor;
    dock.clipsToBounds = YES;

    UIBlurEffectStyle style = useNeutralGlass ? UIBlurEffectStyleLight : UIBlurEffectStyleExtraLight;
    UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:style]];
    blur.frame = dock.bounds;
    blur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    blur.alpha = useNeutralGlass ? 0.58 : 0.68;
    blur.userInteractionEnabled = NO;
    [dock addSubview:blur];

    UIView *sheen = [[UIView alloc] initWithFrame:CGRectMake(14.0, 0.5, CGRectGetWidth(dock.bounds) - 28.0, 1.0)];
    sheen.tag = 99189;
    sheen.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    sheen.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.75];
    sheen.userInteractionEnabled = NO;
    [dock addSubview:sheen];
}

void OIFUpdateFeedGlassDock(UIView *tb, NSArray *btns, NSInteger selectedIdx) {
    (void)selectedIdx;
    if (!tb || btns.count < 5) return;
    CGFloat w = tb.bounds.size.width;
    BOOL expanded = OIFFullscreenLayoutEnabled() && w >= 600.0;
    CGSize fullscreenSize = OIFFloatingDockSize(w, CGFLOAT_MAX);
    CGFloat bottomOffset = OIFFloatingDockOffset(0.0);
    CGFloat requiredHeight = bottomOffset + fullscreenSize.height * 0.5;
    if (expanded && tb.superview && CGRectGetHeight(tb.frame) > 0.0 &&
        CGRectGetHeight(tb.frame) < requiredHeight && CGAffineTransformIsIdentity(tb.transform)) {
        CGRect frame = tb.frame;
        frame.origin.y = CGRectGetMaxY(frame) - requiredHeight;
        frame.size.height = requiredHeight;
        tb.frame = frame;
    }
    CGFloat h = tb.bounds.size.height;
    CGSize pillSize = expanded ? fullscreenSize : OIFFloatingDockSize(w, h - 4.0);
    CGFloat pillW = pillSize.width, pillH = pillSize.height;
    CGFloat centerY = expanded ? h - bottomOffset : h * 0.5 - 2.0;
    CGRect pillFrame = CGRectMake((w - pillW) * 0.5, centerY - pillH * 0.5, pillW, pillH);

    UIView *pill = [tb viewWithTag:99183];
    OIFFeedDockTarget *tgt = objc_getAssociatedObject(tb, "OIFFeedDockTarget");
    if (!pill) {
        pill = [[UIView alloc] initWithFrame:pillFrame];
        pill.tag = 99183;
        pill.userInteractionEnabled = NO;
        OIFApplyLightDockGlass(pill, NO);

        UIView *sel = [[UIView alloc] init];
        sel.tag = 99185;
        sel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.06];
        sel.layer.borderWidth = 0.8;
        sel.layer.borderColor = [UIColor colorWithWhite:0.0 alpha:0.12].CGColor;
        sel.userInteractionEnabled = NO;
        [pill addSubview:sel];

        tgt = [OIFFeedDockTarget new];
        tgt.tabBar = tb;
        tgt.pillBox = pill;
        tgt.selPill = sel;
        objc_setAssociatedObject(tb, "OIFFeedDockTarget", tgt, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:tgt action:@selector(onLongPress:)];
        lp.minimumPressDuration = 0.12;
        lp.allowableMovement = 40.0;
        lp.cancelsTouchesInView = YES;
        lp.delegate = tgt;
        [tb addGestureRecognizer:lp];

        [tb insertSubview:pill atIndex:0];
    }
    pill.frame = pillFrame;
    pill.layer.cornerRadius = pillH * 0.5;
    UIView *sheen = [pill viewWithTag:99189];
    if (sheen) sheen.frame = CGRectMake(14, 0.5, pillW - 28, 1.0);

    UIButton *directBtn = (UIButton *)[tb viewWithTag:99186];
    UIColor *darkTint = [UIColor colorWithWhite:0.10 alpha:1.0];
    if (!directBtn) {
        directBtn = [UIButton buttonWithType:UIButtonTypeCustom];
        directBtn.tag = 99186;
        directBtn.tintColor = darkTint;
        [directBtn setImage:OIFIconDirectTab(darkTint) forState:UIControlStateNormal];
        [directBtn addTarget:tgt action:@selector(onDirectTap) forControlEvents:UIControlEventTouchUpInside];
        [tb addSubview:directBtn];
    }

    // Actual 6 tab buttons: [0:Home, 1:Reels, 2:Search, 3:Plus(+), 4:Heart, 5:Profile]
    UIView *bHome = btns[0];
    UIView *bReels = btns[1];
    UIView *bSearch = btns[2];
    UIView *bProf = (btns.count >= 6) ? btns[5] : btns.lastObject;

    for (NSUInteger i = 0; i < btns.count; i++) {
        UIView *v = btns[i];
        BOOL keep = (v == bHome || v == bReels || v == bSearch || v == bProf);
        v.hidden = NO;
        v.alpha = keep ? 1.0 : 0.0;
        v.userInteractionEnabled = keep;
        if (!keep) v.frame = CGRectMake(50.0, 0.0, 44.0, 44.0);
    }

    // Order: [Home, Reels, Direct, Search, Profile]
    NSArray *ordered = @[bHome, bReels, directBtn, bSearch, bProf];
    if (tgt) tgt.orderedButtons = ordered;

    NSInteger sIdx = tgt ? tgt.activeIdx : 0;
    for (NSUInteger i = 0; i < ordered.count; i++) {
        if ([ordered[i] isKindOfClass:[UIControl class]] && ((UIControl *)ordered[i]).selected) {
            sIdx = (NSInteger)i;
            break;
        }
    }

    CGFloat btnW = pillW / 5.0;
    if (tb.window) {
        CGPoint absCenter = [tb convertPoint:pill.center toView:nil];
        CGFloat sh = [UIScreen mainScreen].bounds.size.height;
        CGFloat off = sh - absCenter.y;
        if (off > 15.0 && off < 60.0) gOIFDockBottomOffset = off;
    }

    UIView *sel = [pill viewWithTag:99185];
    if (sel && CGAffineTransformIsIdentity(sel.transform)) {
        if (sel.bounds.size.width <= 1.0 ||
            (OIFFullscreenLayoutEnabled() && (fabs(sel.bounds.size.width - (btnW - 6.0)) > 0.5 ||
                                               fabs(sel.bounds.size.height - (pillH - 6.0)) > 0.5))) {
            [tgt movePillToIndex:sIdx animated:NO];
        } else if (tgt.activeIdx != sIdx && !OIFShouldSuppressDirectSlide()) {
            [tgt movePillToIndex:sIdx animated:YES];
        }
    }

    for (NSUInteger i = 0; i < ordered.count; i++) {
        UIView *bv = ordered[i];
        bv.frame = CGRectMake(pillFrame.origin.x + i * btnW, pillFrame.origin.y, btnW, pillH);
        bv.tintColor = darkTint;
        if ([bv isKindOfClass:[UIControl class]] && bv != directBtn) {
            UIControl *ctrl = (UIControl *)bv;
            if (!objc_getAssociatedObject(ctrl, "OIFTabHooked")) {
                [ctrl addTarget:tgt action:@selector(onAnyTabTap:) forControlEvents:UIControlEventTouchUpInside];
                objc_setAssociatedObject(ctrl, "OIFTabHooked", @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }
        if (i == 0 && [bv isKindOfClass:[UIButton class]]) {
            UIButton *hb = (UIButton *)bv;
            UIImage *hNorm = OIFIconHomeTab(NO, darkTint);
            UIImage *hSel = OIFIconHomeTab(YES, darkTint);
            [hb setImage:hNorm forState:UIControlStateNormal];
            [hb setImage:hSel forState:UIControlStateSelected];
            [hb setImage:hSel forState:UIControlStateHighlighted];
            [hb setImage:hSel forState:(UIControlStateSelected | UIControlStateHighlighted)];
        } else if (i == 1 && [bv isKindOfClass:[UIButton class]]) {
            UIButton *rb = (UIButton *)bv;
            UIImage *rNorm = OIFIconReelsTab(NO, darkTint);
            UIImage *rSel = OIFIconReelsTab(YES, darkTint);
            [rb setImage:rNorm forState:UIControlStateNormal];
            [rb setImage:rSel forState:UIControlStateSelected];
            [rb setImage:rSel forState:UIControlStateHighlighted];
            [rb setImage:rSel forState:(UIControlStateSelected | UIControlStateHighlighted)];
        } else if (i == 3 && [bv isKindOfClass:[UIButton class]]) {
            UIButton *sb = (UIButton *)bv;
            UIImage *sImg = OIFIconSearchTab(darkTint);
            [sb setImage:sImg forState:UIControlStateNormal];
            [sb setImage:sImg forState:UIControlStateSelected];
            [sb setImage:sImg forState:UIControlStateHighlighted];
            [sb setImage:sImg forState:(UIControlStateSelected | UIControlStateHighlighted)];
        } else if (i == 4 && [bv isKindOfClass:[UIButton class]]) {
            UIButton *pb = (UIButton *)bv;
            if (gOIFMyAvatarImg) {
                [pb setImage:gOIFMyAvatarImg forState:UIControlStateNormal];
                [pb setImage:gOIFMyAvatarImg forState:UIControlStateSelected];
                [pb setImage:gOIFMyAvatarImg forState:UIControlStateHighlighted];
                [pb setImage:gOIFMyAvatarImg forState:(UIControlStateSelected | UIControlStateHighlighted)];
            } else {
                __weak UIButton *wp = pb;
                if (!gOIFMyAvatarLoading) OIFLoadMyAvatarIfNeeded(^(UIImage *img) {
                    [wp setImage:img forState:UIControlStateNormal];
                    [wp setImage:img forState:UIControlStateSelected];
                    [wp setImage:img forState:UIControlStateHighlighted];
                    [wp setImage:img forState:(UIControlStateSelected | UIControlStateHighlighted)];
                });
            }
        }
        [tb bringSubviewToFront:bv];
    }
}


// === White Glass Floating Dock for Direct Inbox ===
@interface OIFDirectDockTarget : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, weak) UIViewController *directVC;
@property (nonatomic, weak) UIView *dockView;
@property (nonatomic, weak) UIView *selPill;
@end

@implementation OIFDirectDockTarget
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g1 shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)g2 {
    (void)g1; (void)g2;
    return NO;
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g1 shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer *)g2 {
    (void)g1;
    return [g2 isKindOfClass:[UIPanGestureRecognizer class]];
}

- (void)moveDirectPillToIndex:(NSInteger)idx fromIndex:(NSInteger)fromIdx animated:(BOOL)animated {
    UIView *dock = self.dockView;
    UIView *pill = self.selPill;
    if (!dock || !pill) return;
    CGFloat btnW = dock.bounds.size.width / 5.0;
    CGFloat dockH = dock.bounds.size.height;
    CGRect tf = CGRectMake(idx * btnW + 3.0, 3.0, btnW - 6.0, dockH - 6.0);
    OIFAnimatePillView(pill, tf, fromIdx, idx, animated);
}

- (void)resetPillToDirect {
    [self moveDirectPillToIndex:2 fromIndex:2 animated:NO];
}

- (void)switchToDockIndex:(NSInteger)idx {
    if (idx == 2) {
        [self moveDirectPillToIndex:2 fromIndex:2 animated:YES];
        return;
    }
    id scrollVC = OIFFindScrollingContainerVC();
    id tbc = OIFFindTabBarController();
    id tb = tbc ? (OIFOvReadIvar(tbc, "_tabBar") ?: OIFOvInvokeObj(tbc, "tabBar")) : nil;
    NSArray *btns = tb ? (OIFOvReadIvar(tb, "_tabButtons") ?: OIFOvInvokeObj(tb, "tabButtons")) : nil;
    OIFFeedDockTarget *feedTgt = tb ? objc_getAssociatedObject(tb, "OIFFeedDockTarget") : nil;
    // btns: [0:Home, 1:Reels, 2:Search, 3:Plus, 4:Heart, 5:Profile]
    NSInteger arrIdx = (idx == 0) ? 0 : (idx == 1 ? 1 : (idx == 3 ? 2 : (idx == 4 ? 5 : 0)));

    gOIFSuppressDirectSlide = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        gOIFSuppressDirectSlide = NO;
    });

    // 1. Place the Main Feed pill at Direct (index 2) without animation so it can glide from 2 -> idx
    if (feedTgt) {
        [feedTgt movePillToIndex:2 animated:NO];
    }

    // 2. If switching to Home (0), Search (3), or Profile (4), switch tab without animation
    if (idx != 1 && [btns isKindOfClass:[NSArray class]] && arrIdx < (NSInteger)btns.count) {
        id b = btns[arrIdx];
        if ([b isKindOfClass:[UIControl class]]) {
            [UIView performWithoutAnimation:^{
                [(UIControl *)b sendActionsForControlEvents:UIControlEventTouchUpInside];
            }];
        }
        if (feedTgt) {
            [feedTgt movePillToIndex:2 animated:NO];
        }
    }

    // 3. Return from Direct to IGTabBarController without horizontal slide
    SEL focusTabSel = sel_registerName("focusTabBarControllerAnimated:");
    if (scrollVC && [scrollVC respondsToSelector:focusTabSel]) {
        [UIView performWithoutAnimation:^{
            ((void (*)(id, SEL, BOOL))objc_msgSend)(scrollVC, focusTabSel, NO);
        }];
    }

    // 4. Now smoothly animate the pill from Direct (2) -> chosen tab (idx) in next CATransaction
    if (idx != 1) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.035 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (feedTgt) [feedTgt movePillToIndex:idx animated:YES];
        });
    } else if ([btns isKindOfClass:[NSArray class]] && arrIdx < (NSInteger)btns.count) {
        gOIFGlobalDockIdx = 2;
        id b = btns[arrIdx];
        if ([b isKindOfClass:[UIControl class]]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [(UIControl *)b sendActionsForControlEvents:UIControlEventTouchUpInside];
            });
        }
    }
}

- (void)onDirectDockTap:(UIButton *)btn {
    [self switchToDockIndex:btn.tag];
}

- (void)onDirectDockLongPress:(UILongPressGestureRecognizer *)gr {
    UIView *dock = self.dockView;
    UIView *pill = self.selPill;
    if (!dock || !pill) return;
    CGFloat btnW = dock.bounds.size.width / 5.0;
    CGFloat x = [gr locationInView:dock].x;
    NSInteger idx = (NSInteger)floor(x / btnW);
    if (idx < 0) idx = 0;
    if (idx > 4) idx = 4;

    if (gr.state == UIGestureRecognizerStateBegan) {
        [UIView animateWithDuration:0.14 animations:^{
            pill.transform = CGAffineTransformMakeScale(1.12, 1.08);
            pill.center = CGPointMake((idx + 0.5) * btnW, dock.bounds.size.height * 0.5);
        }];
    } else if (gr.state == UIGestureRecognizerStateChanged) {
        [UIView animateWithDuration:0.06 animations:^{
            pill.center = CGPointMake(MIN(dock.bounds.size.width - btnW * 0.5, MAX(btnW * 0.5, x)), dock.bounds.size.height * 0.5);
        }];
    } else {
        BOOL ended = (gr.state == UIGestureRecognizerStateEnded);
        [UIView animateWithDuration:0.16 animations:^{
            pill.transform = CGAffineTransformIdentity;
            pill.center = CGPointMake((idx + 0.5) * btnW, dock.bounds.size.height * 0.5);
        } completion:^(BOOL fin) {
            (void)fin;
            if (ended) [self switchToDockIndex:idx];
            else [self resetPillToDirect];
        }];
    }
}
@end

UIView *OIFCreateDirectFloatingDock(UIViewController *directVC) {
    CGFloat sw = [UIScreen mainScreen].bounds.size.width;
    CGSize dockSize = OIFFloatingDockSize(sw, 62.0);
    CGFloat dockW = dockSize.width, dockH = dockSize.height;
    UIView *dock = [[UIView alloc] initWithFrame:CGRectMake(0, 0, dockW, dockH)];
    dock.layer.cornerRadius = dockH * 0.5;
    OIFApplyLightDockGlass(dock, YES);

    CGFloat btnW = dockW / 5.0;
    NSInteger initIdx = (gOIFPendingDirectFromIdx >= 0 && gOIFPendingDirectFromIdx <= 4) ? gOIFPendingDirectFromIdx : 2;
    UIView *selPill = [[UIView alloc] initWithFrame:CGRectMake(initIdx * btnW + 3.0, 3.0, btnW - 6.0, dockH - 6.0)];
    selPill.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.06];
    selPill.layer.cornerRadius = (dockH - 6.0) * 0.5;
    selPill.layer.borderWidth = 0.8;
    selPill.layer.borderColor = [UIColor colorWithWhite:0.0 alpha:0.12].CGColor;
    selPill.userInteractionEnabled = NO;
    [dock addSubview:selPill];

    OIFDirectDockTarget *tgt = [OIFDirectDockTarget new];
    tgt.directVC = directVC;
    tgt.dockView = dock;
    tgt.selPill = selPill;
    objc_setAssociatedObject(dock, "OIFDirectDockTarget", tgt, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:tgt action:@selector(onDirectDockLongPress:)];
    lp.minimumPressDuration = 0.12;
    lp.allowableMovement = 40.0;
    lp.cancelsTouchesInView = YES;
    lp.delegate = tgt;
    [dock addGestureRecognizer:lp];

    UIColor *darkTint = [UIColor colorWithWhite:0.10 alpha:1.0];
    UIButton *profBtn = nil;
    for (NSInteger i = 0; i < 5; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        b.tag = i;
        b.frame = CGRectMake(i * btnW, 0, btnW, dockH);
        b.tintColor = darkTint;
        UIImage *img = nil;
        if (i == 0) img = OIFIconHomeTab(NO, darkTint);
        else if (i == 1) img = OIFIconReelsTab(NO, darkTint);
        else if (i == 2) img = OIFIconDirectTab(darkTint);
        else if (i == 3) img = OIFIconSearchTab(darkTint);
        else img = gOIFMyAvatarImg ?: OIFIconDock(4);
        [b setImage:img forState:UIControlStateNormal];
        [b addTarget:tgt action:@selector(onDirectDockTap:) forControlEvents:UIControlEventTouchUpInside];
        [dock addSubview:b];
        if (i == 4) profBtn = b;
    }
    if (profBtn && !gOIFMyAvatarImg) {
        __weak UIButton *wp = profBtn;
        OIFLoadMyAvatarIfNeeded(^(UIImage *img) { [wp setImage:img forState:UIControlStateNormal]; });
    }
    gOIFDirectDockView = dock;
    return dock;
}

static void OIFRunDirectDockEntryAnimation(UIView *dock, int attempt) {
    UIView *useDock = dock ?: gOIFDirectDockView;
    if (!useDock) return;
    if (gOIFPendingDirectFromIdx < 0 || gOIFPendingDirectFromIdx == 2) return;
    OIFDirectDockTarget *tgt = objc_getAssociatedObject(useDock, "OIFDirectDockTarget");
    if (!tgt) return;

    // Immediately place pill at fromIdx so the very first committed frame in window is at fromIdx
    [tgt moveDirectPillToIndex:gOIFPendingDirectFromIdx fromIndex:gOIFPendingDirectFromIdx animated:NO];

    if (!useDock.window) {
        if (attempt < 12) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.02 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                OIFRunDirectDockEntryAnimation(useDock, attempt + 1);
            });
        }
        return;
    }
    NSInteger fromIdx = gOIFPendingDirectFromIdx;
    gOIFPendingDirectFromIdx = -1;
    gOIFGlobalDockIdx = 2;
    [tgt moveDirectPillToIndex:fromIdx fromIndex:fromIdx animated:NO];
    [useDock layoutIfNeeded];
    // Wait one render frame (0.04s) after dock enters window so Render Server has fromIdx committed
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.04 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [tgt moveDirectPillToIndex:2 fromIndex:fromIdx animated:YES];
    });
}

void OIFNotifyDirectDockAppeared(UIView *dock) {
    UIView *useDock = dock ?: gOIFDirectDockView;
    if (!useDock) return;
    if (gOIFPendingDirectFromIdx < 0 && gOIFGlobalDockIdx != 2) {
        gOIFPendingDirectFromIdx = gOIFGlobalDockIdx;
    }
    OIFRunDirectDockEntryAnimation(useDock, 0);
}
