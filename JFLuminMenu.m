//
//  JFLuminMenu.m  ★ v213.21
//  完全照 05_直装/阿波罗排版_源码/src/lumin_ui.inc 的排版重写（不再自己发明）
//
//  直装真身的关键数字（一个都不改）：
//    设计稿 1347×705，pk = clamp(min((W-48)/1347, (H-40)/705), 0.2, 1.55)
//    外框：白 26/255，1px，圆角 14；面板底 C(13,14,16,0.90)
//    顶栏 headerH=54：品牌名 + 2px accent 竖条 + "VALORANT" + 右侧 "Active user" + 分隔线
//    左侧导航 navW = ws.x*0.258（原版 348/1347），行高 44，选中左侧 2px accent 竖条
//    内容顶部 26px 固定标题行（底 C(13,14,16)，字 C(120,220,140)）
//    网格 gridWc = ws.x*0.401（原版 540/1347），参数栏 paramWc = cw-gridWc-14
//    LuminCell：264×58，圆角 6
//        开：fill C(30,26,20) / edge C(232,163,61) 1.6px / 字 C(240,214,170)
//        关：fill C(24,25,29) / edge C(58,61,70) 1px / 字 C(158,160,172)
//    滑条：h=82，label@+2 C(236,236,244)，desc@+19 C(110,110,129)，值右对齐@+2，
//          轨道@+46 th=12 底 C(46,48,55) 填充 C(232,163,61) 圆点 r=5 C(240,240,248)
//    按钮：fill C(26,24,20) / edge C(232,163,61) / 字 C(240,214,170)，圆角 6
//    accent = rgb(232,163,61)
//

#import "JFLuminMenu.h"
// Metal 渲染器已删除
#import "JFESP.h"
#import "JFCore.h"
#import "JFInternal.h"
#import "JFHost.h"
#import "JFCard.h"
#import "JFLicenseGate.h"

extern BOOL jfBallMenuShow(BOOL on);
@class RemoteCall;
extern BOOL jfTouchSBTapTest(RemoteCall *rcSB, CGFloat cx, CGFloat cy);

// ── LUMIN 调色板（照 ApplyLuminStyle / LuminCell 抄）────────────────
static UIColor *LC(int r, int g, int b, CGFloat a) {
    return [UIColor colorWithRed:r / 255.0 green:g / 255.0 blue:b / 255.0 alpha:a];
}
// ★ v296：**照极光注入 dylib（MWindowSwiftRiseGUI）的配色**，不用原来的金色：
//   面板 23,26,33 / 顶栏 18,20,25 / 分隔线 white 0.055 / accent 浅蓝 89,209,255
//   开关：on = accent 0.13 底 + 2px accent 左条 + accent 字；off = white 0.04 底 + white 0.08 边
// ★ v297：**Opai 配色**（极光 DensityTheme：Palette("Opai", 0x98CFFA, 0x98CFFA)）。
//   表面色照 surface(): 0.065/0.09/0.125/0.16 灰 + 5.5%(level3 12%) 的 primary。
//   primary=secondary=0x98CFFA（152,207,250）；outline=primary 0.19；次级字 white 0.70。
#define kAccent   LC(152, 207, 250, 1.0)
#define kText     LC(236, 240, 244, 1.0)
#define kTextOn   LC(152, 207, 250, 1.0)
#define kTextOff  LC(255, 255, 255, 0.70)
#define kDim      LC(150, 158, 172, 1.0)
#define kGreen    LC(152, 207, 250, 1.0)
#define kPanelBg  LC(24, 27, 32, 0.985)
#define kHeadBg   LC(30, 33, 38, 1.0)
#define kCellOn   LC(152, 207, 250, 0.13)
#define kCellOff  LC(30, 33, 38, 1.0)
#define kTrack    LC(38, 41, 47, 1.0)
#define kEdgeOn   LC(152, 207, 250, 0.19)
#define kEdgeOff  LC(255, 255, 255, 0.08)

// ★ v213.23：直装版菜单用的是内嵌 Inter Medium（font_inter.h），不是系统 SF。
//   注册一次 GraphicsFont，之后按 PS 名取。
#import <CoreText/CoreText.h>
#import "font_inter.h"
static UIFont *jfInter(CGFloat size) {
    static NSString *psName = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSData *d = [NSData dataWithBytesNoCopy:(void *)kJFInterMedium
                                         length:sizeof(kJFInterMedium) freeWhenDone:NO];
        CGDataProviderRef prov = CGDataProviderCreateWithCFData((__bridge CFDataRef)d);
        if (prov) {
            CGFontRef f = CGFontCreateWithDataProvider(prov);
            if (f) {
                CTFontManagerRegisterGraphicsFont(f, NULL);
                psName = (__bridge_transfer NSString *)CGFontCopyPostScriptName(f);
                CGFontRelease(f);
            }
            CGDataProviderRelease(prov);
        }
    });
    if (psName) {
        UIFont *u = [UIFont fontWithName:psName size:size];
        if (u) return u;
    }
    return [UIFont systemFontOfSize:size];
}

