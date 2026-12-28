#import "IGRSUBBridge.h"
#import "IGRSUBCoordinator.h"
#import "IGRSUBConfig.h"
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>

NS_ASSUME_NONNULL_BEGIN

static const NSInteger kIGRSUBSettingsBarButtonTag = 0x4A4F5355;
static const void *kIGRSUBGestureInstalledKey = &kIGRSUBGestureInstalledKey;
static const void *kIGRSUBSettingsHelperKey = &kIGRSUBSettingsHelperKey;

static __weak UICollectionViewCell * _Nullable gActiveReelsCell = nil;
static NSString * _Nullable gActiveMediaID = nil;
static BOOL gEvaluationScheduled = NO;

#pragma mark - Safe Runtime Helpers

static id _Nullable IGRSUBCallObj(id _Nullable obj, NSString *selName) {
    if (!obj || selName.length == 0) {
        return nil;
    }
    SEL sel = NSSelectorFromString(selName);
    if (!sel || ![obj respondsToSelector:sel]) {
        return nil;
    }
    Method m = class_getInstanceMethod(object_getClass(obj), sel);
    if (!m) {
        return nil;
    }
    const char *enc = method_getTypeEncoding(m);
    if (!enc || enc[0] != '@') {
        return nil;
    }
    @try {
        return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
    } @catch (NSException * __unused ex) {
        return nil;
    }
}

static NSTimeInterval IGRSUBReadTimeFromPlayer(id _Nullable player) {
    if (!player) {
        return -1.0;
    }
    if ([player isKindOfClass:[AVPlayer class]]) {
        CMTime t = [(AVPlayer *)player currentTime];
        if (CMTIME_IS_VALID(t) && !CMTIME_IS_INDEFINITE(t)) {
            double sec = CMTimeGetSeconds(t);
            if (isfinite(sec) && sec >= 0.0) {
                return sec;
            }
        }
        return -1.0;
    }
    NSArray<NSString *> *timeSelectors = @[@"currentTime", @"playbackTime"];
    for (NSString *selName in timeSelectors) {
        SEL sel = NSSelectorFromString(selName);
        if (!sel || ![player respondsToSelector:sel]) {
            continue;
        }
        Method m = class_getInstanceMethod(object_getClass(player), sel);
        if (!m) {
            continue;
        }
        const char *enc = method_getTypeEncoding(m);
        if (!enc) {
            continue;
        }
        @try {
            if (enc[0] == 'd') {
                double val = ((double (*)(id, SEL))objc_msgSend)(player, sel);
                if (isfinite(val) && val >= 0.0) {
                    return val;
                }
            } else if (enc[0] == 'f') {
                float val = ((float (*)(id, SEL))objc_msgSend)(player, sel);
                if (isfinite(val) && val >= 0.0f) {
                    return (NSTimeInterval)val;
                }
            } else if (enc[0] == '{') {
                CMTime t = ((CMTime (*)(id, SEL))objc_msgSend)(player, sel);
                if (CMTIME_IS_VALID(t) && !CMTIME_IS_INDEFINITE(t)) {
                    double sec = CMTimeGetSeconds(t);
                    if (isfinite(sec) && sec >= 0.0) {
                        return sec;
                    }
                }
            }
        } @catch (NSException * __unused ex) {
            continue;
        }
    }
    return -1.0;
}

static BOOL IGRSUBIsSwiftClass(Class _Nullable cls) {
    if (!cls) {
        return YES;
    }
    NSString *name = NSStringFromClass(cls);
    return ([name hasPrefix:@"_Tt"] || [name containsString:@"."]);
}

