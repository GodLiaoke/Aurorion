//
//  JFUI.m  （v148 新增）
//  远程 UIKit 安全层：所有会碰 CoreAnimation 的调用都在 SpringBoard 真主线程上执行。
//
//  见 JFUI.h 顶部的三条铁律。这里只强调一个实现细节：
//  参数不是走寄存器，而是塞进目标的 NSInvocation——
//  所以 CGRect / double / 结构体全都能传，而且**在主线程**执行，
//  不会触发 CA_ASSERT_MAIN_THREAD_TRANSACTIONS。
//

#import "JFUI.h"
#import "JFRemote.h"
#import "JFInternal.h"

#include <pthread.h>
#include <string.h>
#include <stdlib.h>

// ★ v163: 改成**递归锁**。原因：jfUISel/jfUICls 现在也要进锁（见下），
//   而 jfUIInvoke 持锁时会通过 jfMsg→jfCacheSel→jfUISel 再进一次锁；
//   非递归锁在这里就是自杀式死锁。
static pthread_mutex_t g_uiLock;
static pthread_once_t  g_uiLockOnce = PTHREAD_ONCE_INIT;

static void jfUIInitLock(void) {
    pthread_mutexattr_t a;
    pthread_mutexattr_init(&a);
    pthread_mutexattr_settype(&a, PTHREAD_MUTEX_RECURSIVE);
    pthread_mutex_init(&g_uiLock, &a);
    pthread_mutexattr_destroy(&a);
}

void jfUILock(void)   { pthread_once(&g_uiLockOnce, jfUIInitLock); pthread_mutex_lock(&g_uiLock); }
void jfUIUnlock(void) { pthread_mutex_unlock(&g_uiLock); }

static int s_uiPid = -1;

// ★ v163: 目标进程暂存块（详见 JFUI.h 的说明）。
//   一块 0x1000，按 (trojanMem, pid) 缓存；SB 和游戏是两个 RemoteCall，所以要多槽，
//   不然两个进程会互相把对方的块挤掉、每帧重 malloc 一次。
#define JFUI_SCRATCH_BLOCK   0x1000ULL
#define JFUI_SCRATCH_SLOTS   4

typedef struct {
    uint64_t trojan;
    int      pid;
    uint64_t base;
} JFUIScratchSlot;

static JFUIScratchSlot s_scratch[JFUI_SCRATCH_SLOTS];
static int s_scratchRR = 0;

// need = 从块首算起要用到的最远字节数；越界直接 0，调用方按失败处理
static uint64_t jfUIScratchBase(RemoteCall *rc, size_t need) {
    if (!rc || !rc.trojanMem || need == 0 || need > JFUI_SCRATCH_BLOCK) return 0;

    for (int i = 0; i < JFUI_SCRATCH_SLOTS; i++) {
        if (s_scratch[i].base && s_scratch[i].trojan == rc.trojanMem
            && s_scratch[i].pid == (int)rc.pid) {
            return s_scratch[i].base;
        }
    }

    uint64_t base = 0;
    if (!rc.trojanMemIsStackFallback) {
        // 正常路径：mmap(PAGE_SIZE) 的一整页归我们，0x0..0xFFF 都在页内
        base = rc.trojanMem;
    } else {
        // ★ v163: 栈兜底路径 —— trojanMem 是别人的栈，硬写就是踩活栈帧 → SB abort。
        //   在目标里单独 malloc 一块，之后所有暂存都写这块，绝不再碰 trojanMem。
        base = RemoteArbCallWithTimeout(5, rc, malloc, (uint64_t)JFUI_SCRATCH_BLOCK);
        if (!base) return 0;
    }

    int slot = s_scratchRR++ % JFUI_SCRATCH_SLOTS;
    s_scratch[slot].trojan = rc.trojanMem;
    s_scratch[slot].pid = (int)rc.pid;
    s_scratch[slot].base = base;

    
    return base;
}

uint64_t jfUIScratchBuffer(RemoteCall *rc, size_t off, size_t len) {
    if (len == 0) return 0;
    if (off > JFUI_SCRATCH_BLOCK || len > JFUI_SCRATCH_BLOCK - off) return 0;
    uint64_t b = jfUIScratchBase(rc, off + len);
    return b ? b + off : 0;
}

// 已经解析好的 selector（jfMsg 只吃名字，这里要直接喂指针）
static inline uint64_t jfMsgSel(RemoteCall *rc, uint64_t obj, uint64_t sel,
                                uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) {
    if (!rc || !obj || !sel) return 0;
    __atomic_add_fetch(&g_jfMsgCalls, 1, __ATOMIC_RELAXED);
    return remote_msg(rc, obj, sel, a0, a1, a2, a3);
}


// 目标进程里的 autorelease 池：必须在**同一把锁里**建、在**同一把锁里**收。
// 原因：我们的两个线程（ESP 定时器 / 按钮）共用 RemoteCall 同一条目标线程，
// 池是"线程级栈"——A 建池、B 再建池、A 去 drain 自己那个池，就会把栈搞乱（崩）。
static uint64_t jfUIPoolBegin(RemoteCall *rc) {
    if (!rc || !rc.trojanMem) return 0;
    uint64_t poolCls = jfCacheCls(rc, "NSAutoreleasePool");
    if (!poolCls) return 0;
    uint64_t p = jfMsg(rc, poolCls, "alloc", 0, 0, 0, 0);
    if (!p) return 0;
    return jfMsg(rc, p, "init", 0, 0, 0, 0);
}

static void jfUIPoolEnd(RemoteCall *rc, uint64_t pool) {
    if (rc && pool) jfMsg(rc, pool, "drain", 0, 0, 0, 0);
}

static BOOL jfUIHUDSetCanvas(RemoteCall *rc, JFUIHUD *hud, CGRect sceneBounds);

static void jfInvCacheReset(void);   // ★ v204：定义在后面

BOOL jfUIResetIfNeeded(RemoteCall *rc) {
    if (!rc) return NO;
    if (rc.pid == s_uiPid) return NO;
    jfUILock();
    s_uiPid = (int)rc.pid;
    jfUIUnlock();
    // ★ v204：SpringBoard 换进程了 → invocation 缓存里的对象/选择器全是上一任的，
    //   留着只会占内存并可能被误用，直接整体作废。
    jfInvCacheReset();
    return YES;
}

// ★ v163: 这两个原来**不进锁**。它们是缓存未命中时真正去目标里跑
//   remote_sel / remote_getClass（各 3 次远程往返）的地方；ESP 的 tick 线程
//   和 App 主线程（按钮）同时打过来，就是两条线程同时劫持同一条目标线程
//   → 目标线程状态被两边踩 → SpringBoard abort。原注释也写了「同一把锁里建、同一把锁里收」，
//   但解 selector 这条路一直是漏的。现在统一进递归锁。
uint64_t jfUISel(RemoteCall *rc, const char *name) {
    if (!rc || !name) return 0;
    jfUILock();
    uint64_t v = jfCacheSel(rc, name);
    jfUIUnlock();
    return v;
}

uint64_t jfUICls(RemoteCall *rc, const char *name) {
    if (!rc || !name) return 0;
    jfUILock();
    uint64_t v = jfCacheCls(rc, name);
    jfUIUnlock();
    return v;
}

