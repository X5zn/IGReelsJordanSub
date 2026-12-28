#import "IGRSUBSyncController.h"
#import "IGRSUBCaptionView.h"
#import "IGRSUBGeminiClient.h"
#import <QuartzCore/QuartzCore.h>

static const CFTimeInterval kIGRSUBMinTickIntervalSeconds = 0.075; // ~12-13 Hz effective tick rate
static const NSTimeInterval kIGRSUBLoopJumpThresholdSeconds = 0.5;

#pragma mark - Weak CADisplayLink Proxy (Zero Retain Cycle)

@interface IGRSUBDisplayLinkProxy : NSObject
@property (nonatomic, weak) id target;
@property (nonatomic, assign) SEL selector;
- (void)handleTick:(CADisplayLink *)link;
@end

@implementation IGRSUBDisplayLinkProxy
- (void)handleTick:(CADisplayLink *)link {
    id strongTarget = self.target;
    if (!strongTarget || !self.selector) {
        [link invalidate];
        return;
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    [strongTarget performSelector:self.selector withObject:link];
#pragma clang diagnostic pop
}
@end

#pragma mark - IGRSUBSyncController

@implementation IGRSUBSyncController {
    CADisplayLink *_displayLink;
    NSArray<IGRSUBCue *> *_cues;
    NSTimeInterval (^_timeProvider)(void);
    uint64_t _generationToken;
    NSInteger _activeCueIndex;
    NSTimeInterval _lastPlaybackTime;
    CFTimeInterval _lastTickTimestamp;
    BOOL _hasActiveSession;
    BOOL _inBackground;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _activeCueIndex = NSNotFound;
        _lastPlaybackTime = -1.0;
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleDidEnterBackground:)
                                                     name:UIApplicationDidEnterBackgroundNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleWillEnterForeground:)
                                                     name:UIApplicationWillEnterForegroundNotification
                                                   object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [_displayLink invalidate];
    _displayLink = nil;
}

- (uint64_t)generationToken {
    return _generationToken;
}

+ (NSInteger)cueIndexForTime:(NSTimeInterval)time inCues:(NSArray<IGRSUBCue *> *)cues {
    if (!isfinite(time) || cues.count == 0) {
        return NSNotFound;
    }

    NSInteger low = 0;
    NSInteger high = (NSInteger)cues.count - 1;
    while (low <= high) {
        NSInteger mid = low + ((high - low) / 2);
        IGRSUBCue *cue = cues[(NSUInteger)mid];
        if (time < cue.startTime) {
            high = mid - 1;
        } else if (time > cue.endTime) {
            low = mid + 1;
        } else {
            return mid;
        }
    }
    return NSNotFound;
}

- (void)invalidateDisplayLink {
    if (_displayLink) {
        [_displayLink invalidate];
        _displayLink = nil;
    }
}

