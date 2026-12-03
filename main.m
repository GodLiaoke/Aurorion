//
//  main.m
//  极简 UI：日志视图 + 九个按钮。
//
//  布局原则：所有 frame 都在 viewDidLayoutSubviews 里按当前 bounds 重算，
//  不写死一次。之前只在 viewDidLoad 算一次，横屏↔竖屏一切换就全溢出。
//

#import <UIKit/UIKit.h>
#import "JFLicenseGate.h"
#import "JFLuminMenu.h"
#import "JFTrap.h"
#import "JFBundle.h"
#import "JFAnti.h"
#import "JFCore.h"
#import "JFCard.h"
#import "JFInternal.h"
#import "JFESP.h"
#import "JFKeepAlive.h"
#import "JFHost.h"

#include <signal.h>
#include <pthread.h>
#include <unistd.h>
#include <string.h>     // ★ v238：strstr（起爆失败分类）
#include <sys/sysctl.h>     // ★ v199：读 kern.boottime，判断上次是 panic 还是 app 挂了
#include <sys/time.h>

static volatile int g_jfStopAll = 0;

@interface JFRootVC : UIViewController
@end

@interface JFRootVC ()
- (void)bgExclusive:(SEL)action block:(dispatch_block_t)blk;
- (void)trimLogBuffer;
- (void)styleSeg:(UISegmentedControl *)seg;
- (void)onTrimMemory;
@end

@implementation JFRootVC {
    UILabel        *_title;
    UIButton       *_bootRing;     // ★ v51：提权圆（点它开始提权，圆环显示进度）
    NSTimer        *_bootTimer;    // ★ v51：进度环刷新
    double          _bootPct;
    UILabel        *_pill;
    UISegmentedControl *_pageSeg;
    UIScrollView   *_panel;
    BOOL            _logFollow;      // 用户手动上滚 → 不再自动拖到底
    UIView         *_logPage;
    UITextView     *_log;
    UIButton       *_runBtn;
    UIButton       *_fpsBtn;
    NSMutableString *_buf;
    dispatch_queue_t _q;
    NSMutableDictionary<NSString *, NSNumber *> *_busyKeys;
    NSMutableDictionary<NSString *, UIButton *> *_btnBySel;
    BOOL _uiPending;
    CGFloat _panelHeight;
    CGFloat _panelCursor;   // 面板内容游标（避免固定 y 重叠）
    UISwitch *_swArmor, *_swName, *_swDist, *_swBone, *_swBox, *_swHp, *_swAim, *_swLog;
    UISwitch *_swLine, *_swWarn, *_swAnti, *_swWeapon, *_swAimLine;    // v184
    UISwitch *_swAimLock, *_swAimMask, *_swAimFire, *_swAimAlways, *_swFovCircle, *_swTouchPt;  // v186
    UISwitch *_swSelNear, *_swSelHP, *_swAimScope;   // v187 名字照源码
    UISwitch *_swImg;                                // v206 绘制通道（位图 / 兼容视图）
    UISwitch *_swBall;                               // v213.6 悬浮球（起爆成功后开）
    UISlider *_slSmooth, *_slHeadChance, *_slDev, *_slRand, *_slLead, *_slTouchSize;
    UILabel  *_slSmoothLab, *_slHeadChanceLab, *_slDevLab, *_slRandLab, *_slLeadLab, *_slTouchSizeLab;
    UISegmentedControl *_segSel;
    UISegmentedControl *_segStyle;
    UISlider *_slFov;
    UILabel  *_slFovLab;
    UISlider *_slWarnRange, *_slWarnScale, *_slMaxDist;
    UILabel  *_slWarnRangeLab, *_slWarnScaleLab, *_slMaxDistLab;
    BOOL _autoAttachOn;      // v185：自动挂游戏/找世界只跑一份
    NSTimer *_ballWatch;    // ★ v68：悬浮球守护（游戏重进后自动重挂）
    BOOL _logOn;
    UISegmentedControl *_segPart;
    UISlider *_slGain;
    UILabel  *_slGainLab;
    CAGradientLayer *_bgLayer;
}

#pragma mark - 生命周期

- (void)viewDidLoad {
    [super viewDidLoad];
    _buf = [NSMutableString string];
    _busyKeys = [NSMutableDictionary dictionary];
    _btnBySel = [NSMutableDictionary dictionary];
    _q = dispatch_queue_create("jf.core", DISPATCH_QUEUE_SERIAL);

    self.view.backgroundColor = [UIColor clearColor];   // ★ 不再铺深色底：卡密页消失后不会闪一下背景
    _bgLayer = [CAGradientLayer layer];
    _bgLayer.colors = @[
        (id)[UIColor colorWithRed:0x05/255.0 green:0x0B/255.0 blue:0x1A/255.0 alpha:1.0].CGColor,
        (id)[UIColor colorWithRed:0x0B/255.0 green:0x1D/255.0 blue:0x3A/255.0 alpha:1.0].CGColor,
        (id)[UIColor colorWithRed:0x13/255.0 green:0x0B/255.0 blue:0x2B/255.0 alpha:1.0].CGColor,
    ];
    _bgLayer.startPoint = CGPointMake(0, 0);
    _bgLayer.endPoint = CGPointMake(1, 1);
    _bgLayer.hidden = YES;      // ★ 深色渐变底默认不显示：避免卡密页消失后闪一下背景
    [self.view.layer insertSublayer:_bgLayer atIndex:0];

    // ★ v50：**顶部面板整体去掉**（用户要求：app 只留「开启悬浮球 / 全部停止」）。
    //   标题、版本 pill、面板/日志页签全部不再显示。
    _title = [UILabel new];
    _title.text = @"";
    _title.textColor = [UIColor colorWithWhite:0.97 alpha:1];
    _title.font = [UIFont boldSystemFontOfSize:1];
    _title.hidden = YES;          // v50：不显示标题


    _pill = [UILabel new];
    {
        NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
        NSString *ver = info[@"CFBundleShortVersionString"] ?: @"?";
        _pill.text = [NSString stringWithFormat:@"v%@ 待命", ver];
    }
    _pill.textAlignment = NSTextAlignmentCenter;
    _pill.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    _pill.textColor = [UIColor colorWithRed:0x8A/255.0 green:0xF8/255.0 blue:0xFF/255.0 alpha:1];
    _pill.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
    _pill.layer.cornerRadius = 13;
    _pill.clipsToBounds = YES;
    _pill.hidden = YES;   // v50：不显示版本 pill

    _pageSeg = [[UISegmentedControl alloc] initWithItems:@[@"面板", @"日志"]];
    _pageSeg.selectedSegmentIndex = 0;
    _pageSeg.tintColor = [UIColor colorWithRed:0x13/255.0 green:0x80/255.0 blue:0xA8/255.0 alpha:1];
    [self styleSeg:_pageSeg];
    [_pageSeg addTarget:self action:@selector(onSwitchPage) forControlEvents:UIControlEventValueChanged];
    // ★ v229.8：**照旧版把「面板 | 日志」页签放出来**。
    //   根因：v50 不仅设了 hidden=YES，还**把 addSubview:_pageSeg 整行删了** ——
    //   页签从来没上过屏，所以怎么找都找不到日志入口。旧版（v228.8）是有的：
    //       [self.view addSubview:_pageSeg];
    _pageSeg.hidden = YES;   // ★ v299：顶部「面板 / 日志」两个页签去掉（用户要求）
    // [self.view addSubview:_pageSeg];

    _panel = [UIScrollView new];
    _panel.showsVerticalScrollIndicator = NO;      // ★ v68：提权页内容就一屏，不要滚动
    _panel.alwaysBounceVertical = NO;
    _panel.scrollEnabled = NO;
    _panel.bounces = NO;
    [self.view addSubview:_panel];

    _logPage = [UIView new];
    _logPage.hidden = YES;   // v50：日志页不再出现
    [self.view addSubview:_logPage];

    _log = [UITextView new];
    _log.backgroundColor = [UIColor colorWithWhite:0.04 alpha:0.85];
    _log.textColor = [UIColor colorWithRed:0.72 green:1.0 blue:0.80 alpha:1.0];
    _log.font = [UIFont fontWithName:@"Menlo" size:11]
             ?: [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightMedium];
    _log.editable = NO;
    _log.delegate = self;
    _log.layer.cornerRadius = 12;
    _log.layer.borderWidth = 1;
    _log.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.07].CGColor;
    _log.textContainerInset = UIEdgeInsetsMake(10, 10, 10, 10);
    [_logPage addSubview:_log];

    UIButton *exp = [UIButton buttonWithType:UIButtonTypeSystem];
    [exp setTitle:@"导出日志" forState:UIControlStateNormal];
    [exp setTitleColor:[UIColor colorWithRed:0x8A/255.0 green:0xF8/255.0 blue:0xFF/255.0 alpha:1] forState:UIControlStateNormal];
    exp.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    exp.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
    exp.layer.cornerRadius = 12;
    [exp addTarget:self action:@selector(onExportLog) forControlEvents:UIControlEventTouchUpInside];
    exp.tag = 7002;
    [_logPage addSubview:exp];

    UIButton *key = [UIButton buttonWithType:UIButtonTypeSystem];
    [key setTitle:@"关键行" forState:UIControlStateNormal];
    [key setTitleColor:[UIColor colorWithRed:0x8A/255.0 green:0xF8/255.0 blue:0xFF/255.0 alpha:1] forState:UIControlStateNormal];
    key.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    key.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
    key.layer.cornerRadius = 12;
    [key addTarget:self action:@selector(onKeyLines) forControlEvents:UIControlEventTouchUpInside];
    key.tag = 7003;
    [_logPage addSubview:key];

    UIButton *clear = [UIButton buttonWithType:UIButtonTypeSystem];
    [clear setTitle:@"清屏" forState:UIControlStateNormal];
    [clear setTitleColor:[UIColor colorWithRed:0x8A/255.0 green:0xF8/255.0 blue:0xFF/255.0 alpha:1] forState:UIControlStateNormal];
    clear.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    clear.backgroundColor = [UIColor colorWithWhite:1 alpha:0.06];
    clear.layer.cornerRadius = 12;
    [clear addTarget:self action:@selector(onClear) forControlEvents:UIControlEventTouchUpInside];
    clear.tag = 7001;
    [_logPage addSubview:clear];

    _logOn = NO;   // ★ v299：日志页整页停用（无日志版）
    _logPage.hidden = YES;
    // ★ 未激活时不建面板：否则进 app 会先闪一下"尚未激活/输入卡密"的界面，再弹卡密窗
    if (jfCardActivated()) [self buildPanel];
    else _panel.hidden = YES;


    __weak typeof(self) weakSelf = self;
    [JFCore shared].logger = nil;   // ★ v299：无日志版，不再往 UI 推日志
    if (0) [JFCore shared].logger = ^(NSString *line) {
        // ★ v293：**游戏里我们是后台，日志 UI 根本不显示**。以前每行都 dispatch 到主线程
        //   改 UITextView.text（最长 20 万字符），主线程同时还要提交宿主帧 →
        //   日志越长主线程越堵，"越玩越严重、一顿一顿" 就是这么来的。
        //   后台直接不刷 UI（文件日志照常写）。
        if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf appendRaw:line];
        });
    };

    // 上次运行日志（panic / 注销后内存日志全丢，这里捞落盘那份）
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (!docs) docs = NSTemporaryDirectory();
    NSString *logPath = [docs stringByAppendingPathComponent:@"jf_run.log"];
    // ★ v163：以前把整个 jf_run.log 读进内存 —— 这文件一行一条 fsync、从不轮转，
    //   单次跑久了就是几 MB，启动会卡一下还容易被 Jetsam 盯上。现在只读尾巴 256KB，
    //   而且从换行处开始解码，避免从多字节字符中间切进去导致整段 initWithData 返回 nil。
    NSFileManager *fm = [NSFileManager defaultManager];
    unsigned long long logSize = [[fm attributesOfItemAtPath:logPath error:nil] fileSize];
    const unsigned long long maxRead = 512 * 1024;   // ★ v198：256 → 512KB（要回读 160 行）
    NSData *prev = nil;
    if (logSize > 0 && logSize <= maxRead) {
        prev = [NSData dataWithContentsOfFile:logPath];
    } else if (logSize > maxRead) {
        NSFileHandle *rf = [NSFileHandle fileHandleForReadingAtPath:logPath];
        @try {
            [rf seekToFileOffset:logSize - maxRead];
            NSData *tail = [rf readDataToEndOfFile];
            const uint8_t *b = tail.bytes;
            NSUInteger i = 0, n = tail.length;
            while (i < n && b[i] != '\n') i++;
            prev = (i < n) ? [tail subdataWithRange:NSMakeRange(i + 1, n - i - 1)] : nil;
        } @catch (NSException *e) {
            (void)e;
            prev = nil;
        }
        [rf closeFile];
    }
    if (prev.length) {
        NSString *txt = [[NSString alloc] initWithData:prev encoding:NSUTF8StringEncoding];
        NSArray *lines = txt.length ? [txt componentsSeparatedByString:@"\n"] : @[];
        NSUInteger start = lines.count > 160 ? lines.count - 160 : 0;   // ★ v198：40 → 160
        // ★ v198：40 → 160 行。以前 panic 之后只能看到"进度 0%/10%/51%"这种没信息量的尾巴，
        //   pe_v2 那些关键行（allocating/allocated/found wired page/失败计数）全被截掉了。
        [self append:@"==== 上次运行日志（最后 160 行）===="];
        for (NSUInteger i = start; i < lines.count; i++) {
            if ([lines[i] length]) [self append:lines[i]];
        }
        [self append:@"==== 上次日志结束 ===="];
        // ★ v163：不用 atomically:YES —— 那是"写临时文件再 rename"，会把 inode 换掉；
        //   JFCore 里那个常驻的写句柄还指着旧 inode，后续日志就全写到已删除文件里了。
        //   直接对原文件截断，句柄不受影响。
        NSFileHandle *wf = [NSFileHandle fileHandleForWritingAtPath:logPath];
        if (wf) {
            @try { [wf truncateFileAtOffset:0]; } @catch (NSException *e) { (void)e; }
            [wf closeFile];
        }
    }

    // 上次停在哪一阶段（panic 后内存日志会丢，这个是单独 fsync 的小文件）
    NSString *stagePath = [docs stringByAppendingPathComponent:@"jf_stage.txt"];
    NSString *lastStage = [NSString stringWithContentsOfFile:stagePath
                                                    encoding:NSUTF8StringEncoding error:nil];
    lastStage = [lastStage stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (lastStage.length) {
        // ★ v199：stage 文件现在是 "stage\tbootID\t开机秒数" 三段。
        //   开机秒数变了 = 手机重启过（内核 panic）；没变 = 只是 app 挂了，内核还活着。
        //   这两件事修法完全相反，以前根本分不开，只能瞎猜。
        NSArray *f = [lastStage componentsSeparatedByString:@"\t"];
        NSString *stageName = f.count ? f[0] : lastStage;
        NSString *verdict = @"";
        if (f.count >= 3) {
            long long then = [f[2] longLongValue];
            struct timeval tv; size_t sz = sizeof(tv);
            if (sysctlbyname("kern.boottime", &tv, &sz, NULL, 0) == 0) {
                if (then > 0 && (long long)tv.tv_sec != then)
                    verdict = @"（手机重启过 → 内核 panic）";
                else
                    verdict = @"（只是 app 挂了/被强杀，内核还活着 → 不是 panic）";
            }
        }
        [self append:[NSString stringWithFormat:@"⚠️ 上次运行停在：%@ %@", stageName, verdict]];
        // ★ v163：这个文件只写不清，正常跑完也留着最后一条 stage，于是每次启动都在报
        //   "上次停在 scan:iterate"，看着像上次崩了。读一次就消费掉（下次运行会重写）。
        [fm removeItemAtPath:stagePath error:nil];
    }

    BOOL ka = [JFKeepAlive start];
    [self append:ka ? @"后台保活已开（静音音频），切到游戏不会被挂起"
                   : @"⚠️ 后台保活失败，切走会冻结"];
    // ★ v192：版本号从 Info.plist 读，不再写死（之前写死 v185，装了新包日志还显示 v185，
    //   把人骗得以为装错了包 —— 这个锅是我的）。
    {
        NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
        NSString *ver = info[@"CFBundleShortVersionString"] ?: @"?";
        NSString *bld = info[@"CFBundleVersion"] ?: @"?";
        [self append:[NSString stringWithFormat:@"极光 v%@ (build %@) · DarkSword 内核通道 + SpringBoard 覆盖层",
                     ver, bld]];
    }
    [self append:@"流程：偏移 → 起爆 → 挂 CodeV → 找 UWorld → 挂视图"];
    [self append:@"① 先把无畏契约和其它 app 全部从后台划掉（起爆要内存）"];
    [self append:@"② 点「一键开整」→ 起爆成功后再把游戏开起来"];
    [self append:@"③ 一键开整后自动：立即挂游戏（不行每 10 秒一次）→ 挂上立即找世界 → 成功后起画"];
    [self append:@"⚠️ 跑通之后别从多任务里划掉本 app（KRW socket 挂在本进程）；要停就点「全部停止」"];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self layoutUI];
}

