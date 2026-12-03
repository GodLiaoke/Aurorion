//
//  JFRemote.h
//  远程 ObjC 调用的小工具集。共享给 JFCore / JFESP 使用。
//
//  两个必须记住的硬限制：
//   1. remote_msg 只布 x0-x7 整数寄存器，带 CGFloat/double 参数的 selector 直接传 = 垃圾
//   2. remote_msg 固定 4 个参数位，多一个少一个都编译不过
//

#ifndef JFRemote_h
#define JFRemote_h

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "TaskRop/RemoteCall.h"

// ── 远程字面量缓存（v133）───────────────────────────────────────────
//
// 为什么加这个：`remote_sel` 内部是
//     remote_alloc_str + RemoteArbCall(sel_registerName) + RemoteArbCall(free)
// 也就是说「每发一条消息」光拿 selector 就要多付 3 次远程往返；
// `remote_getClass` 同理。而 selector / 类对象在目标进程里是**永久**的，
// 同一个 pid 同一个名字永远得到同一个指针 —— 于是完全可以造一次、之后白嫖。
//
// 同一条道理用在 KVC 的键（@"frame" / @"borderWidth"）上：
// 每次现造 NSString 是 3 次往返 + 一个永远不会被回收的对象（注入的那条线程
// 的 autorelease pool 不会 drain，每个对象都是常驻泄漏）。
//
// 门牌号里带 pid：SpringBoard 重启 → pid 变 → 旧缓存自然失效，不会拿别的进程的指针去调。
uint64_t jfCacheSel(RemoteCall *rc, const char *name);      // sel_registerName 缓存
uint64_t jfCacheCls(RemoteCall *rc, const char *name);      // objc_getClass 缓存
uint64_t jfCacheKeyStr(RemoteCall *rc, const char *str);    // 常量 NSString 缓存
extern unsigned long long g_jfMsgCalls;                     // 已发出的 msgSend 条数（只增）

// ★ v163: JFUI.m 里的串行锁 + 目标进程暂存块（JFUI.h 有完整说明）。
//   这个头文件里的 inline 也要用它们：同一条 RemoteCall 的目标线程只能有一个调用者。
extern void     jfUILock(void);
extern void     jfUIUnlock(void);
extern uint64_t jfUIScratchBuffer(RemoteCall *rc, size_t off, size_t len);

// 固定 4 参数版 msgSend
static inline uint64_t jfMsg(RemoteCall *rc, uint64_t obj, const char *sel,
                             uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) {
    if (!rc || !obj) return 0;
    uint64_t s = jfCacheSel(rc, sel);
    if (!s) return 0;
    __atomic_add_fetch(&g_jfMsgCalls, 1, __ATOMIC_RELAXED);
    return remote_msg(rc, obj, s, a0, a1, a2, a3);
}

static inline uint64_t jfCls(RemoteCall *rc, const char *name) {
    return rc ? jfCacheCls(rc, name) : 0;
}

// ── 安全版几何/颜色：全部参数走整数寄存器 ────────────────────────────
//
// ★ 2026-11-09 血的教训：`jfCallDDDD` 那条「借 CAMetalDrawable.dirtyRect 灌 d0-d3 +
//   RemoteArbCall」的路，**一调就把 SpringBoard 打挂**（手机进黑底转圈、游戏还活着）。
//   真机日志停在 [H5] setFrame —— 那就是第一次调用它。
//   所以这里换成一条完全不碰 d 寄存器的路：
//     CGRect 写进 target 内存 → [NSValue valueWithBytes:objCType:](两个指针参数)
//     → [view setValue:forKey:@"frame"]  → KVC 自己把 NSValue 拆成 CGRect 传给 setFrame:
//   字符串/键名也都在 target 内存里用 `initWithBytes:length:encoding:` 现造（全是整数参数）。

static inline uint64_t jfCStringInTarget(RemoteCall *rc, uint64_t mem, const char *s) {
    if (!rc || !mem || !s) return 0;
    size_t n = strlen(s) + 1;
    if (![rc remote_write:mem from:(void *)s size:n]) return 0;
    return mem;
}

static inline uint64_t jfNSStringAt(RemoteCall *rc, uint64_t mem, const char *s) {
    uint64_t p = jfCStringInTarget(rc, mem, s);
    if (!p) return 0;
    uint64_t o = jfMsg(rc, jfCls(rc, "NSString"), "alloc", 0, 0, 0, 0);
    if (!o) return 0;
    return jfMsg(rc, o, "initWithBytes:length:encoding:", p, (uint64_t)strlen(s), 4 /*UTF8*/, 0);
}

// 常量键（会被缓存，别拿它造每次都变的内容）
static inline uint64_t jfKeyString(RemoteCall *rc, const char *s) {
    if (!rc || !s) return 0;
    jfUILock();                     // ★ v163: 缓存未命中时是一次真远程调用，必须串行
    uint64_t v = jfCacheKeyStr(rc, s);
    jfUIUnlock();
    return v;
}

