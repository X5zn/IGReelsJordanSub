#import "IGRSUBGeminiClient.h"
#import "IGRSUBConfig.h"
#import "IGRSUBLogger.h"
#import "IGRSUBQuotaPool.h"
#import <os/lock.h>

NSString * const IGRSUBGeminiClientErrorDomain = @"com.igreelsjordansub.geminiClient";

static NSString * const kIGRSUBAIStudioBaseURL = @"https://generativelanguage.googleapis.com/v1beta/models";
static NSString * const kIGRSUBVertexExpressBaseURL = @"https://aiplatform.googleapis.com/v1/publishers/google/models";
static NSString * const kIGRSUBDefaultModel = @"gemini-3.5-flash-lite";
static const NSUInteger kIGRSUBRAMCacheLimit = 150;
static const NSUInteger kIGRSUBDiskCacheLimit = 500;
static NSString * const kIGRSUBDiskCacheFileName = @"IGRSUBCache.json";

typedef NS_ENUM(NSInteger, IGRSUBThinkingMode) {
    IGRSUBThinkingModeLevelMinimal = 0,
    IGRSUBThinkingModeBudgetZero = 1,
    IGRSUBThinkingModeOmitted = 2
};

static NSString *IGRSUBThinkingModeName(IGRSUBThinkingMode mode) {
    switch (mode) {
        case IGRSUBThinkingModeLevelMinimal:
            return @"level_minimal";
        case IGRSUBThinkingModeBudgetZero:
            return @"budget_zero";
        case IGRSUBThinkingModeOmitted:
        default:
            return @"omitted";
    }
}

static NSString * const kIGRSUBNDJSONSystemInstruction =
    @"You are an ultra-fast subtitle translator converting spoken foreign-language "
    @"short-video audio into natural, everyday Jordanian Arabic (لهجة أردنية طبيعية "
    @"وسلسة — لهجة شبابية/بيضاء قريبة من الكلام اليومي في عمّان).\n"
    @"Output format: STRICT Newline-Delimited JSON (NDJSON). Plain text only. "
    @"NO markdown code fences, NO extra text, NO outer JSON array.\n"
    @"Line 1 MUST be the metadata header:\n"
    @"{\"meta\":true,\"detected_language\":\"Turkish\",\"skip_reason\":\"none\"}\n"
    @"Skip rules:\n"
    @"- Set skip_reason='already_arabic' ONLY if the ORIGINAL spoken audio is Arabic "
    @"(any dialect or MSA). If the audio is Turkish, English, Spanish, Japanese, Korean, etc., "
    @"skip_reason MUST be 'none' even though your subtitles are written in Arabic.\n"
    @"- Set skip_reason='no_speech' if the audio is pure music, silence, or sound effects with no speech.\n"
    @"- If skip_reason is 'already_arabic' or 'no_speech', STOP immediately after Line 1.\n"
    @"Lines 2..N (one JSON object per line, strictly ascending timestamps in seconds):\n"
    @"{\"s\":0.0,\"e\":2.5,\"t\":\"يابا، اجاني رد من رمضان، انقبلت بالمنحة\"}\n"
    @"{\"s\":3.4,\"e\":4.8,\"t\":\"كم سنة هاي المنحة؟\"}\n"
    @"Subtitle rules:\n"
    @"- Authentic Jordanian Arabic matching the speaker's tone, humor, and sarcasm. "
    @"NEVER robotic MSA and NEVER forced caricature slang.\n"
    @"- Gender & family address accuracy: match the speaker's and listener's gender and family address to the audio context (e.g., father praising his daughter -> \"كفو يا بنتي\" / \"مبروك يا بنتي\", never misgender to \"يا بوي\").\n"
    @"- Skip pure sound-effect labels like (music) or (crying).\n"
    @"- TikTok pacing: 5 to 9 words per cue, max 2 short lines, s >= 0, e > s, next.s >= prev.e.\n"
    @"- Start emitting Line 1 and Line 2 IMMEDIATELY without preamble.";

static NSString * const kIGRSUBNDJSONUserPrompt =
    @"Stream the NDJSON metadata header on line 1, then each natural Jordanian Arabic "
    @"subtitle cue on its own line immediately.";

static void IGRSUBDispatchMain(dispatch_block_t block) {
    if ([NSThread isMainThread]) block();
    else dispatch_async(dispatch_get_main_queue(), block);
}

#pragma mark - Value Objects

@implementation IGRSUBCue

- (instancetype)initWithStartTime:(NSTimeInterval)startTime
                          endTime:(NSTimeInterval)endTime
                             text:(NSString *)text {
    self = [super init];
    if (self) {
        _startTime = startTime;
        _endTime = endTime;
        _text = [text copy];
    }
    return self;
}

@end

@implementation IGRSUBTranslationResult

- (instancetype)initWithSkipReason:(IGRSUBSkipReason)skipReason
                  detectedLanguage:(NSString *)detectedLanguage
                              cues:(NSArray<IGRSUBCue *> *)cues
                         latencyMs:(NSInteger)latencyMs
                 thoughtTokenCount:(NSInteger)thoughtTokenCount
                         modelName:(NSString *)modelName {
    return [self initWithSkipReason:skipReason
                   detectedLanguage:detectedLanguage
                               cues:cues
                          latencyMs:latencyMs
                             ttfcMs:latencyMs
                  thoughtTokenCount:thoughtTokenCount
                          modelName:modelName
                       endpointUsed:@"ai_studio"];
}

- (instancetype)initWithSkipReason:(IGRSUBSkipReason)skipReason
                  detectedLanguage:(NSString *)detectedLanguage
                              cues:(NSArray<IGRSUBCue *> *)cues
                         latencyMs:(NSInteger)latencyMs
                            ttfcMs:(NSInteger)ttfcMs
                 thoughtTokenCount:(NSInteger)thoughtTokenCount
                         modelName:(NSString *)modelName
                      endpointUsed:(NSString *)endpointUsed {
    self = [super init];
    if (self) {
        _skipReason = skipReason;
        _detectedLanguage = [detectedLanguage copy];
        _cues = [cues copy];
        _latencyMs = latencyMs;
        _ttfcMs = ttfcMs;
        _thoughtTokenCount = thoughtTokenCount;
        _modelName = [modelName copy];
        _endpointUsed = [endpointUsed copy];
    }
    return self;
}

@end

#pragma mark - Persistent Atomic LRU Disk Cache

@interface IGRSUBDiskCache : NSObject
- (nullable IGRSUBTranslationResult *)objectForKey:(NSString *)key;
- (BOOL)containsKey:(NSString *)key;
- (void)setObject:(IGRSUBTranslationResult *)result forKey:(NSString *)key;
- (NSUInteger)count;
- (void)clear;
@end

@implementation IGRSUBDiskCache {
    os_unfair_lock _lock;
    dispatch_queue_t _ioQueue;
    NSURL *_fileURL;
    NSMutableDictionary<NSString *, NSDictionary *> *_entries;
    NSMutableArray<NSString *> *_order;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _ioQueue = dispatch_queue_create("com.igreelsjordansub.diskCacheIO", DISPATCH_QUEUE_SERIAL);
        _entries = [NSMutableDictionary dictionary];
        _order = [NSMutableArray array];

        NSArray<NSURL *> *urls = [[NSFileManager defaultManager] URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask];
        NSURL *cachesDir = urls.firstObject ?: [NSURL fileURLWithPath:NSTemporaryDirectory()];
        _fileURL = [cachesDir URLByAppendingPathComponent:kIGRSUBDiskCacheFileName];
        [self loadFromDisk];
    }
    return self;
}

- (void)loadFromDisk {
    NSData *data = [NSData dataWithContentsOfURL:_fileURL];
    if (data.length == 0) return;
    id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![root isKindOfClass:[NSDictionary class]]) return;
    NSArray *order = root[@"order"];
    NSDictionary *entries = root[@"entries"];
    if (![entries isKindOfClass:[NSDictionary class]]) return;

    os_unfair_lock_lock(&_lock);
    NSArray *keys = [order isKindOfClass:[NSArray class]] ? order : entries.allKeys;
    for (id k in keys) {
        if ([k isKindOfClass:[NSString class]] && [entries[k] isKindOfClass:[NSDictionary class]]) {
            _entries[k] = entries[k];
            [_order addObject:k];
        }
    }
    while (_order.count > kIGRSUBDiskCacheLimit) {
        NSString *oldest = _order.firstObject;
        [_order removeObjectAtIndex:0];
        [_entries removeObjectForKey:oldest];
    }
    os_unfair_lock_unlock(&_lock);
}

