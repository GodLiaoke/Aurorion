//
//  JFTouch.m  （v150）
//  在目标进程（CodeV）里合成 UITouch 并塞回 UIApplication 的事件队列。
//
//  一步一步对应原 dylib 的 PTFakeTouch（source/thirdparty_real/PTFakeTouch.m）：
//    1. UITouch *t = [[UITouch alloc] init]
//    2. [t setValue:<NSValue CGPoint> forKey:@"locationInWindow"]
//    3. [t setValue:@(phase)          forKey:@"phase"]
//    4. UITouchesEvent *ev = [UITouchesEvent eventWithTouches:@[t]]
//    5. [[UIApplication sharedApplication] sendEvent:ev]   ← 主线程
//
//  为什么能远程做：这些 selector 全是"指针进、指针出"，
//  CGPoint 装在 NSValue 里（内存里，不占寄存器），所以 remote_msg 的 x0-x3 完全够用。
//  浮点参数一个都不需要 —— 这就是它比 IOHID 那条路靠谱的地方。
//

#import "JFTouch.h"
#import "JFCore.h"
#import "JFRemote.h"
#import "JFInternal.h"
#import "JFUI.h"

#include <string.h>
#include <sys/mman.h>
#include <dlfcn.h>
#include <math.h>
#include <mach/mach_time.h>

// 已经解析好的 selector（jfMsg 只吃名字）
static inline uint64_t jfMsgSel(RemoteCall *rc, uint64_t obj, uint64_t sel,
                                uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) {
    if (!rc || !obj || !sel) return 0;
    __atomic_add_fetch(&g_jfMsgCalls, 1, __ATOMIC_RELAXED);
    return remote_msg(rc, obj, sel, a0, a1, a2, a3);
}

static uint64_t g_app = 0;        // [UIApplication sharedApplication]
static uint64_t g_win = 0;        // 游戏的 keyWindow
static uint64_t g_touch = 0;      // 本次手势用的 UITouch（每次 Began 换新的）
static uint64_t g_arr = 0;        // 装着 UITouch 的 NSMutableArray（已 retain）
static uint64_t g_evCls = 0;      // UITouchesEvent 类

static uint64_t g_keyWin = 0, g_keyLoc = 0, g_keyPhase = 0;
static uint64_t g_numPhase[4] = {0, 0, 0, 0};

static uint64_t g_typeCStr = 0;   // 目标内存里的 "{CGPoint=dd}"
static uint64_t g_ptBuf = 0;      // 目标内存里的 CGPoint 缓冲区

static int      g_touchPid = 0;
static CGFloat  g_winW = 0, g_winH = 0;

// ★ v163: 手势状态机。以前完全不管 down/move/up 配对：
//   · 一个手势没抬手又发 Began → 系统里那条触摸永远停在 Began，游戏就"卡在下压状态"；
//   · 没按就发 Moved/Ended → 事件被系统丢掉，自瞄看起来"没反应"。
static int      g_lastPhase = 0;              // 0 = 当前没有进行中的手势
static CGPoint  g_lastPoint = {0, 0};

// 目标进程里的一块 0x1000（见 JFUI.h 的 jfUIScratchBuffer）：0x200 objCType / 0x300 CGPoint
// ★ v163: 原来是 rc.trojanMem+0x300 / +0x500 硬编码 —— 栈兜底路径下就是踩别人的活栈帧。
#define JF_TOUCH_TYPE_OFF  0x200
#define JF_TOUCH_PT_OFF    0x300

// 触摸这条路的远程调用也必须串行（RemoteCall 的目标线程只能有一个调用者）。
// jfUILock 是递归锁，Setup 里再进一层没问题。
//
// ★ v163 注意：这里**故意不建 autorelease 池**。KVC 的键字符串是 jfCacheKeyStr 造的，
//   而它内部是 `+stringWithUTF8String:`（autoreleased）而且缓存里没有 retain；
//   这条线程上如果建池再 drain，就会顺手把那些常驻键对象放掉 → 下一回合 KVC 用野指针。
//   代价只是每条事件两个小对象常驻（10Hz 才 20 个/秒），换不崩溃。

BOOL jfTouchReady(void) {
    return g_app != 0 && g_win != 0 && g_arr != 0 && g_evCls != 0 && g_touchPid != 0;
}

void jfTouchReset(void) {
    g_app = g_win = g_touch = g_arr = g_evCls = 0;
    g_keyWin = g_keyLoc = g_keyPhase = 0;
    memset(g_numPhase, 0, sizeof(g_numPhase));
    g_typeCStr = g_ptBuf = 0;
    g_touchPid = 0;
    g_winW = g_winH = 0;
    g_lastPhase = 0;
    g_lastPoint = CGPointZero;
}

BOOL jfTouchSetup(RemoteCall *rc, NSString **why) {
    if (!rc || !rc.trojanMem) { if (why) *why = @"没有 RemoteCall / trojanMem"; return NO; }
    if (g_touchPid == (int)rc.pid && jfTouchReady()) return YES;

    BOOL ok = NO;
    jfUILock();

    // 旧 pid 的句柄全部作废（不 release：远程对象永不 release，铁律①）
    g_app = g_win = g_touch = g_arr = g_evCls = 0;
    g_keyWin = g_keyLoc = g_keyPhase = 0;
    memset(g_numPhase, 0, sizeof(g_numPhase));
    g_typeCStr = g_ptBuf = 0;
    g_touchPid = 0;
    g_winW = g_winH = 0;
    g_lastPhase = 0;
    g_lastPoint = CGPointZero;

    do {
        uint64_t appCls = jfUICls(rc, "UIApplication");
        uint64_t touchCls = jfUICls(rc, "UITouch");
        uint64_t arrCls = jfUICls(rc, "NSMutableArray");
        uint64_t numCls = jfUICls(rc, "NSNumber");
        g_evCls = jfUICls(rc, "UITouchesEvent");
        if (!appCls || !touchCls || !arrCls || !numCls) {
            if (why) *why = @"取不到 UIKit 类（RemoteCall 不健康？）";
            break;
        }
        if (!g_evCls) {
            if (why) *why = @"没有 UITouchesEvent 这个类（系统版本不对？）";
            break;
        }

        g_app = jfMsg(rc, appCls, "sharedApplication", 0, 0, 0, 0);
        if (!jfPtrOK(g_app)) { g_app = 0; if (why) *why = @"[UIApplication sharedApplication] 拿不到"; break; }

        g_win = jfMsg(rc, g_app, "keyWindow", 0, 0, 0, 0);
        if (!jfPtrOK(g_win)) {
            uint64_t wins = jfMsg(rc, g_app, "windows", 0, 0, 0, 0);
            if (jfPtrOK(wins)) g_win = jfMsg(rc, wins, "firstObject", 0, 0, 0, 0);
        }
        if (!jfPtrOK(g_win)) { g_win = 0; if (why) *why = @"拿不到游戏窗口（游戏在前台吗？）"; break; }

        // 窗口尺寸（自瞄换算触摸坐标要用）
        CGRect wb;
        if (jfUIGetRect(rc, g_win, "bounds", &wb)) {
            g_winW = wb.size.width;
            g_winH = wb.size.height;
        }

        // KVC 键（缓存过的常量 NSString）
        // ★ v163: 缓存里是 `+stringWithUTF8String:` 造的 autoreleased 对象，缓存本身不 retain。
        //   我们要用好几年，自己先 retain 一份，别等哪天这条线程的池一 drain 就集体变野指针。
        g_keyWin   = jfKeyString(rc, "window");
        g_keyLoc   = jfKeyString(rc, "locationInWindow");
        g_keyPhase = jfKeyString(rc, "phase");
        if (!g_keyWin || !g_keyLoc || !g_keyPhase) {
            if (why) *why = @"造不出 KVC 键字符串";
            break;
        }
        jfMsg(rc, g_keyWin,   "retain", 0, 0, 0, 0);
        jfMsg(rc, g_keyLoc,   "retain", 0, 0, 0, 0);
        jfMsg(rc, g_keyPhase, "retain", 0, 0, 0, 0);

        // 相位对应的 NSNumber（1/2/3 各一个）
        // ★ v163: numberWithInteger: 是**工厂方法**，返回 autoreleased 对象。
        //   这几个要跨几十个回合一直用，不 retain 就是下一回合对着已死对象发消息 → SIGBUS
        //   （铁律②）。原来一个都没 retain。
        for (int p = 1; p <= 3; p++) {
            uint64_t n = jfMsg(rc, numCls, "numberWithInteger:", (uint64_t)p, 0, 0, 0);
            if (n) jfMsg(rc, n, "retain", 0, 0, 0, 0);
            g_numPhase[p] = n;
        }
        if (!g_numPhase[1] || !g_numPhase[2] || !g_numPhase[3]) {
            if (why) *why = @"NSNumber 相位造不出来";
            break;
        }

        // 装着 touch 的数组（复用，每次事件都指向同一个 touch）
        // ★ v163: +array 同样是 autoreleased，而它要被复用几万次 —— 必须 retain。
        g_arr = jfMsg(rc, arrCls, "array", 0, 0, 0, 0);
        if (!g_arr) { if (why) *why = @"NSMutableArray 失败"; break; }
        jfMsg(rc, g_arr, "retain", 0, 0, 0, 0);

        // 暂存块（栈兜底路径下 trojanMem 是别人的活栈，绝对不能硬写固定偏移）
        g_typeCStr = jfUIScratchBuffer(rc, JF_TOUCH_TYPE_OFF, 0x20);
        g_ptBuf    = jfUIScratchBuffer(rc, JF_TOUCH_PT_OFF,   0x20);
        if (!g_typeCStr || !g_ptBuf) {
            if (why) *why = @"拿不到触摸暂存块（RemoteCall 暂存区不可用）";
            break;
        }
        if (!jfCStringInTarget(rc, g_typeCStr, "{CGPoint=dd}")) {
            if (why) *why = @"写 objCType 失败";
            break;
        }

        // 第一个 UITouch 等到 Began 时再建（见 jfTouchSendLocked）
        ok = YES;
    } while (0);

    if (ok) g_touchPid = (int)rc.pid;   // 只有全部成功才认这个 pid
    jfUIUnlock();
    return ok;
}

// 造一个新的 UITouch 并绑到窗口。
// ★ v163: 每次新手势换一个新对象。UIKit 是按**对象身份**去重的：同一个 UITouch
//   走完 Began→Ended 再拿它发 Began，系统会当成上一条触摸还在/已结束，事件被吞，
//   表现就是"手指卡在下压状态"（自瞄拖不动、屏幕像被按住）。
static uint64_t jfTouchNewLocked(RemoteCall *rc) {
    uint64_t touchCls = jfUICls(rc, "UITouch");
    if (!touchCls) return 0;
    uint64_t t = jfMsg(rc, touchCls, "alloc", 0, 0, 0, 0);
    if (!t) return 0;
    uint64_t inited = jfMsg(rc, t, "init", 0, 0, 0, 0);
    if (!inited) return 0;      // 半初始化对象不 release（铁律①）
    jfMsg(rc, t, "setValue:forKey:", g_win, g_keyWin, 0, 0);
    return t;
}

