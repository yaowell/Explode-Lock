//
//  ELAExplodeAnimation.m
//  ExplodeLockAnimation
//

#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>
#import <stdarg.h>
#import <stdio.h>

#pragma mark - 可调参数

static const NSInteger kELAColumns = 9;
static const NSInteger kELARows    = 19;

// 动画时长（秒）—— 0.5 → 0.8 让爆炸更慢更明显
static const NSTimeInterval kELABaseDuration   = 0.8;
static const NSTimeInterval kELADurationJitter = 0.15;

// 炸开的飞行距离（点）
static const CGFloat kELAInnerTravel = 90.0;
static const CGFloat kELAOuterTravel = 340.0;

// 覆盖层 window tag
static const NSInteger kELAOverlayTag = 0xE1A0;

#pragma mark - 日志

static void ELALog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

    NSLog(@"[ExplodeLockAnimation] %@", msg);

    static NSArray<NSString *> *paths = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        paths = @[
            @"/var/mobile/ExplodeLockAnimation.log",
            @"/var/jb/tmp/ExplodeLockAnimation.log",
            @"/tmp/ExplodeLockAnimation.log",
        ];
    });

    for (NSString *path in paths) {
        FILE *fp = fopen(path.UTF8String, "a");
        if (fp) {
            fprintf(fp, "%s %s\n",
                    [[NSDate date].description UTF8String],
                    msg.UTF8String);
            fclose(fp);
            break;
        }
    }
}

#pragma mark - 快照（已优化速度）

static UIImage *ELACaptureScreen(void) {
    UIApplication *app = [UIApplication sharedApplication];
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    for (UIWindow *w in app.windows) {
        if (w.hidden || w.alpha < 0.01 || w.bounds.size.width < 1) continue;
        if (w.tag == kELAOverlayTag) continue;
        [windows addObject:w];
    }
#pragma clang diagnostic pop

    if (windows.count == 0) {
        ELALog(@"capture: no candidate windows");
        return nil;
    }

    [windows sortUsingComparator:^NSComparisonResult(UIWindow *a, UIWindow *b) {
        if (a.windowLevel < b.windowLevel) return NSOrderedAscending;
        if (a.windowLevel > b.windowLevel) return NSOrderedDescending;
        return NSOrderedSame;
    }];

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CGRect bounds = [UIScreen mainScreen].bounds;
#pragma clang diagnostic pop

    // 速度优化：1.5x 而不是 2x，数据量减少 ~44%
    UIGraphicsBeginImageContextWithOptions(bounds.size, YES, 1.5);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) { UIGraphicsEndImageContext(); return nil; }

    CGContextSetFillColorWithColor(ctx, [UIColor blackColor].CGColor);
    CGContextFillRect(ctx, bounds);

    // 速度优化：只有最上层 window 用 drawViewHierarchy（保证壁纸/复杂效果），
    // 其他 window（状态栏、次要层）用 renderInContext（快 5-10 倍）
    UIWindow *mainWindow = windows.lastObject;

    for (UIWindow *w in windows) {
        CGContextSaveGState(ctx);
        CGContextTranslateCTM(ctx, w.frame.origin.x, w.frame.origin.y);

        if (w == mainWindow) {
            BOOL drawn = NO;
            @try {
                drawn = [w drawViewHierarchyInRect:w.bounds afterScreenUpdates:NO];
            } @catch (NSException *e) {
                ELALog(@"capture: drawViewHierarchy exception: %@", e);
                drawn = NO;
            }
            if (!drawn) {
                @try { [w.layer renderInContext:ctx]; }
                @catch (NSException *e) { ELALog(@"capture: renderInContext exception: %@", e); }
            }
        } else {
            // 非主窗口走快速路径
            @try { [w.layer renderInContext:ctx]; }
            @catch (NSException *e) { }
        }
        CGContextRestoreGState(ctx);
    }

    UIImage *image = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return image;
}

