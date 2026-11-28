//
//  AuthBypass.m
//  免卡密模块：让 VCamAuthorization 直接进入「已授权」状态，并压掉卡密弹窗。
//  与 IPBar.m 编进同一个 dylib，一次注入。
//
//  三层保险：
//    1) ObjC 层：isAuthorized 恒 YES；startWithCompletion 直接回调成功；
//                presentCardPromptWithMessage 变空操作
//    2) 强制态：KVC 把 _authorized 置 YES，并调用 finishAuthorized 拉起 pipeline
//    3) C 层：内联补丁 VCamAuthorizationIsGranted(0x5329C) / CKCamCheck(0x88000)
//               → mov w0,#1; ret（先校验原始字节，不匹配就不动）
//    兜底：扫描窗口，发现含「请输入卡密码」的输入框就把那个窗口隐藏掉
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
// mov w0,#1 ; ret
static const uint8_t kReturnOne[8] = {0x20, 0x00, 0x80, 0x52, 0xc0, 0x03, 0x5f, 0xd6};

// 运行时用：镜像基址 + vmaddr 偏移（跟文件偏移不是一回事）
static const uintptr_t kOffGranted = 0x05329C;
static const uintptr_t kOffCKCheck = 0x088000;

static uintptr_t gVcamBase = 0;
static BOOL      gPatchedGranted = NO;
static BOOL      gPatchedCK = NO;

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

static BOOL PatchReturnOne(uintptr_t addr, const uint8_t expected[8]) {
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

    memcpy(p, kReturnOne, 8);
    sys_icache_invalidate(p, 8);

    vm_protect(mach_task_self(), (vm_address_t)start, (vm_size_t)(end - start),
               FALSE, VM_PROT_READ | VM_PROT_EXECUTE);

    NSLog(@"[AuthBypass] patched %p -> mov w0,#1; ret", p);
    return YES;
}

static void ApplyInlinePatches(void) {
    uintptr_t base = VcamBase();
    if (!base) {
        NSLog(@"[AuthBypass] host image not found, skip inline patches");
        return;
    }
    if (!gPatchedGranted) {
        gPatchedGranted = PatchReturnOne(base + kOffGranted, kGrantOrig);
    }
    if (!gPatchedCK) {
        gPatchedCK = PatchReturnOne(base + kOffCKCheck, kCheckOrig);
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

#pragma mark - 兜底：隐藏卡密窗口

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

static void HideCardWindows(void) {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (w.hidden) continue;
            @try {
                if (ViewHasCardField(w)) {
                    w.hidden = YES;
                    NSLog(@"[AuthBypass] hidden card window: %@", NSStringFromClass([w class]));
                }
            } @catch (NSException *e) {
                // 忽略
            }
        }
    }
}

#pragma mark - 安装

static BOOL InstallAuthHooks(void) {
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

            // 前 20 秒每秒扫一次窗口，把卡密窗按掉
            __block NSUInteger ticks = 0;
            NSTimer *guard = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                            repeats:YES
                                                              block:^(NSTimer *t) {
                HideCardWindows();
                if (++ticks >= 20) [t invalidate];
            }];
            [[NSRunLoop mainRunLoop] addTimer:guard forMode:NSRunLoopCommonModes];
        }];
    }
}