#pragma mark - 主线程调用（核心）

// ═══════════════════════════════════════════════════════════════════
// ★ v204：每 (对象,选择器) 缓存一条 NSInvocation，并把属性设置全部改成**异步**
// ───────────────────────────────────────────────────────────────────
// 两个致命问题，一个解法：
//  ① 消息太多：以前每次 setHidden:/setFrame: 都要走
//     methodSignatureForSelector → invocationWithMethodSignature → setTarget → setSelector
//     → setArgument → perform = 6~8 条远程消息。10 个槽 × 每帧几次 = 每秒上万条，
//     SpringBoard 主线程被灌爆 → jetsam/看门狗 → **莫名其妙注销**。
//     缓存 invocation 之后每次只要 3 条（write + setArgument + perform）。
//  ② 会卡死：以前 waitUntilDone=YES，我们的线程要等 SB 主线程跑完这一条。
//     主线程一忙（CA 提交/转场/锁屏）就把我们钉在那里，我们还握着 g_uiLock+g_espLock，
//     整条 ESP 停摆；最坏的运气下注入线程恰好是主线程 → 自己等自己 → 看门狗 → 注销。
//     属性设置改成 waitUntilDone=NO：发进主队列就返回，**永远不阻塞**。
//     顺序不用担��：全部走同一个主队列 FIFO，先 addSubview 后 setFrame 的顺序不变。
typedef struct {
    uint64_t obj;
    uint64_t sel;
    uint64_t inv;
    int      pid;
} JFInvEnt;

#define JF_INV_CACHE 512
static JFInvEnt s_invCache[JF_INV_CACHE];
static int s_invCnt = 0;

static void jfInvCacheReset(void) { memset(s_invCache, 0, sizeof(s_invCache)); s_invCnt = 0; }

// 取（或建）一条 (obj, sel) 的 invocation。必须在 g_uiLock 外调用（内部会加锁）。
static uint64_t jfInvFor(RemoteCall *rc, uint64_t obj, uint64_t sel) {
    if (!rc || !obj || !sel || !rc.trojanMem) return 0;
    for (int i = 0; i < s_invCnt; i++) {
        if (s_invCache[i].obj == obj && s_invCache[i].sel == sel
            && s_invCache[i].pid == (int)rc.pid) {
            return s_invCache[i].inv;
        }
    }
    uint64_t inv = 0;
    jfUILock();
    uint64_t pool = jfUIPoolBegin(rc);
    do {
        uint64_t sig = jfMsg(rc, obj, "methodSignatureForSelector:", sel, 0, 0, 0);
        if (!sig || !rc.trojanMem) break;
        uint64_t invCls = jfUICls(rc, "NSInvocation");
        if (!invCls) break;
        inv = jfMsg(rc, invCls, "invocationWithMethodSignature:", sig, 0, 0, 0);
        if (!inv || !rc.trojanMem) break;
        jfMsg(rc, inv, "setTarget:", obj, 0, 0, 0);
        jfMsg(rc, inv, "setSelector:", sel, 0, 0, 0);
        jfMsg(rc, inv, "retain", 0, 0, 0, 0);
    } while (0);
    jfUIPoolEnd(rc, pool);
    jfUIUnlock();
    if (!inv) return 0;
    if (s_invCnt < JF_INV_CACHE) {
        s_invCache[s_invCnt].obj = obj;
        s_invCache[s_invCnt].sel = sel;
        s_invCache[s_invCnt].inv = inv;
        s_invCache[s_invCnt].pid = (int)rc.pid;
        s_invCnt++;
    } else {
        // 满了就整体作废（最多几秒重建一次，比永久卡死强）
        s_invCache[0].obj = obj; s_invCache[0].sel = sel;
        s_invCache[0].inv = inv; s_invCache[0].pid = (int)rc.pid;
    }
    return inv;
}

// 单参数设置（CGRect/double/id/整数都走这一个）。async=1 → 不等主线程。
BOOL jfUISetArg(RemoteCall *rc, uint64_t obj, uint64_t sel,
                const void *bytes, size_t n, int asyncMode) {
    if (!rc || !obj || !sel || !bytes || n == 0 || !rc.trojanMem) return NO;
    if (n > (size_t)(JFUI_SCRATCH_RESULT - JFUI_SCRATCH_ARGS)) return NO;
    uint64_t inv = jfInvFor(rc, obj, sel);
    if (!inv) return NO;
    BOOL ok = NO;
    jfUILock();
    do {
        uint64_t scratch = jfUIScratchBuffer(rc, JFUI_SCRATCH_ARGS, n);
        if (!scratch) break;
        if (![rc remote_write:scratch from:(void *)bytes size:n]) break;
        jfMsg(rc, inv, "setArgument:atIndex:", scratch, 2, 0, 0);
        if (!rc.trojanMem) break;
        uint64_t perform = jfUISel(rc, "performSelectorOnMainThread:withObject:waitUntilDone:");
        uint64_t invSel  = jfUISel(rc, "invoke");
        if (!perform || !invSel) break;
        jfMsgSel(rc, inv, perform, invSel, 0, asyncMode ? 0 : 1, 0);
        if (!rc.trojanMem) break;
        ok = YES;
    } while (0);
    jfUIUnlock();
    return ok;
}

// 只读一个值（必须同步：返回值要等主线程跑完）
uint64_t jfUIGetArg(RemoteCall *rc, uint64_t obj, uint64_t sel, size_t n) {
    if (!rc || !obj || !sel || n == 0 || n > 8 || !rc.trojanMem) return 0;
    uint64_t inv = jfInvFor(rc, obj, sel);
    if (!inv) return 0;
    uint64_t out = 0;
    jfUILock();
    do {
        uint64_t rBase = jfUIScratchBuffer(rc, JFUI_SCRATCH_RESULT, n);
        if (!rBase) break;
        if (![rc remote_write:rBase from:&out size:n]) break;
        jfMsg(rc, inv, "setReturnValue:", rBase, 0, 0, 0);
        uint64_t perform = jfUISel(rc, "performSelectorOnMainThread:withObject:waitUntilDone:");
        uint64_t invSel  = jfUISel(rc, "invoke");
        if (!perform || !invSel) break;
        jfMsgSel(rc, inv, perform, invSel, 0, 1, 0);
        if (!rc.trojanMem) break;
        jfMsg(rc, inv, "getReturnValue:", rBase, 0, 0, 0);
        if (!rc.trojanMem) break;
        if (![rc remoteRead:rBase to:&out size:n]) break;
    } while (0);
    jfUIUnlock();
    return out;
}