static CGFloat gPK = 0.5;      // 设计稿 → 点 的缩放
static inline CGFloat P(CGFloat v) { return v * gPK; }
static inline UIFont *FS(CGFloat design, UIFontWeight w) {
    CGFloat s = design * gPK;
    if (s < 7.0) s = 7.0;
    return jfInter(s);
}

// ══════════════════════════════════════════════════════════════════
//  开关格子（LuminCell）
// ══════════════════════════════════════════════════════════════════
@interface JFLuminCell : UIControl
@property (nonatomic, copy) void (^onToggle)(BOOL on);
@property (nonatomic, assign) BOOL on;
@end

@implementation JFLuminCell {
    UILabel *_lab;
    UIView  *_bar;   // ★ v296：极光风格：开 = 左侧 2px accent 竖条
}
- (instancetype)initWithTitle:(NSString *)title on:(BOOL)on {
    if ((self = [super initWithFrame:CGRectZero])) {
        self.layer.cornerRadius = P(6);
        _bar = [UIView new];
        _bar.backgroundColor = kAccent;
        _bar.layer.cornerRadius = P(1);
        _bar.hidden = !on;
        [self addSubview:_bar];
        _lab = [UILabel new];
        _lab.text = title;
        _lab.font = FS(26, UIFontWeightMedium);
        [self addSubview:_lab];
        [self addTarget:self action:@selector(onTap) forControlEvents:UIControlEventTouchUpInside];
        self.on = on;
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    _bar.frame = CGRectMake(P(2), P(5), P(2), self.bounds.size.height - P(10));
    _lab.frame = CGRectMake(P(16), 0, self.bounds.size.width - P(24), self.bounds.size.height);
}
- (void)onTap {
    self.on = !self.on;
    if (self.onToggle) self.onToggle(self.on);
}
- (void)setOn:(BOOL)on {
    _on = on;
    _lab.textColor = on ? kTextOn : kTextOff;
    self.backgroundColor = on ? kCellOn : kCellOff;
    self.layer.borderColor = (on ? kEdgeOn : kEdgeOff).CGColor;
    self.layer.borderWidth = on ? 1.2 : 1.0;
    if (_bar) _bar.hidden = !on;
}
@end

// ══════════════════════════════════════════════════════════════════
//  滑条（LuminSlider）
// ══════════════════════════════════════════════════════════════════
@interface JFLuminSlider : UIView
@property (nonatomic, strong) UISlider *slider;
@property (nonatomic, copy) void (^onChange)(float v);
@end

@implementation JFLuminSlider {
    UILabel *_title, *_desc, *_val, *_rangeHint;
    NSString *_fmt;
}
- (instancetype)initWithTitle:(NSString *)title desc:(NSString *)desc
                          min:(float)mn max:(float)mx value:(float)v fmt:(NSString *)fmt {
    if ((self = [super initWithFrame:CGRectZero])) {
        _fmt = [fmt copy] ?: @"%.0f";
        _title = [UILabel new];
        _title.text = title;
        _title.font = FS(26, UIFontWeightMedium);
        _title.textColor = LC(236, 240, 244, 0.86);
        [self addSubview:_title];
        if (desc.length) {
            _rangeHint = [UILabel new];
        _rangeHint.font = [UIFont monospacedDigitSystemFontOfSize:MAX(P(13), 6) weight:UIFontWeightRegular];
        _rangeHint.textColor = kDim;
        [self addSubview:_rangeHint];
        _desc = [UILabel new];
            _desc.text = desc;
            _desc.font = FS(20, UIFontWeightRegular);
            _desc.textColor = kDim;
            [self addSubview:_desc];
        }
        _val = [UILabel new];
        // ★ v213.44：数字调大（P(15) → P(24)），并且**点一下就能手输**
        _val.font = [UIFont monospacedDigitSystemFontOfSize:MAX(P(24), 11) weight:UIFontWeightBold];
        _val.textColor = kAccent;
        _val.textAlignment = NSTextAlignmentRight;
        _val.userInteractionEnabled = YES;
        _val.adjustsFontSizeToFitWidth = YES;
        _val.minimumScaleFactor = 0.6;
        [self addSubview:_val];
        // ★ 用户要求：去掉"点数字弹输入框"，只保留滑条
        _slider = [UISlider new];
        _slider.minimumValue = mn;
        _slider.maximumValue = mx;
        _slider.value = v;
        _slider.minimumTrackTintColor = kAccent;
        _slider.maximumTrackTintColor = kTrack;
        _slider.thumbTintColor = LC(240, 244, 250, 1);
        // ★ v213.44：**不再塞自定义 thumb 图**。
        //   自绘 thumb 的尺寸和 UISlider 的最小/最大轨道对不上，拉到两端时 thumb 会被裁一半、
        //   还会跟数值来回"弹" —— 这就是你说的"拉到最小/最大动画有问题"。
        //   用系统 thumb + continuous，两端自然贴合。
        _slider.continuous = YES;
        [_slider addTarget:self action:@selector(onSlide) forControlEvents:UIControlEventValueChanged];
        [self addSubview:_slider];
        [self onSlide];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    // ★ v230.48：**按顺序排，别互相压**。
    //   原来 title 高 32、desc 从 30 开始（重叠 2pt），rangeHint 52、slider 74、
    //   总高 114 —— 而行高被我改成 104，等于**滑条本身比它自己的行还高**，
    //   所以看起来"文字和滑条压在一起"。
    CGFloat w = self.bounds.size.width;
    _title.frame = CGRectMake(0, 0, w * 0.58, P(30));
    _val.frame   = CGRectMake(w * 0.60, 0, w * 0.40 - P(4), P(30));
    _desc.frame  = CGRectMake(0, P(30), w, P(20));
    _rangeHint.frame = CGRectMake(0, P(30), w, P(20));   // 和 desc 同一行（二选一显示）
    _slider.frame = CGRectMake(0, P(52), w - P(8), P(40));
}
- (void)onSlide {
    float v = _slider.value;
    if (v < _slider.minimumValue) v = _slider.minimumValue;
    if (v > _slider.maximumValue) v = _slider.maximumValue;
    if (fabsf(_slider.value - v) > 1e-4f) _slider.value = v;   // 夹紧后不会在两端抖
    _val.text = [NSString stringWithFormat:_fmt, v];
    [self refreshRangeHint];
    if (self.onChange) self.onChange(v);
}

// ★ v213.44：提示里始终显示"最小值~最大值"
- (void)refreshRangeHint {
    NSString *r = [NSString stringWithFormat:@"%@%@ ~ %@",
                   (_desc.text.length ? [@"  " stringByAppendingString:_desc.text] : @""),
                   [NSString stringWithFormat:_fmt, _slider.minimumValue],
                   [NSString stringWithFormat:_fmt, _slider.maximumValue]];
    _rangeHint.text = r;
}

// ★ v213.44：点数字 → 手输。超范围算无效（弹回去并提示）
- (void)onTapValue {
    UIViewController *vc = [UIApplication sharedApplication].keyWindow.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    if (!vc) return;
    float mn = _slider.minimumValue, mx = _slider.maximumValue;
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:_title.text
        message:[NSString stringWithFormat:@"输入 %@ ~ %@（超出范围视为无效）",
                 [NSString stringWithFormat:_fmt, mn], [NSString stringWithFormat:_fmt, mx]]
        preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.keyboardType = UIKeyboardTypeDecimalPad;
        tf.text = [NSString stringWithFormat:_fmt, self->_slider.value];
    }];
    __weak typeof(self) ws = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        __strong typeof(ws) me = ws;
        if (!me) return;
        float v = [ac.textFields.firstObject.text floatValue];
        BOOL bad = (v < mn - 1e-4f) || (v > mx + 1e-4f);
        if (bad) {
            me->_val.textColor = [UIColor colorWithRed:1 green:0.35 blue:0.35 alpha:1];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ me->_val.textColor = kText; });
            return;
        }
        me->_slider.value = v;
        [me onSlide];
    }]];
    [vc presentViewController:ac animated:YES completion:nil];
}
@end

