#import <UIKit/UIKit.h>

void OIFInstallReelsNative(void);
NSString *OIFReelCoverURLForPK(NSString *pk);
UIImage *OIFCachedImageForURL(NSString *urlStr);
void OIFPrefetchReelForPK(NSString *pk);
void OIFCancelAllCDNVideoTasks(void);
NSInteger OIFReelCommentCountForPK(NSString *pk);
