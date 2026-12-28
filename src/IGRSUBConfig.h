#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// Supported caption font size presets matching TikTok-grade readability.
typedef NS_ENUM(NSInteger, IGRSUBCaptionSize) {
    IGRSUBCaptionSizeSmall = 0,   // 15.0 pt
    IGRSUBCaptionSizeMedium = 1,  // 17.5 pt (default)
    IGRSUBCaptionSizeLarge = 2    // 20.0 pt
};

/// Posted on the main queue whenever any IGRSUBConfig property changes.
FOUNDATION_EXPORT NSNotificationName const IGRSUBConfigDidChangeNotification;

/// Returns the point font size for the given preset.
FOUNDATION_EXPORT CGFloat IGRSUBFontSizeForCaptionSize(IGRSUBCaptionSize size);

/// Thread-safe persistent settings backed by NSUserDefaults.
/// Supports both a single `apiKey` (legacy convenience) and a Multi-Key Pool (`apiKeys`).
/// Note: For high-sensitivity production deployments, swap key storage internals to Keychain Services.
__attribute__((visibility("default")))
@interface IGRSUBConfig : NSObject

+ (instancetype)sharedConfig;

/// Parses newline-, comma-, or semicolon-separated API keys into a deduplicated ordered array.
+ (NSArray<NSString *> *)parseAPIKeysFromString:(nullable NSString *)rawString;

@property (nonatomic, assign) BOOL autoTranslateEnabled;
@property (nonatomic, copy) NSString *apiKey;
@property (nonatomic, copy) NSArray<NSString *> *apiKeys;
@property (nonatomic, assign) IGRSUBCaptionSize captionSize;
@property (nonatomic, assign) CGFloat savedVerticalOffset;
@property (nonatomic, assign, readonly) BOOL hasSavedVerticalOffset;
@property (nonatomic, assign) BOOL diagnosticsEnabled;
@property (nonatomic, assign) BOOL prefetchEnabled;
@property (nonatomic, assign) NSTimeInterval requestTimeoutSeconds;
@property (nonatomic, assign) NSTimeInterval resourceTimeoutSeconds;
@property (nonatomic, assign) NSTimeInterval firstByteTimeoutSeconds;
@property (nonatomic, assign) NSTimeInterval scrollDebounceSeconds;

/// Returns the current font size in points based on captionSize.
- (CGFloat)captionFontSize;

/// Resets the persisted vertical caption offset back to the default anchor (0 pt).
- (void)resetCaptionPosition;

@end

NS_ASSUME_NONNULL_END
