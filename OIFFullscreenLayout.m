#import "OIFFullscreenLayout.h"
#import <objc/message.h>
#import <objc/runtime.h>

typedef struct IGAccountSettingsOverflowRows {
    BOOL value;
} OIFAccountSettingsOverflowRows;

@interface UIViewController (OIFFullscreenNativeSettings)
- (instancetype)initWithUserSession:(id)session;
- (instancetype)initWithUserSession:(id)session overflowRows:(OIFAccountSettingsOverflowRows)rows;
@end

@interface OIFFullscreenSettingsBack : NSObject
@property (nonatomic, weak) UIViewController *page;
- (void)goBack:(UIBarButtonItem *)sender;
@end

@implementation OIFFullscreenSettingsBack
- (void)goBack:(UIBarButtonItem *)sender {
    (void)sender;
    UIViewController *page = self.page;
    UINavigationController *navigation = page.navigationController;
    if (page && navigation.topViewController == page) {
        [navigation popViewControllerAnimated:YES];
    }
}
@end

static BOOL fullscreenEnabled;
static __weak UICollectionView *mainFeedCollection;
static __weak UICollectionView *directInboxCollection;
static char directRowDividerKey;
static char settingsRequestKey, settingsBackKey, avatarScaledKey, commentTextStateKey, mainFeedWidthKey;

static void (*originalLikedPostsSelection)(UIViewController *, SEL);
static void (*originalStoryTitleLayout)(UICollectionViewCell *, SEL);
static CGFloat (*originalStoryTitleHeight)(id, SEL, id, CGFloat);

static void (*originalSideTraySelection)(id, SEL, NSInteger);
static void (*originalStoryViewerLayout)(UIViewController *, SEL);
static void (*originalStoryCellLayout)(UICollectionViewCell *, SEL);
static void (*originalStoryContainerLayout)(UIView *, SEL);
static void (*originalStoryHeaderAvatarLayout)(UIView *, SEL);
static void (*originalStoryTrayAvatarLayout)(UIView *, SEL);
static BOOL (*originalSkipStoryTitleTransform)(UICollectionViewCell *, SEL);
static void (*originalFeedAvatarLayout)(UIView *, SEL);
static void (*originalFeedReactionButtonLayout)(UIButton *, SEL);
static void (*originalCommentComposerFrame)(UIView *, SEL, CGRect);
static void (*originalLegacyCommentThreadLayout)(UIViewController *, SEL);
static void (*originalCommentThreadV2Layout)(UIViewController *, SEL);
static void (*originalFeedLikesLayout)(UICollectionViewCell *, SEL);
static CGSize (*originalFeedLikesSize)(id, SEL, id, id, id, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, BOOL);
static char storyPictureFrameKey, ownStoryRingKey;
static void (*originalFeedItemHeaderLayout)(UIView *, SEL);
static CGSize (*originalFeedItemHeaderSize)(id, SEL, CGFloat);
static void (*originalFeedCaptionLayout)(UICollectionViewCell *, SEL);
static CGSize (*originalFeedCaptionSize)(id, SEL, id, id, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, BOOL);
static UIEdgeInsets (*originalCommentInset)(id, SEL);
static UIEdgeInsets (*originalCommentGroupInset)(id, SEL);
static CGSize (*originalCommentSize)(id, SEL, NSInteger);
static char crispTextGeometryKey;
static CGRect (*originalStoryOverlayFrame)(UIView *, SEL);
static void (*originalStoryOverlayLayout)(UIView *, SEL);
static CGSize (*originalStoryTrayItemSize)(id, SEL, NSInteger);
static CGSize (*originalStoryItemSize)(id, SEL, NSInteger);
static CGSize (*originalStoryTrayHeaderSize)(id, SEL, CGSize, BOOL);
static UIEdgeInsets (*originalMainFeedInsets)(UIViewController *, SEL);
static void (*originalStoryLayout)(UIView *, SEL);
static void (*originalStoryPreviewLayout)(UIView *, SEL);
static void (*originalLegacyCommentLayout)(UIView *, SEL);
static CGFloat (*originalFeedWidth)(id, SEL);
static UIEdgeInsets (*originalDirectInboxInsets)(UIViewController *, SEL);
static UIEdgeInsets (*originalDirectThreadInsets)(UIViewController *, SEL);

