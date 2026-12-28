#import "IGRSUBCaptionView.h"
#import "IGRSUBConfig.h"
#import <QuartzCore/QuartzCore.h>

static const CGFloat kIGRSUBPillCornerRadius = 10.0;
static const CGFloat kIGRSUBLoadingCornerRadius = 8.0;
static const CGFloat kIGRSUBMaxPillWidth = 340.0;
static const CGFloat kIGRSUBHorizontalScreenMargin = 24.0;
static const CGFloat kIGRSUBTopSafeExtra = 64.0;
static const NSTimeInterval kIGRSUBCrossfadeDuration = 0.14;
static NSString * const kIGRSUBPulseAnimationKey = @"com.igreelsjordansub.loadingPulse";

typedef NS_ENUM(NSInteger, IGRSUBCaptionDisplayMode) {
    IGRSUBCaptionDisplayModeHidden = 0,
    IGRSUBCaptionDisplayModeLoading = 1,
    IGRSUBCaptionDisplayModeCue = 2
};

@interface IGRSUBCaptionView ()
@property (nonatomic, strong) UIView *pillView;
@property (nonatomic, strong) UILabel *captionLabel;
@property (nonatomic, strong) UIView *loadingPillView;
@property (nonatomic, strong) UILabel *loadingLabel;

@property (nonatomic, strong) NSLayoutConstraint *pillBottomConstraint;
@property (nonatomic, strong) NSLayoutConstraint *pillMaxWidthConstraint;
@property (nonatomic, strong) NSLayoutConstraint *loadingBottomConstraint;

@property (nonatomic, strong) UIImpactFeedbackGenerator *impactGenerator;
@property (nonatomic, assign) IGRSUBCaptionDisplayMode displayMode;
@property (nonatomic, copy, nullable) NSString *currentText;
@property (nonatomic, assign) CGFloat dragStartOffset;
@property (nonatomic, assign) BOOL hitClampEdgeDuringDrag;
@end

@implementation IGRSUBCaptionView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _bottomInset = 168.0;
        _displayMode = IGRSUBCaptionDisplayModeHidden;
        [self commonInit];
    }
    return self;
}

