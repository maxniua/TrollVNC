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

#ifndef SnapshotServer_h
#define SnapshotServer_h

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/**
 Live values owned by trollvncserver.mm, read on every /info and /snapshot request.
 The server never keeps its own copy of these.
 */
typedef struct {
    int rotationQuad; // rotQ exactly as read by vncPointToDevicePoint() (before + OrientationPadFix)
    int padFix;       // OrientationPadFix (gOrientationFixQuad)
    int fbWidth;      // current VNC framebuffer width (gWidth)
    int fbHeight;     // current VNC framebuffer height (gHeight)
    double scale;     // global output scale (gScale)
} TVSnapshotMeta;

typedef void (^TVSnapshotMetaProvider)(TVSnapshotMeta *meta);

/**
 SnapshotServer
 ----------------
 Side-band lossless screenshot service (see docs/SNAPSHOT.md). Minimal HTTP/1.1, one request per
 connection, `Connection: close`.

   GET /info                 -> 200 JSON (no capture)
   GET /snapshot[?fmt=png]   -> 200 image/png
   GET /snapshot?fmt=bgra    -> 200 application/octet-stream (width*height*4 bytes, BGRA, no row padding)

 Threading:
 - Listening sockets are driven by GCD read sources on ONE private serial queue; every connection
   is handled to completion on that queue, so concurrent requests are serialized.
 - Nothing runs while no request arrives (no timers, no polling).
 - The capture runs on the private queue, never on the main thread / VNC capture loop.
 */
@interface SnapshotServer : NSObject

+ (instancetype)sharedServer;

/**
 Start listening on `port` (> 0). `bindHost` follows the VNC main port policy: nil/empty = all
 interfaces (IPv4 any + IPv6 any), IPv4 literal = that IPv4 address only, IPv6 literal = that IPv6
 address only. `token` nil/empty = no authentication. Returns NO if nothing could be bound (the
 VNC server keeps running either way).
 */
- (BOOL)startWithPort:(int)port
             bindHost:(NSString *_Nullable)bindHost
                token:(NSString *_Nullable)token
        serverVersion:(NSString *)serverVersion
         metaProvider:(TVSnapshotMetaProvider)metaProvider;

/** Stop listening. Safe to call multiple times. */
- (void)stop;

@end

NS_ASSUME_NONNULL_END

#endif /* SnapshotServer_h */
