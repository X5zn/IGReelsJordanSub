#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@class IGRSUBCaptionView;
@class IGRSUBCue;

/// Real-time subtitle synchronization engine powered by a ~12 Hz CADisplayLink
/// (weak-proxy guarded against retain cycles) with O(log n) binary-search cue lookup,
/// loop wrap-around detection, pause stability, seek handling, and monotonic generation tokens.
__attribute__((visibility("default")))
@interface IGRSUBSyncController : NSObject

@property (nonatomic, weak, nullable) IGRSUBCaptionView *captionView;

/// Monotonically incremented whenever a session begins, resets, or stops.
@property (nonatomic, assign, readonly) uint64_t generationToken;

/// Allocates and returns a new generation token while invalidating prior sync state.
- (uint64_t)beginSession;

/// Starts syncing cues against the supplied playback timestamp provider for the given token.
/// If token does not match the current generationToken, the call is safely ignored.
- (void)startSyncingCues:(NSArray<IGRSUBCue *> *)cues
              generation:(uint64_t)token
            timeProvider:(NSTimeInterval (^)(void))timeProvider;

/// Progressively replaces/extends cues for an active streaming session without
/// interrupting CADisplayLink or flickering the currently visible cue.
- (void)updateCues:(NSArray<IGRSUBCue *> *)cues generation:(uint64_t)token;

/// Stops the display link, clears active cues, and advances generationToken.
- (void)stopAndReset;

/// Pure O(log n) binary search returning the index of the cue covering `time`, or NSNotFound.
+ (NSInteger)cueIndexForTime:(NSTimeInterval)time inCues:(NSArray<IGRSUBCue *> *)cues;

@end

NS_ASSUME_NONNULL_END
