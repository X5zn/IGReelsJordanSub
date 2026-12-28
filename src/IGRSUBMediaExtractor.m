#import "IGRSUBMediaExtractor.h"
#import "IGRSUBLogger.h"
#import <AVFoundation/AVFoundation.h>
#import <os/lock.h>

NSString * const IGRSUBMediaExtractorErrorDomain = @"com.igreelsjordansub.mediaExtractor";
const NSUInteger IGRSUBMaxAudioBytes = 6 * 1024 * 1024;
const NSTimeInterval IGRSUBMaxAudioDurationSeconds = 90.0;
static const NSTimeInterval kIGRSUBDownloadTimeoutSeconds = 20.0;
static const NSTimeInterval kIGRSUBExportTimeoutSeconds = 30.0;
static const NSInteger kIGRSUBPreferredMinAudioBandwidth = 24000;

@implementation IGRSUBExtractedAudio

- (instancetype)initWithData:(NSData *)data
                    mimeType:(NSString *)mimeType
                  sourceTier:(NSString *)sourceTier {
    self = [super init];
    if (self) {
        _data = data;
        _mimeType = [mimeType copy];
        _sourceTier = [sourceTier copy];
    }
    return self;
}

@end

#pragma mark - Thread-Safe Once Guard

@interface IGRSUBOnceGuard : NSObject
- (BOOL)tryEnter;
@end

@implementation IGRSUBOnceGuard {
    os_unfair_lock _lock;
    BOOL _entered;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
    }
    return self;
}

- (BOOL)tryEnter {
    os_unfair_lock_lock(&_lock);
    BOOL first = !_entered;
    if (first) {
        _entered = YES;
    }
    os_unfair_lock_unlock(&_lock);
    return first;
}

@end

#pragma mark - Cancellation Token

@interface IGRSUBExtractionToken : NSObject <IGRSUBCancellable>
- (void)attachSession:(nullable NSURLSession *)session;
- (void)attachExportSession:(nullable AVAssetExportSession *)exportSession tempURL:(nullable NSURL *)tempURL;
- (void)clearActiveResources;
@end

@implementation IGRSUBExtractionToken {
    os_unfair_lock _lock;
    BOOL _cancelled;
    NSURLSession *_session;
    AVAssetExportSession *_exportSession;
    NSURL *_tempURL;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
    }
    return self;
}

- (BOOL)isCancelled {
    os_unfair_lock_lock(&_lock);
    BOOL value = _cancelled;
    os_unfair_lock_unlock(&_lock);
    return value;
}

- (void)attachSession:(nullable NSURLSession *)session {
    BOOL shouldCancel = NO;
    os_unfair_lock_lock(&_lock);
    if (_cancelled) {
        shouldCancel = YES;
    } else {
        _session = session;
    }
    os_unfair_lock_unlock(&_lock);
    if (shouldCancel) {
        [session invalidateAndCancel];
    }
}

- (void)attachExportSession:(nullable AVAssetExportSession *)exportSession tempURL:(nullable NSURL *)tempURL {
    BOOL shouldCancel = NO;
    os_unfair_lock_lock(&_lock);
    if (_cancelled) {
        shouldCancel = YES;
    } else {
        _exportSession = exportSession;
        _tempURL = tempURL;
    }
    os_unfair_lock_unlock(&_lock);
    if (shouldCancel) {
        [exportSession cancelExport];
        if (tempURL) {
            [[NSFileManager defaultManager] removeItemAtURL:tempURL error:nil];
        }
    }
}

- (void)clearActiveResources {
    os_unfair_lock_lock(&_lock);
    _session = nil;
    _exportSession = nil;
    _tempURL = nil;
    os_unfair_lock_unlock(&_lock);
}

- (void)cancel {
    NSURLSession *session = nil;
    AVAssetExportSession *exportSession = nil;
    NSURL *tempURL = nil;

    os_unfair_lock_lock(&_lock);
    if (!_cancelled) {
        _cancelled = YES;
        session = _session;
        exportSession = _exportSession;
        tempURL = _tempURL;
        _session = nil;
        _exportSession = nil;
        _tempURL = nil;
    }
    os_unfair_lock_unlock(&_lock);

    [session invalidateAndCancel];
    [exportSession cancelExport];
    if (tempURL) {
        [[NSFileManager defaultManager] removeItemAtURL:tempURL error:nil];
    }
}

