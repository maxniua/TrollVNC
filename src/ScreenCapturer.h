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

#ifndef ScreenCapturer_h
#define ScreenCapturer_h

#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/**
 ScreenCapturer
 ----------------
 A singleton that captures the device screen into an IOSurface and produces
 CMSampleBufferRef frames on a CADisplayLink-driven cadence. Intended for use
 by encoders/streamers that require CVPixelBuffer-backed sample buffers.

 Threading & lifetime:
 - startCapture/endCapture must be called on the main thread (internally uses CADisplayLink on main run loop).
 - The provided frame handler is invoked on the main thread.
 - ARC only.

 Performance & format:
 - Uses IOSurface + CoreAnimation render server to copy screen contents.
 - Zero-copy wrapping via CVPixelBufferCreateWithIOSurface.
 - Pixel format is ARGB as defined by sharedRenderProperties.

 Debug stats (DEBUG builds only):
 - Average FPS is periodically logged over a configurable window.
 - Instantaneous FPS is computed from CADisplayLink.duration and can be smoothed with EMA.
 */
@interface ScreenCapturer : NSObject

/** Returns the shared singleton instance. */
+ (instancetype)sharedCapturer;

+ (instancetype)new NS_UNAVAILABLE;
- (instancetype)init NS_UNAVAILABLE;

/**
 Returns the IOSurface property dictionary used to create screen-sized surfaces
 compatible with the current device configuration (size/orientation/format).
 Consumers can use this to allocate compatible IOSurfaces.
 */
@property(nonatomic, strong, readonly) NSDictionary *renderProperties;

/**
 Start screen capture. The frame handler will be called on the main thread for
 each captured frame with a CMSampleBufferRef referencing a CVPixelBuffer backed
 by the current IOSurface.

 If capture is already active, this replaces the frame handler for subsequent frames
 without restarting the underlying CADisplayLink.
 */
- (void)startCaptureWithFrameHandler:(void (^)(CMSampleBufferRef sampleBuffer))frameHandler;

/**
 Stop screen capture and release internal resources (CADisplayLink, IOSurface).
 Safe to call multiple times.
 */
- (void)endCapture;

/**
 Set preferred frame rate range for the CADisplayLink driving capture.
 Pass 0 to any of the arguments to leave it unspecified (system default).
 On iOS 15+, preferredFrameRateRange will be used; on iOS 14, preferredFramesPerSecond uses maxFps.
 */
- (void)setPreferredFrameRateWithMin:(NSInteger)minFps preferred:(NSInteger)preferredFps max:(NSInteger)maxFps;

/**
 Configure the logging window used for average capture FPS reporting (DEBUG only).
 Defaults to 5.0 seconds. Values <= 0 disable periodic FPS logging.
 */
- (void)setStatsLogWindowSeconds:(NSTimeInterval)seconds;

/**
 Configure smoothing factor (alpha) for instantaneous FPS based on CADisplayLink.duration (DEBUG only).
 Uses exponential moving average: ema = alpha * current + (1 - alpha) * ema.
 Defaults to 0.2; valid range [0.0, 1.0]. Out-of-range values are clamped.
 */
- (void)setInstantFpsSmoothingFactor:(double)alpha;

/**
 Force the next frame to be treated as dirty, causing it to be captured and sent
 to the frame handler even if no screen changes are detected.
 */
- (void)forceNextFrameUpdate;

#pragma mark - Native Snapshot (for the side-band snapshot service)

/**
 Synchronously render the current screen into a PRIVATE IOSurface (never the one used by the
 streaming loop above) and copy it out as tightly packed BGRA (memory order B,G,R,A; 4 bytes per
 pixel, rows without padding). Length of *outData = width * height * 4.

 Thread-safe; may be called on any queue (calls are serialized internally). Does not touch the
 dirty-frame counter or the CADisplayLink, so the VNC capture/encode loop is not affected.

 Output orientation ("script frame" = the device's PORTRAIT native frame buffer, the same frame
 AnJian's SnapShot saves; 8P = 1242x2208, SE2 = 750x1334):
 - The image is NOT rotated by the UI orientation. A landscape game therefore appears rotated by
   90 degrees inside the (portrait) image, exactly like the raw LCD buffer.
 - OrientationPadFix == 0 (all ControlPro phones): the rendered surface already is the portrait
   frame; it is copied as-is.
 - OrientationPadFix != 0: the rendered surface is rotated clockwise by OrientationPadFix
   quadrants (same vImageRotate90 constants as handleFramebuffer() in trollvncserver.mm). For odd
   values the surface is landscape-shaped (see -init) and this turns it back to portrait, so the
   output is always the portrait native size. This equals the VNC frame the server would produce at
   Scale=1 while the UI is in Portrait.

 Relation to touch mapping (vncPointToDevicePoint() in trollvncserver.mm): touches are injected in
 the UNROTATED surface space (gSrcWidth x gSrcHeight). With OrientationPadFix == 0 that space is
 identical to this snapshot's pixel space, so a VNC point maps to snapshot pixel (dx, dy) directly.
 With OrientationPadFix != 0 the device point must additionally be rotated clockwise by
 OrientationPadFix quadrants to land on this snapshot (see docs/SNAPSHOT.md).

 Returns NO and fills *outError (localized description is a one-line Chinese reason) on failure.
 */
- (BOOL)copyNativeSnapshotBGRA:(NSData *_Nullable *_Nullable)outData
                         width:(size_t *)outWidth
                        height:(size_t *)outHeight
                         error:(NSError **)outError;

/**
 Width/height that -copyNativeSnapshotBGRA:... will return, without rendering anything.
 */
- (void)getNativeSnapshotWidth:(size_t *)outWidth height:(size_t *)outHeight;

@end

NS_ASSUME_NONNULL_END

#endif /* ScreenCapturer_h */
