#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Clean single-facade coordinator connecting IGRSUBCaptionView, IGRSUBMediaExtractor,
/// IGRSUBGeminiClient (SSE streaming + DiskCache + QuotaPool), IGRSUBSyncController,
/// and IGRSUBSettingsViewController.
/// Contains zero third-party app hooks.
__attribute__((visibility("default")))
@interface IGRSUBCoordinator : NSObject

+ (instancetype)sharedCoordinator;

/// Attaches the subtitle overlay cleanly to `containerView` above `bottomInset`.
- (void)attachToContainerView:(UIView *)containerView bottomInset:(CGFloat)bottomInset;

/// Dynamically updates the reserved bottom metadata inset when chrome layout changes.
- (void)updateBottomInset:(CGFloat)bottomInset;

/// Begins a translation + sync session for the active video.
///   - Cached media (RAM or DiskCache): resolves instantly in 0 ms with zero debounce.
///   - Uncached media: applies a 650ms scroll-settle debounce before downloading audio
///     or calling Gemini (prevents wasted bytes & quota during fast scrolling).
///   - Streams cues progressively so Cue #1 renders as soon as it arrives.
- (void)activateMediaID:(NSString *)mediaID
        dashManifestXML:(nullable NSString *)dashXML
            fallbackURL:(nullable NSURL *)url
    currentTimeProvider:(NSTimeInterval (^)(void))timeProvider;

/// Low-priority background warm-up for the upcoming video (no-op if cached or disabled).
- (void)prefetchMediaID:(NSString *)mediaID
        dashManifestXML:(nullable NSString *)dashXML
            fallbackURL:(nullable NSURL *)url;

/// Cancels pending debounce timers, in-flight extraction/stream calls, and hides the pill.
- (void)deactivateCurrentMedia;

/// Presents the native Dark/Light Settings sheet modally from `vc`.
- (void)presentSettingsFromViewController:(UIViewController *)vc;

@end

NS_ASSUME_NONNULL_END
