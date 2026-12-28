#import "IGRSUBSettingsViewController.h"
#import "IGRSUBConfig.h"
#import "IGRSUBGeminiClient.h"
#import "IGRSUBLogger.h"
#import <QuartzCore/QuartzCore.h>

typedef NS_ENUM(NSInteger, IGRSUBSettingsSection) {
    IGRSUBSettingsSectionGeneral = 0,
    IGRSUBSettingsSectionGemini = 1,
    IGRSUBSettingsSectionAppearance = 2,
    IGRSUBSettingsSectionDiagnostics = 3,
    IGRSUBSettingsSectionCount = 4
};

typedef NS_ENUM(NSInteger, IGRSUBKeyTestState) {
    IGRSUBKeyTestStateIdle = 0,
    IGRSUBKeyTestStateTesting = 1,
    IGRSUBKeyTestStateSuccess = 2,
    IGRSUBKeyTestStateFailure = 3
};

static NSString * const kIGRSUBSamplePreviewText = @"شوف شو صار لما جرّبنا هاي الطريقة";

@interface IGRSUBSettingsViewController () <UITextViewDelegate>
@property (nonatomic, strong) IGRSUBGeminiClient *geminiClient;
@property (nonatomic, strong, nullable) id<IGRSUBCancellable> activeKeyTestToken;

// Live Preview Banner
@property (nonatomic, strong) UIView *headerContainer;
@property (nonatomic, strong) UIView *previewBanner;
@property (nonatomic, strong) CAGradientLayer *previewGradientLayer;
@property (nonatomic, strong) UILabel *previewPillLabel;

// Reusable controls
@property (nonatomic, strong) UISwitch *masterSwitch;
@property (nonatomic, strong) UITextView *apiKeysTextView;
@property (nonatomic, strong) UILabel *keyCountLabel;
@property (nonatomic, strong) UISegmentedControl *sizeControl;
@property (nonatomic, strong) UISwitch *diagnosticsSwitch;
@property (nonatomic, strong) UITextView *logTextView;

@property (nonatomic, assign) IGRSUBKeyTestState keyTestState;
@property (nonatomic, assign) NSInteger keyTestHealthyCount;
@property (nonatomic, assign) NSInteger keyTestTotalCount;
@property (nonatomic, assign) NSInteger keyTestLatencyMs;
@property (nonatomic, copy, nullable) NSString *keyTestErrorText;
@property (nonatomic, assign) CGFloat lastHeaderWidth;
@end

@implementation IGRSUBSettingsViewController

- (instancetype)init {
    return [self initWithGeminiClient:nil];
}

- (instancetype)initWithStyle:(UITableViewStyle)style {
    (void)style;
    return [self initWithGeminiClient:nil];
}

- (nullable instancetype)initWithCoder:(NSCoder *)coder {
    (void)coder;
    return [self initWithGeminiClient:nil];
}

- (instancetype)initWithGeminiClient:(nullable IGRSUBGeminiClient *)geminiClient {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _geminiClient = geminiClient ?: [[IGRSUBGeminiClient alloc] init];
        _keyTestState = IGRSUBKeyTestStateIdle;
    }
    return self;
}

- (void)dealloc {
    [_activeKeyTestToken cancel];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = @"ترجمة الريلز • الأردنية";
    self.view.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;
    self.tableView.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;
    self.tableView.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;

    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"تم"
                                                                             style:UIBarButtonItemStyleDone
                                                                            target:self
                                                                            action:@selector(dismissSettings)];

    [self buildControls];
    [self buildPreviewHeader];
    [self syncControlsFromConfig];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleConfigDidChange:)
                                                 name:IGRSUBConfigDidChangeNotification
                                               object:nil];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self saveAPIKeyFromField];
    [_activeKeyTestToken cancel];
    _activeKeyTestToken = nil;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat targetWidth = CGRectGetWidth(self.tableView.bounds);
    if (targetWidth > 0.0 && fabs(targetWidth - _lastHeaderWidth) > 0.5) {
        _lastHeaderWidth = targetWidth;
        _headerContainer.frame = CGRectMake(0.0, 0.0, targetWidth, 152.0);
        self.tableView.tableHeaderView = _headerContainer;
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _previewGradientLayer.frame = _previewBanner.bounds;
    [CATransaction commit];
}

