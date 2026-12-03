//
//  JFw3p.m  ★ v303
//  卡密弹窗实现（暗色卡片；调用 JFCard 的 C 接口，不自己再写一遍协议）
//

#import "JFLicenseGate.h"
#import <objc/message.h>
#import "JFCard.h"
#import "JFSecure.h"

static UIWindow *gGateWindow = nil;
static UIWindow *gPrevKeyWindow = nil;
static UIViewController *gGateCard = nil;

static UIColor *jfColorHex(uint32_t v, CGFloat a) {
    return [UIColor colorWithRed:((v >> 16) & 0xFF) / 255.0
                           green:((v >> 8) & 0xFF) / 255.0
                            blue:(v & 0xFF) / 255.0
                           alpha:a];
}

@interface JFw3q : UIViewController <UITextFieldDelegate>
@end



@implementation JFw3q {
    UIView *_card;
    UILabel *_title;
    UILabel *_subtitle;
    UITextField *_field;
    UIButton *_activate;
    UILabel *_status;
    UIActivityIndicatorView *_spinner;
    BOOL _busy;
    BOOL _renewMode;
    CGFloat _kbHeight;
}

#pragma mark - 生命周期

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.025 alpha:1.0];   // 完全不透：不露后面面板
    {
        CAGradientLayer *g = [CAGradientLayer layer];
        g.frame = self.view.bounds;
        g.colors = @[(id)[UIColor colorWithWhite:0.14 alpha:1.0].CGColor,
                     (id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor];
        g.startPoint = CGPointMake(0.5, 0.0);
        g.endPoint   = CGPointMake(0.5, 0.42);
        g.name = @"jfGrad";
        [self.view.layer insertSublayer:g atIndex:0];
    }

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
                                   initWithTarget:self action:@selector(onBackgroundTap:)];
    tap.cancelsTouchesInView = NO;
    [self.view addGestureRecognizer:tap];

    _card = [UIView new];
    _card.backgroundColor = [UIColor colorWithWhite:0.070 alpha:0.98];   // 实心面板，不用模糊材质
    _card.layer.cornerRadius = 20;
    _card.layer.cornerCurve = kCACornerCurveContinuous;
    _card.layer.borderWidth = 0.5;
    _card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.09].CGColor;
    _card.layer.shadowColor = [UIColor blackColor].CGColor;
    _card.layer.shadowOpacity = 0.35;
    _card.layer.shadowRadius = 28;
    _card.layer.shadowOffset = CGSizeMake(0, 14);
    [self.view addSubview:_card];

    _title = [UILabel new];
    _title.attributedText = [[NSAttributedString alloc] initWithString:@"Aurorion"
        attributes:@{ NSFontAttributeName: [UIFont systemFontOfSize:20 weight:UIFontWeightSemibold],
                      NSForegroundColorAttributeName: jfColorHex(0xF2F6FF, 1.0),
                      NSKernAttributeName: @(-0.4) }];
    _title.textAlignment = NSTextAlignmentLeft;
    [_card addSubview:_title];

    _subtitle = [UILabel new];
    _subtitle.attributedText = [[NSAttributedString alloc] initWithString:@"输入卡密以激活本机授权"
        attributes:@{ NSFontAttributeName: [UIFont systemFontOfSize:13 weight:UIFontWeightRegular],
                      NSForegroundColorAttributeName: [UIColor colorWithWhite:1.0 alpha:0.45] }];
    _subtitle.textAlignment = NSTextAlignmentLeft;
    [_card addSubview:_subtitle];

    _field = [UITextField new];
    _field.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    _field.textColor = jfColorHex(0xF2F6FF, 1.0);
    _field.font = [UIFont monospacedSystemFontOfSize:17 weight:UIFontWeightMedium];
    _field.tintColor = jfColorHex(0x4D8DFF, 1.0);
    _field.layer.cornerRadius = 12;
    _field.layer.cornerCurve = kCACornerCurveContinuous;
    _field.layer.borderWidth = 1;
    _field.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.07].CGColor;
    _field.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 14, 48)];
    _field.leftViewMode = UITextFieldViewModeAlways;
    _field.leftViewMode = UITextFieldViewModeAlways;
    _field.clearButtonMode = UITextFieldViewModeWhileEditing;
    _field.autocapitalizationType = UITextAutocapitalizationTypeAllCharacters;
    _field.autocorrectionType = UITextAutocorrectionTypeNo;
    _field.spellCheckingType = UITextSpellCheckingTypeNo;
    _field.attributedPlaceholder = [[NSAttributedString alloc]
        initWithString:@"请输入卡密"
            attributes:@{ NSForegroundColorAttributeName: [UIColor colorWithWhite:1.0 alpha:0.32],
                          NSFontAttributeName: [UIFont systemFontOfSize:15 weight:UIFontWeightMedium] }];
    _field.returnKeyType = UIReturnKeyGo;
    _field.delegate = self;
    [_card addSubview:_field];

    _activate = [UIButton buttonWithType:UIButtonTypeSystem];
    [_activate setTitle:@"激活" forState:UIControlStateNormal];
    [_activate setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _activate.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    _activate.backgroundColor = jfColorHex(0x3D7BF7, 1.0);
    _activate.layer.cornerRadius = 12;
    _activate.layer.cornerCurve = kCACornerCurveContinuous;
    [_activate addTarget:self action:@selector(onButtonDown) forControlEvents:UIControlEventTouchDown];
    [_activate addTarget:self action:@selector(onButtonUp)
       forControlEvents:UIControlEventTouchUpInside|UIControlEventTouchUpOutside|UIControlEventTouchCancel];
    [_activate addTarget:self action:@selector(onActivate) forControlEvents:UIControlEventTouchUpInside];
    [_card addSubview:_activate];

    UIButton *cancel = [UIButton buttonWithType:UIButtonTypeSystem];
    cancel.tag = 9005;
    [cancel setTitle:@"取消" forState:UIControlStateNormal];
    [cancel setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.45] forState:UIControlStateNormal];
    cancel.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    cancel.hidden = YES;
    [cancel addTarget:self action:@selector(onCancelRenew) forControlEvents:UIControlEventTouchUpInside];
    [_card addSubview:cancel];

    _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _spinner.hidden = YES;          // 用户要求：不要那个转圈
    _spinner.color = [UIColor whiteColor];
    _spinner.hidesWhenStopped = YES;
    [_card addSubview:_spinner];

    _status = [UILabel new];
    _status.text = @"";
    _status.textColor = jfColorHex(0x8A93A3, 1.0);
    _status.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    _status.numberOfLines = 0;
    _status.textAlignment = NSTextAlignmentLeft;
    [_card addSubview:_status];

    // 进来先探一下网：没网直接告诉用户，但输入框/按钮仍然可用（恢复网络点一下就重试）
    [self setStatus:@"正在连接授权服务器…" color:jfColorHex(0x8A93A3, 1.0)];
    jfCardCheckNetwork(^(BOOL ok) {
        [self setStatus:ok ? @"" : @"网络异常，检查网络后点激活重试"
                color:ok ? jfColorHex(0x8A93A3, 1.0) : jfColorHex(0xFF6B6B, 1.0)];
    });

    // 环境体检（调试器/Frida/注入）：命中就直接禁掉激活
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        JFRisk r = [[JFu7c shared] scan];
        dispatch_async(dispatch_get_main_queue(), ^{ [self applyRisk:r]; });
    });

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onKeyboard:)
                                                 name:UIKeyboardWillChangeFrameNotification
                                               object:nil];

    // ★ v326：进来 30 秒还没激活成功 → 直接退出（不提示、不留日志）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!jfCardActivated()) {
            [self.view endEditing:YES];
            exit(0);
        }
    });
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

