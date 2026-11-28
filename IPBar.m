//
//  IPBar.m
//  sy can.dylib 的伴侣插件：把「RTSP 电脑 IP」输入条常显在 VCam 悬浮面板下方。
//
//  环境前提：非越狱设备，经「万能签」把本 dylib 注入抖音（Aweme）重签安装。
//  因此本文件：
//    * 不使用 Cydia Substrate / libhooker / Logos（非越狱环境没有这些运行时）
//    * 只用 Objective-C Runtime 做 method swizzling
//    * 只用公共 UIKit / Foundation API
//
//  与宿主 dylib 的接触面（全部已核对其符号表中确实存在）：
//    +[VCamFloatingPanel shared]            -[VCamFloatingPanel panel]
//    -[VCamFloatingPanel layoutForState]    -[VCamFloatingPanel onPan:]
//    +[VCamStreamConfig loadFromPreferences]  +[VCamStreamConfig preferencesPath]
//    -[VCamStreamConfig setHost:/setPort:/setPath:/setTransport:/setPrefersUSB:/setEnabled:]
//    +[VCamStreamPipeline sharedPipeline]   -[VCamStreamPipeline reloadConfig]
//    通知 com.douyin.stream.reload
//

#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <math.h>

#pragma mark - 宿主类的“桩声明”
// 只为编译期类型检查；运行期拿到的是 sy can.dylib 里的真类。
// 名字故意与真类一致：如果哪天宿主改名，下面的 NSClassFromString 会返回 nil，
// 插件整体降级为空操作，不会崩。

@interface VCamFloatingPanel : NSObject
+ (instancetype)shared;
- (UIView *)panel;
- (void)layoutForState;
- (void)onPan:(id)sender;
@end

@interface VCamStreamConfig : NSObject
+ (instancetype)loadFromPreferences;
+ (NSString *)preferencesPath;
@property (nonatomic, copy)   NSString *host;
@property (nonatomic, assign) NSUInteger port;
@property (nonatomic, copy)   NSString *path;
@property (nonatomic, copy)   NSString *transport;
@property (nonatomic, assign) BOOL prefersUSB;
@property (nonatomic, assign, getter=isEnabled) BOOL enabled;
@property (nonatomic, copy)   NSString *localPath;
@end

@interface VCamStreamPipeline : NSObject
+ (instancetype)sharedPipeline;
- (void)reloadConfig;
@end

#pragma mark - 常量

static NSString *const kIPBarReloadNotification = @"com.douyin.stream.reload";
static NSString *const kIPBarDefaultPath        = @"live/obs";
static const NSUInteger kIPBarDefaultPort       = 8554;

static const CGFloat kIPBarHeight   = 42.0;
static const CGFloat kIPBarMinWidth = 252.0;
static const CGFloat kIPBarGap      = 6.0;
static const CGFloat kIPBarMargin   = 6.0;

// 输入框抢 key window 之前的那个窗口，结束编辑时还回去
static __weak UIWindow *sPrevKeyWindow = nil;

#pragma mark - 窗口（必须能成为 key window，否则输入框拿不到键盘）

@interface IPBarWindow : UIWindow
@end

@implementation IPBarWindow
- (BOOL)canBecomeKeyWindow { return YES; }
@end

#pragma mark - 输入条

@interface IPBarView : UIView <UITextFieldDelegate>
@property (nonatomic, copy) void (^onCommit)(NSString *text);
@property (nonatomic, strong) UITextField *field;
@property (nonatomic, strong) UIButton *button;
@property (nonatomic, strong) UILabel *tagLabel;
+ (UIWindow *)currentKeyWindow;
@end