#pragma mark - 预创建 overlay window

static UIWindow *gELAOverlayWindow = nil;

static UIWindow *ELAEnsureOverlayWindow(void) {
    if (gELAOverlayWindow) return gELAOverlayWindow;

    UIWindow *window = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            if (scene.activationState == UISceneActivationStateBackground) continue;
            window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
            break;
        }
    }
    if (!window) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
#pragma clang diagnostic pop
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    window.frame = [UIScreen mainScreen].bounds;
#pragma clang diagnostic pop
    window.windowLevel = 1000000.0;
    window.tag = kELAOverlayTag;
    window.backgroundColor = [UIColor blackColor];
    window.userInteractionEnabled = NO;
    window.hidden = YES; // 预创建时保持隐藏

    gELAOverlayWindow = window;
    return window;
}

#pragma mark - 动画器

@interface ELAAnimator : NSObject
@property (atomic, assign) BOOL playing;
@property (nonatomic, strong) UIWindow *overlayWindow;
@property (nonatomic, copy) void (^pendingAction)(void);
@property (atomic, assign) CFAbsoluteTime suppressUntil;
@property (atomic, assign) NSTimeInterval plannedTotalDuration;
+ (instancetype)shared;
- (NSTimeInterval)plannedTotalDurationValue;
- (BOOL)playWithCompletion:(void (^)(void))completion;
@end

@implementation ELAAnimator

+ (instancetype)shared {
    static ELAAnimator *shared = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        shared = [[ELAAnimator alloc] init];
    });
    return shared;
}

- (NSTimeInterval)plannedTotalDurationValue {
    return kELABaseDuration + kELADurationJitter + 0.06;
}

- (UIWindow *)makeOverlayWindow {
    // 复用预创建的 window，只重置 rootViewController（比每次新建快 10-30ms）
    UIWindow *window = ELAEnsureOverlayWindow();

    UIViewController *vc = [[UIViewController alloc] init];
    vc.view.backgroundColor = [UIColor blackColor];
    vc.view.userInteractionEnabled = NO;
    window.rootViewController = vc;

    window.hidden = NO;
    [window makeKeyAndVisible];

    return window;
}

- (BOOL)canPlay {
    @synchronized (self) {
        if (self.playing) return NO;
        if (CFAbsoluteTimeGetCurrent() < self.suppressUntil) return NO;
        return YES;
    }
}

- (void)enqueuePendingAction:(void (^)(void))action {
    @synchronized (self) {
        if (!self.pendingAction && action) {
            self.pendingAction = action;
        }
    }
}

- (BOOL)playWithCompletion:(void (^)(void))completion {
    @synchronized (self) {
        if (self.playing) return NO;
        self.playing = YES;
    }
    if (![NSThread isMainThread]) {
        ELALog(@"play called off main thread — dispatch to main");
        dispatch_async(dispatch_get_main_queue(), ^{
            [self playInternalWithCompletion:completion];
        });
        return YES;
    }
    return [self playInternalWithCompletion:completion];
}

// 彻底清理 overlay 并归还 key window
- (void)cleanupAndFinish:(void (^)(void))completion {
    UIWindow *w = self.overlayWindow;
    self.overlayWindow = nil;

    if (w) {
        // 关键：清空 rootViewController 会释放 stage + 所有 171 个 tile layer，
        // 避免亮屏时系统短暂重绘残留粒子
        w.rootViewController = nil;
        w.hidden = YES;

        // 如果 overlay 还是 key window，归还给其他可见窗口
        // （避免亮屏时系统恢复 key window 时的视觉过渡）
        if (w.isKeyWindow) {
            UIApplication *app = [UIApplication sharedApplication];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            for (UIWindow *other in app.windows) {
                if (other != w && !other.hidden && other.alpha > 0.01) {
                    [other makeKeyWindow];
                    break;
                }
            }
#pragma clang diagnostic pop
        }
    }

    self.playing = NO;
    if (completion) completion();

    void (^pending)(void) = nil;
    @synchronized (self) {
        pending = self.pendingAction;
        self.pendingAction = nil;
    }
    if (pending) pending();
}

