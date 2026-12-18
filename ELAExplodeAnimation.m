//
//  ELAExplodeAnimation.m
//  ExplodeLockAnimation
//
//  架构：拦截 _performSleep（电源键）和 idleTimerDidExpire:（自动锁屏），
//  不调原实现 → 屏幕保持全亮 → 在亮屏上播动画 → 动画结束才调原实现真正关屏。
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

static const NSTimeInterval kELABaseDuration   = 0.55;
static const NSTimeInterval kELADurationJitter = 0.08;

static const CGFloat kELAInnerTravel = 90.0;
static const CGFloat kELAOuterTravel = 340.0;

static const NSInteger kELAOverlayTag = 0xE1A0;

// 关键参数（来自 ShatterLock）
static const NSTimeInterval kELAStartDelay = 0.012;  // 12ms：给系统按钮处理这一拍收尾
static const NSTimeInterval kELAWatchdog   = 3.0;    // 卡死保护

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

#pragma mark - 快照

static UIImage *ELACaptureScreen(void) {
    UIApplication *app = [UIApplication sharedApplication];
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    for (UIWindow *w in app.windows) {
        if (w.hidden || w.alpha < 0.01 || w.bounds.size.width < 1) continue;
        if (w.tag == kELAOverlayTag) continue;
        [windows addObject:w];
    }
    if (windows.count == 0) {
        ELALog(@"capture: no candidate windows");
        return nil;
    }

    [windows sortUsingComparator:^NSComparisonResult(UIWindow *a, UIWindow *b) {
        if (a.windowLevel < b.windowLevel) return NSOrderedAscending;
        if (a.windowLevel > b.windowLevel) return NSOrderedDescending;
        return NSOrderedSame;
    }];

    CGRect bounds = [UIScreen mainScreen].bounds;
    UIGraphicsBeginImageContextWithOptions(bounds.size, YES, 1.5);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) { UIGraphicsEndImageContext(); return nil; }

    CGContextSetFillColorWithColor(ctx, [UIColor blackColor].CGColor);
    CGContextFillRect(ctx, bounds);

    for (UIWindow *w in windows) {
        CGContextSaveGState(ctx);
        CGContextTranslateCTM(ctx, w.frame.origin.x, w.frame.origin.y);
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
        CGContextRestoreGState(ctx);
    }

    UIImage *image = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return image;
}

#pragma mark - 动画器

@interface ELAAnimator : NSObject
@property (atomic, assign) BOOL playing;
@property (nonatomic, strong) UIWindow *overlayWindow;
+ (instancetype)shared;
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

- (UIWindow *)makeOverlayWindow {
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
        window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    }
    window.frame = [UIScreen mainScreen].bounds;
    window.windowLevel = 10000000.0;   // 与 ShatterLock 一致
    window.tag = kELAOverlayTag;
    window.backgroundColor = [UIColor blackColor];
    window.opaque = YES;
    window.userInteractionEnabled = NO;
    window.hidden = NO;

    UIViewController *vc = [[UIViewController alloc] init];
    vc.view.backgroundColor = [UIColor blackColor];
    vc.view.userInteractionEnabled = NO;
    window.rootViewController = vc;

    [window makeKeyAndVisible];

    return window;
}

- (BOOL)playWithCompletion:(void (^)(void))completion {
    @synchronized (self) {
        if (self.playing) {
            if (completion) completion();
            return NO;
        }
        self.playing = YES;
    }
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self playInternalWithCompletion:completion];
        });
        return YES;
    }
    [self playInternalWithCompletion:completion];
    return YES;
}