@implementation IPBarView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;

    self.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.82];
    self.layer.cornerRadius = 10.0;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.layer.borderWidth = 0.5;
    self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    self.layer.masksToBounds = YES;

    _tagLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _tagLabel.text = @"RTSP";
    _tagLabel.font = [UIFont boldSystemFontOfSize:10.0];
    _tagLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.55];
    _tagLabel.textAlignment = NSTextAlignmentCenter;
    [self addSubview:_tagLabel];

    _field = [[UITextField alloc] initWithFrame:CGRectZero];
    _field.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    _field.layer.cornerRadius = 6.0;
    _field.layer.masksToBounds = YES;
    _field.textColor = [UIColor whiteColor];
    _field.tintColor = [UIColor whiteColor];
    _field.font = [UIFont systemFontOfSize:13.0];
    _field.keyboardType = UIKeyboardTypeNumbersAndPunctuation; // 需要输入 '.'
    _field.returnKeyType = UIReturnKeyDone;
    _field.autocorrectionType = UITextAutocorrectionTypeNo;
    _field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    _field.spellCheckingType = UITextSpellCheckingTypeNo;
    _field.smartDashesType = UITextSmartDashesTypeNo;
    _field.smartQuotesType = UITextSmartQuotesTypeNo;
    _field.clearButtonMode = UITextFieldViewModeWhileEditing;
    _field.attributedPlaceholder =
        [[NSAttributedString alloc] initWithString:@"电脑IP，如 192.168.1.10"
                                        attributes:@{
            NSForegroundColorAttributeName: [UIColor colorWithWhite:1.0 alpha:0.45],
            NSFontAttributeName: [UIFont systemFontOfSize:12.0]
        }];
    // 左侧留白
    _field.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 8, 1)];
    _field.leftViewMode = UITextFieldViewModeAlways;
    _field.delegate = self;
    [self addSubview:_field];

    _button = [UIButton buttonWithType:UIButtonTypeSystem];
    [_button setTitle:@"连接" forState:UIControlStateNormal];
    [_button setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _button.titleLabel.font = [UIFont boldSystemFontOfSize:12.0];
    _button.backgroundColor = [UIColor colorWithRed:0.20 green:0.55 blue:1.00 alpha:1.0];
    _button.layer.cornerRadius = 6.0;
    _button.layer.masksToBounds = YES;
    [_button addTarget:self action:@selector(handleCommit) forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:_button];

    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];

    const CGFloat w = self.bounds.size.width;
    const CGFloat h = self.bounds.size.height;
    const CGFloat pad = 7.0;
    const CGFloat tagW = 34.0;
    const CGFloat btnW = 52.0;

    _tagLabel.frame = CGRectMake(2.0, 0.0, tagW, h);

    CGFloat fx = CGRectGetMaxX(_tagLabel.frame) + 2.0;
    CGFloat fw = w - fx - btnW - pad * 2.0;
    if (fw < 70.0) fw = 70.0;
    _field.frame  = CGRectMake(fx, pad, fw, h - pad * 2.0);
    _button.frame = CGRectMake(w - btnW - pad, pad, btnW, h - pad * 2.0);
}

#pragma mark 事件

- (void)handleCommit {
    NSString *text = [self.field.text stringByTrimmingCharactersInSet:
                      [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    [self.field resignFirstResponder];
    if (self.onCommit) self.onCommit(text ?: @"");
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [self handleCommit];
    return YES;
}

- (void)textFieldDidBeginEditing:(UITextField *)textField {
    // 我们的窗口默认不是 key window，先抢过来键盘才会出来；
    // 抢之前记下抖音原来的 key window，结束编辑时还回去。
    if (self.window && !self.window.isKeyWindow) {
        sPrevKeyWindow = [IPBarView currentKeyWindow];
        [self.window makeKeyWindow];
    }
}

- (void)textFieldDidEndEditing:(UITextField *)textField {
    if (sPrevKeyWindow && !sPrevKeyWindow.isHidden) {
        [sPrevKeyWindow makeKeyWindow];
    }
    sPrevKeyWindow = nil;
}

+ (UIWindow *)currentKeyWindow {
    // 部署目标 14.0，直接走 scene，不用已废弃的 keyWindow
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (w.isKeyWindow) return w;
        }
    }
    return nil;
}

@end

#pragma mark - 全局状态

static IPBarWindow *sWindow = nil;
static IPBarView   *sBar    = nil;

static BOOL sInstalled = NO;
static void (*sOrigLayoutForState)(id, SEL)    = NULL;
static void (*sOrigOnPan)(id, SEL, id)         = NULL;

#pragma mark - 反馈（边框闪一下）

static void IPBarFlash(UIColor *color) {
    if (!sBar) return;
    sBar.layer.borderColor = color.CGColor;
    sBar.layer.borderWidth = 1.5;

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!sBar) return;
        sBar.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
        sBar.layer.borderWidth = 0.5;
    });
}

#pragma mark - 地址解析

