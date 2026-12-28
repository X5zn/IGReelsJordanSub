#import "IGRSUBConfig.h"
#import <os/lock.h>

NSNotificationName const IGRSUBConfigDidChangeNotification = @"com.igreelsjordansub.configDidChange";

static NSString * const kKeyAutoTranslate = @"com.igreelsjordansub.autoTranslateEnabled";
static NSString * const kKeyAPIKey = @"com.igreelsjordansub.geminiAPIKey";
static NSString * const kKeyAPIKeys = @"com.igreelsjordansub.geminiAPIKeys";
static NSString * const kKeyCaptionSize = @"com.igreelsjordansub.captionSize";
static NSString * const kKeyVerticalOffset = @"com.igreelsjordansub.savedVerticalOffset";
static NSString * const kKeyHasVerticalOffset = @"com.igreelsjordansub.hasSavedVerticalOffset";
static NSString * const kKeyDiagnostics = @"com.igreelsjordansub.diagnosticsEnabled";
static NSString * const kKeyPrefetch = @"com.igreelsjordansub.prefetchEnabled";
static NSString * const kKeyRequestTimeout = @"com.igreelsjordansub.requestTimeoutSeconds";
static NSString * const kKeyResourceTimeout = @"com.igreelsjordansub.resourceTimeoutSeconds";
static NSString * const kKeyFirstByteTimeout = @"com.igreelsjordansub.firstByteTimeoutSeconds";
static NSString * const kKeyScrollDebounce = @"com.igreelsjordansub.scrollDebounceSeconds";

CGFloat IGRSUBFontSizeForCaptionSize(IGRSUBCaptionSize size) {
    switch (size) {
        case IGRSUBCaptionSizeSmall:
            return 15.0;
        case IGRSUBCaptionSizeLarge:
            return 20.0;
        case IGRSUBCaptionSizeMedium:
        default:
            return 17.5;
    }
}

@implementation IGRSUBConfig {
    os_unfair_lock _lock;
    NSUserDefaults *_defaults;
    BOOL _autoTranslateEnabled;
    NSArray<NSString *> *_apiKeys;
    IGRSUBCaptionSize _captionSize;
    CGFloat _savedVerticalOffset;
    BOOL _hasSavedVerticalOffset;
    BOOL _diagnosticsEnabled;
    BOOL _prefetchEnabled;
    NSTimeInterval _requestTimeoutSeconds;
    NSTimeInterval _resourceTimeoutSeconds;
    NSTimeInterval _firstByteTimeoutSeconds;
    NSTimeInterval _scrollDebounceSeconds;
}

+ (instancetype)sharedConfig {
    static IGRSUBConfig *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[IGRSUBConfig alloc] initPrivate];
    });
    return instance;
}

+ (NSArray<NSString *> *)parseAPIKeysFromString:(nullable NSString *)rawString {
    if (rawString.length == 0) {
        return @[];
    }
    NSCharacterSet *separators = [NSCharacterSet characterSetWithCharactersInString:@"\r\n,;"];
    NSArray<NSString *> *parts = [rawString componentsSeparatedByCharactersInSet:separators];
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSString *part in parts) {
        NSString *trimmed = [part stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed.length > 0 && ![seen containsObject:trimmed]) {
            [seen addObject:trimmed];
            [result addObject:trimmed];
        }
    }
    return [result copy];
}

- (instancetype)init {
    return [[self class] sharedConfig];
}