// 每次 bounds 变化都重排
- (void)layoutUI {
    CGFloat W = self.view.bounds.size.width;
    CGFloat H = self.view.bounds.size.height;
    CGFloat top = self.view.safeAreaInsets.top;
    CGFloat bottom = self.view.safeAreaInsets.bottom;
    if (top <= 0) top = 44;
    if (bottom <= 0) bottom = 20;

    _bgLayer.frame = self.view.bounds;
    _title.frame = CGRectMake(18, top - 6, W - 130, 32);

    _pill.frame = CGRectMake(W - 18 - 88, top - 2, 88, 26);

    _pageSeg.frame = CGRectMake(18, top + 52, W - 36, 34);
    // ★ v50：顶部面板已隐藏 → 内容区直接从安全区顶部开始
    // ★ v229.8：照旧版（v228.8）—— 顶部有页签，内容区从它下面开始
    CGFloat contentY = top + 52 + 34 + 10;
    CGFloat contentH = H - contentY - bottom - 6;
    if (contentH < 120) contentH = 120;

    _panel.frame = CGRectMake(0, contentY, W, contentH);
    _logPage.frame = CGRectMake(0, contentY, W, contentH);

    _log.frame = CGRectMake(12, 0, W - 24, contentH - 56);
    {
        CGFloat bw = (W - 24 - 16) / 3.0;
        UIButton *exp = [_logPage viewWithTag:7002];
        UIButton *key = [_logPage viewWithTag:7003];
        UIButton *clear = [_logPage viewWithTag:7001];
        if (exp)   exp.frame   = CGRectMake(12, contentH - 48, bw, 42);
        if (key)   key.frame   = CGRectMake(12 + bw + 8, contentH - 48, bw, 42);
        if (clear) clear.frame = CGRectMake(12 + (bw + 8) * 2, contentH - 48, bw, 42);
    }

    CGFloat cardW = W - 24;
    if (cardW > 0) {
        // ★ v64：**别再动提权圆那几件东西** —— 以前这里把所有子视图宽度统一成 cardW、
        //   x 统一成 12，结果圆的 frame 被拉成 W-24 宽 → 看着就是个椭圆，
        //   而且位置也被挪到别处（用户："圆圈怎么到进度条那里了"）。
        for (UIView *c in _panel.subviews) {
            // ★ 提权页的所有元素都自己排（tag >= 8800）；别被这里拉成整行宽。
            //   之前只跳过了 8801~8811，新加的状态点(8820)被拉成 W-24 宽 → 屏幕上就是一条灰线。
            if (c.tag >= 8800) continue;
            CGRect f = c.frame;
            f.size.width = cardW;
            f.origin.x = 12;
            c.frame = f;
        }
    }
    // 内容高度按真实屏幕算（圆 + 进度条 + 悬浮球 + 停止）
    _panelHeight = H;
    _panel.contentSize = CGSizeMake(W, _panel.frame.size.height);   // ★ v68：不滚动
}

- (BOOL)shouldAutorotate { return NO; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskPortrait;
}
- (UIStatusBarStyle)preferredStatusBarStyle { return UIStatusBarStyleLightContent; }

#pragma mark - 面板（v183：骷髅头风格卡片）

- (UIView *)addCardH:(CGFloat)h y:(CGFloat *)yy width:(CGFloat)W {
    UIView *c = [UIView new];
    c.frame = CGRectMake(12, *yy, W - 24, h);
    c.backgroundColor = [UIColor colorWithRed:0x0F/255.0 green:0x25/255.0 blue:0x32/255.0 alpha:0.62];
    c.layer.cornerRadius = 18;
    c.layer.borderWidth = 1;
    c.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.08].CGColor;
    [_panel addSubview:c];
    *yy += h + 12;
    return c;
}

- (void)cardTitle:(UIView *)c text:(NSString *)t {
    UILabel *l = [UILabel new];
    l.text = t;
    l.textColor = [UIColor colorWithRed:0x8A/255.0 green:0xF8/255.0 blue:0xFF/255.0 alpha:1];
    l.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    l.frame = CGRectMake(16, 10, c.bounds.size.width - 32, 24);
    l.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [c addSubview:l];
}


// ★ v185：分段控制器在深色底上的对比度（用户反馈"面板/日志 黑字看不清"）
- (void)styleSeg:(UISegmentedControl *)seg {
    if (!seg) return;
    [seg setTitleTextAttributes:@{ NSForegroundColorAttributeName:
            [UIColor colorWithWhite:0.95 alpha:1] }
                       forState:UIControlStateNormal];
    [seg setTitleTextAttributes:@{ NSForegroundColorAttributeName:
            [UIColor colorWithRed:0.03 green:0.10 blue:0.16 alpha:1] }
                       forState:UIControlStateSelected];
    if (@available(iOS 13.0, *)) {
        seg.selectedSegmentTintColor = [UIColor colorWithWhite:0.92 alpha:1];
    }
}

- (void)addButtonGrid:(UIView *)c y:(CGFloat)y width:(CGFloat)W
               titles:(NSArray<NSString *> *)titles sels:(NSArray<NSString *> *)sels {
    const CGFloat pad = 12, gap = 8, bh = 46;
    CGFloat bw = (W - pad * 2 - gap * 2) / 3.0;
    for (int i = 0; i < (int)titles.count; i++) {
        int r = i / 3, col = i % 3;
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        [b setTitle:titles[i] forState:UIControlStateNormal];
        [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
        b.backgroundColor = [UIColor colorWithRed:0x13/255.0 green:0x80/255.0 blue:0xA8/255.0 alpha:0.26];
        b.layer.cornerRadius = 12;
        b.layer.borderWidth = 1;
        b.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.07].CGColor;
        b.frame = CGRectMake(pad + col * (bw + gap), y + r * (bh + gap), bw, bh);
        b.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        SEL s = NSSelectorFromString(sels[i]);
        [b addTarget:self action:s forControlEvents:UIControlEventTouchUpInside];
        _btnBySel[NSStringFromSelector(s)] = b;
        [c addSubview:b];
    }
}

- (void)addSwitchRow:(UIView *)c title:(NSString *)t y:(CGFloat)y on:(BOOL)on
                 sel:(SEL)sel out:(UISwitch * __strong *)out width:(CGFloat)W {
    UILabel *l = [UILabel new];
    l.text = t;
    l.textColor = [UIColor colorWithWhite:0.95 alpha:1];
    l.font = [UIFont systemFontOfSize:15];
    l.frame = CGRectMake(16, y, W - 96, 44);
    l.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [c addSubview:l];
    UISwitch *sw = [UISwitch new];
    sw.on = on;
    sw.onTintColor = [UIColor colorWithRed:0x34/255.0 green:0xC7/255.0 blue:0x59/255.0 alpha:1.0];
    sw.frame = CGRectMake(W - 16 - 51, y + 6, 51, 31);
    sw.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [sw addTarget:self action:sel forControlEvents:UIControlEventValueChanged];
    [c addSubview:sw];
    if (out) *out = sw;
}

- (void)addSegmentRow:(UIView *)c title:(NSString *)t items:(NSArray<NSString *> *)items
                    y:(CGFloat)y sel:(SEL)sel out:(UISegmentedControl * __strong *)out width:(CGFloat)W {
    UILabel *l = [UILabel new];
    l.text = t;
    l.textColor = [UIColor colorWithWhite:0.95 alpha:1];
    l.font = [UIFont systemFontOfSize:15];
    l.frame = CGRectMake(16, y, 110, 44);
    [c addSubview:l];
    UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:items];
    seg.selectedSegmentIndex = 0;
    seg.tintColor = [UIColor colorWithRed:0x13/255.0 green:0x80/255.0 blue:0xA8/255.0 alpha:1];
    seg.frame = CGRectMake(126, y + 6, W - 126 - 16, 32);
    seg.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self styleSeg:seg];
    [seg addTarget:self action:sel forControlEvents:UIControlEventValueChanged];
    [c addSubview:seg];
    if (out) *out = seg;
}

- (void)addSliderRow:(UIView *)c title:(NSString *)t y:(CGFloat)y min:(float)mn max:(float)mx
                 val:(float)v sel:(SEL)sel out:(UISlider * __strong *)out lab:(UILabel * __strong *)lab width:(CGFloat)W {
    UILabel *l = [UILabel new];
    l.text = t;
    l.textColor = [UIColor colorWithWhite:0.95 alpha:1];
    l.font = [UIFont systemFontOfSize:15];
    l.frame = CGRectMake(16, y, W - 96, 22);
    l.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [c addSubview:l];
    UILabel *vl = [UILabel new];
    vl.text = [NSString stringWithFormat:@"%.2f", v];
    vl.textColor = [UIColor colorWithRed:0x8A/255.0 green:0xF8/255.0 blue:0xFF/255.0 alpha:1];
    vl.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    vl.textAlignment = NSTextAlignmentRight;
    vl.frame = CGRectMake(W - 90, y, 74, 22);
    vl.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [c addSubview:vl];
    UISlider *sl = [UISlider new];
    sl.minimumValue = mn;
    sl.maximumValue = mx;
    sl.value = v;
    sl.minimumTrackTintColor = [UIColor colorWithRed:0x8A/255.0 green:0xF8/255.0 blue:0xFF/255.0 alpha:1];
    sl.frame = CGRectMake(16, y + 26, W - 32, 30);
    sl.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [sl addTarget:self action:sel forControlEvents:UIControlEventValueChanged];
    [c addSubview:sl];
    if (out) *out = sl;
    if (lab) *lab = vl;
}

