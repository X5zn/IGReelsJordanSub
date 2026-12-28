#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Thin, silent runtime bridge that wires IGRSUBCoordinator into the host app.
///
/// Uses only Apple's Objective-C runtime (`<objc/runtime.h>`) and the verified
/// app symbols listed in `scripts/verify_symbols.py`. Installs:
///   - Reels video/carousel cell playback hooks -> caption overlay attach + activation
///   - Action-sheet / DS-menu rows -> "Jordanian Subtitles" settings entry
///   - Beegram SettingsViewController table hooks -> appended settings row
///
/// Installing hooks performs no UI and emits no logs, alerts, banners or toasts.
__attribute__((visibility("default")))
@interface IGRSUBBridge : NSObject

+ (instancetype)sharedBridge;

/// Idempotently installs all runtime hooks. Safe to call more than once.
- (void)installHooks;

@end

NS_ASSUME_NONNULL_END