#pragma mark - UI Construction

- (void)buildControls {
    _masterSwitch = [[UISwitch alloc] init];
    [_masterSwitch addTarget:self action:@selector(masterSwitchChanged:) forControlEvents:UIControlEventValueChanged];

    _apiKeysTextView = [[UITextView alloc] init];
    _apiKeysTextView.translatesAutoresizingMaskIntoConstraints = NO;
    _apiKeysTextView.autocorrectionType = UITextAutocorrectionTypeNo;
    _apiKeysTextView.autocapitalizationType = UITextAutocapitalizationTypeNone;
    _apiKeysTextView.spellCheckingType = UITextSpellCheckingTypeNo;
    _apiKeysTextView.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightRegular];
    _apiKeysTextView.textColor = [UIColor labelColor];
    _apiKeysTextView.backgroundColor = [UIColor tertiarySystemFillColor];
    _apiKeysTextView.layer.cornerRadius = 8.0;
    _apiKeysTextView.layer.cornerCurve = kCACornerCurveContinuous;
    _apiKeysTextView.textAlignment = NSTextAlignmentLeft;
    _apiKeysTextView.semanticContentAttribute = UISemanticContentAttributeForceLeftToRight;
    _apiKeysTextView.textContainerInset = UIEdgeInsetsMake(8.0, 8.0, 8.0, 8.0);
    _apiKeysTextView.delegate = self;
    [_apiKeysTextView.heightAnchor constraintEqualToConstant:74.0].active = YES;

    _keyCountLabel = [[UILabel alloc] init];
    _keyCountLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _keyCountLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
    _keyCountLabel.textColor = [UIColor systemGreenColor];
    _keyCountLabel.textAlignment = NSTextAlignmentRight;

    _sizeControl = [[UISegmentedControl alloc] initWithItems:@[@"صغير", @"وسط", @"كبير"]];
    _sizeControl.translatesAutoresizingMaskIntoConstraints = NO;
    [_sizeControl addTarget:self action:@selector(sizeControlChanged:) forControlEvents:UIControlEventValueChanged];

    _diagnosticsSwitch = [[UISwitch alloc] init];
    [_diagnosticsSwitch addTarget:self action:@selector(diagnosticsSwitchChanged:) forControlEvents:UIControlEventValueChanged];

    _logTextView = [[UITextView alloc] init];
    _logTextView.translatesAutoresizingMaskIntoConstraints = NO;
    _logTextView.editable = NO;
    _logTextView.selectable = YES;
    _logTextView.backgroundColor = [UIColor colorWithRed:24.0/255.0 green:24.0/255.0 blue:28.0/255.0 alpha:1.0];
    _logTextView.textColor = [UIColor colorWithRed:183.0/255.0 green:245.0/255.0 blue:197.0/255.0 alpha:1.0];
    _logTextView.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightRegular];
    _logTextView.layer.cornerRadius = 8.0;
    _logTextView.layer.cornerCurve = kCACornerCurveContinuous;
    _logTextView.textAlignment = NSTextAlignmentLeft;
    _logTextView.semanticContentAttribute = UISemanticContentAttributeForceLeftToRight;
    _logTextView.textContainerInset = UIEdgeInsetsMake(8.0, 8.0, 8.0, 8.0);
    [_logTextView.heightAnchor constraintEqualToConstant:130.0].active = YES;
}