- (void)persistAsync {
    os_unfair_lock_lock(&_lock);
    NSDictionary *snapshot = @{
        @"version": @3,
        @"order": [_order copy],
        @"entries": [_entries copy]
    };
    os_unfair_lock_unlock(&_lock);

    NSURL *fileURL = _fileURL;
    dispatch_async(_ioQueue, ^{
        NSData *json = [NSJSONSerialization dataWithJSONObject:snapshot options:0 error:nil];
        if (json) {
            [json writeToURL:fileURL options:NSDataWritingAtomic error:nil];
        }
    });
}

- (BOOL)containsKey:(NSString *)key {
    if (key.length == 0) return NO;
    os_unfair_lock_lock(&_lock);
    BOOL found = (_entries[key] != nil);
    os_unfair_lock_unlock(&_lock);
    return found;
}

- (NSUInteger)count {
    os_unfair_lock_lock(&_lock);
    NSUInteger c = _entries.count;
    os_unfair_lock_unlock(&_lock);
    return c;
}

- (nullable IGRSUBTranslationResult *)objectForKey:(NSString *)key {
    if (key.length == 0) return nil;
    os_unfair_lock_lock(&_lock);
    NSDictionary *raw = _entries[key];
    if (raw) {
        [_order removeObject:key];
        [_order addObject:key];
    }
    os_unfair_lock_unlock(&_lock);
    if (!raw) return nil;

    IGRSUBSkipReason skip = (IGRSUBSkipReason)[raw[@"skip_reason"] integerValue];
    NSString *lang = [raw[@"detected_language"] isKindOfClass:[NSString class]] ? raw[@"detected_language"] : @"unknown";
    NSString *model = [raw[@"model"] isKindOfClass:[NSString class]] ? raw[@"model"] : kIGRSUBDefaultModel;
    NSMutableArray<IGRSUBCue *> *cues = [NSMutableArray array];
    NSArray *rawCues = [raw[@"cues"] isKindOfClass:[NSArray class]] ? raw[@"cues"] : @[];
    for (id item in rawCues) {
        if ([item isKindOfClass:[NSDictionary class]]) {
            NSNumber *s = item[@"s"];
            NSNumber *e = item[@"e"];
            NSString *t = item[@"t"];
            if ([s isKindOfClass:[NSNumber class]] && [e isKindOfClass:[NSNumber class]] && [t isKindOfClass:[NSString class]]) {
                [cues addObject:[[IGRSUBCue alloc] initWithStartTime:s.doubleValue endTime:e.doubleValue text:t]];
            }
        }
    }
    return [[IGRSUBTranslationResult alloc] initWithSkipReason:skip
                                              detectedLanguage:lang
                                                          cues:cues
                                                     latencyMs:0
                                                        ttfcMs:0
                                             thoughtTokenCount:0
                                                     modelName:model
                                                  endpointUsed:@"disk_cache"];
}

- (void)setObject:(IGRSUBTranslationResult *)result forKey:(NSString *)key {
    if (key.length == 0 || !result) return;
    NSMutableArray<NSDictionary *> *serializedCues = [NSMutableArray arrayWithCapacity:result.cues.count];
    for (IGRSUBCue *cue in result.cues) {
        [serializedCues addObject:@{@"s": @(cue.startTime), @"e": @(cue.endTime), @"t": cue.text}];
    }
    NSDictionary *entry = @{
        @"skip_reason": @(result.skipReason),
        @"detected_language": result.detectedLanguage ?: @"unknown",
        @"model": result.modelName ?: kIGRSUBDefaultModel,
        @"cues": serializedCues
    };

    os_unfair_lock_lock(&_lock);
    _entries[key] = entry;
    [_order removeObject:key];
    [_order addObject:key];
    while (_order.count > kIGRSUBDiskCacheLimit) {
        NSString *oldest = _order.firstObject;
        [_order removeObjectAtIndex:0];
        [_entries removeObjectForKey:oldest];
    }
    os_unfair_lock_unlock(&_lock);
    [self persistAsync];
}

- (void)clear {
    os_unfair_lock_lock(&_lock);
    [_entries removeAllObjects];
    [_order removeAllObjects];
    os_unfair_lock_unlock(&_lock);

    NSURL *fileURL = _fileURL;
    dispatch_async(_ioQueue, ^{
        [[NSFileManager defaultManager] removeItemAtURL:fileURL error:nil];
    });
}

@end

#pragma mark - Incremental NDJSON Stream Parser

@interface IGRSUBNDJSONStreamParser : NSObject
@property (nonatomic, assign, readonly) BOOL hasMeta;
@property (nonatomic, assign, readonly) IGRSUBSkipReason skipReason;
@property (nonatomic, copy, readonly) NSString *detectedLanguage;
@property (nonatomic, strong, readonly) NSMutableArray<IGRSUBCue *> *cues;
- (NSArray<IGRSUBCue *> *)feedDeltaText:(NSString *)delta didReceiveMeta:(BOOL * _Nullable)gotMeta;
- (NSArray<IGRSUBCue *> *)finishDidReceiveMeta:(BOOL * _Nullable)gotMeta;
@end

@implementation IGRSUBNDJSONStreamParser {
    NSMutableString *_lineBuffer;
    NSMutableString *_fullText;
    NSTimeInterval _previousEnd;
    BOOL _hasMeta;
    IGRSUBSkipReason _skipReason;
    NSString *_detectedLanguage;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lineBuffer = [NSMutableString string];
        _fullText = [NSMutableString string];
        _cues = [NSMutableArray array];
        _detectedLanguage = @"unknown";
        _skipReason = IGRSUBSkipReasonNone;
    }
    return self;
}

- (nullable IGRSUBCue *)sanitizeAndAppendCueDict:(NSDictionary *)obj {
    id sObj = obj[@"s"];
    id eObj = obj[@"e"];
    id tObj = obj[@"t"];
    if (![sObj isKindOfClass:[NSNumber class]] ||
        ![eObj isKindOfClass:[NSNumber class]] ||
        ![tObj isKindOfClass:[NSString class]]) {
        return nil;
    }
    double s = [sObj doubleValue];
    double e = [eObj doubleValue];
    NSString *text = [(NSString *)tObj stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!isfinite(s) || !isfinite(e) || text.length == 0) {
        return nil;
    }
    if (s < 0.0) s = 0.0;
    if (s < _previousEnd) s = _previousEnd;
    if (e <= s + 0.05) return nil;
    _previousEnd = e;
    IGRSUBCue *cue = [[IGRSUBCue alloc] initWithStartTime:s endTime:e text:text];
    [_cues addObject:cue];
    return cue;
}

- (void)applyMetaDict:(NSDictionary *)obj {
    NSString *skipStr = [obj[@"skip_reason"] isKindOfClass:[NSString class]] ? [obj[@"skip_reason"] lowercaseString] : @"none";
    if ([skipStr isEqualToString:@"already_arabic"]) {
        _skipReason = IGRSUBSkipReasonAlreadyArabic;
    } else if ([skipStr isEqualToString:@"no_speech"]) {
        _skipReason = IGRSUBSkipReasonNoSpeech;
    } else {
        _skipReason = IGRSUBSkipReasonNone;
    }
    NSString *lang = [obj[@"detected_language"] isKindOfClass:[NSString class]] ? obj[@"detected_language"] : @"unknown";
    _detectedLanguage = (lang.length > 0) ? [lang copy] : @"unknown";
    _hasMeta = YES;
}

- (nullable IGRSUBCue *)parseLine:(NSString *)rawLine didReceiveMeta:(BOOL * _Nullable)gotMeta {
    NSString *line = [rawLine stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (line.length == 0 || [line hasPrefix:@"```"] || ![line hasPrefix:@"{"]) {
        return nil;
    }
    NSData *jsonData = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (jsonData.length == 0) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:nil];
    if (![obj isKindOfClass:[NSDictionary class]]) return nil;

    BOOL isMeta = ([obj[@"meta"] isKindOfClass:[NSNumber class]] && [obj[@"meta"] boolValue]) ||
                  (obj[@"skip_reason"] != nil && obj[@"s"] == nil && obj[@"cues"] == nil);
    if (isMeta) {
        [self applyMetaDict:obj];
        if (gotMeta) *gotMeta = YES;
        return nil;
    }
    if (obj[@"s"] && obj[@"e"] && obj[@"t"]) {
        return [self sanitizeAndAppendCueDict:obj];
    }
    return nil;
}