// CGRect 设置（安全版）：参数只有指针，不碰 d0-d3
static inline void jfSetFrameData(RemoteCall *rc, uint64_t view, CGRect f) {
    if (!rc || !view) return;
    if (!rc.trojanMem) return;
    // ★ v163: 原来写 rc.trojanMem+0 和 +0x40。栈兜底路径下那是别人的活栈 →
    //   写进去就是踩内存。改走暂存块（0x000 放 CGRect、0x040 放类型串），
    //   顺便把「写数据→造 NSValue→KVC」这三步放进锁里，别和 tick 线程抢目标线程。
    jfUILock();
    do {
        uint64_t mem = jfUIScratchBuffer(rc, 0x000, sizeof(f));
        if (!mem) break;
        if (![rc remote_write:mem from:&f size:sizeof(f)]) break;

        const char *type = "{CGRect={CGPoint=dd}{CGSize=dd}}";
        size_t tn = strlen(type) + 1;
        uint64_t typeMem = jfUIScratchBuffer(rc, 0x040, tn);
        if (!typeMem) break;
        if (!jfCStringInTarget(rc, typeMem, type)) break;
        uint64_t v = jfMsg(rc, jfCls(rc, "NSValue"), "valueWithBytes:objCType:", mem, typeMem, 0, 0);
        if (!v) break;
        uint64_t k = jfCacheKeyStr(rc, "frame");   // ★ 缓存：以前每帧现造一个 NSString（3 次往返 + 泄漏）
        if (!k) break;
        jfMsg(rc, view, "setValue:forKey:", v, k, 0, 0);
    } while (0);
    jfUIUnlock();
}

// 数值属性（NSNumber numberWithInt: 走 w0，安全）
static inline void jfSetNumKVC(RemoteCall *rc, uint64_t obj, const char *key, int val) {
    if (!rc || !obj) return;
    uint64_t k = jfKeyString(rc, key);
    if (!k) return;
    uint64_t n = jfMsg(rc, jfCls(rc, "NSNumber"), "numberWithInt:", (uint64_t)(int64_t)val, 0, 0, 0);
    if (!n) return;
    jfMsg(rc, obj, "setValue:forKeyPath:", n, k, 0, 0);
}

// 老的 jfCallDDDD 保留签名但**不再调用 ArbitraryCall**（那条路会把 SpringBoard 打挂）
static inline uint64_t jfCallDDDD(RemoteCall *rc, uint64_t obj, const char *sel,
                                  double a, double b, double c, double d) {
    (void)rc; (void)obj; (void)sel; (void)a; (void)b; (void)c; (void)d;
    return 0;
}

// CGRect 设置（对外保持老名字，内部换成安全实现）
static inline void jfSetFrame(RemoteCall *rc, uint64_t view, CGRect f) {
    jfSetFrameData(rc, view, f);
}

// 颜色：不再用 colorWithRed:green:blue:alpha:（双精度），改成 UIColor 的预置类方法（0 参数）
static inline uint64_t jfColor(RemoteCall *rc, double r, double g, double b, double a) {
    if (!rc) return 0;
    const char *name;
    if (a <= 0.02)                              name = "clearColor";
    else if (r > 0.80 && g < 0.45 && b < 0.45)  name = "redColor";
    else if (g > 0.80 && r < 0.55 && b < 0.60)  name = "greenColor";
    else if (b > 0.80 && r < 0.60)              name = "blueColor";
    else if (r > 0.90 && g > 0.65 && b < 0.45)  name = "orangeColor";
    else if (r > 0.90 && g > 0.90 && b < 0.60)  name = "yellowColor";
    else if (r < 0.25 && g < 0.25 && b < 0.25)  name = "blackColor";
    else if (r > 0.85 && g > 0.85 && b > 0.85)  name = "whiteColor";
    else                                         name = "grayColor";
    return jfMsg(rc, jfCls(rc, "UIColor"), name, 0, 0, 0, 0);
}

static inline uint64_t jfNewView(RemoteCall *rc, const char *clsName) {
    uint64_t cls = jfCls(rc, clsName);
    if (!cls) return 0;
    // +new = alloc + init 一次搞定（真机日志里 [obj init] 返回 0，但这不代表对象坏了；
    // 用 +new 既省一次远程调用，也绕开"init 返回值读不回来"这个坑）
    uint64_t obj = jfMsg(rc, cls, "new", 0, 0, 0, 0);
    if (obj >= 0x100000000ULL && obj < 0x00007F0000000000ULL && (obj & 3) == 0) return obj;
    obj = jfMsg(rc, cls, "alloc", 0, 0, 0, 0);
    if (!obj) return 0;
    uint64_t r = jfMsg(rc, obj, "init", 0, 0, 0, 0);
    return r ? r : obj;
}

static inline uint64_t jfLayer(RemoteCall *rc, uint64_t view) {
    return jfMsg(rc, view, "layer", 0, 0, 0, 0);
}

// 判断远程指针像不像真的（arm64 用户态）
static inline BOOL jfPtrOK(uint64_t p) {
    return p >= 0x100000000ULL && p < 0x00007F0000000000ULL && (p & 3) == 0;
}

#endif /* JFRemote_h */
