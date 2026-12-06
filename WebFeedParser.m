#import "WebFeedParser.h"

static NSString *MediaIdentifier(NSDictionary *media) {
    for (NSString *key in @[@"pk", @"id", @"code"]) {
        id value = media[key];
        if ([value isKindOfClass:[NSNumber class]]) value = [value stringValue];
        if ([value isKindOfClass:[NSString class]] && [value length] > 0 && [value length] <= 96) return value;
    }
    return nil;
}

static NSDictionary *FeedMedia(NSDictionary *node) {
    for (NSString *key in @[@"media", @"media_or_ad"]) {
        id value = node[key];
        if ([value isKindOfClass:[NSDictionary class]] && MediaIdentifier(value)) return value;
    }
    for (id container in [node objectEnumerator]) {
        if (![container isKindOfClass:[NSDictionary class]]) continue;
        id value = container[@"media"];
        if ([value isKindOfClass:[NSDictionary class]] && MediaIdentifier(value)) return value;
    }
    return nil;
}

static NSString *AsString(id v) {
    if ([v isKindOfClass:[NSString class]]) return v;
    if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v stringValue];
    return nil;
}

static NSDictionary *NormalizeMediaForV75(NSDictionary *raw) {
    if (![raw isKindOfClass:[NSDictionary class]]) return raw;
    NSMutableDictionary *m = [raw mutableCopy];

    NSString *pk = AsString(m[@"pk"]) ?: AsString(m[@"id"]);
    if (pk.length) {
        m[@"pk"] = pk;
        if (!AsString(m[@"id"]).length) m[@"id"] = pk;
    }

    if (!m[@"media_type"]) {
        if ([m[@"carousel_media"] isKindOfClass:[NSArray class]] && [m[@"carousel_media"] count]) m[@"media_type"] = @8;
        else if ([m[@"video_versions"] isKindOfClass:[NSArray class]] && [m[@"video_versions"] count]) m[@"media_type"] = @2;
        else m[@"media_type"] = @1;
    }

    id rawUser = [m[@"user"] isKindOfClass:[NSDictionary class]] ? m[@"user"] :
                 ([m[@"owner"] isKindOfClass:[NSDictionary class]] ? m[@"owner"] : nil);
    if (rawUser) {
        NSMutableDictionary *u = [(NSDictionary *)rawUser mutableCopy];
        NSString *upk = AsString(u[@"pk"]) ?: AsString(u[@"id"]);
        if (upk.length) u[@"pk"] = upk;
        m[@"user"] = u;
    }

    if (!m[@"taken_at"]) {
        if (m[@"taken_at_timestamp"]) m[@"taken_at"] = m[@"taken_at_timestamp"];
        else m[@"taken_at"] = @((long long)[[NSDate date] timeIntervalSince1970]);
    }
    if (!m[@"expiring_at"] && [m[@"taken_at"] respondsToSelector:@selector(longLongValue)]) {
        m[@"expiring_at"] = @([m[@"taken_at"] longLongValue] + 86400);
    }
    if ([m[@"media_type"] respondsToSelector:@selector(intValue)] && [m[@"media_type"] intValue] == 2) {
        double dur = [m[@"video_duration"] respondsToSelector:@selector(doubleValue)] ? [m[@"video_duration"] doubleValue] : 0.0;
        if (dur <= 0.1) m[@"video_duration"] = @15.0;
    }

    NSDictionary *iv2 = [m[@"image_versions2"] isKindOfClass:[NSDictionary class]] ? m[@"image_versions2"] : nil;
    NSArray *cands = [iv2[@"candidates"] isKindOfClass:[NSArray class]] ? iv2[@"candidates"] : nil;
    if (cands.count && [cands.firstObject isKindOfClass:[NSDictionary class]]) {
        NSDictionary *first = cands.firstObject;
        if (!m[@"original_width"] && first[@"width"]) m[@"original_width"] = first[@"width"];
        if (!m[@"original_height"] && first[@"height"]) m[@"original_height"] = first[@"height"];
    }

    if ([m[@"carousel_media"] isKindOfClass:[NSArray class]] && [m[@"carousel_media"] count]) {
        NSArray *rawCarousel = (NSArray *)m[@"carousel_media"];
        NSMutableArray *normCarousel = [NSMutableArray arrayWithCapacity:rawCarousel.count];
        for (id sub in rawCarousel) {
            if (![sub isKindOfClass:[NSDictionary class]]) continue;
            NSMutableDictionary *ns = [NormalizeMediaForV75((NSDictionary *)sub) mutableCopy];
            if (pk.length && !AsString(ns[@"carousel_parent_id"]).length) {
                ns[@"carousel_parent_id"] = pk;
            }
            [normCarousel addObject:[ns copy]];
        }
        m[@"carousel_media"] = normCarousel;
        m[@"carousel_media_count"] = @(normCarousel.count);
        if (normCarousel.count) {
            NSDictionary *firstSub = normCarousel.firstObject;
            if (!m[@"image_versions2"] && firstSub[@"image_versions2"]) m[@"image_versions2"] = firstSub[@"image_versions2"];
            if (!m[@"original_width"] && firstSub[@"original_width"]) m[@"original_width"] = firstSub[@"original_width"];
            if (!m[@"original_height"] && firstSub[@"original_height"]) m[@"original_height"] = firstSub[@"original_height"];
        }
    }

    id cap = m[@"caption"];
    if ([cap isKindOfClass:[NSString class]]) {
        NSMutableDictionary *c = [@{@"text": cap, @"pk": pk ?: @"1", @"created_at": m[@"taken_at"]} mutableCopy];
        if (m[@"user"]) c[@"user"] = m[@"user"];
        m[@"caption"] = c;
    } else if ([cap isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *c = [(NSDictionary *)cap mutableCopy];
        NSString *cpk = AsString(c[@"pk"]) ?: pk ?: @"1";
        c[@"pk"] = cpk;
        if (!c[@"created_at"]) c[@"created_at"] = m[@"taken_at"];
        if (!c[@"user"] && m[@"user"]) c[@"user"] = m[@"user"];
        m[@"caption"] = c;
    }

    return [m copy];
}

NSDictionary *OIFNormalizeMediaForV75(NSDictionary *raw) {
    return NormalizeMediaForV75(raw);
}

static void AppendItem(NSDictionary *wrapper, NSDictionary *media,
                       NSMutableArray<NSDictionary *> *items, NSMutableSet<NSString *> *seen) {
    NSString *identifier = MediaIdentifier(media);
    if (!identifier || [seen containsObject:identifier]) return;
    [seen addObject:identifier];
    NSMutableDictionary *normalized = [wrapper mutableCopy];
    normalized[@"media_or_ad"] = NormalizeMediaForV75(media);
    [items addObject:[normalized copy]];
}

static NSString *gOIFLastEndCursor = nil;
static BOOL gOIFLastHasNext = NO;
static NSString *gOIFLastDTSG = nil;
static NSString *gOIFLastLSD = nil;
static BOOL gOIFLoadedCachedTokens = NO;

static void LoadCachedTokensIfNeeded(void) {
    if (gOIFLoadedCachedTokens) return;
    gOIFLoadedCachedTokens = YES;
    NSDictionary *d = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"OIFCachedWebTokens"];
    if (![d isKindOfClass:[NSDictionary class]]) return;
    double ts = [d[@"ts"] doubleValue];
    if ([[NSDate date] timeIntervalSince1970] - ts < 43200.0) {
        if (!gOIFLastDTSG.length && [d[@"dtsg"] isKindOfClass:[NSString class]]) gOIFLastDTSG = [d[@"dtsg"] copy];
        if (!gOIFLastLSD.length && [d[@"lsd"] isKindOfClass:[NSString class]]) gOIFLastLSD = [d[@"lsd"] copy];
    }
}