- (NSArray<IGRSUBCue *> *)feedDeltaText:(NSString *)delta didReceiveMeta:(BOOL * _Nullable)gotMeta {
    if (delta.length == 0) return @[];
    [_fullText appendString:delta];
    [_lineBuffer appendString:delta];

    NSMutableArray<IGRSUBCue *> *added = [NSMutableArray array];
    while (YES) {
        NSRange nl = [_lineBuffer rangeOfString:@"\n"];
        if (nl.location == NSNotFound) break;
        NSString *line = [_lineBuffer substringToIndex:nl.location];
        [_lineBuffer deleteCharactersInRange:NSMakeRange(0, nl.location + 1)];
        IGRSUBCue *cue = [self parseLine:line didReceiveMeta:gotMeta];
        if (cue) [added addObject:cue];
    }
    return added;
}

- (NSArray<IGRSUBCue *> *)finishDidReceiveMeta:(BOOL * _Nullable)gotMeta {
    NSMutableArray<IGRSUBCue *> *added = [NSMutableArray array];
    if (_lineBuffer.length > 0) {
        IGRSUBCue *cue = [self parseLine:_lineBuffer didReceiveMeta:gotMeta];
        if (cue) [added addObject:cue];
        [_lineBuffer setString:@""];
    }

    // JSON object fallback if model ignored NDJSON instructions.
    if (!_hasMeta && _cues.count == 0 && _fullText.length > 0) {
        NSString *trimmed = [_fullText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSData *data = [trimmed dataUsingEncoding:NSUTF8StringEncoding];
        id obj = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if ([obj isKindOfClass:[NSDictionary class]]) {
            [self applyMetaDict:obj];
            if (gotMeta) *gotMeta = YES;
            if (_skipReason == IGRSUBSkipReasonNone && [obj[@"cues"] isKindOfClass:[NSArray class]]) {
                for (id item in obj[@"cues"]) {
                    if ([item isKindOfClass:[NSDictionary class]]) {
                        IGRSUBCue *cue = [self sanitizeAndAppendCueDict:item];
                        if (cue) [added addObject:cue];
                    }
                }
            }
        }
    }

    if (!_hasMeta) {
        _hasMeta = YES;
        if (gotMeta) *gotMeta = YES;
    }
    return added;
}

@end

#pragma mark - Cancellation Token & Weak Session Delegate Proxy

@interface IGRSUBRequestToken : NSObject <IGRSUBCancellable>
- (void)attachTask:(NSURLSessionDataTask *)task;
- (void)attachStallTimer:(nullable dispatch_source_t)timer;
- (void)clearActive;
@end

@implementation IGRSUBRequestToken {
    os_unfair_lock _lock;
    BOOL _cancelled;
    NSURLSessionDataTask *_task;
    dispatch_source_t _stallTimer;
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
    BOOL val = _cancelled;
    os_unfair_lock_unlock(&_lock);
    return val;
}

- (void)attachTask:(NSURLSessionDataTask *)task {
    BOOL shouldCancel = NO;
    os_unfair_lock_lock(&_lock);
    if (_cancelled) shouldCancel = YES;
    else _task = task;
    os_unfair_lock_unlock(&_lock);
    if (shouldCancel) [task cancel];
}

- (void)attachStallTimer:(nullable dispatch_source_t)timer {
    dispatch_source_t old = nil;
    BOOL shouldCancel = NO;
    os_unfair_lock_lock(&_lock);
    old = _stallTimer;
    if (_cancelled) {
        _stallTimer = nil;
        shouldCancel = YES;
    } else {
        _stallTimer = timer;
    }
    os_unfair_lock_unlock(&_lock);
    if (old) dispatch_source_cancel(old);
    if (shouldCancel && timer) dispatch_source_cancel(timer);
}

- (void)clearActive {
    dispatch_source_t old = nil;
    os_unfair_lock_lock(&_lock);
    old = _stallTimer;
    _stallTimer = nil;
    _task = nil;
    os_unfair_lock_unlock(&_lock);
    if (old) dispatch_source_cancel(old);
}

- (void)cancel {
    NSURLSessionDataTask *task = nil;
    dispatch_source_t timer = nil;
    os_unfair_lock_lock(&_lock);
    if (!_cancelled) {
        _cancelled = YES;
        task = _task;
        timer = _stallTimer;
        _task = nil;
        _stallTimer = nil;
    }
    os_unfair_lock_unlock(&_lock);
    if (timer) dispatch_source_cancel(timer);
    [task cancel];
}

@end

@interface IGRSUBSessionDelegateProxy : NSObject <NSURLSessionDataDelegate>
@property (nonatomic, weak) id<NSURLSessionDataDelegate> target;
@end

@implementation IGRSUBSessionDelegateProxy
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    id<NSURLSessionDataDelegate> strong = self.target;
    if (strong) [strong URLSession:session dataTask:dataTask didReceiveResponse:response completionHandler:completionHandler];
    else completionHandler(NSURLSessionResponseCancel);
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didSendBodyData:(int64_t)bytesSent totalBytesSent:(int64_t)totalBytesSent totalBytesExpectedToSend:(int64_t)totalBytesExpectedToSend {
    [self.target URLSession:session task:task didSendBodyData:bytesSent totalBytesSent:totalBytesSent totalBytesExpectedToSend:totalBytesExpectedToSend];
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    [self.target URLSession:session dataTask:dataTask didReceiveData:data];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(nullable NSError *)error {
    [self.target URLSession:session task:task didCompleteWithError:error];
}
@end

#pragma mark - SSE Attempt Context

@interface IGRSUBStreamAttemptContext : NSObject
@property (nonatomic, strong) IGRSUBNDJSONStreamParser *parser;
@property (nonatomic, strong) NSMutableData *sseLineBuffer;
@property (nonatomic, strong) NSMutableData *errorBodyBuffer;
@property (nonatomic, assign) NSInteger statusCode;
@property (nonatomic, assign) NSInteger thoughtTokens;
@property (nonatomic, assign) NSInteger ttfcMs;
@property (nonatomic, assign) BOOL gotFirstByte;
@property (nonatomic, assign) BOOL bodyUploadComplete;
@property (nonatomic, assign) NSTimeInterval firstByteTimeout;
@property (nonatomic, assign) BOOL stalledByGuard;
@property (nonatomic, assign) BOOL stoppedOnSkip;
@property (nonatomic, assign) BOOL emittedAnyToCaller;
@property (nonatomic, assign) NSTimeInterval overallStart;
@property (nonatomic, strong) dispatch_source_t stallTimer;
@property (nonatomic, copy) void (^onFirstByte)(void);
@property (nonatomic, copy) void (^onLineDelta)(NSString *delta);
@property (nonatomic, copy) void (^onComplete)(NSInteger statusCode, NSData *errorBody, NSError * _Nullable netError, BOOL stalled);
@end

@implementation IGRSUBStreamAttemptContext
- (instancetype)init {
    self = [super init];
    if (self) {
        _parser = [[IGRSUBNDJSONStreamParser alloc] init];
        _sseLineBuffer = [NSMutableData data];
        _errorBodyBuffer = [NSMutableData data];
        _ttfcMs = -1;
    }
    return self;
}
@end

#pragma mark - IGRSUBGeminiClient

@interface IGRSUBGeminiClient () <NSURLSessionDataDelegate>
@end

@implementation IGRSUBGeminiClient {
    NSURLSession *_session;
    NSURLSession *_streamSession;
    NSOperationQueue *_streamDelegateQueue;
    NSCache<NSString *, IGRSUBTranslationResult *> *_ramCache;
    IGRSUBDiskCache *_diskCache;
    IGRSUBQuotaPool *_quotaPool;
    dispatch_queue_t _workQueue;
    os_unfair_lock _stateLock;
    NSString *_modelName;
    NSMutableDictionary<NSString *, NSNumber *> *_thinkingModeCache;
    NSMutableDictionary<NSNumber *, IGRSUBStreamAttemptContext *> *_activeStreams;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _stateLock = OS_UNFAIR_LOCK_INIT;
        _modelName = [kIGRSUBDefaultModel copy];
        _thinkingModeCache = [NSMutableDictionary dictionary];
        _activeStreams = [NSMutableDictionary dictionary];
        _workQueue = dispatch_queue_create("com.igreelsjordansub.geminiWork", DISPATCH_QUEUE_SERIAL);
        _quotaPool = [[IGRSUBQuotaPool alloc] init];
        _diskCache = [[IGRSUBDiskCache alloc] init];

        _ramCache = [[NSCache alloc] init];
        _ramCache.countLimit = kIGRSUBRAMCacheLimit;

        NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        config.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        config.URLCache = nil;
        config.timeoutIntervalForRequest = 30.0;
        config.timeoutIntervalForResource = 60.0;
        config.HTTPMaximumConnectionsPerHost = 6;
        _session = [NSURLSession sessionWithConfiguration:config];

        _streamDelegateQueue = [[NSOperationQueue alloc] init];
        _streamDelegateQueue.maxConcurrentOperationCount = 1;
        _streamDelegateQueue.qualityOfService = NSQualityOfServiceUserInitiated;

        IGRSUBSessionDelegateProxy *proxy = [[IGRSUBSessionDelegateProxy alloc] init];
        proxy.target = self;
        _streamSession = [NSURLSession sessionWithConfiguration:config delegate:proxy delegateQueue:_streamDelegateQueue];
    }
    return self;
}

- (void)dealloc {
    [_session finishTasksAndInvalidate];
    [_streamSession finishTasksAndInvalidate];
}

- (NSString *)modelName {
    os_unfair_lock_lock(&_stateLock);
    NSString *copy = [_modelName copy];
    os_unfair_lock_unlock(&_stateLock);
    return copy;
}

- (void)setModelName:(NSString *)modelName {
    NSString *trimmed = [modelName stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) return;
    os_unfair_lock_lock(&_stateLock);
    _modelName = [trimmed copy];
    os_unfair_lock_unlock(&_stateLock);
}

+ (NSArray<NSNumber *> *)orderedEndpointsForAPIKey:(NSString *)apiKey {
    (void)apiKey;
    return @[@(IGRSUBEndpointAIStudio), @(IGRSUBEndpointVertexExpress)];
}

+ (NSString *)nameForEndpoint:(IGRSUBEndpoint)endpoint {
    return (endpoint == IGRSUBEndpointVertexExpress) ? @"vertex_express" : @"ai_studio";
}

+ (nullable NSURL *)endpointURLForModel:(NSString *)model endpoint:(IGRSUBEndpoint)endpoint stream:(BOOL)stream {
    NSString *cleanModel = [model stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([cleanModel hasPrefix:@"models/"]) {
        cleanModel = [cleanModel substringFromIndex:[@"models/" length]];
    }
    NSString *allowed = [cleanModel stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLPathAllowedCharacterSet]];
    if (allowed.length == 0) return nil;
    NSString *base = (endpoint == IGRSUBEndpointVertexExpress) ? kIGRSUBVertexExpressBaseURL : kIGRSUBAIStudioBaseURL;
    NSString *suffix = stream ? @":streamGenerateContent?alt=sse" : @":generateContent";
    return [NSURL URLWithString:[NSString stringWithFormat:@"%@/%@%@", base, allowed, suffix]];
}

+ (NSArray<NSString *> *)fallbackModelsList {
    return @[
        @"gemini-3.5-flash-lite",
        @"gemini-3.1-flash-lite-preview",
        @"gemini-3-flash-preview",
        @"gemini-flash-lite-latest",
        @"gemini-3.1-flash-lite"
    ];
}

+ (NSString *)extractErrorMessageFromData:(nullable NSData *)data statusCode:(NSInteger)statusCode {
    if (data.length > 0) {
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([obj isKindOfClass:[NSDictionary class]]) {
            NSDictionary *errorDict = obj[@"error"];
            if ([errorDict isKindOfClass:[NSDictionary class]]) {
                NSString *msg = errorDict[@"message"];
                if ([msg isKindOfClass:[NSString class]] && msg.length > 0) {
                    return [NSString stringWithFormat:@"HTTP %ld: %@", (long)statusCode, msg];
                }
            }
        }
    }
    return [NSString stringWithFormat:@"HTTP %ld", (long)statusCode];
}

+ (BOOL)isThinkingConfigErrorForStatus:(NSInteger)statusCode data:(nullable NSData *)data currentMode:(IGRSUBThinkingMode)mode {
    if (statusCode != 400 || mode == IGRSUBThinkingModeOmitted || data.length == 0) return NO;
    NSString *msg = [self extractErrorMessageFromData:data statusCode:statusCode].lowercaseString;
    return [msg containsString:@"thinking"] || [msg containsString:@"invalid argument"];
}

+ (BOOL)isEndpointFallbackErrorForStatus:(NSInteger)statusCode data:(nullable NSData *)data currentMode:(IGRSUBThinkingMode)mode {
    if ([self isThinkingConfigErrorForStatus:statusCode data:data currentMode:mode]) return NO;
    if (statusCode == 401 || statusCode == 403 || statusCode == 404) return YES;
    if (statusCode == 400 && data.length > 0) {
        NSString *msg = [self extractErrorMessageFromData:data statusCode:statusCode].lowercaseString;
        return [msg containsString:@"api key"] || [msg containsString:@"publisher"] ||
               [msg containsString:@"endpoint"] || [msg containsString:@"not valid"] || [msg containsString:@"not supported"];
    }
    return NO;
}

+ (NSDictionary<NSString *, id> *)generationConfigFromBase:(NSDictionary<NSString *, id> *)baseConfig
                                              thinkingMode:(IGRSUBThinkingMode)thinkingMode {
    NSMutableDictionary<NSString *, id> *gen = [baseConfig mutableCopy];
    if (thinkingMode == IGRSUBThinkingModeLevelMinimal) {
        gen[@"thinkingConfig"] = @{@"thinkingLevel": @"minimal"};
    } else if (thinkingMode == IGRSUBThinkingModeBudgetZero) {
        gen[@"thinkingConfig"] = @{@"thinkingBudget": @0};
    } else {
        [gen removeObjectForKey:@"thinkingConfig"];
    }
    return gen;
}

- (NSArray<NSNumber *> *)orderedThinkingModesForEndpoint:(IGRSUBEndpoint)endpoint model:(NSString *)model {
    NSString *cacheKey = [NSString stringWithFormat:@"%@:%@", [IGRSUBGeminiClient nameForEndpoint:endpoint], model];
    os_unfair_lock_lock(&_stateLock);
    NSNumber *cached = _thinkingModeCache[cacheKey];
    os_unfair_lock_unlock(&_stateLock);

    NSArray<NSNumber *> *defaults = @[
        @(IGRSUBThinkingModeLevelMinimal),
        @(IGRSUBThinkingModeBudgetZero),
        @(IGRSUBThinkingModeOmitted)
    ];
    if (!cached) return defaults;
    NSMutableArray<NSNumber *> *ordered = [NSMutableArray arrayWithObject:cached];
    for (NSNumber *m in defaults) {
        if (![m isEqualToNumber:cached]) [ordered addObject:m];
    }
    return ordered;
}

- (void)cacheThinkingMode:(IGRSUBThinkingMode)mode forEndpoint:(IGRSUBEndpoint)endpoint model:(NSString *)model {
    NSString *cacheKey = [NSString stringWithFormat:@"%@:%@", [IGRSUBGeminiClient nameForEndpoint:endpoint], model];
    os_unfair_lock_lock(&_stateLock);
    _thinkingModeCache[cacheKey] = @(mode);
    os_unfair_lock_unlock(&_stateLock);
}

#pragma mark - RAM + Persistent Disk Cache

- (nullable IGRSUBTranslationResult *)cachedResultForMediaID:(NSString *)mediaID {
    if (mediaID.length == 0) return nil;
    IGRSUBTranslationResult *mem = [_ramCache objectForKey:mediaID];
    if (mem) return mem;
    IGRSUBTranslationResult *disk = [_diskCache objectForKey:mediaID];
    if (disk) {
        [_ramCache setObject:disk forKey:mediaID];
    }
    return disk;
}

- (BOOL)hasCachedResultForMediaID:(NSString *)mediaID {
    if (mediaID.length == 0) return NO;
    return ([_ramCache objectForKey:mediaID] != nil) || [_diskCache containsKey:mediaID];
}

- (NSUInteger)cachedVideoCount {
    return [_diskCache count];
}

- (void)clearCache {
    [_ramCache removeAllObjects];
    [_diskCache clear];
}

#pragma mark - Non-Streaming Parser (Legacy Test Helper)

+ (nullable IGRSUBTranslationResult *)parseResponseData:(NSData *)responseData
                                              modelName:(NSString *)modelName
                                              latencyMs:(NSInteger)latencyMs
                                                  error:(NSError * _Nullable * _Nullable)error {
    NSError *jsonError = nil;
    id root = [NSJSONSerialization JSONObjectWithData:responseData options:0 error:&jsonError];
    if (![root isKindOfClass:[NSDictionary class]]) {
        if (error) {
            *error = [NSError errorWithDomain:IGRSUBGeminiClientErrorDomain
                                         code:IGRSUBGeminiErrorInvalidResponse
                                     userInfo:@{NSLocalizedDescriptionKey: jsonError.localizedDescription ?: @"Root JSON invalid"}];
        }
        return nil;
    }

    NSDictionary *usage = [root[@"usageMetadata"] isKindOfClass:[NSDictionary class]] ? root[@"usageMetadata"] : nil;
    NSInteger thoughts = [usage[@"thoughtsTokenCount"] isKindOfClass:[NSNumber class]] ? [usage[@"thoughtsTokenCount"] integerValue] : 0;
    NSArray *candidates = [root[@"candidates"] isKindOfClass:[NSArray class]] ? root[@"candidates"] : nil;
    NSDictionary *first = (candidates.count > 0 && [candidates.firstObject isKindOfClass:[NSDictionary class]]) ? candidates.firstObject : nil;
    NSDictionary *content = [first[@"content"] isKindOfClass:[NSDictionary class]] ? first[@"content"] : nil;
    NSArray *parts = [content[@"parts"] isKindOfClass:[NSArray class]] ? content[@"parts"] : nil;

    NSMutableString *combined = [NSMutableString string];
    for (id part in parts) {
        if ([part isKindOfClass:[NSDictionary class]] && [part[@"text"] isKindOfClass:[NSString class]]) {
            [combined appendString:part[@"text"]];
        }
    }

    IGRSUBNDJSONStreamParser *parser = [[IGRSUBNDJSONStreamParser alloc] init];
    [parser feedDeltaText:combined didReceiveMeta:nil];
    [parser finishDidReceiveMeta:nil];
    return [[IGRSUBTranslationResult alloc] initWithSkipReason:parser.skipReason
                                              detectedLanguage:parser.detectedLanguage
                                                          cues:(parser.skipReason == IGRSUBSkipReasonNone ? parser.cues : @[])
                                                     latencyMs:latencyMs
                                                        ttfcMs:latencyMs
                                             thoughtTokenCount:thoughts
                                                     modelName:modelName
                                                  endpointUsed:@"ai_studio"];
}

#pragma mark - True SSE Streaming Translation + Stall Guard + QuotaPool

- (id<IGRSUBCancellable>)translateAudioData:(NSData *)audioData
                                   mimeType:(NSString *)mimeType
                                    mediaID:(NSString *)mediaID
                                 completion:(void (^)(IGRSUBTranslationResult * _Nullable result, NSError * _Nullable error))completion {
    return [self streamTranslateAudioData:audioData
                                 mimeType:mimeType
                                  mediaID:mediaID
                            onPartialCues:nil
                               completion:completion];
}

- (id<IGRSUBCancellable>)streamTranslateAudioData:(NSData *)audioData
                                         mimeType:(NSString *)mimeType
                                          mediaID:(NSString *)mediaID
                                    onPartialCues:(void (^ _Nullable)(NSArray<IGRSUBCue *> *partialCues, NSInteger ttfcMs))onPartialCues
                                       completion:(void (^)(IGRSUBTranslationResult * _Nullable result, NSError * _Nullable error))completion {
    IGRSUBRequestToken *token = [[IGRSUBRequestToken alloc] init];
    void (^safePartial)(NSArray<IGRSUBCue *> *, NSInteger) = [onPartialCues copy];
    void (^safeCompletion)(IGRSUBTranslationResult * _Nullable, NSError * _Nullable) = [completion copy];

    IGRSUBTranslationResult *cached = [self cachedResultForMediaID:mediaID];
    if (cached) {
        [[IGRSUBLogger sharedLogger] logStage:@"CACHE" message:[NSString stringWithFormat:@"hit media=%@ cues=%lu", mediaID, (unsigned long)cached.cues.count]];
        IGRSUBDispatchMain(^{
            if (safePartial && cached.skipReason == IGRSUBSkipReasonNone && cached.cues.count > 0) {
                safePartial(cached.cues, 0);
            }
            if (safeCompletion) safeCompletion(cached, nil);
        });
        return token;
    }

    NSArray<NSString *> *keys = [IGRSUBConfig sharedConfig].apiKeys;
    if (keys.count == 0) {
        NSError *err = [NSError errorWithDomain:IGRSUBGeminiClientErrorDomain
                                           code:IGRSUBGeminiErrorMissingAPIKey
                                       userInfo:@{NSLocalizedDescriptionKey: @"No Gemini API keys configured"}];
        IGRSUBDispatchMain(^{ if (safeCompletion) safeCompletion(nil, err); });
        return token;
    }

    if (audioData.length > IGRSUBMaxAudioBytes) {
        NSError *err = [NSError errorWithDomain:IGRSUBGeminiClientErrorDomain
                                           code:IGRSUBGeminiErrorAudioTooLarge
                                       userInfo:@{NSLocalizedDescriptionKey: @"Audio data exceeds 6 MB limit"}];
        IGRSUBDispatchMain(^{ if (safeCompletion) safeCompletion(nil, err); });
        return token;
    }

    NSString *preferredModel = self.modelName;
    NSString *safeMime = (mimeType.length > 0) ? mimeType : @"audio/mp4";
    NSTimeInterval firstByteTimeout = [IGRSUBConfig sharedConfig].firstByteTimeoutSeconds;
    NSTimeInterval streamTimeout = [IGRSUBConfig sharedConfig].requestTimeoutSeconds;
    NSArray<IGRSUBQuotaCandidate *> *candidates = [_quotaPool orderedCandidatesForKeys:keys
                                                                        preferredModel:preferredModel
                                                                        fallbackModels:[IGRSUBGeminiClient fallbackModelsList]];

    __weak typeof(self) weakSelf = self;
    dispatch_async(_workQueue, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || token.isCancelled) return;

        NSString *base64Audio = [audioData base64EncodedStringWithOptions:0];
        if (token.isCancelled) return;

        NSDictionary *baseGenConfig = @{
            @"temperature": @0.15,
            @"responseMimeType": @"text/plain"
        };
        NSDictionary *basePayload = @{
            @"systemInstruction": @{@"parts": @[@{@"text": kIGRSUBNDJSONSystemInstruction}]},
            @"contents": @[
                @{
                    @"role": @"user",
                    @"parts": @[
                        @{@"inlineData": @{@"mimeType": safeMime, @"data": base64Audio}},
                        @{@"text": kIGRSUBNDJSONUserPrompt}
                    ]
                }
            ],
            @"generationConfig": baseGenConfig
        };

        NSTimeInterval overallStart = NSProcessInfo.processInfo.systemUptime;
        [strongSelf runStreamWithCandidates:candidates
                             candidateIndex:0
                              endpointIndex:0
                              thinkingModes:nil
                                  modeIndex:0
                                basePayload:basePayload
                              baseGenConfig:baseGenConfig
                           firstByteTimeout:firstByteTimeout
                              streamTimeout:streamTimeout
                               overallStart:overallStart
                                    mediaID:mediaID
                                      token:token
                              onPartialCues:safePartial
                                 completion:safeCompletion];
    });

    return token;
}

