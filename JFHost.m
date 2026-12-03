//
//  JFHost.m  ★ v213.29 —— 两扇窗：绘制窗（不吃触摸）+ 贴着球/面板的小交互窗
//
//  ── 为什么不是"一个全屏交互窗"（v213.27/28 踩的坑）──────────────────
//  我们是**别的进程**把 CAContext 注册给 SB。全屏交互窗一旦可见，
//  窗口服务器就把整屏触摸都派给这个窗；我们的 hitTest 返回 nil 只是"没人接"，
//  跨进程不会回落到游戏 → 游戏内、游戏外全点不了（用户实测）。
//  直装 tgpa_wrapper.mm 能做"一根树"，是因为它就在游戏进程里：
//  它的 hitTest 返回 nil，触摸回落的还是同一个进程里的游戏窗口。
//
//  ── 所以拆成两扇，但**球和菜单仍然是一根树** ─────────────────────
//
//    A 绘制窗 JFDrawWindow     全屏 874x402，_ignoresHitTest=YES、hitTest=nil
//       └ g_esp                ESP 画布（旋转），userInteractionEnabled=NO
//         → 只有一个 CAContext，只画，从不参与命中测试
//
//    B 交互窗 JFTouchWindow    **贴着** 球/面板的矩形（跟着球走）
//       └ g_touchHost
//          ├ g_menu           JFLuminMenuView（bounds 仍是整屏，frame 用负偏移塞进小窗）
//          └ g_ballLayer      874x402 游戏坐标，和 g_esp 同一个旋转
//             └ g_ball        最后 addSubview → 永远在菜单上面
//
//  "两个窗口抢层级"的问题从根上没了：A 根本不参加命中测试，B 里球压在菜单上面
//  由 addSubview 顺序决定（本进程说了算）。屏幕上除了球/面板那一小块，触摸全归游戏。
//
//  ── 球的外观照直装 JFBallView ───────────────────────────────────
//    cornerRadius=width/2、borderWidth=1、borderColor=white 0.25、bg=white 0.06
//    图片 = UIImageView + ScaleAspectFill + clipsToBounds
//  三指照直装 JFGesture：3 指 2 击、cancelsTouchesInView=NO、delaysTouches*=NO
//

#import "JFHost.h"
#import "JFImg.h"
#import "JFCore.h"
#import "JFESP.h"
#import "JFLuminMenu.h"

#import <objc/runtime.h>
#import <objc/message.h>
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>
#include <stdio.h>
#include <pthread.h>
#include <math.h>

// ─────────────────────────────────────────────────────────────────────
//  显示列表（ESP 每帧写，主线程 drawRect 画）
// ─────────────────────────────────────────────────────────────────────
#import "JFHostPrim.h"   // ★ v213.49：图元结构抽出来，Metal 渲染器共用
// Metal 渲染器已删除（本机不可用）

// A 只画不碰：1e7（老绘制窗那一档，实测能显示）
// ★ v223.7：**直接把 layer 设成 secure**。
//   只靠 `-_isSecure` / `-_shouldCreateContextAsSecure` 两个 window 方法，在 iOS 18 上
//   对"远程合成到 SpringBoard 的 CAContext"不一定生效（jf_run 20 实测：开关打开照样被录到）。
//   截图/录屏最终看的是 **layer** 的 secure 标记，所以这里 KVC 直接设一遍。
//   失败就静默（不同系统版本属性名不同，崩了不值）。
// ★ v224.1：**CALayer 上根本没有 secure 属性**（secure19/secure18 用 otool 把
//   iOS 18.6 的 QuartzCore 类表 dump 出来核实的：`CAContext→secure/setSecure:`、
//   `CALayer→securityMode`，没有 `CALayer.secure`）。我们之前那两行 KVC 全部抛
//   NSUndefinedKeyException 然后被自己的 @catch 吞掉 —— 一行都没生效，纯自我安慰。
//   正确的逐层标记是 `securityMode`（渲染键 security_mode，免 entitlement）。
static void jfSetSecurityModeChain(UIView *v) {
    UIView *cur = v; int depth = 0;
    while (cur && depth++ < 12) {
        @try {
            CALayer *l = cur.layer;
            if (l) {
                @try { [l setValue:@(1) forKey:@"securityMode"]; }
                @catch (__unused NSException *e) {
                    @try { [l setValue:@(1) forKey:@"security_mode"]; }
                    @catch (__unused NSException *e2) {}
                }
            }
        } @catch (__unused NSException *e) {}
        if ([cur isKindOfClass:[UIWindow class]]) break;
        cur = cur.superview;
    }
}

static void jfSecureLayerOf(UIView *v) {
    jfSetSecurityModeChain(v);
}

#define kJFDrawLevel  10000000.0
// B 是交互窗：10000002（老菜单窗那一档，实测既显示又收触摸）
#define kJFTouchLevel 10000002.0

// ★ v213.35：双缓冲改成**指针交换**。
//   以前每帧 `g_front = g_back` 是拷整个 1024 项结构体（poly 64 点后 ≈600KB），
//   一帧拷两次（提交 + 主线程再拷一次），drawRect 里还要在栈上再拷一份 ——
//   60 帧就是每秒 100MB+ 的 memcpy，主线程被这个吃掉了。
static JFHostList      g_bufA, g_bufB;
static JFHostList     *g_backP  = &g_bufA;   // ESP 线程写
static JFHostList     *g_frontP = &g_bufB;   // 主线程画
static volatile int    g_wr = 0, g_rd = 0;
static volatile int    g_drop = 0;           // 这一帧丢了多少图元（超上限）
static pthread_mutex_t g_lk = PTHREAD_MUTEX_INITIALIZER;
static volatile int    g_pending = 0;
static int             g_jfEmptyCommits = 0;   // v228.92：连续空提交计数
static volatile double g_pendSince = 0;   // v214.3: 上一次把帧交给主线程的时刻
static volatile unsigned g_drawCount = 0;
static volatile unsigned g_postCount = 0;   // ★ v214.0：真正投出去多少帧（看门狗要用它，不能用 drawCount）
// ★ v214.4：**CAContext 是不是 secure** —— 默认 NO，照 Core-SET / DarkSpeed。
//   和平逆向/recon/Host_Recon.m:18 写得明明白白：
//       - (BOOL)_shouldCreateContextAsSecure  { return NO;  }
//   我们一直返回 YES，那是"受保护内容"的合成路径（只有防录屏需要），
//   渲染服务器得按 secure 面处理 —— 全屏叠层里最容易被忽略的一块固定开销。
//   现在：默认 NO（快），只有用户真开「防录屏」才置 YES（下次建窗生效）。
// ★ v223.6：**默认就 secure**（照 TrollSpeed/DarkSpeed 的参考实现：
//   `-_shouldCreateContextAsSecure { return YES; }` 是恒 YES 的）。
//   以前我们默认 NO，于是"防录屏"打开时 context 早就用非 secure 建好了 —— 再改开关也没用，
//   因为 CAContext 的 secure 是**创建时**决定的。这就是"防录屏功能没用"的真正原因。
//   代价：默认截图/录屏里画布是黑的（这正是防录屏的定义）。要截图就先关掉它，重开 app 生效。
static BOOL g_secureCtx = NO;   // ★ v224.0：默认关（secure 是"受保护内容"的合成路径 = 固定开销）。
                                //   防录屏开关打开时才置 YES 并重注册一次；关着的时候不该付这笔钱。
void jfHostSetSecureContext(BOOL on) { g_secureCtx = on; }
BOOL jfHostSecureContext(void) { return g_secureCtx; }
static volatile double   g_drawMs = 0;   // ★ v213.39：主线程一帧绘制耗时（EMA）
static CGRect g_canvasOfs;             // ★ v213.47：画布这一帧覆盖的区域（画的时候要平移）
static CGRect g_nextOfs;               // ESP 线程算好，主线程下帧用
// ★ v214.0：画布实际裁剪矩形（画布坐标系）。
//   v213.47 是用 `g_esp.frame = r` 来裁的 —— 但 g_esp 带 90° 旋转 transform，
//   给带 transform 的视图赋值 frame，UIKit 会按逆变换反推 bounds → 宽高被对调
//   （874×402 变 402×874），于是：右下角水印（x≈762 > 402）被裁掉、
//   FOV 圈（圆心 437,201 半径 120）只剩左边一段弧 —— 就是"半身不遂"。
//   正确做法：**只改 bounds + center，永远不碰 frame**。
static CGRect g_curRect;
static BOOL   g_curValid = NO;
static double g_lastPostT = 0;

// ─────────────────────────────────────────────────────────────────────
//  状态
// ─────────────────────────────────────────────────────────────────────
static UIWindow      *g_drawWin  = nil;   // A：只画
static UIView        *g_drawHost = nil;
static UIView        *g_esp      = nil;   // ESP 画布（旋转）

static UIWindow      *g_touchWin = nil;   // B：贴身的交互窗
static UIView        *g_touchHost = nil;
static UIView        *g_menu     = nil;   // 菜单（bounds=整屏，frame 带负偏移）
static UIView        *g_ballLayer = nil;  // 球层（874x402 游戏坐标，旋转）
static UIView        *g_ball     = nil;

static id             g_ctl  = nil;
static uint32_t       g_drawCtx = 0;
static uint32_t       g_touchCtx = 0;
static BOOL           g_ready = NO;
static BOOL           g_ballReady = NO;
static BOOL           g_reg = NO;
static BOOL           g_hostPrepared = NO;

static BOOL           g_ballEnabled = NO;
static BOOL           g_ballHidden  = NO;
static BOOL           g_menuVisible = NO;
// ★ v217.9：整层隐藏（A/B 验证"是不是叠层在吃帧"）。
//   隐藏 = 两个宿主窗 hidden=YES + 提交直接短路 → SpringBoard 不再合成我们这一层。
//   游戏帧数立刻回到 120 = 账在叠层；还是 80 = 不关我们的事（游戏自身/温度/省电）。
static BOOL           g_overlayHidden = NO;
BOOL jfHostOverlayHidden(void) { return g_overlayHidden; }

// ★ v218.7：上一帧实际提交的画布占整屏的比例（1.0 = 整屏混合）。
//   这是"叠层吃不吃帧"最直接的数字：越小越好。
static volatile int    g_mainQueued = 0;      // ★ v220.2：主线程是否已有排队块
static volatile unsigned g_postCoalesced = 0; // 因排队被合并掉的帧数（诊断用）
unsigned jfHostPostCoalesced(void) { return __atomic_load_n(&g_postCoalesced, __ATOMIC_RELAXED); }

// ★ v224.0：把"上一帧内容哈希"提到文件级，并给一个"强制下一帧重画"的入口。
//   以前 sLastHash 是函数内 static，回前台后表面可能被系统回收，而哈希还是"没变"
//   → 我们不重画 → 屏上是旧图/黑的，只能等渲染看门狗 3 秒后救。
static uint64_t g_lastHashF = 0;
void jfHostForceNextFrame(void) { g_lastHashF = 0; }

static BOOL g_hiddenWin = NO;                  // ★ v224.0：当前是否整窗隐藏（给统计行）
BOOL jfHostWindowHidden(void) { return g_hiddenWin; }
static volatile double g_lastCoverage = 0.0;   // ★ v224.0：初值 0（1.0 会让"合成 100%"变成僵尸数字）
double jfHostCoverage(void) { return g_lastCoverage; }

// ★ v219.7：合成帧率硬上限（0 = 不额外限制，按面积自动分账）。
//   菜单「静默档」用它把提交压到 15Hz —— 判断"叠层到底吃掉多少帧"最直接的一刀。
static double g_postMaxHz = 0.0;
void jfHostSetMaxPostHz(double hz) {
    g_postMaxHz = (hz > 0.5 && hz < 240.0) ? hz : 0.0;
}
static CGFloat        g_ballSide = 50.0;   // ★ 固定 50（菜单滑条已去掉）

static CGFloat g_canvasW = 874, g_canvasH = 402;
static BOOL    g_canvasSet = NO;
static int     g_rot     = 90;
static int     g_rotApplied = 90;      // 实际用在画布/球层上的角度（横屏场景 = 0）
static CGFloat g_layerW = 874, g_layerH = 402;

static void jfHostLayoutLocked(void);
static void jfUpdateTouchWindowLocked(void);
static void jfBallClampLocked(void);