- (void)buildPreviewHeader {
    _headerContainer = [[UIView alloc] initWithFrame:CGRectMake(0.0, 0.0, 390.0, 152.0)];
    _headerContainer.backgroundColor = [UIColor clearColor];

    _previewBanner = [[UIView alloc] init];
    _previewBanner.translatesAutoresizingMaskIntoConstraints = NO;
    _previewBanner.backgroundColor = [UIColor colorWithRed:24.0/255.0 green:28.0/255.0 blue:40.0/255.0 alpha:1.0];
    _previewBanner.layer.cornerRadius = 14.0;
    _previewBanner.layer.cornerCurve = kCACornerCurveContinuous;
    _previewBanner.clipsToBounds = YES;
    [_headerContainer addSubview:_previewBanner];

    _previewGradientLayer = [CAGradientLayer layer];
    _previewGradientLayer.colors = @[
        (id)[UIColor colorWithRed:28.0/255.0 green:36.0/255.0 blue:52.0/255.0 alpha:1.0].CGColor,
        (id)[UIColor colorWithRed:16.0/255.0 green:16.0/255.0 blue:20.0/255.0 alpha:1.0].CGColor
    ];
    _previewGradientLayer.startPoint = CGPointMake(0.0, 0.0);
    _previewGradientLayer.endPoint = CGPointMake(1.0, 1.0);
    _previewGradientLayer.frame = CGRectMake(0.0, 0.0, 358.0, 132.0);
    [_previewBanner.layer insertSublayer:_previewGradientLayer atIndex:0];

    UILabel *tagLabel = [[UILabel alloc] init];
    tagLabel.translatesAutoresizingMaskIntoConstraints = NO;
    tagLabel.text = @"معاينة مباشرة";
    tagLabel.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightSemibold];
    tagLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.75];
    tagLabel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.35];
    tagLabel.textAlignment = NSTextAlignmentCenter;
    tagLabel.layer.cornerRadius = 6.0;
    tagLabel.clipsToBounds = YES;
    [_previewBanner addSubview:tagLabel];

    UIView *pill = [[UIView alloc] init];
    pill.translatesAutoresizingMaskIntoConstraints = NO;
    pill.backgroundColor = [UIColor colorWithRed:12.0/255.0 green:12.0/255.0 blue:14.0/255.0 alpha:0.62];
    pill.layer.cornerRadius = 10.0;
    pill.layer.cornerCurve = kCACornerCurveContinuous;
    pill.layer.borderWidth = 0.5;
    pill.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.08].CGColor;
    [_previewBanner addSubview:pill];

    _previewPillLabel = [[UILabel alloc] init];
    _previewPillLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _previewPillLabel.numberOfLines = 2;
    _previewPillLabel.textAlignment = NSTextAlignmentCenter;
    _previewPillLabel.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;
    _previewPillLabel.textColor = [UIColor whiteColor];
    [pill addSubview:_previewPillLabel];

    [NSLayoutConstraint activateConstraints:@[
        [_previewBanner.topAnchor constraintEqualToAnchor:_headerContainer.topAnchor constant:12.0],
        [_previewBanner.bottomAnchor constraintEqualToAnchor:_headerContainer.bottomAnchor constant:-8.0],
        [_previewBanner.leadingAnchor constraintEqualToAnchor:_headerContainer.leadingAnchor constant:16.0],
        [_previewBanner.trailingAnchor constraintEqualToAnchor:_headerContainer.trailingAnchor constant:-16.0],

        [tagLabel.topAnchor constraintEqualToAnchor:_previewBanner.topAnchor constant:9.0],
        [tagLabel.trailingAnchor constraintEqualToAnchor:_previewBanner.trailingAnchor constant:-11.0],
        [tagLabel.widthAnchor constraintGreaterThanOrEqualToConstant:78.0],
        [tagLabel.heightAnchor constraintEqualToConstant:20.0],

        [pill.centerXAnchor constraintEqualToAnchor:_previewBanner.centerXAnchor],
        [pill.centerYAnchor constraintEqualToAnchor:_previewBanner.centerYAnchor constant:6.0],
        [pill.leadingAnchor constraintGreaterThanOrEqualToAnchor:_previewBanner.leadingAnchor constant:16.0],
        [pill.trailingAnchor constraintLessThanOrEqualToAnchor:_previewBanner.trailingAnchor constant:-16.0],

        [_previewPillLabel.topAnchor constraintEqualToAnchor:pill.topAnchor constant:7.0],
        [_previewPillLabel.bottomAnchor constraintEqualToAnchor:pill.bottomAnchor constant:-7.0],
        [_previewPillLabel.leadingAnchor constraintEqualToAnchor:pill.leadingAnchor constant:13.0],
        [_previewPillLabel.trailingAnchor constraintEqualToAnchor:pill.trailingAnchor constant:-13.0],
    ]];

    self.tableView.tableHeaderView = _headerContainer;
}