@end

#pragma mark - DASH XML Audio Parser

@interface IGRSUBDASHAudioCandidate : NSObject
@property (nonatomic, strong) NSURL *url;
@property (nonatomic, assign) NSInteger bandwidth;
@property (nonatomic, copy) NSString *mimeType;
@end

@implementation IGRSUBDASHAudioCandidate
@end

@interface IGRSUBDASHManifestParser : NSObject <NSXMLParserDelegate>
@property (nonatomic, strong, readonly) NSMutableArray<IGRSUBDASHAudioCandidate *> *candidates;
@end

@implementation IGRSUBDASHManifestParser {
    BOOL _inPeriod;
    BOOL _inAdaptationSet;
    BOOL _isAudioAdaptationSet;
    BOOL _inRepresentation;
    BOOL _isAudioRepresentation;
    BOOL _inBaseURL;

    NSURL *_mpdBaseURL;
    NSURL *_periodBaseURL;
    NSURL *_adaptationSetBaseURL;
    NSString *_adaptationSetMimeType;
    NSString *_currentRepMimeType;
    NSInteger _currentRepBandwidth;
    NSMutableString *_baseURLBuffer;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _candidates = [NSMutableArray array];
    }
    return self;
}

+ (BOOL)isAllowedHTTPURL:(nullable NSURL *)url {
    if (!url || url.host.length == 0) {
        return NO;
    }
    NSString *scheme = url.scheme.lowercaseString;
    return [scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"];
}

- (void)parser:(NSXMLParser *)parser
didStartElement:(NSString *)elementName
  namespaceURI:(nullable NSString *)namespaceURI
 qualifiedName:(nullable NSString *)qName
    attributes:(NSDictionary<NSString *, NSString *> *)attributeDict {
    (void)parser;
    (void)namespaceURI;
    (void)qName;

    if ([elementName isEqualToString:@"Period"]) {
        _inPeriod = YES;
        _periodBaseURL = nil;
    } else if ([elementName isEqualToString:@"AdaptationSet"]) {
        _inAdaptationSet = YES;
        _adaptationSetBaseURL = nil;
        NSString *contentType = attributeDict[@"contentType"].lowercaseString;
        NSString *mimeType = attributeDict[@"mimeType"].lowercaseString;
        _adaptationSetMimeType = mimeType;
        _isAudioAdaptationSet = [contentType isEqualToString:@"audio"] ||
                                [mimeType hasPrefix:@"audio/"];
    } else if ([elementName isEqualToString:@"Representation"] && _inAdaptationSet) {
        _inRepresentation = YES;
        NSString *mimeType = attributeDict[@"mimeType"].lowercaseString;
        NSString *codecs = attributeDict[@"codecs"].lowercaseString;
        _currentRepMimeType = (mimeType.length > 0) ? mimeType : _adaptationSetMimeType;
        _currentRepBandwidth = [attributeDict[@"bandwidth"] integerValue];
        _isAudioRepresentation = _isAudioAdaptationSet ||
                                 [mimeType hasPrefix:@"audio/"] ||
                                 [codecs hasPrefix:@"mp4a"];
    } else if ([elementName isEqualToString:@"BaseURL"]) {
        _inBaseURL = YES;
        _baseURLBuffer = [NSMutableString string];
    }
}

- (void)parser:(NSXMLParser *)parser foundCharacters:(NSString *)string {
    (void)parser;
    if (_inBaseURL && _baseURLBuffer && string.length > 0) {
        [_baseURLBuffer appendString:string];
    }
}

- (void)parser:(NSXMLParser *)parser
 didEndElement:(NSString *)elementName
  namespaceURI:(nullable NSString *)namespaceURI
 qualifiedName:(nullable NSString *)qName {
    (void)parser;
    (void)namespaceURI;
    (void)qName;

    if ([elementName isEqualToString:@"BaseURL"]) {
        NSString *raw = [_baseURLBuffer stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        _inBaseURL = NO;
        _baseURLBuffer = nil;

        if (raw.length > 0) {
            NSURL *parentBase = _adaptationSetBaseURL ?: _periodBaseURL ?: _mpdBaseURL;
            NSURL *resolved = parentBase ? [NSURL URLWithString:raw relativeToURL:parentBase].absoluteURL : [NSURL URLWithString:raw];
            if ([IGRSUBDASHManifestParser isAllowedHTTPURL:resolved]) {
                if (_inRepresentation) {
                    if (_isAudioRepresentation) {
                        IGRSUBDASHAudioCandidate *candidate = [[IGRSUBDASHAudioCandidate alloc] init];
                        candidate.url = resolved;
                        candidate.bandwidth = _currentRepBandwidth;
                        candidate.mimeType = (_currentRepMimeType.length > 0) ? _currentRepMimeType : @"audio/mp4";
                        [_candidates addObject:candidate];
                    }
                } else if (_inAdaptationSet) {
                    _adaptationSetBaseURL = resolved;
                } else if (_inPeriod) {
                    _periodBaseURL = resolved;
                } else {
                    _mpdBaseURL = resolved;
                }
            }
        }
    } else if ([elementName isEqualToString:@"Representation"]) {
        _inRepresentation = NO;
        _isAudioRepresentation = NO;
        _currentRepMimeType = nil;
        _currentRepBandwidth = 0;
    } else if ([elementName isEqualToString:@"AdaptationSet"]) {
        if (_isAudioAdaptationSet && _adaptationSetBaseURL && _candidates.count == 0) {
            IGRSUBDASHAudioCandidate *candidate = [[IGRSUBDASHAudioCandidate alloc] init];
            candidate.url = _adaptationSetBaseURL;
            candidate.bandwidth = 0;
            candidate.mimeType = (_adaptationSetMimeType.length > 0) ? _adaptationSetMimeType : @"audio/mp4";
            [_candidates addObject:candidate];
        }
        _inAdaptationSet = NO;
        _isAudioAdaptationSet = NO;
        _adaptationSetBaseURL = nil;
        _adaptationSetMimeType = nil;
    } else if ([elementName isEqualToString:@"Period"]) {
        _inPeriod = NO;
        _periodBaseURL = nil;
    }
}

@end

#pragma mark - Bounded Streaming HTTP Downloader

@interface IGRSUBBoundedAudioDownloader : NSObject <NSURLSessionDataDelegate>
- (instancetype)initWithURL:(NSURL *)url
                   maxBytes:(NSUInteger)maxBytes
                      token:(IGRSUBExtractionToken *)token
                 completion:(void (^)(NSData * _Nullable data, NSError * _Nullable error))completion;
- (void)start;
@end

@implementation IGRSUBBoundedAudioDownloader {
    NSURL *_url;
    NSUInteger _maxBytes;
    IGRSUBExtractionToken *_token;
    void (^_completion)(NSData * _Nullable, NSError * _Nullable);
    NSMutableData *_receivedData;
    NSURLSession *_session;
    os_unfair_lock _stateLock;
    BOOL _finished;
}

- (instancetype)initWithURL:(NSURL *)url
                   maxBytes:(NSUInteger)maxBytes
                      token:(IGRSUBExtractionToken *)token
                 completion:(void (^)(NSData * _Nullable, NSError * _Nullable))completion {
    self = [super init];
    if (self) {
        _url = url;
        _maxBytes = maxBytes;
        _token = token;
        _completion = [completion copy];
        _receivedData = [NSMutableData data];
        _stateLock = OS_UNFAIR_LOCK_INIT;
    }
    return self;
}

- (void)finishWithData:(nullable NSData *)data error:(nullable NSError *)error invalidate:(BOOL)invalidate {
    void (^callback)(NSData * _Nullable, NSError * _Nullable) = nil;
    NSURLSession *sessionToFinish = nil;

    os_unfair_lock_lock(&_stateLock);
    if (!_finished) {
        _finished = YES;
        callback = _completion;
        _completion = nil;
        sessionToFinish = _session;
        _session = nil;
    }
    os_unfair_lock_unlock(&_stateLock);

    if (!callback) {
        return;
    }

    [_token clearActiveResources];
    if (invalidate) {
        [sessionToFinish invalidateAndCancel];
    } else {
        [sessionToFinish finishTasksAndInvalidate];
    }
    callback(data, error);
}

- (void)start {
    if (_token.isCancelled) {
        NSError *err = [NSError errorWithDomain:IGRSUBMediaExtractorErrorDomain
                                           code:IGRSUBMediaExtractorErrorCancelled
                                       userInfo:@{NSLocalizedDescriptionKey: @"Audio download cancelled"}];
        [self finishWithData:nil error:err invalidate:YES];
        return;
    }

    NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.timeoutIntervalForRequest = kIGRSUBDownloadTimeoutSeconds;
    config.timeoutIntervalForResource = kIGRSUBDownloadTimeoutSeconds + 3.0;
    config.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;

    NSOperationQueue *delegateQueue = [[NSOperationQueue alloc] init];
    delegateQueue.maxConcurrentOperationCount = 1;
    delegateQueue.qualityOfService = NSQualityOfServiceUserInitiated;

    NSURLSession *session = [NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:delegateQueue];
    os_unfair_lock_lock(&_stateLock);
    _session = session;
    os_unfair_lock_unlock(&_stateLock);

    [_token attachSession:session];

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:_url];
    request.HTTPMethod = @"GET";
    [request setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];

    NSURLSessionDataTask *task = [session dataTaskWithRequest:request];
    [task resume];
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    (void)session;
    (void)dataTask;

    if (_token.isCancelled) {
        completionHandler(NSURLSessionResponseCancel);
        return;
    }

    if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
        NSInteger statusCode = ((NSHTTPURLResponse *)response).statusCode;
        if (statusCode < 200 || statusCode >= 300) {
            completionHandler(NSURLSessionResponseCancel);
            NSError *err = [NSError errorWithDomain:IGRSUBMediaExtractorErrorDomain
                                               code:IGRSUBMediaExtractorErrorDownloadFailed
                                           userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"HTTP %ld", (long)statusCode]}];
            [self finishWithData:nil error:err invalidate:YES];
            return;
        }
    }

    long long expected = response.expectedContentLength;
    if (expected > (long long)_maxBytes) {
        completionHandler(NSURLSessionResponseCancel);
        NSError *err = [NSError errorWithDomain:IGRSUBMediaExtractorErrorDomain
                                           code:IGRSUBMediaExtractorErrorAudioTooLarge
                                       userInfo:@{NSLocalizedDescriptionKey: @"DASH audio exceeds 6 MB cap"}];
        [self finishWithData:nil error:err invalidate:YES];
        return;
    }

    completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveData:(NSData *)data {
    (void)session;
    (void)dataTask;

    if (_token.isCancelled) {
        return;
    }

    if (_receivedData.length + data.length > _maxBytes) {
        NSError *err = [NSError errorWithDomain:IGRSUBMediaExtractorErrorDomain
                                           code:IGRSUBMediaExtractorErrorAudioTooLarge
                                       userInfo:@{NSLocalizedDescriptionKey: @"Streamed audio exceeded 6 MB cap"}];
        [self finishWithData:nil error:err invalidate:YES];
        return;
    }

    [_receivedData appendData:data];
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(nullable NSError *)error {
    (void)session;
    (void)task;

    if (error) {
        NSInteger code = (_token.isCancelled || error.code == NSURLErrorCancelled)
            ? IGRSUBMediaExtractorErrorCancelled
            : IGRSUBMediaExtractorErrorDownloadFailed;
        NSError *wrapped = [NSError errorWithDomain:IGRSUBMediaExtractorErrorDomain
                                               code:code
                                           userInfo:@{NSLocalizedDescriptionKey: error.localizedDescription ?: @"Download failed"}];
        [self finishWithData:nil error:wrapped invalidate:YES];
        return;
    }

    if (_receivedData.length == 0) {
        NSError *emptyErr = [NSError errorWithDomain:IGRSUBMediaExtractorErrorDomain
                                                code:IGRSUBMediaExtractorErrorDownloadFailed
                                            userInfo:@{NSLocalizedDescriptionKey: @"Received empty audio payload"}];
        [self finishWithData:nil error:emptyErr invalidate:YES];
        return;
    }

    NSData *payload = [_receivedData copy];
    [self finishWithData:payload error:nil invalidate:NO];
}

@end

#pragma mark - IGRSUBMediaExtractor

@implementation IGRSUBMediaExtractor {
    dispatch_queue_t _workQueue;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _workQueue = dispatch_queue_create("com.igreelsjordansub.mediaExtractor", DISPATCH_QUEUE_CONCURRENT);
    }
    return self;
}