CGFloat jfHostWidth(void)    { return g_canvasW; }
CGFloat jfHostHeight(void)   { return g_canvasH; }
int     jfHostRotation(void) { return g_rot; }
double  jfHostWindowLevel(void) { return kJFDrawLevel; }
double  jfTouchWindowLevel(void) { return kJFTouchLevel; }
uint32_t jfHostContextId(void) { return g_drawCtx; }
uint32_t jfBallContextId(void) { return g_touchCtx; }
BOOL    jfHostReady(void)      { return g_ready && g_drawCtx != 0 && g_esp != nil; }
BOOL    jfHostRegistered(void) { return g_reg; }
uint64_t jfHostLayer(void) { return (uint64_t)(uintptr_t)(g_esp ? g_esp.layer : nil); }
// ★ v225.8：**分别记录 A（绘制窗）和 B（球窗）的注册结果**。
//   以前的 `if (a || b) 标记成功` 是致命 bug：只要绘制窗成功、球窗失败，也标记"已注册"，
//   之后 ballRegTick 看到 jfHostRegistered()==YES 就直接早退 → **球永远没注册**。
//   用户看到的现象就是"必须开绘制功能才跨进程"（开功能那次走了另一条补注册路径，把球带上了）。
static BOOL g_regA = NO, g_regB = NO;
// ★ v225.9：语义收紧 —— `jfHostRegistered()` 现在等价于"**两扇都被 SpringBoard 收下**"。
//   旧语义是"任意一扇成功就算成功"（`if (a||b) 标记`），甚至"本地 NSInvocation 没抛异常"
//   也算成功。ballRegTick 全靠它早退，于是 A 成了 B 没成也当全部好了 → 球永远补不上。
//   另：私有 API `registerWindowWithContextID:atLevel:` 返回 void，没有回执可读，
//   所以"成功"这个判断只能来自"SB 的 RemoteCall 活着 + 调用序列走完 + SB pid 没换"，
//   必须由 remoteRegisterCtx（JFESP.m）盖章，本地路径不得参与。
void    jfHostMarkRegistered(void) { /* ★ v225.9 废弃：不再凭"调用发出去了"就算注册成功 */ }
void    jfHostMarkRegA(BOOL v) { g_regA = v; g_reg = (g_regA && g_regB); }
void    jfHostMarkRegB(BOOL v) { g_regB = v; g_reg = (g_regA && g_regB); }
BOOL    jfHostRegA(void) { return g_regA; }
BOOL    jfHostRegB(void) { return g_regB; }
// 只有两扇都注册成功才算"整体就绪"
BOOL    jfHostFullyRegistered(void) { return g_regA && g_regB; }
unsigned jfHostDrawCount(void) { return __atomic_load_n(&g_drawCount, __ATOMIC_RELAXED); }

// ─────────────────────────────────────────────────────────────────────
//  窗 A：只画。_ignoresHitTest=YES → 窗口服务器命中测试直接跳过它
// ─────────────────────────────────────────────────────────────────────
@interface JFDrawWindow : UIWindow
@end

@implementation JFDrawWindow
+ (BOOL)_isSystemWindow              { return YES; }
- (BOOL)_isWindowServerHostingManaged { return NO;  }
- (BOOL)_isSecure                     { return YES; }
- (BOOL)_shouldCreateContextAsSecure  { return g_secureCtx; }
- (BOOL)_ignoresHitTest               { return YES; }
- (BOOL)canBecomeKeyWindow           { return NO; }
- (void)makeKeyWindow                { }
- (void)becomeKeyWindow              { }
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    (void)point; (void)event;
    return nil;
}
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    (void)point; (void)event;
    return NO;
}
@end

// ─────────────────────────────────────────────────────────────────────
//  窗 B：贴身交互。只有窗口自己那一小块（球/面板）会接触摸
// ─────────────────────────────────────────────────────────────────────
@interface JFTouchWindow : UIWindow
@end

@implementation JFTouchWindow
+ (BOOL)_isSystemWindow              { return YES; }
- (BOOL)_isWindowServerHostingManaged { return NO;  }
- (BOOL)_isSecure                     { return YES; }
- (BOOL)_shouldCreateContextAsSecure  { return g_secureCtx; }
- (BOOL)canBecomeKeyWindow           { return NO; }
- (void)makeKeyWindow                { }
- (void)becomeKeyWindow              { }
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (!g_touchHost || g_touchHost.hidden) return nil;
    CGPoint p = [g_touchHost convertPoint:point fromView:self];
    return [g_touchHost hitTest:p withEvent:event];
}
@end

// 根视图：命中的是它自己（空白处）就返回 nil
@interface JFHostView : UIView
@end

@implementation JFHostView
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        self.multipleTouchEnabled = YES;
    }
    return self;
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v = [super hitTest:point withEvent:event];
    return (v == self) ? nil : v;
}
@end

// ─────────────────────────────────────────────────────────────────────
//  ESP 画布（显示列表 → drawRect），不吃触摸
// ─────────────────────────────────────────────────────────────────────
@interface JFESPView : UIView
@end

@implementation JFESPView
- (BOOL)isOpaque { return NO; }
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        // ★ v213.45：**按 1x 渲染**。
        //   默认 UITextView 的 layer.contentsScale = 屏幕 scale(3x) → 每帧要重绘并上传
        //   2622×1206 的纹理（≈12.6MB × 60 帧/秒 ≈ 760MB/s），这就是"挂着起爆软件游戏掉到 80 帧"
        //   的主因之一。改成 1x（874×402，3.5MB）后上传量只剩 1/9，字会略软但完全够看。
        self.layer.contentsScale = 1.0;
        self.clearsContextBeforeDrawing = YES;
        self.opaque = NO;
        self.backgroundColor = [UIColor clearColor];
        self.userInteractionEnabled = NO;
        self.contentMode = UIViewContentModeRedraw;
        self.multipleTouchEnabled = NO;
    }
    return self;
}

- (void)drawRect:(CGRect)rect {
    (void)rect;
    // ★ v213.35：直接读 g_frontP（整表 600KB 的栈拷贝去掉），整段绘制期间持锁。
    pthread_mutex_lock(&g_lk);
    JFHostList *snap = g_frontP;
    int sn = snap->n;
    if (sn <= 0) { pthread_mutex_unlock(&g_lk); return; }

    double tDraw0 = CFAbsoluteTimeGetCurrent();
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    // ★ v214.0：这里原来是 `if (!ctx) return;` —— 但上面刚拿了 g_lk，
    //   直接 return 就是**带着锁跑掉** → 下一帧 jfHostCommit / jfHostBegin 全部永久阻塞，
    //   表现就是"画着画着整层冻住，视角还在动"。必须先放锁。
    if (!ctx) { pthread_mutex_unlock(&g_lk); return; }
    // ★ v213.47：画布只覆盖内容外接矩形，所以要按它的原点平移（图元坐标=整屏坐标）
    CGContextTranslateCTM(ctx, -g_canvasOfs.origin.x, -g_canvasOfs.origin.y);
    __atomic_add_fetch(&g_drawCount, 1, __ATOMIC_RELAXED);
    CGContextSetShouldAntialias(ctx, true);
    CGContextSetAllowsAntialiasing(ctx, true);
    CGContextSetLineCap(ctx, kCGLineCapButt);
    CGContextSetLineJoin(ctx, kCGLineJoinMiter);

    JFImg im;
    memset(&im, 0, sizeof(im));
    im.ctx   = ctx;
    im.W     = self.bounds.size.width;
    im.H     = self.bounds.size.height;
    im.scale = 1.0f;
    im.pxW   = (int)im.W;
    im.pxH   = (int)im.H;
    im.ok    = 1;

    for (int i = 0; i < sn; i++) {
        const JFHostPrim *p = &snap->p[i];
        CGFloat a = (CGFloat)((p->col >> 24) & 0xFF) / 255.0f;
        CGFloat b = (CGFloat)((p->col >> 16) & 0xFF) / 255.0f;
        CGFloat g = (CGFloat)((p->col >>  8) & 0xFF) / 255.0f;
        CGFloat r = (CGFloat)( p->col        & 0xFF) / 255.0f;
        switch (p->type) {
            case kJFHostFill:
                CGContextSetRGBFillColor(ctx, r, g, b, a);
                CGContextFillRect(ctx, CGRectMake(p->x0, p->y0,
                                                  p->x1 - p->x0, p->y1 - p->y0));
                break;
            case kJFHostBox:
                CGContextSetRGBStrokeColor(ctx, r, g, b, a);
                CGContextSetLineWidth(ctx, p->w);
                CGContextStrokeRect(ctx, CGRectMake(p->x0, p->y0,
                                                    p->x1 - p->x0, p->y1 - p->y0));
                break;
            case kJFHostLine:
                CGContextSetRGBStrokeColor(ctx, r, g, b, a);
                CGContextSetLineWidth(ctx, p->w);
                CGContextMoveToPoint(ctx, p->x0, p->y0);
                CGContextAddLineToPoint(ctx, p->x1, p->y1);
                CGContextStrokePath(ctx);
                break;
            case kJFHostText:
                jfImgText(&im, p->text, p->x0, p->y0, p->size,
                          p->col, p->shadow, p->center ? YES : NO);
                break;
            case kJFHostPoly: {
                if (p->pn < 3) break;
                CGContextBeginPath(ctx);
                CGContextMoveToPoint(ctx, p->px[0], p->py[0]);
                for (int k = 1; k < p->pn; k++) CGContextAddLineToPoint(ctx, p->px[k], p->py[k]);
                if (p->fill != 2) CGContextClosePath(ctx);   // ★ fill==2 = 开放折线（弧/半圈）
                if (p->fill == 1) {
                    CGContextSetRGBFillColor(ctx, r, g, b, a);
                    CGContextFillPath(ctx);
                } else {
                    CGContextSetRGBStrokeColor(ctx, r, g, b, a);
                    CGContextSetLineWidth(ctx, p->w);
                    CGContextStrokePath(ctx);
                }
                break;
            }
            default: break;
        }
    }
    pthread_mutex_unlock(&g_lk);      // ★ v213.35：整段绘制都在锁里，这里放
    {
        double ms = (CFAbsoluteTimeGetCurrent() - tDraw0) * 1000.0;
        g_drawMs = g_drawMs > 0 ? (g_drawMs * 0.8 + ms * 0.2) : ms;
    }
}
@end

// ─────────────────────────────────────────────────────────────────────
//  三指双击（照直装 JFGesture）
// ─────────────────────────────────────────────────────────────────────
@interface JFEdgeTap : UITapGestureRecognizer
@end
@implementation JFEdgeTap
@end

@interface JFGesture : NSObject <UIGestureRecognizerDelegate>
+ (void)install;
+ (void)toggle;
+ (void)triple;
@end

@implementation JFGesture

static double gLastTriple = 0;

+ (void)installOnView:(UIView *)v
{
    if (!v) return;
    v.multipleTouchEnabled = YES;
    for (UIGestureRecognizer *g in v.gestureRecognizers)
        if ([g isKindOfClass:JFEdgeTap.class]) return;
    JFEdgeTap *r = [[JFEdgeTap alloc] initWithTarget:self action:@selector(onTap)];
    static JFGesture *host = nil; if (!host) host = [JFGesture new];
    r.delegate = host;
    r.numberOfTouchesRequired = 3;
    r.numberOfTapsRequired = 2;
    r.cancelsTouchesInView = NO;
    r.delaysTouchesBegan = NO;
    r.delaysTouchesEnded = NO;
    [v addGestureRecognizer:r];
}

+ (void)install
{
    // ★ v51：**三指双击隐藏悬浮球已删除**（用户要求），不再安装任何手势识别器
    return;
    if (g_touchWin) {
        [self installOnView:g_touchWin];
        [self installOnView:g_touchWin.rootViewController.view];
    }
    [self installOnView:g_touchHost];
    // ★ v213.35：交互窗只有球那么一小块，三指落在屏幕中间永远收不到 ——
    //   所以必须**装在球本身上**（球很显眼，三指双击球一定打得到）。
    [self installOnView:g_ball];
    [self installOnView:g_ballLayer];
    for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
        if (![sc isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)sc).windows) {
            if (w == g_drawWin) continue;        // A 不吃触摸，不用装
            [self installOnView:w];
            [self installOnView:w.rootViewController.view];
        }
    }
}

+ (void)toggle
{
    if (!g_ballEnabled) return;
    jfBallMenuShow(!g_menuVisible);
}

+ (void)triple
{
    return;      // ★ v51：三指双击隐藏逻辑已删除
    if (!g_ballEnabled) return;
    double now = CFAbsoluteTimeGetCurrent();
    if (now - gLastTriple < 0.3) return;
    gLastTriple = now;
    g_ballHidden = !g_ballHidden;
    if (g_ballHidden) jfBallMenuShow(NO);
    g_ball.alpha = g_ballHidden ? 0.06 : 1.0;
}