// ══════════════════════════════════════════════════════════════════
//  主菜单
// ══════════════════════════════════════════════════════════════════
@interface JFLuminMenuView ()
@end

@implementation JFLuminMenu
@end

void jfMenuRefreshWatermark(void) {
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        UILabel *l = (UILabel *)[w viewWithTag:8901];
        if (!l) l = (UILabel *)[w.rootViewController.view viewWithTag:8901];
        if (![l isKindOfClass:[UILabel class]]) continue;
        NSString *stamp = jfCardExpiryStamp();
        l.text = [NSString stringWithFormat:@"Aurorion %@", stamp.length ? stamp : @"--"];
        l.textColor = [UIColor colorWithWhite:1 alpha:0.72];
    }
}

@implementation JFLuminMenuView {
    UIView *_panel;
    UIScrollView *_scroll;
    NSMutableArray<UIButton *> *_tabs;
    UILabel *_headLeft, *_headRight;
    UILabel     *_cardStatus;  // 激活状态
    int _tab;
    CGFloat _cy;      // 内容游标（设计单位）
    int _col;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = UIColor.clearColor;
        self.opaque = NO;
        [self relayoutForSize:frame.size];
        [self selectTab:0];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self relayoutForSize:self.bounds.size];
}

// 菜单是"竖屏窗口里的横屏面板"：面板 1347×705 旋转 90°，
// pk 按旋转后的可用空间算，和直装 pk 同一条公式。
- (void)relayoutForSize:(CGSize)sz {
    if (sz.width < 20 || sz.height < 20) return;
    // 面板旋转 90°：设计稿的"宽 1347"转到屏幕长边，"高 705"转到屏幕短边
    CGFloat longSide  = MAX(sz.height, sz.width);
    CGFloat shortSide = MIN(sz.height, sz.width);
    CGFloat pk = MIN((longSide - 40.0) / 1347.0, (shortSide - 24.0) / 705.0);
    if (pk > 1.55) pk = 1.55;
    if (pk < 0.20) pk = 0.20;
    CGFloat changed = (fabs(pk - gPK) > 0.0005) ? 1 : 0;
    gPK = pk;


    if (changed || !_panel) [self buildChromeWithSize:sz];
    else [self rebuild];
}