static BOOL IGRSUBIvarIsSafeStrongCandidate(Class cls, const char * _Nullable name, const char * _Nullable enc) {
    if (!name || !enc || enc[0] != '@' || enc[1] != '"' || enc[2] == '<') {
        return NO;
    }
    if (strstr(name, "delegate") != NULL || strstr(name, "Delegate") != NULL ||
        strstr(name, "weak") != NULL || strstr(name, "Weak") != NULL ||
        strstr(name, "Controller") != NULL || strstr(name, "controller") != NULL ||
        strstr(name, "owner") != NULL || strstr(name, "parent") != NULL) {
        return NO;
    }
    const char *propName = (name[0] == '_') ? (name + 1) : name;
    objc_property_t prop = class_getProperty(cls, propName);
    if (prop) {
        const char *attrs = property_getAttributes(prop);
        if (attrs && (strstr(attrs, ",W,") != NULL || (strlen(attrs) >= 2 && strcmp(attrs + strlen(attrs) - 2, ",W") == 0))) {
            return NO;
        }
    }
    return (strstr(enc, "IGMedia") != NULL ||
            strstr(enc, "IGVideo") != NULL ||
            strstr(enc, "IGFNFVideoPlayer") != NULL ||
            strstr(enc, "AVPlayer") != NULL ||
            strstr(enc, "NSString") != NULL ||
            strstr(enc, "NSData") != NULL ||
            strstr(enc, "NSURL") != NULL);
}

static NSString * _Nullable IGRSUBExtractStringOrData(id _Nullable val) {
    if ([val isKindOfClass:[NSString class]]) {
        NSString *s = (NSString *)val;
        return s.length > 0 ? s : nil;
    }
    if ([val isKindOfClass:[NSData class]]) {
        NSString *s = [[NSString alloc] initWithData:(NSData *)val encoding:NSUTF8StringEncoding];
        return s.length > 0 ? s : nil;
    }
    return nil;
}

static NSURL * _Nullable IGRSUBExtractURL(id _Nullable val) {
    if ([val isKindOfClass:[NSURL class]]) {
        NSURL *u = (NSURL *)val;
        return u.absoluteString.length > 0 ? u : nil;
    }
    if ([val isKindOfClass:[NSString class]]) {
        NSString *s = (NSString *)val;
        if ([s hasPrefix:@"http://"] || [s hasPrefix:@"https://"]) {
            return [NSURL URLWithString:s];
        }
    }
    return nil;
}

static AVPlayer * _Nullable IGRSUBFindAVPlayerInView(UIView * _Nullable root, NSInteger depth) {
    if (!root || depth > 7) {
        return nil;
    }
    if ([root.layer isKindOfClass:[AVPlayerLayer class]]) {
        AVPlayer *p = ((AVPlayerLayer *)root.layer).player;
        if (p) {
            return p;
        }
    }
    for (CALayer *sublayer in root.layer.sublayers) {
        if ([sublayer isKindOfClass:[AVPlayerLayer class]]) {
            AVPlayer *p = ((AVPlayerLayer *)sublayer).player;
            if (p) {
                return p;
            }
        }
    }
    for (UIView *sub in root.subviews) {
        AVPlayer *found = IGRSUBFindAVPlayerInView(sub, depth + 1);
        if (found) {
            return found;
        }
    }
    return nil;
}

static UIViewController * _Nullable IGRSUBOwningViewController(UIResponder * _Nullable responder) {
    UIResponder *cur = responder;
    NSInteger guard = 0;
    while (cur && guard < 32) {
        if ([cur isKindOfClass:[UIViewController class]]) {
            return (UIViewController *)cur;
        }
        cur = cur.nextResponder;
        guard++;
    }
    return nil;
}