- (nullable instancetype)initWithCoder:(NSCoder *)coder {
    self = [super initWithCoder:coder];
    if (self) {
        _bottomInset = 168.0;
        _displayMode = IGRSUBCaptionDisplayModeHidden;
        [self commonInit];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)commonInit {
    self.backgroundColor = [UIColor clearColor];
    self.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;
    self.accessibilityIdentifier = @"IGRSUBCaptionView";

    // Main Caption Pill
    _pillView = [[UIView alloc] init];
    _pillView.translatesAutoresizingMaskIntoConstraints = NO;
    _pillView.backgroundColor = [UIColor colorWithRed:12.0/255.0 green:12.0/255.0 blue:14.0/255.0 alpha:0.62];
    _pillView.layer.cornerRadius = kIGRSUBPillCornerRadius;
    _pillView.layer.cornerCurve = kCACornerCurveContinuous;
    _pillView.layer.borderWidth = 0.5;
    _pillView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.08].CGColor;
    _pillView.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;
    _pillView.alpha = 0.0;
    _pillView.hidden = YES;
    _pillView.isAccessibilityElement = YES;
    _pillView.accessibilityTraits = UIAccessibilityTraitButton;

    // Caption Label
    _captionLabel = [[UILabel alloc] init];
    _captionLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _captionLabel.numberOfLines = 0;
    _captionLabel.lineBreakMode = NSLineBreakByWordWrapping;
    _captionLabel.textAlignment = NSTextAlignmentCenter;
    _captionLabel.textColor = [UIColor whiteColor];
    _captionLabel.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;
    _captionLabel.layer.shadowColor = [UIColor blackColor].CGColor;
    _captionLabel.layer.shadowOpacity = 0.25f;
    _captionLabel.layer.shadowRadius = 2.0;
    _captionLabel.layer.shadowOffset = CGSizeMake(0.0, 1.0);
    [_pillView addSubview:_captionLabel];

    // Micro Loading Indicator Pill
    _loadingPillView = [[UIView alloc] init];
    _loadingPillView.translatesAutoresizingMaskIntoConstraints = NO;
    _loadingPillView.backgroundColor = [UIColor colorWithRed:12.0/255.0 green:12.0/255.0 blue:14.0/255.0 alpha:0.46];
    _loadingPillView.layer.cornerRadius = kIGRSUBLoadingCornerRadius;
    _loadingPillView.layer.cornerCurve = kCACornerCurveContinuous;
    _loadingPillView.layer.borderWidth = 0.5;
    _loadingPillView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.06].CGColor;
    _loadingPillView.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;
    _loadingPillView.alpha = 0.0;
    _loadingPillView.hidden = YES;
    _loadingPillView.userInteractionEnabled = NO;

    _loadingLabel = [[UILabel alloc] init];
    _loadingLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _loadingLabel.text = @"جاري الترجمة…";
    _loadingLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightMedium];
    _loadingLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.86];
    _loadingLabel.textAlignment = NSTextAlignmentCenter;
    _loadingLabel.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;
    [_loadingPillView addSubview:_loadingLabel];

    [self addSubview:_loadingPillView];
    [self addSubview:_pillView];

    CGFloat initialOffset = [self clampedVerticalOffset:[IGRSUBConfig sharedConfig].savedVerticalOffset];
    CGFloat initialBottom = -(_bottomInset + initialOffset);

    _pillBottomConstraint = [_pillView.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:initialBottom];
    _pillMaxWidthConstraint = [_pillView.widthAnchor constraintLessThanOrEqualToConstant:kIGRSUBMaxPillWidth];
    _loadingBottomConstraint = [_loadingPillView.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:initialBottom];

    [NSLayoutConstraint activateConstraints:@[
        // Main pill layout (padding: top/bottom 7pt, left/right 13pt)
        [_pillView.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        _pillBottomConstraint,
        _pillMaxWidthConstraint,
        [_pillView.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.leadingAnchor constant:kIGRSUBHorizontalScreenMargin],
        [_pillView.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor constant:-kIGRSUBHorizontalScreenMargin],

        [_captionLabel.topAnchor constraintEqualToAnchor:_pillView.topAnchor constant:7.0],
        [_captionLabel.bottomAnchor constraintEqualToAnchor:_pillView.bottomAnchor constant:-7.0],
        [_captionLabel.leadingAnchor constraintEqualToAnchor:_pillView.leadingAnchor constant:13.0],
        [_captionLabel.trailingAnchor constraintEqualToAnchor:_pillView.trailingAnchor constant:-13.0],

        // Loading pill layout
        [_loadingPillView.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        _loadingBottomConstraint,
        [_loadingLabel.topAnchor constraintEqualToAnchor:_loadingPillView.topAnchor constant:4.0],
        [_loadingLabel.bottomAnchor constraintEqualToAnchor:_loadingPillView.bottomAnchor constant:-4.0],
        [_loadingLabel.leadingAnchor constraintEqualToAnchor:_loadingPillView.leadingAnchor constant:10.0],
        [_loadingLabel.trailingAnchor constraintEqualToAnchor:_loadingPillView.trailingAnchor constant:-10.0],
    ]];

    // Gestures attached strictly to the pill so surrounding video touches pass straight through.
    UIPanGestureRecognizer *panGesture = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleVerticalPan:)];
    panGesture.maximumNumberOfTouches = 1;
    [_pillView addGestureRecognizer:panGesture];

    UITapGestureRecognizer *tapGesture = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handlePillTap:)];
    [tapGesture requireGestureRecognizerToFail:panGesture];
    [_pillView addGestureRecognizer:tapGesture];

    _impactGenerator = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleConfigDidChange:)
                                                 name:IGRSUBConfigDidChangeNotification
                                               object:nil];

    [self applyCurrentConfig];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (!self.window) {
        [self stopPulseAnimation];
    } else if (_displayMode == IGRSUBCaptionDisplayModeLoading) {
        [self startPulseAnimation];
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat availableWidth = MAX(120.0, CGRectGetWidth(self.bounds) - (kIGRSUBHorizontalScreenMargin * 2.0));
    CGFloat targetMaxWidth = MIN(availableWidth, kIGRSUBMaxPillWidth);
    if (fabs(_pillMaxWidthConstraint.constant - targetMaxWidth) > 0.5) {
        _pillMaxWidthConstraint.constant = targetMaxWidth;
    }
    [self updateVerticalAnchorConstantWithOffset:[IGRSUBConfig sharedConfig].savedVerticalOffset];
}