- (void)buildPanel {
    // ★ v52：**重建前先清空** —— 以前没有清理，重复调用（提权完成后再点圆）会叠一层 UI
    for (UIView *v in _panel.subviews) [v removeFromSuperview];
    // ★ v238：面板出现时把深色渐变底打开（未激活时保持隐藏，避免卡密页消失那一下闪屏）
    _bgLayer.hidden = NO;
    CGFloat W = self.view.bounds.size.width;
    if (W < 100) W = 390;
    CGFloat y = 6, inner = W - 24;

    // ══════════════════════════════════════════════════════════════
    //  ★ v53：**真机 UI 按模拟器实测的版式定稿**
    //     ① 正中 180pt 圆（点它提权），圆环 = 进度
    //     ② 圆下 横向进度条 + 百分比
    //     ③ **提权成功后才出现**：悬浮球开关 + 全部停止
    // ══════════════════════════════════════════════════════════════
    // ★ v64：版式改成**按面板自身尺寸**排（以前用 self.view.bounds，面板从 contentY 才开始，
    //   所以圆和进度条的相对位置全错位 —— 用户："圆圈怎么到进度条那里了"）。
    CGFloat Wv = _panel.bounds.size.width;
    if (Wv < 100) Wv = self.view.bounds.size.width;
    CGFloat Hv = _panel.bounds.size.height;
    if (Hv < 200) Hv = self.view.bounds.size.height;
    const CGFloat d2 = 180.0;
    CGFloat cx = Wv * 0.5f;
    CGFloat cy = Hv * 0.30f;                       // 圆心：面板高度的 30%
    if (!jfCardReadyForBoot()) {
        // 未激活：给一张干净的状态卡（不再显示 a0/t0/i0/p0 这种调试串）
        CGFloat padX = 16;
        CGFloat cursor = 16;
        UILabel *brand = [UILabel new];
        brand.tag = 8822;
        brand.text = @"Aurorion";
        brand.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
        brand.textColor = [UIColor colorWithWhite:0.96 alpha:1.0];
        brand.frame = CGRectMake(padX + 2, cursor, Wv - 32 - 90, 22);
        [_panel addSubview:brand];

        UIView *dot = [UIView new];
        dot.frame = CGRectMake(padX + 3, cursor + 30, 7, 7);
        dot.layer.cornerRadius = 3.5;
        dot.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.20];
        [_panel addSubview:dot];

        UILabel *stat = [UILabel new];
        stat.text = (jfCardActivated() ? @"授权已通过 · 等待云端配置" : @"未激活");
        stat.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
        stat.textColor = [UIColor colorWithWhite:1.0 alpha:0.50];
        stat.frame = CGRectMake(padX + 17, cursor + 22, Wv - padX * 2 - 17, 18);
        [_panel addSubview:stat];

        UILabel *title = [UILabel new];
        title.tag = 8823;
        title.text = @"尚未激活";
        title.font = [UIFont systemFontOfSize:22 weight:UIFontWeightSemibold];
        title.textColor = [UIColor colorWithWhite:0.95 alpha:1.0];
        title.frame = CGRectMake(padX, cursor + 62, Wv - padX * 2, 30);
        [_panel addSubview:title];

        UILabel *desc = [UILabel new];
        desc.tag = 8824;
        desc.text = @"输入卡密后解锁启动";
        desc.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightRegular];
        desc.textColor = [UIColor colorWithWhite:1.0 alpha:0.42];
        desc.frame = CGRectMake(padX, cursor + 94, Wv - padX * 2, 20);
        [_panel addSubview:desc];

        UIButton *go = [UIButton buttonWithType:UIButtonTypeCustom];
        go.tag = 8830;
        go.frame = CGRectMake(padX, cursor + 128, Wv - padX * 2, 52);
        go.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
        go.layer.cornerRadius = 14;
        go.layer.cornerCurve = kCACornerCurveContinuous;
        go.layer.borderWidth = 0.5;
        go.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.12].CGColor;
        [go setTitle:@"输入卡密" forState:UIControlStateNormal];
        [go setTitleColor:[UIColor colorWithWhite:0.95 alpha:1.0] forState:UIControlStateNormal];
        go.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
        [go addTarget:self action:@selector(onShowCardInput) forControlEvents:UIControlEventTouchUpInside];
        [_panel addSubview:go];
        _bootRing = nil;
        _panelCursor = 210;
    } else {   // ① 产品式启动区（标题 / 状态 / 主按钮 / 细进度）
        CGFloat padX = 16;
        CGFloat cursor = 18;

        // 顶部标题行
        UILabel *brand = [UILabel new];
        brand.tag = 8822;
        brand.text = @"Aurorion";
        brand.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
        brand.textColor = [UIColor colorWithWhite:0.96 alpha:1.0];
        brand.frame = CGRectMake(padX + 2, cursor, Wv - 32 - 90, 22);
        [_panel addSubview:brand];

        // 状态行（圆点 + 文字）
        UIView *dot = [UIView new];
        dot.tag = 8820;
        dot.frame = CGRectMake(padX + 3, cursor + 30, 7, 7);
        dot.layer.cornerRadius = 3.5;
        dot.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.28];
        [_panel addSubview:dot];

        UILabel *stat = [UILabel new];
        stat.tag = 8821;
        stat.text = @"未启动";
        stat.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
        stat.textColor = [UIColor colorWithWhite:1.0 alpha:0.55];
        stat.frame = CGRectMake(padX + 17, cursor + 22, Wv - padX * 2 - 17, 18);
        [_panel addSubview:stat];

        // 主按钮（不再是大圆环）
        // ★ v238：视觉按现在主流做法重做 —— 16pt 连续圆角 + 外发光 + 顶部高光渐变 + 闪电图标。
        //   刷新逻辑（refreshBootRing 改 backgroundColor）完全不受影响：
        //   高光层是独立的 CAGradientLayer，插在 index 0，只在最上面铺 22%→0 的白。
        UIButton *boot = [UIButton buttonWithType:UIButtonTypeCustom];
        boot.tag = 8801;
        boot.frame = CGRectMake(padX, cursor + 54, Wv - padX * 2, 56);
        boot.backgroundColor = [UIColor colorWithRed:0x3D/255.0 green:0x7B/255.0 blue:0xF7/255.0 alpha:1.0];
        boot.layer.cornerRadius = 16;
        boot.layer.cornerCurve = kCACornerCurveContinuous;
        boot.layer.shadowColor = [UIColor colorWithRed:0x3D/255.0 green:0x7B/255.0 blue:0xF7/255.0 alpha:1.0].CGColor;
        boot.layer.shadowOpacity = 0.42;
        boot.layer.shadowRadius = 18;
        boot.layer.shadowOffset = CGSizeMake(0, 8);
        {
            CAGradientLayer *gl = [CAGradientLayer layer];
            gl.frame = boot.bounds;
            gl.cornerRadius = 16;
            gl.cornerCurve = kCACornerCurveContinuous;
            gl.colors = @[ (id)[UIColor colorWithWhite:1.0 alpha:0.22].CGColor,
                           (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor ];
            gl.startPoint = CGPointMake(0.5, 0.0);
            gl.endPoint   = CGPointMake(0.5, 0.7);
            gl.userInteractionEnabled = NO;
            [boot.layer insertSublayer:gl atIndex:0];
        }
        if (@available(iOS 13.0, *)) {
            [boot setImage:[UIImage systemImageNamed:@"bolt.fill"] forState:UIControlStateNormal];
            boot.tintColor = [UIColor whiteColor];
            boot.imageEdgeInsets = UIEdgeInsetsMake(0, -10, 0, 10);
        }
        [boot setTitle:@"提权" forState:UIControlStateNormal];
        [boot setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        boot.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
        [boot addTarget:self action:@selector(onBootTap) forControlEvents:UIControlEventTouchUpInside];
        [_panel addSubview:boot];
        _bootRing = nil;          // 圆环体系退役
        _panelCursor = cursor + 196;   // 后面两行从这里继续往下排（v238：给内存行让位）

        // 细进度条 + 百分比
        UIProgressView *pv = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        pv.tag = 8803;
        pv.frame = CGRectMake(padX + 2, cursor + 124, 100, 4);   // 宽度等百分比控件建好后再算
        pv.progressTintColor = [UIColor colorWithWhite:0.92 alpha:1.0];
        pv.trackTintColor = [UIColor colorWithWhite:1 alpha:0.10];
        pv.progress = 0;
        pv.layer.cornerRadius = 2; pv.clipsToBounds = YES;
        pv.hidden = YES;
        [_panel addSubview:pv];

        UILabel *pl = [UILabel new];
        pl.tag = 8802;
        pl.textAlignment = NSTextAlignmentRight;
        pl.textColor = [UIColor colorWithWhite:0.80 alpha:1];
        pl.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightMedium];
        pl.text = @"0%";
        pl.hidden = YES;
        pl.text = @"100%";
        [pl sizeToFit];                                   // 用最宽的情况定宽，后续数字不会跳
        CGFloat plW = MAX(34, pl.frame.size.width);
        pl.frame = CGRectMake(Wv - padX - plW, cursor + 114, plW, 18);
        pl.text = @"0%";
        [_panel addSubview:pl];
        // 进度条右端顶到百分比**文字**左边 8pt
        {
            CGRect f = pv.frame;
            f.size.width = MAX(80, (pl.frame.origin.x - 4) - f.origin.x);
            pv.frame = f;
        }

        UILabel *hint = [UILabel new];
        hint.tag = 8804;
        hint.textAlignment = NSTextAlignmentLeft;
        hint.textColor = [UIColor colorWithRed:1 green:0.45 blue:0.45 alpha:1];
        hint.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightRegular];
        hint.text = @"";
        hint.frame = CGRectMake(padX + 2, cursor + 134, Wv - padX * 2 - 4, 18);
        [_panel addSubview:hint];

        // ★ v238：内存体检行 + 一键清理 —— 起爆前最常卡的就是这一项，
        //   直接把「可用 / 需要 / 本进程占多少」摆在屏幕上，不用再去猜。
        UILabel *mem = [UILabel new];
        mem.tag = 8825;
        mem.text = [NSString stringWithFormat:@"可用 %.0f MB · 需要 %.0f MB · 本进程 %.0f MB",
                    jfSelfAvailMBValue(), jfBootNeedAvailMB(), jfSelfFootMBValue()];
        mem.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
        mem.textColor = [UIColor colorWithWhite:0.55 alpha:1];
        mem.adjustsFontSizeToFitWidth = YES;
        mem.minimumScaleFactor = 0.85;
        mem.frame = CGRectMake(padX + 2, cursor + 158, Wv - padX * 2 - 88, 16);
        [_panel addSubview:mem];

        UIButton *trim = [UIButton buttonWithType:UIButtonTypeCustom];
        trim.tag = 8826;
        trim.frame = CGRectMake(Wv - padX - 82, cursor + 154, 82, 24);
        trim.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
        trim.layer.cornerRadius = 12;
        trim.layer.cornerCurve = kCACornerCurveContinuous;
        trim.layer.borderWidth = 0.5;
        trim.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.12].CGColor;
        [trim setTitle:@"清理内存" forState:UIControlStateNormal];
        [trim setTitleColor:[UIColor colorWithWhite:0.92 alpha:1] forState:UIControlStateNormal];
        trim.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
        [trim addTarget:self action:@selector(onTrimMemory) forControlEvents:UIControlEventTouchUpInside];
        [_panel addSubview:trim];
    }
    {   // ③ 悬浮球（提权成功前隐藏）
        CGFloat ry = MAX(_panelCursor, 160);
        UIView *row = [[UIView alloc] initWithFrame:CGRectMake(16, ry, Wv - 32, 52)];
        row.tag = 8810;
        row.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.05];
        row.layer.cornerRadius = 14;
        row.layer.cornerCurve = kCACornerCurveContinuous;
        UILabel *l = [UILabel new];
        l.text = @"悬浮球";
        l.textColor = [UIColor colorWithWhite:0.95 alpha:1];
        l.font = [UIFont systemFontOfSize:18 weight:UIFontWeightSemibold];
        l.frame = CGRectMake(18, 12, 160, 28);
        [row addSubview:l];
        UISwitch *sw = [UISwitch new];
        sw.tag = 8805;
        sw.on = [[JFESP shared] ballEnabled];
        sw.onTintColor = [UIColor colorWithRed:0x4C/255.0 green:0xD9/255.0 blue:0x64/255.0 alpha:1.0];
        sw.frame = CGRectMake(Wv - 56 - 51, 10, 51, 31);
        [sw addTarget:self action:@selector(onSwBall:) forControlEvents:UIControlEventValueChanged];
        [row addSubview:sw];
        [_panel addSubview:row];
        _panelCursor = ry + 52 + 10;      // 下一行从这里开始

        // ★ v316：续时按钮 + 到期时间（放到悬浮球开关下面）
        UIView *row2 = [[UIView alloc] initWithFrame:CGRectMake(16, MAX(_panelCursor, 160), Wv - 32, 56)];
        row2.tag = 8812;
        row2.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.05];
        row2.layer.cornerRadius = 14;
        row2.layer.cornerCurve = kCACornerCurveContinuous;
        UIButton *renew = [UIButton buttonWithType:UIButtonTypeCustom];
        renew.tag = 8813;
        renew.frame = CGRectMake(14, 10, 92, 36);
        [renew setTitle:@"续时" forState:UIControlStateNormal];
        [renew setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        renew.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
        renew.backgroundColor = [UIColor colorWithRed:0x3E/255.0 green:0x7B/255.0 blue:0xFF/255.0 alpha:1.0];
        renew.layer.cornerRadius = 11;
        renew.layer.cornerCurve = kCACornerCurveContinuous;
        renew.layer.shadowColor = [UIColor colorWithRed:0x3E/255.0 green:0x7B/255.0 blue:0xFF/255.0 alpha:1.0].CGColor;
        renew.layer.shadowOpacity = 0.30;
        renew.layer.shadowRadius = 10;
        renew.layer.shadowOffset = CGSizeMake(0, 5);
        [renew addTarget:self action:@selector(onRenewCard) forControlEvents:UIControlEventTouchUpInside];
        [row2 addSubview:renew];

        UILabel *expLab = [UILabel new];
        expLab.tag = 8814;
        expLab.frame = CGRectMake(118, 17, Wv - 118 - 52, 22);
        // ★ v316：等宽 13pt —— "到期 2026-12-08 03:20:30" 刚好放得下，不会被截成 03:20:…
        expLab.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightMedium];
        expLab.adjustsFontSizeToFitWidth = YES;
        expLab.minimumScaleFactor = 0.85;
        expLab.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];
        NSString *stamp = jfCardExpiryStamp();
        expLab.text = [NSString stringWithFormat:@"到期 %@", stamp.length ? stamp : @"--"];
        [row2 addSubview:expLab];
        [_panel addSubview:row2];
        _panelCursor = row2.frame.origin.y + 56;
    }
    // ★ v230.31：**去掉「全部停止」按钮**（用户：悬浮球关了就等于全部停止）
    {
        BOOL ok = [[JFCore shared] ready];
        UIView *row = [_panel viewWithTag:8810];
        UIButton *stop = (UIButton *)[_panel viewWithTag:8811];
        row.hidden = !ok;
        stop.hidden = !ok;
        UIView *row2 = [_panel viewWithTag:8812];   // 续时行：验证通过就显示
        row2.hidden = !jfCardActivated();
    }
    return;
    _panelHeight = y;
    _panel.contentSize = CGSizeMake(W, y + 16);
    return;

    {   // ── 流程 ────────────────────────────────────────────────
        UIView *c = [self addCardH:38 + (46 + 8) y:&y width:W];
        [self cardTitle:c text:@"流程"];
        [self addButtonGrid:c y:38 width:inner
                      titles:@[@"一键开整", @"重置"]
                        sels:@[@"onRun", @"onReset"]];
    }
    {   // ── 绘制（名字/顺序照直装版 功能列表：血量 骨骼 距离 射线 方框 角色名 护甲 手持 预警）
        UIView *c = [self addCardH:38 + 12 * 44 + 8 y:&y width:W];
        [self cardTitle:c text:@"绘制"];
        [self addSwitchRow:c title:@"血量" y:38 on:[JFESP shared].showHp
                        sel:@selector(onSwHp:) out:&_swHp width:inner];
        [self addSwitchRow:c title:@"骨骼" y:82 on:[JFESP shared].showBone
                        sel:@selector(onSwBone:) out:&_swBone width:inner];
        [self addSwitchRow:c title:@"距离" y:126 on:[JFESP shared].showDist
                        sel:@selector(onSwDist:) out:&_swDist width:inner];
        [self addSwitchRow:c title:@"射线" y:170 on:[JFESP shared].showLine
                        sel:@selector(onSwLine:) out:&_swLine width:inner];
        [self addSwitchRow:c title:@"方框" y:214 on:[JFESP shared].showBox
                        sel:@selector(onSwBox:) out:&_swBox width:inner];
        [self addSwitchRow:c title:@"角色名" y:258 on:[JFESP shared].showName
                        sel:@selector(onSwName:) out:&_swName width:inner];
        [self addSwitchRow:c title:@"护甲" y:302 on:[JFESP shared].showArmor
                        sel:@selector(onSwArmor:) out:&_swArmor width:inner];
        [self addSwitchRow:c title:@"手持" y:346 on:[JFESP shared].showWeapon
                        sel:@selector(onSwWeapon:) out:&_swWeapon width:inner];
        [self addSwitchRow:c title:@"预警" y:390 on:[JFESP shared].showWarn
                        sel:@selector(onSwWarn:) out:&_swWarn width:inner];
        [self addSwitchRow:c title:@"防录屏" y:434 on:[JFESP shared].antiRecord
                        sel:@selector(onSwAnti:) out:&_swAnti width:inner];
        [self addSwitchRow:c title:@"位图模式（已停用）" y:478 on:[JFESP shared].imgMode
                        sel:@selector(onSwImg:) out:&_swImg width:inner];
        [self addSwitchRow:c title:@"悬浮球" y:522 on:[JFESP shared].ballEnabled
                        sel:@selector(onSwBall:) out:&_swBall width:inner];
    }
    {   // ── 绘制参数 ───────────────────────────────────────────
        UIView *c = [self addCardH:38 + 40 + 3 * 58 + 6 y:&y width:W];
        [self cardTitle:c text:@"绘制参数"];
        // ★ 两档：样式1 = 原卡片（队号/名字/绿血条 + 绿血下面细橙甲线）；样式2 = 顺时针血环 + 内嵌护甲环
        [self addSegmentRow:c title:@"样式" items:@[@"样式1", @"样式2"] y:38
                         sel:@selector(onSegStyle:) out:&_segStyle width:inner];
        {   // 内部 _style：1=原卡片+细橙甲线 2=血环+护甲环；选中项反推
            int st = (int)[JFESP shared].style;
            _segStyle.selectedSegmentIndex = (st == 2) ? 1 : 0;
        }
        [self addSliderRow:c title:@"绘制距离" y:84 min:20 max:500
                        val:[JFESP shared].maxDist
                        sel:@selector(onSlMaxDist:) out:&_slMaxDist lab:&_slMaxDistLab width:inner];
        [self addSliderRow:c title:@"预警范围" y:142 min:10 max:300
                        val:[JFESP shared].warnRange
                        sel:@selector(onSlWarnRange:) out:&_slWarnRange lab:&_slWarnRangeLab width:inner];
        [self addSliderRow:c title:@"预警大小" y:200 min:0.3f max:2.0f
                        val:[JFESP shared].warnScale
                        sel:@selector(onSlWarnScale:) out:&_slWarnScale lab:&_slWarnScaleLab width:inner];
        _slMaxDistLab.text   = [NSString stringWithFormat:@"%.0f", [JFESP shared].maxDist];
        _slWarnRangeLab.text = [NSString stringWithFormat:@"%.0f", [JFESP shared].warnRange];
    }
    {   // ── 自瞄（名字照直装版 主页面 11 格）────────────────────────
        UIView *c = [self addCardH:38 + 12 * 44 + 8 y:&y width:W];
        [self cardTitle:c text:@"自瞄"];
        [self addSwitchRow:c title:@"自瞄开关" y:38 on:[JFESP shared].aimEnabled
                        sel:@selector(onSwAim:) out:&_swAim width:inner];
        [self addSwitchRow:c title:@"追锁目标" y:82 on:[JFESP shared].aimLock
                        sel:@selector(onSwAimLock:) out:&_swAimLock width:inner];
        [self addSwitchRow:c title:@"掩体判断" y:126 on:[JFESP shared].aimMask
                        sel:@selector(onSwAimMask:) out:&_swAimMask width:inner];
        [self addSwitchRow:c title:@"最近距离" y:170 on:[JFESP shared].aimSelNear
                        sel:@selector(onSwSelNear:) out:&_swSelNear width:inner];
        [self addSwitchRow:c title:@"最低血量" y:214 on:[JFESP shared].aimSelHP
                        sel:@selector(onSwSelHP:) out:&_swSelHP width:inner];
        [self addSwitchRow:c title:@"开火自瞄" y:258 on:[JFESP shared].aimFireMode
                        sel:@selector(onSwAimFire:) out:&_swAimFire width:inner];
        [self addSwitchRow:c title:@"开镜自瞄" y:302 on:[JFESP shared].aimScopeMode
                        sel:@selector(onSwAimScope:) out:&_swAimScope width:inner];
        [self addSwitchRow:c title:@"一直自瞄" y:346 on:[JFESP shared].aimAlwaysMode
                        sel:@selector(onSwAimAlways:) out:&_swAimAlways width:inner];
        [self addSwitchRow:c title:@"FOV圈" y:434 on:[JFESP shared].fovCircle
                        sel:@selector(onSwFovCircle:) out:&_swFovCircle width:inner];
        [self addSwitchRow:c title:@"显示触摸点" y:478 on:[JFESP shared].showTouchPt
                        sel:@selector(onSwTouchPt:) out:&_swTouchPt width:inner];
    }
    {   // ── 自瞄参数 ───────────────────────────────────────────
        UIView *c = [self addCardH:38 + 52 + 6 * 74 + 8 y:&y width:W];
        [self cardTitle:c text:@"自瞄参数"];
        [self addSegmentRow:c title:@"瞄准部位" items:@[@"头部", @"胸部", @"腹部", @"随机"] y:38
                         sel:@selector(onSegPart:) out:&_segPart width:inner];
        _segPart.selectedSegmentIndex = (NSInteger)[JFESP shared].aimPart;
        [self addSliderRow:c title:@"自瞄平滑" y:84 min:1 max:30
                        val:[JFESP shared].aimSmooth
                        sel:@selector(onSlSmooth:) out:&_slSmooth lab:&_slSmoothLab width:inner];
        [self addSliderRow:c title:@"自瞄范围" y:142 min:20 max:300
                        val:[[JFESP shared] aimFovValue]
                        sel:@selector(onSlFov:) out:&_slFov lab:&_slFovLab width:inner];
        [self addSliderRow:c title:@"爆头率 %" y:200 min:0 max:100
                        val:[JFESP shared].aimHeadChance
                        sel:@selector(onSlHeadChance:) out:&_slHeadChance lab:&_slHeadChanceLab width:inner];
        [self addSliderRow:c title:@"偏差率 %" y:258 min:0 max:100
                        val:[JFESP shared].aimDev
                        sel:@selector(onSlDev:) out:&_slDev lab:&_slDevLab width:inner];
        [self addSliderRow:c title:@"变速幅度 %" y:316 min:0 max:100
                        val:[JFESP shared].aimRand
                        sel:@selector(onSlRand:) out:&_slRand lab:&_slRandLab width:inner];
        [self addSliderRow:c title:@"触摸点大小" y:468 min:0.5f max:3.0f
                        val:[JFESP shared].touchSize
                        sel:@selector(onSlTouchSize:) out:&_slTouchSize lab:&_slTouchSizeLab width:inner];
        _slSmoothLab.text     = [NSString stringWithFormat:@"%.0f", [JFESP shared].aimSmooth];
        _slFovLab.text        = [NSString stringWithFormat:@"%.0f", [[JFESP shared] aimFovValue]];
        _slHeadChanceLab.text = [NSString stringWithFormat:@"%.0f", [JFESP shared].aimHeadChance];
        _slDevLab.text        = [NSString stringWithFormat:@"%.0f", [JFESP shared].aimDev];
        _slRandLab.text       = [NSString stringWithFormat:@"%.0f", [JFESP shared].aimRand];
        _slTouchSizeLab.text  = [NSString stringWithFormat:@"%.2f", [JFESP shared].touchSize];
    }
    {   // ── 诊断 / 日志 ─────────────────────────────────────────
        // ★ v200：按钮 6 → 9（三行）。新加「触摸自检 / 瞄准圈 / 透视点」三个一键自检，
        //   省得"开了不知道有没有生效"只能靠猜。
        UIView *c = [self addCardH:38 + 44 + 44 + 3 * (46 + 8) + 8 y:&y width:W];
        [self cardTitle:c text:@"诊断"];
        [self addSwitchRow:c title:@"记录日志" y:38 on:YES
                        sel:@selector(onSwLog:) out:&_swLog width:inner];
        [self addButtonGrid:c y:126 width:inner
                      titles:@[@"对账自检", @"试画红条", @"触摸自检",
                               @"框宽", @"重载视图", @"清屏",
                               @"瞄准圈", @"透视点", @"画圈自检"]
                        sels:@[@"onCheck", @"onTrialDraw", @"onTouchProbe",
                               @"onWidth", @"onReload", @"onClearLog",
                               @"onQuickFov", @"onQuickTouch", @"onCircleCheck"]];
    }
    {
        UIView *c = [self addCardH:38 + 3 * 24 + 10 y:&y width:W];
        [self cardTitle:c text:@"关于"];
        NSString *pver = [[NSBundle mainBundle] infoDictionary][@"CFBundleShortVersionString"] ?: @"?";
        NSString *pbld = [[NSBundle mainBundle] infoDictionary][@"CFBundleVersion"] ?: @"?";
        NSArray *lines = @[[NSString stringWithFormat:@"极光 v%@ (build %@) · DarkSword 内核通道", pver, pbld],
                           @"致谢：opa334 · 34306 · wh1te4ever · c22dev",
                           @"仅用于自研机型联调，请勿分发"];
        for (int i = 0; i < (int)lines.count; i++) {
            UILabel *l = [UILabel new];
            l.text = lines[i];
            l.textColor = [UIColor colorWithWhite:0.82 alpha:1];
            l.font = [UIFont systemFontOfSize:12];
            l.frame = CGRectMake(16, 38 + i * 24, inner - 32, 20);
            l.autoresizingMask = UIViewAutoresizingFlexibleWidth;
            [c addSubview:l];
        }
    }
    _fpsBtn = nil;
    _panelHeight = y;
}