+ (void)onTap { [self triple]; }

+ (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)o { (void)g; (void)o; return YES; }
+ (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)t { (void)g; (void)t; return YES; }
+ (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)g { (void)g; return YES; }
@end

// ─────────────────────────────────────────────────────────────────────
//  球层：874x402 游戏坐标，和 ESP 画布同一个旋转
// ─────────────────────────────────────────────────────────────────────
@interface JFBallLayerView : UIView
@end

@implementation JFBallLayerView
- (instancetype)initWithFrame:(CGRect)f {
    if ((self = [super initWithFrame:f])) {
        self.backgroundColor = UIColor.clearColor;
        self.opaque = NO;
        self.multipleTouchEnabled = YES;
    }
    return self;
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v = [super hitTest:point withEvent:event];
    return (v == self) ? nil : v;
}
@end

// ─────────────────────────────────────────────────────────────────────
//  悬浮球（照直装 JFBallView）
// ─────────────────────────────────────────────────────────────────────
#import "jf_ball_png.h"
static UIImage *jfBallImage(void) {
    static UIImage *img = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSData *d = [NSData dataWithBytes:kJFBallPNG length:sizeof(kJFBallPNG)];
        if (d) img = [UIImage imageWithData:d];
    });
    return img;
}

@interface JFBallView : UIView
- (void)jfApplySide:(CGFloat)side;
@end

@implementation JFBallView {
    UIImageView *_iv;
    CGPoint _prevScreen;
}

- (instancetype)initWithFrame:(CGRect)f
{
    if ((self = [super initWithFrame:f])) {
        self.backgroundColor = [UIColor colorWithWhite:1 alpha:0.06];
        self.layer.cornerRadius = f.size.width * 0.5f;
        self.layer.borderWidth = 1;
        self.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.25].CGColor;
        self.multipleTouchEnabled = NO;
        self.userInteractionEnabled = YES;

        UIImage *icon = jfBallImage();
        if (icon) {
            _iv = [[UIImageView alloc] initWithFrame:self.bounds];
            _iv.image = icon;
            _iv.contentMode = UIViewContentModeScaleAspectFill;
            _iv.layer.cornerRadius = f.size.width * 0.5f;
            _iv.clipsToBounds = YES;
            _iv.userInteractionEnabled = NO;
            _iv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            [self addSubview:_iv];
        }

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
        [self addGestureRecognizer:pan];
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onTap:)];
        [tap requireGestureRecognizerToFail:pan];
        [self addGestureRecognizer:tap];
    }
    return self;
}

- (void)jfApplySide:(CGFloat)side {
    if (side < 40) side = 40;
    if (side > 120) side = 120;
    CGRect f = self.frame;
    f.size = CGSizeMake(side, side);
    self.frame = f;
    self.layer.cornerRadius = side * 0.5f;
    _iv.frame = self.bounds;
    _iv.layer.cornerRadius = side * 0.5f;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || self.alpha < 0.01f) return nil;
    CGFloat side = g_ballSide + 24.0;
    if (side < 88.0) side = 88.0;
    if (side > self.bounds.size.width) side = self.bounds.size.width;
    CGRect hit = CGRectInset(self.bounds,
                             (self.bounds.size.width - side) * 0.5,
                             (self.bounds.size.height - side) * 0.5);
    if (!CGRectContainsPoint(hit, point)) return nil;
    return [super hitTest:point withEvent:event];
}

- (void)onTap:(UITapGestureRecognizer *)g {
    (void)g;
    if (!g_ballEnabled) return;
    if (g_ballHidden) { g_ballHidden = NO; self.alpha = 1.0; return; }
    jfBallMenuShow(!jfBallMenuVisible());
}

// ★ 拖动用"屏幕绝对坐标"算增量：
//   B 窗会跟着球走，如果用 translationInView: 就要被窗的移动反噬（永远是 0）。
- (void)onPan:(UIPanGestureRecognizer *)g {
    UIView *win = self.window;
    UIView *sup = self.superview;
    if (!win || !sup || !g_ballEnabled) return;

    CGPoint p = [g locationInView:win];
    CGPoint sp = CGPointMake(win.frame.origin.x + p.x, win.frame.origin.y + p.y);

    if (g.state == UIGestureRecognizerStateBegan) { _prevScreen = sp; return; }
    if (g.state != UIGestureRecognizerStateChanged) {
        if (g.state == UIGestureRecognizerStateEnded) {
            CGFloat r = self.bounds.size.width * 0.5f;
            NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
            [d setDouble:(self.center.x - r) forKey:@"jf.ball.x"];
            [d setDouble:(self.center.y - r) forKey:@"jf.ball.y"];
            [d synchronize];
        }
        return;
    }

    CGFloat dx = sp.x - _prevScreen.x, dy = sp.y - _prevScreen.y;
    _prevScreen = sp;
    // 屏幕位移 → 球层坐标位移（逆旋转）
    CGFloat a = -(CGFloat)g_rotApplied * (CGFloat)M_PI / 180.0;
    CGFloat cs = cos(a), sn = sin(a);
    CGPoint d = CGPointMake(dx * cs - dy * sn, dx * sn + dy * cs);

    CGPoint c = CGPointMake(self.center.x + d.x, self.center.y + d.y);
    CGFloat r = self.bounds.size.width * 0.5f;
    CGSize ls = sup.bounds.size;
    c.x = MAX(r + 4, MIN(c.x, ls.width  - r - 4));
    c.y = MAX(r + 4, MIN(c.y, ls.height - r - 4));
    self.center = c;

    jfUpdateTouchWindowLocked();   // 主线程：窗跟着球走，球层/菜单同步重排
}
@end

// 菜单开关/球大小/画布变化后，手动重排一次（外部有需要时用；内部已经自动调）
// ★ v44：强制下一帧提交（跳过哈希去重 + 清掉隐藏迟滞）。
//   用途只有一个：本次启动"第一帧有内容"时别被去重吃掉 —— 这就是"必须死一次才显示"。
void jfHostForceCommit(void) {
    g_lastHashF = 0;          // 跳过哈希去重
    g_lastPostT = 0;          // 跳过最小间隔节流
    g_jfEmptyCommits = 0;     // 清隐藏迟滞
}

void jfHostRelayout(void) {
    dispatch_block_t b = ^{ jfBallClampLocked(); jfUpdateTouchWindowLocked(); };
    if ([NSThread isMainThread]) b();
    else dispatch_sync(dispatch_get_main_queue(), b);
}

void jfBallSetSide(CGFloat side) {
    // ★ 固定 50：不管传什么都按 50，菜单滑条已去掉
    (void)side;
    side = 50.0;
    g_ballSide = side;
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([g_ball isKindOfClass:[JFBallView class]]) [(JFBallView *)g_ball jfApplySide:side];
    });
    // ★ v213.35：**拖动滑条期间绝不重排窗口**。
    //   老代码每变一次尺寸就 jfBallClampLocked + jfUpdateTouchWindowLocked ——
    //   交互窗跟着球一起缩，手指很快就落到窗外 → 滑条丢 touch → 表现就是
    //   "拉得不丝滑" + "拉到 40 就再也拉不回来"。改成停手 0.25 秒后才重排一次。
    static int sGen = 0;
    int gen = ++sGen;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (gen != sGen) return;
        jfBallClampLocked();
        jfUpdateTouchWindowLocked();
    });
}
CGFloat jfBallSideValue(void) { return g_ballSide; }

// ─────────────────────────────────────────────────────────────────────
//  几何：游戏坐标 ↔ 屏幕坐标
// ─────────────────────────────────────────────────────────────────────
static CGPoint jfScreenCenter(void) {
    CGRect scr = [UIScreen mainScreen].bounds;
    return CGPointMake(scr.size.width * 0.5f, scr.size.height * 0.5f);
}

// 球心（球层坐标）→ 屏幕坐标
static CGPoint jfBallScreenCenter(void) {
    if (!g_ball) return jfScreenCenter();
    CGPoint c = g_ball.center;
    CGFloat dx = c.x - g_layerW * 0.5f;
    CGFloat dy = c.y - g_layerH * 0.5f;
    CGFloat a = (CGFloat)g_rotApplied * (CGFloat)M_PI / 180.0;
    CGFloat cs = cos(a), sn = sin(a);
    CGPoint sc = jfScreenCenter();
    return CGPointMake(sc.x + dx * cs - dy * sn, sc.y + dx * sn + dy * cs);
}

// 球的命中区（屏幕坐标）：球本体 + 给三指留的余量
static CGRect jfBallHitRect(void) {
    CGPoint s = jfBallScreenCenter();
    CGFloat side = g_ballSide + 24.0f;
    if (side < 88.0f) side = 88.0f;
    return CGRectMake(s.x - side * 0.5f, s.y - side * 0.5f, side, side);
}

static CGRect jfPanelRectOnScreen(void) {
    if (!g_menu || ![g_menu respondsToSelector:@selector(jfPanelRect)]) return CGRectZero;
    return [(JFLuminMenuView *)g_menu jfPanelRect];
}

// 交互窗 = 球（+ 菜单开着时的面板）的外接矩形；再把子视图按 -origin 重新摆
static void jfUpdateTouchWindowLocked(void) {
    if (!g_touchWin || !g_touchHost || !g_ball || !g_ballLayer) return;

    CGRect scr = [UIScreen mainScreen].bounds;
    CGRect r = jfBallHitRect();
    if (g_menuVisible && g_menu && !g_menu.hidden) {
        CGRect pr = jfPanelRectOnScreen();
        if (pr.size.width > 1.f && pr.size.height > 1.f) r = CGRectUnion(r, pr);
    }
    r = CGRectInset(r, -2.f, -2.f);
    r = CGRectIntegral(r);
    r = CGRectIntersection(r, scr);
    if (CGRectIsNull(r) || CGRectIsEmpty(r) || r.size.width < 1 || r.size.height < 1)
        r = CGRectMake(0, 0, 1, 1);

    g_touchWin.frame = r;
    g_touchHost.frame = CGRectMake(0, 0, r.size.width, r.size.height);

    // 菜单：bounds 仍是整屏（排版不变），frame 用 -origin 塞进小窗
    if (g_menu) g_menu.frame = CGRectMake(-r.origin.x, -r.origin.y,
                                          scr.size.width, scr.size.height);

    // 球层：它铺的是**整屏画布**，所以中心永远是"屏幕中心 - origin"，
    //   不是球心（球心只在 jfBallScreenCenter 里用来算窗口大小）。
    CGPoint sc0 = jfScreenCenter();
    g_ballLayer.transform = CGAffineTransformIdentity;
    g_ballLayer.bounds = CGRectMake(0, 0, g_layerW, g_layerH);
    g_ballLayer.center = CGPointMake(sc0.x - r.origin.x, sc0.y - r.origin.y);
    g_ballLayer.transform = CGAffineTransformMakeRotation((CGFloat)g_rotApplied * (CGFloat)M_PI / 180.0);
}

// 球的位置永远夹在游戏坐标里
static void jfBallClampLocked(void) {
    if (!g_ball) return;
    CGFloat r = g_ball.bounds.size.width * 0.5f;
    CGPoint c = g_ball.center;
    c.x = MAX(r + 4, MIN(c.x, g_layerW  - r - 4));
    c.y = MAX(r + 4, MIN(c.y, g_layerH - r - 4));
    g_ball.center = c;
}

// ─────────────────────────────────────────────────────────────────────
//  布局：画布 = 游戏方向；场景是竖的就转 90/270
// ─────────────────────────────────────────────────────────────────────
static void jfHostLayoutLocked(void) {
    if (!g_drawWin || !g_esp) return;
    CGRect scr = [UIScreen mainScreen].bounds;

    BOOL scenePortrait = (scr.size.height > scr.size.width);
    CGFloat cw = g_canvasW, ch = g_canvasH;
    if (scenePortrait) {
        CGFloat sw = scr.size.height, sh = scr.size.width;
        if (fabs(cw - sw) > 2.0 || fabs(ch - sh) > 2.0) { cw = g_canvasW; ch = g_canvasH; }
        else { cw = sw; ch = sh; }
    } else {
        if (fabs(cw - scr.size.width) > 2.0 || fabs(ch - scr.size.height) > 2.0) {
            cw = g_canvasW; ch = g_canvasH;
        } else { cw = scr.size.width; ch = scr.size.height; }
    }
    int rot = scenePortrait ? g_rot : 0;
    if (rot != 0 && rot != 90 && rot != 180 && rot != 270) rot = 90;
    g_rotApplied = rot;
    g_layerW = cw; g_layerH = ch;

    // ESP 画布（窗 A 是全屏，直接用屏幕中心）
    g_esp.transform = CGAffineTransformIdentity;
    g_esp.bounds = CGRectMake(0, 0, cw, ch);
    g_esp.center = jfScreenCenter();
    g_esp.transform = CGAffineTransformMakeRotation((CGFloat)rot * (CGFloat)M_PI / 180.0);
    // ★ v214.0：布局变了 → 裁剪矩形作废，下帧重新算（否则会拿旧 bounds 画新坐标）
    g_curValid = NO;
    g_canvasOfs = CGRectMake(0, 0, cw, ch);

    jfBallClampLocked();
    jfUpdateTouchWindowLocked();
}

