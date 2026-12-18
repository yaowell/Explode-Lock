//
//  ELAExplodeAnimation.m
//  ExplodeLockAnimation
//
//  架构（参考 ShatterLock 逆向）：
//  拦截 _performSleep / idleTimerDidExpire:，不立即调原实现，
//  先提前播锁屏音，12ms 后在仍亮着的屏幕上播放爆炸动画，
//  动画结束后再放行原实现，由系统完成真正关屏。
//

#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <malloc/malloc.h>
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

// 关键时序参数
static const NSTimeInterval kELAStartDelay = 0.012;  // 12ms：让系统按钮这一拍收尾
static const NSTimeInterval kELAWatchdog   = 3.0;    // 防卡死兜底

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

static void ELARelieveMemory(void) {
    malloc_zone_pressure_relief(malloc_default_zone(), 0);
}

#pragma mark - 快照

static UIImage *ELACaptureScreen(void) {
    UIApplication *app = [UIApplication sharedApplication];
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];

    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in app.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *ws = (UIWindowScene *)scene;
            [windows addObjectsFromArray:ws.windows];
        }
    }
    if (windows.count == 0) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [windows addObjectsFromArray:app.windows];
#pragma clang diagnostic pop
    }

    NSMutableArray<UIWindow *> *valid = [NSMutableArray array];
    for (UIWindow *w in windows) {
        if (w.hidden || w.alpha < 0.01) continue;
        if (w.tag == kELAOverlayTag) continue;
        if (w.bounds.size.width < 10 || w.bounds.size.height < 10) continue;
        [valid addObject:w];
    }
    if (valid.count == 0) {
        ELALog(@"capture: no candidate windows");
        return nil;
    }

    [valid sortUsingComparator:^NSComparisonResult(UIWindow *a, UIWindow *b) {
        if (a.windowLevel < b.windowLevel) return NSOrderedAscending;
        if (a.windowLevel > b.windowLevel) return NSOrderedDescending;
        return NSOrderedSame;
    }];

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CGRect bounds = [UIScreen mainScreen].bounds;
#pragma clang diagnostic pop

    UIGraphicsBeginImageContextWithOptions(bounds.size, YES, 1.5);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) { UIGraphicsEndImageContext(); return nil; }

    CGContextSetFillColorWithColor(ctx, [UIColor blackColor].CGColor);
    CGContextFillRect(ctx, bounds);

    for (UIWindow *w in valid) {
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
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
#pragma clang diagnostic pop
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    window.frame = [UIScreen mainScreen].bounds;
#pragma clang diagnostic pop
    window.windowLevel = 10000000.0;
    window.tag = kELAOverlayTag;
    window.backgroundColor = [UIColor blackColor];
    window.opaque = YES;
    window.userInteractionEnabled = NO;
    window.hidden = YES;

    UIViewController *vc = [[UIViewController alloc] init];
    vc.view.backgroundColor = [UIColor blackColor];
    vc.view.userInteractionEnabled = NO;
    window.rootViewController = vc;

    return window;
}

- (BOOL)playWithCompletion:(void (^)(void))completion {
    @synchronized (self) {
        if (self.playing) return NO;
        self.playing = YES;
    }

    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![self playInternalWithCompletion:completion]) {
                self.playing = NO;
                if (completion) completion();
            }
        });
        return YES;
    }

    BOOL ok = [self playInternalWithCompletion:completion];
    if (!ok) {
        self.playing = NO;
    }
    return ok;
}