// 真正发一条触摸事件（调用方必须已持锁、已 setup）
static BOOL jfTouchSendLocked(RemoteCall *rc, int phase, CGPoint pt, NSString **why) {
    if (phase < kJFTouchBegan || phase > kJFTouchEnded) phase = kJFTouchMoved;

    if (phase == kJFTouchBegan) {
        uint64_t t = jfTouchNewLocked(rc);
        if (!t) { if (why) *why = @"新建 UITouch 失败"; return NO; }
        g_touch = t;
        jfMsg(rc, g_arr, "removeAllObjects", 0, 0, 0, 0);
        jfMsg(rc, g_arr, "addObject:", g_touch, 0, 0, 0);
    }
    if (!g_touch || !g_arr || !g_ptBuf || !g_typeCStr) {
        if (why) *why = @"触摸句柄不全（先 Began 再 move/end）";
        return NO;
    }

    // ① 把 CGPoint 写进目标内存（内核写，不劫持线程）
    CGPoint p = pt;
    if (![rc remote_write:g_ptBuf from:&p size:sizeof(p)]) {
        if (why) *why = @"写 CGPoint 失败";
        return NO;
    }

    // ② NSValue 包一层（两个指针参数）
    uint64_t v = jfMsg(rc, jfUICls(rc, "NSValue"), "value:withObjCType:", g_ptBuf, g_typeCStr, 0, 0);
    if (!v) { if (why) *why = @"[NSValue value:withObjCType:] 失败"; return NO; }

    // ③ 设位置
    jfMsg(rc, g_touch, "setValue:forKey:", v, g_keyLoc, 0, 0);

    // ④ 设相位
    jfMsg(rc, g_touch, "setValue:forKey:", g_numPhase[phase], g_keyPhase, 0, 0);

    // ⑤ 造事件（类方法，一个指针参数）
    uint64_t ev = jfMsg(rc, g_evCls, "eventWithTouches:", g_arr, 0, 0, 0);
    if (!ev) { if (why) *why = @"[UITouchesEvent eventWithTouches:] 返回 0"; return NO; }

    // ⑥ 送进应用队列 —— 必须在主线程，而且**必须同步**：异步下去这条事件
    //    可能晚到几百毫秒，自瞄的反馈环直接失稳。
    uint64_t perform = jfUISel(rc, "performSelectorOnMainThread:withObject:waitUntilDone:");
    uint64_t sendSel = jfUISel(rc, "sendEvent:");
    if (!perform || !sendSel) { if (why) *why = @"取 selector 失败"; return NO; }
    jfMsgSel(rc, g_app, perform, sendSel, ev, 1, 0);   // waitUntilDone = YES
    if (!rc.trojanMem) { if (why) *why = @"RemoteCall 在使用中失效"; return NO; }

    return YES;
}

// 手势状态机：保证 Began/Moved/Ended 一定配对，而且不会连着两个 Began 不收尾。
static BOOL jfTouchStepLocked(RemoteCall *rc, int phase, CGPoint pt, NSString **why) {
    BOOL ok = NO;
    do {
        // ★ v163: 本来就没按着却收到 Ended —— 直接当成功，**不要**补一个 Began+Ended，
        //   那会在游戏里凭空点一下（点到菜单/开火键）。
        if (phase == kJFTouchEnded && g_lastPhase == 0) { ok = YES; break; }

        if (phase == kJFTouchBegan && g_lastPhase != 0) {
            // 上一个手势没抬手，又来了新的 Began → 先把老的补一个 Ended
            if (!jfTouchSendLocked(rc, kJFTouchEnded, g_lastPoint, why)) break;
            g_lastPhase = 0;
        }
        if (phase != kJFTouchBegan && g_lastPhase == 0) {
            // 没有进行中的手势却来了 move → 先补一个 Began，否则这条事件会被系统丢掉
            if (!jfTouchSendLocked(rc, kJFTouchBegan, pt, why)) break;
            g_lastPhase = kJFTouchBegan;
        }
        if (!jfTouchSendLocked(rc, phase, pt, why)) break;
        g_lastPhase = (phase == kJFTouchEnded) ? 0 : phase;
        g_lastPoint = pt;
        ok = YES;
    } while (0);
    return ok;
}

BOOL jfTouchAt(RemoteCall *rc, int phase, CGFloat x, CGFloat y, NSString **why) {
    if (!rc || !rc.trojanMem) { if (why) *why = @"没有 RemoteCall"; return NO; }
    // ★ v163: NaN/Inf 进 UIKit 是未定义行为（坐标会变成天文数字，视图/事件链直接炸）
    if (!isfinite((double)x) || !isfinite((double)y)) {
        if (why) *why = @"坐标不是有限数";
        return NO;
    }

    BOOL ok = NO;
    jfUILock();                          // ★ v163: 触摸这条路的远程调用原来完全没串行
    if (g_touchPid != (int)rc.pid || !jfTouchReady()) {
        ok = jfTouchSetup(rc, why);      // 递归锁，安全
    } else {
        ok = YES;
    }
    if (ok) ok = jfTouchStepLocked(rc, phase, CGPointMake(x, y), why);
    jfUIUnlock();
    return ok;
}

BOOL jfTouchProbe(RemoteCall *rc) {
    JFCore *core = [JFCore shared];
    NSString *why = nil;
    if (!jfTouchSetup(rc, &why)) {
        return NO;
    }

    CGFloat cx = g_winW > 1 ? g_winW * 0.5 : 200;
    CGFloat cy = g_winH > 1 ? g_winH * 0.5 : 400;

    why = nil;
    if (!jfTouchAt(rc, kJFTouchBegan, cx, cy, &why)) {
        return NO;
    }

    usleep(15000);
    why = nil;
    if (!jfTouchAt(rc, kJFTouchMoved, cx + 24, cy + 8, &why)) {
        return NO;
    }

    usleep(15000);
    why = nil;
    if (!jfTouchAt(rc, kJFTouchEnded, cx + 24, cy + 8, &why)) {
        return NO;
    }
    return YES;
}

BOOL jfTouchWindowSize(RemoteCall *rc, CGFloat *w, CGFloat *h) {
    if (!rc || !g_win || !rc.trojanMem) return NO;
    // ★ v163: g_win 是某个进程里的指针。pid 变了它还指着旧进程的地址，
    //   继续 [g_win bounds] = 对着野指针发消息。
    if (g_touchPid != (int)rc.pid) return NO;
    CGRect b;
    if (!jfUIGetRect(rc, g_win, "bounds", &b)) return NO;
    if (b.size.width < 1 || b.size.height < 1) return NO;   // 别把 0 尺寸当窗口尺寸用
    g_winW = b.size.width; g_winH = b.size.height;
    if (w) *w = g_winW;
    if (h) *h = g_winH;
    return YES;
}


#pragma mark - SpringBoard HID 后端（v155：不碰游戏进程）

// 在目标进程里 dlsym（RTLD_DEFAULT = -2）。字符串用 remote_alloc_str 放到目标里。
// ★ v163: 这 3 条远程调用必须整段持锁 —— 否则和 ESP tick 撞在同一条目标线程上。
//   （只锁这一个符号，不能把整个探路都锁住：探路一个符号最长 6s，锁整段会把 ESP 冻住。）
static uint64_t jfSym(RemoteCall *rc, const char *name) {
    if (!rc || !rc.trojanMem || !name) return 0;
    uint64_t f = 0;
    jfUILock();
    do {
        uint64_t str = remote_alloc_str(rc, name);
        if (!str) break;
        f = RemoteArbCallWithTimeout(3, rc, dlsym, (uint64_t)-2, str);
        RemoteArbCallWithTimeout(3, rc, free, str);
    } while (0);
    jfUIUnlock();
    return f;
}

static uint64_t jfArbLocked(RemoteCall *rc, void *fn, uint64_t a0, uint64_t a1, uint64_t a2) {
    jfUILock();
    uint64_t r = RemoteArbCallWithTimeout(5, rc, (void *)fn, a0, a1, a2);
    jfUIUnlock();
    return r;
}

// ══════════════════════════════════════════════════════════════════
//  ★ v214.0：EventSystemClient 创建 —— 老代码参数是错的，这才是"权限被拒"的真相
//
//  老代码：jfArbLocked(rcSB, fnCreate, 1, 0, 0)
//          → x0=1（allocator 传了个 1！）、x1=0（type=0）
//  真实原型：
//    IOHIDEventSystemClientRef
//    IOHIDEventSystemClientCreateWithType(CFAllocatorRef allocator,
//                                         IOHIDEventSystemClientType type,
//                                         CFDictionaryRef properties);
//  枚举：  kIOHIDEventSystemClientTypeMonitor = 1
//          kIOHIDEventSystemClientTypeAdmin   = 2   ← dispatch 合成事件要这个
//          kIOHIDEventSystemClientTypeInject  = 3
//  type=0 是不存在的类型 → 直接返回 NULL。所以日志里那句"权限被拒"是冤的，
//  SpringBoard 一直有权限，是我们把参数写错了。
//  这里按 2 → 3 → 1 依次试，哪个能出 client 用哪个（不同 iOS 版本 Admin 语义有差异）。
// ══════════════════════════════════════════════════════════════════
static const uint32_t kJFHIDClientTypes[3] = { 2, 3, 1 };   // Admin / Inject / Monitor

static uint64_t jfHIDCreateClient(RemoteCall *rcSB, uint64_t fnCreate, int *whichType,
                                  const char **names) {
    if (whichType) *whichType = 0;
    if (names) *names = NULL;
    static const char *tn[3] = { "Admin", "Inject", "Monitor" };
    for (int i = 0; i < 3; i++) {
        uint64_t c = jfArbLocked(rcSB, (void *)fnCreate, 0, (uint64_t)kJFHIDClientTypes[i], 0);
        if (c) {
            if (whichType) *whichType = (int)kJFHIDClientTypes[i];
            if (names) *names = tn[i];
            return c;
        }
    }
    return 0;
}

static BOOL jfTouchProbeSBLocked(RemoteCall *rcSB) {
    JFCore *core = [JFCore shared];
    if (!rcSB || !rcSB.trojanMem) {
        return NO;
    }


    static const char *names[] = {
        "IOHIDEventSystemClientCreateWithType",
        "IOHIDEventSystemClientDispatchEvent",
        "IOHIDEventCreate",
        "IOHIDEventCreateDigitizerEvent",
        "IOHIDEventCreateDigitizerFingerEvent",
        "IOHIDEventSetIntegerValue",
        "IOHIDEventSetFloatValue",
        "IOHIDEventAppendEvent",
        "mach_absolute_time",
        "BKSHIDEventSetDigitizerInfo",
        "BKSHIDEventSetIntegerValue",
        "BKSHIDEventGetDigitizerInfo",
        "BKSHIDEventCreate",
        "BKSHIDEventCreateWithIntegerValue",
    };
    const int n = (int)(sizeof(names) / sizeof(names[0]));
    uint64_t fn[32] = {0};
    int found = 0;
    for (int i = 0; i < n; i++) {
        fn[i] = jfSym(rcSB, names[i]);
        if (fn[i]) found++;
    }

    // IOHIDEventSystemClientCreateWithType(allocator, type, properties)
    // ★ v214.0：原来传的是 (1, 0, 0) —— allocator=1、type=0 → 必然 NULL。
    int idxCreate = 0, idxDispatch = 1, idxCreate2 = 2, idxSetInt = 5;
    if (!fn[idxCreate]) {
        return NO;
    }
    int ct = 0; const char *cn = NULL;
    uint64_t client = jfHIDCreateClient(rcSB, fn[idxCreate], &ct, &cn);

    if (fn[idxCreate2]) {
        uint64_t ts = 0;
        if (fn[8]) ts = jfArbLocked(rcSB, (void *)fn[8], 0, 0, 0);
        uint64_t ev = jfArbLocked(rcSB, (void *)fn[idxCreate2], 0, ts, 0);
        if (ev && fn[idxSetInt]) {
            // kIOHIDEventFieldDigitizerX = 11<<16 = 0xB0000，坐标是 16.16 定点
            uint64_t r = jfArbLocked(rcSB, (void *)fn[idxSetInt],
                                     ev, 0xB0000, (uint64_t)(200 << 16));
        }
        if (ev && fn[idxDispatch] && client) {
            uint64_t r = jfArbLocked(rcSB, (void *)fn[idxDispatch], client, ev, 0);
        }
    }

    return YES;
}