static void SaveCachedTokens(void) {
    if (!gOIFLastDTSG.length) return;
    [[NSUserDefaults standardUserDefaults] setObject:@{
        @"dtsg": gOIFLastDTSG ?: @"",
        @"lsd": gOIFLastLSD ?: @"",
        @"ts": @([[NSDate date] timeIntervalSince1970])
    } forKey:@"OIFCachedWebTokens"];
}

NSString *OIFLastWebFeedCursor(void) { return gOIFLastEndCursor; }
NSString *OIFLastWebDTSG(void) { LoadCachedTokensIfNeeded(); return gOIFLastDTSG; }
NSString *OIFLastWebLSD(void) { LoadCachedTokensIfNeeded(); return gOIFLastLSD; }
NSString *OIFLastWebDocIDs(void) { return @""; }

static NSString *ExtractTokenAfter(NSString *text, NSString *marker) {
    NSRange r = [text rangeOfString:marker options:0];
    if (r.location == NSNotFound) return nil;
    NSUInteger start = NSMaxRange(r);
    if (start >= text.length) return nil;
    NSRange end = [text rangeOfString:@"\"" options:0 range:NSMakeRange(start, MIN((NSUInteger)512, text.length - start))];
    if (end.location == NSNotFound || end.location <= start) return nil;
    return [text substringWithRange:NSMakeRange(start, end.location - start)];
}