- (BOOL)playInternalWithCompletion:(void (^)(void))completion {
    self.suppressUntil = CFAbsoluteTimeGetCurrent() + 3.0;
    self.plannedTotalDuration = [self plannedTotalDurationValue];

    UIImage *snapshot = ELACaptureScreen();
    if (!snapshot || !snapshot.CGImage) {
        ELALog(@"snapshot failed, fallback");
        self.playing = NO;
        return NO;
    }

    UIWindow *window = [self makeOverlayWindow];
    if (!window) { self.playing = NO; return NO; }
    self.overlayWindow = window;

    UIView *root = window.rootViewController.view;
    CGRect bounds = root.bounds;

    UIView *stage = [[UIView alloc] initWithFrame:bounds];
    stage.backgroundColor = [UIColor blackColor];
    stage.userInteractionEnabled = NO;
    [root addSubview:stage];

    CGImageRef full = snapshot.CGImage;
    const CGFloat W = bounds.size.width;
    const CGFloat H = bounds.size.height;
    const CGFloat scale = snapshot.scale > 0 ? snapshot.scale : 1.5;
    const CGFloat tileW = W / (CGFloat)kELAColumns;
    const CGFloat tileH = H / (CGFloat)kELARows;
    const CGPoint center = CGPointMake(W * 0.5, H * 0.5);
    const CGFloat maxDist = hypot(W * 0.5, H * 0.5);

    __block NSTimeInterval totalDuration = kELABaseDuration;

    for (NSInteger row = 0; row < kELARows; row++) {
        for (NSInteger col = 0; col < kELAColumns; col++) {
            CGRect pixelRect = CGRectMake(col * tileW * scale,
                                          row * tileH * scale,
                                          ceil(tileW * scale) + 1,
                                          ceil(tileH * scale) + 1);
            CGImageRef tile = CGImageCreateWithImageInRect(full, pixelRect);
            if (!tile) continue;

            CALayer *layer = [CALayer layer];
            layer.frame = CGRectMake(col * tileW, row * tileH, tileW + 0.6, tileH + 0.6);
            layer.contents = (__bridge id)tile;
            layer.contentsScale = scale;
            layer.contentsGravity = kCAGravityResize;
            layer.masksToBounds = YES;
            layer.allowsEdgeAntialiasing = YES;
            [stage.layer addSublayer:layer];
            CGImageRelease(tile);

            CGPoint pos = layer.position;
            CGFloat dx = pos.x - center.x;
            CGFloat dy = pos.y - center.y;
            CGFloat dist = hypot(dx, dy);
            CGFloat ratio = maxDist > 0 ? dist / maxDist : 0.0;
            if (dist < 0.001) {
                dx = ((CGFloat)arc4random_uniform(200) / 100.0) - 1.0;
                dy = ((CGFloat)arc4random_uniform(200) / 100.0) - 1.0;
                dist = hypot(dx, dy);
            }
            CGFloat ux = dx / dist;
            CGFloat uy = dy / dist;

            CGFloat travel = kELAInnerTravel + (kELAOuterTravel - kELAInnerTravel) * ratio;
            travel *= 0.82 + (CGFloat)arc4random_uniform(1000) / 2600.0;

            CGFloat jitterX = ((CGFloat)arc4random_uniform(1000) / 1000.0 - 0.5) * 46.0;
            CGFloat jitterY = ((CGFloat)arc4random_uniform(1000) / 1000.0 - 0.5) * 46.0;

            CGPoint to = CGPointMake(pos.x + ux * travel + jitterX,
                                     pos.y + uy * travel + jitterY);

            NSTimeInterval duration = kELABaseDuration
                                    + (CGFloat)arc4random_uniform(1000) / 1000.0 * kELADurationJitter;
            if (duration > totalDuration) totalDuration = duration;

            CABasicAnimation *move = [CABasicAnimation animationWithKeyPath:@"position"];
            move.fromValue = [NSValue valueWithCGPoint:pos];
            move.toValue   = [NSValue valueWithCGPoint:to];
            move.timingFunction = [CAMediaTimingFunction functionWithControlPoints:0.18 :0.62 :0.28 :1.0];

            CGFloat angle = ((CGFloat)arc4random_uniform(1000) / 1000.0 - 0.5) * 0.9;
            CABasicAnimation *rotate = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
            rotate.fromValue = @0.0;
            rotate.toValue   = @(angle);

            CGFloat shrink = 0.72 + (CGFloat)arc4random_uniform(1000) / 1000.0 * 0.28;
            CABasicAnimation *scaleAnim = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
            scaleAnim.fromValue = @1.0;
            scaleAnim.toValue   = @(shrink);

            CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
            fade.fromValue = @1.0;
            fade.toValue   = @0.0;
            fade.beginTime = duration * 0.55;
            fade.duration  = duration * 0.45;

            CAAnimationGroup *group = [CAAnimationGroup animation];
            group.animations = @[ move, rotate, scaleAnim, fade ];
            group.duration = duration;
            group.fillMode = kCAFillModeBoth;
            group.removedOnCompletion = NO;
            [layer addAnimation:group forKey:@"explode"];

            layer.position = to;
            layer.transform = CATransform3DConcat(
                CATransform3DMakeRotation(angle, 0, 0, 1),
                CATransform3DMakeScale(shrink, shrink, 1)
            );
        }
    }

    UIView *fadeView = [[UIView alloc] initWithFrame:bounds];
    fadeView.backgroundColor = [UIColor blackColor];
    fadeView.alpha = 0.0;
    fadeView.userInteractionEnabled = NO;
    [stage addSubview:fadeView];
    [UIView animateWithDuration:0.16
                          delay:MAX(0.0, totalDuration - 0.14)
                        options:UIViewAnimationOptionCurveEaseIn
                     animations:^{ fadeView.alpha = 1.0; }
                     completion:nil];

    NSTimeInterval finishDelay = totalDuration + 0.06;
    ELALog(@"playing explode: %ldx%ld tiles, %.2fs (planned %.2fs)",
           (long)kELAColumns, (long)kELARows, finishDelay, self.plannedTotalDuration);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(finishDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        // 再等 0.05s 让背光归零，避免 overlay 消失后露出还亮着的屏幕
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self cleanupAndFinish:completion];
        });
    });

    return YES;
}

