/*
 This file is part of TrollVNC
 Copyright (c) 2025 82Flex <82flex@gmail.com> and contributors

 This program is free software; you can redistribute it and/or modify
 it under the terms of the GNU General Public License version 2
 as published by the Free Software Foundation.

 This program is distributed in the hope that it will be useful,
 but WITHOUT ANY WARRANTY; without even the implied warranty of
 MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
 GNU General Public License for more details.

 You should have received a copy of the GNU General Public License
 along with this program. If not, see <https://www.gnu.org/licenses/>.
*/

#if !__has_feature(objc_arc)
#warning This file must be compiled with ARC. Use -fobjc-arc flag.
#endif

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>

#import <arpa/inet.h>
#import <errno.h>
#import <fcntl.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <string.h>
#import <sys/socket.h>
#import <sys/time.h>
#import <unistd.h>

#import "Logging.h"
#import "ScreenCapturer.h"
#import "SnapshotServer.h"

#pragma mark - Helpers

static const size_t kTVSnapMaxRequestHead = 8192;

static long long TVSnapNowMs(void) { return (long long)([[NSDate date] timeIntervalSince1970] * 1000.0); }

static int TVSnapSetNonBlocking(int fd, BOOL nonBlocking) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags == -1)
        return -1;
    flags = nonBlocking ? (flags | O_NONBLOCK) : (flags & ~O_NONBLOCK);
    return fcntl(fd, F_SETFL, flags);
}

static BOOL TVSnapWriteAll(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t left = len;
    while (left > 0) {
        ssize_t n = send(fd, p, left, 0);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return NO;
        }
        if (n == 0)
            return NO;
        p += (size_t)n;
        left -= (size_t)n;
    }
    return YES;
}

static BOOL TVSnapWriteString(int fd, NSString *str) {
    NSData *d = [str dataUsingEncoding:NSUTF8StringEncoding];
    if (!d)
        return NO;
    return TVSnapWriteAll(fd, d.bytes, d.length);
}

// Plain-text response with a one-line Chinese reason (errors and simple replies).
static void TVSnapSendText(int fd, int status, const char *reason, NSString *text) {
    NSData *body = [text dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    NSString *head = [NSString stringWithFormat:@"HTTP/1.1 %d %s\r\n"
                                                @"Content-Type: text/plain; charset=utf-8\r\n"
                                                @"Content-Length: %lu\r\n"
                                                @"Connection: close\r\n"
                                                @"Cache-Control: no-store\r\n"
                                                @"\r\n",
                                                status, reason, (unsigned long)body.length];
    if (TVSnapWriteString(fd, head))
        (void)TVSnapWriteAll(fd, body.bytes, body.length);
}

// End of request head: "\r\n\r\n" (or a bare "\n\n" from lenient clients).
static BOOL TVSnapHasHeadEnd(const char *buf, size_t len) {
    for (size_t i = 0; i + 1 < len; i++) {
        if (buf[i] == '\n' && buf[i + 1] == '\n')
            return YES;
        if (i + 3 < len && buf[i] == '\r' && buf[i + 1] == '\n' && buf[i + 2] == '\r' && buf[i + 3] == '\n')
            return YES;
    }
    return NO;
}

/*
 PNG encoding without any color conversion:
 - Source pixels are the IOSurface bytes (memory order B,G,R,A), described to CoreGraphics as
   32-bit little-endian with the alpha byte skipped (kCGBitmapByteOrder32Little |
   kCGImageAlphaNoneSkipFirst), i.e. exactly B,G,R,X in memory -> no premultiplication involved.
 - The image is tagged with the SAME color space the capture surface is tagged with
   (kCGColorSpaceSRGB, see -[ScreenCapturer init]). ImageIO writes the image in its own color space,
   so the 8-bit R,G,B samples in the PNG are the surface bytes unchanged (the file carries an sRGB
   tag/profile; decoders that ignore it, e.g. Pillow, read the raw values).
 - No destination options are passed (no kCGImageDestinationOptimizeColorForSharing, no
   re-tagging), output is 8 bits per channel RGB.
*/
static NSData *TVSnapEncodePNG(NSData *bgra, size_t width, size_t height) {
    if (!bgra || width == 0 || height == 0 || bgra.length < width * height * 4)
        return nil;

    CGColorSpaceRef colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!colorSpace)
        return nil;

    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)bgra);
    if (!provider) {
        CGColorSpaceRelease(colorSpace);
        return nil;
    }

    CGBitmapInfo bitmapInfo = (CGBitmapInfo)kCGBitmapByteOrder32Little | (CGBitmapInfo)kCGImageAlphaNoneSkipFirst;
    CGImageRef image = CGImageCreate(width, height, 8, 32, width * 4, colorSpace, bitmapInfo, provider, NULL, false,
                                     kCGRenderingIntentDefault);
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(colorSpace);
    if (!image)
        return nil;

    NSMutableData *out = [NSMutableData data];
    CGImageDestinationRef dest =
        CGImageDestinationCreateWithData((__bridge CFMutableDataRef)out, CFSTR("public.png"), 1, NULL);
    if (!dest) {
        CGImageRelease(image);
        return nil;
    }

    CGImageDestinationAddImage(dest, image, NULL);
    bool finalized = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    CGImageRelease(image);

    return finalized ? out : nil;
}