- (void)playInternalWithCompletion:(void (^)(void))completion {
    // 播放前后各还一次内存（来自 ShatterLock）
    malloc_zone_pressure_relief(NULL, 0);

    UIImage *snapshot = ELACaptureScreen();
    if (!snapshot || !snapshot.CGImage) {
        ELALog(@"snapshot failed, fallback");
        self.playing = NO;
        if (completion) completion();
        return;
    }

    UIWindow *window = [self makeOverlayWindow];
    if (!window) { self.playing = NO; if (completion) completion(); return; }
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

    CFTimeInterval t0 = CACurrentMediaTime();
    __block NSTimeInterval totalDuration = kELABaseDuration;

    // 关键：一次 CATransaction 提交所有图层（来自 ShatterLock）
    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    NSMutableArray<CALayer *> *layers = [NSMutableArray array];
    NSMutableArray<NSValue *> *starts  = [NSMutableArray array];
    NSMutableArray<NSValue *> *ends    = [NSMutableArray array];
    NSMutableArray<NSNumber *> *angles = [NSMutableArray array];
    NSMutableArray<NSNumber *> *shrinks = [NSMutableArray array];
    NSMutableArray<NSNumber *> *durations = [NSMutableArray array];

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
            layer.magnificationFilter = scale >= 2 ? kCAFilterLinear : kCAFilterNearest;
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

            NSTimeInterval dur = kELABaseDuration
                               + (CGFloat)arc4random_uniform(1000) / 1000.0 * kELADurationJitter;
            if (dur > totalDuration) totalDuration = dur;

            CGFloat angle = ((CGFloat)arc4random_uniform(1000) / 1000.0 - 0.5) * 0.9;
            CGFloat shrink = 0.72 + (CGFloat)arc4random_uniform(1000) / 1000.0 * 0.28;

            [layers addObject:layer];
            [starts addObject:[NSValue valueWithCGPoint:pos]];
            [ends addObject:[NSValue valueWithCGPoint:to]];
            [angles addObject:@(angle)];
            [shrinks addObject:@(shrink)];
            [durations addObject:@(dur)];
        }
    }
    [CATransaction commit];

    // 统一 beginTime，所有瓦片同步起飞（来自 ShatterLock）
    for (NSUInteger i = 0; i < layers.count; i++) {
        CALayer *layer = layers[i];
        CGPoint pos = [starts[i] CGPointValue];
        CGPoint to  = [ends[i] CGPointValue];
        CGFloat angle = [angles[i] doubleValue];
        CGFloat shrink = [shrinks[i] doubleValue];
        NSTimeInterval dur = [durations[i] doubleValue];

        CABasicAnimation *move = [CABasicAnimation animationWithKeyPath:@"position"];
        move.fromValue = [NSValue valueWithCGPoint:pos];
        move.toValue   = [NSValue valueWithCGPoint:to];
        move.timingFunction = [CAMediaTimingFunction functionWithControlPoints:0.18 :0.62 :0.28 :1.0];

        CABasicAnimation *rot = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
        rot.fromValue = @0.0;
        rot.toValue = @(angle);

        CABasicAnimation *scaleAnim = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
        scaleAnim.fromValue = @1.0;
        scaleAnim.toValue = @(shrink);

        CAKeyframeAnimation *fade = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
        fade.values = @[@1.0, @1.0, @0.0];
        fade.keyTimes = @[@0.0, @0.55, @1.0];
        fade.timingFunctions = @[
            [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear],
            [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut]
        ];

        CAAnimationGroup *group = [CAAnimationGroup animation];
        group.animations = @[ move, rot, scaleAnim, fade ];
        group.duration = dur;
        group.beginTime = t0;                       // 统一时间原点
        group.fillMode = kCAFillModeBackwards;      // 起始态先占位
        group.removedOnCompletion = NO;
        group.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
        [layer addAnimation:group forKey:@"explode"];

        layer.position = to;
        layer.transform = CATransform3DConcat(
            CATransform3DMakeRotation(angle, 0, 0, 1),
            CATransform3DMakeScale(shrink, shrink, 1)
        );
    }

    NSTimeInterval finishDelay = totalDuration + 0.02;
    ELALog(@"playing explode: %ldx%ld tiles, %.2fs", (long)kELAColumns, (long)kELARows, finishDelay);

    // 用 watchdog 和正常收尾共同收尾（来自 ShatterLock）
    __block BOOL fired = NO;
    void (^done)(void) = ^{
        if (fired) return;
        fired = YES;

        // 清理：拆掉所有图层，释放内存
        [stage.layer removeAllAnimations];
        for (CALayer *l in [stage.layer.sublayers copy]) {
            [l removeAllAnimations];
            l.contents = nil;
        }
        stage.layer.sublayers = @[];

        [self.overlayWindow setHidden:YES];
        self.overlayWindow.rootViewController = nil;
        self.overlayWindow = nil;

        malloc_zone_pressure_relief(NULL, 0);

        self.playing = NO;
        if (completion) completion();
    };

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(finishDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), done);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kELAWatchdog * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                       if (!fired) ELALog(@"watchdog fired");
                       done();
                   });
}

@end

#pragma mark - Hook

// 原实现保存
static IMP gELOrigPerformSleep  = NULL;
static IMP gELOrigPlayLockSound = NULL;
static IMP gELOrigIdleExpire    = NULL;

// 状态
static BOOL     gELLockSoundDone = NO;
static uint64_t gELCounter       = 0;

static BOOL ELAIsEnabled(void) {
    id v = [[NSUserDefaults standardUserDefaults] objectForKey:@"fxEnabled"];
    return v ? [v boolValue] : YES;
}

static BOOL ELASkipLowPower(void) {
    id v = [[NSUserDefaults standardUserDefaults] objectForKey:@"fxSkipLPM"];
    return v ? [v boolValue] : YES;
}

static void ELACallOrigPerformSleep(id self, SEL _cmd) {
    void (*fn)(id, SEL) = (void (*)(id, SEL))gELOrigPerformSleep;
    if (fn) fn(self, _cmd);
}

static void ELACallOrigPlayLockSound(id self, SEL _cmd) {
    void (*fn)(id, SEL) = (void (*)(id, SEL))gELOrigPlayLockSound;
    if (fn) fn(self, _cmd);
}

static void ELACallOrigIdleExpire(id self, SEL _cmd, id timer) {
    void (*fn)(id, SEL, id) = (void (*)(id, SEL, id))gELOrigIdleExpire;
    if (fn) fn(self, _cmd, timer);
}

