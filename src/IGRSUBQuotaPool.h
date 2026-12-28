#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Immutable (key, model) candidate yielded by IGRSUBQuotaPool.
__attribute__((visibility("default")))
@interface IGRSUBQuotaCandidate : NSObject
@property (nonatomic, assign, readonly) NSInteger keySlot; // 1-based slot for telemetry
@property (nonatomic, copy, readonly) NSString *apiKey;
@property (nonatomic, copy, readonly) NSString *modelName;

- (instancetype)initWithKeySlot:(NSInteger)keySlot
                         apiKey:(NSString *)apiKey
                      modelName:(NSString *)modelName NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
@end

/// Snapshot of pool health without exposing raw API keys.
__attribute__((visibility("default")))
@interface IGRSUBQuotaHealth : NSObject
@property (nonatomic, assign, readonly) NSInteger totalKeys;
@property (nonatomic, assign, readonly) NSInteger activeKeys;
@property (nonatomic, assign, readonly) NSInteger invalidKeys;
@property (nonatomic, assign, readonly) NSInteger coolingPairs;

- (instancetype)initWithTotalKeys:(NSInteger)totalKeys
                       activeKeys:(NSInteger)activeKeys
                      invalidKeys:(NSInteger)invalidKeys
                     coolingPairs:(NSInteger)coolingPairs NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
@end

/// Thread-safe multi-key + multi-model quota rotation engine.
///   - HTTP 429: exponential cooldown (60s -> 120s -> 240s -> 300s cap)
///   - HTTP 503 / first-byte stall / transient network: 20s cooldown
///   - HTTP 401 / 403 (all endpoints failed): quarantines key for the session
__attribute__((visibility("default")))
@interface IGRSUBQuotaPool : NSObject

/// Returns ordered healthy (key, model) candidates using round-robin key rotation.
/// Falls back to soonest-expiring cooling candidates if every pair is cooling.
- (NSArray<IGRSUBQuotaCandidate *> *)orderedCandidatesForKeys:(NSArray<NSString *> *)keys
                                               preferredModel:(NSString *)preferredModel
                                               fallbackModels:(NSArray<NSString *> *)fallbackModels;

- (void)recordSuccessForAPIKey:(NSString *)apiKey model:(NSString *)model;
- (NSTimeInterval)recordRateLimitForAPIKey:(NSString *)apiKey model:(NSString *)model;
- (void)recordTransientFailureForAPIKey:(NSString *)apiKey model:(NSString *)model cooldown:(NSTimeInterval)cooldown;
- (void)recordInvalidAPIKey:(NSString *)apiKey;
- (IGRSUBQuotaHealth *)healthSnapshotForKeys:(NSArray<NSString *> *)keys;
- (void)reset;

@end

NS_ASSUME_NONNULL_END
