//
//  AuthBypass.m
//  免卡密模块：让 VCamAuthorization 直接进入「已授权」状态，并压掉卡密弹窗。
//  与 IPBar.m 编进同一个 dylib，一次注入。
//
//  四层保险：
//    1) ObjC 层：isAuthorized 恒 YES；startWithCompletion 直接回调成功；
//                presentCardPromptWithMessage 变空操作
//    2) 强制态：KVC 把 _authorized 置 YES，并调用 finishAuthorized 拉起 pipeline
//    3) C 层：内联补丁
//         VCamAuthorizationIsGranted(0x5329C) → mov w0,#1; ret
//         CKCamCheck              (0x88000) → mov w0,#1; ret
//         CKCamShow               (0x88DF4) → ret        ← 卡密面板根本不显示
//       补丁前都先比对原始字节，对不上就不动
//    兜底：swizzle UIWindow 的 -setHidden: / -makeKeyAndVisible / -makeKeyWindow，
//          只要目标窗口里有「卡密」输入框就直接拒绝显示（C 代码显示窗口也走这些消息，
//          所以这条不依赖 vm_protect 权限）；另外把已存在的浮层窗口一次性压到 -1000 层。
//

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <mach/mach.h>
#import <mach-o/dyld.h>
#import <libkern/OSCacheControl.h>
#import <string.h>

#pragma mark - 桩声明

@interface VCamAuthorization : NSObject
+ (instancetype)sharedAuthorization;
- (BOOL)isAuthorized;
- (void)finishAuthorized;
- (void)verifyCachedLicenseAtStartup;
- (void)startWithCompletion:(void (^)(BOOL ok))completion;
- (void)presentCardPromptWithMessage:(NSString *)message;
- (BOOL)validateCompactLicense:(id)a
                   fingerprint:(id)b
                  requireLease:(BOOL)c
                         error:(id *)d;
@end

@interface VCamStreamPipeline : NSObject
+ (instancetype)sharedPipeline;
- (void)reloadConfig;
@end

#pragma mark - 常量

// VCamAuthorizationIsGranted 原始前 8 字节（__TEXT，文件偏移 = vmaddr = 0x5329C）
static const uint8_t kGrantOrig[8] = {0xff, 0xc3, 0x00, 0xd1, 0xfd, 0x7b, 0x02, 0xa9};
// CKCamCheck 原始前 8 字节（__CKTEXT，vmaddr 0x88000，文件偏移 0x84000）
static const uint8_t kCheckOrig[8] = {0xe9, 0x23, 0xbd, 0x6d, 0xf4, 0x4f, 0x01, 0xa9};
// CKCamShow 原始前 8 字节（__CKTEXT，vmaddr 0x88df4，文件偏移 0x84df4）
// 60 00 00 b0  adrp x0, ... ; 00 d4 41 f9  ldr x0,[x0,#0x3a8]
static const uint8_t kShowOrig[8] = {0x60, 0x00, 0x00, 0xb0, 0x00, 0xd4, 0x41, 0xf9};
// showVerifyPanel 原始前 8 字节（真正的面板显示函数，CKCamShow 只是跳板）
static const uint8_t kVerifyPanelOrig[8] = {0xe9, 0x23, 0xbb, 0x6d, 0xf8, 0x5f, 0x01, 0xa9};

// mov w0,#1 ; ret
static const uint8_t kReturnOne[8] = {0x20, 0x00, 0x80, 0x52, 0xc0, 0x03, 0x5f, 0xd6};
// ret ; ret
static const uint8_t kRetOnly[8] = {0xc0, 0x03, 0x5f, 0xd6, 0xc0, 0x03, 0x5f, 0xd6};

// 运行时用：镜像基址 + vmaddr 偏移（跟文件偏移不是一回事）
static const uintptr_t kOffGranted = 0x05329C;
static const uintptr_t kOffCKCheck = 0x088000;
static const uintptr_t kOffCKShow  = 0x088DF4;
static const uintptr_t kOffVerifyPanel = 0x088E2C;

static uintptr_t gVcamBase = 0;
static BOOL      gPatchedGranted = NO;
static BOOL      gPatchedCK = NO;
static BOOL      gPatchedShow = NO;
static BOOL      gPatchedPanel = NO;

#pragma mark - 定位宿主镜像

