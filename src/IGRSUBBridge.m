#import "IGRSUBBridge.h"
#import "IGRSUBConfig.h"
#import "IGRSUBCoordinator.h"
#import "IGRSUBLogger.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static const CGFloat kIGRSUBBottomInset = 168.0;
static const NSTimeInterval kIGRSUBPostMenuPresentationDelay = 0.6;

static NSString * const kIGRSUBRowTitle = @"ترجمة الريلز الأردنية";
static NSString * const kIGRSUBRowSubtitleEnabled = @"مفعّل • اضغط للفتح";
static NSString * const kIGRSUBRowSubtitleDisabled = @"متوقف • اضغط للفتح";
static NSString * const kIGRSUBRowCellIdentifier = @"IGRSUBJordanianSubtitlesCell";
static NSString * const kIGRSUBMenuRowAccessibilityIdentifier = @"com.igreelsjordansub.menu.row";

static char kIGRSUBMarkerAssociationKey;

static BOOL gIGRSUBHooksInstalled = NO;
static BOOL gIGRSUBSettingsHooksInstalled = NO;
static __weak UIView *gIGRSUBActiveCell = nil;
static NSString *gIGRSUBActiveMediaID = nil;

#pragma mark - Saved original IMPs

static IMP gOrigVideoCellPlayWithReason = NULL;
static IMP gOrigVideoCellDidStartPlaying = NULL;
static IMP gOrigVideoCellDidLoadVideo = NULL;
static IMP gOrigVideoCellLayoutSubviews = NULL;
static IMP gOrigVideoCellPrepareForReuse = NULL;

static IMP gOrigCarouselDidStartPlaying = NULL;
static IMP gOrigCarouselLayoutSubviews = NULL;
static IMP gOrigCarouselPrepareForReuse = NULL;

static IMP gOrigActionSheetInitActions = NULL;
static IMP gOrigActionSheetInitActionsTag = NULL;
static IMP gOrigActionSheetInitActionsMetaTag = NULL;
static IMP gOrigActionSheetInitHeaderActionsMetaTag = NULL;
static IMP gOrigActionSheetInitFull = NULL;

static IMP gOrigDSMenuInitItems = NULL;
static IMP gOrigDSMenuInitItemsEdr = NULL;
static IMP gOrigDSMenuInitItemsEdrHeader = NULL;
static IMP gOrigDSMenuInitItemsEdrHeaderScroll = NULL;
static IMP gOrigDSMenuInitItemsNoWindow = NULL;

static IMP gOrigSettingsNumberOfSections = NULL;
static IMP gOrigSettingsNumberOfRows = NULL;
static IMP gOrigSettingsCellForRow = NULL;
static IMP gOrigSettingsDidSelectRow = NULL;
static IMP gOrigSettingsViewForHeader = NULL;
static IMP gOrigSettingsViewForFooter = NULL;
static IMP gOrigSettingsTitleForFooter = NULL;
static IMP gOrigSettingsWillDisplayCell = NULL;

#pragma mark - Runtime helpers

static BOOL IGRSUBSwizzleInstance(Class cls, SEL selector, IMP replacement, IMP *outOriginal) {
    if (!cls || !selector || !replacement) return NO;
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return NO;
    IMP original = method_getImplementation(method);
    if (!original) return NO;
    if (!class_addMethod(cls, selector, replacement, method_getTypeEncoding(method))) {
        original = method_setImplementation(method, replacement);
    }
    if (!original) return NO;
    if (outOriginal) *outOriginal = original;
    return YES;
}

static id IGRSUBCallObject(id target, SEL selector) {
    if (!target || !selector || ![target respondsToSelector:selector]) return nil;
    IMP imp = [target methodForSelector:selector];
    if (!imp) return nil;
    id (*fn)(id, SEL) = (id (*)(id, SEL))(void *)imp;
    @try {
        return fn(target, selector);
    } @catch (NSException * __unused ex) {
        return nil;
    }
}

static double IGRSUBCallDouble(id target, SEL selector) {
    if (!target || !selector || ![target respondsToSelector:selector]) return 0.0;
    IMP imp = [target methodForSelector:selector];
    if (!imp) return 0.0;
    double (*fn)(id, SEL) = (double (*)(id, SEL))(void *)imp;
    @try {
        return fn(target, selector);
    } @catch (NSException * __unused ex) {
        return 0.0;
    }
}

static BOOL IGRSUBPropertyIsWeak(Class cls, const char *ivarName) {
    if (!cls || !ivarName || ivarName[0] == '\0') return NO;
    const char *propName = (ivarName[0] == '_') ? (ivarName + 1) : ivarName;
    if (propName[0] == '\0') return NO;
    objc_property_t prop = class_getProperty(cls, propName);
    if (!prop) return NO;
    const char *attrs = property_getAttributes(prop);
    if (!attrs) return NO;
    NSString *attrString = [NSString stringWithUTF8String:attrs];
    if (attrString.length == 0) return NO;
    return [[attrString componentsSeparatedByString:@","] containsObject:@"W"];
}

static id IGRSUBReadObjectIvar(id target, const char *ivarName) {
    if (!target || !ivarName) return nil;
    Class cls = object_getClass(target);
    Ivar ivar = class_getInstanceVariable(cls, ivarName);
    if (!ivar) return nil;
    const char *type = ivar_getTypeEncoding(ivar);
    if (!type || type[0] != '@' || (type[1] == '"' && type[2] == '<')) return nil;
    if (IGRSUBPropertyIsWeak(cls, ivarName)) return nil;
    @try {
        return object_getIvar(target, ivar);
    } @catch (NSException * __unused ex) {
        return nil;
    }
}