static void IGRSUBInspectObjectGraph(id _Nullable obj,
                                     NSInteger depth,
                                     NSMutableSet<NSValue *> *visited,
                                     NSString * _Nullable __strong *outMediaID,
                                     NSString * _Nullable __strong *outDashXML,
                                     NSURL * _Nullable __strong *outFallbackURL,
                                     id _Nullable __strong *outPlayer) {
    if (!obj || depth > 3) {
        return;
    }
    NSValue *ptrKey = [NSValue valueWithPointer:(__bridge const void *)obj];
    if ([visited containsObject:ptrKey]) {
        return;
    }
    [visited addObject:ptrKey];

    Class cls = object_getClass(obj);
    NSString *clsName = NSStringFromClass(cls);

    if (!*outPlayer && ([clsName isEqualToString:@"IGFNFVideoPlayer"] || [obj isKindOfClass:[AVPlayer class]])) {
        *outPlayer = obj;
    }

    if (!*outMediaID) {
        for (NSString *sel in @[@"pk", @"mediaPk", @"mediaPK", @"mediaId"]) {
            NSString *val = IGRSUBExtractStringOrData(IGRSUBCallObj(obj, sel));
            if (val.length > 3) {
                *outMediaID = val;
                break;
            }
        }
    }

    if (!*outDashXML) {
        for (NSString *sel in @[@"videoDashManifest", @"dashManifest", @"dashManifestData"]) {
            NSString *xml = IGRSUBExtractStringOrData(IGRSUBCallObj(obj, sel));
            if (xml.length > 40 && [xml containsString:@"<MPD"]) {
                *outDashXML = xml;
                break;
            }
        }
    }

    if (!*outFallbackURL) {
        for (NSString *sel in @[@"audioURL", @"videoURL", @"progressiveDownloadURL", @"url"]) {
            NSURL *u = IGRSUBExtractURL(IGRSUBCallObj(obj, sel));
            if (u) {
                *outFallbackURL = u;
                break;
            }
        }
        if (!*outFallbackURL) {
            id allURLs = IGRSUBCallObj(obj, @"allVideoURLs");
            if ([allURLs isKindOfClass:[NSSet class]]) {
                for (id item in (NSSet *)allURLs) {
                    NSURL *u = IGRSUBExtractURL(item);
                    if (u) {
                        *outFallbackURL = u;
                        break;
                    }
                }
            } else if ([allURLs isKindOfClass:[NSArray class]]) {
                for (id item in (NSArray *)allURLs) {
                    NSURL *u = IGRSUBExtractURL(item);
                    if (u) {
                        *outFallbackURL = u;
                        break;
                    }
                }
            }
        }
    }

    if (*outMediaID && (*outDashXML || *outFallbackURL) && *outPlayer) {
        return;
    }

    NSArray<NSString *> *childSelectors = @[
        @"video", @"media", @"feedItem", @"item", @"videoPlayer",
        @"player", @"videoView", @"overlayView", @"viewModel", @"currentMedia"
    ];
    for (NSString *sel in childSelectors) {
        id child = IGRSUBCallObj(obj, sel);
        if (child && child != obj) {
            IGRSUBInspectObjectGraph(child, depth + 1, visited, outMediaID, outDashXML, outFallbackURL, outPlayer);
            if (*outMediaID && (*outDashXML || *outFallbackURL) && *outPlayer) {
                return;
            }
        }
    }

    if (!IGRSUBIsSwiftClass(cls)) {
        Class walk = cls;
        NSInteger superDepth = 0;
        while (walk && walk != [NSObject class] && walk != [UIView class] && walk != [UIResponder class] && superDepth < 4) {
            if (IGRSUBIsSwiftClass(walk)) {
                break;
            }
            unsigned int ivarCount = 0;
            Ivar *ivars = class_copyIvarList(walk, &ivarCount);
            if (ivars) {
                for (unsigned int i = 0; i < ivarCount; i++) {
                    const char *name = ivar_getName(ivars[i]);
                    const char *enc = ivar_getTypeEncoding(ivars[i]);
                    if (!IGRSUBIvarIsSafeStrongCandidate(walk, name, enc)) {
                        continue;
                    }
                    @try {
                        id ivarVal = object_getIvar(obj, ivars[i]);
                        if (!ivarVal) {
                            continue;
                        }
                        if (!*outDashXML && (strstr(name, "dash") != NULL || strstr(name, "Dash") != NULL)) {
                            NSString *xml = IGRSUBExtractStringOrData(ivarVal);
                            if (xml.length > 40 && [xml containsString:@"<MPD"]) {
                                *outDashXML = xml;
                            }
                        } else if (!*outMediaID && (strcmp(name, "_pk") == 0 || strstr(name, "mediaPK") != NULL || strstr(name, "mediaPk") != NULL)) {
                            NSString *pk = IGRSUBExtractStringOrData(ivarVal);
                            if (pk.length > 3) {
                                *outMediaID = pk;
                            }
                        } else if (depth < 2 && ![ivarVal isKindOfClass:[NSString class]] && ![ivarVal isKindOfClass:[NSData class]] && ![ivarVal isKindOfClass:[NSURL class]]) {
                            IGRSUBInspectObjectGraph(ivarVal, depth + 1, visited, outMediaID, outDashXML, outFallbackURL, outPlayer);
                        }
                    } @catch (NSException * __unused ex) {
                        continue;
                    }
                    if (*outMediaID && (*outDashXML || *outFallbackURL) && *outPlayer) {
                        break;
                    }
                }
                free(ivars);
            }
            walk = class_getSuperclass(walk);
            superDepth++;
        }
    }
}