- (BOOL)playInternalWithCompletion:(void (^)(void))completion {
    ELARelieveMemory();

    UIImage *snapshot = ELACaptureScreen();
    if (!snapshot || !snapshot.CGImage) {
        ELALog(@"snapshot failed");
        return NO;
    }

    UIWindow *window = [self makeOverlayWindow];
    if (!window) return NO;
    self.overlayWindow = window;

    UIView *root = window.rootViewController.view;
    CGRect bounds = root.bounds;

    UIView *stage = [[UIView alloc] initWithFrame:bounds];
    stage.backgroundColor = [UIColor blackColor];
    stage.userInteractionEnabled = NO;
    stage.clipsToBounds = YES;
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

    NSMutableArray<CALayer *> *layers = [NSMutableArray array];
    NSMutableArray<NSValue *> *starts = [NSMutableArray array];
    NSMutableArray<NSValue *> *ends   = [NSMutableArray array];
    NSMutableArray<NSValue *> *transforms = [NSMutableArray array];
    NSMutableArray<NSNumber *> *durations = [NSMutableArray array];

    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    for (NSInteger row = 0; row < kELARows; row++) {
        for (NSInteger col = 0; col < kELAColumns; col++) {
            CALayer *layer = [CALayer layer];
            layer.frame = CGRectMake(col * tileW, row * tileH, tileW + 0.6, tileH + 0.6);
            // 单张原图 + 归一化 contentsRect，比逐块裁剪快很多
            layer.contents = (__bridge id)full;
            layer.contentsScale = scale;
            layer.contentsGravity = kCAGravityResize;
            layer.contentsRect = CGRectMake((CGFloat)col / kELAColumns,
                                            (CGFloat)row / kELARows,
                                            1.0 / kELAColumns,
                                            1.0 / kELARows);
            layer.magnificationFilter = scale >= 2.0 ? kCAFilterLinear : kCAFilterNearest;
            layer.masksToBounds = YES;
            layer.allowsEdgeAntialiasing = YES;
            [stage.layer addSublayer:layer];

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

            CATransform3D endT = CATransform3DConcat(
                CATransform3DMakeRotation(angle, 0, 0, 1),
                CATransform3DMakeScale(shrink, shrink, 1)
            );

            [layers addObject:layer];
            [starts addObject:[NSValue valueWithCGPoint:pos]];
            [ends addObject:[NSValue valueWithCGPoint:to]];
            [transforms addObject:[NSValue valueWithCATransform3D:endT]];
            [durations addObject:@(dur)];
        }
    }
    [CATransaction commit];

    for (NSUInteger i = 0; i < layers.count; i++) {
        CALayer *layer = layers[i];
        CGPoint pos = [starts[i] CGPointValue];
        CGPoint to  = [ends[i] CGPointValue];
        CATransform3D endT = [transforms[i] CATransform3DValue];
        NSTimeInterval dur = [durations[i] doubleValue];

        CABasicAnimation *move = [CABasicAnimation animationWithKeyPath:@"position"];
        move.fromValue = [NSValue valueWithCGPoint:pos];
        move.toValue   = [NSValue valueWithCGPoint:to];
        move.timingFunction = [CAMediaTimingFunction functionWithControlPoints:0.18 :0.62 :0.28 :1.0];

        // 合并旋转与缩放到单个 transform，避免两个虚拟 keyPath 冲突
        CABasicAnimation *transform = [CABasicAnimation animationWithKeyPath:@"transform"];
        transform.fromValue = [NSValue valueWithCATransform3D:CATransform3DIdentity];
        transform.toValue   = [NSValue valueWithCATransform3D:endT];
        transform.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];

        CAKeyframeAnimation *fade = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
        fade.values   = @[@1.0, @1.0, @0.0];
        fade.keyTimes = @[@0.0, @0.55, @1.0];
        fade.timingFunctions = @[
            [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear],
            [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut]
        ];

        CAAnimationGroup *group = [CAAnimationGroup animation];
        group.animations = @[ move, transform, fade ];
        group.duration = dur;
        group.beginTime = t0;
        group.fillMode = kCAFillModeBackwards;
        group.removedOnCompletion = NO;
        group.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
        [layer addAnimation:group forKey:@"explode"];

        layer.position = to;
        layer.transform = endT;
        layer.opacity = 0.0;
    }

    window.hidden = NO;

    NSTimeInterval finishDelay = totalDuration + 0.02;
    ELALog(@"playing explode: %ldx%ld tiles, %.2fs",
           (long)kELAColumns, (long)kELARows, finishDelay);

    __block BOOL fired = NO;
    void (^done)(void) = ^{
        if (fired) return;
        fired = YES;

        [stage.layer removeAllAnimations];
        for (CALayer *l in [stage.layer.sublayers copy]) {
            [l removeAllAnimations];
            l.contents = nil;
        }
        stage.layer.sublayers = @[];
        [stage removeFromSuperview];

        UIWindow *w = self.overlayWindow;
        self.overlayWindow = nil;
        if (w) {
            w.hidden = YES;
            w.rootViewController = nil;
        }

        ELARelieveMemory();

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

    return YES;
}

