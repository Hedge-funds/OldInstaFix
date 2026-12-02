#import <Foundation/Foundation.h>

// Returns the native-style feed wrappers embedded in the HTML bootstrap.
NSArray<NSDictionary *> *OIFWebFeedItemsFromHTML(NSData *html, NSUInteger *documentsParsed);
NSString *OIFLastWebFeedCursor(void);
NSString *OIFLastWebDTSG(void);
NSString *OIFLastWebLSD(void);
NSString *OIFLastWebDocIDs(void);
NSDictionary *OIFNormalizeMediaForV75(NSDictionary *raw);
NSArray<NSDictionary *> *OIFWebFeedItemsFromObject(id object, NSString **outEndCursor, BOOL *outHasNext);