BOOL jfUIInvoke(RemoteCall *rc, uint64_t target, uint64_t sel,
                const JFUIArg *args, int nargs,
                void *result, size_t resultSize)
{
    if (!rc || !target || !sel || !rc.trojanMem) return NO;
    if (nargs < 0 || (nargs > 0 && !args)) return NO;

    BOOL ok = NO;
    jfUILock();
    // ★ v197：整段包 @try/@finally。以前只要中间任何一处抛 Objective-C 异常（远程调用
    //   打空、字符串格式串写错…），就会跳过下面的 jfUIUnlock —— g_uiLock 被永久占住，
    //   之后所有 SpringBoard 远程调用（包括「全部停止」的收尾）全部卡死。
    @try {

    // 池一定要在锁里建（见 jfUIPoolBegin 顶部的原因）
    uint64_t pool = jfUIPoolBegin(rc);
    do {
        if (!rc.trojanMem) break;

        uint64_t sig = jfMsg(rc, target, "methodSignatureForSelector:", sel, 0, 0, 0);
        if (!sig || !rc.trojanMem) break;

        uint64_t invCls = jfUICls(rc, "NSInvocation");
        if (!invCls) break;
        uint64_t inv = jfMsg(rc, invCls, "invocationWithMethodSignature:", sig, 0, 0, 0);
        if (!inv || !rc.trojanMem) break;

        // ★ v163: 参数暂存区先算总长再判越界。原先直接 `scratch += (size+15)&~15` 往上冲，
        //   没有任何边界检查 —— 参数一多就写穿到 0xC00 的返回值区（把别人的数据踩掉）。
        //   0x800..0xBFF 一共 0x400，最多就这么多。
        size_t argBytes = 0;
        BOOL badArg = NO;
        for (int k = 0; k < nargs; k++) {
            if (!args[k].bytes || args[k].size == 0) { badArg = YES; break; }
            size_t step = (args[k].size + 15) & ~(size_t)15;
            if (argBytes + step > (size_t)(JFUI_SCRATCH_RESULT - JFUI_SCRATCH_ARGS)) { badArg = YES; break; }
            argBytes += step;
        }
        if (badArg) break;

        // ★ v163: 走统一的暂存块（栈兜底路径下 trojanMem 是别人的活栈，不能硬写）
        uint64_t base = 0, scratch = 0;
        if (argBytes) {
            base = jfUIScratchBase(rc, JFUI_SCRATCH_ARGS + argBytes);
            if (!base) break;
            scratch = base + JFUI_SCRATCH_ARGS;
        }

        jfMsg(rc, inv, "setTarget:", target, 0, 0, 0);
        jfMsg(rc, inv, "setSelector:", sel, 0, 0, 0);

        int i = 0;
        for (; i < nargs; i++) {
            if (![rc remote_write:scratch from:(void *)args[i].bytes size:args[i].size]) break;
            jfMsg(rc, inv, "setArgument:atIndex:", scratch, (uint64_t)(i + 2), 0, 0);
            if (!rc.trojanMem) break;
            scratch += (args[i].size + 15) & ~(size_t)15;
        }
        if (i < nargs || !rc.trojanMem) break;

        // ★★ 真·主线程 ★★
        uint64_t perform = jfUISel(rc, "performSelectorOnMainThread:withObject:waitUntilDone:");
        uint64_t invoke  = jfUISel(rc, "invoke");
        if (!perform || !invoke) break;
        jfMsgSel(rc, inv, perform, invoke, 0, 1, 0);   // waitUntilDone = YES
        if (!rc.trojanMem) break;

        if (result && resultSize) {
            // ★ v163: 返回值区也必须过暂存块 + 边界检查（0xC00 + resultSize 越界就不做）
            if (resultSize > (size_t)JFUI_SCRATCH_BLOCK - JFUI_SCRATCH_RESULT) break;
            uint64_t rBase = jfUIScratchBase(rc, JFUI_SCRATCH_RESULT + resultSize);
            if (!rBase) break;
            uint64_t rs = rBase + JFUI_SCRATCH_RESULT;
            memset(result, 0, resultSize);
            if (![rc remote_write:rs from:result size:resultSize]) break;
            jfMsg(rc, inv, "getReturnValue:", rs, 0, 0, 0);
            if (!rc.trojanMem) break;
            if (![rc remoteRead:rs to:result size:resultSize]) break;

            // ★ v163: 返回值是**对象**的话，必须在池收之前先 retain 一份。
            //   这个回合末尾 jfUIPoolEnd 会 drain；工厂方法/自动释放对象（UIColor 的
            //   类方法、coordinateSpace 这类内部对象…）一 drain 就死，调用方拿到的
            //   就是野指针 —— 下一次 [obj xxx] 直接崩 SpringBoard。这就是"开几秒就注销"
            //   里最难查的一类。返回类型是 '@' 才 retain，CF 指针（'^'）/整数不碰。
            if (resultSize >= 8) {
                uint8_t rtCh = 0;
                uint64_t rtPtr = jfMsg(rc, sig, "methodReturnType", 0, 0, 0, 0);
                if (rtPtr && rc.trojanMem && [rc remoteRead:rtPtr to:&rtCh size:1] && rtCh == '@') {
                    uint64_t obj = 0;
                    memcpy(&obj, result, sizeof(obj));
                    if (obj) jfMsg(rc, obj, "retain", 0, 0, 0, 0);
                }
            }
        }
        ok = YES;
    } while (0);

    jfUIPoolEnd(rc, pool);          // 也在锁里收

    } @finally {
        jfUIUnlock();
    }
    return ok;
}

BOOL jfUIInvokeNoArg(RemoteCall *rc, uint64_t target, const char *sel) {
    uint64_t s = jfUISel(rc, sel);
    if (!s) return NO;
    return jfUIInvoke(rc, target, s, NULL, 0, NULL, 0);
}

BOOL jfUISetObj(RemoteCall *rc, uint64_t target, const char *sel, uint64_t obj) {
    uint64_t s = jfUISel(rc, sel);
    if (!s) return NO;
    // ★ v204：走缓存 invocation。**同步** —— addSubview:/setWindowScene:/setText: 之后
    //   马上要回读验证，异步会让验证读到旧状态。
    return jfUISetArg(rc, target, s, &obj, sizeof(obj), 0);
}

BOOL jfUISetU64(RemoteCall *rc, uint64_t target, const char *sel, uint64_t v) {
    return jfUISetObj(rc, target, sel, v);   // 整数/指针都占 8 字节，一个参数位
}

BOOL jfUISetDouble(RemoteCall *rc, uint64_t target, const char *sel, double v) {
    uint64_t s = jfUISel(rc, sel);
    if (!s) return NO;
    return jfUISetArg(rc, target, s, &v, sizeof(v), 1);
}

// 同步版：建视图/建窗时用（要保证顺序真的落地，不能异步）
BOOL jfUISetRectSync(RemoteCall *rc, uint64_t target, const char *sel, CGRect r) {
    uint64_t s = jfUISel(rc, sel);
    if (!s) return NO;
    return jfUISetArg(rc, target, s, &r, sizeof(r), 0);
}

BOOL jfUISetCenter(RemoteCall *rc, uint64_t target, CGPoint c) {
    uint64_t s = jfUISel(rc, "setCenter:");
    if (!s) return NO;
    JFUIArg a = jfUIArg(&c, sizeof(c));
    return jfUIInvoke(rc, target, s, &a, 1, NULL, 0);
}

BOOL jfUISetTransform(RemoteCall *rc, uint64_t target, CGAffineTransform t) {
    uint64_t s = jfUISel(rc, "setTransform:");
    if (!s) return NO;
    JFUIArg a = jfUIArg(&t, sizeof(t));
    return jfUIInvoke(rc, target, s, &a, 1, NULL, 0);
}

