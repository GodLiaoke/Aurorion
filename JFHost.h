//
//  JFHost.h  ★ v213.27 —— 照直装 tgpa_wrapper.mm 的"一根视图树"结构
//
//  直装（05_直装/阿波罗排版_源码/src/tgpa_wrapper.mm:1023）：
//      [gHost addSubview:gESP];   // 底
//      [gHost addSubview:gRoot];  // 菜单
//      [gHost addSubview:gBall];  // 顶（最后加 → 永远在上面）
//
//  我们这版把它落成：
//      唯一 UIWindow（JFHostWindow，不抢 key，hitTest 直接问 gHost）
//        └─ g_host（JFHostView）
//           ├─ g_esp   ESP 画布（自身 90°，userInteractionEnabled=NO）
//           ├─ g_menu  JFLuminMenuView（全屏，面板自己转 90°，开关只切 hidden）
//           └─ g_ball  JFBallView（球本体大小，最后 addSubview）
//
//  ★ v213.29：拆成两扇窗，但球/菜单仍是一根树。
//    A 绘制窗：全屏、_ignoresHitTest=YES、hitTest=nil → 只画，从不吃触摸
//    B 交互窗：**贴着**球/面板的矩形（跟着球走），球最后 addSubview → 永远在菜单上面
//  为什么不能合成一扇全屏交互窗：我们是别的进程把 CAContext 注册给 SB，
//  全屏交互窗会把整屏触摸都收走（直装能做是因为它就在游戏进程里）。
//
#ifndef JFHost_h
#define JFHost_h

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

// ── 画布 ────────────────────────────────────────────────────────────
void     jfHostSetCanvas(CGFloat w, CGFloat h);   // 游戏窗口 bounds（点，如 874x402）
void     jfHostSetRotation(int deg);              // 竖场景画横屏：90 / 270
CGFloat  jfHostWidth(void);
CGFloat  jfHostHeight(void);
int      jfHostRotation(void);
double   jfHostWindowLevel(void);                 // A 绘制窗层级（只画，不吃触摸）
double   jfTouchWindowLevel(void);                // B 交互窗层级（贴身球/面板）

// ── 建窗 + 注册（必须在起爆 ds_run 之前调一次）───────────────────────
BOOL     jfHostPrepare(void);        // 建窗/建树/拿 contextId/注册/预热 backing store
BOOL     jfBallPrepare(void);        // 兼容旧调用：现在就是 jfHostPrepare（没有单独的球窗）
BOOL     jfBallReady(void);
BOOL     jfBallSetEnabled(BOOL on); // 起爆成功后由 app 开关打开；关掉=隐藏球+菜单（窗口不关）
BOOL     jfBallEnabled(void);
BOOL     jfBallMenuShow(BOOL on);
BOOL     jfBallMenuVisible(void);
BOOL     jfBallMenuReady(void);
uint32_t jfBallMenuContextId(void);  // 和 jfHostContextId 同一个（一根视图树）
uint32_t jfBallContextId(void);
// ★ v213.23：球本体直径（实时，40~120；触摸区按 88 起步供三指用）
void     jfHostRelayout(void);
void     jfHostForceCommit(void);   // ★ v44：强制下一帧提交（首帧必出用）       // 手动重排交互窗（菜单/球大小/画布变化后）
void     jfBallSetSide(CGFloat side);
CGFloat  jfBallSideValue(void);
BOOL     jfHostReady(void);          // 窗口 + contextId 都拿到了
BOOL     jfHostRegistered(void);     // 注册调用发出去了（私有 API 无返回值）
uint32_t jfHostContextId(void);
uint64_t jfHostLayer(void);
void     jfHostMarkRegistered(void); // 远程补注册成功后标一下（日志用）
void     jfSecureSetEnabled(BOOL on);// 防录屏：secure UITextField 画布（直装版同款）
unsigned jfHostDrawCount(void);      // drawRect 被调用次数（判断 CA 有没有真的画）
void     jfHostRelease(void);        // 收摊（调试用；正常不调）

// ── 显示列表（ESP tick 线程写，主线程 drawRect 画）──────────────────
void jfHostBegin(void);
void jfHostFillRect(CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1, uint32_t abgr);
void jfHostStrokeRect(CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1,
                      uint32_t abgr, CGFloat w);
void jfHostStrokeLine(CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1,
                      uint32_t abgr, CGFloat w);