#pragma mark - 布局

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    static BOOL played = NO;
    if (played) return;
    played = YES;
    _card.transform = CGAffineTransformMakeScale(0.94, 0.94);
    _card.alpha = 0.0;
    [UIView animateWithDuration:0.42 delay:0.02 usingSpringWithDamping:0.86
          initialSpringVelocity:0.2 options:UIViewAnimationOptionCurveEaseOut
                     animations:^{
        self->_card.transform = CGAffineTransformIdentity;
        self->_card.alpha = 1.0;
    } completion:nil];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    for (CALayer *l in self.view.layer.sublayers) {
        if ([l.name isEqualToString:@"jfGrad"]) { l.frame = self.view.bounds; break; }
    }
    CGFloat W = self.view.bounds.size.width, H = self.view.bounds.size.height;
    CGFloat cw = MIN(W - 48, 420);
    CGFloat pad = 20, y = 0;
    CGFloat fieldH = 46, btnH = 50;

    CGFloat padX = 24;
    _title.frame = CGRectMake(padX, pad + 4, cw - padX * 2, 26); y = pad + 4 + 26 + 2;
    _subtitle.frame = CGRectMake(padX, y, cw - padX * 2, 18); y += 18 + 22;
    _field.frame = CGRectMake(padX, y, cw - padX * 2, fieldH); y += fieldH + 20;
    _activate.frame = CGRectMake(padX, y, cw - padX * 2, btnH); y += btnH + 12;
    _spinner.frame = CGRectMake(cw / 2 - 10, y + 2, 20, 20);

    BOOL hasStatus = _status.text.length > 0;
    _status.hidden = !hasStatus;
    if (hasStatus) {
        _status.frame = CGRectMake(padX, y + 2, cw - padX * 2, 32);
        y += 34 + 8;
    }

    CGFloat ch = y + pad;
    CGFloat cy = (H - ch) / 2 - _kbHeight * 0.32;
    if (cy < 60) cy = 60;
    _card.frame = CGRectMake((W - cw) / 2, cy, cw, ch);
}