BOOL jfUISetRect(RemoteCall *rc, uint64_t target, const char *sel, CGRect r) {
    uint64_t s = jfUISel(rc, sel);
    if (!s) return NO;
    return jfUISetArg(rc, target, s, &r, sizeof(r), 1);
}

uint64_t jfUIGetObj(RemoteCall *rc, uint64_t target, const char *sel) {
    uint64_t s = jfUISel(rc, sel), out = 0;
    if (!s) return 0;
    if (!jfUIInvoke(rc, target, s, NULL, 0, &out, sizeof(out))) return 0;
    return out;
}

uint64_t jfUIGetU64(RemoteCall *rc, uint64_t target, const char *sel) {
    return jfUIGetObj(rc, target, sel);
}

BOOL jfUIGetRect(RemoteCall *rc, uint64_t target, const char *sel, CGRect *out) {
    uint64_t s = jfUISel(rc, sel);
    if (!s || !out) return NO;
    CGRect r; memset(&r, 0, sizeof(r));
    if (!jfUIInvoke(rc, target, s, NULL, 0, &r, sizeof(r))) return NO;
    *out = r;
    return YES;
}

#pragma mark - 对象工厂

// ★ v163: retain/release 也是远程调用，必须进锁（原来裸发，和 tick 线程抢目标线程）。
void jfUIRetain(RemoteCall *rc, uint64_t obj) {
    if (!rc || !obj || !rc.trojanMem) return;
    jfUILock();
    jfMsg(rc, obj, "retain", 0, 0, 0, 0);
    jfUIUnlock();
}

void jfUIRelease(RemoteCall *rc, uint64_t obj) {
    if (!rc || !obj || !rc.trojanMem) return;
    jfUILock();
    jfMsg(rc, obj, "release", 0, 0, 0, 0);
    jfUIUnlock();
}

uint64_t jfUIColorRetained(RemoteCall *rc, const char *colorSel) {
    if (!rc || !colorSel || !rc.trojanMem) return 0;
    jfUILock();
    uint64_t c = 0;
    uint64_t cls = jfUICls(rc, "UIColor");
    // jfUIGetObj 内部已经按返回类型 '@' 先 retain 过了（见 jfUIInvoke 的 v163 注释），
    // 这里不用再 retain 一次（原来那句会造成每次 +2）。
    if (cls) c = jfUIGetObj(rc, cls, colorSel);
    jfUIUnlock();
    return c;
}

uint64_t jfUIColorCGColor(RemoteCall *rc, uint64_t color) {
    if (!rc || !color || !rc.trojanMem) return 0;
    jfUILock();
    uint64_t cg = jfUIGetObj(rc, color, "CGColor");
    jfUIUnlock();
    return cg;
}

// ★ v163: 字符串暂存从 trojanMem+0x200 挪到暂存块 +0x100，并且**超长直接拒绝**。
//   原来 0x200 起步、上限 0x200 → 一路写到 0x3FF，正好压住 JFTouch 的
//   objCType(0x300) 和别的模块的暂存；而且 n 被硬截断会切出半个 UTF-8。
uint64_t jfUIString(RemoteCall *rc, const char *utf8) {
    if (!rc || !utf8 || !rc.trojanMem) return 0;
    size_t n = strlen(utf8) + 1;
    if (n > 0x100) return 0;                 // 0x100..0x1FF 这一段是字符串专用

    uint64_t out = 0;
    jfUILock();
    do {
        uint64_t mem = jfUIScratchBuffer(rc, 0x100, n);
        if (!mem) break;
        if (![rc remote_write:mem from:(void *)utf8 size:n]) break;

        uint64_t cls = jfUICls(rc, "NSString");
        if (!cls) break;
        uint64_t s = jfMsg(rc, cls, "alloc", 0, 0, 0, 0);
        if (!s) break;
        uint64_t str = jfMsg(rc, s, "initWithUTF8String:", mem, 0, 0, 0);
        if (!str) { jfMsg(rc, s, "release", 0, 0, 0, 0); break; }
        jfMsg(rc, str, "retain", 0, 0, 0, 0);   // 跨回合之前先保命
        out = str;
    } while (0);
    jfUIUnlock();
    return out;
}

uint64_t jfUINewOnMain(RemoteCall *rc, const char *clsName) {
    if (!rc || !clsName || !rc.trojanMem) return 0;
    uint64_t out = 0;
    jfUILock();                    // ★ v163: alloc→init 是一个整体，中间不能被别的线程插远程调用
    do {
        uint64_t cls = jfUICls(rc, clsName);
        if (!cls) break;
        uint64_t o = jfMsg(rc, cls, "alloc", 0, 0, 0, 0);   // alloc 在杂线程是安全的
        if (!o) break;
        // init 会碰 CA，必须在主线程
        if (!jfUIInvokeNoArg(rc, o, "init")) {
            // ★ 绝对不能 release：这是一个"半初始化"的 UIView，dealloc 一样会撞
            //   CA 主线程断言（DarkSpeed 原话：Never release remote UIViews）。
            //   漏一个对象，换 SpringBoard 活着。
            break;
        }
        out = o;
    } while (0);
    jfUIUnlock();
    return out;
}

#pragma mark - 每帧 setFrame 快路

BOOL jfUIFrameInit(RemoteCall *rc, JFFrameInv *fi, uint64_t target, const char *sel) {
    if (!rc || !fi || !target || !sel || !rc.trojanMem) return NO;
    // ★ v163: 目标必须像个真指针。SB 重启后调用方手里还是旧 SpringBoard 的地址，
    //   拿它去 methodSignatureForSelector: = 对着野指针发消息 → 直接把新 SB 打挂。
    if (!jfPtrOK(target)) return NO;

    uint64_t s = jfUISel(rc, sel);
    if (!s) return NO;

    // ★ v163: 复用判定。每建一次 invocation 就在目标里多泄漏一个（铁律①不许 release），
    //   而 JFESP 在失败路径上会反复调 Init。同视图 + 同 pid 就直接复用，别再造。
    if (fi->inv && fi->pid == (int)rc.pid && fi->target == target) return YES;

    memset(fi, 0, sizeof(*fi));

    jfUILock();
    uint64_t pool = jfUIPoolBegin(rc);
    uint64_t inv = 0;
    do {
        uint64_t sig = jfMsg(rc, target, "methodSignatureForSelector:", s, 0, 0, 0);
        if (!sig || !rc.trojanMem) break;
        uint64_t invCls = jfUICls(rc, "NSInvocation");
        if (!invCls) break;
        inv = jfMsg(rc, invCls, "invocationWithMethodSignature:", sig, 0, 0, 0);
        if (!inv || !rc.trojanMem) break;
        jfMsg(rc, inv, "setTarget:", target, 0, 0, 0);
        jfMsg(rc, inv, "setSelector:", s, 0, 0, 0);
        jfMsg(rc, inv, "retain", 0, 0, 0, 0);   // 这个 invocation 要活到整局结束
    } while (0);
    jfUIPoolEnd(rc, pool);
    jfUIUnlock();

    if (!inv) return NO;
    fi->inv = inv;
    fi->ring[0] = inv;
    fi->ri = 0;
    // ★ v213：再补 3 条同签名 invocation（轮流用，避免两帧抢同一块参数区）
    for (int r = 1; r < 4; r++) {
        uint64_t extra = 0;
        jfUILock();
        uint64_t pool2 = jfUIPoolBegin(rc);
        uint64_t sig2 = jfMsg(rc, target, "methodSignatureForSelector:", s, 0, 0, 0);
        uint64_t icls = sig2 ? jfUICls(rc, "NSInvocation") : 0;
        if (icls) extra = jfMsg(rc, icls, "invocationWithMethodSignature:", sig2, 0, 0, 0);
        if (extra) {
            jfMsg(rc, extra, "setTarget:", target, 0, 0, 0);
            jfMsg(rc, extra, "setSelector:", s, 0, 0, 0);
            jfMsg(rc, extra, "retain", 0, 0, 0, 0);
        }
        jfUIPoolEnd(rc, pool2);
        jfUIUnlock();
        fi->ring[r] = extra ? extra : inv;
    }
    fi->target = target;      // ★ v163
    fi->pid = (int)rc.pid;
    return YES;
}

