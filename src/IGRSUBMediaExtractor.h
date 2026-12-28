#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const IGRSUBMediaExtractorErrorDomain;

typedef NS_ERROR_ENUM(IGRSUBMediaExtractorErrorDomain, IGRSUBMediaExtractorErrorCode) {
    IGRSUBMediaExtractorErrorCancelled = 1,
    IGRSUBMediaExtractorErrorNoSource = 2,
    IGRSUBMediaExtractorErrorAudioTooLarge = 3,
    IGRSUBMediaExtractorErrorDownloadFailed = 4,
    IGRSUBMediaExtractorErrorExportFailed = 5,
    IGRSUBMediaExtractorErrorTimeout = 6
};

/// Maximum in-memory audio payload allowed for single-shot inlineData upload (6 MB).
FOUNDATION_EXPORT const NSUInteger IGRSUBMaxAudioBytes;

/// Maximum clip duration exported during AVAssetExportSession fallback (90 seconds).
FOUNDATION_EXPORT const NSTimeInterval IGRSUBMaxAudioDurationSeconds;

/// Lightweight cancellation handle returned by async extraction and API operations.
@protocol IGRSUBCancellable <NSObject>
- (void)cancel;
@property (nonatomic, readonly, getter=isCancelled) BOOL cancelled;
@end

/// Immutable audio payload ready for Gemini inlineData upload.
__attribute__((visibility("default")))
@interface IGRSUBExtractedAudio : NSObject
@property (nonatomic, strong, readonly) NSData *data;
@property (nonatomic, copy, readonly) NSString *mimeType;
@property (nonatomic, copy, readonly) NSString *sourceTier;

- (instancetype)initWithData:(NSData *)data
                    mimeType:(NSString *)mimeType
                  sourceTier:(NSString *)sourceTier NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
@end

/// Two-tier audio extractor:
///   Tier 1 (Primary): Parse DASH XML `<AdaptationSet contentType="audio">` and stream audio bytes (capped at 6 MB).
///   Tier 2 (Fallback): Export first 90 seconds to M4A via AVAssetExportSession on a background queue.
__attribute__((visibility("default")))
@interface IGRSUBMediaExtractor : NSObject

/// Pure XML parser that extracts the lowest adequate HTTP(S) audio track URL from a DASH MPD manifest.
+ (nullable NSURL *)extractAudioURLFromDASHManifestXML:(nullable NSString *)xmlString;

/// Extracts audio asynchronously off the main thread.
/// Completion is invoked at most once on a background utility queue.
- (id<IGRSUBCancellable>)extractAudioWithDASHManifestXML:(nullable NSString *)dashXML
                                             fallbackURL:(nullable NSURL *)fallbackURL
                                              completion:(void (^)(IGRSUBExtractedAudio * _Nullable audio, NSError * _Nullable error))completion;

@end

NS_ASSUME_NONNULL_END