static void CollectTimeline(NSDictionary *connection, NSMutableArray<NSDictionary *> *items,
                            NSMutableSet<NSString *> *seen) {
    id pi = connection[@"page_info"];
    if ([pi isKindOfClass:[NSDictionary class]]) {
        NSString *ec = AsString(pi[@"end_cursor"]);
        if (ec.length) gOIFLastEndCursor = [ec copy];
        if ([pi[@"has_next_page"] respondsToSelector:@selector(boolValue)]) {
            gOIFLastHasNext = [pi[@"has_next_page"] boolValue];
        }
    }
    id edges = connection[@"edges"];
    if (![edges isKindOfClass:[NSArray class]]) return;
    for (id edge in (NSArray *)edges) {
        if (items.count >= 100) break;
        id node = [edge isKindOfClass:[NSDictionary class]] ? edge[@"node"] : nil;
        if (![node isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *media = FeedMedia(node);
        if (media) AppendItem(node, media, items, seen);
    }
}

static void CollectFeedItems(id object, NSUInteger depth, NSUInteger *budget,
                             NSMutableArray<NSDictionary *> *items, NSMutableSet<NSString *> *seen) {
    if (depth > 40 || *budget == 0 || items.count >= 100) return;
    (*budget)--;
    if ([object isKindOfClass:[NSArray class]]) {
        for (id child in (NSArray *)object) {
            CollectFeedItems(child, depth + 1, budget, items, seen);
            if (*budget == 0 || items.count >= 100) break;
        }
        return;
    }
    if (![object isKindOfClass:[NSDictionary class]]) return;

    NSDictionary *dictionary = object;
    id connection = dictionary[@"xdt_api__v1__feed__timeline__connection"];
    if ([connection isKindOfClass:[NSDictionary class]]) {
        CollectTimeline(connection, items, seen);
        return;
    }
    id media = dictionary[@"media_or_ad"];
    if ([media isKindOfClass:[NSDictionary class]]) {
        AppendItem(dictionary, media, items, seen);
        return;
    }
    for (id child in [dictionary objectEnumerator]) {
        CollectFeedItems(child, depth + 1, budget, items, seen);
        if (*budget == 0 || items.count >= 100) break;
    }
}

NSArray<NSDictionary *> *OIFWebFeedItemsFromHTML(NSData *html, NSUInteger *documentsParsed) {
    if (documentsParsed) *documentsParsed = 0;
    if (html.length == 0 || html.length > 4 * 1024 * 1024) return @[];
    NSString *text = [[NSString alloc] initWithData:html encoding:NSUTF8StringEncoding];
    if (!text) return @[];

    NSString *dtsg = ExtractTokenAfter(text, @"\"DTSGInitialData\",[],{\"token\":\"");
    if (dtsg.length) gOIFLastDTSG = [dtsg copy];
    NSString *lsd = ExtractTokenAfter(text, @"\"LSD\",[],{\"token\":\"");
    if (lsd.length) gOIFLastLSD = [lsd copy];
    if (dtsg.length || lsd.length) SaveCachedTokens();

    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSUInteger cursor = 0;
    NSUInteger budget = 50000;
    for (NSUInteger index = 0; index < 256 && cursor < text.length && budget && items.count < 100; index++) {
        NSRange remainder = NSMakeRange(cursor, text.length - cursor);
        NSRange opening = [text rangeOfString:@"<script" options:NSCaseInsensitiveSearch range:remainder];
        if (opening.location == NSNotFound) break;
        NSRange tagRange = NSMakeRange(opening.location, text.length - opening.location);
        NSRange tagEnd = [text rangeOfString:@">" options:0 range:tagRange];
        if (tagEnd.location == NSNotFound) break;
        NSUInteger bodyStart = NSMaxRange(tagEnd);
        NSRange bodyRemainder = NSMakeRange(bodyStart, text.length - bodyStart);
        NSRange closing = [text rangeOfString:@"</script>" options:NSCaseInsensitiveSearch range:bodyRemainder];
        if (closing.location == NSNotFound) break;
        cursor = NSMaxRange(closing);

        NSRange attrs = NSMakeRange(NSMaxRange(opening), tagEnd.location - NSMaxRange(opening));
        if ([text rangeOfString:@"application/json" options:NSCaseInsensitiveSearch range:attrs].location == NSNotFound) continue;

        NSRange bodyRange = NSMakeRange(bodyStart, closing.location - bodyStart);
        if ([text rangeOfString:@"xdt_api__v1__feed__timeline__connection" options:0 range:bodyRange].location == NSNotFound &&
            [text rangeOfString:@"\"media_or_ad\"" options:0 range:bodyRange].location == NSNotFound) {
            continue;
        }
        @autoreleasepool {
            NSString *script = [text substringWithRange:bodyRange];
            NSData *json = [script dataUsingEncoding:NSUTF8StringEncoding];
            id object = [NSJSONSerialization JSONObjectWithData:json options:0 error:NULL];
            if (object) {
                if (documentsParsed) (*documentsParsed)++;
                CollectFeedItems(object, 0, &budget, items, seen);
            }
        }
    }
    return [items copy];
}

NSArray<NSDictionary *> *OIFWebFeedItemsFromObject(id object, NSString **outEndCursor, BOOL *outHasNext) {
    if (outEndCursor) *outEndCursor = nil;
    if (outHasNext) *outHasNext = NO;
    if (!object) return @[];
    NSString *prevCur = gOIFLastEndCursor;
    gOIFLastEndCursor = nil;
    gOIFLastHasNext = NO;
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSUInteger budget = 50000;
    CollectFeedItems(object, 0, &budget, items, seen);
    if (outEndCursor) *outEndCursor = gOIFLastEndCursor;
    if (outHasNext) *outHasNext = gOIFLastHasNext;
    if (!gOIFLastEndCursor && prevCur) gOIFLastEndCursor = prevCur;
    return [items copy];
}