// ★ v163: 探路这一路全是 remote_alloc_str + RemoteArbCall（dlsym / IOHID 调用），
//   原来完全没进锁：和 ESP 的 tick 同时打 SpringBoard 就是两条线程抢同一条目标线程。
//   这里按"一次远程调用"加锁（jfSym 自己锁，下面每条 RemoteArbCall 各锁一次），
//   而不是整段锁 —— 探路可能跑几十秒，锁整段会把 ESP 直接冻死。
BOOL jfTouchProbeSB(RemoteCall *rcSB) {
    return jfTouchProbeSBLocked(rcSB);
}

// ══════════════════════════════════════════════════════════════════
//  ★ v213.24：SpringBoard 里的系统级 HID 触摸
//
//  为什么在 SB 里发：往游戏进程建 RemoteCall 会杀游戏（v213.3 实测
//  `Remote call faulted at getpid entry pc=0x201`）。SB 是系统进程，
//  它的 IOHIDEventSystemClient（Admin 类型）能把事件投进系统 HID 流，
//  前台游戏会当成"一根真手指"收到。
//
//  ★ 浮点寄存器的坑（这是这条路的唯一技术障碍）：
//     IOHIDEvent 的坐标是 double，按 ARM64 ABI 走 d0-d7；
//     而 darksword 的 RemoteCall 只布 x0-x7（通用寄存器），d 里是目标线程的残留值。
//     所以：**不要指望 create 时传进去的坐标**。create 只当造容器（d 是什么都无所谓），
//     真正的坐标事后用 IOHIDEventSetIntegerValue(field, v<<16) 按 16.16 定点写 ——
//     这条 API 的 3 个参数全是整数，正好塞进 x0-x2。
//
//  ★ 为什么不能拿它做自瞄：一次触摸 = createDigitizer + createFinger +
//     setInteger×2 + append + dispatch + release ≈ 7 次跨进程调用。
//     每次 RemoteArbCall 是毫秒级的（切线程 + 异常往返）。
//     120fps 下就是每秒 840 次调用 —— 只会把 SpringBoard 拖死。
//     所以：单次点按/开火/探针用它；每帧自瞄用写 ControlRotation。
// ══════════════════════════════════════════════════════════════════

static uint64_t g_sbClient   = 0;
static uint64_t g_sbPid      = 0;
static uint64_t g_fDigitizer = 0, g_fFingerQ = 0, g_fFinger = 0;
int64_t jfTouchSenderID(void);
static int g_sidWarned = 0;
static uint32_t g_fingerIdx = 7, g_fingerId = 33;   // 合成手指 index/identity（提前声明）
static uint64_t g_floatStub;                 /* float 布桩页（v17 提前声明） */
BOOL jfTouchFloatSetup(RemoteCall *rcSB, NSString **why);
int g_lastChannel = 0;   // 1=本进程 2=SpringBoard
static uint64_t g_fAppend    = 0, g_fSetInt  = 0, g_fSetFloat = 0, g_fDispatch = 0;
static uint64_t g_fMachTime  = 0, g_fRelease = 0;
static int      g_sbFails    = 0;
static BOOL     g_sbLogged   = NO;

#define kJFHIDFieldX  0xB0000u   // kIOHIDEventFieldDigitizerX
#define kJFHIDFieldY  0xB0001u   // kIOHIDEventFieldDigitizerY
// ★ v214.3：这几个字段以前**从来没设过**，全靠 create 时那几个参数"碰运气"——
//   create 只塞得进 8 个寄存器（RemoteCall 的上限），range/touch/options 在 x8+，
//   于是合成手指的 range/touch 是目标线程寄存器里的垃圾值 → 系统有时认、有时不认。
//   表现：自瞄标定十次里有八次"拖 60 点视角纹丝不动"，偶尔一次能通。
//   现在建完事件再用 SetIntegerValue（纯整数，塞得进 3 个参数）把这几项写死。
#define kJFHIDFieldZ        0xB0002u
#define kJFHIDFieldButton   0xB0003u
#define kJFHIDFieldType     0xB0004u
#define kJFHIDFieldIndex    0xB0005u
#define kJFHIDFieldIdentity 0xB0006u
#define kJFHIDFieldEventMask 0xB0007u
#define kJFHIDFieldRange    0xB0008u
#define kJFHIDFieldTouch    0xB0009u
#define kJFHIDMaskRangeTouch 3u  /* kIOHIDDigitizerEventRange|kIOHIDDigitizerEventTouch */
// ★ v228.71：**照直装 Touch.mm 的三个致命字段**（这是"按下成功但游戏一点反应没有"的真因）
//
//   直装 `JFMakeHIDAtPoint` / `JFMakeHIDFromTouch`（Touch.mm:100~145）实测能动的写法：
//     · 手事件 eventMask = **2**（只有 Touch；我们以前传 3）
//     · 指事件 eventMask = Began **7** / Moved **3** / Ended **3**（我们以前反着：Began 3、Move 7）
//     · **每个事件都要 `IOHIDEventSetIntegerValue(ev, 720921, 1)`**
//       720921 = 0xB0019 = kIOHIDEventFieldDigitizerIsDisplayIntegrated
//       —— 不设它，系统把这个合成事件当成"外接数位板"，不进触摸管线，游戏收不到。
//   我们之前三条全错，`jfAimTouchBegin` 只是"事件对象造出来了"，并不代表落到了游戏。
#define kJFHIDFieldIsDisplayIntegrated 0xB0019u
#define kJFHIDMaskHandTouch  2u  /* 容器事件：kIOHIDDigitizerEventTouch */
#define kJFHIDMaskFingerBegan 7u /* Began：Touch|Range|InRange */
#define kJFHIDMaskFingerMove  3u /* Moved/Ended：Range|Touch */
#define kJFHIDFingerIndex 7u     // 和真手指的 index 错开
#define kJFHIDFingerId    33u

BOOL jfTouchSBReady(void) {
    return g_sbClient != 0 && g_fDispatch != 0 && g_fAppend != 0 &&
           (g_fDigitizer != 0) && (g_fFingerQ || g_fFinger);
}

// ★ v223.3：**没起爆就绝不往 SpringBoard 里写代码**。
//   jf_run 19 的注销就是这条：还没起爆（KRW 未就绪）时点了「触摸探针」/切了「陀螺仪」，
//   于是我们在 SB 里 mmap(RWX) + 写布桩 + 远程调用 —— SB 里那些指针（scratch/trojanMem）
//   没有 KRW 支撑是野的，一跳就崩，表现就是整个桌面注销重开。
//   HID 注入本来就必须有 KRW（布桩要写 SB 内存），所以这里直接拒绝并把话说清楚。
static BOOL jfTouchNeedKRW(NSString **why) {
    if ([[JFCore shared] ready]) return YES;
    if (why) *why = @"还没起爆（KRW 未就绪）：往 SpringBoard 写代码会把桌面搞注销 —— 先点「一键开整」";
    return NO;
}

// ★ v15：给合成事件盖真实 digitizer 的 senderID（没有 senderID 的事件会被 backboardd 丢）
static int64_t g_touchSenderID = 0;
int64_t jfTouchSenderID(void) { return g_touchSenderID; }

static void jfTouchStampSender(uint64_t ev) {
    if (!ev) return;
    typedef void (*setFn)(uint64_t, uint64_t);
    setFn f = (setFn)dlsym(RTLD_DEFAULT, "IOHIDEventSetSenderID");
    if (!f || !g_touchSenderID) return;
    f(ev, g_touchSenderID);
}

BOOL jfTouchSBSetup(RemoteCall *rcSB, NSString **why) {
    JFCore *core = [JFCore shared];
    if (!jfTouchNeedKRW(why)) return NO;
    if (!rcSB || !rcSB.trojanMem) {
        if (why) *why = @"没有 SpringBoard RemoteCall";
        return NO;
    }
    if (g_sbPid == (uint64_t)rcSB.pid && jfTouchSBReady()) return YES;

    g_sbPid = (uint64_t)rcSB.pid;
    g_sbClient = 0; g_sbFails = 0;

    g_fDigitizer = jfSym(rcSB, "IOHIDEventCreateDigitizerEvent");
    g_fFingerQ   = jfSym(rcSB, "IOHIDEventCreateDigitizerFingerEventWithQuality");
    g_fFinger    = jfSym(rcSB, "IOHIDEventCreateDigitizerFingerEvent");
    g_fAppend    = jfSym(rcSB, "IOHIDEventAppendEvent");
    g_fSetInt    = jfSym(rcSB, "IOHIDEventSetIntegerValue");
    g_fDispatch  = jfSym(rcSB, "IOHIDEventSystemClientDispatchEvent");
    g_fSetFloat  = jfSym(rcSB, "IOHIDEventSetFloatValue");
    g_fMachTime  = jfSym(rcSB, "mach_absolute_time");
    g_fRelease   = jfSym(rcSB, "CFRelease");
    uint64_t fnCreate = jfSym(rcSB, "IOHIDEventSystemClientCreateWithType");

    if (!fnCreate || !g_fDispatch || !g_fAppend || !g_fDigitizer || !(g_fFingerQ || g_fFinger)) {
        if (why) *why = @"IOHID 关键符号缺失";
        return NO;
    }

    // kIOHIDEventSystemClientTypeAdmin = 2（★ v214.0：原来说的 1 是 Monitor，参数还错位成了 allocator）
    {
        int ct = 0; const char *cn = NULL;
        g_sbClient = jfHIDCreateClient(rcSB, fnCreate, &ct, &cn);
    }
    if (!g_sbClient) {
        if (why) *why = @"IOHIDEventSystemClientCreateWithType 三种 type 全返回 0";
        return NO;
    }
    return YES;
}