@end

#pragma mark - Hook

static IMP gELOriginalAnimateBacklight4 = NULL;
static IMP gELOriginalAnimateBacklight5 = NULL;
static IMP gELOriginalSetBacklightLevel = NULL;
static IMP gELOriginalLockUI = NULL;
static IMP gELOriginalBacklightFadeDuration = NULL;

static BOOL ELAShouldTakeOver(void) {
    return [[ELAAnimator shared] canPlay];
}

static BOOL ELAIsLockScreenActive(void) {
    Class managerClass = objc_getClass("SBLockScreenManager");
    if (!managerClass) return NO;
    SEL sharedSel = NSSelectorFromString(@"sharedInstance");
    id manager = nil;
    if ([managerClass respondsToSelector:sharedSel]) {
        manager = ((id (*)(id, SEL))objc_msgSend)(managerClass, sharedSel);
    }
    if (!manager) return NO;
    SEL activeSel = NSSelectorFromString(@"isLockScreenActive");
    if ([manager respondsToSelector:activeSel]) {
        return ((BOOL (*)(id, SEL))objc_msgSend)(manager, activeSel);
    }
    return NO;
}

#pragma mark 主入口：backlightFadeDuration

static double ELAHookBacklightFadeDuration(id self, SEL _cmd) {
    double (*orig)(id, SEL) = (double (*)(id, SEL))gELOriginalBacklightFadeDuration;
    double original = orig ? orig(self, _cmd) : 0.35;

    ELAAnimator *animator = [ELAAnimator shared];
    NSTimeInterval planned = animator.plannedTotalDuration > 0
                             ? animator.plannedTotalDuration
                             : [animator plannedTotalDurationValue];

    if (animator.playing) {
        double need = planned + 0.05;
        ELALog(@"backlightFadeDuration (playing): orig=%.3f -> %.3f",
               original, MAX(original, need));
        return MAX(original, need);
    }

    if (ELAShouldTakeOver()) {
        NSTimeInterval est = [animator plannedTotalDurationValue];
        BOOL took = [animator playWithCompletion:^{ }];
        if (took) {
            double result = est + 0.05;
            ELALog(@"backlightFadeDuration -> explode: orig=%.3f -> %.3f",
                   original, result);
            return result;
        }
    }
    return original;
}