+ (nullable NSURL *)extractAudioURLFromDASHManifestXML:(nullable NSString *)xmlString {
    if (xmlString.length == 0) {
        return nil;
    }

    NSData *xmlData = [xmlString dataUsingEncoding:NSUTF8StringEncoding];
    if (xmlData.length == 0) {
        return nil;
    }

    NSXMLParser *parser = [[NSXMLParser alloc] initWithData:xmlData];
    parser.shouldProcessNamespaces = YES;
    parser.shouldReportNamespacePrefixes = NO;
    parser.shouldResolveExternalEntities = NO;

    IGRSUBDASHManifestParser *delegate = [[IGRSUBDASHManifestParser alloc] init];
    parser.delegate = delegate;

    if (![parser parse] || delegate.candidates.count == 0) {
        return nil;
    }

    // Prefer the lowest bitrate >= 24 kbps to keep payload tiny and Gemini latency minimal.
    NSArray<IGRSUBDASHAudioCandidate *> *sorted = [delegate.candidates sortedArrayUsingComparator:^NSComparisonResult(IGRSUBDASHAudioCandidate *a, IGRSUBDASHAudioCandidate *b) {
        if (a.bandwidth == b.bandwidth) {
            return NSOrderedSame;
        }
        return (a.bandwidth < b.bandwidth) ? NSOrderedAscending : NSOrderedDescending;
    }];

    for (IGRSUBDASHAudioCandidate *candidate in sorted) {
        if (candidate.bandwidth >= kIGRSUBPreferredMinAudioBandwidth) {
            return candidate.url;
        }
    }
    return sorted.firstObject.url;
}