BOOL jfTouchSBAt(RemoteCall *rcSB, int phase, CGFloat x, CGFloat y, NSString **why) {
    if (!jfTouchSBReady()) { if (why) *why = @"SB HID 未初始化"; return NO; }
    if (x < 0) x = 0;
    if (y < 0) y = 0;

    uint64_t ts = g_fMachTime ? jfArbLocked(rcSB, (void *)g_fMachTime, 0, 0, 0) : 0;
    uint32_t mask = (phase == kJFTouchBegan) ? 7u : 3u;
    uint32_t btn  = (phase == kJFTouchEnded) ? 0u : 1u;

    // hand 事件：type=3(hand)。d0-d4 是残留值，这里只当容器用，不读回坐标。
    uint64_t hand = jfSBMakeHand(rcSB, ts, 3u, (double)x, (double)y);
    if (!hand) {
        g_sbFails++;
        if (why) *why = @"IOHIDEventCreateDigitizerEvent 返回 0";
        return NO;
    }

    uint64_t fin = 0;
    if (g_fFingerQ) fin = jfSBMakeFinger(rcSB, ts, g_fingerIdx, g_fingerId, 7u, (double)x, (double)y);
    if (!fin && g_fFinger) {
        fin = RemoteArbCallWithTimeout(2, rcSB, (void *)g_fFinger,
                (uint64_t)0, ts, (uint64_t)g_fingerIdx, (uint64_t)g_fingerId,
                (uint64_t)7, (uint64_t)1, (uint64_t)0, (uint64_t)0);
    }
    if (!fin) {
        g_sbFails++;
        if (g_fRelease) jfArbLocked(rcSB, (void *)g_fRelease, hand, 0, 0);
        if (why) *why = @"CreateDigitizerFingerEvent 返回 0";
        return NO;
    }

    // ★ v17：**坐标必须用 float 设，而且 hand 和 finger 都要设**。
    //   根因：`IOHIDEventCreateDigitizerEvent` 要十几个参数，我们的 RemoteCall 一次只能传 8 个
    //   → x/y/range/touch 全落在栈参数里，建出来的 hand 事件坐标是垃圾
    //   （SimulateTouch 在本进程直接调用，没有这个限制，所以它能点）。
    {
        BOOL setH = NO, setF = NO;
        if (g_fSetFloat) {
            if (!g_floatStub) jfTouchFloatSetup(rcSB, NULL);
            if (g_floatStub) {
                BOOL a1 = jfTouchSetFloat(rcSB, hand, kJFHIDFieldX, (float)x);
                BOOL a2 = jfTouchSetFloat(rcSB, hand, kJFHIDFieldY, (float)y);
                BOOL b1 = jfTouchSetFloat(rcSB, fin,  kJFHIDFieldX, (float)x);
                BOOL b2 = jfTouchSetFloat(rcSB, fin,  kJFHIDFieldY, (float)y);
                setH = (a1 && a2); setF = (b1 && b2);
            }
        }
        if (g_fSetInt) {
            if (!setH) {
                jfArbLocked(rcSB, (void *)g_fSetInt, hand, kJFHIDFieldX, (uint64_t)((int64_t)(x * 65536.0)));
                jfArbLocked(rcSB, (void *)g_fSetInt, hand, kJFHIDFieldY, (uint64_t)((int64_t)(y * 65536.0)));
            }
            if (!setF) {
                jfArbLocked(rcSB, (void *)g_fSetInt, fin, kJFHIDFieldX, (uint64_t)((int64_t)(x * 65536.0)));
                jfArbLocked(rcSB, (void *)g_fSetInt, fin, kJFHIDFieldY, (uint64_t)((int64_t)(y * 65536.0)));
            }
        }
        static int sCoordLog = 0;
        if (sCoordLog++ < 3) {
        }
    }
    // ★ v16：**SB 路也要盖 senderID**（SimulateTouch 之所以能点，sendeID 是关键之一）
    {
        int64_t sid = jfTouchSenderID();
        if (sid) {
            typedef void (*setFn)(uint64_t, uint64_t);
            void *f = dlsym(RTLD_DEFAULT, "IOHIDEventSetSenderID");
            if (f) {
                jfArbLocked(rcSB, f, hand, (uint64_t)sid, 0);
                jfArbLocked(rcSB, f, fin, (uint64_t)sid, 0);
            } else if (!g_sidWarned) { g_sidWarned = 1;
            }
        }
    }
    jfArbLocked(rcSB, (void *)g_fAppend, hand, fin, 0);
    if (g_fRelease) jfArbLocked(rcSB, (void *)g_fRelease, fin, 0, 0);

    uint64_t r = jfArbLocked(rcSB, (void *)g_fDispatch, g_sbClient, hand, 0);
    if (g_fRelease) jfArbLocked(rcSB, (void *)g_fRelease, hand, 0, 0);

    if (!g_sbLogged) {
        g_sbLogged = YES;
    }
    return YES;
}

// ══════════════════════════════════════════════════════════════════
//  ★ v213.33：触摸"流"（自瞄专用）
//
//  为什么另开一条而不是每次 jfTouchSBAt：
//    一次 jfTouchSBAt ≈ 8 次跨进程调用（mach_time + digitizer + finger +
//    setInt×2 + append + release×2 + dispatch）。自瞄 30Hz 就是 240 次/秒，SpringBoard 顶不住。
//    流模式：Began 时把那套对象建好**留着**，之后每帧 Move 只做
//    setInt(X) + setInt(Y) + dispatch = **3 次调用**。30Hz = 90 次/秒，可以吃。
//
//  注意：坐标是**显示坐标（竖屏点，0..402 / 0..874）**，不是游戏的横屏坐标。
//    横屏游戏的触摸空间被窗口服务器转过，所以自瞄那边用 2×2 矩阵标定
//    "每个点的拖动 → 多少度视角"，方向/正负全由实测决定，不猜。
// ══════════════════════════════════════════════════════════════════
// 前置声明（v213.39 的浮点布桩在文件后面定义，但流按下时就要用）
static uint64_t g_floatStub;
BOOL jfTouchFloatSetup(RemoteCall *rcSB, NSString **why);
BOOL jfTouchSetFloat(RemoteCall *rcSB, uint64_t ev, uint32_t field, float v);

static uint64_t g_strHand = 0, g_strFin = 0;
static CGFloat  g_strX = 0, g_strY = 0;

BOOL jfTouchSBStreamActive(void) { return (g_strHand && g_strFin) ? YES : NO; }

BOOL jfTouchSBStreamBegin(RemoteCall *rcSB, CGFloat x, CGFloat y, NSString **why) {
    if (!jfTouchSBReady()) { if (why) *why = @"SB HID 未初始化"; return NO; }
    if (g_strHand || g_strFin) { if (why) *why = @"流已经在按"; return NO; }
    if (x < 1) x = 1;
    if (y < 1) y = 1;
    // 每次按都换一个手指编号（固定 7/33 是最好认的指纹）
    g_fingerIdx = 2 + (uint32_t)(arc4random_uniform(6));
    g_fingerId  = 40 + (uint32_t)(arc4random_uniform(60));

    uint64_t ts = g_fMachTime ? jfArbLocked(rcSB, (void *)g_fMachTime, 0, 0, 0) : 0;
    // ★ v214.3：mask 2 → 3（range|touch）。只有 range 的那一版系统当"悬停"处理，游戏不吃
    uint64_t hand = RemoteArbCallWithTimeout(2, rcSB, (void *)g_fDigitizer,
                    (uint64_t)0, ts, (uint64_t)3, (uint64_t)0, (uint64_t)0,
                    (uint64_t)kJFHIDMaskRangeTouch, (uint64_t)0, (uint64_t)0,
                    (uint64_t)0, (uint64_t)0);
    if (!hand) { g_sbFails++; if (why) *why = @"digitizer 建不出来"; return NO; }

    uint64_t fin = 0;
    if (g_fFingerQ) {
        fin = RemoteArbCallWithTimeout(2, rcSB, (void *)g_fFingerQ,
                (uint64_t)0, ts, (uint64_t)g_fingerIdx, (uint64_t)g_fingerId,
                (uint64_t)7, (uint64_t)1, (uint64_t)1, (uint64_t)0);
    } else {
        fin = RemoteArbCallWithTimeout(2, rcSB, (void *)g_fFinger,
                (uint64_t)0, ts, (uint64_t)g_fingerIdx, (uint64_t)g_fingerId,
                (uint64_t)7, (uint64_t)1, (uint64_t)0, (uint64_t)0);
    }
    if (!fin) {
        g_sbFails++;
        if (g_fRelease) jfArbLocked(rcSB, (void *)g_fRelease, hand, 0, 0);
        if (why) *why = @"finger 建不出来";
        return NO;
    }
    if (g_fSetInt) {
        // ★ v214.3：Range/Touch/EventMask 显式钉死（create 塞不进 x8+ 那几个参数）
        jfArbLocked(rcSB, (void *)g_fSetInt, hand, kJFHIDFieldType, 3);
        jfArbLocked(rcSB, (void *)g_fSetInt, hand, kJFHIDFieldEventMask, kJFHIDMaskRangeTouch);
        jfArbLocked(rcSB, (void *)g_fSetInt, hand, kJFHIDFieldRange, 1);
        jfArbLocked(rcSB, (void *)g_fSetInt, hand, kJFHIDFieldTouch, 1);
        jfArbLocked(rcSB, (void *)g_fSetInt, fin, kJFHIDFieldType, 3);
        jfArbLocked(rcSB, (void *)g_fSetInt, fin, kJFHIDFieldIndex, g_fingerIdx);
        jfArbLocked(rcSB, (void *)g_fSetInt, fin, kJFHIDFieldIdentity, g_fingerId);
        jfArbLocked(rcSB, (void *)g_fSetInt, fin, kJFHIDFieldEventMask, 7);
        jfArbLocked(rcSB, (void *)g_fSetInt, fin, kJFHIDFieldRange, 1);
        jfArbLocked(rcSB, (void *)g_fSetInt, fin, kJFHIDFieldTouch, 1);
        jfArbLocked(rcSB, (void *)g_fSetInt, fin, kJFHIDFieldX, (uint64_t)((int64_t)(x * 65536.0)));
        jfArbLocked(rcSB, (void *)g_fSetInt, fin, kJFHIDFieldY, (uint64_t)((int64_t)(y * 65536.0)));
        // ★ v228.71：**IsDisplayIntegrated 必须为 1**（直装 Touch.mm 每个事件都设）。
        //   不设 = 系统当成外接数位板，不进触摸管线 → 游戏收不到（"按下成功但毫无反应"）。
        jfArbLocked(rcSB, (void *)g_fSetInt, hand, kJFHIDFieldIsDisplayIntegrated, 1);
        jfArbLocked(rcSB, (void *)g_fSetInt, fin, kJFHIDFieldIsDisplayIntegrated, 1);
    }
    // ★ v213.39：补"真手指"的物理特征（以前全是 0，一眼假）
    if (g_fSetFloat) {
        static int sFloatTried = 0;
        if (!g_floatStub && sFloatTried < 1) { sFloatTried = 1; jfTouchFloatSetup(rcSB, NULL); }
        if (g_floatStub) {
            jfTouchSetFloat(rcSB, fin, 0xB0011u, 1.0f);          // Quality
            jfTouchSetFloat(rcSB, fin, 0xB000Au, 0.62f);         // Pressure
            jfTouchSetFloat(rcSB, fin, 0xB0012u, 0.95f);         // Density
            jfTouchSetFloat(rcSB, fin, 0xB0014u, 6.5f);          // MajorRadius(px)
            jfTouchSetFloat(rcSB, fin, 0xB0015u, 5.8f);          // MinorRadius(px)
        }
    }
    jfArbLocked(rcSB, (void *)g_fAppend, hand, fin, 0);
    jfArbLocked(rcSB, (void *)g_fDispatch, g_sbClient, hand, 0);

    g_strHand = hand;
    g_strFin  = fin;
    g_strX = x; g_strY = y;
    return YES;
}

BOOL jfTouchSBStreamMove(RemoteCall *rcSB, CGFloat x, CGFloat y) {
    if (!g_strHand || !g_strFin || !g_fSetInt) return NO;
    if (x < 1) x = 1;
    if (y < 1) y = 1;
    jfArbLocked(rcSB, (void *)g_fSetInt, g_strFin, kJFHIDFieldX, (uint64_t)((int64_t)(x * 65536.0)));
    jfArbLocked(rcSB, (void *)g_fSetInt, g_strFin, kJFHIDFieldY, (uint64_t)((int64_t)(y * 65536.0)));
    jfArbLocked(rcSB, (void *)g_fDispatch, g_sbClient, g_strHand, 0);
    g_strX = x; g_strY = y;
    return YES;
}