static id ObjectProperty(id owner, const char *name) {
    SEL selector = sel_registerName(name);
    if (![owner respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(owner, selector);
}

static id ObjectIvar(id owner, const char *name) {
    Ivar field = owner ? class_getInstanceVariable(object_getClass(owner), name) : NULL;
    const char *type = field ? ivar_getTypeEncoding(field) : NULL;
    return type && type[0] == '@' ? object_getIvar(owner, field) : nil;
}

static IMP InstallMethod(const char *name, SEL selector, IMP replacement) {
    Class cls = objc_getClass(name);
    Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
    if (!method) return NULL;
    IMP original = method_getImplementation(method);
    class_replaceMethod(cls, selector, replacement, method_getTypeEncoding(method));
    return original;
}

BOOL OIFFullscreenLayoutEnabled(void) {
    return fullscreenEnabled;
}

CGSize OIFFloatingDockSize(CGFloat width, CGFloat availableHeight) {
    CGFloat maxWidth = fullscreenEnabled ? 520.0 : 312.0;
    CGFloat maxHeight = fullscreenEnabled ? 62.0 : 42.0;
    return CGSizeMake(MAX(0, MIN(width - 16.0, maxWidth)),
                      MAX(0, MIN(availableHeight, maxHeight)));
}

CGFloat OIFFloatingDockOffset(CGFloat oldOffset) {
    return fullscreenEnabled ? 37.0 : oldOffset;
}

void OIFFullscreenScaleButtonIcon(UIButton *button, CGFloat factor) {
    if (fullscreenEnabled) button.imageView.transform = CGAffineTransformMakeScale(factor, factor);
}

static void SizeCollectionHorizontally(UIScrollView *list, UIView *root, CGFloat margin, CGFloat maxWidth) {
    UIView *parent = list.superview;
    if (!root || !parent || (parent != root && ![parent isDescendantOfView:root])) return;
    CGRect region = parent.bounds;
    if (CGRectGetWidth(region) < 600 || !CGAffineTransformIsIdentity(list.transform)) return;

    CGRect frame = list.frame;
    CGFloat width = MIN(CGRectGetWidth(region) - 2.0 * margin, maxWidth);
    CGFloat x = CGRectGetMidX(region) - width * 0.5;
    if (fabs(frame.size.width - width) < 0.5 && fabs(frame.origin.x - x) < 0.5) return;
    frame.origin.x = x;
    frame.size.width = width;
    list.frame = frame;
}

void OIFFullscreenLayoutMainFeed(UIViewController *screen) {
    if (!fullscreenEnabled || !screen.isViewLoaded) return;
    UICollectionView *list = ObjectProperty(screen, "collectionView");
    if (![list isKindOfClass:[UICollectionView class]]) return;
    mainFeedCollection = list;
    SizeCollectionHorizontally(list, screen.view, 0.0, CGFLOAT_MAX);
    UIEdgeInsets inset = list.contentInset;
    if (inset.left != 0.0 || inset.right != 0.0) {
        CGPoint offset = list.contentOffset;
        offset.x += inset.left;
        inset.left = 0.0;
        inset.right = 0.0;
        list.contentInset = inset;
        list.contentOffset = offset;
    }
    CGFloat width = CGRectGetWidth(list.bounds);
    NSNumber *previous = objc_getAssociatedObject(list, &mainFeedWidthKey);
    if (fabs(previous.doubleValue - width) > 0.5) {
        objc_setAssociatedObject(list, &mainFeedWidthKey, @(width), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [list.collectionViewLayout invalidateLayout];
    }
}

static const CGFloat mainFeedHeaderExtraHeight = 12.0;

static UIEdgeInsets FullscreenMainFeedInsets(UIViewController *screen, SEL cmd) {
    UIEdgeInsets insets = originalMainFeedInsets(screen, cmd);
    if (fullscreenEnabled && screen.isViewLoaded && CGRectGetWidth(screen.view.bounds) >= 600.0) {
        insets.top += mainFeedHeaderExtraHeight;
        insets.left = 0.0;
        insets.right = 0.0;
    }
    return insets;
}

static CGFloat FullscreenFeedWidth(id controller, SEL cmd) {
    CGFloat native = originalFeedWidth(controller, cmd);
    UICollectionView *list = mainFeedCollection;
    if (!list || !fullscreenEnabled) return native;
    id context = ObjectProperty(controller, "collectionContext");
    id owner = ObjectProperty(context, "collectionView");
    if (!context || (owner != list && context != list.dataSource)) return native;
    CGFloat width = CGRectGetWidth(list.bounds);
    return width >= 600.0 && native > 0 ? width : native;
}

static UIImage *FullscreenCameraIcon(void) {
    static UIImage *image;
    if (image) return image;
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(34.0, 34.0), NO, 0.0);
    [[UIColor colorWithWhite:0.10 alpha:1.0] setStroke];
    UIBezierPath *body = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(5, 8, 24, 20) cornerRadius:5];
    [body moveToPoint:CGPointMake(12, 8)];
    [body addLineToPoint:CGPointMake(14, 5.5)];
    [body addLineToPoint:CGPointMake(20, 5.5)];
    [body addLineToPoint:CGPointMake(22, 8)];
    body.lineWidth = 2.25;
    body.lineJoinStyle = kCGLineJoinRound;
    [body stroke];
    UIBezierPath *lens = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(12, 13, 10, 10)];
    lens.lineWidth = 2.25;
    [lens stroke];
    image = [UIGraphicsGetImageFromCurrentImageContext() imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    UIGraphicsEndImageContext();
    return image;
}

void OIFFullscreenLayoutMainFeedButtons(UIViewController *screen, UINavigationBar *bar,
                                       UIButton *plus, UIButton *heart) {
    if (!fullscreenEnabled || CGRectGetWidth(bar.bounds) < 600.0) return;
    id header = ObjectIvar(screen, "_headerController");
    UIView *headerView = ObjectProperty(header, "headerView") ?: ObjectIvar(header, "_headerView");
    UIButton *camera = ObjectProperty(headerView, "cameraButton") ?: ObjectIvar(headerView, "_cameraButton");

    CGFloat barWidth = CGRectGetWidth(bar.bounds);
    CGFloat side = MIN(44.0, CGRectGetHeight(bar.bounds));
    if (side < 34.0) return;
    CGFloat y = (CGRectGetHeight(bar.bounds) - side) * 0.5;
    CGFloat plusX = 76.0;
    if ([camera isKindOfClass:[UIButton class]] && camera.superview == headerView && headerView.superview == bar) {
        camera.frame = [bar convertRect:CGRectMake(23.0, y, side, side) toView:headerView];
        UIImage *icon = FullscreenCameraIcon();
        if ([camera imageForState:UIControlStateNormal] != icon) {
            [camera setImage:icon forState:UIControlStateNormal];
        }
        plusX = 23.0 + side + 12.0;
    }
    for (UIView *view in headerView.subviews) {
        if (view == camera || view.hidden || ![view isKindOfClass:[UIButton class]]) continue;
        UIButton *logo = (UIButton *)view;
        if (CGRectGetWidth(logo.bounds) > 90.0 && fabs(logo.center.x - barWidth * 0.5) < 10.0) {
            OIFFullscreenScaleButtonIcon(logo, 1.12);
            break;
        }
    }
    plus.frame = CGRectMake(plusX, y, side, side);
    heart.frame = CGRectMake(barWidth - side - 19.0, y, side, side);

    if (headerView.superview != bar) return;
    UIView *background = [headerView viewWithTag:99196];
    if (!background) {
        background = [[UIView alloc] init];
        background.tag = 99196;
        background.userInteractionEnabled = NO;
        background.backgroundColor = [UIColor whiteColor];
        [headerView insertSubview:background atIndex:0];
    }
    CGRect extension = CGRectMake(0.0, CGRectGetHeight(bar.bounds) - 1.0,
                                  barWidth, mainFeedHeaderExtraHeight + 1.0);
    background.frame = [bar convertRect:extension toView:headerView];
}

void OIFFullscreenConfigurePresentation(UIViewController *controller) {
    if (!fullscreenEnabled || !controller) return;
    UIViewController *content = controller;
    if ([controller isKindOfClass:[UINavigationController class]]) {
        content = [(UINavigationController *)controller topViewController];
    }
    if ([controller isKindOfClass:objc_getClass("IGDirectInboxNavigationController")] ||
        [content isKindOfClass:objc_getClass("IGDirectInboxViewController")] ||
        [content isKindOfClass:objc_getClass("IGDirectThreadViewController")]) {
        controller.modalPresentationStyle = UIModalPresentationFullScreen;
    }
}

static void (*originalDirectInboxCollectionLayout)(UICollectionView *, SEL);

static void LayoutFullscreenDirectRows(UICollectionView *list) {
    CGFloat width = CGRectGetWidth(list.bounds);
    if (width < 600.0) return;
    Class borderClass = objc_getClass("IGBorderView");
    Class threadClass = objc_getClass("IGDirectInboxThreadCell");
    Class searchClass = objc_getClass("IGSearchBarCell");
    for (UIView *view in list.subviews) {
        if ([view isKindOfClass:borderClass]) {
            view.hidden = YES;
            continue;
        }
        BOOL isThread = [view isKindOfClass:threadClass];
        if (!isThread && ![view isKindOfClass:searchClass]) continue;
        CGRect frame = view.frame;
        if (CGRectGetWidth(frame) < width - 56.0 || !CGAffineTransformIsIdentity(view.transform)) continue;
        frame.origin.x = 0.0;
        frame.size.width = width;
        if (!CGRectEqualToRect(frame, view.frame)) view.frame = frame;
        if (!isThread) continue;

        UIView *content = [(UICollectionViewCell *)view contentView];
        UIView *divider = objc_getAssociatedObject(view, &directRowDividerKey);
        if (!divider) {
            divider = [[UIView alloc] init];
            divider.userInteractionEnabled = NO;
            divider.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.10];
            [content addSubview:divider];
            objc_setAssociatedObject(view, &directRowDividerKey, divider, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        CGFloat pixel = 1.0 / MAX(1.0, list.window.screen.scale);
        divider.frame = CGRectMake(16.0, CGRectGetHeight(content.bounds) - pixel,
                                   MAX(0.0, width - 32.0), pixel);
    }
}

static void FullscreenDirectCollectionLayout(UICollectionView *list, SEL cmd) {
    originalDirectInboxCollectionLayout(list, cmd);
    if (list == directInboxCollection) LayoutFullscreenDirectRows(list);
}

void OIFFullscreenLayoutDirectInbox(UIViewController *screen, UIScrollView *list) {
    if (!fullscreenEnabled || !screen.isViewLoaded) return;
    SizeCollectionHorizontally(list, screen.view, 0.0, CGFLOAT_MAX);
    screen.view.clipsToBounds = YES;
    if ([list isKindOfClass:[UICollectionView class]]) {
        directInboxCollection = (UICollectionView *)list;
        LayoutFullscreenDirectRows(directInboxCollection);
    }
}

static UIEdgeInsets DirectFullscreenInsets(UIViewController *screen, UIEdgeInsets insets) {
    if (fullscreenEnabled && screen.isViewLoaded && CGRectGetWidth(screen.view.bounds) >= 600.0) {
        insets.left = 0.0;
        insets.right = 0.0;
    }
    return insets;
}

static UIEdgeInsets FullscreenDirectInboxInsets(UIViewController *screen, SEL cmd) {
    return DirectFullscreenInsets(screen, originalDirectInboxInsets(screen, cmd));
}

static UIEdgeInsets FullscreenDirectThreadInsets(UIViewController *screen, SEL cmd) {
    return DirectFullscreenInsets(screen, originalDirectThreadInsets(screen, cmd));
}

static void (*originalDirectThreadFrame)(UIViewController *, SEL, CGFloat, CGFloat);

static void FullscreenDirectThreadFrame(UIViewController *screen, SEL cmd, CGFloat width, CGFloat leftInset) {
    if (fullscreenEnabled && screen.isViewLoaded && CGRectGetWidth(screen.view.bounds) >= 600.0) {
        width = CGRectGetWidth(screen.view.bounds);
        leftInset = 0.0;
    }
    originalDirectThreadFrame(screen, cmd, width, leftInset);
}


static void FullscreenLikedPostsSelection(UIViewController *page, SEL cmd) {
    UINavigationController *navigation = page.navigationController;
    if (fullscreenEnabled && objc_getAssociatedObject(page, &settingsBackKey) &&
        navigation.topViewController == page) {
        Class likes = objc_getClass("IGLikesListKitViewController");
        id session = ObjectProperty(page, "userSession");
        SEL init = sel_registerName("initWithUserSession:");
        if (session && [likes instancesRespondToSelector:init]) {
            UIViewController *list = [(UIViewController *)[likes alloc] initWithUserSession:session];
            if (list) {
                [navigation pushViewController:list animated:YES];
                return;
            }
        }
    }
    originalLikedPostsSelection(page, cmd);
}

static void FullscreenSideTraySelection(id section, SEL cmd, NSInteger index) {
    id item = fullscreenEnabled ? ObjectIvar(section, "_item") : nil;
    if (index != 0 || ![ObjectProperty(item, "accessibilityIdentifier") isEqual:@"account-settings"]) {
        originalSideTraySelection(section, cmd, index);
        return;
    }

    UIViewController *tray = ObjectProperty(section, "viewController");
    UIViewController *container = tray.parentViewController;
    id tabs = ObjectIvar(container, "_tabBarController");
    UINavigationController *nav = ObjectProperty(tabs, "selectedViewController");
    if (![nav isKindOfClass:[UINavigationController class]] ||
        ![nav.topViewController isKindOfClass:objc_getClass("IGProfileViewController")]) {
        nav = ObjectProperty(container, "navigationControllerForSideTray");
    }
    UIViewController *profile = [nav isKindOfClass:[UINavigationController class]] ? nav.topViewController : nil;
    id session = ObjectProperty(ObjectIvar(profile, "_configuration"), "userSession") ?:
        ObjectIvar(section, "_userSession") ?: ObjectIvar(tray, "_userSession");
    if (![tray isKindOfClass:objc_getClass("IGSideTrayViewController")] ||
        ![container isKindOfClass:objc_getClass("IGMainAppScrollingContainerViewController")] ||
        ![profile isKindOfClass:objc_getClass("IGProfileViewController")] || !session) {
        originalSideTraySelection(section, cmd, index);
        return;
    }

    originalSideTraySelection(section, cmd, index);
    NSObject *request = [NSObject new];
    objc_setAssociatedObject(profile, &settingsRequestKey, request, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak UIViewController *weakProfile = profile;
    __weak UINavigationController *weakNav = nav;
    __weak UIViewController *weakContainer = container;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIViewController *current = weakProfile;
        UINavigationController *navigation = weakNav;
        UIViewController *host = weakContainer;
        if (!current || !navigation || !host ||
            objc_getAssociatedObject(current, &settingsRequestKey) != request) return;
        objc_setAssociatedObject(current, &settingsRequestKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (navigation.topViewController != current || navigation.presentedViewController ||
            current.presentedViewController || host.presentedViewController) return;

        Class settings = objc_getClass("IGAccountSettingsViewController");
        if (![settings instancesRespondToSelector:@selector(initWithUserSession:overflowRows:)]) return;
        OIFAccountSettingsOverflowRows rows = { NO };
        UIViewController *page = [(UIViewController *)[settings alloc] initWithUserSession:session overflowRows:rows];
        if (!page) return;

        SEL focus = sel_registerName("focusTabBarControllerAnimated:");
        if ([host respondsToSelector:focus]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(host, focus, NO);
        }
        [navigation pushViewController:page animated:YES];

        UIBarButtonItem *back = page.navigationItem.leftBarButtonItem;
        if (back) {
            OIFFullscreenSettingsBack *target = [OIFFullscreenSettingsBack new];
            target.page = page;
            objc_setAssociatedObject(page, &settingsBackKey, target, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            back.target = target;
            back.action = @selector(goBack:);
        }
    });
}

static void SetStoryBackground(id view) {
    if (![view isKindOfClass:[UIView class]]) return;
    UIColor *black = [UIColor blackColor];
    UIView *background = view;
    if (![background.backgroundColor isEqual:black]) background.backgroundColor = black;
}

static void FullscreenStoryViewerLayout(UIViewController *screen, SEL cmd) {
    originalStoryViewerLayout(screen, cmd);
    if (!fullscreenEnabled) return;
    SetStoryBackground(screen.view);
    id list = ObjectIvar(screen, "_collectionView");
    SetStoryBackground(list);
    if ([list isKindOfClass:[UICollectionView class]]) SetStoryBackground([(UICollectionView *)list backgroundView]);
    SetStoryBackground(ObjectProperty(screen, "backgroundViewForAnimation"));
}

static void FullscreenStoryCellLayout(UICollectionViewCell *cell, SEL cmd) {
    originalStoryCellLayout(cell, cmd);
    if (!fullscreenEnabled || CGRectGetWidth(cell.contentView.bounds) < 300.0) return;
    SetStoryBackground(cell);
    SetStoryBackground(cell.contentView);
    Class containerClass = objc_getClass("IGStoryViewerContainerView");
    for (UIView *subview in cell.contentView.subviews) {
        if (![subview isKindOfClass:containerClass]) continue;
        CGRect target = cell.contentView.bounds;
        if (!CGRectEqualToRect(subview.frame, target)) {
            subview.frame = target;
            [subview setNeedsLayout];
        }
        break;
    }
}

static void FullscreenStoryContainerLayout(UIView *container, SEL cmd) {
    originalStoryContainerLayout(container, cmd);
    if (!fullscreenEnabled) return;
    SetStoryBackground(container);
    UIView *backdrop = ObjectIvar(container, "_backdropView");
    if ([backdrop isKindOfClass:[UIVisualEffectView class]]) {
        ((UIVisualEffectView *)backdrop).effect = nil;
    }
    SetStoryBackground(backdrop);
    SetStoryBackground(ObjectProperty(container, "mediaView"));
}

static CGRect FullscreenStoryOverlayFrame(UIView *container, SEL cmd) {
    CGRect frame = originalStoryOverlayFrame(container, cmd);
    if (fullscreenEnabled && CGRectGetWidth(container.bounds) >= 300.0) {
        frame.origin.x = CGRectGetMinX(container.bounds);
        frame.size.width = CGRectGetWidth(container.bounds);
    }
    return frame;
}

static void FullscreenStoryOverlayLayout(UIView *overlay, SEL cmd) {
    originalStoryOverlayLayout(overlay, cmd);
    if (!fullscreenEnabled) return;
    UIView *container = overlay.superview;
    if (![container isKindOfClass:objc_getClass("IGStoryViewerContainerView")]) return;
    CGRect visible = CGRectIntersection(overlay.bounds, [container convertRect:container.bounds toView:overlay]);
    if (CGRectGetWidth(visible) < 300.0) return;
    for (UIView *child in overlay.subviews) {
        NSString *name = NSStringFromClass([child class]);
        if (child.hidden || CGRectGetWidth(child.frame) < 280.0 ||
            (![name isEqualToString:@"IGStoryFullscreenHeaderView"] &&
             !([name hasPrefix:@"IGStoryFullscreen"] && [name hasSuffix:@"FooterView"]))) continue;
        CGRect frame = child.frame;
        frame.origin.x = CGRectGetMinX(visible);
        frame.size.width = CGRectGetWidth(visible);
        if (!CGRectEqualToRect(frame, child.frame)) {
            child.frame = frame;
            [child setNeedsLayout];
        }
    }
}

static const CGFloat storyTrayExtraHeight = 26.0;

static CGSize FullscreenStoryTrayItemSize(id section, SEL cmd, NSInteger index) {
    CGSize size = originalStoryTrayItemSize(section, cmd, index);
    if (fullscreenEnabled && size.width >= 600.0 && size.height >= 75.0 && size.height <= 125.0) {
        size.height += storyTrayExtraHeight;
    }
    return size;
}

static CGSize FullscreenStoryItemSize(id section, SEL cmd, NSInteger index) {
    CGSize size = originalStoryItemSize(section, cmd, index);
    id context = ObjectProperty(section, "collectionContext");
    UICollectionView *list = ObjectProperty(context, "collectionView");
    if (fullscreenEnabled && [list isKindOfClass:[UICollectionView class]] &&
        CGRectGetWidth(list.bounds) >= 600.0 &&
        size.width >= 70.0 && size.width <= 100.0 && size.height >= 75.0 && size.height <= 105.0) {
        size.width += 24.0;
        size.height += storyTrayExtraHeight;
    }
    return size;
}

static CGSize FullscreenStoryTrayHeaderSize(id header, SEL cmd, CGSize available, BOOL expanded) {
    CGSize size = originalStoryTrayHeaderSize(header, cmd, available, expanded);
    if (fullscreenEnabled && available.width >= 600.0 && size.height >= 60.0 && size.height <= 170.0) {
        size.height += storyTrayExtraHeight;
    }
    return size;
}

static void AlignStoryLabel(UILabel *label);
static void LayoutTrayLabelFont(UILabel *label);

static void LayoutStoryAvatar(UICollectionViewCell *cell, SEL cmd, void (*layout)(UIView *, SEL)) {
    UIView *avatar = ObjectProperty(cell, "avatarView");
    NSValue *originalCenter = avatar ? objc_getAssociatedObject(avatar, &avatarScaledKey) : nil;
    if (originalCenter) {
        avatar.transform = CGAffineTransformIdentity;
        avatar.center = originalCenter.CGPointValue;
        objc_setAssociatedObject(avatar, &avatarScaledKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    layout(cell, cmd);
    avatar = ObjectProperty(cell, "avatarView");
    if (!fullscreenEnabled || ![avatar isKindOfClass:[UIView class]] ||
        ![cell isKindOfClass:[UICollectionViewCell class]] ||
        (avatar.superview != cell.contentView && avatar.superview != cell)) return;
    CGRect available = avatar.superview.bounds;
    CGRect frame = avatar.frame;
    UILabel *title = ObjectProperty(cell, "titleLabel");
    if ([title isKindOfClass:[UILabel class]] && title.superview == avatar.superview &&
        !CGRectIsEmpty(title.frame) && CGRectGetMinY(title.frame) > CGRectGetMidY(frame)) {
        CGRect label = title.frame;
        title.transform = CGAffineTransformIdentity;
        LayoutTrayLabelFont(title);
        label.size.height = MAX(20.0, ceil(title.font.lineHeight));
        CGFloat titleY = MAX(CGRectGetMinY(label), CGRectGetMinY(frame) + CGRectGetHeight(frame) * 1.28 + 2.0);
        label.origin.y = MIN(CGRectGetMaxY(available) - label.size.height - 1.0, titleY);
        label.origin.x = CGRectGetMinX(available) + 3.0;
        label.size.width = CGRectGetWidth(available) - 6.0;
        label = CGRectIntegral(label);
        if (!CGRectEqualToRect(label, title.frame)) title.frame = label;
        AlignStoryLabel(title);
        available.size.height = CGRectGetMinY(label) - CGRectGetMinY(available) - 2.0;
    }
    CGFloat width = CGRectGetWidth(frame), height = CGRectGetHeight(frame);
    if (width < 24.0 || height < 24.0) return;
    CGFloat cx = CGRectGetMidX(available), cy = CGRectGetMidY(frame);
    CGFloat xRoom = 2 * MIN(cx - CGRectGetMinX(available), CGRectGetMaxX(available) - cx);
    CGFloat bottomRoom = CGRectGetMaxY(available) - CGRectGetMaxY(frame);
    CGFloat topRoom = CGRectGetMinY(frame) - CGRectGetMinY(available);
    CGFloat scale = MIN(1.30, MIN(xRoom / width, 1.0 + (topRoom + bottomRoom) / height));
    if (scale <= 1.015) return;

    originalCenter = [NSValue valueWithCGPoint:avatar.center];
    avatar.center = CGPointMake(cx, MAX(CGRectGetMinY(available) + height * scale * 0.5,
                                        MIN(cy, CGRectGetMaxY(available) - height * scale * 0.5)));
    avatar.transform = CGAffineTransformMakeScale(scale, scale);
    [avatar setNeedsLayout];
    objc_setAssociatedObject(avatar, &avatarScaledKey, originalCenter, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void FullscreenStoryTrayAvatarLayout(UIView *avatar, SEL cmd) {
    UIView *picture = ObjectProperty(avatar, "ownerImageView");
    NSValue *nativeFrame = objc_getAssociatedObject(picture, &storyPictureFrameKey);
    if (nativeFrame) {
        picture.transform = CGAffineTransformIdentity;
        picture.frame = nativeFrame.CGRectValue;
    }
    originalStoryTrayAvatarLayout(avatar, cmd);
    if (!fullscreenEnabled || !objc_getAssociatedObject(avatar, &avatarScaledKey)) return;
    picture = ObjectProperty(avatar, "ownerImageView");
    if (![picture isKindOfClass:objc_getClass("IGProfilePictureImageView")] || picture.superview != avatar) return;

    CGRect frame = picture.frame;
    CGFloat side = CGRectGetWidth(frame);
    CGFloat factor = avatar.transform.a;
    if (side < 20.0 || fabs(side - CGRectGetHeight(frame)) > 1.0 || factor <= 1.0) return;
    CGFloat screenScale = MAX(1.0, avatar.window.screen.scale);
    CGFloat renderSide = ceil(side * factor * screenScale) / screenScale;
    CGRect bounds = picture.bounds;
    bounds.size = CGSizeMake(renderSide, renderSide);
    objc_setAssociatedObject(picture, &storyPictureFrameKey, [NSValue valueWithCGRect:frame], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    picture.bounds = bounds;
    picture.center = CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame));
    picture.transform = CGAffineTransformMakeScale(side / renderSide, CGRectGetHeight(frame) / renderSide);

    UIView *badge = ObjectIvar(avatar, "_storyBadgeView");
    UIView *nativeRing = ObjectIvar(avatar, "_gradientRingView");
    BOOL showOutline = badge.superview == avatar && !badge.hidden && badge.alpha > 0.01 &&
                       CGRectGetWidth(badge.frame) > 0.0 &&
                       (!nativeRing || nativeRing.hidden || nativeRing.alpha <= 0.01);
    UIView *outline = objc_getAssociatedObject(avatar, &ownStoryRingKey);
    if (showOutline && !outline) {
        outline = [UIView new];
        outline.userInteractionEnabled = NO;
        outline.layer.borderColor = [UIColor colorWithWhite:0.72 alpha:0.85].CGColor;
        outline.layer.borderWidth = 1.0;
        [avatar insertSubview:outline belowSubview:badge];
        objc_setAssociatedObject(avatar, &ownStoryRingKey, outline, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    outline.hidden = !showOutline;
    if (showOutline) {
        CGRect ringFrame = CGRectInset(frame, -4.0, -4.0);
        outline.frame = ringFrame;
        outline.layer.cornerRadius = CGRectGetWidth(ringFrame) * 0.5;
    }
}

static void LayoutTrayLabelFont(UILabel *label) {
    UIFont *font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium];
    NSAttributedString *text = label.attributedText;
    if (text.length) {
        UIFont *current = [text attribute:NSFontAttributeName atIndex:0 effectiveRange:NULL];
        if (![current isEqual:font]) {
            NSMutableAttributedString *copy = [text mutableCopy];
            [copy addAttribute:NSFontAttributeName value:font range:NSMakeRange(0, copy.length)];
            label.attributedText = copy;
        }
    }
    if (![label.font isEqual:font]) label.font = font;
    label.shadowColor = nil;
    label.layer.shadowOpacity = 0.0;
}

static void AlignStoryLabel(UILabel *label) {
    if (![label isKindOfClass:[UILabel class]]) return;
    label.layer.shouldRasterize = NO;
    CGFloat scale = MAX(1.0, label.window.screen.scale);
    if (label.contentScaleFactor != scale) {
        label.contentScaleFactor = scale;
        [label setNeedsDisplay];
    }
}

static void ImproveRenderedText(UIView *view) {
    CGFloat scale = MAX(2.0, view.window.screen.scale);
    if (view.contentScaleFactor == scale) return;
    view.contentScaleFactor = scale;
    [view setNeedsDisplay];
}

static void SetMinimumLabelFont(UILabel *label, CGFloat size) {
    if (![label isKindOfClass:[UILabel class]] || !label.font || label.font.pointSize >= size) return;
    label.font = [label.font fontWithSize:size];
}

static void FullscreenStoryHeaderAvatarLayout(UIView *header, SEL cmd) {
    originalStoryHeaderAvatarLayout(header, cmd);
    if (!fullscreenEnabled) return;
    UIView *picture = ObjectProperty(header, "ownerImageView");
    if (![picture isKindOfClass:objc_getClass("IGProfilePictureImageView")] ||
        picture.superview != header || picture.hidden) return;
    CGRect frame = picture.frame;
    CGFloat side = CGRectGetWidth(frame);
    if (side < 20.0 || side > 45.0 || fabs(side - CGRectGetHeight(frame)) > 1.0) return;

    CGFloat gap = MIN(12.0, floor(side * 0.34));
    CGRect larger = CGRectMake(CGRectGetMinX(frame), MAX(0.0, CGRectGetMinY(frame) - floor(gap * 0.5)),
                               side + gap, side + gap);
    picture.frame = larger;
    UILabel *time = ObjectIvar(header, "_timeLabel");
    SetMinimumLabelFont(time, 13.0);
    AlignStoryLabel(time);
    UIButton *name = ObjectIvar(header, "_topLineButton");
    if ([name isKindOfClass:[UIButton class]]) {
        SetMinimumLabelFont(name.titleLabel, 15.0);
        AlignStoryLabel(name.titleLabel);
    }
    ImproveRenderedText(ObjectIvar(header, "_linkableContentTextView"));
    for (UIView *view in header.subviews) {
        CGRect textFrame = view.frame;
        if (view == picture || view.hidden || CGRectIsEmpty(textFrame) ||
            CGRectGetMinX(textFrame) < CGRectGetMaxX(frame) - 1.0 ||
            CGRectGetMinX(textFrame) >= CGRectGetMaxX(larger) + 5.0) continue;
        CGFloat x = CGRectGetMinX(textFrame) + gap;
        CGFloat width = MIN(CGRectGetWidth(textFrame), CGRectGetMaxX(header.bounds) - x);
        if (width > 0.0) {
            textFrame.origin.x = x;
            textFrame.size.width = width;
            view.frame = CGRectIntegral(textFrame);
        }
    }
}

static CGFloat FullscreenStoryTitleHeight(id cls, SEL cmd, id config, CGFloat width) {
    CGFloat height = originalStoryTitleHeight(cls, cmd, config, width);
    return fullscreenEnabled && height > 0.0 ? height + 7.0 : height;
}

static void FullscreenStoryTitleLayout(UICollectionViewCell *cell, SEL cmd) {
    originalStoryTitleLayout(cell, cmd);
    if (!fullscreenEnabled) return;
    UILabel *title = ObjectProperty(cell, "titleLabel");
    if (![title isKindOfClass:[UILabel class]] || CGRectIsEmpty(title.frame)) return;
    if (title.font.pointSize != 18.0) title.font = [UIFont systemFontOfSize:18.0 weight:UIFontWeightSemibold];
    AlignStoryLabel(title);
    CGRect frame = CGRectIntegral(title.frame);
    frame.size.height = MAX(frame.size.height, ceil(title.font.lineHeight));
    if (!CGRectEqualToRect(frame, title.frame)) title.frame = frame;
}

static BOOL FullscreenSkipStoryTitleTransform(UICollectionViewCell *cell, SEL cmd) {
    if (fullscreenEnabled && CGRectGetWidth(cell.bounds) >= 100.0) return YES;
    return originalSkipStoryTitleTransform(cell, cmd);
}

static void FullscreenStoryLayout(UICollectionViewCell *cell, SEL cmd) {
    LayoutStoryAvatar(cell, cmd, originalStoryLayout);
}

static void FullscreenStoryPreviewLayout(UICollectionViewCell *cell, SEL cmd) {
    LayoutStoryAvatar(cell, cmd, originalStoryPreviewLayout);
}

static CGSize FullscreenFeedItemHeaderSize(id controller, SEL cmd, CGFloat width) {
    CGSize size = originalFeedItemHeaderSize(controller, cmd, width);
    if (fullscreenEnabled && width >= 600.0 && size.height >= 40.0) size.height += 8.0;
    return size;
}

static void FullscreenFeedItemHeaderLayout(UIView *header, SEL cmd) {
    originalFeedItemHeaderLayout(header, cmd);
    if (!fullscreenEnabled || CGRectGetWidth(header.bounds) < 600.0) return;
    UIView *avatar = ObjectProperty(header, "avatar");
    if (![avatar isKindOfClass:[UIView class]] || avatar.superview != header || avatar.hidden) return;
    CGRect frame = avatar.frame;
    CGFloat side = CGRectGetWidth(frame);
    if (side < 24.0 || side > 42.0 || fabs(side - CGRectGetHeight(frame)) > 1.0) return;
    CGFloat extra = 8.0;
    avatar.frame = CGRectMake(CGRectGetMinX(frame), MAX(0.0, floor(CGRectGetMidY(frame) - (side + extra) * 0.5)),
                              side + extra, side + extra);
    [avatar setNeedsLayout];

    for (UIView *view in header.subviews) {
        CGRect box = view.frame;
        CGFloat x = CGRectGetMinX(box);
        if (view.hidden || CGRectIsEmpty(box) || x < CGRectGetMaxX(frame) ||
            x > CGRectGetWidth(header.bounds) - 70.0) continue;
        box.origin.x += extra;
        if (x < CGRectGetMaxX(frame) + 28.0) box.size.width = MAX(1.0, box.size.width - extra);
        if ([view isKindOfClass:[UIButton class]] && x < CGRectGetMaxX(frame) + 28.0) {
            UILabel *label = [(UIButton *)view titleLabel];
            SetMinimumLabelFont(label, box.size.height <= 22.0 ? 16.0 : 14.0);
        }
        view.frame = box;
    }
    UIView *headerText = ObjectIvar(header, "_headerCoreTextView");
    ImproveRenderedText(ObjectIvar(headerText, "_coreTextView"));
}

static void FullscreenFeedAvatarLayout(UIView *avatar, SEL cmd) {
    originalFeedAvatarLayout(avatar, cmd);
    if (!fullscreenEnabled || CGRectGetWidth(avatar.superview.bounds) < 600.0 ||
        CGRectGetWidth(avatar.bounds) < 44.0) return;
    UIView *photo = ObjectProperty(avatar, "profilePic");
    if (![photo isKindOfClass:objc_getClass("IGProfilePictureImageView")] || photo.superview != avatar) return;
    CGRect bounds = avatar.bounds;
    CGFloat side = MIN(CGRectGetWidth(bounds), CGRectGetHeight(bounds)) - 6.0;
    CGRect frame = CGRectMake(floor(CGRectGetMidX(bounds) - side * 0.5),
                              floor(CGRectGetMidY(bounds) - side * 0.5), side, side);
    if (!CGRectEqualToRect(photo.frame, frame)) photo.frame = frame;
}

static void FullscreenFeedReactionButtonLayout(UIButton *button, SEL cmd) {
    originalFeedReactionButtonLayout(button, cmd);
    UIView *bar = button.superview;
    if (!fullscreenEnabled || ![bar isKindOfClass:objc_getClass("IGUFIButtonBarView")] ||
        CGRectGetWidth(bar.bounds) < 600.0 || button.hidden) return;

    BOOL save = button == ObjectProperty(bar, "saveButton");
    if (!save && button != ObjectProperty(bar, "likeButton") &&
        button != ObjectProperty(bar, "commentButton") && button != ObjectProperty(bar, "sendButton")) return;
    UIImageView *icon = button.imageView;
    UIImage *image = button.currentImage;
    if (!icon || image.size.width <= 0.0 || image.size.height <= 0.0) return;
    CGFloat scale = MIN(save ? 1.16 : 1.24, MIN(CGRectGetWidth(button.bounds) / image.size.width,
                                               CGRectGetHeight(button.bounds) / image.size.height));
    if (scale <= 1.0) return;
    CGFloat width = round(image.size.width * scale);
    CGFloat height = round(image.size.height * scale);
    CGRect frame = CGRectMake(floor(icon.center.x - width * 0.5), floor(icon.center.y - height * 0.5),
                              width, height);
    icon.contentMode = UIViewContentModeScaleAspectFit;
    icon.layer.magnificationFilter = kCAFilterLinear;
    icon.layer.minificationFilter = kCAFilterTrilinear;
    if (!CGRectEqualToRect(icon.frame, frame)) icon.frame = frame;
}

static CGSize FullscreenFeedCaptionSize(id cls, SEL cmd, id string, id config, CGFloat containerWidth,
                                        CGFloat contentWidth, CGFloat textWidth, CGFloat top, CGFloat bottom, BOOL last) {
    CGSize size = originalFeedCaptionSize(cls, cmd, string, config, containerWidth,
                                         contentWidth, textWidth, top, bottom, last);
    if (fullscreenEnabled && containerWidth >= 600.0 && size.height > 0.0) {
        size.height += ceil(size.height * 0.16);
    }
    return size;
}

static void RestoreCaptionGeometry(UIView *text) {
    NSArray<NSValue *> *state = objc_getAssociatedObject(text, &crispTextGeometryKey);
    if (!state) return;
    text.transform = CGAffineTransformIdentity;
    text.bounds = state[0].CGRectValue;
    text.center = state[1].CGPointValue;
    objc_setAssociatedObject(text, &crispTextGeometryKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void LayoutFullscreenFeedText(UICollectionViewCell *cell, SEL cmd,
                                     void (*layout)(UICollectionViewCell *, SEL)) {
    UIView *text = ObjectProperty(cell, "coreTextView");
    RestoreCaptionGeometry(text);
    layout(cell, cmd);
    if (!fullscreenEnabled || CGRectGetWidth(cell.bounds) < 600.0 || !text.superview ||
        CGRectGetHeight(text.frame) < 8.0 || !CGAffineTransformIsIdentity(text.transform)) return;
    CGRect frame = text.frame;
    CGRect bounds = text.bounds;
    CGFloat scale = MIN(1.16, (CGRectGetHeight(text.superview.bounds) - CGRectGetMinY(frame)) / CGRectGetHeight(frame));
    if (scale <= 1.02) return;
    ImproveRenderedText(text);
    CGSize fitting = [text sizeThatFits:CGSizeMake(bounds.size.width / scale, CGFLOAT_MAX)];
    if (fitting.height > bounds.size.height + 1.0) return;
    objc_setAssociatedObject(text, &crispTextGeometryKey,
                             @[[NSValue valueWithCGRect:bounds], [NSValue valueWithCGPoint:text.center]],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    bounds.size.width /= scale;
    text.bounds = bounds;
    text.center = CGPointMake(CGRectGetMidX(frame), CGRectGetMinY(frame) + CGRectGetHeight(frame) * scale * 0.5);
    text.transform = CGAffineTransformMakeScale(scale, scale);
}

static void FullscreenFeedCaptionLayout(UICollectionViewCell *cell, SEL cmd) {
    if ([cell isKindOfClass:objc_getClass("IGFeedItemLikeCountCell")]) {
        originalFeedCaptionLayout(cell, cmd);
        return;
    }
    LayoutFullscreenFeedText(cell, cmd, originalFeedCaptionLayout);
}

static void FullscreenFeedLikesLayout(UICollectionViewCell *cell, SEL cmd) {
    LayoutFullscreenFeedText(cell, cmd, originalFeedLikesLayout);
}

static CGSize FullscreenFeedLikesSize(id cls, SEL cmd, id text, id item, id config, CGFloat containerWidth,
                                      CGFloat contentWidth, CGFloat textWidth, CGFloat top, CGFloat bottom, BOOL last) {
    CGSize size = originalFeedLikesSize(cls, cmd, text, item, config, containerWidth,
                                        contentWidth, textWidth, top, bottom, last);
    if (fullscreenEnabled && containerWidth >= 600.0 && size.height > 0.0) {
        size.height += ceil(size.height * 0.16);
    }
    return size;
}

static CGRect FullscreenComposerFrame(UIView *parent, CGRect frame) {
    if (fullscreenEnabled && CGRectGetWidth(parent.bounds) >= 600.0 && CGRectGetWidth(frame) > 0.0) {
        frame.origin.x = CGRectGetMinX(parent.bounds) + 8.0;
        frame.size.width = CGRectGetWidth(parent.bounds) - 16.0;
    }
    return frame;
}

static void SetFullscreenCommentComposerFrame(UIView *composer, SEL cmd, CGRect frame) {
    UIView *parent = composer.superview;
    UIResponder *owner = parent.nextResponder;
    if ([owner isKindOfClass:objc_getClass("IGCommentThreadViewController")] ||
        [owner isKindOfClass:objc_getClass("IGCommentThreadV2ViewController")]) {
        frame = FullscreenComposerFrame(parent, frame);
    }
    originalCommentComposerFrame(composer, cmd, frame);
}

static void LayoutFullscreenCommentThread(UIViewController *screen) {
    if (!fullscreenEnabled) return;
    UINavigationController *navigation = screen.navigationController;
    if (navigation.topViewController == screen) {
        [navigation.navigationBar viewWithTag:99191].hidden = YES;
        [navigation.navigationBar viewWithTag:99192].hidden = YES;
    }
    UIView *composer = ObjectIvar(screen, "_commentTextView");
    if (![composer isKindOfClass:objc_getClass("IGCommentTextRedesignView")]) return;
    if (composer.superview != screen.view) return;
    CGRect frame = FullscreenComposerFrame(screen.view, composer.frame);
    if (!CGRectEqualToRect(frame, composer.frame)) composer.frame = frame;
}

static void FullscreenLegacyCommentThreadLayout(UIViewController *screen, SEL cmd) {
    originalLegacyCommentThreadLayout(screen, cmd);
    LayoutFullscreenCommentThread(screen);
}

static void FullscreenCommentThreadV2Layout(UIViewController *screen, SEL cmd) {
    originalCommentThreadV2Layout(screen, cmd);
    LayoutFullscreenCommentThread(screen);
}

static UIEdgeInsets FullscreenCommentInsets(id section, UIEdgeInsets inset) {
    id context = ObjectProperty(section, "collectionContext");
    UICollectionView *list = ObjectProperty(context, "collectionView");
    if (fullscreenEnabled && [list isKindOfClass:[UICollectionView class]] &&
        CGRectGetWidth(list.bounds) >= 600.0) {
        inset.left = MIN(inset.left, 8.0);
        inset.right = MIN(inset.right, 8.0);
    }
    return inset;
}

static UIEdgeInsets FullscreenLegacyCommentInsets(id section, SEL cmd) {
    return FullscreenCommentInsets(section, originalCommentInset(section, cmd));
}

static UIEdgeInsets FullscreenGroupedCommentInsets(id section, SEL cmd) {
    return FullscreenCommentInsets(section, originalCommentGroupInset(section, cmd));
}

static CGSize FullscreenLegacyCommentSize(id section, SEL cmd, NSInteger index) {
    CGSize size = originalCommentSize(section, cmd, index);
    if (fullscreenEnabled && size.width >= 600.0) {
        id context = ObjectProperty(section, "collectionContext");
        UICollectionView *list = ObjectProperty(context, "collectionView");
        if ([list isKindOfClass:[UICollectionView class]]) {
            UIEdgeInsets inset = FullscreenCommentInsets(section, originalCommentInset(section, sel_registerName("inset")));
            size.width = CGRectGetWidth(list.bounds) - inset.left - inset.right;
        }
        size = OIFFullscreenCommentRowSize(size);
    }
    return size;
}

CGSize OIFFullscreenCommentRowSize(CGSize size) {
    if (fullscreenEnabled && size.height >= 32.0) size.height += MIN(24.0, ceil(size.height * 0.15));
    return size;
}

void OIFFullscreenRestoreCommentText(UIView *body) {
    if (!fullscreenEnabled) return;
    UIView *text = ObjectProperty(body, "commentCoreTextView");
    NSArray *state = objc_getAssociatedObject(text, &commentTextStateKey);
    if (!state) return;
    text.transform = CGAffineTransformIdentity;
    text.center = [state[0] CGPointValue];
    text.bounds = [state[1] CGRectValue];
    objc_setAssociatedObject(text, &commentTextStateKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void OIFFullscreenLayoutCommentText(UIView *body) {
    if (!fullscreenEnabled) return;
    UIView *text = ObjectProperty(body, "commentCoreTextView");
    if (![text isKindOfClass:[UIView class]] || text.superview != body ||
        !CGAffineTransformIsIdentity(text.transform)) return;
    CGRect frame = text.frame;
    if (frame.size.width < 80.0 || frame.size.height < 12.0) return;
    UIView *picture = ObjectIvar(body, "_profilePic");
    if ([picture isKindOfClass:[UIView class]] && picture.superview == body) {
        CGRect avatar = picture.frame;
        CGFloat side = CGRectGetWidth(avatar);
        if (side >= 24.0 && side <= 34.0) {
            CGFloat extra = MIN(6.0, CGRectGetMinX(frame) - CGRectGetMaxX(avatar) - 5.0);
            if (extra > 0.0) {
                avatar.size = CGSizeMake(side + extra, side + extra);
                picture.frame = avatar;
            }
        }
    }

    UILabel *time = ObjectIvar(body, "_timestampTextView");
    SetMinimumLabelFont(time, 13.0);
    UIView *timestamp = ObjectProperty(body, "timestampTextView") ?: time;
    CGFloat bottom = CGRectGetMaxY(body.bounds);
    CGFloat footerShift = 0.0;
    NSMutableArray<UIView *> *footer = nil;
    if (timestamp.superview == body && !timestamp.hidden && CGRectGetMinY(timestamp.frame) >= CGRectGetMaxY(frame)) {
        footer = [NSMutableArray array];
        CGFloat footerBottom = CGRectGetMaxY(timestamp.frame);
        const char * const fields[] = {"_timestampTextView", "_likeCountButton", "_replyButton", "_translateButton"};
        for (NSUInteger i = 0; i < sizeof(fields) / sizeof(fields[0]); i++) {
            UIView *item = ObjectIvar(body, fields[i]);
            if (![item isKindOfClass:[UIView class]] || item.hidden || CGRectIsEmpty(item.frame) ||
                item.superview != body || CGRectGetMinY(item.frame) < CGRectGetMaxY(frame) - 2.0) continue;
            [footer addObject:item];
            footerBottom = MAX(footerBottom, CGRectGetMaxY(item.frame));
        }
        footerShift = footer.count ? MIN(ceil(frame.size.height * 0.14) + 1.0,
                                        MAX(0.0, bottom - footerBottom - 1.0)) : 0.0;
        bottom = CGRectGetMinY(timestamp.frame) + footerShift - 1.0;
    }
    CGFloat scale = MIN(1.14, (bottom - CGRectGetMinY(frame)) / frame.size.height);
    ImproveRenderedText(text);
    if (scale <= 1.02) return;

    CGPoint center = text.center;
    CGRect bounds = text.bounds;
    CGSize fitting = [text sizeThatFits:CGSizeMake(bounds.size.width / scale, CGFLOAT_MAX)];
    if (fitting.height > bounds.size.height + 1.0) return;
    for (UIView *item in footer) {
        CGFloat shift = MAX(0.0, CGRectGetMinY(frame) + frame.size.height * scale + 1.0 - CGRectGetMinY(item.frame));
        item.center = CGPointMake(item.center.x, item.center.y + MIN(footerShift, shift));
    }
    objc_setAssociatedObject(text, &commentTextStateKey,
                             @[[NSValue valueWithCGPoint:center], [NSValue valueWithCGRect:bounds]],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    bounds.size.width /= scale;
    text.bounds = bounds;
    text.center = CGPointMake(center.x, CGRectGetMinY(frame) + frame.size.height * scale * 0.5);
    text.transform = CGAffineTransformMakeScale(scale, scale);
}

static void FullscreenLegacyCommentLayout(UIView *body, SEL cmd) {
    OIFFullscreenRestoreCommentText(body);
    originalLegacyCommentLayout(body, cmd);
    OIFFullscreenLayoutCommentText(body);
}

void OIFInstallFullscreenLayout(BOOL enabled) {
    fullscreenEnabled = enabled;
    if (!enabled) return;
    originalLikedPostsSelection = (void (*)(UIViewController *, SEL))InstallMethod(
        "IGAccountSettingsViewController", sel_registerName("_tableViewDidSelectPostYouLike"), (IMP)FullscreenLikedPostsSelection);
    originalStoryTitleLayout = (void (*)(UICollectionViewCell *, SEL))InstallMethod(
        "IGStoryTraySectionHeaderCell", @selector(layoutSubviews), (IMP)FullscreenStoryTitleLayout);
    Class storyHeader = objc_getClass("IGStoryTraySectionHeaderCell");
    Method titleHeight = storyHeader ? class_getClassMethod(storyHeader, sel_registerName("cellHeightForHeaderConfiguration:viewWidth:")) : NULL;
    if (titleHeight) originalStoryTitleHeight = (CGFloat (*)(id, SEL, id, CGFloat))
        method_setImplementation(titleHeight, (IMP)FullscreenStoryTitleHeight);
    originalSideTraySelection = (void (*)(id, SEL, NSInteger))InstallMethod(
        "IGSideTrayRowItemSectionController", sel_registerName("didSelectItemAtIndex:"), (IMP)FullscreenSideTraySelection);
    originalStoryViewerLayout = (void (*)(UIViewController *, SEL))InstallMethod(
        "IGStoryViewerViewController", @selector(viewDidLayoutSubviews), (IMP)FullscreenStoryViewerLayout);
    originalStoryCellLayout = (void (*)(UICollectionViewCell *, SEL))InstallMethod(
        "IGStoryFullscreenCell", @selector(layoutSubviews), (IMP)FullscreenStoryCellLayout);
    originalStoryContainerLayout = (void (*)(UIView *, SEL))InstallMethod(
        "IGStoryViewerContainerView", @selector(layoutSubviews), (IMP)FullscreenStoryContainerLayout);
    originalStoryTrayAvatarLayout = (void (*)(UIView *, SEL))InstallMethod(
        "IGStoryTrayAvatarView", @selector(layoutSubviews), (IMP)FullscreenStoryTrayAvatarLayout);
    originalStoryHeaderAvatarLayout = (void (*)(UIView *, SEL))InstallMethod(
        "IGStoryFullscreenHeaderAvatarView", @selector(layoutSubviews), (IMP)FullscreenStoryHeaderAvatarLayout);
    originalStoryOverlayFrame = (CGRect (*)(UIView *, SEL))InstallMethod(
        "IGStoryViewerContainerView", sel_registerName("_overlayViewFrame"), (IMP)FullscreenStoryOverlayFrame);
    originalStoryOverlayLayout = (void (*)(UIView *, SEL))InstallMethod(
        "IGStoryFullscreenOverlayView", @selector(layoutSubviews), (IMP)FullscreenStoryOverlayLayout);
    originalStoryTrayItemSize = (CGSize (*)(id, SEL, NSInteger))InstallMethod(
        "IGStoryTraySectionController", sel_registerName("sizeForItemAtIndex:"), (IMP)FullscreenStoryTrayItemSize);
    originalStoryItemSize = (CGSize (*)(id, SEL, NSInteger))InstallMethod(
        "IGStorySectionController", sel_registerName("sizeForItemAtIndex:"), (IMP)FullscreenStoryItemSize);
    originalStoryTrayHeaderSize = (CGSize (*)(id, SEL, CGSize, BOOL))InstallMethod(
        "IGMainFeedStoriesTrayHeaderController", sel_registerName("sizeThatFits:expanded:"), (IMP)FullscreenStoryTrayHeaderSize);
    originalMainFeedInsets = (UIEdgeInsets (*)(UIViewController *, SEL))InstallMethod(
        "IGMainFeedViewController", sel_registerName("preferredContentInsets"), (IMP)FullscreenMainFeedInsets);
    originalSkipStoryTitleTransform = (BOOL (*)(UICollectionViewCell *, SEL))InstallMethod(
        "IGStoryTrayCell", sel_registerName("_shouldSkipTitleTransformation"), (IMP)FullscreenSkipStoryTitleTransform);
    originalStoryLayout = (void (*)(UIView *, SEL))InstallMethod(
        "IGStoryTrayCell", @selector(layoutSubviews), (IMP)FullscreenStoryLayout);
    originalStoryPreviewLayout = (void (*)(UIView *, SEL))InstallMethod(
        "IGStoryTrayAvatarWithPreviewCell", @selector(layoutSubviews), (IMP)FullscreenStoryPreviewLayout);
    originalLegacyCommentLayout = (void (*)(UIView *, SEL))InstallMethod(
        "IGCommentContentWithLikeView", @selector(layoutSubviews), (IMP)FullscreenLegacyCommentLayout);
    originalFeedItemHeaderLayout = (void (*)(UIView *, SEL))InstallMethod(
        "IGFeedItemHeader", sel_registerName("_layoutFeedItemHeader"), (IMP)FullscreenFeedItemHeaderLayout);
    originalFeedItemHeaderSize = (CGSize (*)(id, SEL, CGFloat))InstallMethod(
        "IGFeedItemHeaderCellController", sel_registerName("sizeForWidth:"), (IMP)FullscreenFeedItemHeaderSize);
    originalFeedAvatarLayout = (void (*)(UIView *, SEL))InstallMethod(
        "IGFeedItemHeaderAvatarView", @selector(layoutSubviews), (IMP)FullscreenFeedAvatarLayout);
    originalFeedReactionButtonLayout = (void (*)(UIButton *, SEL))InstallMethod(
        "IGUFIButton", @selector(layoutSubviews), (IMP)FullscreenFeedReactionButtonLayout);
    originalFeedCaptionLayout = (void (*)(UICollectionViewCell *, SEL))InstallMethod(
        "IGFeedItemTextCell", sel_registerName("layoutTextView"), (IMP)FullscreenFeedCaptionLayout);
    Class captionClass = objc_getClass("IGFeedItemTextCell");
    SEL captionSizer = sel_registerName("sizeWithStyledString:configuration:containerWidth:contentWidth:textWidth:topPadding:bottomPadding:isLastTextCell:");
    Method captionSize = captionClass ? class_getClassMethod(captionClass, captionSizer) : NULL;
    if (captionSize) {
        originalFeedCaptionSize = (CGSize (*)(id, SEL, id, id, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, BOOL))
            method_setImplementation(captionSize, (IMP)FullscreenFeedCaptionSize);
    }
    originalFeedLikesLayout = (void (*)(UICollectionViewCell *, SEL))InstallMethod(
        "IGFeedItemLikeCountCell", sel_registerName("layoutTextView"), (IMP)FullscreenFeedLikesLayout);
    Class likesClass = objc_getClass("IGFeedItemLikeCountCell");
    SEL likesSizer = sel_registerName("sizeWithStyledString:feedItem:configuration:containerWidth:contentWidth:textWidth:topPadding:bottomPadding:isLastTextCell:");
    Method likesSize = likesClass ? class_getClassMethod(likesClass, likesSizer) : NULL;
    if (likesSize) {
        originalFeedLikesSize = (CGSize (*)(id, SEL, id, id, id, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, BOOL))
            method_setImplementation(likesSize, (IMP)FullscreenFeedLikesSize);
    }
    originalCommentComposerFrame = (void (*)(UIView *, SEL, CGRect))InstallMethod(
        "IGCommentTextRedesignView", @selector(setFrame:), (IMP)SetFullscreenCommentComposerFrame);
    originalLegacyCommentThreadLayout = (void (*)(UIViewController *, SEL))InstallMethod(
        "IGCommentThreadViewController", @selector(viewDidLayoutSubviews), (IMP)FullscreenLegacyCommentThreadLayout);
    originalCommentThreadV2Layout = (void (*)(UIViewController *, SEL))InstallMethod(
        "IGCommentThreadV2ViewController", @selector(viewDidLayoutSubviews), (IMP)FullscreenCommentThreadV2Layout);
    originalCommentInset = (UIEdgeInsets (*)(id, SEL))InstallMethod(
        "IGCommentSectionController", sel_registerName("inset"), (IMP)FullscreenLegacyCommentInsets);
    originalCommentGroupInset = (UIEdgeInsets (*)(id, SEL))InstallMethod(
        "IGCommentGroupSectionController", sel_registerName("inset"), (IMP)FullscreenGroupedCommentInsets);
    if (originalCommentInset) {
        originalCommentSize = (CGSize (*)(id, SEL, NSInteger))InstallMethod(
            "IGCommentSectionController", sel_registerName("sizeForItemAtIndex:"), (IMP)FullscreenLegacyCommentSize);
    }
    originalFeedWidth = (CGFloat (*)(id, SEL))InstallMethod(
        "IGFeedSectionController", sel_registerName("containerWidth"), (IMP)FullscreenFeedWidth);
    originalDirectInboxCollectionLayout = (void (*)(UICollectionView *, SEL))InstallMethod(
        "UICollectionView", @selector(layoutSubviews), (IMP)FullscreenDirectCollectionLayout);
    originalDirectInboxInsets = (UIEdgeInsets (*)(UIViewController *, SEL))InstallMethod(
        "IGDirectInboxViewController", sel_registerName("preferredContentInsets"), (IMP)FullscreenDirectInboxInsets);
    originalDirectThreadInsets = (UIEdgeInsets (*)(UIViewController *, SEL))InstallMethod(
        "IGDirectThreadViewController", sel_registerName("preferredContentInsets"), (IMP)FullscreenDirectThreadInsets);
    originalDirectThreadFrame = (void (*)(UIViewController *, SEL, CGFloat, CGFloat))InstallMethod(
        "IGDirectThreadViewController", sel_registerName("_updateCollectionViewFrameWithContentWidth:leftInset:"),
        (IMP)FullscreenDirectThreadFrame);
}
