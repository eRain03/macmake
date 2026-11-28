IPBar + AuthBypass —— sy can.dylib 伴侣插件（Mac 一键编译包）
============================================================

包含两个模块，编进同一个 dylib，一次注入：

  1. IPBar       —— 在 VCam 悬浮面板下方常显一条 [RTSP][电脑IP][连接]
  2. AuthBypass  —— 免卡密：直接进入已授权状态，并压掉卡密弹窗

用法（3 步）
------------
1. 克隆仓库：

       git clone https://github.com/eRain03/macmake.git && cd macmake

2. 执行：

       bash build.sh

3. 产物：

       dist/IPBar.dylib

脚本会自动：检测 Xcode 命令行工具 → 下载 Theos（装在 ./.toolchain）
→ 下载/复用 iOS SDK → 编译 → ldid 签名 → 打印 install_name 和依赖。

也可以不装环境：GitHub Actions 每次 push 自动编译，
在 Actions 的 IPBar-dylib 产物里下载 dist/IPBar.dylib。

要求
----
* macOS（Intel / Apple Silicon 都行）
* Xcode 命令行工具：xcode-select --install
* 首次需联网（Theos + SDK 约 300~600 MB），之后重跑秒出

免卡密模块做了什么
------------------
三层保险，逐层降级：

  第 1 层  ObjC 方法交换
           -[VCamAuthorization isAuthorized]                  → 恒返回 YES
           -[VCamAuthorization startWithCompletion:]          → 直接回调 YES
           -[VCamAuthorization presentCardPromptWithMessage:] → 空操作（不弹窗）
           -[VCamAuthorization validateCompactLicense:...]    → 恒返回 YES

  第 2 层  强制态
           KVC 把 _authorized 置 YES，并调用 -finishAuthorized
           （这一步才真正拉起 VCamStreamPipeline，没有它面板会让路但不出画面）

  第 3 层  内联补丁（运行时改机器码）
           VCamAuthorizationIsGranted  vmaddr 0x5329C → mov w0,#1; ret
           CKCamCheck                  vmaddr 0x88000 → mov w0,#1; ret
           补丁前会先比对原始字节，对不上就跳过，不会打坏别的指令

  兜底      前 20 秒每秒扫一次窗口，发现含「卡密 / 卡密码」输入框的窗口就隐藏

想关掉某一层：编辑 AuthBypass.m，注释对应函数即可。

验证是否生效（控制台 / idevicesyslog 过滤 AuthBypass 或 IPBar）
-----------------------------------------------------------------
    [AuthBypass] loaded
    [AuthBypass] hooks installed (authorized=1)
    [AuthBypass] finishAuthorized called
    [AuthBypass] patched 0x... -> mov w0,#1; ret
    [AuthBypass] suppressed card prompt: ...
    [VCAM][Pipeline] inject=1 preview=1 rtsp=1     ← 宿主开始接管画面

只有前三行、没有 Pipeline 那行 → finishAuthorized 没生效，把日志发我。

文件偏移备忘（离线改文件时用）
------------------------------
注意 __CKTEXT 段 vmaddr 与 fileoff 差 0x4000，别直接拿 vmaddr 当偏移：

    VCamAuthorizationIsGranted   vmaddr 0x05329C  file 0x05329C
        ff c3 00 d1 fd 7b 02 a9  →  20 00 80 52 c0 03 5f d6
    CKCamCheck                   vmaddr 0x088000  file 0x084000
        e9 23 bd 6d f4 4f 01 a9  →  20 00 80 52 c0 03 5f d6

改完记得：ldid -S "sy can.dylib"

进全能签
--------
1. dylib 放   Payload/Aweme.app/Frameworks/IPBar.dylib
2. 注入路径填 @executable_path/Frameworks/IPBar.dylib
   （必须和 dylib 的 install_name 逐字一致，否则启动闪退）
3. 让全能签对整个 .app 重签（含 Frameworks 下的 dylib）

常见报错
--------
xcrun: error: invalid active developer path
    → xcode-select --install

Theos/SDK 下载超时
    → 挂代理重跑；或手动装好 Theos 后 export THEOS=~/theos && bash build.sh

error: SDK "iPhoneOS*.sdk" cannot be located
    → 手动把 iPhoneOS*.sdk 放进 $THEOS/sdks/ 再跑

IPBar.m / AuthBypass.m 报 error
    → 把整段输出发我，按行改

装上去闪退
    → 先查注入路径与 install_name 是否一致、dylib 是否被重签
