#import "WebFeedTransport.h"

#include <Security/SecureTransport.h>
#include <Security/SecPolicy.h>
#include <Security/SecTrust.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
#include <stdatomic.h>
#include <zlib.h>

static const char * const kHomeHost = "www.instagram.com";
static const char * const kHomeFallbackAddress = "157.240.0.174";
static const NSUInteger kMaxWebPageBytes = 2 * 1024 * 1024;
static const NSUInteger kMaxGunzipBytes = 4 * 1024 * 1024;
static const NSInteger kIncompleteWebResponse = 2;

static NSData *Fail(NSError **error, NSInteger code, NSString *message) {
    if (error) *error = [NSError errorWithDomain:@"OldInstaFix.WebFeed" code:code
                                       userInfo:@{NSLocalizedDescriptionKey: message}];
    return nil;
}

static NSData *GunzipData(NSData *compressed) {
    if (compressed.length < 2) return compressed;
    const uint8_t *b = (const uint8_t *)compressed.bytes;
    if (b[0] != 0x1f || b[1] != 0x8b) return compressed;

    z_stream zs;
    memset(&zs, 0, sizeof(zs));
    zs.next_in = (Bytef *)compressed.bytes;
    zs.avail_in = (uInt)compressed.length;
    if (inflateInit2(&zs, 16 + MAX_WBITS) != Z_OK) return nil;

    NSMutableData *out = [NSMutableData dataWithCapacity:MIN(compressed.length * 4, kMaxGunzipBytes)];
    uint8_t chunk[32768];
    int ret = Z_OK;
    while (ret == Z_OK) {
        zs.next_out = chunk;
        zs.avail_out = sizeof(chunk);
        ret = inflate(&zs, Z_NO_FLUSH);
        size_t have = sizeof(chunk) - zs.avail_out;
        if (have > 0) {
            if (out.length + have > kMaxGunzipBytes) {
                inflateEnd(&zs);
                return nil;
            }
            [out appendBytes:chunk length:have];
        }
    }
    inflateEnd(&zs);
    return (ret == Z_STREAM_END) ? [out copy] : nil;
}