#pragma mark - Native Gesture & Settings Entry Helper (Zero Floating Buttons)

@interface IGRSUBSettingsTriggerHelper : NSObject
@property (nonatomic, weak, nullable) UIViewController *hostViewController;
- (void)handleOpenSettings:(id _Nullable)sender;
- (void)handleTwoFingerDoubleTap:(UITapGestureRecognizer *)gesture;
@end

@implementation IGRSUBSettingsTriggerHelper

- (void)handleOpenSettings:(id _Nullable)sender {
    (void)sender;
    UIViewController *vc = self.hostViewController;
    if (vc) {
        [[IGRSUBCoordinator sharedCoordinator] presentSettingsFromViewController:vc];
    }
}

- (void)handleTwoFingerDoubleTap:(UITapGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateEnded) {
        return;
    }
    UIViewController *vc = IGRSUBOwningViewController(gesture.view);
    if (vc) {
        [[IGRSUBCoordinator sharedCoordinator] presentSettingsFromViewController:vc];
    }
}

@end

static void IGRSUBInstallTwoFingerGestureIfNeeded(UICollectionViewCell *cell) {
    if (!cell || objc_getAssociatedObject(cell, kIGRSUBGestureInstalledKey)) {
        return;
    }
    IGRSUBSettingsTriggerHelper *helper = [[IGRSUBSettingsTriggerHelper alloc] init];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:helper action:@selector(handleTwoFingerDoubleTap:)];
    tap.numberOfTouchesRequired = 2;
    tap.numberOfTapsRequired = 2;
    tap.cancelsTouchesInView = NO;
    tap.delaysTouchesBegan = NO;
    tap.delaysTouchesEnded = NO;
    [cell.contentView addGestureRecognizer:tap];
    objc_setAssociatedObject(cell, kIGRSUBGestureInstalledKey, helper, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void IGRSUBAttachNativeSettingsBarButton(UIViewController *vc) {
    if (!vc || !vc.navigationItem) {
        return;
    }
    for (UIBarButtonItem *item in vc.navigationItem.rightBarButtonItems) {
        if (item.tag == kIGRSUBSettingsBarButtonTag) {
            return;
        }
    }
    IGRSUBSettingsTriggerHelper *helper = objc_getAssociatedObject(vc, kIGRSUBSettingsHelperKey);
    if (!helper) {
        helper = [[IGRSUBSettingsTriggerHelper alloc] init];
        helper.hostViewController = vc;
        objc_setAssociatedObject(vc, kIGRSUBSettingsHelperKey, helper, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    UIImage *icon = [UIImage systemImageNamed:@"captions.bubble"];
    UIBarButtonItem *btn = nil;
    if (icon) {
        btn = [[UIBarButtonItem alloc] initWithImage:icon
                                               style:UIBarButtonItemStylePlain
                                              target:helper
                                              action:@selector(handleOpenSettings:)];
    } else {
        btn = [[UIBarButtonItem alloc] initWithTitle:@"ترجمة"
                                               style:UIBarButtonItemStylePlain
                                              target:helper
                                              action:@selector(handleOpenSettings:)];
    }
    btn.tag = kIGRSUBSettingsBarButtonTag;
    btn.accessibilityLabel = @"إعدادات ترجمة الريلز";

    NSMutableArray<UIBarButtonItem *> *items = [NSMutableArray array];
    if (vc.navigationItem.rightBarButtonItems.count > 0) {
        [items addObjectsFromArray:vc.navigationItem.rightBarButtonItems];
    }
    [items addObject:btn];
    vc.navigationItem.rightBarButtonItems = items;
}

#pragma mark - Active Reel Evaluation & Activation

static BOOL IGRSUBCellIsPrimaryVisibleOnScreen(UICollectionViewCell *cell) {
    UIWindow *win = cell.window;
    if (!win || cell.hidden || cell.alpha < 0.5) {
        return NO;
    }
    CGRect frameInWin = [cell convertRect:cell.bounds toView:win];
    if (CGRectIsEmpty(frameInWin) || frameInWin.size.height < 200.0) {
        return NO;
    }
    CGRect inter = CGRectIntersection(frameInWin, win.bounds);
    CGFloat visibleRatio = inter.size.height / MAX(1.0, win.bounds.size.height);
    return (visibleRatio >= 0.55);
}

static void IGRSUBEvaluateCandidateCell(UICollectionViewCell *cell) {
    if (!cell || !IGRSUBCellIsPrimaryVisibleOnScreen(cell)) {
        return;
    }
    IGRSUBInstallTwoFingerGestureIfNeeded(cell);

    NSString *mediaID = nil;
    NSString *dashXML = nil;
    NSURL *fallbackURL = nil;
    id playerObj = nil;

    NSMutableSet<NSValue *> *visited = [NSMutableSet set];
    IGRSUBInspectObjectGraph(cell, 0, visited, &mediaID, &dashXML, &fallbackURL, &playerObj);

    if (!playerObj || (!dashXML && !fallbackURL)) {
        AVPlayer *avPlayer = IGRSUBFindAVPlayerInView(cell, 0);
        if (avPlayer) {
            if (!playerObj) {
                playerObj = avPlayer;
            }
            if (!fallbackURL && [avPlayer.currentItem.asset isKindOfClass:[AVURLAsset class]]) {
                NSURL *assetURL = ((AVURLAsset *)avPlayer.currentItem.asset).URL;
                if (assetURL.absoluteString.length > 0) {
                    fallbackURL = assetURL;
                }
            }
        }
    }

    if (!mediaID || (!dashXML && !fallbackURL) || !playerObj) {
        UIViewController *ownerVC = IGRSUBOwningViewController(cell);
        if (ownerVC) {
            IGRSUBInspectObjectGraph(ownerVC, 1, visited, &mediaID, &dashXML, &fallbackURL, &playerObj);
        }
    }

    if (!dashXML && !fallbackURL) {
        return;
    }
    if (mediaID.length == 0) {
        mediaID = fallbackURL.absoluteString ?: [NSString stringWithFormat:@"reel_%lu", (unsigned long)dashXML.hash];
    }

    CGFloat bottomInset = MAX(152.0, cell.safeAreaInsets.bottom + 118.0);
    IGRSUBCoordinator *coordinator = [IGRSUBCoordinator sharedCoordinator];

    if (gActiveReelsCell == cell && gActiveMediaID && [gActiveMediaID isEqualToString:mediaID]) {
        [coordinator updateBottomInset:bottomInset];
        return;
    }

    gActiveReelsCell = cell;
    gActiveMediaID = [mediaID copy];

    [coordinator attachToContainerView:cell.contentView bottomInset:bottomInset];

    __weak id weakPlayer = playerObj;
    __weak UICollectionViewCell *weakCell = cell;
    [coordinator activateMediaID:mediaID
                 dashManifestXML:dashXML
                     fallbackURL:fallbackURL
             currentTimeProvider:^NSTimeInterval {
                 id strongPlayer = weakPlayer;
                 NSTimeInterval t = IGRSUBReadTimeFromPlayer(strongPlayer);
                 if (t >= 0.0) {
                     return t;
                 }
                 UICollectionViewCell *strongCell = weakCell;
                 if (strongCell) {
                     AVPlayer *av = IGRSUBFindAVPlayerInView(strongCell, 0);
                     NSTimeInterval avT = IGRSUBReadTimeFromPlayer(av);
                     if (avT >= 0.0) {
                         return avT;
                     }
                 }
                 return 0.0;
             }];
}

static void IGRSUBScheduleCellEvaluation(UICollectionViewCell *cell) {
    if (!cell) {
        return;
    }
    __weak UICollectionViewCell *weakCell = cell;
    if (gEvaluationScheduled) {
        return;
    }
    gEvaluationScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        gEvaluationScheduled = NO;
        UICollectionViewCell *strongCell = weakCell;
        if (strongCell) {
            IGRSUBEvaluateCandidateCell(strongCell);
        }
    });
}

static void IGRSUBDeactivateIfActiveCell(UICollectionViewCell * _Nullable cell) {
    if (!cell || cell == gActiveReelsCell) {
        gActiveReelsCell = nil;
        gActiveMediaID = nil;
        [[IGRSUBCoordinator sharedCoordinator] deactivateCurrentMedia];
    }
}

#pragma mark - Safe Per-Class Swizzling Trampolines

static IMP _Nullable IGRSUBInstallSwizzle(Class cls, SEL sel, IMP newIMP) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        return NULL;
    }
    IMP origIMP = method_getImplementation(m);
    if (class_addMethod(cls, sel, newIMP, method_getTypeEncoding(m))) {
        return origIMP;
    }
    return method_setImplementation(m, newIMP);
}

