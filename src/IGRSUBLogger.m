#import "IGRSUBLogger.h"
#import "IGRSUBConfig.h"
#import <os/lock.h>

static const NSUInteger kIGRSUBMaxLogEntries = 200;

@implementation IGRSUBLogger {
    os_unfair_lock _lock;
    NSMutableArray<NSString *> *_buffer;
    NSDateFormatter *_timeFormatter;
}

+ (instancetype)sharedLogger {
    static IGRSUBLogger *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[IGRSUBLogger alloc] initPrivate];
    });
    return instance;
}

- (instancetype)init {
    return [[self class] sharedLogger];
}

- (instancetype)initPrivate {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _buffer = [NSMutableArray arrayWithCapacity:kIGRSUBMaxLogEntries];
        _timeFormatter = [[NSDateFormatter alloc] init];
        _timeFormatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        _timeFormatter.dateFormat = @"HH:mm:ss.SSS";
    }
    return self;
}

- (void)logStage:(NSString *)stage message:(NSString *)message {
    if (![IGRSUBConfig sharedConfig].diagnosticsEnabled) {
        return;
    }

    NSString *safeStage = (stage.length > 0) ? [stage uppercaseString] : @"INFO";
    NSString *safeMessage = message ?: @"";
    NSDate *now = [NSDate date];

    os_unfair_lock_lock(&_lock);
    NSString *timestamp = [_timeFormatter stringFromDate:now];
    NSString *line = [NSString stringWithFormat:@"%@ [%@] %@", timestamp, safeStage, safeMessage];
    if (_buffer.count >= kIGRSUBMaxLogEntries) {
        [_buffer removeObjectAtIndex:0];
    }
    [_buffer addObject:line];
    os_unfair_lock_unlock(&_lock);
}

- (NSArray<NSString *> *)entries {
    os_unfair_lock_lock(&_lock);
    NSArray<NSString *> *snapshot = [_buffer copy];
    os_unfair_lock_unlock(&_lock);
    return snapshot;
}

- (NSString *)formattedLogText {
    NSArray<NSString *> *snapshot = [self entries];
    if (snapshot.count == 0) {
        return @"(no diagnostic events recorded yet)";
    }
    return [snapshot componentsJoinedByString:@"\n"];
}

- (void)clear {
    os_unfair_lock_lock(&_lock);
    [_buffer removeAllObjects];
    os_unfair_lock_unlock(&_lock);
}

+ (NSString *)redactedAPIKey:(nullable NSString *)apiKey {
    if (apiKey.length == 0) {
        return @"(empty)";
    }
    if (apiKey.length <= 4) {
        return @"••••";
    }
    NSString *suffix = [apiKey substringFromIndex:(apiKey.length - 4)];
    return [NSString stringWithFormat:@"••••%@", suffix];
}

@end