void jfHostText(const char *utf8, CGFloat x, CGFloat y, CGFloat size,
                uint32_t abgr, uint32_t shadowABGR, BOOL center);
/// ★ v214.3：文字的**真实宽度**（GPU 图集步进 / CoreText 取大的那个）。
/// 右对齐排版、裁剪框都用它 —— 以前两处各用各的估算，水印和居中名字永远被切。
CGFloat jfHostTextWidth(const char *utf8, CGFloat size);
// ★ v213.20：多边形（≤24 点）。六边形血条 / 头圈 / FOV 圈 / 血环都走它
void jfHostPoly(const CGPoint *pts, int n, uint32_t abgr, BOOL fill, CGFloat w);
/// ★ 开放折线（不 ClosePath）—— 画弧/半圈必须用这个，
///   否则 jfHostPoly 会自动把首尾连起来，弧就变成"叶片"。
void jfHostPolyline(const CGPoint *pts, int n, uint32_t abgr, CGFloat w);
void jfHostCommit(void);             // 提交这一帧（内部 setNeedsDisplay）

// 自检图形（红条横扫 / 绿边框 / 青十字），v255 那套判据原样搬过来
void jfHostSelfTest(void);

/// ★ v213.35：清屏一次（停画/功能全关时用；否则最后一帧冻在屏幕上）
void jfHostClearOnce(void);
/// ★ v217.9：整层隐藏/恢复（A/B 验帧率；隐藏时提交短路，SpringBoard 不再合成我们）
void jfHostSetAllHidden(BOOL hidden);
BOOL jfHostOverlayHidden(void);
/// ★ v218.7：上一帧画布占整屏的比例（1.0 = 整屏混合，越小越省合成）
double jfHostCoverage(void);
/// ★ v219.7：合成帧率硬上限（0=不限制）。静默档用 15Hz。
void     jfHostSetMaxPostHz(double hz);
/// ★ v220.2：因"主线程已有排队"被合并掉的帧数（长期运行看这个涨得快不快）
unsigned jfHostPostCoalesced(void);
/// ★ v213.35：这一帧因为超过图元上限被丢掉的条数（>0 说明有东西没画出来）
unsigned jfHostDropCount(void);
/// ★ v222.3：坐标非法被丢掉的图元数（>0 说明有坏相机/坏坐标参与投影）
unsigned jfHostBadPrimCount(void);
/// ★ v227.7：第一个坏图元的坐标 + 累计次数（诊断用）
void jfHostBadPrimSample(CGFloat *x, CGFloat *y, int *n);
/// ★ v228.12：坏图元**按调用者分类** —— fill/box/line/text/poly/arc
///   统计行里 `坏图元=N` 是累计值（从不重置）；分类值是"谁在送垃圾坐标"的唯一答案。
int         jfHostBadPrimCatCount(void);
const char *jfHostBadPrimCatName(int idx);
void        jfHostBadPrimCatStat(int idx, unsigned *count, CGFloat *x, CGFloat *y);
/// ★ v224.0：强制下一帧重画（回前台时用；否则哈希"没变"会让我们不画，屏幕停在旧图）
void     jfHostForceNextFrame(void);
/// ★ v224.1：录屏/截图检测兜底（公开 API，不依赖 WindowServer 打码）
void     jfStartCaptureGuard(void);
/// ★ v225.8：A（绘制窗）/B（球窗）分别的注册状态 —— 不能"一个成功就算都成功"
void     jfHostMarkRegA(BOOL v);
void     jfHostMarkRegB(BOOL v);
BOOL     jfHostRegA(void);
BOOL     jfHostRegB(void);
BOOL     jfHostFullyRegistered(void);
/// ★ v226.6：本地同步注册（dlopen 直调，不碰 SB 进程，不会注销屏幕）
BOOL     jfHostRegisterLocalNow(NSString *why);
/// ★ v224.0：当前是否整窗隐藏（0 图元时会连窗一起藏，省掉 SpringBoard 整屏合成）
BOOL     jfHostWindowHidden(void);
/// ★ v224.0：宿主窗注册时用的 SpringBoard pid（去重依据）
int      jfHostRegSbPid(void);
unsigned jfHostPostCount(void);
unsigned jfHostLastCount(void);
void jfHostHoldLast(void);
void jfHostSetSecureContext(BOOL on);
BOOL jfHostSecureContext(void);

/// ★ v213.39：主线程一帧绘制耗时（ms，EMA）
double jfHostDrawMs(void);

#endif /* JFHost_h */