// 1) IGSundialViewerVideoCell
static IMP _Nullable gOrigVideoCellDidMove = NULL;
static IMP _Nullable gOrigVideoCellLayout = NULL;
static IMP _Nullable gOrigVideoCellReuse = NULL;

static void IGRSUB_VideoCell_didMoveToWindow(id self, SEL _cmd) {
    if (gOrigVideoCellDidMove) {
        ((void (*)(id, SEL))gOrigVideoCellDidMove)(self, _cmd);
    }
    UICollectionViewCell *cell = (UICollectionViewCell *)self;
    if (cell.window) {
        IGRSUBScheduleCellEvaluation(cell);
    } else {
        IGRSUBDeactivateIfActiveCell(cell);
    }
}

static void IGRSUB_VideoCell_layoutSubviews(id self, SEL _cmd) {
    if (gOrigVideoCellLayout) {
        ((void (*)(id, SEL))gOrigVideoCellLayout)(self, _cmd);
    }
    UICollectionViewCell *cell = (UICollectionViewCell *)self;
    if (cell.window && IGRSUBCellIsPrimaryVisibleOnScreen(cell)) {
        if (gActiveReelsCell != cell) {
            IGRSUBScheduleCellEvaluation(cell);
        } else {
            CGFloat bottomInset = MAX(152.0, cell.safeAreaInsets.bottom + 118.0);
            [[IGRSUBCoordinator sharedCoordinator] updateBottomInset:bottomInset];
        }
    }
}