BOOL jfTouchSBStreamEnd(RemoteCall *rcSB) {
    if (!g_strHand && !g_strFin) return YES;
    // 抬手：另造一个 mask=0 的 finger 事件发出去（原地抬起），再把流里的对象释放掉
    if (jfTouchSBReady()) {
        uint64_t ts = g_fMachTime ? jfArbLocked(rcSB, (void *)g_fMachTime, 0, 0, 0) : 0;
        uint64_t hand = RemoteArbCallWithTimeout(2, rcSB, (void *)g_fDigitizer,
                        (uint64_t)0, ts, (uint64_t)3, (uint64_t)0, (uint64_t)0,
                        (uint64_t)2, (uint64_t)0, (uint64_t)0, (uint64_t)0, (uint64_t)0);
        if (hand) {
            uint64_t fin = 0;
            if (g_fFingerQ) {
                fin = RemoteArbCallWithTimeout(2, rcSB, (void *)g_fFingerQ,
                        (uint64_t)0, ts, (uint64_t)g_fingerIdx, (uint64_t)g_fingerId,
                        (uint64_t)0, (uint64_t)0, (uint64_t)0, (uint64_t)0);
            } else if (g_fFinger) {
                fin = RemoteArbCallWithTimeout(2, rcSB, (void *)g_fFinger,
                        (uint64_t)0, ts, (uint64_t)g_fingerIdx, (uint64_t)g_fingerId,
                        (uint64_t)0, (uint64_t)0, (uint64_t)0, (uint64_t)0);
            }
            if (fin) {
                if (g_fSetInt) {
                    jfArbLocked(rcSB, (void *)g_fSetInt, fin, kJFHIDFieldX, (uint64_t)((int64_t)(g_strX * 65536.0)));
                    jfArbLocked(rcSB, (void *)g_fSetInt, fin, kJFHIDFieldY, (uint64_t)((int64_t)(g_strY * 65536.0)));
                }
                jfArbLocked(rcSB, (void *)g_fAppend, hand, fin, 0);
                jfArbLocked(rcSB, (void *)g_fDispatch, g_sbClient, hand, 0);
                if (g_fRelease) jfArbLocked(rcSB, (void *)g_fRelease, fin, 0, 0);
            }
            if (g_fRelease) jfArbLocked(rcSB, (void *)g_fRelease, hand, 0, 0);
        }
    }
    if (g_fRelease) {
        if (g_strFin)  jfArbLocked(rcSB, (void *)g_fRelease, g_strFin, 0, 0);
        if (g_strHand) jfArbLocked(rcSB, (void *)g_fRelease, g_strHand, 0, 0);
    }
    g_strHand = 0; g_strFin = 0;
    return YES;
}

// ══════════════════════════════════════════════════════════════════
//  ★ v213.38：陀螺仪注入（和触摸同一条 Admin HID 通道）
//
//  为什么要布桩：`IOHIDEventCreateGyroEvent(alloc, ts, type, double x, double y,
//  double z, options)` —— 三个坐标是 **double（d0-d2）**，而 darksword 的
//  RemoteCall 只布 x0-x7 通用寄存器（浮点寄存器是目标线程的残留值）。
//  触摸那条路当年就是卡在这，才改用 IOHIDEventSetIntegerValue（16.16 定点）。
//  陀螺仪的字段没有整数版 setter，所以这次直接把 5 条指令写进 SpringBoard
//  的一页可执行内存，用整数寄存器搬 double 位模式：
//
//      mov  w3, wzr        ; options = 0
//      fmov d0, x3         ; x 角速度（位模式）
//      fmov d1, x4         ; y
//      fmov d2, x5         ; z
//      br   x6             ; → IOHIDEventCreateGyroEvent
//
//  这样 x0..x6 全是整数，RemoteCall 一次调用就能造出真正的陀螺仪事件，
//  再由同一个 Admin EventSystemClient dispatch 进系统 HID 流。
//  效果和"玩家真的转了手机"一模一样（Core-SET 的 com.okdemo.gyroaim 就是这个思路，
//  区别是它在游戏进程内 hook CMMotionManager，我们在系统 HID 层喂样本）。
// ══════════════════════════════════════════════════════════════════
// ★ v213.39：float 版布桩（IOHIDEventSetFloatValue 的值在 s0）
//     fmov s0, w2   ; 0x1E270040
//     br   x3       ; 0xD61F0060
//   用来给合成手指补 quality / pressure / density / 半径 —— Core-SET 的
//   digitizer 事件带着完整的"手掌特征"，我们以前全是 0，是最容易被识别的一处。


BOOL jfTouchFloatSetup(RemoteCall *rcSB, NSString **why) {
    if (g_floatStub) return YES;
    if (!jfTouchSBSetup(rcSB, why)) return NO;
    uint64_t page = RemoteArbCallWithTimeout(3, rcSB, (void *)mmap, 0, 0x4000,
                        (uint64_t)7, (uint64_t)0x1002, (uint64_t)-1, 0);
    if (!page) { if (why) *why = @"mmap(RWX) 失败"; return NO; }
    static const uint32_t kStub[2] = { 0x1E270040u, 0xD61F0060u };
    if (![rcSB remote_write:page from:kStub size:sizeof(kStub)]) {
        if (why) *why = @"写浮点布桩失败";
        return NO;
    }
    g_floatStub = page;
    return YES;
}

// ★ v228.91：SpringBoard 里"带正确 double 坐标"建事件的布桩（离线编译的纯 PIC ARM64）
static const uint32_t kJFHIDHandStub[24] = {
    0x7f2303d5, 0xff8300d1, 0xfd7b01a9, 0xfd430091, 0xe80300aa, 0x2004426d, 0x290040f9, 0x230840b9,
    0x241040b9, 0x251840b9, 0x273040b9, 0x2a1c40f9, 0xea7f0029, 0x02e4002f, 0x03e4002f, 0x04e4002f,
    0x000080d2, 0xe10309aa, 0x62008052, 0x06008052, 0x1f093fd6, 0xfd7b41a9, 0xff830091, 0xff0f5fd6
};
static const uint32_t kJFHIDFingerStub[18] = {
    0xe80300aa, 0x2004426d, 0x290040f9, 0x220840b9, 0x231040b9, 0x241840b9, 0x02e4002f, 0x03e4002f,
    0x04e4002f, 0x0590621e, 0x06906f1e, 0x07106e1e, 0x000080d2, 0xe10309aa, 0x25008052, 0x26008052,
    0x07008052, 0x1f091fd6
};
static uint64_t g_sbStubPage = 0;
int g_sbStubOK = 0;
static uint64_t g_dblStub = 0, g_fSetDouble = 0;

BOOL jfTouchSBStubSetup(RemoteCall *rcSB) {
    if (g_sbStubOK) return YES;
    if (!rcSB) return NO;
    uint64_t page = RemoteArbCallWithTimeout(3, rcSB, (void *)mmap, 0, 0x4000,
                        (uint64_t)7, (uint64_t)0x1002, (uint64_t)-1, 0);
    if (!page) return NO;
    if (![rcSB remote_write:page from:(void *)kJFHIDHandStub size:sizeof(kJFHIDHandStub)]) return NO;
    if (![rcSB remote_write:page + 0x40 from:(void *)kJFHIDFingerStub size:sizeof(kJFHIDFingerStub)]) return NO;
    g_sbStubPage = page;
    g_sbStubOK = 1;
    return YES;
}

// ★ v228.90：坐标回读自检（判断"坐标有没有真写进事件"）
BOOL jfTouchCoordReadback(RemoteCall *rcSB, uint64_t ev, double *x, double *y) {
    if (!rcSB || !ev) return NO;
    uint64_t fd = jfSym(rcSB, "IOHIDEventGetDoubleValue");
    uint64_t ff = jfSym(rcSB, "IOHIDEventGetFloatValue");
    double dx = -1, dy = -1;
    if (fd) { dx = (double)RemoteArbCallWithTimeout(3, rcSB, (void *)fd, ev, kJFHIDFieldX, 0);
              dy = (double)RemoteArbCallWithTimeout(3, rcSB, (void *)fd, ev, kJFHIDFieldY, 0); }
    else if (ff) {
        uint64_t a = RemoteArbCallWithTimeout(3, rcSB, (void *)ff, ev, kJFHIDFieldX, 0);
        uint64_t b = RemoteArbCallWithTimeout(3, rcSB, (void *)ff, ev, kJFHIDFieldY, 0);
        float fa = 0, fb = 0; memcpy(&fa, &a, 4); memcpy(&fb, &b, 4);
        dx = fa; dy = fb;
    }
    if (x) *x = dx;
    if (y) *y = dy;
    return (fd || ff) ? YES : NO;
}

BOOL jfTouchDoubleSetup(RemoteCall *rcSB, NSString **why) {
    if (g_dblStub) return YES;
    if (!jfTouchSBSetup(rcSB, why)) return NO;
    g_fSetDouble = jfSym(rcSB, "IOHIDEventSetDoubleValue");
    if (!g_fSetDouble) { if (why) *why = @"没有 IOHIDEventSetDoubleValue"; return NO; }
    uint64_t page = RemoteArbCallWithTimeout(3, rcSB, (void *)mmap, 0, 0x4000,
                        (uint64_t)7, (uint64_t)0x1002, (uint64_t)-1, 0);
    if (!page) { if (why) *why = @"mmap(RWX) 失败"; return NO; }
    static const uint32_t kStub[2] = { 0x9E670040u, 0xD61F0060u };   // fmov d0, x2 ; br x3
    if (![rcSB remote_write:page from:kStub size:sizeof(kStub)]) return NO;
    g_dblStub = page;
    return YES;
}

uint64_t jfSBMakeHand(RemoteCall *rcSB, uint64_t ts, uint32_t mask, double x, double y) {
    if (!jfTouchSBStubSetup(rcSB)) return 0;
    uint64_t p = g_sbStubPage + 0x80;
    uint64_t blk[8];
    blk[0] = ts; blk[1] = 0; blk[2] = 0; blk[3] = mask;
    memcpy(&blk[4], &x, 8); memcpy(&blk[5], &y, 8);
    blk[6] = 1; blk[7] = 1;
    [rcSB remote_write:p from:blk size:sizeof(blk)];
    return RemoteArbCallWithTimeout(2, rcSB, (void *)g_sbStubPage, g_fDigitizer, p);
}

uint64_t jfSBMakeFinger(RemoteCall *rcSB, uint64_t ts, uint32_t index, uint32_t ident,
                        uint32_t mask, double x, double y) {
    if (!jfTouchSBStubSetup(rcSB)) return 0;
    uint64_t p = g_sbStubPage + 0x80;
    uint64_t blk[8];
    blk[0] = ts; blk[1] = index; blk[2] = ident; blk[3] = mask;
    memcpy(&blk[4], &x, 8); memcpy(&blk[5], &y, 8);
    blk[6] = 1; blk[7] = 1;
    [rcSB remote_write:p from:blk size:sizeof(blk)];
    return RemoteArbCallWithTimeout(2, rcSB, (void *)(g_sbStubPage + 0x40), g_fFingerQ, p);
}

// IOHIDEventSetFloatValue(event, field, float v)
BOOL jfTouchSetFloat(RemoteCall *rcSB, uint64_t ev, uint32_t field, float v) {
    if (!g_floatStub || !ev || !g_fSetFloat) return NO;
    uint32_t bits = 0;
    memcpy(&bits, &v, 4);
    uint64_t r = RemoteArbCallWithTimeout(3, rcSB, (void *)g_floatStub,
                     ev, (uint64_t)field, (uint64_t)bits, g_fSetFloat);
    (void)r;
    return YES;
}

static uint64_t g_gyroStub  = 0;

BOOL jfTouchSBTapTest(RemoteCall *rcSB, CGFloat cx, CGFloat cy) {
    JFCore *core = [JFCore shared];
    NSString *why = nil;
    if (!jfTouchSBSetup(rcSB, &why)) {
        return NO;
    }
    int ok = 0;
    if (jfTouchSBAt(rcSB, kJFTouchBegan, cx, cy, &why)) ok++;
    if (jfTouchSBAt(rcSB, kJFTouchMoved, cx + 12, cy + 6, &why)) ok++;
    if (jfTouchSBAt(rcSB, kJFTouchEnded, cx + 12, cy + 6, &why)) ok++;
    return ok == 3;
}