- (id<IGRSUBCancellable>)extractAudioWithDASHManifestXML:(nullable NSString *)dashXML
                                             fallbackURL:(nullable NSURL *)fallbackURL
                                              completion:(void (^)(IGRSUBExtractedAudio * _Nullable audio, NSError * _Nullable error))completion {
    IGRSUBExtractionToken *token = [[IGRSUBExtractionToken alloc] init];
    void (^safeCompletion)(IGRSUBExtractedAudio * _Nullable, NSError * _Nullable) = [completion copy];

    dispatch_queue_t workQueue = _workQueue;
    IGRSUBOnceGuard *onceGuard = [[IGRSUBOnceGuard alloc] init];

    void (^finishOnce)(IGRSUBExtractedAudio * _Nullable, NSError * _Nullable) = ^(IGRSUBExtractedAudio * _Nullable audio, NSError * _Nullable error) {
        if ([onceGuard tryEnter] && safeCompletion) {
            dispatch_async(workQueue, ^{
                safeCompletion(audio, error);
            });
        }
    };

    __weak typeof(self) weakSelf = self;
    dispatch_async(workQueue, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || token.isCancelled) {
            NSError *err = [NSError errorWithDomain:IGRSUBMediaExtractorErrorDomain
                                               code:IGRSUBMediaExtractorErrorCancelled
                                           userInfo:@{NSLocalizedDescriptionKey: @"Extraction cancelled"}];
            finishOnce(nil, err);
            return;
        }

        NSURL *dashAudioURL = [IGRSUBMediaExtractor extractAudioURLFromDASHManifestXML:dashXML];
        if (dashAudioURL) {
            [[IGRSUBLogger sharedLogger] logStage:@"AUDIO" message:@"tier=dash_audio starting bounded fetch"];
            IGRSUBBoundedAudioDownloader *downloader =
                [[IGRSUBBoundedAudioDownloader alloc] initWithURL:dashAudioURL
                                                         maxBytes:IGRSUBMaxAudioBytes
                                                            token:token
                                                       completion:^(NSData * _Nullable data, NSError * _Nullable error) {
                    if (data && data.length > 0) {
                        [[IGRSUBLogger sharedLogger] logStage:@"AUDIO" message:[NSString stringWithFormat:@"tier=dash_audio bytes=%luKB", (unsigned long)(data.length / 1024)]];
                        IGRSUBExtractedAudio *result = [[IGRSUBExtractedAudio alloc] initWithData:data
                                                                                         mimeType:@"audio/mp4"
                                                                                       sourceTier:@"dash_audio"];
                        finishOnce(result, nil);
                        return;
                    }

                    if (token.isCancelled) {
                        finishOnce(nil, error);
                        return;
                    }

                    if (fallbackURL) {
                        [[IGRSUBLogger sharedLogger] logStage:@"AUDIO" message:@"tier=dash_audio failed, switching to av_export_m4a"];
                        [strongSelf exportAudioFromURL:fallbackURL token:token completion:finishOnce];
                    } else {
                        finishOnce(nil, error);
                    }
                }];
            [downloader start];
            return;
        }

        if (fallbackURL) {
            [[IGRSUBLogger sharedLogger] logStage:@"AUDIO" message:@"tier=av_export_m4a starting fallback export"];
            [strongSelf exportAudioFromURL:fallbackURL token:token completion:finishOnce];
            return;
        }

        NSError *noSrc = [NSError errorWithDomain:IGRSUBMediaExtractorErrorDomain
                                             code:IGRSUBMediaExtractorErrorNoSource
                                         userInfo:@{NSLocalizedDescriptionKey: @"No DASH audio track or fallback URL provided"}];
        finishOnce(nil, noSrc);
    });

    return token;
}