#pragma mark 兜底：SBBacklightController

static void ELACallOriginalAnimate4(id self, SEL _cmd, float factor, double duration,
                                    long long source, id completion) {
    void (*fn)(id, SEL, float, double, long long, id) =
        (void (*)(id, SEL, float, double, long long, id))gELOriginalAnimateBacklight4;
    if (fn) fn(self, _cmd, factor, duration, source, completion);
}

static void ELACallOriginalAnimate5(id self, SEL _cmd, float factor, double duration,
                                    long long source, BOOL silently, id completion) {
    void (*fn)(id, SEL, float, double, long long, BOOL, id) =
        (void (*)(id, SEL, float, double, long long, BOOL, id))gELOriginalAnimateBacklight5;
    if (fn) fn(self, _cmd, factor, duration, source, silently, completion);
}

static void ELAHookAnimateBacklight4(id self, SEL _cmd, float factor, double duration,
                                     long long source, id completion) {
    ELAAnimator *animator = [ELAAnimator shared];

    if (factor <= 0.001f && !animator.playing && ELAShouldTakeOver()) {
        [animator playWithCompletion:^{ }];
    }

    ELACallOriginalAnimate4(self, _cmd, factor, duration, source, completion);
}

static void ELAHookAnimateBacklight5(id self, SEL _cmd, float factor, double duration,
                                     long long source, BOOL silently, id completion) {
    ELAAnimator *animator = [ELAAnimator shared];

    if (factor <= 0.001f && !animator.playing && ELAShouldTakeOver()) {
        [animator playWithCompletion:^{ }];
    }

    ELACallOriginalAnimate5(self, _cmd, factor, duration, source, silently, completion);
}

static void ELAHookSetBacklightLevel(id self, SEL _cmd, float level) {
    ELAAnimator *animator = [ELAAnimator shared];

    if (level <= 0.001f && !animator.playing && ELAShouldTakeOver()) {
        [animator playWithCompletion:^{ }];
    }

    void (*fn)(id, SEL, float) = (void (*)(id, SEL, float))gELOriginalSetBacklightLevel;
    if (fn) fn(self, _cmd, level);
}

static void ELAHookLockUI(id self, SEL _cmd, int source, id options) {
    void (*orig)(id, SEL, int, id) = (void (*)(id, SEL, int, id))gELOriginalLockUI;
    if (!ELAIsLockScreenActive() && ELAShouldTakeOver()) {
        BOOL took = [[ELAAnimator shared] playWithCompletion:^{
            if (orig) orig(self, _cmd, source, options);
        }];
        if (took) return;
    }
    if (orig) orig(self, _cmd, source, options);
}

#pragma mark - 安装

