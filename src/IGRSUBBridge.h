#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Silent Objective-C runtime bridge attaching IGRSUBCoordinator to verified
/// Reels playback cells and native Settings view controllers.
/// Zero launch popups, zero floating buttons, zero external tweak loaders.
__attribute__((visibility("default")))
@interface IGRSUBBridge : NSObject

+ (void)installIfNeeded;

@end

NS_ASSUME_NONNULL_END
