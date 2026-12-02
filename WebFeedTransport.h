#import <Foundation/Foundation.h>

NSData *OIFDownloadWebFeedHome(NSError **error);
NSData *OIFWebRequest(NSString *method,
                      NSString *path,
                      NSString *contentType,
                      NSData *body,
                      NSDictionary<NSString *, NSString *> *extraHeaders,
                      NSInteger *outStatus,
                      NSError **error);