- (void)onKeyboard:(NSNotification *)n {
    CGRect end = [n.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    CGFloat screenH = [UIScreen mainScreen].bounds.size.height;
    _kbHeight = end.origin.y >= screenH ? 0 : screenH - end.origin.y;
    [UIView animateWithDuration:0.22 animations:^{
        [self.view setNeedsLayout];
        [self.view layoutIfNeeded];
    }];
}

- (void)onButtonDown {
    // 按下立刻给反馈（不等抬起）
    [UIView animateWithDuration:0.12 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        self->_activate.transform = CGAffineTransformMakeScale(0.97, 0.97);
        self->_activate.alpha = 0.92;
    } completion:nil];
    UIImpactFeedbackGenerator *g = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [g impactOccurred];
}

- (void)onButtonUp {
    [UIView animateWithDuration:0.22 delay:0 usingSpringWithDamping:0.75 initialSpringVelocity:0.4
                         options:UIViewAnimationOptionCurveEaseOut animations:^{
        self->_activate.transform = CGAffineTransformIdentity;
        self->_activate.alpha = 1.0;
    } completion:nil];
}

- (void)onCancelRenew {
    [self.view endEditing:YES];
    [JFw3p hideGate];
}

- (void)onBackgroundTap:(UITapGestureRecognizer *)g {
    // 点按钮/输入框以外的地方（含卡片空白处）都收键盘；点按钮本身不处理，避免"要点两次"
    UIView *v = [g view];
    CGPoint p = [g locationInView:v];
    UIView *hit = [v hitTest:p withEvent:nil];
    if (hit == _field || [hit isDescendantOfView:_field]) return;
    if (hit == _activate || [hit isDescendantOfView:_activate]) return;

    CGPoint pv = [g locationInView:self.view];
    BOOL outsideCard = !CGRectContainsPoint(_card.frame, pv);
    UIButton *cb = (UIButton *)[_card viewWithTag:9005];
    BOOL cancelShown = (cb && !cb.hidden);
    if (outsideCard && (_renewMode || cancelShown)) {
        [self.view endEditing:YES];
        [JFw3p hideGate];     // 续时窗口：点外面直接关掉
        return;
    }
    [self.view endEditing:YES];
}

#pragma mark - 状态

- (void)setStatus:(NSString *)text color:(UIColor *)c {
    _status.text = text ?: @"";
    _status.textColor = c;
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
}

- (void)applyRisk:(JFRisk)r {
    if ((r & JFRiskHostileMask) == 0) return;
    [self setStatus:[NSString stringWithFormat:@"环境异常（%@），禁止激活",
                     [[JFu7c shared] r0x3:r]]
              color:jfColorHex(0xFF6B6B, 1.0)];
    _activate.enabled = NO;
    _activate.backgroundColor = jfColorHex(0x33383F, 1.0);
}

#pragma mark - 激活

- (void)textFieldDidBeginEditing:(UITextField *)tf {
    [UIView animateWithDuration:0.18 animations:^{
        tf.layer.borderColor = jfColorHex(0x4D8DFF, 0.75).CGColor;
        tf.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    }];
}

- (void)textFieldDidEndEditing:(UITextField *)tf {
    [UIView animateWithDuration:0.25 animations:^{
        tf.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.07].CGColor;
        tf.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    }];
}

- (BOOL)textFieldShouldReturn:(UITextField *)tf {
    [self onActivate];
    return YES;
}

- (void)applyRenewMode:(BOOL)on {
    _renewMode = on;
    // 续时模式：标题改成"卡密续时"，输入框清空等新卡
    _subtitle.text = on ? @"卡密续时" : @"卡密授权";
    [_activate setTitle:(on ? @"续时" : @"激活") forState:UIControlStateNormal];
    _field.text = @"";
    [_field becomeFirstResponder];
    UIButton *cancel = (UIButton *)[_card viewWithTag:9005];
    cancel.hidden = !on;
    if (on) [self setStatus:@"请输入新卡密" color:jfColorHex(0x8A93A3, 1.0)];
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
}