#pragma mark - Pass-through Hit Testing

- (BOOL)pointInside:(CGPoint)point withEvent:(nullable UIEvent *)event {
    if (_displayMode != IGRSUBCaptionDisplayModeCue || _pillView.hidden || _pillView.alpha <= 0.01) {
        return NO;
    }
    CGPoint pillPoint = [self convertPoint:point toView:_pillView];
    CGRect expandedBounds = CGRectInset(_pillView.bounds, -6.0, -6.0);
    return CGRectContainsPoint(expandedBounds, pillPoint) && [super pointInside:point withEvent:event];
}

#pragma mark - Configuration & Geometry

- (void)setBottomInset:(CGFloat)bottomInset {
    CGFloat safeInset = MAX(40.0, isfinite(bottomInset) ? bottomInset : 168.0);
    if (fabs(_bottomInset - safeInset) > 0.5) {
        _bottomInset = safeInset;
        [self updateVerticalAnchorConstantWithOffset:[IGRSUBConfig sharedConfig].savedVerticalOffset];
    }
}

- (CGFloat)maximumAllowedOffset {
    CGFloat height = CGRectGetHeight(self.bounds);
    if (height <= 0.0) {
        return 420.0;
    }
    CGFloat topLimit = self.safeAreaInsets.top + kIGRSUBTopSafeExtra;
    CGFloat pillHeight = MAX(44.0, CGRectGetHeight(_pillView.bounds));
    CGFloat maxOff = height - _bottomInset - topLimit - pillHeight;
    return MAX(0.0, maxOff);
}

- (CGFloat)clampedVerticalOffset:(CGFloat)rawOffset {
    if (!isfinite(rawOffset)) {
        return 0.0;
    }
    CGFloat maxOffset = [self maximumAllowedOffset];
    return MAX(0.0, MIN(maxOffset, rawOffset));
}

- (void)updateVerticalAnchorConstantWithOffset:(CGFloat)rawOffset {
    CGFloat clamped = [self clampedVerticalOffset:rawOffset];
    CGFloat constant = -(_bottomInset + clamped);
    _pillBottomConstraint.constant = constant;
    _loadingBottomConstraint.constant = constant;
}

- (NSAttributedString *)attributedTextForCue:(NSString *)text {
    CGFloat fontSize = [IGRSUBConfig sharedConfig].captionFontSize;
    UIFont *font = [UIFont systemFontOfSize:fontSize weight:UIFontWeightSemibold];

    NSMutableParagraphStyle *style = [[NSMutableParagraphStyle alloc] init];
    style.lineSpacing = 3.0;
    style.alignment = NSTextAlignmentCenter;
    style.baseWritingDirection = NSWritingDirectionRightToLeft;
    style.lineBreakMode = NSLineBreakByWordWrapping;

    return [[NSAttributedString alloc] initWithString:text
                                           attributes:@{
                                               NSFontAttributeName: font,
                                               NSForegroundColorAttributeName: [UIColor whiteColor],
                                               NSParagraphStyleAttributeName: style
                                           }];
}

