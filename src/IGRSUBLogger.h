#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Lightweight thread-safe ring-buffer diagnostics logger.
/// Completely silent (zero console spam, zero entry allocation) unless
/// IGRSUBConfig.sharedConfig.diagnosticsEnabled is YES.
__attribute__((visibility("default")))
@interface IGRSUBLogger : NSObject

+ (instancetype)sharedLogger;

/// Records a timestamped pipeline event when diagnostics mode is enabled.
- (void)logStage:(NSString *)stage message:(NSString *)message;

/// Returns a snapshot of buffered log lines in chronological order.
- (NSArray<NSString *> *)entries;

/// Returns all buffered lines joined by newlines for display or clipboard export.
- (NSString *)formattedLogText;

/// Empties the ring buffer.
- (void)clear;

/// Safely masks an API key for diagnostic display (never logs full credentials).
+ (NSString *)redactedAPIKey:(nullable NSString *)apiKey;

@end

NS_ASSUME_NONNULL_END