static int TVSnapListenIPv4(in_addr_t addrNetOrder, int port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        TVLog(@"Snapshot server: socket(AF_INET) failed: %s", strerror(errno));
        return -1;
    }

    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
#ifdef SO_NOSIGPIPE
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
#endif

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_len = sizeof(addr);
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    addr.sin_addr.s_addr = addrNetOrder;

    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        TVLog(@"Snapshot server: bind IPv4 port %d failed: %s", port, strerror(errno));
        close(fd);
        return -1;
    }
    if (listen(fd, 8) < 0) {
        TVLog(@"Snapshot server: listen IPv4 failed: %s", strerror(errno));
        close(fd);
        return -1;
    }
    if (TVSnapSetNonBlocking(fd, YES) < 0) {
        TVLog(@"Snapshot server: failed to set O_NONBLOCK: %s", strerror(errno));
        // Continue anyway
    }
    return fd;
}

static int TVSnapListenIPv6(struct in6_addr addr6, int port) {
    int fd = socket(AF_INET6, SOCK_STREAM, 0);
    if (fd < 0) {
        TVLog(@"Snapshot server: socket(AF_INET6) failed: %s", strerror(errno));
        return -1;
    }

    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
#ifdef SO_NOSIGPIPE
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
#endif
    // IPv4 is served by its own socket; keep this one IPv6-only.
    setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &yes, sizeof(yes));

    struct sockaddr_in6 addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin6_len = sizeof(addr);
    addr.sin6_family = AF_INET6;
    addr.sin6_port = htons((uint16_t)port);
    addr.sin6_addr = addr6;

    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        TVLog(@"Snapshot server: bind IPv6 port %d failed: %s", port, strerror(errno));
        close(fd);
        return -1;
    }
    if (listen(fd, 8) < 0) {
        TVLog(@"Snapshot server: listen IPv6 failed: %s", strerror(errno));
        close(fd);
        return -1;
    }
    if (TVSnapSetNonBlocking(fd, YES) < 0) {
        TVLog(@"Snapshot server: failed to set O_NONBLOCK: %s", strerror(errno));
        // Continue anyway
    }
    return fd;
}

#pragma mark - SnapshotServer

@implementation SnapshotServer {
    dispatch_queue_t mQueue;
    dispatch_source_t mSourceV4;
    dispatch_source_t mSourceV6;
    NSString *mToken;
    NSString *mServerVersion;
    TVSnapshotMetaProvider mMetaProvider;
    uint64_t mNextSeq; // only touched on mQueue
    int mPort;
}

+ (instancetype)sharedServer {
    static SnapshotServer *_inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        _inst = [[self alloc] init];
    });
    return _inst;
}