#pragma mark - State Sync

- (void)syncControlsFromConfig {
    IGRSUBConfig *cfg = [IGRSUBConfig sharedConfig];
    _masterSwitch.on = cfg.autoTranslateEnabled;
    if (!_apiKeysTextView.isFirstResponder) {
        _apiKeysTextView.text = [cfg.apiKeys componentsJoinedByString:@"\n"];
    }
    [self updateKeyCountBadgeWithCount:cfg.apiKeys.count];
    _sizeControl.selectedSegmentIndex = (NSInteger)cfg.captionSize;
    _diagnosticsSwitch.on = cfg.diagnosticsEnabled;
    _logTextView.text = [[IGRSUBLogger sharedLogger] formattedLogText];
    [self updatePreviewFont];
}

- (void)updateKeyCountBadgeWithCount:(NSUInteger)count {
    if (count == 0) {
        _keyCountLabel.text = @"لا توجد مفاتيح مضافة";
        _keyCountLabel.textColor = [UIColor secondaryLabelColor];
    } else {
        _keyCountLabel.text = [NSString stringWithFormat:@"%lu مفاتيح نشطة • تدوير تلقائي", (unsigned long)count];
        _keyCountLabel.textColor = [UIColor systemGreenColor];
    }
}

- (void)updatePreviewFont {
    CGFloat size = [IGRSUBConfig sharedConfig].captionFontSize;
    NSMutableParagraphStyle *style = [[NSMutableParagraphStyle alloc] init];
    style.lineSpacing = 3.0;
    style.alignment = NSTextAlignmentCenter;
    style.baseWritingDirection = NSWritingDirectionRightToLeft;

    _previewPillLabel.attributedText = [[NSAttributedString alloc]
        initWithString:kIGRSUBSamplePreviewText
            attributes:@{
                NSFontAttributeName: [UIFont systemFontOfSize:size weight:UIFontWeightSemibold],
                NSForegroundColorAttributeName: [UIColor whiteColor],
                NSParagraphStyleAttributeName: style
            }];
}

- (void)handleConfigDidChange:(NSNotification *)note {
    (void)note;
    [self syncControlsFromConfig];
    NSIndexPath *resetRow = [NSIndexPath indexPathForRow:1 inSection:IGRSUBSettingsSectionAppearance];
    if ([self.tableView numberOfRowsInSection:IGRSUBSettingsSectionAppearance] > 1) {
        [self.tableView reloadRowsAtIndexPaths:@[resetRow] withRowAnimation:UITableViewRowAnimationNone];
    }
}

#pragma mark - Actions

- (void)dismissSettings {
    [self saveAPIKeyFromField];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)masterSwitchChanged:(UISwitch *)sender {
    [IGRSUBConfig sharedConfig].autoTranslateEnabled = sender.isOn;
}

- (void)textViewDidChange:(UITextView *)textView {
    if (textView != _apiKeysTextView) return;
    NSArray<NSString *> *parsed = [IGRSUBConfig parseAPIKeysFromString:textView.text];
    [self updateKeyCountBadgeWithCount:parsed.count];
    if (_keyTestState != IGRSUBKeyTestStateIdle) {
        _keyTestState = IGRSUBKeyTestStateIdle;
        [self reloadTestKeyRow];
    }
}