- (void)applyCurrentConfig {
    void (^work)(void) = ^{
        if (self.currentText.length > 0 && self.displayMode == IGRSUBCaptionDisplayModeCue) {
            self.captionLabel.attributedText = [self attributedTextForCue:self.currentText];
        }
        [self updateVerticalAnchorConstantWithOffset:[IGRSUBConfig sharedConfig].savedVerticalOffset];
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

- (void)handleConfigDidChange:(NSNotification *)note {
    (void)note;
    [self applyCurrentConfig];
}

#pragma mark - Display States

- (void)startPulseAnimation {
    if ([_loadingPillView.layer animationForKey:kIGRSUBPulseAnimationKey]) {
        return;
    }
    CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"opacity"];
    pulse.fromValue = @(0.42);
    pulse.toValue = @(0.78);
    pulse.duration = 0.72;
    pulse.autoreverses = YES;
    pulse.repeatCount = HUGE_VALF;
    pulse.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [_loadingPillView.layer addAnimation:pulse forKey:kIGRSUBPulseAnimationKey];
}

- (void)stopPulseAnimation {
    [_loadingPillView.layer removeAnimationForKey:kIGRSUBPulseAnimationKey];
}

- (void)showLoadingIndicator {
    NSAssert([NSThread isMainThread], @"IGRSUBCaptionView UI updates must run on main thread");
    if (_displayMode == IGRSUBCaptionDisplayModeLoading) {
        return;
    }
    _displayMode = IGRSUBCaptionDisplayModeLoading;
    _currentText = nil;

    _pillView.hidden = YES;
    _pillView.alpha = 0.0;

    _loadingPillView.hidden = NO;
    [UIView animateWithDuration:kIGRSUBCrossfadeDuration
                          delay:0.0
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self.loadingPillView.alpha = 0.72;
    } completion:^(BOOL finished) {
        (void)finished;
        if (self.displayMode == IGRSUBCaptionDisplayModeLoading) {
            [self startPulseAnimation];
        }
    }];
}

- (void)showCaptionText:(nullable NSString *)text {
    NSAssert([NSThread isMainThread], @"IGRSUBCaptionView UI updates must run on main thread");
    NSString *trimmed = [(text ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) {
        [self hideAnimated:YES];
        return;
    }

    BOOL textChanged = !([_currentText isEqualToString:trimmed] && _displayMode == IGRSUBCaptionDisplayModeCue);
    if (!textChanged) {
        return;
    }

    BOOL comingFromNonCue = (_displayMode != IGRSUBCaptionDisplayModeCue);
    _displayMode = IGRSUBCaptionDisplayModeCue;
    _currentText = [trimmed copy];
    _pillView.accessibilityLabel = trimmed;

    [self stopPulseAnimation];
    if (!_loadingPillView.hidden) {
        [UIView animateWithDuration:kIGRSUBCrossfadeDuration
                              delay:0.0
                            options:UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            self.loadingPillView.alpha = 0.0;
        } completion:^(BOOL finished) {
            (void)finished;
            if (self.displayMode != IGRSUBCaptionDisplayModeLoading) {
                self.loadingPillView.hidden = YES;
            }
        }];
    }

    NSAttributedString *attributed = [self attributedTextForCue:trimmed];
    if (comingFromNonCue) {
        _captionLabel.attributedText = attributed;
        _pillView.hidden = NO;
        [self layoutIfNeeded];
        [UIView animateWithDuration:kIGRSUBCrossfadeDuration
                              delay:0.0
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            self.pillView.alpha = 1.0;
        } completion:nil];
    } else {
        [UIView transitionWithView:_pillView
                          duration:kIGRSUBCrossfadeDuration
                           options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                        animations:^{
            self.captionLabel.attributedText = attributed;
        } completion:nil];
    }
}