static NSString *IGRSUBNormalizeIdentifier(id value) {
    if ([value isKindOfClass:[NSString class]]) {
        NSString *string = (NSString *)value;
        return string.length > 0 ? string : nil;
    }
    if ([value isKindOfClass:[NSNumber class]]) {
        return [(NSNumber *)value stringValue];
    }
    return nil;
}

static UIView *IGRSUBContentViewForCell(id cell) {
    if ([cell isKindOfClass:[UITableViewCell class]]) {
        UIView *content = [(UITableViewCell *)cell contentView];
        return content ?: (UIView *)cell;
    }
    if ([cell isKindOfClass:[UICollectionViewCell class]]) {
        UIView *content = [(UICollectionViewCell *)cell contentView];
        return content ?: (UIView *)cell;
    }
    if ([cell isKindOfClass:[UIView class]]) {
        return (UIView *)cell;
    }
    return nil;
}

#pragma mark - Top view controller & settings presentation

static UIViewController *IGRSUBTopViewController(void) {
    UIViewController *candidate = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        for (UIWindow *window in windowScene.windows) {
            if (!window.isKeyWindow) continue;
            if (window.rootViewController) {
                candidate = window.rootViewController;
                break;
            }
        }
        if (candidate) break;
    }
    if (!candidate) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            for (UIWindow *window in windowScene.windows) {
                if (window.rootViewController) {
                    candidate = window.rootViewController;
                    break;
                }
            }
            if (candidate) break;
        }
    }
    while (candidate.presentedViewController && !candidate.presentedViewController.isBeingDismissed) {
        candidate = candidate.presentedViewController;
    }
    return candidate;
}

static void IGRSUBRequestSettingsPresentation(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kIGRSUBPostMenuPresentationDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIViewController *top = IGRSUBTopViewController();
        if (top) {
            [[IGRSUBCoordinator sharedCoordinator] presentSettingsFromViewController:top];
        }
    });
}

#pragma mark - Media extraction from Reels cells

static void IGRSUBCollectFromProvider(id provider,
                                      NSString **outMediaID,
                                      NSString **outDashXML,
                                      NSURL **outURL) {
    if (!provider) return;

    if (outDashXML && *outDashXML == nil) {
        id dash = IGRSUBCallObject(provider, NSSelectorFromString(@"dashManifestData"));
        if ([dash isKindOfClass:[NSData class]] && [(NSData *)dash length] > 0) {
            NSString *xml = [[NSString alloc] initWithData:(NSData *)dash encoding:NSUTF8StringEncoding];
            if (xml.length > 0) {
                *outDashXML = xml;
            }
        }
    }

    if (outURL && *outURL == nil) {
        id urlCandidate = IGRSUBCallObject(provider, NSSelectorFromString(@"videoURLForCurrentNetworkConditions"));
        if ([urlCandidate isKindOfClass:[NSURL class]]) {
            *outURL = (NSURL *)urlCandidate;
        }
        if (*outURL == nil) {
            id urls = IGRSUBCallObject(provider, NSSelectorFromString(@"allVideoURLs"));
            if ([urls isKindOfClass:[NSArray class]]) {
                for (id item in (NSArray *)urls) {
                    if ([item isKindOfClass:[NSURL class]]) {
                        *outURL = (NSURL *)item;
                        break;
                    }
                    if ([item isKindOfClass:[NSString class]]) {
                        NSURL *parsed = [NSURL URLWithString:(NSString *)item];
                        if (parsed) {
                            *outURL = parsed;
                            break;
                        }
                    }
                }
            }
        }
    }

    if (outMediaID && *outMediaID == nil) {
        id mid = IGRSUBCallObject(provider, NSSelectorFromString(@"mediaID"));
        NSString *normalized = IGRSUBNormalizeIdentifier(mid);
        if (normalized.length > 0) {
            *outMediaID = normalized;
        }
    }
}

static NSArray *IGRSUBCandidateObjects(id attachCell, id hintCell) {
    NSMutableArray *candidates = [NSMutableArray array];
    void (^add)(id) = ^(id object) {
        if (object && ![candidates containsObject:object]) {
            [candidates addObject:object];
        }
    };

    add(hintCell);
    add(attachCell);
    if (hintCell) {
        add(IGRSUBCallObject(hintCell, NSSelectorFromString(@"videoCell")));
        add(IGRSUBCallObject(hintCell, NSSelectorFromString(@"videoView")));
        add(IGRSUBCallObject(hintCell, NSSelectorFromString(@"mediaView")));
        add(IGRSUBCallObject(hintCell, NSSelectorFromString(@"videoViewIfAvailable")));
    }
    if (attachCell && attachCell != hintCell) {
        add(IGRSUBCallObject(attachCell, NSSelectorFromString(@"videoCell")));
        add(IGRSUBCallObject(attachCell, NSSelectorFromString(@"videoView")));
        add(IGRSUBCallObject(attachCell, NSSelectorFromString(@"mediaView")));
        add(IGRSUBCallObject(attachCell, NSSelectorFromString(@"videoViewIfAvailable")));
    }

    NSUInteger baseCount = candidates.count;
    for (NSUInteger index = 0; index < baseCount; index++) {
        id object = candidates[index];
        add(IGRSUBCallObject(object, NSSelectorFromString(@"videoViewIfAvailable")));
        add(IGRSUBCallObject(object, NSSelectorFromString(@"videoView")));
        add(IGRSUBCallObject(object, NSSelectorFromString(@"mediaView")));
    }
    return [candidates copy];
}