#pragma mark - 入口 1：电源键

static void ELAHookPerformSleep(id self, SEL _cmd) {
    ELAAnimator *animator = [ELAAnimator shared];

    // 已经在播 → 直接放行原实现
    if (animator.playing) {
        ELALog(@"performSleep: already playing, pass through");
        ELACallOrigPerformSleep(self, _cmd);
        return;
    }

    // 关闭特效 → 直接放行
    if (!ELAIsEnabled()) {
        ELACallOrigPerformSleep(self, _cmd);
        return;
    }

    // 1) 提前播锁屏音（听觉零延迟）
    if (gELOrigPlayLockSound && [self respondsToSelector:@selector(_playLockSound)]) {
        @try {
            ELACallOrigPlayLockSound(self, @selector(_playLockSound));
            gELLockSoundDone = YES;
            // 1.2 秒后复位标志，防止状态残留导致下次静音
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                               gELLockSoundDone = NO;
                           });
        } @catch (NSException *e) {
            ELALog(@"lock sound failed: %@", e);
        }
    }

    // 2) 给自己 12ms，然后接管
    uint64_t token = ++gELCounter;
    ELALog(@"performSleep intercepted, token=%llu, delay=12ms", token);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kELAStartDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (token != gELCounter) {
            ELALog(@"performSleep: token invalidated (%llu vs %llu)", token, gELCounter);
            return;
        }
        [animator playWithCompletion:^{
            // 3) 动画播完，才把「关屏」放给系统
            if (token == gELCounter) {
                ELALog(@"performSleep: animation done, calling original sleep");
                ELACallOrigPerformSleep(self, _cmd);
            }
        }];
    });

    // 注意：这里【故意不调】原 _performSleep，屏幕保持点亮
}

#pragma mark - 声音防重复

static void ELAHookPlayLockSound(id self, SEL _cmd) {
    if (gELLockSoundDone) {
        // 上面已经提前播过，系统再调就吞掉
        ELALog(@"playLockSound: already played, suppressed");
        return;
    }
    ELACallOrigPlayLockSound(self, _cmd);
}

#pragma mark - 入口 2：自动锁屏

static void ELAHookIdleExpire(id self, SEL _cmd, id timer) {
    ELAAnimator *animator = [ELAAnimator shared];

    if (animator.playing) {
        ELACallOrigIdleExpire(self, _cmd, timer);
        return;
    }

    if (!ELAIsEnabled()) {
        ELACallOrigIdleExpire(self, _cmd, timer);
        return;
    }

    if (ELASkipLowPower() && [NSProcessInfo processInfo].isLowPowerModeEnabled) {
        ELALog(@"idleExpire: low power mode, skip");
        ELACallOrigIdleExpire(self, _cmd, timer);
        return;
    }

    uint64_t token = ++gELCounter;
    ELALog(@"idleExpire intercepted, token=%llu", token);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kELAStartDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (token != gELCounter) {
            ELALog(@"idleExpire: token invalidated");
            return;
        }
        [animator playWithCompletion:^{
            if (token == gELCounter) {
                ELALog(@"idleExpire: animation done, calling original expire");
                ELACallOrigIdleExpire(self, _cmd, timer);
            }
        }];
    });
}

#pragma mark - 安装

static void ELAInstallHook(Class cls, NSString *selectorName, IMP replacement, IMP *originalOut) {
    if (!cls) return;
    SEL sel = NSSelectorFromString(selectorName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        ELALog(@"method not found: -[%@ %@]", NSStringFromClass(cls), selectorName);
        return;
    }
    IMP original = method_getImplementation(m);
    if (original == replacement) return;
    if (originalOut) *originalOut = original;
    method_setImplementation(m, replacement);
    ELALog(@"hooked -[%@ %@] orig=%p", NSStringFromClass(cls), selectorName, original);
}

static void ELAInstallHooks(void) {
    ELALog(@"========== installing hooks ==========");

    // 入口 1：电源键关屏
    Class swb = objc_getClass("SBSleepWakeHardwareButtonInteraction");
    if (swb) {
        ELAInstallHook(swb, @"_performSleep",    (IMP)ELAHookPerformSleep,  &gELOrigPerformSleep);
        ELAInstallHook(swb, @"_playLockSound",   (IMP)ELAHookPlayLockSound, &gELOrigPlayLockSound);
    } else {
        ELALog(@"SBSleepWakeHardwareButtonInteraction not found");
    }

    // 入口 2：自动锁屏
    Class idle = objc_getClass("SBIdleTimerPolicyAggregator");
    if (idle) {
        ELAInstallHook(idle, @"idleTimerDidExpire:", (IMP)ELAHookIdleExpire, &gELOrigIdleExpire);
    } else {
        ELALog(@"SBIdleTimerPolicyAggregator not found");
    }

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
        });

        // 预览通道，方便调试：notifyutil -p com.yourname.explodelockanimation/preview
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            NULL, NULL,
            CFSTR("com.yourname.explodelockanimation/preview"), NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
    }
}