- (void)hideAnimated:(BOOL)animated {
    NSAssert([NSThread isMainThread], @"IGRSUBCaptionView UI updates must run on main thread");
    _displayMode = IGRSUBCaptionDisplayModeHidden;
    _currentText = nil;
    [self stopPulseAnimation];

    if (!animated) {
        _pillView.alpha = 0.0;
        _pillView.hidden = YES;
        _loadingPillView.alpha = 0.0;
        _loadingPillView.hidden = YES;
        return;
    }

    [UIView animateWithDuration:kIGRSUBCrossfadeDuration
                          delay:0.0
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self.pillView.alpha = 0.0;
        self.loadingPillView.alpha = 0.0;
    } completion:^(BOOL finished) {
        (void)finished;
        if (self.displayMode == IGRSUBCaptionDisplayModeHidden) {
            self.pillView.hidden = YES;
            self.loadingPillView.hidden = YES;
        }
    }];
}

#pragma mark - Gestures & Native Action Sheet

- (void)handleVerticalPan:(UIPanGestureRecognizer *)gesture {
    CGPoint translation = [gesture translationInView:self];

    switch (gesture.state) {
        case UIGestureRecognizerStateBegan: {
            _dragStartOffset = [self clampedVerticalOffset:[IGRSUBConfig sharedConfig].savedVerticalOffset];
            _hitClampEdgeDuringDrag = NO;
            [_impactGenerator prepare];
            [_impactGenerator impactOccurred];
            [UIView animateWithDuration:0.12 animations:^{
                self.pillView.transform = CGAffineTransformMakeScale(1.02, 1.02);
                self.pillView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.28].CGColor;
            }];
            break;
        }
        case UIGestureRecognizerStateChanged: {
            CGFloat proposed = _dragStartOffset - translation.y;
            CGFloat maxOffset = [self maximumAllowedOffset];
            BOOL hitEdge = (proposed <= 0.0 || proposed >= maxOffset);
            if (hitEdge && !_hitClampEdgeDuringDrag) {
                [_impactGenerator impactOccurred];
            }
            _hitClampEdgeDuringDrag = hitEdge;
            [self updateVerticalAnchorConstantWithOffset:proposed];
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            CGFloat finalOffset = [self clampedVerticalOffset:(_dragStartOffset - translation.y)];
            [self updateVerticalAnchorConstantWithOffset:finalOffset];
            [IGRSUBConfig sharedConfig].savedVerticalOffset = finalOffset;
            [UIView animateWithDuration:0.14 animations:^{
                self.pillView.transform = CGAffineTransformIdentity;
                self.pillView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.08].CGColor;
            }];
            break;
        }
        default:
            break;
    }
}

- (void)handlePillTap:(UITapGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateEnded || _displayMode != IGRSUBCaptionDisplayModeCue) {
        return;
    }

    UIViewController *hostVC = [self.delegate hostViewControllerForCaptionView:self];
    if (!hostVC) {
        return;
    }

    BOOL autoEnabled = [IGRSUBConfig sharedConfig].autoTranslateEnabled;
    NSString *toggleTitle = autoEnabled ? @"تعطيل الترجمة التلقائية" : @"تفعيل الترجمة التلقائية";

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"الترجمة التلقائية (الأردنية)"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    sheet.view.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;

    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"إخفاء الترجمة لهذا الفيديو"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        (void)action;
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf) {
            [strongSelf.delegate captionViewDidRequestHideForCurrentMedia:strongSelf];
        }
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:toggleTitle
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        (void)action;
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf) {
            [strongSelf.delegate captionViewDidRequestToggleAutoTranslate:strongSelf];
        }
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"إعدادات الترجمة"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        (void)action;
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf) {
            [strongSelf.delegate captionViewDidRequestOpenSettings:strongSelf];
        }
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"إلغاء"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];

    UIPopoverPresentationController *popover = sheet.popoverPresentationController;
    if (popover) {
        popover.sourceView = _pillView;
        popover.sourceRect = _pillView.bounds;
    }

    [hostVC presentViewController:sheet animated:YES completion:nil];
}

@end