static void IGRSUBResolveMediaInfo(id attachCell,
                                   id hintCell,
                                   NSString **outMediaID,
                                   NSString **outDashXML,
                                   NSURL **outURL) {
    NSString *mediaID = nil;
    NSString *dashXML = nil;
    NSURL *url = nil;

    NSArray *candidates = IGRSUBCandidateObjects(attachCell, hintCell);
    for (id candidate in candidates) {
        if (mediaID.length == 0) {
            id pk = IGRSUBCallObject(candidate, NSSelectorFromString(@"mediaPk"));
            mediaID = IGRSUBNormalizeIdentifier(pk);
        }
        if (mediaID.length == 0) {
            id mid = IGRSUBCallObject(candidate, NSSelectorFromString(@"mediaID"));
            mediaID = IGRSUBNormalizeIdentifier(mid);
        }
        if ([candidate respondsToSelector:NSSelectorFromString(@"videoURLProvider")]) {
            id provider = IGRSUBCallObject(candidate, NSSelectorFromString(@"videoURLProvider"));
            IGRSUBCollectFromProvider(provider, &mediaID, &dashXML, &url);
        }
        if (dashXML.length == 0 && url == nil &&
            [candidate respondsToSelector:NSSelectorFromString(@"dashManifestData")]) {
            IGRSUBCollectFromProvider(candidate, &mediaID, &dashXML, &url);
        }
        if (dashXML.length == 0 && url == nil) {
            id legacyVideo = IGRSUBReadObjectIvar(candidate, "_video");
            if (legacyVideo) {
                IGRSUBCollectFromProvider(legacyVideo, &mediaID, &dashXML, &url);
            }
        }
        if (mediaID.length > 0 && dashXML.length > 0 && url != nil) {
            break;
        }
    }

    if (outMediaID) *outMediaID = mediaID;
    if (outDashXML) *outDashXML = dashXML;
    if (outURL) *outURL = url;
}

#pragma mark - Playback lifecycle

static void IGRSUBInstallSettingsHooks(void);

static void IGRSUBHandleCellPlayback(id attachCell, id hintCell) {
    if (!attachCell) return;
    if (![NSThread isMainThread]) {
        __weak id weakAttach = attachCell;
        __weak id weakHint = hintCell;
        dispatch_async(dispatch_get_main_queue(), ^{
            IGRSUBHandleCellPlayback(weakAttach, weakHint);
        });
        return;
    }

    IGRSUBInstallSettingsHooks();

    NSString *mediaID = nil;
    NSString *dashXML = nil;
    NSURL *url = nil;
    IGRSUBResolveMediaInfo(attachCell, hintCell, &mediaID, &dashXML, &url);
    if (mediaID.length == 0) return;

    UIView *containerView = IGRSUBContentViewForCell(attachCell);
    if (!containerView) return;
    IGRSUBCoordinator *coordinator = [IGRSUBCoordinator sharedCoordinator];
    [coordinator attachToContainerView:containerView bottomInset:kIGRSUBBottomInset];

    if (dashXML.length == 0 && url == nil) {
        return;
    }

    if (gIGRSUBActiveCell == containerView && [gIGRSUBActiveMediaID isEqualToString:mediaID]) {
        return;
    }

    gIGRSUBActiveCell = containerView;
    gIGRSUBActiveMediaID = [mediaID copy];

    __weak id weakCell = attachCell;
    NSTimeInterval (^timeProvider)(void) = ^NSTimeInterval(void) {
        __strong id strongCell = weakCell;
        if (!strongCell) return 0.0;
        return IGRSUBCallDouble(strongCell, NSSelectorFromString(@"currentPlaybackTime"));
    };

    [[IGRSUBLogger sharedLogger] logStage:@"BRIDGE"
                                  message:[NSString stringWithFormat:@"activate media=%@ dash=%lu url=%d",
                                                                     mediaID,
                                                                     (unsigned long)dashXML.length,
                                                                     url != nil ? 1 : 0]];
    [coordinator activateMediaID:mediaID dashManifestXML:dashXML fallbackURL:url currentTimeProvider:timeProvider];
}

static void IGRSUBHandleCellLayout(id cell) {
    if (![NSThread isMainThread]) return;
    UIView *containerView = IGRSUBContentViewForCell(cell);
    if (!containerView) return;
    if (gIGRSUBActiveCell == containerView && gIGRSUBActiveMediaID.length > 0) {
        [[IGRSUBCoordinator sharedCoordinator] attachToContainerView:containerView bottomInset:kIGRSUBBottomInset];
    }
}

static void IGRSUBHandleCellReuse(id cell) {
    if (![NSThread isMainThread]) return;
    UIView *containerView = IGRSUBContentViewForCell(cell);
    if (containerView && gIGRSUBActiveCell == containerView) {
        gIGRSUBActiveCell = nil;
        gIGRSUBActiveMediaID = nil;
        [[IGRSUBCoordinator sharedCoordinator] deactivateCurrentMedia];
    }
}