- (void)onLogButton {
    BOOL toLog = (_pageSeg.selectedSegmentIndex != 1);
    _pageSeg.selectedSegmentIndex = toLog ? 1 : 0;
    [self onSwitchPage];
    if (toLog) {
        // 进来就拉到最新一行，省得手动滚
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (self->_log.text.length > 2)
                [self->_log scrollRangeToVisible:NSMakeRange(self->_log.text.length - 1, 1)];
        });
    }
}

- (void)onSwitchPage {
    BOOL l = (_pageSeg.selectedSegmentIndex == 1);
    _panel.hidden = l;
    _logPage.hidden = !l;
}

// ═══════════════════════════════════════════════════════════════
//  v184：绘制开关（没有"开 ESP / 关 ESP"了）
//  任何一个开关被打开，就自动走一遍：挂游戏 → 挂 SpringBoard 通道 →
//  没有世界就后台找 → 起绘制定时器。用户不该再点三个按钮才看到框。
//  开关本身只在串行队列里改（改属性会发远程消息，不能在主线程干）。
// ═══════════════════════════════════════════════════════════════
- (void)applyDraw:(dispatch_block_t)blk {
    // ★ v187：开关只是"记着"。不挂游戏、不挂窗、不找世界 ——
    //   功能只有在「一键开整 → 挂游戏 → 找到世界」成功之后才会生效。
    //   （起爆前点开的开关也不会被"补偿执行"，等成功那一刻照当前开关直接画。）
    // ★ v197：但"流水线成功时全关 → 我们压根没 start"之后，用户再开开关必须能把绘制拉起来，
    //   否则就是"开了方框什么都不发生"（v196 就少了这一半）。
    [self bg:^{ @autoreleasepool { blk(); [self ensureDrawRunning]; } }];
}

// ★ v197：开始画（只在"能画的三个条件都满足 + 至少一个功能开着 + 还没在跑"时生效）
// ★ v68：悬浮球开着时的守护（每 3 秒一次，开销极小）
- (void)startBallWatchdog {
    if (_ballWatch) return;
    __weak typeof(self) weakSelf = self;
    _ballWatch = [NSTimer scheduledTimerWithTimeInterval:3.0 repeats:YES block:^(NSTimer *t){
        __strong typeof(weakSelf) ss = weakSelf;
        if (!ss) { [t invalidate]; return; }
        if (![[JFESP shared] ballEnabled]) { [t invalidate]; ss->_ballWatch = nil; return; }
        JFCore *c = [JFCore shared];
        if (![c ready]) return;                       // 还没提权：等用户点圆
        if (![c attachedNow] || ![c uworldAddr]) {
            // 重新挂游戏 + 重新找世界（游戏重进后 pid 变了就走这条）
            [ss ensureDrawRunning];
        }
    }];
}