static void IGRSUB_VideoCell_prepareForReuse(id self, SEL _cmd) {
    IGRSUBDeactivateIfActiveCell((UICollectionViewCell *)self);
    if (gOrigVideoCellReuse) {
        ((void (*)(id, SEL))gOrigVideoCellReuse)(self, _cmd);
    }
}

// 2) IGSundialViewerCarouselVideoCell
static IMP _Nullable gOrigCarouselCellDidMove = NULL;
static IMP _Nullable gOrigCarouselCellLayout = NULL;
static IMP _Nullable gOrigCarouselCellReuse = NULL;

static void IGRSUB_CarouselCell_didMoveToWindow(id self, SEL _cmd) {
    if (gOrigCarouselCellDidMove) {
        ((void (*)(id, SEL))gOrigCarouselCellDidMove)(self, _cmd);
    }
    UICollectionViewCell *cell = (UICollectionViewCell *)self;
    if (cell.window) {
        IGRSUBScheduleCellEvaluation(cell);
    } else {
        IGRSUBDeactivateIfActiveCell(cell);
    }
}

static void IGRSUB_CarouselCell_layoutSubviews(id self, SEL _cmd) {
    if (gOrigCarouselCellLayout) {
        ((void (*)(id, SEL))gOrigCarouselCellLayout)(self, _cmd);
    }
    UICollectionViewCell *cell = (UICollectionViewCell *)self;
    if (cell.window && IGRSUBCellIsPrimaryVisibleOnScreen(cell)) {
        if (gActiveReelsCell != cell) {
            IGRSUBScheduleCellEvaluation(cell);
        }
    }
}