void jfHostSetCanvas(CGFloat w, CGFloat h) {
    // ★ v228.13：**画布尺寸是"所有坐标的基准"**，一旦存进 NaN/1e300，
    //   jfPrimOk 的 8 倍量程跟着变成 NaN/1e300 → 这一帧**每一个图元**都会被判坏。
    //   NaN 能穿过 `w < 8`（比较恒 false），所以必须单独挡。
    if (!isfinite((double)w) || !isfinite((double)h)) return;
    if (w < 8 || h < 8 || w > 10000 || h > 10000) return;
    // 起爆后绝不动画布尺寸（重新分配 backing store = 没面可用）。
    // 窗口现在是 app 启动就建，所以"锁"看的是起爆有没有成功。
    if ([[JFCore shared] ready]) return;
    if (fabs(w - g_canvasW) < 2.0 && fabs(h - g_canvasH) < 2.0) { g_canvasSet = YES; return; }
    g_canvasW = w; g_canvasH = h; g_canvasSet = YES;
    dispatch_block_t apply = ^{
        jfHostLayoutLocked();
        if (g_esp) {
            for (int i = 0; i < 2; i++) {
                [g_esp setNeedsDisplay];
                [g_esp.layer displayIfNeeded];
                [g_esp.layer display];
                [CATransaction flush];
            }
        }
    };
    if ([NSThread isMainThread]) apply();
    else dispatch_async(dispatch_get_main_queue(), apply);
}

void jfHostSetRotation(int deg) {
    if (deg != 0 && deg != 90 && deg != 180 && deg != 270) deg = 90;
    g_rot = deg;
    if ([NSThread isMainThread]) jfHostLayoutLocked();
    else dispatch_async(dispatch_get_main_queue(), ^{ jfHostLayoutLocked(); });
}

// ─────────────────────────────────────────────────────────────────────
//  注册：A 一个 context、B 一个 context，各注册一次
// ─────────────────────────────────────────────────────────────────────
static Class jfHostHostingClass(void) {
    Class C = objc_getClass("SBSAccessibilityWindowHostingController");
    if (C) return C;
    void *h = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices",
                     RTLD_LAZY | RTLD_GLOBAL);
    if (!h) h = dlopen("SpringBoardServices", RTLD_LAZY | RTLD_GLOBAL);
    C = objc_getClass("SBSAccessibilityWindowHostingController");
    if (C) return C;
    @try {
        NSBundle *b = [NSBundle bundleWithPath:
                       @"/System/Library/PrivateFrameworks/SpringBoardServices.framework"];
        if (b) [b load];
    } @catch (NSException *e) { (void)e; }
    return objc_getClass("SBSAccessibilityWindowHostingController");
}

static BOOL jfRegisterCtx(uint32_t cid, double level, NSString *tag) {
    if (!cid) return NO;
    Class C = jfHostHostingClass();
    if (!C) {
        return NO;
    }
    if (!g_ctl) {
        @try {
            g_ctl = ((id (*)(id, SEL))objc_msgSend)((id)C, sel_registerName("alloc"));
            g_ctl = ((id (*)(id, SEL))objc_msgSend)(g_ctl, sel_registerName("init"));
        } @catch (NSException *e) {
            g_ctl = nil;
            return NO;
        }
    }
    if (!g_ctl) return NO;

    @try {
        NSMethodSignature *sig = [NSMethodSignature signatureWithObjCTypes:"v@:Id"];
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
        [inv setTarget:g_ctl];
        [inv setSelector:NSSelectorFromString(@"registerWindowWithContextID:atLevel:")];
        unsigned c = cid;
        double   lv = level;
        [inv setArgument:&c  atIndex:2];
        [inv setArgument:&lv atIndex:3];
        [inv invoke];
        return YES;
    } @catch (NSException *e) {
        return NO;
    }
}

// ★ v226.6：**本地同步注册的对外入口**（用户要的就是这个：开球时卡一下、然后跨进程）。
//   它 dlopen SpringBoardServices 在**本进程**里直接调 controller，
//   不需要 RemoteCall、不往 SpringBoard 进程里发任何东西 —— 所以**绝不会注销屏幕**。
//   开球那一刻同步调它，卡的那一下就是这一步。
BOOL jfHostRegisterLocalNow(NSString *why) {
    BOOL a = jfRegisterCtx(g_drawCtx, kJFDrawLevel, @"A绘制(本地同步)");
    BOOL b = jfRegisterCtx(g_touchCtx, kJFTouchLevel, @"B交互(本地同步)");
    // ★ v228.35：**本地注册绝不能再把 A/B 标成"已注册"** —— 这就是
    //   "画的东西和悬浮球只有起爆 app 可见、跨进程没了"的根因。
    //
    //   `jfHostMarkRegA/B` 的语义是"**SpringBoard 收下了这个 context**"。
    //   而这里调的是 `jfRegisterCtx` → 在本进程 dlopen SpringBoardServices 后
    //   自己 alloc 一个 `SBSAccessibilityWindowHostingController` 去调
    //   `registerWindowWithContextID:atLevel:` —— **本进程里的这个 controller 是孤儿**，
    //   它不会把窗口托管到 SpringBoard，只是本地不抛异常而已。
    //
    //   后果：开球时把 A/B 标成 ✅ → 之后 `registerHostWindowsNow` 开头
    //   `if (jfHostFullyRegistered() && ...) return YES;` **直接早退**，
    //   真正的跨进程注册一次都没跑 → 球只在 app 内可见。
    //
    //   现在：本地注册只负责"当前 app 内先看得见"，**不动 A/B 回执**，
    //   由 `registerHostWindowsNow` 真的往 SpringBoard 发。
    (void)a; (void)b;
    return (a && b);
}

static uint32_t jfWindowContextId(UIWindow *w) {
    if (!w) return 0;
    uint32_t cid = 0;
    SEL sel = NSSelectorFromString(@"_contextId");
    if ([w respondsToSelector:sel]) {
        NSMethodSignature *sig = [w methodSignatureForSelector:sel];
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
        [inv setTarget:w];
        [inv setSelector:sel];
        [inv invoke];
        unsigned int v = 0;
        [inv getReturnValue:&v];
        cid = v;
    }
    return cid;
}

// ─────────────────────────────────────────────────────────────────────
//  建窗 + 建树
// ─────────────────────────────────────────────────────────────────────
static UIWindowScene *jfFindScene(void) {
    for (UIScene *sc in UIApplication.sharedApplication.connectedScenes)
        if ([sc isKindOfClass:UIWindowScene.class]) return (UIWindowScene *)sc;
    return nil;
}

static void jfHostBuildTreeLocked(void) {
    CGRect scr = [UIScreen mainScreen].bounds;
    UIWindowScene *scene = jfFindScene();

    if (!g_canvasSet) {
        if (scr.size.height > scr.size.width) { g_canvasW = scr.size.height; g_canvasH = scr.size.width; }
        else                                  { g_canvasW = scr.size.width;  g_canvasH = scr.size.height; }
        g_canvasSet = YES;
    }

    // ── A：绘制窗（只画）──
    if (scene) g_drawWin = [[JFDrawWindow alloc] initWithWindowScene:scene];
    else       g_drawWin = [[JFDrawWindow alloc] initWithFrame:scr];
    g_drawWin.frame = scr;
    g_drawWin.windowLevel = kJFDrawLevel;
    g_drawWin.backgroundColor = UIColor.clearColor;
    g_drawWin.opaque = NO;
    g_drawWin.userInteractionEnabled = NO;
    g_drawWin.hidden = NO;

    g_drawHost = [[JFHostView alloc] initWithFrame:scr];
    g_drawHost.userInteractionEnabled = NO;
    UIViewController *vcA = [UIViewController new];
    vcA.view = g_drawHost;
    g_drawWin.rootViewController = vcA;

    // ★ v213.49：优先用 Metal 渲染器（一帧一次 draw call），起不来自动退回 CoreGraphics
    {
        // ★ v214.8：**只有显式打开才用 Metal**（g_gpuWant 默认 NO）。
        //   jf_run 14 的证据：B 交互窗（普通 CALayer，悬浮球）看得见，
        //   A 绘制窗（CAMetalLayer）连水印都没有 —— 说明"本进程 CAMetalLayer 被 SB 远程合成"
        //   在真机上不成立。v214.2 走 CoreGraphics 是能画的。
        // ★ v216.3：**默认连 Metal 视图都不创建**。
        //   v214.2 能画，是因为它的 Metal 着色器编译不过 → gpuAvailable=NO → 永远走 CG。
        //   我把着色器修对以后它就走进了那条死路（CAMetalLayer 被 SB 远程合成时不取）。
        //   现在除非菜单里显式打开，连视图都不建 —— 保证行为 = v214.2。
        // ★ v222.3：**必须显式开启才用 Metal**（jfGPUEnabled = want && ok）。
        //   jf_run 15 的实锤：日志打了「✅ Metal 渲染器」但 `draw=0`、`画 0.0ms`、
        //   悬浮球（普通 CALayer）正常 —— 就是 v214.8 那条结论：本进程 CAMetalLayer
        //   被 SpringBoard 远程合成时不取 drawable → 绘制层永远是空的。
        //   以前这里只判 `gpuAvailable`（Metal 能不能初始化），完全没看 g_gpuWant，
        //   所以我把着色器修好之后它自动走进了这条死路。
        // ★ Metal 那条路已整段删除（本机 CAMetalLayer 被 SpringBoard 远程合成不取 drawable，永远画不出）
        g_esp = [[JFESPView alloc] initWithFrame:CGRectMake(0, 0, g_canvasW, g_canvasH)];
    }
    [g_drawHost addSubview:g_esp];
    // ★ v223.9：建窗就设 layer 级 secure（不等用户点开关）。
    //   iOS 18 的截图/录屏判断看的是 **layer** 的 secure 标记，
    //   只靠 window 的 `-_isSecure` 对"远程合成到 SpringBoard 的 CAContext"不生效。
    if (g_secureCtx) {
        jfSecureLayerOf(g_drawWin);  jfSecureLayerOf(g_drawHost);
        jfSecureLayerOf(g_esp);
    }

    // ── B：交互窗（贴身的球/菜单）──
    if (scene) g_touchWin = [[JFTouchWindow alloc] initWithWindowScene:scene];
    else       g_touchWin = [[JFTouchWindow alloc] initWithFrame:CGRectMake(0, 0, 88, 88)];
    g_touchWin.frame = CGRectMake(0, 0, 88, 88);
    if (g_secureCtx) {
        jfSecureLayerOf(g_touchWin);
        jfSecureLayerOf(g_touchWin.rootViewController.view);
    }
    g_touchWin.windowLevel = kJFTouchLevel;
    g_touchWin.backgroundColor = UIColor.clearColor;
    g_touchWin.opaque = NO;
    g_touchWin.multipleTouchEnabled = YES;
    g_touchWin.hidden = NO;

    g_touchHost = [[JFHostView alloc] initWithFrame:g_touchWin.bounds];
    UIViewController *vcB = [UIViewController new];
    vcB.view = g_touchHost;
    g_touchWin.rootViewController = vcB;

    // 菜单：bounds 保持整屏，靠 frame 的负偏移塞进小窗
    g_menu = [[JFLuminMenuView alloc] initWithFrame:scr];
    g_menu.hidden = YES;
    [g_touchHost addSubview:g_menu];

    // 球层（游戏坐标）
    g_ballLayer = [[JFBallLayerView alloc] initWithFrame:CGRectMake(0, 0, g_layerW, g_layerH)];
    [g_touchHost addSubview:g_ballLayer];

    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    CGFloat bx = [d doubleForKey:@"jf.ball.x"];
    CGFloat by = [d doubleForKey:@"jf.ball.y"];
    if (bx <= 0 || by <= 0) { bx = g_layerW - 80; by = g_layerH * 0.5f; }
    bx = MAX(4, MIN(bx, g_layerW - g_ballSide - 4));
    by = MAX(4, MIN(by, g_layerH - g_ballSide - 4));
    g_ball = [[JFBallView alloc] initWithFrame:CGRectMake(bx, by, g_ballSide, g_ballSide)];
    g_ball.hidden = YES;
    [g_ballLayer addSubview:g_ball];

    [g_drawWin makeKeyAndVisible];
    [g_touchWin makeKeyAndVisible];
    [JFGesture install];

    jfHostLayoutLocked();
}