// ══════════════════════════════════════════════════════════════════
//  ★ v214.2：**本进程直发 HID**（不经 SpringBoard）
//
//  为什么值得试：v214.0 之前 EventSystemClient 一直是 NULL，原因是我们把
//  `IOHIDEventSystemClientCreateWithType` 的参数写错了（allocator=1、type=0）。
//  参数修对以后，**我们这个进程自己**很可能就能建 Admin client ——
//  我们的签名带着 platform-application / no-container / iokit-user-client-class。
//
//  能建就赚两条：
//    ① 每帧少 3 次跨进程往返（SB 那条路一次 Move = 3 次 RemoteCall，30Hz 就是 90 次/秒，
//       SpringBoard 主线程被拖住 = 合成延迟 = 游戏掉帧）；
//    ② 事件的 timeStamp 是本进程的 mach_absolute_time，时序更真。
//
//  建不出来就老实回 SB 那条路（下面的 jfTouchSB*），不影响任何现有逻辑。
// ══════════════════════════════════════════════════════════════════
typedef uint64_t (*jfHIDCreateFn)(uint64_t, uint32_t, uint64_t);
// ★ v214.3：**原型必须是全参数**。以前只声明 9 / 8 个参数，
//   而真函数是 15 / 11 个 —— 后面那几个（tipPressure/barrelPressure/range/touch/options）
//   走的是 x8~x14，C 调用方根本没写 → 传给被调方的是**栈上/寄存器里的垃圾**。
//   最致命的是 range 和 touch：它们为 0 时系统直接把这一串事件丢掉（或只当悬停）。
//   这就是"合成触摸十次有八次拖不动视角"的机械原因。
typedef uint64_t (*jfHIDDigitizerFn)(uint64_t alloc, uint64_t ts, uint64_t type,
                                     uint64_t index, uint64_t identity, uint64_t mask,
                                     uint64_t button, uint64_t x, uint64_t y, uint64_t z,
                                     uint64_t tip, uint64_t barrel,
                                     uint64_t range, uint64_t touch, uint64_t options);
typedef uint64_t (*jfHIDFingerFn)(uint64_t alloc, uint64_t ts, uint64_t index,
                                  uint64_t identity, uint64_t mask, uint64_t tipPressure,
                                  uint64_t twist, uint64_t quality,
                                  uint64_t range, uint64_t touch, uint64_t options);
typedef uint64_t (*jfHIDAppendFn)(uint64_t, uint64_t, uint64_t);
typedef uint64_t (*jfHIDSetIntFn)(uint64_t, uint32_t, uint64_t);
typedef uint64_t (*jfHIDDispatchFn)(uint64_t, uint64_t, uint64_t);
typedef uint64_t (*jfHIDReleaseFn)(uint64_t);

static jfHIDCreateFn    g_locCreate;
static jfHIDDigitizerFn g_locDigitizer;
static jfHIDFingerFn    g_locFingerQ;
static jfHIDFingerFn    g_locFinger;
static jfHIDAppendFn    g_locAppend;
static jfHIDSetIntFn    g_locSetInt;
static jfHIDDispatchFn  g_locDispatch;
static jfHIDReleaseFn   g_locRelease;
static uint64_t g_locClient;
static int      g_locTried;
static uint64_t g_locHand, g_locFin;
static CGFloat  g_locX, g_locY;
static uint32_t g_locIdx = 3, g_locId = 55;
static int      g_locType;

BOOL jfTouchLocalReady(void) { return g_locClient && g_locDispatch && g_locAppend && g_locDigitizer; }
// ══════════════════════════════════════════════════════════════════
// ★ v15：**给合成事件盖上真实 digitizer 的 senderID**
//
//   为什么必须盖：`IOHIDEventSystemClientDispatchEvent` 只是把事件塞进 event system，
//   backboardd 要按 **senderID** 找到"哪个 HID 服务报的"，再决定派给哪个窗口。
//   我们建出来的事件 senderID = 0 → 没有服务认领 → 静默丢弃。
//   这就是"探针推 200px、ControlRotation 一动不动"最可能的机械原因。
//
//   取法：client 的 services 里找 PrimaryUsagePage=0x0D / PrimaryUsage=4（触摸屏），
//   读它的 "SenderID" 属性，然后 IOHIDEventSetSenderID(ev, sid)。
// ══════════════════════════════════════════════════════════════════
typedef uint64_t (*jfCopyServicesFn)(uint64_t client);
typedef uint64_t (*jfSvcCopyPropFn)(uint64_t svc, uint64_t key);
typedef long     (*jfCFArrayCountFn)(uint64_t arr);
typedef uint64_t (*jfCFArrayAtFn)(uint64_t arr, long idx);
typedef int      (*jfCFNumGetFn)(uint64_t num, uint32_t type, void *val);
typedef uint64_t (*jfCFStrFn)(uint64_t alloc, const char *cstr, uint32_t enc);
typedef void     (*jfCFReleaseFn)(uint64_t obj);
typedef void     (*jfSetSenderFn)(uint64_t ev, uint64_t sid);

static int64_t jfTouchFindSenderID(void) {
    if (g_touchSenderID) return g_touchSenderID;
    if (!g_locClient) return 0;
    jfCopyServicesFn cs = (jfCopyServicesFn)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCopyServices");
    jfSvcCopyPropFn  cp = (jfSvcCopyPropFn)dlsym(RTLD_DEFAULT, "IOHIDServiceClientCopyProperty");
    jfCFArrayCountFn ac = (jfCFArrayCountFn)dlsym(RTLD_DEFAULT, "CFArrayGetCount");
    jfCFArrayAtFn    av = (jfCFArrayAtFn)dlsym(RTLD_DEFAULT, "CFArrayGetValueAtIndex");
    jfCFNumGetFn     nv = (jfCFNumGetFn)dlsym(RTLD_DEFAULT, "CFNumberGetValue");
    jfCFStrFn        mkStr = (jfCFStrFn)dlsym(RTLD_DEFAULT, "CFStringCreateWithCString");
    jfCFReleaseFn    rel = (jfCFReleaseFn)dlsym(RTLD_DEFAULT, "CFRelease");
    if (!cs || !cp || !ac || !av || !nv || !mkStr) return 0;
    uint64_t arr = cs(g_locClient);
    if (!arr) return 0;
    long n = ac(arr);
    int64_t found = 0;
    for (long i = 0; i < n && i < 64 && !found; i++) {
        uint64_t svc = av(arr, i);
        if (!svc) continue;
        uint32_t pg = 0, pu = 0;
        uint64_t k1 = mkStr(0, "PrimaryUsagePage", 0x08000100);   /* kCFStringEncodingUTF8 */
        uint64_t k2 = mkStr(0, "PrimaryUsage", 0x08000100);
        uint64_t k3 = mkStr(0, "SenderID", 0x08000100);
        if (k1) { uint64_t v = cp(svc, k1); if (v) { nv(v, 4 /*kCFNumberSInt32Type*/, &pg); if (rel) rel(v); } if (rel) rel(k1); }
        if (k2) { uint64_t v = cp(svc, k2); if (v) { nv(v, 4, &pu); if (rel) rel(v); } if (rel) rel(k2); }
        if (pg == 0x0D && pu == 4 && k3) {
            uint64_t v = cp(svc, k3);
            if (v) {
                int64_t sid = 0;
                if (nv(v, 4, &sid) && sid != 0) found = sid;
                else if (nv(v, 8 /*SInt64*/, &sid) && sid != 0) found = sid;
                if (rel) rel(v);
            }
        }
        if (k3 && rel) rel(k3);
    }
    if (rel) rel(arr);
    if (found) {
        g_touchSenderID = found;
    } else {
        static int sOnce = 0;
        if (!sOnce) { sOnce = 1;
             }
    }
    return found;
}


// ══════════════════════════════════════════════════════════════════
// ★ v19：**backboardd 里走 IOHIDServiceDispatchEvent(serviceRef, hand)**
//
//   为什么再加这条：`IOHIDEventSystemClientDispatchEvent`（本进程/SB）在真机上
//   18 次全部"发出去了但没落地"。真正让 digitizer 服务"上报"一次触摸的接口是
//   `IOHIDServiceDispatchEvent(service, event)` —— 事件必须建在**同一个进程里**，
//   所以整条在 backboardd 内部完成。
//
//   坐标用 16.16 定点整数设（`IOHIDEventSetIntegerValue`，三个参数，能跨进程传），
//   不依赖 double 布桩；服务不挑，把事件发给数组里每个服务（只有触摸屏会认）。
// ══════════════════════════════════════════════════════════════════
static uint64_t g_bbClient = 0, g_bbSvcs = 0, g_bbSvcsN = 0;
static uint64_t g_bbCreateSimple = 0, g_bbCopySvcs = 0, g_bbArrCount = 0, g_bbArrAt = 0;
static uint64_t g_bbDigitizer = 0, g_bbFinger = 0, g_bbAppend = 0, g_bbSetInt2 = 0;
static uint64_t g_bbDispSvc = 0, g_bbClientDispatch = 0;
static int      g_bbReady = 0;

BOOL jfTouchBBSetup(RemoteCall *rcBB) {
    (void)rcBB;
    return NO;      // ★ v33：backboardd 注入通道彻底停用（不建 RemoteCall，避免任何风险）
    if (g_bbReady) return YES;
    if (!rcBB || !jfUIAlive(rcBB)) return NO;
    g_bbCreateSimple = jfSym(rcBB, "IOHIDEventSystemClientCreateSimpleClient");
    g_bbCopySvcs     = jfSym(rcBB, "IOHIDEventSystemClientCopyServices");
    g_bbArrCount     = jfSym(rcBB, "CFArrayGetCount");
    g_bbArrAt        = jfSym(rcBB, "CFArrayGetValueAtIndex");
    g_bbDigitizer    = jfSym(rcBB, "IOHIDEventCreateDigitizerEvent");
    g_bbFinger       = jfSym(rcBB, "IOHIDEventCreateDigitizerFingerEvent");
    g_bbAppend       = jfSym(rcBB, "IOHIDEventAppendEvent");
    g_bbSetInt2      = jfSym(rcBB, "IOHIDEventSetIntegerValue");
    // ★ v20：`IOHIDServiceDispatchEvent` 在 backboardd 里可能没有导出 —— 换几个真名试试，
    //   全都拿不到就用 **bb 里自己建的 client 派发**（bb 没有权限门，这条路等价）。
    {
        static const char *kDispNames[] = {
            "IOHIDServiceDispatchEvent",
            "IOHIDServiceClientDispatchEvent",
            "IOHIDEventServiceDispatchEvent",
            "_IOHIDServiceDispatchEvent",
            NULL
        };
        for (int i = 0; kDispNames[i]; i++) {
            g_bbDispSvc = jfSym(rcBB, kDispNames[i]);
            if (g_bbDispSvc) {
                break;
            }
        }
        if (!g_bbDispSvc) {
            g_bbClientDispatch = jfSym(rcBB, "IOHIDEventSystemClientDispatchEvent");
        }
    }
    if (!g_bbCreateSimple || !g_bbCopySvcs || !g_bbArrCount || !g_bbArrAt ||
        !g_bbDigitizer || !g_bbFinger || !g_bbAppend || !g_bbSetInt2 ||
        (!g_bbDispSvc && !g_bbClientDispatch)) {
        return NO;
    }
    g_bbClient = RemoteArbCallWithTimeout(3, rcBB, (void *)g_bbCreateSimple, 0, 0);
    if (!g_bbClient) {  return NO; }
    g_bbSvcs = RemoteArbCallWithTimeout(3, rcBB, (void *)g_bbCopySvcs, g_bbClient, 0);
    if (!g_bbSvcs) {  return NO; }
    uint64_t n = RemoteArbCallWithTimeout(3, rcBB, (void *)g_bbArrCount, g_bbSvcs, 0);
    g_bbSvcsN = (n > 64) ? 64 : n;
    g_bbReady = 1;
    return YES;
}