- (void)runStreamWithCandidates:(NSArray<IGRSUBQuotaCandidate *> *)candidates
                 candidateIndex:(NSUInteger)candidateIndex
                  endpointIndex:(NSUInteger)endpointIndex
                  thinkingModes:(nullable NSArray<NSNumber *> *)thinkingModes
                      modeIndex:(NSUInteger)modeIndex
                    basePayload:(NSDictionary *)basePayload
                  baseGenConfig:(NSDictionary *)baseGenConfig
               firstByteTimeout:(NSTimeInterval)firstByteTimeout
                  streamTimeout:(NSTimeInterval)streamTimeout
                   overallStart:(NSTimeInterval)overallStart
                        mediaID:(NSString *)mediaID
                          token:(IGRSUBRequestToken *)token
                  onPartialCues:(void (^ _Nullable)(NSArray<IGRSUBCue *> *, NSInteger))safePartial
                     completion:(void (^ _Nullable)(IGRSUBTranslationResult * _Nullable, NSError * _Nullable))safeCompletion {
    if (token.isCancelled) return;
    if (candidateIndex >= candidates.count) {
        NSError *err = [NSError errorWithDomain:IGRSUBGeminiClientErrorDomain
                                           code:IGRSUBGeminiErrorHTTPError
                                       userInfo:@{NSLocalizedDescriptionKey: @"All API keys/models exhausted or failed"}];
        IGRSUBDispatchMain(^{ if (safeCompletion) safeCompletion(nil, err); });
        return;
    }

    IGRSUBQuotaCandidate *candidate = candidates[candidateIndex];
    NSArray<NSNumber *> *endpoints = [IGRSUBGeminiClient orderedEndpointsForAPIKey:candidate.apiKey];
    if (endpointIndex >= endpoints.count) {
        [self runStreamWithCandidates:candidates candidateIndex:candidateIndex + 1 endpointIndex:0 thinkingModes:nil modeIndex:0
                          basePayload:basePayload baseGenConfig:baseGenConfig firstByteTimeout:firstByteTimeout streamTimeout:streamTimeout
                         overallStart:overallStart mediaID:mediaID token:token onPartialCues:safePartial completion:safeCompletion];
        return;
    }

    IGRSUBEndpoint epEnum = (IGRSUBEndpoint)endpoints[endpointIndex].integerValue;
    NSString *epName = [IGRSUBGeminiClient nameForEndpoint:epEnum];
    NSArray<NSNumber *> *modes = thinkingModes ?: [self orderedThinkingModesForEndpoint:epEnum model:candidate.modelName];
    IGRSUBThinkingMode thinkingMode = (IGRSUBThinkingMode)modes[modeIndex].integerValue;

    NSURL *url = [IGRSUBGeminiClient endpointURLForModel:candidate.modelName endpoint:epEnum stream:YES];
    if (!url) {
        [self runStreamWithCandidates:candidates candidateIndex:candidateIndex + 1 endpointIndex:0 thinkingModes:nil modeIndex:0
                          basePayload:basePayload baseGenConfig:baseGenConfig firstByteTimeout:firstByteTimeout streamTimeout:streamTimeout
                         overallStart:overallStart mediaID:mediaID token:token onPartialCues:safePartial completion:safeCompletion];
        return;
    }

    NSMutableDictionary *payload = [basePayload mutableCopy];
    payload[@"generationConfig"] = [IGRSUBGeminiClient generationConfigFromBase:baseGenConfig thinkingMode:thinkingMode];
    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (!bodyData) {
        NSError *err = [NSError errorWithDomain:IGRSUBGeminiClientErrorDomain
                                           code:IGRSUBGeminiErrorSerialization
                                       userInfo:@{NSLocalizedDescriptionKey: @"Failed to encode stream JSON"}];
        IGRSUBDispatchMain(^{ if (safeCompletion) safeCompletion(nil, err); });
        return;
    }

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = streamTimeout;
    request.HTTPBody = bodyData;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [request setValue:@"text/event-stream" forHTTPHeaderField:@"Accept"];
    [request setValue:candidate.apiKey forHTTPHeaderField:@"x-goog-api-key"];

    IGRSUBStreamAttemptContext *ctx = [[IGRSUBStreamAttemptContext alloc] init];
    ctx.overallStart = overallStart;
    ctx.firstByteTimeout = firstByteTimeout;

    __weak typeof(self) weakSelf = self;
    __weak IGRSUBStreamAttemptContext *weakCtx = ctx;

    NSURLSessionDataTask *task = [_streamSession dataTaskWithRequest:request];
    NSNumber *taskKey = @(task.taskIdentifier);

    // 12s upload safety net; reset to strict 3.5s post-upload stall guard inside didSendBodyData.
    dispatch_source_t stallTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _workQueue);
    dispatch_source_set_timer(stallTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12.0 * NSEC_PER_SEC)),
                              DISPATCH_TIME_FOREVER,
                              (uint64_t)(0.1 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(stallTimer, ^{
        IGRSUBStreamAttemptContext *sc = weakCtx;
        if (sc && !sc.gotFirstByte) {
            sc.stalledByGuard = YES;
            [task cancel];
        }
    });
    ctx.stallTimer = stallTimer;

    ctx.onComplete = ^(NSInteger statusCode, NSData *errorBody, NSError * _Nullable netError, BOOL stalled) {
        [token clearActive];
        __strong typeof(weakSelf) innerSelf = weakSelf;
        IGRSUBStreamAttemptContext *sc = weakCtx;
        if (!innerSelf || !sc || token.isCancelled) return;

        NSInteger totalMs = (NSInteger)llround((NSProcessInfo.processInfo.systemUptime - overallStart) * 1000.0);

        if (stalled || (netError && netError.code == NSURLErrorTimedOut)) {
            [innerSelf->_quotaPool recordTransientFailureForAPIKey:candidate.apiKey model:candidate.modelName cooldown:20.0];
            [[IGRSUBLogger sharedLogger] logStage:@"STREAM" message:[NSString stringWithFormat:@"STALL key#%ld model=%@ -> rotate", (long)candidate.keySlot, candidate.modelName]];
            if (!sc.emittedAnyToCaller) {
                [innerSelf runStreamWithCandidates:candidates candidateIndex:candidateIndex + 1 endpointIndex:0 thinkingModes:nil modeIndex:0
                                       basePayload:basePayload baseGenConfig:baseGenConfig firstByteTimeout:firstByteTimeout streamTimeout:streamTimeout
                                      overallStart:overallStart mediaID:mediaID token:token onPartialCues:safePartial completion:safeCompletion];
                return;
            }
        }

        if (statusCode == 200 || sc.stoppedOnSkip) {
            [innerSelf cacheThinkingMode:thinkingMode forEndpoint:epEnum model:candidate.modelName];
            [innerSelf->_quotaPool recordSuccessForAPIKey:candidate.apiKey model:candidate.modelName];
            if (!sc.stoppedOnSkip) {
                [sc.parser finishDidReceiveMeta:nil];
            }
            NSArray<IGRSUBCue *> *finalCues = (sc.parser.skipReason == IGRSUBSkipReasonNone) ? [sc.parser.cues copy] : @[];
            NSInteger ttfc = (sc.ttfcMs >= 0) ? sc.ttfcMs : totalMs;
            IGRSUBTranslationResult *result = [[IGRSUBTranslationResult alloc] initWithSkipReason:sc.parser.skipReason
                                                                                 detectedLanguage:sc.parser.detectedLanguage
                                                                                             cues:finalCues
                                                                                        latencyMs:totalMs
                                                                                           ttfcMs:ttfc
                                                                                thoughtTokenCount:sc.thoughtTokens
                                                                                        modelName:candidate.modelName
                                                                                     endpointUsed:epName];
            if (mediaID.length > 0) {
                [innerSelf->_ramCache setObject:result forKey:mediaID];
                [innerSelf->_diskCache setObject:result forKey:mediaID];
            }
            [[IGRSUBLogger sharedLogger] logStage:@"STREAM"
                                          message:[NSString stringWithFormat:@"OK key#%ld %@ TTFC=%ldms total=%ldms th=%ld cues=%lu",
                                                   (long)candidate.keySlot, candidate.modelName, (long)ttfc, (long)totalMs, (long)sc.thoughtTokens, (unsigned long)finalCues.count]];
            IGRSUBDispatchMain(^{ if (safeCompletion) safeCompletion(result, nil); });
            return;
        }

        if (modeIndex + 1 < modes.count &&
            [IGRSUBGeminiClient isThinkingConfigErrorForStatus:statusCode data:errorBody currentMode:thinkingMode]) {
            [innerSelf runStreamWithCandidates:candidates candidateIndex:candidateIndex endpointIndex:endpointIndex thinkingModes:modes modeIndex:modeIndex + 1
                                   basePayload:basePayload baseGenConfig:baseGenConfig firstByteTimeout:firstByteTimeout streamTimeout:streamTimeout
                                  overallStart:overallStart mediaID:mediaID token:token onPartialCues:safePartial completion:safeCompletion];
            return;
        }

        if (statusCode == 429) {
            NSTimeInterval cd = [innerSelf->_quotaPool recordRateLimitForAPIKey:candidate.apiKey model:candidate.modelName];
            [[IGRSUBLogger sharedLogger] logStage:@"QUOTA" message:[NSString stringWithFormat:@"429 key#%ld %@ cd=%.0fs -> rotate", (long)candidate.keySlot, candidate.modelName, cd]];
            [innerSelf runStreamWithCandidates:candidates candidateIndex:candidateIndex + 1 endpointIndex:0 thinkingModes:nil modeIndex:0
                                   basePayload:basePayload baseGenConfig:baseGenConfig firstByteTimeout:firstByteTimeout streamTimeout:streamTimeout
                                  overallStart:overallStart mediaID:mediaID token:token onPartialCues:safePartial completion:safeCompletion];
            return;
        }

        if (statusCode == 503) {
            [innerSelf->_quotaPool recordTransientFailureForAPIKey:candidate.apiKey model:candidate.modelName cooldown:20.0];
            [innerSelf runStreamWithCandidates:candidates candidateIndex:candidateIndex + 1 endpointIndex:0 thinkingModes:nil modeIndex:0
                                   basePayload:basePayload baseGenConfig:baseGenConfig firstByteTimeout:firstByteTimeout streamTimeout:streamTimeout
                                  overallStart:overallStart mediaID:mediaID token:token onPartialCues:safePartial completion:safeCompletion];
            return;
        }

        if (endpointIndex + 1 < endpoints.count &&
            [IGRSUBGeminiClient isEndpointFallbackErrorForStatus:statusCode data:errorBody currentMode:thinkingMode]) {
            [innerSelf runStreamWithCandidates:candidates candidateIndex:candidateIndex endpointIndex:endpointIndex + 1 thinkingModes:nil modeIndex:0
                                   basePayload:basePayload baseGenConfig:baseGenConfig firstByteTimeout:firstByteTimeout streamTimeout:streamTimeout
                                  overallStart:overallStart mediaID:mediaID token:token onPartialCues:safePartial completion:safeCompletion];
            return;
        }

        if (statusCode == 401 || statusCode == 403) {
            [innerSelf->_quotaPool recordInvalidAPIKey:candidate.apiKey];
        }

        if (candidateIndex + 1 < candidates.count) {
            [innerSelf runStreamWithCandidates:candidates candidateIndex:candidateIndex + 1 endpointIndex:0 thinkingModes:nil modeIndex:0
                                   basePayload:basePayload baseGenConfig:baseGenConfig firstByteTimeout:firstByteTimeout streamTimeout:streamTimeout
                                  overallStart:overallStart mediaID:mediaID token:token onPartialCues:safePartial completion:safeCompletion];
            return;
        }

        NSString *msg = netError ? (netError.localizedDescription ?: @"Stream error") : [IGRSUBGeminiClient extractErrorMessageFromData:errorBody statusCode:statusCode];
        NSError *err = [NSError errorWithDomain:IGRSUBGeminiClientErrorDomain code:IGRSUBGeminiErrorHTTPError userInfo:@{NSLocalizedDescriptionKey: msg}];
        IGRSUBDispatchMain(^{ if (safeCompletion) safeCompletion(nil, err); });
    };

    ctx.onLineDelta = ^(NSString *delta) {
        IGRSUBStreamAttemptContext *sc = weakCtx;
        if (!sc || token.isCancelled) return;
        BOOL gotMeta = NO;
        NSArray<IGRSUBCue *> *added = [sc.parser feedDeltaText:delta didReceiveMeta:&gotMeta];
        if (gotMeta && sc.parser.skipReason != IGRSUBSkipReasonNone) {
            sc.stoppedOnSkip = YES;
            [task cancel];
            return;
        }
        if (added.count > 0) {
            NSInteger arrival = (NSInteger)llround((NSProcessInfo.processInfo.systemUptime - overallStart) * 1000.0);
            if (sc.ttfcMs < 0) sc.ttfcMs = arrival;
            sc.emittedAnyToCaller = YES;
            NSArray<IGRSUBCue *> *snapshot = [sc.parser.cues copy];
            NSInteger ttfcSnap = sc.ttfcMs;
            if (safePartial) {
                IGRSUBDispatchMain(^{
                    if (!token.isCancelled) safePartial(snapshot, ttfcSnap);
                });
            }
        }
    };

    os_unfair_lock_lock(&_stateLock);
    _activeStreams[taskKey] = ctx;
    os_unfair_lock_unlock(&_stateLock);

    [token attachTask:task];
    [token attachStallTimer:stallTimer];
    dispatch_resume(stallTimer);
    [task resume];
}