- (void)ensureDrawRunning {
    JFCore *c = [JFCore shared];
    JFESP *e = [JFESP shared];
    if ([e running]) return;
    if (![e drawWanted]) return;                        // 功能全关 + 悬浮球没开 → 不建窗
    if (![c ready] || ![c attachedNow] || ![c uworldAddr]) {
        // ★ v202：起爆成功 + 已挂游戏、但还没有世界（典型：先起爆，后进对局）——
        //   直接把绘制拉起来 + 后台自动找世界，找到会自动挂窗开画。
        //   这就是你要的"提前起爆准备好，进对局开绘制立即生效"。
        if ([c ready] && [c attachedNow]) {
            [self append:@"▶ 还没有世界：先开画，同时后台自动找（进对局后 1.5 秒一轮）"];
            [c startWorldHunt];
            [e start];
            return;
        }
        if ([c ready] && ![c attachedNow]) {
            // ★ v213.9：和 v213 一样——起爆后游戏才开、用户直接点「方框」时，
            //   由这里把「自动挂游戏 → 找世界 → 起画」拉起来，不用先手动点「挂游戏」。
            [self append:@"▶ 游戏还没挂上：已触发自动挂游戏/找世界，挂上后会自动起画"];
            [self startAutoAttach];
            return;
        }
        [self append:@"⚠️ 开关已记下；但还没「一键开整」成功（KRW / 挂游戏 缺一不可）"];
        return;
    }
    // ★ v213.1：宿主/位图都不需要 SB 视图（在 SB 建全屏窗 = 吃触摸 + 注销）
    if (![[JFESP shared] hostActive] && ![[JFESP shared] imgMode]) {
        if (![c stepSpringBoardHUD]) {
            [self append:@"⚠️ SpringBoard 通道没通 → 绘制没起来（先看「试画红条」的日志）"];
            return;
        }
    } else {
        [self append:@"绘制宿主：本进程窗口（不建 SB 视图）"];
    }
    [e start];
    [self append:[NSString stringWithFormat:@"▶ 绘制已启动 · %.0f FPS", [e fps]]];
}

// ★ v197：SpringBoard 心跳 —— 一个视图都不建，只每 5 秒记一次 SB pid / 可用内存。
//   用处：功能全关跑一遍，如果 SB 过一会儿还是自己换进程，那就**证明**注销跟 ESP 无关
//   （问题在起爆之后的收尾/内核侧），省得我们再瞎改 UI。
- (void)startSBWatch {
    static volatile int s_on = 0;
    if (__atomic_exchange_n(&s_on, 1, __ATOMIC_SEQ_CST)) return;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        JFCore *c = [JFCore shared];
        int last = -99;
        for (int i = 0; i < 24; i++) {              // 24 × 5 秒 = 2 分钟
            if (g_jfStopAll) break;
            if ([[JFESP shared] running]) break;    // 开始画了，pid 检测交给 tick
            int p = [c sbPidNow];
            double freeMB = 0;
            jfMemSnapshot(&freeMB, NULL, NULL, NULL);
            if (last > 0 && p > 0 && p != last) {
                [weakSelf append:[NSString stringWithFormat:
                    @"[心跳] ⚠️ SpringBoard 自己换进程了（%d → %d）—— 这一轮我们一个视图都没建",
                    last, p]];
                [weakSelf append:@"[心跳]       → 注销与 ESP/绘制无关；问题在起爆之后的收尾（内核侧）"];
            } else {
                [weakSelf append:[NSString stringWithFormat:
                    @"[心跳] SB pid=%d · 可用 %.0f MB（这一轮什么都没画）", p, freeMB]];
            }
            last = p;
            for (int k = 0; k < 5 && !g_jfStopAll; k++) sleep(1);
        }
        __atomic_store_n(&s_on, 0, __ATOMIC_SEQ_CST);
    });
}

- (void)onSwArmor:(UISwitch *)s {
    [self applyDraw:^{ [JFESP shared].showArmor = s.on; }];
}
- (void)onSwBox:(UISwitch *)s {
    [self applyDraw:^{ [JFESP shared].showBox = s.on; }];
}
- (void)onSwHp:(UISwitch *)s {
    [self applyDraw:^{ [JFESP shared].showHp = s.on; }];
}
- (void)onSwName:(UISwitch *)s {
    [self applyDraw:^{ [JFESP shared].showName = s.on; }];
}
- (void)onSwDist:(UISwitch *)s {
    [self applyDraw:^{ [JFESP shared].showDist = s.on; }];
}
- (void)onSwBone:(UISwitch *)s {
    [self applyDraw:^{
        JFESP *e = [JFESP shared];
        if ([e showBone] != s.on) [e toggleBone];
    }];
}
- (void)onSwLine:(UISwitch *)s {
    [self applyDraw:^{ [JFESP shared].showLine = s.on; }];
}
- (void)onSwWarn:(UISwitch *)s {
    [self applyDraw:^{ [JFESP shared].showWarn = s.on; }];
}
- (void)onSwWeapon:(UISwitch *)s {
    [self applyDraw:^{ [JFESP shared].showWeapon = s.on; }];
}
- (void)onSwAnti:(UISwitch *)s {
    [self applyDraw:^{ [JFESP shared].antiRecord = s.on; }];
    jfSecureSetEnabled(s.on);
}
// ★ v206：位图模式 = 一帧一条消息；关掉就退回"每帧改一堆视图几何"的老画法
- (void)onSwImg:(UISwitch *)s {
    // ★ v213.6：位图模式会往游戏里建 RemoteCall（游戏被杀），永久停用
    if (s.on) {
        [s setOn:NO animated:YES];
        [self append:@"⚠️ 位图模式已停用（它会杀游戏）；绘制走宿主/悬浮球"];
        return;
    }
    [self bg:^{ @autoreleasepool {
        [JFESP shared].imgMode = NO;
    } }];
}
- (void)onSwBall:(UISwitch *)s {
    JFESP *e = [JFESP shared];
    if (![e setBallEnabled:s.isOn]) {
        [s setOn:NO animated:YES];
        [self append:@"⚠️ 悬浮球要等「一键开整」成功后才能开"];
        return;
    }
    [self append:s.isOn ? @"悬浮球：已开（点球=菜单，按住=拖）"
                        : @"悬浮球：已关 → 全部停止（不再找世界）"];
    // （v230.56 的改动已回滚）
    //   v230.31 我把关球接到了 onReset，而 onReset 里会 `shutdownClean`（释放 KRW 原语）。
    //   之后 `_ready` 仍然是 1，再开球 / 进对局时所有读写都作用在**已释放的 socket 上**
    //   → 内核崩 → 注销屏幕。这正是"悬浮球能挂上、但一进对局就注销"的原因。
    //   现在关球只做两件事：停绘制、停找世界；KRW 原语保留，重开球立刻可用。
    if (!s.isOn) { [self onReset]; return; }

    // ★ v68：**球开着就常驻自检** —— 游戏进程被杀/重进后自动重新挂 + 重新找世界。
    //   用户："全部停止，再开悬浮球进游戏，还是不行；游戏重进就不行了"。
    if (s.isOn) [self startBallWatchdog];
    // ★ v213.34：球一开就把绘制循环拉起来（哪怕功能全关）—— 水印要立刻出
    if (s.isOn) dispatch_async(dispatch_get_global_queue(0, 0), ^{ [self ensureDrawRunning]; });
}
- (void)onSlWarnRange:(UISlider *)s {
    __weak UILabel *lab = _slWarnRangeLab;
    __weak typeof(self) weakSelf = self;
    [self bg:^{
        [JFESP shared].warnRange = s.value;
        double v = [JFESP shared].warnRange;
        dispatch_async(dispatch_get_main_queue(), ^{ lab.text = [NSString stringWithFormat:@"%.0f", v]; });
        (void)weakSelf;
    }];
}
- (void)onSlWarnScale:(UISlider *)s {
    __weak UILabel *lab = _slWarnScaleLab;
    [self bg:^{
        [JFESP shared].warnScale = s.value;
        double v = [JFESP shared].warnScale;
        dispatch_async(dispatch_get_main_queue(), ^{ lab.text = [NSString stringWithFormat:@"%.2f", v]; });
    }];
}
- (void)onSlMaxDist:(UISlider *)s {
    __weak UILabel *lab = _slMaxDistLab;
    [self bg:^{
        [JFESP shared].maxDist = s.value;
        double v = [JFESP shared].maxDist;
        dispatch_async(dispatch_get_main_queue(), ^{ lab.text = [NSString stringWithFormat:@"%.0f", v]; });
    }];
}
- (void)onSwLog:(UISwitch *)s { _logOn = s.on; }
- (void)onSlFov:(UISlider *)s {
    [[JFESP shared] setAimFovValue:s.value];
    _slFovLab.text = [NSString stringWithFormat:@"%.0f", s.value];
}
- (void)onSwLos:(UISwitch *)s   { if ([JFESP shared].losEnabled != s.on) [[JFESP shared] toggleLos]; }
- (void)onSwAim:(UISwitch *)s {
    // ★ v197：自瞄也是"功能"—— 全关流水线不会 start，这里要能把它拉起来
    [self bg:^{ @autoreleasepool { [JFESP shared].aimEnabled = s.on; [self ensureDrawRunning]; } }];
}
- (void)onSwAimLine:(UISwitch *)s {
    // 关掉时要发一条远程 setHidden:（不能在主线程发）
    [self bg:^{ @autoreleasepool { [JFESP shared].showAimLine = s.on; [self ensureDrawRunning]; } }];
}
- (void)onSegSel:(UISegmentedControl *)s { [JFESP shared].aimSelect = (int)s.selectedSegmentIndex; }

// ── v186：自瞄全家桶 ─────────────────────────────────────────────
- (void)onSwAimLock:(UISwitch *)s   { [JFESP shared].aimLock = s.on; }
- (void)onSwAimMask:(UISwitch *)s   { [JFESP shared].aimMask = s.on; }
- (void)onSwAimFire:(UISwitch *)s   { [JFESP shared].aimFireMode = s.on; }
- (void)onSwAimScope:(UISwitch *)s  { [JFESP shared].aimScopeMode = s.on; }
- (void)onSwSelNear:(UISwitch *)s   { [JFESP shared].aimSelNear = s.on; }
- (void)onSwSelHP:(UISwitch *)s     { [JFESP shared].aimSelHP = s.on; }
- (void)onSwAimAlways:(UISwitch *)s { [JFESP shared].aimAlwaysMode = s.on; }
- (void)onSwFovCircle:(UISwitch *)s {
    [self bg:^{ @autoreleasepool { [JFESP shared].fovCircle = s.on; [self ensureDrawRunning]; } }];
}
- (void)onSwTouchPt:(UISwitch *)s {
    [self bg:^{ @autoreleasepool { [JFESP shared].showTouchPt = s.on; [self ensureDrawRunning]; } }];
}
- (void)onSlSmooth:(UISlider *)s {
    [JFESP shared].aimSmooth = s.value;
    _slSmoothLab.text = [NSString stringWithFormat:@"%.0f", s.value];
}
- (void)onSlHeadChance:(UISlider *)s {
    [JFESP shared].aimHeadChance = s.value;
    _slHeadChanceLab.text = [NSString stringWithFormat:@"%.0f", s.value];
}
- (void)onSlDev:(UISlider *)s {
    [JFESP shared].aimDev = s.value;
    _slDevLab.text = [NSString stringWithFormat:@"%.0f", s.value];
}
- (void)onSlRand:(UISlider *)s {
    [JFESP shared].aimRand = s.value;
    _slRandLab.text = [NSString stringWithFormat:@"%.0f", s.value];
}
- (void)onSlLead:(UISlider *)s {
    [JFESP shared].aimLeadMs = s.value;
    _slLeadLab.text = [NSString stringWithFormat:@"%.0f", s.value];
}
- (void)onSlTouchSize:(UISlider *)s {
    [JFESP shared].touchSize = s.value;
    _slTouchSizeLab.text = [NSString stringWithFormat:@"%.2f", s.value];
}
- (void)onSegStyle:(UISegmentedControl *)s {
    __weak typeof(self) weakSelf = self;
    [self bg:^{
        // ★ 两档 —— 0=样式1(原卡片+细橙甲线 _style=1)，1=样式2(血环+护甲环 _style=2)
        [JFESP shared].style = (s.selectedSegmentIndex == 1) ? 2 : 1;
        [weakSelf append:[NSString stringWithFormat:@"绘制样式：%@",
                          s.selectedSegmentIndex == 1 ? @"样式2（血环+护甲环）" : @"样式1（卡片+细橙甲线）"]];
    }];
}
- (void)onSegPart:(UISegmentedControl *)s { [[JFESP shared] setAimPartQuick:(int)s.selectedSegmentIndex]; }
- (void)onSlGain:(UISlider *)s {
    [[JFESP shared] setAimGainValue:s.value];
    _slGainLab.text = [NSString stringWithFormat:@"%.2f", s.value];
}
- (void)onClearLog { [self onClear]; }

#pragma mark - 日志

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self checkCardOnLaunch];
}

// ★ v301：进 app 先探网；没网直接弹"网络异常"、不给输入卡密；有网才弹卡密。
- (void)checkCardOnLaunch {
    if (jfCardActivated()) { jfCardRefreshIfNeeded(); _panel.hidden = NO; [self buildPanel]; return; }
    __weak typeof(self) ws = self;
    // ★ v303：激活成功 → 重建主界面，「提权」圆这时才出现
    [JFw3p setOnAuthorized:^{
        jfMenuRefreshWatermark();   // ★ v306：右下角水印立刻换成 "Aurorion 日期 时间"
        JFRootVC *ss = ws;
        if (ss) { ss->_panel.hidden = NO; [ss buildPanel]; }
    }];
    [JFw3p installInWindow:self.view.window];
}

- (void)appendRaw:(NSString *)s {
    if (!s) return;
    if (!_logOn) return;
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;
    // ★ v163：JFCore 的 logger 本来就会 dispatch 回主线程，但 onESPOn / onReset
    //   这类在后台队列里直接调 append: 的路径没有 —— 后台改 UITextView.text 会把
    //   text storage 写坏（偶发崩溃/显示错乱）。这里统一兜底：不在主线程就抛回去。
    if (![NSThread isMainThread]) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf appendRaw:s]; });
        return;
    }
    [_buf appendFormat:@"%@\n", s];
    [self trimLogBuffer];

    // ★ v173：起爆阶段一秒能来几百行，每行都 `_log.text = _buf` 等于每行都把
    //   20 万字符的缓冲重新布局一次 —— 主线程被这件事吃掉好几秒，
    //   表现出来就是"同一个起爆，我们比 Filza 慢很多"。
    //   现在：缓冲照常追加，UI 每 100ms 最多刷一次（合并刷新）。
    if (!_uiPending) {
        _uiPending = YES;
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf flushLogUI];
        });
    }
}

