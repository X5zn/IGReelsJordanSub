#import <Foundation/Foundation.h>
#import "IGRSUBMediaExtractor.h"

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const IGRSUBGeminiClientErrorDomain;

typedef NS_ERROR_ENUM(IGRSUBGeminiClientErrorDomain, IGRSUBGeminiClientErrorCode) {
    IGRSUBGeminiErrorCancelled = 1,
    IGRSUBGeminiErrorMissingAPIKey = 2,
    IGRSUBGeminiErrorAudioTooLarge = 3,
    IGRSUBGeminiErrorHTTPError = 4,
    IGRSUBGeminiErrorInvalidResponse = 5,
    IGRSUBGeminiErrorSerialization = 6
};

typedef NS_ENUM(NSInteger, IGRSUBEndpoint) {
    IGRSUBEndpointAIStudio = 0,
    IGRSUBEndpointVertexExpress = 1
};

typedef NS_ENUM(NSInteger, IGRSUBSkipReason) {
    IGRSUBSkipReasonNone = 0,
    IGRSUBSkipReasonAlreadyArabic = 1,
    IGRSUBSkipReasonNoSpeech = 2
};

/// Single immutable subtitle cue aligned to video playback time in seconds.
__attribute__((visibility("default")))
@interface IGRSUBCue : NSObject
@property (nonatomic, assign, readonly) NSTimeInterval startTime;
@property (nonatomic, assign, readonly) NSTimeInterval endTime;
@property (nonatomic, copy, readonly) NSString *text;

- (instancetype)initWithStartTime:(NSTimeInterval)startTime
                          endTime:(NSTimeInterval)endTime
                             text:(NSString *)text NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
@end

/// Structured result returned by Gemini Flash SSE NDJSON streaming translation.
__attribute__((visibility("default")))
@interface IGRSUBTranslationResult : NSObject
@property (nonatomic, assign, readonly) IGRSUBSkipReason skipReason;
@property (nonatomic, copy, readonly) NSString *detectedLanguage;
@property (nonatomic, copy, readonly) NSArray<IGRSUBCue *> *cues;
@property (nonatomic, assign, readonly) NSInteger latencyMs;
@property (nonatomic, assign, readonly) NSInteger ttfcMs;
@property (nonatomic, assign, readonly) NSInteger thoughtTokenCount;
@property (nonatomic, copy, readonly) NSString *modelName;
@property (nonatomic, copy, readonly) NSString *endpointUsed;

- (instancetype)initWithSkipReason:(IGRSUBSkipReason)skipReason
                  detectedLanguage:(NSString *)detectedLanguage
                              cues:(NSArray<IGRSUBCue *> *)cues
                         latencyMs:(NSInteger)latencyMs
                 thoughtTokenCount:(NSInteger)thoughtTokenCount
                         modelName:(NSString *)modelName;

- (instancetype)initWithSkipReason:(IGRSUBSkipReason)skipReason
                  detectedLanguage:(NSString *)detectedLanguage
                              cues:(NSArray<IGRSUBCue *> *)cues
                         latencyMs:(NSInteger)latencyMs
                            ttfcMs:(NSInteger)ttfcMs
                 thoughtTokenCount:(NSInteger)thoughtTokenCount
                         modelName:(NSString *)modelName
                      endpointUsed:(NSString *)endpointUsed NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
@end

/// v3.0 Google Gemini Flash client:
///   - Real-time SSE NDJSON streaming (`streamGenerateContent?alt=sse`)
///   - Shared HTTP Keep-Alive NSURLSession (weak delegate proxy, zero retain cycle)
///   - 3.5s first-byte stall guard with instant Multi-Key + Multi-Model QuotaPool rotation
///   - Persistent atomic LRU Disk Cache (`NSCachesDirectory/IGRSUBCache.json`, max 500) + NSCache
///   - Cached thinking-mode negotiation (`level_minimal` -> `budget_zero` -> `omitted`)
__attribute__((visibility("default")))
@interface IGRSUBGeminiClient : NSObject

@property (nonatomic, copy) NSString *modelName;

+ (NSArray<NSNumber *> *)orderedEndpointsForAPIKey:(NSString *)apiKey;
+ (NSString *)nameForEndpoint:(IGRSUBEndpoint)endpoint;

/// Returns a cached result from RAM or Disk Cache in O(1), or nil if absent.
- (nullable IGRSUBTranslationResult *)cachedResultForMediaID:(NSString *)mediaID;

/// Fast existence check across RAM and Disk Cache without deserializing cues.
- (BOOL)hasCachedResultForMediaID:(NSString *)mediaID;

/// Number of entries currently stored in the persistent Disk Cache.
- (NSUInteger)cachedVideoCount;

/// Clears both in-memory NSCache and persistent Disk Cache.
- (void)clearCache;

/// Streams NDJSON cues progressively via SSE. Invokes `onPartialCues` on the main queue
/// immediately as Cue #1 and each subsequent cue arrives, and `completion` on the main queue.
- (id<IGRSUBCancellable>)streamTranslateAudioData:(NSData *)audioData
                                         mimeType:(NSString *)mimeType
                                          mediaID:(NSString *)mediaID
                                    onPartialCues:(void (^ _Nullable)(NSArray<IGRSUBCue *> *partialCues, NSInteger ttfcMs))onPartialCues
                                       completion:(void (^)(IGRSUBTranslationResult * _Nullable result, NSError * _Nullable error))completion;

/// Backward-compatible wrapper calling streamTranslateAudioData: with nil onPartialCues.
- (id<IGRSUBCancellable>)translateAudioData:(NSData *)audioData
                                   mimeType:(NSString *)mimeType
                                    mediaID:(NSString *)mediaID
                                 completion:(void (^)(IGRSUBTranslationResult * _Nullable result, NSError * _Nullable error))completion;

/// Tests a single API key and reports measured latency in ms on the main queue.
- (id<IGRSUBCancellable>)testAPIKey:(NSString *)apiKey
                         completion:(void (^)(BOOL success, NSInteger latencyMs, NSString * _Nullable errorMessage))completion;

/// Tests every API key in `apiKeys` concurrently and reports healthy count + fastest latency.
- (id<IGRSUBCancellable>)testAllAPIKeys:(NSArray<NSString *> *)apiKeys
                             completion:(void (^)(NSInteger healthyCount, NSInteger totalCount, NSInteger fastestLatencyMs, NSString * _Nullable errorMessage))completion;

/// Pure JSON parser retained for deterministic testing against non-streaming responses.
+ (nullable IGRSUBTranslationResult *)parseResponseData:(NSData *)responseData
                                              modelName:(NSString *)modelName
                                              latencyMs:(NSInteger)latencyMs
                                                  error:(NSError * _Nullable * _Nullable)error;

@end

NS_ASSUME_NONNULL_END
