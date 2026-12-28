#import "IGRSUBCoordinator.h"
#import "IGRSUBCaptionView.h"
#import "IGRSUBConfig.h"
#import "IGRSUBGeminiClient.h"
#import "IGRSUBLogger.h"
#import "IGRSUBMediaExtractor.h"
#import "IGRSUBSettingsViewController.h"
#import "IGRSUBSyncController.h"

@interface IGRSUBCoordinator () <IGRSUBCaptionViewDelegate>
@property (nonatomic, strong) IGRSUBMediaExtractor *mediaExtractor;
@property (nonatomic, strong) IGRSUBGeminiClient *geminiClient;
@property (nonatomic, strong) IGRSUBSyncController *syncController;
@property (nonatomic, strong) IGRSUBCaptionView *captionView;

@property (nonatomic, strong, nullable) dispatch_block_t pendingDebounceBlock;
@property (nonatomic, strong, nullable) id<IGRSUBCancellable> activeExtraction;
@property (nonatomic, strong, nullable) id<IGRSUBCancellable> activeTranslation;
@property (nonatomic, strong, nullable) id<IGRSUBCancellable> prefetchExtraction;
@property (nonatomic, strong, nullable) id<IGRSUBCancellable> prefetchTranslation;
@property (nonatomic, copy, nullable) NSString *prefetchMediaID;
@property (nonatomic, copy, nullable) NSString *activeMediaID;
@property (nonatomic, strong) NSMutableSet<NSString *> *hiddenMediaIDs;
@end

@implementation IGRSUBCoordinator

+ (instancetype)sharedCoordinator {
    static IGRSUBCoordinator *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[IGRSUBCoordinator alloc] initPrivate];
    });
    return instance;
}

- (instancetype)init {
    return [[self class] sharedCoordinator];
}

- (instancetype)initPrivate {
    self = [super init];
    if (self) {
        _mediaExtractor = [[IGRSUBMediaExtractor alloc] init];
        _geminiClient = [[IGRSUBGeminiClient alloc] init];
        _syncController = [[IGRSUBSyncController alloc] init];
        _captionView = [[IGRSUBCaptionView alloc] initWithFrame:CGRectZero];
        _captionView.translatesAutoresizingMaskIntoConstraints = NO;
        _captionView.delegate = self;
        _syncController.captionView = _captionView;
        _hiddenMediaIDs = [NSMutableSet set];

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleConfigDidChange:)
                                                     name:IGRSUBConfigDidChangeNotification
                                                   object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self cancelInFlightOperations];
    [self cancelPrefetchOperations];
    [_syncController stopAndReset];
}

#pragma mark - Public API