- (instancetype)initPrivate {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _defaults = [NSUserDefaults standardUserDefaults];

        id autoVal = [_defaults objectForKey:kKeyAutoTranslate];
        _autoTranslateEnabled = (autoVal != nil) ? [_defaults boolForKey:kKeyAutoTranslate] : YES;

        NSArray *storedKeys = [_defaults arrayForKey:kKeyAPIKeys];
        if ([storedKeys isKindOfClass:[NSArray class]] && storedKeys.count > 0) {
            NSMutableArray<NSString *> *clean = [NSMutableArray array];
            for (id item in storedKeys) {
                if ([item isKindOfClass:[NSString class]]) {
                    NSString *trimmed = [(NSString *)item stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                    if (trimmed.length > 0 && ![clean containsObject:trimmed]) {
                        [clean addObject:trimmed];
                    }
                }
            }
            _apiKeys = [clean copy];
        } else {
            NSString *legacy = [_defaults stringForKey:kKeyAPIKey];
            _apiKeys = [IGRSUBConfig parseAPIKeysFromString:legacy];
        }

        id sizeVal = [_defaults objectForKey:kKeyCaptionSize];
        NSInteger rawSize = (sizeVal != nil) ? [_defaults integerForKey:kKeyCaptionSize] : IGRSUBCaptionSizeMedium;
        if (rawSize < IGRSUBCaptionSizeSmall || rawSize > IGRSUBCaptionSizeLarge) {
            rawSize = IGRSUBCaptionSizeMedium;
        }
        _captionSize = (IGRSUBCaptionSize)rawSize;

        _hasSavedVerticalOffset = [_defaults boolForKey:kKeyHasVerticalOffset];
        _savedVerticalOffset = _hasSavedVerticalOffset ? (CGFloat)[_defaults doubleForKey:kKeyVerticalOffset] : 0.0;

        _diagnosticsEnabled = [_defaults boolForKey:kKeyDiagnostics];

        id prefetchVal = [_defaults objectForKey:kKeyPrefetch];
        _prefetchEnabled = (prefetchVal != nil) ? [_defaults boolForKey:kKeyPrefetch] : YES;

        double storedTimeout = [_defaults doubleForKey:kKeyRequestTimeout];
        _requestTimeoutSeconds = (storedTimeout >= 5.0 && storedTimeout <= 90.0) ? storedTimeout : 30.0;

        double storedResource = [_defaults doubleForKey:kKeyResourceTimeout];
        _resourceTimeoutSeconds = (storedResource >= 15.0 && storedResource <= 120.0) ? storedResource : 60.0;

        double storedFirstByte = [_defaults doubleForKey:kKeyFirstByteTimeout];
        _firstByteTimeoutSeconds = (storedFirstByte >= 1.5 && storedFirstByte <= 15.0) ? storedFirstByte : 3.5;

        id debounceObj = [_defaults objectForKey:kKeyScrollDebounce];
        double storedDebounce = (debounceObj != nil) ? [_defaults doubleForKey:kKeyScrollDebounce] : 0.65;
        _scrollDebounceSeconds = (storedDebounce >= 0.0 && storedDebounce <= 3.0) ? storedDebounce : 0.65;
    }
    return self;
}

- (void)postDidChangeNotification {
    if ([NSThread isMainThread]) {
        [[NSNotificationCenter defaultCenter] postNotificationName:IGRSUBConfigDidChangeNotification object:self];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter] postNotificationName:IGRSUBConfigDidChangeNotification object:self];
        });
    }
}

- (BOOL)autoTranslateEnabled {
    os_unfair_lock_lock(&_lock);
    BOOL value = _autoTranslateEnabled;
    os_unfair_lock_unlock(&_lock);
    return value;
}

- (void)setAutoTranslateEnabled:(BOOL)autoTranslateEnabled {
    BOOL changed = NO;
    os_unfair_lock_lock(&_lock);
    if (_autoTranslateEnabled != autoTranslateEnabled) {
        _autoTranslateEnabled = autoTranslateEnabled;
        [_defaults setBool:autoTranslateEnabled forKey:kKeyAutoTranslate];
        changed = YES;
    }
    os_unfair_lock_unlock(&_lock);
    if (changed) [self postDidChangeNotification];
}

- (NSString *)apiKey {
    os_unfair_lock_lock(&_lock);
    NSString *first = _apiKeys.firstObject ? [_apiKeys.firstObject copy] : @"";
    os_unfair_lock_unlock(&_lock);
    return first;
}

- (void)setApiKey:(NSString *)apiKey {
    self.apiKeys = [IGRSUBConfig parseAPIKeysFromString:apiKey];
}