static int OpenAddress(const struct addrinfo *address) {
    int socketFD = socket(address->ai_family, address->ai_socktype, address->ai_protocol);
    if (socketFD < 0) return -1;
    int flags = fcntl(socketFD, F_GETFL);
    if (flags < 0 || fcntl(socketFD, F_SETFL, flags | O_NONBLOCK) != 0) goto failed;

    if (connect(socketFD, address->ai_addr, address->ai_addrlen) != 0) {
        if (errno != EINPROGRESS) goto failed;
        struct pollfd ready = {socketFD, POLLOUT, 0};
        int socketError = 0;
        socklen_t errorSize = sizeof(socketError);
        if (poll(&ready, 1, 2500) <= 0 ||
            getsockopt(socketFD, SOL_SOCKET, SO_ERROR, &socketError, &errorSize) != 0 || socketError) goto failed;
    }
    if (fcntl(socketFD, F_SETFL, flags) != 0) goto failed;
    struct timeval timeout = {2, 0};
    int noSIGPIPE = 1;
    setsockopt(socketFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    setsockopt(socketFD, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
    setsockopt(socketFD, SOL_SOCKET, SO_NOSIGPIPE, &noSIGPIPE, sizeof(noSIGPIPE));
    return socketFD;

failed:
    close(socketFD);
    return -1;
}

static int OpenHost(const char *host, BOOL numeric) {
    struct addrinfo hints = {0};
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_flags = numeric ? AI_NUMERICHOST : 0;
    struct addrinfo *addresses = NULL;
    if (getaddrinfo(host, "443", &hints, &addresses) != 0) return -1;
    int fd = -1;
    NSUInteger attempts = 0;
    for (struct addrinfo *entry = addresses; entry && fd < 0 && attempts < 3; entry = entry->ai_next) {
        if (entry->ai_family != AF_INET && entry->ai_family != AF_INET6) continue;
        attempts++;
        fd = OpenAddress(entry);
    }
    freeaddrinfo(addresses);
    return fd;
}

static OSStatus TLSRead(SSLConnectionRef connection, void *buffer, size_t *length) {
    size_t wanted = *length;
    ssize_t count = recv(*(const int *)connection, buffer, wanted, 0);
    *length = count > 0 ? (size_t)count : 0;
    if (count == 0) return errSSLClosedGraceful;
    if (count < 0) return errno == EAGAIN || errno == EINTR ? errSSLWouldBlock : errSSLClosedAbort;
    return (size_t)count == wanted ? noErr : errSSLWouldBlock;
}

static OSStatus TLSWrite(SSLConnectionRef connection, const void *buffer, size_t *length) {
    size_t wanted = *length;
    ssize_t count = send(*(const int *)connection, buffer, wanted, 0);
    *length = count > 0 ? (size_t)count : 0;
    if (count <= 0) return errno == EAGAIN || errno == EINTR ? errSSLWouldBlock : errSSLClosedAbort;
    return (size_t)count == wanted ? noErr : errSSLWouldBlock;
}

static OSStatus SSLWriteAll(SSLContextRef context, const uint8_t *bytes, size_t length) {
    size_t sentTotal = 0;
    NSTimeInterval until = [NSDate timeIntervalSinceReferenceDate] + 10;
    while (sentTotal < length && [NSDate timeIntervalSinceReferenceDate] < until) {
        size_t written = 0;
        OSStatus st = SSLWrite(context, bytes + sentTotal, length - sentTotal, &written);
        sentTotal += written;
        if (st == noErr || st == errSSLWouldBlock) continue;
        return st;
    }
    return sentTotal == length ? noErr : errSSLClosedAbort;
}

static BOOL VerifyPeer(SSLContextRef context) {
    SecTrustRef trust = NULL;
    if (SSLCopyPeerTrust(context, &trust) != noErr || !trust) return NO;
    SecPolicyRef policy = SecPolicyCreateSSL(true, CFSTR("www.instagram.com"));
    SecTrustResultType result = kSecTrustResultInvalid;
    BOOL valid = policy && SecTrustSetPolicies(trust, policy) == noErr &&
        SecTrustEvaluate(trust, &result) == noErr &&
        (result == kSecTrustResultUnspecified || result == kSecTrustResultProceed);
    if (policy) CFRelease(policy);
    CFRelease(trust);
    return valid;
}

static NSData *DecodeChunkedBody(char *body, size_t length) {
    char *source = body;
    char *destination = body;
    char *end = body + length;
    while (source < end) {
        char *newline = memchr(source, '\n', (size_t)(end - source));
        if (!newline || newline == source || newline[-1] != '\r') return nil;
        char *hexEnd = NULL;
        errno = 0;
        unsigned long size = strtoul(source, &hexEnd, 16);
        if (errno || hexEnd == source || hexEnd > newline ||
            (hexEnd != newline - 1 && *hexEnd != ';')) return nil;
        source = newline + 1;
        if (size == 0) return [NSData dataWithBytes:body length:(NSUInteger)(destination - body)];
        size_t remaining = (size_t)(end - source);
        if (remaining < 2 || size > remaining - 2 || source[size] != '\r' || source[size + 1] != '\n') return nil;
        memmove(destination, source, size);
        destination += size;
        source += size + 2;
    }
    return nil;
}

static NSData *ReadHTTPResponse(SSLContextRef context, BOOL require200, NSInteger *outStatus, NSError **error) {
    if (outStatus) *outStatus = 0;
    char *buffer = malloc(kMaxWebPageBytes + 1);
    if (!buffer) return Fail(error, 1, @"На iPad недостаточно памяти для загрузки ответа.");
    size_t received = 0;
    NSUInteger idleReads = 0;
    BOOL parsedHdr = NO;
    BOOL hdrChunked = NO;
    size_t headerLen = 0;
    size_t expectedTotal = 0;
    NSTimeInterval until = [NSDate timeIntervalSinceReferenceDate] + 12;
    while (received < kMaxWebPageBytes && [NSDate timeIntervalSinceReferenceDate] < until) {
        size_t count = 0;
        size_t wanted = MIN((size_t)32768, kMaxWebPageBytes - received);
        OSStatus status = SSLRead(context, buffer + received, wanted, &count);
        received += count;
        if (count) {
            idleReads = 0;
            buffer[received] = '\0';
            if (!parsedHdr) {
                char *b = strstr(buffer, "\r\n\r\n");
                if (b) {
                    parsedHdr = YES;
                    headerLen = (size_t)(b + 4 - buffer);
                    char *tr = strcasestr(buffer, "\r\nTransfer-Encoding:");
                    if (tr && tr < b) {
                        tr += strlen("\r\nTransfer-Encoding:");
                        while (*tr == ' ' || *tr == '\t') tr++;
                        hdrChunked = (strncasecmp(tr, "chunked", 7) == 0);
                    }
                    if (!hdrChunked) {
                        char *cl = strcasestr(buffer, "\r\nContent-Length:");
                        if (cl && cl < b) {
                            unsigned long clv = strtoul(cl + strlen("\r\nContent-Length:"), NULL, 10);
                            if (clv > 0) expectedTotal = headerLen + (size_t)clv;
                        }
                    }
                }
            }
            if (parsedHdr) {
                if (expectedTotal > 0 && received >= expectedTotal) break;
                if (hdrChunked && received >= headerLen + 5) {
                    size_t bodyLen = received - headerLen;
                    if ((bodyLen >= 7 && memcmp(buffer + received - 7, "\r\n0\r\n\r\n", 7) == 0) ||
                        (bodyLen == 5 && memcmp(buffer + headerLen, "0\r\n\r\n", 5) == 0)) {
                        break;
                    }
                }
            }
        } else if (status == errSSLWouldBlock) {
            if (++idleReads >= 4) break;
        } else {
            break;
        }
        if (status != noErr && status != errSSLWouldBlock) break;
    }
    buffer[received] = '\0';

    int status = 0;
    char *boundary = strstr(buffer, "\r\n\r\n");
    NSData *bodyData = nil;
    BOOL isGzip = NO;
    if (boundary && sscanf(buffer, "HTTP/%*s %d", &status) == 1 && received < kMaxWebPageBytes) {
        if (outStatus) *outStatus = status;
        if (!require200 || status == 200) {
            char *enc = strcasestr(buffer, "\r\nContent-Encoding:");
            if (enc && enc < boundary) {
                enc += strlen("\r\nContent-Encoding:");
                while (*enc == ' ' || *enc == '\t') enc++;
                isGzip = (strncasecmp(enc, "gzip", 4) == 0);
            }
            char *body = boundary + 4;
            size_t bodySize = received - (size_t)(body - buffer);
            char *transfer = strcasestr(buffer, "\r\nTransfer-Encoding:");
            BOOL chunked = NO;
            if (transfer && transfer < boundary) {
                transfer += strlen("\r\nTransfer-Encoding:");
                while (*transfer == ' ' || *transfer == '\t') transfer++;
                chunked = strncasecmp(transfer, "chunked", 7) == 0;
            }
            if (chunked) {
                bodyData = DecodeChunkedBody(body, bodySize);
            } else {
                char *lengthHeader = strcasestr(buffer, "\r\nContent-Length:");
                if (!lengthHeader || lengthHeader >= boundary ||
                    strtoul(lengthHeader + strlen("\r\nContent-Length:"), NULL, 10) == bodySize) {
                    bodyData = [NSData dataWithBytes:body length:bodySize];
                }
            }
            if (bodyData.length && isGzip) {
                bodyData = GunzipData(bodyData);
            }
        }
    }
    NSString *locPath = @"";
    if (boundary && status >= 300 && status < 400) {
        char *loc = strcasestr(buffer, "\r\nLocation:");
        if (loc && loc < boundary) {
            loc += strlen("\r\nLocation:");
            while (*loc == ' ' || *loc == '\t') loc++;
            char *eol = strstr(loc, "\r\n");
            if (eol && eol <= boundary) {
                char *q = memchr(loc, '?', (size_t)(eol - loc));
                size_t len = (size_t)((q ? q : eol) - loc);
                if (len > 120) len = 120;
                locPath = [[NSString alloc] initWithBytes:loc length:len encoding:NSUTF8StringEncoding] ?: @"";
            }
        }
    }
    free(buffer);
    if (!require200 && bodyData) {
        if (status >= 300 && status < 400 && error) {
            *error = [NSError errorWithDomain:@"OldInstaFix.WebFeed" code:status
                                     userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Redirect -> %@", locPath.length ? locPath : @"(none)"]}];
        }
        return bodyData;
    }
    if (bodyData.length) return bodyData;
    if (status >= 300 && status < 400) {
        return Fail(error, status, [NSString stringWithFormat:@"HTTP %d -> %@", status, locPath.length ? locPath : @"(no Location)"]);
    }
    NSInteger code = status && status != 200 ? status : kIncompleteWebResponse;
    return Fail(error, code, [NSString stringWithFormat:@"HTTP %d неполный ответ.", status]);
}

static NSString *CollectCookies(NSString **outCsrf, BOOL *outSignedIn) {
    NSHTTPCookieStorage *storage = [NSHTTPCookieStorage sharedHTTPCookieStorage];
    NSURL *url = [NSURL URLWithString:@"https://www.instagram.com/"];
    NSMutableArray<NSHTTPCookie *> *cookies = [[storage cookiesForURL:url] mutableCopy] ?: [NSMutableArray array];
    NSMutableSet<NSString *> *seenNames = [NSMutableSet set];
    BOOL signedIn = NO;
    NSString *csrf = nil;
    for (NSHTTPCookie *c in cookies) {
        [seenNames addObject:c.name];
        if ([c.name isEqualToString:@"sessionid"] && c.value.length) signedIn = YES;
        if ([c.name isEqualToString:@"csrftoken"] && c.value.length) csrf = c.value;
    }
    for (NSHTTPCookie *c in [storage cookies]) {
        if ([c.domain rangeOfString:@"instagram.com" options:NSCaseInsensitiveSearch].location != NSNotFound &&
            ![seenNames containsObject:c.name] && c.value.length) {
            [cookies addObject:c];
            [seenNames addObject:c.name];
            if ([c.name isEqualToString:@"sessionid"]) signedIn = YES;
            if ([c.name isEqualToString:@"csrftoken"]) csrf = c.value;
        }
    }
    if (outCsrf) *outCsrf = csrf;
    if (outSignedIn) *outSignedIn = signedIn;
    return [NSHTTPCookie requestHeaderFieldsWithCookies:cookies ?: @[]][@"Cookie"];
}

static NSData *PerformWebRequest(NSString *method,
                                 NSString *path,
                                 NSString *contentType,
                                 NSData *body,
                                 NSDictionary<NSString *, NSString *> *extraHeaders,
                                 BOOL require200,
                                 NSInteger *outStatus,
                                 NSError **error) {
    if (outStatus) *outStatus = 0;
    NSString *csrf = nil;
    BOOL signedIn = NO;
    NSString *cookieHeader = CollectCookies(&csrf, &signedIn);
    if (!signedIn || !cookieHeader.length || cookieHeader.length > 8192 ||
        [cookieHeader rangeOfCharacterFromSet:[NSCharacterSet newlineCharacterSet]].location != NSNotFound) {
        return Fail(error, 3, @"Текущая веб-сессия Instagram недоступна.");
    }

    static _Atomic(int) gPreferFallbackIP = 0;
    int fd = -1;
    if (atomic_load(&gPreferFallbackIP)) {
        fd = OpenHost(kHomeFallbackAddress, YES);
        if (fd < 0) {
            fd = OpenHost(kHomeHost, NO);
            if (fd >= 0) atomic_store(&gPreferFallbackIP, 0);
        }
    } else {
        fd = OpenHost(kHomeHost, NO);
        if (fd < 0) {
            fd = OpenHost(kHomeFallbackAddress, YES);
            if (fd >= 0) atomic_store(&gPreferFallbackIP, 1);
        }
    }
    if (fd < 0) return Fail(error, 4, @"Не удалось подключиться к серверу Instagram.");
    SSLContextRef context = SSLCreateContext(NULL, kSSLClientSide, kSSLStreamType);
    if (!context) { close(fd); return Fail(error, 5, @"Не удалось создать соединение TLS."); }

    NSData *respData = nil;
    OSStatus status = SSLSetIOFuncs(context, TLSRead, TLSWrite);
    if (status == noErr) status = SSLSetConnection(context, &fd);
    if (status == noErr) status = SSLSetPeerDomainName(context, kHomeHost, strlen(kHomeHost));
    if (status == noErr) {
        NSTimeInterval until = [NSDate timeIntervalSinceReferenceDate] + 10;
        do { status = SSLHandshake(context); }
        while (status == errSSLWouldBlock && [NSDate timeIntervalSinceReferenceDate] < until);
    }
    if (status == noErr && VerifyPeer(context)) {
        NSString *ua = extraHeaders[@"User-Agent"] ?: @"Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1";
        NSString *accept = extraHeaders[@"Accept"] ?: @"*/*";
        NSMutableString *hdr = [NSMutableString stringWithFormat:
            @"%@ %@ HTTP/1.1\r\n"
             "Host: www.instagram.com\r\n"
             "User-Agent: %@\r\n"
             "Accept: %@\r\n"
             "Accept-Encoding: gzip\r\n"
             "Cookie: %@\r\n",
            method ?: @"GET", path ?: @"/", ua, accept, cookieHeader];
        BOOL hasCsrfHdr = NO;
        for (NSString *k in extraHeaders) {
            if ([k caseInsensitiveCompare:@"User-Agent"] == NSOrderedSame ||
                [k caseInsensitiveCompare:@"Accept"] == NSOrderedSame ||
                [k caseInsensitiveCompare:@"Host"] == NSOrderedSame ||
                [k caseInsensitiveCompare:@"Cookie"] == NSOrderedSame ||
                [k caseInsensitiveCompare:@"Accept-Encoding"] == NSOrderedSame) continue;
            if ([k caseInsensitiveCompare:@"X-CSRFToken"] == NSOrderedSame) hasCsrfHdr = YES;
            [hdr appendFormat:@"%@: %@\r\n", k, extraHeaders[k]];
        }
        if (!hasCsrfHdr && csrf.length && ([path hasPrefix:@"/api/"] || [path hasPrefix:@"/graphql"])) {
            [hdr appendFormat:@"X-CSRFToken: %@\r\n", csrf];
        }
        if (body.length > 0) {
            if (contentType.length) [hdr appendFormat:@"Content-Type: %@\r\n", contentType];
            [hdr appendFormat:@"Content-Length: %lu\r\n", (unsigned long)body.length];
        } else if (method && [method caseInsensitiveCompare:@"POST"] == NSOrderedSame) {
            if (contentType.length) [hdr appendFormat:@"Content-Type: %@\r\n", contentType];
            [hdr appendString:@"Content-Length: 0\r\n"];
        }
        [hdr appendString:@"Connection: close\r\n\r\n"];

        NSMutableData *wire = [[hdr dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
        if (body.length > 0) [wire appendData:body];
        status = SSLWriteAll(context, (const uint8_t *)wire.bytes, wire.length);
        if (status == noErr) respData = ReadHTTPResponse(context, require200, outStatus, error);
        else Fail(error, status ?: 6, @"Не удалось отправить веб-запрос.");
    } else {
        Fail(error, status ?: 7, @"Не удалось проверить защищённое соединение с Instagram.");
    }
    SSLClose(context);
    CFRelease(context);
    close(fd);
    return respData;
}

NSData *OIFWebRequest(NSString *method,
                      NSString *path,
                      NSString *contentType,
                      NSData *body,
                      NSDictionary<NSString *, NSString *> *extraHeaders,
                      NSInteger *outStatus,
                      NSError **error) {
    return PerformWebRequest(method, path, contentType, body, extraHeaders, NO, outStatus, error);
}

NSData *OIFDownloadWebFeedHome(NSError **error) {
    NSDictionary *hdrs = @{
        @"User-Agent": @"Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1",
        @"Accept": @"text/html"
    };
    NSError *localError = nil;
    NSInteger st = 0;
    NSData *html = PerformWebRequest(@"GET", @"/", nil, nil, hdrs, YES, &st, &localError);
    if (!html && (localError.code == kIncompleteWebResponse || localError.code == 4)) {
        localError = nil;
        html = PerformWebRequest(@"GET", @"/", nil, nil, hdrs, YES, &st, &localError);
    }
    if (error) *error = localError;
    return html;
}