// phase: 0=Began 1=Moved 3=Ended
BOOL jfTouchBBPress(CGFloat x, CGFloat y, int phase) {
    (void)x; (void)y; (void)phase;
    return NO;      // ★ v33：停用（见 jfTouchBBSetup）
    RemoteCall *rcBB = (RemoteCall *)[[JFCore shared] rcBackboardd];
    if (!jfTouchBBSetup(rcBB)) return NO;
    uint64_t ts = 0;
    {   // mach_absolute_time
        static uint64_t f = 0;
        if (!f) f = jfSym(rcBB, "mach_absolute_time");
        if (f) ts = RemoteArbCallWithTimeout(2, rcBB, (void *)f, 0, 0);
    }
    uint32_t mask = (phase == 0) ? 3u : (phase == 3 ? 3u : 1u);
    uint64_t hand = RemoteArbCallWithTimeout(2, rcBB, (void *)g_bbDigitizer,
                        0, ts, 3 /*hand*/, 0, g_fingerIdx, mask, 0, 0);
    if (!hand) { static int s1=0; if (s1++ < 2)  return NO; }
    uint64_t fin = RemoteArbCallWithTimeout(2, rcBB, (void *)g_bbFinger,
                        0, ts, g_fingerIdx, g_fingerId, mask,
                        (uint64_t)((int64_t)(x * 65536.0)), (uint64_t)((int64_t)(y * 65536.0)), 0);
    if (!fin) { static int s2=0; if (s2++ < 2)  return NO; }
    // 关键字段：IsDisplayIntegrated / Range / Touch / Type（三个参数，可跨进程）
    RemoteArbCallWithTimeout(2, rcBB, (void *)g_bbSetInt2, hand, kJFHIDFieldIsDisplayIntegrated, 1);
    RemoteArbCallWithTimeout(2, rcBB, (void *)g_bbSetInt2, hand, kJFHIDFieldRange, 1);
    RemoteArbCallWithTimeout(2, rcBB, (void *)g_bbSetInt2, hand, kJFHIDFieldTouch, 1);
    RemoteArbCallWithTimeout(2, rcBB, (void *)g_bbSetInt2, fin,  kJFHIDFieldIsDisplayIntegrated, 1);
    RemoteArbCallWithTimeout(2, rcBB, (void *)g_bbSetInt2, fin,  kJFHIDFieldRange, 1);
    RemoteArbCallWithTimeout(2, rcBB, (void *)g_bbSetInt2, fin,  kJFHIDFieldTouch, 1);
    RemoteArbCallWithTimeout(2, rcBB, (void *)g_bbSetInt2, fin,  kJFHIDFieldIndex, g_fingerIdx);
    RemoteArbCallWithTimeout(2, rcBB, (void *)g_bbSetInt2, fin,  kJFHIDFieldIdentity, g_fingerId);
    RemoteArbCallWithTimeout(2, rcBB, (void *)g_bbSetInt2, fin,  kJFHIDFieldX, (uint64_t)((int64_t)(x * 65536.0)));
    RemoteArbCallWithTimeout(2, rcBB, (void *)g_bbSetInt2, fin,  kJFHIDFieldY, (uint64_t)((int64_t)(y * 65536.0)));
    if (phase == 0) RemoteArbCallWithTimeout(2, rcBB, (void *)g_bbSetInt2, fin, kJFHIDFieldEventMask, 7);
    RemoteArbCallWithTimeout(2, rcBB, (void *)g_bbAppend, hand, fin, 0);
    // 发给每一个服务：只有触摸屏会认，其它忽略（比猜服务安全）
    uint64_t sent = 0;
    if (g_bbDispSvc) {
        for (uint64_t i = 0; i < g_bbSvcsN; i++) {
            uint64_t svc = RemoteArbCallWithTimeout(2, rcBB, (void *)g_bbArrAt, g_bbSvcs, i);
            if (!svc) continue;
            RemoteArbCallWithTimeout(2, rcBB, (void *)g_bbDispSvc, svc, hand, 0);
            sent++;
        }
    } else if (g_bbClientDispatch) {
        // bb 自己建的 client 派发（backboardd 有 platform 身份，没有权限门）
        RemoteArbCallWithTimeout(2, rcBB, (void *)g_bbClientDispatch, g_bbClient, hand, 0);
        sent = 1;
    }
    static int sLog = 0;
    if (sLog++ < 6)
    return sent > 0;
}



BOOL jfTouchLocalSetup(void) {
    if (g_locTried) return jfTouchLocalReady();
    g_locTried = 1;
    JFCore *core = [JFCore shared];
    void *h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY | RTLD_GLOBAL);
    if (!h) h = dlopen("IOKit", RTLD_LAZY | RTLD_GLOBAL);
    g_locCreate    = (jfHIDCreateFn)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCreateWithType");
    g_locDigitizer = (jfHIDDigitizerFn)dlsym(RTLD_DEFAULT, "IOHIDEventCreateDigitizerEvent");
    g_locFingerQ   = (jfHIDFingerFn)dlsym(RTLD_DEFAULT, "IOHIDEventCreateDigitizerFingerEventWithQuality");
    g_locFinger    = (jfHIDFingerFn)dlsym(RTLD_DEFAULT, "IOHIDEventCreateDigitizerFingerEvent");
    g_locAppend    = (jfHIDAppendFn)dlsym(RTLD_DEFAULT, "IOHIDEventAppendEvent");
    g_locSetInt    = (jfHIDSetIntFn)dlsym(RTLD_DEFAULT, "IOHIDEventSetIntegerValue");
    g_locDispatch  = (jfHIDDispatchFn)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientDispatchEvent");
    g_locRelease   = (jfHIDReleaseFn)dlsym(RTLD_DEFAULT, "CFRelease");
    if (!g_locCreate || !g_locDispatch || !g_locAppend || !g_locDigitizer) {
        return NO;
    }
    static const uint32_t types[3] = { 2, 3, 1 };
    for (int i = 0; i < 3; i++) {
        g_locClient = g_locCreate(0, types[i], 0);
        if (g_locClient) { g_locType = (int)types[i]; break; }
    }
    return jfTouchLocalReady();
}

BOOL jfTouchLocalBegin(CGFloat x, CGFloat y) {
    if (!jfTouchLocalReady()) return NO;
    if (g_locHand || g_locFin) return NO;
    uint64_t ts = mach_absolute_time();
    g_locIdx = 2 + (uint32_t)(arc4random_uniform(6));
    g_locId  = 40 + (uint32_t)(arc4random_uniform(60));
    // 15 个参数全给：type=3(手指族) index/identity/mask=range|touch button=0 坐标先 0
    //   tip/barrel=0 range=1 touch=1 options=0
    uint64_t hand = g_locDigitizer(0, ts, 3, 0, 0, kJFHIDMaskHandTouch, 0,
                                   0, 0, 0, 0, 0, 1, 1, 0);
    if (!hand) return NO;
    uint64_t fin = 0;
    // ★ v228.71：Began 用 mask=7（Touch|Range|InRange），quality=1
    if (g_locFingerQ) fin = g_locFingerQ(0, ts, g_locIdx, g_locId, kJFHIDMaskFingerBegan,
                                         1, 0, 1, 1, 1, 0);
    if (!fin && g_locFinger) fin = g_locFinger(0, ts, g_locIdx, g_locId, kJFHIDMaskFingerBegan,
                                               1, 0, 1, 1, 1, 0);
    if (!fin) { if (g_locRelease) g_locRelease(hand); return NO; }
    if (g_locSetInt) {
        // 参数没传到的那些项，再逐项钉死（Range/Touch/EventMask 是最要命的三项）
        // ★ v228.71：**IsDisplayIntegrated 必须为 1**，否则系统不把它当屏幕触摸
        g_locSetInt(hand, kJFHIDFieldIsDisplayIntegrated, 1);
        g_locSetInt(hand, kJFHIDFieldType, 3);
        g_locSetInt(hand, kJFHIDFieldEventMask, kJFHIDMaskHandTouch);
        g_locSetInt(hand, kJFHIDFieldRange, 1);
        g_locSetInt(hand, kJFHIDFieldTouch, 1);
        g_locSetInt(fin, kJFHIDFieldIsDisplayIntegrated, 1);
        g_locSetInt(fin, kJFHIDFieldType, 3);
        g_locSetInt(fin, kJFHIDFieldIndex, g_locIdx);
        g_locSetInt(fin, kJFHIDFieldIdentity, g_locId);
        g_locSetInt(fin, kJFHIDFieldEventMask, kJFHIDMaskFingerBegan);
        g_locSetInt(fin, kJFHIDFieldRange, 1);
        g_locSetInt(fin, kJFHIDFieldTouch, 1);
        g_locSetInt(fin, kJFHIDFieldButton, 1);          // 按下：buttonMask = 1
        g_locSetInt(fin, kJFHIDFieldX, (uint64_t)((int64_t)(x * 65536.0)));
        g_locSetInt(fin, kJFHIDFieldY, (uint64_t)((int64_t)(y * 65536.0)));
    }
    jfTouchStampSender(hand);
    jfTouchStampSender(fin);
    g_locAppend(hand, fin, 0);
    g_locDispatch(g_locClient, hand, 0);
    g_locHand = hand; g_locFin = fin; g_locX = x; g_locY = y;
    return YES;
}

// ★ v214.3：每次 Move **新建一对事件**（时间戳是新的），不再复用 Began 那个对象。
//   复用的话时间戳永远停在按下那一刻：系统/游戏那边会把连续几个 Move 当成
//   "同一时刻的同一份数据"，要么丢掉、要么算出 0 速度 —— 拖 60 点只认前几像素，
//   量出来的标定比率就偏小（jf_run 11 的 -0.24°/60点 那种）。
//   本地直发是纯 C 调用（没有跨进程），建一对事件 ≈ 十几微秒，30Hz 根本不心疼。
BOOL jfTouchLocalMove(CGFloat x, CGFloat y) {
    if (!g_locHand || !g_locFin || !g_locSetInt) return NO;
    uint64_t ts = mach_absolute_time();
    uint64_t hand = g_locDigitizer(0, ts, 3, 0, 0, kJFHIDMaskHandTouch, 0,
                                   0, 0, 0, 0, 0, 1, 1, 0);
    if (!hand) return NO;
    uint64_t fin = 0;
    if (g_locFingerQ) fin = g_locFingerQ(0, ts, g_locIdx, g_locId, kJFHIDMaskFingerMove,
                                         1, 0, 1, 1, 1, 0);
    if (!fin && g_locFinger) fin = g_locFinger(0, ts, g_locIdx, g_locId, kJFHIDMaskFingerMove,
                                               1, 0, 1, 1, 1, 0);
    if (!fin) { if (g_locRelease) g_locRelease(hand); return NO; }
    g_locSetInt(hand, kJFHIDFieldIsDisplayIntegrated, 1);
    g_locSetInt(hand, kJFHIDFieldType, 3);
    g_locSetInt(hand, kJFHIDFieldEventMask, kJFHIDMaskHandTouch);
    g_locSetInt(hand, kJFHIDFieldRange, 1);
    g_locSetInt(hand, kJFHIDFieldTouch, 1);
    g_locSetInt(fin, kJFHIDFieldIsDisplayIntegrated, 1);
    g_locSetInt(fin, kJFHIDFieldType, 3);
    g_locSetInt(fin, kJFHIDFieldIndex, g_locIdx);
    g_locSetInt(fin, kJFHIDFieldIdentity, g_locId);
    g_locSetInt(fin, kJFHIDFieldEventMask, kJFHIDMaskFingerMove);
    g_locSetInt(fin, kJFHIDFieldRange, 1);
    g_locSetInt(fin, kJFHIDFieldTouch, 1);
    g_locSetInt(fin, kJFHIDFieldButton, 1);
    g_locSetInt(fin, kJFHIDFieldX, (uint64_t)((int64_t)(x * 65536.0)));
    g_locSetInt(fin, kJFHIDFieldY, (uint64_t)((int64_t)(y * 65536.0)));
    jfTouchStampSender(hand);
    jfTouchStampSender(fin);
    g_locAppend(hand, fin, 0);
    g_locDispatch(g_locClient, hand, 0);
    if (g_locRelease) { g_locRelease(fin); g_locRelease(hand); }
    g_locX = x; g_locY = y;
    return YES;
}