- (NSArray<NSString *> *)apiKeys {
    os_unfair_lock_lock(&_lock);
    NSArray<NSString *> *copy = [_apiKeys copy];
    os_unfair_lock_unlock(&_lock);
    return copy;
}

- (void)setApiKeys:(NSArray<NSString *> *)apiKeys {
    NSMutableArray<NSString *> *clean = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSString *item in apiKeys) {
        if (![item isKindOfClass:[NSString class]]) continue;
        NSString *trimmed = [item stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed.length > 0 && ![seen containsObject:trimmed]) {
            [seen addObject:trimmed];
            [clean addObject:trimmed];
        }
    }

    BOOL changed = NO;
    os_unfair_lock_lock(&_lock);
    if (![_apiKeys isEqualToArray:clean]) {
        _apiKeys = [clean copy];
        [_defaults setObject:_apiKeys forKey:kKeyAPIKeys];
        [_defaults setObject:(_apiKeys.firstObject ?: @"") forKey:kKeyAPIKey];
        changed = YES;
    }
    os_unfair_lock_unlock(&_lock);
    if (changed) [self postDidChangeNotification];
}

- (IGRSUBCaptionSize)captionSize {
    os_unfair_lock_lock(&_lock);
    IGRSUBCaptionSize value = _captionSize;
    os_unfair_lock_unlock(&_lock);
    return value;
}

- (void)setCaptionSize:(IGRSUBCaptionSize)captionSize {
    if (captionSize < IGRSUBCaptionSizeSmall || captionSize > IGRSUBCaptionSizeLarge) {
        captionSize = IGRSUBCaptionSizeMedium;
    }
    BOOL changed = NO;
    os_unfair_lock_lock(&_lock);
    if (_captionSize != captionSize) {
        _captionSize = captionSize;
        [_defaults setInteger:(NSInteger)captionSize forKey:kKeyCaptionSize];
        changed = YES;
    }
    os_unfair_lock_unlock(&_lock);
    if (changed) [self postDidChangeNotification];
}

- (CGFloat)savedVerticalOffset {
    os_unfair_lock_lock(&_lock);
    CGFloat value = _savedVerticalOffset;
    os_unfair_lock_unlock(&_lock);
    return value;
}

- (void)setSavedVerticalOffset:(CGFloat)savedVerticalOffset {
    if (!isfinite(savedVerticalOffset)) return;
    CGFloat rounded = (CGFloat)llround(savedVerticalOffset);
    BOOL changed = NO;
    os_unfair_lock_lock(&_lock);
    if (!_hasSavedVerticalOffset || fabs(_savedVerticalOffset - rounded) >= 0.5) {
        _savedVerticalOffset = rounded;
        _hasSavedVerticalOffset = YES;
        [_defaults setDouble:(double)rounded forKey:kKeyVerticalOffset];
        [_defaults setBool:YES forKey:kKeyHasVerticalOffset];
        changed = YES;
    }
    os_unfair_lock_unlock(&_lock);
    if (changed) [self postDidChangeNotification];
}

- (BOOL)hasSavedVerticalOffset {
    os_unfair_lock_lock(&_lock);
    BOOL value = _hasSavedVerticalOffset;
    os_unfair_lock_unlock(&_lock);
    return value;
}

- (void)resetCaptionPosition {
    BOOL changed = NO;
    os_unfair_lock_lock(&_lock);
    if (_hasSavedVerticalOffset || fabs(_savedVerticalOffset) >= 0.5) {
        _savedVerticalOffset = 0.0;
        _hasSavedVerticalOffset = NO;
        [_defaults removeObjectForKey:kKeyVerticalOffset];
        [_defaults setBool:NO forKey:kKeyHasVerticalOffset];
        changed = YES;
    }
    os_unfair_lock_unlock(&_lock);
    if (changed) [self postDidChangeNotification];
}

- (BOOL)diagnosticsEnabled {
    os_unfair_lock_lock(&_lock);
    BOOL value = _diagnosticsEnabled;
    os_unfair_lock_unlock(&_lock);
    return value;
}