// ★ v173：合并刷新（见 appendRaw 里的注释）
- (void)flushLogUI {
    _uiPending = NO;
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;
    // 以前每次刷新都 _log.text=_buf 再拉到底：你往上翻两屏，下一批日志就把你拽回去。
    // 现在：跟随中才拉到底；你已经手动上滚了，就把原来的滚动位置还给你。
    CGPoint keep = _log.contentOffset;
    _log.text = _buf;
    if (_logFollow) {
        if (_log.text.length > 2)
            [_log scrollRangeToVisible:NSMakeRange(_log.text.length - 1, 1)];
    } else {
        CGFloat maxY = MAX(0, _log.contentSize.height - _log.bounds.size.height);
        if (keep.y > maxY) keep.y = maxY;
        _log.contentOffset = keep;
    }
}
- (void)scrollViewWillBeginDragging:(UIScrollView *)sv {
    if (sv == (UIScrollView *)_log) _logFollow = NO;
}
- (void)scrollViewDidScroll:(UIScrollView *)sv {
    if (sv != (UIScrollView *)_log) return;
    CGFloat maxY = sv.contentSize.height - sv.bounds.size.height;
    if (maxY <= 40) { _logFollow = YES; return; }
    if (sv.contentOffset.y >= maxY - 40) _logFollow = YES;
}

#pragma mark - 日志导出

- (NSString *)logDocPath:(NSString *)name {
    NSString *d = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (!d) d = NSTemporaryDirectory();
    return [d stringByAppendingPathComponent:name];
}
- (void)sharePath:(NSString *)p {
    if (![[NSFileManager defaultManager] fileExistsAtPath:p]) {
        [self append:[NSString stringWithFormat:@"没有这个文件：%@", p.lastPathComponent]];
        return;
    }
    NSURL *u = [NSURL fileURLWithPath:p];
    UIActivityViewController *vc = [[UIActivityViewController alloc]
                                    initWithActivityItems:@[u] applicationActivities:nil];
    if (vc.popoverPresentationController) {
        vc.popoverPresentationController.sourceView = self.view;
        vc.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width * 0.5,
                                                                self.view.bounds.size.height * 0.5, 1, 1);
    }
    [self presentViewController:vc animated:YES completion:nil];
}
- (void)onExportLog { [self sharePath:[self logDocPath:@"jf_run.log"]]; }
- (void)onKeyLines {
    NSString *all = [NSString stringWithContentsOfFile:[self logDocPath:@"jf_run.log"]
                                              encoding:NSUTF8StringEncoding error:NULL];
    if (!all.length) { [self append:@"jf_run.log 是空的"]; return; }
    NSArray *marks = @[ @"[面]", @"[位图]", @"[宿主]", @"[E]", @"[RC]", @"[UI]", @"HUD",
                        @"世界", @"UWorld", @"探槽", @"相机", @"框 ", @"帧/秒", @"消息",
                        @"注销", @"换进程", @"挂上", @"试画", @"读通道", @"起爆", @"内存" ];
    NSMutableArray *keep = [NSMutableArray array];
    [all enumerateLinesUsingBlock:^(NSString *line, BOOL *stop) {
        (void)stop;
        for (NSString *m in marks) {
            if ([line rangeOfString:m].location != NSNotFound) { [keep addObject:line]; break; }
        }
    }];
    if (keep.count > 800) keep = [[keep subarrayWithRange:NSMakeRange(keep.count - 800, 800)] mutableCopy];
    NSString *out = [self logDocPath:@"jf_key.log"];
    [[keep componentsJoinedByString:@"\n"] writeToFile:out atomically:YES
                                               encoding:NSUTF8StringEncoding error:NULL];
    [self append:[NSString stringWithFormat:@"关键行：%lu 行 → jf_key.log", (unsigned long)keep.count]];
    [self sharePath:out];
}

- (void)append:(NSString *)s {
    // ★ v163：原来 append: 完全不管长度，走这条路的日志会无限涨。
    //   和 appendRaw: 合成一条路径，截断逻辑只留一份。
    [self appendRaw:s];
}

// ★ v163：超长砍头。优先从换行处砍（别留半行），再防代理对（别把 emoji 劈成两个半字符）。
- (void)trimLogBuffer {
    const NSUInteger hardMax = 50000;   // ★ v293：20万→5万，UI 重排一次的成本跟长度成正比
    const NSUInteger keep = 40000;
    if (_buf.length <= hardMax) return;
    NSUInteger cut = _buf.length - keep;
    NSRange nl = [_buf rangeOfString:@"\n" options:0 range:NSMakeRange(cut, _buf.length - cut)];
    // 只接受"砍完还剩下内容"的换行，避免正好撞上末尾那个换行把整个缓冲清空
    if (nl.location != NSNotFound && nl.location + 1 < _buf.length) cut = nl.location + 1;
    if (cut > 0 && cut < _buf.length) {
        unichar c = [_buf characterAtIndex:cut];
        if (c >= 0xDC00 && c <= 0xDFFF) cut -= 1;   // 低代理项：退一位，保住整对
    }
    if (cut > 0) [_buf deleteCharactersInRange:NSMakeRange(0, cut)];
}

#pragma mark - 后台执行

- (void)bg:(dispatch_block_t)blk {
    dispatch_async(_q, ^{ @autoreleasepool { blk(); } });
}

// ★ v163：同一条动作在串行队列里堆太多份会让人以为"卡死"（连点五下 = 起爆五遍）。
//   按按钮 selector 做互斥：跑的时候按钮置灰，再点只提示，不排队。
- (void)bgExclusive:(SEL)action block:(dispatch_block_t)blk {
    NSString *key = NSStringFromSelector(action);
    UIButton *btn = _btnBySel[key];
    @synchronized (self) {
        if (_busyKeys[key]) {
            [self append:@"⚠️ 这个动作还在跑，等它结束再点"];
            return;
        }
        _busyKeys[key] = @YES;
    }
    if (btn) btn.enabled = NO;
    __weak typeof(self) weakSelf = self;
    [self bg:^{
        @try {
            blk();
        } @catch (NSException *e) {
            // ★ v163：后台抛异常也要把按钮放回去，否则这个功能永久点不动
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakSelf append:[NSString stringWithFormat:@"❌ %@ 出错：%@",
                                  NSStringFromSelector(action), e.reason ?: e.name]];
            });
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            JFRootVC *ss = weakSelf;
            if (!ss) return;
            @synchronized (ss) { [ss->_busyKeys removeObjectForKey:key]; }
            if (btn) btn.enabled = YES;
        });
    }];
}

#pragma mark - 动作

- (void)onRun {
    // ★ v185：一键开整 → 后面全自动：挂游戏立即试一次（没挂上 10 秒一轮）→
    //   挂上立即找一次世界（没找到转后台猎手 1.5 秒一轮）→ 挂窗 → 开画。
    // ★ v229.3：**起爆自动重试**（用户要求：卡在 40% 的 boot:not-ready 必须手点 →
    //   现在后台自己重来，最多 3 轮、每轮间隔 4 秒，全程不需要点圆）。
    //   起爆成功后**自动补挂悬浮球**；球挂上才算提权成功（判定同步改了，见 refreshBootRing）。
    g_jfStopAll = 0;
    jfBootBegin();   // ★ v271：清 failed，进度条从 0 开始动
    [self bgExclusive:_cmd block:^{
        JFCore *c = [JFCore shared];
        // ★ v230.11：**起爆不成就不停重试**（用户明确要求：卡 40% 不用手点，
        //   重试到成功为止；内核写坏了就重启手机，重启后本 app 会接着自动重来）。
        //   注意：这里故意**不管 jfDsRanOnce** —— 用户认这个代价。
        // ★ v230.12：**最多 5 轮**（用户定：起爆不成最多重试 5 轮，再多就重启手机）
        for (int attempt = 1; attempt <= 5 && !g_jfStopAll; attempt++) {
            jfBootMark("boot:exploit");
            [c runAll];
            if (g_jfStopAll) return;
            if ([c ready]) {
                [self append:[NSString stringWithFormat:@"✅ 起爆成功（第 %d 次尝试）", attempt]];
                break;
            }
            // ★ v238：内存不够导致的失败**不重试** —— 再撞 4 次只是在同一条闸上重复，
            //   而且每轮都会再抱一次内存，反而更容易被系统杀掉。直接收手弹诊断。
            {
                const char *stg = jfBootStageName();
                if (stg && strstr(stg, "insufficient-memory")) {
                    jfBootMark("boot:exploit-failed");
                    [self append:@"内存不够，已停止重试（先清理内存或重启手机）"];
                    break;
                }
            }
            if (attempt >= 5) {
                jfBootMark("boot:exploit-failed");
                [self append:@"起爆 5 轮都没成 → 重启手机后再点（重启后本 app 会自动接着来）"];
                break;
            }
            jfBootMark("boot:exploit-retry");
            [self append:[NSString stringWithFormat:
                          @"起爆没成 → 4 秒后自动再来（第 %d/5 轮）", attempt + 1]];
            for (int i = 0; i < 4 && !g_jfStopAll; i++) sleep(1);
        }
        if (g_jfStopAll) return;
        // ★ v264：**5 轮都失败 → 弹框 + 提权页回到第一张图的空闲态**（用户要求）。
        //   以前卡在 90% / boot:not-ready（第三张图），必须手点圆才能重来。
        if (![c ready]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self jfBootResetToIdle];
                // ★ v238：不再甩 "exploit:abort-symbols-not-current" 这种内部阶段名，
                //   直接给「哪里坏了 + 现在该做什么」。
                NSString *why = jfBootFailReasonCN();
                UIAlertController *al = [UIAlertController
                    alertControllerWithTitle:@"起爆没成功"
                                     message:why
                              preferredStyle:UIAlertControllerStyleAlert];
                // 差内存的，直接给一颗"清理内存并重试"
                if (jfBootMemoryVerdict() == 0) {
                    [al addAction:[UIAlertAction actionWithTitle:@"清理内存并重试"
                                                           style:UIAlertActionStyleDefault
                                                         handler:^(__unused UIAlertAction *a) {
                        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                            jfBootDeepTrim();
                            dispatch_async(dispatch_get_main_queue(), ^{ [self onBootTap]; });
                        });
                    }]];
                }
                [al addAction:[UIAlertAction actionWithTitle:@"知道了"
                                                        style:UIAlertActionStyleCancel
                                                      handler:nil]];
                [self presentViewController:al animated:YES completion:nil];
            });
        }
        // 起爆成功、但球还没被 SpringBoard 收下 → 后台继续补挂（不阻塞 UI、不需要点）
        // ★ v230.7：**撤销"提权后自动补挂"这条** —— 每多一条注册路径，SB 就多一次被建一半的机会。
        //   起爆流程 runAll 里已经有且只有一次注册；补挂交给用户点球。
        jfBootMark([c ready] ? "boot:ready" : "boot:exploit-failed");
        [self startAutoAttach];
    }];
}

// ═══════════════════════════════════════════════════════════════
//  v185：全自动流水线（只在后台线程跑，同时只允许一份）
//  为什么不再有「只挂游戏 / 只找世界」：用户要的是点一次就完事。
//  ① 挂游戏：立即一次 → 没挂上每 10 秒一次，直到挂上或「全部停止」
//  ② 找世界：挂上立即一次 → 没找到 startWorldHunt（它自己 1.5 秒一轮）
//  ③ 挂窗 + 起绘制：都到位就做，失败也只打日志，不挡后续重试
// ═══════════════════════════════════════════════════════════════
- (void)startAutoAttach {
    @synchronized (self) {
        if (_autoAttachOn) return;
        _autoAttachOn = YES;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        JFRootVC *ss = weakSelf;
        JFCore *c = [JFCore shared];
        @try {
            if (g_jfStopAll) return;

            // ★ v189：KRW 没起来就根本没法挂游戏 —— 别每 10 秒空喊一次「跳过：KRW 没起来」。
            if (![c ready]) {
                // ★ v229.3：**不再弹"重启手机"让用户手点**。后台自己再起爆 3 轮，
                //   每轮间隔 4 秒；真不行才提示重启（内核态脏了才真需要）。
                // ★ v230.6：这里以前我加了"自动再起爆 3 轮" —— 一样会写坏内核 → 注销。
                //   现在只提示，不自动重来（重来必须重启手机后手动点）。
                jfBootMark("boot:not-ready");
                [ss append:@"⛔ KRW 没起来（起爆没成功）：重启手机后再点「一键开整」（同一次开机不能重复起爆）"];
                return;
            }

            // ① 挂游戏
            if (![c attachedNow]) {
                jfBootMark("boot:attach");
                [ss append:@"自动挂游戏：立即试一次…"];
                [c stepAttach];
            }
            int tries = 0;
            while (!g_jfStopAll && ![c attachedNow]) {
                for (int i = 0; i < 10 && !g_jfStopAll; i++) sleep(1);
                if (g_jfStopAll || [c attachedNow]) break;
                [ss append:[NSString stringWithFormat:@"自动挂游戏：还没挂上，10 秒后重试（第 %d 次）", ++tries]];
                [c stepAttach];
            }
            if (g_jfStopAll) return;
            if (![c attachedNow]) {
                [ss append:@"⚠️ 一直没挂上：先确认起爆成功过、并且 CodeV 已经开着"];
                return;
            }

            // ② 找世界（挂上立即一次）
            if (![c uworldAddr]) {
                [ss append:@"已挂上 → 立即找一次世界…"];
                [c stepLocate];
                if (g_jfStopAll) return;
                if (![c uworldAddr]) {
                    [ss append:@"这一轮没找到 → 后台自动找已开（找到会自动挂窗开画）"];
                    [c startWorldHunt];
                }
            }

            // ③ 挂窗 + 起画（★ v197：功能全关时只准备通道，绝不建窗）
            // ★ v213.1：宿主/位图模式不建 SB 视图
            if (![[JFESP shared] hostActive] && ![[JFESP shared] imgMode]) {
                if (![c stepSpringBoardHUD]) {
                    [ss append:@"⚠️ SpringBoard 通道没通：绘制出不来就看「试画红条」的日志"];
                }
            } else {
                [ss append:@"绘制宿主：本进程窗口（不建 SB 视图）"];
            }
            if (![[JFESP shared] drawWanted]) {
                [ss append:@"✅ 读通道+世界都好了；功能全关 + 悬浮球没开 → 先不建窗"];
                [ss append:@"   这一步只要日志里没有「[UI] 建 HUD 窗口」、也没有注销，就说明 v1.97 生效了。"];
                [ss append:@"   现在打开任意一个开关（比如只开「方框」），会自动开始画。"];
                [ss startSBWatch];     // 只记 SB pid 心跳，一个视图都不建
                return;
            }
            if (![[JFESP shared] running]) {
                [[JFESP shared] start];
                [ss append:[NSString stringWithFormat:
                        @"绘制已就绪 · %.0f FPS · 挂游戏/找世界都在后台自动重试",
                        [[JFESP shared] fps]]];
            }
        } @finally {
            if (ss) { @synchronized (ss) { ss->_autoAttachOn = NO; } }
        }
    });
}