BOOL jfUIFrameSet(RemoteCall *rc, JFFrameInv *fi, CGRect r) {
    if (!rc || !fi || !fi->inv || !rc.trojanMem) return NO;
    if (fi->pid != (int)rc.pid) { fi->inv = 0; fi->target = 0; return NO; }

    // ★ v160：快路里**不建池**。setArgument(结构体) + performSelector 都不产生
    //   需要池的对象，而建/收一个池本身要 3 条远程调用（alloc/init/drain）。
    //   16 个框 × 10fps 光池子就 480 条/秒 —— 这就是 SpringBoard 被压死的元凶之一。
    BOOL ok = NO;
    jfUILock();
    do {
        // ★ v163: selector 也在锁里解（缓存未命中时是一次真远程调用）；暂存走统一块。
        uint64_t perform = jfUISel(rc, "performSelectorOnMainThread:withObject:waitUntilDone:");
        uint64_t invoke  = jfUISel(rc, "invoke");
        if (!perform || !invoke) break;
        uint64_t scratch = jfUIScratchBuffer(rc, JFUI_SCRATCH_ARGS, sizeof(r));
        if (!scratch) break;
        if (![rc remote_write:scratch from:&r size:sizeof(r)]) break;
        jfMsg(rc, fi->inv, "setArgument:atIndex:", scratch, 2, 0, 0);
        if (!rc.trojanMem) break;
        jfMsgSel(rc, fi->inv, perform, invoke, 0, 1, 0);
        if (!rc.trojanMem) break;
        ok = YES;
    } while (0);
    jfUIUnlock();

    if (!ok) fi->failed++;
    else     fi->failed = 0;
    // ★ v163: 连败 16 次说明这条 invocation 已经死了（对象被系统收走 / SB 半重启）。
    //   继续每帧拿它发消息就是每帧一次野指针发送；清掉让调用方重建。
    if (fi->failed >= 16) { fi->inv = 0; fi->target = 0; fi->failed = 0; }
    return ok;
}

// ★ v162：异步版 setFrame。
//   和 jfUIFrameSet 只差一个参数：waitUntilDone = 0。
//   同步版要一路等到 SpringBoard 主线程把 invoke 跑完才回来 —— 主线程在忙 CA 提交、
//   在跑游戏切前台的转场、在应付锁屏动画的时候，这条 tick 就被钉死在那儿，
//   框看起来就是"完全跟不上"。异步版发进主线程队列就返回，下一帧接着算。
//   丢一帧位置无所谓（下一帧就补回来），卡住整条 tick 才是致命的。
//   NSInvocation 的 setArgument: 会把 CGRect **拷进** invocation 自己的参数区，
//   所以发完之后我们再改 scratch 也不会串帧。
BOOL jfUIFramePost(RemoteCall *rc, JFFrameInv *fi, CGRect r) {
    if (!rc || !fi || !fi->inv || !rc.trojanMem) return NO;
    if (fi->pid != (int)rc.pid) { fi->inv = 0; fi->target = 0; return NO; }

    BOOL ok = NO;
    jfUILock();
    do {
        // ★ v163: selector 在锁里解；暂存走统一块（栈兜底路径下 trojanMem 是别人的活栈）
        uint64_t perform = jfUISel(rc, "performSelectorOnMainThread:withObject:waitUntilDone:");
        uint64_t invoke  = jfUISel(rc, "invoke");
        if (!perform || !invoke) break;
        uint64_t scratch = jfUIScratchBuffer(rc, JFUI_SCRATCH_ARGS, sizeof(r));
        if (!scratch) break;
        if (![rc remote_write:scratch from:&r size:sizeof(r)]) break;
        // ★ v213：4 条 invocation 轮转 + 每 8 帧同步一次排空。
        //   同步那一帧把队列里积压的 -invoke 全跑完，轮回来的一定是干净的那条；
        //   其余 7 帧完全不阻塞 —— 不会因为 SB 主线程忙就被钉在 5 秒超时上
        //   （超时会把 SB 里那条被劫持的线程留成半截状态，那才是注销的真凶）。
        uint64_t useInv = fi->ring[fi->ri];
        fi->ri = (fi->ri + 1) & 3;
        if (!useInv) useInv = fi->inv;
        jfMsg(rc, useInv, "setArgument:atIndex:", scratch, 2, 0, 0);
        if (!rc.trojanMem) break;
        int barrier = ((fi->seq++ & 7) == 7) ? 1 : 0;
        jfMsgSel(rc, useInv, perform, invoke, 0, (uint64_t)barrier, 0);
        if (!rc.trojanMem) break;
        ok = YES;
    } while (0);
    jfUIUnlock();

    if (!ok) fi->failed++;
    else     fi->failed = 0;
    if (fi->failed >= 16) { fi->inv = 0; fi->target = 0; fi->failed = 0; }
    return ok;
}

#pragma mark - v184：仿射变换快路

// 和 setFrame 快路一模一样的思路，只是参数换成 CGAffineTransform（48 字节）。
// 为什么不用 KVC（transform / transform.rotation.z）：那要先造 NSValue / NSNumber，
// 每帧 1~2 个远程对象，而且它们在注入线程上永不回收 —— 打一局就是几十兆泄漏。
BOOL jfUIAffineInit(RemoteCall *rc, JFAffineInv *ai, uint64_t layer, const char *sel) {
    if (!rc || !ai || !layer || !sel || !rc.trojanMem) return NO;
    if (!jfPtrOK(layer)) return NO;
    uint64_t s = jfUISel(rc, sel);
    if (!s) return NO;
    if (ai->inv && ai->pid == (int)rc.pid && ai->target == layer) return YES;

    memset(ai, 0, sizeof(*ai));
    jfUILock();
    uint64_t pool = jfUIPoolBegin(rc);
    uint64_t inv = 0;
    do {
        uint64_t sig = jfMsg(rc, layer, "methodSignatureForSelector:", s, 0, 0, 0);
        if (!sig || !rc.trojanMem) break;
        uint64_t invCls = jfUICls(rc, "NSInvocation");
        if (!invCls) break;
        inv = jfMsg(rc, invCls, "invocationWithMethodSignature:", sig, 0, 0, 0);
        if (!inv || !rc.trojanMem) break;
        jfMsg(rc, inv, "setTarget:", layer, 0, 0, 0);
        jfMsg(rc, inv, "setSelector:", s, 0, 0, 0);
        jfMsg(rc, inv, "retain", 0, 0, 0, 0);
    } while (0);
    jfUIPoolEnd(rc, pool);
    jfUIUnlock();

    if (!inv) return NO;
    ai->inv = inv;
    ai->target = layer;
    ai->pid = (int)rc.pid;
    return YES;
}