#pragma mark - Reels cell hooks

static void IGRSUBHooked_VideoCell_PlayWithReason(id self, SEL _cmd, NSInteger reason) {
    if (gOrigVideoCellPlayWithReason) {
        ((void (*)(id, SEL, NSInteger))gOrigVideoCellPlayWithReason)(self, _cmd, reason);
    }
    IGRSUBHandleCellPlayback(self, self);
}

static void IGRSUBHooked_VideoCell_DidStartPlaying(id self, SEL _cmd, id playbackView) {
    if (gOrigVideoCellDidStartPlaying) {
        ((void (*)(id, SEL, id))gOrigVideoCellDidStartPlaying)(self, _cmd, playbackView);
    }
    IGRSUBHandleCellPlayback(self, self);
}

static void IGRSUBHooked_VideoCell_DidLoadVideo(id self, SEL _cmd, id playbackView) {
    if (gOrigVideoCellDidLoadVideo) {
        ((void (*)(id, SEL, id))gOrigVideoCellDidLoadVideo)(self, _cmd, playbackView);
    }
    IGRSUBHandleCellPlayback(self, self);
}

static void IGRSUBHooked_VideoCell_LayoutSubviews(id self, SEL _cmd) {
    if (gOrigVideoCellLayoutSubviews) {
        ((void (*)(id, SEL))gOrigVideoCellLayoutSubviews)(self, _cmd);
    }
    IGRSUBHandleCellLayout(self);
}

static void IGRSUBHooked_VideoCell_PrepareForReuse(id self, SEL _cmd) {
    if (gOrigVideoCellPrepareForReuse) {
        ((void (*)(id, SEL))gOrigVideoCellPrepareForReuse)(self, _cmd);
    }
    IGRSUBHandleCellReuse(self);
}

static void IGRSUBHooked_Carousel_StartPlaying(id self, SEL _cmd, id carouselVideoCell) {
    if (gOrigCarouselDidStartPlaying) {
        ((void (*)(id, SEL, id))gOrigCarouselDidStartPlaying)(self, _cmd, carouselVideoCell);
    }
    IGRSUBHandleCellPlayback(self, carouselVideoCell ? carouselVideoCell : self);
}

static void IGRSUBHooked_Carousel_LayoutSubviews(id self, SEL _cmd) {
    if (gOrigCarouselLayoutSubviews) {
        ((void (*)(id, SEL))gOrigCarouselLayoutSubviews)(self, _cmd);
    }
    IGRSUBHandleCellLayout(self);
}

static void IGRSUBHooked_Carousel_PrepareForReuse(id self, SEL _cmd) {
    if (gOrigCarouselPrepareForReuse) {
        ((void (*)(id, SEL))gOrigCarouselPrepareForReuse)(self, _cmd);
    }
    IGRSUBHandleCellReuse(self);
}

#pragma mark - Menu hooks (IGActionSheetController / IGDSMenu)

typedef id (*IGRSUBInitActionFn)(id __attribute__((ns_consumed)), SEL, NSString *, NSString *, NSInteger, dispatch_block_t, NSString *, NSString *) NS_RETURNS_RETAINED;
typedef id (*IGRSUBInitMenuItemFn)(id __attribute__((ns_consumed)), SEL, NSString *, UIImage *, dispatch_block_t) NS_RETURNS_RETAINED;

typedef id (*IGRSUBOrigInit1Fn)(id __attribute__((ns_consumed)), SEL, id) NS_RETURNS_RETAINED;
typedef id (*IGRSUBOrigInit2Fn)(id __attribute__((ns_consumed)), SEL, id, id) NS_RETURNS_RETAINED;
typedef id (*IGRSUBOrigInit3Fn)(id __attribute__((ns_consumed)), SEL, id, id, id) NS_RETURNS_RETAINED;
typedef id (*IGRSUBOrigInit4Fn)(id __attribute__((ns_consumed)), SEL, id, id, id, id) NS_RETURNS_RETAINED;
typedef id (*IGRSUBOrigInit6Fn)(id __attribute__((ns_consumed)), SEL, id, id, id, id, id, id) NS_RETURNS_RETAINED;
typedef id (*IGRSUBOrigDSInit2Fn)(id __attribute__((ns_consumed)), SEL, id, BOOL) NS_RETURNS_RETAINED;
typedef id (*IGRSUBOrigDSInit3Fn)(id __attribute__((ns_consumed)), SEL, id, BOOL, id) NS_RETURNS_RETAINED;
typedef id (*IGRSUBOrigDSInit4Fn)(id __attribute__((ns_consumed)), SEL, id, BOOL, id, BOOL) NS_RETURNS_RETAINED;