BOOL jfTouchLocalEnd(void) {
    if (!g_locHand && !g_locFin) return YES;
    if (jfTouchLocalReady()) {
        uint64_t ts = mach_absolute_time();
        // ★ v214.3：抬手事件的 range/touch 必须**明确为 0**（以前 create 里写的是 1，
        //   等于告诉系统"手指还在"/"还在范围内"，游戏那边就一直停在按住状态，
        //   后面再接新的一次按下就变成"两根手指"甚至整段输入卡死）。
        uint64_t hand = g_locDigitizer(0, ts, 3, 0, 0, kJFHIDMaskHandTouch, 0,
                                       0, 0, 0, 0, 0, 0, 0, 0);
        uint64_t fin = 0;
        if (hand) {
            if (g_locFingerQ) fin = g_locFingerQ(0, ts, g_locIdx, g_locId, kJFHIDMaskFingerMove,
                                                 0, 0, 1, 0, 0, 0);
            if (!fin && g_locFinger) fin = g_locFinger(0, ts, g_locIdx, g_locId, kJFHIDMaskFingerMove,
                                                       0, 0, 1, 0, 0, 0);
            if (fin) {
                if (g_locSetInt) {
                    g_locSetInt(hand, kJFHIDFieldIsDisplayIntegrated, 1);
                    g_locSetInt(fin, kJFHIDFieldIsDisplayIntegrated, 1);
                    g_locSetInt(fin, kJFHIDFieldButton, 0);
                    g_locSetInt(hand, kJFHIDFieldRange, 0);
                    g_locSetInt(hand, kJFHIDFieldTouch, 0);
                    g_locSetInt(fin, kJFHIDFieldRange, 0);
                    g_locSetInt(fin, kJFHIDFieldTouch, 0);
                    g_locSetInt(fin, kJFHIDFieldX, (uint64_t)((int64_t)(g_locX * 65536.0)));
                    g_locSetInt(fin, kJFHIDFieldY, (uint64_t)((int64_t)(g_locY * 65536.0)));
                }
                jfTouchStampSender(hand);
                jfTouchStampSender(fin);
                g_locAppend(hand, fin, 0);
                g_locDispatch(g_locClient, hand, 0);
                if (g_locRelease) g_locRelease(fin);
            }
        }
    }
    if (g_locRelease) {
        if (g_locFin)  g_locRelease(g_locFin);
        if (g_locHand) g_locRelease(g_locHand);
    }
    g_locHand = 0; g_locFin = 0;
    return YES;
}


// ── v214.2：自瞄触摸的统一入口（本进程优先，SB 兜底）────────────────
BOOL jfTouchBBPress(CGFloat x, CGFloat y, int phase);   // 前置声明

static BOOL g_sbTouchOff = YES;   // ★ v49：SB 触摸通道关闭（落不了地，且会把 SB 拖到 jetsam）

BOOL jfAimTouchBegin(RemoteCall *rcSB, CGFloat x, CGFloat y, NSString **why) {
    if (g_sbTouchOff) rcSB = nil;      // 只用本进程通道

    // ★ v18：**SpringBoard 优先，而且主动把它建起来**。
    //   v17 的日志证明：SB 路一次都没跑到（`[触摸/SB] 坐标写入` 一行都没有）——
    //   因为 SB 客户端只在"本进程失败"时才 init，而本进程从没"失败"过（它只是发了不动）。
    if (rcSB && jfUIAlive(rcSB)) {
        if (!jfTouchSBReady()) {
            NSString *w1 = nil;
            jfTouchSBSetup(rcSB, &w1);
            static int sOnce = 0;
            if (!jfTouchSBReady() && sOnce++ < 3) { /* 已静默 */ }
        }
        if (jfTouchSBReady()) {
            if (jfTouchSBStreamBegin(rcSB, x, y, why)) {
                g_lastChannel = 2;   // 2 = SB
                return YES;
            }
            static int sOnce2 = 0;
            if (sOnce2++ < 3) { /* 已静默 */ }
        }
    }
    if (jfTouchLocalSetup() && jfTouchLocalBegin(x, y)) { g_lastChannel = 1; return YES; }
    if (rcSB && jfUIAlive(rcSB)) {
        NSString *w0 = nil;
        if (!jfTouchSBReady() && !jfTouchSBSetup(rcSB, &w0)) {
            if (why) *why = w0 ?: @"SB HID 没建起来";
            return NO;
        }
        return jfTouchSBStreamBegin(rcSB, x, y, why);
    }
    if (why) *why = @"本进程和 SB 两条 HID 都不可用";
    return NO;
}

BOOL jfAimTouchMove(RemoteCall *rcSB, CGFloat x, CGFloat y) {
    if (jfTouchLocalReady() && jfTouchLocalMove(x, y)) return YES;
    if (rcSB) return jfTouchSBStreamMove(rcSB, x, y);
    return NO;
}

BOOL jfAimTouchEnd(RemoteCall *rcSB) {
    BOOL a = jfTouchLocalEnd();
    if (rcSB && jfTouchSBStreamActive()) jfTouchSBStreamEnd(rcSB);
    return a;
}

// ══════════════════════════════════════════════════════════════════
//  ★ v274：辅助线（纯视觉）—— 本进程 HID Monitor
//   目标：读全局触摸，统计"滑视角那根一直按着的手指"最常出现的区域。
//   只用 Monitor 客户端（type=1），不注入、不碰游戏进程；读不到就静默降级。
// ══════════════════════════════════════════════════════════════════
static void *g_gHidHandle = NULL;
static void *g_gCreate = NULL, *g_gReg = NULL, *g_gSched = NULL;
static void *g_gGetType = NULL, *g_gGetFloat = NULL, *g_gGetInt = NULL, *g_gGetKids = NULL;
static volatile float g_gTx[6], g_gTy[6];
static volatile int   g_gDown[6], g_gN = 0;
static int  g_gStarted = 0;
static int  g_gHist[12][12];
static int  g_gHistTotal = 0;
static float g_gCx = -1.f, g_gCy = -1.f;

static inline float jfG_HIDFloat(void *ev, uint32_t field) {
    if (!g_gGetFloat || !ev) return -1.f;
    return (float)((double (*)(void *, uint32_t))g_gGetFloat)(ev, field);
}
static inline int jfG_HIDInt(void *ev, uint32_t field) {
    if (!g_gGetInt || !ev) return 0;
    return (int)((int64_t (*)(void *, uint32_t))g_gGetInt)(ev, field);
}

static void jfGuideEvent(void *target, void *refcon, void *service, void *event) {
    if (!event || !g_gGetType) return;
    int type = (int)((uint32_t (*)(void *))g_gGetType)(event);
    if (type != 11) return;   // kIOHIDEventTypeDigitizer
    void *evs[8]; int en = 0;
    if (g_gGetKids) {
        CFArrayRef kids = (CFArrayRef)((void *(*)(void *))g_gGetKids)(event);
        if (kids) {
            CFIndex n = CFArrayGetCount(kids);
            for (CFIndex i = 0; i < n && en < 8; i++) evs[en++] = (void *)CFArrayGetValueAtIndex(kids, i);
        }
    }
    if (!en) { evs[en++] = event; }
    int cnt = 0;
    for (int i = 0; i < en && cnt < 6; i++) {
        float x = jfG_HIDFloat(evs[i], 0xB0000);   // kIOHIDEventFieldDigitizerX
        float y = jfG_HIDFloat(evs[i], 0xB0001);   // Y
        if (!(x >= 0.f) || !(y >= 0.f)) continue;
        int down = jfG_HIDInt(evs[i], 0xB0010);    // Touch
        g_gTx[cnt] = x; g_gTy[cnt] = y; g_gDown[cnt] = down; cnt++;
    }
    g_gN = cnt;
}

void jfGuideStart(void) {
    if (g_gStarted) return;
    g_gStarted = 1;
    const char *paths[] = {
        "/System/Library/PrivateFrameworks/IOKit.framework/IOKit",
        "/System/Library/Frameworks/IOKit.framework/IOKit",
        NULL
    };
    for (int i = 0; paths[i] && !g_gHidHandle; i++) g_gHidHandle = dlopen(paths[i], RTLD_LAZY);
    if (!g_gHidHandle) { NSLog(@"[JFGuide] 打不开 IOKit"); return; }
    g_gCreate   = dlsym(g_gHidHandle, "IOHIDEventSystemClientCreateWithType");
    g_gReg      = dlsym(g_gHidHandle, "IOHIDEventSystemClientRegisterEventCallback");
    g_gSched    = dlsym(g_gHidHandle, "IOHIDEventSystemClientScheduleWithRunLoop");
    g_gGetType  = dlsym(g_gHidHandle, "IOHIDEventGetType");
    g_gGetFloat = dlsym(g_gHidHandle, "IOHIDEventGetFloatValue");
    g_gGetInt   = dlsym(g_gHidHandle, "IOHIDEventGetIntegerValue");
    g_gGetKids  = dlsym(g_gHidHandle, "IOHIDEventGetChildren");
    if (!g_gCreate || !g_gReg || !g_gSched) { NSLog(@"[JFGuide] Monitor 符号不全"); return; }
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        void *client = ((void *(*)(void *, int, void *))g_gCreate)(NULL, 1, NULL);   // type=1 Monitor
        if (!client) {  return; }
        ((void (*)(void *, void *, void *, void *))g_gReg)(client, (void *)jfGuideEvent, NULL, NULL);
        ((void (*)(void *, void *, void *))g_gSched)(client, (void *)CFRunLoopGetCurrent(),
                                                     (void *)kCFRunLoopDefaultMode);
        CFRunLoopRun();
    });
}

void jfGuideReset(void) {
    memset((void *)g_gHist, 0, sizeof(g_gHist));
    g_gHistTotal = 0; g_gCx = g_gCy = -1.f;
}

void jfGuideSlideTick(void) {
    if (g_gN <= 0) return;
    UIScreen *sc = [UIScreen mainScreen];
    CGRect nb = sc.nativeBounds;   // 像素（竖屏）
    if (nb.size.width < 8 || nb.size.height < 8) return;
    CGFloat sw = nb.size.width, sh = nb.size.height;
    if (sw > sh) { CGFloat t = sw; sw = sh; sh = t; }
    for (int i = 0; i < g_gN; i++) {
        float nx = g_gTx[i] / (float)sw;
        float ny = g_gTy[i] / (float)sh;
        if (g_gTx[i] > 1.5f && g_gTx[i] > sw * 1.5f) nx = g_gTx[i] / (float)(sw * 3.0f); // 个别机型按点给
        if (nx < 0.f || nx > 1.f || ny < 0.f || ny > 1.f) continue;
        int cx = (int)(nx * 12.f); if (cx > 11) cx = 11; if (cx < 0) cx = 0;
        int cy = (int)(ny * 12.f); if (cy > 11) cy = 11; if (cy < 0) cy = 0;
        g_gHist[cy][cx]++; g_gHistTotal++;
    }
    if (g_gHistTotal > 600) {
        for (int y = 0; y < 12; y++) for (int x = 0; x < 12; x++) g_gHist[y][x] /= 2;
        g_gHistTotal /= 2;
    }
}

int jfGuideCenter(float *nx, float *ny) {
    if (g_gHistTotal < 3) return 0;
    int bx = -1, by = -1, best = 0;
    for (int y = 0; y < 12; y++) for (int x = 0; x < 12; x++) {
        if (g_gHist[y][x] > best) { best = g_gHist[y][x]; bx = x; by = y; }
    }
    if (best < 2 || bx < 0) return 0;
    float cx = ((float)bx + 0.5f) / 12.f;
    float cy = ((float)by + 0.5f) / 12.f;
    if (g_gCx < 0.f) { g_gCx = cx; g_gCy = cy; }
    else { g_gCx = g_gCx * 0.7f + cx * 0.3f; g_gCy = g_gCy * 0.7f + cy * 0.3f; }
    if (nx) *nx = g_gCx;
    if (ny) *ny = g_gCy;
    return 1;
}