static void IGRSUB_CarouselCell_prepareForReuse(id self, SEL _cmd) {
    IGRSUBDeactivateIfActiveCell((UICollectionViewCell *)self);
    if (gOrigCarouselCellReuse) {
        ((void (*)(id, SEL))gOrigCarouselCellReuse)(self, _cmd);
    }
}

// 3) Reels Feed Controllers
static IMP _Nullable gOrigFeedWillDisappear = NULL;
static IMP _Nullable gOrigProfileFeedWillDisappear = NULL;
static IMP _Nullable gOrigDirectFeedWillDisappear = NULL;

static void IGRSUB_FeedVC_viewWillDisappear(id self, SEL _cmd, BOOL animated) {
    if (gOrigFeedWillDisappear) {
        ((void (*)(id, SEL, BOOL))gOrigFeedWillDisappear)(self, _cmd, animated);
    }
    IGRSUBDeactivateIfActiveCell(nil);
}

static void IGRSUB_ProfileFeedVC_viewWillDisappear(id self, SEL _cmd, BOOL animated) {
    if (gOrigProfileFeedWillDisappear) {
        ((void (*)(id, SEL, BOOL))gOrigProfileFeedWillDisappear)(self, _cmd, animated);
    }
    IGRSUBDeactivateIfActiveCell(nil);
}

static void IGRSUB_DirectFeedVC_viewWillDisappear(id self, SEL _cmd, BOOL animated) {
    if (gOrigDirectFeedWillDisappear) {
        ((void (*)(id, SEL, BOOL))gOrigDirectFeedWillDisappear)(self, _cmd, animated);
    }
    IGRSUBDeactivateIfActiveCell(nil);
}

// 4) Native Settings Controllers
static IMP _Nullable gOrigBeeSettingsAppear = NULL;
static IMP _Nullable gOrigIGAccessSettingsAppear = NULL;

static void IGRSUB_BeeSettings_viewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (gOrigBeeSettingsAppear) {
        ((void (*)(id, SEL, BOOL))gOrigBeeSettingsAppear)(self, _cmd, animated);
    }
    IGRSUBAttachNativeSettingsBarButton((UIViewController *)self);
}