static uintptr_t VcamBase(void) {
    if (gVcamBase) return gVcamBase;

    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        if (strstr(name, "sy can.dylib") || strstr(name, "sy_can.dylib") ||
            strstr(name, "sccan.dylib")) {
            gVcamBase = (uintptr_t)_dyld_get_image_header(i) +
                        (uintptr_t)_dyld_get_image_vmaddr_slide(i);
            NSLog(@"[AuthBypass] host image: %s base=%p", name, (void *)gVcamBase);
            break;
        }
    }
    return gVcamBase;
}

#pragma mark - 内联补丁

static BOOL PatchCode(uintptr_t addr, const uint8_t expected[8], const uint8_t replacement[8]) {
    if (!addr) return NO;
    uint8_t *p = (uint8_t *)addr;

    // 先确认字节对得上，避免版本不同把别的指令打坏
    if (memcmp(p, expected, 8) != 0) {
        NSLog(@"[AuthBypass] patch skipped: bytes mismatch at %p (%02x %02x %02x %02x)",
              p, p[0], p[1], p[2], p[3]);
        return NO;
    }

    uintptr_t pageSize = (uintptr_t)vm_page_size;
    uintptr_t start = (uintptr_t)p & ~(pageSize - 1);
    uintptr_t end   = ((uintptr_t)p + 8 + pageSize - 1) & ~(pageSize - 1);

    kern_return_t kr = vm_protect(mach_task_self(), (vm_address_t)start,
                                  (vm_size_t)(end - start), FALSE,
                                  VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
    if (kr != KERN_SUCCESS) {
        NSLog(@"[AuthBypass] vm_protect failed: %d (没 get-task-allow 就会这样)", kr);
        return NO;
    }

    memcpy(p, replacement, 8);
    sys_icache_invalidate(p, 8);

    vm_protect(mach_task_self(), (vm_address_t)start, (vm_size_t)(end - start),
               FALSE, VM_PROT_READ | VM_PROT_EXECUTE);

    NSLog(@"[AuthBypass] patched %p", p);
    return YES;
}

static void ApplyInlinePatches(void) {
    uintptr_t base = VcamBase();
    if (!base) {
        NSLog(@"[AuthBypass] host image not found, skip inline patches");
        return;
    }
    if (!gPatchedGranted) {
        gPatchedGranted = PatchCode(base + kOffGranted, kGrantOrig, kReturnOne);
    }
    if (!gPatchedCK) {
        gPatchedCK = PatchCode(base + kOffCKCheck, kCheckOrig, kReturnOne);
    }
    if (!gPatchedShow) {
        // CKCamShow 是「把卡密面板显示出来」的那个 C 函数，直接 ret 掉，
        // 比每秒去 hidden 一次干净得多（也不会闪）
        gPatchedShow = PatchCode(base + kOffCKShow, kShowOrig, kRetOnly);
    }
    if (!gPatchedPanel) {
        // showVerifyPanel 才是真正建面板的函数，CKCamShow 只是它的跳板
        gPatchedPanel = PatchCode(base + kOffVerifyPanel, kVerifyPanelOrig, kRetOnly);
    }
}

#pragma mark - 强制授权态
static void AuthForce(id auth) {
    if (!auth) return;

    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            @try {
                [auth setValue:@YES forKey:@"authorized"];
            } @catch (NSException *e) {
                NSLog(@"[AuthBypass] set authorized failed: %@", e);
            }
            @try {
                if ([auth respondsToSelector:@selector(finishAuthorized)]) {
                    SEL sel = @selector(finishAuthorized);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                    [auth performSelector:sel];
#pragma clang diagnostic pop
                    NSLog(@"[AuthBypass] finishAuthorized called");
                }
            } @catch (NSException *e) {
                NSLog(@"[AuthBypass] finishAuthorized failed: %@", e);
            }
            ApplyInlinePatches();
        });
    });
}

#pragma mark - Hook 实现

static BOOL ViewHasCardField(UIView *view);   // 前置声明，下面会实现

// 关键：C 代码把窗口显示出来，最终也是走 objc_msgSend 调 -setHidden: / -makeKeyAndVisible。
// 所以不需要改机器码（也就不依赖 get-task-allow），swizzle 这两个方法就能从源头拦住。
static void (*o_winSetHidden)(id, SEL, BOOL);
static void (*o_winMakeKeyAndVisible)(id, SEL);
static void (*o_winMakeKeyWindow)(id, SEL);