BOOL jfUIAffinePost(RemoteCall *rc, JFAffineInv *ai, CGAffineTransform t) {
    if (!rc || !ai || !ai->inv || !rc.trojanMem) return NO;
    if (ai->pid != (int)rc.pid) { ai->inv = 0; ai->target = 0; return NO; }

    BOOL ok = NO;
    jfUILock();
    do {
        uint64_t perform = jfUISel(rc, "performSelectorOnMainThread:withObject:waitUntilDone:");
        uint64_t invoke  = jfUISel(rc, "invoke");
        if (!perform || !invoke) break;
        uint64_t scratch = jfUIScratchBuffer(rc, JFUI_SCRATCH_ARGS, sizeof(t));
        if (!scratch) break;
        if (![rc remote_write:scratch from:&t size:sizeof(t)]) break;
        jfMsg(rc, ai->inv, "setArgument:atIndex:", scratch, 2, 0, 0);
        if (!rc.trojanMem) break;
        int barrier = ((ai->seq++ & 15) == 15) ? 1 : 0;   // 同 setFrame：每 16 帧同步一次，封住积压
        jfMsgSel(rc, ai->inv, perform, invoke, 0, (uint64_t)barrier, 0);
        if (!rc.trojanMem) break;
        ok = YES;
    } while (0);
    jfUIUnlock();

    if (!ok) ai->failed++;
    else     ai->failed = 0;
    if (ai->failed >= 16) { ai->inv = 0; ai->target = 0; ai->failed = 0; }
    return ok;
}

static void jfUIStep(int n, NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    
}

BOOL jfUIHUDCreate(RemoteCall *rc, JFUIHUD *hud, NSString **reason) {
    if (!rc || !hud) return NO;
    memset(hud, 0, sizeof(*hud));
    if (!rc.trojanMem) { if (reason) *reason = @"RemoteCall 没有 trojanMem"; return NO; }

    uint64_t wsCls = jfUICls(rc, "SBMainWorkspace");
    uint64_t wCls  = jfUICls(rc, "UIWindow");
    uint64_t vCls  = jfUICls(rc, "UIView");
    if (!wsCls || !wCls || !vCls) {
        if (reason) *reason = @"取不到 SBMainWorkspace/UIWindow/UIView 类（RemoteCall 已经哑了？）";
        return NO;
    }

    // ① 拿 SB 的主场景 —— 这是"能显示"和"看不见"的分界线
    jfUIStep(1, @"SBMainWorkspace sharedInstance …");
    uint64_t ws = jfUIGetObj(rc, wsCls, "sharedInstance");
    jfUIStep(2, @"mainWindowScene …");
    uint64_t scene = ws ? jfUIGetObj(rc, ws, "mainWindowScene") : 0;
    jfUIStep(3, @"workspace=0x%llx scene=0x%llx", ws, scene);
    if (!scene) {
        if (reason) *reason = @"SBMainWorkspace.mainWindowScene 拿不到（SpringBoard 可能刚重启）";
        return NO;
    }

    // ★ v197：设场景之前**必须**验类型。这是本项目已经踩过一次的坑（见 JFCore 里
    //   validWindowSceneWith: 的注释）：拿一个不是 UIWindowScene 的对象去 setWindowScene:，
    //   UIKit 会在 SpringBoard **主线程**上抛 NSInvalidArgumentException → 没人接 → SB abort
    //   → 注销。表现就是"[UI] 建 HUD 窗口"下一行 SB 换进程。
    //   以前只在别处做类型判断，这条建窗主路一直没有 —— 现在补上。
    {
        uint64_t sceneCls = jfUICls(rc, "UIWindowScene");
        if (sceneCls) {
            BOOL kind = (jfMsg(rc, scene, "isKindOfClass:", sceneCls, 0, 0, 0) != 0);
            if (!kind) {
                if (reason) *reason = @"mainWindowScene 不是 UIWindowScene（设上去会让 SpringBoard 抛异常）";
                return NO;
            }
        }
    }

    jfUIStep(4, @"coordinateSpace …");
    // ② 场景坐标系 = 当前方向的画布尺寸（横屏就是横屏，不用再猜方向）
    CGRect bounds = CGRectMake(0, 0, 390, 844);
    uint64_t space = jfUIGetObj(rc, scene, "coordinateSpace");
    if (space) {
        CGRect b;
        if (jfUIGetRect(rc, space, "bounds", &b) && b.size.width > 1 && b.size.height > 1) bounds = b;
    }

    jfUIStep(5, @"画布 = %.0fx%.0f", (double)bounds.size.width, (double)bounds.size.height);
    // ③ 建窗：alloc → init（主线程）→ 绑场景 → 抬层级 → 放屏
    jfUIStep(6, @"UIWindow alloc …");
    uint64_t window = jfMsg(rc, wCls, "alloc", 0, 0, 0, 0);
    jfUIStep(7, @"window=0x%llx，init（主线程）…", window);
    if (!window) { if (reason) *reason = @"UIWindow alloc 失败"; return NO; }
    if (!jfUIInvokeNoArg(rc, window, "init")) {
        if (reason) *reason = @"UIWindow init 失败";
        return NO;
    }
    jfUIStep(8, @"setFrame …");
    jfUISetRect(rc, window, "setFrame:", bounds);
    jfUIStep(9, @"setWindowScene（这一步炸 = 场景不对）…");
    if (!jfUISetObj(rc, window, "setWindowScene:", scene)) {
        if (reason) *reason = @"setWindowScene: 失败（窗口不会显示）";
        return NO;
    }
    jfUISetDouble(rc, window, "setWindowLevel:", (double)JFUI_WINDOW_LEVEL);
    jfUISetU64(rc, window, "setOpaque:", 0);
    jfUISetU64(rc, window, "setUserInteractionEnabled:", 0);

    uint64_t clear = jfUIColorRetained(rc, "clearColor");
    if (clear) jfUISetObj(rc, window, "setBackgroundColor:", clear);

    jfUIStep(10, @"setWindowLevel/Opaque/颜色 …");

    // ── ④ v184：过录屏宿主（secure UITextField）────────────────────
    //   直装版是进程内做法（SFTextHost）；这里是远程版：
    //     窗口 → UITextField(secureTextEntry) → 内部画布视图 → 我们的容器。
    //   建的时候 secure 先不开，等 ESP 那边真要用再切（切的时候会重挂一次）。
    // ★ v196：secure 宿主**改成懒创建** —— 只有用户真的打开「防录屏」时才在
    //   SpringBoard 里造 UITextField。默认全关时一个 UITextField 都不建，
    //   避免"功能全关还建窗 → SpringBoard 注销"那类问题。
    hud->secure = 0;
    hud->canvas = 0;
    hud->secured = 0;

    // ── ⑤ 容器：先挂上去，再按"游戏方向"摆它（横竖屏/旋转都在 SetCanvas 里）
    jfUIStep(13, @"建容器 UIView（主线程 init）…");
    uint64_t container = jfUINewOnMain(rc, "UIView");
    if (!container) { if (reason) *reason = @"容器 UIView 建不出来"; return NO; }
    jfUISetU64(rc, container, "setUserInteractionEnabled:", 0);
    if (clear) jfUISetObj(rc, container, "setBackgroundColor:", clear);
    jfUISetU64(rc, container, "setTag:", 0x4A465549ULL);   // "JFUI"
    // 有 secure 画布就挂画布里（屏幕上一样看得见，录屏里没有）；没有就退回窗口
    uint64_t parent = window;
    if (!jfUISetObj(rc, parent, "addSubview:", container)) {
        if (reason) *reason = @"addSubview: 失败";
        return NO;
    }

    jfUIStep(14, @"摆画布（bounds/center/transform）…");
    hud->window = window;
    hud->container = container;
    hud->scene = scene;
    hud->pid = (int)rc.pid;
    hud->rot = 90;                       // 场景是竖的时候默认转 90°（不对可用「转向」翻 180°）
    if (!jfUIHUDSetCanvas(rc, hud, bounds)) {
        if (reason) *reason = @"摆画布失败（setBounds/setCenter/setTransform）";
        return NO;
    }

    // ⑥ 只有在挂上之后才显示 —— 顺序反了会闪一下
    jfUISetU64(rc, window, "setHidden:", 0);

    // ★ v207：回读"我们会不会吃触摸"。控制台反馈过"开了绘制就点不动屏幕"，
    //   而 userInteractionEnabled 是唯一能让整层吃掉触摸的属性 —— 每次建窗都验一遍，别猜。
    {
        uint64_t wiu = jfUIGetU64(rc, window, "isUserInteractionEnabled");
        uint64_t ciu = container ? jfUIGetU64(rc, container, "isUserInteractionEnabled") : 0;
        if (wiu || ciu) {
            jfUIStep(15, @"⚠️ 交互没关掉（window=%llu container=%llu）→ 强制再关一次",
                     (unsigned long long)wiu, (unsigned long long)ciu);
            jfUISetU64(rc, window, "setUserInteractionEnabled:", 0);
            if (container) jfUISetU64(rc, container, "setUserInteractionEnabled:", 0);
        } else {
            jfUIStep(15, @"触摸穿透 ✅（window/container 都不吃触摸）");
        }
    }

    jfUIStep(15, @"回读验证 …");
    // ⑦ 回读验证：superview / windowScene 对不上就当场判死，别让上层"以为挂上了"
    NSString *why2 = nil;
    if (!jfUIHUDVerify(rc, hud, &why2)) {
        if (reason) *reason = why2 ?: @"回读验证失败";
        return NO;
    }
    return YES;
}