@end

#pragma mark - Hook

static IMP gELOrigPerformSleep  = NULL;
static IMP gELOrigPlayLockSound = NULL;
static IMP gELOrigIdleExpire    = NULL;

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

#pragma mark - 电源键入口

static void ELAHookPerformSleep(id self, SEL _cmd) {
    ELAAnimator *animator = [ELAAnimator shared];

    if (animator.playing) {
        ELALog(@"performSleep: already playing, pass through");
        ELACallOrigPerformSleep(self, _cmd);
        return;
    }

    if (!ELAIsEnabled()) {
        ELACallOrigPerformSleep(self, _cmd);
        return;
    }

    // 提前播锁屏音
    SEL lockSel = NSSelectorFromString(@"_playLockSound");
    if (gELOrigPlayLockSound && [self respondsToSelector:lockSel] && !gELLockSoundDone) {
        @try {
            ELACallOrigPlayLockSound(self, lockSel);
            gELLockSoundDone = YES;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                               gELLockSoundDone = NO;
                           });
        } @catch (NSException *e) {
            ELALog(@"lock sound failed: %@", e);
        }
    }

    uint64_t token = ++gELCounter;
    ELALog(@"performSleep intercepted, token=%llu", token);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kELAStartDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (token != gELCounter) {
            ELALog(@"performSleep: token invalidated");
            return;
        }

        BOOL started = [animator playWithCompletion:^{
            if (token == gELCounter) {
                ELALog(@"performSleep: animation done, calling original sleep");
                ELACallOrigPerformSleep(self, _cmd);
            }
        }];

        if (!started) {
            ELALog(@"performSleep: animation not started, call original");
            ELACallOrigPerformSleep(self, _cmd);
        }
    });

    // 故意不立即调原 _performSleep，让屏幕保持点亮
}

static void ELAHookPlayLockSound(id self, SEL _cmd) {
    if (gELLockSoundDone) {
        ELALog(@"playLockSound suppressed");
        return;
    }
    ELACallOrigPlayLockSound(self, _cmd);
}

#pragma mark - 自动锁屏入口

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

        BOOL started = [animator playWithCompletion:^{
            if (token == gELCounter) {
                ELALog(@"idleExpire: animation done, calling original expire");
                ELACallOrigIdleExpire(self, _cmd, timer);
            }
        }];

        if (!started) {
            ELALog(@"idleExpire: animation not started, call original");
            ELACallOrigIdleExpire(self, _cmd, timer);
        }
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

static void ELAPreviewCallback(CFNotificationCenterRef center, void *observer,
                               CFStringRef name, const void *object,
                               CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[ELAAnimator shared] playWithCompletion:^{ }];
    });
}

static void ELAInstallHooks(void) {
    ELALog(@"========== installing hooks ==========");

    Class swb = objc_getClass("SBSleepWakeHardwareButtonInteraction");
    if (swb) {
        ELAInstallHook(swb, @"_performSleep",  (IMP)ELAHookPerformSleep,  &gELOrigPerformSleep);
        ELAInstallHook(swb, @"_playLockSound", (IMP)ELAHookPlayLockSound, &gELOrigPlayLockSound);
    } else {
        ELALog(@"SBSleepWakeHardwareButtonInteraction not found");
    }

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

        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            NULL,
            (CFNotificationCallback)ELAPreviewCallback,
            CFSTR("com.yourname.explodelockanimation/preview"),
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
    }
}