static void h_winSetHidden(UIWindow *self, SEL _cmd, BOOL hidden) {
    if (!hidden && ViewHasCardField(self)) {
        NSLog(@"[AuthBypass] block setHidden:NO on card window %@",
              NSStringFromClass([self class]));
        o_winSetHidden(self, _cmd, YES);
        return;
    }
    o_winSetHidden(self, _cmd, hidden);
}

static void h_winMakeKeyAndVisible(UIWindow *self, SEL _cmd) {
    if (ViewHasCardField(self)) {
        NSLog(@"[AuthBypass] block makeKeyAndVisible on card window %@",
              NSStringFromClass([self class]));
        o_winSetHidden(self, @selector(setHidden:), YES);
        return;
    }
    o_winMakeKeyAndVisible(self, _cmd);
}

static void h_winMakeKeyWindow(UIWindow *self, SEL _cmd) {
    if (ViewHasCardField(self)) return;
    o_winMakeKeyWindow(self, _cmd);
}

static void InstallWindowGuards(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;

    Class winCls = [UIWindow class];
    Method m;

    m = class_getInstanceMethod(winCls, @selector(setHidden:));
    if (m) {
        o_winSetHidden = (void (*)(id, SEL, BOOL))method_getImplementation(m);
        if (!class_addMethod(winCls, @selector(setHidden:),
                             (IMP)h_winSetHidden, method_getTypeEncoding(m))) {
            method_setImplementation(m, (IMP)h_winSetHidden);
        }
    }

    m = class_getInstanceMethod(winCls, @selector(makeKeyAndVisible));
    if (m) {
        o_winMakeKeyAndVisible = (void (*)(id, SEL))method_getImplementation(m);
        if (!class_addMethod(winCls, @selector(makeKeyAndVisible),
                             (IMP)h_winMakeKeyAndVisible, method_getTypeEncoding(m))) {
            method_setImplementation(m, (IMP)h_winMakeKeyAndVisible);
        }
    }

    m = class_getInstanceMethod(winCls, @selector(makeKeyWindow));
    if (m) {
        o_winMakeKeyWindow = (void (*)(id, SEL))method_getImplementation(m);
        if (!class_addMethod(winCls, @selector(makeKeyWindow),
                             (IMP)h_winMakeKeyWindow, method_getTypeEncoding(m))) {
            method_setImplementation(m, (IMP)h_winMakeKeyWindow);
        }
    }

    NSLog(@"[AuthBypass] window guards installed (setHidden=%d, mkav=%d)",
          o_winSetHidden != NULL, o_winMakeKeyAndVisible != NULL);
}

static BOOL (*o_isAuthorized)(id, SEL);
static void (*o_verifyCached)(id, SEL);
static void (*o_startWithCompletion)(id, SEL, id);
static void (*o_presentCard)(id, SEL, id);
static BOOL (*o_validateCompact)(id, SEL, id, id, BOOL, id *);

static BOOL h_isAuthorized(id self, SEL _cmd) {
    return YES;
}

static void h_verifyCached(id self, SEL _cmd) {
    AuthForce(self);
}

static void h_startWithCompletion(id self, SEL _cmd, id completion) {
    if (completion) {
        ((void (^)(BOOL))completion)(YES);
    }
    AuthForce(self);
}

static void h_presentCard(id self, SEL _cmd, id message) {
    NSLog(@"[AuthBypass] suppressed card prompt: %@", message);
}

static BOOL h_validateCompact(id self, SEL _cmd, id a, id b, BOOL c, id *d) {
    return YES;
}

#pragma mark - 兜底：压掉卡密窗口（不再每秒 hidden 开关，避免闪烁）

static BOOL ViewHasCardField(UIView *view) {
    if ([view isKindOfClass:[UITextField class]]) {
        UITextField *tf = (UITextField *)view;
        NSString *ph = tf.placeholder;
        if (ph.length == 0) ph = tf.attributedPlaceholder.string;
        if ([ph containsString:@"卡密"] || [ph containsString:@"卡密码"]) return YES;
    }
    for (UIView *sub in view.subviews) {
        if (ViewHasCardField(sub)) return YES;
    }
    return NO;
}

static const void *kCardWindowKey = &kCardWindowKey;