- (instancetype)init {
    self = [super init];
    if (!self)
        return nil;

    // Utility QoS: a snapshot must never compete with the main-thread capture loop or the VNC encoders.
    dispatch_queue_attr_t attr =
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL_WITH_AUTORELEASE_POOL, QOS_CLASS_UTILITY, 0);
    mQueue = dispatch_queue_create("com.82flex.trollvnc.snapshot", attr);
    mSourceV4 = NULL;
    mSourceV6 = NULL;
    mToken = nil;
    mServerVersion = @"";
    mMetaProvider = nil;
    mNextSeq = 1;
    mPort = 0;
    return self;
}

- (dispatch_source_t)makeAcceptSourceForFd:(int)fd {
    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, mQueue);
    if (!src) {
        close(fd);
        return NULL;
    }

    dispatch_source_set_event_handler(src, ^{
        for (;;) {
            struct sockaddr_storage caddr;
            socklen_t clen = sizeof(caddr);
            int cfd = accept(fd, (struct sockaddr *)&caddr, &clen);
            if (cfd < 0) {
                if (errno == EINTR)
                    continue;
                if (errno != EAGAIN && errno != EWOULDBLOCK)
                    TVLog(@"Snapshot server: accept() error: %s", strerror(errno));
                break;
            }
            // Handled to completion right here: the queue is serial, so requests are serialized.
            [self handleConnection:cfd];
        }
    });

    dispatch_source_set_cancel_handler(src, ^{
        close(fd);
    });

    dispatch_resume(src);
    return src;
}

- (BOOL)startWithPort:(int)port
             bindHost:(NSString *)bindHost
                token:(NSString *)token
        serverVersion:(NSString *)serverVersion
         metaProvider:(TVSnapshotMetaProvider)metaProvider {
    if (port <= 0 || port > 65535)
        return NO;
    if (mSourceV4 || mSourceV6)
        return YES; // already started

    // Keep the version string JSON/header safe.
    NSMutableString *ver = [NSMutableString stringWithString:serverVersion ?: @""];
    [ver replaceOccurrencesOfString:@"\"" withString:@"" options:0 range:NSMakeRange(0, ver.length)];
    [ver replaceOccurrencesOfString:@"\\" withString:@"" options:0 range:NSMakeRange(0, ver.length)];
    [ver replaceOccurrencesOfString:@"\r" withString:@"" options:0 range:NSMakeRange(0, ver.length)];
    [ver replaceOccurrencesOfString:@"\n" withString:@"" options:0 range:NSMakeRange(0, ver.length)];

    mToken = (token.length > 0) ? [token copy] : nil;
    mServerVersion = [ver copy];
    mMetaProvider = [metaProvider copy];
    mPort = port;

    // Bind address policy = VNC main port (setupRfbScreen): none -> any, IPv4 literal, IPv6 literal.
    in_addr_t v4Addr = htonl(INADDR_ANY);
    struct in6_addr v6Addr = in6addr_any;
    BOOL wantV4 = YES, wantV6 = YES;

    if (bindHost.length > 0) {
        const char *cstr = [bindHost UTF8String] ?: "";
        struct in_addr a4;
        if (inet_pton(AF_INET, cstr, &a4) == 1) {
            v4Addr = a4.s_addr;
            wantV6 = NO;
        } else {
            char addrBuf[INET6_ADDRSTRLEN + 1];
            const char *pct = strchr(cstr, '%');
            size_t copyLen = pct ? (size_t)(pct - cstr) : strlen(cstr);
            if (copyLen >= sizeof(addrBuf))
                copyLen = sizeof(addrBuf) - 1;
            memcpy(addrBuf, cstr, copyLen);
            addrBuf[copyLen] = '\0';

            struct in6_addr a6;
            if (inet_pton(AF_INET6, addrBuf, &a6) == 1) {
                v6Addr = a6;
                wantV4 = NO;
            } else {
                TVLog(@"Snapshot server: invalid bind host '%@'; not started", bindHost);
                return NO;
            }
        }
    }

    if (wantV4) {
        int fd4 = TVSnapListenIPv4(v4Addr, port);
        if (fd4 >= 0)
            mSourceV4 = [self makeAcceptSourceForFd:fd4];
    }
    if (wantV6) {
        int fd6 = TVSnapListenIPv6(v6Addr, port);
        if (fd6 >= 0)
            mSourceV6 = [self makeAcceptSourceForFd:fd6];
    }

    if (!mSourceV4 && !mSourceV6) {
        TVLog(@"Snapshot server: nothing could be bound on port %d; not started", port);
        return NO;
    }

    TVLog(@"Snapshot server listening on port %d (bindHost='%@', ipv4=%@, ipv6=%@, token=%@, version=%@)", port,
          bindHost ?: @"", mSourceV4 ? @"on" : @"off", mSourceV6 ? @"on" : @"off", mToken ? @"on" : @"off",
          mServerVersion);
    return YES;
}