// ── v149：画面调整 ───────────────────────────────────────────────
- (void)onRotate { [self bg:^{ [[JFESP shared] cycleRotation]; }]; }
- (void)onWidth  { [self bg:^{ [[JFESP shared] cycleBoxWidth]; }]; }
- (void)onReload { [self bg:^{ [[JFESP shared] reloadViews]; }]; }

// ★ v316：续时 —— 用本次运行的卡密静默重验一次，刷新到期时间
- (void)onShowCardInput {
    [JFw3p showRenew];      // 复用"输入卡密"弹窗
}

- (void)onRenewCard {
    // 只负责弹卡密窗。面板上的到期时间不在这里改：
    // 续时成功 → 授权层回调 onAuthorized → 整个面板重建，到期时间自然刷新；
    // 取消/失败 → 什么都不用回滚（之前先把文字改成"续时中…"就会永远卡在那）。
    [JFw3p showRenew];
}

// ★ v51：**点圆开始提权**（进度环由 refreshStatus 里按 [[JFCore shared] bootProgress] 画）
- (void)onBootTap {
    // ★ v238：**删掉"第二次点就永久跳过内存闸"**。
    //   以前这里 static sTaps >= 2 就 jfGateForceAllow()，之后本次运行里**每一次**起爆
    //   都不再检查内存 —— 内存薄的时候等于把内核往过界写，表现就是"点提权 → 手机重启"。
    //   现在只有内存真的够才自动放行；不够时由弹窗里那颗「强制试一次」显式授权（一次有效）。
    // ★ v317：陷阱 —— 判定被 patch 过（状态签名不符 / 代码段被改）时，
    //   提权圆照样显示，但这里一点就走内核级重启。
    if (jfTrapOnBootTap()) return;   // ★ v319：强档直接触发；软档先静默降级
    // ★ v303：二次闸门 —— 没激活/没偏移就弹卡密，绝不放行
    if (!jfCardReadyForBoot()) {
        [JFw3p show];
        return;
    }
    JFCore *c = [JFCore shared];
    UILabel *st = (UILabel *)[self.view viewWithTag:8802];
    UILabel *hint = (UILabel *)[self.view viewWithTag:8804];
    if ([c ready] && !jfHostFullyRegistered()) {
        // ★ v229.3：起爆好了但 SpringBoard 还没收下球 → 立刻补挂，秒回，不要求重来
        [[JFESP shared] kickRegisterWhenSBReady:@"点圆补挂" timeout:12.0];
        if (hint) {
            hint.text = @"起爆好了，正在补挂悬浮球…";
            hint.textColor = [UIColor colorWithWhite:0.62 alpha:1];
        }
        return;
    }
    if ([c ready]) {
        // 已提权且球已挂上：点圆 = 打开悬浮球（秒开）
        [[JFESP shared] setBallEnabled:YES];
        UISwitch *sw2 = (UISwitch *)[self.view viewWithTag:8805];
        if (sw2) sw2.on = YES;
        if (st) st.text = @"100%";
        return;
    }
    if (!jfBootMemOK()) {
        // ★ v67：内存不够 → 弹提示框
        // ★ v238：告诉他差多少、有哪三条真能解决的路，并把「清理内存」做成按钮。
        if (hint) {
            hint.text = [NSString stringWithFormat:@"内存不够 · 可用 %d / 需要 %d MB",
                         (int)jfSelfAvailMBValue(), (int)jfBootNeedAvailMB()];
            hint.textColor = [UIColor colorWithRed:1 green:0.45 blue:0.45 alpha:1];
        }
        NSString *msg = [NSString stringWithFormat:
            @"现在可用 %.0f MB，这一版起爆要 %.0f MB。\n\n"
             "① 把后台 app 全部划掉\n"
             "② 点「清理内存并重试」\n"
             "③ 还不够就重启手机，开机后只开本 app 直接点提权",
            jfSelfAvailMBValue(), jfBootNeedAvailMB()];
        UIAlertController *al = [UIAlertController alertControllerWithTitle:@"内存不够"
                                                                  message:msg
                                                           preferredStyle:UIAlertControllerStyleAlert];
        [al addAction:[UIAlertAction actionWithTitle:@"清理内存并重试"
                                               style:UIAlertActionStyleDefault
                                             handler:^(__unused UIAlertAction *a) {
            if (hint) { hint.text = @"正在清理内存…"; hint.textColor = [UIColor colorWithWhite:0.7 alpha:1]; }
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                BOOL ok2 = jfBootDeepTrim();
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (ok2) { [self onBootTap]; }
                    else if (hint) {
                        hint.text = @"清理完还是不够，重启手机后再来";
                        hint.textColor = [UIColor colorWithRed:1 green:0.45 blue:0.45 alpha:1];
                    }
                });
            });
        }]];
        [al addAction:[UIAlertAction actionWithTitle:@"强制试一次"
                                               style:UIAlertActionStyleDestructive
                                             handler:^(__unused UIAlertAction *a) {
            jfGateForceAllow();
            [self onBootTap];
        }]];
        [al addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:al animated:YES completion:nil];
        return;
    }
    if (hint) hint.text = @"";
    UIProgressView *pv2 = (UIProgressView *)[self.view viewWithTag:8803];
    UILabel *pl2 = (UILabel *)[self.view viewWithTag:8802];
    if (pv2) pv2.hidden = NO;
    if (pl2) pl2.hidden = NO;
    [self onRun];          // 真起爆（后台线程）
    [self startBootProgressTimer];
}

// ★ v238：一键清理内存 —— 不重启、不动起爆状态、不动偏移/授权。
//   做的事见 JFCore jfBootDeepTrim：还 malloc zone 空闲页 → 放掉可重建的绘制缓存 →
//   逼内核回收文件缓存 → 再还一次。清完直接告诉他"从多少涨到多少"。
- (void)onTrimMemory {
    UILabel *hint = (UILabel *)[self.view viewWithTag:8804];
    UIButton *btn  = (UIButton *)[self.view viewWithTag:8826];
    if (btn) btn.enabled = NO;
    if (hint) { hint.text = @"正在清理内存…"; hint.textColor = [UIColor colorWithWhite:0.7 alpha:1]; }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        double before = jfSelfAvailMBValue();
        BOOL ok = jfBootDeepTrim();
        double after = jfSelfAvailMBValue();
        dispatch_async(dispatch_get_main_queue(), ^{
            if (btn) btn.enabled = YES;
            UILabel *mem = (UILabel *)[self.view viewWithTag:8825];
            if (mem) {
                mem.text = [NSString stringWithFormat:@"可用 %.0f MB · 需要 %.0f MB · 本进程 %.0f MB",
                            after, jfBootNeedAvailMB(), jfSelfFootMBValue()];
                mem.textColor = ok ? [UIColor colorWithWhite:0.55 alpha:1]
                                   : [UIColor colorWithRed:1 green:0.45 blue:0.45 alpha:1];
            }
            if (hint) {
                hint.text = ok
                    ? [NSString stringWithFormat:@"清理完成：%.0f → %.0f MB，可以点提权了", before, after]
                    : [NSString stringWithFormat:@"清理完还是不够（%.0f → %.0f MB）· 建议重启手机", before, after];
                hint.textColor = ok ? [UIColor colorWithRed:0.40 green:0.85 blue:0.60 alpha:1]
                                    : [UIColor colorWithRed:1 green:0.45 blue:0.45 alpha:1];
            }
        });
    });
}

// ★ v51：**提权进度环**（0→100%，到 100% 就等于悬浮球挂载成功）
- (void)startBootProgressTimer {
    if (_bootTimer) return;
    __weak typeof(self) weakSelf = self;
    _bootTimer = [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *t){
        __strong typeof(weakSelf) self2 = weakSelf;
        if (!self2) { [t invalidate]; return; }
        [self2 refreshBootRing];
    }];
}

// ★ v264：把提权页重置回"第一张图"的空闲圆：
//   停进度定时器、隐藏进度条/百分比/阶段、圆环归 0、圈内只显示「提权」。
- (void)jfBootResetToIdle {
    jfBootResetStage();
    [_bootTimer invalidate]; _bootTimer = nil;
    UIProgressView *pv = (UIProgressView *)[self.view viewWithTag:8803];
    UILabel *pl = (UILabel *)[self.view viewWithTag:8802];
    UILabel *hint = (UILabel *)[self.view viewWithTag:8804];
    if (pv) { pv.progress = 0; pv.hidden = YES; }
    if (pl) { pl.text = @"0%"; pl.hidden = YES; }
    if (hint) { hint.text = @""; hint.hidden = YES; }
    UIButton *cta = (UIButton *)[self.view viewWithTag:8801];
    if (cta) {
        [cta setTitle:@"提权" forState:UIControlStateNormal];
        cta.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
        cta.backgroundColor = [UIColor colorWithRed:0x3D/255.0 green:0x7B/255.0 blue:0xF7/255.0 alpha:1.0];
    }
    UILabel *stat = (UILabel *)[self.view viewWithTag:8821];
    if (stat) { stat.text = @"未启动"; stat.textColor = [UIColor colorWithWhite:1.0 alpha:0.55]; }
    UIView *dt = [self.view viewWithTag:8820];
    if (dt) dt.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.28];
}

- (void)refreshBootRing {
    // ★ v67：**卡住检测** —— 阶段名 20 秒没变且没 ready，就在提示行写"卡在 X，可点圆重试"
    static NSString *sLastStage = nil;
    static double sStageT = 0;
    {
        const char *st0 = jfBootStageName();
        NSString *cur = st0 ? ([NSString stringWithUTF8String:st0] ?: @"") : @"";
        double now2 = CFAbsoluteTimeGetCurrent();
        if (!sLastStage || ![sLastStage isEqualToString:cur]) {
            sLastStage = cur;
            sStageT = now2;
        }
    }
    double p = jfBootProgress();
    // ★ v238：内存体检 1 秒一次就够（sysctl + NSUserDefaults 别 10Hz 打，主线程会抖）
    static double sMemT = 0, sAvailMB = 0, sNeedMB = 0, sFootMB = 0;
    static int    sMemVerdict = 2;
    if (CFAbsoluteTimeGetCurrent() - sMemT > 1.0) {
        sMemT = CFAbsoluteTimeGetCurrent();
        sMemVerdict = jfBootMemoryVerdict();
        sAvailMB = jfSelfAvailMBValue();
        sNeedMB  = jfBootNeedAvailMB();
        sFootMB  = jfSelfFootMBValue();
    }
    // ★ v229.3：**挂上悬浮球才算提权成功**（用户定的规矩）。
    //   ready 只代表内核通道起来；球没被 SpringBoard 收下，开球就不是"秒开"。
    BOOL ok = [[JFCore shared] ready] && jfHostFullyRegistered();
    if (ok) p = 1.0;
    UIProgressView *pv = (UIProgressView *)[self.view viewWithTag:8803];
    UILabel *pl = (UILabel *)[self.view viewWithTag:8802];
    UILabel *hint = (UILabel *)[self.view viewWithTag:8804];
    if (pv) pv.progress = (float)MIN(1.0, MAX(0.0, p));
    if (pl) pl.text = [NSString stringWithFormat:@"%.0f%%", p * 100.0];
    // ★ v65：百分比下面直接显示**当前阶段名**（卡住时一眼看到卡在哪一步）
    // ★ v238：分支顺序重排 —— 以前「内存不够」排在 "st 有值" 后面，永远走不到，
    //   用户看到的是 runall:gated-insufficient-memory 这种英文，以为提权失败了。
    if (hint) {
        if (ok) {
            hint.text = @"";
        } else if (sMemVerdict == 0) {
            hint.text = [NSString stringWithFormat:@"内存不够 · 可用 %d / 需要 %d MB",
                         (int)sAvailMB, (int)sNeedMB];
            hint.textColor = [UIColor colorWithRed:1 green:0.42 blue:0.42 alpha:1];
        } else if (sStageT > 0 && (CFAbsoluteTimeGetCurrent() - sStageT) > 20.0) {
            hint.text = [NSString stringWithFormat:@"卡在「%s」· 点提权重试",
                         jfBootStageCN(jfBootStageName())];
            hint.textColor = [UIColor colorWithRed:1 green:0.75 blue:0.35 alpha:1];
        } else {
            const char *st = jfBootStageName();
            if (st && st[0]) {
                hint.text = [NSString stringWithUTF8String:jfBootStageCN(st)];
                hint.textColor = [UIColor colorWithWhite:0.66 alpha:1];
            } else {
                hint.text = @"";
            }
        }
    }
    // ★ v238：内存体检行（实时）—— 让用户直接看到"还差多少"，不用再猜
    {
        UILabel *mem = (UILabel *)[self.view viewWithTag:8825];
        if (mem && !ok) {
            mem.text = [NSString stringWithFormat:@"可用 %.0f MB · 需要 %.0f MB · 本进程 %.0f MB",
                        sAvailMB, sNeedMB, sFootMB];
            mem.textColor = (sMemVerdict == 0) ? [UIColor colorWithRed:1 green:0.45 blue:0.45 alpha:1]
                                    : [UIColor colorWithWhite:0.55 alpha:1];
        }
    }
    {
        UIButton *cta = (UIButton *)[self.view viewWithTag:8801];
        UILabel *stat = (UILabel *)[self.view viewWithTag:8821];
        UIView *dt = [self.view viewWithTag:8820];
        if (ok) {
            if (cta) {
                [cta setTitle:@"提权成功" forState:UIControlStateNormal];
                cta.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
                cta.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
                cta.layer.shadowOpacity = 0.0;   // v238：成功后收掉蓝色发光，别抢状态
            }
            if (stat) { stat.text = @"内核已就绪"; stat.textColor = [UIColor colorWithRed:0.35 green:0.85 blue:0.55 alpha:1.0]; }
            if (dt) dt.backgroundColor = [UIColor colorWithRed:0.35 green:0.85 blue:0.55 alpha:1.0];
        } else {
            if (cta) {
                [cta setTitle:(p > 0.01 ? @"启动中…" : @"提权") forState:UIControlStateNormal];
                cta.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
                cta.backgroundColor = [UIColor colorWithRed:0x3D/255.0 green:0x7B/255.0 blue:0xF7/255.0 alpha:1.0];
                cta.layer.shadowOpacity = 0.42;  // v238：启动中/待机时保留发光
            }
            if (stat) {
                stat.text = (p > 0.01) ? @"启动中" : @"未启动";
                stat.textColor = [UIColor colorWithWhite:1.0 alpha:0.55];
            }
            if (dt) dt.backgroundColor = [UIColor colorWithRed:0x3D/255.0 green:0x7B/255.0 blue:0xF7/255.0 alpha:1.0];
        }
    }
    UIView *row = [self.view viewWithTag:8810];
    UIButton *stop = (UIButton *)[self.view viewWithTag:8811];
    if (row) row.hidden = !ok;
    if (stop) stop.hidden = !ok;
    if (ok) {
        // ★ v54：成功后**进度条自动消失**，只剩圆（已挂载）
        if (pv) pv.hidden = YES;
        if (pl) pl.hidden = YES;
        [_bootTimer invalidate]; _bootTimer = nil;
        static BOOL sAlerted = NO;
        if (!sAlerted) {
            sAlerted = YES;
            __weak typeof(self) ws = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                __strong typeof(ws) ss = ws;
                if (!ss) return;
                UIAlertController *al = [UIAlertController alertControllerWithTitle:@"提权成功"
                                                                          message:@""
                                                                   preferredStyle:UIAlertControllerStyleAlert];
                [al addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
                [ss presentViewController:al animated:YES completion:nil];
            });
        }
    }
}