- (void)buildChromeWithSize:(CGSize)sz {
    for (UIView *v in self.subviews) [v removeFromSuperview];

    _panel = [[UIView alloc] initWithFrame:CGRectMake(0, 0, P(1347), P(705))];
    _panel.center = CGPointMake(sz.width * 0.5, sz.height * 0.5);
    _panel.backgroundColor = kPanelBg;
    _panel.layer.cornerRadius = 14;
    _panel.layer.cornerCurve = kCACornerCurveContinuous;
    _panel.layer.borderWidth = 1;
    _panel.layer.borderColor = LC(255, 255, 255, 26.0 / 255.0).CGColor;
    _panel.clipsToBounds = YES;
    _panel.transform = CGAffineTransformMakeRotation((CGFloat)M_PI / 2.0);

    // ★ v238：外阴影（面板自己 clipsToBounds=YES 出不来阴影，单独垫一层同尺寸的背板）
    {
        UIView *sh = [[UIView alloc] initWithFrame:_panel.frame];
        sh.center = _panel.center;
        sh.backgroundColor = [UIColor blackColor];
        sh.layer.cornerRadius = 14;
        sh.layer.cornerCurve = kCACornerCurveContinuous;
        sh.layer.shadowColor = [UIColor blackColor].CGColor;
        sh.layer.shadowOpacity = 0.55;
        sh.layer.shadowRadius = P(26);
        sh.layer.shadowOffset = CGSizeMake(0, P(10));
        sh.transform = CGAffineTransformMakeRotation((CGFloat)M_PI / 2.0);
        sh.userInteractionEnabled = NO;
        [self addSubview:sh];
    }

    [self addSubview:_panel];

    // ── 顶栏（headerH=54）──
    UILabel *brand = [[UILabel alloc] initWithFrame:CGRectMake(P(18), P(12), P(300), P(30))];
    brand.text = @"Aurorion";
    brand.font = FS(52, UIFontWeightHeavy);
    brand.textColor = LC(240, 240, 248, 1);
    [_panel addSubview:brand];

    [brand sizeToFit];
    // ★ v296：VALORANT / Active user / 中间竖条全部去掉（用户要求），顶栏只留品牌名。

    UIView *hline = [[UIView alloc] initWithFrame:CGRectMake(P(12), P(54), P(1347) - P(24), 1)];
    hline.backgroundColor = LC(255, 255, 255, 20.0 / 255.0);
    [_panel addSubview:hline];

    // ── 左侧导航（navW = 0.258）──
    CGFloat navW = P(1347) * 0.258;
    _tabs = [NSMutableArray array];
    NSArray *names = @[@"Players", @"Config"];   // ★ v51：去掉 Home(说明) / Main(自瞄) / 测试(日志)
    for (int i = 0; i < names.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        b.frame = CGRectMake(0, P(54) + P(10) + P(44) * i, navW, P(44));
        b.tag = i;
        b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        b.contentEdgeInsets = UIEdgeInsetsMake(0, P(26), 0, 0);
        b.titleLabel.font = FS(26, UIFontWeightMedium);
        [b setTitle:names[i] forState:UIControlStateNormal];
        [b addTarget:self action:@selector(onTab:) forControlEvents:UIControlEventTouchUpInside];
        [_panel addSubview:b];
        [_tabs addObject:b];

        UIView *selBg = [[UIView alloc] initWithFrame:CGRectMake(P(6), P(54) + P(10) + P(44) * i + P(4),
                                                                 navW - P(12), P(36))];
        selBg.backgroundColor = LC(152, 207, 250, 0.12);
        selBg.layer.cornerRadius = P(4);
        selBg.tag = 950 + i;
        selBg.hidden = (i != 0);
        [_panel addSubview:selBg];
        UIView *mark = [[UIView alloc] initWithFrame:CGRectMake(P(2), P(54) + P(10) + P(44) * i + P(10), P(2), P(24))];
        mark.backgroundColor = kAccent;
        mark.layer.cornerRadius = 2;
        mark.tag = 900 + i;
        mark.hidden = (i != 0);
        [_panel addSubview:mark];
    }

    UIView *vline = [[UIView alloc] initWithFrame:CGRectMake(navW, P(60), 1, P(705) - P(96))];
    vline.backgroundColor = LC(255, 255, 255, 16.0 / 255.0);
    [_panel addSubview:vline];

    // ── 内容标题行（26px，固定在滚动区外）──
    UIView *headBg = [[UIView alloc] initWithFrame:CGRectMake(navW, P(54), P(1347) - navW, P(26))];
    headBg.backgroundColor = kHeadBg;
    [_panel addSubview:headBg];
    UIView *headLine = [[UIView alloc] initWithFrame:CGRectMake(navW, P(54) + P(26), P(1347) - navW, 1)];
    headLine.backgroundColor = LC(255, 255, 255, 14.0 / 255.0);
    [_panel addSubview:headLine];

    _headLeft = [[UILabel alloc] initWithFrame:CGRectMake(navW + P(16), P(54) + P(4), P(200), P(20))];
    _headLeft.font = FS(22, UIFontWeightMedium);
    _headLeft.textColor = kGreen;
    [_panel addSubview:_headLeft];

    float gridWc = P(1347) * 0.401;
    _headRight = [[UILabel alloc] initWithFrame:CGRectMake(navW + gridWc + P(16), P(54) + P(4), P(260), P(20))];
    _headRight.font = FS(22, UIFontWeightMedium);
    _headRight.textColor = kGreen;
    [_panel addSubview:_headRight];

    // ── 滚动区 ──
    _scroll = [[UIScrollView alloc] initWithFrame:CGRectMake(navW + P(14), P(54) + P(26),
                                                            P(1347) - navW - P(22),
                                                            P(705) - P(54) - P(26) - P(36))];
    _scroll.backgroundColor = UIColor.clearColor;
    _scroll.showsVerticalScrollIndicator = YES;
    _scroll.indicatorStyle = UIScrollViewIndicatorStyleWhite;
    _scroll.alwaysBounceVertical = YES;
    [_panel addSubview:_scroll];

    // ── 底部状态行（36）──
    UILabel *foot = [[UILabel alloc] initWithFrame:CGRectMake(navW + P(16), P(705) - P(30),
                                                             P(1347) - navW - P(32), P(22))];
    foot.tag = 8901;   // ★ v306：激活后由 jfMenuRefreshWatermark() 就地刷新
    {
        // ★ v306：右下角水印统一成 "Aurorion 2026-12-01 03:20:30"（纯数字 + 横杠，不带中文）
        // ★ v314：显示到期时间
        NSString *stamp = jfCardExpiryStamp();
        foot.text = [NSString stringWithFormat:@"Aurorion %@", stamp.length ? stamp : @"--"];
        foot.textColor = LC(255, 255, 255, 0.72);
    }
    foot.font = FS(18, UIFontWeightRegular);
    foot.textAlignment = NSTextAlignmentRight;
    foot.userInteractionEnabled = NO;
    [_panel addSubview:foot];
}