static NSArray *IGRSUBArrayByAppendingAction(id actions) {
    if (![actions isKindOfClass:[NSArray class]]) return actions;
    NSArray *array = (NSArray *)actions;
    for (id object in array) {
        if (objc_getAssociatedObject(object, &kIGRSUBMarkerAssociationKey)) return array;
    }

    Class actionClass = NSClassFromString(@"IGActionSheetControllerAction");
    if (!actionClass) return array;
    SEL initSelector = NSSelectorFromString(@"initWithTitle:subtitle:style:handler:accessibilityIdentifier:accessibilityLabel:");
    if (![actionClass instancesRespondToSelector:initSelector]) return array;
    IMP imp = [actionClass instanceMethodForSelector:initSelector];
    if (!imp) return array;

    dispatch_block_t handler = ^{
        IGRSUBRequestSettingsPresentation();
    };
    IGRSUBInitActionFn initFn = (IGRSUBInitActionFn)(void *)imp;
    id action = initFn([actionClass alloc],
                       initSelector,
                       kIGRSUBRowTitle,
                       nil,
                       0,
                       handler,
                       kIGRSUBMenuRowAccessibilityIdentifier,
                       kIGRSUBRowTitle);
    if (!action) return array;

    objc_setAssociatedObject(action, &kIGRSUBMarkerAssociationKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSMutableArray *mutable = [array mutableCopy];
    [mutable addObject:action];
    return [mutable copy];
}

static NSArray *IGRSUBArrayByAppendingMenuItem(id items) {
    if (![items isKindOfClass:[NSArray class]]) return items;
    NSArray *array = (NSArray *)items;
    for (id object in array) {
        if (objc_getAssociatedObject(object, &kIGRSUBMarkerAssociationKey)) return array;
    }

    Class itemClass = NSClassFromString(@"IGDSMenuItem");
    if (!itemClass) return array;
    SEL initSelector = NSSelectorFromString(@"initWithTitle:image:handler:");
    if (![itemClass instancesRespondToSelector:initSelector]) return array;
    IMP imp = [itemClass instanceMethodForSelector:initSelector];
    if (!imp) return array;

    dispatch_block_t handler = ^{
        IGRSUBRequestSettingsPresentation();
    };
    IGRSUBInitMenuItemFn initFn = (IGRSUBInitMenuItemFn)(void *)imp;
    UIImage *icon = [UIImage systemImageNamed:@"captions.bubble"];
    id item = initFn([itemClass alloc], initSelector, kIGRSUBRowTitle, icon, handler);
    if (!item) return array;

    objc_setAssociatedObject(item, &kIGRSUBMarkerAssociationKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSMutableArray *mutable = [array mutableCopy];
    [mutable addObject:item];
    return [mutable copy];
}

static NS_RETURNS_RETAINED id IGRSUBHooked_ActionSheet_InitActions(id __attribute__((ns_consumed)) self, SEL _cmd, id actions) {
    NSArray *newActions = IGRSUBArrayByAppendingAction(actions);
    if (!gOrigActionSheetInitActions) return nil;
    return ((IGRSUBOrigInit1Fn)gOrigActionSheetInitActions)(self, _cmd, newActions);
}

static NS_RETURNS_RETAINED id IGRSUBHooked_ActionSheet_InitActionsTag(id __attribute__((ns_consumed)) self, SEL _cmd, id actions, id tag) {
    NSArray *newActions = IGRSUBArrayByAppendingAction(actions);
    if (!gOrigActionSheetInitActionsTag) return nil;
    return ((IGRSUBOrigInit2Fn)gOrigActionSheetInitActionsTag)(self, _cmd, newActions, tag);
}

static NS_RETURNS_RETAINED id IGRSUBHooked_ActionSheet_InitActionsMetaTag(id __attribute__((ns_consumed)) self, SEL _cmd, id actions, id metadata, id tag) {
    NSArray *newActions = IGRSUBArrayByAppendingAction(actions);
    if (!gOrigActionSheetInitActionsMetaTag) return nil;
    return ((IGRSUBOrigInit3Fn)gOrigActionSheetInitActionsMetaTag)(self, _cmd, newActions, metadata, tag);
}

static NS_RETURNS_RETAINED id IGRSUBHooked_ActionSheet_InitHeaderActionsMetaTag(id __attribute__((ns_consumed)) self, SEL _cmd, id header, id actions, id metadata, id tag) {
    NSArray *newActions = IGRSUBArrayByAppendingAction(actions);
    if (!gOrigActionSheetInitHeaderActionsMetaTag) return nil;
    return ((IGRSUBOrigInit4Fn)gOrigActionSheetInitHeaderActionsMetaTag)(self, _cmd, header, newActions, metadata, tag);
}

static NS_RETURNS_RETAINED id IGRSUBHooked_ActionSheet_InitFull(id __attribute__((ns_consumed)) self, SEL _cmd, id header, id primaryText, id secondaryText, id actions, id layoutSpec, id tag) {
    NSArray *newActions = IGRSUBArrayByAppendingAction(actions);
    if (!gOrigActionSheetInitFull) return nil;
    return ((IGRSUBOrigInit6Fn)gOrigActionSheetInitFull)(self, _cmd, header, primaryText, secondaryText, newActions, layoutSpec, tag);
}

static NS_RETURNS_RETAINED id IGRSUBHooked_DSMenu_InitItems(id __attribute__((ns_consumed)) self, SEL _cmd, id items) {
    NSArray *newItems = IGRSUBArrayByAppendingMenuItem(items);
    if (!gOrigDSMenuInitItems) return nil;
    return ((IGRSUBOrigInit1Fn)gOrigDSMenuInitItems)(self, _cmd, newItems);
}

static NS_RETURNS_RETAINED id IGRSUBHooked_DSMenu_InitItemsEdr(id __attribute__((ns_consumed)) self, SEL _cmd, id items, BOOL edr) {
    NSArray *newItems = IGRSUBArrayByAppendingMenuItem(items);
    if (!gOrigDSMenuInitItemsEdr) return nil;
    return ((IGRSUBOrigDSInit2Fn)gOrigDSMenuInitItemsEdr)(self, _cmd, newItems, edr);
}

static NS_RETURNS_RETAINED id IGRSUBHooked_DSMenu_InitItemsEdrHeader(id __attribute__((ns_consumed)) self, SEL _cmd, id items, BOOL edr, id headerLabelText) {
    NSArray *newItems = IGRSUBArrayByAppendingMenuItem(items);
    if (!gOrigDSMenuInitItemsEdrHeader) return nil;
    return ((IGRSUBOrigDSInit3Fn)gOrigDSMenuInitItemsEdrHeader)(self, _cmd, newItems, edr, headerLabelText);
}

static NS_RETURNS_RETAINED id IGRSUBHooked_DSMenu_InitItemsEdrHeaderScroll(id __attribute__((ns_consumed)) self, SEL _cmd, id items, BOOL edr, id headerLabelText, BOOL enableScrollToDismiss) {
    NSArray *newItems = IGRSUBArrayByAppendingMenuItem(items);
    if (!gOrigDSMenuInitItemsEdrHeaderScroll) return nil;
    return ((IGRSUBOrigDSInit4Fn)gOrigDSMenuInitItemsEdrHeaderScroll)(self, _cmd, newItems, edr, headerLabelText, enableScrollToDismiss);
}

static NS_RETURNS_RETAINED id IGRSUBHooked_DSMenu_InitItemsNoWindow(id __attribute__((ns_consumed)) self, SEL _cmd, id items, BOOL edr, id headerLabelText) {
    NSArray *newItems = IGRSUBArrayByAppendingMenuItem(items);
    if (!gOrigDSMenuInitItemsNoWindow) return nil;
    return ((IGRSUBOrigDSInit3Fn)gOrigDSMenuInitItemsNoWindow)(self, _cmd, newItems, edr, headerLabelText);
}

#pragma mark - Beegram SettingsViewController row

static NSInteger IGRSUBBaseSettingsSectionCount(id self, UITableView *tableView) {
    if (!gOrigSettingsNumberOfSections) return 0;
    SEL selector = NSSelectorFromString(@"numberOfSectionsInTableView:");
    return ((NSInteger (*)(id, SEL, UITableView *))gOrigSettingsNumberOfSections)(self, selector, tableView);
}

static NSInteger IGRSUBHooked_Settings_NumberOfSections(id self, SEL _cmd, UITableView *tableView) {
    NSInteger base = 0;
    if (gOrigSettingsNumberOfSections) {
        base = ((NSInteger (*)(id, SEL, UITableView *))gOrigSettingsNumberOfSections)(self, _cmd, tableView);
    }
    return base + 1;
}

static NSInteger IGRSUBHooked_Settings_NumberOfRows(id self, SEL _cmd, UITableView *tableView, NSInteger section) {
    NSInteger base = IGRSUBBaseSettingsSectionCount(self, tableView);
    if (section == base) return 1;
    if (section < 0 || section > base) return 0;
    if (!gOrigSettingsNumberOfRows) return 0;
    return ((NSInteger (*)(id, SEL, UITableView *, NSInteger))gOrigSettingsNumberOfRows)(self, _cmd, tableView, section);
}

static id IGRSUBHooked_Settings_CellForRow(id self, SEL _cmd, UITableView *tableView, NSIndexPath *indexPath) {
    NSInteger base = IGRSUBBaseSettingsSectionCount(self, tableView);
    if (indexPath.section == base) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kIGRSUBRowCellIdentifier];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                          reuseIdentifier:kIGRSUBRowCellIdentifier];
            cell.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;
            cell.textLabel.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightMedium];
            cell.textLabel.textColor = [UIColor labelColor];
            cell.textLabel.textAlignment = NSTextAlignmentNatural;
            cell.detailTextLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightRegular];
            cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
            cell.detailTextLabel.textAlignment = NSTextAlignmentNatural;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            cell.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
        }
        BOOL enabled = [IGRSUBConfig sharedConfig].autoTranslateEnabled;
        cell.textLabel.text = kIGRSUBRowTitle;
        cell.detailTextLabel.text = enabled ? kIGRSUBRowSubtitleEnabled : kIGRSUBRowSubtitleDisabled;
        cell.imageView.image = [UIImage systemImageNamed:@"captions.bubble"];
        cell.imageView.tintColor = [UIColor systemBlueColor];
        return cell;
    }
    if (!gOrigSettingsCellForRow || indexPath.section < 0 || indexPath.section > base) {
        return [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    }
    return ((id (*)(id, SEL, UITableView *, NSIndexPath *))gOrigSettingsCellForRow)(self, _cmd, tableView, indexPath);
}

