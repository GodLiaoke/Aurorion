//
//  JFUI.h  （v148 新增）
//
//  远程 UIKit 的"唯一正确姿势"。
//
//  ── 为什么要有这个文件 ────────────────────────────────────────────
//  v136~v147 一直是两个症状：**开 ESP 就注销** + **屏幕上什么都没有**。
//  v148 在读 08_DarkSpeed/darksword/DSBridge.mm（同一套 RemoteCall、同一台 iOS）
//  的成品实现里找到了答案，两条都是硬事实：
//
//  ① 注销 = 撞了 CA 的主线程断言。
//     我们在 SpringBoard 里发 UIKit 消息的那条线程是 RemoteCall 劫持来的**杂线程**，
//     UIView 的 init / 改 frame / addSubview 会进 CoreAnimation，
//     CA_ASSERT_MAIN_THREAD_TRANSACTIONS 一断言就是 abort → SpringBoard 被杀 → 注销。
//     RemoteCall 自带的 `doRemoteCallSyncOnMainThread:` **不能**用来绕：
//     iOS 17 上 `task->threads.next` 常常是 RemoteCall 自己新建的那条 pthread 而不是主线程，
//     用它照样断言。
//     ⇒ 正解：在**我们的线程**上把 NSInvocation 组好（target/selector/参数全塞进去），
//       再用 `performSelectorOnMainThread:invoke` 同步丢给 SpringBoard 真主线程执行。
//       参数走 NSInvocation 的 setArgument:，所以 **CGRect / double / 结构体也能传**，
//       不再需要当年那条"借 CAMetalDrawable 灌 d0-d3"的自杀路线。
//
//  ② 没效果 = 画布挂错了地方。
//     以前是 `windows[count-1]`（随便一个已有窗口）→ 那个窗口可能隐藏、1x1、在屏幕外。
//     ⇒ 正解：自己建一个 UIWindow，
//         scene      = SBMainWorkspace.sharedInstance.mainWindowScene
//         windowLevel= 10000010（DarkSpeed 验证过的层级，压在所有 App 之上）
//         frame      = scene.coordinateSpace.bounds（当前方向，横屏就是横屏）
//       再往这个窗口里挂容器，容器里挂方框。
//
//  ③ 两条配套铁律（不遵守照样崩）：
//     · 工厂方法（+[UIColor redColor] / +[NSValue ...]）返回的是 autoreleased 对象，
//       **跨主线程回合之前必须先 retain**，否则下一回合就是"对着已死对象发消息" → SIGBUS。
//     · 远程 UIView **永远不要 release**：dealloc 一样会撞主线程断言。
//       只 removeFromSuperview + setHidden:1，泄漏几 KB 的视图树换 SpringBoard 活着。
//

#ifndef JFUI_h
#define JFUI_h

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "TaskRop/RemoteCall.h"

// trojanMem 里的两块暂存区（和旧的 0x0/0x40 错开，互不踩）
#define JFUI_SCRATCH_ARGS    0x800
#define JFUI_SCRATCH_RESULT  0xC00

// ★ v163: 一整块 0x1000 的“目标进程暂存块”，所有硬编码偏移都必须落在这块里。
//   为什么一定要过这层：RemoteCall 在 iOS16 兜底路径下 trojanMem 可能是**栈快照区**
//   （trojanMemIsStackFallback），写 0x800 就是往 SpringBoard 某条线程的活栈帧上写 → abort。
//   另外 vendor 的 remote_alloc_str 在兜底模式下会从 offset 0 往上切片写字符串，
//   我们的固定偏移会和它重叠。
//   ⇒ 正常 mmap 路径：块首 = trojanMem（0x0..0xFFF，仍避开 jfSetFrameData 用的 0x0/0x40）
//   ⇒ 栈兜底路径：块首 = 目标里 malloc(0x1000) 的一块，绝不再碰 trojanMem
//   内部布局（块内偏移）：0x000 旧 frame 字节 / 0x040 旧类型串 / 0x100 字符串 /
//                          0x200 触摸 objCType / 0x300 触摸 CGPoint /
//                          0x800 invocation 参数 / 0xC00 invocation 返回值
uint64_t jfUIScratchBuffer(RemoteCall *rc, size_t off, size_t len);   // 越界/不可用返回 0

// ★ v163: 远程调用的串行锁（递归）。同一台 RemoteCall 的目标线程只能有一个调用者，
//   两个线程同时 remote_msg = 目标线程状态被两边踩 → SpringBoard 直接崩。
//   JFTouch 之类不经过 jfUIInvoke 的模块必须自己加这一层。
void jfUILock(void);
void jfUIUnlock(void);

// HUD 窗口层级：DarkSpeed/TrollSpeed 同款，压住所有 App
#define JFUI_WINDOW_LEVEL    10000010.0

typedef struct {
    const void *bytes;
    size_t      size;
} JFUIArg;

static inline JFUIArg jfUIArg(const void *p, size_t n) { JFUIArg a; a.bytes = p; a.size = n; return a; }