static void jfHostBuildLocked(void) {
    if (g_drawWin) return;

    jfImgLoadFont();
    jfHostBuildTreeLocked();

    for (int pass = 0; pass < 3 && g_drawCtx == 0; pass++) {
        g_drawCtx = jfWindowContextId(g_drawWin);
        g_touchCtx = jfWindowContextId(g_touchWin);
        if (g_drawCtx == 0 || g_touchCtx == 0) {
            [CATransaction flush];
            [g_drawWin layoutIfNeeded];
            [g_touchWin layoutIfNeeded];
            [NSThread sleepForTimeInterval:0.01];
        }
    }

    // 预热 backing store（起爆前先画一次，别在 IOSurface 池烧光之后再申请）
    g_touchWin.hidden = NO;
    for (int warm = 0; warm < 3; warm++) {
        [g_esp setNeedsDisplay];
        [g_esp.layer displayIfNeeded];
        [g_esp.layer display];
        [CATransaction flush];
    }
    [CATransaction flush];
    [NSThread sleepForTimeInterval:0.03];
    [CATransaction flush];

    // 球没开之前 B 先藏起来：88x88 的透明窗挂在左上角会吃掉一小块触摸
    if (!g_ballEnabled) g_touchWin.hidden = YES;

}

BOOL jfHostPrepare(void) {
    __block BOOL ok = NO;
    void (^blk)(void) = ^{
        if (jfHostReady()) { ok = YES; return; }
        jfHostBuildLocked();
        if (g_drawWin && g_drawCtx == 0) {
            [CATransaction flush];
            g_drawCtx = jfWindowContextId(g_drawWin);
            g_touchCtx = jfWindowContextId(g_touchWin);
        }
        if (g_drawWin && g_esp && g_drawCtx) {
            static dispatch_once_t once;
            dispatch_once(&once, ^{
                // ★ v225.9：**本地这一路不再算"注册成功"**（这是"本地自欺"的正源）。
                //   jfRegisterCtx 的唯一判据是"NSInvocation 没抛异常"，而私有 API 返回 void，
                //   我们根本不知道 SpringBoard 认没认（注释里早就写了"调用没异常但 SB 不认"）。
                //   以前这里 `g_reg = a || b;` 一置，ballRegTick 就永远早退 ——
                //   起爆成功 / 挂上游戏 / 开球 那三次 force 注册一次都没真发出去，
                //   日志却照样"✅ / hosted"。真到"开绘制"才因为另一条路径把力发全。
                //   现在：本地只当"顺手试一下"，成功与否只由 remoteRegisterCtx（SB 侧）盖章。
                (void)jfRegisterCtx(g_drawCtx, kJFDrawLevel, @"A绘制(本地·不作证据)");
                (void)jfRegisterCtx(g_touchCtx, kJFTouchLevel, @"B交互(本地·不作证据)");
            });
            g_ready = YES;
            g_ballReady = (g_touchCtx != 0 && g_ball != nil);

            // ★ v213.30：**不等起爆**，立刻从 SpringBoard 里再注册一次。
            //   本地 dlopen 那一路在真机上经常"调用没异常但 SB 不认"，
            //   不做这一步，球就要等起爆之后才被 SB 接管 → 变成"只有游戏里才看得到球"。
            // ★ v225.9：这里的 ⛔ 是**正常的**（起爆前 rcSpringBoard 根本不存在），
            //   不再靠 `if (ok) g_reg = YES` 记账 —— 起爆之后由 kickRegisterWhenSBReady 接手。
            static dispatch_once_t regOnce;
            dispatch_once(&regOnce, ^{
                dispatch_async(dispatch_get_global_queue(0, 0), ^{
                    BOOL ok = [[JFESP shared] registerHostWindowsNow];
                    (void)ok;   // 失败也不打日志（用户要求：不留日志）
                });
            });
            // ★ v213.34：**app 一起来不再自动挂球**。
            //   球要在「一键开整」成功之后由菜单开关打开（用户要求：打开 app 不显示球，
            //   起爆成功后才能开球）。这里只把窗建好，hidden 保持 YES。
            if (g_ball) { g_ball.hidden = YES; g_ball.alpha = 1.0; }
            if (g_touchWin) g_touchWin.hidden = YES;
            g_ballEnabled = NO;
            jfUpdateTouchWindowLocked();
            // ★ v213.39：照 Core-SET 的 _setAllWindowsKeepContextInBackground:NO ——
            //   让窗口的 CAContext 在后台也保持存活。我们切到游戏（本 app 进后台）时，
            //   不调这一句的话 context 可能被系统回收 → 回来就是"画面没了/冻住"，
            //   只能靠渲染看门狗重注册（那是兜底，这是根治）。
            {
                Class U = [UIWindow class];
                SEL sel = NSSelectorFromString(@"_setAllWindowsKeepContextInBackground:");
                if ([U respondsToSelector:sel]) {
                    NSMethodSignature *sg = [U methodSignatureForSelector:sel];
                    if (sg) {
                        NSInvocation *iv = [NSInvocation invocationWithMethodSignature:sg];
                        [iv setTarget:U];
                        [iv setSelector:sel];
                        BOOL keep = NO;
                        [iv setArgument:&keep atIndex:2];
                        [iv invoke];
                    }
                }
            }
            ok = YES;
        }
        g_hostPrepared = YES;
    };
    if ([NSThread isMainThread]) blk();
    else dispatch_sync(dispatch_get_main_queue(), blk);
    return ok;
}

void jfHostRelease(void) {
    void (^blk)(void) = ^{
        if (g_drawWin) { g_drawWin.hidden = YES; g_drawWin = nil; }
        if (g_touchWin) { g_touchWin.hidden = YES; g_touchWin = nil; }
        g_drawHost = g_touchHost = g_esp = g_menu = g_ballLayer = g_ball = nil;
        g_drawCtx = g_touchCtx = 0; g_ready = NO; g_ballReady = NO; g_reg = NO;
        g_hostPrepared = NO;
    };
    if ([NSThread isMainThread]) blk();
    else dispatch_sync(dispatch_get_main_queue(), blk);
}

// ─────────────────────────────────────────────────────────────────────
//  球 / 菜单
// ─────────────────────────────────────────────────────────────────────
BOOL jfBallPrepare(void) { jfHostPrepare(); return jfBallReady(); }
BOOL jfBallReady(void) { return g_ballReady && g_touchCtx != 0 && g_ball != nil; }
uint32_t jfBallMenuContextId(void) { return g_touchCtx; }
BOOL jfBallMenuReady(void) { return jfBallReady(); }
BOOL jfBallMenuVisible(void) { return g_menuVisible; }
BOOL jfBallEnabled(void) { return g_ballEnabled; }

BOOL jfBallMenuShow(BOOL on) {
    __block BOOL ok = NO;
    void (^blk)(void) = ^{
        if (on && !g_ballEnabled) { ok = NO; return; }
        g_menuVisible = on;
        if (g_menu) g_menu.hidden = !on;
        if (on && [g_menu respondsToSelector:@selector(refresh)]) [(id)g_menu refresh];
        if (g_ball) g_ball.alpha = g_ballHidden ? 0.06 : 1.0;
        jfUpdateTouchWindowLocked();     // 开/收菜单都要重算交互窗
        ok = YES;
    };
    if ([NSThread isMainThread]) blk();
    else dispatch_sync(dispatch_get_main_queue(), blk);
    return ok;
}

BOOL jfBallSetEnabled(BOOL on) {
    __block BOOL ok = NO;
    void (^blk)(void) = ^{
        if (!g_hostPrepared) jfHostPrepare();
        if (on) {
            // ★ v213.34：**必须先起爆**。球窗在 app 起来时已经建好（注册也做了），
            //   但没 KRW 的时候 SB 那边拿不到注册、球只在 app 内可见 —— 开了也是假象。
            // ★ v228.36：**用户定的规矩：起爆前不准开；起爆了但球没跨进程也不准开**。
            //   定义：**悬浮球跨进程挂载成功 = 起爆成功的唯一标志**。
            if (![[JFCore shared] ready]) {
                ok = NO;
                return;
            }
            if (!jfHostFullyRegistered()) {
                // 顺手再踢一次远程注册（限 3 次的那个），成功后用户再点一次球就行
                [[JFESP shared] kickRegisterWhenSBReady:@"开球被拒·补注册" timeout:8.0];
                ok = NO;
                return;
            }
            g_ballEnabled = YES;
            g_ballHidden = NO;
            jfHostSetAllHidden(NO);   // ★ v282：开球 → 宿主绘制层恢复
            if (g_touchWin) g_touchWin.hidden = NO;
            if (g_ball) { g_ball.hidden = NO; g_ball.alpha = 1.0; }
            jfUpdateTouchWindowLocked();
            // ★ v224.6：**起爆后一开球就自动挂跨进程，不管游戏开没开**（用户明确要求）。
            //   球注册只需要 CAContext，跟游戏进程毫无关系；以前要等"挂上游戏"才自动注册，
            //   于是没开游戏时球只在 app 内可见。这里开球即强制注册一次。
            // ★ v226.6：**用户要的行为：开球 → 卡一下 → 直接跨进程**。
            //   用的是**本地同步注册**（jfRegisterCtx：dlopen SpringBoardServices 在本进程里直调），
            //   不经过 RemoteCall、不往 SpringBoard 进程里发任何调用 —— 所以**不会注销屏幕**。
            //   之前那套"每 5 秒重试 + 往 SB 发 alloc/init"才是把屏幕搞注销的元凶。
            //   这里就同步调一次（卡的那一下），成了就成，不成就用本地窗口继续跑。
            {
                // ★ v228.35：**开球只做"本地先可见"，跨进程交给 SpringBoard 的远程注册**。
                //   老代码这里只调本地注册就宣布"桌面可见"，而本地那个 controller 是孤儿，
                //   真正的跨进程注册还被 A/B 回执挡住 → 球只在 app 内可见。
                BOOL okL = jfHostRegisterLocalNow(@"开球");
                // 起爆后：真的往 SpringBoard 发一次（内部限 3 次、每次 2 秒）
                if ([JFCore.shared ready]) {
                    [[JFESP shared] kickRegisterWhenSBReady:@"开球" timeout:8.0];
                }
            }
        } else {
            g_ballEnabled = NO;
            g_menuVisible = NO;
            g_ballHidden = NO;
            if (g_menu) g_menu.hidden = YES;
            if (g_ball) g_ball.hidden = YES;
            if (g_touchWin) g_touchWin.hidden = YES;
            jfHostSetAllHidden(YES);   // ★ v282：球关 → 绘制层一起藏
            jfHostClearOnce();         // 清掉最后一帧，别冻在屏上
        }
        ok = YES;
    };
    if ([NSThread isMainThread]) blk();
    else dispatch_sync(dispatch_get_main_queue(), blk);
    return ok;
}

// ─────────────────────────────────────────────────────────────────────
//  显示列表
// ─────────────────────────────────────────────────────────────────────
void jfHostBegin(void) {
    pthread_mutex_lock(&g_lk);
    g_backP->n = 0;
    g_drop = 0;
    pthread_mutex_unlock(&g_lk);
}

static unsigned g_badPrim = 0;      // ★ v222.3：坐标非法被丢掉的图元数
unsigned jfHostBadPrimCount(void) { return g_badPrim; }

// ★ v222.3：**图元坐标合法性闸**。
//   jf_run 15 里统计行出现 `合成 8917427%` / `34370372591%` —— 那不是"面积算错"，
//   是**有图元的坐标是天文数字/NaN**：bbox 被一个坏点拉到无穷大，于是
//     · 画布裁剪矩形变成荒诞值 → 整帧什么都画不出来；
//     · SpringBoard 的合成面积统计跟着爆表。
//   坏坐标的来源是"坏相机/坏骨骼/坏玩家坐标"参与了投影（W2S 里只挡了背后，没挡溢出）。
//   所以在**入队处**统一挡：非有限、或超出画布 8 倍范围，直接丢 + 计数。
// ★ v227.7：坏图元要能查 —— 记下第一个坏点的坐标，统计行里带出来。
static CGFloat g_badX = 0, g_badY = 0;
static int     g_badSeen = 0;
void jfHostBadPrimSample(CGFloat *x, CGFloat *y, int *n) {
    if (x) *x = g_badX;
    if (y) *y = g_badY;
    if (n) *n = g_badSeen;
}
static BOOL jfPrimOk(CGFloat x, CGFloat y) {
    CGFloat W = (g_canvasW > 8) ? g_canvasW : 874.0, H = (g_canvasH > 8) ? g_canvasH : 402.0;
    CGFloat lim = 8.0;
    BOOL bad = NO;
    if (!isfinite((double)x) || !isfinite((double)y)) bad = YES;
    else if (x < -lim * W || x > lim * W) bad = YES;
    else if (y < -lim * H || y > lim * H) bad = YES;
    if (bad && g_badSeen < 2000000000) {
        g_badSeen++;
        if (g_badSeen <= 1 || (g_badSeen % 500) == 0) { g_badX = x; g_badY = y; }
    }
    return !bad;
}