- (void)stop {
    if (mSourceV4) {
        dispatch_source_cancel(mSourceV4);
        mSourceV4 = NULL;
    }
    if (mSourceV6) {
        dispatch_source_cancel(mSourceV6);
        mSourceV6 = NULL;
    }
}

#pragma mark - Request Handling (on mQueue)

- (TVSnapshotMeta)currentMeta {
    TVSnapshotMeta meta;
    memset(&meta, 0, sizeof(meta));
    if (mMetaProvider)
        mMetaProvider(&meta);
    return meta;
}

- (NSString *)headerLinesWithSeq:(uint64_t)seq
                          timeMs:(long long)timeMs
                           width:(size_t)width
                          height:(size_t)height
                            meta:(TVSnapshotMeta)meta {
    return [NSString stringWithFormat:@"X-Seq: %llu\r\n"
                                      @"X-Time-Ms: %lld\r\n"
                                      @"X-Width: %zu\r\n"
                                      @"X-Height: %zu\r\n"
                                      @"X-Rotation-Quad: %d\r\n"
                                      @"X-Pad-Fix: %d\r\n"
                                      @"X-FB-Width: %d\r\n"
                                      @"X-FB-Height: %d\r\n"
                                      @"X-Scale: %g\r\n"
                                      @"X-Server-Version: %@\r\n",
                                      (unsigned long long)seq, timeMs, width, height, meta.rotationQuad, meta.padFix,
                                      meta.fbWidth, meta.fbHeight, meta.scale, mServerVersion];
}

