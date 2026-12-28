#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@class IGRSUBCaptionView;

@protocol IGRSUBCaptionViewDelegate <NSObject>
- (void)captionViewDidRequestHideForCurrentMedia:(IGRSUBCaptionView *)captionView;
- (void)captionViewDidRequestToggleAutoTranslate:(IGRSUBCaptionView *)captionView;
- (void)captionViewDidRequestOpenSettings:(IGRSUBCaptionView *)captionView;
- (nullable UIViewController *)hostViewControllerForCaptionView:(IGRSUBCaptionView *)captionView;
@end

/// TikTok-grade RTL Arabic subtitle pill overlay (`rgba(12,12,14,0.62)`, continuous 10pt
/// corners, 0.14s crossfade, vertical drag-to-reposition with light haptics and clamped
/// persistence, single-tap native action sheet, and pass-through hit testing).
__attribute__((visibility("default")))
@interface IGRSUBCaptionView : UIView

@property (nonatomic, weak, nullable) id<IGRSUBCaptionViewDelegate> delegate;

/// Reserved space at the bottom of the superview (e.g., short-video metadata bar height).
@property (nonatomic, assign) CGFloat bottomInset;

/// Shows a minimal translucent pulsing micro-pill ("جاري الترجمة…").
- (void)showLoadingIndicator;

/// Displays a translated Arabic subtitle cue with a smooth 0.14s crossfade.
/// Passing an empty/nil string hides the pill cleanly.
- (void)showCaptionText:(nullable NSString *)text;

/// Immediately hides both the caption pill and loading micro-indicator.
- (void)hideAnimated:(BOOL)animated;

/// Re-applies font size and saved vertical offset from IGRSUBConfig.
- (void)applyCurrentConfig;

@end

NS_ASSUME_NONNULL_END