static void IGRSUBHooked_Settings_DidSelectRow(id self, SEL _cmd, UITableView *tableView, NSIndexPath *indexPath) {
    NSInteger base = IGRSUBBaseSettingsSectionCount(self, tableView);
    if (indexPath.section == base) {
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        if ([self isKindOfClass:[UIViewController class]]) {
            [[IGRSUBCoordinator sharedCoordinator] presentSettingsFromViewController:(UIViewController *)self];
        }
        return;
    }
    if (!gOrigSettingsDidSelectRow || indexPath.section < 0 || indexPath.section > base) return;
    ((void (*)(id, SEL, UITableView *, NSIndexPath *))gOrigSettingsDidSelectRow)(self, _cmd, tableView, indexPath);
}

static id IGRSUBHooked_Settings_ViewForHeader(id self, SEL _cmd, UITableView *tableView, NSInteger section) {
    NSInteger base = IGRSUBBaseSettingsSectionCount(self, tableView);
    if (section == base || section < 0 || section > base) return nil;
    if (!gOrigSettingsViewForHeader) return nil;
    return ((id (*)(id, SEL, UITableView *, NSInteger))gOrigSettingsViewForHeader)(self, _cmd, tableView, section);
}

static id IGRSUBHooked_Settings_ViewForFooter(id self, SEL _cmd, UITableView *tableView, NSInteger section) {
    NSInteger base = IGRSUBBaseSettingsSectionCount(self, tableView);
    if (section == base || section < 0 || section > base) return nil;
    if (!gOrigSettingsViewForFooter) return nil;
    return ((id (*)(id, SEL, UITableView *, NSInteger))gOrigSettingsViewForFooter)(self, _cmd, tableView, section);
}