- (void)textViewDidEndEditing:(UITextView *)textView {
    if (textView == _apiKeysTextView) [self saveAPIKeyFromField];
}

- (void)saveAPIKeyFromField {
    [IGRSUBConfig sharedConfig].apiKeys = [IGRSUBConfig parseAPIKeysFromString:_apiKeysTextView.text];
}

- (void)sizeControlChanged:(UISegmentedControl *)sender {
    IGRSUBCaptionSize size = (IGRSUBCaptionSize)sender.selectedSegmentIndex;
    [IGRSUBConfig sharedConfig].captionSize = size;
    [self updatePreviewFont];
}

- (void)diagnosticsSwitchChanged:(UISwitch *)sender {
    [IGRSUBConfig sharedConfig].diagnosticsEnabled = sender.isOn;
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:IGRSUBSettingsSectionDiagnostics]
                  withRowAnimation:UITableViewRowAnimationAutomatic];
}

- (void)runAPIKeyTest {
    [self.view endEditing:YES];
    [self saveAPIKeyFromField];

    [_activeKeyTestToken cancel];
    _keyTestState = IGRSUBKeyTestStateTesting;
    _keyTestErrorText = nil;
    [self reloadTestKeyRow];

    NSArray<NSString *> *keys = [IGRSUBConfig sharedConfig].apiKeys;
    __weak typeof(self) weakSelf = self;
    _activeKeyTestToken = [_geminiClient testAllAPIKeys:keys
                                             completion:^(NSInteger healthyCount, NSInteger totalCount, NSInteger fastestLatencyMs, NSString * _Nullable errorMessage) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.activeKeyTestToken = nil;
        strongSelf.keyTestHealthyCount = healthyCount;
        strongSelf.keyTestTotalCount = totalCount;
        strongSelf.keyTestLatencyMs = fastestLatencyMs;
        strongSelf.keyTestErrorText = errorMessage;
        strongSelf.keyTestState = (healthyCount > 0) ? IGRSUBKeyTestStateSuccess : IGRSUBKeyTestStateFailure;
        [strongSelf reloadTestKeyRow];
        if ([IGRSUBConfig sharedConfig].diagnosticsEnabled) {
            strongSelf.logTextView.text = [[IGRSUBLogger sharedLogger] formattedLogText];
        }
    }];
}

- (void)reloadTestKeyRow {
    NSIndexPath *ip = [NSIndexPath indexPathForRow:1 inSection:IGRSUBSettingsSectionGemini];
    if ([self.tableView numberOfRowsInSection:IGRSUBSettingsSectionGemini] > 1) {
        [self.tableView reloadRowsAtIndexPaths:@[ip] withRowAnimation:UITableViewRowAnimationNone];
    }
}

#pragma mark - UITableViewDataSource

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    (void)tableView;
    return IGRSUBSettingsSectionCount;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    switch ((IGRSUBSettingsSection)section) {
        case IGRSUBSettingsSectionGeneral:
            return 1;
        case IGRSUBSettingsSectionGemini:
            return 2;
        case IGRSUBSettingsSectionAppearance:
            return 3;
        case IGRSUBSettingsSectionDiagnostics:
            return [IGRSUBConfig sharedConfig].diagnosticsEnabled ? 3 : 1;
        default:
            return 0;
    }
}

- (nullable NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    (void)tableView;
    switch ((IGRSUBSettingsSection)section) {
        case IGRSUBSettingsSectionGeneral:
            return @"عام";
        case IGRSUBSettingsSectionGemini:
            return @"Google Gemini Flash";
        case IGRSUBSettingsSectionAppearance:
            return @"المظهر";
        case IGRSUBSettingsSectionDiagnostics:
            return @"التشخيص";
        default:
            return nil;
    }
}