- (void)onTab:(UIButton *)b {
    [self selectTab:(int)b.tag];
}

- (void)selectTab:(int)tab {
    _tab = tab;
    // ★ v50：页签只留三个（自瞄页、日志页整页删除）
    NSArray *left = @[@"功能列表", @"功能列表"];
    NSArray *right = @[@"绘制参数", @"配置参数"];
    _headLeft.text = left[tab];
    _headRight.text = right[tab];
    for (int i = 0; i < _tabs.count; i++) {
        BOOL sel = (i == tab);
        [_tabs[i] setTitleColor:(sel ? LC(236, 236, 244, 1) : LC(120, 120, 136, 1))
                       forState:UIControlStateNormal];
        UIView *mark = [_panel viewWithTag:900 + i];
        if (mark) mark.hidden = !sel;
        UIView *selBg = [_panel viewWithTag:950 + i];
        if (selBg) selBg.hidden = !sel;
    }
    [self rebuild];
    _scroll.contentOffset = CGPointZero;
}

// ── 内容排布：左网格 2 列（264×58，gap 12）+ 右参数栏 ──────────────
- (void)clearContent {
    for (UIView *v in _scroll.subviews) [v removeFromSuperview];
    CGFloat cw = P(1347) - P(1347) * 0.258 - P(26);
    _cy = 8;
    _col = 0;
    (void)cw;
}

- (CGFloat)gridW { return P(1347) * 0.401; }
- (CGFloat)paramX { return [self gridW] + P(16); }
- (CGFloat)paramW {
    CGFloat cw = P(1347) - P(1347) * 0.258 - P(26);
    return cw - [self gridW] - P(14) - P(6);
}

- (JFLuminCell *)cell:(NSString *)title on:(BOOL)on set:(void (^)(BOOL))set {
    CGFloat cellW = ([self gridW] - P(12)) * 0.5;
    CGFloat cellH = P(58);
    JFLuminCell *c = [[JFLuminCell alloc] initWithTitle:title on:on];
    c.frame = CGRectMake(_col * (cellW + P(12)), _cy, cellW, cellH);
    c.onToggle = set;
    [_scroll addSubview:c];
    _col++;
    if (_col >= 2) { _col = 0; _cy += cellH + P(12); }
    return c;
}
- (void)breakRow {
    if (_col != 0) { _col = 0; _cy += P(58) + P(12); }
}

- (JFLuminSlider *)slider:(NSString *)title desc:(NSString *)desc
                      min:(float)mn max:(float)mx value:(float)v fmt:(NSString *)fmt
                        set:(void (^)(float))set y:(CGFloat *)y {
    JFLuminSlider *s = [[JFLuminSlider alloc] initWithTitle:title desc:desc min:mn max:mx value:v fmt:fmt];
    // ★ v230.48：内部现在只占 92pt（title30 + desc20 + slider40），行高 100 / 间距 104
    s.frame = CGRectMake([self paramX], *y, [self paramW], P(96));
    s.onChange = set;
    [_scroll addSubview:s];
    *y += P(104);
    return s;
}

