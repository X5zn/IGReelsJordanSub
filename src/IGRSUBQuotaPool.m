#import "IGRSUBQuotaPool.h"
#import <os/lock.h>

@implementation IGRSUBQuotaCandidate

- (instancetype)initWithKeySlot:(NSInteger)keySlot
                         apiKey:(NSString *)apiKey
                      modelName:(NSString *)modelName {
    self = [super init];
    if (self) {
        _keySlot = keySlot;
        _apiKey = [apiKey copy];
        _modelName = [modelName copy];
    }
    return self;
}

@end

@implementation IGRSUBQuotaHealth

- (instancetype)initWithTotalKeys:(NSInteger)totalKeys
                       activeKeys:(NSInteger)activeKeys
                      invalidKeys:(NSInteger)invalidKeys
                     coolingPairs:(NSInteger)coolingPairs {
    self = [super init];
    if (self) {
        _totalKeys = totalKeys;
        _activeKeys = activeKeys;
        _invalidKeys = invalidKeys;
        _coolingPairs = coolingPairs;
    }
    return self;
}

@end

@implementation IGRSUBQuotaPool {
    os_unfair_lock _lock;
    NSUInteger _cursor;
    NSMutableDictionary<NSString *, NSNumber *> *_cooldownUntil;
    NSMutableDictionary<NSString *, NSNumber *> *_rateLimitCounts;
    NSMutableSet<NSString *> *_invalidKeys;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _cooldownUntil = [NSMutableDictionary dictionary];
        _rateLimitCounts = [NSMutableDictionary dictionary];
        _invalidKeys = [NSMutableSet set];
    }
    return self;
}

+ (NSString *)pairKeyForAPIKey:(NSString *)apiKey model:(NSString *)model {
    return [NSString stringWithFormat:@"%@\n%@", apiKey ?: @"", model ?: @""];
}

- (NSArray<NSString *> *)orderedModelsWithPreferred:(NSString *)preferredModel
                                           fallback:(NSArray<NSString *> *)fallbackModels {
    NSMutableArray<NSString *> *ordered = [NSMutableArray array];
    if (preferredModel.length > 0) {
        [ordered addObject:preferredModel];
    }
    for (NSString *m in fallbackModels) {
        if (m.length > 0 && ![ordered containsObject:m]) {
            [ordered addObject:m];
        }
    }
    return ordered;
}

- (NSArray<IGRSUBQuotaCandidate *> *)orderedCandidatesForKeys:(NSArray<NSString *> *)keys
                                               preferredModel:(NSString *)preferredModel
                                               fallbackModels:(NSArray<NSString *> *)fallbackModels {
    if (keys.count == 0) {
        return @[];
    }

    NSArray<NSString *> *models = [self orderedModelsWithPreferred:preferredModel fallback:fallbackModels];
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;

    os_unfair_lock_lock(&_lock);
    NSUInteger start = _cursor % keys.count;
    _cursor += 1;

    NSMutableArray<IGRSUBQuotaCandidate *> *healthy = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *cooling = [NSMutableArray array];

    for (NSString *model in models) {
        for (NSUInteger offset = 0; offset < keys.count; offset++) {
            NSUInteger idx = (start + offset) % keys.count;
            NSString *key = keys[idx];
            if (key.length == 0 || [_invalidKeys containsObject:key]) {
                continue;
            }
            NSString *pairKey = [IGRSUBQuotaPool pairKeyForAPIKey:key model:model];
            NSTimeInterval cdUntil = _cooldownUntil[pairKey].doubleValue;
            IGRSUBQuotaCandidate *candidate = [[IGRSUBQuotaCandidate alloc] initWithKeySlot:(NSInteger)(idx + 1)
                                                                                     apiKey:key
                                                                                  modelName:model];
            if (cdUntil <= now) {
                [healthy addObject:candidate];
            } else {
                [cooling addObject:@{@"until": @(cdUntil), @"candidate": candidate}];
            }
        }
    }
    os_unfair_lock_unlock(&_lock);

    if (healthy.count > 0) {
        return healthy;
    }

    [cooling sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"until"] compare:b[@"until"]];
    }];
    NSMutableArray<IGRSUBQuotaCandidate *> *fallback = [NSMutableArray arrayWithCapacity:cooling.count];
    for (NSDictionary *entry in cooling) {
        [fallback addObject:entry[@"candidate"]];
    }
    return fallback;
}

- (void)recordSuccessForAPIKey:(NSString *)apiKey model:(NSString *)model {
    NSString *pairKey = [IGRSUBQuotaPool pairKeyForAPIKey:apiKey model:model];
    os_unfair_lock_lock(&_lock);
    [_cooldownUntil removeObjectForKey:pairKey];
    [_rateLimitCounts removeObjectForKey:pairKey];
    os_unfair_lock_unlock(&_lock);
}

- (NSTimeInterval)recordRateLimitForAPIKey:(NSString *)apiKey model:(NSString *)model {
    NSString *pairKey = [IGRSUBQuotaPool pairKeyForAPIKey:apiKey model:model];
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    os_unfair_lock_lock(&_lock);
    NSInteger count = _rateLimitCounts[pairKey].integerValue + 1;
    _rateLimitCounts[pairKey] = @(count);
    NSInteger shift = MIN(count - 1, 3);
    NSTimeInterval cooldown = MIN(300.0, 60.0 * (double)(1 << shift));
    _cooldownUntil[pairKey] = @(now + cooldown);
    os_unfair_lock_unlock(&_lock);
    return cooldown;
}

- (void)recordTransientFailureForAPIKey:(NSString *)apiKey model:(NSString *)model cooldown:(NSTimeInterval)cooldown {
    NSString *pairKey = [IGRSUBQuotaPool pairKeyForAPIKey:apiKey model:model];
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    NSTimeInterval safeCooldown = MAX(5.0, cooldown);
    os_unfair_lock_lock(&_lock);
    NSTimeInterval existing = _cooldownUntil[pairKey].doubleValue;
    _cooldownUntil[pairKey] = @(MAX(existing, now + safeCooldown));
    os_unfair_lock_unlock(&_lock);
}

- (void)recordInvalidAPIKey:(NSString *)apiKey {
    if (apiKey.length == 0) {
        return;
    }
    os_unfair_lock_lock(&_lock);
    [_invalidKeys addObject:apiKey];
    os_unfair_lock_unlock(&_lock);
}

- (IGRSUBQuotaHealth *)healthSnapshotForKeys:(NSArray<NSString *> *)keys {
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    os_unfair_lock_lock(&_lock);
    NSInteger invalid = 0;
    NSInteger cooling = 0;
    for (NSString *key in keys) {
        if ([_invalidKeys containsObject:key]) {
            invalid += 1;
        }
        NSString *prefix = [key stringByAppendingString:@"\n"];
        for (NSString *pairKey in _cooldownUntil) {
            if ([pairKey hasPrefix:prefix] && _cooldownUntil[pairKey].doubleValue > now) {
                cooling += 1;
            }
        }
    }
    os_unfair_lock_unlock(&_lock);
    NSInteger active = MAX(0, (NSInteger)keys.count - invalid);
    return [[IGRSUBQuotaHealth alloc] initWithTotalKeys:(NSInteger)keys.count
                                             activeKeys:active
                                            invalidKeys:invalid
                                           coolingPairs:cooling];
}

- (void)reset {
    os_unfair_lock_lock(&_lock);
    _cursor = 0;
    [_cooldownUntil removeAllObjects];
    [_rateLimitCounts removeAllObjects];
    [_invalidKeys removeAllObjects];
    os_unfair_lock_unlock(&_lock);
}

@end