// 支持：192.168.1.10 / 192.168.1.10:8554 / rtsp://192.168.1.10:8554/live/obs
static BOOL IPBarParseAddress(NSString *text, NSString **outHost, NSUInteger *outPort) {
    if (text.length == 0) return NO;

    NSString *s = text;

    NSRange scheme = [s rangeOfString:@"://"];
    if (scheme.location != NSNotFound) {
        s = [s substringFromIndex:NSMaxRange(scheme)];
    }

    NSRange slash = [s rangeOfString:@"/"];
    if (slash.location != NSNotFound) {
        s = [s substringToIndex:slash.location];
    }

    if (s.length < 3) return NO;

    NSString *host = s;
    NSUInteger port = kIPBarDefaultPort;

    NSRange colon = [s rangeOfString:@":" options:NSBackwardsSearch];
    if (colon.location != NSNotFound) {
        host = [s substringToIndex:colon.location];
        NSString *portText = [s substringFromIndex:colon.location + 1];
        if (portText.length == 0) return NO;
        NSCharacterSet *nonDigit = [[NSCharacterSet decimalDigitCharacterSet] invertedSet];
        if ([portText rangeOfCharacterFromSet:nonDigit].location != NSNotFound) return NO;
        NSInteger v = portText.integerValue;
        if (v <= 0 || v > 65535) return NO;
        port = (NSUInteger)v;
    }

    if (host.length < 3) return NO;

    static NSCharacterSet *badSet = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        badSet = [[NSCharacterSet characterSetWithCharactersInString:
                   @"0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-_"]
                  invertedSet];
    });
    if ([host rangeOfCharacterFromSet:badSet].location != NSNotFound) return NO;

    *outHost = host;
    *outPort = port;
    return YES;
}

#pragma mark - 读当前配置

static NSString *IPBarCurrentHost(void) {
    id cls = NSClassFromString(@"VCamStreamConfig");
    if (!cls) return nil;

    VCamStreamConfig *cfg = [cls loadFromPreferences];
    if (!cfg) return nil;
    if (![cfg respondsToSelector:@selector(host)]) return nil;

    NSString *host = cfg.host;
    return host.length ? host : nil;
}

#pragma mark - 写配置 + 触发宿主重载

static void IPBarApplyConfig(NSString *host, NSUInteger port) {
    BOOL applied = NO;
    id cfgClass = NSClassFromString(@"VCamStreamConfig");

    if (cfgClass) {
        VCamStreamConfig *cfg = [cfgClass loadFromPreferences];
        if (!cfg) cfg = [[cfgClass alloc] init];

        if (cfg) {
            @try {
                cfg.host       = host;
                cfg.port       = port;
                if (cfg.path.length == 0) cfg.path = kIPBarDefaultPath; // 不覆盖用户自己的路径
                cfg.transport  = @"rtsp";
                cfg.prefersUSB = NO;   // 接口坏/不用直连，必须关，否则会先等 USB 超时
                cfg.enabled    = YES;
                applied = YES;
            } @catch (NSException *e) {
                NSLog(@"[IPBar] set config failed: %@", e);
            }
        }

        // 落盘：合并写，保留宿主自己的其它键
        NSString *prefPath = [cfgClass preferencesPath];
        if (prefPath.length > 0) {
            NSMutableDictionary *prefs = [NSMutableDictionary dictionaryWithContentsOfFile:prefPath];
            if (!prefs) prefs = [NSMutableDictionary dictionary];
            if (prefs.count > 0) {
                NSLog(@"[IPBar] existing prefs keys: %@", [prefs allKeys]);
            }

            prefs[@"host"]       = host;
            prefs[@"port"]       = @(port);
            if (![prefs[@"path"] isKindOfClass:[NSString class]] ||
                [(NSString *)prefs[@"path"] length] == 0) {
                prefs[@"path"] = kIPBarDefaultPath;
            }
            prefs[@"transport"]  = @"rtsp";
            prefs[@"prefersUSB"] = @NO;
            prefs[@"enabled"]    = @YES;

            if (![prefs writeToFile:prefPath atomically:YES]) {
                NSLog(@"[IPBar] write prefs failed: %@", prefPath);
            } else {
                NSLog(@"[IPBar] prefs written: %@", prefPath);
            }
        }
    } else {
        NSLog(@"[IPBar] VCamStreamConfig not found");
    }

    // 1) 宿主自己的热重载通知
    [[NSNotificationCenter defaultCenter] postNotificationName:kIPBarReloadNotification object:nil];

    // 2) 直接驱动 pipeline 重读配置（双保险）
    id pipeline = [NSClassFromString(@"VCamStreamPipeline") sharedPipeline];
    if ([pipeline respondsToSelector:@selector(reloadConfig)]) {
        [pipeline reloadConfig];
    }

    NSLog(@"[IPBar] apply host=%@ port=%lu applied=%d",
          host, (unsigned long)port, applied);
    IPBarFlash(applied ? [UIColor colorWithRed:0.20 green:0.85 blue:0.45 alpha:1.0]
                       : [UIColor systemRedColor]);
}