- (void)button:(NSString *)title action:(SEL)sel y:(CGFloat *)y {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.frame = CGRectMake([self paramX], *y, [self paramW], P(36));
    b.backgroundColor = LC(152, 207, 250, 0.13);
    b.layer.cornerRadius = P(6);
    b.layer.borderWidth = 1;
    b.layer.borderColor = LC(152, 207, 250, 0.38).CGColor;
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:kAccent forState:UIControlStateNormal];
    b.titleLabel.font = FS(24, UIFontWeightMedium);
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    [_scroll addSubview:b];
    *y += P(36) + P(8);
}

- (void)rebuild {
    if (!_scroll) return;
    [self clearContent];
    JFESP *e = [JFESP shared];
    CGFloat py = 8;   // 参数栏从标题行下就开始

    if (_tab == 0) {           // Players —— 绘制
        [self cell:@"血量"   on:e.showHp      set:^(BOOL v){ e.showHp = v; [e start]; }];
        [self cell:@"骨骼"   on:[e showBone]  set:^(BOOL v){ if ([e showBone] != v) [e toggleBone]; [e start]; }];
        [self cell:@"距离"   on:e.showDist    set:^(BOOL v){ e.showDist = v; [e start]; }];
        [self cell:@"射线"   on:e.showLine    set:^(BOOL v){ e.showLine = v; [e start]; }];
        [self cell:@"方框"   on:e.showBox     set:^(BOOL v){ e.showBox = v; [e start]; }];
        [self cell:@"角色名" on:e.showName    set:^(BOOL v){ e.showName = v; [e start]; }];
        [self cell:@"手持武器" on:e.showWeapon set:^(BOOL v){ e.showWeapon = v; [e start]; }];
        [self cell:@"英雄角色名" on:e.showHero set:^(BOOL v){ e.showHero = v; [e start]; }];
        [self cell:@"准星提示" on:e.showAimHint set:^(BOOL v){ e.showAimHint = v; }];
        [self cell:@"护甲"   on:e.showArmor   set:^(BOOL v){ e.showArmor = v; [e start]; }];
        [self cell:@"预警"   on:e.showWarn    set:^(BOOL v){ e.showWarn = v; [e start]; }];

        // ★ v230.35：**去掉箭头那一档**（用户要求）。只剩：
        //   滑条 1 = 样式1（原卡片+细橙甲线，内部 _style=1）
        //   滑条 2 = 样式2（血环+护甲环，内部 _style=2）
        [self slider:@"绘制样式" desc:@"" min:1 max:2
               value:(float)(e.style == 2 ? 2 : 1) fmt:@"样式%.0f"
                 set:^(float v){ e.style = (v >= 1.5f) ? 2 : 1; [e start]; } y:&py];
        // ★ 绘制距离 / 预警范围 已移除（默认全图）
        [self slider:@"预警大小" desc:@"" min:0.3f max:2.0f value:e.warnScale fmt:@"%.2f"
                 set:^(float v){ e.warnScale = v; } y:&py];
        [self slider:@"绘制大小" desc:@"" min:0.6f max:1.0f value:e.drawScale fmt:@"%.2f"
                 set:^(float v){ e.drawScale = v; } y:&py];

    } else if (_tab == 99) {   // ★ v50：自瞄页整页删除（保留分支骨架，永不进入）
        [self cell:@"（自瞄已移除）" on:NO set:^(BOOL v){}];
        [self cell:@"" on:NO set:^(BOOL v){}];

        [self cell:@"自瞄开关" on:e.aimEnabled    set:^(BOOL v){ e.aimEnabled = v; [e start]; }];
        [self cell:@"追锁目标" on:e.aimLock       set:^(BOOL v){ e.aimLock = v; }];
        [self cell:@"掩体判断" on:e.aimMask       set:^(BOOL v){ e.aimMask = v; }];
        [self cell:@"最近距离" on:e.aimSelNear    set:^(BOOL v){ e.aimSelNear = v; }];
        [self cell:@"最低血量" on:e.aimSelHP      set:^(BOOL v){ e.aimSelHP = v; }];
        [self cell:@"开火自瞄" on:e.aimFireMode   set:^(BOOL v){ e.aimFireMode = v; }];
        [self cell:@"开镜自瞄" on:e.aimScopeMode  set:^(BOOL v){ e.aimScopeMode = v; }];
        [self cell:@"一直自瞄" on:e.aimAlwaysMode set:^(BOOL v){ e.aimAlwaysMode = v; }];
        // ★ v214.0：**「写视角」整项删掉**。
        //   跨进程改 Pawn/PC 上的 ViewRotation 有两个必然后果：
        //     ① ACE 视角一致性校验（服务端）→ 封号；
        //     ② 我们扫出来的"候选"有可能是指针字段，写 0.8° 就是把指针改坏 →
        //        游戏 worker 线程 PAC 校验失败当场 EXC_BAD_ACCESS（CodeV-…-200511.ips 就是这份）。
        //   自瞄只走 SB 侧的 HID 合成触摸（游戏内存一个字节都不写）。
        [self cell:@"FOV圈"    on:e.fovCircle     set:^(BOOL v){ e.fovCircle = v; [e start]; }];
        [self cell:@"触摸点"   on:e.showTouchPt   set:^(BOOL v){ e.showTouchPt = v; [e start]; }];

        [self slider:@"瞄准部位" desc:@"0 头 / 1 胸 / 2 腹 / 3 随机" min:0 max:3
               value:(float)e.aimPart fmt:@"%.0f"
                 set:^(float v){ e.aimPart = (int)(v + 0.5f); } y:&py];
        [self slider:@"自瞄平滑" desc:@"越大越慢越稳" min:1 max:30 value:e.aimSmooth fmt:@"%.0f"
                 set:^(float v){ e.aimSmooth = v; } y:&py];
        [self slider:@"自瞄范围" desc:@"" min:10 max:360 value:[e aimFovValue] fmt:@"%.0f"
                 set:^(float v){ [e setAimFovValue:v]; } y:&py];
        [self slider:@"爆头率 %" desc:@"" min:0 max:100 value:e.aimHeadChance fmt:@"%.0f"
                 set:^(float v){ e.aimHeadChance = v; } y:&py];
        [self slider:@"偏差率 %" desc:@"" min:0 max:60 value:e.aimDev fmt:@"%.0f"
                 set:^(float v){ e.aimDev = v; } y:&py];
        [self slider:@"变速幅度 %" desc:@"" min:0 max:80 value:e.aimRand fmt:@"%.0f"
                 set:^(float v){ e.aimRand = v; } y:&py];
        [self slider:@"触摸点大小" desc:@"" min:0.5f max:3.0f value:e.touchSize fmt:@"%.2f"
                 set:^(float v){ e.touchSize = v; } y:&py];

    } else if (_tab == 1) {    // Config
        // ★ v315：公告区（热更新：服务端改 /notice.json 即可，不用发版）
        {
            CGFloat fw3 = [self paramW];
            NSString *nt = jfCardNoticeText();
            UILabel *th = [[UILabel alloc] initWithFrame:CGRectMake([self paramX], py, fw3, P(24))];
            th.text = jfCardNoticeTitle();
            th.font = FS(18, UIFontWeightSemibold);
            th.textColor = kAccent;
            [_scroll addSubview:th];
            py += P(26);

            NSString *body = nt.length ? nt : @"加载中…";
            UIFont *bf = FS(16, UIFontWeightRegular);
            CGSize bs = [body boundingRectWithSize:CGSizeMake(fw3 - P(16), CGFLOAT_MAX)
                                          options:NSStringDrawingUsesLineFragmentOrigin
                                       attributes:@{ NSFontAttributeName: bf }
                                          context:nil].size;
            CGFloat bh = MAX(P(28), bs.height + P(14));
            UILabel *bd = [[UILabel alloc] initWithFrame:CGRectMake([self paramX], py, fw3, bh)];
            bd.numberOfLines = 0;
            bd.font = bf;
            bd.text = body;
            bd.textColor = kText;
            bd.backgroundColor = kCellOff;
            bd.layer.cornerRadius = P(6);
            bd.layer.masksToBounds = YES;
            bd.userInteractionEnabled = NO;
            [_scroll addSubview:bd];
            py += bh + P(12);

            // 每次进 Config 拉一次（全局 60 秒节流，拉到了再 rebuild 一次）
            static CFAbsoluteTime sNoticeT = 0;
            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            CGFloat wait = nt.length ? 60.0 : 10.0;   // 还没有内容就 10 秒后重试
            if (now - sNoticeT > wait) {
                sNoticeT = now;
                __weak typeof(self) ws = self;
                jfCardFetchNotice(^(NSString *t) {
                    if (t.length && ![t isEqualToString:nt]) [ws rebuild];
                });
            }
        }
        // ★ v306：卡密输入/激活按钮已移除（启动弹窗一次性完成激活）。
        //   这里只保留一行状态，方便确认到期时间。
        // ★ v325 开发者版（-DJF_DEV_NOAUTH）：卡密状态行整块不显示
#ifndef JF_DEV_NOAUTH
        {
            CGFloat fw2 = [self paramW];
            UILabel *st = [[UILabel alloc] initWithFrame:CGRectMake([self paramX], py, fw2, P(40))];
            st.font = FS(18, UIFontWeightRegular);
            st.numberOfLines = 2;
            if (jfCardActivated()) {
                st.text = [NSString stringWithFormat:@"已激活 · 到期 %@", jfCardExpiryCN()];
                st.textColor = kAccent;
            } else {
                st.text = @"未激活";
                st.textColor = kTextOff;
            }
            [_scroll addSubview:st];
            _cardStatus = st;
            // ★ v308：长按这行 → 重置本地激活（想换卡/重测时用，界面不放输入框）
            st.userInteractionEnabled = YES;
            UILongPressGestureRecognizer *lp =
                [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onResetCard:)];
            lp.minimumPressDuration = 1.0;
            [st addGestureRecognizer:lp];
            py += P(48);
        }
#endif
        // ★ v214.6：配置保存/读回（用户要的"下次打开游戏还能继续用"）
        [self button:@"保存配置" action:@selector(onSaveCfg) y:&py];
        [self button:@"加载配置" action:@selector(onLoadCfg) y:&py];
        // ★ 用户要求：去掉「游戏真后台」（开它会注销 SpringBoard）
        [self cell:@"防录屏"   on:e.antiRecord set:^(BOOL v){ e.antiRecord = v; }];
        // ★ v223.8：陀螺仪那一路对 CodeV 无效（它只读 CMMotionManager，不读 IOHID），
        //   菜单上标注清楚，避免再点进去把桌面搞注销
        // ★ v295：绘制帧率固定 60，滑条已去掉

    }

    // ★ v228.4：**参数栏（右列滑条）的高度也要算进 contentSize**。
    //   以前 `cell:`（左列网格）推进的是 `_cy`，而 `slider:`（右列参数）推进的是局部 `py`，
    //   两者互不相干；contentSize 只按 `_cy` 算 → 右列"绘制大小/绘制距离"这些滑条
    //   明明超出可视区，却**滑不下去**（滚到底就停住了）。
    //   修法：取两者最大值。
    if (py + P(24) > _cy) _cy = py + P(24);

    CGFloat total = MAX(_cy + P(20), _scroll.bounds.size.height + 1);
    _scroll.contentSize = CGSizeMake(_scroll.bounds.size.width, total);
}