- (nullable NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    (void)tableView;
    switch ((IGRSUBSettingsSection)section) {
        case IGRSUBSettingsSectionGeneral:
            return @"تُتخطى تلقائياً الفيديوهات العربية ومقاطع الموسيقى بدون كلام.";
        case IGRSUBSettingsSectionGemini:
            return @"أضف مفتاحاً واحداً أو أكثر (مفتاح في كل سطر) لمضاعفة الحصة وتفادي حدود 429 مع تدوير تلقائي وبث SSE فوري.";
        default:
            return nil;
    }
}

- (UIView *)buildStatusPillView {
    UILabel *pill = [[UILabel alloc] init];
    pill.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
    pill.textAlignment = NSTextAlignmentCenter;
    pill.layer.cornerRadius = 11.0;
    pill.layer.masksToBounds = YES;
    pill.semanticContentAttribute = UISemanticContentAttributeForceLeftToRight;

    switch (_keyTestState) {
        case IGRSUBKeyTestStateSuccess: {
            pill.text = [NSString stringWithFormat:@"  ✓ %ld/%ld • %ldms  ", (long)_keyTestHealthyCount, (long)_keyTestTotalCount, (long)_keyTestLatencyMs];
            pill.textColor = [UIColor systemGreenColor];
            pill.backgroundColor = [[UIColor systemGreenColor] colorWithAlphaComponent:0.16];
            break;
        }
        case IGRSUBKeyTestStateFailure: {
            NSString *msg = _keyTestErrorText.length > 26
                ? [[_keyTestErrorText substringToIndex:26] stringByAppendingString:@"…"]
                : (_keyTestErrorText ?: @"Failed");
            pill.text = [NSString stringWithFormat:@"  ✗ %@  ", msg];
            pill.textColor = [UIColor systemRedColor];
            pill.backgroundColor = [[UIColor systemRedColor] colorWithAlphaComponent:0.16];
            break;
        }
        default:
            return nil;
    }

    [pill sizeToFit];
    CGRect frame = pill.frame;
    frame.size.height = 24.0;
    pill.frame = frame;
    return pill;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView;
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    cell.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    cell.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;

    IGRSUBSettingsSection section = (IGRSUBSettingsSection)indexPath.section;

    if (section == IGRSUBSettingsSectionGeneral) {
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.textLabel.text = @"الترجمة التلقائية للفيديوهات الأجنبية";
        cell.textLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightRegular];
        cell.accessoryView = _masterSwitch;
        return cell;
    }

    if (section == IGRSUBSettingsSectionGemini) {
        if (indexPath.row == 0) {
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            [cell.contentView addSubview:_apiKeysTextView];
            [cell.contentView addSubview:_keyCountLabel];
            [NSLayoutConstraint activateConstraints:@[
                [_apiKeysTextView.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:8.0],
                [_apiKeysTextView.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:12.0],
                [_apiKeysTextView.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-12.0],

                [_keyCountLabel.topAnchor constraintEqualToAnchor:_apiKeysTextView.bottomAnchor constant:6.0],
                [_keyCountLabel.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:14.0],
                [_keyCountLabel.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-14.0],
                [_keyCountLabel.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-8.0],
            ]];
            return cell;
        }

        cell.textLabel.text = @"اختبار كل المفاتيح";
        cell.textLabel.textColor = [UIColor systemBlueColor];
        cell.textLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium];
        if (_keyTestState == IGRSUBKeyTestStateTesting) {
            UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
            [spinner startAnimating];
            cell.accessoryView = spinner;
        } else {
            cell.accessoryView = [self buildStatusPillView];
        }
        return cell;
    }

    if (section == IGRSUBSettingsSectionAppearance) {
        if (indexPath.row == 0) {
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            UILabel *title = [[UILabel alloc] init];
            title.translatesAutoresizingMaskIntoConstraints = NO;
            title.text = @"حجم الخط";
            title.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightRegular];
            title.textColor = [UIColor labelColor];
            [cell.contentView addSubview:title];
            [cell.contentView addSubview:_sizeControl];
            [NSLayoutConstraint activateConstraints:@[
                [title.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:10.0],
                [title.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16.0],
                [title.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16.0],

                [_sizeControl.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:8.0],
                [_sizeControl.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16.0],
                [_sizeControl.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16.0],
                [_sizeControl.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-12.0],
            ]];
            return cell;
        }

        if (indexPath.row == 1) {
            cell.textLabel.text = @"إعادة ضبط موقع الترجمة";
            cell.textLabel.textColor = [UIColor systemBlueColor];
            cell.textLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightRegular];
            CGFloat offset = [IGRSUBConfig sharedConfig].savedVerticalOffset;
            cell.detailTextLabel.text = (fabs(offset) < 0.5) ? @"افتراضي" : [NSString stringWithFormat:@"+%.0f pt", offset];
            return cell;
        }

        cell.textLabel.text = @"مسح الكاش المحفوظ";
        cell.textLabel.textColor = [UIColor systemRedColor];
        cell.textLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightRegular];
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%lu videos", (unsigned long)[_geminiClient cachedVideoCount]];
        return cell;
    }

    // Diagnostics section
    if (indexPath.row == 0) {
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.textLabel.text = @"وضع التشخيص المخفي";
        cell.textLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightRegular];
        cell.accessoryView = _diagnosticsSwitch;
        return cell;
    }

    if (indexPath.row == 1) {
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        _logTextView.text = [[IGRSUBLogger sharedLogger] formattedLogText];
        [cell.contentView addSubview:_logTextView];
        [NSLayoutConstraint activateConstraints:@[
            [_logTextView.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:8.0],
            [_logTextView.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-8.0],
            [_logTextView.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:12.0],
            [_logTextView.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-12.0],
        ]];
        return cell;
    }

    cell.textLabel.text = @"نسخ السجل • مسح السجل";
    cell.textLabel.textColor = [UIColor systemBlueColor];
    cell.textLabel.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightMedium];
    cell.textLabel.textAlignment = NSTextAlignmentCenter;
    return cell;
}