- (void)attachToContainerView:(UIView *)containerView bottomInset:(CGFloat)bottomInset {
    void (^work)(void) = ^{
        if (self.captionView.superview != containerView) {
            [self.captionView removeFromSuperview];
            [containerView addSubview:self.captionView];
            [NSLayoutConstraint activateConstraints:@[
                [self.captionView.topAnchor constraintEqualToAnchor:containerView.topAnchor],
                [self.captionView.bottomAnchor constraintEqualToAnchor:containerView.bottomAnchor],
                [self.captionView.leadingAnchor constraintEqualToAnchor:containerView.leadingAnchor],
                [self.captionView.trailingAnchor constraintEqualToAnchor:containerView.trailingAnchor],
            ]];
        }
        [containerView bringSubviewToFront:self.captionView];
        self.captionView.bottomInset = bottomInset;
    };
    if ([NSThread isMainThread]) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

- (void)updateBottomInset:(CGFloat)bottomInset {
    if ([NSThread isMainThread]) _captionView.bottomInset = bottomInset;
    else dispatch_async(dispatch_get_main_queue(), ^{ self.captionView.bottomInset = bottomInset; });
}

- (void)activateMediaID:(NSString *)mediaID
        dashManifestXML:(nullable NSString *)dashXML
            fallbackURL:(nullable NSURL *)url
    currentTimeProvider:(NSTimeInterval (^)(void))timeProvider {
    if (mediaID.length == 0 || !timeProvider) {
        [self deactivateCurrentMedia];
        return;
    }

    NSString *mediaCopy = [mediaID copy];
    NSString *xmlCopy = [dashXML copy];
    NSTimeInterval (^providerCopy)(void) = [timeProvider copy];

    void (^work)(void) = ^{
        [self cancelInFlightOperations];
        self.activeMediaID = mediaCopy;
        uint64_t generation = [self.syncController beginSession];

        if (![IGRSUBConfig sharedConfig].autoTranslateEnabled ||
            [self.hiddenMediaIDs containsObject:mediaCopy] ||
            [IGRSUBConfig sharedConfig].apiKeys.count == 0) {
            [self.captionView hideAnimated:NO];
            return;
        }

        // 0 ms fast path: RAM or DiskCache hit (zero debounce!).
        IGRSUBTranslationResult *cached = [self.geminiClient cachedResultForMediaID:mediaCopy];
        if (cached) {
            [[IGRSUBLogger sharedLogger] logStage:@"ACTIVATE" message:[NSString stringWithFormat:@"cache_hit media=%@ gen=%llu", mediaCopy, (unsigned long long)generation]];
            [self applyFinalResult:cached generation:generation timeProvider:providerCopy];
            return;
        }

        [self.captionView showLoadingIndicator];

        NSTimeInterval debounce = [IGRSUBConfig sharedConfig].scrollDebounceSeconds;
        __weak typeof(self) weakSelf = self;
        dispatch_block_t startWork = dispatch_block_create(0, ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || generation != strongSelf.syncController.generationToken) {
                return;
            }
            strongSelf.pendingDebounceBlock = nil;
            [strongSelf startExtractionAndStreamForMediaID:mediaCopy
                                                   dashXML:xmlCopy
                                               fallbackURL:url
                                                generation:generation
                                              timeProvider:providerCopy];
        });

        self.pendingDebounceBlock = startWork;
        if (debounce <= 0.01) {
            startWork();
        } else {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(debounce * NSEC_PER_SEC)),
                           dispatch_get_main_queue(),
                           startWork);
        }
    };

    if ([NSThread isMainThread]) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

- (void)prefetchMediaID:(NSString *)mediaID
        dashManifestXML:(nullable NSString *)dashXML
            fallbackURL:(nullable NSURL *)url {
    if (mediaID.length == 0 ||
        ![IGRSUBConfig sharedConfig].autoTranslateEnabled ||
        ![IGRSUBConfig sharedConfig].prefetchEnabled ||
        [IGRSUBConfig sharedConfig].apiKeys.count == 0 ||
        [self.geminiClient hasCachedResultForMediaID:mediaID]) {
        return;
    }

    NSString *mediaCopy = [mediaID copy];
    NSString *xmlCopy = [dashXML copy];

    void (^work)(void) = ^{
        if ([mediaCopy isEqualToString:self.activeMediaID] ||
            [mediaCopy isEqualToString:self.prefetchMediaID]) {
            return;
        }
        [self cancelPrefetchOperations];
        self.prefetchMediaID = mediaCopy;
        [[IGRSUBLogger sharedLogger] logStage:@"PREFETCH" message:[NSString stringWithFormat:@"warm media=%@", mediaCopy]];

        __weak typeof(self) weakSelf = self;
        self.prefetchExtraction = [self.mediaExtractor extractAudioWithDASHManifestXML:xmlCopy
                                                                           fallbackURL:url
                                                                            completion:^(IGRSUBExtractedAudio * _Nullable audio, NSError * _Nullable err) {
            (void)err;
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf || ![mediaCopy isEqualToString:strongSelf.prefetchMediaID]) {
                    return;
                }
                strongSelf.prefetchExtraction = nil;
                if (!audio || audio.data.length == 0) {
                    strongSelf.prefetchMediaID = nil;
                    return;
                }
                strongSelf.prefetchTranslation = [strongSelf.geminiClient streamTranslateAudioData:audio.data
                                                                                          mimeType:audio.mimeType
                                                                                           mediaID:mediaCopy
                                                                                     onPartialCues:nil
                                                                                        completion:^(IGRSUBTranslationResult * _Nullable result, NSError * _Nullable apiErr) {
                    (void)result;
                    (void)apiErr;
                    __strong typeof(weakSelf) innerSelf = weakSelf;
                    if (innerSelf && [mediaCopy isEqualToString:innerSelf.prefetchMediaID]) {
                        innerSelf.prefetchTranslation = nil;
                        innerSelf.prefetchMediaID = nil;
                    }
                }];
            });
        }];
    };

    if ([NSThread isMainThread]) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