// 把容器摆成"游戏那套坐标系"：
//   场景本身是横的（宽>高）→ 直接用场景尺寸当画布，不旋转；
//   场景是竖的（SpringBoard 不跟游戏转）→ 容器转 rot 度，画布换成横的。
static BOOL jfUIHUDSetCanvas(RemoteCall *rc, JFUIHUD *hud, CGRect sceneBounds) {
    if (!rc || !hud || !hud->window || !hud->container) return NO;
    // ★ v163: 句柄属于哪个 pid 必须对得上。SpringBoard 重启后这些地址是**另一个进程**里的，
    //   继续 setFrame/setTransform 就是往新 SB 的野对象发消息 → 再注册一次。
    if (hud->pid != (int)rc.pid) return NO;
    CGFloat sw = sceneBounds.size.width, sh = sceneBounds.size.height;
    if (sw < 1 || sh < 1) return NO;

    BOOL scenePortrait = (sh > sw);
    int rot = scenePortrait ? hud->rot : 0;
    if (rot != 0 && rot != 90 && rot != 180 && rot != 270) rot = 90;

    CGRect canvas = scenePortrait ? CGRectMake(0, 0, sh, sw) : CGRectMake(0, 0, sw, sh);

    jfUISetRect(rc, hud->window, "setFrame:", sceneBounds);
    jfUISetRect(rc, hud->container, "setBounds:", canvas);
    jfUISetCenter(rc, hud->container,
                  CGPointMake(sceneBounds.size.width / 2.0, sceneBounds.size.height / 2.0));
    CGAffineTransform t = CGAffineTransformMakeRotation((CGFloat)rot * (CGFloat)M_PI / 180.0);
    jfUISetTransform(rc, hud->container, t);
    // v184：secure 宿主和它的画布都跟窗口一样大（容器中心坐标才和窗口一致）
    if (hud->secure) jfUISetRect(rc, hud->secure, "setFrame:", sceneBounds);
    if (hud->canvas) jfUISetRect(rc, hud->canvas, "setFrame:", sceneBounds);

    hud->sceneBounds = sceneBounds;
    hud->bounds = canvas;
    hud->rot = rot;
    return YES;
}

BOOL jfUIHUDFitCanvas(RemoteCall *rc, JFUIHUD *hud, int rotDeg) {
    if (!rc || !hud || !hud->window || !hud->container) return NO;
    if (hud->pid != (int)rc.pid) return NO;
    if (!rc.trojanMem) return NO;
    uint64_t space = jfUIGetObj(rc, hud->scene, "coordinateSpace");
    if (!space) return NO;
    CGRect b;
    if (!jfUIGetRect(rc, space, "bounds", &b)) return NO;
    hud->rot = rotDeg;
    return jfUIHUDSetCanvas(rc, hud, b);
}

int jfUIHUDRotation(RemoteCall *rc, JFUIHUD *hud) {
    return hud ? hud->rot : 0;
}

BOOL jfUIHUDVerify(RemoteCall *rc, JFUIHUD *hud, NSString **why) {
    if (!rc || !hud || !hud->window || !hud->container) {
        if (why) *why = @"窗口/容器句柄是 0";
        return NO;
    }
    if (!rc.trojanMem) { if (why) *why = @"RemoteCall 已经哑了"; return NO; }
    // ★ v163: 旧 SB 的句柄不能往新 SB 上验（pid 变了就一律判死，让上层重建）
    if (hud->pid != (int)rc.pid) { if (why) *why = @"SpringBoard 换了（pid 变了），句柄作废"; return NO; }
    // ★ 这才是"真的挂上了"的判据：容器回读到的 superview 必须等于窗口，
    //   窗口回读到的 windowScene 必须等于我们绑的那个场景。
    //   少一个，窗口就是个孤儿 —— 屏幕上什么都不会有（老版本"没效果"就是这么来的）。
    uint64_t sp = jfUIGetObj(rc, hud->container, "superview");
    // ★ v184：开了过录屏以后容器的爹是 secure 画布，不再是窗口 —— 两者都算合法
    if (sp != hud->window && !(hud->canvas && sp == hud->canvas)) {
        if (why) *why = [NSString stringWithFormat:@"容器没挂在窗口上（superview=0x%llx，应为 0x%llx / canvas=0x%llx）",
                         sp, hud->window, hud->canvas];
        return NO;
    }
    uint64_t ws = jfUIGetObj(rc, hud->window, "windowScene");
    if (ws != hud->scene) {
        if (why) *why = [NSString stringWithFormat:@"窗口没绑到场景（scene=0x%llx，应为 0x%llx）",
                         ws, hud->scene];
        return NO;
    }
    return YES;
}