#pragma mark - NSURLSessionDataDelegate (SSE Framing)

- (nullable IGRSUBStreamAttemptContext *)contextForTask:(NSURLSessionTask *)task {
    os_unfair_lock_lock(&_stateLock);
    IGRSUBStreamAttemptContext *ctx = _activeStreams[@(task.taskIdentifier)];
    os_unfair_lock_unlock(&_stateLock);
    return ctx;
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    (void)session;
    IGRSUBStreamAttemptContext *ctx = [self contextForTask:dataTask];
    if (ctx && [response isKindOfClass:[NSHTTPURLResponse class]]) {
        ctx.statusCode = ((NSHTTPURLResponse *)response).statusCode;
        if (ctx.statusCode != 200) {
            ctx.gotFirstByte = YES;
            if (ctx.stallTimer) dispatch_source_cancel(ctx.stallTimer);
        }
    }
    completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
   didSendBodyData:(int64_t)bytesSent
    totalBytesSent:(int64_t)totalBytesSent
totalBytesExpectedToSend:(int64_t)totalBytesExpectedToSend {
    (void)session;
    (void)bytesSent;
    IGRSUBStreamAttemptContext *ctx = [self contextForTask:task];
    if (!ctx || ctx.bodyUploadComplete || ctx.gotFirstByte) return;
    if (totalBytesExpectedToSend > 0 && totalBytesSent >= totalBytesExpectedToSend) {
        ctx.bodyUploadComplete = YES;
        if (ctx.stallTimer) {
            dispatch_source_set_timer(ctx.stallTimer,
                                      dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ctx.firstByteTimeout * NSEC_PER_SEC)),
                                      DISPATCH_TIME_FOREVER,
                                      (uint64_t)(0.1 * NSEC_PER_SEC));
        }
    }
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveData:(NSData *)data {
    (void)session;
    IGRSUBStreamAttemptContext *ctx = [self contextForTask:dataTask];
    if (!ctx) return;

    if (!ctx.gotFirstByte) {
        ctx.gotFirstByte = YES;
        if (ctx.stallTimer) dispatch_source_cancel(ctx.stallTimer);
    }

    if (ctx.statusCode != 200) {
        [ctx.errorBodyBuffer appendData:data];
        return;
    }

    [ctx.sseLineBuffer appendData:data];
    NSData *newlineData = [@"\n" dataUsingEncoding:NSUTF8StringEncoding];

    while (YES) {
        NSRange range = [ctx.sseLineBuffer rangeOfData:newlineData options:0 range:NSMakeRange(0, ctx.sseLineBuffer.length)];
        if (range.location == NSNotFound) break;
        NSData *lineData = [ctx.sseLineBuffer subdataWithRange:NSMakeRange(0, range.location)];
        [ctx.sseLineBuffer replaceBytesInRange:NSMakeRange(0, range.location + 1) withBytes:NULL length:0];

        NSString *line = [[[NSString alloc] initWithData:lineData encoding:NSUTF8StringEncoding]
                          stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (![line hasPrefix:@"data:"]) continue;
        NSString *jsonStr = [[line substringFromIndex:5] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (jsonStr.length == 0 || [jsonStr isEqualToString:@"[DONE]"]) continue;
        NSData *chunkData = [jsonStr dataUsingEncoding:NSUTF8StringEncoding];
        if (!chunkData) continue;
        id chunk = [NSJSONSerialization JSONObjectWithData:chunkData options:0 error:nil];
        if (![chunk isKindOfClass:[NSDictionary class]]) continue;

        NSDictionary *usage = [chunk[@"usageMetadata"] isKindOfClass:[NSDictionary class]] ? chunk[@"usageMetadata"] : nil;
        if ([usage[@"thoughtsTokenCount"] isKindOfClass:[NSNumber class]]) {
            ctx.thoughtTokens = [usage[@"thoughtsTokenCount"] integerValue];
        }
        NSArray *cands = [chunk[@"candidates"] isKindOfClass:[NSArray class]] ? chunk[@"candidates"] : nil;
        NSDictionary *first = (cands.count > 0 && [cands.firstObject isKindOfClass:[NSDictionary class]]) ? cands.firstObject : nil;
        NSDictionary *content = [first[@"content"] isKindOfClass:[NSDictionary class]] ? first[@"content"] : nil;
        NSArray *parts = [content[@"parts"] isKindOfClass:[NSArray class]] ? content[@"parts"] : nil;
        for (id part in parts) {
            if ([part isKindOfClass:[NSDictionary class]] && [part[@"text"] isKindOfClass:[NSString class]]) {
                if (ctx.onLineDelta) ctx.onLineDelta(part[@"text"]);
            }
        }
    }
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(nullable NSError *)error {
    (void)session;
    NSNumber *key = @(task.taskIdentifier);
    os_unfair_lock_lock(&_stateLock);
    IGRSUBStreamAttemptContext *ctx = _activeStreams[key];
    [_activeStreams removeObjectForKey:key];
    os_unfair_lock_unlock(&_stateLock);

    if (!ctx) return;
    if (ctx.stallTimer) dispatch_source_cancel(ctx.stallTimer);
    void (^completionBlock)(NSInteger, NSData *, NSError * _Nullable, BOOL) = ctx.onComplete;
    BOOL stalled = ctx.stalledByGuard;
    ctx.onComplete = nil;
    ctx.onLineDelta = nil;
    if (completionBlock) {
        completionBlock(ctx.statusCode, ctx.errorBodyBuffer, error, stalled);
    }
}

#pragma mark - Single & Multi-Key Health Tests

- (id<IGRSUBCancellable>)testAPIKey:(NSString *)apiKey
                         completion:(void (^)(BOOL success, NSInteger latencyMs, NSString * _Nullable errorMessage))completion {
    IGRSUBRequestToken *token = [[IGRSUBRequestToken alloc] init];
    void (^safeCompletion)(BOOL, NSInteger, NSString * _Nullable) = [completion copy];
    NSString *trimmed = [(apiKey ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) {
        IGRSUBDispatchMain(^{ if (safeCompletion) safeCompletion(NO, 0, @"Missing API key"); });
        return token;
    }

    NSString *activeModel = self.modelName;
    NSArray<NSNumber *> *endpoints = [IGRSUBGeminiClient orderedEndpointsForAPIKey:trimmed];
    IGRSUBEndpoint firstEP = (IGRSUBEndpoint)endpoints.firstObject.integerValue;
    NSArray<NSNumber *> *firstModes = [self orderedThinkingModesForEndpoint:firstEP model:activeModel];
    NSDictionary *baseGenConfig = @{@"temperature": @0.0, @"maxOutputTokens": @12};
    NSDictionary *basePayload = @{@"contents": @[@{@"role": @"user", @"parts": @[@{@"text": @"Reply OK"}]}], @"generationConfig": baseGenConfig};
    NSTimeInterval startUptime = NSProcessInfo.processInfo.systemUptime;

    [self performTestKeyWithEndpoints:endpoints endpointIndex:0 thinkingModes:firstModes modeIndex:0
                               apiKey:trimmed activeModel:activeModel basePayload:basePayload baseGenConfig:baseGenConfig
                          startUptime:startUptime token:token completion:safeCompletion];
    return token;
}

- (void)performTestKeyWithEndpoints:(NSArray<NSNumber *> *)endpoints
                      endpointIndex:(NSUInteger)endpointIndex
                      thinkingModes:(NSArray<NSNumber *> *)thinkingModes
                          modeIndex:(NSUInteger)modeIndex
                             apiKey:(NSString *)trimmed
                        activeModel:(NSString *)activeModel
                        basePayload:(NSDictionary *)basePayload
                      baseGenConfig:(NSDictionary *)baseGenConfig
                        startUptime:(NSTimeInterval)startUptime
                              token:(IGRSUBRequestToken *)token
                         completion:(void (^ _Nullable)(BOOL, NSInteger, NSString * _Nullable))safeCompletion {
    if (token.isCancelled || endpointIndex >= endpoints.count || modeIndex >= thinkingModes.count) return;
    IGRSUBEndpoint epEnum = (IGRSUBEndpoint)endpoints[endpointIndex].integerValue;
    IGRSUBThinkingMode mode = (IGRSUBThinkingMode)thinkingModes[modeIndex].integerValue;
    NSURL *url = [IGRSUBGeminiClient endpointURLForModel:activeModel endpoint:epEnum stream:NO];
    if (!url) {
        IGRSUBDispatchMain(^{ if (safeCompletion) safeCompletion(NO, 0, @"Invalid URL"); });
        return;
    }

    NSMutableDictionary *payload = [basePayload mutableCopy];
    payload[@"generationConfig"] = [IGRSUBGeminiClient generationConfigFromBase:baseGenConfig thinkingMode:mode];
    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 25.0;
    req.HTTPBody = bodyData;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:trimmed forHTTPHeaderField:@"x-goog-api-key"];

    __weak typeof(self) weakSelf = self;
    NSURLSessionDataTask *task = [_session dataTaskWithRequest:req
                                             completionHandler:^(NSData * _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable netError) {
        [token clearActive];
        __strong typeof(weakSelf) innerSelf = weakSelf;
        if (!innerSelf || token.isCancelled || netError.code == NSURLErrorCancelled) return;
        NSInteger latencyMs = (NSInteger)llround((NSProcessInfo.processInfo.systemUptime - startUptime) * 1000.0);
        if (netError) {
            IGRSUBDispatchMain(^{ if (safeCompletion) safeCompletion(NO, latencyMs, netError.localizedDescription ?: @"Network error"); });
            return;
        }
        NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        if (modeIndex + 1 < thinkingModes.count && [IGRSUBGeminiClient isThinkingConfigErrorForStatus:status data:data currentMode:mode]) {
            [innerSelf performTestKeyWithEndpoints:endpoints endpointIndex:endpointIndex thinkingModes:thinkingModes modeIndex:modeIndex + 1
                                            apiKey:trimmed activeModel:activeModel basePayload:basePayload baseGenConfig:baseGenConfig
                                       startUptime:startUptime token:token completion:safeCompletion];
            return;
        }
        if (endpointIndex + 1 < endpoints.count && [IGRSUBGeminiClient isEndpointFallbackErrorForStatus:status data:data currentMode:mode]) {
            IGRSUBEndpoint nextEP = (IGRSUBEndpoint)endpoints[endpointIndex + 1].integerValue;
            NSArray<NSNumber *> *nextModes = [innerSelf orderedThinkingModesForEndpoint:nextEP model:activeModel];
            [innerSelf performTestKeyWithEndpoints:endpoints endpointIndex:endpointIndex + 1 thinkingModes:nextModes modeIndex:0
                                            apiKey:trimmed activeModel:activeModel basePayload:basePayload baseGenConfig:baseGenConfig
                                       startUptime:startUptime token:token completion:safeCompletion];
            return;
        }
        if (status >= 200 && status < 300) {
            [innerSelf cacheThinkingMode:mode forEndpoint:epEnum model:activeModel];
            IGRSUBDispatchMain(^{ if (safeCompletion) safeCompletion(YES, latencyMs, nil); });
            return;
        }
        NSString *msg = [IGRSUBGeminiClient extractErrorMessageFromData:data statusCode:status];
        IGRSUBDispatchMain(^{ if (safeCompletion) safeCompletion(NO, latencyMs, msg); });
    }];

    [token attachTask:task];
    [task resume];
}

- (id<IGRSUBCancellable>)testAllAPIKeys:(NSArray<NSString *> *)apiKeys
                             completion:(void (^)(NSInteger healthyCount, NSInteger totalCount, NSInteger fastestLatencyMs, NSString * _Nullable errorMessage))completion {
    IGRSUBRequestToken *outerToken = [[IGRSUBRequestToken alloc] init];
    void (^safeCompletion)(NSInteger, NSInteger, NSInteger, NSString * _Nullable) = [completion copy];
    if (apiKeys.count == 0) {
        IGRSUBDispatchMain(^{ if (safeCompletion) safeCompletion(0, 0, 0, @"Missing API keys"); });
        return outerToken;
    }

    dispatch_group_t group = dispatch_group_create();
    dispatch_queue_t aggQueue = dispatch_queue_create("com.igreelsjordansub.keyTestAgg", DISPATCH_QUEUE_SERIAL);
    __block NSInteger healthy = 0;
    __block NSInteger fastest = NSIntegerMax;
    __block NSString *firstError = nil;

    for (NSString *key in apiKeys) {
        dispatch_group_enter(group);
        [self testAPIKey:key completion:^(BOOL success, NSInteger latencyMs, NSString * _Nullable errorMessage) {
            dispatch_async(aggQueue, ^{
                if (success) {
                    healthy += 1;
                    if (latencyMs < fastest) fastest = latencyMs;
                } else if (!firstError) {
                    firstError = errorMessage;
                }
                dispatch_group_leave(group);
            });
        }];
    }

    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        if (!outerToken.isCancelled && safeCompletion) {
            safeCompletion(healthy, (NSInteger)apiKeys.count, (healthy > 0 ? fastest : 0), firstError);
        }
    });
    return outerToken;
}

@end