- (void)deactivateCurrentMedia {
    void (^work)(void) = ^{
        [self cancelInFlightOperations];
        self.activeMediaID = nil;
        [self.syncController stopAndReset];
        [self.captionView hideAnimated:NO];
    };
    if ([NSThread isMainThread]) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

- (void)presentSettingsFromViewController:(UIViewController *)vc {
    void (^work)(void) = ^{
        IGRSUBSettingsViewController *settingsVC = [[IGRSUBSettingsViewController alloc] initWithGeminiClient:self.geminiClient];
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:settingsVC];
        nav.navigationBar.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;
        nav.modalPresentationStyle = UIModalPresentationPageSheet;
        if (@available(iOS 15.0, *)) {
            UISheetPresentationController *sheet = nav.sheetPresentationController;
            if (sheet) {
                sheet.detents = @[UISheetPresentationControllerDetent.largeDetent];
                sheet.prefersGrabberVisible = YES;
            }
        }
        [vc presentViewController:nav animated:YES completion:nil];
    };
    if ([NSThread isMainThread]) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

#pragma mark - Extraction & Progressive Streaming

- (void)startExtractionAndStreamForMediaID:(NSString *)mediaCopy
                                   dashXML:(nullable NSString *)xmlCopy
                               fallbackURL:(nullable NSURL *)url
                                generation:(uint64_t)generation
                              timeProvider:(NSTimeInterval (^)(void))providerCopy {
    [[IGRSUBLogger sharedLogger] logStage:@"ACTIVATE" message:[NSString stringWithFormat:@"settled media=%@ gen=%llu", mediaCopy, (unsigned long long)generation]];

    __weak typeof(self) weakSelf = self;
    self.activeExtraction = [self.mediaExtractor extractAudioWithDASHManifestXML:xmlCopy
                                                                     fallbackURL:url
                                                                      completion:^(IGRSUBExtractedAudio * _Nullable audio, NSError * _Nullable extractError) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || generation != strongSelf.syncController.generationToken) {
                return;
            }
            strongSelf.activeExtraction = nil;

            if (!audio || audio.data.length == 0) {
                [[IGRSUBLogger sharedLogger] logStage:@"AUDIO" message:[NSString stringWithFormat:@"failed err=%@", extractError.localizedDescription ?: @"unknown"]];
                [strongSelf.captionView hideAnimated:YES];
                return;
            }

            __block BOOL startedSync = NO;
            strongSelf.activeTranslation = [strongSelf.geminiClient streamTranslateAudioData:audio.data
                                                                                    mimeType:audio.mimeType
                                                                                     mediaID:mediaCopy
                                                                               onPartialCues:^(NSArray<IGRSUBCue *> *partialCues, NSInteger ttfcMs) {
                __strong typeof(weakSelf) innerSelf = weakSelf;
                if (!innerSelf || generation != innerSelf.syncController.generationToken || partialCues.count == 0) {
                    return;
                }
                if (!startedSync) {
                    startedSync = YES;
                    [[IGRSUBLogger sharedLogger] logStage:@"STREAM" message:[NSString stringWithFormat:@"TTFC=%ldms cues=%lu", (long)ttfcMs, (unsigned long)partialCues.count]];
                    [innerSelf.syncController startSyncingCues:partialCues generation:generation timeProvider:providerCopy];
                } else {
                    [innerSelf.syncController updateCues:partialCues generation:generation];
                }
            } completion:^(IGRSUBTranslationResult * _Nullable result, NSError * _Nullable apiError) {
                __strong typeof(weakSelf) innerSelf = weakSelf;
                if (!innerSelf || generation != innerSelf.syncController.generationToken) {
                    return;
                }
                innerSelf.activeTranslation = nil;

                if (!result || apiError) {
                    if (!startedSync) {
                        [innerSelf.captionView hideAnimated:YES];
                    }
                    return;
                }

                if (result.skipReason != IGRSUBSkipReasonNone || result.cues.count == 0) {
                    [innerSelf.syncController stopAndReset];
                    [innerSelf.captionView hideAnimated:YES];
                    return;
                }

                if (!startedSync) {
                    [innerSelf.syncController startSyncingCues:result.cues generation:generation timeProvider:providerCopy];
                } else {
                    [innerSelf.syncController updateCues:result.cues generation:generation];
                }
            }];
        });
    }];
}