- (void)onReset {
    // ★ v66：**全部停止要真的全停**（用户要求）：
    //   ① 悬浮球也关掉（以前只停绘制，球还挂着）
    //   ② 停止标记立刻复位，之后重新点提权/开悬浮球还能正常用（不然一直"获取不到世界"）
    [[JFESP shared] setBallEnabled:NO];
    {
        UISwitch *sw2 = (UISwitch *)[self.view viewWithTag:8805];
        if (sw2) sw2.on = NO;
    }
    g_jfStopAll = 1;
    // ★ v156：「全部停止」现在是真的全停 + 收尾，点完就可以安全划掉本 app
    // ★ v163：停"后台找世界"只置标志，留在主线程为了立刻生效；
    //   耗时的收尾 + 落盘放到串行队列里（原来在主线程同时改 core 状态，和 runAll 抢）。
    [[JFCore shared] stopWorldHunt];
    __weak typeof(self) weakSelf = self;
    [self bgExclusive:_cmd block:^{
        JFCore *core = [JFCore shared];
        [core shutdownClean];
        core.forcedUWorld = 0;
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"jf.last.uworld"];
        dispatch_async(dispatch_get_main_queue(), ^{
            // ★ v66：**收尾完把状态复位** —— 用户："全部停止后进游戏还是获取不到世界"。
            //   原因：g_jfStopAll 一直为 1、_autoAttachOn 也一直为 YES，
            //   于是再点提权/开球时流水线直接 return，永远不会再去挂游戏/找世界。
            g_jfStopAll = 0;
            JFRootVC *ss2 = weakSelf;
            if (ss2) { @synchronized (ss2) { ss2->_autoAttachOn = NO; } }
            [weakSelf append:@"已全部停止并收尾（悬浮球已关）；再点提权即可重新开始"];
        });
    }];
}

// ★ v200：触摸注入自检 —— 走 SpringBoard 的 HID，不碰游戏进程。
//   用途：回答"到底能不能合成触摸"。日志里会逐个打符号解出没解出、事件创建成没成功。
- (void)onTouchProbe {
    [self bg:^{ @autoreleasepool { [[JFESP shared] touchProbe]; } }];
}

// ★ v200：一键开 FOV 圈（只开这个，然后看屏上有没有一个圆）
- (void)onQuickFov {
    [self bg:^{ @autoreleasepool {
        JFESP *e = [JFESP shared];
        e.fovCircle = !e.fovCircle;
        if (_swFovCircle) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self->_swFovCircle setOn:e.fovCircle animated:YES];
            });
        }
        [self ensureDrawRunning];
        [self append:[NSString stringWithFormat:@"瞄准圈：%@（应该以准心为圆心出现一个白圈）",
                      e.fovCircle ? @"开" : @"关"]];
    } }];
}

// ★ v200：一键开触摸点
- (void)onQuickTouch {
    [self bg:^{ @autoreleasepool {
        JFESP *e = [JFESP shared];
        e.showTouchPt = !e.showTouchPt;
        if (_swTouchPt) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self->_swTouchPt setOn:e.showTouchPt animated:YES];
            });
        }
        [self ensureDrawRunning];
        [self append:[NSString stringWithFormat:@"触摸点：%@（没按手指时画在屏幕正中）",
                      e.showTouchPt ? @"开" : @"关"]];
    } }];
}

// ★ v200：画圈自检 —— 一次性把"能不能画圆"验掉（不依赖相机/玩家/自瞄）
- (void)onCircleCheck {
    [self bg:^{ @autoreleasepool {
        JFESP *e = [JFESP shared];
        e.fovCircle = YES;
        [self ensureDrawRunning];
        [self append:@"画圈自检：已打开 FOV 圈（只依赖画布尺寸，不依赖相机/玩家）——"];
        [self append:@"   圆出来了 = 远程 CAShapeLayer 通路正常；没出来 = 图层/路径那条路有问题，把日志发我"];
    } }];
}

- (void)onTrialDraw {
    [self bgExclusive:_cmd block:^{ [[JFESP shared] trialDraw]; }];
}

- (void)onCheck {
    [self bgExclusive:_cmd block:^{ [[JFCore shared] selfCheckAgainstCamera]; }];
}

- (void)onClear {
    _buf = [NSMutableString string];
    _log.text = @"";
}

- (void)onRefresh {
    [self bg:^{ [[JFCore shared] dumpPlayers]; }];
}

- (void)onArmor {
    JFESP *e = [JFESP shared];
    e.showArmor = !e.showArmor;
    [self append:[NSString stringWithFormat:@"护甲条 %@（每槽视图 %d 个）",
                  e.showArmor ? @"开" : @"关", 2 + (e.showArmor ? 1 : 0)]];
}

- (void)onName {
    JFESP *e = [JFESP shared];
    e.showName = !e.showName;
    [self append:[NSString stringWithFormat:@"名字 %@（每槽视图 %d 个）",
                  e.showName ? @"开" : @"关",
                  2 + (e.showArmor ? 1 : 0) + (e.showName ? 1 : 0)]];
}

- (void)onDist {
    JFESP *e = [JFESP shared];
    e.showDist = !e.showDist;
    [self append:[NSString stringWithFormat:@"距离 %@（每槽视图 %d 个）",
                  e.showDist ? @"开" : @"关",
                  2 + (e.showArmor ? 1 : 0) + (e.showName ? 1 : 0) + (e.showDist ? 1 : 0)]];
}

- (void)onFps {
    // v185：档位只有 60 / 90 / 120（苹果最高 120，144 就是骗人的），默认 120。
    UIButton *fpsBtn = _fpsBtn;
    __weak typeof(self) weakSelf = self;
    [self bgExclusive:_cmd block:^{
        JFESP *e = [JFESP shared];
        [e cycleFps];
        double f = [e fps];
        dispatch_async(dispatch_get_main_queue(), ^{
            [fpsBtn setTitle:[NSString stringWithFormat:@"%.0f FPS", f]
                    forState:UIControlStateNormal];
        });
        [weakSelf append:[NSString stringWithFormat:@"绘制帧率：%.0f FPS", f]];
    }];
}

@end

// ★ v213.40：绘制心跳看门狗
//   它盯的不是"有没有帧"这么粗，而是：**该画（drawWanted）却没在跑** 或 **跑了但 5 秒没新帧**。
//   以前这两种情况都只能靠用户重开 app —— tick 线程里任何一个异常/死锁都会让它永久停住，
//   表现就是"玩着玩着就不动了，重启 app 才好"。
static void jfStartDrawWatchdog(void) {
    static dispatch_source_t t = NULL;
    if (t) return;
    t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                               dispatch_get_global_queue(0, 0));
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 3ull * NSEC_PER_SEC),
                              3ull * NSEC_PER_SEC, 500ull * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(t, ^{
        JFCore *c = [JFCore shared];
        JFESP  *e = [JFESP shared];
        if (![c ready]) return;                 // 还没起爆，不归它管
        if (![e drawWanted]) return;            // 功能全关 + 球也关：本来就该不画
        if (![e running]) {
            
            [e start];
            return;
        }
        double age = [e tickAge];
        // ★ v214.0：5 秒就 stop/start 太激进 —— 一次慢的 RemoteCall（跨进程调用超时上限 2s、
        //   连着几次断句）就能把 age 顶到 5 秒，于是 stop+start 把视图/缓存全重建一遍，
        //   玩家看到的就是"画面突然冻一下又回来"。改成 5 秒只警告，15 秒才真重启。
        static double sWarnT = 0;
        if (age > 5.0 && age <= 15.0) {
            if (CFAbsoluteTimeGetCurrent() - sWarnT > 10.0) {
                sWarnT = CFAbsoluteTimeGetCurrent();
                
            }
        } else if (age > 15.0) {
            
            [e stop];
            [e start];
        }
    });
    dispatch_resume(t);
}

@interface JFAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation JFAppDelegate
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)opts {
    // ★ v325：启动就体检安装包。致命项（bundleid/路径/权限/签名目录）→ 强档陷阱
    // 启动体检全部包在 @try 里：任何一个检查自己崩了都不该拖死整个 app
    @try {
        extern BOOL jfTrustedByCloud(void);
        if (!jfTrustedByCloud()) {
            JFBundleFlag bf = jfBundleCheck();
            if (bf & JFBundleFatalMask) jfTrapArmStrong("bundle");
        }
    } @catch (NSException *e) {
        (void)e;
    }
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.rootViewController = [JFRootVC new];
    [self.window makeKeyAndVisible];
    // ★ v213.34：窗先建好（球默认隐藏），起爆成功后由菜单开关打开
    jfBallPrepare();
    jfStartDrawWatchdog();
    jfStartCaptureGuard();          // ★ v224.1：录屏/截图检测兜底（防录屏至少不再完全失效）
    // ★ v223.2：**自动挂载驾驶** —— 用户要的"全面化"：
    //   起爆前后、游戏开不开都无所谓；游戏一起来（后台检测到 CodeV）就自动挂上并开始找世界，
    //   游戏退出就自动摘掉。球和菜单任何时候都能用。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [[JFCore shared] startAutoPilot];
    });
    return YES;
}

// ★ v213.35：前后台切换 —— 我们一进前台，游戏就退后台（世界会暂停/重建），
//   回来时把世界、缓存、窗口注册全部重来一遍，否则就是"玩一会正常/玩一会不正常"。
// ★ v224.0：**两个回调都会触发，但只跑一次**。
//   fps-cost 查出：willEnterForeground + didBecomeActive 各调一次 lifecycleForeground，
//   于是每次回前台要跑两遍"清缓存 + 重注册窗" —— 重注册在 SpringBoard 里是叠加的（永不注销），
//   合成层越叠越多，帧数就永久掉到 80 多。1 秒内去重，只跑一遍。
static CFAbsoluteTime sFgT = 0;
static void jfFgOnce(void) {
    CFAbsoluteTime tn = CFAbsoluteTimeGetCurrent();
    if (tn - sFgT < 1.0) return;
    sFgT = tn;
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        [[JFESP shared] lifecycleForeground:YES];
        jfHostForceNextFrame();      // 回前台必须重画一次（不然屏上是旧的/黑的，要等看门狗 3 秒）
    });
}

- (void)applicationWillEnterForeground:(UIApplication *)app { jfFgOnce(); }
- (void)applicationDidBecomeActive:(UIApplication *)app     { jfFgOnce(); }
@end

// ── v156：被系统/被杀之前尽量收个尾 ──────────────────────────────
// SIGKILL（多任务划掉）拦不住，但 SIGTERM/SIGINT（被系统结束）能拖几百毫秒，
// 这段时间足够把 ESP 停掉、把 SpringBoard 的远程通道还原。
static volatile int g_jfTerminate = 0;
static void jf_on_signal(int sig) { (void)sig; g_jfTerminate = 1; }

static void *jf_terminal_watchdog(void *arg) {
    (void)arg;
    for (;;) {
        if (g_jfTerminate) {
            [[JFCore shared] shutdownClean];
            _exit(0);
        }
        usleep(100 * 1000);
    }
    return NULL;
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        signal(SIGTERM, jf_on_signal);
        signal(SIGINT,  jf_on_signal);
        signal(SIGHUP,  jf_on_signal);
        signal(SIGQUIT, jf_on_signal);
        pthread_t th;
        pthread_create(&th, NULL, jf_terminal_watchdog, NULL);
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([JFAppDelegate class]));
    }
}