- (void)showTab:(int)tab { [self selectTab:tab]; }

- (CGRect)jfPanelRect { return _panel ? _panel.frame : CGRectZero; }

// ★ v213.23：菜单窗口是全屏的（为了放下旋转后的面板），但**只在面板范围吃触摸**。
//   不这样做的话，球在菜单下面永远点不到 —— 全屏 rootView 会把整屏触摸都吞掉。
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (!_panel) return [super hitTest:point withEvent:event];   // 面板还没建好别把整块菜单废掉
    CGPoint p = [_panel convertPoint:point fromView:self];
    if (!CGRectContainsPoint(_panel.bounds, p)) return nil;
    return [super hitTest:point withEvent:event];
}

// ★ v308：长按"已激活 · 到期 …" → 重置本地激活状态 → 重新弹卡密窗
- (void)onResetCard:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"重置激活"
        message:@"清掉本机保存的卡密凭证，重新弹出卡密窗（服务端绑定不会解除）"
        preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) ws = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"重置" style:UIAlertActionStyleDestructive
                                       handler:^(UIAlertAction *a) {
        jfCardDeactivate();
        [JFw3p show];
        [ws rebuild];
    }]];
    UIViewController *vc = [self jfTopViewController];
    [vc presentViewController:ac animated:YES completion:nil];
}