static id IGRSUBHooked_Settings_TitleForFooter(id self, SEL _cmd, UITableView *tableView, NSInteger section) {
    NSInteger base = IGRSUBBaseSettingsSectionCount(self, tableView);
    if (section == base || section < 0 || section > base) return nil;
    if (!gOrigSettingsTitleForFooter) return nil;
    return ((id (*)(id, SEL, UITableView *, NSInteger))gOrigSettingsTitleForFooter)(self, _cmd, tableView, section);
}

static void IGRSUBHooked_Settings_WillDisplayCell(id self, SEL _cmd, UITableView *tableView, UITableViewCell *cell, NSIndexPath *indexPath) {
    NSInteger base = IGRSUBBaseSettingsSectionCount(self, tableView);
    if (indexPath.section == base || indexPath.section < 0 || indexPath.section > base) return;
    if (!gOrigSettingsWillDisplayCell) return;
    ((void (*)(id, SEL, UITableView *, UITableViewCell *, NSIndexPath *))gOrigSettingsWillDisplayCell)(self, _cmd, tableView, cell, indexPath);
}

static void IGRSUBInstallSettingsHooks(void) {
    if (gIGRSUBSettingsHooksInstalled) return;
    Class settingsClass = NSClassFromString(@"SettingsViewController");
    if (!settingsClass) return;
    gIGRSUBSettingsHooksInstalled = YES;

    IGRSUBSwizzleInstance(settingsClass, NSSelectorFromString(@"numberOfSectionsInTableView:"), (IMP)IGRSUBHooked_Settings_NumberOfSections, &gOrigSettingsNumberOfSections);
    IGRSUBSwizzleInstance(settingsClass, NSSelectorFromString(@"tableView:numberOfRowsInSection:"), (IMP)IGRSUBHooked_Settings_NumberOfRows, &gOrigSettingsNumberOfRows);
    IGRSUBSwizzleInstance(settingsClass, NSSelectorFromString(@"tableView:cellForRowAtIndexPath:"), (IMP)IGRSUBHooked_Settings_CellForRow, &gOrigSettingsCellForRow);
    IGRSUBSwizzleInstance(settingsClass, NSSelectorFromString(@"tableView:didSelectRowAtIndexPath:"), (IMP)IGRSUBHooked_Settings_DidSelectRow, &gOrigSettingsDidSelectRow);
    IGRSUBSwizzleInstance(settingsClass, NSSelectorFromString(@"tableView:viewForHeaderInSection:"), (IMP)IGRSUBHooked_Settings_ViewForHeader, &gOrigSettingsViewForHeader);
    IGRSUBSwizzleInstance(settingsClass, NSSelectorFromString(@"tableView:viewForFooterInSection:"), (IMP)IGRSUBHooked_Settings_ViewForFooter, &gOrigSettingsViewForFooter);
    IGRSUBSwizzleInstance(settingsClass, NSSelectorFromString(@"tableView:titleForFooterInSection:"), (IMP)IGRSUBHooked_Settings_TitleForFooter, &gOrigSettingsTitleForFooter);
    IGRSUBSwizzleInstance(settingsClass, NSSelectorFromString(@"tableView:willDisplayCell:forRowAtIndexPath:"), (IMP)IGRSUBHooked_Settings_WillDisplayCell, &gOrigSettingsWillDisplayCell);
}

#pragma mark - Installation