#pragma mark - 基础

/// SpringBoard 重启（pid 变了）返回 YES：调用方要把缓存的视图/invocation 全部丢掉
BOOL     jfUIResetIfNeeded(RemoteCall *rc);
uint64_t jfUISel(RemoteCall *rc, const char *name);
uint64_t jfUICls(RemoteCall *rc, const char *name);

/// 远程调用还活着吗（RemoteCall 哑掉时 trojanMem 会归 0）
static inline BOOL jfUIAlive(RemoteCall *rc) { return rc && rc.trojanMem != 0; }

#pragma mark - 在主线程上调用（任意参数类型）

BOOL jfUIInvoke(RemoteCall *rc, uint64_t target, uint64_t sel,
                const JFUIArg *args, int nargs,
                void *result, size_t resultSize);

/// 无参 —— 返回 YES 表示这条调用"发出去了且 RemoteCall 还活着"
BOOL jfUIInvokeNoArg(RemoteCall *rc, uint64_t target, const char *sel);

/// 一个对象参数（addSubview: / setBackgroundColor: / setText: / setWindowScene: …）
BOOL jfUISetObj(RemoteCall *rc, uint64_t target, const char *sel, uint64_t obj);

BOOL jfUISetU64(RemoteCall *rc, uint64_t target, const char *sel, uint64_t v);
BOOL jfUISetDouble(RemoteCall *rc, uint64_t target, const char *sel, double v);
BOOL jfUISetRect(RemoteCall *rc, uint64_t target, const char *sel, CGRect r);

uint64_t jfUIGetObj(RemoteCall *rc, uint64_t target, const char *sel);
uint64_t jfUIGetU64(RemoteCall *rc, uint64_t target, const char *sel);
BOOL     jfUIGetRect(RemoteCall *rc, uint64_t target, const char *sel, CGRect *out);

/// 几何：setCenter:（CGPoint）/ setTransform:（CGAffineTransform）
/// v184：射线/预警要画斜线、要转箭头，靠这两个。参数是结构体，走 NSInvocation 安全。
BOOL jfUISetCenter(RemoteCall *rc, uint64_t target, CGPoint c);
BOOL jfUISetTransform(RemoteCall *rc, uint64_t target, CGAffineTransform t);

/// 工厂方法 + 立即 retain（跨回合安全）
uint64_t jfUIColorRetained(RemoteCall *rc, const char *colorSel);
/// -[UIColor CGColor]（要拿回来给 CALayer 用）
uint64_t jfUIColorCGColor(RemoteCall *rc, uint64_t color);
/// 远程 NSString（retain 过，调用方负责在用完后 release；也可以干脆不 release）
uint64_t jfUIString(RemoteCall *rc, const char *utf8);
void     jfUIRetain(RemoteCall *rc, uint64_t obj);
void     jfUIRelease(RemoteCall *rc, uint64_t obj);

/// alloc（杂线程安全）+ init（主线程）
uint64_t jfUINewOnMain(RemoteCall *rc, const char *clsName);

#pragma mark - 每帧的 setFrame 快路

// 一条 NSInvocation 反复喂 CGRect：每帧只要 1 次 remote_write + 2 条消息，
// 而且**主线程**，不会撞 CA 断言。
typedef struct {
    uint64_t inv;      // 目标进程里的 NSInvocation（已 retain）
    uint64_t target;   // ★ v163: 这条 invocation 绑的视图（重建判定用，否则每建一次就泄漏一个远程对象）
    int      pid;      // 属于哪个 SpringBoard
    int      seq;      // 已 post 的帧数（每 8 帧插一帧同步，把主线程队列排空）
    int      failed;   // 连续失败次数
    // ★ v213：ring[] —— 一条 invocation 反复用会被"两帧同时写参数区"撕成 NaN。
    //   这里每视图预备 4 条，轮流用：一条在排队时，另外三条的字节是干净的；
    //   每 8 帧再强制同步一次把队列排空。既不阻塞（不会 5s 超时把 SB 线程搞坏），
    //   又不会出现半帧的 CGRect。
    uint64_t ring[4];
    int      ri;
} JFFrameInv;

BOOL jfUIFrameInit(RemoteCall *rc, JFFrameInv *fi, uint64_t target, const char *sel);
BOOL jfUIFrameSet(RemoteCall *rc, JFFrameInv *fi, CGRect r);

/// ★ v162：异步版 —— waitUntilDone = 0，发出去就返回，不等 SpringBoard 主线程。
/// 为什么：每帧的 setFrame 走同步时，SpringBoard 主线程一忙（CA 提交、游戏在前台、
/// 锁屏/切后台动画）就会把我们整条 tick 卡住，框直接停住不动 —— 这就是"完全跟不上"。
/// 异步最多丢一帧位置（下一帧就补上），但永远不会卡住我们。
BOOL jfUIFramePost(RemoteCall *rc, JFFrameInv *fi, CGRect r);