- (void)serveInfo:(int)cfd {
    size_t width = 0, height = 0;
    [[ScreenCapturer sharedCapturer] getNativeSnapshotWidth:&width height:&height];
    TVSnapshotMeta meta = [self currentMeta];

    NSString *json = [NSString stringWithFormat:@"{\"seq\":%llu,\"time_ms\":%lld,\"width\":%zu,\"height\":%zu,"
                                                @"\"rotation_quad\":%d,\"pad_fix\":%d,\"fb_width\":%d,\"fb_height\":%d,"
                                                @"\"scale\":%g,\"server_version\":\"%@\"}\n",
                                                (unsigned long long)mNextSeq, TVSnapNowMs(), width, height,
                                                meta.rotationQuad, meta.padFix, meta.fbWidth, meta.fbHeight,
                                                meta.scale, mServerVersion];
    NSData *body = [json dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    NSString *head = [NSString stringWithFormat:@"HTTP/1.1 200 OK\r\n"
                                                @"Content-Type: application/json; charset=utf-8\r\n"
                                                @"Content-Length: %lu\r\n"
                                                @"Connection: close\r\n"
                                                @"Cache-Control: no-store\r\n"
                                                @"\r\n",
                                                (unsigned long)body.length];
    if (TVSnapWriteString(cfd, head))
        (void)TVSnapWriteAll(cfd, body.bytes, body.length);
}

- (void)serveSnapshot:(int)cfd png:(BOOL)wantPNG {
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    long long timeMs = TVSnapNowMs(); // freeze moment: right before rendering

    // Step 1 (freeze): render + copy the current screen into a private buffer.
    NSData *bgra = nil;
    size_t width = 0, height = 0;
    NSString *failReason = nil;
    @autoreleasepool {
        NSData *captured = nil;
        NSError *error = nil;
        BOOL ok = [[ScreenCapturer sharedCapturer] copyNativeSnapshotBGRA:&captured
                                                                    width:&width
                                                                   height:&height
                                                                    error:&error];
        if (ok && captured) {
            bgra = captured;
        } else {
            failReason = error.localizedDescription ?: @"截图失败: 原因未知";
        }
    }

    if (!bgra) {
        TVLog(@"Snapshot server: capture failed: %@", failReason);
        TVSnapSendText(cfd, 503, "Service Unavailable", [failReason stringByAppendingString:@"\n"]);
        return;
    }

    TVSnapshotMeta meta = [self currentMeta];
    uint64_t seq = mNextSeq++;
    CFAbsoluteTime t1 = CFAbsoluteTimeGetCurrent();

    // Step 2: status line + ALL headers, sent immediately (TCP_NODELAY, unbuffered send()).
    // Receiving these headers is the client's confirmation that the frame is frozen.
    NSMutableString *head = [NSMutableString stringWithString:@"HTTP/1.1 200 OK\r\n"];
    if (wantPNG) {
        [head appendString:@"Content-Type: image/png\r\n"];
    } else {
        [head appendString:@"Content-Type: application/octet-stream\r\n"];
        [head appendFormat:@"Content-Length: %lu\r\n", (unsigned long)bgra.length];
    }
    [head appendString:@"Connection: close\r\n"];
    [head appendString:@"Cache-Control: no-store\r\n"];
    [head appendString:[self headerLinesWithSeq:seq timeMs:timeMs width:width height:height meta:meta]];
    [head appendString:@"\r\n"];

    if (!TVSnapWriteString(cfd, head)) {
        TVLog(@"Snapshot server: client went away before headers (seq=%llu)", (unsigned long long)seq);
        return;
    }

    // Step 3: body.
    if (!wantPNG) {
        if (!TVSnapWriteAll(cfd, bgra.bytes, bgra.length))
            TVLog(@"Snapshot server: send bgra body failed (seq=%llu)", (unsigned long long)seq);
        TVLogVerbose(@"Snapshot server: seq=%llu bgra %zux%zu capture=%.1fms total=%.1fms", (unsigned long long)seq,
                     width, height, (t1 - t0) * 1000.0, (CFAbsoluteTimeGetCurrent() - t0) * 1000.0);
        return;
    }

    NSData *png = nil;
    @autoreleasepool {
        png = TVSnapEncodePNG(bgra, width, height);
    }
    bgra = nil; // release the raw copy before sending
    CFAbsoluteTime t2 = CFAbsoluteTimeGetCurrent();

    if (!png) {
        // Headers already said 200; closing without a body tells the client the image is unusable.
        TVLog(@"Snapshot server: PNG encoding failed (seq=%llu); closing without body", (unsigned long long)seq);
        return;
    }

    if (!TVSnapWriteAll(cfd, png.bytes, png.length))
        TVLog(@"Snapshot server: send png body failed (seq=%llu)", (unsigned long long)seq);

    TVLogVerbose(@"Snapshot server: seq=%llu png %zux%zu %lu bytes capture=%.1fms encode=%.1fms total=%.1fms",
                 (unsigned long long)seq, width, height, (unsigned long)png.length, (t1 - t0) * 1000.0,
                 (t2 - t1) * 1000.0, (CFAbsoluteTimeGetCurrent() - t0) * 1000.0);
}

- (void)handleConnection:(int)cfd {
    @autoreleasepool {
        // Accepted sockets may inherit O_NONBLOCK from the listener; we want blocking I/O with timeouts.
        (void)TVSnapSetNonBlocking(cfd, NO);

        int yes = 1;
#ifdef SO_NOSIGPIPE
        setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
#endif
        setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &yes, sizeof(yes));

        struct timeval rtv;
        rtv.tv_sec = 2;
        rtv.tv_usec = 0;
        setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &rtv, sizeof(rtv));

        struct timeval stv;
        stv.tv_sec = 10;
        stv.tv_usec = 0;
        setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &stv, sizeof(stv));

        // Read the request head (request line + headers). Bodies are not expected.
        char buf[kTVSnapMaxRequestHead];
        size_t off = 0;
        BOOL complete = NO;
        while (off < sizeof(buf)) {
            ssize_t n = recv(cfd, buf + off, sizeof(buf) - off, 0);
            if (n < 0) {
                if (errno == EINTR)
                    continue;
                break; // timeout or error
            }
            if (n == 0)
                break;
            off += (size_t)n;
            if (TVSnapHasHeadEnd(buf, off)) {
                complete = YES;
                break;
            }
        }

        if (!complete) {
            if (off > 0)
                TVSnapSendText(cfd, 400, "Bad Request", @"请求不完整或太长, 只支持 GET /info 和 GET /snapshot\n");
            close(cfd);
            return;
        }

        NSString *headStr = [[NSString alloc] initWithBytes:buf length:off encoding:NSUTF8StringEncoding];
        if (!headStr)
            headStr = [[NSString alloc] initWithBytes:buf length:off encoding:NSISOLatin1StringEncoding];
        headStr = [headStr stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
        NSArray<NSString *> *lines = [headStr componentsSeparatedByString:@"\n"];

        NSString *requestLine = lines.count > 0 ? lines[0] : @"";
        NSArray<NSString *> *parts = [requestLine componentsSeparatedByString:@" "];
        if (parts.count < 2) {
            TVSnapSendText(cfd, 400, "Bad Request", @"请求格式不对, 只支持 GET /info 和 GET /snapshot\n");
            close(cfd);
            return;
        }

        NSString *method = parts[0];
        NSString *target = parts[1];

        NSString *providedToken = nil;
        for (NSUInteger i = 1; i < lines.count; i++) {
            NSString *line = lines[i];
            if (line.length == 0)
                break;
            NSRange colon = [line rangeOfString:@":"];
            if (colon.location == NSNotFound)
                continue;
            NSString *name = [[[line substringToIndex:colon.location]
                stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] lowercaseString];
            if ([name isEqualToString:@"x-snapshot-token"]) {
                providedToken = [[line substringFromIndex:colon.location + 1]
                    stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            }
        }

        NSString *path = target;
        NSString *query = @"";
        NSRange qmark = [target rangeOfString:@"?"];
        if (qmark.location != NSNotFound) {
            path = [target substringToIndex:qmark.location];
            query = [target substringFromIndex:qmark.location + 1];
        }

        if (![method isEqualToString:@"GET"]) {
            TVSnapSendText(cfd, 405, "Method Not Allowed", @"只支持 GET 请求\n");
        } else if (mToken && ![providedToken isEqualToString:mToken]) {
            TVSnapSendText(cfd, 401, "Unauthorized",
                           @"截图口令不对或没带口令: 请在请求头 X-Snapshot-Token 里填手机上设置的截图口令\n");
        } else if ([path isEqualToString:@"/info"]) {
            [self serveInfo:cfd];
        } else if ([path isEqualToString:@"/snapshot"]) {
            NSString *fmt = @"png";
            for (NSString *kv in [query componentsSeparatedByString:@"&"]) {
                if ([kv hasPrefix:@"fmt="])
                    fmt = [[kv substringFromIndex:4] lowercaseString];
            }
            if ([fmt isEqualToString:@"png"] || fmt.length == 0) {
                [self serveSnapshot:cfd png:YES];
            } else if ([fmt isEqualToString:@"bgra"]) {
                [self serveSnapshot:cfd png:NO];
            } else {
                TVSnapSendText(cfd, 400, "Bad Request", @"fmt 只能是 png 或 bgra\n");
            }
        } else {
            TVSnapSendText(cfd, 404, "Not Found", @"没有这个地址, 只支持 /info 和 /snapshot\n");
        }

        close(cfd);
    }
}

@end
