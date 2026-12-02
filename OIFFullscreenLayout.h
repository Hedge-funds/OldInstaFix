#import <UIKit/UIKit.h>

void OIFInstallFullscreenLayout(BOOL enabled);
BOOL OIFFullscreenLayoutEnabled(void);
CGSize OIFFloatingDockSize(CGFloat width, CGFloat availableHeight);
CGFloat OIFFloatingDockOffset(CGFloat oldOffset);
void OIFFullscreenScaleButtonIcon(UIButton *button, CGFloat factor);
void OIFFullscreenLayoutMainFeed(UIViewController *screen);
void OIFFullscreenLayoutMainFeedButtons(UIViewController *screen, UINavigationBar *bar,
                                       UIButton *plus, UIButton *heart);
void OIFFullscreenConfigurePresentation(UIViewController *controller);
void OIFFullscreenLayoutDirectInbox(UIViewController *screen, UIScrollView *list);
CGSize OIFFullscreenCommentRowSize(CGSize size);
void OIFFullscreenRestoreCommentText(UIView *body);
void OIFFullscreenLayoutCommentText(UIView *body);