// ── ★ v228.12：**坏图元按调用者分类** ───────────────────────────────
//   光知道"有 6511 个图元被丢"没法动手：血条/骨骼/文字三条路的保护措施完全不同。
//   这里给每个 jfHost* 入口一个类别号，被丢的时候分类累加 + 每类留一个样本坐标。
//   统计行里那句 `坏图元=N` 保持不变（累计值，别当每帧看 —— 它从不重置）。
enum {
    kJFBadCatFill = 0,   // jfHostFillRect   （卡片底/血槽/名字底板/三角底板）
    kJFBadCatBox,        // jfHostStrokeRect （方框 / 卡片描边）
    kJFBadCatLine,       // jfHostStrokeLine （骨骼线 / 射线）
    kJFBadCatText,       // jfHostText       （名字 / 距离 / 武器 / 队伍号）
    kJFBadCatPoly,       // jfHostPoly       （六边形血条 / 血环 / 头圈 / 预警三角 / FOV 圈）
    kJFBadCatArc,        // 预留：弧线段（当前没有独立入口，血环走 poly）
    kJFBadCatN
};
static const char *const jfBadCatTag[kJFBadCatN] = { "fill", "box", "line", "text", "poly", "arc" };
static unsigned g_badCat[kJFBadCatN];         // 每类累计被丢数
static unsigned g_badCatHit[kJFBadCatN];      // 每类命中次数（抽样节流用）
static CGFloat  g_badCatX[kJFBadCatN];        // 每类最近一次样本坐标
static CGFloat  g_badCatY[kJFBadCatN];

static BOOL jfPrimOkCat(int cat, CGFloat x, CGFloat y) {
    if (jfPrimOk(x, y)) return YES;
    if (cat >= 0 && cat < kJFBadCatN) {
        g_badCat[cat]++;
        unsigned h = ++g_badCatHit[cat];
        if (h <= 1 || (h % 500u) == 0u) { g_badCatX[cat] = x; g_badCatY[cat] = y; }
    }
    return NO;
}

int jfHostBadPrimCatCount(void) { return kJFBadCatN; }
const char *jfHostBadPrimCatName(int idx) {
    return (idx >= 0 && idx < kJFBadCatN) ? jfBadCatTag[idx] : "?";
}
void jfHostBadPrimCatStat(int idx, unsigned *count, CGFloat *x, CGFloat *y) {
    if (idx < 0 || idx >= kJFBadCatN) return;
    if (count) *count = g_badCat[idx];
    if (x) *x = g_badCatX[idx];
    if (y) *y = g_badCatY[idx];
}

static JFHostPrim *jfHostSlot(void) {
    if (g_backP->n >= kJFHostMaxPrim) { g_drop++; return NULL; }
    JFHostPrim *p = &g_backP->p[g_backP->n++];
    memset(p, 0, sizeof(*p));
    return p;
}
unsigned jfHostDropCount(void) { return (unsigned)g_drop; }
unsigned jfHostPostCount(void) { return (unsigned)g_postCount; }
// ★ v214.1：上一帧真正画了多少图元（0 = 这一帧本来就没东西可画，看门狗不许把它当故障）
// ★ v228.92：空帧把上一帧原样搬回 back（commit 时哈希相同 → 不闪、不 hide）
void jfHostHoldLast(void) {
    pthread_mutex_lock(&g_lk);
    int n = g_frontP ? (int)g_frontP->n : 0;
    if (n > 0 && n <= kJFHostMaxPrim) {
        memcpy(g_backP->p, g_frontP->p, sizeof(JFHostPrim) * (size_t)n);
        g_backP->n = (unsigned)n;
    } else {
        g_backP->n = 0;
    }
    pthread_mutex_unlock(&g_lk);
}

unsigned jfHostLastCount(void) { return (unsigned)(g_frontP ? g_frontP->n : 0); }
double   jfHostDrawMs(void) { return g_drawMs; }

void jfHostFillRect(CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1, uint32_t abgr) {
    if (!jfPrimOkCat(kJFBadCatFill, x0, y0) || !jfPrimOkCat(kJFBadCatFill, x1, y1)) { g_badPrim++; return; }
    pthread_mutex_lock(&g_lk);
    JFHostPrim *p = jfHostSlot();
    if (p) { p->type = kJFHostFill; p->x0 = (float)x0; p->y0 = (float)y0;
             p->x1 = (float)x1; p->y1 = (float)y1; p->col = abgr; }
    pthread_mutex_unlock(&g_lk);
}

void jfHostStrokeRect(CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1,
                      uint32_t abgr, CGFloat w) {
    if (!jfPrimOkCat(kJFBadCatBox, x0, y0) || !jfPrimOkCat(kJFBadCatBox, x1, y1)) { g_badPrim++; return; }
    pthread_mutex_lock(&g_lk);
    JFHostPrim *p = jfHostSlot();
    if (p) { p->type = kJFHostBox; p->x0 = (float)x0; p->y0 = (float)y0;
             p->x1 = (float)x1; p->y1 = (float)y1; p->col = abgr; p->w = (float)w; }
    pthread_mutex_unlock(&g_lk);
}

void jfHostStrokeLine(CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1,
                      uint32_t abgr, CGFloat w) {
    if (!jfPrimOkCat(kJFBadCatLine, x0, y0) || !jfPrimOkCat(kJFBadCatLine, x1, y1)) { g_badPrim++; return; }
    pthread_mutex_lock(&g_lk);
    JFHostPrim *p = jfHostSlot();
    if (p) { p->type = kJFHostLine; p->x0 = (float)x0; p->y0 = (float)y0;
             p->x1 = (float)x1; p->y1 = (float)y1; p->col = abgr; p->w = (float)w; }
    pthread_mutex_unlock(&g_lk);
}

void jfHostText(const char *utf8, CGFloat x, CGFloat y, CGFloat size,
                uint32_t abgr, uint32_t shadowABGR, BOOL center) {
    if (!utf8 || !utf8[0]) return;
    if (!jfPrimOkCat(kJFBadCatText, x, y) || !isfinite((double)size) || size < 1 || size > 200) { g_badPrim++; return; }
    pthread_mutex_lock(&g_lk);
    JFHostPrim *p = jfHostSlot();
    if (p) {
        p->type = kJFHostText;
        p->x0 = (float)x; p->y0 = (float)y;
        p->size = (float)size; p->col = abgr; p->shadow = shadowABGR;
        p->center = center ? 1 : 0;
        snprintf(p->text, sizeof(p->text), "%s", utf8);
    }
    pthread_mutex_unlock(&g_lk);
}

// ★ v214.3：真实文字宽度。GPU 那条路是"每个字形位图宽 + 1px"，CoreText 那条路是
// CTLine 排版宽 —— 两套步进差 10~20%，取大的那个，宁可多留一像素也不能切字。
CGFloat jfHostTextWidth(const char *utf8, CGFloat size) {
    if (!utf8 || !utf8[0]) return 0;
    CGFloat w = jfImgTextSize(utf8, size).width;   // Metal 已删除，只用 CoreText 宽度
    if (w < 1) w = (CGFloat)strlen(utf8) * size * 0.5f;
    return w;
}

void jfHostPoly(const CGPoint *pts, int n, uint32_t abgr, BOOL fill, CGFloat w) {    if (!pts || n < 3) return;
    if (n > kJFHostMaxPoly) n = kJFHostMaxPoly;
    // ★ v222.3：多边形的任一顶点非法 → 整块丢掉（否则 bbox 会被拉到无穷大）
    for (int i = 0; i < n; i++) {
        if (!jfPrimOkCat(kJFBadCatPoly, pts[i].x, pts[i].y)) { g_badPrim++; return; }
    }
    pthread_mutex_lock(&g_lk);
    JFHostPrim *p = jfHostSlot();
    if (p) {
        p->type = kJFHostPoly;
        p->pn = n;
        p->fill = fill ? 1 : 0;
        p->col = abgr;
        p->w = (float)w;
        for (int i = 0; i < n; i++) { p->px[i] = (float)pts[i].x; p->py[i] = (float)pts[i].y; }
    }
    pthread_mutex_unlock(&g_lk);
}

// ★ v231：开放折线。jfHostPoly 无论 fill 与否都会 ClosePath，
//   用它画血环弧 = 圆弧 + 一条弦 = 用户截图里的"绿色叶片"。
void jfHostPolyline(const CGPoint *pts, int n, uint32_t abgr, CGFloat w) {
    if (!pts || n < 2) return;
    if (n > kJFHostMaxPoly) n = kJFHostMaxPoly;
    for (int i = 0; i < n; i++) {
        if (!jfPrimOkCat(kJFBadCatPoly, pts[i].x, pts[i].y)) { g_badPrim++; return; }
    }
    pthread_mutex_lock(&g_lk);
    JFHostPrim *p = jfHostSlot();
    if (p) {
        p->type = kJFHostPoly;
        p->pn = n;
        p->fill = 2;                 // 2 = 开放（绘制端不 ClosePath）
        p->col = abgr;
        p->w = (float)w;
        for (int i = 0; i < n; i++) { p->px[i] = (float)pts[i].x; p->py[i] = (float)pts[i].y; }
    }
    pthread_mutex_unlock(&g_lk);
}

// ★ v213.45：内容哈希。一帧里所有图元都一样（人没动、字没变）就不提交，
//   这样合成器那一帧完全不用做 —— 静止画面下开销直接归零。
// ★ v214.3：**按图元类型只哈希有用的那几个字节**。
//   原来是把整块 JFHostList 逐字节哈希（每个图元 ~620 字节，其中 512 字节是
//   给多边形预留的 px[64]/py[64]，绝大多数图元根本没用）。人多的时候一帧 500 个图元
//   = 每帧 300KB 的哈希，60 帧/秒就是 18MB/s —— 白烧 CPU，还占满 L1。
//   现在：普通图元只哈希前 40 字节；多边形按 pn 哈希点；文字按实际长度哈希。
static inline void jfHashAdd(uint32_t *h, const void *p, size_t n) {
    const uint8_t *b = (const uint8_t *)p;
    for (size_t i = 0; i < n; i++) { *h ^= b[i]; *h *= 16777619u; }
}

static uint32_t jfHashFrame(const JFHostList *l) {
    if (!l || l->n <= 0) return 0;
    uint32_t h = 2166136261u;
    for (int i = 0; i < l->n; i++) {
        const JFHostPrim *q = &l->p[i];
        jfHashAdd(&h, &q->type, sizeof(q->type));
        jfHashAdd(&h, &q->x0, sizeof(float) * 4);      // x0 y0 x1 y1
        jfHashAdd(&h, &q->col, sizeof(uint32_t));
        jfHashAdd(&h, &q->w, sizeof(float));
        if (q->type == kJFHostPoly) {
            jfHashAdd(&h, &q->pn, sizeof(int));
            jfHashAdd(&h, &q->fill, sizeof(int));
            int pn = q->pn > 0 ? q->pn : 0;
            if (pn > kJFHostMaxPoly) pn = kJFHostMaxPoly;
            jfHashAdd(&h, q->px, sizeof(float) * (size_t)pn);
            jfHashAdd(&h, q->py, sizeof(float) * (size_t)pn);
        } else if (q->type == kJFHostText) {
            jfHashAdd(&h, &q->size, sizeof(float));
            jfHashAdd(&h, &q->center, sizeof(int));
            jfHashAdd(&h, q->text, strlen(q->text) + 1);
        }
    }
    return h;
}

