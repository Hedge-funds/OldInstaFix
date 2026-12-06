#import <sys/utsname.h>
#import "OIFFullscreenLayout.h"
#import <sqlite3.h>
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <ImageIO/ImageIO.h>
#import <AudioToolbox/AudioToolbox.h>
#import "WebFeedPreview.h"
#import "WebFeedTransport.h"
#import "WebFeedParser.h"
#import "OIFReelsNative.h"

#include <objc/message.h>
#include <objc/runtime.h>
#include <stdatomic.h>
#include <stdlib.h>

static NSString * const kWebUA = @"Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1";
static void (*originalLoginWithUsernamePassword)(id, SEL, NSString *, NSString *);
static _Atomic(int) gWebLoginInFlight = 0;

#define WebLog(...) do { if (0) (void)[NSString stringWithFormat:__VA_ARGS__]; } while (0)

static NSString *FormEncode(NSString *str) {
    NSMutableCharacterSet *allowed = [NSMutableCharacterSet alphanumericCharacterSet];
    [allowed addCharactersInString:@"-._~"];
    return [str stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: @"";
}

static NSString *CookieValue(NSString *name) {
    for (NSHTTPCookie *c in [[NSHTTPCookieStorage sharedHTTPCookieStorage] cookiesForURL:[NSURL URLWithString:@"https://i.instagram.com/"]]) {
        if ([c.name isEqualToString:name] && c.value.length) return c.value;
    }
    return nil;
}

static BOOL StubLocationServicesEnabled(id self, SEL cmd) { return NO; }
static int StubAuthorizationStatus(id self, SEL cmd) { return 2; }

static NSError *OIFWebLoginError(NSString *message) {
    return [NSError errorWithDomain:@"OldInstaFix.Login" code:1
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

static const void *kOIFLoginBtnKey = &kOIFLoginBtnKey;

static UIButton *OIFFindLoginButtonInView(UIView *view) {
    if (!view || view.hidden || view.alpha < 0.01f) return nil;
    if ([view isKindOfClass:[UIButton class]]) {
        UIButton *btn = (UIButton *)view;
        NSString *t = [[btn titleForState:UIControlStateNormal] ?: btn.currentTitle ?: @"" lowercaseString];
        if ([t isEqualToString:@"войти"] || [t isEqualToString:@"log in"] || [t isEqualToString:@"sign in"]) {
            return btn;
        }
    }
    for (UIView *sub in view.subviews) {
        UIButton *found = OIFFindLoginButtonInView(sub);
        if (found) return found;
    }
    return nil;
}

static void OIFSetLoginSubmitting(id controller, BOOL submitting) {
    if (!controller) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            OIFSetLoginSubmitting(controller, submitting);
        });
        return;
    }
    SEL selector = sel_registerName("setIsSubmitting:");
    if ([controller respondsToSelector:selector]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(controller, selector, submitting);
    }
    if (![controller isKindOfClass:[UIViewController class]]) return;
    UIViewController *vc = (UIViewController *)controller;
    UIButton *btn = objc_getAssociatedObject(vc, kOIFLoginBtnKey);
    if (!btn && vc.isViewLoaded) {
        btn = OIFFindLoginButtonInView(vc.view);
        if (btn) objc_setAssociatedObject(vc, kOIFLoginBtnKey, btn, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (!btn) return;
    UIActivityIndicatorView *sp = (UIActivityIndicatorView *)[btn viewWithTag:759901];
    if (submitting) {
        btn.userInteractionEnabled = NO;
        btn.titleLabel.alpha = 0.0f;
        if (!sp) {
            sp = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleWhite];
            sp.tag = 759901;
            sp.hidesWhenStopped = YES;
            sp.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin |
                                  UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
            [btn addSubview:sp];
        }
        sp.center = CGPointMake(CGRectGetMidX(btn.bounds), CGRectGetMidY(btn.bounds));
        [sp startAnimating];
    } else {
        [sp stopAnimating];
        [sp removeFromSuperview];
        btn.titleLabel.alpha = 1.0f;
        btn.userInteractionEnabled = YES;
        objc_setAssociatedObject(vc, kOIFLoginBtnKey, nil, OBJC_ASSOCIATION_ASSIGN);
    }
}

static void FinishWebLogin(id controller, NSDictionary *userObj, NSError *err) {
    dispatch_async(dispatch_get_main_queue(), ^{
        atomic_store(&gWebLoginInFlight, 0);
        OIFSetLoginSubmitting(controller, NO);
        if (userObj) {
            NSArray *cookies = [[NSHTTPCookieStorage sharedHTTPCookieStorage] cookiesForURL:[NSURL URLWithString:@"https://i.instagram.com/"]] ?: @[];
            Ivar authIvar = class_getInstanceVariable([controller class], "_authenticator");
            id auth = authIvar ? object_getIvar(controller, authIvar) : nil;
            SEL loginSel = sel_registerName("logInWithUserDictionary:cookies:facebookAccessToken:authLogInType:destinationURL:");
            if (auth && [auth respondsToSelector:loginSel]) {
                WebLog(@"Calling IGAuthenticator logInWithUserDictionary with %lu cookies", (unsigned long)cookies.count);
                ((void (*)(id, SEL, id, id, id, NSInteger, id))objc_msgSend)(auth, loginSel, userObj, cookies, nil, 0, nil);
            } else {
                WebLog(@"IGAuthenticator or logInWithUserDictionary not found (auth=%@)", auth);
            }
        } else {
            NSString *message = @"Не удалось войти. Попробуйте ещё раз.";
            if ([err.domain isEqualToString:@"OldInstaFix.Login"]) message = err.localizedDescription;
            else if ([err.domain isEqualToString:NSURLErrorDomain]) message = @"Не удалось связаться с Instagram. Проверьте подключение.";
            WebLog(@"Web login did not complete (code=%ld)", (long)err.code);
            if (![controller isKindOfClass:[UIViewController class]]) return;
            UIViewController *presenter = controller;
            if (!presenter.isViewLoaded || !presenter.view.window || presenter.presentedViewController) return;
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Не удалось войти"
                                                                            message:message
                                                                     preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
            [presenter presentViewController:alert animated:YES completion:nil];
        }
    });
}

static void CompleteWithUserId(id controller, NSString *uid, NSString *username) {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        NSMutableDictionary *userObj = [@{
            @"pk": uid ?: @"",
            @"id": uid ?: @"",
            @"username": username ?: @"",
            @"full_name": username ?: @"",
            @"is_private": @NO,
        } mutableCopy];

        if (username.length) {
            NSDictionary *hdrs = @{
                @"User-Agent": kWebUA,
                @"X-IG-App-ID": @"936619743392459",
                @"X-ASBD-ID": @"129477",
                @"X-Requested-With": @"XMLHttpRequest",
                @"Referer": @"https://www.instagram.com/"
            };
            NSInteger st = 0;
            NSError *err = nil;
            NSString *path = [NSString stringWithFormat:@"/api/v1/users/web_profile_info/?username=%@", FormEncode(username)];
            NSData *raw = OIFWebRequest(@"GET", path, nil, nil, hdrs, &st, &err);
            id parsed = (st == 200 && raw.length) ? [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil] : nil;
            NSDictionary *wu = ([parsed isKindOfClass:[NSDictionary class]] &&
                                [parsed[@"data"] isKindOfClass:[NSDictionary class]] &&
                                [parsed[@"data"][@"user"] isKindOfClass:[NSDictionary class]])
                                ? parsed[@"data"][@"user"] : nil;
            if (uid.length && [[wu[@"id"] description] isEqualToString:uid]) {
                if ([wu[@"username"] isKindOfClass:[NSString class]]) userObj[@"username"] = wu[@"username"];
                if ([wu[@"full_name"] isKindOfClass:[NSString class]]) userObj[@"full_name"] = wu[@"full_name"];
                if ([wu[@"biography"] isKindOfClass:[NSString class]]) userObj[@"biography"] = wu[@"biography"];
                NSString *hdPic = ([wu[@"profile_pic_url_hd"] isKindOfClass:[NSString class]] && [(NSString *)wu[@"profile_pic_url_hd"] length])
                    ? wu[@"profile_pic_url_hd"] : nil;
                NSString *regPic = ([wu[@"profile_pic_url"] isKindOfClass:[NSString class]] && [(NSString *)wu[@"profile_pic_url"] length])
                    ? wu[@"profile_pic_url"] : nil;
                if (hdPic ?: regPic) userObj[@"profile_pic_url"] = hdPic ?: regPic;
                if (hdPic) {
                    userObj[@"hd_profile_pic_url_info"] = @{@"url": hdPic, @"width": @320, @"height": @320};
                }
                if (wu[@"is_private"]) userObj[@"is_private"] = wu[@"is_private"];
                if (wu[@"is_verified"]) userObj[@"is_verified"] = wu[@"is_verified"];
                if ([wu[@"edge_followed_by"] isKindOfClass:[NSDictionary class]] && wu[@"edge_followed_by"][@"count"]) {
                    userObj[@"follower_count"] = wu[@"edge_followed_by"][@"count"];
                }
                if ([wu[@"edge_follow"] isKindOfClass:[NSDictionary class]] && wu[@"edge_follow"][@"count"]) {
                    userObj[@"following_count"] = wu[@"edge_follow"][@"count"];
                }
                if ([wu[@"edge_owner_to_timeline_media"] isKindOfClass:[NSDictionary class]] && wu[@"edge_owner_to_timeline_media"][@"count"]) {
                    userObj[@"media_count"] = wu[@"edge_owner_to_timeline_media"][@"count"];
                }
            }
        }
        FinishWebLogin(controller, [userObj copy], nil);
    });
}


// === iOS 9 Max-Quality H.264 (incl. 1080p60) & Photo Optimizer ===
static _Atomic(int) gOIFMediaOptLogCount = 0;
static NSMutableDictionary<NSString *, NSNumber *> *gOIFMediaDurByPK = nil;

static void OIFStoreMediaDuration(id pkObj, double dur) {
    if (!pkObj || dur <= 0.2 || dur > 300.0) return;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ gOIFMediaDurByPK = [NSMutableDictionary dictionary]; });
    NSString *pkStr = [pkObj description];
    if (!pkStr.length) return;
    NSString *shortPK = [[pkStr componentsSeparatedByString:@"_"] firstObject] ?: pkStr;
    @synchronized(gOIFMediaDurByPK) {
        if (gOIFMediaDurByPK.count > 400) [gOIFMediaDurByPK removeAllObjects];
        gOIFMediaDurByPK[pkStr] = @(dur);
        gOIFMediaDurByPK[shortPK] = @(dur);
    }
}

static double OIFLookupMediaDuration(id pkObj) {
    if (!pkObj || !gOIFMediaDurByPK) return 0.0;
    NSString *pkStr = [pkObj description];
    if (!pkStr.length) return 0.0;
    NSString *shortPK = [[pkStr componentsSeparatedByString:@"_"] firstObject] ?: pkStr;
    @synchronized(gOIFMediaDurByPK) {
        NSNumber *n = gOIFMediaDurByPK[pkStr] ?: gOIFMediaDurByPK[shortPK];
        return n ? [n doubleValue] : 0.0;
    }
}

static NSString *OIFXMLAttr(NSString *tag, NSString *attr) {
    if (!tag.length || !attr.length) return nil;
    NSString *needle = [attr stringByAppendingString:@"="];
    NSUInteger pos = 0, len = tag.length;
    while (pos < len) {
        NSRange r = [tag rangeOfString:needle options:NSCaseInsensitiveSearch range:NSMakeRange(pos, len - pos)];
        if (r.location == NSNotFound) return nil;
        if (r.location > 0) {
            unichar prev = [tag characterAtIndex:r.location - 1];
            if (prev != ' ' && prev != '\t' && prev != '\n' && prev != '\r') {
                pos = NSMaxRange(r);
                continue;
            }
        }
        NSUInteger vStart = NSMaxRange(r);
        while (vStart < len && ([tag characterAtIndex:vStart] == ' ' || [tag characterAtIndex:vStart] == '\t')) vStart++;
        if (vStart >= len) return nil;
        unichar q = [tag characterAtIndex:vStart];
        if (q != '"' && q != '\'') { pos = vStart; continue; }
        vStart++;
        NSRange endQ = [tag rangeOfString:(q == '"' ? @"\"" : @"'") options:0 range:NSMakeRange(vStart, len - vStart)];
        if (endQ.location == NSNotFound) return nil;
        return [tag substringWithRange:NSMakeRange(vStart, endQ.location - vStart)];
    }
    return nil;
}

static double OIFParseISODuration(NSString *iso) {
    if (!iso.length) return 0.0;
    static NSRegularExpression *re = nil;
    static dispatch_once_t onceIso;
    dispatch_once(&onceIso, ^{
        re = [NSRegularExpression regularExpressionWithPattern:@"^PT(?:([0-9]+(?:\\.[0-9]+)?)H)?(?:([0-9]+(?:\\.[0-9]+)?)M)?(?:([0-9]+(?:\\.[0-9]+)?)S)?$"
                                                       options:NSRegularExpressionCaseInsensitive
                                                         error:nil];
    });
    NSTextCheckingResult *m = [re firstMatchInString:iso options:0 range:NSMakeRange(0, iso.length)];
    if (!m) return 0.0;
    double total = 0.0;
    if ([m rangeAtIndex:1].location != NSNotFound) total += [[iso substringWithRange:[m rangeAtIndex:1]] doubleValue] * 3600.0;
    if ([m rangeAtIndex:2].location != NSNotFound) total += [[iso substringWithRange:[m rangeAtIndex:2]] doubleValue] * 60.0;
    if ([m rangeAtIndex:3].location != NSNotFound) total += [[iso substringWithRange:[m rangeAtIndex:3]] doubleValue];
    return total;
}

static double OIFParseFrameRate(NSString *fr) {
    if (!fr.length) return 30.0;
    NSRange slash = [fr rangeOfString:@"/"];
    if (slash.location != NSNotFound) {
        double num = [[fr substringToIndex:slash.location] doubleValue];
        double den = [[fr substringFromIndex:NSMaxRange(slash)] doubleValue];
        if (num > 0.0 && den > 0.0) return num / den;
    }
    double v = [fr doubleValue];
    return (v > 0.0 && v < 240.0) ? v : 30.0;
}

static BOOL OIFURLHasIncompatibleCodec(NSString *urlStr) {
    if (!urlStr.length) return NO;
    NSRange r = [urlStr rangeOfString:@"efg=" options:NSCaseInsensitiveSearch];
    if (r.location == NSNotFound) return NO;
    NSUInteger start = NSMaxRange(r);
    NSRange amp = [urlStr rangeOfString:@"&" options:0 range:NSMakeRange(start, urlStr.length - start)];
    NSString *rawVal = (amp.location != NSNotFound)
        ? [urlStr substringWithRange:NSMakeRange(start, amp.location - start)]
        : [urlStr substringFromIndex:start];
    NSString *unesc = [[rawVal stringByReplacingOccurrencesOfString:@"&amp;" withString:@"&"] stringByRemovingPercentEncoding] ?: rawVal;
    NSMutableString *b64 = [[unesc stringByReplacingOccurrencesOfString:@"-" withString:@"+"] mutableCopy];
    [b64 replaceOccurrencesOfString:@"_" withString:@"/" options:0 range:NSMakeRange(0, b64.length)];
    while (b64.length % 4 != 0) [b64 appendString:@"="];
    NSData *dec = [[NSData alloc] initWithBase64EncodedString:b64 options:NSDataBase64DecodingIgnoreUnknownCharacters];
    if (!dec.length) return NO;
    NSString *s = [[NSString alloc] initWithData:dec encoding:NSUTF8StringEncoding];
    if (!s.length) return NO;
    NSString *low = [s lowercaseString];
    return ([low rangeOfString:@"vp9"].location != NSNotFound ||
            [low rangeOfString:@"vp09"].location != NSNotFound ||
            [low rangeOfString:@"av1"].location != NSNotFound ||
            [low rangeOfString:@"av01"].location != NSNotFound ||
            [low rangeOfString:@"hevc"].location != NSNotFound ||
            [low rangeOfString:@"hvc1"].location != NSNotFound ||
            [low rangeOfString:@"hev1"].location != NSNotFound ||
            [low rangeOfString:@"10bit"].location != NSNotFound ||
            [low rangeOfString:@"hdr10"].location != NSNotFound);
}

static BOOL OIFIsIOS9H264Codec(NSString *codecs) {
    if (!codecs.length) return YES;
    NSString *low = [codecs lowercaseString];
    BOOL sawVideo = NO;
    for (NSString *part in [low componentsSeparatedByString:@","]) {
        NSString *t = [part stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (!t.length || [t hasPrefix:@"mp4a"]) continue;
        sawVideo = YES;
        if ([t hasPrefix:@"vp09"] || [t hasPrefix:@"vp9"] ||
            [t hasPrefix:@"av01"] || [t hasPrefix:@"hev1"] ||
            [t hasPrefix:@"hvc1"] || [t hasPrefix:@"dvh"]) {
            return NO;
        }
        if ([t isEqualToString:@"avc1"] || [t isEqualToString:@"avc3"]) return YES;
        if ([t hasPrefix:@"avc1."] || [t hasPrefix:@"avc3."]) {
            NSString *hex = [t substringFromIndex:5];
            if (hex.length >= 2) {
                unsigned long prof = strtoul([[hex substringWithRange:NSMakeRange(0, 2)] UTF8String], NULL, 16);
                // Reject only 10-bit / 4:2:2 / 4:4:4 profiles; allow all 8-bit H.264 levels incl. 1080p60
                if (prof == 0x6e || prof == 0x7a || prof == 0xf4) return NO;
            }
            return YES;
        }
        return NO;
    }
    return sawVideo;
}

static long long OIFScoreVideoMaxQuality(NSInteger w, NSInteger h, long long bw, double fps) {
    NSInteger minDim = MIN(w, h);
    NSInteger maxDim = MAX(w, h);
    if (minDim <= 0 || maxDim <= 0) return 1;
    long long bwPart = (bw > 0 ? MIN(bw, 50000000LL) : 0LL) / 100LL;
    return (long long)minDim * 1000000000LL + (long long)maxDim * 1000000LL + bwPart + (long long)(fps * 10.0);
}

static NSString *OIFFilterDASHManifestMaxH264(NSString *mpd, double *outDur, NSString **outSummary) {
    if (outDur) *outDur = 0.0;
    if (outSummary) *outSummary = @"none";
    if (![mpd isKindOfClass:[NSString class]] || mpd.length < 40) return nil;

    NSRange mpdStart = [mpd rangeOfString:@"<MPD" options:NSCaseInsensitiveSearch];
    if (mpdStart.location != NSNotFound) {
        NSRange gt = [mpd rangeOfString:@">" options:0 range:NSMakeRange(mpdStart.location, mpd.length - mpdStart.location)];
        if (gt.location != NSNotFound) {
            NSString *mpdTag = [mpd substringWithRange:NSMakeRange(mpdStart.location, NSMaxRange(gt) - mpdStart.location)];
            double d = OIFParseISODuration(OIFXMLAttr(mpdTag, @"mediaPresentationDuration"));
            if (d > 0.1 && outDur) *outDur = d;
        }
    }

    static NSRegularExpression *setRE = nil;
    static NSRegularExpression *repRE = nil;
    static dispatch_once_t onceMpd;
    dispatch_once(&onceMpd, ^{
        setRE = [NSRegularExpression regularExpressionWithPattern:@"<AdaptationSet\\b[^>]*>.*?</AdaptationSet>"
                                                          options:NSRegularExpressionDotMatchesLineSeparators
                                                            error:nil];
        repRE = [NSRegularExpression regularExpressionWithPattern:@"<Representation\\b[^>]*>.*?</Representation>"
                                                          options:NSRegularExpressionDotMatchesLineSeparators
                                                            error:nil];
    });
    NSArray<NSTextCheckingResult *> *setMatches = [setRE matchesInString:mpd options:0 range:NSMakeRange(0, mpd.length)];
    if (!setMatches.count) return nil;

    NSInteger bestVidSetIdx = -1, bestVidRepIdx = -1;
    long long bestVidScore = 0;
    NSString *bestVidInfo = @"none";

    NSInteger bestAudSetIdx = -1, bestAudRepIdx = -1;
    long long bestAudBW = -1;
    BOOL sawAudioSet = NO;

    NSMutableArray<NSArray<NSTextCheckingResult *> *> *allRepMatches = [NSMutableArray arrayWithCapacity:setMatches.count];

    for (NSUInteger si = 0; si < setMatches.count; si++) {
        NSString *setStr = [mpd substringWithRange:setMatches[si].range];
        NSRange setGT = [setStr rangeOfString:@">"];
        NSString *setTag = (setGT.location != NSNotFound) ? [setStr substringToIndex:NSMaxRange(setGT)] : @"";
        NSString *setMime = [OIFXMLAttr(setTag, @"mimeType") lowercaseString] ?: @"";
        NSString *setCT = [OIFXMLAttr(setTag, @"contentType") lowercaseString] ?: @"";
        NSString *setCodecs = OIFXMLAttr(setTag, @"codecs") ?: @"";
        NSString *setFR = OIFXMLAttr(setTag, @"frameRate") ?: @"";

        NSArray<NSTextCheckingResult *> *repMatches = [repRE matchesInString:setStr options:0 range:NSMakeRange(0, setStr.length)];
        [allRepMatches addObject:repMatches];

        for (NSUInteger ri = 0; ri < repMatches.count; ri++) {
            NSString *repStr = [setStr substringWithRange:repMatches[ri].range];
            NSRange repGT = [repStr rangeOfString:@">"];
            NSString *repTag = (repGT.location != NSNotFound) ? [repStr substringToIndex:NSMaxRange(repGT)] : @"";

            NSString *mime = [OIFXMLAttr(repTag, @"mimeType") lowercaseString] ?: setMime;
            NSString *codecs = OIFXMLAttr(repTag, @"codecs") ?: setCodecs;
            NSString *codecsLow = [codecs lowercaseString] ?: @"";
            NSInteger w = [OIFXMLAttr(repTag, @"width") integerValue];
            NSInteger h = [OIFXMLAttr(repTag, @"height") integerValue];
            long long bw = [OIFXMLAttr(repTag, @"bandwidth") longLongValue];
            double fps = OIFParseFrameRate(OIFXMLAttr(repTag, @"frameRate") ?: setFR);

            BOOL isAudio = ([mime rangeOfString:@"audio"].location != NSNotFound ||
                            [setCT isEqualToString:@"audio"] ||
                            [codecsLow hasPrefix:@"mp4a"] ||
                            [codecsLow hasPrefix:@"opus"] ||
                            [codecsLow hasPrefix:@"ac-3"] ||
                            [codecsLow hasPrefix:@"ec-3"]);
            BOOL isVideo = !isAudio && ([mime rangeOfString:@"video"].location != NSNotFound ||
                                        [setCT isEqualToString:@"video"] ||
                                        w > 0 || h > 0 ||
                                        [codecsLow hasPrefix:@"avc"] ||
                                        [codecsLow hasPrefix:@"vp09"] ||
                                        [codecsLow hasPrefix:@"vp9"] ||
                                        [codecsLow hasPrefix:@"av01"] ||
                                        [codecsLow hasPrefix:@"hev1"] ||
                                        [codecsLow hasPrefix:@"hvc1"]);

            if (isAudio) {
                sawAudioSet = YES;
                BOOL aacOK = ([codecsLow hasPrefix:@"mp4a"] || (!codecsLow.length && [mime rangeOfString:@"mp4"].location != NSNotFound));
                if (aacOK && bw >= bestAudBW) {
                    bestAudBW = bw;
                    bestAudSetIdx = (NSInteger)si;
                    bestAudRepIdx = (NSInteger)ri;
                }
            } else if (isVideo) {
                if (!OIFIsIOS9H264Codec(codecs)) continue;
                if (OIFURLHasIncompatibleCodec(repStr)) continue;
                long long sc = OIFScoreVideoMaxQuality(w, h, bw, fps);
                if (sc > bestVidScore) {
                    bestVidScore = sc;
                    bestVidSetIdx = (NSInteger)si;
                    bestVidRepIdx = (NSInteger)ri;
                    bestVidInfo = [NSString stringWithFormat:@"%@_%ldx%ld_bw%lld_fps%.0f",
                                   codecs.length ? codecs : @"avc", (long)w, (long)h, bw, fps];
                }
            }
        }
    }

    if (bestVidSetIdx < 0) {
        if (outSummary) *outSummary = @"stripped_no_h264";
        return nil;
    }
    if (sawAudioSet && bestAudSetIdx < 0) {
        if (outSummary) *outSummary = @"stripped_no_aac";
        return nil;
    }

    NSMutableString *out = [mpd mutableCopy];
    for (NSInteger si = (NSInteger)setMatches.count - 1; si >= 0; si--) {
        NSRange setRange = setMatches[(NSUInteger)si].range;
        if (si != bestVidSetIdx && si != bestAudSetIdx) {
            [out deleteCharactersInRange:setRange];
            continue;
        }
        NSMutableString *setMut = [[mpd substringWithRange:setRange] mutableCopy];
        NSArray<NSTextCheckingResult *> *reps = allRepMatches[(NSUInteger)si];
        for (NSInteger ri = (NSInteger)reps.count - 1; ri >= 0; ri--) {
            BOOL keep = ((si == bestVidSetIdx && ri == bestVidRepIdx) ||
                         (si == bestAudSetIdx && ri == bestAudRepIdx));
            if (!keep) {
                [setMut deleteCharactersInRange:reps[(NSUInteger)ri].range];
            }
        }
        [out replaceCharactersInRange:setRange withString:setMut];
    }
    if (outSummary) {
        *outSummary = [NSString stringWithFormat:@"kept(%@,aud=%d)", bestVidInfo, bestAudSetIdx >= 0];
    }
    return [out copy];
}

static NSArray *OIFOptimizeVideoVersionsMaxH264(NSArray *versions, NSInteger fbW, NSInteger fbH, NSString **outInfo) {
    if (outInfo) *outInfo = @"0";
    if (![versions isKindOfClass:[NSArray class]] || !versions.count) return versions;

    NSDictionary *best = nil;
    long long bestScore = -1;
    for (id obj in versions) {
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *d = (NSDictionary *)obj;
        NSString *u = [d[@"url"] isKindOfClass:[NSString class]] ? d[@"url"] : nil;
        if (!u.length || OIFURLHasIncompatibleCodec(u)) continue;
        NSInteger w = [d[@"width"] integerValue];
        NSInteger h = [d[@"height"] integerValue];
        NSInteger vt = [d[@"type"] integerValue];
        long long sc = (w > 0 && h > 0)
            ? OIFScoreVideoMaxQuality(w, h, 1000000LL, 30.0)
            : ((vt == 101) ? 300000000LL : ((vt == 102) ? 200000000LL : 100000000LL));
        if (sc > bestScore) {
            bestScore = sc;
            best = d;
        }
    }
    if (!best) {
        if (outInfo) *outInfo = [NSString stringWithFormat:@"orig(%lu)", (unsigned long)versions.count];
        return versions;
    }
    NSMutableDictionary *mut = [best mutableCopy];
    if ([mut[@"width"] integerValue] <= 0 && fbW > 0) mut[@"width"] = @(fbW);
    if ([mut[@"height"] integerValue] <= 0 && fbH > 0) mut[@"height"] = @(fbH);
    if (!mut[@"type"]) mut[@"type"] = @101;
    if (outInfo) {
        *outInfo = [NSString stringWithFormat:@"1(t%@_%ldx%ld/%lu)",
                    mut[@"type"], (long)[mut[@"width"] integerValue], (long)[mut[@"height"] integerValue], (unsigned long)versions.count];
    }
    return @[[mut copy]];
}

static BOOL OIFIsHEICURL(NSString *u) {
    if (![u isKindOfClass:[NSString class]] || !u.length) return NO;
    NSString *low = [u lowercaseString];
    return ([low rangeOfString:@".heic"].location != NSNotFound ||
            [low rangeOfString:@".heif"].location != NSNotFound ||
            [low rangeOfString:@".avif"].location != NSNotFound ||
            [low rangeOfString:@"format=avif"].location != NSNotFound);
}

static NSDictionary *OIFOptimizeImageVersionsMaxRes(NSDictionary *iv2) {
    if (![iv2 isKindOfClass:[NSDictionary class]]) return iv2;
    NSArray *cands = [iv2[@"candidates"] isKindOfClass:[NSArray class]] ? iv2[@"candidates"] : nil;
    if (cands.count <= 1) return iv2;

    NSDictionary *bestIdeal = nil;
    long long bestIdealArea = -1;
    NSDictionary *bestCompat = nil;
    long long bestCompatArea = -1;
    NSDictionary *bestAny = nil;
    long long bestAnyArea = -1;
    for (id c in cands) {
        if (![c isKindOfClass:[NSDictionary class]]) continue;
        long long w = [c[@"width"] longLongValue];
        long long h = [c[@"height"] longLongValue];
        long long area = w * (h > 0 ? h : w);
        if (area > bestAnyArea) {
            bestAnyArea = area;
            bestAny = (NSDictionary *)c;
        }
        NSString *u = [c[@"url"] isKindOfClass:[NSString class]] ? c[@"url"] : nil;
        if (!OIFIsHEICURL(u)) {
            if (area > bestCompatArea) {
                bestCompatArea = area;
                bestCompat = (NSDictionary *)c;
            }
            if (w > 0 && w <= 1440 && area > bestIdealArea) {
                bestIdealArea = area;
                bestIdeal = (NSDictionary *)c;
            }
        }
    }
    NSDictionary *chosen = bestIdeal ?: (bestCompat ?: bestAny);
    if (!chosen) return iv2;
    NSMutableDictionary *mut = [iv2 mutableCopy];
    mut[@"candidates"] = @[chosen];
    return [mut copy];
}

static NSDictionary *OIFOptimizeMediaForIPad2(NSDictionary *rawItem, NSDictionary *normItem, NSString *srcTag) {
    if (![normItem isKindOfClass:[NSDictionary class]]) return normItem;
    NSMutableDictionary *m = [normItem mutableCopy];

    if ([m[@"media_or_ad"] isKindOfClass:[NSDictionary class]]) {
        NSDictionary *rawSub = ([rawItem isKindOfClass:[NSDictionary class]] && [rawItem[@"media_or_ad"] isKindOfClass:[NSDictionary class]])
            ? rawItem[@"media_or_ad"] : rawItem;
        m[@"media_or_ad"] = OIFOptimizeMediaForIPad2(rawSub, m[@"media_or_ad"], srcTag);
        return [m copy];
    }

    if ([m[@"image_versions2"] isKindOfClass:[NSDictionary class]]) {
        m[@"image_versions2"] = OIFOptimizeImageVersionsMaxRes(m[@"image_versions2"]);
    }

    if ([m[@"carousel_media"] isKindOfClass:[NSArray class]]) {
        NSArray *cm = m[@"carousel_media"];
        NSMutableArray *ncm = [NSMutableArray arrayWithCapacity:cm.count];
        for (id sub in cm) {
            if ([sub isKindOfClass:[NSDictionary class]]) {
                [ncm addObject:OIFOptimizeMediaForIPad2(sub, sub, srcTag)];
            }
        }
        m[@"carousel_media"] = ncm;
    }

    NSInteger mediaType = [m[@"media_type"] integerValue];
    BOOL isVideo = (mediaType == 2 ||
                    ([m[@"video_versions"] isKindOfClass:[NSArray class]] && [(NSArray *)m[@"video_versions"] count] > 0) ||
                    ([m[@"video_dash_manifest"] isKindOfClass:[NSString class]] && [(NSString *)m[@"video_dash_manifest"] length] > 0));

    if (isVideo) {
        NSString *rawDash = ([m[@"video_dash_manifest"] isKindOfClass:[NSString class]] && [(NSString *)m[@"video_dash_manifest"] length])
            ? m[@"video_dash_manifest"]
            : (([rawItem isKindOfClass:[NSDictionary class]] && [rawItem[@"video_dash_manifest"] isKindOfClass:[NSString class]])
               ? rawItem[@"video_dash_manifest"] : nil);

        NSInteger fbW = [m[@"original_width"] integerValue];
        NSInteger fbH = [m[@"original_height"] integerValue];
        if (fbW <= 0) fbW = 720;
        if (fbH <= 0) fbH = 1280;

        NSString *vvInfo = @"0";
        BOOL hasVV = ([m[@"video_versions"] isKindOfClass:[NSArray class]] && [(NSArray *)m[@"video_versions"] count] > 0);
        if (hasVV) {
            m[@"video_versions"] = OIFOptimizeVideoVersionsMaxH264(m[@"video_versions"], fbW, fbH, &vvInfo);
        }

        double dashDur = 0.0;
        NSString *dashInfo = @"no_dash";
        if (rawDash.length) {
            NSString *filtered = OIFFilterDASHManifestMaxH264(rawDash, &dashDur, &dashInfo);
            if ([vvInfo hasPrefix:@"1("]) {
                // Play clean muxed progressive H.264+AAC MP4 (avoids 2018 FNF DASH stalls & loop jitter)
                [m removeObjectForKey:@"video_dash_manifest"];
                dashInfo = @"prog_mp4";
            } else if (filtered.length) {
                m[@"video_dash_manifest"] = filtered;
            } else {
                [m removeObjectForKey:@"video_dash_manifest"];
            }
        }

        double curDur = [m[@"video_duration"] respondsToSelector:@selector(doubleValue)] ? [m[@"video_duration"] doubleValue] : 0.0;
        if (curDur <= 0.1) {
            if (dashDur > 0.2) {
                m[@"video_duration"] = @(dashDur);
                curDur = dashDur;
            } else if ([rawItem isKindOfClass:[NSDictionary class]] &&
                       [rawItem[@"video_duration"] respondsToSelector:@selector(doubleValue)] &&
                       [rawItem[@"video_duration"] doubleValue] > 0.2) {
                curDur = [rawItem[@"video_duration"] doubleValue];
                m[@"video_duration"] = @(curDur);
            }
        }

        if (curDur > 0.2) OIFStoreMediaDuration(m[@"pk"], curDur);
        int n = atomic_fetch_add(&gOIFMediaOptLogCount, 1);
        if (n < 35) {
            WebLog(@"MEDIA_OPT %@ pk=%@ dash=%@ vv=%@ dur=%.2f",
                   srcTag ?: @"?", m[@"pk"] ?: @"?", dashInfo, vvInfo, curDur);
        }
    }

    return [m copy];
}

static NSArray<NSDictionary *> *OIFOptimizeFeedItemsForIPad2(NSArray<NSDictionary *> *items, NSString *srcTag) {
    if (![items isKindOfClass:[NSArray class]] || !items.count) return items;
    NSMutableArray<NSDictionary *> *out = [NSMutableArray arrayWithCapacity:items.count];
    for (id it in items) {
        if ([it isKindOfClass:[NSDictionary class]]) {
            [out addObject:OIFOptimizeMediaForIPad2(it, it, srcTag)];
        }
    }
    return [out copy];
}

static void (*originalPresentVC)(UIViewController *, SEL, UIViewController *, BOOL, void (^)(void));

static id StripNulls(id obj) {
    if (!obj || obj == [NSNull null]) return nil;
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *res = [NSMutableDictionary dictionaryWithCapacity:[obj count]];
        [(NSDictionary *)obj enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) {
            id clean = StripNulls(v);
            if (clean) res[k] = clean;
        }];
        return res;
    }
    if ([obj isKindOfClass:[NSArray class]]) {
        NSMutableArray *res = [NSMutableArray arrayWithCapacity:[obj count]];
        for (id v in (NSArray *)obj) {
            id clean = StripNulls(v);
            if (clean) [res addObject:clean];
        }
        return res;
    }
    return obj;
}

@interface OIFResponseWrapper : NSObject
@property (nonatomic, strong) id response;
@property (nonatomic, strong) id httpResponse;
@property (nonatomic, strong) NSArray *downloadedItems;
@property (nonatomic, copy) NSString *nextMaxID;
- (BOOL)isNotModifiedResponse;
- (BOOL)isCached;
- (NSInteger)statusCode;
- (NSDictionary *)allHeaderFields;
@end
@implementation OIFResponseWrapper
- (BOOL)isNotModifiedResponse { return NO; }
- (BOOL)isCached { return NO; }
- (NSInteger)statusCode { return 200; }
- (NSDictionary *)allHeaderFields { return @{}; }
@end

static _Atomic(int) gNativeFeedInFlight = 0;
static id gLastMainRequestConfig = nil;
static void (*originalMainFeedSuccess)(id, SEL, id, id);
static void (*originalMainFeedFailure)(id, SEL, id, id, id, id);

static NSString *AnyIGCookieValue(NSString *name);

static BOOL OIFUsableInstagramCookie(NSHTTPCookie *cookie, NSDate *now) {
    NSString *domain = cookie.domain.lowercaseString;
    BOOL instagram = [domain isEqualToString:@"instagram.com"] || [domain hasSuffix:@".instagram.com"];
    NSDate *expiration = cookie.expiresDate;
    return instagram && cookie.value.length && (!expiration || [expiration compare:now] == NSOrderedDescending);
}
static NSDictionary *OIFGraphQLQuery(NSString *friendlyName, NSString *docID, NSDictionary *variables, NSInteger *outCode);
static BOOL gOIFDidShowColdCache = NO;

static NSString *OIFMainFeedCachePath(void) {
    NSString *dir = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES) firstObject];
    return dir ? [dir stringByAppendingPathComponent:@"oif_main_feed_cache.json"] : nil;
}

static void OIFSaveMainFeedCache(NSArray<NSDictionary *> *items, NSString *cursor) {
    NSString *path = OIFMainFeedCachePath();
    if (!path.length || !items.count) return;
    NSDictionary *payload = @{
        @"ts": @([[NSDate date] timeIntervalSince1970]),
        @"cursor": cursor ?: @"",
        @"items": items
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (data.length) [data writeToFile:path atomically:YES];
}

static NSArray<NSDictionary *> *OIFLoadMainFeedCache(NSString **outCursor) {
    if (outCursor) *outCursor = nil;
    NSString *path = OIFMainFeedCachePath();
    if (!path.length) return nil;
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data.length) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![obj isKindOfClass:[NSDictionary class]]) return nil;
    NSArray *items = [obj[@"items"] isKindOfClass:[NSArray class]] ? obj[@"items"] : nil;
    if (!items.count) return nil;
    if (outCursor && [obj[@"cursor"] isKindOfClass:[NSString class]]) {
        *outCursor = obj[@"cursor"];
    }
    return items;
}

static void OIFDeliverFeedItemsToMain(id networkSource, id requestConfig, NSArray<NSDictionary *> *items, NSString *endCursor, NSString *tag) {
    if (!items.count) return;
    NSMutableDictionary *fakeRespMut = [@{
        @"status": @"ok",
        @"num_results": @(items.count),
        @"more_available": @(endCursor.length > 0),
        @"auto_load_more_enabled": @(endCursor.length > 0),
        @"feed_items": items
    } mutableCopy];
    if (endCursor.length) fakeRespMut[@"next_max_id"] = endCursor;
    NSDictionary *cleanResp = StripNulls([fakeRespMut copy]);

    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            id parser = [networkSource respondsToSelector:@selector(parser)] ? ((id (*)(id, SEL))objc_msgSend)(networkSource, @selector(parser)) : nil;
            if (!parser) return;
            id parsedObj = nil;
            NSError *parseErr = nil;
            struct { void *isa; int flags; int reserved; void *invoke; uintptr_t *desc; } *blk = (__bridge void *)parser;
            const char *sigStr = NULL;
            if (blk->flags & (1 << 30)) {
                int idx = (blk->flags & (1 << 25)) ? 4 : 2;
                sigStr = (const char *)blk->desc[idx];
            }
            NSMethodSignature *ms = sigStr ? [NSMethodSignature signatureWithObjCTypes:sigStr] : nil;
            NSUInteger nargs = ms ? ms.numberOfArguments : 0;
            if (nargs == 2) {
                parsedObj = ((id (^)(id))parser)(cleanResp);
            } else if (nargs == 3 && [ms getArgumentTypeAtIndex:2][0] == '^') {
                parsedObj = ((id (^)(id, NSError **))parser)(cleanResp, &parseErr);
            }
            NSArray *posts = [parsedObj isKindOfClass:[NSArray class]] ? (NSArray *)parsedObj : nil;
            if (!posts.count) return;

            OIFResponseWrapper *wrap = [OIFResponseWrapper new];
            wrap.response = cleanResp;
            wrap.downloadedItems = posts;
            if (endCursor.length) wrap.nextMaxID = endCursor;
            originalMainFeedSuccess(networkSource, sel_registerName("_handleSuccessBlockWithResponse:requestConfig:"), wrap, requestConfig);
            NSArray *curPosts = nil;
            @try { curPosts = [networkSource valueForKey:@"posts"]; } @catch (NSException *e) {}
            BOOL hasDef = [networkSource respondsToSelector:sel_registerName("hasDeferredResponse")] ? ((BOOL (*)(id, SEL))objc_msgSend)(networkSource, sel_registerName("hasDeferredResponse")) : NO;
            if (hasDef && [networkSource respondsToSelector:sel_registerName("loadDeferredResponse")]) {
                ((void (*)(id, SEL))objc_msgSend)(networkSource, sel_registerName("loadDeferredResponse"));
            }
            {
                SEL updSel = sel_registerName("updateModelsWithParsedPosts:nextMaxID:config:clearOut:response:");
                if ([networkSource respondsToSelector:updSel]) {
                    ((void (*)(id, SEL, id, id, id, BOOL, id))objc_msgSend)(networkSource, updSel, posts, endCursor, requestConfig, YES, cleanResp);
                    @try { curPosts = [networkSource valueForKey:@"posts"]; } @catch (NSException *e) {}
                }
            }
            WebLog(@"NativeFeed: delivered(%@) posts=%lu curPosts=%lu", tag, (unsigned long)posts.count, (unsigned long)curPosts.count);
        } @catch (NSException *ex) {
            WebLog(@"NativeFeed EXCEPTION(%@): %@ - %@", tag, ex.name, ex.reason);
        }
    });
}

static void InjectWebFeedIntoMain(id networkSource, id requestConfig) {
    if (requestConfig) gLastMainRequestConfig = requestConfig;
    int expected = 0;
    if (!atomic_compare_exchange_strong(&gNativeFeedInFlight, &expected, 1)) return;
    double t0 = CFAbsoluteTimeGetCurrent();
    WebLog(@"NativeFeed: fetching web feed for IGMainFeedNetworkSource...");
    @try {
        NSHTTPCookieStorage *sys = [NSHTTPCookieStorage sharedHTTPCookieStorage];
        if (!AnyIGCookieValue(@"sessionid").length) {
            id us = nil;
            @try { us = [networkSource valueForKey:@"userSession"]; } @catch (NSException *e) {}
            if (!us) {
                Ivar iv = class_getInstanceVariable([networkSource class], "_userSession");
                if (iv) us = object_getIvar(networkSource, iv);
            }
            id cm = nil;
            if (us) {
                @try { cm = [us valueForKey:@"cookieManager"]; } @catch (NSException *e) {}
            }
            NSArray *igCookies = nil;
            if (cm && [cm respondsToSelector:@selector(allCookies)]) {
                igCookies = ((NSArray *(*)(id, SEL))objc_msgSend)(cm, @selector(allCookies));
            } else if (cm && [cm respondsToSelector:@selector(cookiesForURL:)]) {
                igCookies = ((NSArray *(*)(id, SEL, id))objc_msgSend)(cm, @selector(cookiesForURL:), [NSURL URLWithString:@"https://i.instagram.com/"]);
            }
            NSDate *now = [NSDate date];
            for (NSHTTPCookie *c in igCookies) {
                if ([c isKindOfClass:[NSHTTPCookie class]] && OIFUsableInstagramCookie(c, now)) {
                    [sys setCookie:c];
                }
            }
            WebLog(@"NativeFeed: synced %lu cookies from IGUserCookieManager", (unsigned long)igCookies.count);
        }
    } @catch (NSException *ex) {
        WebLog(@"NativeFeed cookie sync exception: %@", ex.reason);
    }

    if (!gOIFDidShowColdCache) {
        gOIFDidShowColdCache = YES;
        NSArray *existingPosts = nil;
        @try { existingPosts = [networkSource valueForKey:@"posts"]; } @catch (NSException *e) {}
        if (!existingPosts.count) {
            NSString *cachedCur = nil;
            NSArray<NSDictionary *> *cachedItems = OIFLoadMainFeedCache(&cachedCur);
            if (cachedItems.count) {
                OIFDeliverFeedItemsToMain(networkSource, requestConfig, cachedItems, cachedCur, @"cache");
            }
        }
    }

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        NSArray<NSDictionary *> *items = @[];
        NSString *endCursor = nil;
        NSString *srcTag = @"html";
        NSError *err = nil;

        // 1) Fast path: GraphQL timeline (~30-50 KB gzip) if fb_dtsg is already cached
        if (OIFLastWebDTSG().length > 0 && AnyIGCookieValue(@"sessionid").length > 0) {
            NSString *igDid = AnyIGCookieValue(@"ig_did") ?: @"";
            NSDictionary *vars = @{
                @"after": [NSNull null],
                @"before": [NSNull null],
                @"data": @{
                    @"device_id": igDid,
                    @"is_async_ads_double_request": @"0",
                    @"is_async_ads_in_headload_enabled": @"0",
                    @"is_async_ads_rti": @"0",
                    @"rti_delivery_backend": @"0"
                },
                @"first": @4,
                @"last": [NSNull null],
                @"variant": @"home",
                @"__relay_internal__pv__PolarisAdDebugToolEnabledrelayprovider": @NO,
                @"__relay_internal__pv__PolarisDSA16EntrypointEnabledrelayprovider": @NO,
                @"__relay_internal__pv__PolarisMultiCaptionCarouselEnabledrelayprovider": @NO,
                @"__relay_internal__pv__PolarisProductTagIndicatorEnabledrelayprovider": @NO,
                @"__relay_internal__pv__PolarisReelsRecoDebugOverlayEnabledrelayprovider": @NO,
                @"__relay_internal__pv__PolarisShortDramaEnabledrelayprovider": @NO,
                @"__relay_internal__pv__PolarisSuggestedUserFeedUnitCardsEnabledrelayprovider": @NO,
                @"__relay_internal__pv__PolarisThreadsStyleCommentsEnabledrelayprovider": @NO
            };
            NSInteger gqlCode = 0;
            NSDictionary *gql = OIFGraphQLQuery(@"PolarisFeedTimelineRootV2Query", @"29827794186910521", vars, &gqlCode);
            if (gql) {
                BOOL hasNext = NO;
                NSArray<NSDictionary *> *gqlItems = OIFWebFeedItemsFromObject(gql, &endCursor, &hasNext);
                if (gqlItems.count) {
                    items = OIFOptimizeFeedItemsForIPad2(gqlItems, @"feed");
                    srcTag = @"gql_fast";
                }
            }
        }

        // 2) Fallback: gzipped HTML home page (also refreshes fb_dtsg/lsd tokens)
        if (!items.count) {
            NSData *html = OIFDownloadWebFeedHome(&err);
            NSUInteger docs = 0;
            items = html ? OIFOptimizeFeedItemsForIPad2(OIFWebFeedItemsFromHTML(html, &docs), @"feed") : @[];
            endCursor = OIFLastWebFeedCursor();
            WebLog(@"NativeFeed: html=%lu docs=%lu items=%lu ms=%.0f err=%@",
                   (unsigned long)html.length, (unsigned long)docs, (unsigned long)items.count,
                   (CFAbsoluteTimeGetCurrent() - t0) * 1000.0, err.localizedDescription);
        } else {
            WebLog(@"NativeFeed: fast GQL items=%lu cursorLen=%lu ms=%.0f",
                   (unsigned long)items.count, (unsigned long)endCursor.length,
                   (CFAbsoluteTimeGetCurrent() - t0) * 1000.0);
        }

        atomic_store(&gNativeFeedInFlight, 0);

        if (!items.count) {
            NSError *failErr = err ?: [NSError errorWithDomain:@"OldInstaFix.WebFeed" code:10
                                                      userInfo:@{NSLocalizedDescriptionKey: @"Не удалось загрузить ленту"}];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (originalMainFeedFailure) {
                    originalMainFeedFailure(networkSource,
                                            sel_registerName("handleFailureResponse:responseDict:requestConfig:error:"),
                                            nil, nil, requestConfig, failErr);
                }
            });
            return;
        }

        OIFSaveMainFeedCache(items, endCursor);
        OIFDeliverFeedItemsToMain(networkSource, requestConfig, items, endCursor, srcTag);
    });
}

static void HookedMainFeedSuccess(id self, SEL cmd, id response, id requestConfig) {
    BOOL isDict = [response isKindOfClass:[NSDictionary class]];
    NSArray *feedItems = isDict ? response[@"feed_items"] : nil;
    NSArray *items = isDict ? response[@"items"] : nil;
    NSString *status = isDict ? [response[@"status"] description] : @"<non-dict>";
    WebLog(@"MainFeedSuccess: status=%@ feed_items=%lu items=%lu",
           status, (unsigned long)([feedItems isKindOfClass:[NSArray class]] ? feedItems.count : 0),
           (unsigned long)([items isKindOfClass:[NSArray class]] ? items.count : 0));
    if (isDict && (![status isEqualToString:@"ok"] || (!feedItems.count && !items.count))) {
        InjectWebFeedIntoMain(self, requestConfig);
        return;
    }
    originalMainFeedSuccess(self, cmd, response, requestConfig);
}

static void HookedMainFeedFailure(id self, SEL cmd, id response, id responseDict, id requestConfig, id error) {
    WebLog(@"MainFeedFailure: dictKeys=%@ err=%@",
           [responseDict isKindOfClass:[NSDictionary class]] ? [responseDict allKeys] : @"nil",
           [error respondsToSelector:@selector(localizedDescription)] ? [error localizedDescription] : error);
    InjectWebFeedIntoMain(self, requestConfig);
}




static void (*origSetImageSpecifier)(id, SEL, id) = NULL;
static const void *kOIFImageURLKey = &kOIFImageURLKey;
static NSCache *gOIFImageCache = nil;
static NSURLSession *gOIFImageSession = nil;
static _Atomic(int) gOIFImgLogCount = 0;

static NSURL *ExtractURLFromSpecifierDepth(id spec, int depth) {
    if (!spec || depth > 3) return nil;
    if ([spec isKindOfClass:[NSURL class]]) return (NSURL *)spec;
    if ([spec isKindOfClass:[NSString class]] && [(NSString *)spec length]) {
        return [NSURL URLWithString:(NSString *)spec];
    }
    for (NSString *selName in @[@"url", @"URL", @"imageURL", @"photoImageURL", @"originalURL"]) {
        SEL sel = sel_registerName(selName.UTF8String);
        if ([spec respondsToSelector:sel]) {
            id val = ((id (*)(id, SEL))objc_msgSend)(spec, sel);
            if (val && val != spec) {
                NSURL *u = ExtractURLFromSpecifierDepth(val, depth + 1);
                if (u) return u;
            }
        }
    }
    return nil;
}

static NSURL *ExtractURLFromSpecifier(id spec) {
    return ExtractURLFromSpecifierDepth(spec, 0);
}

static UIImage *OIFRenderCrispAvatar(UIImage *img, CGSize ptSize) {
    if (!img || !img.CGImage || ptSize.width < 12.0f || ptSize.height < 12.0f) return nil;
    CGFloat scale = 2.0f;
    size_t pw = (size_t)lrintf(ptSize.width * scale);
    size_t ph = (size_t)lrintf(ptSize.height * scale);
    if (pw == 0 || ph == 0) return nil;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    if (!cs) return nil;
    CGContextRef ctx = CGBitmapContextCreate(NULL, pw, ph, 8, pw * 4, cs,
                                             kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(cs);
    if (!ctx) return nil;
    CGContextSetAllowsAntialiasing(ctx, true);
    CGContextSetShouldAntialias(ctx, true);
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGRect rect = CGRectMake(0, 0, (CGFloat)pw, (CGFloat)ph);
    CGContextAddEllipseInRect(ctx, rect);
    CGContextClip(ctx);
    CGImageRef cg = img.CGImage;
    CGFloat iw = (CGFloat)CGImageGetWidth(cg);
    CGFloat ih = (CGFloat)CGImageGetHeight(cg);
    if (iw > 0 && ih > 0) {
        CGFloat s = MAX((CGFloat)pw / iw, (CGFloat)ph / ih);
        CGFloat dw = iw * s;
        CGFloat dh = ih * s;
        CGContextDrawImage(ctx, CGRectMake(((CGFloat)pw - dw) * 0.5f, ((CGFloat)ph - dh) * 0.5f, dw, dh), cg);
    }
    CGImageRef outCG = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (!outCG) return nil;
    UIImage *res = [UIImage imageWithCGImage:outCG scale:scale orientation:UIImageOrientationUp];
    CGImageRelease(outCG);
    return res;
}

static UIImage *ApplyImageProcessor(id imageView, UIImage *img) {
    if (!imageView || !img) return img;
    id proc = [imageView respondsToSelector:sel_registerName("imageProcessor")] ?
        ((id (*)(id, SEL))objc_msgSend)(imageView, sel_registerName("imageProcessor")) : nil;
    if (!proc) return img;
    if ([imageView isKindOfClass:[UIView class]]) {
        CGSize sz = ((UIView *)imageView).bounds.size;
        NSString *pCls = NSStringFromClass([proc class]) ?: @"";
        BOOL isRound = ([pCls rangeOfString:@"Round" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                        [pCls rangeOfString:@"Circle" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                        [pCls rangeOfString:@"Profile" options:NSCaseInsensitiveSearch].location != NSNotFound);
        if (isRound && sz.width >= 16.0f && sz.width <= 96.0f && fabs(sz.width - sz.height) <= 4.0f) {
            UIImage *crisp = OIFRenderCrispAvatar(img, sz);
            if (crisp) return crisp;
        }
    }
    for (NSString *selName in @[@"processedImageFromDecodedImage:", @"processedImageFromImage:"]) {
        SEL sel = sel_registerName(selName.UTF8String);
        if ([proc respondsToSelector:sel]) {
            UIImage *out = ((UIImage *(*)(id, SEL, id))objc_msgSend)(proc, sel, img);
            if ([out isKindOfClass:[UIImage class]]) return out;
        }
    }
    return img;
}

@protocol OIFWebPDemuxerProto <NSObject>
- (instancetype)initWithData:(NSData *)data;
@end
@protocol OIFWebPFrameInfoProto <NSObject>
- (instancetype)initWithFrameRect:(CGRect)rect disposeToBackground:(BOOL)dispose blendWithPreviousFrame:(BOOL)blend hasAlpha:(BOOL)hasAlpha;
@end
@protocol OIFWebPDataSourceProto <NSObject>
- (instancetype)initWithWebPDemuxer:(id)demuxer frameInfo:(NSArray *)frameInfo;
- (UIImage *)imageAtIndex:(NSUInteger)index;
@end

static UIImage *DecodeWebPImage(NSData *data) {
    if (data.length < 30) return nil;
    const uint8_t *b = (const uint8_t *)data.bytes;
    if (memcmp(b, "RIFF", 4) != 0 || memcmp(b + 8, "WEBP", 4) != 0) return nil;
    uint32_t w = 0, h = 0;
    if (memcmp(b + 12, "VP8 ", 4) == 0 && b[23] == 0x9d && b[24] == 0x01 && b[25] == 0x2a) {
        w = ((uint32_t)b[26] | ((uint32_t)b[27] << 8)) & 0x3FFF;
        h = ((uint32_t)b[28] | ((uint32_t)b[29] << 8)) & 0x3FFF;
    } else if (memcmp(b + 12, "VP8L", 4) == 0 && b[20] == 0x2f) {
        uint32_t bits = (uint32_t)b[21] | ((uint32_t)b[22] << 8) | ((uint32_t)b[23] << 16) | ((uint32_t)b[24] << 24);
        w = (bits & 0x3FFF) + 1;
        h = ((bits >> 14) & 0x3FFF) + 1;
    } else if (memcmp(b + 12, "VP8X", 4) == 0) {
        w = 1 + ((uint32_t)b[24] | ((uint32_t)b[25] << 8) | ((uint32_t)b[26] << 16));
        h = 1 + ((uint32_t)b[27] | ((uint32_t)b[28] << 8) | ((uint32_t)b[29] << 16));
    }
    if (w == 0 || h == 0 || w > 4096 || h > 4096) return nil;
    Class demuxCls = objc_getClass("FLAnimatedWebPDemuxer");
    Class infoCls = objc_getClass("FLAnimatedWebPFrameInfo");
    Class dsCls = objc_getClass("FLAnimatedWebPDataSource");
    if (!demuxCls || !infoCls || !dsCls) return nil;
    @try {
        id demux = [(id<OIFWebPDemuxerProto>)[demuxCls alloc] initWithData:data];
        if (!demux) return nil;
        id fi = [(id<OIFWebPFrameInfoProto>)[infoCls alloc] initWithFrameRect:CGRectMake(0, 0, (CGFloat)w, (CGFloat)h)
                                                          disposeToBackground:NO
                                                       blendWithPreviousFrame:NO
                                                                     hasAlpha:YES];
        if (!fi) return nil;
        id ds = [(id<OIFWebPDataSourceProto>)[dsCls alloc] initWithWebPDemuxer:demux frameInfo:@[fi]];
        UIImage *img = ds ? [(id<OIFWebPDataSourceProto>)ds imageAtIndex:0] : nil;
        return [img isKindOfClass:[UIImage class]] ? img : nil;
    } @catch (NSException *ex) {
        WebLog(@"IMG_WEBP_ERR %@", ex.reason ?: ex.name);
        return nil;
    }
}

static _Atomic(int) gOIFDelLogCount = 0;

static void NotifyRemoteImageDelegate(id imageView, unsigned int source) {
    if (!imageView) return;
    SEL delSel = sel_registerName("delegate");
    if (![imageView respondsToSelector:delSel]) return;
    id del = ((id (*)(id, SEL))objc_msgSend)(imageView, delSel);
    SEL didLoadSel = sel_registerName("remoteImageView:didLoadImageFromSource:networkRequestSummary:");
    if (del && [del respondsToSelector:didLoadSel]) {
        int k = atomic_fetch_add(&gOIFDelLogCount, 1);
        if (k < 10) {
            WebLog(@"IMG_DEL cls=%@ src=%u", NSStringFromClass([del class]), source);
        }
        @try {
            ((void (*)(id, SEL, id, unsigned int, id))objc_msgSend)(del, didLoadSel, imageView, source, nil);
        } @catch (NSException *ex) {
            WebLog(@"IMG_DEL_ERR cls=%@ ex=%@", NSStringFromClass([del class]), ex.reason ?: ex.name);
        }
    }
}

static const void *kOIFImageTaskKey = &kOIFImageTaskKey;

static void OIFEnsureImageCacheAndSession(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gOIFImageCache = [[NSCache alloc] init];
        gOIFImageCache.countLimit = 60;
        gOIFImageCache.totalCostLimit = 28 * 1024 * 1024;
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 15.0;
        cfg.timeoutIntervalForResource = 30.0;
        cfg.HTTPMaximumConnectionsPerHost = 6;
        cfg.HTTPAdditionalHeaders = @{
            @"User-Agent": kWebUA,
            @"Accept": @"image/jpeg,image/png,image/webp,*/*"
        };
        gOIFImageSession = [NSURLSession sessionWithConfiguration:cfg];
    });
}

UIImage *OIFCachedImageForURL(NSString *urlStr) {
    if (!urlStr.length) return nil;
    OIFEnsureImageCacheAndSession();
    return [gOIFImageCache objectForKey:urlStr];
}

static UIImage *OIFPredecodeImageBG(UIImage *img) {
    if (!img) return nil;
    CGImageRef cg = img.CGImage;
    if (!cg) return img;
    size_t srcW = CGImageGetWidth(cg);
    size_t srcH = CGImageGetHeight(cg);
    if (srcW == 0 || srcH == 0) return img;
    size_t w = srcW, h = srcH;
    size_t maxDim = 960;
    if (w > maxDim || h > maxDim) {
        if (w >= h) { h = MAX((size_t)1, (h * maxDim) / w); w = maxDim; }
        else { w = MAX((size_t)1, (w * maxDim) / h); h = maxDim; }
    }
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    if (!cs) return img;
    CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, w * 4, cs,
                                             kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(cs);
    if (!ctx) return img;
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), cg);
    CGImageRef decoded = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (!decoded) return img;
    UIImage *out = [UIImage imageWithCGImage:decoded scale:img.scale orientation:img.imageOrientation];
    CGImageRelease(decoded);
    return out ?: img;
}

static void OIFApplyCrispLayerFilterIfAvatar(id viewObj) {
    if ([viewObj isKindOfClass:[UIView class]]) {
        CGSize sz = ((UIView *)viewObj).bounds.size;
        if (sz.width > 0 && sz.width <= 120.0f && sz.height > 0 && sz.height <= 120.0f) {
            ((UIView *)viewObj).layer.minificationFilter = @"trilinear";
            ((UIView *)viewObj).layer.minificationFilterBias = -0.25f;
        }
    }
}

static void OIFStartRemoteImageFetch(id targetView, NSURL *url, NSString *urlStr, int attempt) {
    if (!targetView || !url || !urlStr.length) return;
    __weak id weakSelf = targetView;
    NSURLSessionDataTask *task = [gOIFImageSession dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err && err.code == NSURLErrorCancelled) return;
        NSInteger status = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)resp).statusCode : 200;
        int n = atomic_fetch_add(&gOIFImgLogCount, 1);
        if (err || status != 200 || data.length == 0) {
            if (attempt < 2) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    id strongSelf = weakSelf;
                    if (!strongSelf) return;
                    NSString *cur = objc_getAssociatedObject(strongSelf, kOIFImageURLKey);
                    if ([cur isEqualToString:urlStr]) {
                        OIFStartRemoteImageFetch(strongSelf, url, urlStr, attempt + 1);
                    }
                });
                return;
            }
            WebLog(@"IMG_FAIL http=%ld err=%@ url=%@", (long)status, err.localizedDescription, urlStr);
            return;
        }
        UIImage *img = [UIImage imageWithData:data];
        if (!img) {
            img = DecodeWebPImage(data);
            if (img && n < 15) WebLog(@"IMG_WEBP_OK len=%lu size=%.0fx%.0f", (unsigned long)data.length, img.size.width, img.size.height);
        }
        if (!img) {
            WebLog(@"IMG_DECODE_FAIL len=%lu url=%@", (unsigned long)data.length, urlStr);
            return;
        }
        img = OIFPredecodeImageBG(img);
        NSUInteger imgCost = (NSUInteger)(img.size.width * img.scale * img.size.height * img.scale * 4.0);
        [gOIFImageCache setObject:img forKey:urlStr cost:(imgCost ?: 262144)];
        if (n < 10) WebLog(@"IMG_OK len=%lu size=%.0fx%.0f", (unsigned long)data.length, img.size.width, img.size.height);
        dispatch_async(dispatch_get_main_queue(), ^{
            id strongSelf = weakSelf;
            if (!strongSelf) return;
            NSString *cur = objc_getAssociatedObject(strongSelf, kOIFImageURLKey);
            if ([cur isEqualToString:urlStr]) {
                OIFApplyCrispLayerFilterIfAvatar(strongSelf);
                ((void (*)(id, SEL, id))objc_msgSend)(strongSelf, @selector(setImage:), ApplyImageProcessor(strongSelf, img));
                NotifyRemoteImageDelegate(strongSelf, 3u);
            }
        });
    }];
    objc_setAssociatedObject(targetView, kOIFImageTaskKey, task, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [task resume];
}

static void (*origSetImageURL)(id, SEL, id) = NULL;
static void (*origSetImageURLModule)(id, SEL, id, id) = NULL;
static void (*origIGImgViewSetSpec)(id, SEL, id) = NULL;

static void OIFLoadImageURLIntoView(id self, NSURL *url) {
    NSURLSessionDataTask *prevTask = objc_getAssociatedObject(self, kOIFImageTaskKey);
    if (prevTask) {
        [prevTask cancel];
        objc_setAssociatedObject(self, kOIFImageTaskKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    NSString *urlStr = [url isKindOfClass:[NSURL class]] ? url.absoluteString :
                       ([url isKindOfClass:[NSString class]] ? (NSString *)url : nil);
    NSURL *realURL = [url isKindOfClass:[NSURL class]] ? url :
                     (urlStr.length ? [NSURL URLWithString:urlStr] : nil);
    objc_setAssociatedObject(self, kOIFImageURLKey, urlStr, OBJC_ASSOCIATION_COPY_NONATOMIC);
    if (!realURL || !urlStr.length) return;

    if ([self respondsToSelector:sel_registerName("cancelImageLoad")]) {
        ((void (*)(id, SEL))objc_msgSend)(self, sel_registerName("cancelImageLoad"));
    }

    OIFEnsureImageCacheAndSession();

    UIImage *cached = [gOIFImageCache objectForKey:urlStr];
    if (cached) {
        OIFApplyCrispLayerFilterIfAvatar(self);
        ((void (*)(id, SEL, id))objc_msgSend)(self, @selector(setImage:), ApplyImageProcessor(self, cached));
        __weak id weakCachedSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            id strongSelf = weakCachedSelf;
            if (!strongSelf) return;
            NSString *cur = objc_getAssociatedObject(strongSelf, kOIFImageURLKey);
            if ([cur isEqualToString:urlStr]) {
                NotifyRemoteImageDelegate(strongSelf, 1u);
            }
        });
        return;
    }

    OIFStartRemoteImageFetch(self, realURL, urlStr, 0);
}

static void HookedSetImageSpecifier(id self, SEL _cmd, id spec) {
    if (origSetImageSpecifier) {
        origSetImageSpecifier(self, _cmd, spec);
    }
    OIFLoadImageURLIntoView(self, ExtractURLFromSpecifier(spec));
}

static void HookedIGImgViewSetSpec(id self, SEL _cmd, id spec) {
    if (origIGImgViewSetSpec) {
        origIGImgViewSetSpec(self, _cmd, spec);
    }
    OIFLoadImageURLIntoView(self, ExtractURLFromSpecifier(spec));
}

static void HookedSetImageURL(id self, SEL _cmd, id url) {
    if (origSetImageURL) {
        origSetImageURL(self, _cmd, url);
    }
    OIFLoadImageURLIntoView(self, url);
}

static void HookedSetImageURLModule(id self, SEL _cmd, id url, id mod) {
    if (origSetImageURLModule) {
        origSetImageURLModule(self, _cmd, url, mod);
    }
    OIFLoadImageURLIntoView(self, url);
}

static id (*origIGPhotoTypedURLForWidth)(id, SEL, CGFloat) = NULL;
static id (*origIGPhotoURLForWidth)(id, SEL, CGFloat) = NULL;

static id OIFBestFallbackImageURLForPhoto(id photo) {
    if (!photo) return nil;
    NSArray *arr = nil;
    Ivar ivProc = class_getInstanceVariable([photo class], "_processedImageVersions");
    if (ivProc) {
        id v = object_getIvar(photo, ivProc);
        if ([v isKindOfClass:[NSArray class]] && [(NSArray *)v count] > 0) arr = (NSArray *)v;
    }
    if (!arr) {
        Ivar ivOrig = class_getInstanceVariable([photo class], "_originalImageVersions");
        if (ivOrig) {
            id v = object_getIvar(photo, ivOrig);
            if ([v isKindOfClass:[NSArray class]] && [(NSArray *)v count] > 0) arr = (NSArray *)v;
        }
    }
    if (!arr && [photo respondsToSelector:sel_registerName("ascendingSizeImageURLs")]) {
        id v = ((id (*)(id, SEL))objc_msgSend)(photo, sel_registerName("ascendingSizeImageURLs"));
        if ([v isKindOfClass:[NSArray class]] && [(NSArray *)v count] > 0) arr = (NSArray *)v;
    }
    return arr.count > 0 ? arr.lastObject : nil;
}

static id HookedIGPhotoTypedURLForWidth(id self, SEL _cmd, CGFloat width) {
    id res = origIGPhotoTypedURLForWidth ? origIGPhotoTypedURLForWidth(self, _cmd, width) : nil;
    if (res) return res;
    return OIFBestFallbackImageURLForPhoto(self);
}

static id HookedIGPhotoURLForWidth(id self, SEL _cmd, CGFloat width) {
    id res = origIGPhotoURLForWidth ? origIGPhotoURLForWidth(self, _cmd, width) : nil;
    if (res) return res;
    id typed = OIFBestFallbackImageURLForPhoto(self);
    return ExtractURLFromSpecifier(typed);
}

static void InstallIGPhotoFallbackHook(void) {
    Class cls = objc_getClass("IGPhoto");
    if (!cls) return;
    Method mTyped = class_getInstanceMethod(cls, sel_registerName("imageTypedURLForWidth:"));
    if (mTyped) {
        origIGPhotoTypedURLForWidth = (id (*)(id, SEL, CGFloat))method_setImplementation(mTyped, (IMP)HookedIGPhotoTypedURLForWidth);
    }
    Method mURL = class_getInstanceMethod(cls, sel_registerName("imageURLForWidth:"));
    if (mURL) {
        origIGPhotoURLForWidth = (id (*)(id, SEL, CGFloat))method_setImplementation(mURL, (IMP)HookedIGPhotoURLForWidth);
    }
}

static void InstallRemoteImageHook(void) {
    Class cls = objc_getClass("IGRemoteImageView");
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel_registerName("setImageSpecifier:"));
    if (m) origSetImageSpecifier = (void (*)(id, SEL, id))method_setImplementation(m, (IMP)HookedSetImageSpecifier);

    Method mURL = class_getInstanceMethod(cls, sel_registerName("setImageURL:"));
    if (mURL) origSetImageURL = (void (*)(id, SEL, id))method_setImplementation(mURL, (IMP)HookedSetImageURL);

    Method mURLMod = class_getInstanceMethod(cls, sel_registerName("setImageURL:module:"));
    if (mURLMod) origSetImageURLModule = (void (*)(id, SEL, id, id))method_setImplementation(mURLMod, (IMP)HookedSetImageURLModule);

    Class imgCls = objc_getClass("IGImageView");
    if (imgCls && imgCls != cls) {
        Method m2 = class_getInstanceMethod(imgCls, sel_registerName("setImageSpecifier:"));
        if (m2 && m2 != m) {
            origIGImgViewSetSpec = (void (*)(id, SEL, id))method_setImplementation(m2, (IMP)HookedIGImgViewSetSpec);
        }
    }

    Method mPrim = class_getInstanceMethod(cls, sel_registerName("setPrimaryImageSpecifier:secondaryImageSpecifier:"));
    if (mPrim) {
        static void (*origSetPrimSec)(id, SEL, id, id) = NULL;
        origSetPrimSec = (void (*)(id, SEL, id, id))method_getImplementation(mPrim);
        IMP impPrim = imp_implementationWithBlock(^(id selfObj, id prim, id sec) {
            if (origSetPrimSec) origSetPrimSec(selfObj, sel_registerName("setPrimaryImageSpecifier:secondaryImageSpecifier:"), prim, sec);
            NSURL *u = ExtractURLFromSpecifier(prim) ?: ExtractURLFromSpecifier(sec);
            if (u) OIFLoadImageURLIntoView(selfObj, u);
        });
        method_setImplementation(mPrim, impPrim);
    }

    Class remoteCls = objc_getClass("IGRemoteImageView");
    __block id (^resolveRemoteIV)(id, int) = nil;
    __weak __block id (^weakResolve)(id, int) = nil;
    resolveRemoteIV = ^id(id obj, int depth) {
        if (!obj || depth > 4) return nil;
        if (remoteCls && [obj isKindOfClass:remoteCls]) return obj;
        for (NSString *selName in @[@"photoImageView", @"imageView"]) {
            SEL s1 = sel_registerName(selName.UTF8String);
            if ([obj respondsToSelector:s1]) {
                id v = ((id (*)(id, SEL))objc_msgSend)(obj, s1);
                if (v && v != obj) {
                    id found = weakResolve ? weakResolve(v, depth + 1) : nil;
                    if (found) return found;
                }
            }
        }
        if ([obj isKindOfClass:[UIView class]]) {
            for (UIView *sub in ((UIView *)obj).subviews) {
                id found = weakResolve ? weakResolve(sub, depth + 1) : nil;
                if (found) return found;
            }
        }
        return nil;
    };
    weakResolve = resolveRemoteIV;

    void (^hookURLSettersOnClass)(Class) = ^(Class targetCls) {
        if (!targetCls) return;
        Method m1 = class_getInstanceMethod(targetCls, sel_registerName("setImageURL:"));
        if (m1) {
            IMP orig1 = method_getImplementation(m1);
            IMP imp1 = imp_implementationWithBlock(^(id selfObj, id urlObj) {
                ((void (*)(id, SEL, id))orig1)(selfObj, sel_registerName("setImageURL:"), urlObj);
                NSURL *u = ExtractURLFromSpecifier(urlObj);
                if (!u) return;
                id rv = resolveRemoteIV(selfObj, 0);
                if (rv) OIFLoadImageURLIntoView(rv, u);
            });
            method_setImplementation(m1, imp1);
        }
        Method m2 = class_getInstanceMethod(targetCls, sel_registerName("setImageURL:module:"));
        if (m2) {
            IMP orig2 = method_getImplementation(m2);
            IMP imp2 = imp_implementationWithBlock(^(id selfObj, id urlObj, id mod) {
                ((void (*)(id, SEL, id, id))orig2)(selfObj, sel_registerName("setImageURL:module:"), urlObj, mod);
                NSURL *u = ExtractURLFromSpecifier(urlObj);
                if (!u) return;
                id rv = resolveRemoteIV(selfObj, 0);
                if (rv) OIFLoadImageURLIntoView(rv, u);
            });
            method_setImplementation(m2, imp2);
        }
    };

    InstallIGPhotoFallbackHook();
    Class progCls = objc_getClass("IGImageProgressView");
    hookURLSettersOnClass(progCls);
    hookURLSettersOnClass(objc_getClass("IGFeedPhotoView"));

    if (progCls) {
        id (^getTargetIV)(id) = ^id(id selfObj) {
            return resolveRemoteIV(selfObj, 0);
        };

        Method mp = class_getInstanceMethod(progCls, sel_registerName("setImageSpecifier:"));
        if (mp) {
            static void (*origProgSetSpec)(id, SEL, id) = NULL;
            origProgSetSpec = (void (*)(id, SEL, id))method_getImplementation(mp);
            IMP imp = imp_implementationWithBlock(^(id selfObj, id spec) {
                if (origProgSetSpec) origProgSetSpec(selfObj, sel_registerName("setImageSpecifier:"), spec);
                NSURL *u = ExtractURLFromSpecifier(spec);
                if (!u) return;
                id pv = getTargetIV(selfObj);
                if (pv) OIFLoadImageURLIntoView(pv, u);
            });
            method_setImplementation(mp, imp);
        }

        Method mp2 = class_getInstanceMethod(progCls, sel_registerName("setPrimaryImageSpecifier:secondaryImageSpecifier:"));
        if (mp2) {
            static void (*origProgPrimSec)(id, SEL, id, id) = NULL;
            origProgPrimSec = (void (*)(id, SEL, id, id))method_getImplementation(mp2);
            IMP imp2 = imp_implementationWithBlock(^(id selfObj, id prim, id sec) {
                if (origProgPrimSec) origProgPrimSec(selfObj, sel_registerName("setPrimaryImageSpecifier:secondaryImageSpecifier:"), prim, sec);
                NSURL *u = ExtractURLFromSpecifier(prim) ?: ExtractURLFromSpecifier(sec);
                if (!u) return;
                id pv = getTargetIV(selfObj);
                if (pv) OIFLoadImageURLIntoView(pv, u);
            });
            method_setImplementation(mp2, imp2);
        }
    }
    [[NSNotificationCenter defaultCenter] addObserverForName:@"OIFPreloadImageURLNotification" object:nil queue:nil usingBlock:^(NSNotification *n) {
        NSString *urlStr = [n.object isKindOfClass:[NSString class]] ? n.object : nil;
        if (!urlStr.length || !gOIFImageCache || !gOIFImageSession) return;
        if ([gOIFImageCache objectForKey:urlStr]) return;
        NSURL *u = [NSURL URLWithString:urlStr];
        if (!u) return;
        [[gOIFImageSession dataTaskWithURL:u completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            (void)resp;
            if (err || !data.length) return;
            UIImage *img = [UIImage imageWithData:data] ?: DecodeWebPImage(data);
            if (!img) return;
            img = OIFPredecodeImageBG(img);
            NSUInteger cost = (NSUInteger)(img.size.width * img.scale * img.size.height * img.scale * 4.0);
            [gOIFImageCache setObject:img forKey:urlStr cost:(cost ?: 262144)];
        }] resume];
    }];
    WebLog(@"IMG_HOOK installed on IGRemoteImageView");
}

// === Anti-Logout Shield ===
static void HookedHandleLoginRequired(id self, SEL cmd, id userInfo, id cookieVal, id userToLogout) {
    (void)cmd; (void)cookieVal; (void)userToLogout;
    NSArray *keys = [userInfo isKindOfClass:[NSDictionary class]] ? [(NSDictionary *)userInfo allKeys] : nil;
    WebLog(@"ANTI_LOGOUT blocked %@ handleLoginRequired keys=%@", NSStringFromClass([self class]), keys);
}

static void HookedForceLogOut(id self, SEL cmd, id user, id cookieVal, id userInfo) {
    (void)cmd; (void)user; (void)cookieVal;
    NSArray *keys = [userInfo isKindOfClass:[NSDictionary class]] ? [(NSDictionary *)userInfo allKeys] : nil;
    WebLog(@"ANTI_LOGOUT blocked %@ forceLogOutUser keys=%@", NSStringFromClass([self class]), keys);
}

static void HookedForcedLogUserOut(id self, SEL cmd, id user, id title, id body, id completion) {
    (void)cmd; (void)user; (void)body; (void)completion;
    WebLog(@"ANTI_LOGOUT blocked %@ _logUserOut title=%@", NSStringFromClass([self class]), title);
}

// === Tap & Network Probes ===
static void (*origTextCellDidTap)(id, SEL, id, id, id, id) = NULL;
static void (*origDidTapMore)(id, SEL, id, id) = NULL;
static void (*origDidTapExpand)(id, SEL, id, id) = NULL;
static void (*origDidTapComment)(id, SEL, id) = NULL;
static void (*origDidTapLike)(id, SEL, id) = NULL;
static void (*origFeedDidSelect)(id, SEL, int) = NULL;
static id (*origNetStartRequest)(id, SEL, id, id, id, id, id, id, id, id, id, id, id) = NULL;
static _Atomic(int) gNetLogCount = 0;

static void HookedTextCellDidTap(id self, SEL cmd, id cell, id ctv, id str, id url) {
    WebLog(@"TAP_PROBE TextLinkHandler str=%@ url=%@", str, url);
    if (origTextCellDidTap) origTextCellDidTap(self, cmd, cell, ctv, str, url);
}
static void HookedDidTapMore(id self, SEL cmd, id handler, id cell) {
    WebLog(@"TAP_PROBE SectionCtrl didTapOnMore cell=%@", cell ? NSStringFromClass([cell class]) : @"nil");
    if (origDidTapMore) origDidTapMore(self, cmd, handler, cell);
}
static void HookedDidTapExpand(id self, SEL cmd, id handler, id cell) {
    WebLog(@"TAP_PROBE SectionCtrl didTapExpand cell=%@", cell ? NSStringFromClass([cell class]) : @"nil");
    if (origDidTapExpand) origDidTapExpand(self, cmd, handler, cell);
}
static void HookedDidTapComment(id self, SEL cmd, id cell) {
    WebLog(@"TAP_PROBE SectionCtrl didTapComment");
    if (origDidTapComment) origDidTapComment(self, cmd, cell);
}
static void HookedDidTapLike(id self, SEL cmd, id cell) {
    WebLog(@"TAP_PROBE SectionCtrl didTapLike");
    if (origDidTapLike) origDidTapLike(self, cmd, cell);
}
static void HookedFeedDidSelect(id self, SEL cmd, int idx) {
    WebLog(@"TAP_PROBE SectionCtrl didSelectItemAtIndex=%d", idx);
    if (origFeedDidSelect) origFeedDidSelect(self, cmd, idx);
}

@protocol OIFCancelableBridgeTask <NSObject>
- (void)cancel;
- (int64_t)bridgeExpectedBytes;
- (int64_t)bridgeReceivedBytes;
@end

@interface OIFDummyRequestToken : NSObject
@property (nonatomic, weak) NSURLSessionTask *oifTask;
@property (nonatomic, weak) id<OIFCancelableBridgeTask> bridgeTask;
- (void)cancel;
- (NSUInteger)behavior;
- (void)setBehavior:(NSUInteger)behavior;
- (NSUInteger)requestType;
- (void)elevatePrivileges;
- (void)flushStream;
- (void)closeStream;
- (int64_t)totalBytesExpectedToSend;
- (int64_t)totalBytesSent;
- (int64_t)totalBytesExpectedToDownload;
- (int64_t)totalBytesDownloaded;
- (double)downloadProgress;
- (double)uploadProgress;
@end
@implementation OIFDummyRequestToken
- (void)cancel {
    [self.bridgeTask cancel];
    [self.oifTask cancel];
}
- (NSUInteger)behavior { return 0; }
- (void)setBehavior:(NSUInteger)behavior { (void)behavior; }
- (NSUInteger)requestType { return 0; }
- (void)elevatePrivileges {
    NSURLSessionTask *t = self.oifTask;
    if (t) t.priority = NSURLSessionTaskPriorityHigh;
}
- (void)flushStream {}
- (void)closeStream {}
- (int64_t)totalBytesExpectedToSend {
    int64_t n = self.oifTask.countOfBytesExpectedToSend;
    return n > 0 ? n : 0;
}
- (int64_t)totalBytesSent {
    return self.oifTask.countOfBytesSent;
}
- (int64_t)totalBytesExpectedToDownload {
    id<OIFCancelableBridgeTask> bt = self.bridgeTask;
    return bt ? [bt bridgeExpectedBytes] : 0;
}
- (int64_t)totalBytesDownloaded {
    id<OIFCancelableBridgeTask> bt = self.bridgeTask;
    return bt ? [bt bridgeReceivedBytes] : 0;
}
- (double)downloadProgress {
    int64_t exp = [self totalBytesExpectedToDownload];
    int64_t got = [self totalBytesDownloaded];
    if (exp > 0 && got >= 0) return MIN(1.0, (double)got / (double)exp);
    return 0.0;
}
- (double)uploadProgress {
    int64_t expected = [self totalBytesExpectedToSend];
    if (expected <= 0) return 0.0;
    return MIN(1.0, (double)[self totalBytesSent] / (double)expected);
}
- (NSMethodSignature *)methodSignatureForSelector:(SEL)aSelector {
    NSMethodSignature *sig = [super methodSignatureForSelector:aSelector];
    if (sig) return sig;
    const char *name = sel_getName(aSelector);
    NSMutableString *types = [NSMutableString stringWithString:@"@@:"];
    if (name) {
        for (const char *p = name; *p; p++) {
            if (*p == ':') [types appendString:@"@"];
        }
    }
    return [NSMethodSignature signatureWithObjCTypes:types.UTF8String];
}
- (void)forwardInvocation:(NSInvocation *)anInvocation {
    void *zero = NULL;
    if (anInvocation.methodSignature.methodReturnLength > 0 &&
        anInvocation.methodSignature.methodReturnLength <= sizeof(zero)) {
        [anInvocation setReturnValue:&zero];
    }
}
@end

static void OIFCollectExploreMedias(id obj, NSMutableArray *outMedias, NSMutableSet *seen, int depth) {
    if (!obj || depth > 14 || outMedias.count >= 36) return;
    if ([obj isKindOfClass:[NSArray class]]) {
        for (id v in (NSArray *)obj) {
            OIFCollectExploreMedias(v, outMedias, seen, depth + 1);
            if (outMedias.count >= 36) break;
        }
    } else if ([obj isKindOfClass:[NSDictionary class]]) {
        NSDictionary *d = (NSDictionary *)obj;
        id m = d[@"media"];
        if ([m isKindOfClass:[NSDictionary class]]) {
            NSString *pk = [m[@"pk"] description] ?: [m[@"id"] description];
            if (pk.length && ![seen containsObject:pk]) {
                [seen addObject:pk];
                NSDictionary *norm = OIFNormalizeMediaForV75(m);
                if ([norm isKindOfClass:[NSDictionary class]]) {
                    [outMedias addObject:OIFOptimizeMediaForIPad2(m, norm, @"explore")];
                }
            }
            return;
        }
        for (id v in [d objectEnumerator]) {
            OIFCollectExploreMedias(v, outMedias, seen, depth + 1);
            if (outMedias.count >= 36) break;
        }
    }
}

static void OIFIndexCommentMediaArray(NSArray *arr, int *indexedCount, int *mciLogged);
static id OIFTryBridgeRequest(id req, id cbQ, id startH, id respH, id recvH, id succH, id failH);
static id OIFTryBridgeCDNVideo(id req, id cbQ, id startH, id respH, id recvH, id succH, id failH);
static const char *OIFBlockSignature(id block);
static _Atomic(int) gOIFCDNPassLog = 0;
static id OIFStartMediaUpload(id req, NSURL *url, unsigned int method, id cbQ, id sentH,
                              id startH, id respH, id recvH, id succH, id failH);

static BOOL OIFIsCDNMediaRequest(id req, NSURL *u, BOOL *outIsImage) {
    if (outIsImage) *outIsImage = NO;
    if (!u.host.length) return NO;
    BOOL isCDN = ([u.host rangeOfString:@"cdninstagram.com" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                  [u.host rangeOfString:@"fbcdn.net" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                  [u.host rangeOfString:@"fbsbx.com" options:NSCaseInsensitiveSearch].location != NSNotFound);
    if (!isCDN) return NO;

    NSString *pl = [u.path lowercaseString] ?: @"";
    BOOL isImg = ([pl rangeOfString:@".jpg"].location != NSNotFound ||
                  [pl rangeOfString:@".jpeg"].location != NSNotFound ||
                  [pl rangeOfString:@".webp"].location != NSNotFound ||
                  [pl rangeOfString:@".png"].location != NSNotFound ||
                  [pl rangeOfString:@".gif"].location != NSNotFound);
    if (outIsImage) *outIsImage = isImg;

    if ([pl rangeOfString:@".mp4"].location != NSNotFound ||
        [pl rangeOfString:@".m4a"].location != NSNotFound ||
        [pl rangeOfString:@".m4v"].location != NSNotFound ||
        [pl rangeOfString:@".m4s"].location != NSNotFound ||
        [pl rangeOfString:@".webm"].location != NSNotFound ||
        [pl rangeOfString:@".ts"].location != NSNotFound) {
        return YES;
    }

    SEL hdrSel = sel_registerName("allHTTPHeaderFields");
    NSDictionary *hdrs = [req respondsToSelector:hdrSel] ? ((NSDictionary *(*)(id, SEL))objc_msgSend)(req, hdrSel) : nil;
    if ([hdrs isKindOfClass:[NSDictionary class]]) {
        for (NSString *k in hdrs) {
            if ([k caseInsensitiveCompare:@"Range"] == NSOrderedSame) return YES;
        }
    }

    if (!isImg && ([pl rangeOfString:@"/o1/v/"].location != NSNotFound ||
                   [pl rangeOfString:@"/v/t2/"].location != NSNotFound ||
                   [pl rangeOfString:@"/v/t16/"].location != NSNotFound ||
                   [pl rangeOfString:@"/v/t42."].location != NSNotFound ||
                   [pl rangeOfString:@"/v/t50."].location != NSNotFound ||
                   [pl rangeOfString:@"/v/t66."].location != NSNotFound ||
                   [pl rangeOfString:@"/v/t72."].location != NSNotFound)) {
        return YES;
    }
    return NO;
}

static NSDictionary *OIFParseFormBodyToDict(NSData *bodyData) {
    if (!bodyData.length) return nil;
    NSString *s = [[NSString alloc] initWithData:bodyData encoding:NSUTF8StringEncoding];
    if (!s.length) return nil;
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (NSString *kv in [s componentsSeparatedByString:@"&"]) {
        NSRange eq = [kv rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        NSString *k = [[[kv substringToIndex:eq.location] stringByReplacingOccurrencesOfString:@"+" withString:@" "] stringByRemovingPercentEncoding] ?: @"";
        NSString *v = [[[kv substringFromIndex:NSMaxRange(eq)] stringByReplacingOccurrencesOfString:@"+" withString:@" "] stringByRemovingPercentEncoding] ?: @"";
        if (k.length) out[k] = v;
    }
    NSString *sb = [out[@"signed_body"] isKindOfClass:[NSString class]] ? out[@"signed_body"] : nil;
    if (sb.length) {
        NSRange dot = [sb rangeOfString:@"."];
        if (dot.location != NSNotFound && NSMaxRange(dot) < sb.length) {
            NSString *jsonStr = [sb substringFromIndex:NSMaxRange(dot)];
            NSData *jd = [jsonStr dataUsingEncoding:NSUTF8StringEncoding];
            id jo = jd ? [NSJSONSerialization JSONObjectWithData:jd options:0 error:nil] : nil;
            if ([jo isKindOfClass:[NSDictionary class]]) {
                [out addEntriesFromDictionary:(NSDictionary *)jo];
            }
        }
    }
    return out.count ? [out copy] : nil;
}

static NSDictionary *OIFExtractRequestParams(id req) {
    if (!req) return nil;
    NSMutableDictionary *merged = [NSMutableDictionary dictionary];
    SEL bodySel = sel_registerName("HTTPBody");
    if ([req respondsToSelector:bodySel]) {
        id bd = ((id (*)(id, SEL))objc_msgSend)(req, bodySel);
        if ([bd isKindOfClass:[NSData class]]) {
            NSDictionary *parsed = OIFParseFormBodyToDict((NSData *)bd);
            if (parsed.count) [merged addEntriesFromDictionary:parsed];
        }
    }
    SEL pbcSel = sel_registerName("postBodyContents");
    id pbc = [req respondsToSelector:pbcSel] ? ((id (*)(id, SEL))objc_msgSend)(req, pbcSel) : nil;
    NSArray *objs = pbc ? @[req, pbc] : @[req];
    for (id o in objs) {
        for (NSString *sn in @[@"rawParameters", @"parameters"]) {
            SEL s = sel_registerName(sn.UTF8String);
            if ([o respondsToSelector:s]) {
                id d = ((id (*)(id, SEL))objc_msgSend)(o, s);
                if ([d isKindOfClass:[NSDictionary class]]) {
                    [merged addEntriesFromDictionary:(NSDictionary *)d];
                }
            }
        }
    }
    NSString *sb = [merged[@"signed_body"] isKindOfClass:[NSString class]] ? merged[@"signed_body"] : nil;
    if (sb.length) {
        NSRange dot = [sb rangeOfString:@"."];
        if (dot.location != NSNotFound && NSMaxRange(dot) < sb.length) {
            NSString *jsonStr = [sb substringFromIndex:NSMaxRange(dot)];
            NSData *jd = [jsonStr dataUsingEncoding:NSUTF8StringEncoding];
            id jo = jd ? [NSJSONSerialization JSONObjectWithData:jd options:0 error:nil] : nil;
            if ([jo isKindOfClass:[NSDictionary class]]) {
                [merged addEntriesFromDictionary:(NSDictionary *)jo];
            }
        }
    }
    return merged.count ? [merged copy] : nil;
}

static id HookedNetStartRequest(id self, SEL cmd, id req, id policy, id cbQ,
                                id retryH, id cacheH, id startH, id sentH,
                                id respH, id recvH, id succH, id failH) {
    if (req) {
        SEL urlSel = sel_registerName("URL");
        SEL hmSel = sel_registerName("HTTPMethod");
        NSURL *u = [req respondsToSelector:urlSel] ? ((NSURL *(*)(id, SEL))objc_msgSend)(req, urlSel) : nil;
        unsigned int hm = [req respondsToSelector:hmSel] ? ((unsigned int (*)(id, SEL))objc_msgSend)(req, hmSel) : 0;
        if (u.host && [u.host caseInsensitiveCompare:@"i.instagram.com"] == NSOrderedSame &&
            ![u.path hasPrefix:@"/api/v1/accounts/login"] &&
            ![u.path hasPrefix:@"/api/v1/si/"] &&
            ![u.path hasPrefix:@"/api/v1/web/accounts/login"]) {
            BOOL photoUpload = [u.path hasPrefix:@"/rupload_igphoto/"];
            BOOL videoUpload = [u.path hasPrefix:@"/rupload_igvideo/"];
            if (origNetStartRequest && (photoUpload || videoUpload)) {
                if (hm == 1) {
                    const char *sentSig = sentH ? OIFBlockSignature(sentH) : NULL;
                    WebLog(@"MEDIA_UPLOAD_SENT_SIG type=%@ sent=%s",
                           photoUpload ? @"photo" : @"video", sentSig ?: "none");
                }
                id task = OIFStartMediaUpload(req, u, hm, cbQ, sentH, startH, respH, recvH, succH, failH);
                if (task) return task;
                WebLog(@"MEDIA_UPLOAD_NATIVE type=%@ m=%u", photoUpload ? @"photo" : @"video", hm);
                return origNetStartRequest(self, cmd, req, policy, cbQ, retryH, cacheH, startH, sentH, respH, recvH, succH, failH);
            }
            id bridged = OIFTryBridgeRequest(req, cbQ, startH, respH, recvH, succH, failH);
            if (bridged) return bridged;
            int k = atomic_fetch_add(&gNetLogCount, 1);
            NSString *up = u.path ?: @"";
            BOOL isInteresting = ([up rangeOfString:@"account" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                                  [up rangeOfString:@"comment" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                                  [up rangeOfString:@"privacy" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                                  [up rangeOfString:@"setting" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                                  [up rangeOfString:@"saved" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                                  [up rangeOfString:@"collection" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                                  [up rangeOfString:@"block" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                                  [up rangeOfString:@"restrict" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                                  [up rangeOfString:@"push" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                                  [up rangeOfString:@"notif" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                                  [up rangeOfString:@"news" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                                  [up rangeOfString:@"direct" options:NSCaseInsensitiveSearch].location != NSNotFound);
            if (k < 120 || isInteresting) {
                NSDictionary *pdict = isInteresting ? OIFExtractRequestParams(req) : nil;
                NSString *pkeys = pdict.count ? [[pdict allKeys] componentsJoinedByString:@","] : @"";
                WebLog(@"NET_BLOCK #%d m=%u path=%@ q=%@ pkeys=%@", k, hm, up, u.query ?: @"", pkeys);
            }
            return [OIFDummyRequestToken new];
        }
        BOOL isImg = NO;
        if (OIFIsCDNMediaRequest(req, u, &isImg) || isImg) {
            id vidTok = OIFTryBridgeCDNVideo(req, cbQ, startH, respH, recvH, succH, failH);
            if (vidTok) return vidTok;
        } else if (u.host && !isImg &&
                   ([u.host rangeOfString:@"cdninstagram.com" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                    [u.host rangeOfString:@"fbcdn.net" options:NSCaseInsensitiveSearch].location != NSNotFound)) {
            int p = atomic_fetch_add(&gOIFCDNPassLog, 1);
            if (p < 25) WebLog(@"CDN_PASS host=%@ path=%@", u.host, u.path ?: @"");
        }
    }
    if (origNetStartRequest) {
        return origNetStartRequest(self, cmd, req, policy, cbQ, retryH, cacheH, startH, sentH, respH, recvH, succH, failH);
    }
    return nil;
}

@protocol OIFInitWithDictProto <NSObject>
- (instancetype)initWithDictionary:(NSDictionary *)dict;
@end
@protocol OIFIGHTTPResponseProto <NSObject>
- (instancetype)initWithStatusCode:(NSInteger)code headerFields:(NSDictionary *)headers;
@end
@protocol OIFIGResponseProto <NSObject>
- (instancetype)initWithHTTPResponse:(id)httpResp data:(NSData *)data;
@end
@protocol OIFIGNetworkSummaryProto <NSObject>
- (instancetype)initWithBytesDownExpected:(NSUInteger)downExp
                               downloaded:(NSUInteger)down
                          bytesUpExpected:(NSUInteger)upExp
                                 uploaded:(NSUInteger)up
                              traceConfig:(id)traceConfig;
@end

static dispatch_queue_t gOIFBridgeQueue = nil;
static NSMutableDictionary<NSString *, NSDictionary *> *gOIFBridgeCache = nil;
static NSMutableDictionary<NSString *, NSDictionary *> *gOIFStoryReelCache = nil;
static _Atomic(int) gOIFBridgeSigLog = 0;

static NSString *AnyIGCookieValue(NSString *name) {
    NSHTTPCookieStorage *storage = [NSHTTPCookieStorage sharedHTTPCookieStorage];
    NSDate *now = [NSDate date];
    for (NSHTTPCookie *c in [storage cookies]) {
        if ([c.name isEqualToString:name] && OIFUsableInstagramCookie(c, now)) {
            return c.value;
        }
    }
    return nil;
}

static const char *OIFBlockSignature(id block) {
    if (!block) return NULL;
    struct { void *isa; int flags; int reserved; void *invoke; uintptr_t *desc; } *blk = (__bridge void *)block;
    if (!(blk->flags & (1 << 30))) return NULL;
    int idx = (blk->flags & (1 << 25)) ? 4 : 2;
    return (const char *)blk->desc[idx];
}

static id NormalizeV75JSON(id obj) {
    if (!obj || obj == [NSNull null]) return nil;
    if ([obj isKindOfClass:[NSArray class]]) {
        NSMutableArray *arr = [NSMutableArray arrayWithCapacity:[(NSArray *)obj count]];
        for (id v in (NSArray *)obj) {
            id c = NormalizeV75JSON(v);
            if (c) [arr addObject:c];
        }
        return arr;
    }
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *d = [NSMutableDictionary dictionaryWithCapacity:[(NSDictionary *)obj count]];
        [(NSDictionary *)obj enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) {
            (void)stop;
            id c = NormalizeV75JSON(v);
            if (!c) return;
            if ([k isKindOfClass:[NSString class]] && [c isKindOfClass:[NSNumber class]]) {
                NSString *ks = (NSString *)k;
                if ([ks isEqualToString:@"pk"] || [ks isEqualToString:@"id"] ||
                    [ks isEqualToString:@"user_id"] || [ks isEqualToString:@"media_id"] ||
                    [ks isEqualToString:@"strong_id__"]) {
                    c = [(NSNumber *)c stringValue];
                }
            }
            d[k] = c;
        }];
        if (!d[@"pk"] && [d[@"id"] isKindOfClass:[NSString class]] && [d[@"username"] isKindOfClass:[NSString class]]) {
            d[@"pk"] = d[@"id"];
        }
        if ([d[@"profile_pic_url"] isKindOfClass:[NSString class]]) {
            NSString *hdURL = nil;
            if ([d[@"profile_pic_url_hd"] isKindOfClass:[NSString class]] && [(NSString *)d[@"profile_pic_url_hd"] length]) {
                hdURL = d[@"profile_pic_url_hd"];
            } else if ([d[@"hd_profile_pic_url_info"] isKindOfClass:[NSDictionary class]] &&
                       [d[@"hd_profile_pic_url_info"][@"url"] isKindOfClass:[NSString class]] &&
                       [(NSString *)d[@"hd_profile_pic_url_info"][@"url"] length]) {
                hdURL = d[@"hd_profile_pic_url_info"][@"url"];
            }
            if (hdURL.length) {
                d[@"profile_pic_url"] = hdURL;
            }
        }
        if ([d[@"image_versions2"] isKindOfClass:[NSDictionary class]]) {
            NSArray *cands = [d[@"image_versions2"][@"candidates"] isKindOfClass:[NSArray class]] ? d[@"image_versions2"][@"candidates"] : nil;
            if (cands.count && [cands.firstObject isKindOfClass:[NSDictionary class]]) {
                NSDictionary *f0 = cands.firstObject;
                if (!d[@"original_width"] && f0[@"width"]) d[@"original_width"] = f0[@"width"];
                if (!d[@"original_height"] && f0[@"height"]) d[@"original_height"] = f0[@"height"];
            }
            if (!d[@"media_type"]) {
                if ([d[@"video_versions"] isKindOfClass:[NSArray class]] && [d[@"video_versions"] count]) d[@"media_type"] = @2;
                else d[@"media_type"] = @1;
            }
        }
        return d;
    }
    return obj;
}

static void OIFScheduleOnCallbackQueue(id cbQ, dispatch_block_t work) {
    if (!work) return;
    NSString *qCls = cbQ ? NSStringFromClass([cbQ class]) : @"nil";
    if (cbQ && [qCls rangeOfString:@"OS_dispatch_queue"].location != NSNotFound) {
        dispatch_async((dispatch_queue_t)cbQ, work);
    } else if (cbQ && [cbQ isKindOfClass:[NSOperationQueue class]]) {
        [(NSOperationQueue *)cbQ addOperationWithBlock:work];
    } else if (cbQ && [cbQ respondsToSelector:sel_registerName("schedule:")]) {
        ((void (*)(id, SEL, id))objc_msgSend)(cbQ, sel_registerName("schedule:"), [work copy]);
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

static void OIFInvokeRecvBlock(id recvH, const char *sRecv, NSData *chunk, int64_t totalReceived) {
    if (!recvH || !chunk.length || !sRecv) return;
    NSMethodSignature *ms = [NSMethodSignature signatureWithObjCTypes:sRecv];
    if (!ms) return;
    if (ms.numberOfArguments == 4) {
        const char *t1 = [ms getArgumentTypeAtIndex:1];
        const char *t2 = [ms getArgumentTypeAtIndex:2];
        const char *t3 = [ms getArgumentTypeAtIndex:3];
        if (t1 && (t1[0] == '*' || t1[0] == '^' || (t1[0] == 'r' && (t1[1] == '*' || t1[1] == '^')))) {
            BOOL is64_2 = (t2 && (t2[0] == 'q' || t2[0] == 'Q'));
            BOOL is64_3 = (t3 && (t3[0] == 'q' || t3[0] == 'Q'));
            if (is64_2 && is64_3) {
                ((void (^)(const void *, int64_t, int64_t))recvH)(chunk.bytes, (int64_t)chunk.length, totalReceived);
            } else if (is64_3) {
                ((void (^)(const void *, NSUInteger, int64_t))recvH)(chunk.bytes, chunk.length, totalReceived);
            } else if (is64_2) {
                ((void (^)(const void *, int64_t, NSUInteger))recvH)(chunk.bytes, (int64_t)chunk.length, (NSUInteger)totalReceived);
            } else {
                ((void (^)(const void *, NSUInteger, NSUInteger))recvH)(chunk.bytes, chunk.length, (NSUInteger)totalReceived);
            }
        }
    } else if (ms.numberOfArguments == 3) {
        const char *t1 = [ms getArgumentTypeAtIndex:1];
        const char *t2 = [ms getArgumentTypeAtIndex:2];
        if (t1 && (t1[0] == '*' || t1[0] == '^' || (t1[0] == 'r' && (t1[1] == '*' || t1[1] == '^')))) {
            if (t2 && (t2[0] == 'q' || t2[0] == 'Q')) {
                ((void (^)(const void *, int64_t))recvH)(chunk.bytes, (int64_t)chunk.length);
            } else {
                ((void (^)(const void *, NSUInteger))recvH)(chunk.bytes, chunk.length);
            }
        } else if (t1 && t1[0] == '@') {
            ((void (^)(id, NSUInteger))recvH)(chunk, chunk.length);
        }
    } else if (ms.numberOfArguments == 2 && [ms getArgumentTypeAtIndex:1][0] == '@') {
        ((void (^)(id))recvH)(chunk);
    }
}

static int OIFDetectRecvMode(id recvH) {
    if (!recvH) return 0;
    const char *sRecv = OIFBlockSignature(recvH);
    if (!sRecv) return 0;
    NSMethodSignature *ms = [NSMethodSignature signatureWithObjCTypes:sRecv];
    if (!ms) return 0;
    if (ms.numberOfArguments == 4) {
        const char *t1 = [ms getArgumentTypeAtIndex:1];
        const char *t2 = [ms getArgumentTypeAtIndex:2];
        const char *t3 = [ms getArgumentTypeAtIndex:3];
        if (t1 && (t1[0] == '*' || t1[0] == '^' || (t1[0] == 'r' && (t1[1] == '*' || t1[1] == '^')))) {
            BOOL is64_2 = (t2 && (t2[0] == 'q' || t2[0] == 'Q'));
            BOOL is64_3 = (t3 && (t3[0] == 'q' || t3[0] == 'Q'));
            if (is64_2 && is64_3) return 1;
            if (is64_3) return 2;
            if (is64_2) return 3;
            return 4;
        }
    } else if (ms.numberOfArguments == 3) {
        const char *t1 = [ms getArgumentTypeAtIndex:1];
        const char *t2 = [ms getArgumentTypeAtIndex:2];
        if (t1 && (t1[0] == '*' || t1[0] == '^' || (t1[0] == 'r' && (t1[1] == '*' || t1[1] == '^')))) {
            return (t2 && (t2[0] == 'q' || t2[0] == 'Q')) ? 5 : 6;
        } else if (t1 && t1[0] == '@') {
            return 7;
        }
    } else if (ms.numberOfArguments == 2 && [ms getArgumentTypeAtIndex:1][0] == '@') {
        return 8;
    }
    return 0;
}

static void OIFInvokeRecvFast(id recvH, int mode, NSData *chunk, int64_t total) {
    if (!recvH || !chunk.length || mode <= 0) return;
    switch (mode) {
        case 1: ((void (^)(const void *, int64_t, int64_t))recvH)(chunk.bytes, (int64_t)chunk.length, total); break;
        case 2: ((void (^)(const void *, NSUInteger, int64_t))recvH)(chunk.bytes, chunk.length, total); break;
        case 3: ((void (^)(const void *, int64_t, NSUInteger))recvH)(chunk.bytes, (int64_t)chunk.length, (NSUInteger)total); break;
        case 4: ((void (^)(const void *, NSUInteger, NSUInteger))recvH)(chunk.bytes, chunk.length, (NSUInteger)total); break;
        case 5: ((void (^)(const void *, int64_t))recvH)(chunk.bytes, (int64_t)chunk.length); break;
        case 6: ((void (^)(const void *, NSUInteger))recvH)(chunk.bytes, chunk.length); break;
        case 7: ((void (^)(id, NSUInteger))recvH)(chunk, chunk.length); break;
        case 8: ((void (^)(id))recvH)(chunk); break;
        default: break;
    }
}

static void OIFInvokeFailBlock(id failH, NSError *err, id igSum) {
    if (!failH) return;
    const char *sFail = OIFBlockSignature(failH);
    if (!sFail) return;
    NSMethodSignature *ms = [NSMethodSignature signatureWithObjCTypes:sFail];
    if (!ms) return;
    NSError *useErr = err ?: [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorUnknown userInfo:nil];
    if (ms.numberOfArguments == 1) {
        ((void (^)(void))failH)();
    } else if (ms.numberOfArguments == 2 && [ms getArgumentTypeAtIndex:1][0] == '@') {
        ((void (^)(id))failH)(useErr);
    } else if (ms.numberOfArguments == 3 &&
               [ms getArgumentTypeAtIndex:1][0] == '@' &&
               [ms getArgumentTypeAtIndex:2][0] == '@') {
        ((void (^)(id, id))failH)(useErr, igSum);
    }
}

static void OIFDeliverBridgeResponse(NSString *tag, NSInteger statusCode, NSDictionary *customHeaders, NSData *payload,
                                     id cbQ, id startH, id respH, id recvH, id succH) {
    NSString *qCls = cbQ ? NSStringFromClass([cbQ class]) : @"nil";
    if (![tag hasPrefix:@"vid"]) {
        WebLog(@"BRIDGE_DISPATCH %@ cbQ=%@ len=%lu", tag, qCls, (unsigned long)payload.length);
    }
    void (^work)(void) = ^{
        @try {
            const char *sResp = OIFBlockSignature(respH);
            const char *sRecv = OIFBlockSignature(recvH);
            const char *sSucc = OIFBlockSignature(succH);
            int k = atomic_fetch_add(&gOIFBridgeSigLog, 1);
            if (k < 8) {
                WebLog(@"BRIDGE_SIG %@ resp=%s recv=%s succ=%s len=%lu",
                       tag, sResp ?: "null", sRecv ?: "null", sSucc ?: "null", (unsigned long)payload.length);
            }

            Class httpCls = objc_getClass("IGHTTPResponse");
            Class respCls = objc_getClass("IGResponse");
            Class sumCls = objc_getClass("IGNetworkRequestSummary");
            NSDictionary *hdrs = customHeaders.count ? customHeaders : @{
                @"Content-Type": @"application/json; charset=utf-8",
                @"Content-Length": [NSString stringWithFormat:@"%lu", (unsigned long)payload.length]
            };
            id igHttp = httpCls ? [(id<OIFIGHTTPResponseProto>)[httpCls alloc] initWithStatusCode:statusCode headerFields:hdrs] : nil;
            id igResp = (respCls && igHttp) ? [(id<OIFIGResponseProto>)[respCls alloc] initWithHTTPResponse:igHttp data:payload] : nil;
            id igSum = sumCls ? [(id<OIFIGNetworkSummaryProto>)[sumCls alloc] initWithBytesDownExpected:payload.length
                                                                                              downloaded:payload.length
                                                                                         bytesUpExpected:0
                                                                                                uploaded:0
                                                                                             traceConfig:nil] : nil;

            if (startH) {
                const char *sStart = OIFBlockSignature(startH);
                NSMethodSignature *ms = sStart ? [NSMethodSignature signatureWithObjCTypes:sStart] : nil;
                if (ms && ms.numberOfArguments == 1) ((void (^)(void))startH)();
            }
            if (respH && igHttp && sResp) {
                NSMethodSignature *ms = [NSMethodSignature signatureWithObjCTypes:sResp];
                if (ms.numberOfArguments == 2 && [ms getArgumentTypeAtIndex:1][0] == '@') {
                    ((void (^)(id))respH)(igHttp);
                }
            }
            if (recvH && payload.length && sRecv) {
                OIFInvokeRecvBlock(recvH, sRecv, payload, (int64_t)payload.length);
            }
            if (succH && sSucc) {
                NSMethodSignature *ms = [NSMethodSignature signatureWithObjCTypes:sSucc];
                NSString *sigObj = [NSString stringWithUTF8String:sSucc];
                if (ms.numberOfArguments == 1) {
                    ((void (^)(void))succH)();
                } else if (ms.numberOfArguments == 2 && [ms getArgumentTypeAtIndex:1][0] == '@') {
                    id arg = ([sigObj rangeOfString:@"IGResponse"].location != NSNotFound) ? (igResp ?: igSum) : (igSum ?: igResp);
                    ((void (^)(id))succH)(arg);
                } else if (ms.numberOfArguments == 3 &&
                           [ms getArgumentTypeAtIndex:1][0] == '@' &&
                           [ms getArgumentTypeAtIndex:2][0] == '@') {
                    ((void (^)(id, id))succH)(igResp ?: igHttp, igSum ?: payload);
                }
            }
            if (![tag hasPrefix:@"vid"]) WebLog(@"BRIDGE_DONE %@", tag);
        } @catch (NSException *ex) {
            WebLog(@"BRIDGE_DELIVER_ERR %@ %@: %@", tag, ex.name, ex.reason);
        }
    };
    OIFScheduleOnCallbackQueue(cbQ, work);
}

static _Atomic(int) gOIFVidLogCount = 0;


static void OIFLogDirectPhotoID(NSString *stage, id raw) {
    NSString *value = raw ? [raw description] : @"";
    NSCharacterSet *other = [[NSCharacterSet characterSetWithCharactersInString:
                              @"0123456789.eE+-"] invertedSet];
    BOOL numeric = value.length > 0 && value.length <= 40 &&
        [value rangeOfCharacterFromSet:other].location == NSNotFound;
    WebLog(@"DIRECT_PHOTO_ID stage=%@ class=%@ len=%lu value=%@",
           stage, raw ? NSStringFromClass([raw class]) : @"nil",
           (unsigned long)value.length, numeric ? value : @"(non-numeric)");
}

static NSCache *OIFDirectJPEGCache(void) {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.totalCostLimit = 16 * 1024 * 1024;
        cache.countLimit = 12;
    });
    return cache;
}

static NSString *OIFDirectPhotoKey(NSString *uid, NSString *uploadID) {
    if (!uid.length || !uploadID.length) return nil;
    return [NSString stringWithFormat:@"%@/%@", uid, uploadID];
}

// Called on the existing Direct bridge worker.
static NSString *OIFUploadDirectJPEG(NSData *jpeg) {
    NSString *entity = [@"fb_uploader_" stringByAppendingString:
        [NSString stringWithFormat:@"%.0f", NSDate.date.timeIntervalSince1970 * 1000]];
    NSURL *url = [NSURL URLWithString:[@"https://rupload.instagram.com/messenger_image/"
                                        stringByAppendingString:entity]];
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:url];
    r.HTTPMethod = @"POST";
    r.timeoutInterval = 90;
    r.HTTPBody = jpeg;
    r.HTTPShouldHandleCookies = YES;
    [r setValue:@"application/octet-stream" forHTTPHeaderField:@"Content-Type"];
    [r setValue:@"image/jpeg" forHTTPHeaderField:@"X-Entity-Type"];
    [r setValue:entity forHTTPHeaderField:@"X-Entity-Name"];
    [r setValue:[NSString stringWithFormat:@"%lu", (unsigned long)jpeg.length]
        forHTTPHeaderField:@"X-Entity-Length"];
    [r setValue:@"0" forHTTPHeaderField:@"Offset"];
    [r setValue:@"FILE_ATTACHMENT" forHTTPHeaderField:@"image_type"];
    [r setValue:kWebUA forHTTPHeaderField:@"User-Agent"];
    [r setValue:@"936619743392459" forHTTPHeaderField:@"X-IG-App-ID"];

    static NSURLSession *jpegSession;
    static dispatch_once_t sessionOnce;
    dispatch_once(&sessionOnce, ^{
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        cfg.HTTPCookieStorage = [NSHTTPCookieStorage sharedHTTPCookieStorage];
        cfg.timeoutIntervalForResource = 120;
        jpegSession = [NSURLSession sessionWithConfiguration:cfg];
    });

    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSURLResponse *response = nil;
    __block NSError *error = nil;
    __block NSData *data = nil;
    NSURLSessionDataTask *task = [jpegSession dataTaskWithRequest:r
        completionHandler:^(NSData *received, NSURLResponse *reply, NSError *failure) {
            data = received;
            response = reply;
            error = failure;
            dispatch_semaphore_signal(done);
        }];
    [task resume];

    // This function runs on the Direct bridge worker.
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 125LL * NSEC_PER_SEC))) {
        [task cancel];
        WebLog(@"DIRECT_JPEG_UPLOAD timeout");
        return nil;
    }
    NSInteger code = [(NSHTTPURLResponse *)response statusCode];
    id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    id value = [json isKindOfClass:[NSDictionary class]] ? json[@"media_id"] : nil;
    NSString *mediaID = ([value isKindOfClass:[NSString class]] ||
                         [value isKindOfClass:[NSNumber class]]) ? [value description] : nil;
    BOOL valid = mediaID.length && ![mediaID isEqualToString:@"0"] &&
        [mediaID rangeOfCharacterFromSet:
            [[NSCharacterSet decimalDigitCharacterSet] invertedSet]].location == NSNotFound;
    WebLog(@"DIRECT_JPEG_UPLOAD http=%ld error=%ld has_media_id=%d",
           (long)code, (long)error.code, valid);
    return !error && code >= 200 && code < 300 && valid ? mediaID : nil;
}

static id OIFUploadProperty(id object, NSString *name) {
    SEL sel = NSSelectorFromString(name);
    if (![object respondsToSelector:sel]) return nil;
    NSMethodSignature *signature = [object methodSignatureForSelector:sel];
    if (!signature || signature.methodReturnType[0] != '@') return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, sel);
}

@protocol OIFHTTPBodyVisitor <NSObject>
- (void)matchEmpty:(void (^)(void))empty dataBody:(void (^)(NSData *))dataBody
    streamGeneratorBody:(void (^)(id))streamBody fileURL:(void (^)(NSURL *))fileBody;
@end

static id OIFStartMediaUpload(id req, NSURL *url, unsigned int method, id cbQ, id sentH,
                              id startH, id respH, id recvH, id succH, id failH) {
    if (method > 1 || ![url.scheme.lowercaseString isEqual:@"https"]) return nil;
    NSDictionary *headers = OIFUploadProperty(req, @"allHTTPHeaderFields");
    if (!headers) headers = OIFUploadProperty(req, @"headerFields");
    id contents = OIFUploadProperty(req, @"postBodyContents");
    __block id body = method ? OIFUploadProperty(req, @"HTTPBody") : nil;
    __block NSURL *fileURL = nil;
    __block NSInputStream *stream = nil;
    __block BOOL empty = NO;
    id<OIFHTTPBodyVisitor> box = method ? OIFUploadProperty(req, @"body") : nil;
    if (!body && [box respondsToSelector:@selector(matchEmpty:dataBody:streamGeneratorBody:fileURL:)]) {
        [box matchEmpty:^{ empty = YES; }
               dataBody:^(NSData *value) { body = value; }
    streamGeneratorBody:^(id generator) {
            if (![NSStringFromClass([generator class]) containsString:@"Block"]) return;
            const char *types = OIFBlockSignature(generator);
            NSMethodSignature *sig = types ? [NSMethodSignature signatureWithObjCTypes:types] : nil;
            if (sig.numberOfArguments == 1 && sig.methodReturnType[0] == '@') {
                id result = ((id (^)(void))generator)();
                if ([result isKindOfClass:[NSInputStream class]]) stream = result;
            }
        } fileURL:^(NSURL *value) { if (value.isFileURL) fileURL = value; }];
    }
    if (method && !body) body = OIFUploadProperty(contents, @"data");
    if (method && !body && [contents isKindOfClass:[NSData class]]) body = contents;
    BOOL startPhase = [[NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO].queryItems
                       containsObject:[NSURLQueryItem queryItemWithName:@"phase" value:@"start"]];
    if (![headers isKindOfClass:[NSDictionary class]] ||
        (method && ![body isKindOfClass:[NSData class]] && !fileURL && !stream &&
         !empty && !(startPhase && !box && !contents && !body))) {
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            for (id object in contents ? @[req, contents] : @[req]) {
                unsigned int count = 0;
                Method *methods = class_copyMethodList([object class], &count);
                NSMutableArray *names = [NSMutableArray array];
                for (unsigned int i = 0; i < count; i++)
                    [names addObject:NSStringFromSelector(method_getName(methods[i]))];
                free(methods);
                WebLog(@"MEDIA_UPLOAD_LAYOUT %@ %@", NSStringFromClass([object class]), [names componentsJoinedByString:@","]);
            }
        });
        return nil;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = method ? @"POST" : @"GET";
    request.allHTTPHeaderFields = headers;
    [request setValue:nil forHTTPHeaderField:@"Authorization"];
    NSArray *cookies = [[NSHTTPCookieStorage sharedHTTPCookieStorage] cookiesForURL:url];
    NSString *cookie = [NSHTTPCookie requestHeaderFieldsWithCookies:cookies ?: @[]][@"Cookie"];
    if (!cookie.length) return nil;
    [request setValue:cookie forHTTPHeaderField:@"Cookie"];
    [request setValue:kWebUA forHTTPHeaderField:@"User-Agent"];
    [request setValue:@"936619743392459" forHTTPHeaderField:@"X-IG-App-ID"];
    [request setValue:AnyIGCookieValue(@"csrftoken") forHTTPHeaderField:@"X-CSRFToken"];
    if (method && [body isKindOfClass:[NSData class]]) request.HTTPBody = body;
    if (stream) request.HTTPBodyStream = stream;
    NSString *tag = [url.path hasPrefix:@"/rupload_igphoto/"] ? @"upload_photo" : @"upload_video";
    NSString *source = fileURL ? @"file" : stream ? @"stream" : body ? @"data" : @"empty";
    int64_t sentBytes = method == 1 && [body isKindOfClass:[NSData class]]
        ? (int64_t)[(NSData *)body length] : 0;
    id sentCopy = [sentH copy];
    id startCopy = [startH copy], respCopy = [respH copy], recvCopy = [recvH copy];
    id succCopy = [succH copy], failCopy = [failH copy];
    WebLog(@"MEDIA_UPLOAD_BEGIN %@ m=%u source=%@ length=%@", tag, method, source,
           [request valueForHTTPHeaderField:@"Content-Length"] ?: @"?");
    void (^complete)(NSData *, NSURLResponse *, NSError *) = ^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
        id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        NSArray *keys = [json isKindOfClass:[NSDictionary class]] ? [json allKeys] : @[];

        if (method == 1 && [tag isEqualToString:@"upload_photo"] &&
            !error && http.statusCode == 200 && [json isKindOfClass:[NSDictionary class]]) {
            NSString *serverID = [json[@"upload_id"] description];
            NSString *paramsText = [request valueForHTTPHeaderField:@"X-Instagram-Rupload-Params"];
            NSData *paramsData = [paramsText dataUsingEncoding:NSUTF8StringEncoding];
            id params = paramsData.length
                ? [NSJSONSerialization JSONObjectWithData:paramsData options:0 error:nil] : nil;
            NSString *headerID = [params isKindOfClass:[NSDictionary class]]
                ? [params[@"upload_id"] description] : nil;
            NSString *pathID = url.lastPathComponent;
            NSString *uid = AnyIGCookieValue(@"ds_user_id");
            NSData *jpeg = [body isKindOfClass:[NSData class]] ? body : nil;
            if (!jpeg && fileURL && uid.length) {
                jpeg = [NSData dataWithContentsOfURL:fileURL options:NSDataReadingMappedIfSafe error:nil];
            }
            const unsigned char *bytes = jpeg.bytes;
            if (uid.length && jpeg.length >= 3 &&
                bytes[0] == 0xff && bytes[1] == 0xd8 && bytes[2] == 0xff) {
                NSData *snapshot = [jpeg copy];
                NSMutableSet *seen = [NSMutableSet set];
                NSCharacterSet *nonDigits =
                    [[NSCharacterSet characterSetWithCharactersInString:@"0123456789"] invertedSet];
                for (NSString *candidate in @[serverID ?: @"", headerID ?: @"", pathID ?: @""]) {
                    if (!candidate.length || [candidate rangeOfCharacterFromSet:nonDigits].location != NSNotFound ||
                        [seen containsObject:candidate]) continue;
                    [seen addObject:candidate];
                    [OIFDirectJPEGCache() setObject:snapshot
                                            forKey:OIFDirectPhotoKey(uid, candidate)
                                              cost:snapshot.length];
                }
                OIFLogDirectPhotoID(@"upload", json[@"upload_id"]);
                WebLog(@"DIRECT_JPEG_KEYS server=%08lx header=%08lx path=%08lx stored=%lu bytes=%lu",
                       (unsigned long)serverID.hash, (unsigned long)headerID.hash,
                       (unsigned long)pathID.hash, (unsigned long)seen.count,
                       (unsigned long)snapshot.length);
            }
        }
        WebLog(@"MEDIA_UPLOAD_RESULT %@ m=%u http=%ld error=%ld keys=%@", tag, method,
               (long)http.statusCode, (long)error.code, [keys componentsJoinedByString:@","]);
        if (error || !http) {
            OIFScheduleOnCallbackQueue(cbQ, ^{ OIFInvokeFailBlock(failCopy, error, nil); });
        } else {
            id deliveryStart = startCopy;
            const char *sentTypes = sentCopy ? OIFBlockSignature(sentCopy) : NULL;
            if (sentBytes > 0 && http.statusCode >= 200 && http.statusCode < 300 &&
                sentTypes && strcmp(sentTypes, "v28@?0q4q12q20") == 0) {
                // The bridge invokes this on the client's callback queue, before response and success.
                deliveryStart = [^{
                    const char *startTypes = startCopy ? OIFBlockSignature(startCopy) : NULL;
                    NSMethodSignature *ms = startTypes
                        ? [NSMethodSignature signatureWithObjCTypes:startTypes] : nil;
                    if (ms && ms.numberOfArguments == 1)
                        ((void (^)(void))startCopy)();

                    ((void (^)(int64_t, int64_t, int64_t))sentCopy)(sentBytes, sentBytes, sentBytes);
                    WebLog(@"MEDIA_UPLOAD_SENT_FINAL %@ bytes=%lld", tag, (long long)sentBytes);
                } copy];
            }
            OIFDeliverBridgeResponse(tag, http.statusCode, http.allHeaderFields, data ?: [NSData data],
                                     cbQ, deliveryStart, respCopy, recvCopy, succCopy);
        }
        });
    };
    static NSURLSession *session;
    static dispatch_once_t sessionOnce;
    dispatch_once(&sessionOnce, ^{
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 30;
        cfg.timeoutIntervalForResource = 300;
        session = [NSURLSession sessionWithConfiguration:cfg];
    });
    NSURLSessionDataTask *task = fileURL ? [session uploadTaskWithRequest:request fromFile:fileURL completionHandler:complete]
                                         : [session dataTaskWithRequest:request completionHandler:complete];
    OIFDummyRequestToken *token = [OIFDummyRequestToken new];
    token.oifTask = task;
    [task resume];
    return token;
}
static _Atomic(int) gOIFVidFailLogCount = 0;
static _Atomic(int) gOIFVidSigLogCount = 0;

@interface OIFVideoBridgeTask : NSObject <OIFCancelableBridgeTask> {
    _Atomic(int) _cancelled;
    _Atomic(int) _didFinish;
    _Atomic(int64_t) _expectedBytes;
    _Atomic(int64_t) _receivedBytes;
    NSMutableArray<dispatch_block_t> *_pending;
    BOOL _draining;
}
@property (nonatomic, strong) NSURLSessionDataTask *task;
@property (nonatomic, strong) id cbQ;
@property (nonatomic, copy) id startH;
@property (nonatomic, copy) id respH;
@property (nonatomic, copy) id recvH;
@property (nonatomic, copy) id succH;
@property (nonatomic, copy) id failH;
@property (nonatomic, copy) NSString *rangeHdr;
@property (nonatomic, copy) NSString *urlShort;
@property (nonatomic, assign) double startTS;
@property (nonatomic, assign) NSInteger statusCode;
@property (nonatomic, strong) id igHttp;
@property (nonatomic, assign) BOOL sentResponse;
@property (nonatomic, assign) BOOL failedWithHTTP;
@property (nonatomic, strong) NSURL *origURL;
@property (nonatomic, assign) int64_t origRangeStart;
@property (nonatomic, assign) int64_t origRangeEnd;
@property (nonatomic, assign) int retryCount;
@property (nonatomic, assign) int recvMode;
@property (nonatomic, strong) NSMutableData *coalesceBuf;
- (BOOL)isCancelled;
- (void)setExpectedBytes:(int64_t)val;
- (int64_t)addReceivedBytes:(int64_t)delta;
- (void)enqueue:(dispatch_block_t)blk;
@end

@implementation OIFVideoBridgeTask
- (instancetype)init {
    self = [super init];
    if (self) {
        atomic_init(&_cancelled, 0);
        atomic_init(&_didFinish, 0);
        atomic_init(&_expectedBytes, 0);
        atomic_init(&_receivedBytes, 0);
        _pending = [NSMutableArray array];
        _coalesceBuf = [NSMutableData dataWithCapacity:98304];
    }
    return self;
}
- (BOOL)isCancelled { return atomic_load(&_cancelled) != 0; }
- (BOOL)claimFinish { return atomic_exchange(&_didFinish, 1) == 0; }
- (void)cancel {
    atomic_store(&_cancelled, 1);
    [self.task cancel];
    @synchronized(self) { [_pending removeAllObjects]; }
    if ([self claimFinish] && self.failH) {
        id fh = self.failH;
        int64_t exp = [self bridgeExpectedBytes];
        int64_t tot = [self bridgeReceivedBytes];
        OIFScheduleOnCallbackQueue(self.cbQ, ^{
            Class sumCls = objc_getClass("IGNetworkRequestSummary");
            id igSum = sumCls ? [(id<OIFIGNetworkSummaryProto>)[sumCls alloc] initWithBytesDownExpected:(NSUInteger)exp
                                                                                              downloaded:(NSUInteger)tot
                                                                                         bytesUpExpected:0
                                                                                                uploaded:0
                                                                                             traceConfig:nil] : nil;
            NSError *ce = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil];
            OIFInvokeFailBlock(fh, ce, igSum);
        });
    }
}
- (void)setExpectedBytes:(int64_t)val { atomic_store(&_expectedBytes, val); }
- (int64_t)bridgeExpectedBytes { return atomic_load(&_expectedBytes); }
- (int64_t)bridgeReceivedBytes { return atomic_load(&_receivedBytes); }
- (int64_t)addReceivedBytes:(int64_t)delta { return atomic_fetch_add(&_receivedBytes, delta) + delta; }
- (void)enqueue:(dispatch_block_t)blk {
    if (!blk) return;
    BOOL shouldStart = NO;
    @synchronized(self) {
        if (atomic_load(&_cancelled)) return;
        [_pending addObject:[blk copy]];
        if (!_draining) {
            _draining = YES;
            shouldStart = YES;
        }
    }
    if (shouldStart) {
        OIFScheduleOnCallbackQueue(self.cbQ, ^{ [self drainOnCallbackQueue]; });
    }
}
- (void)drainOnCallbackQueue {
    while (1) {
        dispatch_block_t blk = nil;
        @synchronized(self) {
            if (atomic_load(&_cancelled) || _pending.count == 0) {
                [_pending removeAllObjects];
                _draining = NO;
                return;
            }
            blk = _pending.firstObject;
            [_pending removeObjectAtIndex:0];
        }
        @try {
            blk();
        } @catch (NSException *ex) {
            WebLog(@"VID_CB_ERR %@: %@", ex.name, ex.reason);
        }
    }
}
@end

@interface OIFVideoBridgeManager : NSObject <NSURLSessionDataDelegate>
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, OIFVideoBridgeTask *> *tasks;
+ (instancetype)shared;
- (OIFDummyRequestToken *)startVideoRequest:(NSMutableURLRequest *)nreq
                                   rangeHdr:(NSString *)rangeHdr
                                   urlShort:(NSString *)urlShort
                                        cbQ:(id)cbQ
                                     startH:(id)startH
                                      respH:(id)respH
                                      recvH:(id)recvH
                                      succH:(id)succH
                                      failH:(id)failH;
@end

@implementation OIFVideoBridgeManager
+ (instancetype)shared {
    static OIFVideoBridgeManager *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ inst = [[OIFVideoBridgeManager alloc] init]; });
    return inst;
}
- (instancetype)init {
    self = [super init];
    if (self) {
        _tasks = [NSMutableDictionary dictionary];
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 10.0;
        cfg.timeoutIntervalForResource = 120.0;
        cfg.HTTPMaximumConnectionsPerHost = 4;
        NSOperationQueue *dq = [[NSOperationQueue alloc] init];
        dq.maxConcurrentOperationCount = 1;
        dq.qualityOfService = NSQualityOfServiceUtility;
        _session = [NSURLSession sessionWithConfiguration:cfg delegate:self delegateQueue:dq];
    }
    return self;
}

- (void)cancelAllTasks {
    NSArray<OIFVideoBridgeTask *> *all = nil;
    @synchronized(self.tasks) {
        all = [self.tasks allValues];
        [self.tasks removeAllObjects];
    }
    for (OIFVideoBridgeTask *bt in all) {
        [bt cancel];
    }
}

static NSMutableDictionary<NSString *, NSDictionary *> *gOIFReelsPrefetchDict = nil;
static NSMutableArray<NSString *> *gOIFReelsPrefetchOrder = nil;

static NSDictionary *OIFLookupReelsPrefetch(NSURL *u) {
    if (!u || !gOIFReelsPrefetchDict) return nil;
    NSString *uAbs = u.absoluteString;
    NSString *uPath = u.path;
    @synchronized(gOIFReelsPrefetchDict) {
        NSDictionary *e = (uAbs.length ? gOIFReelsPrefetchDict[uAbs] : nil)
                       ?: (uPath.length ? gOIFReelsPrefetchDict[uPath] : nil);
        return e;
    }
}

static void OIFStoreReelsPrefetch(NSString *uStr, NSString *uPath, NSDictionary *entry) {
    if (!uStr.length || !entry) return;
    @synchronized(gOIFReelsPrefetchDict) {
        if (!gOIFReelsPrefetchDict) gOIFReelsPrefetchDict = [NSMutableDictionary dictionary];
        if (!gOIFReelsPrefetchOrder) gOIFReelsPrefetchOrder = [NSMutableArray array];
        if (!gOIFReelsPrefetchDict[uStr]) {
            [gOIFReelsPrefetchOrder addObject:uStr];
            while (gOIFReelsPrefetchOrder.count > 2) {
                NSString *oldKey = gOIFReelsPrefetchOrder.firstObject;
                [gOIFReelsPrefetchOrder removeObjectAtIndex:0];
                NSDictionary *oldEntry = gOIFReelsPrefetchDict[oldKey];
                NSString *oldPath = oldEntry[@"path"];
                [gOIFReelsPrefetchDict removeObjectForKey:oldKey];
                if (oldPath.length) [gOIFReelsPrefetchDict removeObjectForKey:oldPath];
            }
        }
        gOIFReelsPrefetchDict[uStr] = entry;
        if (uPath.length) gOIFReelsPrefetchDict[uPath] = entry;
    }
}

- (OIFDummyRequestToken *)startVideoRequest:(NSMutableURLRequest *)nreq
                                   rangeHdr:(NSString *)rangeHdr
                                   urlShort:(NSString *)urlShort
                                        cbQ:(id)cbQ
                                     startH:(id)startH
                                      respH:(id)respH
                                      recvH:(id)recvH
                                      succH:(id)succH
                                      failH:(id)failH {
    OIFVideoBridgeTask *bt = [OIFVideoBridgeTask new];
    bt.cbQ = cbQ;
    bt.startH = startH;
    bt.respH = respH;
    bt.recvH = recvH;
    bt.recvMode = OIFDetectRecvMode(recvH);
    bt.succH = succH;
    bt.failH = failH;
    bt.rangeHdr = rangeHdr ?: @"-";
    bt.urlShort = urlShort ?: @"";
    bt.origURL = nreq.URL;
    bt.origRangeStart = 0;
    bt.origRangeEnd = -1;
    if (rangeHdr.length) {
        NSRange eq = [rangeHdr rangeOfString:@"bytes=" options:NSCaseInsensitiveSearch];
        if (eq.location != NSNotFound) {
            NSString *spec = [rangeHdr substringFromIndex:NSMaxRange(eq)];
            NSRange dash = [spec rangeOfString:@"-"];
            if (dash.location != NSNotFound) {
                NSString *s1 = [spec substringToIndex:dash.location];
                NSString *s2 = [spec substringFromIndex:NSMaxRange(dash)];
                if (s1.length) bt.origRangeStart = [s1 longLongValue];
                if (s2.length) bt.origRangeEnd = [s2 longLongValue];
            }
        }
    }
    bt.startTS = CFAbsoluteTimeGetCurrent();

    NSDictionary *pfEntry = (rangeHdr.length && bt.origRangeStart >= 0) ? OIFLookupReelsPrefetch(nreq.URL) : nil;
    NSData *pfData = [pfEntry[@"data"] isKindOfClass:[NSData class]] ? pfEntry[@"data"] : nil;
    int64_t pfTotal = [pfEntry[@"total"] respondsToSelector:@selector(longLongValue)] ? [pfEntry[@"total"] longLongValue] : 0;
    int64_t pfLen = (int64_t)pfData.length;

    if (pfData && pfLen > 0 && pfTotal >= pfLen && bt.origRangeStart < pfLen) {
        int64_t reqStart = bt.origRangeStart;
        int64_t reqEnd = (bt.origRangeEnd >= 0 && bt.origRangeEnd < pfTotal) ? bt.origRangeEnd : (pfTotal - 1);
        if (reqEnd >= reqStart) {
            if (reqEnd < pfLen) {
                NSUInteger sliceLen = (NSUInteger)(reqEnd - reqStart + 1);
                NSData *slice = [pfData subdataWithRange:NSMakeRange((NSUInteger)reqStart, sliceLen)];
                NSDictionary *hdrs = @{
                    @"Content-Type": @"video/mp4",
                    @"Accept-Ranges": @"bytes",
                    @"Content-Range": [NSString stringWithFormat:@"bytes %lld-%lld/%lld", (long long)reqStart, (long long)reqEnd, (long long)pfTotal],
                    @"Content-Length": [NSString stringWithFormat:@"%lu", (unsigned long)sliceLen]
                };
                bt.statusCode = 206;
                bt.sentResponse = YES;
                [bt setExpectedBytes:(int64_t)sliceLen];
                [bt addReceivedBytes:(int64_t)sliceLen];
                OIFDummyRequestToken *tok = [OIFDummyRequestToken new];
                tok.bridgeTask = bt;
                WebLog(@"VID_PF_HIT len=%lu range=%@", (unsigned long)sliceLen, bt.rangeHdr);
                [bt enqueue:^{
                    if ([bt isCancelled]) return;
                    Class httpCls = objc_getClass("IGHTTPResponse");
                    id igHttp = httpCls ? [(id<OIFIGHTTPResponseProto>)[httpCls alloc] initWithStatusCode:206 headerFields:hdrs] : nil;
                    bt.igHttp = igHttp;
                    if (bt.startH) {
                        const char *sStart = OIFBlockSignature(bt.startH);
                        NSMethodSignature *ms = sStart ? [NSMethodSignature signatureWithObjCTypes:sStart] : nil;
                        if (ms && ms.numberOfArguments == 1) ((void (^)(void))bt.startH)();
                    }
                    if (bt.respH && igHttp) {
                        const char *sResp = OIFBlockSignature(bt.respH);
                        NSMethodSignature *ms = sResp ? [NSMethodSignature signatureWithObjCTypes:sResp] : nil;
                        if (ms && ms.numberOfArguments == 2 && [ms getArgumentTypeAtIndex:1][0] == '@') {
                            ((void (^)(id))bt.respH)(igHttp);
                        }
                    }
                    OIFInvokeRecvFast(bt.recvH, bt.recvMode, slice, (int64_t)sliceLen);
                    if (![bt isCancelled] && [bt claimFinish] && bt.succH) {
                        const char *sSucc = OIFBlockSignature(bt.succH);
                        if (sSucc) {
                            Class sumCls = objc_getClass("IGNetworkRequestSummary");
                            Class respCls = objc_getClass("IGResponse");
                            id igSum = sumCls ? [(id<OIFIGNetworkSummaryProto>)[sumCls alloc] initWithBytesDownExpected:sliceLen downloaded:sliceLen bytesUpExpected:0 uploaded:0 traceConfig:nil] : nil;
                            NSString *sigObj = [NSString stringWithUTF8String:sSucc];
                            id igResp = ([sigObj rangeOfString:@"IGResponse"].location != NSNotFound && respCls && bt.igHttp)
                                ? [(id<OIFIGResponseProto>)[respCls alloc] initWithHTTPResponse:bt.igHttp data:[NSData data]] : nil;
                            NSMethodSignature *msig = [NSMethodSignature signatureWithObjCTypes:sSucc];
                            if (msig.numberOfArguments == 1) ((void (^)(void))bt.succH)();
                            else if (msig.numberOfArguments == 2 && [msig getArgumentTypeAtIndex:1][0] == '@') ((void (^)(id))bt.succH)(igResp ?: igSum);
                            else if (msig.numberOfArguments == 3) ((void (^)(id, id))bt.succH)(igResp ?: bt.igHttp, igSum);
                        }
                    }
                }];
                return tok;
            } else {
                NSUInteger prefixLen = (NSUInteger)(pfLen - reqStart);
                NSData *prefixSlice = [pfData subdataWithRange:NSMakeRange((NSUInteger)reqStart, prefixLen)];
                int64_t fullExp = reqEnd - reqStart + 1;
                NSDictionary *hdrs = @{
                    @"Content-Type": @"video/mp4",
                    @"Accept-Ranges": @"bytes",
                    @"Content-Range": [NSString stringWithFormat:@"bytes %lld-%lld/%lld", (long long)reqStart, (long long)reqEnd, (long long)pfTotal],
                    @"Content-Length": [NSString stringWithFormat:@"%lld", (long long)fullExp]
                };
                bt.statusCode = 206;
                bt.sentResponse = YES;
                [bt setExpectedBytes:fullExp];
                [bt addReceivedBytes:(int64_t)prefixLen];
                NSString *tailRange = (bt.origRangeEnd >= 0)
                    ? [NSString stringWithFormat:@"bytes=%lld-%lld", (long long)pfLen, (long long)bt.origRangeEnd]
                    : [NSString stringWithFormat:@"bytes=%lld-", (long long)pfLen];
                [nreq setValue:tailRange forHTTPHeaderField:@"Range"];
                WebLog(@"VID_PF_HYBRID ram=%lu tail=%@ orig=%@", (unsigned long)prefixLen, tailRange, bt.rangeHdr);
                [bt enqueue:^{
                    if ([bt isCancelled]) return;
                    Class httpCls = objc_getClass("IGHTTPResponse");
                    id igHttp = httpCls ? [(id<OIFIGHTTPResponseProto>)[httpCls alloc] initWithStatusCode:206 headerFields:hdrs] : nil;
                    bt.igHttp = igHttp;
                    if (bt.startH) {
                        const char *sStart = OIFBlockSignature(bt.startH);
                        NSMethodSignature *ms = sStart ? [NSMethodSignature signatureWithObjCTypes:sStart] : nil;
                        if (ms && ms.numberOfArguments == 1) ((void (^)(void))bt.startH)();
                    }
                    if (bt.respH && igHttp) {
                        const char *sResp = OIFBlockSignature(bt.respH);
                        NSMethodSignature *ms = sResp ? [NSMethodSignature signatureWithObjCTypes:sResp] : nil;
                        if (ms && ms.numberOfArguments == 2 && [ms getArgumentTypeAtIndex:1][0] == '@') {
                            ((void (^)(id))bt.respH)(igHttp);
                        }
                    }
                    OIFInvokeRecvFast(bt.recvH, bt.recvMode, prefixSlice, fullExp);
                }];
            }
        }
    }

    NSURLSessionDataTask *task = [self.session dataTaskWithRequest:nreq];
    task.priority = NSURLSessionTaskPriorityHigh;
    bt.task = task;
    @synchronized(self.tasks) { self.tasks[@(task.taskIdentifier)] = bt; }

    OIFDummyRequestToken *tok = [OIFDummyRequestToken new];
    tok.oifTask = task;
    tok.bridgeTask = bt;
    [task resume];
    return tok;
}

- (OIFVideoBridgeTask *)taskForSessionTask:(NSURLSessionTask *)task remove:(BOOL)remove {
    if (!task) return nil;
    NSNumber *key = @(task.taskIdentifier);
    @synchronized(self.tasks) {
        OIFVideoBridgeTask *bt = self.tasks[key];
        if (remove) [self.tasks removeObjectForKey:key];
        return bt;
    }
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    (void)session;
    OIFVideoBridgeTask *bt = [self taskForSessionTask:dataTask remove:NO];
    if (!bt || [bt isCancelled]) {
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    NSHTTPURLResponse *hr = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
    NSInteger code = hr ? hr.statusCode : -1;
    bt.statusCode = code;
    if (!hr || (code != 200 && code != 206)) {
        bt.failedWithHTTP = YES;
        int fn = atomic_fetch_add(&gOIFVidFailLogCount, 1);
        if (fn < 100) {
            WebLog(@"VID_FAIL http=%ld range=%@ url=%@", (long)code, bt.rangeHdr, bt.urlShort);
        }
        completionHandler(NSURLSessionResponseCancel);
        NSError *httpErr = [NSError errorWithDomain:NSURLErrorDomain
                                               code:NSURLErrorBadServerResponse
                                           userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"HTTP %ld", (long)code]}];
        [bt enqueue:^{
            Class sumCls = objc_getClass("IGNetworkRequestSummary");
            id igSum = sumCls ? [(id<OIFIGNetworkSummaryProto>)[sumCls alloc] initWithBytesDownExpected:0 downloaded:0 bytesUpExpected:0 uploaded:0 traceConfig:nil] : nil;
            OIFInvokeFailBlock(bt.failH, httpErr, igSum);
        }];
        return;
    }

    if (bt.sentResponse) {
        if (code == 206) {
            completionHandler(NSURLSessionResponseAllow);
            return;
        }
        bt.failedWithHTTP = YES;
        completionHandler(NSURLSessionResponseCancel);
        if ([bt claimFinish]) {
            NSError *re = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse userInfo:nil];
            [bt enqueue:^{ OIFInvokeFailBlock(bt.failH, re, nil); }];
        }
        return;
    }
    int64_t exp = hr.expectedContentLength > 0 ? hr.expectedContentLength : 0;
    [bt setExpectedBytes:exp];
    bt.sentResponse = YES;
    NSDictionary *hdrs = hr.allHeaderFields ?: @{};
    completionHandler(NSURLSessionResponseAllow);

    [bt enqueue:^{
        int sk = atomic_fetch_add(&gOIFVidSigLogCount, 1);
        if (sk < 3) {
            WebLog(@"VID_SIG resp=%s recv=%s succ=%s fail=%s",
                   OIFBlockSignature(bt.respH) ?: "null",
                   OIFBlockSignature(bt.recvH) ?: "null",
                   OIFBlockSignature(bt.succH) ?: "null",
                   OIFBlockSignature(bt.failH) ?: "null");
        }
        Class httpCls = objc_getClass("IGHTTPResponse");
        id igHttp = httpCls ? [(id<OIFIGHTTPResponseProto>)[httpCls alloc] initWithStatusCode:code headerFields:hdrs] : nil;
        bt.igHttp = igHttp;
        if (bt.startH) {
            const char *sStart = OIFBlockSignature(bt.startH);
            NSMethodSignature *ms = sStart ? [NSMethodSignature signatureWithObjCTypes:sStart] : nil;
            if (ms && ms.numberOfArguments == 1) ((void (^)(void))bt.startH)();
        }
        if (bt.respH && igHttp) {
            const char *sResp = OIFBlockSignature(bt.respH);
            NSMethodSignature *ms = sResp ? [NSMethodSignature signatureWithObjCTypes:sResp] : nil;
            if (ms && ms.numberOfArguments == 2 && [ms getArgumentTypeAtIndex:1][0] == '@') {
                ((void (^)(id))bt.respH)(igHttp);
            }
        }
    }];
}

- (void)flushCoalescedForTask:(OIFVideoBridgeTask *)bt {
    if (!bt || !bt.coalesceBuf.length || [bt isCancelled]) return;
    NSData *batch = [bt.coalesceBuf copy];
    [bt.coalesceBuf setLength:0];
    int64_t tot = [bt addReceivedBytes:(int64_t)batch.length];
    int64_t exp = [bt bridgeExpectedBytes];
    int mode = bt.recvMode;
    [bt enqueue:^{
        OIFInvokeRecvFast(bt.recvH, mode, batch, exp > 0 ? exp : tot);
    }];
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    (void)session;
    if (!data.length) return;
    OIFVideoBridgeTask *bt = [self taskForSessionTask:dataTask remove:NO];
    if (!bt || [bt isCancelled]) return;
    [bt.coalesceBuf appendData:data];
    NSUInteger thresh = ([bt bridgeReceivedBytes] == 0) ? 32768 : 65536;
    if (bt.coalesceBuf.length >= thresh) {
        [self flushCoalescedForTask:bt];
    }
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    (void)session;
    OIFVideoBridgeTask *bt = [self taskForSessionTask:task remove:YES];
    if (!bt || bt.failedWithHTTP) return;
    if ([bt isCancelled] || (error && error.code == NSURLErrorCancelled)) return;
    [self flushCoalescedForTask:bt];
    if (error && bt.retryCount < 2 && bt.origURL &&
        (error.code == NSURLErrorTimedOut || error.code == NSURLErrorNetworkConnectionLost || error.code == NSURLErrorCannotConnectToHost)) {
        int64_t got = [bt bridgeReceivedBytes];
        int64_t nextStart = bt.origRangeStart + got;
        BOOL canResume = (!bt.sentResponse && got == 0) || (bt.origRangeEnd < 0 || nextStart <= bt.origRangeEnd);
        if (canResume) {
            bt.retryCount++;
            NSMutableURLRequest *rreq = [NSMutableURLRequest requestWithURL:bt.origURL];
            [rreq setValue:kWebUA forHTTPHeaderField:@"User-Agent"];
            if (bt.sentResponse || bt.origRangeStart > 0 || bt.origRangeEnd >= 0) {
                NSString *rh = (bt.origRangeEnd >= 0)
                    ? [NSString stringWithFormat:@"bytes=%lld-%lld", (long long)nextStart, (long long)bt.origRangeEnd]
                    : [NSString stringWithFormat:@"bytes=%lld-", (long long)nextStart];
                [rreq setValue:rh forHTTPHeaderField:@"Range"];
            }
            NSURLSessionDataTask *nt = [self.session dataTaskWithRequest:rreq];
            nt.priority = NSURLSessionTaskPriorityHigh;
            bt.task = nt;
            @synchronized(self.tasks) { self.tasks[@(nt.taskIdentifier)] = bt; }
            WebLog(@"VID_RESUME try=%d from=%lld url=%@", bt.retryCount, (long long)nextStart, bt.urlShort);
            [nt resume];
            return;
        }
    }
    if (![bt claimFinish]) return;

    int64_t tot = [bt bridgeReceivedBytes];
    int64_t exp = [bt bridgeExpectedBytes] ?: tot;
    double ms = (CFAbsoluteTimeGetCurrent() - bt.startTS) * 1000.0;

    if (error || !bt.sentResponse || tot <= 0) {
        int fn = atomic_fetch_add(&gOIFVidFailLogCount, 1);
        if (fn < 100) {
            WebLog(@"VID_FAIL http=%ld len=%lld range=%@ ms=%.0f err=%@ url=%@",
                   (long)bt.statusCode, (long long)tot, bt.rangeHdr, ms,
                   error.localizedDescription ?: @"empty", bt.urlShort);
        }
        [bt enqueue:^{
            Class sumCls = objc_getClass("IGNetworkRequestSummary");
            id igSum = sumCls ? [(id<OIFIGNetworkSummaryProto>)[sumCls alloc] initWithBytesDownExpected:(NSUInteger)exp
                                                                                              downloaded:(NSUInteger)tot
                                                                                         bytesUpExpected:0
                                                                                                uploaded:0
                                                                                             traceConfig:nil] : nil;
            OIFInvokeFailBlock(bt.failH, error, igSum);
        }];
        return;
    }

    int n = atomic_fetch_add(&gOIFVidLogCount, 1);
    if (n < 30 || ms > 1500.0) {
        WebLog(@"VID_OK http=%ld len=%lld range=%@ ms=%.0f",
               (long)bt.statusCode, (long long)tot, bt.rangeHdr, ms);
    }
    [bt enqueue:^{
        if (!bt.succH) return;
        const char *sSucc = OIFBlockSignature(bt.succH);
        if (!sSucc) return;
        Class sumCls = objc_getClass("IGNetworkRequestSummary");
        Class respCls = objc_getClass("IGResponse");
        id igSum = sumCls ? [(id<OIFIGNetworkSummaryProto>)[sumCls alloc] initWithBytesDownExpected:(NSUInteger)exp
                                                                                          downloaded:(NSUInteger)tot
                                                                                     bytesUpExpected:0
                                                                                            uploaded:0
                                                                                         traceConfig:nil] : nil;
        NSString *sigObj = [NSString stringWithUTF8String:sSucc];
        id igResp = ([sigObj rangeOfString:@"IGResponse"].location != NSNotFound && respCls && bt.igHttp)
            ? [(id<OIFIGResponseProto>)[respCls alloc] initWithHTTPResponse:bt.igHttp data:[NSData data]] : nil;
        NSMethodSignature *msig = [NSMethodSignature signatureWithObjCTypes:sSucc];
        if (msig.numberOfArguments == 1) {
            ((void (^)(void))bt.succH)();
        } else if (msig.numberOfArguments == 2 && [msig getArgumentTypeAtIndex:1][0] == '@') {
            id arg = igResp ?: igSum;
            ((void (^)(id))bt.succH)(arg);
        } else if (msig.numberOfArguments == 3 &&
                   [msig getArgumentTypeAtIndex:1][0] == '@' &&
                   [msig getArgumentTypeAtIndex:2][0] == '@') {
            ((void (^)(id, id))bt.succH)(igResp ?: bt.igHttp, igSum);
        }
    }];
}
@end

static NSMutableArray<NSString *> *gOIFSeenReelsPKs = nil;
static NSData *gOIFClipsInitCache = nil;
static double gOIFClipsInitTS = 0;
static NSArray *gOIFClipsReadyItems = nil;
static NSString *gOIFClipsReadyNextMax = nil;
static BOOL gOIFClipsReadyMore = NO;
static NSData *gOIFClipsReadyGuideData = nil;
static NSURLSession *gOIFReelsPrefetchSession = nil;
static NSMutableDictionary<NSString *, NSDictionary *> *gOIFReelMediaMap = nil;
static NSMutableArray<NSString *> *gOIFReelOrderedPKs = nil;

static NSData *OIFDirectAPIRequest(NSString *method, NSString *path, NSData *body, NSString *contentType, NSString *tag, NSInteger *outCode);
static NSString *OIFASCIIFormEncode(NSString *str);
static NSString *OIFSeenReelsJSONParam(void);

static NSString *OIFReelCaptionTitle(NSString *caption) {
    NSRange newline = [caption rangeOfCharacterFromSet:[NSCharacterSet newlineCharacterSet]];
    NSUInteger length = newline.location == NSNotFound ? caption.length : newline.location;
    if (length <= 80) return [caption substringToIndex:length];
    NSRange lastCharacter = [caption rangeOfComposedCharacterSequenceAtIndex:79];
    NSUInteger end = NSMaxRange(lastCharacter) <= 80 ? 80 : lastCharacter.location;
    return [[caption substringToIndex:end] stringByAppendingString:@"..."];
}

static NSData *OIFEncodeReelsChannel(NSDictionary *channel, BOOL wrapGuide) {
    NSError *error = nil;
    NSDictionary *response = wrapGuide ? @{@"status": @"ok", @"channels": @[channel]} : channel;
    NSData *data = [NSJSONSerialization dataWithJSONObject:response options:0 error:&error];
    if (data.length) return data;

    NSArray *items = channel[@"items"];
    NSMutableArray *usable = [NSMutableArray arrayWithCapacity:items.count];
    for (NSDictionary *item in items) {
        if ([NSJSONSerialization dataWithJSONObject:item options:0 error:nil].length) {
            [usable addObject:item];
        }
    }
    WebLog(@"REELS_JSON_ERROR code=%ld usable=%lu items=%lu",
           (long)error.code, (unsigned long)usable.count, (unsigned long)items.count);
    if (usable.count == items.count || !usable.count) return nil;
    NSMutableDictionary *fallback = [channel mutableCopy];
    fallback[@"items"] = usable;
    response = wrapGuide ? @{@"status": @"ok", @"channels": @[fallback]} : fallback;
    return [NSJSONSerialization dataWithJSONObject:response options:0 error:nil];
}

static NSString *OIFCleanReelPK(NSString *rawPK) {
    if (!rawPK.length) return @"";
    return [[rawPK componentsSeparatedByString:@"_"] firstObject] ?: rawPK;
}

static void OIFRegisterReelMediaDict(NSDictionary *m) {
    if (![m isKindOfClass:[NSDictionary class]]) return;
    NSString *pk = OIFCleanReelPK([m[@"pk"] description]);
    if (!pk.length) return;
    NSArray *vv = [m[@"video_versions"] isKindOfClass:[NSArray class]] ? m[@"video_versions"] : nil;
    NSString *vidURL = ([vv.firstObject isKindOfClass:[NSDictionary class]] && [vv.firstObject[@"url"] isKindOfClass:[NSString class]])
        ? vv.firstObject[@"url"] : @"";
    NSArray *cands = ([m[@"image_versions2"] isKindOfClass:[NSDictionary class]] && [m[@"image_versions2"][@"candidates"] isKindOfClass:[NSArray class]])
        ? m[@"image_versions2"][@"candidates"] : nil;
    NSString *covURL = ([cands.firstObject isKindOfClass:[NSDictionary class]] && [cands.firstObject[@"url"] isKindOfClass:[NSString class]])
        ? cands.firstObject[@"url"] : @"";
    if (!vidURL.length && !covURL.length) return;
    @synchronized(gOIFReelMediaMap) {
        if (!gOIFReelMediaMap) gOIFReelMediaMap = [NSMutableDictionary dictionary];
        if (!gOIFReelOrderedPKs) gOIFReelOrderedPKs = [NSMutableArray array];
        if (gOIFReelMediaMap.count > 250) {
            [gOIFReelMediaMap removeAllObjects];
            [gOIFReelOrderedPKs removeAllObjects];
        }
        NSInteger cCnt = [m[@"comment_count"] respondsToSelector:@selector(integerValue)] ? [m[@"comment_count"] integerValue] : 0;
        gOIFReelMediaMap[pk] = @{@"video": vidURL, @"cover": covURL, @"comments": @(cCnt)};
        if (![gOIFReelOrderedPKs containsObject:pk]) {
            [gOIFReelOrderedPKs addObject:pk];
        }
    }
}

NSString *OIFReelCoverURLForPK(NSString *rawPK) {
    NSString *pk = OIFCleanReelPK(rawPK);
    if (!pk.length || !gOIFReelMediaMap) return nil;
    @synchronized(gOIFReelMediaMap) {
        NSString *c = gOIFReelMediaMap[pk][@"cover"];
        return c.length ? c : nil;
    }
}

NSInteger OIFReelCommentCountForPK(NSString *rawPK) {
    NSString *pk = OIFCleanReelPK(rawPK);
    if (!pk.length || !gOIFReelMediaMap) return 0;
    @synchronized(gOIFReelMediaMap) {
        NSNumber *n = gOIFReelMediaMap[pk][@"comments"];
        return n ? [n integerValue] : 0;
    }
}

void OIFPrefetchReelForPK(NSString *rawPK) {
    NSString *pk = OIFCleanReelPK(rawPK);
    if (!pk.length || !gOIFReelMediaMap) return;
    NSDictionary *info = nil;
    @synchronized(gOIFReelMediaMap) { info = gOIFReelMediaMap[pk]; }
    if (!info) return;
    NSString *cov = info[@"cover"];
    NSString *vid = info[@"video"];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        if (cov.length) {
            [[NSNotificationCenter defaultCenter] postNotificationName:@"OIFPreloadImageURLNotification" object:cov];
        }
        if (vid.length) {
            [[NSNotificationCenter defaultCenter] postNotificationName:@"OIFReelPrefetchURLNotification" object:vid];
        }
    });
}

static void OIFCancelPreRoll(void);
void OIFCancelAllCDNVideoTasks(void) {
    OIFCancelPreRoll();
    [[OIFVideoBridgeManager shared] cancelAllTasks];
}

static void OIFSetupReelsPrefetchAndSeen(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        OIFEnsureImageCacheAndSession();
        NSArray *savedSeen = [[NSUserDefaults standardUserDefaults] arrayForKey:@"OIFSeenReelsPKsV1"];
        gOIFSeenReelsPKs = [savedSeen isKindOfClass:[NSArray class]]
            ? [savedSeen mutableCopy]
            : [NSMutableArray array];
        if (!gOIFReelMediaMap) gOIFReelMediaMap = [NSMutableDictionary dictionary];
        if (!gOIFReelOrderedPKs) gOIFReelOrderedPKs = [NSMutableArray array];
        if (!gOIFReelsPrefetchDict) gOIFReelsPrefetchDict = [NSMutableDictionary dictionary];
        if (!gOIFReelsPrefetchOrder) gOIFReelsPrefetchOrder = [NSMutableArray array];
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 10.0;
        cfg.HTTPMaximumConnectionsPerHost = 3;
        gOIFReelsPrefetchSession = [NSURLSession sessionWithConfiguration:cfg];

        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                                                          object:nil
                                                           queue:nil
                                                      usingBlock:^(NSNotification *n) {
            (void)n;
            [gOIFImageCache removeAllObjects];
            @synchronized(gOIFReelsPrefetchDict) {
                [gOIFReelsPrefetchDict removeAllObjects];
                [gOIFReelsPrefetchOrder removeAllObjects];
            }
        }];

        [[NSNotificationCenter defaultCenter] addObserverForName:@"OIFReelSeenNotification" object:nil queue:nil usingBlock:^(NSNotification *n) {
            NSString *rawPK = [n.object isKindOfClass:[NSString class]] ? n.object : nil;
            NSString *pk = OIFCleanReelPK(rawPK);
            if (!pk.length) return;
            static NSMutableArray<NSString *> *sPendingSeenBatch = nil;
            NSArray<NSString *> *batchToSend = nil;
            @synchronized(gOIFSeenReelsPKs) {
                if (!sPendingSeenBatch) sPendingSeenBatch = [NSMutableArray array];
                if (![gOIFSeenReelsPKs containsObject:pk]) {
                    [gOIFSeenReelsPKs addObject:pk];
                    gOIFClipsReadyGuideData = nil;
                    if (gOIFSeenReelsPKs.count > 200) [gOIFSeenReelsPKs removeObjectAtIndex:0];
                        [[NSUserDefaults standardUserDefaults] setObject:[gOIFSeenReelsPKs copy] forKey:@"OIFSeenReelsPKsV1"];
                    }
                    [sPendingSeenBatch addObject:pk];
                    if (sPendingSeenBatch.count >= 3) {
                        batchToSend = [sPendingSeenBatch copy];
                        [sPendingSeenBatch removeAllObjects];
                    }
            }
            if (batchToSend.count) {
                dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
                    NSMutableArray *imp = [NSMutableArray arrayWithCapacity:batchToSend.count];
                    for (NSString *spk in batchToSend) [imp addObject:@{@"id": spk}];
                    NSData *jd = [NSJSONSerialization dataWithJSONObject:imp options:0 error:nil];
                    NSString *jstr = jd ? [[NSString alloc] initWithData:jd encoding:NSUTF8StringEncoding] : @"[]";
                    NSString *b = [NSString stringWithFormat:@"impressions=%@", OIFASCIIFormEncode(jstr ?: @"[]")];
                    NSInteger sc = 0;
                    NSData *respD = OIFDirectAPIRequest(@"POST", @"/api/v1/clips/write_seen_state/",
                                        [b dataUsingEncoding:NSUTF8StringEncoding],
                                        @"application/x-www-form-urlencoded; charset=UTF-8",
                                        @"clips_seen", &sc);
                    NSString *snip = respD.length
                        ? [[NSString alloc] initWithData:[respD subdataWithRange:NSMakeRange(0, MIN((NSUInteger)120, respD.length))] encoding:NSUTF8StringEncoding]
                        : @"";
                    WebLog(@"CLIPS_SEEN_POST code=%ld batch=%lu resp=%@", (long)sc, (unsigned long)batchToSend.count, snip ?: @"");
                });
            }
            NSArray<NSString *> *nextPKs = nil;
            @synchronized(gOIFReelMediaMap) {
                NSUInteger idx = [gOIFReelOrderedPKs indexOfObject:pk];
                if (idx != NSNotFound && idx + 1 < gOIFReelOrderedPKs.count) {
                    NSUInteger len = MIN((NSUInteger)2, gOIFReelOrderedPKs.count - (idx + 1));
                    nextPKs = [gOIFReelOrderedPKs subarrayWithRange:NSMakeRange(idx + 1, len)];
                }
            }
            for (NSString *npk in nextPKs) {
                OIFPrefetchReelForPK(npk);
            }
        }];

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
            if (gOIFClipsInitCache.length) return;
            NSInteger c = 0;
            NSData *d = OIFDirectAPIRequest(@"POST", @"/api/v1/clips/discover/",
                                            [[NSString stringWithFormat:@"seen_reels=%@", OIFASCIIFormEncode(OIFSeenReelsJSONParam())] dataUsingEncoding:NSUTF8StringEncoding],
                                            @"application/x-www-form-urlencoded; charset=UTF-8",
                                            @"clips_prewarm", &c);
            if (c == 200 && d.length) {
                gOIFClipsInitCache = d;
                gOIFClipsInitTS = CFAbsoluteTimeGetCurrent();
                id parsed = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
                NSArray *rawItems = ([parsed isKindOfClass:[NSDictionary class]] && [parsed[@"items"] isKindOfClass:[NSArray class]])
                    ? parsed[@"items"] : nil;
                NSMutableArray *ready = [NSMutableArray array];
                NSMutableSet *seenPre = [NSMutableSet set];
                NSUInteger preCount = 0;
                for (id entry in rawItems) {
                    if (![entry isKindOfClass:[NSDictionary class]]) continue;
                    NSDictionary *rawM = [entry[@"media"] isKindOfClass:[NSDictionary class]] ? entry[@"media"] : entry;
                    NSDictionary *cleanM = (NSDictionary *)NormalizeV75JSON(rawM);
                    NSDictionary *norm = OIFNormalizeMediaForV75(cleanM);
                    NSDictionary *opt = [norm isKindOfClass:[NSDictionary class]] ? OIFOptimizeMediaForIPad2(cleanM, norm, @"reels") : nil;
                    if (![opt isKindOfClass:[NSDictionary class]]) continue;
                    NSString *pk = [opt[@"pk"] description];
                    NSArray *vv = [opt[@"video_versions"] isKindOfClass:[NSArray class]] ? opt[@"video_versions"] : nil;
                    if (!pk.length || [seenPre containsObject:pk] || !vv.count) continue;
                    NSMutableDictionary *m = [opt mutableCopy];
                    NSString *curTitle = [m[@"title"] isKindOfClass:[NSString class]] ? m[@"title"] : @"";
                    if (!curTitle.length && [m[@"caption"] isKindOfClass:[NSDictionary class]]) {
                        NSString *ct = [m[@"caption"][@"text"] isKindOfClass:[NSString class]] ? m[@"caption"][@"text"] : @"";
                        if (ct.length) {
                            m[@"title"] = OIFReelCaptionTitle(ct);
                        }
                    }
                    if (!m[@"view_count"]) m[@"view_count"] = m[@"play_count"] ?: m[@"like_count"] ?: @0;
                    [seenPre addObject:pk];
                    NSDictionary *frozenM = [m copy];
                    [ready addObject:frozenM];
                    OIFRegisterReelMediaDict(frozenM);
                    if (preCount < 2) {
                        OIFPrefetchReelForPK(pk);
                        preCount++;
                    }
                }
                if (ready.count) {
                    NSDictionary *pi = ([parsed isKindOfClass:[NSDictionary class]] && [parsed[@"paging_info"] isKindOfClass:[NSDictionary class]]) ? parsed[@"paging_info"] : nil;
                    NSString *nm = [pi[@"max_id"] isKindOfClass:[NSString class]] ? pi[@"max_id"] : @"";
                    BOOL ma = [pi[@"more_available"] respondsToSelector:@selector(boolValue)] ? [pi[@"more_available"] boolValue] : (nm.length > 0);
                    if (ready.count < 8 && ma && nm.length) {
                        NSInteger c2 = 0;
                        NSString *b2 = [NSString stringWithFormat:@"max_id=%@&seen_reels=%%5B%%5D", OIFASCIIFormEncode(nm)];
                        NSData *d2 = OIFDirectAPIRequest(@"POST", @"/api/v1/clips/discover/",
                                                         [b2 dataUsingEncoding:NSUTF8StringEncoding],
                                                         @"application/x-www-form-urlencoded; charset=UTF-8",
                                                         @"clips_prewarm_p2", &c2);
                        id p2 = (c2 == 200 && d2.length) ? [NSJSONSerialization JSONObjectWithData:d2 options:0 error:nil] : nil;
                        NSArray *raw2 = ([p2 isKindOfClass:[NSDictionary class]] && [p2[@"items"] isKindOfClass:[NSArray class]]) ? p2[@"items"] : nil;
                        for (id entry in raw2) {
                            if (![entry isKindOfClass:[NSDictionary class]]) continue;
                            NSDictionary *rawM = [entry[@"media"] isKindOfClass:[NSDictionary class]] ? entry[@"media"] : entry;
                            NSDictionary *cleanM = (NSDictionary *)NormalizeV75JSON(rawM);
                            NSDictionary *norm = OIFNormalizeMediaForV75(cleanM);
                            NSDictionary *opt = [norm isKindOfClass:[NSDictionary class]] ? OIFOptimizeMediaForIPad2(cleanM, norm, @"reels") : nil;
                            if (![opt isKindOfClass:[NSDictionary class]]) continue;
                            NSString *pk = [opt[@"pk"] description];
                            NSArray *vv = [opt[@"video_versions"] isKindOfClass:[NSArray class]] ? opt[@"video_versions"] : nil;
                            if (!pk.length || [seenPre containsObject:pk] || !vv.count) continue;
                            NSMutableDictionary *m = [opt mutableCopy];
                            if (!m[@"view_count"]) m[@"view_count"] = m[@"play_count"] ?: m[@"like_count"] ?: @0;
                            [seenPre addObject:pk];
                            NSDictionary *frozenM = [m copy];
                            [ready addObject:frozenM];
                            OIFRegisterReelMediaDict(frozenM);
                        }
                        NSDictionary *pi2 = ([p2 isKindOfClass:[NSDictionary class]] && [p2[@"paging_info"] isKindOfClass:[NSDictionary class]]) ? p2[@"paging_info"] : nil;
                        if ([pi2[@"max_id"] isKindOfClass:[NSString class]]) nm = pi2[@"max_id"];
                        if (pi2) ma = [pi2[@"more_available"] respondsToSelector:@selector(boolValue)] ? [pi2[@"more_available"] boolValue] : (nm.length > 0);
                    }
                    gOIFClipsReadyItems = [ready copy];
                    gOIFClipsReadyNextMax = [nm copy];
                    gOIFClipsReadyMore = ma;
                    NSMutableDictionary *gCh = [@{
                        @"status": @"ok", @"id": @"chaining_reels", @"type": @"for_you", @"title": @"Reels",
                        @"items": gOIFClipsReadyItems, @"seen_state": @{}, @"more_available": @(ma)
                    } mutableCopy];
                    if (nm.length) gCh[@"max_id"] = nm;
                    gOIFClipsReadyGuideData = OIFEncodeReelsChannel(gCh, YES);
                    WebLog(@"REELS_PREWARM_READY items=%lu guideBytes=%lu", (unsigned long)ready.count, (unsigned long)gOIFClipsReadyGuideData.length);
                }
            }
        });

        [[NSNotificationCenter defaultCenter] addObserverForName:@"OIFReelPrefetchURLNotification" object:nil queue:nil usingBlock:^(NSNotification *n) {
            NSString *uStr = [n.object isKindOfClass:[NSString class]] ? n.object : nil;
            if (!uStr.length) return;
            NSURL *u = [NSURL URLWithString:uStr];
            if (!u || OIFLookupReelsPrefetch(u)) return;
            NSMutableURLRequest *rq = [NSMutableURLRequest requestWithURL:u];
            [rq setValue:kWebUA forHTTPHeaderField:@"User-Agent"];
            [rq setValue:@"bytes=0-1310719" forHTTPHeaderField:@"Range"];
            [[gOIFReelsPrefetchSession dataTaskWithRequest:rq completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
                NSHTTPURLResponse *hr = [r isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)r : nil;
                NSInteger st = hr ? hr.statusCode : 0;
                if (!e && (st == 200 || st == 206) && d.length > 0) {
                    long long totalLen = 0;
                    if (st == 200) {
                        totalLen = (long long)d.length;
                    } else {
                        NSString *cr = hr.allHeaderFields[@"Content-Range"] ?: hr.allHeaderFields[@"content-range"];
                        if ([cr isKindOfClass:[NSString class]] && [cr hasPrefix:@"bytes 0-"]) {
                            NSRange sl = [cr rangeOfString:@"/"];
                            if (sl.location != NSNotFound) {
                                totalLen = [[cr substringFromIndex:NSMaxRange(sl)] longLongValue];
                            }
                        }
                    }
                    if (totalLen >= (long long)d.length && d.length >= 1024) {
                        NSDictionary *entry = @{@"data": d, @"total": @(totalLen), @"path": u.path ?: @""};
                        OIFStoreReelsPrefetch(uStr, u.path, entry);
                    }
                }
            }] resume];
        }];
    });
}

static NSString *OIFSeenReelsJSONParam(void) {
    OIFSetupReelsPrefetchAndSeen();
    NSArray *snap = nil;
    @synchronized(gOIFSeenReelsPKs) {
        snap = [gOIFSeenReelsPKs copy];
    }
    if (!snap.count) return @"[]";
    NSMutableArray *objs = [NSMutableArray arrayWithCapacity:snap.count];
    for (NSString *pk in snap) {
        [objs addObject:@{@"id": pk}];
    }
    NSData *d = [NSJSONSerialization dataWithJSONObject:objs options:0 error:nil];
    return d ? ([[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"[]") : @"[]";
}

static id OIFTryBridgeCDNVideo(id req, id cbQ, id startH, id respH, id recvH, id succH, id failH) {
    SEL urlSel = sel_registerName("URL");
    NSURL *u = [req respondsToSelector:urlSel] ? ((NSURL *(*)(id, SEL))objc_msgSend)(req, urlSel) : nil;
    if (!u) return nil;

    NSMutableURLRequest *nreq = [NSMutableURLRequest requestWithURL:u];
    [nreq setValue:kWebUA forHTTPHeaderField:@"User-Agent"];
    SEL hdrSel = sel_registerName("allHTTPHeaderFields");
    NSDictionary *origHdrs = [req respondsToSelector:hdrSel] ? ((NSDictionary *(*)(id, SEL))objc_msgSend)(req, hdrSel) : nil;
    NSString *rangeHdr = nil;
    if ([origHdrs isKindOfClass:[NSDictionary class]]) {
        for (NSString *k in origHdrs) {
            if ([k caseInsensitiveCompare:@"Range"] == NSOrderedSame) {
                rangeHdr = [origHdrs[k] description];
                [nreq setValue:rangeHdr forHTTPHeaderField:@"Range"];
            } else if ([k caseInsensitiveCompare:@"If-Range"] == NSOrderedSame) {
                [nreq setValue:[origHdrs[k] description] forHTTPHeaderField:@"If-Range"];
            }
        }
    }
    NSString *uShort = u.lastPathComponent ?: u.path ?: @"";
    if (uShort.length > 48) uShort = [uShort substringToIndex:48];
    return [[OIFVideoBridgeManager shared] startVideoRequest:nreq
                                                    rangeHdr:rangeHdr
                                                    urlShort:uShort
                                                         cbQ:cbQ
                                                      startH:startH
                                                       respH:respH
                                                       recvH:recvH
                                                       succH:succH
                                                       failH:failH];
}

static NSMutableDictionary<NSString *, NSString *> *gOIFUidToUsername = nil;

static NSDictionary *OIFParseGraphQLData(NSData *raw) {
    if (!raw.length) return nil;
    NSString *s = [[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding];
    if (!s.length) return nil;
    if ([s hasPrefix:@"for (;;);"]) s = [s substringFromIndex:9];
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    id obj = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    if ([obj isKindOfClass:[NSDictionary class]]) return (NSDictionary *)obj;
    NSMutableDictionary *merged = [NSMutableDictionary dictionary];
    NSMutableDictionary *mergedData = [NSMutableDictionary dictionary];
    for (NSString *line in [s componentsSeparatedByString:@"\n"]) {
        NSString *trim = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!trim.length || [trim characterAtIndex:0] != '{') continue;
        NSData *ld = [trim dataUsingEncoding:NSUTF8StringEncoding];
        id lo = ld ? [NSJSONSerialization JSONObjectWithData:ld options:0 error:nil] : nil;
        if (![lo isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *ldict = (NSDictionary *)lo;
        if (!merged.count) [merged addEntriesFromDictionary:ldict];
        if ([ldict[@"data"] isKindOfClass:[NSDictionary class]]) {
            [mergedData addEntriesFromDictionary:ldict[@"data"]];
        }
    }
    if (mergedData.count) merged[@"data"] = mergedData;
    return merged.count ? merged : nil;
}

static NSDictionary *OIFGraphQLQuery(NSString *friendlyName, NSString *docID, NSDictionary *variables, NSInteger *outCode) {
    if (outCode) *outCode = 0;
    for (int i = 0; i < 12 && (!AnyIGCookieValue(@"sessionid").length || !OIFLastWebDTSG().length); i++) {
        [NSThread sleepForTimeInterval:0.35];
    }
    NSString *dtsg = OIFLastWebDTSG() ?: @"";
    NSString *lsd = OIFLastWebLSD() ?: @"";
    NSString *uid = AnyIGCookieValue(@"ds_user_id") ?: @"0";
    if (!AnyIGCookieValue(@"sessionid").length || !dtsg.length) {
        WebLog(@"GQL_SKIP %@ hasSess=%d hasDtsg=%d", friendlyName, AnyIGCookieValue(@"sessionid").length > 0, dtsg.length > 0);
        return nil;
    }
    NSData *varData = [NSJSONSerialization dataWithJSONObject:(variables ?: @{}) options:0 error:nil];
    NSString *varStr = varData ? [[NSString alloc] initWithData:varData encoding:NSUTF8StringEncoding] : @"{}";

    NSString *bodyStr = [NSString stringWithFormat:
        @"av=%@&__user=0&__a=1&__req=1&dpr=1&fb_dtsg=%@&lsd=%@&fb_api_caller_class=RelayModern&fb_api_req_friendly_name=%@&variables=%@&server_timestamps=true&doc_id=%@",
        FormEncode(uid), FormEncode(dtsg), FormEncode(lsd), FormEncode(friendlyName), FormEncode(varStr), FormEncode(docID)];
    NSData *bodyData = [bodyStr dataUsingEncoding:NSUTF8StringEncoding];

    NSMutableDictionary *hdrs = [@{
        @"User-Agent": kWebUA,
        @"X-IG-App-ID": @"936619743392459",
        @"X-ASBD-ID": @"129477",
        @"X-FB-Friendly-Name": friendlyName,
        @"Referer": @"https://www.instagram.com/",
        @"Origin": @"https://www.instagram.com",
        @"Sec-Fetch-Site": @"same-origin",
        @"Sec-Fetch-Mode": @"cors",
        @"Sec-Fetch-Dest": @"empty"
    } mutableCopy];
    if (lsd.length) hdrs[@"X-FB-LSD"] = lsd;

    NSInteger code = 0;
    NSError *err = nil;
    NSData *raw = OIFWebRequest(@"POST", @"/graphql/query", @"application/x-www-form-urlencoded", bodyData, hdrs, &code, &err);
    if (outCode) *outCode = code;
    NSDictionary *parsed = OIFParseGraphQLData(raw);
    if (code != 200 || !parsed) {
        NSString *snip = @"";
        if (raw.length > 0 && raw.length <= 240) {
            snip = [[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding] ?: @"";
            if (snip.length > 140) snip = [snip substringToIndex:140];
        }
        WebLog(@"GQL_FAIL %@ http=%ld len=%lu err=%@ body=%@", friendlyName, (long)code, (unsigned long)raw.length, err.localizedDescription ?: @"none", snip);
        return nil;
    }
    id errs = parsed[@"errors"];
    if ([errs isKindOfClass:[NSArray class]] && [(NSArray *)errs count]) {
        id e0 = [(NSArray *)errs firstObject];
        NSString *msg = [e0 isKindOfClass:[NSDictionary class]] ? ([e0[@"message"] description] ?: @"err") : [e0 description];
        WebLog(@"GQL_ERR %@ msg=%@", friendlyName, msg);
    }
    return parsed;
}

static id FindDictKeyRecursive(id obj, NSString *targetKey, int depth) {
    if (!obj || depth > 12) return nil;
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSDictionary *d = (NSDictionary *)obj;
        if (d[targetKey]) return d[targetKey];
        for (id v in [d objectEnumerator]) {
            id r = FindDictKeyRecursive(v, targetKey, depth + 1);
            if (r) return r;
        }
    } else if ([obj isKindOfClass:[NSArray class]]) {
        for (id v in (NSArray *)obj) {
            id r = FindDictKeyRecursive(v, targetKey, depth + 1);
            if (r) return r;
        }
    }
    return nil;
}

static _Atomic(int) gNativeFeedMoreInFlight = 0;

static void InjectNextWebFeedPage(id networkSource) {
    NSString *cursor = OIFLastWebFeedCursor();
    if (!cursor.length) {
        WebLog(@"FEED_PAGE skip: no cursor");
        return;
    }
    int expected = 0;
    if (!atomic_compare_exchange_strong(&gNativeFeedMoreInFlight, &expected, 1)) return;
    WebLog(@"FEED_PAGE requesting next page cursorLen=%lu", (unsigned long)cursor.length);
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @try {
            NSString *igDid = AnyIGCookieValue(@"ig_did") ?: @"";
            NSDictionary *vars = @{
                @"after": cursor,
                @"before": [NSNull null],
                @"data": @{
                    @"device_id": igDid,
                    @"is_async_ads_double_request": @"0",
                    @"is_async_ads_in_headload_enabled": @"0",
                    @"is_async_ads_rti": @"0",
                    @"rti_delivery_backend": @"0"
                },
                @"first": @10,
                @"last": [NSNull null],
                @"variant": @"home",
                @"__relay_internal__pv__PolarisAdDebugToolEnabledrelayprovider": @NO,
                @"__relay_internal__pv__PolarisDSA16EntrypointEnabledrelayprovider": @NO,
                @"__relay_internal__pv__PolarisMultiCaptionCarouselEnabledrelayprovider": @NO,
                @"__relay_internal__pv__PolarisProductTagIndicatorEnabledrelayprovider": @NO,
                @"__relay_internal__pv__PolarisReelsRecoDebugOverlayEnabledrelayprovider": @NO,
                @"__relay_internal__pv__PolarisShortDramaEnabledrelayprovider": @NO,
                @"__relay_internal__pv__PolarisSuggestedUserFeedUnitCardsEnabledrelayprovider": @NO,
                @"__relay_internal__pv__PolarisThreadsStyleCommentsEnabledrelayprovider": @NO
            };
            NSInteger code = 0;
            NSDictionary *gql = OIFGraphQLQuery(@"PolarisFeedRootPaginationCachedQuery_subscribe", @"40856843000596438", vars, &code);
            NSString *nextCursor = nil;
            BOOL hasNext = NO;
            NSArray<NSDictionary *> *items = gql ? OIFWebFeedItemsFromObject(gql, &nextCursor, &hasNext) : @[];
            if (!items.count) {
                gql = OIFGraphQLQuery(@"PolarisFeedTimelineRootV2Query", @"29827794186910521", vars, &code);
                items = gql ? OIFWebFeedItemsFromObject(gql, &nextCursor, &hasNext) : @[];
            }
            items = OIFOptimizeFeedItemsForIPad2(items, @"feed_page");
            WebLog(@"FEED_PAGE http=%ld items=%lu nextCursorLen=%lu hasNext=%d",
                   (long)code, (unsigned long)items.count, (unsigned long)nextCursor.length, hasNext);
            atomic_store(&gNativeFeedMoreInFlight, 0);
            if (!items.count) return;

            NSMutableDictionary *fakeRespMut = [@{
                @"status": @"ok",
                @"num_results": @(items.count),
                @"more_available": @(nextCursor.length > 0),
                @"auto_load_more_enabled": @(nextCursor.length > 0),
                @"feed_items": items
            } mutableCopy];
            if (nextCursor.length) fakeRespMut[@"next_max_id"] = nextCursor;
            NSDictionary *cleanResp = StripNulls(fakeRespMut);

            dispatch_async(dispatch_get_main_queue(), ^{
                @try {
                    id parser = [networkSource respondsToSelector:@selector(parser)] ? ((id (*)(id, SEL))objc_msgSend)(networkSource, @selector(parser)) : nil;
                    if (!parser) return;
                    id parsedObj = nil;
                    const char *sigStr = OIFBlockSignature(parser);
                    NSMethodSignature *ms = sigStr ? [NSMethodSignature signatureWithObjCTypes:sigStr] : nil;
                    NSUInteger nargs = ms ? ms.numberOfArguments : 0;
                    NSError *parseErr = nil;
                    if (nargs == 2) parsedObj = ((id (^)(id))parser)(cleanResp);
                    else if (nargs == 3 && [ms getArgumentTypeAtIndex:2][0] == '^') parsedObj = ((id (^)(id, NSError **))parser)(cleanResp, &parseErr);
                    NSArray *newPosts = [parsedObj isKindOfClass:[NSArray class]] ? (NSArray *)parsedObj : nil;
                    if (!newPosts.count) return;
                    SEL updSel = sel_registerName("updateModelsWithParsedPosts:nextMaxID:config:clearOut:response:");
                    if ([networkSource respondsToSelector:updSel]) {
                        ((void (*)(id, SEL, id, id, id, BOOL, id))objc_msgSend)(networkSource, updSel, newPosts, nextCursor, gLastMainRequestConfig, NO, cleanResp);
                        NSArray *allPosts = nil;
                        @try { allPosts = [networkSource valueForKey:@"posts"]; } @catch (NSException *e) {}
                        WebLog(@"FEED_PAGE appended=%lu totalPosts=%lu", (unsigned long)newPosts.count, (unsigned long)allPosts.count);
                    }
                } @catch (NSException *ex) {
                    WebLog(@"FEED_PAGE_UI_ERR %@: %@", ex.name, ex.reason);
                }
            });
        } @catch (NSException *ex) {
            atomic_store(&gNativeFeedMoreInFlight, 0);
            WebLog(@"FEED_PAGE_ERR %@: %@", ex.name, ex.reason);
        }
    });
}

static NSDictionary *OIFProfileInfoVars(NSString *uid) {
    return @{
        @"id": uid ?: @"",
        @"enable_integrity_filters": @YES,
        @"__relay_internal__pv__PolarisCASB976ProfileEnabledrelayprovider": @NO,
        @"__relay_internal__pv__PolarisCannesGuardianExperienceEnabledrelayprovider": @NO,
        @"__relay_internal__pv__PolarisDSA16EntrypointEnabledrelayprovider": @NO,
        @"__relay_internal__pv__PolarisProfileInformTreatmentBannerEnabledrelayprovider": @NO,
        @"__relay_internal__pv__PolarisProfileRingsGradientEnabledrelayprovider": @NO,
        @"__relay_internal__pv__PolarisRepostsConsumptionEnabledrelayprovider": @NO,
        @"__relay_internal__pv__PolarisShortDramaEnabledrelayprovider": @NO,
        @"__relay_internal__pv__PolarisWebSchoolsEnabledrelayprovider": @NO
    };
}

static NSString *StripMediaUserSuffix(NSString *rawPK) {
    if (!rawPK.length) return @"";
    return [[rawPK componentsSeparatedByString:@"_"] firstObject] ?: rawPK;
}

static _Atomic(int) gOIFStoryPrefetchBusy = 0;

static void OIFPrefetchStoryReels(NSArray<NSString *> *reelIDs) {
    if (!reelIDs.count || !gOIFStoryReelCache) return;
    int exp = 0;
    if (!atomic_compare_exchange_strong(&gOIFStoryPrefetchBusy, &exp, 1)) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @try {
            NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
            NSMutableArray<NSString *> *todo = [NSMutableArray array];
            @synchronized(gOIFStoryReelCache) {
                for (NSString *rid in reelIDs) {
                    NSDictionary *ce = gOIFStoryReelCache[rid];
                    if (!ce || (now - [ce[@"ts"] doubleValue] >= 240.0)) {
                        [todo addObject:rid];
                    }
                }
            }
            if (!todo.count) { atomic_store(&gOIFStoryPrefetchBusy, 0); return; }
            dispatch_group_t grp = dispatch_group_create();
            dispatch_queue_t q = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
            __block NSUInteger cachedCount = 0;
            for (NSUInteger off = 0; off < todo.count; off += 3) {
                NSUInteger len = MIN((NSUInteger)3, todo.count - off);
                NSArray<NSString *> *chunk = [todo subarrayWithRange:NSMakeRange(off, len)];
                dispatch_group_async(grp, q, ^{
                    NSInteger cc = 0;
                    NSDictionary *gql = OIFGraphQLQuery(@"PolarisStoriesV3ReelPageStandaloneQuery", @"39989351314045574", @{
                        @"reel_ids_arr": chunk,
                        @"is_highlight": @NO,
                        @"media_id": [NSNull null],
                        @"__relay_internal__pv__PolarisCommunityNoteStoriesLabelEnabledrelayprovider": @NO
                    }, &cc);
                    if (!gql) return;
                    id rmObj = FindDictKeyRecursive(gql[@"data"], @"reels_media", 0);
                    NSArray *rmArr = [rmObj isKindOfClass:[NSArray class]] ? (NSArray *)NormalizeV75JSON(rmObj) : @[];
                    NSMutableArray<NSDictionary *> *built = [NSMutableArray array];
                    for (id r in rmArr) {
                        if (![r isKindOfClass:[NSDictionary class]]) continue;
                        NSMutableDictionary *rm = [(NSDictionary *)r mutableCopy];
                        if ([rm[@"items"] isKindOfClass:[NSArray class]]) {
                            NSMutableArray *nitems = [NSMutableArray array];
                            for (id it in (NSArray *)rm[@"items"]) {
                                if ([it isKindOfClass:[NSDictionary class]]) {
                                    NSDictionary *norm = OIFNormalizeMediaForV75(it);
                                    if ([norm isKindOfClass:[NSDictionary class]]) {
                                        [nitems addObject:OIFOptimizeMediaForIPad2(it, norm, @"story")];
                                    }
                                }
                            }
                            rm[@"items"] = nitems;
                        }
                        [built addObject:[rm copy]];
                    }
                    @synchronized(gOIFStoryReelCache) {
                        NSTimeInterval ts = [[NSDate date] timeIntervalSince1970];
                        for (NSDictionary *frozen in built) {
                            NSString *rid = [frozen[@"id"] description] ?: [frozen[@"user"][@"pk"] description];
                            if (rid.length) {
                                gOIFStoryReelCache[rid] = @{@"ts": @(ts), @"reel": frozen};
                                cachedCount++;
                            }
                        }
                    }
                });
            }
            dispatch_group_wait(grp, DISPATCH_TIME_FOREVER);
            WebLog(@"STORY_PREFETCH done=%lu/%lu", (unsigned long)cachedCount, (unsigned long)todo.count);
        } @catch (NSException *ex) {
            WebLog(@"STORY_PREFETCH_ERR %@", ex.reason);
        }
        atomic_store(&gOIFStoryPrefetchBusy, 0);
    });
}

static NSString *OIFCleanRichText(NSString *rt) {
    if (![rt isKindOfClass:[NSString class]] || !rt.length) return @"";
    NSMutableString *out = [NSMutableString stringWithCapacity:rt.length];
    NSUInteger pos = 0, len = rt.length;
    while (pos < len) {
        NSRange openB = [rt rangeOfString:@"{" options:0 range:NSMakeRange(pos, len - pos)];
        if (openB.location == NSNotFound) {
            [out appendString:[rt substringFromIndex:pos]];
            break;
        }
        if (openB.location > pos) {
            [out appendString:[rt substringWithRange:NSMakeRange(pos, openB.location - pos)]];
        }
        NSUInteger afterOpen = NSMaxRange(openB);
        NSRange closeB = [rt rangeOfString:@"}" options:0 range:NSMakeRange(afterOpen, len - afterOpen)];
        if (closeB.location == NSNotFound) {
            [out appendString:[rt substringFromIndex:openB.location]];
            break;
        }
        NSString *inner = [rt substringWithRange:NSMakeRange(afterOpen, closeB.location - afterOpen)];
        NSRange pipe = [inner rangeOfString:@"|"];
        [out appendString:(pipe.location != NSNotFound) ? [inner substringToIndex:pipe.location] : inner];
        pos = NSMaxRange(closeB);
    }
    return [out copy];
}

static NSArray *OIFSanitizeNewsStories(NSArray *rawList, NSUInteger limit) {
    if (![rawList isKindOfClass:[NSArray class]] || !rawList.count) return @[];
    NSMutableArray *out = [NSMutableArray array];
    NSSet *allowedLinkTypes = [NSSet setWithArray:@[@"user", @"hashtag", @"location"]];
    NSUInteger idx = 0;
    for (id item in rawList) {
        if (out.count >= limit) break;
        idx++;
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *d = (NSDictionary *)item;
        NSDictionary *args = [d[@"args"] isKindOfClass:[NSDictionary class]] ? d[@"args"] : nil;
        if (!args) continue;

        NSString *text = [args[@"text"] isKindOfClass:[NSString class]] ? args[@"text"] : nil;
        BOOL usedRich = NO;
        if (!text.length && [args[@"rich_text"] isKindOfClass:[NSString class]]) {
            text = OIFCleanRichText(args[@"rich_text"]);
            usedRich = YES;
        }
        if (!text.length) continue;

        NSString *profImg = [args[@"profile_image"] isKindOfClass:[NSString class]] ? args[@"profile_image"] : nil;
        if (!profImg.length || ![profImg hasPrefix:@"http"]) continue;

        NSMutableDictionary *cArgs = [NSMutableDictionary dictionary];
        cArgs[@"text"] = text;
        cArgs[@"profile_image"] = profImg;
        if (args[@"profile_id"] && [args[@"profile_id"] respondsToSelector:@selector(longLongValue)]) {
            long long pidVal = [args[@"profile_id"] longLongValue];
            if (pidVal > 0) cArgs[@"profile_id"] = @(pidVal);
        }
        if ([args[@"profile_name"] isKindOfClass:[NSString class]] && ((NSString *)args[@"profile_name"]).length) cArgs[@"profile_name"] = args[@"profile_name"];

        double ts = [args[@"timestamp"] respondsToSelector:@selector(doubleValue)]
            ? [args[@"timestamp"] doubleValue] : [[NSDate date] timeIntervalSince1970];
        cArgs[@"timestamp"] = @(ts);

        if (NO && !usedRich && [args[@"links"] isKindOfClass:[NSArray class]]) {
            NSMutableArray *cLinks = [NSMutableArray array];
            for (id lk in (NSArray *)args[@"links"]) {
                if (![lk isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *ld = (NSDictionary *)lk;
                NSString *lt = [ld[@"type"] isKindOfClass:[NSString class]] ? ld[@"type"] : nil;
                NSString *lid = ld[@"id"] ? [ld[@"id"] description] : nil;
                if (!lt.length || ![allowedLinkTypes containsObject:lt] || !lid.length) continue;
                NSInteger st = [ld[@"start"] respondsToSelector:@selector(integerValue)] ? [ld[@"start"] integerValue] : -1;
                NSInteger en = [ld[@"end"] respondsToSelector:@selector(integerValue)] ? [ld[@"end"] integerValue] : -1;
                if (st >= 0 && en > st && (NSUInteger)en <= text.length) {
                    [cLinks addObject:@{@"start": @(st), @"end": @(en), @"type": lt, @"id": lid}];
                }
            }
            if (cLinks.count) cArgs[@"links"] = cLinks;
        }

        NSMutableArray *cMedia = [NSMutableArray array];
        if (NO && [args[@"media"] isKindOfClass:[NSArray class]]) {
            for (id mm in (NSArray *)args[@"media"]) {
                if (![mm isKindOfClass:[NSDictionary class]]) continue;
                NSString *mid = mm[@"id"] ? [mm[@"id"] description] : nil;
                NSString *mimg = [mm[@"image"] isKindOfClass:[NSString class]] ? mm[@"image"] : nil;
                if (mid.length && mimg.length && [mimg hasPrefix:@"http"]) {
                    [cMedia addObject:@{@"id": mid, @"image": mimg}];
                }
            }
            if (cMedia.count) cArgs[@"media"] = cMedia;
        }

        BOOL hasInlineFollow = NO;
        if (NO && [args[@"inline_follow"] isKindOfClass:[NSDictionary class]]) {
            NSDictionary *inl = args[@"inline_follow"];
            NSDictionary *ui = [inl[@"user_info"] isKindOfClass:[NSDictionary class]] ? inl[@"user_info"] : nil;
            NSString *upk = ui ? ([ui[@"pk"] description] ?: [ui[@"id"] description]) : nil;
            NSString *uname = (ui && [ui[@"username"] isKindOfClass:[NSString class]]) ? ui[@"username"] : nil;
            if (upk.length && uname.length) {
                NSMutableDictionary *su = [@{
                    @"pk": upk,
                    @"id": upk,
                    @"username": uname,
                    @"full_name": [ui[@"full_name"] isKindOfClass:[NSString class]] ? ui[@"full_name"] : @"",
                    @"is_private": @([ui[@"is_private"] respondsToSelector:@selector(boolValue)] ? [ui[@"is_private"] boolValue] : NO)
                } mutableCopy];
                if ([ui[@"profile_pic_url"] isKindOfClass:[NSString class]]) su[@"profile_pic_url"] = ui[@"profile_pic_url"];
                cArgs[@"inline_follow"] = @{
                    @"user_info": su,
                    @"following": @([inl[@"following"] respondsToSelector:@selector(boolValue)] ? [inl[@"following"] boolValue] : NO),
                    @"outgoing_request": @([inl[@"outgoing_request"] respondsToSelector:@selector(boolValue)] ? [inl[@"outgoing_request"] boolValue] : NO)
                };
                hasInlineFollow = YES;
            }
        }

        NSInteger v75Type = hasInlineFollow ? 3 : 1;
        NSString *pk = [d[@"pk"] description];
        if (!pk.length) pk = [args[@"tuuid"] description];
        if (!pk.length) pk = [NSString stringWithFormat:@"oif_n_%lu_%lld", (unsigned long)idx, (long long)ts];

        [out addObject:@{
            @"pk": pk,
            @"type": @(v75Type),
            @"story_type": @(v75Type),
            @"args": cArgs
        }];
    }
    return [out copy];
}

static NSDictionary *OIFSanitizeNewsInboxForV75(NSDictionary *clean) {
    NSArray *rawNew = [clean[@"new_stories"] isKindOfClass:[NSArray class]] ? clean[@"new_stories"] : @[];
    NSArray *rawOld = [clean[@"old_stories"] isKindOfClass:[NSArray class]] ? clean[@"old_stories"] : @[];
    if (rawOld.count && [rawOld.firstObject isKindOfClass:[NSDictionary class]]) {
        NSDictionary *s0 = rawOld.firstObject;
        NSDictionary *a0 = [s0[@"args"] isKindOfClass:[NSDictionary class]] ? s0[@"args"] : @{};
        WebLog(@"NEWS_RAW0 type=%@ stype=%@ argsKeys=%@",
               s0[@"type"] ?: @"?", s0[@"story_type"] ?: @"?",
               [[a0 allKeys] componentsJoinedByString:@","]);
    }
    NSArray *cNew = OIFSanitizeNewsStories(rawNew, 50);
    NSArray *cOld = OIFSanitizeNewsStories(rawOld, 200);
    NSMutableDictionary *cCounts = [NSMutableDictionary dictionary];
    if ([clean[@"counts"] isKindOfClass:[NSDictionary class]]) {
        [(NSDictionary *)clean[@"counts"] enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) {
            (void)stop;
            if ([k isKindOfClass:[NSString class]] && [v isKindOfClass:[NSNumber class]]) cCounts[k] = v;
        }];
    }
    WebLog(@"NEWS_INBOX_CLEAN new=%lu/%lu old=%lu/%lu",
           (unsigned long)cNew.count, (unsigned long)rawNew.count,
           (unsigned long)cOld.count, (unsigned long)rawOld.count);
    NSMutableDictionary *res = [@{
        @"new_stories": cNew,
        @"old_stories": cOld,
        @"friend_request_stories": @[],
        @"counts": cCounts,
        @"auto_load_more_enabled": @NO,
        @"status": @"ok"
    } mutableCopy];
    id nmid = clean[@"next_max_id"];
    if (nmid && ![nmid isKindOfClass:[NSNull class]]) {
        NSString *nmidStr = [nmid description];
        if (nmidStr.length) {
            res[@"next_max_id"] = nmidStr;
            res[@"auto_load_more_enabled"] = @YES;
        }
    }
    return [res copy];
}

static _Atomic(int) gOIFPushRegSeen = 0;

static NSString *OIFBearerTokenForUID(NSString *uid) {
    NSString *u = uid.length ? uid : (AnyIGCookieValue(@"ds_user_id") ?: @"");
    NSString *sess = AnyIGCookieValue(@"sessionid") ?: @"";
    if (!u.length || !sess.length) return nil;
    NSData *jb = [NSJSONSerialization dataWithJSONObject:@{@"ds_user_id": u, @"sessionid": sess} options:0 error:nil];
    return jb.length ? [@"Bearer IGT:2:" stringByAppendingString:[jb base64EncodedStringWithOptions:0]] : nil;
}

static NSData *OIFSendPushRegister(NSDictionary *params, NSString *srcTag, NSInteger *outCode) {
    if (outCode) *outCode = 0;
    NSString *uid = CookieValue(@"ds_user_id");
    NSString *session = CookieValue(@"sessionid");
    if (!uid.length || [uid rangeOfCharacterFromSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]].location != NSNotFound ||
        !session.length) {
        WebLog(@"PUSH_REG_SKIP_NO_SESSION(%@)", srcTag);
        return nil;
    }
    NSMutableDictionary *cp = [NSMutableDictionary dictionary];
    NSSet *skip = [NSSet setWithArray:@[@"signed_body", @"_csrftoken", @"_uid", @"_uuid"]];
    for (NSString *k in params) {
        if ([skip containsObject:k]) continue;
        id rv = params[k];
        cp[k] = [rv isKindOfClass:[NSString class]] ? (NSString *)rv : (rv ? [rv description] : @"");
    }

    NSString *devType = [cp[@"device_type"] length] ? cp[@"device_type"] : @"ios";
    if ([devType rangeOfString:@"voip" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        WebLog(@"PUSH_REG_SKIP_VOIP(%@) type=%@", srcTag, devType);
        if (outCode) *outCode = 200;
        return [@"{\"status\":\"ok\"}" dataUsingEncoding:NSUTF8StringEncoding];
    }
    cp[@"device_type"] = @"ios";

    NSString *rawTok = cp[@"device_token"] ?: @"";
    NSString *cleanTok = [[[rawTok stringByReplacingOccurrencesOfString:@"<" withString:@""]
                                   stringByReplacingOccurrencesOfString:@">" withString:@""]
                                   stringByReplacingOccurrencesOfString:@" " withString:@""];
    if (cleanTok.length) cp[@"device_token"] = cleanTok;

    NSString *guid = [cp[@"guid"] length] ? cp[@"guid"] :
                     ([cp[@"device_id"] length] ? cp[@"device_id"] :
                      ([[[UIDevice currentDevice] identifierForVendor] UUIDString] ?: @"00000000-0000-0000-0000-000000000000"));
    if (![cp[@"guid"] length]) cp[@"guid"] = guid;
    if (![cp[@"phone_id"] length]) cp[@"phone_id"] = guid;
    if (![cp[@"device_id"] length]) cp[@"device_id"] = guid;
    if (![cp[@"is_main_push_channel"] length]) {
        BOOL isMain = ([devType rangeOfString:@"voip" options:NSCaseInsensitiveSearch].location == NSNotFound);
        cp[@"is_main_push_channel"] = isMain ? @"true" : @"false";
    }
    if (![cp[@"device_sub_type"] length]) cp[@"device_sub_type"] = @"0";

    WebLog(@"PUSH_REG_IN(%@) type=%@ tokLen=%lu",
           srcTag, devType, (unsigned long)cleanTok.length);

    NSString *csrf = CookieValue(@"csrftoken") ?: @"";
    cp[@"users"] = [NSString stringWithFormat:@"[\"%@\"]", uid];
    NSString *mid = CookieValue(@"mid") ?: @"";
    // Device identifiers are taken dynamically from cookies/UIDevice
    cp[@"is_main_push_channel"] = @"true";
    cp[@"family_device_id"] = guid;
    cp[@"_uuid"] = guid;
    if (uid.length) cp[@"_uid"] = uid;
    if (csrf.length) cp[@"_csrftoken"] = csrf;

    NSMutableArray *pairs = [NSMutableArray array];
    for (NSString *k in cp) {
        [pairs addObject:[NSString stringWithFormat:@"%@=%@", FormEncode(k), FormEncode(cp[k])]];
    }
    NSData *bodyData = [[pairs componentsJoinedByString:@"&"] dataUsingEncoding:NSUTF8StringEncoding];
    NSString *mobUA = @"Instagram 312.0.0.22.114 (iPhone14,3; iOS 17_2; en_US; en; scale=3.00; 1284x2778; 550915295)";

    // 1. Сначала напрямую на https://i.instagram.com/api/v1/push/register/ с настоящим iOS App ID
    NSMutableArray<NSHTTPCookie *> *igCookies = [NSMutableArray array];
    for (NSHTTPCookie *ck in [[NSHTTPCookieStorage sharedHTTPCookieStorage] cookies]) {
        if ([ck.domain rangeOfString:@"instagram.com" options:NSCaseInsensitiveSearch].location != NSNotFound && ck.value.length) {
            [igCookies addObject:ck];
        }
    }
    NSString *cookieHdr = [NSHTTPCookie requestHeaderFieldsWithCookies:igCookies][@"Cookie"];
    NSMutableURLRequest *ireq = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://i.instagram.com/api/v1/push/register/"]];
    ireq.HTTPMethod = @"POST";
    ireq.HTTPBody = bodyData;
    [ireq setValue:mobUA forHTTPHeaderField:@"User-Agent"];
    [ireq setValue:@"124024574287414" forHTTPHeaderField:@"X-IG-App-ID"];
    NSData *sessionJSON = [NSJSONSerialization dataWithJSONObject:@{@"ds_user_id": uid, @"sessionid": session}
                                                         options:0 error:nil];
    NSString *bearerTok = sessionJSON.length
        ? [@"Bearer IGT:2:" stringByAppendingString:[sessionJSON base64EncodedStringWithOptions:0]] : nil;
    if (uid.length) [ireq setValue:uid forHTTPHeaderField:@"IG-U-DS-USER-ID"];
    if (bearerTok.length) [ireq setValue:bearerTok forHTTPHeaderField:@"Authorization"];
    if (mid.length) [ireq setValue:mid forHTTPHeaderField:@"X-MID"];
    [ireq setValue:guid forHTTPHeaderField:@"X-IG-Device-ID"];
    [ireq setValue:@"3brTvw==" forHTTPHeaderField:@"X-IG-Capabilities"];
    [ireq setValue:@"application/x-www-form-urlencoded; charset=UTF-8" forHTTPHeaderField:@"Content-Type"];
    if (csrf.length) [ireq setValue:csrf forHTTPHeaderField:@"X-CSRFToken"];
    if (!bearerTok.length && cookieHdr.length) [ireq setValue:cookieHdr forHTTPHeaderField:@"Cookie"];
    WebLog(@"PUSH_REG_BODY(%@) bearer=%d keys=%@", srcTag, bearerTok.length > 0, [cp allKeys]);

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.HTTPShouldSetCookies = NO;
    cfg.timeoutIntervalForRequest = 10.0;
    NSURLSession *sess = [NSURLSession sessionWithConfiguration:cfg];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *resp1 = nil;
    __block NSInteger code1 = 0;
    __block NSError *err1 = nil;
    [[sess dataTaskWithRequest:ireq completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        resp1 = d;
        code1 = [r isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)r).statusCode : 0;
        err1 = e;
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10.0 * NSEC_PER_SEC)));
    [sess finishTasksAndInvalidate];

    NSString *s1 = resp1.length ? ([[NSString alloc] initWithData:resp1 encoding:NSUTF8StringEncoding] ?: @"") : @"";
    if (s1.length > 220) s1 = [s1 substringToIndex:220];
    WebLog(@"PUSH_REG_IOS(%@) type=%@ http=%ld err=%@ body=%@",
           srcTag, devType, (long)code1, err1.localizedDescription ?: @"none", s1);
    if (code1 == 200 && [s1 rangeOfString:@"\"ok\""].location != NSNotFound) {
        if (outCode) *outCode = code1;
        return resp1;
    }

    // 2. Fallback на www.instagram.com с теми же полными полями
    NSMutableDictionary *hdrsM = [NSMutableDictionary dictionaryWithDictionary:@{
        @"User-Agent": mobUA,
        @"X-IG-App-ID": @"124024574287414",
        @"X-ASBD-ID": @"129477",
        @"X-IG-WWW-Claim": @"0",
        @"X-Requested-With": @"XMLHttpRequest",
        @"Referer": @"https://www.instagram.com/",
        @"Origin": @"https://www.instagram.com"
    }];
    if (bearerTok.length) hdrsM[@"Authorization"] = bearerTok;
    if (mid.length) hdrsM[@"X-MID"] = mid;
    hdrsM[@"IG-U-DS-USER-ID"] = uid;
    hdrsM[@"X-IG-Device-ID"] = guid;
    NSDictionary *hdrs = hdrsM;
    NSInteger code2 = 0;
    NSError *err2 = nil;
    NSData *resp2 = OIFWebRequest(@"POST", @"/api/v1/push/register/", @"application/x-www-form-urlencoded", bodyData, hdrs, &code2, &err2);
    NSString *s2 = resp2.length ? ([[NSString alloc] initWithData:resp2 encoding:NSUTF8StringEncoding] ?: @"") : @"";
    if (s2.length > 220) s2 = [s2 substringToIndex:220];
    WebLog(@"PUSH_REG_WWW(%@) type=%@ http=%ld body=%@", srcTag, devType, (long)code2, s2);
    if (outCode) *outCode = code2;
    return (code2 == 200 && resp2.length) ? resp2 : resp1;
}



@interface OIFDirectArchiveNode : NSObject <NSCoding>
@property(nonatomic, strong) OIFDirectArchiveNode *next;
@property(nonatomic, copy) NSString *uploadID;
@property(nonatomic, strong) NSData *jpeg;
@property(nonatomic, copy) NSString *videoUploadID;
@property(nonatomic, strong) OIFDirectArchiveNode *videoComposition;
@property(nonatomic, strong) NSArray *clips;
@property(nonatomic, copy) NSString *clipUUID;
@property(nonatomic, copy) NSString *exportPath;
@property(nonatomic, strong) NSURL *renderedVideoURL;
@property(nonatomic, assign) BOOL muted;
@end

@implementation OIFDirectArchiveNode
- (instancetype)initWithCoder:(NSCoder *)coder {
    self = [super init];
    if (!self) return nil;

    // Each node owns one link on the verified permanent-photo archive path.
    for (NSString *key in @[
        @"IGDirectMutationRequest*mutationRequest",
        @"IGDirectMutationData*mutationData",
        @"IGDirectOutgoingMessagePayload*outgoingMessage",
        @"IGDirectOutgoingMessageContent*content",
        @"IGDirectOutgoingMessageMedia*media",
        @"IGDirectOutgoingMessagePermanentMedia*permanentMedia"
    ]) {
        if ([coder containsValueForKey:key]) {
            id child = [coder decodeObjectForKey:key];
            if ([child isKindOfClass:[OIFDirectArchiveNode class]]) self.next = child;
            break;
        }
    }
    if ([coder containsValueForKey:@"NSString*photoUploadId"]) {
        id value = [coder decodeObjectForKey:@"NSString*photoUploadId"];
        if ([value isKindOfClass:[NSString class]]) self.uploadID = value;
    }
    if ([coder containsValueForKey:@"NSData*imageData"]) {
        id value = [coder decodeObjectForKey:@"NSData*imageData"];
        if ([value isKindOfClass:[NSData class]]) self.jpeg = value;
    }
    if ([coder containsValueForKey:@"NSString*videoUploadId"]) {
        id value = [coder decodeObjectForKey:@"NSString*videoUploadId"];
        if ([value isKindOfClass:[NSString class]]) self.videoUploadID = value;
    }
    if ([coder containsValueForKey:@"IGVideoComposition*videoComposition"]) {
        id value = [coder decodeObjectForKey:@"IGVideoComposition*videoComposition"];
        if ([value isKindOfClass:[OIFDirectArchiveNode class]]) self.videoComposition = value;
    }
    if ([coder containsValueForKey:@"clips"]) {
        id value = [coder decodeObjectForKey:@"clips"];
        if ([value isKindOfClass:[NSArray class]]) self.clips = value;
    }
    if ([coder containsValueForKey:@"clipUUID"]) {
        id value = [coder decodeObjectForKey:@"clipUUID"];
        if ([value isKindOfClass:[NSString class]]) self.clipUUID = value;
    }
    if ([coder containsValueForKey:@"exportPath"]) {
        id value = [coder decodeObjectForKey:@"exportPath"];
        if ([value isKindOfClass:[NSString class]]) self.exportPath = value;
    }
    if ([coder containsValueForKey:@"renderedVideoURL"]) {
        id value = [coder decodeObjectForKey:@"renderedVideoURL"];
        if ([value isKindOfClass:[NSURL class]]) self.renderedVideoURL = value;
    }
    if ([coder containsValueForKey:@"shouldMuteAudio"]) {
        self.muted = [coder decodeBoolForKey:@"shouldMuteAudio"];
    } else if ([coder containsValueForKey:@"muted"]) {
        self.muted = [coder decodeBoolForKey:@"muted"];
    }
    return self;
}
- (void)encodeWithCoder:(NSCoder *)coder { (void)coder; }
@end

static NSData *OIFQueuedDirectJPEG(NSString *uid, NSString *uploadID) {
    NSCharacterSet *nonDigits =
        [[NSCharacterSet characterSetWithCharactersInString:@"0123456789"] invertedSet];
    if (!uid.length || !uploadID.length ||
        [uid rangeOfCharacterFromSet:nonDigits].location != NSNotFound ||
        [uploadID rangeOfCharacterFromSet:nonDigits].location != NSNotFound) return nil;

    NSString *support = [NSSearchPathForDirectoriesInDomains(
        NSApplicationSupportDirectory, NSUserDomainMask, YES) firstObject];
    NSString *dir = [support stringByAppendingPathComponent:@"DirectSQLiteDatabase"];
    NSString *path = [dir stringByAppendingPathComponent:[uid stringByAppendingString:@".db"]];
    sqlite3 *db = NULL;
    int rc = sqlite3_open_v2(path.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY, NULL);
    if (rc != SQLITE_OK) {
        NSFileManager *fm = [NSFileManager defaultManager];
        WebLog(@"DIRECT_JPEG_QUEUE open_rc=%d dir_exists=%d file_exists=%d readable=%d",
               rc, [fm fileExistsAtPath:dir], [fm fileExistsAtPath:path],
               [fm isReadableFileAtPath:path]);
        if (db) sqlite3_close(db);
        return nil;
    }

    sqlite3_busy_timeout(db, 500);
    sqlite3_stmt *stmt = NULL;
    // A byte match narrows the search. Only the decoded photoUploadId authorizes a match.
    const char *sql = "SELECT archive FROM mutations WHERE instr(archive, CAST(? AS BLOB)) > 0";
    NSData *found = nil;
    NSUInteger candidates = 0;
    NSString *stage = @"prepare";
    rc = sqlite3_prepare_v2(db, sql, -1, &stmt, NULL);
    if (rc == SQLITE_OK)
        rc = sqlite3_bind_text(stmt, 1, uploadID.UTF8String, -1, SQLITE_TRANSIENT);

    if (rc == SQLITE_OK) {
        while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) {
            candidates++;
            @autoreleasepool {
                const void *bytes = sqlite3_column_blob(stmt, 0);
                int size = sqlite3_column_bytes(stmt, 0);
                if (!bytes || size <= 0) continue;
                NSData *archive = [NSData dataWithBytes:bytes length:(NSUInteger)size];
                @try {
                    stage = @"archive-root";
                    NSKeyedUnarchiver *reader =
                        [[NSKeyedUnarchiver alloc] initForReadingWithData:archive];
                    for (NSString *name in @[
                        @"IGDirectMutationRequestState", @"IGDirectMutationRequest",
                        @"IGDirectMutationData", @"IGDirectOutgoingMessagePayload",
                        @"IGDirectOutgoingMessageContent", @"IGDirectOutgoingMessageMedia",
                        @"IGDirectOutgoingMessagePermanentMedia"
                    ]) {
                        [reader setClass:[OIFDirectArchiveNode class] forClassName:name];
                    }
                    id root = [reader decodeObjectForKey:@"root"];
                    [reader finishDecoding];
                    if (![root isKindOfClass:[OIFDirectArchiveNode class]]) continue;

                    OIFDirectArchiveNode *node = root;
                    NSUInteger depth = 0;
                    while (node.next && depth < 6) {
                        node = node.next;
                        depth++;
                    }
                    stage = [NSString stringWithFormat:@"archive-depth-%lu", (unsigned long)depth];
                    if (depth != 6 || ![node.uploadID isEqualToString:uploadID]) continue;
                    stage = @"archive-imageData";
                    NSData *jpeg = node.jpeg;
                    if (![jpeg isKindOfClass:[NSData class]] || jpeg.length < 3) continue;
                    const unsigned char *p = jpeg.bytes;
                    if (p[0] == 0xff && p[1] == 0xd8 && p[2] == 0xff) found = jpeg;
                } @catch (NSException *ex) {
                    WebLog(@"DIRECT_JPEG_QUEUE decode_error=%@ field=%@", ex.name, stage);
                }
            }
            if (found) break;
        }
    }
    sqlite3_finalize(stmt);
    sqlite3_close(db);
    WebLog(@"DIRECT_JPEG_QUEUE candidates=%lu bytes=%lu rc=%d field=%@",
           (unsigned long)candidates, (unsigned long)found.length, rc, stage);
    return found;
}


// Called on the Direct bridge worker. Keep the session's delegate queue independent.
static NSDictionary *OIFVideoAttachmentHTTP(NSMutableURLRequest *request, NSURL *file,
                                            NSString *phase) {
    static NSURLSession *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        cfg.HTTPCookieStorage = [NSHTTPCookieStorage sharedHTTPCookieStorage];
        cfg.timeoutIntervalForRequest = 60;
        cfg.timeoutIntervalForResource = 180;
        session = [NSURLSession sessionWithConfiguration:cfg];
    });
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSDictionary *reply = nil;
    void (^complete)(NSData *, NSURLResponse *, NSError *) =
        ^(NSData *data, NSURLResponse *response, NSError *error) {
            NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]]
                ? [(NSHTTPURLResponse *)response statusCode] : 0;
            id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            NSDictionary *dict = [json isKindOfClass:[NSDictionary class]] ? json : nil;
            if (!error && status >= 200 && status < 300) reply = dict;
            WebLog(@"DIRECT_VIDEO_HTTP phase=%@ http=%ld error=%ld keys=%@",
                   phase, (long)status, (long)error.code,
                   [[dict allKeys] componentsJoinedByString:@","] ?: @"");
            dispatch_semaphore_signal(done);
        };
    NSURLSessionTask *task;
    if (file)
        task = [session uploadTaskWithRequest:request fromFile:file completionHandler:complete];
    else
        task = [session dataTaskWithRequest:request completionHandler:complete];
    [task resume];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 185LL * NSEC_PER_SEC))) {
        [task cancel];
        WebLog(@"DIRECT_VIDEO_TIMEOUT phase=%@", phase);
        return nil;
    }
    return reply;
}

static NSString *OIFQueuedDirectVideoPath(NSString *uid, NSString *uploadID, BOOL *outMuted) {
    if (outMuted) *outMuted = NO;
    NSCharacterSet *nonDigits =
        [[NSCharacterSet characterSetWithCharactersInString:@"0123456789"] invertedSet];
    if (!uid.length || !uploadID.length ||
        [uid rangeOfCharacterFromSet:nonDigits].location != NSNotFound ||
        [uploadID rangeOfCharacterFromSet:nonDigits].location != NSNotFound) return nil;

    NSString *support = [NSSearchPathForDirectoriesInDomains(
        NSApplicationSupportDirectory, NSUserDomainMask, YES) firstObject];
    NSString *dbPath = [[support stringByAppendingPathComponent:@"DirectSQLiteDatabase"]
                        stringByAppendingPathComponent:[uid stringByAppendingString:@".db"]];
    sqlite3 *db = NULL;
    int rc = sqlite3_open_v2(dbPath.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY, NULL);
    if (rc != SQLITE_OK) {
        WebLog(@"DIRECT_VIDEO_QUEUE open_rc=%d", rc);
        if (db) sqlite3_close(db);
        return nil;
    }

    sqlite3_busy_timeout(db, 500);
    sqlite3_stmt *stmt = NULL;
    const char *sql = "SELECT archive FROM mutations WHERE instr(archive, CAST(? AS BLOB)) > 0";
    NSString *foundPath = nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    rc = sqlite3_prepare_v2(db, sql, -1, &stmt, NULL);
    if (rc == SQLITE_OK)
        rc = sqlite3_bind_text(stmt, 1, uploadID.UTF8String, -1, SQLITE_TRANSIENT);

    if (rc == SQLITE_OK) {
        while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) {
            @autoreleasepool {
                const void *bytes = sqlite3_column_blob(stmt, 0);
                int size = sqlite3_column_bytes(stmt, 0);
                if (!bytes || size <= 0) continue;
                NSData *archive = [NSData dataWithBytes:bytes length:(NSUInteger)size];
                @try {
                    NSKeyedUnarchiver *reader = [[NSKeyedUnarchiver alloc] initForReadingWithData:archive];
                    for (NSString *name in @[
                        @"IGDirectMutationRequestState", @"IGDirectMutationRequest",
                        @"IGDirectMutationData", @"IGDirectOutgoingMessagePayload",
                        @"IGDirectOutgoingMessageContent", @"IGDirectOutgoingMessageMedia",
                        @"IGDirectOutgoingMessagePermanentMedia", @"IGVideoComposition", @"IGVideoClip"
                    ]) {
                        [reader setClass:[OIFDirectArchiveNode class] forClassName:name];
                    }
                    id root = [reader decodeObjectForKey:@"root"];
                    [reader finishDecoding];
                    if (![root isKindOfClass:[OIFDirectArchiveNode class]]) continue;

                    OIFDirectArchiveNode *node = root;
                    NSUInteger depth = 0;
                    while (node.next && depth < 6) {
                        node = node.next;
                        depth++;
                    }
                    if (depth != 6 || ![node.videoUploadID isEqualToString:uploadID]) continue;
                    OIFDirectArchiveNode *comp = node.videoComposition;
                    if (!comp) continue;
                    if (outMuted && comp.muted) *outMuted = YES;

                    if (comp.renderedVideoURL.isFileURL && [fm isReadableFileAtPath:comp.renderedVideoURL.path]) {
                        foundPath = comp.renderedVideoURL.path;
                        break;
                    }
                    id firstClip = comp.clips.firstObject;
                    if ([firstClip isKindOfClass:[OIFDirectArchiveNode class]]) {
                        OIFDirectArchiveNode *clip = (OIFDirectArchiveNode *)firstClip;
                        if (outMuted && clip.muted) *outMuted = YES;
                        if (clip.exportPath.length && [fm isReadableFileAtPath:clip.exportPath]) {
                            foundPath = clip.exportPath;
                            break;
                        }
                        NSString *cuuid = clip.clipUUID;
                        NSCharacterSet *bad = [[NSCharacterSet characterSetWithCharactersInString:
                            @"0123456789abcdefABCDEF-"] invertedSet];
                        if (cuuid.length >= 8 && cuuid.length <= 64 &&
                            [cuuid rangeOfCharacterFromSet:bad].location == NSNotFound) {
                            NSString *cand = [support stringByAppendingPathComponent:
                                [NSString stringWithFormat:@"Instagram/SerializedVideos/%@.mp4", cuuid]];
                            if ([fm isReadableFileAtPath:cand]) {
                                foundPath = cand;
                                break;
                            }
                        }
                    }
                } @catch (NSException *ex) {
                    WebLog(@"DIRECT_VIDEO_QUEUE decode_err=%@", ex.name);
                }
            }
            if (foundPath) break;
        }
    }
    sqlite3_finalize(stmt);
    sqlite3_close(db);
    WebLog(@"DIRECT_VIDEO_QUEUE found=%d id=%@", foundPath != nil, uploadID);
    return foundPath;
}

static NSString *OIFSendDirectVideo(NSString *uid, NSString *uploadID, BOOL *outMuted) {
    NSString *path = OIFQueuedDirectVideoPath(uid, uploadID, outMuted);
    if (!path.length) return nil;
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
    if (size < 1024) {
        WebLog(@"DIRECT_VIDEO_FILE bad_size=%llu", size);
        return nil;
    }

    NSString *hex = [[[[NSUUID UUID] UUIDString] stringByReplacingOccurrencesOfString:@"-" withString:@""] lowercaseString];
    long long ms = (long long)([[NSDate date] timeIntervalSince1970] * 1000);
    NSString *entity = [NSString stringWithFormat:@"%@-0-%llu-%lld-%lld", hex, size, ms, ms];
    NSURL *url = [NSURL URLWithString:[@"https://rupload.instagram.com/messenger_video/"
                                       stringByAppendingString:entity]];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPShouldHandleCookies = YES;
    [request setValue:kWebUA forHTTPHeaderField:@"User-Agent"];
    [request setValue:@"936619743392459" forHTTPHeaderField:@"X-IG-App-ID"];
    [request setValue:@"FILE_ATTACHMENT" forHTTPHeaderField:@"video_type"];
    [request setValue:@"0" forHTTPHeaderField:@"segment-start-offset"];
    [request setValue:@"3" forHTTPHeaderField:@"segment-type"];
    [request setValue:@"2" forHTTPHeaderField:@"ephemeral_media_view_mode"];
    [request setValue:@"{}" forHTTPHeaderField:@"ig_raven_metadata"];
    [request setValue:[NSString stringWithFormat:@"%@_%@_Mixed_0", uploadID,
        [[hex substringToIndex:12] uppercaseString]] forHTTPHeaderField:@"x_fb_video_waterfall_id"];

    NSDictionary *probe = OIFVideoAttachmentHTTP(request, nil, @"offset");
    if (![[probe[@"offset"] description] isEqualToString:@"0"]) {
        WebLog(@"DIRECT_VIDEO_NO_ZERO_OFFSET");
        return nil;
    }

    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!fh) return nil;
    const unsigned long long kChunkSize = 512 * 1024;
    unsigned long long curOffset = 0;
    NSDictionary *result = nil;
    while (curOffset < size) {
        [fh seekToFileOffset:curOffset];
        NSData *chunk = [fh readDataOfLength:(NSUInteger)MIN(kChunkSize, size - curOffset)];
        if (!chunk.length) break;
        NSDictionary *chunkRes = nil;
        for (int attempt = 0; attempt < 3 && !chunkRes; attempt++) {
            NSMutableURLRequest *creq = [request mutableCopy];
            creq.HTTPMethod = @"POST";
            creq.HTTPBody = chunk;
            [creq setValue:@"application/octet-stream" forHTTPHeaderField:@"Content-Type"];
            [creq setValue:@"video/mp4" forHTTPHeaderField:@"X-Entity-Type"];
            [creq setValue:entity forHTTPHeaderField:@"X-Entity-Name"];
            [creq setValue:[NSString stringWithFormat:@"%llu", size] forHTTPHeaderField:@"X-Entity-Length"];
            [creq setValue:[NSString stringWithFormat:@"%llu", curOffset] forHTTPHeaderField:@"Offset"];
            NSString *ph = [NSString stringWithFormat:@"chunk_%llu", curOffset];
            chunkRes = OIFVideoAttachmentHTTP(creq, nil, ph);
        }
        if (!chunkRes) { [fh closeFile]; return nil; }
        result = chunkRes;
        if (result[@"media_id"]) break;
        curOffset += chunk.length;
    }
    [fh closeFile];

    id rawID = result[@"media_id"];
    if (![rawID isKindOfClass:[NSString class]] && ![rawID isKindOfClass:[NSNumber class]]) return nil;
    NSString *mediaID = [rawID description];
    if (!mediaID.length || [mediaID isEqualToString:@"0"] ||
        [mediaID rangeOfCharacterFromSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]].location != NSNotFound)
        return nil;
    return mediaID;
}

static NSData *OIFDirectAPIRequest(NSString *method, NSString *path, NSData *body, NSString *contentType, NSString *tag, NSInteger *outCode) {
    if (outCode) *outCode = 0;
    static NSURLSession *gOIFDirectSession = nil;
    static dispatch_once_t onceTok;
    dispatch_once(&onceTok, ^{
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.HTTPShouldSetCookies = NO;
        cfg.HTTPCookieStorage = nil;
        cfg.timeoutIntervalForRequest = 12.0;
        cfg.timeoutIntervalForResource = 20.0;
        cfg.HTTPMaximumConnectionsPerHost = 4;
        gOIFDirectSession = [NSURLSession sessionWithConfiguration:cfg];
    });

    NSString *csrf = AnyIGCookieValue(@"csrftoken") ?: @"";
    NSString *uid = AnyIGCookieValue(@"ds_user_id") ?: @"";
    NSString *sess = AnyIGCookieValue(@"sessionid") ?: @"";
    NSString *mid = AnyIGCookieValue(@"mid") ?: @"";

    NSMutableDictionary<NSString *, NSHTTPCookie *> *byName = [NSMutableDictionary dictionary];
    for (NSHTTPCookie *ck in [[NSHTTPCookieStorage sharedHTTPCookieStorage] cookies]) {
        if ([ck.domain rangeOfString:@"instagram.com" options:NSCaseInsensitiveSearch].location != NSNotFound && ck.value.length) {
            if (!byName[ck.name]) byName[ck.name] = ck;
        }
    }
    NSString *cookieHdr = [NSHTTPCookie requestHeaderFieldsWithCookies:[byName allValues]][@"Cookie"] ?: @"";

    NSString *urlStr = [@"https://i.instagram.com" stringByAppendingString:(path ?: @"/")];
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) return nil;

    NSString *mobUA = @"Instagram 312.0.0.22.114 (iPhone14,3; iOS 17_2; en_US; en; scale=3.00; 1284x2778; 550915295)";
    NSString *guid = [[[UIDevice currentDevice] identifierForVendor] UUIDString] ?: @"00000000-0000-0000-0000-000000000000";

    NSString *bearerTok = nil;
    if (uid.length && sess.length) {
        NSData *jb = [NSJSONSerialization dataWithJSONObject:@{@"ds_user_id": uid, @"sessionid": sess} options:0 error:nil];
        if (jb.length) {
            bearerTok = [@"Bearer IGT:2:" stringByAppendingString:[jb base64EncodedStringWithOptions:0]];
        }
    }
    if (!bearerTok.length) bearerTok = OIFBearerTokenForUID(uid);

    NSData * (^runOnce)(BOOL, NSInteger *) = ^NSData *(BOOL useMobileApp, NSInteger *stOut) {
        NSMutableURLRequest *rq = [NSMutableURLRequest requestWithURL:url];
        rq.HTTPMethod = method ?: @"GET";
        if (body.length) {
            rq.HTTPBody = body;
            if (contentType.length) [rq setValue:contentType forHTTPHeaderField:@"Content-Type"];
        }
        if (!useMobileApp) {
            [rq setValue:kWebUA forHTTPHeaderField:@"User-Agent"];
            [rq setValue:@"936619743392459" forHTTPHeaderField:@"X-IG-App-ID"];
            [rq setValue:@"129477" forHTTPHeaderField:@"X-ASBD-ID"];
            [rq setValue:@"0" forHTTPHeaderField:@"X-IG-WWW-Claim"];
            [rq setValue:@"XMLHttpRequest" forHTTPHeaderField:@"X-Requested-With"];
            [rq setValue:@"https://www.instagram.com/" forHTTPHeaderField:@"Referer"];
            [rq setValue:@"https://www.instagram.com" forHTTPHeaderField:@"Origin"];
            if (csrf.length) [rq setValue:csrf forHTTPHeaderField:@"X-CSRFToken"];
            if (cookieHdr.length) [rq setValue:cookieHdr forHTTPHeaderField:@"Cookie"];
        } else {
            NSString *uaToUse = ([tag isEqualToString:@"comments"]) ? @"Instagram 410.1.0 (iPhone14,3; iOS 17_2; ru_RU; ru; scale=3.00; 1284x2778; 849447290)" : mobUA;
            [rq setValue:uaToUse forHTTPHeaderField:@"User-Agent"];
            [rq setValue:@"124024574287414" forHTTPHeaderField:@"X-IG-App-ID"];
            [rq setValue:@"3brTvw==" forHTTPHeaderField:@"X-IG-Capabilities"];
            [rq setValue:guid forHTTPHeaderField:@"X-IG-Device-ID"];
            if (uid.length) [rq setValue:uid forHTTPHeaderField:@"IG-U-DS-USER-ID"];
            if (mid.length) [rq setValue:mid forHTTPHeaderField:@"X-MID"];
            if (csrf.length) [rq setValue:csrf forHTTPHeaderField:@"X-CSRFToken"];
            if (bearerTok.length) [rq setValue:bearerTok forHTTPHeaderField:@"Authorization"];
            else if (cookieHdr.length) [rq setValue:cookieHdr forHTTPHeaderField:@"Cookie"];
        }

        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block NSData *respData = nil;
        __block NSInteger stCode = 0;
        __block NSError *reqErr = nil;
        [[gOIFDirectSession dataTaskWithRequest:rq completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            respData = d;
            stCode = [r isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)r).statusCode : 0;
            reqErr = e;
            dispatch_semaphore_signal(sem);
        }] resume];
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12.0 * NSEC_PER_SEC)));
        if (stOut) *stOut = stCode;
        if (stCode == 200 && respData.length) {
            WebLog(@"DIRECT_HTTP_OK(%@) mob=%d len=%lu", tag ?: @"?", useMobileApp, (unsigned long)respData.length);
        } else {
            NSString *snip = respData.length ? ([[NSString alloc] initWithData:respData encoding:NSUTF8StringEncoding] ?: @"") : @"";
            if (snip.length > 220) snip = [snip substringToIndex:220];
            WebLog(@"DIRECT_HTTP(%@) mob=%d http=%ld len=%lu err=%@ body=%@",
                   tag ?: @"?", useMobileApp, (long)stCode, (unsigned long)respData.length,
                   reqErr.localizedDescription ?: @"none", snip);
        }
        return respData;
    };

    NSInteger c1 = 0;
    NSData *d1 = runOnce(YES, &c1);
    if (outCode) *outCode = c1;
    return d1;
}

static NSString *OIFASCIIFormEncode(NSString *str) {
    if (!str.length) return @"";
    static NSCharacterSet *allowed = nil;
    static dispatch_once_t onceEnc;
    dispatch_once(&onceEnc, ^{
        allowed = [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    });
    return [str stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: @"";
}

static NSDictionary *OIFNormalizeDirectItemForV75(NSDictionary *rawItem, NSMutableSet<NSString *> *seenTypes) {
    if (![rawItem isKindOfClass:[NSDictionary class]]) return rawItem;
    NSMutableDictionary *it = [rawItem mutableCopy];
    NSString *itype = [it[@"item_type"] isKindOfClass:[NSString class]] ? it[@"item_type"] : @"";
    if (itype.length && seenTypes) [seenTypes addObject:itype];
    if ([itype isEqualToString:@"xma_clip"] || [itype isEqualToString:@"xma_media_share"]) {
        NSArray *arr = [it[itype] isKindOfClass:[NSArray class]] ? it[itype] : nil;
        NSDictionary *x0 = [arr.firstObject isKindOfClass:[NSDictionary class]] ? arr.firstObject : nil;
        if (x0) {
            BOOL isClip = [itype isEqualToString:@"xma_clip"];
            NSString *targetURL = [x0[@"target_url"] isKindOfClass:[NSString class]] ? x0[@"target_url"] : @"";
            NSString *mediaPK = it[@"original_media_igid"] ? [it[@"original_media_igid"] description] : @"";
            NSString *authorPK = @"0";
            NSString *code = @"";

            NSURLComponents *uc = targetURL.length ? [NSURLComponents componentsWithString:targetURL] : nil;
            for (NSURLQueryItem *qi in uc.queryItems) {
                if ([qi.name isEqualToString:@"id"] && qi.value.length) {
                    NSArray<NSString *> *parts = [qi.value componentsSeparatedByString:@"_"];
                    if (!mediaPK.length && parts.firstObject.length) mediaPK = parts.firstObject;
                    if (parts.count >= 2 && parts[1].length) authorPK = parts[1];
                }
            }
            NSArray<NSString *> *pathParts = [uc.path componentsSeparatedByString:@"/"];
            for (NSUInteger i = 0; i + 1 < pathParts.count; i++) {
                if ([pathParts[i] isEqualToString:@"reel"] || [pathParts[i] isEqualToString:@"p"]) {
                    if (pathParts[i + 1].length) { code = pathParts[i + 1]; break; }
                }
            }
            if (!mediaPK.length && x0[@"preview_media_fbid"]) mediaPK = [x0[@"preview_media_fbid"] description];

            NSString *prevURL = [x0[@"preview_url"] isKindOfClass:[NSString class]] ? x0[@"preview_url"] : nil;
            NSInteger pw = [x0[@"preview_width"] respondsToSelector:@selector(integerValue)] ? [x0[@"preview_width"] integerValue] : 0;
            NSInteger ph = [x0[@"preview_height"] respondsToSelector:@selector(integerValue)] ? [x0[@"preview_height"] integerValue] : 0;
            if (pw <= 0) pw = 720;
            if (ph <= 0) ph = isClip ? 1280 : 720;

            NSString *uname = [x0[@"header_title_text"] isKindOfClass:[NSString class]] ? x0[@"header_title_text"] : @"instagram";
            NSMutableDictionary *author = [@{
                @"pk": authorPK,
                @"id": authorPK,
                @"username": uname,
                @"full_name": uname,
                @"is_private": @NO
            } mutableCopy];
            if ([x0[@"header_icon_url"] isKindOfClass:[NSString class]] && [(NSString *)x0[@"header_icon_url"] length]) {
                author[@"profile_pic_url"] = x0[@"header_icon_url"];
            }

            if (mediaPK.length && prevURL.length) {
                NSString *fullID = [authorPK isEqualToString:@"0"]
                    ? mediaPK : [NSString stringWithFormat:@"%@_%@", mediaPK, authorPK];
                NSMutableDictionary *ms = [@{
                    @"pk": mediaPK,
                    @"id": fullID,
                    @"media_type": isClip ? @2 : @1,
                    @"original_width": @(pw),
                    @"original_height": @(ph),
                    @"image_versions2": @{
                        @"candidates": @[@{@"url": prevURL, @"width": @(pw), @"height": @(ph)}]
                    },
                    @"user": author
                } mutableCopy];
                if (code.length) ms[@"code"] = code;
                if ([x0[@"title_text"] isKindOfClass:[NSString class]] && [(NSString *)x0[@"title_text"] length]) {
                    ms[@"caption"] = @{@"text": x0[@"title_text"], @"user": author};
                }
                it[@"item_type"] = @"media_share";
                it[@"media_share"] = ms;
                [it removeObjectForKey:itype];
            }
        }
    }

    if (it[@"item_id"] && ![it[@"item_id"] isKindOfClass:[NSString class]]) {
        it[@"item_id"] = [it[@"item_id"] description];
    }
    if (it[@"user_id"] && ![it[@"user_id"] isKindOfClass:[NSString class]]) {
        it[@"user_id"] = [it[@"user_id"] description];
    }
    if ([it[@"media"] isKindOfClass:[NSDictionary class]]) {
        NSDictionary *norm = OIFNormalizeMediaForV75(it[@"media"]);
        if ([norm isKindOfClass:[NSDictionary class]]) {
            it[@"media"] = OIFOptimizeMediaForIPad2(it[@"media"], norm, @"direct");
        }
    }
    if ([it[@"media_share"] isKindOfClass:[NSDictionary class]]) {
        NSDictionary *norm = OIFNormalizeMediaForV75(it[@"media_share"]);
        if ([norm isKindOfClass:[NSDictionary class]]) {
            it[@"media_share"] = OIFOptimizeMediaForIPad2(it[@"media_share"], norm, @"direct");
        }
    }
    for (NSString *subKey in @[@"reel_share", @"story_share", @"visual_media"]) {
        if ([it[subKey] isKindOfClass:[NSDictionary class]]) {
            NSMutableDictionary *sub = [(NSDictionary *)it[subKey] mutableCopy];
            if ([sub[@"media"] isKindOfClass:[NSDictionary class]]) {
                NSDictionary *norm = OIFNormalizeMediaForV75(sub[@"media"]);
                if ([norm isKindOfClass:[NSDictionary class]]) {
                    sub[@"media"] = OIFOptimizeMediaForIPad2(sub[@"media"], norm, @"direct");
                }
            }
            it[subKey] = [sub copy];
        }
    }
    return [it copy];
}

static NSDictionary *OIFNormalizeDirectThreadForV75(NSDictionary *rawThread, NSMutableSet<NSString *> *seenTypes) {
    if (![rawThread isKindOfClass:[NSDictionary class]]) return rawThread;
    NSMutableDictionary *th = [rawThread mutableCopy];
    for (NSString *sk in @[@"thread_id", @"thread_v2_id"]) {
        if (th[sk] && ![th[sk] isKindOfClass:[NSString class]]) {
            th[sk] = [th[sk] description];
        }
    }
    if ([th[@"items"] isKindOfClass:[NSArray class]]) {
        NSMutableArray *nitems = [NSMutableArray arrayWithCapacity:[(NSArray *)th[@"items"] count]];
        for (id it in (NSArray *)th[@"items"]) {
            if ([it isKindOfClass:[NSDictionary class]]) {
                [nitems addObject:OIFNormalizeDirectItemForV75((NSDictionary *)it, seenTypes)];
            }
        }
        th[@"items"] = nitems;
    }
    if ([th[@"last_permanent_item"] isKindOfClass:[NSDictionary class]]) {
        th[@"last_permanent_item"] = OIFNormalizeDirectItemForV75(th[@"last_permanent_item"], seenTypes);
    }
    return [th copy];
}

static NSDictionary *OIFSanitizeDirectInboxForV75(NSDictionary *clean) {
    if (![clean isKindOfClass:[NSDictionary class]]) return clean;
    NSMutableDictionary *res = [clean mutableCopy];
    NSMutableSet<NSString *> *seenTypes = [NSMutableSet set];
    NSUInteger threadCount = 0;
    if ([res[@"inbox"] isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *inbox = [(NSDictionary *)res[@"inbox"] mutableCopy];
        if ([inbox[@"threads"] isKindOfClass:[NSArray class]]) {
            NSMutableArray *nth = [NSMutableArray arrayWithCapacity:[(NSArray *)inbox[@"threads"] count]];
            for (id th in (NSArray *)inbox[@"threads"]) {
                if ([th isKindOfClass:[NSDictionary class]]) {
                    [nth addObject:OIFNormalizeDirectThreadForV75((NSDictionary *)th, seenTypes)];
                }
            }
            threadCount = nth.count;
            inbox[@"threads"] = nth;
        }
        res[@"inbox"] = [inbox copy];
    }
    NSArray *sortedTypes = [[seenTypes allObjects] sortedArrayUsingSelector:@selector(compare:)];
    WebLog(@"DIRECT_INBOX_OK threads=%lu seq=%@ types=%@",
           (unsigned long)threadCount, res[@"seq_id"] ?: @"?",
           [sortedTypes componentsJoinedByString:@","]);
    return [res copy];
}

static id OIFTryBridgeRequest(id req, id cbQ, id startH, id respH, id recvH, id succH, id failH) {
    (void)failH;
    SEL urlSel = sel_registerName("URL");
    NSURL *u = [req respondsToSelector:urlSel] ? ((NSURL *(*)(id, SEL))objc_msgSend)(req, urlSel) : nil;
    if (!u || !u.path.length) return nil;
    SEL hmSel = sel_registerName("HTTPMethod");
    unsigned int reqMethod = [req respondsToSelector:hmSel] ? ((unsigned int (*)(id, SEL))objc_msgSend)(req, hmSel) : 0;

    NSString *p = u.path;
    while (p.length > 1 && [p hasSuffix:@"/"]) p = [p substringToIndex:p.length - 1];
    NSArray<NSString *> *c = [p componentsSeparatedByString:@"/"];
    if (c.count < 4 || ![c[1] isEqualToString:@"api"] || ![c[2] isEqualToString:@"v1"]) return nil;

    static dispatch_once_t bridgeOnce;
    dispatch_once(&bridgeOnce, ^{
        gOIFBridgeQueue = dispatch_queue_create("com.oldinstafix.wwwbridge", DISPATCH_QUEUE_CONCURRENT);
        gOIFBridgeCache = [NSMutableDictionary dictionary];
        gOIFStoryReelCache = [NSMutableDictionary dictionary];
        gOIFUidToUsername = [NSMutableDictionary dictionary];
    });

    // Mode: 0=REST GET, 1=GQL Stories, 2=GQL Like/Unlike/Save/Unsave, 3=GQL Profile Info, 4=GQL Profile Feed, 5=EditProfile Load, 6=EditProfile Save
    int mode = -1;
    NSString *wwwPath = nil;
    NSString *tag = nil;
    NSString *paramA = nil; // mediaPK or uid
    NSString *paramB = nil; // max_id or action
    NSArray<NSString *> *storyIDs = nil;
    NSDictionary *postParams = nil;
    BOOL wrapSingleReel = NO;
    NSTimeInterval cacheTTL = 0;

    if (c.count == 5 && [c[3] isEqualToString:@"feed"] && [c[4] isEqualToString:@"reels_tray"]) {
        mode = 0;
        wwwPath = @"/api/v1/feed/reels_tray/";
        tag = @"reels_tray";
        cacheTTL = 45.0;
    } else if (c.count == 5 && [c[3] isEqualToString:@"feed"] && [c[4] isEqualToString:@"reels_media"]) {
        NSMutableString *srcStr = [NSMutableString string];
        if (u.query.length) [srcStr appendString:u.query];
        if (!srcStr.length) {
            SEL pbcSel = sel_registerName("postBodyContents");
            id pbc = [req respondsToSelector:pbcSel] ? ((id (*)(id, SEL))objc_msgSend)(req, pbcSel) : nil;
            if (pbc) {
                SEL rpSel = sel_registerName("rawParameters");
                SEL pmSel = sel_registerName("parameters");
                id rp = [pbc respondsToSelector:rpSel] ? ((id (*)(id, SEL))objc_msgSend)(pbc, rpSel) : nil;
                id pm = [pbc respondsToSelector:pmSel] ? ((id (*)(id, SEL))objc_msgSend)(pbc, pmSel) : nil;
                if ([rp isKindOfClass:[NSDictionary class]]) [srcStr appendString:[(rp[@"user_ids"] ?: rp[@"reel_ids"] ?: rp) description]];
                else if ([pm isKindOfClass:[NSDictionary class]]) [srcStr appendString:[(pm[@"user_ids"] ?: pm[@"reel_ids"] ?: pm) description]];
            }
        }
        NSMutableArray<NSString *> *ids = [NSMutableArray array];
        NSMutableSet *seen = [NSMutableSet set];
        if (srcStr.length) {
            NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"\\b([0-9]{5,18})\\b" options:0 error:nil];
            for (NSTextCheckingResult *m in [re matchesInString:srcStr options:0 range:NSMakeRange(0, srcStr.length)]) {
                NSString *rid = [srcStr substringWithRange:[m rangeAtIndex:1]];
                if (![seen containsObject:rid] && ids.count < 12) { [seen addObject:rid]; [ids addObject:rid]; }
            }
        }
        if (!ids.count) return nil;
        mode = 1;
        storyIDs = [ids copy];
        tag = @"gql_stories";
    } else if (c.count == 7 && [c[3] isEqualToString:@"feed"] && [c[4] isEqualToString:@"user"] &&
               ([c[6] isEqualToString:@"story"] || [c[6] isEqualToString:@"reel_media"])) {
        mode = 1;
        storyIDs = @[c[5]];
        wrapSingleReel = YES;
        tag = @"gql_user_story";
        cacheTTL = 25.0;
    } else if (c.count == 6 && [c[3] isEqualToString:@"media"] && [c[5] isEqualToString:@"comments"]) {
        NSString *numPK = StripMediaUserSuffix(c[4]);
        mode = 0;
        wwwPath = [NSString stringWithFormat:@"/api/v1/media/%@/comments/?can_support_threading=true&permalink_enabled=false", numPK];
        if (u.query.length) {
            for (NSString *kv in [u.query componentsSeparatedByString:@"&"]) {
                if ([kv hasPrefix:@"min_id="] || [kv hasPrefix:@"max_id="]) {
                    wwwPath = [wwwPath stringByAppendingFormat:@"&%@", kv];
                }
            }
        }
        tag = @"comments";
    } else if (reqMethod == 1 && c.count == 6 && [c[3] isEqualToString:@"media"] &&
               ([c[5] isEqualToString:@"comment_like"] || [c[5] isEqualToString:@"comment_unlike"])) {
        mode = 12;
        paramA = StripMediaUserSuffix(c[4]);
        paramB = [c[5] isEqualToString:@"comment_like"] ? @"like" : @"unlike";
        tag = c[5];
        cacheTTL = 0;
    } else if (c.count == 6 && [c[3] isEqualToString:@"media"] &&
               ([c[5] isEqualToString:@"like"] || [c[5] isEqualToString:@"unlike"] ||
                [c[5] isEqualToString:@"save"] || [c[5] isEqualToString:@"unsave"])) {
        mode = 2;
        paramA = StripMediaUserSuffix(c[4]);
        paramB = c[5];
        tag = [NSString stringWithFormat:@"gql_%@", c[5]];
    } else if (c.count == 6 && [c[3] isEqualToString:@"users"] && [c[5] isEqualToString:@"info"]) {
        mode = 3;
        paramA = c[4];
        tag = @"gql_user_info";
        cacheTTL = 60.0;
    } else if (c.count == 5 && [c[3] isEqualToString:@"feed"] && [c[4] isEqualToString:@"user"]) {
        return nil;
    } else if (c.count == 6 && [c[3] isEqualToString:@"feed"] && [c[4] isEqualToString:@"user"]) {
        mode = 4;
        paramA = c[5];
        if (u.query.length) {
            for (NSString *kv in [u.query componentsSeparatedByString:@"&"]) {
                if ([kv hasPrefix:@"max_id="]) {
                    paramB = [[kv substringFromIndex:7] stringByRemovingPercentEncoding];
                }
            }
        }
        tag = @"gql_user_feed";
        cacheTTL = paramB.length ? 0 : 45.0;
    } else if (c.count == 6 && [c[3] isEqualToString:@"friendships"] &&
               ([c[5] isEqualToString:@"followers"] || [c[5] isEqualToString:@"following"])) {
        mode = 0;
        NSMutableString *wp = [NSMutableString stringWithFormat:@"/api/v1/friendships/%@/%@/?count=24", c[4], c[5]];
        if (u.query.length) {
            for (NSString *kv in [u.query componentsSeparatedByString:@"&"]) {
                if ([kv hasPrefix:@"max_id="] || [kv hasPrefix:@"query="]) {
                    [wp appendFormat:@"&%@", kv];
                }
            }
        }
        wwwPath = [wp copy];
        tag = c[5];
    } else if (c.count == 6 && [c[3] isEqualToString:@"friendships"] && [c[4] isEqualToString:@"show"]) {
        mode = 0;
        wwwPath = [NSString stringWithFormat:@"/api/v1/friendships/show/%@/", c[5]];
        tag = @"friendship_show";
        cacheTTL = 30.0;
    } else if (c.count == 6 && [c[3] isEqualToString:@"media"] && [c[5] isEqualToString:@"info"]) {
        NSString *numPK = StripMediaUserSuffix(c[4]);
        mode = 0;
        wwwPath = [NSString stringWithFormat:@"/api/v1/media/%@/info/", numPK];
        tag = @"media_info";
        cacheTTL = 30.0;
    } else if ((c.count == 5 && [c[3] isEqualToString:@"users"] && [c[4] isEqualToString:@"search"]) ||
               (c.count == 5 && [c[3] isEqualToString:@"fbsearch"] &&
                ([c[4] isEqualToString:@"topsearch_flat"] || [c[4] isEqualToString:@"topsearch"]))) {
        NSString *qVal = @"";
        if (u.query.length) {
            for (NSString *kv in [u.query componentsSeparatedByString:@"&"]) {
                if ([kv hasPrefix:@"query="]) { qVal = [kv substringFromIndex:6]; break; }
                if ([kv hasPrefix:@"q="]) { qVal = [kv substringFromIndex:2]; break; }
            }
        }
        mode = 0;
        wwwPath = [NSString stringWithFormat:@"/api/v1/fbsearch/topsearch_flat/?context=blended&query=%@", qVal];
        tag = [c[3] isEqualToString:@"users"] ? @"user_search" : @"topsearch";
    } else if (c.count == 5 && [c[3] isEqualToString:@"discover"] && [c[4] isEqualToString:@"topical_explore"]) {
        WebLog(@"EXPLORE_REQ query=%@", u.query ?: @"");
        mode = 0;
        NSMutableString *ep = [NSMutableString stringWithString:@"/api/v1/discover/topical_explore/?is_prefetch=false&omit_cover_media=true&use_sectional_payload=true&module=explore_popular"];
        BOOL hasMaxId = NO;
        if (u.query.length) {
            for (NSString *kv in [u.query componentsSeparatedByString:@"&"]) {
                if ([kv hasPrefix:@"max_id="] && kv.length > 7) {
                    [ep appendFormat:@"&%@", kv];
                    hasMaxId = YES;
                } else if ([kv hasPrefix:@"session_id="] && kv.length > 11) {
                    [ep appendFormat:@"&%@", kv];
                }
            }
        }
        wwwPath = [ep copy];
        tag = @"explore";
        cacheTTL = hasMaxId ? 0 : 30.0;
    } else if (c.count >= 5 && [c[3] isEqualToString:@"feed"] && [c[4] isEqualToString:@"saved"]) {
        mode = 0;
        NSMutableString *wp = [NSMutableString stringWithString:@"/api/v1/feed/saved/posts/"];
        BOOL hasMax = NO;
        if (u.query.length) {
            for (NSString *kv in [u.query componentsSeparatedByString:@"&"]) {
                if ([kv hasPrefix:@"max_id="] && kv.length > 7) {
                    [wp appendFormat:@"?%@", kv];
                    hasMax = YES;
                    break;
                }
            }
        }
        wwwPath = [wp copy];
        tag = @"saved_feed";
        cacheTTL = hasMax ? 0 : 20.0;
    } else if (c.count == 5 && [c[3] isEqualToString:@"collections"] && [c[4] isEqualToString:@"list"]) {
        mode = 0;
        NSMutableString *wp = [NSMutableString stringWithString:@"/api/v1/collections/list/?collection_types=%5B%22ALL_MEDIA_AUTO_COLLECTION%22%2C%22MEDIA%22%5D"];
        if (u.query.length) {
            for (NSString *kv in [u.query componentsSeparatedByString:@"&"]) {
                if ([kv hasPrefix:@"max_id="] && kv.length > 7) {
                    [wp appendFormat:@"&%@", kv];
                    break;
                }
            }
        }
        wwwPath = [wp copy];
        tag = @"collections_list";
        cacheTTL = 20.0;
    } else if (c.count >= 6 && [c[3] isEqualToString:@"feed"] && [c[4] isEqualToString:@"collection"]) {
        mode = 0;
        NSMutableString *wp = [NSMutableString stringWithFormat:@"/api/v1/feed/collection/%@/posts/", c[5]];
        BOOL hasMax = NO;
        if (u.query.length) {
            for (NSString *kv in [u.query componentsSeparatedByString:@"&"]) {
                if ([kv hasPrefix:@"max_id="] && kv.length > 7) {
                    [wp appendFormat:@"?%@", kv];
                    hasMax = YES;
                    break;
                }
            }
        }
        wwwPath = [wp copy];
        tag = @"collection_feed";
        cacheTTL = hasMax ? 0 : 20.0;
    } else if (c.count == 5 && [c[3] isEqualToString:@"feed"] && [c[4] isEqualToString:@"liked"]) {
        mode = 0;
        NSMutableString *wp = [NSMutableString stringWithString:@"/api/v1/feed/liked/"];
        BOOL hasMax = NO;
        if (u.query.length) {
            for (NSString *kv in [u.query componentsSeparatedByString:@"&"]) {
                if ([kv hasPrefix:@"max_id="] && kv.length > 7) {
                    [wp appendFormat:@"?%@", kv];
                    hasMax = YES;
                    break;
                }
            }
        }
        wwwPath = [wp copy];
        tag = @"liked_feed";
        cacheTTL = hasMax ? 0 : 20.0;
    } else if (c.count == 6 && [c[3] isEqualToString:@"users"] && [c[5] isEqualToString:@"usernameinfo"]) {
        mode = 0;
        wwwPath = [NSString stringWithFormat:@"/api/v1/users/web_profile_info/?username=%@", c[4]];
        tag = @"username_info";
        cacheTTL = 60.0;
    } else if (c.count == 5 && [c[3] isEqualToString:@"accounts"] && [c[4] isEqualToString:@"current_user"]) {
        mode = 5;
        tag = @"edit_profile_load";
        cacheTTL = 0;
    } else if (c.count == 5 && [c[3] isEqualToString:@"accounts"] && [c[4] isEqualToString:@"edit_profile"]) {
        mode = 6;
        postParams = OIFExtractRequestParams(req);
        tag = @"edit_profile_save";
        cacheTTL = 0;
    } else if (reqMethod == 1 && c.count == 5 && [c[3] isEqualToString:@"accounts"] &&
               [c[4] isEqualToString:@"logout"]) {
        mode = 13;
        tag = @"accounts_logout";
        cacheTTL = 0;
    } else if (c.count == 4 && [c[3] isEqualToString:@"news"]) {
        mode = 0;
        wwwPath = @"/api/v1/news/";
        tag = @"news_following";
        cacheTTL = 0;
    } else if (c.count == 5 && [c[3] isEqualToString:@"news"] && [c[4] isEqualToString:@"inbox"]) {
        mode = 0;
        NSMutableString *wp = [NSMutableString stringWithString:@"/api/v1/news/inbox/"];
        BOOL hasMax = NO;
        if (u.query.length) {
            for (NSString *kv in [u.query componentsSeparatedByString:@"&"]) {
                if ([kv hasPrefix:@"max_id="] && kv.length > 7) {
                    [wp appendFormat:@"?%@", kv];
                    hasMax = YES;
                    break;
                }
            }
        }
        wwwPath = [wp copy];
        tag = @"news_inbox";
        cacheTTL = hasMax ? 0 : 15.0;
    } else if (c.count == 5 && [c[3] isEqualToString:@"push"] && [c[4] isEqualToString:@"register"]) {
        mode = 9;
        postParams = OIFExtractRequestParams(req);
        tag = @"push_register";
        cacheTTL = 0;
    } else if (c.count == 5 && [c[3] isEqualToString:@"direct_v2"] && [c[4] isEqualToString:@"inbox"]) {
        mode = 0;
        wwwPath = u.query.length
            ? [NSString stringWithFormat:@"/api/v1/direct_v2/inbox/?%@", u.query]
            : @"/api/v1/direct_v2/inbox/?persistentBadging=true&thread_message_limit=10&limit=20";
        tag = @"direct_inbox";
        cacheTTL = 15;
    } else if (c.count == 5 && [c[3] isEqualToString:@"direct_v2"] && [c[4] isEqualToString:@"pending_inbox"]) {
        mode = 0;
        wwwPath = u.query.length
            ? [NSString stringWithFormat:@"/api/v1/direct_v2/pending_inbox/?%@", u.query]
            : @"/api/v1/direct_v2/pending_inbox/";
        tag = @"direct_pending";
        cacheTTL = 0;
    } else if (c.count == 5 && [c[3] isEqualToString:@"direct_v2"] && [c[4] isEqualToString:@"get_presence"]) {
        mode = 0;
        wwwPath = @"/api/v1/direct_v2/get_presence/";
        tag = @"direct_presence";
        cacheTTL = 15.0;
    } else if (c.count == 5 && [c[3] isEqualToString:@"direct_v2"] && [c[4] isEqualToString:@"ranked_recipients"]) {
        mode = 0;
        wwwPath = u.query.length
            ? [NSString stringWithFormat:@"/api/v1/direct_v2/ranked_recipients/?%@", u.query]
            : @"/api/v1/direct_v2/ranked_recipients/";
        tag = @"direct_ranked";
        cacheTTL = 15.0;
    } else if (reqMethod == 0 && c.count == 6 && [c[3] isEqualToString:@"direct_v2"] &&
               [c[4] isEqualToString:@"threads"] && ![c[5] isEqualToString:@"broadcast"]) {
        mode = 0;
        wwwPath = u.query.length
            ? [NSString stringWithFormat:@"/api/v1/direct_v2/threads/%@/?%@", c[5], u.query]
            : [NSString stringWithFormat:@"/api/v1/direct_v2/threads/%@/", c[5]];
        tag = @"direct_thread";
        cacheTTL = 0;
    } else if (reqMethod == 1 && c.count == 5 && [c[3] isEqualToString:@"media"] &&
               [c[4] isEqualToString:@"upload_finish"]) {
        mode = 10;
        wwwPath = u.query.length
            ? [@"/api/v1/media/upload_finish/?" stringByAppendingString:u.query]
            : @"/api/v1/media/upload_finish/";
        postParams = OIFExtractRequestParams(req);
        tag = @"direct_upload_finish";
        cacheTTL = 0;
    } else if (reqMethod == 1 && c.count == 7 && [c[3] isEqualToString:@"direct_v2"] &&
               [c[4] isEqualToString:@"threads"] && [c[5] isEqualToString:@"broadcast"]) {
        mode = 10;
        wwwPath = [NSString stringWithFormat:@"/api/v1/direct_v2/threads/broadcast/%@/", c[6]];
        postParams = OIFExtractRequestParams(req);
        tag = [NSString stringWithFormat:@"direct_bcast_%@", c[6]];
        cacheTTL = 0;
    } else if (reqMethod == 1 && c.count == 9 && [c[3] isEqualToString:@"direct_v2"] &&
               [c[4] isEqualToString:@"threads"] && [c[6] isEqualToString:@"items"] &&
               [c[8] isEqualToString:@"delete"]) {
        mode = 10;
        wwwPath = [NSString stringWithFormat:@"/api/v1/direct_v2/threads/%@/items/%@/delete/", c[5], c[7]];
        postParams = OIFExtractRequestParams(req);
        tag = @"direct_unsend";
        cacheTTL = 0;
    } else if (reqMethod == 1 && c.count == 5 && [c[3] isEqualToString:@"direct_v2"] &&
               [c[4] isEqualToString:@"create_group_thread"]) {
        mode = 10;
        wwwPath = @"/api/v1/direct_v2/create_group_thread/";
        postParams = OIFExtractRequestParams(req);
        tag = @"direct_create_thread";
        cacheTTL = 0;
    } else if (reqMethod == 1 && c.count == 5 && [c[3] isEqualToString:@"igtv"] &&
               [c[4] isEqualToString:@"channel"]) {
        mode = 11;
        postParams = OIFExtractRequestParams(req);
        tag = @"igtv_channel";
        cacheTTL = 0;
    } else if (c.count == 5 && [c[3] isEqualToString:@"igtv"] &&
               [c[4] isEqualToString:@"tv_guide"]) {
        mode = 11;
        NSString *prep = @"";
        if (u.query.length) {
            for (NSString *kv in [u.query componentsSeparatedByString:@"&"]) {
                if ([kv hasPrefix:@"prepend_media_id="]) {
                    prep = [[kv substringFromIndex:17] stringByRemovingPercentEncoding] ?: @"";
                    break;
                }
            }
        }
        postParams = @{@"id": prep.length ? [@"chaining_" stringByAppendingString:prep] : @"chaining_reels"};
        tag = @"igtv_tv_guide";
        cacheTTL = 0;
    } else {
        return nil;
    }

    NSString *cacheKey = [NSString stringWithFormat:@"%d:%@:%@:%@:%@", mode, wwwPath ?: @"", paramA ?: @"", paramB ?: @"",
                          storyIDs ? [storyIDs componentsJoinedByString:@","] : @""];

    id startCopy = [startH copy];
    id respCopy = [respH copy];
    id recvCopy = [recvH copy];
    id succCopy = [succH copy];
    id failCopy = [failH copy];

    dispatch_async(gOIFBridgeQueue, ^{
        @try {
            for (int waitIdx = 0; waitIdx < 10 && !AnyIGCookieValue(@"sessionid").length; waitIdx++) {
                [NSThread sleepForTimeInterval:0.35];
            }

            if (cacheTTL > 0) {
                NSDictionary *entry = nil;
                @synchronized(gOIFBridgeCache) { entry = gOIFBridgeCache[cacheKey]; }
                if (entry && ([[NSDate date] timeIntervalSince1970] - [entry[@"ts"] doubleValue] < cacheTTL)) {
                    NSData *cachedData = entry[@"data"];
                    WebLog(@"BRIDGE_HIT %@ len=%lu", tag, (unsigned long)cachedData.length);
                    OIFDeliverBridgeResponse(tag, 200, nil, cachedData, cbQ, startCopy, respCopy, recvCopy, succCopy);
                    return;
                }
            }

            NSData *outData = nil;
            NSInteger code = 200;

            if ([tag isEqualToString:@"news_following"]) {
                NSData *emptyNews = [@"{\"stories\":[],\"auto_load_more_enabled\":false,\"status\":\"ok\"}" dataUsingEncoding:NSUTF8StringEncoding];
                OIFDeliverBridgeResponse(tag, 200, nil, emptyNews, cbQ, startCopy, respCopy, recvCopy, succCopy);
                return;
            }
            if (mode == 0) {
                NSMutableDictionary *hdrs = [@{
                    @"X-IG-App-ID": @"936619743392459",
                    @"X-ASBD-ID": @"129477",
                    @"X-IG-WWW-Claim": @"0",
                    @"X-Requested-With": @"XMLHttpRequest",
                    @"Referer": @"https://www.instagram.com/",
                    @"Origin": @"https://www.instagram.com"
                } mutableCopy];
                if ([tag isEqualToString:@"topsearch"] || [tag isEqualToString:@"user_search"] || [tag isEqualToString:@"friendship_show"]) {
                    hdrs[@"User-Agent"] = @"Instagram 312.0.0.22.114 (iPhone14,3; iOS 17_2; en_US; en; scale=3.00; 1284x2778; 550915295)";
                }
                double tNet0 = CFAbsoluteTimeGetCurrent();
                NSError *err = nil;
                NSData *raw = ([tag hasPrefix:@"direct_"] || [tag isEqualToString:@"comments"])
                    ? OIFDirectAPIRequest(@"GET", wwwPath, nil, nil, tag, &code)
                    : OIFWebRequest(@"GET", wwwPath, nil, nil, hdrs, &code, &err);
                if ((code != 200 || !raw.length) && [tag isEqualToString:@"comments"]) {
                    err = nil;
                    raw = OIFWebRequest(@"GET", wwwPath, nil, nil, hdrs, &code, &err);
                }
                double tNetMs = (CFAbsoluteTimeGetCurrent() - tNet0) * 1000.0;
                if ((code != 200 || !raw.length) && [tag isEqualToString:@"explore"]) {
                    err = nil;
                    raw = OIFWebRequest(@"GET", wwwPath, nil, nil, hdrs, &code, &err);
                }
                if ([tag isEqualToString:@"news_inbox"]) WebLog(@"NEWS_DBG_2_HTTP code=%ld len=%lu", (long)code, (unsigned long)raw.length);
                if ((code != 200 || !raw.length) && [tag isEqualToString:@"news_inbox"]) {
                    hdrs[@"User-Agent"] = @"Instagram 312.0.0.22.114 (iPhone14,3; iOS 17_2; en_US; en; scale=3.00; 1284x2778; 550915295)";
                    err = nil;
                    raw = OIFWebRequest(@"GET", wwwPath, nil, nil, hdrs, &code, &err);
                }
                if (code != 200 || !raw.length) {
                    NSString *bsnip = @"";
                    if (raw.length > 0 && raw.length <= 512) {
                        bsnip = [[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding] ?: @"";
                        if (bsnip.length > 120) bsnip = [bsnip substringToIndex:120];
                    }
                    WebLog(@"BRIDGE_FAIL %@ path=%@ http=%ld len=%lu err=%@ body=%@",
                           tag, wwwPath, (long)code, (unsigned long)raw.length, err.localizedDescription ?: @"none", bsnip);
                    if (failCopy) {
                        NSError *fe = err ?: [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse userInfo:nil];
                        OIFScheduleOnCallbackQueue(cbQ, ^{ OIFInvokeFailBlock(failCopy, fe, nil); });
                    }
                    return;
                }
                id parsed = [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil];
                outData = raw;
                if ([tag hasPrefix:@"direct_"] && ![parsed isKindOfClass:[NSDictionary class]]) {
                    NSString *snip = raw.length ? ([[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding] ?: @"") : @"";
                    if (snip.length > 180) snip = [snip substringToIndex:180];
                    WebLog(@"DIRECT_NON_JSON %@ http=%ld len=%lu body=%@", tag, (long)code, (unsigned long)raw.length, snip);
                }
                if ([parsed isKindOfClass:[NSDictionary class]]) {
                    NSDictionary *clean = (NSDictionary *)NormalizeV75JSON(parsed);
                    if ([tag isEqualToString:@"topsearch"] || [tag isEqualToString:@"user_search"]) {
                        NSArray *rawUsers = [clean[@"users"] isKindOfClass:[NSArray class]] ? clean[@"users"] :
                                            ([clean[@"list"] isKindOfClass:[NSArray class]] ? clean[@"list"] : @[]);
                        NSMutableArray *flatList = [NSMutableArray array];
                        NSMutableArray *plainUsers = [NSMutableArray array];
                        NSUInteger pos = 0;
                        for (id entry in rawUsers) {
                            if (plainUsers.count >= 25) break;
                            NSDictionary *uObj = ([entry isKindOfClass:[NSDictionary class]] && [entry[@"user"] isKindOfClass:[NSDictionary class]])
                                ? entry[@"user"] : ([entry isKindOfClass:[NSDictionary class]] ? entry : nil);
                            if (!uObj) continue;
                            NSString *upk = [uObj[@"pk"] description] ?: [uObj[@"id"] description];
                            NSString *uname = [uObj[@"username"] isKindOfClass:[NSString class]] ? uObj[@"username"] : nil;
                            if (!upk.length || !uname.length) continue;
                            NSMutableDictionary *su = [@{
                                @"pk": upk,
                                @"username": uname,
                                @"full_name": [uObj[@"full_name"] isKindOfClass:[NSString class]] ? uObj[@"full_name"] : @"",
                                @"is_private": @([uObj[@"is_private"] respondsToSelector:@selector(boolValue)] ? [uObj[@"is_private"] boolValue] : NO),
                                @"is_verified": @([uObj[@"is_verified"] respondsToSelector:@selector(boolValue)] ? [uObj[@"is_verified"] boolValue] : NO),
                                @"has_anonymous_profile_picture": @NO
                            } mutableCopy];
                            if ([uObj[@"profile_pic_url"] isKindOfClass:[NSString class]]) {
                                su[@"profile_pic_url"] = uObj[@"profile_pic_url"];
                            }
                            if ([uObj[@"friendship_status"] isKindOfClass:[NSDictionary class]]) {
                                su[@"friendship_status"] = uObj[@"friendship_status"];
                            }
                            NSDictionary *frozenU = [su copy];
                            [plainUsers addObject:frozenU];
                            [flatList addObject:@{@"position": @(pos++), @"user": frozenU}];
                        }
                        if ([tag isEqualToString:@"user_search"]) {
                            clean = @{@"users": plainUsers, @"num_results": @(plainUsers.count), @"has_more": @NO, @"status": @"ok"};
                        } else {
                            clean = @{@"list": flatList, @"has_more": @NO, @"rank_token": @"1", @"clear_client_cache": @YES, @"status": @"ok"};
                        }
                        WebLog(@"SEARCH_OK %@ users=%lu", tag, (unsigned long)plainUsers.count);
                    } else if (([tag isEqualToString:@"saved_feed"] || [tag isEqualToString:@"collection_feed"] || [tag isEqualToString:@"liked_feed"]) &&
                               [clean[@"items"] isKindOfClass:[NSArray class]]) {
                        NSMutableDictionary *mut = [clean mutableCopy];
                        NSMutableArray *nitems = [NSMutableArray array];
                        for (id it in (NSArray *)clean[@"items"]) {
                            if (![it isKindOfClass:[NSDictionary class]]) continue;
                            NSDictionary *d = (NSDictionary *)it;
                            if ([d[@"media"] isKindOfClass:[NSDictionary class]]) {
                                NSDictionary *norm = OIFNormalizeMediaForV75(d[@"media"]);
                                if ([norm isKindOfClass:[NSDictionary class]]) {
                                    [nitems addObject:@{@"media": OIFOptimizeMediaForIPad2(d[@"media"], norm, tag)}];
                                }
                            } else {
                                NSDictionary *norm = OIFNormalizeMediaForV75(d);
                                if ([norm isKindOfClass:[NSDictionary class]]) {
                                    [nitems addObject:OIFOptimizeMediaForIPad2(d, norm, tag)];
                                }
                            }
                        }
                        mut[@"items"] = nitems;
                        mut[@"num_results"] = @(nitems.count);
                        mut[@"status"] = @"ok";
                        clean = [mut copy];
                        WebLog(@"SAVED_LIKED_OK %@ items=%lu more=%@", tag, (unsigned long)nitems.count, mut[@"more_available"]);
                    } else if ([tag isEqualToString:@"collections_list"] && [clean[@"items"] isKindOfClass:[NSArray class]]) {
                        NSMutableDictionary *mut = [clean mutableCopy];
                        NSMutableArray *ncols = [NSMutableArray array];
                        for (id col in (NSArray *)clean[@"items"]) {
                            if (![col isKindOfClass:[NSDictionary class]]) continue;
                            NSMutableDictionary *mc = [(NSDictionary *)col mutableCopy];
                            if ([mc[@"cover_media"] isKindOfClass:[NSDictionary class]]) {
                                NSDictionary *norm = OIFNormalizeMediaForV75(mc[@"cover_media"]);
                                if ([norm isKindOfClass:[NSDictionary class]]) {
                                    mc[@"cover_media"] = OIFOptimizeMediaForIPad2(mc[@"cover_media"], norm, @"col_cover");
                                }
                            }
                            if ([mc[@"cover_media_list"] isKindOfClass:[NSArray class]]) {
                                NSMutableArray *clist = [NSMutableArray array];
                                for (id cm in (NSArray *)mc[@"cover_media_list"]) {
                                    if ([cm isKindOfClass:[NSDictionary class]]) {
                                        NSDictionary *norm = OIFNormalizeMediaForV75(cm);
                                        if ([norm isKindOfClass:[NSDictionary class]]) {
                                            [clist addObject:OIFOptimizeMediaForIPad2(cm, norm, @"col_cover")];
                                        }
                                    }
                                }
                                mc[@"cover_media_list"] = clist;
                            }
                            [ncols addObject:[mc copy]];
                        }
                        mut[@"items"] = ncols;
                        mut[@"status"] = @"ok";
                        clean = [mut copy];
                        WebLog(@"COLLECTIONS_OK count=%lu", (unsigned long)ncols.count);
                    } else if ([tag isEqualToString:@"news_inbox"]) {
                        WebLog(@"NEWS_DBG_3_BEFORE_SAN");
                        clean = OIFSanitizeNewsInboxForV75(clean);
                        WebLog(@"NEWS_DBG_4_AFTER_SAN");
                    } else if ([tag isEqualToString:@"direct_inbox"] || [tag isEqualToString:@"direct_pending"]) {
                        clean = OIFSanitizeDirectInboxForV75(clean);
                    } else if ([tag isEqualToString:@"direct_thread"] && [clean[@"thread"] isKindOfClass:[NSDictionary class]]) {
                        NSMutableDictionary *mut = [clean mutableCopy];
                        NSMutableSet<NSString *> *seenTypes = [NSMutableSet set];
                        NSDictionary *nth = OIFNormalizeDirectThreadForV75(clean[@"thread"], seenTypes);
                        mut[@"thread"] = nth;
                        NSArray *titems = [nth[@"items"] isKindOfClass:[NSArray class]] ? nth[@"items"] : @[];
                        NSArray *sortedTypes = [[seenTypes allObjects] sortedArrayUsingSelector:@selector(compare:)];
                        WebLog(@"DIRECT_THREAD_OK id=%@ items=%lu types=%@",
                               nth[@"thread_id"] ?: @"?", (unsigned long)titems.count,
                               [sortedTypes componentsJoinedByString:@","]);
                        clean = [mut copy];
                    } else if ([tag isEqualToString:@"direct_presence"]) {
                        WebLog(@"DIRECT_PRESENCE_OK keys=%@", [[clean allKeys] componentsJoinedByString:@","]);
                    } else if ([tag isEqualToString:@"direct_ranked"]) {
                        NSArray *rr = [clean[@"ranked_recipients"] isKindOfClass:[NSArray class]] ? clean[@"ranked_recipients"] : @[];
                        WebLog(@"DIRECT_RANKED_OK count=%lu", (unsigned long)rr.count);
                    } else if ([tag isEqualToString:@"media_info"] && [clean[@"items"] isKindOfClass:[NSArray class]]) {
                        NSMutableDictionary *mut = [clean mutableCopy];
                        NSMutableArray *nitems = [NSMutableArray array];
                        for (id it in (NSArray *)clean[@"items"]) {
                            if ([it isKindOfClass:[NSDictionary class]]) {
                                NSDictionary *norm = OIFNormalizeMediaForV75(it);
                                if ([norm isKindOfClass:[NSDictionary class]]) {
                                    [nitems addObject:OIFOptimizeMediaForIPad2(it, norm, @"media_info")];
                                }
                            }
                        }
                        mut[@"items"] = nitems;
                        clean = [mut copy];
                    } else if ([tag isEqualToString:@"explore"]) {
                        NSMutableArray *rawMedias = [NSMutableArray array];
                        NSMutableSet *seenM = [NSMutableSet set];
                        OIFCollectExploreMedias(clean[@"sectional_items"] ?: clean, rawMedias, seenM, 0);
                        NSMutableArray *medias = [NSMutableArray array];
                        NSArray *keepKeys = @[@"pk", @"id", @"code", @"media_type", @"taken_at",
                                              @"original_width", @"original_height", @"image_versions2",
                                              @"video_versions", @"video_duration", @"user", @"caption",
                                              @"like_count", @"comment_count", @"has_liked", @"carousel_media"];
                        for (NSDictionary *m in rawMedias) {
                            if (![m[@"image_versions2"] isKindOfClass:[NSDictionary class]] ||
                                ![m[@"user"] isKindOfClass:[NSDictionary class]]) continue;
                            NSMutableDictionary *sm = [NSMutableDictionary dictionary];
                            for (NSString *k in keepKeys) {
                                if (m[k]) sm[k] = m[k];
                            }
                            if ([sm[@"pk"] description].length) [medias addObject:[sm copy]];
                        }
                        NSUInteger fullCount = (medias.count / 3) * 3;
                        if (fullCount < medias.count) {
                            [medias removeObjectsInRange:NSMakeRange(fullCount, medias.count - fullCount)];
                        }
                        NSMutableArray *v75Sections = [NSMutableArray array];
                        for (NSUInteger i = 0; i < medias.count; i += 3) {
                            NSArray *row = @[
                                @{@"media": medias[i]},
                                @{@"media": medias[i + 1]},
                                @{@"media": medias[i + 2]}
                            ];
                            [v75Sections addObject:@{
                                @"section_id": [NSString stringWithFormat:@"g_%@", [medias[i][@"pk"] description] ?: @(i / 3)],
                                @"layout_type": @"media_grid",
                                @"layout_content": @{@"medias": row},
                                @"feed_type": @"media",
                                @"explore_item_info": @{
                                    @"num_columns": @3,
                                    @"total_num_columns": @3,
                                    @"aspect_ratio": @1.0,
                                    @"autoplay": @NO
                                }
                            }];
                        }
                        NSMutableDictionary *cluster0 = [@{
                            @"id": @"explore_all:0",
                            @"title": @"For You",
                            @"type": @"explore_all",
                            @"labels": @[],
                            @"can_mute": @NO,
                            @"is_muted": @NO,
                            @"ranked_position": @0,
                            @"context": @"",
                            @"description": @"",
                            @"debug_info": @""
                        } mutableCopy];
                        if (medias.count) cluster0[@"cover_media"] = medias.firstObject;
                        NSMutableArray *v75Items = [NSMutableArray array];
                        for (NSDictionary *m in medias) [v75Items addObject:@{@"media": m}];
                        NSString *nextMax = [clean[@"next_max_id"] isKindOfClass:[NSString class]] ? clean[@"next_max_id"] :
                                            ([clean[@"max_id"] isKindOfClass:[NSString class]] ? clean[@"max_id"] : nil);
                        BOOL hasMore = (nextMax.length > 0 && medias.count > 0);
                        NSMutableDictionary *expOut = [@{
                            @"sectional_items": v75Sections,
                            @"items": v75Items,
                            @"clusters": @[cluster0],
                            @"rank_token": [clean[@"rank_token"] isKindOfClass:[NSString class]] ? clean[@"rank_token"] : @"1",
                            @"more_available": @(hasMore),
                            @"auto_load_more_enabled": @(hasMore),
                            @"status": @"ok"
                        } mutableCopy];
                        if (hasMore) {
                            expOut[@"max_id"] = nextMax;
                            expOut[@"next_max_id"] = nextMax;
                        }
                        clean = [expOut copy];
                        WebLog(@"EXPLORE_OK cleanMedias=%lu sections=%lu", (unsigned long)medias.count, (unsigned long)v75Sections.count);
                    }
                    NSData *res = [NSJSONSerialization dataWithJSONObject:clean options:0 error:nil];
                    if (res.length) outData = res;
                    if ([tag isEqualToString:@"comments"]) {
                        double tTotMs = (CFAbsoluteTimeGetCurrent() - tNet0) * 1000.0;
                        int indexed = 0, mciLogged = 0;
                        OIFIndexCommentMediaArray(clean[@"comments"], &indexed, &mciLogged);
                        WebLog(@"COMMENTS_TIMING net=%.0fms parse=%.0fms rawLen=%lu media=%d",
                               tNetMs, tTotMs - tNetMs, (unsigned long)raw.length, indexed);
                    }
                    if ([tag isEqualToString:@"reels_tray"] && [clean[@"tray"] isKindOfClass:[NSArray class]]) {
                        NSMutableArray<NSString *> *pids = [NSMutableArray array];
                        for (id tr in (NSArray *)clean[@"tray"]) {
                            if (![tr isKindOfClass:[NSDictionary class]]) continue;
                            NSString *rid = [tr[@"id"] description] ?: [tr[@"user"][@"pk"] description];
                            if (rid.length && pids.count < 6) [pids addObject:rid];
                        }
                        if (pids.count) OIFPrefetchStoryReels(pids);
                    }
                }
            } else if (mode == 1) {
                // Stories Viewer via PolarisStoriesV3ReelPageStandaloneQuery + per-reel cache
                NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
                NSMutableArray<NSString *> *missingIDs = [NSMutableArray array];
                NSMutableDictionary<NSString *, NSDictionary *> *cachedReels = [NSMutableDictionary dictionary];
                @synchronized(gOIFStoryReelCache) {
                    for (NSString *rid in storyIDs) {
                        NSDictionary *ce = gOIFStoryReelCache[rid];
                        if (ce && (now - [ce[@"ts"] doubleValue] < 300.0) && [ce[@"reel"] isKindOfClass:[NSDictionary class]]) {
                            cachedReels[rid] = ce[@"reel"];
                        } else {
                            [missingIDs addObject:rid];
                        }
                    }
                }
                if (missingIDs.count) {
                    dispatch_group_t grp = dispatch_group_create();
                    dispatch_queue_t q = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0);
                    for (NSUInteger off = 0; off < missingIDs.count; off += 3) {
                        NSUInteger len = MIN((NSUInteger)3, missingIDs.count - off);
                        NSArray<NSString *> *chunk = [missingIDs subarrayWithRange:NSMakeRange(off, len)];
                        dispatch_group_async(grp, q, ^{
                            NSInteger chunkCode = 0;
                            NSDictionary *gql = nil;
                            for (int attempt = 0; attempt < 2 && !gql; attempt++) {
                                if (attempt > 0) [NSThread sleepForTimeInterval:0.25];
                                gql = OIFGraphQLQuery(@"PolarisStoriesV3ReelPageStandaloneQuery", @"39989351314045574", @{
                                    @"reel_ids_arr": chunk,
                                    @"is_highlight": @NO,
                                    @"media_id": [NSNull null],
                                    @"__relay_internal__pv__PolarisCommunityNoteStoriesLabelEnabledrelayprovider": @NO
                                }, &chunkCode);
                            }
                            if (!gql) return;
                            id rmObj = FindDictKeyRecursive(gql[@"data"], @"reels_media", 0);
                            NSArray *rmArr = [rmObj isKindOfClass:[NSArray class]] ? (NSArray *)NormalizeV75JSON(rmObj) : @[];
                            NSMutableArray<NSDictionary *> *built = [NSMutableArray array];
                            for (id r in rmArr) {
                                if (![r isKindOfClass:[NSDictionary class]]) continue;
                                NSMutableDictionary *rm = [(NSDictionary *)r mutableCopy];
                                if ([rm[@"items"] isKindOfClass:[NSArray class]]) {
                                    NSMutableArray *nitems = [NSMutableArray array];
                                    for (id it in (NSArray *)rm[@"items"]) {
                                        if ([it isKindOfClass:[NSDictionary class]]) {
                                            NSDictionary *norm = OIFNormalizeMediaForV75(it);
                                            if ([norm isKindOfClass:[NSDictionary class]]) {
                                                [nitems addObject:OIFOptimizeMediaForIPad2(it, norm, @"story")];
                                            }
                                        }
                                    }
                                    rm[@"items"] = nitems;
                                }
                                [built addObject:[rm copy]];
                            }
                            @synchronized(gOIFStoryReelCache) {
                                for (NSDictionary *frozen in built) {
                                    NSString *rid = [frozen[@"id"] description] ?: [frozen[@"user"][@"pk"] description];
                                    if (rid.length) {
                                        cachedReels[rid] = frozen;
                                        gOIFStoryReelCache[rid] = @{@"ts": @(now), @"reel": frozen};
                                    }
                                }
                            }
                        });
                    }
                    dispatch_group_wait(grp, DISPATCH_TIME_FOREVER);
                    if (!cachedReels.count) return;
                }
                NSMutableArray *normReels = [NSMutableArray array];
                NSMutableDictionary *reelsDict = [NSMutableDictionary dictionary];
                for (NSString *rid in storyIDs) {
                    NSDictionary *rm = cachedReels[rid];
                    if (rm) {
                        reelsDict[rid] = rm;
                        [normReels addObject:rm];
                    }
                }
                NSMutableDictionary *resp = [@{@"reels": reelsDict, @"reels_media": normReels, @"status": @"ok"} mutableCopy];
                if (wrapSingleReel && normReels.count) resp[@"reel"] = normReels.firstObject;
                WebLog(@"GQL_STORIES_OK req=%@ fetched=%lu cached=%lu reels=%lu items0=%lu",
                       [storyIDs componentsJoinedByString:@","],
                       (unsigned long)missingIDs.count,
                       (unsigned long)(storyIDs.count - missingIDs.count),
                       (unsigned long)normReels.count,
                       (unsigned long)(normReels.count && [normReels[0][@"items"] isKindOfClass:[NSArray class]] ? [normReels[0][@"items"] count] : 0));
                outData = [NSJSONSerialization dataWithJSONObject:resp options:0 error:nil];
            } else if (mode == 2) {
                // Likes / Unlikes / Saves / Unsaves via REST + mobile UA
                NSString *wPath = [NSString stringWithFormat:@"/api/v1/media/%@/%@/", paramA, paramB];
                NSDictionary *hdrs = @{
                    @"User-Agent": @"Instagram 312.0.0.22.114 (iPhone14,3; iOS 17_2; en_US; en; scale=3.00; 1284x2778; 550915295)",
                    @"X-IG-App-ID": @"936619743392459",
                    @"X-ASBD-ID": @"129477",
                    @"X-IG-WWW-Claim": @"0",
                    @"X-Requested-With": @"XMLHttpRequest",
                    @"Referer": @"https://www.instagram.com/",
                    @"Origin": @"https://www.instagram.com"
                };
                NSData *bd = [[NSString stringWithFormat:@"media_id=%@", paramA] dataUsingEncoding:NSUTF8StringEncoding];
                NSError *err = nil;
                NSData *raw = OIFWebRequest(@"POST", wPath, @"application/x-www-form-urlencoded", bd, hdrs, &code, &err);
                NSString *snip = raw.length ? ([[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding] ?: @"") : @"";
                if (snip.length > 300) snip = [snip substringToIndex:300];
                WebLog(@"WEB_MEDIA_ACTION(%@) pk=%@ http=%ld body=%@", paramB, paramA, (long)code, snip);
                if (code == 200 && raw.length) {
                    outData = raw;
                } else {
                    if (failCopy) {
                        NSError *fe = err ?: [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse userInfo:nil];
                        OIFScheduleOnCallbackQueue(cbQ, ^{ OIFInvokeFailBlock(failCopy, fe, nil); });
                    }
                    return;
                }
            } else if (mode == 3) {
                // Profile Info via PolarisProfilePageContentQuery
                NSDictionary *gql = OIFGraphQLQuery(@"PolarisProfilePageContentQuery", @"29609640381972919", OIFProfileInfoVars(paramA), &code);
                if (!gql) return;
                id uObj = FindDictKeyRecursive(gql[@"data"], @"user", 0);
                if (![uObj isKindOfClass:[NSDictionary class]]) {
                    WebLog(@"GQL_PROFILE_INFO_MISS uid=%@ dataKeys=%@", paramA, [gql[@"data"] isKindOfClass:[NSDictionary class]] ? [gql[@"data"] allKeys] : @"nil");
                    return;
                }
                NSMutableDictionary *uNorm = [(NSDictionary *)NormalizeV75JSON(uObj) mutableCopy];
                if (!uNorm[@"pk"]) uNorm[@"pk"] = paramA;
                NSString *uname = [uNorm[@"username"] isKindOfClass:[NSString class]] ? uNorm[@"username"] : nil;
                if (uname.length) {
                    @synchronized(gOIFUidToUsername) { gOIFUidToUsername[paramA] = uname; }
                }
                WebLog(@"GQL_PROFILE_OK uid=%@ user=%@ followers=%@ following=%@ posts=%@",
                       paramA, uname ?: @"nil", uNorm[@"follower_count"] ?: @"?", uNorm[@"following_count"] ?: @"?", uNorm[@"media_count"] ?: @"?");
                outData = [NSJSONSerialization dataWithJSONObject:@{@"user": uNorm, @"status": @"ok"} options:0 error:nil];
            } else if (mode == 4) {
                // Profile Posts Grid via PolarisProfilePostsQuery
                NSString *uname = nil;
                @synchronized(gOIFUidToUsername) { uname = gOIFUidToUsername[paramA]; }
                if (!uname.length) {
                    // Resolve username first via PolarisProfilePageContentQuery
                    NSInteger c2 = 0;
                    NSDictionary *gInfo = OIFGraphQLQuery(@"PolarisProfilePageContentQuery", @"29609640381972919", OIFProfileInfoVars(paramA), &c2);
                    id uObj = gInfo ? FindDictKeyRecursive(gInfo[@"data"], @"user", 0) : nil;
                    if ([uObj isKindOfClass:[NSDictionary class]] && [uObj[@"username"] isKindOfClass:[NSString class]]) {
                        uname = uObj[@"username"];
                        @synchronized(gOIFUidToUsername) { gOIFUidToUsername[paramA] = uname; }
                    }
                }
                if (!uname.length) {
                    WebLog(@"GQL_PROFILE_FEED_NO_USER uid=%@", paramA);
                    return;
                }
                NSMutableDictionary *vars = [@{
                    @"username": uname,
                    @"data": @{
                        @"count": @12,
                        @"include_reel_media_seen_timestamp": @YES,
                        @"include_relationship_info": @YES,
                        @"latest_besties_reel_media": @YES,
                        @"latest_reel_media": @YES
                    },
                    @"first": @12,
                    @"before": [NSNull null],
                    @"last": [NSNull null],
                    @"__relay_internal__pv__PolarisMultiCaptionCarouselEnabledrelayprovider": @NO,
                    @"__relay_internal__pv__PolarisProductTagIndicatorEnabledrelayprovider": @NO,
                    @"__relay_internal__pv__PolarisReelsRecoDebugOverlayEnabledrelayprovider": @NO,
                    @"__relay_internal__pv__PolarisSEOIsCrawlerrelayprovider": @NO,
                    @"__relay_internal__pv__PolarisShortDramaEnabledrelayprovider": @NO,
                    @"__relay_internal__pv__PolarisThreadsStyleCommentsEnabledrelayprovider": @NO
                } mutableCopy];
                vars[@"after"] = paramB.length ? paramB : [NSNull null];
                NSDictionary *gql = OIFGraphQLQuery(@"PolarisProfilePostsQuery", @"29911767465181002", vars, &code);
                if (!gql) return;
                id conn = FindDictKeyRecursive(gql[@"data"], @"xdt_api__v1__feed__user_timeline_graphql_connection", 0);
                NSArray *edges = ([conn isKindOfClass:[NSDictionary class]] && [conn[@"edges"] isKindOfClass:[NSArray class]]) ? conn[@"edges"] : @[];
                NSMutableArray *items = [NSMutableArray array];
                for (id e in edges) {
                    id node = [e isKindOfClass:[NSDictionary class]] ? e[@"node"] : nil;
                    if ([node isKindOfClass:[NSDictionary class]]) {
                        NSDictionary *cleanNode = (NSDictionary *)NormalizeV75JSON(node);
                        NSDictionary *norm = OIFNormalizeMediaForV75(cleanNode);
                        if ([norm isKindOfClass:[NSDictionary class]]) {
                            [items addObject:OIFOptimizeMediaForIPad2(cleanNode, norm, @"profile")];
                        }
                    }
                }
                NSDictionary *pi = ([conn isKindOfClass:[NSDictionary class]] && [conn[@"page_info"] isKindOfClass:[NSDictionary class]]) ? conn[@"page_info"] : nil;
                NSString *nextCur = [pi[@"end_cursor"] isKindOfClass:[NSString class]] ? pi[@"end_cursor"] : nil;
                BOOL hasNext = [pi[@"has_next_page"] respondsToSelector:@selector(boolValue)] ? [pi[@"has_next_page"] boolValue] : NO;
                NSMutableDictionary *resp = [@{
                    @"items": items,
                    @"num_results": @(items.count),
                    @"more_available": @(hasNext && nextCur.length > 0),
                    @"auto_load_more_enabled": @(hasNext && nextCur.length > 0),
                    @"status": @"ok"
                } mutableCopy];
                if (hasNext && nextCur.length) resp[@"next_max_id"] = nextCur;
                WebLog(@"GQL_PROFILE_FEED_OK user=%@ items=%lu hasNext=%d", uname, (unsigned long)items.count, hasNext);
                outData = [NSJSONSerialization dataWithJSONObject:resp options:0 error:nil];
            } else if (mode == 5) {
                NSDictionary *hdrs = @{
                    @"X-IG-App-ID": @"936619743392459",
                    @"X-ASBD-ID": @"129477",
                    @"X-IG-WWW-Claim": @"0",
                    @"X-Requested-With": @"XMLHttpRequest",
                    @"Referer": @"https://www.instagram.com/accounts/edit/",
                    @"Origin": @"https://www.instagram.com"
                };
                NSError *err = nil;
                NSData *raw = OIFWebRequest(@"GET", @"/api/v1/accounts/edit/web_form_data/", nil, nil, hdrs, &code, &err);
                id parsed = raw.length ? [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil] : nil;
                NSDictionary *fd = ([parsed isKindOfClass:[NSDictionary class]] && [parsed[@"form_data"] isKindOfClass:[NSDictionary class]])
                    ? parsed[@"form_data"] : nil;
                NSString *uid = AnyIGCookieValue(@"ds_user_id") ?: @"";
                if (code == 200 && fd) {
                    NSDictionary *gqlUser = nil;
                    if (uid.length) {
                        NSInteger gc = 0;
                        NSDictionary *gql = OIFGraphQLQuery(@"PolarisProfilePageContentQuery", @"29609640381972919", OIFProfileInfoVars(uid), &gc);
                        id uo = gql ? FindDictKeyRecursive(gql[@"data"], @"user", 0) : nil;
                        if ([uo isKindOfClass:[NSDictionary class]]) {
                            gqlUser = (NSDictionary *)NormalizeV75JSON(uo);
                        }
                    }
                    NSString *uname = [fd[@"username"] isKindOfClass:[NSString class]] ? fd[@"username"] :
                                      ([gqlUser[@"username"] isKindOfClass:[NSString class]] ? gqlUser[@"username"] : @"");
                    NSString *fname = [fd[@"first_name"] isKindOfClass:[NSString class]] ? fd[@"first_name"] :
                                      ([gqlUser[@"full_name"] isKindOfClass:[NSString class]] ? gqlUser[@"full_name"] : @"");
                    NSString *bio = [fd[@"biography"] isKindOfClass:[NSString class]] ? fd[@"biography"] :
                                    ([gqlUser[@"biography"] isKindOfClass:[NSString class]] ? gqlUser[@"biography"] : @"");
                    NSString *extUrl = [fd[@"external_url"] isKindOfClass:[NSString class]] ? fd[@"external_url"] :
                                       ([gqlUser[@"external_url"] isKindOfClass:[NSString class]] ? gqlUser[@"external_url"] : @"");
                    NSString *email = [fd[@"email"] isKindOfClass:[NSString class]] ? fd[@"email"] : @"";
                    NSString *phone = [fd[@"phone_number"] isKindOfClass:[NSString class]] ? fd[@"phone_number"] : @"";
                    id gender = fd[@"gender"] ?: @3;

                    NSMutableDictionary *uDict = [NSMutableDictionary dictionary];
                    if (uid.length) { uDict[@"pk"] = uid; uDict[@"id"] = uid; }
                    uDict[@"username"] = uname;
                    uDict[@"trusted_username"] = uname;
                    uDict[@"full_name"] = fname;
                    uDict[@"biography"] = bio;
                    uDict[@"external_url"] = extUrl;
                    uDict[@"email"] = email;
                    uDict[@"phone_number"] = phone;
                    uDict[@"gender"] = gender;
                    uDict[@"is_private"] = gqlUser[@"is_private"] ?: @NO;
                    uDict[@"is_verified"] = gqlUser[@"is_verified"] ?: @NO;
                    uDict[@"has_anonymous_profile_picture"] = @NO;
                    uDict[@"needs_email_confirm"] = @NO;
                    uDict[@"show_conversion_edit_entry"] = @NO;
                    if ([gqlUser[@"profile_pic_url"] isKindOfClass:[NSString class]]) {
                        uDict[@"profile_pic_url"] = gqlUser[@"profile_pic_url"];
                    }
                    if ([gqlUser[@"hd_profile_pic_url_info"] isKindOfClass:[NSDictionary class]]) {
                        uDict[@"hd_profile_pic_url_info"] = gqlUser[@"hd_profile_pic_url_info"];
                    }
                    if ([fd[@"custom_gender"] isKindOfClass:[NSString class]]) {
                        uDict[@"custom_gender"] = fd[@"custom_gender"];
                    }
                    if ([fd[@"chaining_enabled"] respondsToSelector:@selector(boolValue)]) {
                        uDict[@"chaining_enabled"] = fd[@"chaining_enabled"];
                    }
                    WebLog(@"EDIT_PROFILE_LOAD src=web_form_data user=%@ bioLen=%lu hasPic=%d",
                           uname, (unsigned long)bio.length, uDict[@"profile_pic_url"] != nil);
                    outData = [NSJSONSerialization dataWithJSONObject:@{@"user": uDict, @"status": @"ok"} options:0 error:nil];
                } else {
                    NSString *snip = raw.length ? ([[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding] ?: @"") : @"";
                    if (snip.length > 160) snip = [snip substringToIndex:160];
                    WebLog(@"EDIT_PROFILE_WEB_FAIL http=%ld len=%lu body=%@", (long)code, (unsigned long)raw.length, snip);

                    NSMutableDictionary *mhdrs = [hdrs mutableCopy];
                    mhdrs[@"User-Agent"] = @"Instagram 312.0.0.22.114 (iPhone14,3; iOS 17_2; en_US; en; scale=3.00; 1284x2778; 550915295)";
                    err = nil;
                    NSData *raw2 = OIFWebRequest(@"GET", @"/api/v1/accounts/current_user/?edit=true", nil, nil, mhdrs, &code, &err);
                    id parsed2 = raw2.length ? [NSJSONSerialization JSONObjectWithData:raw2 options:0 error:nil] : nil;
                    if (code == 200 && [parsed2 isKindOfClass:[NSDictionary class]] && [parsed2[@"user"] isKindOfClass:[NSDictionary class]]) {
                        NSDictionary *clean2 = (NSDictionary *)NormalizeV75JSON(parsed2);
                        WebLog(@"EDIT_PROFILE_LOAD src=current_user user=%@", clean2[@"user"][@"username"] ?: @"?");
                        outData = [NSJSONSerialization dataWithJSONObject:clean2 options:0 error:nil];
                    } else {
                        NSString *snip2 = raw2.length ? ([[NSString alloc] initWithData:raw2 encoding:NSUTF8StringEncoding] ?: @"") : @"";
                        if (snip2.length > 160) snip2 = [snip2 substringToIndex:160];
                        WebLog(@"EDIT_PROFILE_FAIL http=%ld len=%lu body=%@", (long)code, (unsigned long)raw2.length, snip2);
                        if (failCopy) {
                            NSError *fe = err ?: [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse userInfo:nil];
                            OIFScheduleOnCallbackQueue(cbQ, ^{ OIFInvokeFailBlock(failCopy, fe, nil); });
                        }
                        return;
                    }
                }
            } else if (mode == 6) {
                WebLog(@"EDIT_PROFILE_SAVE_REQ keys=%@", postParams ? [[postParams allKeys] componentsJoinedByString:@","] : @"nil");
                NSMutableArray *pairs = [NSMutableArray array];
                for (NSString *k in @[@"first_name", @"email", @"username", @"phone_number", @"biography", @"external_url"]) {
                    id rv = postParams[k];
                    NSString *v = [rv isKindOfClass:[NSString class]] ? (NSString *)rv : (rv ? [rv description] : @"");
                    [pairs addObject:[NSString stringWithFormat:@"%@=%@", k, FormEncode(v)]];
                }
                [pairs addObject:@"chaining_enabled=on"];
                NSData *bodyData = [[pairs componentsJoinedByString:@"&"] dataUsingEncoding:NSUTF8StringEncoding];
                NSDictionary *hdrs = @{
                    @"X-IG-App-ID": @"936619743392459",
                    @"X-ASBD-ID": @"129477",
                    @"X-IG-WWW-Claim": @"0",
                    @"X-Requested-With": @"XMLHttpRequest",
                    @"Referer": @"https://www.instagram.com/accounts/edit/",
                    @"Origin": @"https://www.instagram.com"
                };
                NSError *err = nil;
                NSData *raw = OIFWebRequest(@"POST", @"/api/v1/web/accounts/edit/", @"application/x-www-form-urlencoded", bodyData, hdrs, &code, &err);
                NSString *snip = raw.length ? ([[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding] ?: @"") : @"";
                if (snip.length > 200) snip = [snip substringToIndex:200];
                WebLog(@"EDIT_PROFILE_SAVE_RESP http=%ld body=%@", (long)code, snip);
                id parsed = raw.length ? [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil] : nil;
                BOOL ok = (code == 200 && [parsed isKindOfClass:[NSDictionary class]] &&
                           [[parsed[@"status"] description] isEqualToString:@"ok"]);
                if (ok) {
                    @synchronized(gOIFBridgeCache) {
                        NSMutableArray *toDel = [NSMutableArray array];
                        for (NSString *ck in gOIFBridgeCache) {
                            if ([ck hasPrefix:@"3:"]) [toDel addObject:ck];
                        }
                        [gOIFBridgeCache removeObjectsForKeys:toDel];
                    }
                    NSString *uid = AnyIGCookieValue(@"ds_user_id") ?: @"";
                    NSMutableDictionary *uDict = [NSMutableDictionary dictionary];
                    if (uid.length) { uDict[@"pk"] = uid; uDict[@"id"] = uid; }
                    uDict[@"username"] = [postParams[@"username"] description] ?: @"";
                    uDict[@"full_name"] = [postParams[@"first_name"] description] ?: @"";
                    uDict[@"biography"] = [postParams[@"biography"] description] ?: @"";
                    uDict[@"external_url"] = [postParams[@"external_url"] description] ?: @"";
                    uDict[@"email"] = [postParams[@"email"] description] ?: @"";
                    uDict[@"phone_number"] = [postParams[@"phone_number"] description] ?: @"";
                    if (postParams[@"gender"]) uDict[@"gender"] = postParams[@"gender"];
                    outData = [NSJSONSerialization dataWithJSONObject:@{@"user": uDict, @"status": @"ok"} options:0 error:nil];
                } else {
                    NSString *msg = ([parsed isKindOfClass:[NSDictionary class]] && parsed[@"message"])
                        ? [parsed[@"message"] description] : @"Не удалось сохранить профиль";
                    if (failCopy) {
                        NSError *fe = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse
                                                      userInfo:@{NSLocalizedDescriptionKey: msg}];
                        OIFScheduleOnCallbackQueue(cbQ, ^{ OIFInvokeFailBlock(failCopy, fe, nil); });
                    }
                    return;
                }
            } else if (mode == 8) {
                outData = [@"{\"stories\":[],\"auto_load_more_enabled\":false,\"status\":\"ok\"}" dataUsingEncoding:NSUTF8StringEncoding];
            } else if (mode == 9) {
                atomic_store(&gOIFPushRegSeen, 1);
                NSData *pr = OIFSendPushRegister(postParams ?: @{}, @"native", &code);
                if (code == 200 && pr.length) {
                    outData = pr;
                } else {
                    if (failCopy) {
                        NSError *fe = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse userInfo:nil];
                        OIFScheduleOnCallbackQueue(cbQ, ^{ OIFInvokeFailBlock(failCopy, fe, nil); });
                    }
                    return;
                }
            } else if (mode == 10) {
                NSMutableDictionary<NSString *, NSString *> *cp = [NSMutableDictionary dictionary];
                NSSet *skip = [NSSet setWithArray:@[@"signed_body", @"_csrftoken", @"_uid", @"_uuid"]];
                for (NSString *k in postParams) {
                    if ([skip containsObject:k]) continue;
                    id rv = postParams[k];
                    if ([rv isKindOfClass:[NSString class]]) {
                        cp[k] = (NSString *)rv;
                    } else if ([rv isKindOfClass:[NSArray class]] || [rv isKindOfClass:[NSDictionary class]]) {
                        NSData *jd = [NSJSONSerialization dataWithJSONObject:rv options:0 error:nil];
                        cp[k] = jd ? ([[NSString alloc] initWithData:jd encoding:NSUTF8StringEncoding] ?: @"") : @"";
                    } else if (rv) {
                        cp[k] = [rv description];
                    }
                }
                if ([tag isEqualToString:@"direct_bcast_configure_photo"] ||
                    [tag isEqualToString:@"direct_bcast_configure_video"]) {
                    NSString *upload = [cp[@"upload_id"] description];
                    if ([tag isEqualToString:@"direct_bcast_configure_photo"]) {
                        OIFLogDirectPhotoID(@"configure-raw", postParams[@"upload_id"]);
                        OIFLogDirectPhotoID(@"configure-form", cp[@"upload_id"]);
                    }
                    NSString *result = [cp[@"video_result"] description];
                    WebLog(@"DIRECT_MEDIA_CONFIG type=%@ mark=%08lx result_len=%lu",
                           tag, (unsigned long)upload.hash, (unsigned long)result.length);
                }
                if ([tag hasPrefix:@"direct_bcast_"]) {
                    NSString *tid = cp[@"thread_id"];
                    if (tid.length && ![cp[@"thread_ids"] length]) {
                        cp[@"thread_ids"] = [tid hasPrefix:@"["] ? tid : [NSString stringWithFormat:@"[\"%@\"]", tid];
                    }
                    if (![cp[@"action"] length]) cp[@"action"] = @"send_item";
                }
                NSString *csrf = AnyIGCookieValue(@"csrftoken") ?: @"";
                NSString *uid = AnyIGCookieValue(@"ds_user_id") ?: @"";
                NSString *guid = [[[UIDevice currentDevice] identifierForVendor] UUIDString] ?: @"00000000-0000-0000-0000-000000000000";
                cp[@"_uuid"] = guid;
                if (![cp[@"device_id"] length]) cp[@"device_id"] = guid;
                if (uid.length) cp[@"_uid"] = uid;
                if (csrf.length) cp[@"_csrftoken"] = csrf;


                NSString *sendPath = wwwPath;

                BOOL checkedVideo = [tag isEqualToString:@"direct_bcast_configure_video"] &&
                    uid.length > 0 && [cp[@"upload_id"] length] > 0;
                BOOL videoMuted = NO;
                if (checkedVideo) {
                    // Preserve the original recipient, client_context and mutation_token on retry.
                    NSString *mediaID = OIFSendDirectVideo(uid, cp[@"upload_id"], &videoMuted);
                    if (!mediaID.length) {
                        NSError *err = [NSError errorWithDomain:NSURLErrorDomain
                                                           code:NSURLErrorBadServerResponse userInfo:nil];
                        OIFScheduleOnCallbackQueue(cbQ, ^{ OIFInvokeFailBlock(failCopy, err, nil); });
                        return;
                    }
                    sendPath = @"/api/v1/direct_v2/threads/broadcast/raven_attachment/?video=1";
                    cp[@"attachment_fbid"] = mediaID;
                    cp[@"video_result"] = mediaID;
                    cp[@"view_mode"] = @"permanent";
                    cp[@"original_media_type"] = @"2";
                    cp[@"configure_mode"] = @"2";
                    cp[@"send_attribution"] = @"direct_composer";
                    WebLog(@"DIRECT_VIDEO_BROADCAST");
                }

                if ([tag isEqualToString:@"direct_bcast_configure_photo"]) {
                    NSString *key = OIFDirectPhotoKey(uid, cp[@"upload_id"]);
                    NSData *jpeg = key ? [OIFDirectJPEGCache() objectForKey:key] : nil;
                    if (!jpeg && key) {
                        jpeg = OIFQueuedDirectJPEG(uid, cp[@"upload_id"]);
                        if (jpeg) [OIFDirectJPEGCache() setObject:jpeg forKey:key cost:jpeg.length];
                    }
                    WebLog(@"DIRECT_JPEG_LOOKUP cached=%d bytes=%lu",
                           jpeg != nil, (unsigned long)jpeg.length);
                    NSString *mediaID = jpeg ? OIFUploadDirectJPEG(jpeg) : nil;
                    if (!mediaID.length) {
                        WebLog(@"DIRECT_JPEG_FAIL cached=%d", jpeg != nil);
                        NSError *e = [NSError errorWithDomain:NSURLErrorDomain
                            code:NSURLErrorCannotDecodeContentData userInfo:nil];
                        OIFScheduleOnCallbackQueue(cbQ, ^{ OIFInvokeFailBlock(failCopy, e, nil); });
                        return;
                    }
                    sendPath = @"/api/v1/direct_v2/threads/broadcast/photo_attachment/";
                    cp[@"attachment_fbid"] = mediaID;
                    cp[@"send_attribution"] = @"inbox";
                    if ([cp[@"client_context"] length])
                        cp[@"offline_threading_id"] = cp[@"client_context"];
                    [cp removeObjectForKey:@"upload_id"];
                    WebLog(@"DIRECT_JPEG_BROADCAST");
                }
                NSMutableArray<NSString *> *pairs = [NSMutableArray arrayWithCapacity:cp.count];
                for (NSString *k in cp) {
                    [pairs addObject:[NSString stringWithFormat:@"%@=%@", OIFASCIIFormEncode(k), OIFASCIIFormEncode(cp[k])]];
                }
                NSData *bodyData = [[pairs componentsJoinedByString:@"&"] dataUsingEncoding:NSUTF8StringEncoding];
                if (checkedVideo) {
                    double vidLen = [cp[@"length"] doubleValue];
                    if (vidLen <= 0.05) vidLen = 5.0;
                    NSMutableDictionary *payload = [cp mutableCopy];
                    payload[@"length"] = @(vidLen);
                    payload[@"audio_muted"] = @(videoMuted);
                    payload[@"clips"] = @[@{@"length": @(vidLen), @"source_type": @"3",
                                             @"camera_position": @"back"}];
                    NSData *json = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
                    NSString *str = json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : nil;
                    if (!str.length) {
                        NSError *err = [NSError errorWithDomain:NSURLErrorDomain
                                                           code:NSURLErrorCannotParseResponse userInfo:nil];
                        OIFScheduleOnCallbackQueue(cbQ, ^{ OIFInvokeFailBlock(failCopy, err, nil); });
                        return;
                    }
                    NSString *signedValue = [@"SIGNATURE." stringByAppendingString:str];
                    bodyData = [[@"signed_body=" stringByAppendingString:OIFASCIIFormEncode(signedValue)]
                                dataUsingEncoding:NSUTF8StringEncoding];
                }
                NSData *raw = OIFDirectAPIRequest(@"POST", sendPath, bodyData, @"application/x-www-form-urlencoded; charset=UTF-8", tag, &code);
                NSString *snip = raw.length ? ([[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding] ?: @"") : @"";
                if (snip.length > 220) snip = [snip substringToIndex:220];
                WebLog(@"DIRECT_POST(%@) http=%ld keys=%@ body=%@",
                       tag, (long)code, [[cp allKeys] componentsJoinedByString:@","], snip);
                if (code != 200 || !raw.length) {
                    if (failCopy) {
                        NSError *fe = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse userInfo:nil];
                        OIFScheduleOnCallbackQueue(cbQ, ^{ OIFInvokeFailBlock(failCopy, fe, nil); });
                    }
                    return;
                }
                id parsed = [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil];
                if ([parsed isKindOfClass:[NSDictionary class]]) {
                    NSDictionary *clean = (NSDictionary *)NormalizeV75JSON(parsed);
                    NSData *res = [NSJSONSerialization dataWithJSONObject:clean options:0 error:nil];
                    outData = res.length ? res : raw;
                } else {
                    outData = raw;
                }
            } else if (mode == 11) {
                NSString *channelID = [postParams[@"id"] description] ?: @"chaining_reels";
                NSString *maxID = [postParams[@"max_id"] description] ?: @"";
                if ([tag isEqualToString:@"igtv_tv_guide"] && !maxID.length &&
                    [channelID isEqualToString:@"chaining_reels"] &&
                    gOIFClipsReadyGuideData.length && (CFAbsoluteTimeGetCurrent() - gOIFClipsInitTS < 120.0)) {
                    WebLog(@"REELS_CH_FAST_HIT len=%lu", (unsigned long)gOIFClipsReadyGuideData.length);
                    outData = gOIFClipsReadyGuideData;
                } else {
                NSMutableArray *outItems = [NSMutableArray array];
                NSMutableSet *seenPKs = [NSMutableSet set];

                void (^appendReelMedia)(NSDictionary *) = ^(NSDictionary *rawM) {
                    if (![rawM isKindOfClass:[NSDictionary class]]) return;
                    NSDictionary *cleanM = (NSDictionary *)NormalizeV75JSON(rawM);
                    NSDictionary *norm = OIFNormalizeMediaForV75(cleanM);
                    NSDictionary *opt = [norm isKindOfClass:[NSDictionary class]]
                        ? OIFOptimizeMediaForIPad2(cleanM, norm, @"reels") : nil;
                    if (![opt isKindOfClass:[NSDictionary class]]) return;
                    NSString *candPK = OIFCleanReelPK([opt[@"pk"] description]);
                    BOOL alreadySeen = NO;
                    if (candPK.length && gOIFSeenReelsPKs) {
                        @synchronized(gOIFSeenReelsPKs) {
                            alreadySeen = [gOIFSeenReelsPKs containsObject:candPK];
                        }
                    }
                    if (alreadySeen) return;
                    NSString *pk = [opt[@"pk"] description];
                    NSArray *vv = [opt[@"video_versions"] isKindOfClass:[NSArray class]] ? opt[@"video_versions"] : nil;
                    if (!pk.length || [seenPKs containsObject:pk] || !vv.count) return;

                    NSMutableDictionary *m = [opt mutableCopy];
                    NSString *curTitle = [m[@"title"] isKindOfClass:[NSString class]] ? m[@"title"] : @"";
                    if (!curTitle.length && [m[@"caption"] isKindOfClass:[NSDictionary class]]) {
                        NSString *ct = [m[@"caption"][@"text"] isKindOfClass:[NSString class]] ? m[@"caption"][@"text"] : @"";
                        if (ct.length) {
                            m[@"title"] = OIFReelCaptionTitle(ct);
                        }
                    }
                    if (!m[@"view_count"]) {
                        m[@"view_count"] = m[@"play_count"] ?: m[@"like_count"] ?: @0;
                    }
                    [seenPKs addObject:pk];
                    NSDictionary *frozenM = [m copy];
                    [outItems addObject:frozenM];
                    OIFRegisterReelMediaDict(frozenM);
                    if (outItems.count <= 3) {
                        OIFPrefetchReelForPK(pk);
                    }
                };

                if (!maxID.length && [channelID hasPrefix:@"chaining_"]) {
                    NSString *startPK = [channelID substringFromIndex:9];
                    NSCharacterSet *nonDigits = [[NSCharacterSet decimalDigitCharacterSet] invertedSet];
                    if (startPK.length >= 5 && [startPK rangeOfCharacterFromSet:nonDigits].location == NSNotFound) {
                        NSInteger mc = 0;
                        NSString *mPath = [NSString stringWithFormat:@"/api/v1/media/%@/info/", startPK];
                        NSData *mRaw = OIFDirectAPIRequest(@"GET", mPath, nil, nil, @"reels_start_media", &mc);
                        id mParsed = mRaw.length ? [NSJSONSerialization JSONObjectWithData:mRaw options:0 error:nil] : nil;
                        if (mc == 200 && [mParsed isKindOfClass:[NSDictionary class]] &&
                            [mParsed[@"items"] isKindOfClass:[NSArray class]]) {
                            appendReelMedia([(NSArray *)mParsed[@"items"] firstObject]);
                        }
                    }
                }

                NSString *nextMaxID = @"";
                BOOL moreAvail = NO;
                NSMutableArray *unseenReady = [NSMutableArray array];
                if (!maxID.length && gOIFClipsReadyItems.count && (CFAbsoluteTimeGetCurrent() - gOIFClipsInitTS < 900.0)) {
                    @synchronized(gOIFSeenReelsPKs) {
                        for (NSDictionary *fm in gOIFClipsReadyItems) {
                            NSString *cpk = OIFCleanReelPK([fm[@"pk"] description]);
                            if (cpk.length && ![gOIFSeenReelsPKs containsObject:cpk]) {
                                [unseenReady addObject:fm];
                            }
                        }
                    }
                }
                if (unseenReady.count >= 3) {
                    for (NSDictionary *fm in unseenReady) {
                        NSString *pk = [fm[@"pk"] description];
                        if (pk.length && ![seenPKs containsObject:pk]) {
                            [seenPKs addObject:pk];
                            [outItems addObject:fm];
                        }
                    }
                    nextMaxID = gOIFClipsReadyNextMax ?: @"";
                    moreAvail = gOIFClipsReadyMore;
                    code = 200;
                } else {
                    NSString *seenParam = OIFASCIIFormEncode(OIFSeenReelsJSONParam());
                    NSString *bodyStr = maxID.length
                        ? [NSString stringWithFormat:@"max_id=%@&seen_reels=%@", OIFASCIIFormEncode(maxID), seenParam]
                        : [NSString stringWithFormat:@"seen_reels=%@", seenParam];
                    NSData *raw = OIFDirectAPIRequest(@"POST", @"/api/v1/clips/discover/",
                                                      [bodyStr dataUsingEncoding:NSUTF8StringEncoding],
                                                      @"application/x-www-form-urlencoded; charset=UTF-8",
                                                      @"clips_discover", &code);
                    id parsed = raw.length ? [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil] : nil;
                    if (code == 200 && [parsed isKindOfClass:[NSDictionary class]]) {
                        NSArray *rawItems = [parsed[@"items"] isKindOfClass:[NSArray class]] ? parsed[@"items"] : @[];
                        for (id entry in rawItems) {
                            if (![entry isKindOfClass:[NSDictionary class]]) continue;
                            NSDictionary *rawM = [entry[@"media"] isKindOfClass:[NSDictionary class]]
                                ? entry[@"media"] : (NSDictionary *)entry;
                            appendReelMedia(rawM);
                        }
                        NSDictionary *pi = [parsed[@"paging_info"] isKindOfClass:[NSDictionary class]] ? parsed[@"paging_info"] : nil;
                        if ([pi[@"max_id"] isKindOfClass:[NSString class]]) nextMaxID = pi[@"max_id"];
                        moreAvail = [pi[@"more_available"] respondsToSelector:@selector(boolValue)]
                            ? [pi[@"more_available"] boolValue] : (nextMaxID.length > 0);
                        if (!maxID.length && outItems.count) {
                            gOIFClipsInitCache = raw;
                            gOIFClipsInitTS = CFAbsoluteTimeGetCurrent();
                            gOIFClipsReadyItems = [outItems copy];
                            gOIFClipsReadyNextMax = [nextMaxID copy];
                            gOIFClipsReadyMore = moreAvail;
                        }
                    }
                }

                NSMutableDictionary *chObj = [@{
                    @"status": @"ok",
                    @"id": channelID,
                    @"type": @"for_you",
                    @"title": @"Reels",
                    @"items": outItems,
                    @"seen_state": @{},
                    @"more_available": @(moreAvail)
                } mutableCopy];
                if (nextMaxID.length) chObj[@"max_id"] = nextMaxID;
                outData = OIFEncodeReelsChannel(chObj, [tag isEqualToString:@"igtv_tv_guide"]);
                WebLog(@"REELS_CH_OK tag=%@ id=%@ maxIn=%d items=%lu more=%d bytes=%lu",
                       tag, channelID, maxID.length > 0, (unsigned long)outItems.count,
                       moreAvail, (unsigned long)outData.length);
                }
            } else if (mode == 12) {
                NSString *wPath = [NSString stringWithFormat:@"/api/v1/media/%@/%@/", paramA, tag];
                NSDictionary *hdrs = @{
                    @"User-Agent": @"Instagram 312.0.0.22.114 (iPhone14,3; iOS 17_2; en_US; en; scale=3.00; 1284x2778; 550915295)",
                    @"X-IG-App-ID": @"936619743392459",
                    @"X-ASBD-ID": @"129477",
                    @"X-IG-WWW-Claim": @"0",
                    @"X-Requested-With": @"XMLHttpRequest",
                    @"Referer": @"https://www.instagram.com/",
                    @"Origin": @"https://www.instagram.com"
                };
                NSData *bd = [[NSString stringWithFormat:@"comment_id=%@", paramA] dataUsingEncoding:NSUTF8StringEncoding];
                NSError *err = nil;
                NSData *raw = OIFWebRequest(@"POST", wPath, @"application/x-www-form-urlencoded", bd, hdrs, &code, &err);
                NSString *snip = raw.length ? ([[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding] ?: @"") : @"";
                if (snip.length > 500) snip = [snip substringToIndex:500];
                WebLog(@"WEB_COMMENT_LIKE(%@) pk=%@ http=%ld body=%@", tag, paramA, (long)code, snip);
                if (code == 200 && raw.length) {
                    outData = raw;
                } else {
                    if (failCopy) {
                        NSError *fe = err ?: [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse userInfo:nil];
                        OIFScheduleOnCallbackQueue(cbQ, ^{ OIFInvokeFailBlock(failCopy, fe, nil); });
                    }
                    return;
                }
            } else if (mode == 13) {
                NSHTTPCookieStorage *storage = [NSHTTPCookieStorage sharedHTTPCookieStorage];
                for (NSHTTPCookie *ck in [[storage cookies] copy]) {
                    if ([ck.domain rangeOfString:@"instagram.com" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                        [storage deleteCookie:ck];
                    }
                }
                [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"OIFCachedWebTokens"];
                NSString *cachePath = OIFMainFeedCachePath();
                if (cachePath.length) {
                    [[NSFileManager defaultManager] removeItemAtPath:cachePath error:nil];
                }
                @synchronized(gOIFBridgeCache) { [gOIFBridgeCache removeAllObjects]; }
                @synchronized(gOIFStoryReelCache) { [gOIFStoryReelCache removeAllObjects]; }
                gOIFDidShowColdCache = NO;
                outData = [@"{\"status\":\"ok\",\"login_nonce\":\"\"}" dataUsingEncoding:NSUTF8StringEncoding];
                code = 200;
            }

            if (!outData.length) return;
            if (cacheTTL > 0) {
                @synchronized(gOIFBridgeCache) {
                    gOIFBridgeCache[cacheKey] = @{@"ts": @([[NSDate date] timeIntervalSince1970]), @"data": outData};
                }
            }
            WebLog(@"BRIDGE_OK %@ http=%ld len=%lu", tag, (long)code, (unsigned long)outData.length);
            OIFDeliverBridgeResponse(tag, 200, nil, outData, cbQ, startCopy, respCopy, recvCopy, succCopy);
        } @catch (NSException *ex) {
            WebLog(@"BRIDGE_QUEUE_ERR %@ %@: %@", tag, ex.name, ex.reason);
        }
    });

    return [OIFDummyRequestToken new];
}

// === Direct MainFeed Intercept (no 6s fail banner) & Caption Expand ===
static BOOL (*origFeedFetchWithConfig)(id, SEL, id) = NULL;
static Class gMainFeedSrcCls = Nil;
static BOOL (*origShouldExpandMore)(id, SEL, id) = NULL;

static BOOL HookedMainFetchMore(id self, SEL cmd) {
    (void)cmd;
    if (!OIFLastWebFeedCursor().length || !OIFLastWebDTSG().length) return NO;
    InjectNextWebFeedPage(self);
    return YES;
}

static BOOL HookedMainFetchMoreInfo(id self, SEL cmd, id info) {
    (void)cmd; (void)info;
    if (!OIFLastWebFeedCursor().length || !OIFLastWebDTSG().length) return NO;
    InjectNextWebFeedPage(self);
    return YES;
}

static void (*origAnyFeedFailure)(id, SEL, id, id, id, id) = NULL;
static void HookedAnyFeedFailure(id self, SEL cmd, id resp, id dict, id cfg, id err) {
    WebLog(@"FEED_FAIL cls=%@ err=%@ dictKeys=%@",
           NSStringFromClass([self class]),
           [err respondsToSelector:@selector(localizedDescription)] ? [err localizedDescription] : err,
           [dict isKindOfClass:[NSDictionary class]] ? [dict allKeys] : @"nil");
    if (origAnyFeedFailure) origAnyFeedFailure(self, cmd, resp, dict, cfg, err);
}

static BOOL HookedFeedFetchWithConfig(id self, SEL cmd, id config) {
    if (gMainFeedSrcCls && [self isKindOfClass:gMainFeedSrcCls]) {
        WebLog(@"MAIN_FETCH_INTERCEPT cls=%@", NSStringFromClass([self class]));
        InjectWebFeedIntoMain(self, config);
        return YES;
    }
    if (origFeedFetchWithConfig) return origFeedFetchWithConfig(self, cmd, config);
    return NO;
}

static BOOL HookedShouldExpandMore(id self, SEL cmd, id sectionCtrl) {
    BOOL orig = origShouldExpandMore ? origShouldExpandMore(self, cmd, sectionCtrl) : NO;
    WebLog(@"TAP_PROBE shouldExpandMore orig=%d -> YES", orig);
    return YES;
}

static double gOIFLastStoryAdvanceTS = 0;
static double gOIFLastStoryChannelTS = 0;
static int gOIFInsideAdvanceNext = 0;
static void (*origStoryAdvanceNext)(id, SEL, int) = NULL;
static void (*origStoryProceedNextCh)(id, SEL, int) = NULL;
static void (*origStoryRewindPrevCh)(id, SEL, int) = NULL;
static void (*origProgSetNumSeg)(id, SEL, unsigned int) = NULL;
static void (*origProgSetVal)(id, SEL, float, unsigned int) = NULL;
static void (*origMediaDidUpdateProg)(id, SEL, id, float, id, id) = NULL;
static void (*origFSConfigOverlay)(id, SEL, id, BOOL) = NULL;
static void (*origMediaDidPlayToEnd)(id, SEL, id) = NULL;
static void (*origMediaDidFailPlay)(id, SEL, id, id) = NULL;

static __weak id gOIFLastProgMV = nil;
static __weak id gOIFActiveProgView = nil;
static __weak id gOIFActiveFSController = nil;
static __weak id gOIFWatchdogPV = nil;
static __weak id gOIFWatchdogAdvancedPV = nil;

static double gOIFProgItemStartTS = 0;
static double gOIFLastNativeTickTS = 0;
static double gOIFWatchdogStartTS = 0;
static double gOIFLastRawCurTime = -1.0;
static double gOIFLastCurAdvanceTS = 0;
static double gOIFCurrentVideoDur = 0;
static float gOIFCalcProg = 0.0f;
static NSHashTable *gOIFKnownProgViews = nil;

static void OIFRegisterProgView(id pv) {
    if (!pv) return;
    if (!gOIFKnownProgViews) gOIFKnownProgViews = [NSHashTable weakObjectsHashTable];
    [gOIFKnownProgViews addObject:pv];
}

static BOOL OIFIsViewOnScreen(id obj);

static id OIFVisibleProgressView(void) {
    if (gOIFKnownProgViews) {
        for (id v in [gOIFKnownProgViews allObjects]) {
            if (OIFIsViewOnScreen(v)) {
                gOIFActiveProgView = v;
                return v;
            }
        }
    }
    id pv = gOIFActiveProgView;
    return (pv && OIFIsViewOnScreen(pv)) ? pv : nil;
}
static int gOIFInMediaProgUpdate = 0;
static int gOIFInWatchdog = 0;
static BOOL gOIFCurrentIsVideo = NO;
static BOOL gOIFAutoAdvancedCurrentItem = NO;
static unsigned int gOIFLastActiveIdx = 0xFFFFFFFFu;
static unsigned int gOIFLastNativeSegIdx = 0xFFFFFFFFu;
static unsigned int gOIFWatchdogIdx = 0xFFFFFFFFu;
static unsigned int gOIFWatchdogAdvancedIdx = 0xFFFFFFFFu;
static _Atomic(int) gOIFStoryProgLogCount = 0;

static BOOL OIFIsViewOnScreen(id obj) {
    if (![obj isKindOfClass:[UIView class]]) return NO;
    UIView *v = (UIView *)obj;
    if (!v.window || v.hidden || v.alpha < 0.01) return NO;
    CGRect r = [v convertRect:v.bounds toView:v.window];
    if (CGRectIsEmpty(r)) return NO;
    CGPoint mid = CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r));
    return CGRectContainsPoint(v.window.bounds, mid);
}

static double OIFSafeReadNumber(id obj, const char *selName) {
    if (!obj || !selName) return 0.0;
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod([obj class], sel);
    if (!m) return 0.0;
    const char *enc = method_getTypeEncoding(m);
    if (!enc) return 0.0;
    if (enc[0] == 'd') return ((double (*)(id, SEL))objc_msgSend)(obj, sel);
    if (enc[0] == 'f') return (double)((float (*)(id, SEL))objc_msgSend)(obj, sel);
    return 0.0;
}

static BOOL OIFSafeReadBool(id obj, const char *selName) {
    if (!obj || !selName) return NO;
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod([obj class], sel);
    if (!m) return NO;
    const char *enc = method_getTypeEncoding(m);
    if (!enc) return NO;
    if (enc[0] == 'B' || enc[0] == 'c') return ((BOOL (*)(id, SEL))objc_msgSend)(obj, sel);
    return NO;
}

static int OIFDetectStoryMediaType(id fs, id cell, id mv) {
    // 2 = video, 1 = photo, 0 = unknown
    if (mv) {
        NSString *cn = NSStringFromClass([mv class]);
        if ([cn rangeOfString:@"Video" options:NSCaseInsensitiveSearch].location != NSNotFound) return 2;
        if ([cn rangeOfString:@"Photo" options:NSCaseInsensitiveSearch].location != NSNotFound) return 1;
    }
    if (cell) {
        for (NSString *selName in @[@"mediaView", @"storyMediaView"]) {
            SEL s = sel_registerName(selName.UTF8String);
            if ([cell respondsToSelector:s]) {
                id cmv = ((id (*)(id, SEL))objc_msgSend)(cell, s);
                if (cmv) {
                    NSString *cn = NSStringFromClass([cmv class]);
                    if ([cn rangeOfString:@"Video" options:NSCaseInsensitiveSearch].location != NSNotFound) return 2;
                    if ([cn rangeOfString:@"Photo" options:NSCaseInsensitiveSearch].location != NSNotFound) return 1;
                }
            }
        }
    }
    if (fs) {
        id item = nil;
        for (NSString *selName in @[@"currentStoryItem", @"currentFeedItem", @"storyItem"]) {
            SEL s = sel_registerName(selName.UTF8String);
            if ([fs respondsToSelector:s]) {
                item = ((id (*)(id, SEL))objc_msgSend)(fs, s);
                if (item) break;
            }
        }
        if (!item) {
            const char *ivNames[] = {"_currentStoryItem", "_storyItem", NULL};
            for (int i = 0; ivNames[i]; i++) {
                Ivar iv = class_getInstanceVariable([fs class], ivNames[i]);
                if (iv) {
                    item = object_getIvar(fs, iv);
                    if (item) break;
                }
            }
        }
        if (item) {
            SEL mtSel = sel_registerName("mediaType");
            Method m = class_getInstanceMethod([item class], mtSel);
            if (m) {
                const char *enc = method_getTypeEncoding(m);
                if (enc && (enc[0] == 'i' || enc[0] == 'I' || enc[0] == 'l' || enc[0] == 'L' || enc[0] == 'q' || enc[0] == 'Q')) {
                    NSInteger mt = ((NSInteger (*)(id, SEL))objc_msgSend)(item, mtSel);
                    if (mt == 2) return 2;
                    if (mt == 1) return 1;
                }
            }
        }
    }
    return 0;
}

static void OIFResetStoryItemProgressState(double now) {
    gOIFLastProgMV = nil;
    gOIFCurrentIsVideo = NO;
    gOIFProgItemStartTS = now;
    gOIFWatchdogStartTS = now;
    gOIFLastRawCurTime = -1.0;
    gOIFLastCurAdvanceTS = now;
    gOIFCurrentVideoDur = 0;
    gOIFCalcProg = 0.0f;
    gOIFAutoAdvancedCurrentItem = NO;
    gOIFWatchdogAdvancedIdx = 0xFFFFFFFFu;
    gOIFLastActiveIdx = 0xFFFFFFFFu;
}

static void HookedStoryAdvanceNext(id self, SEL cmd, int action) {
    double now = CFAbsoluteTimeGetCurrent();
    double dtAdv = now - gOIFLastStoryAdvanceTS;
    double dtCh = now - gOIFLastStoryChannelTS;
    double minGap = (action == 5) ? 2.50 : 0.20;
    if (dtAdv < minGap || (action == 5 && dtCh < 2.20)) {
        WebLog(@"STORY_DEBOUNCE advanceNext dt=%.3f dtCh=%.3f act=%d", dtAdv, dtCh, action);
        return;
    }
    WebLog(@"STORY_ADV act=%d cur=%.2f dur=%.2f", action, gOIFLastRawCurTime, gOIFCurrentVideoDur);
    gOIFLastStoryAdvanceTS = now;
    OIFResetStoryItemProgressState(now);
    gOIFInsideAdvanceNext++;
    if (origStoryAdvanceNext) origStoryAdvanceNext(self, cmd, action);
    gOIFInsideAdvanceNext--;
}

static void HookedStoryProceedNextCh(id self, SEL cmd, int action) {
    double now = CFAbsoluteTimeGetCurrent();
    double dtCh = now - gOIFLastStoryChannelTS;
    if (gOIFInsideAdvanceNext > 0) {
        // Legitimate end-of-reel -> next-user transition triggered by advanceToNextItemWithNavigationAction:
        if (dtCh < 0.45) {
            WebLog(@"STORY_DEBOUNCE nextCh_chain dtCh=%.3f act=%d", dtCh, action);
            return;
        }
    } else {
        double minGap = (action == 5) ? 1.20 : 0.20;
        if (dtCh < minGap) {
            WebLog(@"STORY_DEBOUNCE nextCh dtCh=%.3f act=%d", dtCh, action);
            return;
        }
    }
    gOIFLastStoryChannelTS = now;
    gOIFLastStoryAdvanceTS = now;
    gOIFWatchdogPV = nil;
    gOIFWatchdogAdvancedPV = nil;
    gOIFLastNativeSegIdx = 0xFFFFFFFFu;
    OIFResetStoryItemProgressState(now);
    if (origStoryProceedNextCh) origStoryProceedNextCh(self, cmd, action);
}

static void HookedStoryRewindPrevCh(id self, SEL cmd, int action) {
    double now = CFAbsoluteTimeGetCurrent();
    double dt = now - gOIFLastStoryChannelTS;
    if (dt < 0.20) {
        WebLog(@"STORY_DEBOUNCE prevCh dt=%.3f act=%d", dt, action);
        return;
    }
    gOIFLastStoryChannelTS = now;
    gOIFWatchdogPV = nil;
    gOIFWatchdogAdvancedPV = nil;
    gOIFLastNativeSegIdx = 0xFFFFFFFFu;
    OIFResetStoryItemProgressState(now);
    if (origStoryRewindPrevCh) origStoryRewindPrevCh(self, cmd, action);
}

static void HookedFSConfigOverlay(id self, SEL cmd, id cell, BOOL anim) {
    if (origFSConfigOverlay) origFSConfigOverlay(self, cmd, cell, anim);
    if (!cell || OIFIsViewOnScreen(cell) || gOIFActiveFSController == nil || gOIFActiveFSController == self) {
        gOIFActiveFSController = self;
        int mt = OIFDetectStoryMediaType(self, cell, nil);
        if (mt == 2) gOIFCurrentIsVideo = YES;
        else if (mt == 1) gOIFCurrentIsVideo = NO;
    }
}

static void HookedProgSetNumSeg(id self, SEL cmd, unsigned int count) {
    OIFRegisterProgView(self);
    if (origProgSetNumSeg) origProgSetNumSeg(self, cmd, count);
    if (OIFIsViewOnScreen(self) || gOIFActiveProgView == nil || gOIFActiveProgView == self) {
        double now = CFAbsoluteTimeGetCurrent();
        BOOL changedPV = (gOIFActiveProgView != self);
        gOIFActiveProgView = self;
        if (changedPV) {
            gOIFLastStoryChannelTS = now;
            gOIFLastStoryAdvanceTS = now;
        }
        gOIFWatchdogPV = nil;
        gOIFWatchdogAdvancedPV = nil;
        gOIFWatchdogIdx = 0xFFFFFFFFu;
        gOIFLastNativeSegIdx = 0xFFFFFFFFu;
        OIFResetStoryItemProgressState(now);
    }
}

static void HookedProgSetVal(id self, SEL cmd, float prog, unsigned int idx) {
    if (!gOIFInMediaProgUpdate && !gOIFInWatchdog && OIFIsViewOnScreen(self)) {
        gOIFActiveProgView = self;
        double now = CFAbsoluteTimeGetCurrent();
        if (prog > 0.001f && prog < 0.999f) {
            gOIFLastNativeTickTS = now;
        }
        if (idx != gOIFLastNativeSegIdx || (prog <= 0.001f && idx == gOIFWatchdogAdvancedIdx)) {
            gOIFLastNativeSegIdx = idx;
            OIFResetStoryItemProgressState(now);
        }
    }
    if (gOIFInMediaProgUpdate) {
        if (idx != gOIFLastActiveIdx) {
            gOIFLastActiveIdx = idx;
            gOIFProgItemStartTS = CFAbsoluteTimeGetCurrent();
        } else if (prog <= 0.001f && gOIFCalcProg > 0.001f) {
            prog = gOIFCalcProg;
        }
    }
    if (origProgSetVal) origProgSetVal(self, cmd, prog, idx);
}

static void HookedMediaDidUpdateProg(id self, SEL cmd, id mv, float prog, id player, id cap) {
    double now = CFAbsoluteTimeGetCurrent();
    gOIFActiveFSController = self;
    gOIFLastNativeTickTS = now;

    int mt = OIFDetectStoryMediaType(self, nil, mv);
    if (mt == 2) gOIFCurrentIsVideo = YES;
    else if (mt == 1) gOIFCurrentIsVideo = NO;
    BOOL isVideo = gOIFCurrentIsVideo;

    double cur = OIFSafeReadNumber(player, "currentTime");
    double dur = OIFSafeReadNumber(player, "duration");
    if (dur < 1.0 || dur > 90.0) dur = OIFSafeReadNumber(mv, "duration");
    if (dur < 1.0 || dur > 90.0) dur = OIFSafeReadNumber(mv, "mediaDuration");
    if (dur < 1.0 || dur > 90.0) {
        id item = nil;
        for (NSString *sn in @[@"currentStoryItem", @"currentFeedItem", @"storyItem"]) {
            SEL sl = sel_registerName(sn.UTF8String);
            if ([self respondsToSelector:sl]) { item = ((id (*)(id, SEL))objc_msgSend)(self, sl); if (item) break; }
        }
        if (item && [item respondsToSelector:@selector(pk)]) {
            dur = OIFLookupMediaDuration(((id (*)(id, SEL))objc_msgSend)(item, @selector(pk)));
        }
    }

    BOOL newItem = (mv != gOIFLastProgMV);
    if (!newItem && isVideo && cur > 0.0 && gOIFLastRawCurTime > 1.0 && (cur + 0.5 < gOIFLastRawCurTime)) {
        newItem = YES;
    }
    if (newItem) {
        gOIFLastProgMV = mv;
        gOIFProgItemStartTS = now;
        gOIFAutoAdvancedCurrentItem = NO;
        gOIFLastRawCurTime = cur;
        int lc = atomic_fetch_add(&gOIFStoryProgLogCount, 1);
        if (lc < 35) {
            WebLog(@"STORY_PROG mv=%@ isVid=%d prog=%.3f cur=%.2f dur=%.2f",
                   mv ? NSStringFromClass([mv class]) : @"nil", isVideo, prog, cur, dur);
        }
        gOIFLastCurAdvanceTS = now;
    } else if (cur > 0.0) {
        if (cur > gOIFLastRawCurTime + 0.02) gOIFLastCurAdvanceTS = now;
        gOIFLastRawCurTime = cur;
    }

    BOOL shouldAutoAdvance = NO;
    if (isVideo) {
        if (cur > 0.05) {
            double useDur = (dur >= 1.0 && dur <= 120.0) ? dur : 15.0;
            gOIFCurrentVideoDur = useDur;
            double calc = cur / useDur;
            if (calc > 1.0) calc = 1.0;
            // Always override broken tiny native prog (e.g. 0.000..0.005)
            if (prog <= 0.02f || (calc > 0.05 && prog < calc * 0.25)) {
                prog = (float)calc;
            }
        } else if (prog <= 0.02f) {
            prog = 0.0f;
        }
    } else if (prog <= 0.001f) {
        {
            // Photo story fallback
            double useDur = (dur >= 1.0 && dur <= 20.0) ? dur : 5.0;
            double elapsed = now - gOIFProgItemStartTS;
            double calc = elapsed / useDur;
            if (calc >= 1.0) {
                calc = 1.0;
                if (!gOIFAutoAdvancedCurrentItem && elapsed >= 2.5) {
                    shouldAutoAdvance = YES;
                }
            } else if (calc < 0.0) {
                calc = 0.0;
            }
            prog = (float)calc;
        }
    }

    gOIFCalcProg = prog;
    gOIFInMediaProgUpdate = 1;
    if (origMediaDidUpdateProg) origMediaDidUpdateProg(self, cmd, mv, prog, player, cap);
    gOIFInMediaProgUpdate = 0;

    if (shouldAutoAdvance && !gOIFAutoAdvancedCurrentItem) {
        gOIFAutoAdvancedCurrentItem = YES;
        HookedStoryAdvanceNext(self, sel_registerName("advanceToNextItemWithNavigationAction:"), 5);
    }
}

static void HookedMediaDidPlayToEnd(id self, SEL cmd, id mv) {
    double played = gOIFLastRawCurTime;
    double dur = gOIFCurrentVideoDur;
    WebLog(@"STORY_END mv=%@ cur=%.2f dur=%.2f", mv ? NSStringFromClass([mv class]) : @"nil", played, dur);
    double beforeTS = gOIFLastStoryAdvanceTS;
    if (origMediaDidPlayToEnd) origMediaDidPlayToEnd(self, cmd, mv);
    // Если родной DidPlayToEnd не перелистнул, а видео реально доиграло — дожимаем переход
    if (gOIFLastStoryAdvanceTS == beforeTS && played >= 1.5 && !gOIFAutoAdvancedCurrentItem) {
        gOIFAutoAdvancedCurrentItem = YES;
        HookedStoryAdvanceNext(self, sel_registerName("advanceToNextItemWithNavigationAction:"), 5);
    }
}

static void HookedMediaDidFailPlay(id self, SEL cmd, id mv, id err) {
    NSString *desc = [err respondsToSelector:@selector(localizedDescription)] ? [err localizedDescription] : [err description];
    NSInteger code = [err respondsToSelector:@selector(code)] ? ((NSInteger (*)(id, SEL))objc_msgSend)(err, @selector(code)) : 0;
    WebLog(@"STORY_VID_FAIL mv=%@ code=%ld err=%@", mv ? NSStringFromClass([mv class]) : @"nil", (long)code, desc ?: @"nil");
    if (origMediaDidFailPlay) origMediaDidFailPlay(self, cmd, mv, err);
}

static void OIFScanStoryCellViews(UIView *v, int depth, BOOL *sawVid, BOOL *sawPhoto) {
    if (!v || depth > 6 || v.hidden || v.alpha < 0.01) return;
    NSString *cn = NSStringFromClass([v class]);
    if ([cn rangeOfString:@"StoryVideoView" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        *sawVid = YES;
        return;
    }
    if ([cn rangeOfString:@"StoryPhotoView" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        *sawPhoto = YES;
    }
    for (UIView *sub in v.subviews) {
        OIFScanStoryCellViews(sub, depth + 1, sawVid, sawPhoto);
        if (*sawVid) return;
    }
}

static int OIFInspectCellMediaTypeFromProgressView(id pv) {
    if (![pv isKindOfClass:[UIView class]]) return 0;
    UIView *cur = (UIView *)pv;
    UIView *cell = nil;
    for (int i = 0; i < 6 && cur; i++) {
        if ([cur isKindOfClass:[UICollectionViewCell class]]) { cell = cur; break; }
        cur = cur.superview;
    }
    if (!cell) return 0;
    BOOL sawVid = NO, sawPhoto = NO;
    OIFScanStoryCellViews(cell, 0, &sawVid, &sawPhoto);
    if (sawVid) return 2;
    if (sawPhoto) return 1;
    return 0;
}

static _Atomic(int) gOIFWDPhotoLog = 0;

static void OIFStartStoryProgressWatchdog(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        static dispatch_source_t timer = nil;
        if (timer) return;
        timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.033 * NSEC_PER_SEC)),
                                  (uint64_t)(0.033 * NSEC_PER_SEC), (uint64_t)(0.01 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(timer, ^{
            double now = CFAbsoluteTimeGetCurrent();
            if (now - gOIFLastNativeTickTS < 0.6) return;
            id pv = OIFVisibleProgressView();
            if (!pv) return;
            if (!origProgSetVal) return;

            id fs = gOIFActiveFSController;
            BOOL isPaused = (fs && (OIFSafeReadBool(fs, "isPaused") || OIFSafeReadBool(fs, "paused")));
            int cellMT = OIFInspectCellMediaTypeFromProgressView(pv);
            BOOL isVid = (cellMT == 2) || (cellMT == 0 && (OIFDetectStoryMediaType(fs, nil, nil) == 2 || gOIFCurrentIsVideo));

            if (isVid) {
                // Video: rescue ONLY if playback reached the last frame and stalled without native advance
                BOOL stalledAtEnd = (gOIFLastRawCurTime >= 1.5 &&
                    ((gOIFCurrentVideoDur >= 2.0 && gOIFLastRawCurTime >= gOIFCurrentVideoDur - 1.50) || gOIFCalcProg >= 0.90f) &&
                    (now - gOIFLastCurAdvanceTS) >= 1.00);
                BOOL pastDur = (gOIFCurrentVideoDur >= 2.0 && gOIFLastRawCurTime >= gOIFCurrentVideoDur + 0.60);
                if (!isPaused && !gOIFAutoAdvancedCurrentItem && (stalledAtEnd || pastDur)) {
                    gOIFAutoAdvancedCurrentItem = YES;
                    WebLog(@"WD_VID_END cur=%.2f dur=%.2f", gOIFLastRawCurTime, gOIFCurrentVideoDur);
                    if (fs) HookedStoryAdvanceNext(fs, sel_registerName("advanceToNextItemWithNavigationAction:"), 5);
                }
                return;
            }

            if (cellMT == 1) gOIFCurrentIsVideo = NO;
            if (now - gOIFLastNativeTickTS < 0.6) return;
            if (fs && (OIFSafeReadBool(fs, "isPaused") || OIFSafeReadBool(fs, "paused"))) {
                gOIFWatchdogStartTS += 0.033;
                return;
            }

            unsigned int numSeg = ((unsigned int (*)(id, SEL))objc_msgSend)(pv, sel_registerName("numberOfSegments"));
            if (numSeg == 0 || numSeg > 100) return;

            unsigned int activeIdx = numSeg;
            for (unsigned int i = 0; i < numSeg; i++) {
                float p = ((float (*)(id, SEL, unsigned int))objc_msgSend)(pv, sel_registerName("progressForSegmentAtIndex:"), i);
                if (p < 0.995f) { activeIdx = i; break; }
            }
            if (activeIdx >= numSeg) return;

            // Already triggered advance once for this exact segment — never loop or jump ahead
            if (pv == gOIFWatchdogAdvancedPV && activeIdx == gOIFWatchdogAdvancedIdx) {
                return;
            }

            if (pv != gOIFWatchdogPV || activeIdx != gOIFWatchdogIdx) {
                gOIFWatchdogPV = pv;
                gOIFWatchdogIdx = activeIdx;
                gOIFWatchdogStartTS = now;
                int wl = atomic_fetch_add(&gOIFWDPhotoLog, 1);
                if (wl < 25) WebLog(@"WD_PHOTO idx=%u/%u cellMT=%d", activeIdx, numSeg, cellMT);
            }
            double elapsed = now - gOIFWatchdogStartTS;
            float calc = (float)(elapsed / 5.0);
            gOIFInWatchdog = 1;
            if (calc >= 1.0f) {
                // Leave at 0.99f (< 0.995f) so watchdog cannot march to activeIdx+1 on its own
                origProgSetVal(pv, sel_registerName("setProgress:forSegmentAtIndex:"), 0.99f, activeIdx);
                gOIFInWatchdog = 0;
                gOIFWatchdogAdvancedPV = pv;
                gOIFWatchdogAdvancedIdx = activeIdx;
                if (fs) {
                    HookedStoryAdvanceNext(fs, sel_registerName("advanceToNextItemWithNavigationAction:"), 5);
                }
            } else {
                origProgSetVal(pv, sel_registerName("setProgress:forSegmentAtIndex:"), calc, activeIdx);
                gOIFInWatchdog = 0;
            }
        });
        dispatch_resume(timer);
    });
}

static void InstallStoryNavDebounce(void) {
    Class fsCls = objc_getClass("IGStoryFullscreenSectionController");
    if (fsCls) {
        Method m = class_getInstanceMethod(fsCls, sel_registerName("advanceToNextItemWithNavigationAction:"));
        if (m) origStoryAdvanceNext = (void (*)(id, SEL, int))method_setImplementation(m, (IMP)HookedStoryAdvanceNext);
    }
    Class vCls = objc_getClass("IGStoryViewerViewController");
    if (vCls) {
        Method m1 = class_getInstanceMethod(vCls, sel_registerName("_proceedToNextChannelWithNavigationAction:"));
        if (m1) origStoryProceedNextCh = (void (*)(id, SEL, int))method_setImplementation(m1, (IMP)HookedStoryProceedNextCh);
        Method m2 = class_getInstanceMethod(vCls, sel_registerName("_rewindToPreviousChannelWithNavigationAction:"));
        if (m2) origStoryRewindPrevCh = (void (*)(id, SEL, int))method_setImplementation(m2, (IMP)HookedStoryRewindPrevCh);
    }
    Class pvCls = objc_getClass("IGStoryFullscreenProgressView");
    if (pvCls) {
        Method mp1 = class_getInstanceMethod(pvCls, sel_registerName("setNumberOfSegments:"));
        if (mp1) origProgSetNumSeg = (void (*)(id, SEL, unsigned int))method_setImplementation(mp1, (IMP)HookedProgSetNumSeg);
        Method mp2 = class_getInstanceMethod(pvCls, sel_registerName("setProgress:forSegmentAtIndex:"));
        if (mp2) origProgSetVal = (void (*)(id, SEL, float, unsigned int))method_setImplementation(mp2, (IMP)HookedProgSetVal);
    }
    if (fsCls) {
        Method mp4 = class_getInstanceMethod(fsCls, sel_registerName("_configureOverlayViewForCell:shouldShowProgressViewAnimation:"));
        if (mp4) origFSConfigOverlay = (void (*)(id, SEL, id, BOOL))method_setImplementation(mp4, (IMP)HookedFSConfigOverlay);
        Method mp3 = class_getInstanceMethod(fsCls, sel_registerName("storyPlayerMediaView:didUpdateProgress:player:captionController:"));
        if (mp3) origMediaDidUpdateProg = (void (*)(id, SEL, id, float, id, id))method_setImplementation(mp3, (IMP)HookedMediaDidUpdateProg);
        Method mp5 = class_getInstanceMethod(fsCls, sel_registerName("storyPlayerMediaViewDidPlayToEnd:"));
        if (mp5) origMediaDidPlayToEnd = (void (*)(id, SEL, id))method_setImplementation(mp5, (IMP)HookedMediaDidPlayToEnd);
        Method mp6 = class_getInstanceMethod(fsCls, sel_registerName("storyPlayerMediaViewDidFailToPlayback:error:"));
        if (mp6) origMediaDidFailPlay = (void (*)(id, SEL, id, id))method_setImplementation(mp6, (IMP)HookedMediaDidFailPlay);
    }
    OIFStartStoryProgressWatchdog();
    WebLog(@"STORY_DEBOUNCE installed adv=%d nextCh=%d prevCh=%d",
           origStoryAdvanceNext != NULL, origStoryProceedNextCh != NULL, origStoryRewindPrevCh != NULL);
}

// === FNFPlayer: Switch OpenGL FNFPlayerLayer -> Zero-Copy FNFIOSurfacePlayerLayer ===
typedef struct {
    char c0, c1, c2, c3;
    int i0;
    unsigned int u1;
    int i2;
    char c4, c5, c6, c7, c8;
} OIFFNFDispCfg;
_Static_assert(sizeof(OIFFNFDispCfg) == 24, "OIFFNFDispCfg must be 24 bytes");

@protocol OIFFNFDispInitProto <NSObject>
- (instancetype)initWithConfig:(OIFFNFDispCfg)cfg;
@end

typedef id (*OIFDispInit1)(__attribute__((ns_consumed)) id, SEL, OIFFNFDispCfg) __attribute__((ns_returns_retained));
typedef id (*OIFDispInit3)(__attribute__((ns_consumed)) id, SEL, OIFFNFDispCfg, id, id) __attribute__((ns_returns_retained));
static OIFDispInit1 origFNFGLInitCfg = NULL;
static OIFDispInit3 origFNFGLInitCfgFull = NULL;
static OIFDispInit1 origFNFIOSurfInitCfg = NULL;
static _Atomic(int) gOIFFNFDispLog = 0;

static id HookedFNFGLInitCfg(__attribute__((ns_consumed)) id self, SEL cmd, OIFFNFDispCfg cfg) __attribute__((ns_returns_retained));
static id HookedFNFGLInitCfg(__attribute__((ns_consumed)) id self, SEL cmd, OIFFNFDispCfg cfg) {
    id res = origFNFGLInitCfg ? origFNFGLInitCfg(self, cmd, cfg) : nil;
    if (res && [res respondsToSelector:sel_registerName("setRenderingThreadPriority:")]) {
        ((void (*)(id, SEL, double))objc_msgSend)(res, sel_registerName("setRenderingThreadPriority:"), 0.95);
    }
    if (atomic_fetch_add(&gOIFFNFDispLog, 1) < 6) WebLog(@"FNF_DISP native GL layer prio=0.95");
    return res;
}

static id HookedFNFGLInitCfgFull(__attribute__((ns_consumed)) id self, SEL cmd, OIFFNFDispCfg cfg, id rThread, id fBuf) __attribute__((ns_returns_retained));
static id HookedFNFGLInitCfgFull(__attribute__((ns_consumed)) id self, SEL cmd, OIFFNFDispCfg cfg, id rThread, id fBuf) {
    id res = origFNFGLInitCfgFull ? origFNFGLInitCfgFull(self, cmd, cfg, rThread, fBuf) : nil;
    if (res && [res respondsToSelector:sel_registerName("setRenderingThreadPriority:")]) {
        ((void (*)(id, SEL, double))objc_msgSend)(res, sel_registerName("setRenderingThreadPriority:"), 0.95);
    }
    return res;
}

static id HookedFNFIOSurfInitCfg(__attribute__((ns_consumed)) id self, SEL cmd, OIFFNFDispCfg cfg) __attribute__((ns_returns_retained));
static id HookedFNFIOSurfInitCfg(__attribute__((ns_consumed)) id self, SEL cmd, OIFFNFDispCfg cfg) {
    if (atomic_fetch_add(&gOIFFNFDispLog, 1) < 10) {
        WebLog(@"FNF_DISP FNFIOSurfacePlayerLayer active");
    }
    return origFNFIOSurfInitCfg ? origFNFIOSurfInitCfg(self, cmd, cfg) : nil;
}

// === FNF B-Frame Pre-Roll Sync (eliminates 1st-second out-of-order B-frame jitter) ===
typedef struct {
    int64_t value;
    int32_t timescale;
    uint32_t flags;
    int64_t epoch;
} OIFCMTime;
_Static_assert(sizeof(OIFCMTime) == 24, "OIFCMTime must be 24 bytes");

static double OIFCMTimeSec(OIFCMTime t) {
    return (t.timescale > 0 && (t.flags & 1)) ? ((double)t.value / (double)t.timescale) : -1.0;
}

static void (*origFNFResume)(id, SEL) = NULL;
static void (*origFNFClockSet)(id, SEL, OIFCMTime) = NULL;
static void (*origFNFClockResume)(id, SEL) = NULL;
static void (*origFNFClockPause)(id, SEL) = NULL;
static void (*origFNFAudioPlay)(id, SEL, OIFCMTime) = NULL;
static void (*origFNFAudioPause)(id, SEL) = NULL;
static void (*origFNFAudioStop)(id, SEL) = NULL;
static id (*origFNFAddBuf)(id, SEL, void *, OIFCMTime, uint64_t) = NULL;

static NSObject *gPreRollLock = nil;
static uint32_t gPreRollGen = 0;
static BOOL gInPreRoll = NO;
static int gPreRollFrames = 0;
static double gPreRollT0 = 0;
static __weak id gHeldClock = nil;
static OIFCMTime gHeldClockTime = {0, 1, 1, 0};
static BOOL gHasHeldClockResume = NO;
static __weak id gHeldAudioQ = nil;
static OIFCMTime gHeldAudioTime = {0, 1, 1, 0};
static BOOL gHasHeldAudioPlay = NO;
static dispatch_queue_t gHeldRunningQ = nil;
static _Atomic(int) gPreRollLogCount = 0;

static void OIFReleasePreRoll(uint32_t gen, const char *reason) {
    id clk = nil, aud = nil;
    OIFCMTime clkT = {0, 1, 1, 0}, audT = {0, 1, 1, 0};
    BOOL doClk = NO, doAud = NO;
    int frames = 0;
    double ms = 0;
    dispatch_queue_t rq = nil;

    @synchronized(gPreRollLock) {
        if (!gInPreRoll || gen != gPreRollGen) return;
        gInPreRoll = NO;
        frames = gPreRollFrames;
        ms = (CFAbsoluteTimeGetCurrent() - gPreRollT0) * 1000.0;
        if (gHasHeldClockResume && gHeldClock) { clk = gHeldClock; clkT = gHeldClockTime; doClk = YES; }
        if (gHasHeldAudioPlay && gHeldAudioQ) { aud = gHeldAudioQ; audT = gHeldAudioTime; doAud = YES; }
        gHasHeldClockResume = NO;
        gHasHeldAudioPlay = NO;
        rq = gHeldRunningQ;
    }

    if (atomic_fetch_add(&gPreRollLogCount, 1) < 20) {
        WebLog(@"FNF_PREROLL release(%s) frames=%d ms=%.0f clk=%d aud=%d", reason, frames, ms, doClk, doAud);
    }
    if (!doClk && !doAud) return;

    dispatch_block_t run = ^{
        if (doClk && clk) {
            if (origFNFClockSet) origFNFClockSet(clk, sel_registerName("set:"), clkT);
            if (origFNFClockResume) origFNFClockResume(clk, sel_registerName("resume"));
        }
        if (doAud && aud && origFNFAudioPlay) {
            origFNFAudioPlay(aud, sel_registerName("playWithStartTime:"), audT);
        }
    };
    if (rq) dispatch_async(rq, run);
    else dispatch_async(dispatch_get_main_queue(), run);
}

static void OIFCancelPreRoll(void) {
    if (!gPreRollLock) return;
    @synchronized(gPreRollLock) {
        gPreRollGen++;
        gInPreRoll = NO;
        gHasHeldClockResume = NO;
        gHasHeldAudioPlay = NO;
    }
}

static void HookedFNFResume(id self, SEL cmd) {
    Ivar iv = class_getInstanceVariable([self class], "_runningQueue");
    if (iv) {
        id q = object_getIvar(self, iv);
        if (q && [NSStringFromClass([q class]) rangeOfString:@"OS_dispatch_queue"].location != NSNotFound) {
            @synchronized(gPreRollLock) { gHeldRunningQ = (dispatch_queue_t)q; }
        }
    }
    if (origFNFResume) origFNFResume(self, cmd);
}

static void HookedFNFClockSet(id self, SEL cmd, OIFCMTime t) {
    double sec = OIFCMTimeSec(t);
    if (origFNFClockSet) origFNFClockSet(self, cmd, t);
    if (sec >= 0.0 && sec <= 0.05) {
        uint32_t gen = 0;
        @synchronized(gPreRollLock) {
            // If already in preroll for this same clock with 0 frames, just update held time
            if (gInPreRoll && gHeldClock == self && gPreRollFrames == 0) {
                gHeldClockTime = t;
                return;
            }
            gPreRollGen++;
            gen = gPreRollGen;
            gInPreRoll = YES;
            gPreRollFrames = 0;
            gPreRollT0 = CFAbsoluteTimeGetCurrent();
            gHeldClock = self;
            gHeldClockTime = t;
            gHasHeldClockResume = NO;
            gHasHeldAudioPlay = NO;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
            OIFReleasePreRoll(gen, "timeout");
        });
    } else if (gHeldClock == self) {
        OIFCancelPreRoll();
    }
}

static void HookedFNFClockResume(id self, SEL cmd) {
    BOOL hold = NO;
    uint32_t relGen = 0;
    @synchronized(gPreRollLock) {
        if (gInPreRoll && (gHeldClock == nil || gHeldClock == self)) {
            gHeldClock = self;
            gHasHeldClockResume = YES;
            hold = YES;
            if (gPreRollFrames >= 4) {
                relGen = gPreRollGen;
            }
        }
    }
    if (relGen) {
        OIFReleasePreRoll(relGen, "6frames_on_resume");
        return;
    }
    if (hold) return;
    if (origFNFClockResume) origFNFClockResume(self, cmd);
}

static void HookedFNFClockPause(id self, SEL cmd) {
    BOOL shouldCancel = NO;
    @synchronized(gPreRollLock) {
        if (gInPreRoll && gHeldClock == self) shouldCancel = YES;
    }
    if (shouldCancel) OIFCancelPreRoll();
    if (origFNFClockPause) origFNFClockPause(self, cmd);
}

static OSStatus (*origAudioQueueStart)(AudioQueueRef, const AudioTimeStamp *) = NULL;
static AudioQueueRef gOIFLastAQ = NULL;
static float gOIFDesiredAudioRate = 1.0f;

static OSStatus HookedAudioQueueStart(AudioQueueRef inAQ, const AudioTimeStamp *inStartTime) {
    if (inAQ) {
        if (inAQ != gOIFLastAQ) {
            gOIFLastAQ = inAQ;
            UInt32 enable = 1;
            AudioQueueSetProperty(inAQ, kAudioQueueProperty_EnableTimePitch, &enable, sizeof(enable));
            UInt32 algo = kAudioQueueTimePitchAlgorithm_TimeDomain;
            AudioQueueSetProperty(inAQ, kAudioQueueProperty_TimePitchAlgorithm, &algo, sizeof(algo));
        }
        AudioQueueSetParameter(inAQ, kAudioQueueParam_PlayRate, gOIFDesiredAudioRate);
    }
    return origAudioQueueStart ? origAudioQueueStart(inAQ, inStartTime) : noErr;
}

void OIFSetFNFAudioRate(float rate) {
    gOIFDesiredAudioRate = rate;
    AudioQueueRef aqRef = gOIFLastAQ;
    if (!aqRef) return;
    AudioQueueSetParameter(aqRef, kAudioQueueParam_PlayRate, rate);
}

static void HookedFNFAudioPlay(id self, SEL cmd, OIFCMTime startTime) {
    BOOL hold = NO;
    uint32_t relGen = 0;
    @synchronized(gPreRollLock) {
        if (gInPreRoll) {
            gHeldAudioQ = self;
            gHeldAudioTime = startTime;
            gHasHeldAudioPlay = YES;
            hold = YES;
            if (gPreRollFrames >= 4 && gHasHeldClockResume) {
                relGen = gPreRollGen;
            }
        }
    }
    if (relGen) {
        OIFReleasePreRoll(relGen, "6frames_on_aud");
        return;
    }
    if (hold) return;
    if (origFNFAudioPlay) origFNFAudioPlay(self, cmd, startTime);
}

static void HookedFNFAudioPause(id self, SEL cmd) {
    BOOL shouldCancel = NO;
    @synchronized(gPreRollLock) {
        if (gInPreRoll && gHeldAudioQ == self) shouldCancel = YES;
    }
    if (shouldCancel) OIFCancelPreRoll();
    if (origFNFAudioPause) origFNFAudioPause(self, cmd);
}

static void HookedFNFAudioStop(id self, SEL cmd) {
    BOOL shouldCancel = NO;
    @synchronized(gPreRollLock) {
        if (gInPreRoll && gHeldAudioQ == self) shouldCancel = YES;
    }
    if (shouldCancel) OIFCancelPreRoll();
    if (origFNFAudioStop) origFNFAudioStop(self, cmd);
}

static id HookedFNFAddBuf(id self, SEL cmd, void *buf, OIFCMTime pts, uint64_t ifr) {
    id res = origFNFAddBuf ? origFNFAddBuf(self, cmd, buf, pts, ifr) : nil;
    if (buf != NULL && gInPreRoll) {
        uint32_t relGen = 0;
        @synchronized(gPreRollLock) {
            if (gInPreRoll) {
                gPreRollFrames++;
                if (gPreRollFrames >= 4 && gHasHeldClockResume) {
                    relGen = gPreRollGen;
                }
            }
        }
        if (relGen) OIFReleasePreRoll(relGen, "6frames");
    }
    return res;
}

static void InstallFNFXRay(void) {
    gPreRollLock = [NSObject new];
    extern void MSHookFunction(void *symbol, void *replace, void **result);
    MSHookFunction((void *)AudioQueueStart, (void *)HookedAudioQueueStart, (void **)&origAudioQueueStart);
    Class sp = objc_getClass("FNFSynchronousPlayer");
    if (sp) {
        Method m = class_getInstanceMethod(sp, sel_registerName("_resumePlayback"));
        if (m) origFNFResume = (void (*)(id, SEL))method_setImplementation(m, (IMP)HookedFNFResume);
    }
    Class clk = objc_getClass("FNFRealClock");
    if (clk) {
        Method m;
        if ((m = class_getInstanceMethod(clk, sel_registerName("set:")))) origFNFClockSet = (void (*)(id, SEL, OIFCMTime))method_setImplementation(m, (IMP)HookedFNFClockSet);
        if ((m = class_getInstanceMethod(clk, sel_registerName("resume")))) origFNFClockResume = (void (*)(id, SEL))method_setImplementation(m, (IMP)HookedFNFClockResume);
        if ((m = class_getInstanceMethod(clk, sel_registerName("pause")))) origFNFClockPause = (void (*)(id, SEL))method_setImplementation(m, (IMP)HookedFNFClockPause);
    }
    Class aq = objc_getClass("FNFAudioQueue");
    if (aq) {
        Method m;
        if ((m = class_getInstanceMethod(aq, sel_registerName("playWithStartTime:")))) origFNFAudioPlay = (void (*)(id, SEL, OIFCMTime))method_setImplementation(m, (IMP)HookedFNFAudioPlay);
        if ((m = class_getInstanceMethod(aq, sel_registerName("pause")))) origFNFAudioPause = (void (*)(id, SEL))method_setImplementation(m, (IMP)HookedFNFAudioPause);
        if ((m = class_getInstanceMethod(aq, sel_registerName("stop")))) origFNFAudioStop = (void (*)(id, SEL))method_setImplementation(m, (IMP)HookedFNFAudioStop);
    }
    Class fb = objc_getClass("FNFPlayerFramesBuffer");
    if (fb) {
        Method m = class_getInstanceMethod(fb, sel_registerName("addBuffer:presentationTimeStamp:iFrameEnqueued:"));
        if (m) origFNFAddBuf = (id (*)(id, SEL, void *, OIFCMTime, uint64_t))method_setImplementation(m, (IMP)HookedFNFAddBuf);
    }
}

static void InstallFNFTuningHooks(void) {
    Class glCls = objc_getClass("FNFPlayerLayer");
    Class ioCls = objc_getClass("FNFIOSurfacePlayerLayer");
    if (glCls && ioCls) {
        Method m1 = class_getInstanceMethod(glCls, sel_registerName("initWithConfig:"));
        if (m1) origFNFGLInitCfg = (OIFDispInit1)method_setImplementation(m1, (IMP)HookedFNFGLInitCfg);
        Method m2 = class_getInstanceMethod(glCls, sel_registerName("initWithConfig:renderingThread:framesBuffer:"));
        if (m2) origFNFGLInitCfgFull = (OIFDispInit3)method_setImplementation(m2, (IMP)HookedFNFGLInitCfgFull);
    }
    if (ioCls) {
        Method m3 = class_getInstanceMethod(ioCls, sel_registerName("initWithConfig:"));
        if (m3) origFNFIOSurfInitCfg = (OIFDispInit1)method_setImplementation(m3, (IMP)HookedFNFIOSurfInitCfg);
    }
    InstallFNFXRay();
    WebLog(@"FNF_DISP_HOOK installed gl=%d glFull=%d io=%d",
           origFNFGLInitCfg != NULL, origFNFGLInitCfgFull != NULL, origFNFIOSurfInitCfg != NULL);
}


static id (*origExpRespParse)(id, SEL, id) = NULL;


static id HookedExpRespParse(id self, SEL cmd, id resp) {
    id res = origExpRespParse ? origExpRespParse(self, cmd, resp) : nil;
    if (res) {
        return res;
    }
    if ([resp isKindOfClass:[NSDictionary class]] && origExpRespParse) {
        NSMutableDictionary *v3 = [(NSDictionary *)resp mutableCopy];
        v3[@"clusters"] = @[@{
            @"id": @"explore_all:0",
            @"title": @"For You",
            @"name": @"For You",
            @"type": @"explore_all",
            @"labels": @[],
            @"can_mute": @NO,
            @"is_muted": @NO,
            @"ranked_position": @0
        }];
        res = origExpRespParse(self, cmd, v3);
        if (res) {
            return res;
        }
        NSMutableDictionary *v1 = [(NSDictionary *)resp mutableCopy];
        v1[@"clusters"] = @[];
        res = origExpRespParse(self, cmd, v1);
        if (res) {
            return res;
        }
    }
    WebLog(@"EXP_PARSE_NIL");
    return nil;
}

static void OIFInstallExploreResponseHook(void) {
    SEL pSel = sel_registerName("parsedObjectFromResponse:");
    Class c1 = objc_getClass("IGExploreTopicalFeedResponseParser");
    if (c1) {
        Method m = class_getInstanceMethod(c1, pSel);
        if (m) origExpRespParse = (id (*)(id, SEL, id))method_setImplementation(m, (IMP)HookedExpRespParse);
    }

}

static void (*origDidRegRemote)(id, SEL, id, id) = NULL;
static void (*origNavPushVC)(id, SEL, id, BOOL) = NULL;

static void HookedDidRegRemote(id self, SEL cmd, id app, id token) {
    NSData *td = [token isKindOfClass:[NSData class]] ? (NSData *)token : nil;
    NSMutableString *hex = [NSMutableString stringWithCapacity:td.length * 2];
    if (td.length) {
        const uint8_t *b = (const uint8_t *)td.bytes;
        for (NSUInteger i = 0; i < td.length; i++) [hex appendFormat:@"%02x", b[i]];
    }
    NSString *pref = hex.length >= 8 ? [hex substringToIndex:8] : hex;
    WebLog(@"APNS_TOKEN_OK len=%lu pref=%@ cls=%@", (unsigned long)td.length, pref, NSStringFromClass([self class]));
    if (origDidRegRemote) origDidRegRemote(self, cmd, app, token);
    if (hex.length >= 32) {
        NSString *tokCopy = [hex copy];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            if (atomic_load(&gOIFPushRegSeen)) return;
            NSString *uid = AnyIGCookieValue(@"ds_user_id") ?: @"";
            NSString *guid = [[[UIDevice currentDevice] identifierForVendor] UUIDString] ?: @"00000000-0000-0000-0000-000000000000";
            NSMutableDictionary *p = [@{
                @"device_token": tokCopy,
                @"device_type": @"apple_push",
                @"is_main_push_channel": @"true",
                @"guid": guid,
                @"phone_id": guid
            } mutableCopy];
            if (uid.length) p[@"users"] = uid;
            NSInteger rc = 0;
            OIFSendPushRegister(p, @"manual_apns", &rc);
        });
    }
}


static BOOL OIFIsTruthy(id val) {
    if ([val isKindOfClass:[NSNumber class]]) return [(NSNumber *)val boolValue];
    if ([val isKindOfClass:[NSString class]]) {
        NSString *s = [(NSString *)val lowercaseString];
        return ([s isEqualToString:@"true"] || [s isEqualToString:@"1"] || [s isEqualToString:@"yes"]);
    }
    return NO;
}

static volatile int gOIFEnableIPadFullscreen;
static NSString *const kOIFFullscreenPrefKey = @"OIFIPadFullscreenEnabled";
static BOOL OIFIsFullscreenPrefEnabled(void);
static void OIFRestartInstagramProcess(void);

@interface OIFPushSettingsViewController : UITableViewController
@property (nonatomic, copy) NSString *contentType;
@property (nonatomic, copy) NSString *pageTitle;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *sections;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
- (instancetype)initWithContentType:(NSString *)ct title:(NSString *)title;
@end

@implementation OIFPushSettingsViewController
- (instancetype)initWithContentType:(NSString *)ct title:(NSString *)title {
    self = [super initWithStyle:UITableViewStyleGrouped];
    if (self) {
        _contentType = [ct copy];
        _pageTitle = [title copy];
        _sections = [NSMutableArray array];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.pageTitle.length ? self.pageTitle : @"Push-уведомления";
    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleGray];
    self.spinner.hidesWhenStopped = YES;
    self.tableView.backgroundView = self.spinner;
    self.refreshControl = [UIRefreshControl new];
    [self.refreshControl addTarget:self action:@selector(loadSettings) forControlEvents:UIControlEventValueChanged];
    [self.spinner startAnimating];
    [self oifEnsureFullscreenSection];
    [self loadSettings];
}

- (void)oifEnsureFullscreenSection {
    if (!self.sections) self.sections = [NSMutableArray array];
    for (NSDictionary *sec in self.sections) {
        if ([sec[@"_oif_fs_sec"] boolValue]) return;
    }
    NSMutableDictionary *fsItem = [@{
        @"title": @"Полноэкранный режим",
        @"subtitle": @"Перезапускает Instagram после изменения",
        @"ui_type": @"toggle",
        @"checked": @(OIFIsFullscreenPrefEnabled()),
        @"_oif_fs_item": @YES
    } mutableCopy];
    NSMutableDictionary *fsSec = [@{
        @"title": @"Экран (iPad)",
        @"footer": @"При переключении приложение перезапустится для применения полноэкранного режима.",
        @"items": [@[fsItem] mutableCopy],
        @"_oif_fs_sec": @YES
    } mutableCopy];
    [self.sections insertObject:fsSec atIndex:0];
}

- (void)oifOnFullscreenSwitchChanged:(UISwitch *)sw {
    [[NSUserDefaults standardUserDefaults] setBool:sw.on forKey:kOIFFullscreenPrefKey];
    gOIFEnableIPadFullscreen = sw.on ? 1 : 0;
    if (self.sections.count > 0 && [self.sections[0][@"_oif_fs_sec"] boolValue]) {
        NSArray *itms = self.sections[0][@"items"];
        if (itms.count > 0 && [itms[0] isKindOfClass:[NSMutableDictionary class]]) {
            itms[0][@"checked"] = @(sw.on);
        }
    }
    OIFRestartInstagramProcess();
}

- (NSDictionary *)pushHeaders {
    return @{
        @"User-Agent": @"Instagram 312.0.0.22.114 (iPhone14,3; iOS 17_2; en_US; en; scale=3.00; 1284x2778; 550915295)",
        @"X-IG-App-ID": @"936619743392459",
        @"X-ASBD-ID": @"129477",
        @"X-IG-WWW-Claim": @"0",
        @"X-Requested-With": @"XMLHttpRequest",
        @"Referer": @"https://www.instagram.com/",
        @"Origin": @"https://www.instagram.com"
    };
}

- (void)loadSettings {
    NSString *ct = self.contentType;
    NSDictionary *hdrs = [self pushHeaders];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSString *path = ct.length
            ? [NSString stringWithFormat:@"/api/v1/notifications/get_notification_settings/?content_type=%@", FormEncode(ct)]
            : @"/api/v1/notifications/get_notification_settings/";
        NSInteger code = 0;
        NSError *err = nil;
        NSData *raw = OIFWebRequest(@"GET", path, nil, nil, hdrs, &code, &err);
        NSString *snip = raw.length ? ([[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding] ?: @"") : @"";
        if (snip.length > 900) snip = [snip substringToIndex:900];
        WebLog(@"PUSH_UI_LOAD ct=%@ http=%ld len=%lu body=%@", ct ?: @"root", (long)code, (unsigned long)raw.length, ct.length ? snip : @"(root)");

        id parsed = raw.length ? [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil] : nil;
        NSMutableArray *built = [NSMutableArray array];
        if (code == 200 && [parsed isKindOfClass:[NSDictionary class]]) {
            NSArray *rawSecs = [parsed[@"sections"] isKindOfClass:[NSArray class]] ? parsed[@"sections"] : nil;
            if (!rawSecs && [parsed[@"content_groups"] isKindOfClass:[NSArray class]]) rawSecs = parsed[@"content_groups"];
            for (id s in rawSecs) {
                if (![s isKindOfClass:[NSDictionary class]]) continue;
                NSMutableDictionary *ms = [(NSDictionary *)s mutableCopy];
                NSArray *rawItems = [s[@"items"] isKindOfClass:[NSArray class]] ? s[@"items"] :
                                    ([s[@"options"] isKindOfClass:[NSArray class]] ? s[@"options"] : @[]);
                NSMutableArray *mitems = [NSMutableArray array];
                for (id it in rawItems) {
                    if ([it isKindOfClass:[NSDictionary class]]) [mitems addObject:[(NSDictionary *)it mutableCopy]];
                }
                if (mitems.count) {
                    ms[@"items"] = mitems;
                    [built addObject:ms];
                }
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            OIFPushSettingsViewController *strong = weakSelf;
            if (!strong) return;
            [strong.spinner stopAnimating];
            [strong.refreshControl endRefreshing];
            strong.sections = built;
            if (!built.count) {
                UILabel *lbl = [UILabel new];
                lbl.textAlignment = NSTextAlignmentCenter;
                lbl.numberOfLines = 0;
                lbl.textColor = [UIColor grayColor];
                lbl.text = [NSString stringWithFormat:@"Не удалось загрузить (HTTP %ld).\nПотяни вниз для повтора.", (long)code];
                strong.tableView.backgroundView = lbl;
            } else {
                strong.tableView.backgroundView = nil;
            }
            [strong.tableView reloadData];
        });
    });
}

- (void)saveSettingForItem:(NSDictionary *)item value:(NSString *)val {
    NSString *ct = [item[@"content_type"] isKindOfClass:[NSString class]] ? item[@"content_type"] : (self.contentType ?: @"");
    NSString *ch = [item[@"channel"] isKindOfClass:[NSString class]] ? item[@"channel"] : @"push";
    if (!ct.length) return;
    NSDictionary *hdrs = [self pushHeaders];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSString *bodyStr = [NSString stringWithFormat:@"content_type=%@&setting_value=%@&channel=%@",
                             FormEncode(ct), FormEncode(val ?: @""), FormEncode(ch)];
        NSData *bd = [bodyStr dataUsingEncoding:NSUTF8StringEncoding];
        NSInteger code = 0;
        NSError *err = nil;
        NSData *raw = OIFWebRequest(@"POST", @"/api/v1/notifications/change_notification_settings/",
                                    @"application/x-www-form-urlencoded", bd, hdrs, &code, &err);
        NSString *snip = raw.length ? ([[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding] ?: @"") : @"";
        if (snip.length > 200) snip = [snip substringToIndex:200];
        WebLog(@"PUSH_UI_SAVE ct=%@ val=%@ http=%ld body=%@", ct, val ?: @"", (long)code, snip);
    });
}

- (void)onSwitchChanged:(UISwitch *)sw {
    NSInteger sec = sw.tag / 1000;
    NSInteger row = sw.tag % 1000;
    if (sec < 0 || sec >= (NSInteger)self.sections.count) return;
    NSMutableArray *items = self.sections[(NSUInteger)sec][@"items"];
    if (row < 0 || row >= (NSInteger)items.count) return;
    NSMutableDictionary *item = items[(NSUInteger)row];
    item[@"checked"] = @(sw.on);
    NSString *ct = [item[@"content_type"] isKindOfClass:[NSString class]] ? item[@"content_type"] : @"";
    NSString *val = sw.on ? @"on" : @"off";
    if ([ct isEqualToString:@"mute_all"]) {
        long long ts = sw.on ? ((long long)[[NSDate date] timeIntervalSince1970] + 3600LL) : 0LL;
        val = [NSString stringWithFormat:@"%lld", ts];
    }
    [self saveSettingForItem:item value:val];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    [self oifEnsureFullscreenSection];
    return (NSInteger)self.sections.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    id t = self.sections[(NSUInteger)section][@"title"];
    return [t isKindOfClass:[NSString class]] ? (NSString *)t : nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    id f = self.sections[(NSUInteger)section][@"footer"];
    return ([f isKindOfClass:[NSString class]] && [(NSString *)f length]) ? (NSString *)f : nil;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    NSArray *items = self.sections[(NSUInteger)section][@"items"];
    return (NSInteger)items.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"OIFPushCell"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"OIFPushCell"];
    NSDictionary *item = self.sections[(NSUInteger)indexPath.section][@"items"][(NSUInteger)indexPath.row];
    cell.textLabel.text = [item[@"title"] isKindOfClass:[NSString class]] ? item[@"title"] : @"";
    cell.textLabel.numberOfLines = 0;
    cell.detailTextLabel.text = [item[@"subtitle"] isKindOfClass:[NSString class]] ? item[@"subtitle"] : nil;
    cell.detailTextLabel.textColor = [UIColor grayColor];

    NSString *uiType = [item[@"ui_type"] isKindOfClass:[NSString class]] ? item[@"ui_type"] : @"";
    if ([uiType isEqualToString:@"toggle"]) {
        UISwitch *sw = [[UISwitch alloc] init];
        sw.on = OIFIsTruthy(item[@"checked"]);
        sw.tag = indexPath.section * 1000 + indexPath.row;
        if ([item[@"_oif_fs_item"] boolValue]) {
            [sw addTarget:self action:@selector(oifOnFullscreenSwitchChanged:) forControlEvents:UIControlEventValueChanged];
        } else {
            [sw addTarget:self action:@selector(onSwitchChanged:) forControlEvents:UIControlEventValueChanged];
        }
        cell.accessoryView = sw;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if ([uiType isEqualToString:@"navigation"]) {
        cell.accessoryView = nil;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    } else {
        BOOL chk = OIFIsTruthy(item[@"checked"]);
        cell.accessoryView = nil;
        cell.accessoryType = chk ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSMutableArray *items = self.sections[(NSUInteger)indexPath.section][@"items"];
    NSMutableDictionary *item = items[(NSUInteger)indexPath.row];
    NSString *uiType = [item[@"ui_type"] isKindOfClass:[NSString class]] ? item[@"ui_type"] : @"";
    if ([uiType isEqualToString:@"navigation"]) {
        NSString *subCT = [item[@"content_type"] isKindOfClass:[NSString class]] ? item[@"content_type"] : nil;
        NSString *subTitle = [item[@"title"] isKindOfClass:[NSString class]] ? item[@"title"] : @"Настройки";
        if (subCT.length) {
            OIFPushSettingsViewController *sub = [[OIFPushSettingsViewController alloc] initWithContentType:subCT title:subTitle];
            [self.navigationController pushViewController:sub animated:YES];
        }
    } else if (![uiType isEqualToString:@"toggle"]) {
        for (NSMutableDictionary *other in items) other[@"checked"] = @NO;
        item[@"checked"] = @YES;
        [tableView reloadSections:[NSIndexSet indexSetWithIndex:(NSUInteger)indexPath.section] withRowAnimation:UITableViewRowAnimationNone];
        NSString *val = item[@"setting_value"] ? [item[@"setting_value"] description] :
                        (item[@"value"] ? [item[@"value"] description] : @"");
        [self saveSettingForItem:item value:val];
    }
}
@end

static _Atomic(int) gNavPushLogCount = 0;
static void HookedNavPushVC(id self, SEL cmd, id vc, BOOL anim) {
    if (vc) {
        NSString *cn = NSStringFromClass([vc class]);
        NSURL *u = nil;
        if ([vc respondsToSelector:sel_registerName("targetURL")]) {
            u = ((NSURL *(*)(id, SEL))objc_msgSend)(vc, sel_registerName("targetURL"));
        }
        NSString *ustr = [u isKindOfClass:[NSURL class]] ? u.absoluteString : @"";
        if (atomic_fetch_add(&gNavPushLogCount, 1) < 40) {
            WebLog(@"NAV_PUSH cls=%@ url=%@", cn, ustr);
        }
        if ([ustr rangeOfString:@"/push/preferences" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            OIFPushSettingsViewController *pushVC = [[OIFPushSettingsViewController alloc] initWithContentType:nil title:@"Push-уведомления"];
            if (origNavPushVC) origNavPushVC(self, cmd, pushVC, anim);
            return;
        }
    }
    if (origNavPushVC) origNavPushVC(self, cmd, vc, anim);
}


// === Comment GIF & Photo Renderer ===
static NSMutableDictionary<NSString *, NSDictionary *> *gOIFCommentMediaByPK = nil;
static NSCache *gOIFCommentMediaImgCache = nil;
static NSURLSession *gOIFCommentMediaSession = nil;
static const void *kOIFCommentMediaInfoKey = &kOIFCommentMediaInfoKey;
static const void *kOIFCommentMediaURLKey = &kOIFCommentMediaURLKey;
static Class gOIFCommentCellCls = Nil;
static CGSize (*origCommentSizeForItem)(id, SEL, NSInteger) = NULL;
static id (*origCommentCellForItem)(id, SEL, NSInteger) = NULL;
static void (*origCommentCellLayout)(id, SEL) = NULL;

static void OIFInitCommentMediaStores(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gOIFCommentMediaByPK = [NSMutableDictionary dictionary];
        gOIFCommentMediaImgCache = [[NSCache alloc] init];
        gOIFCommentMediaImgCache.countLimit = 25;
        gOIFCommentMediaImgCache.totalCostLimit = 18 * 1024 * 1024;
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 15.0;
        cfg.HTTPMaximumConnectionsPerHost = 4;
        gOIFCommentMediaSession = [NSURLSession sessionWithConfiguration:cfg];
    });
}

static NSDictionary *OIFExtractMediaFromCommentDict(NSDictionary *cd) {
    if (![cd isKindOfClass:[NSDictionary class]]) return nil;
    // 1) GIF (giphy_media_info)
    NSDictionary *giphy = [cd[@"giphy_media_info"] isKindOfClass:[NSDictionary class]] ? cd[@"giphy_media_info"] : nil;
    NSDictionary *images = [giphy[@"images"] isKindOfClass:[NSDictionary class]] ? giphy[@"images"] : nil;
    if (images.count) {
        NSDictionary *img = [images[@"fixed_height"] isKindOfClass:[NSDictionary class]] ? images[@"fixed_height"] :
                            ([images[@"fixed_width"] isKindOfClass:[NSDictionary class]] ? images[@"fixed_width"] :
                             ([images[@"original"] isKindOfClass:[NSDictionary class]] ? images[@"original"] : nil));
        if (!img) {
            for (id v in [images objectEnumerator]) {
                if ([v isKindOfClass:[NSDictionary class]]) { img = v; break; }
            }
        }
        if (img) {
            NSString *gifURL = [img[@"url"] isKindOfClass:[NSString class]] ? img[@"url"] : nil;
            NSString *webpURL = [img[@"webp"] isKindOfClass:[NSString class]] ? img[@"webp"] : nil;
            NSString *primary = gifURL.length ? gifURL : webpURL;
            if (primary.length) {
                double w = [img[@"width"] respondsToSelector:@selector(doubleValue)] ? [img[@"width"] doubleValue] : 200.0;
                double h = [img[@"height"] respondsToSelector:@selector(doubleValue)] ? [img[@"height"] doubleValue] : 150.0;
                return @{@"url": primary, @"fallback": webpURL ?: @"", @"w": @(w > 0 ? w : 200.0), @"h": @(h > 0 ? h : 150.0), @"isGif": @YES};
            }
        }
    }
    // 2) Photo comment (media_comment_info / image_versions2)
    NSDictionary *mci = [cd[@"media_comment_info"] isKindOfClass:[NSDictionary class]] ? cd[@"media_comment_info"] : nil;
    NSDictionary *iv2 = nil;
    if ([cd[@"image_versions2"] isKindOfClass:[NSDictionary class]]) iv2 = cd[@"image_versions2"];
    else if ([mci[@"image_versions2"] isKindOfClass:[NSDictionary class]]) iv2 = mci[@"image_versions2"];
    else if ([mci[@"media"] isKindOfClass:[NSDictionary class]] && [mci[@"media"][@"image_versions2"] isKindOfClass:[NSDictionary class]]) {
        iv2 = mci[@"media"][@"image_versions2"];
    }
    if (iv2) {
        NSArray *cands = [iv2[@"candidates"] isKindOfClass:[NSArray class]] ? iv2[@"candidates"] : nil;
        NSDictionary *best = nil;
        long long bestArea = -1;
        for (id c in cands) {
            if (![c isKindOfClass:[NSDictionary class]]) continue;
            NSString *u = [c[@"url"] isKindOfClass:[NSString class]] ? c[@"url"] : nil;
            if (!u.length || OIFIsHEICURL(u)) continue;
            long long w = [c[@"width"] longLongValue];
            long long h = [c[@"height"] longLongValue];
            long long area = w * (h > 0 ? h : w);
            if (!best || (w <= 720 && area > bestArea)) {
                best = c;
                bestArea = area;
            }
        }
        if (best && [best[@"url"] isKindOfClass:[NSString class]]) {
            double w = [best[@"width"] doubleValue] ?: 200.0;
            double h = [best[@"height"] doubleValue] ?: 200.0;
            return @{@"url": best[@"url"], @"fallback": @"", @"w": @(w), @"h": @(h), @"isGif": @NO};
        }
    }
    return nil;
}

static void OIFIndexCommentMediaArray(NSArray *arr, int *indexedCount, int *mciLogged) {
    if (![arr isKindOfClass:[NSArray class]]) return;
    OIFInitCommentMediaStores();
    for (id obj in arr) {
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *cd = (NSDictionary *)obj;
        NSString *pk = [cd[@"pk"] description];
        NSDictionary *info = OIFExtractMediaFromCommentDict(cd);
        if (pk.length && info) {
            @synchronized(gOIFCommentMediaByPK) {
                if (gOIFCommentMediaByPK.count > 600) [gOIFCommentMediaByPK removeAllObjects];
                gOIFCommentMediaByPK[pk] = info;
            }
            if (indexedCount) (*indexedCount)++;
        } else if (mciLogged && *mciLogged < 2 && [cd[@"media_comment_info"] isKindOfClass:[NSDictionary class]]) {
            (*mciLogged)++;
            NSData *jd = [NSJSONSerialization dataWithJSONObject:cd[@"media_comment_info"] options:0 error:nil];
            NSString *js = jd ? ([[NSString alloc] initWithData:jd encoding:NSUTF8StringEncoding] ?: @"") : @"";
            if (js.length > 500) js = [js substringToIndex:500];
            WebLog(@"COMMENT_MCI_RAW pk=%@ mci=%@", pk ?: @"?", js);
        }
        if ([cd[@"preview_child_comments"] isKindOfClass:[NSArray class]]) {
            OIFIndexCommentMediaArray(cd[@"preview_child_comments"], indexedCount, mciLogged);
        }
    }
}

static _Atomic(int) gOIFCommentCtrlLog = 0;
static NSDictionary *OIFCommentMediaForController(id ctrl) {
    if (!ctrl || !gOIFCommentMediaByPK) return nil;
    id model = nil;
    for (NSString *selName in @[@"commentModel", @"_commentModel", @"model"]) {
        SEL s = sel_registerName(selName.UTF8String);
        if ([ctrl respondsToSelector:s]) {
            model = ((id (*)(id, SEL))objc_msgSend)(ctrl, s);
            if (model) break;
        }
    }
    if (!model) {
        Ivar iv = class_getInstanceVariable([ctrl class], "_commentModel");
        if (iv) model = object_getIvar(ctrl, iv);
    }
    NSString *pk = nil;
    if (model) {
        for (NSString *ps in @[@"pk", @"commentPK", @"commentId", @"id"]) {
            SEL s = sel_registerName(ps.UTF8String);
            if ([model respondsToSelector:s]) {
                id v = ((id (*)(id, SEL))objc_msgSend)(model, s);
                if (v && ![v isKindOfClass:[NSNull class]]) { pk = [v description]; break; }
            }
        }
        if (!pk.length) {
            Ivar iv = class_getInstanceVariable([model class], "_pk");
            if (iv) pk = [object_getIvar(model, iv) description];
        }
    }
    NSDictionary *hit = nil;
    if (pk.length) {
        @synchronized(gOIFCommentMediaByPK) { hit = gOIFCommentMediaByPK[pk]; }
    }
    int n = atomic_fetch_add(&gOIFCommentCtrlLog, 1);
    if (hit || n < 12) {
        WebLog(@"COMMENT_CTRL_CHECK ctrl=%@ model=%@ pk=%@ hit=%d keys=%lu",
               NSStringFromClass([ctrl class]), model ? NSStringFromClass([model class]) : @"nil",
               pk ?: @"nil", hit != nil, (unsigned long)gOIFCommentMediaByPK.count);
    }
    return hit;
}

static CGSize OIFCommentMediaDisplaySize(NSDictionary *info) {
    double w = [info[@"w"] doubleValue];
    double h = [info[@"h"] doubleValue];
    if (w <= 0 || h <= 0) return CGSizeMake(140.0, 120.0);
    double maxW = 180.0, maxH = 150.0;
    double scale = MIN(maxW / w, maxH / h);
    if (scale > 1.0) scale = 1.0;
    double dw = MAX(64.0, floor(w * scale));
    double dh = MAX(64.0, floor(h * scale));
    return CGSizeMake((CGFloat)dw, (CGFloat)dh);
}

static UIImage *OIFDecodeCommentMediaData(NSData *data) {
    if (data.length < 12) return nil;
    const uint8_t *b = (const uint8_t *)data.bytes;
    // Animated GIF via ImageIO (downsampled to 240px, max 20 frames for iPad 2 RAM)
    if (memcmp(b, "GIF8", 4) == 0) {
        CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
        if (src) {
            size_t count = CGImageSourceGetCount(src);
            if (count > 1) {
                size_t maxFrames = 20;
                size_t step = (count > maxFrames) ? ((count + maxFrames - 1) / maxFrames) : 1;
                NSMutableArray<UIImage *> *frames = [NSMutableArray array];
                double totalDur = 0.0;
                NSDictionary *thumbOpts = @{
                    (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                    (id)kCGImageSourceThumbnailMaxPixelSize: @240,
                    (id)kCGImageSourceCreateThumbnailWithTransform: @YES
                };
                for (size_t i = 0; i < count; i += step) {
                    CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(src, i, (__bridge CFDictionaryRef)thumbOpts);
                    if (!cg) continue;
                    [frames addObject:[UIImage imageWithCGImage:cg]];
                    CGImageRelease(cg);
                    double delay = 0.1;
                    CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(src, i, NULL);
                    if (props) {
                        NSDictionary *gifDict = [(__bridge NSDictionary *)props objectForKey:(id)kCGImagePropertyGIFDictionary];
                        NSNumber *d = gifDict[(id)kCGImagePropertyGIFUnclampedDelayTime] ?: gifDict[(id)kCGImagePropertyGIFDelayTime];
                        if (d && [d doubleValue] >= 0.02) delay = [d doubleValue];
                        CFRelease(props);
                    }
                    totalDur += delay * (double)step;
                }
                CFRelease(src);
                if (frames.count > 1) {
                    return [UIImage animatedImageWithImages:frames duration:MAX(0.2, totalDur)];
                }
                if (frames.count == 1) return frames.firstObject;
            } else {
                CFRelease(src);
            }
        }
    }
    UIImage *img = [UIImage imageWithData:data];
    if (!img) img = DecodeWebPImage(data);
    return img;
}

static void OIFLoadCommentMediaIntoView(UIImageView *iv, NSString *urlStr, NSString *fallbackURL) {
    if (!iv || !urlStr.length) return;
    OIFInitCommentMediaStores();
    objc_setAssociatedObject(iv, kOIFCommentMediaURLKey, urlStr, OBJC_ASSOCIATION_COPY_NONATOMIC);
    UIImage *cached = [gOIFCommentMediaImgCache objectForKey:urlStr];
    if (cached) {
        iv.image = cached;
        return;
    }
    iv.image = nil;
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) return;
    __weak UIImageView *weakIV = iv;
    [[gOIFCommentMediaSession dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        UIImage *img = (!err && data.length) ? OIFDecodeCommentMediaData(data) : nil;
        WebLog(@"COMMENT_GIF_DL http=%ld len=%lu img=%d frames=%lu err=%@",
               (long)([(NSHTTPURLResponse *)resp statusCode]), (unsigned long)data.length,
               img != nil, (unsigned long)img.images.count, err.localizedDescription ?: @"none");
        if (!img && fallbackURL.length && ![fallbackURL isEqualToString:urlStr]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                UIImageView *strongIV = weakIV;
                if (!strongIV) return;
                NSString *cur = objc_getAssociatedObject(strongIV, kOIFCommentMediaURLKey);
                if ([cur isEqualToString:urlStr]) {
                    OIFLoadCommentMediaIntoView(strongIV, fallbackURL, nil);
                }
            });
            return;
        }
        if (!img) return;
        NSUInteger cost = (NSUInteger)(img.size.width * img.size.height * 4.0 * MAX(1u, (unsigned)img.images.count));
        [gOIFCommentMediaImgCache setObject:img forKey:urlStr cost:(cost ?: 262144)];
        dispatch_async(dispatch_get_main_queue(), ^{
            UIImageView *strongIV = weakIV;
            if (!strongIV) return;
            NSString *cur = objc_getAssociatedObject(strongIV, kOIFCommentMediaURLKey);
            if ([cur isEqualToString:urlStr]) {
                strongIV.image = img;
            }
        });
    }] resume];
}

static BOOL OIFShouldTraceCommentMedia(_Atomic(int) *counter) {
    @synchronized(gOIFCommentMediaByPK) {
        if (gOIFCommentMediaByPK.count == 0) return NO;
    }
    return atomic_load(counter) < 16 && atomic_fetch_add(counter, 1) < 16;
}

static CGSize HookedCommentSizeForItem(id self, SEL cmd, NSInteger idx) {
    static _Atomic(int) traceCount = 0;
    if (OIFShouldTraceCommentMedia(&traceCount)) {
        WebLog(@"COMMENT_MEDIA_TRACE size idx=%ld ctrl=%@",
               (long)idx, NSStringFromClass([self class]));
    }
    CGSize sz = origCommentSizeForItem ? origCommentSizeForItem(self, cmd, idx) : CGSizeZero;
    if (idx == 0) {
        NSDictionary *info = OIFCommentMediaForController(self);
        if (info) {
            CGSize ds = OIFCommentMediaDisplaySize(info);
            sz.height += ds.height + 10.0f;
        }
    }
    return sz;
}

static void OIFAttachCommentMedia(UICollectionViewCell *cvc, NSDictionary *info) {
    NSDictionary *old = objc_getAssociatedObject(cvc, kOIFCommentMediaInfoKey);
    if (old == info || [old isEqual:info]) return;
    objc_setAssociatedObject(cvc, kOIFCommentMediaInfoKey, info, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIImageView *iv = (UIImageView *)[cvc.contentView viewWithTag:751234];
    if (info) {
        if (!iv) {
            iv = [[UIImageView alloc] initWithFrame:CGRectZero];
            iv.tag = 751234;
            iv.contentMode = UIViewContentModeScaleAspectFill;
            iv.clipsToBounds = YES;
            iv.layer.cornerRadius = 8.0f;
            iv.backgroundColor = [UIColor colorWithWhite:0.93f alpha:1.0f];
            [cvc.contentView addSubview:iv];
        }
        iv.hidden = NO;
        CGSize ds = OIFCommentMediaDisplaySize(info);
        CGFloat y = MAX(22.0f, cvc.contentView.bounds.size.height - ds.height - 6.0f);
        iv.frame = CGRectMake(56.0f, y, ds.width, ds.height);
        OIFLoadCommentMediaIntoView(iv, info[@"url"], info[@"fallback"]);
    } else if (iv) {
        iv.hidden = YES;
        iv.image = nil;
        objc_setAssociatedObject(iv, kOIFCommentMediaURLKey, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
    }
}

static id HookedCommentCellForItem(id self, SEL cmd, NSInteger idx) {
    id cell = origCommentCellForItem ? origCommentCellForItem(self, cmd, idx) : nil;
    static _Atomic(int) traceCount = 0;
    if (OIFShouldTraceCommentMedia(&traceCount)) {
        WebLog(@"COMMENT_MEDIA_TRACE cell idx=%ld ctrl=%@ cell=%@",
               (long)idx, NSStringFromClass([self class]),
               cell ? NSStringFromClass([cell class]) : @"nil");
    }
    if (cell && [cell isKindOfClass:[UICollectionViewCell class]]) {
        UICollectionViewCell *cvc = (UICollectionViewCell *)cell;
        NSDictionary *info = (idx == 0) ? OIFCommentMediaForController(self) : nil;
        if (info) WebLog(@"COMMENT_CELL_ATTACH idx=%ld cell=%@ url=%@", (long)idx, NSStringFromClass([cvc class]), info[@"url"]);
        OIFAttachCommentMedia(cvc, info);
    }
    return cell;
}

static char kOIFGroupHeights;
static char kOIFGroupLayoutPending;
static char kOIFGroupBound;
static CGSize (*origCommentGroupSize)(id, SEL, NSInteger);
static void (*origCommentGroupBind)(id, SEL, id);

static CGSize HookedCommentGroupSize(id self, SEL cmd, NSInteger idx) {
    CGSize size = OIFFullscreenCommentRowSize(origCommentGroupSize(self, cmd, idx));
    NSDictionary *heights = objc_getAssociatedObject(self, &kOIFGroupHeights);
    size.height += [heights[@(idx)] doubleValue];
    return size;
}

static void OIFUpdateCommentGroupHeight(UICollectionViewCell *cell, NSDictionary *info) {
    if (!origCommentGroupSize || !objc_getAssociatedObject(cell, &kOIFGroupBound)) return;
    UIView *parent = cell.superview;
    while (parent && ![parent isKindOfClass:[UICollectionView class]]) {
        parent = parent.superview;
    }
    UICollectionView *list = (UICollectionView *)parent;
    NSIndexPath *path = [list indexPathForCell:cell];
    id adapter = list.dataSource;
    SEL selector = sel_registerName("sectionControllerForSection:");
    if (!path || ![adapter respondsToSelector:selector]) return;

    id controller = ((id (*)(id, SEL, NSInteger))objc_msgSend)(adapter, selector, path.section);
    if (![controller isKindOfClass:objc_getClass("IGCommentGroupSectionController")]) return;

    NSMutableDictionary *heights = objc_getAssociatedObject(controller, &kOIFGroupHeights);
    NSNumber *item = @(path.item);
    CGFloat extra = info ? OIFCommentMediaDisplaySize(info).height + 10.0f : 0.0f;
    if (extra == [heights[item] doubleValue]) return;
    if (!heights) {
        heights = [NSMutableDictionary dictionary];
        objc_setAssociatedObject(controller, &kOIFGroupHeights, heights, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    heights[item] = extra > 0.0f ? @(extra) : nil;
    if (extra > 0.0f) {
        WebLog(@"COMMENT_GROUP_HEIGHT section=%ld item=%ld extra=%.0f",
               (long)path.section, (long)path.item, (double)extra);
    }

    if (objc_getAssociatedObject(list, &kOIFGroupLayoutPending)) return;
    objc_setAssociatedObject(list, &kOIFGroupLayoutPending, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak UICollectionView *weakList = list;
    dispatch_async(dispatch_get_main_queue(), ^{
        UICollectionView *strongList = weakList;
        if (!strongList) return;
        objc_setAssociatedObject(strongList, &kOIFGroupLayoutPending, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [strongList.collectionViewLayout invalidateLayout];
    });
}

static char kOIFCommentFooterPosition;
static void (*origCommentGroupContentLayout)(id, SEL);

static UIView *OIFCommentSubview(UIView *owner, const char *name) {
    Ivar field = class_getInstanceVariable(object_getClass(owner), name);
    const char *type = field ? ivar_getTypeEncoding(field) : NULL;
    id value = type && type[0] == '@' ? object_getIvar(owner, field) : nil;
    if (![value isKindOfClass:[UIView class]]) return nil;
    UIView *view = value;
    return view.superview == owner ? view : nil;
}

static void HookedCommentGroupContentLayout(id self, SEL cmd) {
    UIView *body = self;
    const char *footerFields[] = {
        "_timestampTextView", "_likeCountButton", "_replyButton", "_translateButton"
    };
    for (NSUInteger i = 0; i < sizeof(footerFields) / sizeof(footerFields[0]); i++) {
        UIView *view = OIFCommentSubview(body, footerFields[i]);
        if (!view) continue;
        NSArray<NSValue *> *positions = objc_getAssociatedObject(view, &kOIFCommentFooterPosition);
        if (!positions) continue;
        if (CGPointEqualToPoint(view.center, [positions[1] CGPointValue])) {
            view.center = [positions[0] CGPointValue];
        }
        objc_setAssociatedObject(view, &kOIFCommentFooterPosition, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    OIFFullscreenRestoreCommentText(body);
    origCommentGroupContentLayout(self, cmd);
    OIFFullscreenLayoutCommentText(body);

    UIView *parent = body.superview;
    while (parent && ![parent isKindOfClass:[UICollectionViewCell class]]) {
        parent = parent.superview;
    }
    UICollectionViewCell *cell = (UICollectionViewCell *)parent;
    NSDictionary *info = objc_getAssociatedObject(cell, kOIFCommentMediaInfoKey);
    UIView *media = [cell.contentView viewWithTag:751234];
    if (!info || !media || media.hidden) return;

    UIView *text = OIFCommentSubview(body, "_commentCoreTextView");
    if (!text) return;
    CGSize size = OIFCommentMediaDisplaySize(info);
    CGFloat extra = size.height + 10.0f;
    CGFloat textBottom = CGRectGetMaxY(text.frame);
    NSMutableArray<UIView *> *footer = [NSMutableArray array];
    CGFloat footerBottom = textBottom;
    for (NSUInteger i = 0; i < sizeof(footerFields) / sizeof(footerFields[0]); i++) {
        UIView *view = OIFCommentSubview(body, footerFields[i]);
        if (!view || view.hidden || CGRectIsEmpty(view.frame)) continue;
        if (CGRectGetMinY(view.frame) < textBottom - 2.0f) continue;
        [footer addObject:view];
        footerBottom = MAX(footerBottom, CGRectGetMaxY(view.frame));
    }

    CGRect placement = CGRectMake(CGRectGetMinX(text.frame), textBottom + 5.0f,
                                  size.width, size.height);
    if (MAX(footerBottom + extra, CGRectGetMaxY(placement)) > CGRectGetMaxY(body.bounds) + 0.5f) {
        media.alpha = 0.0f;
        return;
    }

    for (UIView *view in footer) {
        CGPoint original = view.center;
        view.center = CGPointMake(original.x, original.y + extra);
        objc_setAssociatedObject(view, &kOIFCommentFooterPosition,
            @[[NSValue valueWithCGPoint:original], [NSValue valueWithCGPoint:view.center]],
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    media.frame = [body convertRect:placement toView:cell.contentView];
    media.alpha = 1.0f;
    [cell.contentView bringSubviewToFront:media];
}

static void HookedCommentCellLayout(id self, SEL cmd) {
    if (origCommentCellLayout) origCommentCellLayout(self, cmd);
    UICollectionViewCell *cell = (UICollectionViewCell *)self;
    NSDictionary *info = objc_getAssociatedObject(cell, kOIFCommentMediaInfoKey);
    OIFUpdateCommentGroupHeight(cell, info);
    if (origCommentGroupContentLayout && objc_getAssociatedObject(cell, &kOIFGroupBound)) {
        for (UIView *child in cell.contentView.subviews) {
            if ([child isKindOfClass:objc_getClass("IGCommentGroupTextContentWithLikeView")]) {
                [child setNeedsLayout];
                return;
            }
        }
    }
    UIView *iv = [cell.contentView viewWithTag:751234];
    if (info && iv && !iv.hidden) {
        CGSize ds = OIFCommentMediaDisplaySize(info);
        CGFloat height = cell.contentView.bounds.size.height;
        iv.alpha = height >= ds.height + 28.0f ? 1.0f : 0.0f;
        iv.frame = CGRectMake(56.0f, MAX(22.0f, height - ds.height - 6.0f), ds.width, ds.height);
        [cell.contentView bringSubviewToFront:iv];
    }
}

static void HookedCommentGroupBind(id self, SEL cmd, id model) {
    origCommentGroupBind(self, cmd, model);
    Class modelClass = object_getClass(model);
    Ivar field = modelClass ? class_getInstanceVariable(modelClass, "_pk") : NULL;
    const char *type = field ? ivar_getTypeEncoding(field) : NULL;
    id value = type && type[0] == '@' ? object_getIvar(model, field) : nil;
    NSString *pk = [value isKindOfClass:[NSString class]] ? value : nil;
    NSDictionary *info = nil;
    if (pk.length) {
        @synchronized(gOIFCommentMediaByPK) {
            info = gOIFCommentMediaByPK[pk];
        }
    }
    objc_setAssociatedObject(self, &kOIFGroupBound, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    OIFAttachCommentMedia((UICollectionViewCell *)self, info);
    [(UICollectionViewCell *)self setNeedsLayout];
    static _Atomic(int) count = 0;
    if (info || OIFShouldTraceCommentMedia(&count)) {
        WebLog(@"COMMENT_GROUP_RENDER pk=%@ hit=%d", pk ?: @"nil", info != nil);
    }
}

static void InstallCommentMediaHooks(void) {
    Class contentClass = objc_getClass("IGCommentGroupTextContentWithLikeView");
    SEL layout = @selector(layoutSubviews);
    Method contentLayout = contentClass ? class_getInstanceMethod(contentClass, layout) : NULL;
    if (contentLayout) {
        origCommentGroupContentLayout = (void (*)(id, SEL))method_getImplementation(contentLayout);
        class_replaceMethod(contentClass, layout, (IMP)HookedCommentGroupContentLayout,
                            method_getTypeEncoding(contentLayout));
    }
    Class groupController = objc_getClass("IGCommentGroupSectionController");
    SEL sizeSelector = sel_registerName("sizeForItemAtIndex:");
    Method sizeMethod = groupController ? class_getInstanceMethod(groupController, sizeSelector) : NULL;
    if (sizeMethod) {
        origCommentGroupSize = (CGSize (*)(id, SEL, NSInteger))method_getImplementation(sizeMethod);
        class_replaceMethod(groupController, sizeSelector, (IMP)HookedCommentGroupSize,
                            method_getTypeEncoding(sizeMethod));
    }
    Class groupClass = objc_getClass("IGCommentGroupTextCell");
    SEL bind = sel_registerName("bindViewModel:");
    Method method = groupClass ? class_getInstanceMethod(groupClass, bind) : NULL;
    if (method && method_getNumberOfArguments(method) == 3) {
        char result[16] = {0}, argument[32] = {0};
        method_getReturnType(method, result, sizeof(result));
        method_getArgumentType(method, 2, argument, sizeof(argument));
        if (result[0] == 'v' && argument[0] == '@') {
            origCommentGroupBind = (void (*)(id, SEL, id))method_getImplementation(method);
            class_replaceMethod(groupClass, bind, (IMP)HookedCommentGroupBind, method_getTypeEncoding(method));
        }
    }
    OIFInitCommentMediaStores();
    Class scCls = objc_getClass("IGCommentSectionController");
    if (scCls) {
        Method m1 = class_getInstanceMethod(scCls, sel_registerName("sizeForItemAtIndex:"));
        if (m1) origCommentSizeForItem = (CGSize (*)(id, SEL, NSInteger))method_setImplementation(m1, (IMP)HookedCommentSizeForItem);
        Method m2 = class_getInstanceMethod(scCls, sel_registerName("cellForItemAtIndex:"));
        if (m2) origCommentCellForItem = (id (*)(id, SEL, NSInteger))method_setImplementation(m2, (IMP)HookedCommentCellForItem);
    }
    gOIFCommentCellCls = objc_getClass("IGCommentCell");
    if (gOIFCommentCellCls) {
        Method m3 = class_getInstanceMethod(gOIFCommentCellCls, @selector(layoutSubviews));
        if (m3) origCommentCellLayout = (void (*)(id, SEL))method_setImplementation(m3, (IMP)HookedCommentCellLayout);
    }
    WebLog(@"COMMENT_MEDIA_HOOKS size=%d cell=%d layout=%d",
           origCommentSizeForItem != NULL, origCommentCellForItem != NULL, origCommentCellLayout != NULL);
}

static void InstallAppCompatibilityHooks(void) {
    const char *delClasses[] = {"IGAppDelegate", "AppDelegate", NULL};
    for (int i = 0; delClasses[i]; i++) {
        Class dc = objc_getClass(delClasses[i]);
        if (!dc) continue;
        Method mr = class_getInstanceMethod(dc, sel_registerName("application:didRegisterForRemoteNotificationsWithDeviceToken:"));
        if (mr) origDidRegRemote = (void (*)(id, SEL, id, id))method_setImplementation(mr, (IMP)HookedDidRegRemote);
        WebLog(@"APNS_HOOK on %s reg=%d", delClasses[i], origDidRegRemote != NULL);
    }
    Method np = class_getInstanceMethod([UINavigationController class], @selector(pushViewController:animated:));
    if (np) origNavPushVC = (void (*)(id, SEL, id, BOOL))method_setImplementation(np, (IMP)HookedNavPushVC);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIApplication *app = [UIApplication sharedApplication];
        id del = app.delegate;
        Class delCls = del ? [del class] : Nil;
        NSUInteger types = (NSUInteger)[[app currentUserNotificationSettings] types];
        WebLog(@"APNS_DELEGATE cls=%@ reg=%d notifTypes=%lu",
               delCls ? NSStringFromClass(delCls) : @"nil",
               [app isRegisteredForRemoteNotifications], (unsigned long)types);
        WebLog(@"COMMENT_MEDIA_DELAYED sectionClass=%d cellClass=%d size=%d cell=%d layout=%d",
               objc_getClass("IGCommentSectionController") != Nil,
               objc_getClass("IGCommentCell") != Nil,
               origCommentSizeForItem != NULL, origCommentCellForItem != NULL,
               origCommentCellLayout != NULL);
        if (delCls && delCls != objc_getClass("IGAppDelegate")) {
            Method mr = class_getInstanceMethod(delCls, sel_registerName("application:didRegisterForRemoteNotificationsWithDeviceToken:"));
            if (mr && !origDidRegRemote) origDidRegRemote = (void (*)(id, SEL, id, id))method_setImplementation(mr, (IMP)HookedDidRegRemote);
            WebLog(@"APNS_HOOK_DYN cls=%@ reg=%d", NSStringFromClass(delCls), origDidRegRemote != NULL);
        }
        if (types == 0) {
            UIUserNotificationSettings *settings = [UIUserNotificationSettings settingsForTypes:(UIUserNotificationTypeBadge | UIUserNotificationTypeSound | UIUserNotificationTypeAlert) categories:nil];
            [app registerUserNotificationSettings:settings];
            WebLog(@"APNS_REQUESTED_USER_SETTINGS");
        }
        [app registerForRemoteNotifications];
        WebLog(@"APNS_CALLED registerForRemoteNotifications");
    });
    InstallStoryNavDebounce();
    OIFInstallExploreResponseHook();
    InstallFNFTuningHooks();
    InstallCommentMediaHooks();
    OIFSetupReelsPrefetchAndSeen();
    Class fl = objc_getClass("IGAuthForcedLogoutListener");
    if (fl) {
        Method m1 = class_getInstanceMethod(fl, sel_registerName("handleLoginRequiredByServerWithUserInfo:sessionCookieValue:userToLogout:"));
        if (m1) method_setImplementation(m1, (IMP)HookedHandleLoginRequired);
        Method m2 = class_getInstanceMethod(fl, sel_registerName("_logUserOut:errorTitle:errorBody:completionBlock:"));
        if (m2) method_setImplementation(m2, (IMP)HookedForcedLogUserOut);
        WebLog(@"ANTI_LOGOUT installed on IGAuthForcedLogoutListener");
    }
    const char *logoutClasses[] = {"IGLogoutManager", "IGSessionManager", NULL};
    for (int i = 0; logoutClasses[i]; i++) {
        const char *cn = logoutClasses[i];
        Class c = objc_getClass(cn);
        if (!c) continue;
        Method m = class_getInstanceMethod(c, sel_registerName("forceLogOutUser:sessionCookieValue:userInfo:"));
        if (m) {
            method_setImplementation(m, (IMP)HookedForceLogOut);
            WebLog(@"ANTI_LOGOUT installed on %s", cn);
        }
    }

    gMainFeedSrcCls = objc_getClass("IGMainFeedNetworkSource");
    if (gMainFeedSrcCls) {
        Method mf1 = class_getInstanceMethod(gMainFeedSrcCls, sel_registerName("fetchMoreItems"));
        if (mf1) method_setImplementation(mf1, (IMP)HookedMainFetchMore);
        Method mf2 = class_getInstanceMethod(gMainFeedSrcCls, sel_registerName("fetchMoreItemsWithPaginationInfo:"));
        if (mf2) method_setImplementation(mf2, (IMP)HookedMainFetchMoreInfo);
        WebLog(@"MAIN_FETCH_MORE_HOOK installed on IGMainFeedNetworkSource");
    }
    Class fnSrc = objc_getClass("IGFeedNetworkSource");
    if (fnSrc) {
        Method m = class_getInstanceMethod(fnSrc, sel_registerName("fetchDataWithConfig:"));
        if (m) {
            origFeedFetchWithConfig = (BOOL (*)(id, SEL, id))method_setImplementation(m, (IMP)HookedFeedFetchWithConfig);
            WebLog(@"MAIN_FETCH_HOOK installed on IGFeedNetworkSource");
        }
        Method mf = class_getInstanceMethod(fnSrc, sel_registerName("handleFailureResponse:responseDict:requestConfig:error:"));
        if (mf) {
            origAnyFeedFailure = (void (*)(id, SEL, id, id, id, id))method_setImplementation(mf, (IMP)HookedAnyFeedFailure);
        }
    }
    Class mfVC = objc_getClass("IGMainFeedViewController");
    if (mfVC) {
        Method m = class_getInstanceMethod(mfVC, sel_registerName("feedSectionControllerShouldExpandFeedItemOnMoreTapped:"));
        if (m) {
            origShouldExpandMore = (BOOL (*)(id, SEL, id))method_setImplementation(m, (IMP)HookedShouldExpandMore);
            WebLog(@"EXPAND_MORE_HOOK installed on IGMainFeedViewController");
        }
    }

    Class lh = objc_getClass("IGFeedItemTextCellLinkHandler");
    if (lh) {
        Method m = class_getInstanceMethod(lh, sel_registerName("feedItemTextCell:coreTextView:didTapOnString:URL:"));
        if (m) origTextCellDidTap = (void (*)(id, SEL, id, id, id, id))method_setImplementation(m, (IMP)HookedTextCellDidTap);
    }
    Class sc = objc_getClass("IGFeedSectionController");
    if (sc) {
        Method m;
        if ((m = class_getInstanceMethod(sc, sel_registerName("feedItemTextCellLinkHandler:feedItemTextCellDidTapOnMore:"))))
            origDidTapMore = (void (*)(id, SEL, id, id))method_setImplementation(m, (IMP)HookedDidTapMore);
        if ((m = class_getInstanceMethod(sc, sel_registerName("feedItemTextCellLinkHandler:feedItemTextCellDidTapExpand:"))))
            origDidTapExpand = (void (*)(id, SEL, id, id))method_setImplementation(m, (IMP)HookedDidTapExpand);
        if ((m = class_getInstanceMethod(sc, sel_registerName("feedItemActionCellDidTapCommentButton:"))))
            origDidTapComment = (void (*)(id, SEL, id))method_setImplementation(m, (IMP)HookedDidTapComment);
        if ((m = class_getInstanceMethod(sc, sel_registerName("feedItemActionCellDidTapLikeButton:"))))
            origDidTapLike = (void (*)(id, SEL, id))method_setImplementation(m, (IMP)HookedDidTapLike);
        if ((m = class_getInstanceMethod(sc, sel_registerName("didSelectItemAtIndex:"))))
            origFeedDidSelect = (void (*)(id, SEL, int))method_setImplementation(m, (IMP)HookedFeedDidSelect);
    }
    Class net = objc_getClass("IGNetworker");
    if (net) {
        Method m = class_getInstanceMethod(net, sel_registerName("startRequest:policy:callbackQueue:retryHandler:cachedResponseHandler:startHandler:bytesSentHandler:responseReceivedHandler:bytesReceivedHandler:successHandler:failureHandler:"));
        if (m) origNetStartRequest = (id (*)(id, SEL, id, id, id, id, id, id, id, id, id, id, id))method_setImplementation(m, (IMP)HookedNetStartRequest);
    }
}

// === Safe In-Process iPad Fullscreen (NO Info.plist edits, NO SpringBoard impact!) ===
static id (*origBundleObjForKey)(id, SEL, id) = NULL;
static NSDictionary *(*origBundleInfoDict)(id, SEL) = NULL;
static void (*origSetClassicMode)(id, SEL, int) = NULL;
static void (*origSetShouldZoom)(id, SEL, BOOL) = NULL;
static CGRect (*origScreenRefBounds)(id, SEL) = NULL;
static CGRect (*origScreenMainSceneRefBounds)(id, SEL) = NULL;
static CGRect (*origScreenMainSceneRefBoundsForSettings)(id, SEL, id) = NULL;
static void (*origSetMainSceneBounds)(id, SEL, CGRect, BOOL, BOOL) = NULL;

static id HookedBundleObjForKey(id self, SEL cmd, id key) {
    if (self == [NSBundle mainBundle] && [key isKindOfClass:[NSString class]] &&
        [(NSString *)key isEqualToString:@"UIDeviceFamily"]) {
        return @[@1, @2];
    }
    return origBundleObjForKey ? origBundleObjForKey(self, cmd, key) : nil;
}

static NSDictionary *HookedBundleInfoDict(id self, SEL cmd) {
    NSDictionary *d = origBundleInfoDict ? origBundleInfoDict(self, cmd) : nil;
    if (self == [NSBundle mainBundle] && d) {
        NSMutableDictionary *m = [d mutableCopy];
        m[@"UIDeviceFamily"] = @[@1, @2];
        return m;
    }
    return d;
}

static BOOL HookedReturnNO(id self, SEL cmd) { (void)self; (void)cmd; return NO; }
static BOOL HookedReturnNOArg1(id self, SEL cmd, BOOL a) { (void)self; (void)cmd; (void)a; return NO; }
static int HookedReturnZero(id self, SEL cmd) { (void)self; (void)cmd; return 0; }
static void HookedNoopVoid(id self, SEL cmd) { (void)self; (void)cmd; }

static void HookedSetClassicMode(id self, SEL cmd, int mode) {
    (void)mode;
    if (origSetClassicMode) origSetClassicMode(self, cmd, 0);
}

static void HookedSetShouldZoom(id self, SEL cmd, BOOL zoom) {
    (void)zoom;
    if (origSetShouldZoom) origSetShouldZoom(self, cmd, NO);
}

static CGRect HookedScreenRefBounds(id self, SEL cmd) {
    CGRect r = origScreenRefBounds ? origScreenRefBounds(self, cmd) : CGRectMake(0, 0, 768, 1024);
    if (r.size.width > 0 && r.size.width < 700) return CGRectMake(0, 0, 768, 1024);
    return r;
}

static CGRect HookedScreenMainSceneRefBounds(id self, SEL cmd) {
    CGRect r = origScreenMainSceneRefBounds ? origScreenMainSceneRefBounds(self, cmd) : CGRectMake(0, 0, 768, 1024);
    if (r.size.width > 0 && r.size.width < 700) return CGRectMake(0, 0, 768, 1024);
    return r;
}

static CGRect HookedScreenMainSceneRefBoundsForSettings(id self, SEL cmd, id settings) {
    CGRect r = origScreenMainSceneRefBoundsForSettings ? origScreenMainSceneRefBoundsForSettings(self, cmd, settings) : CGRectMake(0, 0, 768, 1024);
    if (r.size.width > 0 && r.size.width < 700) return CGRectMake(0, 0, 768, 1024);
    return r;
}

static void HookedSetMainSceneBounds(id self, SEL cmd, CGRect r, BOOL comp, BOOL notify) {
    if (r.size.width > 0 && r.size.width < 700) r = CGRectMake(0, 0, 768, 1024);
    if (origSetMainSceneBounds) origSetMainSceneBounds(self, cmd, r, comp, notify);
}

static volatile int gOIFEnableIPadFullscreen = 1;

static BOOL OIFIsFullscreenPrefEnabled(void) {
    id v = [[NSUserDefaults standardUserDefaults] objectForKey:kOIFFullscreenPrefKey];
    if (!v) return YES;
    return [v boolValue];
}

static void OIFRestartInstagramProcess(void) {
    [[NSUserDefaults standardUserDefaults] synchronize];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        exit(0);
    });
}
@interface OIFFullscreenSettingsSwitch : UISwitch
- (void)saveFullscreenMode;
@end

@implementation OIFFullscreenSettingsSwitch
- (void)saveFullscreenMode {
    [[NSUserDefaults standardUserDefaults] setBool:self.on forKey:kOIFFullscreenPrefKey];
    self.enabled = NO;
    OIFRestartInstagramProcess();
}
@end

static void AddFullscreenSettingsSwitch(UIViewController *screen) {
    struct utsname device;
    if (uname(&device) != 0 || strncmp(device.machine, "iPad", 4) != 0) return;
    SEL selector = @selector(tableView);
    UITableView *table = [screen respondsToSelector:selector]
        ? ((id (*)(id, SEL))objc_msgSend)(screen, selector) : nil;
    if (![table isKindOfClass:[UITableView class]]) {
        NSMutableArray<UIView *> *views = [NSMutableArray arrayWithObject:screen.view];
        while (views.count) {
            UIView *view = views.lastObject;
            [views removeLastObject];
            if ([view isKindOfClass:[UITableView class]]) {
                table = (UITableView *)view;
                break;
            }
            [views addObjectsFromArray:view.subviews];
        }
    }
    if (![table isKindOfClass:[UITableView class]]) return;

    const NSInteger tag = 99197;
    UIView *existing = table.tableFooterView;
    if (existing.tag == tag || CGRectGetWidth(table.bounds) <= 0.0) return;
    CGFloat width = CGRectGetWidth(table.bounds);
    CGFloat start = CGRectGetHeight(existing.frame);
    UIView *footer = [[UIView alloc] initWithFrame:CGRectMake(0, 0, width, start + 56.0)];
    footer.tag = tag;
    if (existing) [footer addSubview:existing];

    OIFFullscreenSettingsSwitch *toggle = [OIFFullscreenSettingsSwitch new];
    toggle.on = OIFIsFullscreenPrefEnabled();
    CGFloat switchWidth = CGRectGetWidth(toggle.bounds);
    toggle.center = CGPointMake(width - 16.0 - switchWidth * 0.5, start + 28.0);
    toggle.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    toggle.accessibilityLabel = @"Полноэкранный режим";
    [toggle addTarget:toggle action:@selector(saveFullscreenMode) forControlEvents:UIControlEventValueChanged];
    [footer addSubview:toggle];

    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(16, start, MAX(0, width - switchWidth - 44.0), 56)];
    label.font = [UIFont systemFontOfSize:15.0];
    label.text = toggle.accessibilityLabel;
    label.numberOfLines = 2;
    label.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [footer addSubview:label];
    table.tableFooterView = footer;
}

static void InstallFullscreenSettingsSwitch(void) {
    const char *classes[] = {"IGAccountSettingsViewController", "IGSettingsCategoriesViewController"};
    SEL selector = @selector(viewDidLayoutSubviews);
    for (NSUInteger i = 0; i < sizeof(classes) / sizeof(classes[0]); i++) {
        Class cls = objc_getClass(classes[i]);
        Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
        if (!method) continue;
        void (*original)(id, SEL) = (void (*)(id, SEL))method_getImplementation(method);
        IMP replacement = imp_implementationWithBlock(^(UIViewController *screen) {
            original(screen, selector);
            AddFullscreenSettingsSwitch(screen);
        });
        class_replaceMethod(cls, selector, replacement, method_getTypeEncoding(method));
    }
}

static void InstallIPadFullscreenHook(void) {
    gOIFEnableIPadFullscreen = OIFIsFullscreenPrefEnabled() ? 1 : 0;
    if (!gOIFEnableIPadFullscreen) return;
    Class bCls = [NSBundle class];
    Method bm1 = class_getInstanceMethod(bCls, @selector(objectForInfoDictionaryKey:));
    if (bm1) origBundleObjForKey = (id (*)(id, SEL, id))method_setImplementation(bm1, (IMP)HookedBundleObjForKey);
    Method bm2 = class_getInstanceMethod(bCls, @selector(infoDictionary));
    if (bm2) origBundleInfoDict = (NSDictionary *(*)(id, SEL))method_setImplementation(bm2, (IMP)HookedBundleInfoDict);

    Class appCls = objc_getClass("UIApplication");
    if (appCls) {
        Method m;
        if ((m = class_getInstanceMethod(appCls, sel_registerName("_isClassic")))) method_setImplementation(m, (IMP)HookedReturnNO);
        if ((m = class_getInstanceMethod(appCls, sel_registerName("_shouldForceClassicMode")))) method_setImplementation(m, (IMP)HookedReturnNO);
        if ((m = class_getInstanceMethod(appCls, sel_registerName("_shouldZoom")))) method_setImplementation(m, (IMP)HookedReturnNO);
        if ((m = class_getInstanceMethod(appCls, sel_registerName("_classicMode")))) method_setImplementation(m, (IMP)HookedReturnZero);
        if ((m = class_getInstanceMethod(appCls, sel_registerName("_setClassicMode:"))))
            origSetClassicMode = (void (*)(id, SEL, int))method_setImplementation(m, (IMP)HookedSetClassicMode);
        if ((m = class_getInstanceMethod(appCls, sel_registerName("_setShouldZoom:"))))
            origSetShouldZoom = (void (*)(id, SEL, BOOL))method_setImplementation(m, (IMP)HookedSetShouldZoom);
    }

    Class scrCls = objc_getClass("UIScreen");
    if (scrCls) {
        Method m;
        if ((m = class_getInstanceMethod(scrCls, sel_registerName("_referenceBounds"))))
            origScreenRefBounds = (CGRect (*)(id, SEL))method_setImplementation(m, (IMP)HookedScreenRefBounds);
        if ((m = class_getInstanceMethod(scrCls, sel_registerName("_mainSceneReferenceBounds"))))
            origScreenMainSceneRefBounds = (CGRect (*)(id, SEL))method_setImplementation(m, (IMP)HookedScreenMainSceneRefBounds);
        if ((m = class_getInstanceMethod(scrCls, sel_registerName("_mainSceneReferenceBoundsForSettings:"))))
            origScreenMainSceneRefBoundsForSettings = (CGRect (*)(id, SEL, id))method_setImplementation(m, (IMP)HookedScreenMainSceneRefBoundsForSettings);
        if ((m = class_getInstanceMethod(scrCls, sel_registerName("_setMainSceneReferenceBounds:computingMetricsIfNecessary:notify:"))))
            origSetMainSceneBounds = (void (*)(id, SEL, CGRect, BOOL, BOOL))method_setImplementation(m, (IMP)HookedSetMainSceneBounds);
    }

    Class winCls = objc_getClass("UIWindow");
    if (winCls) {
        Method m;
        if ((m = class_getInstanceMethod(winCls, sel_registerName("_shouldZoom")))) method_setImplementation(m, (IMP)HookedReturnNO);
        if ((m = class_getInstanceMethod(winCls, sel_registerName("_updateTransformLayerForClassicPresentation")))) method_setImplementation(m, (IMP)HookedNoopVoid);
        if ((m = class_getInstanceMethod(winCls, sel_registerName("_updateTransformLayerSizeForClassicPresentation")))) method_setImplementation(m, (IMP)HookedNoopVoid);
        if ((m = class_getInstanceMethod(winCls, sel_registerName("_transformLayerShouldMaskToBounds:")))) method_setImplementation(m, (IMP)HookedReturnNOArg1);
    }
    WebLog(@"IPAD_FULLSCREEN hook installed");
}

static void HookedPresentVC(UIViewController *self, SEL cmd, UIViewController *vc, BOOL animated, void (^completion)(void)) {
    OIFFullscreenConfigurePresentation(vc);
    UIViewController *candidate = vc;
    if ([candidate isKindOfClass:[UINavigationController class]]) {
        candidate = [(UINavigationController *)candidate topViewController];
    }
    if (candidate) {
        NSString *ccn = NSStringFromClass([candidate class]);
        if ([ccn rangeOfString:@"Notif" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [ccn rangeOfString:@"Push" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [ccn rangeOfString:@"Web" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            NSURL *tu = [candidate respondsToSelector:sel_registerName("targetURL")]
                ? ((NSURL *(*)(id, SEL))objc_msgSend)(candidate, sel_registerName("targetURL")) : nil;
            WebLog(@"MODAL_PRESENT cls=%@ url=%@", ccn, [tu isKindOfClass:[NSURL class]] ? tu.absoluteString : @"");
        }
    }
    if (candidate && [NSStringFromClass([candidate class]) isEqualToString:@"IGSimpleWebViewController"]) {
        NSURL *targetURL = nil;
        SEL urlSel = sel_registerName("targetURL");
        if ([candidate respondsToSelector:urlSel]) {
            targetURL = ((NSURL *(*)(id, SEL))objc_msgSend)(candidate, urlSel);
        }
        if ([targetURL isKindOfClass:[NSURL class]] &&
            [targetURL.absoluteString rangeOfString:@"unsupported_version" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            if (completion) completion();
            return;
        }
    }
    originalPresentVC(self, cmd, vc, animated, completion);
}

static void HookedLoginWithUsernamePassword(id self, SEL cmd, NSString *username, NSString *password) {
    if (!username.length || !password.length) {
        originalLoginWithUsernamePassword(self, cmd, username, password);
        return;
    }
    int expected = 0;
    if (!atomic_compare_exchange_strong(&gWebLoginInFlight, &expected, 1)) {
        WebLog(@"Ignored duplicate tap while login in flight");
        return;
    }
    OIFSetLoginSubmitting(self, YES);
    WebLog(@"Web login started");

    NSHTTPCookieStorage *st = [NSHTTPCookieStorage sharedHTTPCookieStorage];
    for (NSHTTPCookie *c in [[st cookies] copy]) {
        if ([c.domain rangeOfString:@"instagram.com" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            [st deleteCookie:c];
        }
    }
    WebLog(@"Cleared stale instagram.com cookies for fresh web login");

    NSURLSession *session = [NSURLSession sharedSession];
    NSMutableURLRequest *csrfReq = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://i.instagram.com/api/v1/si/fetch_headers/?challenge_type=signup"]];
    [csrfReq setValue:kWebUA forHTTPHeaderField:@"User-Agent"];
    [csrfReq setValue:@"936619743392459" forHTTPHeaderField:@"X-IG-App-ID"];

    [[session dataTaskWithRequest:csrfReq completionHandler:^(NSData *d1, NSURLResponse *r1, NSError *e1) {
        if (e1) {
            WebLog(@"CSRF fetch error: %@", e1);
            FinishWebLogin(self, nil, e1);
            return;
        }
        NSString *csrf = CookieValue(@"csrftoken");
        WebLog(@"CSRF fetched: present=%d", csrf.length > 0);
        if (!csrf.length) {
            FinishWebLogin(self, nil, nil);
            return;
        }

        long long ts = (long long)[[NSDate date] timeIntervalSince1970];
        NSString *encPass = [NSString stringWithFormat:@"#PWD_INSTAGRAM_BROWSER:0:%lld:%@", ts, password];
        NSString *body = [NSString stringWithFormat:@"username=%@&enc_password=%@", FormEncode(username), FormEncode(encPass)];

        NSMutableURLRequest *loginReq = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://i.instagram.com/api/v1/web/accounts/login/ajax/"]];
        loginReq.HTTPMethod = @"POST";
        loginReq.HTTPBody = [body dataUsingEncoding:NSUTF8StringEncoding];
        [loginReq setValue:kWebUA forHTTPHeaderField:@"User-Agent"];
        [loginReq setValue:@"936619743392459" forHTTPHeaderField:@"X-IG-App-ID"];
        [loginReq setValue:csrf forHTTPHeaderField:@"X-CSRFToken"];
        [loginReq setValue:@"XMLHttpRequest" forHTTPHeaderField:@"X-Requested-With"];
        [loginReq setValue:@"https://www.instagram.com/accounts/login/" forHTTPHeaderField:@"Referer"];
        [loginReq setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];

        [[session dataTaskWithRequest:loginReq completionHandler:^(NSData *d2, NSURLResponse *r2, NSError *e2) {
            NSHTTPURLResponse *hr2 = (NSHTTPURLResponse *)r2;
            id parsed = d2.length ? [NSJSONSerialization JSONObjectWithData:d2 options:0 error:nil] : nil;
            NSDictionary *j2 = [parsed isKindOfClass:[NSDictionary class]] ? parsed : nil;
            BOOL authenticated = [j2[@"authenticated"] isEqual:@YES];
            BOOL twoFactor = [j2[@"two_factor_required"] isEqual:@YES];
            NSString *type = [j2[@"error_type"] isKindOfClass:[NSString class]] ? j2[@"error_type"] : @"";
            NSString *serverMessage = [j2[@"message"] isKindOfClass:[NSString class]] ? j2[@"message"] : @"";
            BOOL checkpoint = [j2[@"checkpoint_url"] isKindOfClass:[NSString class]] ||
                [type isEqualToString:@"challenge_required"] || [type isEqualToString:@"checkpoint_required"];
            WebLog(@"Login HTTP %ld auth=%d two_factor=%d checkpoint=%d",
                   (long)hr2.statusCode, authenticated, twoFactor, checkpoint);

            if (!authenticated) {
                NSString *notice = nil;
                if (twoFactor || checkpoint) {
                    notice = @"Instagram требует дополнительную проверку аккаунта.";
                } else if ([type isEqualToString:@"bad_password"] || [type isEqualToString:@"invalid_password"] ||
                           [serverMessage rangeOfString:@"incorrect password" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                           [serverMessage rangeOfString:@"неверный пароль" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                           (hr2.statusCode == 200 && [j2[@"user"] isEqual:@YES] && [j2[@"authenticated"] isEqual:@NO])) {
                    notice = @"Неверный пароль.";
                } else if ([type isEqualToString:@"invalid_user"] ||
                           (hr2.statusCode == 200 && [j2[@"authenticated"] isEqual:@NO])) {
                    notice = @"Проверьте имя пользователя и пароль.";
                }
                FinishWebLogin(self, nil, notice ? OIFWebLoginError(notice) : e2);
                return;
            }

            NSString *uid = [j2[@"userId"] description];
            if (!uid.length) uid = CookieValue(@"ds_user_id");
            if (!uid.length) {
                WebLog(@"Authenticated but no userId or ds_user_id");
                FinishWebLogin(self, nil, nil);
                return;
            }
            CompleteWithUserId(self, uid, username);
        }] resume];
    }] resume];
}

#include <mach-o/dyld.h>
#include <stdint.h>
#include <string.h>
#include <substrate.h>

// Offsets are relative to the loaded armv7 Mach-O header for the UUID below.
static const uint8_t kInstagramUUID[16] = {
    0x59, 0xcd, 0x2b, 0xa6, 0x7e, 0x49, 0x0a, 0x8f,
    0xed, 0x69, 0x60, 0xf4, 0x54, 0x9b, 0x95, 0x44,
};
static const uintptr_t kSetDefaultProfile = 0x1c117ec;
static const uintptr_t kOutboundVerifierReturn = 0x3b79c;
static const uintptr_t kClientProfileName = 0x2ea5333;
static const uintptr_t kServerProfileName = 0x2ea533e;

static uintptr_t imageBase;
static int (*originalSetDefaultProfile)(void *context, const char *profile);

static BOOL MatchesInstagramImage(const struct mach_header *header) {
    if (header == NULL || header->magic != MH_MAGIC || header->cputype != CPU_TYPE_ARM) {
        return NO;
    }

    const uint8_t *cursor = (const uint8_t *)(header + 1);
    size_t remaining = header->sizeofcmds;
    for (uint32_t i = 0; i < header->ncmds; i++) {
        if (remaining < sizeof(struct load_command)) {
            return NO;
        }
        const struct load_command *command = (const struct load_command *)cursor;
        if (command->cmdsize < sizeof(*command) || command->cmdsize > remaining) {
            return NO;
        }
        if (command->cmd == LC_UUID && command->cmdsize >= sizeof(struct uuid_command)) {
            const struct uuid_command *identity = (const struct uuid_command *)command;
            return memcmp(identity->uuid, kInstagramUUID, sizeof(kInstagramUUID)) == 0;
        }
        cursor += command->cmdsize;
        remaining -= command->cmdsize;
    }
    return NO;
}

__attribute__((noinline))
static int SetDefaultProfile(void *context, const char *profile) {
    uintptr_t caller = (uintptr_t)__builtin_return_address(0) & ~(uintptr_t)1;
    if (caller == imageBase + kOutboundVerifierReturn &&
        profile == (const char *)(imageBase + kClientProfileName)) {
        profile = (const char *)(imageBase + kServerProfileName);
    }
    return originalSetDefaultProfile(context, profile);
}

__attribute__((constructor))
static void InitializeOldInstaFix(void) {
    @autoreleasepool {
        NSBundle *bundle = [NSBundle mainBundle];
        if (![bundle.bundleIdentifier isEqualToString:@"com.burbn.instagram"] ||
            ![[bundle objectForInfoDictionaryKey:@"CFBundleVersion"] isEqual:@"135054585"]) {
            return;
        }
        const struct mach_header *header = _dyld_get_image_header(0);
        if (!MatchesInstagramImage(header)) {
            return;
        }

        imageBase = (uintptr_t)header;
        const char *client = (const char *)(imageBase + kClientProfileName);
        const char *server = (const char *)(imageBase + kServerProfileName);
        if (memcmp(client, "ssl_client", sizeof("ssl_client")) != 0 ||
            memcmp(server, "ssl_server", sizeof("ssl_server")) != 0) {
            return;
        }

        // Only correct the profile argument; the original verifier makes every trust decision.
        void *entry = (void *)((imageBase + kSetDefaultProfile) | 1u);
        MSHookFunction(entry, (void *)&SetDefaultProfile, (void **)&originalSetDefaultProfile);

        Class loginVC = objc_getClass("IGRetroRegistrationLoginViewController");
        SEL loginSel = sel_registerName("loginWithUsername:password:");
        if (loginVC && class_getInstanceMethod(loginVC, loginSel)) {
            MSHookMessageEx(loginVC, loginSel, (IMP)&HookedLoginWithUsernamePassword, (IMP *)&originalLoginWithUsernamePassword);
        }
        Class clClass = objc_getClass("CLLocationManager");
        if (clClass) {
            Class clMeta = object_getClass(clClass);
            MSHookMessageEx(clMeta, sel_registerName("locationServicesEnabled"), (IMP)&StubLocationServicesEnabled, NULL);
            MSHookMessageEx(clMeta, sel_registerName("authorizationStatus"), (IMP)&StubAuthorizationStatus, NULL);
        }
        OIFInstallWebFeedPreview();
        InstallRemoteImageHook();
        InstallAppCompatibilityHooks();
        OIFSetupReelsPrefetchAndSeen();
        OIFInstallReelsNative();
        InstallIPadFullscreenHook();
        OIFInstallFullscreenLayout(OIFIsFullscreenPrefEnabled());
        InstallFullscreenSettingsSwitch();
        Class mfCls = objc_getClass("IGMainFeedNetworkSource");
        if (mfCls) {
            SEL sSel = sel_registerName("_handleSuccessBlockWithResponse:requestConfig:");
            SEL fSel = sel_registerName("handleFailureResponse:responseDict:requestConfig:error:");
            if (class_getInstanceMethod(mfCls, sSel)) {
                MSHookMessageEx(mfCls, sSel, (IMP)&HookedMainFeedSuccess, (IMP *)&originalMainFeedSuccess);
            }
            if (class_getInstanceMethod(mfCls, fSel)) {
                MSHookMessageEx(mfCls, fSel, (IMP)&HookedMainFeedFailure, (IMP *)&originalMainFeedFailure);
            }
        }
        Class uiVC = [UIViewController class];
        SEL presSel = @selector(presentViewController:animated:completion:);
        if (uiVC && class_getInstanceMethod(uiVC, presSel)) {
            MSHookMessageEx(uiVC, presSel, (IMP)&HookedPresentVC, (IMP *)&originalPresentVC);
        }
    }
}