- (void)setDiagnosticsEnabled:(BOOL)diagnosticsEnabled {
    BOOL changed = NO;
    os_unfair_lock_lock(&_lock);
    if (_diagnosticsEnabled != diagnosticsEnabled) {
        _diagnosticsEnabled = diagnosticsEnabled;
        [_defaults setBool:diagnosticsEnabled forKey:kKeyDiagnostics];
        changed = YES;
    }
    os_unfair_lock_unlock(&_lock);
    if (changed) [self postDidChangeNotification];
}

- (BOOL)prefetchEnabled {
    os_unfair_lock_lock(&_lock);
    BOOL value = _prefetchEnabled;
    os_unfair_lock_unlock(&_lock);
    return value;
}

- (void)setPrefetchEnabled:(BOOL)prefetchEnabled {
    os_unfair_lock_lock(&_lock);
    _prefetchEnabled = prefetchEnabled;
    [_defaults setBool:prefetchEnabled forKey:kKeyPrefetch];
    os_unfair_lock_unlock(&_lock);
}

- (NSTimeInterval)requestTimeoutSeconds {
    os_unfair_lock_lock(&_lock);
    NSTimeInterval value = _requestTimeoutSeconds;
    os_unfair_lock_unlock(&_lock);
    return value;
}

- (void)setRequestTimeoutSeconds:(NSTimeInterval)requestTimeoutSeconds {
    NSTimeInterval clamped = MAX(5.0, MIN(90.0, isfinite(requestTimeoutSeconds) ? requestTimeoutSeconds : 30.0));
    os_unfair_lock_lock(&_lock);
    _requestTimeoutSeconds = clamped;
    [_defaults setDouble:clamped forKey:kKeyRequestTimeout];
    os_unfair_lock_unlock(&_lock);
}

- (NSTimeInterval)resourceTimeoutSeconds {
    os_unfair_lock_lock(&_lock);
    NSTimeInterval value = _resourceTimeoutSeconds;
    os_unfair_lock_unlock(&_lock);
    return value;
}

- (void)setResourceTimeoutSeconds:(NSTimeInterval)resourceTimeoutSeconds {
    NSTimeInterval clamped = MAX(15.0, MIN(120.0, isfinite(resourceTimeoutSeconds) ? resourceTimeoutSeconds : 60.0));
    os_unfair_lock_lock(&_lock);
    _resourceTimeoutSeconds = clamped;
    [_defaults setDouble:clamped forKey:kKeyResourceTimeout];
    os_unfair_lock_unlock(&_lock);
}

- (NSTimeInterval)firstByteTimeoutSeconds {
    os_unfair_lock_lock(&_lock);
    NSTimeInterval value = _firstByteTimeoutSeconds;
    os_unfair_lock_unlock(&_lock);
    return value;
}

- (void)setFirstByteTimeoutSeconds:(NSTimeInterval)firstByteTimeoutSeconds {
    NSTimeInterval clamped = MAX(1.5, MIN(15.0, isfinite(firstByteTimeoutSeconds) ? firstByteTimeoutSeconds : 3.5));
    os_unfair_lock_lock(&_lock);
    _firstByteTimeoutSeconds = clamped;
    [_defaults setDouble:clamped forKey:kKeyFirstByteTimeout];
    os_unfair_lock_unlock(&_lock);
}

- (NSTimeInterval)scrollDebounceSeconds {
    os_unfair_lock_lock(&_lock);
    NSTimeInterval value = _scrollDebounceSeconds;
    os_unfair_lock_unlock(&_lock);
    return value;
}

- (void)setScrollDebounceSeconds:(NSTimeInterval)scrollDebounceSeconds {
    NSTimeInterval clamped = MAX(0.0, MIN(3.0, isfinite(scrollDebounceSeconds) ? scrollDebounceSeconds : 0.65));
    os_unfair_lock_lock(&_lock);
    _scrollDebounceSeconds = clamped;
    [_defaults setDouble:clamped forKey:kKeyScrollDebounce];
    os_unfair_lock_unlock(&_lock);
}

- (CGFloat)captionFontSize {
    return IGRSUBFontSizeForCaptionSize(self.captionSize);
}

@end