static void ELADumpRelatedMethods(Class cls) {
    if (!cls) return;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    NSMutableArray<NSString *> *found = [NSMutableArray array];
    for (unsigned int i = 0; i < count; i++) {
        NSString *name = NSStringFromSelector(method_getName(methods[i]));
        NSString *lower = name.lowercaseString;
        if ([lower containsString:@"backlight"] ||
            [lower containsString:@"animate"] ||
            [lower containsString:@"duration"] ||
            [lower containsString:@"fade"]) {
            [found addObject:name];
        }
    }
    free(methods);
    ELALog(@"related methods on %@: [%@]", NSStringFromClass(cls),
           [found componentsJoinedByString:@", "]);
}

static BOOL ELAInstallHook(Class cls, NSString *selectorName, IMP replacement, IMP *originalOut) {
    if (!cls) return NO;
    SEL sel = NSSelectorFromString(selectorName);
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) {
        ELALog(@"method not found: -[%@ %@]", NSStringFromClass(cls), selectorName);
        return NO;
    }
    IMP original = method_getImplementation(method);
    if (original == replacement) return NO;
    if (originalOut) *originalOut = original;
    method_setImplementation(method, replacement);
    ELALog(@"hooked -[%@ %@] orig=%p", NSStringFromClass(cls), selectorName, original);
    return YES;
}

static void ELAInstallHooks(void) {
    ELALog(@"========== installing hooks ==========");

    Class wakeSettings = objc_getClass("SBFWakeAnimationSettings");
    BOOL installedFade = NO;
    if (wakeSettings) {
        ELADumpRelatedMethods(wakeSettings);
        installedFade = ELAInstallHook(wakeSettings,
                                       @"backlightFadeDuration",
                                       (IMP)ELAHookBacklightFadeDuration,
                                       &gELOriginalBacklightFadeDuration);
    } else {
        ELALog(@"SBFWakeAnimationSettings not found");
    }

    Class backlight = objc_getClass("SBBacklightController");
    BOOL installed4 = NO, installed5 = NO, installedLevel = NO;
    if (backlight) {
        ELADumpRelatedMethods(backlight);
        installed4 = ELAInstallHook(backlight,
                                    @"animateBacklightToFactor:duration:source:completion:",
                                    (IMP)ELAHookAnimateBacklight4,
                                    &gELOriginalAnimateBacklight4);
        installed5 = ELAInstallHook(backlight,
                                    @"animateBacklightToFactor:duration:source:silently:completion:",
                                    (IMP)ELAHookAnimateBacklight5,
                                    &gELOriginalAnimateBacklight5);
        installedLevel = ELAInstallHook(backlight, @"_setBacklightLevel:",
                                        (IMP)ELAHookSetBacklightLevel,
                                        &gELOriginalSetBacklightLevel);
        if (!installedLevel) {
            installedLevel = ELAInstallHook(backlight, @"setBacklightLevel:",
                                            (IMP)ELAHookSetBacklightLevel,
                                            &gELOriginalSetBacklightLevel);
        }
    } else {
        ELALog(@"SBBacklightController not found");
    }

    Class lockScreen = objc_getClass("SBLockScreenManager");
    BOOL installedLock = NO;
    if (lockScreen) {
        installedLock = ELAInstallHook(lockScreen,
                                       @"lockUIFromSource:withOptions:",
                                       (IMP)ELAHookLockUI,
                                       &gELOriginalLockUI);
    }

    ELALog(@"install summary: fade=%d animate4=%d animate5=%d level=%d lock=%d",
           installedFade, installed4, installed5, installedLevel, installedLock);
    ELALog(@"========== hooks installed on iOS %@ ==========",
           [[UIDevice currentDevice] systemVersion]);
}

__attribute__((constructor))
static void ELAInitialize(void) {
    @autoreleasepool {
        ELALog(@"=== constructor fired === bundle=%@",
               [NSBundle mainBundle].bundleIdentifier);

        dispatch_async(dispatch_get_main_queue(), ^{
            ELAInstallHooks();

            // 预创建 overlay window，省下每次息屏 10-30ms 的创建成本
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                ELAEnsureOverlayWindow();
                ELALog(@"overlay window pre-created");
            });
        });
    }
}