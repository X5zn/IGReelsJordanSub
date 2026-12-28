#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@class IGRSUBGeminiClient;

/// Native Dark/Light grouped UITableViewController containing only essential controls:
///   - Live caption size preview banner
///   - Master auto-translate toggle
///   - Secure Gemini API Key input + live latency connection tester
///   - Caption size segmented control (Small / Medium / Large)
///   - Reset caption vertical position
///   - Hidden Diagnostics Log toggle (OFF by default) with Copy & Clear
__attribute__((visibility("default")))
@interface IGRSUBSettingsViewController : UITableViewController

- (instancetype)initWithGeminiClient:(nullable IGRSUBGeminiClient *)geminiClient NS_DESIGNATED_INITIALIZER;
- (instancetype)init;

@end

NS_ASSUME_NONNULL_END