#pragma mark - v184：仿射变换快路（斜线 / 转动箭头）

// 为什么又一个快路：CALayer 的 affineTransform 是**结构体**参数（48 字节），
// 不需要现造 NSValue（每帧造一个 = 每帧泄漏一个远程对象），也不需要建池。
// 一条 NSInvocation 建一次，之后每帧只要 remote_write + setArgument + perform
// = 2 条远程消息，和 setFrame 快路同价。射线/预警全靠它才敢每帧推。
typedef struct {
    uint64_t inv;      // 目标进程里的 NSInvocation（已 retain）
    uint64_t target;   // 绑的 CALayer（重建判定用）
    int      pid;
    int      seq;
    int      failed;
    uint64_t ring[4];   // ★ v213：同上（仿射变换 48 字节，更需要隔离）
    int      ri;
} JFAffineInv;

/// sel 传 "setAffineTransform:"（CALayer）
BOOL jfUIAffineInit(RemoteCall *rc, JFAffineInv *ai, uint64_t layer, const char *sel);
BOOL jfUIAffinePost(RemoteCall *rc, JFAffineInv *ai, CGAffineTransform t);

#pragma mark - HUD 窗口

typedef struct {
    uint64_t window;      // SpringBoard 里的 UIWindow
    uint64_t container;   // 窗口里那个全屏容器 UIView
    uint64_t scene;       // SBMainWorkspace.mainWindowScene
    CGRect   bounds;      // ★ 画布尺寸（已经换算成游戏方向；ESP 的投影用这个宽高）
    CGRect   sceneBounds; // 场景原始尺寸（可能是竖的，因为 SpringBoard 自己不转）
    int      rot;         // 容器旋转角度 0/90/180/270（场景是竖的才用得上）
    int      pid;         // 属于哪个 SpringBoard
    // ── v184：过录屏（secure UITextField 画布）──────────────────────
    uint64_t secure;      // 那个 UITextField（secureTextEntry）
    uint64_t canvas;      // secure 的子视图（_UITextLayoutCanvasView）；0=没有
    int      secured;     // 当前 secureTextEntry 是不是开着
} JFUIHUD;

/// 建 HUD 窗口（第一次成功后可以一直复用）。失败返回 NO 并把原因写进 reason。
BOOL jfUIHUDCreate(RemoteCall *rc, JFUIHUD *hud, NSString **reason);
/// 刷新 bounds（方向变了要重算）；pid 变了返回 NO，调用方重建
BOOL jfUIHUDRefresh(RemoteCall *rc, JFUIHUD *hud);
/// 回读验证：容器.superview 必须等于窗口、窗口.windowScene 必须等于场景
BOOL jfUIHUDVerify(RemoteCall *rc, JFUIHUD *hud, NSString **why);
/// 重新显示（窗口和容器都要开，只开窗口等于开了个空窗）
void jfUIHUDShow(RemoteCall *rc, JFUIHUD *hud);
/// 场景当前方向（UIInterfaceOrientation：1=竖 3=右横 4=左横，0=取不到）
int  jfUIHUDOrientation(RemoteCall *rc, JFUIHUD *hud);

// ── 画布方向（v149）───────────────────────────────────────────────
// 血的事实：SpringBoard 自己的场景**不会**跟着游戏转。你在横屏打游戏，
// 它的 coordinateSpace 还是 402x874（竖的），于是我们画的东西整体转了 90°，
// 方框变成躺着的红条、还飘在半空。
// 解法：容器用 bounds+center+transform 摆成"游戏那套横屏坐标"，
//       里面所有子视图就都能按 874x402 直接算坐标。
// rotDeg：场景是竖的时容器转多少度（90 或 270 差 180°，方向不对时按钮可翻）。
BOOL jfUIHUDFitCanvas(RemoteCall *rc, JFUIHUD *hud, int rotDeg);
int  jfUIHUDRotation(RemoteCall *rc, JFUIHUD *hud);
/// 藏起来（不销毁：远程 UIView 不能 release）
void jfUIHUDHide(RemoteCall *rc, JFUIHUD *hud);
/// 在容器里造一个视图（alloc+init 都走安全路径），返回 0 表示失败
uint64_t jfUIHUDNewView(RemoteCall *rc, JFUIHUD *hud, const char *clsName);

// ── v184：过录屏 ─────────────────────────────────────────────────
// 原理（直装版同款）：UITextField.secureTextEntry = YES 之后，它的整棵子树
// 会被渲染进一条**安全图层**，录屏 / 截图 / 投屏都拿不到 —— 肉眼却看得见。
// 做法：窗口里放一个 secure 输入框，把我们的容器塞进它内部那块画布视图里。
// on=1 塞进去，on=0 搬回窗口（几何两种都重算一遍）。
// 失败会把原因写进 why，调用方据此退回"不防录屏"（宁可被录到，也不能不画）。
BOOL jfUIHUDSecureSet(RemoteCall *rc, JFUIHUD *hud, int on, NSString **why);

#endif /* JFUI_h */