// ★ v214.0：主线程专用 —— 把画布裁到 r（画布坐标系），**只动 bounds/center，不动 transform/frame**
static void jfApplyCanvasRect(CGRect r) {
    if (!g_esp) return;
    CGFloat cw = (g_layerW > 8) ? g_layerW : g_canvasW;
    CGFloat ch = (g_layerH > 8) ? g_layerH : g_canvasH;
    if (cw < 8 || ch < 8) return;
    CGRect full = CGRectMake(0, 0, cw, ch);

    // 量化到 32 点，避免 bbox 每帧微动 → backing store 每帧重分配（那才是真掉帧）
    if (r.size.width > 0 && r.size.height > 0) {
        CGFloat q = 32.0;
        CGFloat x0 = floor(r.origin.x / q) * q, y0 = floor(r.origin.y / q) * q;
        CGFloat x1 = ceil((r.origin.x + r.size.width) / q) * q;
        CGFloat y1 = ceil((r.origin.y + r.size.height) / q) * q;
        r = CGRectMake(x0, y0, x1 - x0, y1 - y0);
    }
    r = CGRectIntersection(r, full);
    if (CGRectIsNull(r) || CGRectIsEmpty(r) || r.size.width < 8 || r.size.height < 8) r = full;
    // ★ v218.7：**不再"超过 55% 就退回整屏"**。
    //   这条规则的本意是"省的像素不多，反而要重分配"，但它把钱花错了地方：
    //   SpringBoard 每合成一帧，都要按**画布面积**把这块做一次 alpha 混合。
    //   874x402 点 @3x = 2622x1206 ≈ 316 万像素/帧，50Hz 就是 1.5 亿像素/秒 ——
    //   这才是"开着绘制游戏掉到 80 帧"最可能的账。宁可多一次 backing store 重分配
    //   （32 点量化后只有内容大改时才发生），也要把每帧合成面积压下来。
    //   现在只在"几乎满屏"(>92%) 时才退回整屏，否则就用内容外接矩形。
    if (r.size.width * r.size.height > full.size.width * full.size.height * 0.92) r = full;

    if (g_curValid && fabs(r.origin.x - g_curRect.origin.x) < 0.5 &&
        fabs(r.origin.y - g_curRect.origin.y) < 0.5 &&
        fabs(r.size.width - g_curRect.size.width) < 0.5 &&
        fabs(r.size.height - g_curRect.size.height) < 0.5) {
        g_canvasOfs = g_curRect;
        return;
    }
    g_curRect = r;
    g_curValid = YES;
    g_canvasOfs = r;

    g_esp.bounds = CGRectMake(0, 0, r.size.width, r.size.height);
    // 画布中心在"未旋转的画布坐标系"里的位移，转到父视图坐标后加到屏幕中心上
    CGPoint cc = CGPointMake(full.size.width * 0.5f, full.size.height * 0.5f);
    CGFloat dx = CGRectGetMidX(r) - cc.x;
    CGFloat dy = CGRectGetMidY(r) - cc.y;
    CGFloat a = (CGFloat)g_rotApplied * (CGFloat)M_PI / 180.0;
    CGFloat cs = cos(a), sn = sin(a);
    CGPoint sc = jfScreenCenter();
    g_esp.center = CGPointMake(sc.x + dx * cs - dy * sn, sc.y + dx * sn + dy * cs);
}

void jfHostCommit(void) {
    if (g_overlayHidden) return;          // ★ v217.9：整层隐藏时一个像素都不提交
    BOOL post = NO;
    static double sPendT = 0;
    static uint32_t sLastHash = 0;
    static uint32_t sLastHashPosted = 0;
    double now = CFAbsoluteTimeGetCurrent();
    pthread_mutex_lock(&g_lk);
    {
        uint32_t h = jfHashFrame(g_backP);
        if (h == sLastHash && g_pending == 0) { pthread_mutex_unlock(&g_lk); return; }  // 一模一样 → 不画
        // ★ v213.47：算这一帧"内容外接矩形"。SpringBoard 是拿整层去合成的，
        //   我们让画布只有内容那么大（原来整屏 874×402），合成面积直接从 100% 降到几个框的面积。
        if (g_backP && g_backP->n > 0) {
            float minx = 1e9f, miny = 1e9f, maxx = -1e9f, maxy = -1e9f;
            for (int i = 0; i < g_backP->n; i++) {
                const JFHostPrim *q = &g_backP->p[i];
                float x0 = q->x0, y0 = q->y0, x1 = q->x1, y1 = q->y1;
                if (q->type == kJFHostPoly) {
                    // ★ v214.0：poly 的 x0/y0/x1/y1 是 memset 出来的 0，
                    //   老代码拿它当起点 → 外接矩形永远被拉到 (0,0)，
                    //   于是"裁剪"永远等于整屏（又慢又裁不到）。必须从第一个点起算。
                    if (q->pn > 0) { x0 = x1 = q->px[0]; y0 = y1 = q->py[0]; }
                    for (int k = 0; k < q->pn; k++) {
                        if (q->px[k] < x0) x0 = q->px[k];
                        if (q->py[k] < y0) y0 = q->py[k];
                        if (q->px[k] > x1) x1 = q->px[k];
                        if (q->py[k] > y1) y1 = q->py[k];
                    }
                    // 线宽也算进去，否则描边被裁一半
                    float hw = q->w * 0.5f + 2.0f;
                    x0 -= hw; y0 -= hw; x1 += hw; y1 += hw;
                } else if (q->type == kJFHostText) {
                    // ★ v214.3：① 按真实字形步进量宽（GPU/CG 取大的那个，绝不低估）
                    //          ② center=YES 的字 x0 是**中心**，外接矩形要往左摊一半
                    //  老代码：宽度按 strlen*0.75 估（中文/等宽字永远估短）+ 不管 center →
                    //  居中名字的左边、右下角水印的右边都被裁掉一截。这就是"字显示不全"。
                    float tw = (float)jfHostTextWidth(q->text, q->size);
                    if (tw < q->size) tw = q->size;
                    if (q->center) { x0 -= tw * 0.5f; x1 = x0 + tw; }
                    else           { x1 = x0 + tw; }
                    y1 = y0 + q->size * 1.6f;
                } else if (q->type == kJFHostBox || q->type == kJFHostLine) {
                    float hw = q->w * 0.5f + 2.0f;
                    x0 -= hw; y0 -= hw; x1 += hw; y1 += hw;
                }
                if (x0 < minx) minx = x0;
                if (y0 < miny) miny = y0;
                if (x1 > maxx) maxx = x1;
                if (y1 > maxy) maxy = y1;
            }
            CGFloat pad = 24.0;
            CGRect r = CGRectMake(minx - pad, miny - pad, (maxx - minx) + pad * 2, (maxy - miny) + pad * 2);
            g_nextOfs = CGRectIntegral(r);
        } else {
            g_nextOfs = CGRectMake(0, 0, 8, 8);
        }
        // ★ v214.0：**只在内容占满屏幕时才降频**。
        //   内容小（几个框挤在中间）→ 合成面积本来就小，45Hz 无所谓，画得越顺越好；
        //   内容铺满（人多/大 FOV 圈/水印全在）→ 每帧都是一次全屏混合，降到 ~30Hz 换帧率。
        {
            CGFloat cw = (g_layerW > 8) ? g_layerW : g_canvasW;
            CGFloat ch = (g_layerH > 8) ? g_layerH : g_canvasH;
            if (cw > 8 && ch > 8) {
                CGFloat cov = (g_nextOfs.size.width * g_nextOfs.size.height) / (cw * ch);
                // ★ v222.3：clamp 一下，别让统计行出现 8917427% 这种鬼数字
                if (!isfinite((double)cov) || cov < 0) cov = 0;
                if (cov > 1.0) cov = 1.0;
                g_lastCoverage = (double)cov;
                // ★ v217.7：合成帧率分账。
                //   SpringBoard 每合成我们一帧，就要把这块面积混一次；面积越大越贵。
                //   大面积（>35% 屏）压到 ~33Hz，小面积（几个框）压到 ~50Hz。
                //   叠层本来就不需要跟游戏同帧率，肉眼几乎看不出，换来的是游戏那边的帧数。
                // ★ v230.8：**回滚到 33/50Hz**（v229.0 我把它松到 62/100Hz 是注销元凶）。
                //   跨进程叠层是 SpringBoard 每帧做整层混合，提交频率翻倍 = 合成负载翻倍；
                //   进对局时人多、覆盖接近 100%，SB 直接被压垮 → 注销屏幕。
                //   跟手/滞后问题不该靠提提交频率解决（那条要靠注入进程内画）。
                // ★ v284：小面积（几个框）50Hz → **60Hz**，跟手更紧；
                //   大面积仍 33Hz（v229.0 的 62/100 把 SpringBoard 压到注销，这条线不碰）。
                // ★ v295：大面积也提到 60Hz（用户："性能拉满、绘制不能有延迟"）。
                //   注意：v229.0 的 62/100 曾把 SpringBoard 压到注销，这里只到 60，和"小面积 60"同频。
                double minGap = 0.016;
                if (g_postMaxHz > 0.5) {
                    double hard = 1.0 / g_postMaxHz;
                    if (hard > minGap) minGap = hard;      // ★ v219.7 静默档：硬上限
                }
                if ((now - g_lastPostT) < minGap) {
                    pthread_mutex_unlock(&g_lk);
                    return;
                }
            }
        }
        sLastHash = h;
    }
    // 指针交换：ESP 线程写的那块变成"要画的"，另一块留给下一帧写
    JFHostList *t = g_frontP; g_frontP = g_backP; g_backP = t;
    // ★ v213.35：pending 看门狗。以前主线程一忙（或队列被吞），g_pending 卡在 1，
    //   之后每一帧都不再 setNeedsDisplay → 画面**冻结在最后一帧**（视角还在动，
    //   看上去就是"绘制冻住了还跟着视角跑"）。超过 0.3 秒强制重投。
    if (!g_pending || (now - sPendT) > 0.3) { g_pending = 1; sPendT = now; g_pendSince = now; post = YES; }
    g_lastPostT = now;
    __atomic_add_fetch(&g_postCount, 1, __ATOMIC_RELAXED);
    (void)sLastHashPosted;
    pthread_mutex_unlock(&g_lk);
    if (!post) return;

    // ★ v220.2：**主线程队列只允许有一个待执行任务**。
    //   以前背景运行时主线程可能被系统延后服务，而我们每帧都 dispatch 一个块 →
    //   队列越堆越长（几百个块、每个都持有对象），表现为"玩一会儿越来越卡 / 内存慢慢涨"。
    //   现在：已有排队就跳过，等它执行时自然会取到**最新**那一帧（块里读的是 g_frontP）。
    if (__atomic_exchange_n(&g_mainQueued, 1, __ATOMIC_SEQ_CST)) {
        __atomic_add_fetch(&g_postCoalesced, 1, __ATOMIC_RELAXED);
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        __atomic_store_n(&g_mainQueued, 0, __ATOMIC_SEQ_CST);
        pthread_mutex_lock(&g_lk);
        g_pending = 0;
        int fn = g_frontP ? g_frontP->n : 0;
        CGRect wantRect = g_nextOfs;          // ★ v214.0：在锁里取，别跨线程读 CGRect（会撕裂）
        pthread_mutex_unlock(&g_lk);
        // ★ v213.46：**空帧就把画布藏起来**。
        //   SpringBoard 对我们这层（level 1e7，全屏透明）是每帧都要合成一遍的，
        //   哪怕内容没变 —— 2622×1206 的全屏混合 ≈ 每秒上亿像素。
        //   没有图元时 hidden=YES，合成器直接跳过，这一刀比降帧有效得多。
        if (g_esp) {
            if (fn <= 0) g_jfEmptyCommits++; else g_jfEmptyCommits = 0;
        BOOL wantHidden = (g_jfEmptyCommits >= 8);
            if (g_esp.hidden != wantHidden) g_esp.hidden = wantHidden;
            // ★ v224.0：**空帧连整扇窗一起藏**。
            //   fps-cost 的结论：我们只藏了画布（子视图），窗口 g_drawWin 从建窗起
            //   就是整屏 393×852 常驻，SpringBoard 每个屏幕刷新都要给它走一遍整屏合成
            //   （3.16M px @120Hz ≈ 3.79 亿 px/s），跟有没有内容无关。
            //   这就是"0 框 0 骨、我们 CPU 0%、游戏却只有八十多帧"的真因。
            //   isHidden=YES 是唯一正确答案（降 level 要重走跨进程注册、不注册等于自废）。
            if (g_drawWin && g_drawWin.hidden != wantHidden) {
                g_drawWin.hidden = wantHidden;
                g_hiddenWin = wantHidden;
            }
            if (!wantHidden) {
                jfApplyCanvasRect(wantRect);            // ★ v214.0：bounds+center，绝不碰 frame
                // Metal 分支已删除：永远走 CoreGraphics
                [g_esp setNeedsDisplay];

            }
        }
    });
}