static void IGRSUBInstallPlaybackHooks(void) {
    Class videoCell = NSClassFromString(@"IGSundialViewerVideoCell");
    if (videoCell) {
        IGRSUBSwizzleInstance(videoCell, NSSelectorFromString(@"playWithReason:"), (IMP)IGRSUBHooked_VideoCell_PlayWithReason, &gOrigVideoCellPlayWithReason);
        IGRSUBSwizzleInstance(videoCell, NSSelectorFromString(@"sundialVideoPlaybackViewDidStartPlaying:"), (IMP)IGRSUBHooked_VideoCell_DidStartPlaying, &gOrigVideoCellDidStartPlaying);
        IGRSUBSwizzleInstance(videoCell, NSSelectorFromString(@"sundialVideoPlaybackViewDidLoadVideo:"), (IMP)IGRSUBHooked_VideoCell_DidLoadVideo, &gOrigVideoCellDidLoadVideo);
        IGRSUBSwizzleInstance(videoCell, NSSelectorFromString(@"layoutSubviews"), (IMP)IGRSUBHooked_VideoCell_LayoutSubviews, &gOrigVideoCellLayoutSubviews);
        IGRSUBSwizzleInstance(videoCell, NSSelectorFromString(@"prepareForReuse"), (IMP)IGRSUBHooked_VideoCell_PrepareForReuse, &gOrigVideoCellPrepareForReuse);
    }

    Class carouselCell = NSClassFromString(@"IGSundialViewerCarouselCell");
    if (carouselCell) {
        IGRSUBSwizzleInstance(carouselCell, NSSelectorFromString(@"carouselVideoCellDidStartPlaying:"), (IMP)IGRSUBHooked_Carousel_StartPlaying, &gOrigCarouselDidStartPlaying);
        IGRSUBSwizzleInstance(carouselCell, NSSelectorFromString(@"layoutSubviews"), (IMP)IGRSUBHooked_Carousel_LayoutSubviews, &gOrigCarouselLayoutSubviews);
        IGRSUBSwizzleInstance(carouselCell, NSSelectorFromString(@"prepareForReuse"), (IMP)IGRSUBHooked_Carousel_PrepareForReuse, &gOrigCarouselPrepareForReuse);
    }
}

static void IGRSUBInstallMenuHooks(void) {
    Class actionSheet = NSClassFromString(@"IGActionSheetController");
    if (actionSheet) {
        IGRSUBSwizzleInstance(actionSheet, NSSelectorFromString(@"initWithActions:"), (IMP)IGRSUBHooked_ActionSheet_InitActions, &gOrigActionSheetInitActions);
        IGRSUBSwizzleInstance(actionSheet, NSSelectorFromString(@"initWithActions:impressionTag:"), (IMP)IGRSUBHooked_ActionSheet_InitActionsTag, &gOrigActionSheetInitActionsTag);
        IGRSUBSwizzleInstance(actionSheet, NSSelectorFromString(@"initWithActions:gnvContentMetadata:impressionTag:"), (IMP)IGRSUBHooked_ActionSheet_InitActionsMetaTag, &gOrigActionSheetInitActionsMetaTag);
        IGRSUBSwizzleInstance(actionSheet, NSSelectorFromString(@"initWithHeader:actions:gnvContentMetadata:impressionTag:"), (IMP)IGRSUBHooked_ActionSheet_InitHeaderActionsMetaTag, &gOrigActionSheetInitHeaderActionsMetaTag);
        IGRSUBSwizzleInstance(actionSheet, NSSelectorFromString(@"initWithHeader:primaryText:secondaryText:actions:layoutSpec:impressionTag:"), (IMP)IGRSUBHooked_ActionSheet_InitFull, &gOrigActionSheetInitFull);
    }

    Class dsMenu = NSClassFromString(@"IGDSMenu");
    if (dsMenu) {
        IGRSUBSwizzleInstance(dsMenu, NSSelectorFromString(@"initWithMenuItems:"), (IMP)IGRSUBHooked_DSMenu_InitItems, &gOrigDSMenuInitItems);
        IGRSUBSwizzleInstance(dsMenu, NSSelectorFromString(@"initWithMenuItems:edr:"), (IMP)IGRSUBHooked_DSMenu_InitItemsEdr, &gOrigDSMenuInitItemsEdr);
        IGRSUBSwizzleInstance(dsMenu, NSSelectorFromString(@"initWithMenuItems:edr:headerLabelText:"), (IMP)IGRSUBHooked_DSMenu_InitItemsEdrHeader, &gOrigDSMenuInitItemsEdrHeader);
        IGRSUBSwizzleInstance(dsMenu, NSSelectorFromString(@"initWithMenuItems:edr:headerLabelText:enableScrollToDismiss:"), (IMP)IGRSUBHooked_DSMenu_InitItemsEdrHeaderScroll, &gOrigDSMenuInitItemsEdrHeaderScroll);
        IGRSUBSwizzleInstance(dsMenu, NSSelectorFromString(@"initWithMenuItemsWithoutUIWindow:edr:headerLabelText:"), (IMP)IGRSUBHooked_DSMenu_InitItemsNoWindow, &gOrigDSMenuInitItemsNoWindow);
    }
}

@interface IGRSUBBridge ()
- (instancetype)initPrivate;
@end

@implementation IGRSUBBridge

+ (instancetype)sharedBridge {
    static IGRSUBBridge *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[IGRSUBBridge alloc] initPrivate];
    });
    return instance;
}

- (instancetype)init {
    return [[self class] sharedBridge];
}

- (instancetype)initPrivate {
    self = [super init];
    if (self) {
        // Stateless facade; hooks are installed by -installHooks.
    }
    return self;
}

- (void)installHooks {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self installHooks];
        });
        return;
    }
    if (gIGRSUBHooksInstalled) return;
    gIGRSUBHooksInstalled = YES;

    IGRSUBInstallPlaybackHooks();
    IGRSUBInstallMenuHooks();
    IGRSUBInstallSettingsHooks();
}

@end

__attribute__((constructor))
static void IGRSUBBridgeConstructor(void) {
    @autoreleasepool {
        [[IGRSUBBridge sharedBridge] installHooks];
    }
}