- (UIViewController *)jfTopViewController {
    UIViewController *vc = self.window.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc ?: [UIApplication sharedApplication].keyWindow.rootViewController;
}

- (void)onSaveCfg {
    [[JFESP shared] saveConfig];
    [self rebuild];
}

- (void)onLoadCfg {
    [[JFESP shared] loadConfig];
    [self rebuild];
}

- (void)onClose { jfBallMenuShow(NO); }

- (void)cycleStyle {
    JFESP *e = [JFESP shared];
    e.style = (e.style == 2) ? 1 : 2;   // ★ 只有卡片/血环两档
    
    [self rebuild];
}
- (void)cycleDiagMenu { [[JFESP shared] cycleDiagMode]; [self rebuild]; }
// ★ v219.9：验收自检（结果进"日志"页，截图即可）
- (void)runAcceptanceMenu { [[JFCore shared] runAcceptanceCheck]; [self rebuild]; }
// ★ v220.0：导出反馈包（Documents/jf_feedback_*.txt）
- (void)exportFeedbackMenu { [[JFCore shared] exportFeedbackBundle]; [self rebuild]; }

- (void)scopeCal1 { [[JFESP shared] scopeCalStep:1]; }
- (void)touchProbeHID {
    JFCore *core = [JFCore shared];
    id rcSB = [core rcSpringBoard];
    if (!rcSB) {  return; }
    CGSize scr = [UIScreen mainScreen].bounds.size;
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        BOOL ok = jfTouchSBTapTest((RemoteCall *)rcSB, scr.width * 0.5 * 3.0, scr.height * 0.5 * 3.0);
    });
}

- (void)cycleFps  { [[JFESP shared] cycleFps]; [self rebuild]; }
- (void)flip180   { [[JFESP shared] cycleRotation]; [self rebuild]; }
- (void)reloadAll { [[JFESP shared] reloadViews]; [self rebuild]; }

- (void)refresh { [self rebuild]; }

@end