// 清屏一次（功能全关/停画时用，否则最后一帧就冻在屏幕上）
void jfHostClearOnce(void) {
    jfHostBegin();
    jfHostCommit();
}

// ★ v217.9：把宿主窗整层藏起来 / 放回来。
//   只是 hidden=YES，不动注册、不拆窗口 —— 所以随时能恢复，也不会重蹈"反复注册 SpringBoard"的坑。
void jfHostSetAllHidden(BOOL hidden) {
    dispatch_block_t apply = ^{
        g_overlayHidden = hidden ? YES : NO;
        if (g_drawWin)  g_drawWin.hidden  = hidden ? YES : NO;
        if (g_esp)      g_esp.hidden      = hidden ? YES : NO;
        if (g_touchWin) g_touchWin.hidden = hidden ? YES : !g_ballEnabled;
        if (g_ball)     g_ball.hidden     = hidden ? YES : NO;
        if (g_menu)     g_menu.hidden     = hidden ? YES : !g_menuVisible;
    };
    if ([NSThread isMainThread]) apply();
    else dispatch_async(dispatch_get_main_queue(), apply);
}

// ─────────────────────────────────────────────────────────────────────
//  自检
// ─────────────────────────────────────────────────────────────────────
void jfHostSelfTest(void) {
    CGFloat W = g_canvasW, H = g_canvasH;
    if (W < 8 || H < 8) return;

    // ★ v217.7：把这张自检图做成"画布标尺"。
    //   目的很单一：**一眼看出画布坐标和屏幕像素是不是 1:1**。
    //   · 绿外框正好贴屏幕四边  → 坐标映射对
    //   · 外框比屏幕小/大一圈    → 画布尺寸或裁剪矩形错（框就会整体偏移/缩放）
    //   · 外框是斜的/转了 90°    → 旋转 g_rotApplied 用错（横竖屏判断）
    //   · 中心十字不在准心         → 画布中心偏移（g_canvasOfs / 居中计算错）
    jfHostStrokeRect(1.0, 1.0, W - 1.0, H - 1.0, 0xFF30C040u, 3.0);

    // 每 100 单位一条细网格（越界不画）
    for (CGFloat x = 100; x < W - 4; x += 100) {
        jfHostStrokeLine(x, 2, x, H - 2, 0x3030C040u, 1.0f);
    }
    for (CGFloat y = 100; y < H - 4; y += 100) {
        jfHostStrokeLine(2, y, W - 2, y, 0x3030C040u, 1.0f);
    }
    // 四角 L 型（长度固定 40，不受画布大小影响 → 能看出是否被缩放）
    CGFloat L = 40.0;
    const CGFloat cx4[4] = { 0, W, 0, W };
    const CGFloat cy4[4] = { 0, 0, H, H };
    for (int i = 0; i < 4; i++) {
        CGFloat cx = cx4[i], cy = cy4[i];
        CGFloat dx = (cx == 0) ? L : -L;
        CGFloat dy = (cy == 0) ? L : -L;
        jfHostStrokeLine(cx, cy, cx + dx, cy, 0xFFFF40FFu, 3.0f);
        jfHostStrokeLine(cx, cy, cx, cy + dy, 0xFFFF40FFu, 3.0f);
    }

    // 中心十字（必须压在准心上）
    jfHostStrokeLine(W * 0.5 - 36, H * 0.5, W * 0.5 + 36, H * 0.5, 0xFFFFFF00u, 2.0);
    jfHostStrokeLine(W * 0.5, H * 0.5 - 36, W * 0.5, H * 0.5 + 36, 0xFFFFFF00u, 2.0);

    // 扫描线（确认"画面在动、并且方向是横向"）
    static double t0 = 0;
    if (t0 <= 0) t0 = CFAbsoluteTimeGetCurrent();
    double t = CFAbsoluteTimeGetCurrent() - t0;
    CGFloat y = (CGFloat)fmod(t * 260.0, (double)H);
    jfHostFillRect(0, y, W, y + 6.0, 0xFF2020E0u);

    char buf[160];
    snprintf(buf, sizeof(buf), "canvas %.0fx%.0f rot=%d layer %.0fx%.0f ofs %.0f,%.0f",
             (double)W, (double)H, g_rot, (double)g_layerW, (double)g_layerH,
             (double)g_canvasOfs.origin.x, (double)g_canvasOfs.origin.y);
    jfHostText(buf, 12, 12, 14, 0xFFFFFFFFu, 0xFF000000u, NO);
    jfHostText("(0,0)", 12, 30, 12, 0xFF30C040u, 0xFF000000u, NO);
    snprintf(buf, sizeof(buf), "%.0fx%.0f", (double)W, (double)H);
    jfHostText(buf, W - 90, H - 30, 12, 0xFF30C040u, 0xFF000000u, NO);
}

// ══════════════════════════════════════════════════════════════════
//  防录屏（secure UITextField 画布），两扇窗各一份
// ══════════════════════════════════════════════════════════════════
@interface JFSecureTextField : UITextField
@end
@implementation JFSecureTextField
- (BOOL)canBecomeFirstResponder { return NO; }
@end

@interface JFSecureHost : UIView
@property (nonatomic, strong) UITextField *tf;
@property (nonatomic, strong) UIView *canvas;
@property (nonatomic, strong) UIView *overlay;
@end

@implementation JFSecureHost
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = UIColor.clearColor;
        _tf = [[JFSecureTextField alloc] initWithFrame:self.bounds];
        _tf.secureTextEntry = YES;
        _tf.userInteractionEnabled = NO;
        _tf.backgroundColor = UIColor.clearColor;
        _tf.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:_tf];
        [self layoutIfNeeded];          // canvas 是懒建的，先逼它出来
        // ★ v224.1：**必须按类名找 `_UITextLayoutCanvasView`**。
        //   以前是 `_tf.subviews.firstObject`（猜的）—— 多数版本拿到的是
        //   `_UITextFieldContentView` 或别的内部视图，内容根本没进 secure canvas，
        //   于是"防录屏"等于没开。DarkSpeed 的 DSBridge.mm:1029-1049 就是按类名逐个比。
        _canvas = nil;
        for (UIView *v in _tf.subviews) {
            NSString *cn = NSStringFromClass([v class]);
            if ([cn isEqualToString:@"_UITextLayoutCanvasView"] ||
                [cn isEqualToString:@"_UITextFieldCanvasView"]) {
                _canvas = v;
                break;
            }
        }
        if (!_canvas) _canvas = _tf.subviews.firstObject;   // 兜底：至少别崩
        _canvas.userInteractionEnabled = YES;
        _canvas.clipsToBounds = NO;
        // ★ v224.1：真正的打码杠杆是 **CALayer.securityMode**（CALayer 没有 secure 属性！），
        //   `_UITextLayoutCanvasView` 就是靠它被 WindowServer 打码的。
        jfSetSecurityModeChain(_canvas);
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    _tf.frame = self.bounds;
    _canvas.frame = _tf.bounds;
    _overlay.frame = _canvas.bounds;
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (!self.userInteractionEnabled || self.hidden || self.alpha < 0.01f) return nil;
    if (!CGRectContainsPoint(self.bounds, point)) return nil;
    if (_overlay && _overlay.superview) {
        CGPoint p = [_overlay convertPoint:point fromView:self];
        return [_overlay hitTest:p withEvent:event];
    }
    return nil;
}
@end

static JFSecureHost *g_secDraw = nil;
static JFSecureHost *g_secTouch = nil;

static void jfSecureAttachWindow(UIWindow *win, JFSecureHost *__strong *slot) {
    if (!win || !slot) return;
    UIView *root = win.rootViewController.view;
    if (!root) return;
    if (!*slot) {
        JFSecureHost *h = [[JFSecureHost alloc] initWithFrame:win.bounds];
        h.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [win addSubview:h];
        *slot = h;
    }
    JFSecureHost *h = *slot;
    h.frame = win.bounds;
    h.overlay = root;
    // ★ v224.9：**把内容真正搬进 secure canvas**，并把每一步写进日志。
    //   录屏和截图走同一个 secure 判定（用户指出来的），所以只要这一层真生效，
    //   两者一起防住 —— 不需要分开处理。
    BOOL isTF = [NSStringFromClass([h.tf class]) length] > 0;
    NSString *canvasName = NSStringFromClass([h.canvas class]);
    BOOL canvasIsSecure = [canvasName isEqualToString:@"_UITextLayoutCanvasView"] ||
                          [canvasName isEqualToString:@"_UITextFieldCanvasView"];
    if (root.superview != h.canvas) {
        root.frame = h.canvas.bounds;
        root.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [h.canvas addSubview:root];
    }
    [h setNeedsLayout];
    [h layoutIfNeeded];
    static int sLogN = 0;
    if (sLogN < 4) {
        sLogN++;
    }
}


// ══════════════════════════════════════════════════════════════════
// ★ v224.1：**录屏/截图检测兜底**（公开 API，100% 可靠）
//
//   为什么必须有它：secure18 把 iOS 18.6 的 QuartzCore/UIKitCore 类表 dump 出来核实，
//   secure 跨 context 要靠宿主 SpringBoard 的 `CALayerHost.inheritsSecurity` 透传，
//   而那个层在 SB 进程里、我们碰不到 —— 所以"远程合成 + secure"这条路本来就不保证生效。
//   而这套检测**不依赖 WindowServer 打码**：发现被录/被截，直接把自己藏起来。
//   抖音/银行 App 全是这么干的。
// ══════════════════════════════════════════════════════════════════
static BOOL g_capGuardOn = NO;
static BOOL g_capHidden = NO;

static void jfCaptureHide(BOOL hide) {
    if (g_capHidden == hide) return;
    g_capHidden = hide;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_drawWin)  g_drawWin.hidden  = hide;
        if (g_touchWin) g_touchWin.hidden = hide;
    });
}

static void jfCaptureCheck(void) {
    if (!g_capGuardOn) return;
    BOOL captured = NO;
    @try { captured = [UIScreen mainScreen].isCaptured; } @catch (__unused NSException *e) {}
    jfCaptureHide(captured);
}

void jfStartCaptureGuard(void) {
    if (g_capGuardOn) return;
    g_capGuardOn = YES;
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:UIScreenCapturedDidChangeNotification object:nil queue:nil
                usingBlock:^(__unused NSNotification *n) { jfCaptureCheck(); }];
    [nc addObserverForName:UIApplicationUserDidTakeScreenshotNotification object:nil queue:nil
                usingBlock:^(__unused NSNotification *n) {
        // 截图：闪一下再恢复（否则截图里还有我们的框）
        jfCaptureHide(YES);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ jfCaptureCheck();
                           if (![UIScreen mainScreen].isCaptured) jfCaptureHide(NO); });
    }];
}

void jfSecureSetEnabled(BOOL on) {
    // ★ v222.8：**防录屏以前完全没用，因为 context 的 secure 是"创建时"决定的**。
    //   `_shouldCreateContextAsSecure` 只在向 SpringBoard 注册画布那一刻被问一次；
    //   这里以前只改了一个 BOOL 再设 UITextField 的 secureTextEntry（我们的内容根本不在
    //   UITextField 里），于是录屏/截图照样录到框。
    //   现在：值变了就**重建画布 context**，让注册流程重新问一次 → 真正变成 secure context。
    BOOL want = on ? YES : NO;
    BOOL changed = (g_secureCtx != want);
    jfHostSetSecureContext(want);
    dispatch_async(dispatch_get_main_queue(), ^{
        jfSecureAttachWindow(g_drawWin, &g_secDraw);
        jfSecureAttachWindow(g_touchWin, &g_secTouch);
        if (g_secDraw) g_secDraw.tf.secureTextEntry = on ? YES : NO;
        if (g_secTouch) g_secTouch.tf.secureTextEntry = on ? YES : NO;
        if (on) {                          // ★ v223.7：layer 级 secure（见上面注释）
            jfSecureLayerOf(g_drawWin);  jfSecureLayerOf(g_drawWin.rootViewController.view);
            jfSecureLayerOf(g_touchWin); jfSecureLayerOf(g_touchWin.rootViewController.view);
            jfSecureLayerOf(g_esp);
        }
        if (changed && jfHostFullyRegistered()) {
            // ★ v228.17：**只有"本来就注册成功过"才重注册**。
            //   以前只要开关状态变了（包括启动时从持久化恢复）就无条件往 SpringBoard 发一次，
            //   而每次失败都是在 SB 里建半个 controller —— 叠两次 SB 就挂（用户"一进对局就注销"）。
            [[JFESP shared] registerHostWindowsNow];
        } else {
        }
    });
}