- (void)exportAudioFromURL:(NSURL *)url
                     token:(IGRSUBExtractionToken *)token
                completion:(void (^)(IGRSUBExtractedAudio * _Nullable audio, NSError * _Nullable error))completion {
    if (token.isCancelled) {
        NSError *err = [NSError errorWithDomain:IGRSUBMediaExtractorErrorDomain
                                           code:IGRSUBMediaExtractorErrorCancelled
                                       userInfo:@{NSLocalizedDescriptionKey: @"Audio export cancelled"}];
        completion(nil, err);
        return;
    }

    NSString *scheme = url.scheme.lowercaseString;
    BOOL isAllowed = [scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"] || url.isFileURL;
    if (!isAllowed) {
        NSError *err = [NSError errorWithDomain:IGRSUBMediaExtractorErrorDomain
                                           code:IGRSUBMediaExtractorErrorExportFailed
                                       userInfo:@{NSLocalizedDescriptionKey: @"Unsupported fallback URL scheme"}];
        completion(nil, err);
        return;
    }

    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @NO}];
    AVAssetExportSession *exportSession = [[AVAssetExportSession alloc] initWithAsset:asset presetName:AVAssetExportPresetAppleM4A];
    if (!exportSession) {
        NSError *err = [NSError errorWithDomain:IGRSUBMediaExtractorErrorDomain
                                           code:IGRSUBMediaExtractorErrorExportFailed
                                       userInfo:@{NSLocalizedDescriptionKey: @"Unable to initialize AVAssetExportSession"}];
        completion(nil, err);
        return;
    }

    NSString *fileName = [NSString stringWithFormat:@"igsub_%@.m4a", NSUUID.UUID.UUIDString];
    NSURL *outputURL = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:fileName]];
    [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];

    exportSession.outputURL = outputURL;
    exportSession.outputFileType = AVFileTypeAppleM4A;
    exportSession.shouldOptimizeForNetworkUse = NO;
    exportSession.timeRange = CMTimeRangeMake(kCMTimeZero, CMTimeMakeWithSeconds(IGRSUBMaxAudioDurationSeconds, 600));

    [token attachExportSession:exportSession tempURL:outputURL];

    dispatch_source_t timeoutTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _workQueue);
    dispatch_source_set_timer(timeoutTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kIGRSUBExportTimeoutSeconds * NSEC_PER_SEC)),
                              DISPATCH_TIME_FOREVER,
                              (uint64_t)(0.25 * NSEC_PER_SEC));

    IGRSUBOnceGuard *settleGuard = [[IGRSUBOnceGuard alloc] init];
    void (^settle)(IGRSUBExtractedAudio * _Nullable, NSError * _Nullable) = ^(IGRSUBExtractedAudio * _Nullable audio, NSError * _Nullable error) {
        if (![settleGuard tryEnter]) {
            return;
        }
        dispatch_source_cancel(timeoutTimer);
        [token clearActiveResources];
        [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];
        completion(audio, error);
    };

    dispatch_source_set_event_handler(timeoutTimer, ^{
        [exportSession cancelExport];
        NSError *timeoutErr = [NSError errorWithDomain:IGRSUBMediaExtractorErrorDomain
                                                  code:IGRSUBMediaExtractorErrorTimeout
                                              userInfo:@{NSLocalizedDescriptionKey: @"Audio export timed out"}];
        settle(nil, timeoutErr);
    });
    dispatch_resume(timeoutTimer);

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [exportSession exportAsynchronouslyWithCompletionHandler:^{
        if (token.isCancelled || exportSession.status == AVAssetExportSessionStatusCancelled) {
            NSError *err = [NSError errorWithDomain:IGRSUBMediaExtractorErrorDomain
                                               code:IGRSUBMediaExtractorErrorCancelled
                                           userInfo:@{NSLocalizedDescriptionKey: @"Audio export cancelled"}];
            settle(nil, err);
            return;
        }

        if (exportSession.status != AVAssetExportSessionStatusCompleted) {
            NSError *underlying = exportSession.error;
            NSError *err = [NSError errorWithDomain:IGRSUBMediaExtractorErrorDomain
                                               code:IGRSUBMediaExtractorErrorExportFailed
                                           userInfo:@{NSLocalizedDescriptionKey: underlying.localizedDescription ?: @"M4A export failed"}];
            settle(nil, err);
            return;
        }

        NSError *readErr = nil;
        NSData *m4aData = [NSData dataWithContentsOfURL:outputURL options:NSDataReadingMappedIfSafe error:&readErr];
        if (!m4aData || m4aData.length == 0) {
            NSError *err = [NSError errorWithDomain:IGRSUBMediaExtractorErrorDomain
                                               code:IGRSUBMediaExtractorErrorExportFailed
                                           userInfo:@{NSLocalizedDescriptionKey: readErr.localizedDescription ?: @"Empty M4A export"}];
            settle(nil, err);
            return;
        }

        if (m4aData.length > IGRSUBMaxAudioBytes) {
            NSError *err = [NSError errorWithDomain:IGRSUBMediaExtractorErrorDomain
                                               code:IGRSUBMediaExtractorErrorAudioTooLarge
                                           userInfo:@{NSLocalizedDescriptionKey: @"Exported M4A exceeded 6 MB cap"}];
            settle(nil, err);
            return;
        }

        [[IGRSUBLogger sharedLogger] logStage:@"AUDIO" message:[NSString stringWithFormat:@"tier=av_export_m4a bytes=%luKB", (unsigned long)(m4aData.length / 1024)]];
        IGRSUBExtractedAudio *result = [[IGRSUBExtractedAudio alloc] initWithData:[m4aData copy]
                                                                         mimeType:@"audio/mp4"
                                                                       sourceTier:@"av_export_m4a"];
        settle(result, nil);
    }];
#pragma clang diagnostic pop
}

@end