static void IGRSUB_IGAccessSettings_viewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (gOrigIGAccessSettingsAppear) {
        ((void (*)(id, SEL, BOOL))gOrigIGAccessSettingsAppear)(self, _cmd, animated);
    }
    IGRSUBAttachNativeSettingsBarButton((UIViewController *)self);
}

#pragma mark - Silent Bootstrap

@implementation IGRSUBBridge

+ (void)installIfNeeded {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class videoCellCls = NSClassFromString(@"IGSundialViewerVideoCell");
        if (videoCellCls) {
            gOrigVideoCellDidMove = IGRSUBInstallSwizzle(videoCellCls, @selector(didMoveToWindow), (IMP)IGRSUB_VideoCell_didMoveToWindow);
            gOrigVideoCellLayout = IGRSUBInstallSwizzle(videoCellCls, @selector(layoutSubviews), (IMP)IGRSUB_VideoCell_layoutSubviews);
            gOrigVideoCellReuse = IGRSUBInstallSwizzle(videoCellCls, @selector(prepareForReuse), (IMP)IGRSUB_VideoCell_prepareForReuse);
        }

        Class carouselCellCls = NSClassFromString(@"IGSundialViewerCarouselVideoCell");
        if (carouselCellCls && carouselCellCls != videoCellCls) {
            gOrigCarouselCellDidMove = IGRSUBInstallSwizzle(carouselCellCls, @selector(didMoveToWindow), (IMP)IGRSUB_CarouselCell_didMoveToWindow);
            gOrigCarouselCellLayout = IGRSUBInstallSwizzle(carouselCellCls, @selector(layoutSubviews), (IMP)IGRSUB_CarouselCell_layoutSubviews);
            gOrigCarouselCellReuse = IGRSUBInstallSwizzle(carouselCellCls, @selector(prepareForReuse), (IMP)IGRSUB_CarouselCell_prepareForReuse);
        }

        Class feedVCCls = NSClassFromString(@"IGSundialFeedViewController");
        if (feedVCCls) {
            gOrigFeedWillDisappear = IGRSUBInstallSwizzle(feedVCCls, @selector(viewWillDisappear:), (IMP)IGRSUB_FeedVC_viewWillDisappear);
        }

        Class profileFeedVCCls = NSClassFromString(@"IGSundialProfileFeedViewController");
        if (profileFeedVCCls) {
            gOrigProfileFeedWillDisappear = IGRSUBInstallSwizzle(profileFeedVCCls, @selector(viewWillDisappear:), (IMP)IGRSUB_ProfileFeedVC_viewWillDisappear);
        }

        Class directFeedVCCls = NSClassFromString(@"IGDirectReplySundialFeedViewController");
        if (directFeedVCCls) {
            gOrigDirectFeedWillDisappear = IGRSUBInstallSwizzle(directFeedVCCls, @selector(viewWillDisappear:), (IMP)IGRSUB_DirectFeedVC_viewWillDisappear);
        }

        Class beeSettingsCls = NSClassFromString(@"BeeGramInternalSettingsViewController");
        if (beeSettingsCls) {
            gOrigBeeSettingsAppear = IGRSUBInstallSwizzle(beeSettingsCls, @selector(viewDidAppear:), (IMP)IGRSUB_BeeSettings_viewDidAppear);
        }

        Class igAccessCls = NSClassFromString(@"IGSettingsAccessibilityViewController");
        if (igAccessCls) {
            gOrigIGAccessSettingsAppear = IGRSUBInstallSwizzle(igAccessCls, @selector(viewDidAppear:), (IMP)IGRSUB_IGAccessSettings_viewDidAppear);
        }
    });
}

@end

__attribute__((constructor))
static void IGRSUBBridgeBootstrap(void) {
    // Silent initialization after launch so all dynamic frameworks are loaded; zero UI alerts.
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(__unused NSNotification *note) {
        [IGRSUBBridge installIfNeeded];
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [IGRSUBBridge installIfNeeded];
    });
}

NS_ASSUME_NONNULL_END