static void DemoteCardWindow(UIWindow *w) {
    if (!w) return;
    if (objc_getAssociatedObject(w, kCardWindowKey)) return;
    objc_setAssociatedObject(w, kCardWindowKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    NSLog(@"[AuthBypass] demote card window: %@ level=%.0f",
          NSStringFromClass([w class]), w.windowLevel);

    w.hidden = YES;
    // 永久压到所有 App 窗口之下：宿主就算再把它 show 出来也看不见，
    // 这样就不会和我们每秒一次的 hidden 拉锯，画面不闪。
    w.windowLevel = -1000.0;
    w.userInteractionEnabled = NO;
}

static void ScanCardWindows(void) {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            @try {
                // 关键保护：只碰「浮层窗口」（level > 0）。
                // level == 0 的是抖音主窗口，绝不能动，否则整个 App 会被我们藏掉/闪掉。
                if (w.windowLevel <= UIWindowLevelNormal) continue;
                if (ViewHasCardField(w)) {
                    DemoteCardWindow(w);
                }
            } @catch (NSException *e) {
                // 忽略
            }
        }
    }
}

#pragma mark - 安装

static BOOL InstallAuthHooks(void) {
    InstallWindowGuards();

    Class cls = NSClassFromString(@"VCamAuthorization");
    if (!cls) return NO;

    SEL s1 = @selector(isAuthorized);
    Method m1 = class_getInstanceMethod(cls, s1);
    if (m1) {
        o_isAuthorized = (BOOL (*)(id, SEL))method_getImplementation(m1);
        method_setImplementation(m1, (IMP)h_isAuthorized);
    }

    SEL s2 = @selector(verifyCachedLicenseAtStartup);
    Method m2 = class_getInstanceMethod(cls, s2);
    if (m2) {
        o_verifyCached = (void (*)(id, SEL))method_getImplementation(m2);
        method_setImplementation(m2, (IMP)h_verifyCached);
    }

    SEL s3 = @selector(startWithCompletion:);
    Method m3 = class_getInstanceMethod(cls, s3);
    if (m3) {
        o_startWithCompletion = (void (*)(id, SEL, id))method_getImplementation(m3);
        method_setImplementation(m3, (IMP)h_startWithCompletion);
    }

    SEL s4 = @selector(presentCardPromptWithMessage:);
    Method m4 = class_getInstanceMethod(cls, s4);
    if (m4) {
        o_presentCard = (void (*)(id, SEL, id))method_getImplementation(m4);
        method_setImplementation(m4, (IMP)h_presentCard);
    }

    SEL s5 = NSSelectorFromString(@"validateCompactLicense:fingerprint:requireLease:error:");
    Method m5 = class_getInstanceMethod(cls, s5);
    if (m5) {
        o_validateCompact = (BOOL (*)(id, SEL, id, id, BOOL, id *))method_getImplementation(m5);
        method_setImplementation(m5, (IMP)h_validateCompact);
    }

    NSLog(@"[AuthBypass] hooks installed (authorized=%d)", m1 != NULL);

    // 主动触发一次
    @try {
        id shared = [(id)cls sharedAuthorization];
        if (shared) AuthForce(shared);
    } @catch (NSException *e) {
        NSLog(@"[AuthBypass] sharedAuthorization failed: %@", e);
    }

    return YES;
}

#pragma mark - 入口

__attribute__((constructor))
static void AuthBypassBootstrap(void) {
    @autoreleasepool {
        NSLog(@"[AuthBypass] loaded");

        // 越早越好：CK 模块可能在启动完成前就把面板建好并显示了
        InstallWindowGuards();
        ApplyInlinePatches();
        ScanCardWindows();

        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidFinishLaunchingNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
            if (!InstallAuthHooks()) {
                __block NSUInteger tries = 0;
                NSTimer *timer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                                 repeats:YES
                                                                   block:^(NSTimer *t) {
                    if (InstallAuthHooks() || ++tries > 240) [t invalidate];
                }];
                [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
            }

            // 卡密窗口：事件驱动（窗口一显示就压下去）+ 启动后快速扫两次 + 12 秒预热
            [[NSNotificationCenter defaultCenter]
                addObserverForName:UIWindowDidBecomeVisibleNotification
                            object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *n) {
                ScanCardWindows();
            }];

            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ ScanCardWindows(); });

            __block NSUInteger ticks = 0;
            NSTimer *guard = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                            repeats:YES
                                                              block:^(NSTimer *t) {
                ScanCardWindows();
                if (++ticks >= 12) [t invalidate];
            }];
            [[NSRunLoop mainRunLoop] addTimer:guard forMode:NSRunLoopCommonModes];
        }];
    }
}