#pragma mark - UITableViewDelegate

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    IGRSUBSettingsSection section = (IGRSUBSettingsSection)indexPath.section;

    if (section == IGRSUBSettingsSectionGemini && indexPath.row == 1) {
        [self runAPIKeyTest];
        return;
    }

    if (section == IGRSUBSettingsSectionAppearance && indexPath.row == 1) {
        [[IGRSUBConfig sharedConfig] resetCaptionPosition];
        [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
        return;
    }

    if (section == IGRSUBSettingsSectionAppearance && indexPath.row == 2) {
        [_geminiClient clearCache];
        [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
        return;
    }

    if (section == IGRSUBSettingsSectionDiagnostics && indexPath.row == 2) {
        UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"سجل التشخيص"
                                                                       message:nil
                                                                preferredStyle:UIAlertControllerStyleActionSheet];
        __weak typeof(self) weakSelf = self;
        [sheet addAction:[UIAlertAction actionWithTitle:@"نسخ السجل" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
            (void)action;
            [UIPasteboard generalPasteboard].string = [[IGRSUBLogger sharedLogger] formattedLogText];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"مسح السجل" style:UIAlertActionStyleDestructive handler:^(UIAlertAction * _Nonnull action) {
            (void)action;
            [[IGRSUBLogger sharedLogger] clear];
            weakSelf.logTextView.text = [[IGRSUBLogger sharedLogger] formattedLogText];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"إلغاء" style:UIAlertActionStyleCancel handler:nil]];
        if (sheet.popoverPresentationController) {
            UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
            sheet.popoverPresentationController.sourceView = cell ?: self.view;
            sheet.popoverPresentationController.sourceRect = cell ? cell.bounds : self.view.bounds;
        }
        [self presentViewController:sheet animated:YES completion:nil];
    }
}

@end