- (void)onActivate {
    if (_busy) return;
    [self.view endEditing:YES];
    NSString *card = [_field.text stringByTrimmingCharactersInSet:
                      [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!card.length) {
        [self setStatus:@"请输入卡密" color:jfColorHex(0xFF6B6B, 1.0)];
        return;
    }

    // ★ 续时模式：输入当前正在用的那张卡 → 直接提示"此卡已使用"
    if (_renewMode) {
        NSString *cur = jfCardCurrentCode();
        if (cur.length && [[cur uppercaseString] isEqualToString:[card uppercaseString]]) {
            [self setStatus:@"此卡已使用，请输入新卡密" color:jfColorHex(0xFF6B6B, 1.0)];
            return;
        }
    }

    _busy = YES;
    _activate.enabled = NO;
    /* 不转圈：只显示文字状态 */
    [self setStatus:(_renewMode ? @"正在续时…" : @"正在激活…") color:jfColorHex(0x8A93A3, 1.0)];

    __weak typeof(self) ws = self;
    jfCardActivate(card, ^(BOOL ok, NSString *msg) {
        __strong typeof(ws) ss = ws;
        if (!ss) return;
        ss->_busy = NO;
        ss->_activate.enabled = YES;
        [ss->_spinner stopAnimating];
        if (ok) {
            UINotificationFeedbackGenerator *fb = [UINotificationFeedbackGenerator new];
            [fb notificationOccurred:UINotificationFeedbackTypeSuccess];
            [ss setStatus:[NSString stringWithFormat:@"激活成功 · 到期 %@", jfCardExpiryCN()]
                    color:jfColorHex(0x49D07A, 1.0)];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.3 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [JFw3p hideGate];
                void (^cb)(void) = [JFw3p onAuthorized];
                if (cb) cb();
            });
        } else {
            // ★ 关键：失败/参数无效**不收窗**，红字留着，改完卡密直接再点一次
            UINotificationFeedbackGenerator *fb = [UINotificationFeedbackGenerator new];
            [fb notificationOccurred:UINotificationFeedbackTypeError];
            [ss setStatus:[NSString stringWithFormat:@"激活失败：%@", msg ?: @"未知错误"]
                    color:jfColorHex(0xFF6B6B, 1.0)];
        }
    });
}

@end

#pragma mark - 对外

static void (^gOnAuthorized)(void) = nil;
static BOOL gRenewMode = NO;

void jfLicenseGateShow(void) { [JFw3p show]; }

@implementation JFw3p

+ (void)setOnAuthorized:(void (^)(void))blk { gOnAuthorized = [blk copy]; }
+ (void (^)(void))onAuthorized { return gOnAuthorized; }

+ (void)installInWindow:(UIWindow *)window {
    if (!gPrevKeyWindow) gPrevKeyWindow = window;
    [[JFu7c shared] g0x1];          // 反调试/反 Frida 最早装，封 PT_DENY_ATTACH
    if (jfCardActivated()) {
        jfCardRefreshIfNeeded();
        return;
    }
    // ★ v327：安装包/代码被改过 → 不弹卡密窗，直接让他看到「提权」（点下去才触发）
    // 只要没激活就弹卡密（不再用"疑似被改"来抑制弹窗 —— 越狱机上误判代价太大）
    // 破解者把 jfCardActivated patch 成 YES 的时候，自然会跳过弹窗去点提权 → 那里才是陷阱
    [self show];
}

+ (void)showRenew {
    gRenewMode = YES;
    [self show];
}

+ (void)show {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gGateWindow) {
            UIWindow *w = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
            w.windowLevel = UIWindowLevelAlert + 100;
            w.backgroundColor = [UIColor clearColor];
            gGateCard = [JFw3q new];
            w.rootViewController = gGateCard;
            gGateWindow = w;
        }
        [gGateCard loadViewIfNeeded];      // 先建视图，否则文案改不上
        if (gGateCard && [gGateCard respondsToSelector:NSSelectorFromString(@"applyRenewMode:")]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(gGateCard,
                NSSelectorFromString(@"applyRenewMode:"), gRenewMode);
        }
        gRenewMode = NO;
        gGateWindow.hidden = NO;
        [gGateWindow makeKeyAndVisible];
    });
}

+ (void)hideGate {
    dispatch_async(dispatch_get_main_queue(), ^{
        gGateWindow.hidden = YES;
        [gPrevKeyWindow makeKeyWindow];
    });
}

+ (BOOL)a0xa { return jfCardActivated(); }

@end