- (void)applyFinalResult:(IGRSUBTranslationResult *)result
              generation:(uint64_t)generation
            timeProvider:(NSTimeInterval (^)(void))timeProvider {
    if (generation != _syncController.generationToken) return;
    if (result.skipReason != IGRSUBSkipReasonNone || result.cues.count == 0) {
        [_syncController stopAndReset];
        [_captionView hideAnimated:YES];
        return;
    }
    [_syncController startSyncingCues:result.cues generation:generation timeProvider:timeProvider];
}

- (void)cancelInFlightOperations {
    if (_pendingDebounceBlock) {
        dispatch_block_cancel(_pendingDebounceBlock);
        _pendingDebounceBlock = nil;
    }
    [_activeExtraction cancel];
    _activeExtraction = nil;
    [_activeTranslation cancel];
    _activeTranslation = nil;
}

- (void)cancelPrefetchOperations {
    [_prefetchExtraction cancel];
    _prefetchExtraction = nil;
    [_prefetchTranslation cancel];
    _prefetchTranslation = nil;
    _prefetchMediaID = nil;
}

- (void)handleConfigDidChange:(NSNotification *)note {
    (void)note;
    if (![IGRSUBConfig sharedConfig].autoTranslateEnabled) {
        [self cancelInFlightOperations];
        [self cancelPrefetchOperations];
        [_syncController stopAndReset];
        [_captionView hideAnimated:YES];
    }
}

- (nullable UIViewController *)nearestViewControllerForView:(UIView *)view {
    UIResponder *responder = view;
    while (responder) {
        if ([responder isKindOfClass:[UIViewController class]]) return (UIViewController *)responder;
        responder = responder.nextResponder;
    }
    return nil;
}

#pragma mark - IGRSUBCaptionViewDelegate

- (void)captionViewDidRequestHideForCurrentMedia:(IGRSUBCaptionView *)captionView {
    (void)captionView;
    if (_activeMediaID.length > 0) [_hiddenMediaIDs addObject:_activeMediaID];
    [self cancelInFlightOperations];
    [_syncController stopAndReset];
    [_captionView hideAnimated:YES];
}

- (void)captionViewDidRequestToggleAutoTranslate:(IGRSUBCaptionView *)captionView {
    (void)captionView;
    [IGRSUBConfig sharedConfig].autoTranslateEnabled = ![IGRSUBConfig sharedConfig].autoTranslateEnabled;
}

- (void)captionViewDidRequestOpenSettings:(IGRSUBCaptionView *)captionView {
    UIViewController *host = [self hostViewControllerForCaptionView:captionView];
    if (host) [self presentSettingsFromViewController:host];
}

- (nullable UIViewController *)hostViewControllerForCaptionView:(IGRSUBCaptionView *)captionView {
    return [self nearestViewControllerForView:captionView];
}

@end
