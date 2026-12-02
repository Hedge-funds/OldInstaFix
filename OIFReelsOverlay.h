#import <UIKit/UIKit.h>

@interface OIFReelsOverlayView : UIView
@property (nonatomic, weak) id sectionController;
- (void)configureWithFeedItem:(id)feedItem isMuted:(BOOL)muted isPaused:(BOOL)paused;
- (void)updateProgressCurrent:(double)cur duration:(double)dur;
- (void)setPausedState:(BOOL)paused animated:(BOOL)animated;
- (void)setMutedState:(BOOL)muted animated:(BOOL)animated;
@end

UIView *OIFCreateReelsFloatingDock(UIViewController *viewerVC);
UIView *OIFCreateDirectFloatingDock(UIViewController *directVC);
void OIFNotifyDirectDockAppeared(UIView *dock);
UIImage *OIFIconReelsTab(BOOL filled, UIColor *tint);
UIImage *OIFIconHomeTab(BOOL filled, UIColor *tint);
UIImage *OIFIconDirectTab(UIColor *tint);
UIImage *OIFIconHeartNav(UIColor *tint);
UIImage *OIFIconPlusNav(UIColor *tint);
void OIFRegisterNativeDirectAction(id target, SEL action, UIControl *control);
void OIFSetCurrentUserSession(id userSession);
void OIFSetTabBarController(id tabBarController);
void OIFTriggerNativeDirect(void);
BOOL OIFShouldSuppressDirectSlide(void);
void OIFUpdateFeedGlassDock(UIView *tb, NSArray *btns, NSInteger selectedIdx);
CGFloat OIFGetFeedDockBottomOffset(void);