#pragma mark - 布局：把条贴在面板正下方

static __weak UIView *sPanelRef = nil;   // 最近一次同步到的面板，窗口异步创建后用它重排
static BOOL sCreatingWindow = NO;

static void IPBarLayoutBar(UIView *panel);
static void IPBarCreateWindowIfNeeded(UIWindowScene *scene);

// 窗口不在 UIKit 的 layout 过程里创建，避免重入
static void IPBarCreateWindowIfNeeded(UIWindowScene *scene) {
    if (sWindow || sCreatingWindow) return;
    sCreatingWindow = YES;

    dispatch_async(dispatch_get_main_queue(), ^{
        if (!sWindow) {
            IPBarWindow *win = scene
                ? [[IPBarWindow alloc] initWithWindowScene:scene]
                : [[IPBarWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];

            win.windowLevel     = UIWindowLevelAlert + 1.0;
            win.backgroundColor = [UIColor clearColor];
            win.rootViewController = [[UIViewController alloc] init];
            win.rootViewController.view.backgroundColor = [UIColor clearColor];

            IPBarView *bar = [[IPBarView alloc] initWithFrame:CGRectZero];
            bar.onCommit = ^(NSString *text) {
                NSString *host = nil;
                NSUInteger port = 0;
                if (!IPBarParseAddress(text, &host, &port)) {
                    NSLog(@"[IPBar] invalid address: %@", text);
                    IPBarFlash([UIColor systemRedColor]);
                    return;
                }
                IPBarApplyConfig(host, port);
            };
            [win.rootViewController.view addSubview:bar];
            win.hidden = YES;

            sWindow = win;
            sBar = bar;
        }
        sCreatingWindow = NO;
        if (sPanelRef) IPBarLayoutBar(sPanelRef);
    });
}

static void IPBarLayoutBar(UIView *panel) {
    if (![panel isKindOfClass:[UIView class]]) {
        if (sWindow) sWindow.hidden = YES;
        return;
    }
    sPanelRef = panel;

    UIWindow *hostWindow = panel.window;
    if (!hostWindow || hostWindow.hidden) {
        if (sWindow) sWindow.hidden = YES;
        return;
    }

    UIWindowScene *scene = nil;
    if (@available(iOS 13.0, *)) {
        scene = hostWindow.windowScene;
    }

    if (!sWindow) {
        IPBarCreateWindowIfNeeded(scene);
        return;
    }

    if (@available(iOS 13.0, *)) {
        if (scene && sWindow.windowScene != scene) {
            sWindow.windowScene = scene;
        }
    }

    // 面板在宿主窗口坐标系里的位置
    CGRect inHost = [panel convertRect:panel.bounds toView:hostWindow];
    CGRect hostFrame = hostWindow.frame;
    CGFloat px = hostFrame.origin.x + inHost.origin.x;
    CGFloat py = hostFrame.origin.y + inHost.origin.y;
    CGFloat pw = inHost.size.width;
    CGFloat ph = inHost.size.height;

    CGRect screenBounds = [UIScreen mainScreen].bounds;
    if (@available(iOS 13.0, *)) {
        if (scene && scene.screen) screenBounds = scene.screen.bounds;
    }

    CGFloat barW = MAX(pw + 16.0, kIPBarMinWidth);
    CGFloat barH = kIPBarHeight;

    CGFloat x = px + (pw - barW) * 0.5;
    CGFloat y = py + ph + kIPBarGap;

    x = MAX(kIPBarMargin, MIN(x, screenBounds.size.width  - barW - kIPBarMargin));
    y = MAX(kIPBarMargin, MIN(y, screenBounds.size.height - barH - kIPBarMargin));

    CGRect target = CGRectMake(round(x), round(y), barW, barH);
    if (!CGRectEqualToRect(sWindow.frame, target)) {
        sWindow.frame = target;
    }

    if (sWindow.hidden) sWindow.hidden = NO;

    if (!CGRectEqualToRect(sBar.frame, sWindow.bounds)) {
        sBar.frame = sWindow.bounds;
    }

    // 回显当前 IP，但不要打断用户输入
    if (!sBar.field.isFirstResponder && sBar.field.text.length == 0) {
        NSString *current = IPBarCurrentHost();
        if (current.length > 0) sBar.field.text = current;
    }
}

#pragma mark - Hook 实现

static UIView *IPBarPanelOf(id panelObject) {
    UIView *panel = nil;
    @try {
        if ([panelObject respondsToSelector:@selector(panel)]) {
            panel = [(VCamFloatingPanel *)panelObject panel];
        }
    } @catch (NSException *e) {
        NSLog(@"[IPBar] read panel failed: %@", e);
    }
    return panel;
}

static void IPBarHook_layoutForState(id self, SEL _cmd) {
    if (sOrigLayoutForState) sOrigLayoutForState(self, _cmd);

    @autoreleasepool {
        @try {
            IPBarLayoutBar(IPBarPanelOf(self));
        } @catch (NSException *e) {
            NSLog(@"[IPBar] layout failed: %@", e);
        }
    }
}

static void IPBarHook_onPan(id self, SEL _cmd, id sender) {
    if (sOrigOnPan) sOrigOnPan(self, _cmd, sender);

    @autoreleasepool {
        @try {
            IPBarLayoutBar(IPBarPanelOf(self));
        } @catch (NSException *e) {
            NSLog(@"[IPBar] pan failed: %@", e);
        }
    }
}

#pragma mark - 安装

static BOOL IPBarInstallHooks(void) {
    if (sInstalled) return YES;

    Class panelClass = NSClassFromString(@"VCamFloatingPanel");
    if (!panelClass) return NO;

    BOOL hookedLayout = NO;
    BOOL hookedPan    = NO;

    Method layoutMethod = class_getInstanceMethod(panelClass, @selector(layoutForState));
    if (layoutMethod) {
        sOrigLayoutForState = (void (*)(id, SEL))method_getImplementation(layoutMethod);
        if (!class_addMethod(panelClass, @selector(layoutForState),
                             (IMP)IPBarHook_layoutForState,
                             method_getTypeEncoding(layoutMethod))) {
            method_setImplementation(layoutMethod, (IMP)IPBarHook_layoutForState);
        }
        hookedLayout = YES;
    }

    Method panMethod = class_getInstanceMethod(panelClass, @selector(onPan:));
    if (panMethod) {
        sOrigOnPan = (void (*)(id, SEL, id))method_getImplementation(panMethod);
        if (!class_addMethod(panelClass, @selector(onPan:),
                             (IMP)IPBarHook_onPan,
                             method_getTypeEncoding(panMethod))) {
            method_setImplementation(panMethod, (IMP)IPBarHook_onPan);
        }
        hookedPan = YES;
    }

    if (!hookedLayout && !hookedPan) {
        NSLog(@"[IPBar] host methods not found, will retry");
        return NO;   // 让轮询再试，别把 sInstalled 置位
    }

    sInstalled = YES;
    NSLog(@"[IPBar] hooks installed layout=%d pan=%d", hookedLayout, hookedPan);

    // 主动同步一次（面板可能已经建好了）。延迟 1s，避免在抖音启动阶段过早触发宿主建面板
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try {
            id shared = [(id)panelClass shared];
            if (shared) IPBarLayoutBar(IPBarPanelOf(shared));
        } @catch (NSException *e) {
            NSLog(@"[IPBar] first sync failed: %@", e);
        }
    });

    return YES;
}

#pragma mark - 入口（非越狱只能用 constructor + 轮询）

__attribute__((constructor))
static void IPBarBootstrap(void) {
    @autoreleasepool {
        NSLog(@"[IPBar] loaded, waiting for UIApplication");

        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidFinishLaunchingNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
            if (IPBarInstallHooks()) return;

            // 宿主可能还没加载完，0.5s 一次，最多等 2 分钟
            __block NSUInteger tries = 0;
            NSTimer *timer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                             repeats:YES
                                                               block:^(NSTimer *t) {
                if (IPBarInstallHooks()) {
                    [t invalidate];
                    return;
                }
                if (++tries > 240) {
                    NSLog(@"[IPBar] give up: VCamFloatingPanel not found");
                    [t invalidate];
                }
            }];
            [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
        }];
    }
}