- (void)attachDisplayLinkIfNeeded {
    if (_displayLink || !_hasActiveSession || _inBackground) {
        return;
    }

    IGRSUBDisplayLinkProxy *proxy = [[IGRSUBDisplayLinkProxy alloc] init];
    proxy.target = self;
    proxy.selector = @selector(displayLinkDidFire:);

    CADisplayLink *link = [CADisplayLink displayLinkWithTarget:proxy selector:@selector(handleTick:)];
    if (@available(iOS 15.0, *)) {
        link.preferredFrameRateRange = CAFrameRateRangeMake(10.0f, 15.0f, 12.0f);
    } else {
        link.preferredFramesPerSecond = 12;
    }
    [link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    _displayLink = link;
}

- (uint64_t)beginSession {
    NSAssert([NSThread isMainThread], @"IGRSUBSyncController must be used on main thread");
    _generationToken += 1;
    _cues = nil;
    _timeProvider = nil;
    _activeCueIndex = NSNotFound;
    _lastPlaybackTime = -1.0;
    _lastTickTimestamp = 0.0;
    _hasActiveSession = NO;
    [self invalidateDisplayLink];
    return _generationToken;
}

- (void)startSyncingCues:(NSArray<IGRSUBCue *> *)cues
              generation:(uint64_t)token
            timeProvider:(NSTimeInterval (^)(void))timeProvider {
    NSAssert([NSThread isMainThread], @"IGRSUBSyncController must be used on main thread");
    if (token != _generationToken) {
        return;
    }

    if (cues.count == 0 || !timeProvider) {
        [self stopAndReset];
        [self.captionView hideAnimated:YES];
        return;
    }

    _cues = [cues copy];
    _timeProvider = [timeProvider copy];
    _activeCueIndex = NSNotFound;
    _lastPlaybackTime = -1.0;
    _lastTickTimestamp = 0.0;
    _hasActiveSession = YES;

    [self evaluatePlaybackTimeForce:YES];
    [self attachDisplayLinkIfNeeded];
}

- (void)updateCues:(NSArray<IGRSUBCue *> *)cues generation:(uint64_t)token {
    NSAssert([NSThread isMainThread], @"IGRSUBSyncController must be used on main thread");
    if (token != _generationToken || !_hasActiveSession || cues.count == 0) {
        return;
    }
    _cues = [cues copy];
    [self evaluatePlaybackTimeForce:NO];
}

- (void)stopAndReset {
    NSAssert([NSThread isMainThread], @"IGRSUBSyncController must be used on main thread");
    _generationToken += 1;
    _cues = nil;
    _timeProvider = nil;
    _activeCueIndex = NSNotFound;
    _lastPlaybackTime = -1.0;
    _lastTickTimestamp = 0.0;
    _hasActiveSession = NO;
    [self invalidateDisplayLink];
}

- (void)displayLinkDidFire:(CADisplayLink *)link {
    CFTimeInterval now = link.timestamp;
    if (_lastTickTimestamp > 0.0 && (now - _lastTickTimestamp) < kIGRSUBMinTickIntervalSeconds) {
        return;
    }
    _lastTickTimestamp = now;
    [self evaluatePlaybackTimeForce:NO];
}

- (void)evaluatePlaybackTimeForce:(BOOL)force {
    if (!_hasActiveSession || !_timeProvider || _cues.count == 0) {
        return;
    }

    NSTimeInterval currentTime = _timeProvider();
    if (!isfinite(currentTime) || currentTime < 0.0) {
        return;
    }

    // Detect loop wrap-around (e.g., short video jumping from 14.9s back to 0.0s).
    if (_lastPlaybackTime >= 0.0 && currentTime < (_lastPlaybackTime - kIGRSUBLoopJumpThresholdSeconds)) {
        _activeCueIndex = NSNotFound;
        force = YES;
    }

    // When paused (timestamp unchanged), leave the current cue untouched to avoid flicker.
    if (!force && _lastPlaybackTime >= 0.0 && fabs(currentTime - _lastPlaybackTime) < 0.001) {
        return;
    }
    _lastPlaybackTime = currentTime;

    NSInteger idx = [IGRSUBSyncController cueIndexForTime:currentTime inCues:_cues];
    if (!force && idx == _activeCueIndex) {
        return;
    }

    _activeCueIndex = idx;
    if (idx == NSNotFound) {
        [self.captionView hideAnimated:YES];
    } else {
        IGRSUBCue *cue = _cues[(NSUInteger)idx];
        [self.captionView showCaptionText:cue.text];
    }
}

#pragma mark - App Lifecycle

- (void)handleDidEnterBackground:(NSNotification *)note {
    (void)note;
    _inBackground = YES;
    [self invalidateDisplayLink];
}

- (void)handleWillEnterForeground:(NSNotification *)note {
    (void)note;
    _inBackground = NO;
    if (_hasActiveSession) {
        [self evaluatePlaybackTimeForce:YES];
        [self attachDisplayLinkIfNeeded];
    }
}

@end