void jfUIHUDShow(RemoteCall *rc, JFUIHUD *hud) {
    if (!rc || !hud || !rc.trojanMem) return;
    if (hud->pid != (int)rc.pid) return;   // ★ v163: 旧 SB 的句柄不发
    // 两个都要开：以前只开窗口、容器还是 hidden，等于开了个空窗
    if (hud->container) jfUISetU64(rc, hud->container, "setHidden:", 0);
    if (hud->window)    jfUISetU64(rc, hud->window, "setHidden:", 0);
}

int jfUIHUDOrientation(RemoteCall *rc, JFUIHUD *hud) {
    if (!rc || !hud || !hud->scene || !rc.trojanMem) return 0;
    if (hud->pid != (int)rc.pid) return 0;   // ★ v163
    return (int)jfUIGetU64(rc, hud->scene, "interfaceOrientation");
}

BOOL jfUIHUDRefresh(RemoteCall *rc, JFUIHUD *hud) {
    if (!rc || !hud || !hud->window || !hud->container) return NO;
    if (hud->pid != (int)rc.pid) return NO;
    if (!rc.trojanMem) return NO;

    uint64_t space = jfUIGetObj(rc, hud->scene, "coordinateSpace");
    if (!space) return NO;
    CGRect b;
    if (!jfUIGetRect(rc, space, "bounds", &b)) return NO;
    if (b.size.width < 1 || b.size.height < 1) return NO;

    // 场景尺寸一变（竖↔横）就整块重摆，别在半路改 transform
    if (!CGRectEqualToRect(b, hud->sceneBounds)) return jfUIHUDSetCanvas(rc, hud, b);
    return YES;
}

void jfUIHUDHide(RemoteCall *rc, JFUIHUD *hud) {
    if (!rc || !hud || !rc.trojanMem) return;
    if (hud->pid != (int)rc.pid) return;   // ★ v163: 旧 SB 的句柄不发（destroyViews 会走到这）
    if (hud->container) jfUISetU64(rc, hud->container, "setHidden:", 1);
    if (hud->window)    jfUISetU64(rc, hud->window, "setHidden:", 1);
}

uint64_t jfUIHUDNewView(RemoteCall *rc, JFUIHUD *hud, const char *clsName) {
    if (!rc || !hud || !hud->container || !rc.trojanMem) return 0;
    if (hud->pid != (int)rc.pid) return 0;   // ★ v163
    uint64_t v = jfUINewOnMain(rc, clsName);
    if (!v) return 0;
    jfUISetU64(rc, v, "setUserInteractionEnabled:", 0);
    if (!jfUISetObj(rc, hud->container, "addSubview:", v)) return 0;
    return v;
}

// ═══════════════════════════════════════════════════════════════════
//  v184：过录屏（secure UITextField 画布）
// ───────────────────────────────────────────────────────────────────
//  ui 侧只做"搬家"，不重建视图：容器整棵子树原封不动换个爹，
//  因为远程视图不能 release，重建一次就是几十个对象永久泄漏。
//  搬家之后**必须重摆一次画布**（bounds/center/transform），否则坐标系会对不上。
BOOL jfUIHUDSecureSet(RemoteCall *rc, JFUIHUD *hud, int on, NSString **why) {
    if (!rc || !hud || !rc.trojanMem) { if (why) *why = @"RemoteCall 不可用"; return NO; }
    if (hud->pid != (int)rc.pid) { if (why) *why = @"SpringBoard 换进程了，句柄作废"; return NO; }
    if (!hud->window || !hud->container) { if (why) *why = @"窗口/容器还没建"; return NO; }
    // ★ v196：懒创建 —— 第一次开防录屏时才造 UITextField
    // ★ v197：但"关防录屏"（on=0）时以前也会把这个 UITextField 造出来（只看 !hud->secure，
    //   没看 on）—— 关一次功能反而往 SpringBoard 里多塞一个视图 + 一份 retain。
    //   现在：只有 on=1 才造。
    if (on && !hud->secure) {
        uint64_t tf = jfUINewOnMain(rc, "UITextField");
        if (!tf) { if (why) *why = @"UITextField 建不出来"; return NO; }
        jfUISetU64(rc, tf, "setSecureTextEntry:", 0);
        jfUISetU64(rc, tf, "setUserInteractionEnabled:", 0);
        jfUISetU64(rc, tf, "setClipsToBounds:", 0);
        uint64_t clear = jfUIColorRetained(rc, "clearColor");
        if (clear) jfUISetObj(rc, tf, "setBackgroundColor:", clear);
        jfUISetRect(rc, tf, "setFrame:", hud->sceneBounds);
        if (!jfUISetObj(rc, hud->window, "addSubview:", tf)) {
            if (why) *why = @"secure 输入框挂不到窗口上";
            return NO;
        }
        hud->secure = tf;
    }

    // 1) 切 secure 标志
    jfUISetU64(rc, hud->secure, "setSecureTextEntry:", on ? 1 : 0);
    jfUIInvokeNoArg(rc, hud->secure, "layoutIfNeeded");
    jfUISetRect(rc, hud->secure, "setFrame:", hud->sceneBounds);

    // 2) 重新取画布（切 secure 之后 UIKit 可能重建了内部视图）
    uint64_t arr = jfUIGetObj(rc, hud->secure, "subviews");
    uint64_t cv = arr ? jfUIGetObj(rc, arr, "firstObject") : 0;
    if (cv) {
        jfUISetRect(rc, cv, "setFrame:", hud->sceneBounds);
        jfUISetU64(rc, cv, "setClipsToBounds:", 0);
        jfUISetU64(rc, cv, "setUserInteractionEnabled:", 0);
    }

    // 3) 搬家：开 → 塞进 secure 画布；关 → 搬回窗口
    uint64_t parent = on ? (cv ? cv : hud->secure) : hud->window;
    if (!parent) { if (why) *why = @"目标画布是 0"; return NO; }
    if (!jfUISetObj(rc, parent, "addSubview:", hud->container)) {
        if (why) *why = @"addSubview: 失败（搬家没成）";
        return NO;
    }
    hud->canvas = cv;
    hud->secured = on ? 1 : 0;

    // 4) 重摆画布（换爹之后坐标系重新对齐）
    if (!jfUIHUDSetCanvas(rc, hud, hud->sceneBounds)) {
        if (why) *why = @"搬家后重摆画布失败";
        return NO;
    }
    jfUISetU64(rc, hud->window, "setHidden:", 0);
    if (hud->secure && on) jfUISetU64(rc, hud->secure, "setHidden:", 0);

    // 5) 回读验证：容器的爹必须是我们刚挂的那个
    uint64_t sp = jfUIGetObj(rc, hud->container, "superview");
    if (sp != parent) {
        if (why) *why = [NSString stringWithFormat:@"搬家后 superview=0x%llx，应为 0x%llx", sp, parent];
        return NO;
    }
    return YES;
}
