//
//  JFCore.m
//  DarkSword 起爆 → CodeV 外部挂载 → 内存链定位 → SpringBoard 悬浮窗
//
//  设计要点：
//  1. 不碰 CodeV 的 IPA 一个字节（不重签、不加 load command、不加 dylib）
//  2. 读内存走 RemoteCall 远程读，ACE 不在调用链上
//  3. 绘制走 SpringBoard 进程远程建窗，不注入游戏进程
//
//  v1.1 修复：
//   - proclist(name, NULL) 会解引用空指针（utils.m:648 无条件写 *out_count）→ 传局部变量
//   - _mainBase 不能用 hdr+slide（hdr 已是运行时地址）→ 直接用 hdr
//   - remote_msg 只布整数寄存器，带 double/CGFloat 参数的 selector 全错
//     → 改用 remote_setCGRect 的 double 溢出技巧
//   - 扫描太慢（每个候选一次远程往返，百万级候选不可行）→ 先探已知 GWorld 槽
//   - 记住上次命中的 UWorld，第二次秒开
//

#import "JFCore.h"
#import "JFPT.h"
#import "JFInternal.h"
#import <os/log.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#include <string.h>
#include <stdlib.h>
#include <sys/sysctl.h>
#include <sys/utsname.h>
#include <sys/time.h>    // ★ v163：jfBootID 里读 kern.boottime 要用 struct timeval
#include <fcntl.h>
#include <malloc/malloc.h>   // ★ v238：malloc_zone_pressure_relief —— 把抱过的页真还给系统
#include "JFRemote.h"

#import <objc/runtime.h>

// ── DS 链 ───────────────────────────────────────────────────────────
// 注意：本文件必须是 .m（纯 ObjC），不能是 .mm。
// 否则 C 头在 ObjC++ 下会走 C++ 链接，跟 DS 的 .o 对不上。
#include "darksword.h"
#include "persistence.h"   // ★ v246：游戏重启后从 launchd 恢复 KRW 原语
#include "utils.h"
#import "JFMem.h"
#import "JFWorld.h"
#import "JFProj.h"
#import "JFHost.h"   // ★ v219.9：验收自检要查宿主/叠层状态
#import "JFESP.h"
// offsets.h 会拉 Foundation，只声明要用的三个
extern bool install_builtin_kernel_symbol_offsets(void);
extern bool kernel_symbol_offsets_are_current(void);
extern bool dlkcache(void);
extern void offsets_init(void);
extern bool emergencyfixfunctiontobereplacedlateronquestionmark(void);
extern uint32_t off_inpcb_inp_depend6_inp6_icmp6filt;
extern uint32_t off_socket_so_usecount;
extern uint32_t off_socket_so_proto;
extern uint32_t off_protosw_pr_input;
extern uint32_t off_proc_p_flag;
extern uint32_t off_proc_p_pid;
extern uint32_t off_proc_p_proc_ro;
extern uint32_t off_proc_ro_p_ucred;
extern uint32_t off_ucred_cr_label;
extern uint32_t off_label_l_perpolicy_amfi;
extern int  xpf_start_with_kernel_path(const char *kernelPath);
extern void xpf_stop(void);
extern uint64_t xpf_item_resolve(const char *name);

// RemoteCall 是 ObjC 类
#import "TaskRop/RemoteCall.h"
#import "JFRemote.h"
#import "JFUI.h"
#include "TaskRop/vm.h"


// ── 读通道 v131：页表翻译（见 JFPT.h）──────────────────────────────
//
// 三代通道的进化，每一步都是为了不再"读到一个没映射的地址":
//   v121-：vmmapremotepage → 改目标 vm_map_entry（UAF，panic 日志实证）
//   v122-130：ipc 端口改名 + vm_read_overwrite → 要在目标 ipc 表里扫 entry，
//             偏移错一次 = 读随机内核地址 = 重启（17:15 那次就是）
//   v131：vm_map→pmap→根表→L1→L2→L3→PA→物理映射窗口→ds_kread
//         没有一处地址是"算出来但没验证"的；下标全部夹在表大小内。
//         最坏结果是读失败，不是重启。
static uint64_t g_vmMap = 0;
// 读通道的目标 vm_map 是全局单值：SB 远程读和我们的 CodeV 读会互相把目标切走。
// 每一对「切目标 + 读」必须在同一把锁里完成，否则会出现"目标被另一条线程切了还继续读"。
#include <pthread.h>
static pthread_mutex_t g_rdLock = PTHREAD_MUTEX_INITIALIZER;
// UWorld->GameState 偏移：默认 0x1C0（反射 + 反汇编都证过），
// 但允许运行时自动标定 —— 万一手机上的游戏包和我手上这份 1.25.0/3465 不是同一个 build。
uint32_t g_gsOff = 0x1C0;   // UWorld->GameState（跑起来会自标定）
uint32_t g_paOff = 0x2E0;   // GameState->PlayerArray.Data
uint32_t g_pnOff = 0x2E8;   // GameState->PlayerArray.Num
uint64_t g_gameStateDirect = 0;   // 绕过 UWorld、直接扫到的 GameState
static uint64_t g_sbHostWindow = 0;
static uint64_t g_sbHostView = 0;
static volatile unsigned g_camSpikeN = 0;   // ★ v222.0：相机被"突变闸"丢掉的次数（自瞄要据此让路）
static uint64_t g_mainSlide = 0;
// ★ v252：槽指纹日志"每个槽只打一次"（文件级静态，绝对不会被重置）
static uint32_t g_sFpLoggedMask = 0;
static uint64_t g_sbVMMap = 0;      // SpringBoard 的 vm_map（自标定读要用）
// ★ v197：vm_map 必须跟"它的 pid"绑在一起。SpringBoard 注销重启后，旧 vm_map 是
//   **已经销毁的进程**的内核对象（那块内存会被复用），继续拿它当读目标 = 对着已释放对象
//   走页表：轻则读到垃圾，重则内核崩。以前只判 ds_isvalid —— 而"看着还像指针"是判不出来的。
static int      g_sbVMPid  = 0;

typedef struct { uint64_t v; uint32_t c; } jfCand_t;

static int jfCmpU64(const void *a, const void *b) {
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return (x < y) ? -1 : (x > y) ? 1 : 0;
}

// ★ v163：候选按「被引用次数」降序（次数相同按地址升序，保证结果稳定）
static int jfCmpCand(const void *a, const void *b) {
    const jfCand_t *x = (const jfCand_t *)a, *y = (const jfCand_t *)b;
    if (x->c != y->c) return (x->c < y->c) ? 1 : -1;
    return (x->v < y->v) ? -1 : (x->v > y->v) ? 1 : 0;
}

// 对外保持老签名，内部走新通道；返回 NO 表示这一段读不到（多半没映射）
BOOL jfReadMem(uint64_t addr, void *buf, size_t size) {
    if (!addr || !buf || !size) return NO;
    // ★ v163：g_vmMap = CodeV 的 vm_map，没设过就说明还没「挂游戏」。
    //   老代码这时候走的是"读当前目标"分支 —— 而当前目标可能是 SpringBoard，
    //   于是这些读**成功**返回 SB 的数据，上层当成游戏内存用（字段全 0、框乱飞）。
    //   宁可直接说读不到。
    if (!g_vmMap) return NO;
    // ★ v132 修复：目标 vm_map 是全局单值，SB 的远程读会把它切走。
    //   "切目标 + 读"整段加锁，保证读的时候目标不会被另一条线程换掉。
    pthread_mutex_lock(&g_rdLock);
    BOOL ok = NO;
    if (!g_vmMap || jfMemTargetVM() == g_vmMap || jfMemSetTargetVM(g_vmMap)) {
        ok = jfMemRead(addr, buf, size) ? YES : NO;
    }
    pthread_mutex_unlock(&g_rdLock);
    return ok;
}

// ── v131：给 RemoteCall 装「安全读」 ────────────────────────────────
// SpringBoard 悬浮窗那条路原本用 vmmapremotepage 读目标页 —— 那个函数每读一页
// 就改一次目标的 vm_map_entry（成功与否都不回滚）→ 内核 UAF → 重启。
// 现在统一走页表翻译通道：按 vmMap 切目标 → jfMemRead。
// 注意：切目标只重读 vm_map/pmap/根表三处合法对象，代价很小。
//
// ★ v133：这里必须和 jfReadMem 抢同一把锁。
//   RemoteCall 内部每读一次目标内存都会回调这个函数（setSafeReader），
//   而它以前是不加锁地「切目标 + 读」—— 正好和后台猎手线程的 CodeV 读撞车：
//   猎手刚把目标切成 CodeV，ESP 这边一条 remote_msg 又把它切成 SpringBoard，
//   猎手接着往下读 → 读到的是 SB 的地址空间 → 字段全 0 → 「box=0x0」/「读玩家失败」。
//   这类故障看起来像"RemoteCall 用废了"，其实是目标 vm_map 被另一条线程换走。
static bool jfSafeReadForVM(uint64_t vmMap, uint64_t va, void *buf, size_t len) {
    if (!vmMap || !buf || !len) return false;
    if (!jfMemReady()) return false;
    pthread_mutex_lock(&g_rdLock);
    bool ok = false;
    if (jfMemTargetVM() == vmMap || jfMemSetTargetVM(vmMap)) {
        ok = jfMemRead(va, buf, len);
    }
    pthread_mutex_unlock(&g_rdLock);
    return ok;
}

// ★ v197：SpringBoard 换了进程就把 vm_map 丢掉重取（返回 YES = 刚换过）
BOOL jfSBVMRefreshIfPidChanged(void) {
    uint64_t proc = procbyname("SpringBoard");
    if (!proc || !ds_isvalid(proc) || !off_proc_p_pid) return NO;
    int pidNow = (int)ds_kread32(proc + off_proc_p_pid);
    if (pidNow <= 0) return NO;
    if (g_sbVMPid == pidNow) return NO;
    g_sbVMMap = 0;
    g_sbVMPid = pidNow;
    return YES;
}

// 给 ESP 自标定用：读 SpringBoard 的地址（走同一把读锁，不会跟猎手线程打架）
uint64_t jfSBVMMap(void) {
    jfSBVMRefreshIfPidChanged();       // ★ v197：过期就顺手作废
    return g_sbVMMap;
}

bool jfSBRead(uint64_t va, void *buf, size_t len) {
    jfSBVMRefreshIfPidChanged();       // ★ v197
    uint64_t vm = g_sbVMMap;
    if (!vm || !va || !buf || !len) return false;
    return jfSafeReadForVM(vm, va, buf, len);
}

static volatile int g_sbBusy = 0;    // 正在做 SpringBoard 操作 → 后台守世界线程让路
static volatile int g_sbHoldCnt = 0; // ★ v163：SB 忙标记的嵌套计数（以前是 bool，嵌套 Release 会提前放开）
static volatile int g_hunting = 0;   // 后台猎手是否在跑
static volatile int g_huntStop = 0;  // 请求停止
static volatile int g_huntGen = 0;   // ★ v163：猎手代号，每启一轮 +1；旧线程看到代号变了就自己退

NSString *const JFStageChanged = @"JFStageChanged";

// 给 JFESP 用：建视图期间把"SB 忙"标志立起来，让后台猎手让路
// ★ v163：改成嵌套计数。以前是纯 bool：外层 jfSBHold() 里再套一次内层 hold/release，
//   内层 Release 就把标记清了 —— ESP 还在往 SpringBoard 发消息，猎手这边已经把读目标
//   切成 CodeV，正在那条远程调用里的读就全错（RemoteCall 返回 0 / SB 侧抛异常 → 注销）。
int  jfSBHold(void) {
    int c = __atomic_add_fetch(&g_sbHoldCnt, 1, __ATOMIC_SEQ_CST);
    __atomic_store_n(&g_sbBusy, (c > 0) ? 1 : 0, __ATOMIC_SEQ_CST);
    return c;
}
void jfSBRelease(void) {
    int c = __atomic_sub_fetch(&g_sbHoldCnt, 1, __ATOMIC_SEQ_CST);
    if (c < 0) { __atomic_store_n(&g_sbHoldCnt, 0, __ATOMIC_SEQ_CST); c = 0; }   // 多放了就夹回 0
    __atomic_store_n(&g_sbBusy, (c > 0) ? 1 : 0, __ATOMIC_SEQ_CST);
}


// ── v137：名字"双重编码"回修 ───────────────────────────────────────
// 真机上 ASCII 名字（jax1 / Angel）读得好好的，中文名却是「MR.ÉÇñ」这种。
// 这形状是典型的双重编码：原本的字节被当 Latin-1 逐字节转成 Unicode 再存回来。
// 回修就是反过来：把每个字符压回一个字节，再按 UTF-8 / GB18030 各解一次，
// 哪个解出汉字就用哪个；都解不出就原样保留（不在乱码上再乱盖）。
static BOOL jfNameHasCJK(NSString *s) {
    if (!s) return NO;
    NSUInteger n = s.length;
    for (NSUInteger i = 0; i < n; i++) {
        unichar c = [s characterAtIndex:i];
        if ((c >= 0x4E00 && c <= 0x9FFF) || (c >= 0x3400 && c <= 0x4DBF)) return YES;
    }
    return NO;
}

static int jfRepairName(const char *in, char *out, size_t cap, char *how, size_t howCap) {
    if (how && howCap) how[0] = 0;
    if (!in || !in[0]) return 0;
    NSString *s = [NSString stringWithUTF8String:in];
    if (!s || s.length == 0 || s.length > 32) return 0;

    NSMutableData *bytes = [NSMutableData dataWithCapacity:s.length];
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c > 0xFF) return 0;
        uint8_t b = (uint8_t)c;
        [bytes appendBytes:&b length:1];
    }
    if (bytes.length == 0) return 0;

    NSStringEncoding gbk = CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000);
    NSString *asU8  = [[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding];
    NSString *asGbk = gbk ? [[NSString alloc] initWithData:bytes encoding:gbk] : nil;

    NSString *pick = nil;
    if (asU8 && jfNameHasCJK(asU8))        pick = asU8;
    else if (asGbk && jfNameHasCJK(asGbk)) pick = asGbk;
    if (!pick) return 0;

    const char *u = pick.UTF8String;
    if (!u || !u[0]) return 0;
    strncpy(out, u, cap - 1);
    out[cap - 1] = 0;
    return (int)strlen(out);
}

// ★ v163：inCache/outCache 是函数内静态数组 —— dumpPlayers（主线程）和
//   readPlayersInto（ESP 线程，每秒 60 次）会同时进来，两边互相踩 in/out 缓存，
//   表现就是「名字一会儿是修好的、一会儿又变回乱码」。整段加锁。
static pthread_mutex_t g_nameLock = PTHREAD_MUTEX_INITIALIZER;
static void jfRepairNames(JFPlayerData *ps, int n) {
    if (!ps || n <= 0) return;
    static char inCache[16][64];
    static char outCache[16][64];
    pthread_mutex_lock(&g_nameLock);
    for (int i = 0; i < n && i < 16; i++) {
        char *nm = ps[i].name;
        if (!nm[0]) continue;
        BOOL ascii = YES;
        for (const char *q = nm; *q; q++) { if ((unsigned char)*q >= 0x80) { ascii = NO; break; } }
        if (ascii) {
            strncpy(inCache[i], nm, 63);  inCache[i][63] = 0;
            strncpy(outCache[i], nm, 63); outCache[i][63] = 0;
            continue;
        }
        if (outCache[i][0] && strcmp(nm, inCache[i]) == 0) {
            strncpy(nm, outCache[i], 63); nm[63] = 0;
            continue;
        }
        char fixed[64] = {0}, how[8] = {0};
        if (jfRepairName(nm, fixed, sizeof(fixed), how, sizeof(how)) > 0) {
            strncpy(inCache[i], nm, 63); inCache[i][63] = 0;
            strncpy(nm, fixed, 63);      nm[63] = 0;
        } else {
            strncpy(inCache[i], nm, 63); inCache[i][63] = 0;
        }
        strncpy(outCache[i], nm, 63); outCache[i][63] = 0;
    }
    pthread_mutex_unlock(&g_nameLock);   // ★ v163：和上面的 lock 配对
}

// ── v133：远程字面量缓存（sel / class / 常量 NSString）──────────────
//
// 一条 `jfMsg` 以前的实际成本：
//    remote_sel = alloc_str(写串) + RemoteArbCall(sel_registerName) + RemoteArbCall(free)
//    → 3 次远程往返，只是为了把 "setHidden:" 换成一个指针。
// 一帧 10 个槽 × 3~4 条 msg ⇒ 光 selector 就 100+ 次往返。
// 这些指针在目标进程里是永久的（sel_registerName 不会注销，类对象也不会搬家），
// 唯一会变的是「哪个进程」——所以缓存键里带 pid，SB 重启就自动全废。
//
// KVC 的键（@"frame" / @"borderWidth"）同理，而且更糟：
// 以前每帧现造一个 NSString，注入线程的 autorelease pool 永远不 drain ⇒ 每秒 100 个常驻对象。
unsigned long long g_jfMsgCalls = 0;

static pthread_mutex_t g_litLock = PTHREAD_MUTEX_INITIALIZER;
static NSMutableDictionary<NSString *, NSNumber *> *g_litCache = nil;

// kind: 0=selector 1=class 2=常量字符串
static uint64_t jfLitGet(int kind, RemoteCall *rc, const char *name) {
    if (!rc || !name || !name[0]) return 0;
    static const char kTag[3] = { 's', 'c', 'k' };
    if (kind < 0 || kind > 2) return 0;

    NSString *key = [NSString stringWithFormat:@"%d/%c/%s", (int)rc.pid, kTag[kind], name];
    pthread_mutex_lock(&g_litLock);
    NSNumber *hit = g_litCache[key];
    pthread_mutex_unlock(&g_litLock);
    if (hit) return hit.unsignedLongLongValue;

    uint64_t v = 0;
    if (kind == 0)      v = remote_sel(rc, name);
    else if (kind == 1) v = remote_getClass(rc, name);
    else                v = remote_NSString(rc, name);
    if (!v) return 0;          // 拿不到就别缓存，下次还能重试

    pthread_mutex_lock(&g_litLock);
    if (!g_litCache) g_litCache = [NSMutableDictionary dictionary];
    g_litCache[key] = @(v);
    pthread_mutex_unlock(&g_litLock);
    return v;
}

uint64_t jfCacheSel(RemoteCall *rc, const char *name)   { return jfLitGet(0, rc, name); }
uint64_t jfCacheCls(RemoteCall *rc, const char *name)   { return jfLitGet(1, rc, name); }
uint64_t jfCacheKeyStr(RemoteCall *rc, const char *str) { return jfLitGet(2, rc, str); }

static NSString *const kLastUWorldKey = @"jf.last.uworld";

// ── 日志桥 ──────────────────────────────────────────────────────────
static JFLogBlock g_log = nil;
// ★ v163：g_log 是跨线程写/读的（UI 线程设 logger，猎手线程/ESP 线程各自 log）。
//   直接 `JFLogBlock blk = g_log;` 会跟 objc_storeStrong 的「先 retain 新的、再 release
//   旧的」撞上：读到的可能是刚被 release 的旧 block → 调进去就是野指针。
//   统一走「锁内取一份（自带 retain）」。
static pthread_mutex_t g_logLock = PTHREAD_MUTEX_INITIALIZER;
static JFLogBlock jfLogBlockGet(void) {
    pthread_mutex_lock(&g_logLock);
    JFLogBlock b = g_log;
    pthread_mutex_unlock(&g_logLock);
    return b;
}
static void jfLogBlockSet(JFLogBlock b) {
    pthread_mutex_lock(&g_logLock);
    g_log = b;
    pthread_mutex_unlock(&g_logLock);
}
static void jfAppendLogFile(NSString *line);      // ★ v198：提前声明（下面要用）

static void jfMarkStage(const char *stage);        // ★ v198：同上
static NSString *jfBootID(void);                  // ★ v199：提前声明（jfMarkStage 要写 bootID）

static void jf_ds_log_cb(const char *msg) {
    if (!msg || !msg[0]) return;
    NSString *s = [NSString stringWithUTF8String:msg];
    if (!s) return;
    JFLogBlock blk = jfLogBlockGet();
    if (blk) blk(s);
    // ★ v198：以前 pe_log **只进屏幕、不进日志文件** —— 所以 panic 重启之后，
    //   "上次运行日志"里一行 pe_v2 都没有，只剩进度 0%/10%/51%，看着像"死在 51%"，
    //   其实真正死在哪一步完全看不见。现在跟着一起落盘（低速率下每行都 fsync）。
    jfAppendLogFile(s);
}

// ★ v198：起爆路径的细粒度打点 → jf_stage.txt（单独 fsync，panic 也不丢）
static char g_lastDsStage[96] = {0};
static void jf_ds_stage_cb(const char *stage) {
    if (!stage || !stage[0]) return;
    snprintf(g_lastDsStage, sizeof(g_lastDsStage), "%s", stage);
    jfMarkStage(stage);
}
const char *jfLastDsStage(void) { return g_lastDsStage; }

// ── v132：世界/玩家链（JFWorld.m，纯 C）接到读通道 + 日志上 ──────────
// JFWorld 自己不算地址、不碰 vm_map：所有读都走这里这一条桥。
static BOOL g_jfwHooked = NO;
// 验收通过的那份 diag（含实际命中的布局偏移）。每帧读玩家用它，避免"日志里有、屏上没有"。
static JFWorldDiag g_worldDiag;
static uint64_t     g_worldDiagFor = 0;
// ★ v163：这份 diag 是「猎手线程/主线程写、ESP 线程每帧读」的，以前连赋值都不保护：
//   一次结构体拷贝可能只拷到一半（arrDataOff 已经是新值、arrNumOff 还是旧的），
//   于是这一帧读玩家就按错布局读 → 读到 0 条 → 框全灭/停在原地。加锁。
static pthread_mutex_t g_wdLock = PTHREAD_MUTEX_INITIALIZER;
static void jfWorldRemember(uint64_t w, const JFWorldDiag *d) {
    if (!w || !d) return;
    pthread_mutex_lock(&g_wdLock);
    g_worldDiag = *d;
    g_worldDiag.world = w;
    g_worldDiagFor = w;
    pthread_mutex_unlock(&g_wdLock);
}
// 取一份缓存布局（w=0 或不是同一个世界 → 返回 NO）
static BOOL jfWorldDiagCopy(uint64_t w, JFWorldDiag *out) {
    if (!out || !w) return NO;
    BOOL hit = NO;
    pthread_mutex_lock(&g_wdLock);
    if (g_worldDiagFor == w) { *out = g_worldDiag; hit = YES; }
    pthread_mutex_unlock(&g_wdLock);
    return hit;
}
// 作废缓存（世界换了 / 每 300 帧强制重算 / 一键开整清场）
static void jfWorldForget(void) {
    jfWorldBonesForget();
    pthread_mutex_lock(&g_wdLock);
    memset(&g_worldDiag, 0, sizeof(g_worldDiag));
    g_worldDiagFor = 0;
    pthread_mutex_unlock(&g_wdLock);
}
static void jfWorldUnpin(void) {
    pthread_mutex_lock(&g_wdLock);
    g_worldDiagFor = 0;
    pthread_mutex_unlock(&g_wdLock);
}
static BOOL jfwReadBridge(uint64_t va, void *buf, size_t len) {
    return jfReadMem(va, buf, len) ? YES : NO;
}
static BOOL g_hudMinimal = YES;      // 悬浮窗轻量模式（默认开：不碰 windowLevel / UILabel / NSString / UIFont）
static BOOL g_jfwMute = NO;          // 后台自动找世界时把逐槽日志静音，避免刷屏
static void jfwLogBridge(const char *msg) {
    if (!msg || !msg[0] || g_jfwMute) return;
    JFLogBlock blk = jfLogBlockGet();   // ★ v163：锁内取，别直接读 g_log
    if (!blk) return;
    NSString *s = [NSString stringWithUTF8String:msg];
    if (s) blk(s);
}
static void jfWorldHook(void) {
    if (g_jfwHooked) return;
    jfWorldSetReader(jfwReadBridge);
    jfWorldSetLogger(jfwLogBridge);
    g_jfwHooked = YES;
}

// ── CodeV 1.25.0.3465 偏移（来源 04_文档/codev_1250_3465_offsets.h） ──
enum {
    kUWorld_GameInstance = 0x220,
    kUWorld_GameState    = 0x1C0,
    kGS_PlayerArrayData  = 0x2E0,
    kGS_PlayerArrayNum   = 0x2E8,
    kPS_PossessedChar    = 0x4E8,
    kPS_CampID           = 0x4C0,
    kPS_AgentID          = 0x4CC,
    kPawn_RootComponent  = 0x198,
    kComp_WorldLocation  = 0x134,
    kPawn_ASC            = 0x6E8,
    kASC_AttrBasic       = 0x2110,   // ★ 1.26=0x2110 / 1.25=0x20F8
    kAttr_Health         = 0x0D8,
    kAttr_MaxHealth      = 0x170,
    kAttr_Shield         = 0x1A0,
    kAttr_MaxShield      = 0x218,
    kAttr_CurValue       = 0x14,
    kPawn_CachedWeapon   = 0x1528,
    kWeapon_WeaponID     = 0x424,
    kPawn_NameFString    = 0x3A0,
};

// GWorld 全局槽的候选偏移（全部是「主镜像 base + 这个数」）
//   0x9E24158  = Queen_ReadGWorld 兜底 B
//   0xA156538  = 服务端下发 UWorld 槽
//   0x80B3320  = 兜底 A(0x180B3320) 去掉 0x100000000 的 image base
// ★ 2026-11-08 20:0x：在游戏主程序里把 GWorld 全局槽**定死**了。
//   证据（CodeV 1.25.0 / 3465，静态 __TEXT 基址 0x100000000）：
//     0x1049c4850  adrp x8, #0x109ecd000
//     0x1049c4854  ldr  x8, [x8, #0x5f0]     ← GWorld（UWorld*）
//     0x1049c4858  ldr  x9, [x8, #0x1c0]     ← UWorld->GameState（反射记录同名 offset=0x1c0）
//   所以槽位静态地址 = 0x109ECD5F0，相对 image base = 0x9ECD5F0。
//   旧的三条 hint 都是错的（探槽全"不可信"就是这个原因）。
// ★ 2026-11-08 晚（v132）交叉核对后的槽表：
//   0x9ECD5F0 = 指纹现算的那个（游戏自己在读，但静态分析说它 +0x1C0 是 TSharedPtr 控制块，
//               所以**只当候选**，靠内容打分决定要不要）
//   0xA1549F8 = CodeV 静态分析找到的"最像 UWorld"的全局（全镜像 957 处直读，[+0x220] 有代码在用）
//   0xA156538 = 外挂服务端 offsets_cache.json 实际下发的 gworld（当前版本实测值）
//   0x9E24158 = 外挂硬编码兜底 B（落在 __DATA 内）
//   0x80B3320 = 外挂兜底 A 去掉 image base 的猜测值；兜底 A 本身超出镜像末端，1.25.0 上是死分支
// ★★ 2026-11-08 深夜（v132.3）静态追查的结论，把槽表重排：
//   0x9ECD5F0 → 查出是 Slate 的 FGlobalTabmanager 惰性单例（ctor 0x104a27214 / vtable 0x10920BCC8），
//               它的 +0x220 全镜像**没有人写**（只有 ctor 写 0），+0x1B8 的 TSharedPtr 也永远是空的。
//               → 这个槽跟世界无关，已从表里删掉（留着只会误导）。
//   0xA1549F8 → 1151 处直读、对象尺寸 >0xCA8（UWorld 量级）、有运行时写点 → **最可能是 GWorld**，排第一。
//   0xA156538 → 外挂服务端下发的 gworld（PC 版口径）。
//   0x9E24158 → 外挂硬编码兜底 B。
// ★ v213.25：指纹解出来的槽（本 build 恒为 +0x9ECD5F0，log 5/6/7 三次一致）必须排第一。
//   log 8 里指纹偶发解不出（读通道对 __TEXT 那一刻失效），退回 hint 表后三个旧 hint 全是 0，
//   于是"每帧现读槽"整条失效 → 世界再也回不来。把已知的真槽放进来就兜住了。
// ★ v213.26：和直装 UE4.h 的三条候选对齐（0xA156538 / 0x180B3320 / 0x9E24158），
//   我们多两个本 build 指纹解出来的（0x9ECD5F0，log 5/6/7 三次一致）放在最前。
//   注意 hint 是「相对 image base 的偏移」，直装 UE4.h 写的 0x180B3320 含 0x100000000，
//   换算过来就是 0x80B3320（直装自己的注释也写了它是死分支）。
// ★ v217.6：**槽顺序按证据重排**。
//   证据链：
//     ① 05_直装（对同一份 CodeV 1.25 跑通的联机版）UE4.h 用的是 base+0xA156538；
//     ② 04_文档/CodeV_GWorld与玩家链_静态事实.md：0xA1549F8 全镜像 957~1151 处直读、
//        +0x220 真有代码在用；0x9ECD5F0 是 Slate 的 FGlobalTabmanager 惰性单例（不是世界）；
//     ③ jf_run 14 的日志：指纹解出来的 0x9ECD5F0 **读出来是 0**，
//        而每帧现读槽只读 _slotOff 这一个槽 → 整场世界全 0、只能靠后台猎手扫。
//   所以：直装那个槽排第一，另一个强候选第二，其余兜底，FGlobalTabmanager 最后。
// ★ v223.7：**剔掉 0xA1549F8**。gworld-hunt 用 IDA 实证它是 **GEngine**
//   （它的构造里有 "Create GEngine" / "GEngine->Start()" 字符串），不是 UWorld。
//   jf_run 20 就是它被当成世界：`world=0x131FB1000 GI=0x120D84000 LocalPlayers(gi+0x38)=0x1`
//   —— 断在第 2 跳，而**真世界就躺在隔壁槽里没被采用**。
//   0x80B3320 也是垃圾（值 0x5F00726574706164 = ASCII "dapter_"）。
// ★ v230.25：**把日志 18 实证到的槽写进表首位**。
//   jf_run 18 里反复出现：
//     [枚举] #1 槽+0xA1425E8 解引用 → world=0x1208236C0 总分=12093 GS=... Num=12 遍历=✅ 健康=2
//   也就是说**本版游戏真正能取到世界的槽就是 0xA1425E8**，而它以前只能靠"指纹现算"——
//   算出来就有世界（第一次能开），算不出来就退回候选表（表里全是别的值 → 找不到 / 很慢）。
//   用户问的"为什么第一次能找到、第二次不能"，答案就是这个。
//   现在把它钉进表第一位，每次启动直接读它，命中即用（8 字节），不需要枚举/扫描。
static const uint64_t kUWorldSlotHints[] = { 0xA1425E8, 0xA156538, 0x9E24158, 0x9ECD5F0 };
#define JFW_SLOT_COUNT (sizeof(kUWorldSlotHints) / sizeof(kUWorldSlotHints[0]))

// ── 全局 ────────────────────────────────────────────────────────────
static RemoteCall *g_rc   = nil;
static RemoteCall *g_rcSB = nil;

@implementation JFCore {
    BOOL _ready;
    BOOL _attached;
    uint64_t _kbase;
    uint64_t _mainBase;
    uint64_t _moduleBase;
    uint64_t _uworld;
    int      _codevPid;
    // ★ v213.22：直装版是"每帧现读 GWorld 槽"，我们是外部进程读，却自己加了一层
    //   "_uworld 缓存 + 失效检测"。换图那一瞬间缓存就是旧的 —— 这就是"世界获取有问题"。
    //   现在把槽偏移记下来，每帧读一次槽（8 字节，成本≈0），值变了立刻换。
    uint32_t _slotOff;
    // ★ v213.23：锁死的布局（指纹给的 objOff + 0x2E0/0x2E8）。
    //   log 7 里布局被自标定改成了 +0x710/+0x1E0 —— 0x710 根本不是 UWorld→GameState，
    //   读出来的 obj 是假的，然后 validate 用这破布局给假世界放行 → 假世界/真世界每 120 帧互顶。
    //   直装版压根没有自标定（UE4.h 里 0x1C0/0x2E0/0x2E8 写死），所以这里也锁死。
    uint32_t _layObj, _layData, _layNum;
    uint64_t _slotBad[4];
    double   _slotBadT[4];
    int      _slotBadN;
    uint64_t _forcedUWorld;
    // ★ v223.0：备用相机链（Pawn→Ctrl+0x300→PCM+0x360）上次走通的 pawn，避免每帧重新找
    uint64_t _camPawn;
    uint64_t _localPawn;
}

+ (instancetype)shared {
    static JFCore *s; static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [JFCore new]; });
    return s;
}

- (instancetype)init {
    if ((self = [super init])) {
        _ready = NO; _attached = NO;
        _kbase = 0; _mainBase = 0; _moduleBase = 0;
        _uworld = 0; _forcedUWorld = 0;
        // ★ v230.24：**上次验证通过的 GWorld 槽先拿回来**（跨启动持久化）
        {
            NSNumber *n = [[NSUserDefaults standardUserDefaults] objectForKey:@"jf.gworld.slot"];
            if (n) _slotOff = (uint32_t)[n unsignedIntValue];
        }
        jfLogBlockSet(nil);   // ★ v163：logger 只走锁内赋值
    }
    return self;
}

- (BOOL)ready { return _ready; }
- (BOOL)attached { return _attached; }
- (uint64_t)kernelBase { return _kbase; }
- (uint64_t)mainBase { return _mainBase; }
- (unsigned)camSpikeCount { return __atomic_load_n(&g_camSpikeN, __ATOMIC_RELAXED); }
- (uint64_t)uworld { return _uworld; }

- (uint64_t)forcedUWorld { return _forcedUWorld; }
- (void)setForcedUWorld:(uint64_t)v {
    _forcedUWorld = v;
    if (v) _uworld = v;
}

static void jfAppendLogFile(NSString *line);
// ★ 日志在**源头**去重：同一句话 3 秒内重复直接丢掉，每 50 次补一行 "×N"。
//   （以前只在 UI 层去重，落盘的 jf_run.log 会被同一句重试刷成年上万行，根本没法看。）
static NSString *g_lastEmit = nil;
static CFAbsoluteTime g_lastEmitT = 0;
static int g_dupCount = 0;

static void jfEmit(NSString *line) {
    if (!line) return;

    BOOL dup = NO;
    @synchronized ([JFCore class]) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (g_lastEmit && [g_lastEmit isEqualToString:line] && now - g_lastEmitT < 3.0) {
            g_lastEmitT = now;
            dup = YES;
            g_dupCount++;
        } else {
            g_lastEmit = [line copy];
            g_lastEmitT = now;
            g_dupCount = 0;
        }
    }
    if (dup) {
        if (g_dupCount % 50 != 0) return;
        line = [NSString stringWithFormat:@"%@  ×%d", line, g_dupCount];
    }

    // ★ v317：**日志版本** —— 恢复 NSLog + 落盘（jf_run.log），方便查大招/漏人
    jfAppendLogFile(line);
}

static void jf_ds_progress_cb(double p) {
    static int last = -1;
    int cur = (int)(p * 100.0 + 0.5);
    if (cur == last) return;
    last = cur;
    jfEmit([NSString stringWithFormat:@"    ▸ 进度 %d%%", cur]);
}

// jfMemStatus() 返回的是 UTF-8 的 C 字符串；NSString 的 %s 会按系统编码解释 → 中文乱码，
// 所以统一走这里转成 NSString。
static NSString *jfMemStatusStr(void) {
    const char *c = jfMemStatus();
    if (!c) return @"(null)";
    NSString *s = [NSString stringWithUTF8String:c];
    if (!s) s = [[NSString alloc] initWithBytes:c length:strlen(c) encoding:NSISOLatin1StringEncoding];
    return s ?: @"(bad utf8)";
}

// ★ v64：起爆真实阶段（给 UI 进度条用）。每走过一个已知阶段 +1，总共 10 档。
static int g_bootFailed = 0;   // ★ v230.55：起爆失败 → 进度强制显示 0（圆回到「提权」）
static int g_dsRan = 0;      // ★ v230.10：ds_run() 是否已经执行过（执行过就不能再起爆，会写坏内核）
int jfDsRanOnce(void) { return g_dsRan; }
// ★ v230.50：起爆失败后把阶段归零 —— 否则 jfBootProgress() 停在失败时的档位（比如 0.4），
//   进度条就一直卡在 40% 不动（用户看到的"boot no ready 卡进度条"）。
void jfBootResetStage(void) { g_bootStageNo = 0; g_bootFailed = 1; }
// ★ v271：**重新点提权时清掉 failed**。以前失败后 g_bootFailed=1，
//   jfBootProgress 一直返回 0，进度条到 ready 才跳到 100% —— 用户看到的
//   "五次失败后再点，进度条完全不动，最后才变" 就是这条。
void jfBootBegin(void) { g_bootStageNo = 0; g_bootFailed = 0; g_bootStageName[0] = 0; }
void jfBootClearFailed(void) { g_bootFailed = 0; }
static int g_bootStageNo = 0;
static char g_bootStageName[96] = {0};
static double g_bootStartT = 0;
static void jfBootStageBump(void) {
    if (g_bootStartT <= 0) g_bootStartT = CFAbsoluteTimeGetCurrent();
    if (g_bootStageNo < 10) g_bootStageNo++;
}

static void jfMarkStage(const char *stage) {
    jfBootStageBump();
    if (stage) { snprintf(g_bootStageName, sizeof(g_bootStageName), "%s", stage); }
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (!docs || !stage) return;
    NSString *p = [docs stringByAppendingPathComponent:@"jf_stage.txt"];
    int fd = open(p.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return;
    // ★ v199：一起记 bootID + 开机秒数。
    //   用处：下次启动一读就知道这次是**手机重启过（内核 panic）**还是**只是 app 挂了**——
    //   这两件事的修法完全相反，以前根本分不开。
    NSString *boot = jfBootID() ?: @"?";
    struct timeval bt = {0,0}; size_t btsz = sizeof(bt);
    sysctlbyname("kern.boottime", &bt, &btsz, NULL, 0);
    char line[512];
    snprintf(line, sizeof(line), "%s\t%s\t%lld", stage, boot.UTF8String ?: "?",
             (long long)bt.tv_sec);
    write(fd, line, strlen(line));
    fsync(fd);
    fcntl(fd, F_FULLFSYNC);
    close(fd);
}

static NSString *jfLogPath(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [docs stringByAppendingPathComponent:@"jf_run.log"];
}

// 落盘：内核 panic 会直接重启，内存日志全丢，所以每行立刻写文件
static void jfAppendLogFile(NSString *line) {
    static NSLock *lk = nil;
    static NSFileHandle *fh = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lk = [NSLock new];
        NSString *p = jfLogPath();
        // ★ v163：Documents 拿不到时 p 是 nil，下面 fileExistsAtPath:nil 会抛
        //   NSInvalidArgumentException，而这段不在任何 @try 里 → 第一次打日志就把自己带走。
        //   另外 fh 打不开时 ctl 会变成 fcntl(0=F_FULLFSYNC)（对 stdin 瞎刷）。
        if (!p) return;
        // ★ 文件超过 256KB 就砍到只剩最后 2000 行（否则导出几万行没人看得下去）
        @try {
            // ★ v220.2：**别每行都 stat 一次文件**。
            //   attributesOfItemAtPath 是每行一次 syscall，配合 F_FULLFSYNC 就是"日志自己拖慢自己"。
            //   现在每 200 行才检查一次大小；阈值抬到 1MB、保留 4000 行（够看一局）。
            static int sSinceStat = 0;
            if (++sSinceStat >= 200) {
                sSinceStat = 0;
                NSDictionary *at = [[NSFileManager defaultManager] attributesOfItemAtPath:p error:NULL];
                if (at && [at fileSize] > (1024 * 1024)) {
                    NSString *old = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:NULL];
                    if (old.length) {
                        NSArray *lines = [old componentsSeparatedByString:@"\n"];
                        NSUInteger n = lines.count, keep = 4000;
                        if (n > keep) {
                            NSArray *tail = [lines subarrayWithRange:NSMakeRange(n - keep, keep)];
                            [[tail componentsJoinedByString:@"\n"] writeToFile:p atomically:YES
                                                                       encoding:NSUTF8StringEncoding error:NULL];
                        }
                    }
                }
            }
        } @catch (__unused NSException *e) {}
        if (![[NSFileManager defaultManager] fileExistsAtPath:p]) {
            [[NSFileManager defaultManager] createFileAtPath:p contents:nil attributes:nil];
        }
        fh = [NSFileHandle fileHandleForWritingAtPath:p];
        [fh seekToEndOfFile];
    });
    [lk lock];
    @try {
        if (fh) {
            [fh writeData:[[(line ?: @"") stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding]];
            // ★ v163：F_FULLFSYNC 是一行一次真刷盘（每次几毫秒）。正常节奏（每秒十几行）
            //   完全没问题、panic 也不丢；但日志一旦被灌到 60+ 行/秒（历史上那几处每帧日志
            //   就是这么来的），IO 直接被它打满，主线程跟着卡。
            //   低速率时仍然**每行都刷**（不掉诊断能力），只有速率高才退化成每 200ms 刷一次。
            static CFAbsoluteTime lastSync = 0;
            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            if (now - lastSync >= 0.2) {
                lastSync = now;
                fcntl([fh fileDescriptor], F_FULLFSYNC);   // 强刷，panic 也不丢
            }
        }
    } @catch (__unused NSException *e) {}
    [lk unlock];
}

// ★ v213.21：给菜单"测试"页用 —— 取日志文件末尾 N 行（内存里不另存一份，省内存）
- (NSString *)recentLogText { return [self recentLogTextLines:60]; }

// ★ v220.0：带行数的版本（UI 用 60 行，导出反馈包用 300 行）
- (NSString *)recentLogTextLines:(NSUInteger)keepLines {
    if (keepLines < 10) keepLines = 10;
    if (keepLines > 2000) keepLines = 2000;
    NSString *p = jfLogPath();
    if (!p) return @"(没有日志路径)";
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:p];
    if (!fh) return @"(日志文件还没生成)";
    NSString *out = @"";
    @try {
        unsigned long long sz = [fh seekToEndOfFile];
        unsigned long long want = 12000;
        unsigned long long from = (sz > want) ? (sz - want) : 0;
        [fh seekToFileOffset:from];
        NSData *d = [fh readDataToEndOfFile];
        NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
        if (s.length) {
            NSArray *lines = [s componentsSeparatedByString:@"\n"];
            NSUInteger n = lines.count;
            NSUInteger keep = keepLines;
            if (n > keep) lines = [lines subarrayWithRange:NSMakeRange(n - keep, keep)];
            out = [lines componentsJoinedByString:@"\n"];
        }
    } @catch (__unused NSException *e) {}
    [fh closeFile];
    return out.length ? out : @"(日志为空)";
}

- (void)logLine:(NSString *)fmt, ... {
    // 日志全关：不写文件、不进 UI（用户要求：不留日志）
    (void)fmt;
}

#pragma mark - 远程读原语

// 空闲内存估算（a18 路径起爆要 3GB wired 映射，内存不够就成了 17:08 那次 panic）
static double jfFreeMemoryMB(void) {
    mach_port_t host = mach_host_self();
    vm_statistics64_data_t st;
    mach_msg_type_number_t cnt = HOST_VM_INFO64_COUNT;
    if (host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&st, &cnt) != KERN_SUCCESS) {
        return -1;
    }
    double page = (double)vm_page_size;
    double mb = ((double)st.free_count + (double)st.speculative_count) * page / 1048576.0;
    return mb;
}

// 一次把 vm_statistics64 的几个关键字段都拿出来，方便看"到底是哪种内存不够"
typedef struct {
    double freeMB, specMB, inactiveMB, purgeableMB, compMB, externalMB;
} jfMemStat;

static void jfMemStatGet(jfMemStat *o) {
    if (!o) return;
    memset(o, 0, sizeof(*o));
    mach_port_t host = mach_host_self();
    vm_statistics64_data_t st;
    mach_msg_type_number_t cnt = HOST_VM_INFO64_COUNT;
    if (host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&st, &cnt) != KERN_SUCCESS) return;
    double page = (double)vm_page_size;
    o->freeMB      = (double)st.free_count        * page / 1048576.0;
    o->specMB      = (double)st.speculative_count * page / 1048576.0;
    o->inactiveMB  = (double)st.inactive_count    * page / 1048576.0;
    o->purgeableMB = (double)st.purgeable_count   * page / 1048576.0;
    o->compMB      = (double)st.compressor_page_count * page / 1048576.0;
    o->externalMB  = (double)st.external_page_count   * page / 1048576.0;
}

// 给 ESP 心跳用：一次性拿四个关键内存数字（MB）
void jfMemSnapshot(double *freeMB, double *inactiveMB, double *compMB, double *externalMB) {
    jfMemStat ms; jfMemStatGet(&ms);
    if (freeMB) *freeMB = ms.freeMB;
    if (inactiveMB) *inactiveMB = ms.inactiveMB;
    if (compMB) *compMB = ms.compMB;
    if (externalMB) *externalMB = ms.externalMB;
}

// ── v151：本进程内存体检 ────────────────────────────────────────────
// 起爆真正要的是「本进程还能再要多少」——不是系统 free。
//   pe_v1 在 A18 上是 mach_vm_allocate(3GB) + mlock(3GB) + 逐页写，
//   只要这 3GB 里有页进不来，整轮就白跑（而且会重试 60 轮把堆搅得更脏）。
// os_proc_available_memory() 才是"再分配多少就会被 jetsam 干掉"的官方答案。
extern size_t os_proc_available_memory(void);

typedef struct {
    double availMB;     // jetsam 余量
    double footprintMB; // 我们自己的脏页
    double limitMB;     // jetsam 上限（拿不到就是 0）
} jfSelfMem;

static void jfSelfMemGet(jfSelfMem *o) {
    if (!o) return;
    memset(o, 0, sizeof(*o));
    size_t a = os_proc_available_memory();
    if (a > 0) o->availMB = (double)a / 1048576.0;

    task_vm_info_data_t vm;
    mach_msg_type_number_t cnt = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &cnt) == KERN_SUCCESS) {
        o->footprintMB = (double)vm.phys_footprint / 1048576.0;
        // limit_values 不是每个 SDK 的 task_vm_info 都有 → 用 offset 兜底，
        // 拿不到就算了（上限只用于日志，不参与闸门）
        o->limitMB = 0;
    }
}

// ── v135：自己腾内存 ────────────────────────────────────────────────
// iOS 的"可用内存"天生很小：你把这台 8GB 的手机后台全划掉，free_count 也可能只有
// 五六百 MB —— 因为内核把 RAM 全当**文件缓存**在用（external / inactive），
// 划掉 app 只还回它自己的脏页，缓存那一大坨不会自己吐出来。
// 想让它吐，唯一的用户态办法就是**真去要**：malloc 一大块、逐页 memset（逼内核
// 回收文件缓存腾地方）、再 free 掉（这些页就进 free list 了）。
// 只在前台做、起爆前几毫秒做，做完立刻起爆，别让后台 daemon 又抢回去。
static double g_lastPurgeHeldMB = 0;
static double g_lastPurgeMidFree = 0;

// ★ v238：iOS 的 free() 只是把页交回 malloc zone，**phys_footprint 不会掉** ——
//   jetsam 仍然把这些页算在我们头上。这就是"清完内存还是提示不够"的根因：
//   jfTryPurgeTo 抱了 2GB、memset 全碰了、再 free，结果 avail 几乎没涨。
//   只有 malloc_zone_pressure_relief 会让 zone 把空闲页真的 madvise 掉还给系统。
//   返回真正还给系统的字节数（给日志用）。
static size_t jfMallocRelief(void) {
    size_t got = 0;
    // NULL = 所有 zone（default + nano + 各框架私有 zone）
    got += malloc_zone_pressure_relief(NULL, 0);
    return got;
}

static double jfTryPurgeTo(double targetMB) {
    // ★ v175：从"抱满 3GB"改成"抱到够用就停"。
    //   抱满 3GB 要 12 次 256MB memset，光这一下就 3~6 秒；而且会把 jetsam 顶到边缘，
    //   系统可能先把我们杀了（那就更别说起爆）。
    //   现在每块 128MB，边抱边看 free，到 target 就收手，留 2 块保命余量。
    const size_t chunkMB = 128;
    const int    maxChunks = 24;          // 理论最多 3GB
    void *hold[24];
    int n = 0;

    // ★ v238：先把上一次残留在 malloc zone 里的空闲页还掉，再来评估"还差多少"。
    //   否则我们拿一个被自己撑大的 footprint 去算需要多少，越算越不够。
    jfMallocRelief();

    for (int i = 0; i < maxChunks; i++) {
        if (jfFreeMemoryMB() >= targetMB) break;      // 够了，再多抱只是浪费
        size_t avail = os_proc_available_memory();
        // 自己别被 jetsam 盯上：余量低于 1 块就别再要了（v238：从 2 块降到 1 块，
        //   2 块=256MB 太保守，很多机器差的就是这 200 多 MB）
        if (avail > 0 && avail < (size_t)(chunkMB << 20)) break;
        void *p = malloc(chunkMB << 20);
        if (!p) break;
        memset(p, 0xA5, chunkMB << 20);   // 真碰每一页，逼内核回收文件缓存
        hold[n++] = p;
    }
    double heldMB = (double)n * (double)chunkMB;
    double mid = jfFreeMemoryMB();

    for (int i = 0; i < n; i++) free(hold[i]);   // 一次性全放
    // ★ v238：关键一步 —— free 完立刻让 zone 把空闲页还给系统（不然 footprint 不掉）
    size_t relieved = jfMallocRelief();
    (void)relieved;

    double after = jfFreeMemoryMB();
    g_lastPurgeHeldMB = heldMB;      // 给调用方打日志
    g_lastPurgeMidFree = mid;
    if (after < 0) return -1;
    return after;
}

// ── v175：内存闸重写（这是"清完后台还提示内存不够"的根因）────────────────
//
// v174 的口径是错的：
//   · 8GB iPhone 的单进程 jetsam 上限只有 ≈3.4GB；os_proc_available_memory()
//     的天花板就是 limit - footprint，划后台/重启都不会让它变高；
//   · v174 却要求 jetsam 余量 ≥3800MB —— 物理上就不可能达到，等于**永远拦**。
//   这就是「后台全清 → 3100MB 不够」，而「挂个 Filza 反而能起爆」的真相：
//     Filza 走的是同一套 pe_v2，它压根不看这个 3800 的闸；它跑起来只花了两千多 MB
//     本进程足迹。所以真实需求是 ~2.2GB，不是 3.4GB。
//
// pe_a18 的真实账（对着 Filza 的 kexploit 实现逐项算）：
//   2GB wired 页（131072 × 16KB）
// + 8MB 搜索映射（0x800 × 16KB）
// + 4096~13 万个 IOSurface 元数据（每个几百字节）
// + 2.6 万 socket 的 inpcb/so（内核侧不算进本进程 footprint，但要物理页）
// ≈ 2.1~2.4GB 本进程足迹。
//
// 门槛分三档（数值取真机实测：Filza 2400MB 上下稳定成功）：
//   free ≥ 2400 且 avail ≥ 2400   → 直接放行
//   free ≥ 2100 且 avail ≥ 1900   → 打警告放行（Filza 同路径实测区间）
//   再低                          → 拦，提示重启
// 另外 needAvail 会被「设备天花板 × 0.90」封顶，避免再出现"门槛比物理上限还高"。
// 4GB 机型（iPad Pro 2018 等）单进程 jetsam 上限只有 ~2.4GB，原来的 3400/4000 物理上不可能达到
static double jfDeviceRAMGB(void) {
    uint64_t mem = 0; size_t sz = sizeof(mem);
    if (sysctlbyname("hw.memsize", &mem, &sz, NULL, 0) != 0 || !mem) return 0;
    return (double)mem / (1024.0 * 1024.0 * 1024.0);
}

static const double kJFGateAvailMB = 4000.0;   // 非 A18（pe_v1）用
static const double kJFGateFreeMB  = 3400.0;
static const double kJFGateAvailMB_A18 = 2400.0;
static const double kJFGateFreeMB_A18  = 2400.0;
static const double kJFGateWarnAvailMB_A18 = 1900.0;
static const double kJFGateWarnFreeMB_A18  = 2100.0;

static BOOL jfIsA18ClassDevice(void) {
    char m[64] = {0};
    size_t sz = sizeof(m) - 1;
    if (sysctlbyname("hw.machine", m, &sz, NULL, 0) != 0) return NO;
    return (strncmp(m, "iPhone17,", 9) == 0 || strncmp(m, "iPad16,", 7) == 0);
}

// ★ v175：一键开整 → 起爆前会调两次闸（runAll 一次、stepExploit 一次）。
//   内存薄时两次都去抱内存，白白多花 3~6 秒。第一次放行后 180 秒内直接复用结论。
static double g_gatePassedAt = 0;
static int    g_gateForce    = 0;
void jfGateForceAllow(void) { g_gateForce = 1; }

// ── v238：**唯一一套内存门槛** ────────────────────────────────────
//   以前 UI 的 jfBootMemOK 和起爆闸 jfMemoryGate 各算一套：
//     · UI 用的是 85% 的"警告线"（宽松）
//     · 闸门用的是硬线
//   于是出现「按钮显示内存够 → 点下去闸门说不启动 → 用户以为提权坏了」的死循环。
//   现在两处都走这一份，同一组数字。
typedef struct {
    double needAvail, needFree;    // 硬门槛
    double warnAvail, warnFree;    // 警告门槛（硬门槛的 85%）
    double purgeTarget;
    BOOL   a18;
    double ramGB, ceilMB;
} jfMemNeed;

static jfMemNeed jfMemNeedPlan(double availMB, double footMB, double freeMB) {
    jfMemNeed n; memset(&n, 0, sizeof(n));
    n.a18    = jfIsA18ClassDevice();
    n.ramGB  = jfDeviceRAMGB();
    BOOL smallRAM = (n.ramGB > 0 && n.ramGB <= 4.5);
    n.ceilMB = (availMB > 0.0) ? (availMB + footMB) : 0.0;
    (void)freeMB;

    if (n.a18)               { n.needAvail = 2400.0; n.needFree = 2400.0; }
    else if (n.ramGB >= 5.5) { n.needFree = 2800.0;  n.needAvail = 3000.0; }
    else                     { n.needAvail = smallRAM ? 1700.0 : 2400.0;
                               n.needFree  = smallRAM ? 1900.0 : 2400.0; }

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    unsigned long long provenVal = [[ud objectForKey:@"jf.last_exploit_ok"] unsignedLongLongValue];
    unsigned long long okPages   = [[ud objectForKey:@"jf.last_surface_ok_pages"] unsignedLongLongValue];

    n.purgeTarget = n.needFree;
    if (n.a18) {
        if (provenVal == 1 && okPages > 0x4000) {
            n.purgeTarget = MIN(n.needFree, 2100.0);
            if (n.needAvail > 1900.0) n.needAvail = 1900.0;
            n.needFree = n.purgeTarget;
        }
    } else {
        n.purgeTarget = 3600.0;
    }

    // 设备天花板封顶：门槛绝不能高过物理上限的 90%
    if (n.ceilMB > 0.0 && n.needAvail > n.ceilMB * 0.9) n.needAvail = n.ceilMB * 0.9;

    n.warnFree = fmax(n.needFree * 0.85, 1500.0);
    if (n.warnFree > n.needFree - 100.0) n.warnFree = n.needFree - 100.0;
    n.warnAvail = fmax(n.needAvail * 0.85, 1300.0);
    if (n.warnAvail > n.needAvail - 100.0) n.warnAvail = n.needAvail - 100.0;
    return n;
}

static BOOL jfMemoryGate(void)
{
    JFCore *core = [JFCore shared];
    if (g_gateForce) { puts("(mem) force-allowed by user retry"); g_gatePassedAt = CFAbsoluteTimeGetCurrent(); return YES; }
    if (g_gatePassedAt > 0 && CFAbsoluteTimeGetCurrent() - g_gatePassedAt < 180.0) {
        [core logLine:@""];
        return YES;
    }
    BOOL a18 = jfIsA18ClassDevice();
    jfMemStat ms;  jfMemStatGet(&ms);
    jfSelfMem sm; jfSelfMemGet(&sm);
    double availMB = sm.availMB;
    double footMB  = sm.footprintMB;
    double freeMB  = jfFreeMemoryMB();
    double ceilMB  = (availMB > 0.0) ? (availMB + footMB) : 0.0;

    // ★ v238：门槛统一在 jfMemNeedPlan（UI 的 jfBootMemOK 用的是同一份）
    jfMemNeed plan = jfMemNeedPlan(availMB, footMB, freeMB);
    double needAvail   = plan.needAvail;
    double needFree    = plan.needFree;
    double purgeTarget = plan.purgeTarget;
    double warnAvail   = plan.warnAvail;
    double warnFree    = plan.warnFree;
    {
        NSUserDefaults *ud2 = [NSUserDefaults standardUserDefaults];
        unsigned long long okP = [[ud2 objectForKey:@"jf.last_surface_ok_pages"] unsignedLongLongValue];
        if (a18 && okP > 0x4000) {
            [core logLine:@"", okP, purgeTarget, needAvail];
        }
    }

    [core logLine:@"", ceilMB];
    [core logLine:@"", needAvail, needFree,
                a18 ? @"A18 路径 pe_a18：2GB wired + 8MB 搜索映射，实测 2.4GB 会成"
                    : @"通用路径 pe_v1：要 3GB wired + 1GB 驻留"];
    [core logLine:@"", availMB, freeMB, footMB];
    [core logLine:@"", ms.freeMB, ms.specMB, ms.inactiveMB, ms.purgeableMB, ms.compMB, ms.externalMB];

    if (freeMB < needFree || (availMB > 0.0 && availMB < needAvail)) {
        [core logLine:@""];
        // ★ v238：先放掉我们自己的可重建缓存，再逼内核回收文件缓存。
        //   以前只做后一步：抱 2GB 再 free，可 free 的页留在 malloc zone 里，
        //   footprint 一点没掉 → 用户看到"清了内存还是不够"。
        @try { [[JFESP shared] purgeSoftCaches]; } @catch (__unused NSException *e) {}
        jfMallocRelief();
        double after = jfTryPurgeTo(purgeTarget);
        freeMB = (after >= 0.0) ? after : -1.0;
        jfMemStatGet(&ms);
        jfSelfMemGet(&sm);
        availMB = sm.availMB;
        [core logLine:@"", g_lastPurgeHeldMB, g_lastPurgeMidFree, freeMB, availMB];
    }

    if (freeMB >= needFree && (availMB <= 0.0 || availMB >= needAvail)) {
        [core logLine:@"", availMB, freeMB];
        g_gatePassedAt = CFAbsoluteTimeGetCurrent();
        return YES;
    }

    if (freeMB < warnFree) {
        [core logLine:@"", freeMB, needFree];
        [core logLine:@""];
        [core logLine:@""];
        [core logLine:@""];
        return NO;
    }
    if (availMB > 0.0 && availMB < warnAvail) {
        [core logLine:@"", freeMB, needFree];
        [core logLine:@""];
        [core logLine:@""];
        [core logLine:@""];
        return NO;
    }
    [core logLine:@"", warnAvail, freeMB, availMB, needFree, needAvail];
    return YES;
}

static inline BOOL jf_plausible(uint64_t p) {
    return p >= 0x100000000ULL && p < 0x00007F0000000000ULL && (p & 3) == 0;
}
static inline BOOL jf_execptr(uint64_t p) {
    return p >= 0x100000000ULL && p < 0x00007F0000000000ULL;
}

static inline uint64_t jf_rd64(uint64_t a) {
    uint64_t v = 0;
    if (!a) return 0;
    if (!jfReadMem(a, &v, 8)) return 0;
    return v;
}
static inline uint32_t jf_rd32(uint64_t a) {
    uint32_t v = 0;
    if (!a) return 0;
    if (!jfReadMem(a, &v, 4)) return 0;
    return v;
}
static inline float jf_rdf(uint64_t a) {
    float v = 0;
    if (!a) return 0;
    if (!jfReadMem(a, &v, 4)) return 0;
    return v;
}
static inline BOOL jf_rdvec3(uint64_t a, float out[3]) {
    return jfReadMem(a, out, 12);
}

// 远程调「共享缓存里地址相同」的函数
static inline uint64_t jf_call0(RemoteCall *rc, const char *sym) {
    void *fn = dlsym(RTLD_DEFAULT, sym);
    if (!fn) return 0;
    return [rc doRemoteCallStableWithTimeout:5 functionName:(char *)sym
                             functionPointer:fn args:NULL argCount:0];
}

// ★ 带 double 参数的 selector：remote_msg 只布 x0-x7，double 在 d0-d3，直接传是垃圾。
//   借 remote_setCGRect 的实现（先把 CGRect 写进 trojanMem，再调一个
//   `ldp d0,d1,[x0,#0x20]; ldp d2,d3,[x0,#0x30]; ret` 的函数把 d0-d3 灌好，
//   然后立刻 msgSend）。传 CGRect 的前 1~2 个 double 就等于传 CGFloat 参数。
static inline void jf_msg_dd(RemoteCall *rc, uint64_t obj, const char *sel,
                             double a, double b) {
    uint64_t s = remote_sel(rc, sel);
    if (!s || !obj) return;
    remote_setCGRect(rc, obj, s, CGRectMake(a, b, 0, 0));
}

// 带返回值版：先把 4 个 double 溢出到 d0-d3，再 msgSend 并取返回值。
// 用途：+[UIColor colorWithRed:green:blue:alpha:]、+[UIFont boldSystemFontOfSize:]
// 这类「参数在浮点寄存器、返回值是指针」的调用。
static inline uint64_t jf_msg_dddd_ret(RemoteCall *rc, uint64_t obj, const char *sel,
                                       double a, double b, double c, double d) {
    uint64_t s = remote_sel(rc, sel);
    if (!s || !obj) return 0;
    // ★ v163：iOS16 兜底下 RemoteCall 的 trojanMem 可能落在**目标进程的栈**上
    //   （trojanMemIsStackFallback），往那儿写 CGRect 会踩别人栈帧 —— 目标进程当场崩，
    //   表现为 SpringBoard 注销 / 游戏消失。这里先判，栈兜底就宁可不发这条调用。
    //   （本函数目前没有调用点，留着是为了别再有人捡起来直接用。）
    if (!rc.trojanMem || rc.trojanMemIsStackFallback) return 0;
    uint64_t where = rc.trojanMem;
    CGRect rect = CGRectMake(a, b, c, d);
    if (![rc remote_write:where from:&rect size:sizeof(rect)]) return 0;   // ★ v163：写失败就别硬调

    Class cls = NSClassFromString(@"CAMetalDrawable");
    Method m  = class_getInstanceMethod(cls, @selector(dirtyRect));
    void *imp = m ? method_getImplementation(m) : NULL;
    if (!imp) return 0;
    // 方法体就是 ldp d0,d1,[x0,#0x20] / ldp d2,d3,[x0,#0x30] / ret
    RemoteArbCall(rc, imp, where - 0x20);

    return remote_msg(rc, obj, s, 0, 0, 0, 0);
}

#pragma mark - 偏移缓存（重装不丢）

// 重装同 bundle id 的 app，数据容器通常保留；但先删再装 / 换证书重签会清空。
// 清空的代价是：dlkcache() 要重新下几十 MB 的 kernelcache（1~2 分钟）。
// 这里把「XPF 解出来的全部偏移 + build/model」落一份到 Documents，
// 重装后只要导入回来，就能跳过下载直接起爆。

static NSString *jfCfgPath(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [docs stringByAppendingPathComponent:@"jf_offsets_cache.plist"];
}

static NSString *jfSysctlStr(const char *name) {
    size_t sz = 0;
    if (sysctlbyname(name, NULL, &sz, NULL, 0) != 0 || sz <= 1) return nil;
    char *buf = calloc(1, sz);
    if (!buf) return nil;
    NSString *v = nil;
    if (sysctlbyname(name, buf, &sz, NULL, 0) == 0) v = [NSString stringWithUTF8String:buf];
    free(buf);
    return v;
}

// ★ v163：同 boot 只许起爆一次的判据原来是纯靠 kern.bootsessionuuid。
//   这个 key 在某些配置/沙箱下 sysctl 直接拿不到 → boot.length==0 →
//   #if 里那几层「只能起爆一次」的保护**全部静默失效**，用户在同一轮开机里再点一次
//   「完整流程」= 往被改过的内核结构上再写一遍 = 必重启。这里给一个永远拿得到的身份：
//   kern.boottime（开机时刻），两者拼起来当 boot id。
static NSString *jfBootID(void) {
    NSString *b = jfSysctlStr("kern.bootsessionuuid");
    if (b.length) return b;
    struct timeval tv;
    size_t sz = sizeof(tv);
    if (sysctlbyname("kern.boottime", &tv, &sz, NULL, 0) == 0) {
        return [NSString stringWithFormat:@"boottime-%lld-%d", (long long)tv.tv_sec, (int)tv.tv_usec];
    }
    return nil;
}


static void jfSaveOffsetsCache(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d synchronize];
    NSString *bid = [NSBundle mainBundle].bundleIdentifier ?: @"";
    NSDictionary *dom = [d persistentDomainForName:bid] ?: @{};
    NSDictionary *wrap = @{
        @"build": jfSysctlStr("kern.osversion") ?: @"",
        @"model": jfSysctlStr("hw.machine") ?: @"",
        @"saved": [NSDate date],
        @"defaults": dom,
    };
    [wrap writeToFile:jfCfgPath() atomically:YES];
}

static BOOL jfRestoreOffsetsCache(void) {
    NSDictionary *wrap = [NSDictionary dictionaryWithContentsOfFile:jfCfgPath()];
    if (!wrap) return NO;
    NSString *build = jfSysctlStr("kern.osversion") ?: @"";
    NSString *model = jfSysctlStr("hw.machine") ?: @"";
    if (![wrap[@"build"] isEqualToString:build] || ![wrap[@"model"] isEqualToString:model]) {
        return NO;   // 系统版本/机型变了，缓存作废
    }
    NSDictionary *dom = wrap[@"defaults"];
    if (![dom isKindOfClass:[NSDictionary class]] || dom.count == 0) return NO;
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    for (NSString *k in dom) [d setObject:dom[k] forKey:k];
    [d synchronize];
    return YES;
}

#pragma mark - 1. 内核符号偏移

// 把打进 app bundle 里的 kernelcache 拷到 Documents，返回是否到位
- (BOOL)installBundledKernelCache {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (!docs) return NO;
    NSString *dst = [docs stringByAppendingPathComponent:@"kernelcache"];
    NSFileManager *fm = [NSFileManager defaultManager];

    NSString *src = [[NSBundle mainBundle] pathForResource:@"kernelcache" ofType:nil];
    if (!src) {
        // 也允许用户从「文件」app 扔进来（Documents 里已有就直接用）
        if ([fm fileExistsAtPath:dst]) {
            [self logLine:@""];
            return YES;
        }
        return NO;
    }

    // 已经装过且大小一致就跳过
    NSDictionary *sa = [fm attributesOfItemAtPath:src error:nil];
    NSDictionary *da = [fm attributesOfItemAtPath:dst error:nil];
    if (da && sa && [da[NSFileSize] unsignedLongLongValue] == [sa[NSFileSize] unsignedLongLongValue]) {
        return YES;
    }
    [fm removeItemAtPath:dst error:nil];
    NSError *err = nil;
    BOOL ok = [fm copyItemAtPath:src toPath:dst error:&err];
    [self logLine:@"",
            ok ? @"OK" : err.localizedDescription,
            [sa[NSFileSize] unsignedLongLongValue] / 1048576.0];
    return ok;
}

// 网络可达性自检：告诉用户到底是网络问题还是别的问题
- (BOOL)netSelfTest {
    NSURL *u = [NSURL URLWithString:@"https://api.appledb.dev/ios/main.json.xz"];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:u];
    req.HTTPMethod = @"HEAD";
    req.timeoutInterval = 10;

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSInteger code = -1;
    __block NSString *why = nil;
    [[[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            code = [(NSHTTPURLResponse *)r statusCode];
            if (e) why = e.localizedDescription;
            dispatch_semaphore_signal(sem);
        }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 12ull * NSEC_PER_SEC));

    if (code > 0) {
        [self logLine:@"", (long)code];
        return YES;
    }
    [self logLine:@"", why ?: @"超时"];
    [self logLine:@""];
    return NO;
}

- (BOOL)stepOffsets {
    jfMarkStage("offsets:enter");
    [self logLine:@""];
    [self logLine:@"",
            [[UIDevice currentDevice] systemVersion],
            (jfSysctlStr("kern.osversion") ?: @"?"),
            (jfSysctlStr("hw.machine") ?: @"?")];

    [self logLine:@""];

    // 0) 重装后先把上次的偏移灌回去，能直接跳过 kernelcache 下载
    if (jfRestoreOffsetsCache() && kernel_symbol_offsets_are_current()) {
        [self logLine:@""];
        return YES;
    }
    // 1) 内置 kernelcache：拷到 Documents，然后打上 build/model 标记，
    //    dlkcache() 会认为缓存命中，直接走 XPF 解析，完全不联网。
    {
        NSString *bl = jfSysctlStr("kern.osversion") ?: @"";
        NSString *md = jfSysctlStr("hw.machine") ?: @"";
        BOOL sameAsBuiltin = ([bl isEqualToString:@"22H20"] && [md isEqualToString:@"iPhone17,2"]);
        if (!sameAsBuiltin) {
            NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
            NSString *savedBuild = [d objectForKey:@"darksword.symbol_offsets_build"];
            if (savedBuild && ![savedBuild isEqualToString:bl]) {
                [d removeObjectForKey:@"darksword.symbol_offsets_build"];
                [d removeObjectForKey:@"darksword.symbol_offsets_model"];
                [d synchronize];
            }
        }
    }
    if ([self installBundledKernelCache] && (jfSysctlStr("hw.machine") && [jfSysctlStr("hw.machine") isEqualToString:@"iPhone17,2"])) {
        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        [d setObject:(jfSysctlStr("kern.osversion") ?: @"") forKey:@"darksword.symbol_offsets_build"];
        [d setObject:(jfSysctlStr("hw.machine") ?: @"") forKey:@"darksword.symbol_offsets_model"];
        [d synchronize];
        [self logLine:@""];
        if (dlkcache()) {
            jfSaveOffsetsCache();
            [self logLine:@""];
            return YES;
        }
        [self logLine:@""];
    }

    if (install_builtin_kernel_symbol_offsets()) {
        [self logLine:@""];
        jfSaveOffsetsCache();
        return YES;
    }
    if (kernel_symbol_offsets_are_current()) {
        [self logLine:@""];
        return YES;
    }
    [self logLine:@""];
    [self logLine:@""];

    [self netSelfTest];
    BOOL ok = dlkcache();
    [self logLine:@"", ok ? @"成功" : @"失败"];
    if (ok) {
        jfSaveOffsetsCache();
        [self logLine:@""];
    }
    return ok;
}

#pragma mark - 2. 起爆

// 起爆前/一键开整前：把上一次运行留下的东西全部清掉
- (void)clearRuntimeCache {
    // ★ v163：停猎手要「作废这一代 + 清互斥」，只置 g_huntStop 会留下
    //   「g_hunting 还是 1、线程还在 sleep」的窗口 —— 下一轮 startWorldHunt 会因此被拒，
    //   整场都没人再找世界（日志却写着"后台自动找已启动"）。
    g_huntStop = 1;
    __atomic_add_fetch(&g_huntGen, 1, __ATOMIC_SEQ_CST);
    __atomic_store_n(&g_hunting, 0, __ATOMIC_SEQ_CST);
    jfWorldForget();                      // ★ v163：diag 缓存也要在锁里作废
    g_gameStateDirect = 0;
    // ★ v230.34：**不要重置玩家数组的布局偏移**（jf_run 20 的"完全画不出来"就是这里）。
    //   现场：`宿主=0x10951BC2C PlayerArray=0x0 Num=4026711176（world字段 +0x1C0）`
    //   而我们自己的枚举同时报 `GS=0x3275DEA80 Num=12 遍历=✅` ——
    //   说明"该读哪个偏移"是**自标定学到的**（jfWorldDiag 里 objOff/dOff/nOff），
    //   回前台一清就退回默认 0x1C0/0x2E0/0x2E8，那个组合在这版游戏上读到的是垃圾，
    //   于是 0 人 → 一个框都不画。
    //   清缓存只该清"数据"（UWorld 指针、玩家快照），"该读哪里"要保留。
    //   （用户的直觉也一样：pid 变了要重新找，但读法不变。）
    _forcedUWorld = 0;
    _uworld = 0;
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:kLastUWorldKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
    // ★ v230.26：清的是**数据**，不是"该读哪里"这个知识。
    //   用户："pid 都变了，指针肯定变了，必须重新找" —— 完全正确：
    //     · UWorld 指针（_uworld / _forcedUWorld / kLastUWorldKey）→ 全清，一次都不留；
    //     · 相机、玩家表、世界布局判据 → 全清；
    //     · **但「GWorld 槽在模块里的偏移」保留** —— 它不是指针，是模块内地址，
    //       新 pid 的 base 变了，base + 同一个 RVA 读出来就是新世界的指针。
    //   下一局开头就是：重新找 base → 读 base+RVA（8 字节）→ 新 UWorld → 验证 → 采用。
    [self logLine:@""];
    [self logLine:@"",
               _slotOff ? _slotOff : (uint32_t)kUWorldSlotHints[0]];
}

// 找到世界之后自动收尾：挂悬浮窗 → 开 ESP（不需要用户再点任何东西）
- (void)autoFinish:(uint64_t)uworld {
    if (!uworld) return;
    // ★ v213.1：没走过起爆前预建（比如直接点「挂游戏」）→ 这里再补一次
    [[JFESP shared] hostPrepare];
    // ★ v213.5：球不依赖 ESP 是否启动；起爆+找到世界后就把球的 SB 注册补上
    [[JFESP shared] ballRemoteRegisterIfNeeded];
    // ★ v213.1：宿主模式不建 SB 视图（那正是吃触摸 + 注销的来源）
    if ([[JFESP shared] hostActive]) {
        [self logLine:@""];
    } else if ([[JFESP shared] imgMode]) {
        [self logLine:@""];
    } else if (!g_sbHostView) {
        if (![self stepSpringBoardHUD]) {
            [self logLine:@""];
            return;
        }
    }
    // ★ v197：功能全关就**真的不启动绘制** —— 不建窗、不建槽、一条远程消息都不发。
    //   v196 只在 tick 里挡了一道，start 照样调用；交接文档写着"全关不 start"，
    //   但代码里根本没有那一半（这次补上，并且日志按文档原话来打，方便你核对）。
    if (![[JFESP shared] drawWanted]) {
        [self logLine:@""];
        [self logLine:@""];
        [self logLine:@""];
        return;
    }
    [self logLine:@""];
    [[JFESP shared] start];
}

- (BOOL)stepExploit {
    [self logLine:@""];

    jfLogBlockSet(self.logger);   // ★ v163：走锁内赋值
    ds_set_log_callback(jf_ds_log_cb);
    ds_set_stage_callback(jf_ds_stage_cb);        // ★ v198：起爆内部的每一步都留遗言

    // ★★ 关键：这两个必须在 ds_run() 之前跑。
    //   没跑的话 pe_v1() 会拿着全 0 的 socket/inpcb 偏移去搜被破坏的 socket，
    //   要么一直卡住，要么直接写错内核页 → panic 重启。
    //   （DarkSpeed 源码 DSBridge.mm:1503 原话就是这么写的）
    // ★ 别忘了：同一个 boot 里**只能起爆一次**。
    //   第一次成功后内核已经处于"被改过"的状态（socket 被 stash 到 launchd），
    //   再跑一遍 ds_run 就是把同一套 OOB 写到已经变了形的内核结构上 → 必崩（20:00 那次）。
    {
        NSString *boot = jfBootID();   // ★ v163：拿不到 bootsessionuuid 也不再静默放行
        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        NSString *last = [d stringForKey:@"jf.exploited.bootuuid"];
        if (boot.length && [boot isEqualToString:last]) {
            // ★ v172：改成"允许再进来"，但**先尝试从 launchd 恢复**（ds_run 里的 stashkrw 那一步）。
            //   为什么以前是硬拦：怕同一套 OOB 往"已经被改过的内核结构"上再写一遍。
            //   但那条担心只对"同一个进程里再跑一次 pe_v1"成立 ——
            //   Filza（opa334 的 kexploit）就是关掉 app 再开、重新喷一遍 socket，能反复起爆，
            //   因为它的内核读写本来就只是"本进程里两个被改过的 socket"，进程一死引用就没了
            //   （它还会把 so_usecount 撑大，故意让 socket 不被回收，避免 UAF）。
            //   我们这套还有一条更好的路：起爆成功时 KRW 已经 stash 到 launchd，
            //   重新进来时 ds_run → pe() → stashkrw() 会先把那份**恢复**回来，不会再喷一遍。
            //   所以这里放行：先恢复，恢复不到才真的重喷（那种情况下面 still 会打警告）。
            [self logLine:@""];
            [self logLine:@""];
            [self logLine:@""];
        }
        // ★ v151：失败也要记账。pe_v1 会喷两万多个 socket 再全放掉，
        //   第一次失败之后内核里的 socket/ipc zone 已经是"搅过的脏堆"，
        //   同一 boot 再跑一遍不是"再赌一次"，是"在脏堆上拿更低的概率赌"，
        //   而且第一次如果部分改过内核对象，第二次就是往改过的结构上写 → panic。
        // ★ v193：Filza 每次都重新起爆，没有"这一轮失败过就拒绝"这条 —— 删掉。
    }

    // ★ v198：IOSurface 体检 —— **只体检、不拦**（v191 拦过一次，白白把 v193 掐死了）。
    //   为什么要看这个：2GB 的 131072 页是靠 IOSurface 才钉成 wired 的（Filza 卡在 48%
    //   那一两分钟就是在做这件事）。钉不住的话，扫到 marker 去 deallocate 就是作用在
    //   已经回收的物理页上 → 内核 panic → 手机秒重启。
    //   Filza 能成是因为它的 IPA 里真的签进了 iokit-user-client-class。
    {
        BOOL surOK = ds_iosurface_ok();
        uint64_t okN = 0, failN = 0;
        ds_surface_stats(&okN, &failN);
        if (surOK) {
            [self logLine:@""];
        } else {
            [self logLine:@""];
            [self logLine:@""];
            [self logLine:@""];
            [self logLine:@""];
            [self logLine:@""];
            [self logLine:@""];
            [self logLine:@""];
        }
        [self logLine:@"",
                    (unsigned long long)okN, (unsigned long long)failN];
        jfMarkStage(surOK ? "exploit:iosurface-ok" : "exploit:iosurface-FAILED");
    }

    jfMarkStage("exploit:before-init-offsets");
    jfMarkStage("exploit:offsets-prepare");
    init_offsets();
    offsets_init();
    install_builtin_kernel_symbol_offsets();

    [self logLine:@"",
            off_inpcb_inp_depend6_inp6_icmp6filt, off_socket_so_usecount,
            off_socket_so_proto, off_protosw_pr_input];

    // 安全闸：偏移还是 0 就绝不往下走，宁可不动也不去戳内核
    {
        int darwin = 0;
        { char rel[64] = {0}; size_t sz = sizeof(rel);
          if (sysctlbyname("kern.osrelease", rel, &sz, NULL, 0) == 0) darwin = atoi(rel); }
        BOOL needProtosw = (darwin > 0 && darwin < 23);
        if (!off_inpcb_inp_depend6_inp6_icmp6filt || !off_socket_so_proto ||
            (needProtosw && !off_protosw_pr_input)) {
            jfMarkStage("exploit:abort-offsets-zero");
            return NO;
        }
    }
    if (!kernel_symbol_offsets_are_current() && !emergencyfixfunctiontobereplacedlateronquestionmark()) {
        jfMarkStage("exploit:abort-symbols-not-current");
        return NO;
    }

    // 符号偏移预检：kernproc / rootvnode 是 ds_run 最后自查找必需的
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    uint64_t kp = [[ud objectForKey:@"darksword.kernprocoff"] unsignedLongLongValue];
    uint64_t ap = [[ud objectForKey:@"darksword.allprocoff"] unsignedLongLongValue];
    uint64_t rv = [[ud objectForKey:@"darksword.rootvnodeoff"] unsignedLongLongValue];
    uint64_t ps = [[ud objectForKey:@"darksword.kernproc_size"] unsignedLongLongValue];
    [self logLine:@"",
            kp, ap, rv, ps];
    if (!kp || !rv) {
        jfMarkStage("exploit:abort-no-kernproc");
        return NO;
    }

    ds_set_progress_callback(jf_ds_progress_cb);

    // ★ v164：内存硬闸。不够就**整个流程不启动**，而不是"警告一下继续赌一次重启"。
    //   判据和说明都在 jfMemoryGate() 里（v175：A18 = 2400/2400，且被设备天花板的 90% 封顶）。
    if (!jfMemoryGate()) {
        jfMarkStage("exploit:gated-insufficient-memory");
        return NO;
    }

    // ★ v213.1：宿主窗口/面必须在 ds_run 之前建好（pe_v2 会把 IOSurface 池烧光），
    //   但要放在内存闸之后（窗口+字体 ~1~16MB，不算进"能不能起爆"的账）。
    if ([[JFESP shared] hostWanted]) {
        [self logLine:@""];
        [[JFESP shared] hostPrepare];
        if ([[JFESP shared] hostActive])
            [self logLine:@""];
        else
            [self logLine:@""];
    } else {
        [self logLine:@""];
    }

    // ★ 起爆前把 xpf 的静态值解析完（只读 Documents/kernelcache，跟 KRW 无关）。
    //   这样起爆后的脆弱窗口里只剩下"加过 slide 的符号读"，不再跑 66MB 解压那一套。
    [self loadXpfStaticValues];

    {
        NSString *boot = jfBootID();   // ★ v163：同上
        if (boot.length) {
            NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
            [d setObject:boot forKey:@"jf.attempted.bootuuid"];
            [d setDouble:(CFAbsoluteTimeGetCurrent() + 60.0) forKey:@"jf.retry.until"];
            [d setBool:NO forKey:@"jf.retry.armed"];   // ★ v163：新一轮起爆，强制重试的"已劝退"标记复位
            [d synchronize];
        }
    }

    // ★ v193：删掉我自加的 IOSurface **拦截**（v191 那次"钉不住就中止"直接把自己掐死了）。
    // ★ v198：只把**体检**加回来，而且只看不拦 —— 结果写进日志/Stage，不改流程。
    //   Filza 的 kexploit 没有这一层，我们也不靠它决定跑不跑。

    jfMarkStage("exploit:ds_run-start");
    [self logLine:@""];
    g_dsRan = 1;                       // ★ 从这里起，本次开机**不允许**再起爆一次
    int ret = ds_run();
    // ★ v166：进度到 60% 就说明**已经命中了**（vendor 里 0.60 只在 find_and_corrupt_socket
    //   返回 KERN_SUCCESS 之后打一次）。所以后面崩，崩的是"命中之后的收尾"（sockets_release /
    //   mach_vm_deallocate / surface_munlock(3GB)），不是扫描、也不是内存不够。
    //   这几个 stage 标记就是为了让下一次崩的时候能一句话定位到哪一步。
    jfMarkStage("exploit:ds_return");
    [self logLine:@"", ret];
    {
        uint64_t okN = 0, failN = 0;
        ds_surface_stats(&okN, &failN);
        [self logLine:@"",
                    (unsigned long long)okN, (unsigned long long)failN];
        // ★ v230.54：**钉页成功率就是 KRW 完整度**。
        //   jf_run 26 实测 `成功 16385 / 失败 114688`（12.5%），pe_v2 需要的 131072 页大部分没钉住
        //   → 起爆"返回 0、ready=1"但 socket 是不完整的 → 之后所有 RC/悬浮球跨进程全失败
        //   （`getsockopt failed` + `[RC] 重建 SpringBoard 失败`）。
        //   这不是代码 bug，是**内存不够**：2GB wired 没真正拿到。用户"重启就正常"的直觉是对的。
        {
            uint64_t tot = okN + failN;
            if (tot > 0 && (okN * 100ULL / tot) < 50ULL) {
                [self logLine:@""
                            @"悬浮球跨进程会失败、读通道随时读丢。",
                            (unsigned long long)(okN * 100ULL / tot),
                            (unsigned long long)okN, (unsigned long long)tot];
                [self logLine:@""];
            }
        }
        // ★ v219.2：把这轮的实测结果记下来 —— 下一轮内存闸用它判断
        //   "这台机器在什么余量档位上是真能起的"，不再拿一个固定数字硬卡。
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        [ud setObject:@(okN) forKey:@"jf.last_surface_ok_pages"];
        [ud synchronize];
    }
    _ready = ds_is_ready();
    if (_ready) jfBootClearFailed();
    // ★ v230.51：**起爆成功后必须把 socket 原语从 launchd 取回来**。
    //   现象（jf_run 26）：`getsockopt failed (early_kread)!` + `[RC] 重建 SpringBoard 失败`，
    //   悬浮球因此永远挂不上 SpringBoard（只在 app 内可见）。
    //   原因：`ds_run()` 最后会 `transfer_krw_to_launchd()` 把 rw_socket 交给 launchd，
    //   交出去之后 `early_kread()`（getsockopt 路径）就全废了 —— 而 vendor 里
    //   `ds_kread32/64`、`kread_length` **全部走 early_kread**，于是所有 RC 读都返回 0。
    //   `recover_krw_primitives()` 是 vendor 自带的恢复入口（从 KRWPrimitive.plist
    //   把 socket port 拿回来重设 rw_socket），必须在 ready 之后立刻调。
    if (_ready) {
        NSUserDefaults *ud2 = [NSUserDefaults standardUserDefaults];
        [ud2 setObject:@(1) forKey:@"jf.last_exploit_ok"];
        [ud2 synchronize];
    }
    if (_ready) {
        // ★ v213.31：起爆成功后**立刻**把 A/B 两扇窗补注册给 SB。
        //   以前这一步只在 hostTick 里做 —— 也就是必须"随便开一个功能"触发了绘制循环
        //   才会注册，所以起爆后球只在 app 内可见。现在起爆一成功就注册，不等任何开关。
        dispatch_async(dispatch_get_global_queue(0, 0), ^{
            // ★ v225.9：等 SB 就绪再发（这个回调正好在起爆刚成功，SB 常常还没好）
            //   「起爆成功（自动跨进程）」这条不再是"发一次就算"，而是"等 SB 就绪后两扇都发"。
            BOOL ok = [[JFESP shared] registerBothWhenSBReady:@"起爆成功（自动跨进程）" timeout:15.0];
            [[JFCore shared] logLine:@"",
                ok ? @"✅ 两扇都挂上（球在桌面/别的 app 上也看得到）"
                   : @"⛔ 15 秒没挂上（球只在 app 内，之后每 5 秒继续试）"];
        });
    }
    jfMarkStage("exploit:ready-checked");
    _kbase = ds_get_kernel_base();
    jfMarkStage("exploit:kbase-read");

    [self logLine:@"", ret, (int)_ready];
    [self logLine:@"",
            _kbase, ds_get_kernel_slide()];

    if (!_ready) {
        [self logLine:@""];
        return NO;
    }

    {
        NSString *boot = jfBootID();   // ★ v163：同上
        if (boot.length) [[NSUserDefaults standardUserDefaults] setObject:boot forKey:@"jf.exploited.bootuuid"];
        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        [d setBool:NO forKey:@"jf.retry.armed"];
        [d synchronize];
    }
    jfMarkStage("exploit:ourproc-begin");
    uint64_t selfProc = ds_get_our_proc();
    [self logLine:@"", selfProc, ds_kread32(_kbase)];
    return YES;
}

#pragma mark - 写原语自检

// 把「我们自己的 proc->p_flag 原值」写回去，再回读。
// 通了 → 写原语没问题，之前失败是目标页只读；
// 不通 → 写原语在起爆完成后就是坏的，得换写入通道。
- (BOOL)writeSelfTest {
    if (!off_proc_p_flag) { [self logLine:@""]; return NO; }
    uint64_t me = ds_get_our_proc();
    if (!ds_isvalid(me)) { [self logLine:@""]; return NO; }
    uint64_t addr = me + off_proc_p_flag;
    @try {
        uint32_t v = ds_kread32(addr);
        // ★ v163：ds_kread 失败是**静默返回 0**。老代码无条件把读到的值写回去 ——
        //   读失败时就是「往我们自己的 proc->p_flag 写 0」，把进程标志位清干净
        //   （控制终端/exec 标志/共享内存标记全没），运气不好当场把自己搞死。
        //   0 / 全 1 都不像真的 p_flag，绝不写回。
        if (v == 0 || v == 0xFFFFFFFFu) {
            [self logLine:@"", addr, v];
            return NO;
        }
        ds_kwrite32(addr, v);                 // 写回原值，不改语义
        uint32_t chk = ds_kread32(addr);
        BOOL ok = (chk == v);
        [self logLine:@"",
                addr, v, chk, ok ? @"✅ 写原语正常" : @"❌ 写原语无效"];
        return ok;
    } @catch (NSException *e) {
        [self logLine:@"", e.reason];
        return NO;
    }
}

#pragma mark - 给目标进程放开代码签名（关键）

// CodeV 是 App Store 版，csFlags = 0x22006301（含 CS_HARD|CS_KILL|CS_REQUIRE_LV）。
// 这种进程一旦执行未签名页（也就是 RemoteCall 的木马代码），内核立刻 SIGKILL 它
// —— 「termination: CODESIGNING / Invalid Page」。
// 所以注入前必须先把它的 csflags 放开。
//
// proc_ro 里 p_csflags 的偏移这个链里没给，我们不猜：
// 用「特征扫描 + 唯一匹配」定位，匹配不到就不写（宁可失败也不乱写内核）。

#define CS_VALID        0x00000001u
#define CS_HARD         0x00000100u
#define CS_KILL         0x00000200u
#define CS_RESTRICT     0x00000800u
#define CS_REQUIRE_LV   0x00002000u
#define CS_GET_TASK_ALLOW 0x00000004u
#define CS_DEBUGGED     0x10000000u

- (uint64_t)patchTargetCodeSigning:(uint64_t)proc {
    if (!proc) return 0;

    const uint32_t kKnown = 0x22006301u;   // CodeV(1.25.0/3465) 的真 csflags
    const uint32_t kNew   = (kKnown & ~(CS_HARD | CS_KILL | CS_RESTRICT | CS_REQUIRE_LV))
                            | CS_DEBUGGED | CS_GET_TASK_ALLOW;

    uint64_t cands[12]; int ncand = 0; NSMutableString *posDesc = [NSMutableString string];

    const int kProcScan = 0x2000;
    static uint8_t pbuf[0x2000];
    memset(pbuf, 0, sizeof(pbuf));
    BOOL procReadOK = NO;
    @try { ds_kread(proc, pbuf, kProcScan); procReadOK = YES; } @catch (NSException *e) { [self logLine:@"", e.reason]; }
    [self logLine:@"", procReadOK ? @"成功" : @"失败", *(uint64_t *)pbuf];
    for (int off = 0; off + 4 <= kProcScan && ncand < 8; off += 4) {
        uint32_t v; memcpy(&v, pbuf + off, 4);
        if (v == kKnown) {
            cands[ncand++] = proc + off;
            [posDesc appendFormat:@" proc+0x%x", off];
        }
    }

    uint64_t ro = 0;
    if (off_proc_p_proc_ro) {
        @try { ro = ds_kread64(proc + off_proc_p_proc_ro); } @catch (NSException *e) { ro = 0; }
    }
    if (ds_isvalid(ro)) {
        const int kRoScan = 0x1000;
        static uint8_t rbuf[0x1000]; memset(rbuf, 0, sizeof(rbuf));
        @try { ds_kread(ro, rbuf, kRoScan); } @catch (NSException *e) { [self logLine:@"", e.reason]; }
        for (int off = 0; off + 4 <= kRoScan && ncand < 12; off += 4) {
            uint32_t v; memcpy(&v, rbuf + off, 4);
            if (v == kKnown) {
                cands[ncand++] = ro + off;
                [posDesc appendFormat:@" ro+0x%x", off];
            }
        }
        [self logLine:@"", ro];
    }

    [self logLine:@"", ncand, ncand ? posDesc : @"(无)"];
    if (!ncand) {
        [self logLine:@"", kKnown];
        return 0;
    }

    // 逐个尝试：kwrite32 → 失败再试 8 字节对齐的 kwrite64；每次写完都回读验证
    for (int i = 0; i < ncand; i++) {
        uint64_t a = cands[i];
        BOOL ok = NO;

        @try {
            ds_kwrite32(a, kNew);
            ok = (ds_kread32(a) == kNew);
        } @catch (NSException *e) {
            ok = NO;
        }

        if (!ok) {
            uint64_t base = a & ~7ULL;
            int shift = (int)((a - base) * 8);
            @try {
                uint64_t cur = ds_kread64(base);
                uint64_t mask = 0xFFFFFFFFULL << shift;
                uint64_t nv = (cur & ~mask) | ((uint64_t)kNew << shift);
                ds_kwrite64(base, nv);
                ok = ((ds_kread32(a)) == kNew);
            } @catch (NSException *e) {
                ok = NO;
            }
            [self logLine:@"",
                    a, ok ? @"成功" : @"仍失败"];
        }

        if (ok) {
            [self logLine:@"", a, kKnown, kNew];
            return a;
        }
        [self logLine:@"", a];
    }

    [self logLine:@""];
    return 0;
}

// 第二把钥匙：直接关掉内核的代码签名强制开关（全局），
// 这样即使 proc_ro->p_csflags 那页写不进去，目标进程也不会再被 Invalid Page 杀。
- (BOOL)patchGlobalCsEnforcement {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *kc = [docs stringByAppendingPathComponent:@"kernelcache"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:kc]) {
        [self logLine:@""];
        return NO;
    }
    if (xpf_start_with_kernel_path(kc.UTF8String) != 0) {
        [self logLine:@""];
        return NO;
    }

    const char *names[] = {
        "kernelSymbol.cs_enforcement_disabled", "cs_enforcement_disabled",
        "kernelSymbol.amfi_get_out_of_my_way",  "amfi_get_out_of_my_way",
    };
    uint64_t found = 0; const char *foundName = NULL;
    for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
        uint64_t a = xpf_item_resolve(names[i]);
        [self logLine:@"", names[i], a];
        if (!found && ds_isvalid(a)) { found = a; foundName = names[i]; }
    }
    xpf_stop();
    if (!found) {
        [self logLine:@""];
        return NO;
    }

    @try {
        // ★ v163：这里原来是**反的**。`cs_enforcement_disabled` / `amfi_get_out_of_my_way`
        //   的语义是「非 0 = 关闭强制校验」。老代码把 0 当"已关闭"、还往里面写 0 ——
        //   等于把强制校验**重新打开**，然后回读 0 报 ✅。真机上要是被调用，就是
        //   "报告关成功了、实际把目标进程送进 Invalid Page 被杀"。
        uint32_t cur = ds_kread32(found);
        [self logLine:@"", foundName, cur];
        if (cur != 0) { [self logLine:@""]; return YES; }
        ds_kwrite32(found, 1);
        uint32_t chk = ds_kread32(found);
        [self logLine:@"", foundName, cur, chk, chk != 0 ? @"✅" : @"❌"];
        return chk != 0;
    } @catch (NSException *e) {
        [self logLine:@"", e.reason];
        return NO;
    }
}

#pragma mark - XPF 结构偏移（现算，不猜）

// 页表读通道要的常量，只有这几类来源：
//   ① kernelStruct.vm_map.pmap            → vm_map 里 pmap 指针的偏移
//   ② kernelSymbol.gPhysBase/gVirtBase/gPhysSize → 内核镜像的物理/虚拟基址（读出来的是**值**）
//   ③ kernelConstant.ARM_TT_L1_INDEX_MASK → 16K 粒度根表索引位宽（SUBPAGE_L1 开关）
//   ④ kernel_base + 0xB81BC0              → SPTM 的 papt 表三元组（本机唯一权威的 PA→VA）
// 这些都是"内核镜像里的符号/常量"，读它们不会缺页，也不会因为偏移算错而读到别处。
// ── xpf 静态值（只解析一次，而且**在起爆之前**解析） ────────────────────
//   xpf 只读 Documents/kernelcache，跟 KRW 无关；把它挪到起爆前，起爆后那个
//   脆弱窗口里就只剩几次"加过 slide 的符号读"。19:00 那次就是在这里踩雷的。
static BOOL     g_xpfLoaded = NO;
static BOOL     g_xpfOK     = NO;
static uint64_t g_x_itk = 0, g_x_pmapO = 0;
static uint64_t g_x_gPhys = 0, g_x_gVirt = 0, g_x_gSize = 0, g_x_ptov = 0, g_x_l1m = 0;

// ★ v163：这把锁保护 g_xpfLoaded 的「锁存」语义。起爆前的 loadXpfStaticValues
//   和起爆后的 stepAttach / installSafeReaderEarly 是从不同线程进来的。
static pthread_mutex_t g_xpfLock = PTHREAD_MUTEX_INITIALIZER;

- (void)loadXpfStaticValues {
    // ★ v163：老写法一进门就 g_xpfLoaded = YES —— 只要这一次失败（kernelcache 还没拷进
    //   Documents、或者 xpf 这一轮打不开），整个进程就**再也不重试**，读通道直接判死，
    //   后面 stepAttach 怎么点都只会打「xpf 没算出 pmap 偏移」。改成只有真解析成功才锁存。
    pthread_mutex_lock(&g_xpfLock);
    if (g_xpfLoaded) { pthread_mutex_unlock(&g_xpfLock); return; }

    // ★ v173：xpf 解析 19MB kernelcache 每次启动都要几秒~十几秒（这就是"比 Filza 慢"的一大块）。
    //   解析结果是**静态地址**（不含 slide），同一台机器同一个系统版本永远一样 → 直接缓存。
    {
        struct utsname u; uname(&u);
        NSString *key = [NSString stringWithFormat:@"jf.xpf.%s.%s", u.version, u.release];
        NSDictionary *c = [[NSUserDefaults standardUserDefaults] dictionaryForKey:key];
        if (c && [c[@"ok"] boolValue] && [c[@"pmap"] unsignedLongLongValue]) {
            g_x_itk   = [c[@"itk"]   unsignedLongLongValue];
            g_x_pmapO = [c[@"pmap"]  unsignedLongLongValue];
            g_x_gPhys = [c[@"gphys"] unsignedLongLongValue];
            g_x_gVirt = [c[@"gvirt"] unsignedLongLongValue];
            g_x_gSize = [c[@"gsize"] unsignedLongLongValue];
            g_x_ptov  = [c[@"ptov"]  unsignedLongLongValue];
            g_x_l1m   = [c[@"l1m"]   unsignedLongLongValue];
            g_xpfOK = YES;
            g_xpfLoaded = YES;
            [self logLine:@"",
                        g_x_pmapO, g_x_gPhys];
            pthread_mutex_unlock(&g_xpfLock);
            return;
        }
    }

    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *kc = docs ? [docs stringByAppendingPathComponent:@"kernelcache"] : nil;
    if (!kc || ![[NSFileManager defaultManager] fileExistsAtPath:kc]) {
        [self logLine:@""];
        pthread_mutex_unlock(&g_xpfLock);
        return;
    }
    if (xpf_start_with_kernel_path(kc.UTF8String) != 0) {
        [self logLine:@""];
        pthread_mutex_unlock(&g_xpfLock);
        return;
    }
    g_x_itk   = xpf_item_resolve("kernelStruct.task.itk_space");
    g_x_pmapO = xpf_item_resolve("kernelStruct.vm_map.pmap");
    g_x_gPhys = xpf_item_resolve("kernelSymbol.gPhysBase");
    g_x_gVirt = xpf_item_resolve("kernelSymbol.gVirtBase");
    g_x_gSize = xpf_item_resolve("kernelSymbol.gPhysSize");
    g_x_ptov  = xpf_item_resolve("kernelSymbol.ptov_table");
    // libxpf 只注册了 ARM_TT_L1_INDEX_MASK（没有 L2/L3 的）
    g_x_l1m   = xpf_item_resolve("kernelConstant.ARM_TT_L1_INDEX_MASK");
    xpf_stop();
    g_xpfOK = (g_x_pmapO != 0);
    if (g_xpfOK) {
        g_xpfLoaded = YES;      // ★ v163：只有解析成功才锁存，失败下次还能重试
        // ★ v173：存下来，下次启动直接用（省掉 19MB kernelcache 解析）
        struct utsname u; uname(&u);
        NSString *key = [NSString stringWithFormat:@"jf.xpf.%s.%s", u.version, u.release];
        [[NSUserDefaults standardUserDefaults] setObject:@{
            @"ok": @YES,
            @"itk": @(g_x_itk), @"pmap": @(g_x_pmapO),
            @"gphys": @(g_x_gPhys), @"gvirt": @(g_x_gVirt),
            @"gsize": @(g_x_gSize), @"ptov": @(g_x_ptov), @"l1m": @(g_x_l1m),
        } forKey:key];
    }
    [self logLine:@"",
            g_x_pmapO, g_x_gPhys, g_x_gVirt, g_x_gSize, g_x_l1m];
    pthread_mutex_unlock(&g_xpfLock);    // ★ v163：和开头的 lock 配对
}

- (void)resolveXpfStructOffsets {
    [self loadXpfStaticValues];
    if (!g_xpfOK) {
        [self logLine:@""];
        return;
    }
    uint64_t itk   = g_x_itk;
    uint64_t pmapO = g_x_pmapO;
    uint64_t gPhys = g_x_gPhys;
    uint64_t gVirt = g_x_gVirt;
    uint64_t gSize = g_x_gSize;
    uint64_t ptov  = g_x_ptov;
    uint64_t l1m   = g_x_l1m;

    [self logLine:@"", pmapO, itk];
    [self logLine:@"",
            gPhys, gVirt, gSize, ptov];
    [self logLine:@"", l1m];

    // ★★ 关键：xpf 从 kernelcache 算出来的是**未加 slide 的静态地址**！
    //    直接拿 0xfffffff007b43540 去读，在这台机器上就是读一块没映射的内核地址
    //    （19:00 那次就是这样：三次 getsockopt failed，随后整个 KRW 原语被拖瘫）。
    //    运行时地址 = 静态地址 + slide，slide = kernel_base - 0xfffffff007004000。
    uint64_t kbase = ds_get_kernel_base();
    uint64_t slide = (kbase > 0xfffffff007004000ULL) ? (kbase - 0xfffffff007004000ULL) : 0;
    [self logLine:@"", slide, kbase];

    // 先验一次 KRW：读 kernel_base 处必须是 Mach-O 头。读不到就什么都别读了
    // （read 失败在 darksword 里是"静默返回 0"，继续读只会把更多没验证的地址塞进内核）。
    if (!kbase) { [self logLine:@""]; return; }
    uint32_t magic = 0;
    @try { magic = ds_kread32(kbase); } @catch (NSException *e) { magic = 0; }
    if (magic != 0xfeedfacf) {
        [self logLine:@"", magic];
        return;
    }

    // 静态 → 运行时：加 slide，并且必须落在内核镜像里 [kbase, kbase+64MB)
    uint64_t gPhysR = gPhys && gPhys >= 0xfffffff007004000ULL ? gPhys + slide : 0;
    uint64_t gVirtR = gVirt && gVirt >= 0xfffffff007004000ULL ? gVirt + slide : 0;
    uint64_t gSizeR = gSize && gSize >= 0xfffffff007004000ULL ? gSize + slide : 0;
    uint64_t kEnd   = kbase + 0x4000000ULL;
    if (gPhysR < kbase || gPhysR >= kEnd) gPhysR = 0;
    if (gVirtR < kbase || gVirtR >= kEnd) gVirtR = 0;
    if (gSizeR < kbase || gSizeR >= kEnd) gSizeR = 0;

    // ★ 以下每个 ds_kread 读的都是**内核镜像里的符号地址 + slide**，必然已映射。
    uint64_t vPhys = 0, vVirt = 0, vSize = 0;
    if (gPhysR) { @try { vPhys = ds_kread64(gPhysR); } @catch (NSException *e) {} }
    if (gVirtR) { @try { vVirt = ds_kread64(gVirtR); } @catch (NSException *e) {} }
    if (gSizeR) { @try { vSize = ds_kread64(gSizeR); } @catch (NSException *e) {} }
    [self logLine:@"",
            gPhysR, (unsigned long long)vPhys, gVirtR, (unsigned long long)vVirt,
            gSizeR, (unsigned long long)vSize];

    // 读完再体检一次：ds_kread 在失败时是"静默返回 0"，所以必须自己回读验证。
    // 如果 kernel_base 处已经不是 Mach-O 头，说明 KRW 原语在这几次读之后已经不可信，
    // 这时候再往下读只会读到 0（甚至读坏内核），直接放弃通道。
    uint32_t magic2 = 0;
    @try { magic2 = ds_kread32(kbase); } @catch (NSException *e) { magic2 = 0; }
    if (magic2 != 0xfeedfacf) {
        [self logLine:@"", magic2];
        return;
    }

    // ptov_table：本机是 SPTM 内核，镜像里根本没有这个数组（xpf 的 finder 是假命中，
    //   会在 __DATA 里指一个不相干的位置）。这里**不使用**：0 表示"没有静态表"，
    //   PA→VA 只走 papt。留着字段只为兼容非 SPTM 机器。
    if (ptov) {
        [self logLine:@"", ptov];
    }

    jfMemSetKernelOffsets((uint32_t)itk, (uint32_t)pmapO);
    // ★ v163：物理窗口三元组的**唯一**来源就是这三个符号值，而 ds_kread 失败是静默 0。
    //   本机 SPTM 上没有 ptov_table，全靠这三元组，所以两个调用点（起爆前那次、
    //   「挂游戏」那次）里只要后一次读挂了，老代码就 jfMemSetPhysWindow(0,0,0) 把
    //   前一次拿到的好配置覆盖成 0 —— 读通道明明刚修好，却在挂游戏这一步又"没配置"，
    //   而且日志只说缺物理窗口，看不出是被自己覆盖的。
    //   三个全 0 = 这次什么都没读到（真没有这组符号时，上一次也是 0，不写没区别）→ 保留。
    if (!vPhys && !vVirt && !vSize) {
        [self logLine:@""];
    } else {
        jfMemSetPhysWindow(vPhys, vVirt, vSize, 0);
    }

    // ── PA→VA 表（本机 SPTM 内核里唯一权威的一条） ─────────────────────
    //   iOS 18.1.1 / XNU 11215.42.1 / A18：内核没有 ptov_table[]，
    //   phystokv() = sptm_phystokv() 就是查这张 papt 表（24 字节/项，len 单位 16K 页）。
    //   三元组在 kbase + 0xB81BC0：{u8 ready, u64 count_va, u64 table_va}。
    //   darksword 的 kernel_base = MH_FILESET 头 = 0xfffffff007004000 + slide。
    if (kbase) {
        jfMemSetPaptMeta(kbase + 0xB81BC0);
        [self logLine:@"",
                kbase + 0xB81BC0, kbase];
    } else {
        [self logLine:@""];
    }
    // 16K 粒度几何：L1 位宽可能因 __ARM64_PMAP_SUBPAGE_L1__ 而变（0x7ff… 或 0x700…），
    // 所以 L1 mask 用 xpf 现场算出来的；L2/L3 是固定的。
    jfMemSetPageGeometry(l1m ? l1m : 0x00007ff000000000ULL,
                         0x0000000ffe000000ULL,
                         0x0000000001ffc000ULL,
                         36, 25, 14);
    [self logLine:@"",
            l1m ? l1m : 0x00007ff000000000ULL];
}

#pragma mark - 起爆期预装安全读（给 launchd 持久化用）

// darksword.m 在 `transfer_krw_to_launchd()` 之前会调这个（weak 符号）。
// 目的只有一个：让 RemoteCall(launchd) 的**读**走页表翻译，
// 而不是每读一页就用 vmmapremotepage 去改 launchd 的 vm_map_entry。
// ★ v222.6：**KRW 活性检测**。
//   jf_run 16 的症状：起爆打印了 `kernel r/w is ready!`、`our_task=0x…`，
//   但紧接着页表读通道的 `vm_map=0x0 pmap=0x0` —— 说明读 `task->vm_map` 拿到 0。
//   这时必须分清两种情况，处理方式完全相反：
//     · KRW 还活着（能读 kernel_base 的 mach magic）→ 是"task/vm_map 那几跳没取到"→ 重试有效
//     · KRW 已死（连 magic 都读不到）→ 必须重启手机重新起爆，重试再多次也没用
- (BOOL)krwAlive {
    // ds_kread 是 void（设备构建里内部 @try/@catch）；读失败时 buffer 保持初值。
    uint64_t kb = _kbase;
    if (!kb) return NO;
    uint32_t magic = 0;
    ds_kread(kb, &magic, 4);
    return (magic == 0xfeedfacf);
}

// 带重试地建立页表读通道（最多 n 次，间隔递增）。
// 说明：预装阶段处在 ds_run() 内部，不能睡太久（会拖慢收尾），所以间隔用 60/120/240ms。
- (BOOL)memInitRetry:(int)n {
    for (int i = 0; i < n; i++) {
        if (jfMemInit()) {
            if (i > 0) [self logLine:@"", i + 1];
            return YES;
        }
        if (![self krwAlive]) {
            [self logLine:@""
                        @"→ 重试没用，必须**重启手机**再从头起爆一次"];
            return NO;
        }
        [self logLine:@"",
                    i + 1, [NSString stringWithUTF8String:jfMemLastDiag()]];
        [self logLine:@"", jfMemStatusStr()];
        usleep((useconds_t)((i == 0 ? 60000 : (i == 1 ? 120000 : 240000))));
    }
    return NO;
}

- (BOOL)installSafeReaderEarly {
    // ★ v139：这一段是 ds_run() 内部回调进来的（就在 transfer_krw_to_launchd 之前），
    //   也就是"内核读写要托管给 launchd"这最脆的一步。以前只知道死在这里，
    //   现在每一步都落一个 stage 标，重启后一眼看出是哪一小步炸的。
    jfMarkStage("post:enter");
    [self logLine:@""];
    [self resolveXpfStructOffsets];
    jfMarkStage("post:xpf-done");
    if (![self memInitRetry:3]) {
        [self logLine:@"", jfMemStatusStr()];
        {
            NSString *rep = [NSString stringWithUTF8String:jfMemReport()];
            if (rep) for (NSString *ln in [rep componentsSeparatedByString:@"\n"]) {
                if (ln.length) [self logLine:@"", ln];
            }
        }
        return NO;
    }
    jfMarkStage("post:pt-init-done");
    uint64_t t  = ds_get_our_task();
    uint64_t vm = t ? task_get_vm_map(t) : 0;
    // ★ v223.1：**拿不到自己的 vm_map 不算失败**。
    //   jf_run 16/18 都栽在 `vm_map=0x0 pmap=0x0`：预装时 `ds_get_our_task()` 还没就绪，
    //   于是整条读通道被判定失败、`safe-reader preinstall: failed`，然后挂游戏时也起不来。
    //   但页表翻译本来就要用**目标进程的 vm_map**，我们自己的只是个"自检靶子"。
    //   所以这里跳过自检、保留通道，等 attach 时用 CodeV 的 vm_map + 主镜像 magic 验。
    if (!vm) {
        [self logLine:@""
                    @"留到「挂游戏」时用目标进程的 vm_map 验（不影响起爆）"];
        [RemoteCall setSafeReader:jfSafeReadForVM];
        jfMarkStage("post:savereader-done-skipselftest");
        return YES;
    }
    if (!jfMemSelfTest(vm)) {
        [self logLine:@"", jfMemStatusStr()];
        {
            NSString *rep = [NSString stringWithUTF8String:jfMemReport()];
            if (rep) for (NSString *ln in [rep componentsSeparatedByString:@"\n"]) {
                if (ln.length) [self logLine:@"", ln];
            }
        }
        return NO;
    }
    jfMarkStage("post:pt-selftest-done");
    [RemoteCall setSafeReader:jfSafeReadForVM];
    jfMarkStage("post:savereader-done");
    [self logLine:@""];
    [self logLine:@"", jfMemStatusStr()];
    [self logLine:@""];
    jfMarkStage("post:return-to-dsrun");
    return YES;
}

// 给 darksword.m 的 weak 符号兜底（C 链接名）
bool jf_early_install_safe_reader(void) {
    @autoreleasepool {
        return (bool)[[JFCore shared] installSafeReaderEarly];
    }
}

#pragma mark - 3. 挂 CodeV

- (BOOL)stepAttach {
    [self logLine:@""];
    if (!_ready) { [self logLine:@""]; return NO; }

    // ★ v244：**每次挂载都重建页表通道**。同一次提权下第二次进游戏时，
    //   g_inited 还是 true，jfMemInit 会直接返回旧的 ready → 目标 vm_map/页表状态
    //   可能还指着上一局；清掉再初始化才能正确读到新进程。
    jfMemReset();

    NSString *nmX = nil;
    uint64_t proc = [self findGameProcLoose:&nmX];
    if (!proc) {
        [self logLine:@""];
        return NO;
    }
    _codevPid = off_proc_p_pid ? (int)ds_kread32(proc + off_proc_p_pid) : 0;
    uint64_t task = proc_task(proc);
    if (!ds_isvalid(task)) { [self logLine:@""]; return NO; }

    jfMarkStage("attach:vm_map");
    g_vmMap = task_get_vm_map(task);
    if (!ds_isvalid(g_vmMap)) { [self logLine:@""]; return NO; }

    [self logLine:@"", proc, task, g_vmMap];
    [self logLine:@""];

    // ── 读通道 v131：页表翻译（详见 JFPT.h 顶部注释） ──────────────────
    //   每读一页：vm_map→pmap→根表→L1→L2→L3→PA→物理窗口→ds_kread
    //   没有一处「算出来但没验证」的地址；下标全部夹在表大小内。
    jfMarkStage("attach:pt-init");
    [self logLine:@""];
    [self logLine:@""];
    [self resolveXpfStructOffsets];

    [self logLine:@""];
    if (![self memInitRetry:4]) {
        [self logLine:@"", jfMemStatusStr()];
        NSString *rep = [NSString stringWithUTF8String:jfMemReport()];
        if (rep) for (NSString *ln in [rep componentsSeparatedByString:@"\n"]) {
            if (ln.length) [self logLine:@"", ln];
        }
        [self logLine:@""];
        return NO;
    }
    [self logLine:@"", jfMemStatusStr()];

    // 自检：用**我们自己的 vm_map** 走完整条链，把本进程里一段已知字符串读回来比对。
    // 这一步过了 == pmap 偏移 / tte 位置 / 16K 页表几何 / 物理窗口 全部正确。
    jfMarkStage("attach:pt-selftest");
    [self logLine:@""];
    uint64_t ourTask = ds_get_our_task();
    uint64_t ourVM   = ourTask ? task_get_vm_map(ourTask) : 0;
    [self logLine:@"", ourTask, ourVM];
    BOOL st = NO;
    if (ourVM) {
        st = jfMemSelfTest(ourVM);
    } else {
        // ★ v223.1：拿不到自己的 vm_map → 用**目标进程的 vm_map** 读主镜像 magic 自检。
        //   这在语义上更直接：我们要验证的本来就是"能不能读 CodeV"。
        uint32_t magic = 0xFEEDFACFu;
        st = jfMemSelfTestAt(g_vmMap, _mainBase, &magic, 4);
        [self logLine:@"",
                    st ? @"✅" : @"❌"];
    }
    [self logLine:@"", st ? @"✅ 页表链校验通过" : @"❌ 页表链校验失败"];
    if (!st) {
        NSString *rep = [NSString stringWithUTF8String:jfMemReport()];
        if (rep) for (NSString *ln in [rep componentsSeparatedByString:@"\n"]) {
            if (ln.length) [self logLine:@"", ln];
        }
        return NO;
    }

    // 目标：CodeV 的 vm_map（上面已经从 task_get_vm_map 拿到、并 ds_isvalid 过）
    jfMarkStage("attach:pt-target");
    [self logLine:@"", g_vmMap];
    // ★ v163：这里也要拿读锁 —— 用户可以在后台猎手还跑着的时候再点一次「挂游戏」，
    //   不上锁就是"别人读到一半目标被换走"。
    pthread_mutex_lock(&g_rdLock);
    BOOL pinOK = jfMemSetTargetVM(g_vmMap) ? YES : NO;
    pthread_mutex_unlock(&g_rdLock);
    if (!pinOK) {
        [self logLine:@"", jfMemStatusStr()];
        return NO;
    }
    [RemoteCall setSafeReader:jfSafeReadForVM];
    [self logLine:@""];

    // ★ v155：撤回 v153 那步自动建 CodeV 远程通道。
    //   实测：一建就游戏进程消失（RemoteCall 会在游戏里新建线程 + 挂异常端口，
    //   ACE/游戏自己都会把它当成注入）。ESP 走的是页表读，本来就不需要它。
    //   触摸注入改走 SpringBoard 的 HID 那条路（见 JFTouch 的 SB 后端）。
    [self logLine:@""];
    [self logLine:@"", jfMemStatusStr()];

    [self writeSelfTest];

    // ★ v247：**主镜像基址是按 pid 变的**（ASLR slide 每局不同）。
    //   重挂后不清 _mainBase，世界猎手会以为"基址还在"，一直拿上一局的 base 读新进程
    //   → 槽里读出来全是 0/垃圾（jf_run 2 的 0xBF800000BF800000 就是这样），
    //   于是"挂上了、但一个框不画"。清掉让 findMainImage 按新 vm_map 重扫。
    _mainBase = 0;
    _moduleBase = 0;
    g_mainSlide = 0;

    _attached = YES;
    // ★ v222.8：挂上游戏 → 立刻把跨进程球/画布注册一次（用户要的"打开游戏再自动挂上"）
    {
        // ★ v225.9：改成异步 + 等 SB 就绪（挂游戏这条路径上 SB 一般已好，3 秒足够）
        [[JFESP shared] kickRegisterWhenSBReady:@"挂上游戏" timeout:3.0];
        [self logLine:@""];
    }
    jfMarkStage("attach:done");
    return YES;
}

#pragma mark - 4. 定位主镜像 + GWorld

- (uint64_t)remoteSlideOfImage:(uint64_t)idx {
    void *fn = dlsym(RTLD_DEFAULT, "_dyld_get_image_vmaddr_slide");
    if (!fn) return 0;
    uint64_t args[1] = { idx };
    return [g_rc doRemoteCallStableWithTimeout:5
                                  functionName:"_dyld_get_image_vmaddr_slide"
                               functionPointer:fn args:args argCount:1];
}

- (uint64_t)remoteImageHeader:(uint64_t)idx {
    void *fn = dlsym(RTLD_DEFAULT, "_dyld_get_image_header");
    if (!fn) return 0;
    uint64_t args[1] = { idx };
    return [g_rc doRemoteCallStableWithTimeout:5
                                  functionName:"_dyld_get_image_header"
                               functionPointer:fn args:args argCount:1];
}

// ★ v215.1：主镜像 base 按 **pid** 缓存。
//   直装那边 base 是 dladdr 直接给的（进程内的东西），我们只能扫 vm_map 找 MH_EXECUTE。
//   同一个 pid 的 base 是常量 —— 存下来，下次 1 次读就能验，不用再扫 164 个区。

- (void)findMainImage {
    if (!g_vmMap) { [self logLine:@""]; return; }

    __block uint64_t found = 0;
    __block int scanned = 0, seen = 0, rdFail = 0;
    // ★ v214.3：读通道刚装好那头一两百毫秒里，头几次翻译会失败 ——
    //   老版一扫失败就返回"扫了 0 个区"，白等一轮。现在同一轮里重试 3 次（每次隔 200ms），
    //   并把"遍历到几个区 / 读失败几个"分开记，一眼能看出是遍历空还是翻译失败。
    // ★ v215.0：重试 3 次（0.4 秒）→ **最多 5 秒、每 100ms 一次**。
    //   jf_run 12/14 的日志：`遍历 164 个区 · 读懂 0 · 读失败 164` —— 建通道那一刻
    //   CodeV 的页表翻译还没生效，读什么都失败；3 次以内大概率还没好。
    //   这里等到"真读出东西"为止（读到任何一页就说明翻译通了），最多 5 秒。
    for (int attempt = 0; attempt < 50 && !found; attempt++) {
        if (attempt) usleep(100 * 1000);
        scanned = 0; seen = 0; rdFail = 0;
        jfMarkStage("scan:iterate");
        vmmapiterateentries(g_vmMap, ^(uint64_t st, uint64_t en, uint64_t entry, BOOL *stop) {
            if (en <= st || (en - st) < 0x1000) return;
            seen++;
            struct mach_header_64 mh = {0};
            if (!jfReadMem(st, &mh, sizeof(mh))) { rdFail++; return; }
            scanned++;
            if (mh.magic == MH_MAGIC_64 && mh.filetype == MH_EXECUTE) {
                found = st;
                *stop = YES;
            }
        });
    }
    if (!found) {
        [self logLine:@"",
                seen, scanned, rdFail];
        [self logLine:@"", jfMemStatusStr()];
        [self logLine:@""];
        return;
    }

    _mainBase = found;
    struct mach_header_64 mh = {0};
    // ★ v163：这里以前不判返回值。重读头失败时 mh 还是全 0 → sizeofcmds=0 →
    //   g_mainSlide 静默留在 0，后面 jf_segment_range 用 slide=0 算出来的段地址全是
    //   静态地址（读不到）→「扫完 0 MB / 一个候选都没有」，日志还显示"主镜像 base=0x...".
    //   读失败就是没定位上：清掉 _mainBase，让猎手线程下一轮重试。
    if (!jfReadMem(_mainBase, &mh, sizeof(mh)) ||
        mh.magic != MH_MAGIC_64 || mh.filetype != MH_EXECUTE) {
        [self logLine:@"",
                _mainBase, mh.magic];
        [self logLine:@"", jfMemStatusStr()];
        _mainBase = 0;
        return;
    }

    g_mainSlide = 0;
    uint32_t lcLen = mh.sizeofcmds;
    if (lcLen && lcLen < (8u << 20)) {
        NSMutableData *lc = [NSMutableData dataWithLength:lcLen];
        if (jfReadMem(_mainBase + sizeof(mh), lc.mutableBytes, lcLen)) {
            uint8_t *q = (uint8_t *)lc.bytes, *e = q + lcLen;
            for (uint32_t k = 0; k < mh.ncmds && q + 8 <= e; k++) {
                struct load_command *c = (struct load_command *)q;
                if (c->cmdsize < 8 || q + c->cmdsize > e) break;
                if (c->cmd == LC_SEGMENT_64) {
                    struct segment_command_64 *seg = (struct segment_command_64 *)c;
                    if (strncmp(seg->segname, "__TEXT", 16) == 0) {
                        g_mainSlide = _mainBase - seg->vmaddr;
                        break;
                    }
                }
                q += c->cmdsize;
            }
        }
    }
    [self logLine:@"",
            _mainBase, g_mainSlide];
    [self logLine:@"", jfMemStatusStr()];
    [self logLine:@"",
            mh.magic, mh.filetype, mh.ncmds, mh.sizeofcmds];

    // 逐段 dump：读通道对 file-backed 页和 anonymous 页表现可能不同，这里一次看清
    if (lcLen && lcLen < (8u << 20)) {
        NSMutableData *lc2 = [NSMutableData dataWithLength:lcLen];
        if (jfReadMem(_mainBase + sizeof(mh), lc2.mutableBytes, lcLen)) {
            uint8_t *q = (uint8_t *)lc2.bytes, *e = q + lcLen;
            int shown = 0;
            for (uint32_t k = 0; k < mh.ncmds && q + 8 <= e && shown < 8; k++) {
                struct load_command *c = (struct load_command *)q;
                if (c->cmdsize < 8 || q + c->cmdsize > e) break;
                if (c->cmd == LC_SEGMENT_64) {
                    struct segment_command_64 *seg = (struct segment_command_64 *)c;
                    [self logLine:@"",
                            seg->segname, seg->vmaddr, seg->vmsize / 1048576.0,
                            seg->initprot, seg->maxprot];
                    shown++;
                }
                q += c->cmdsize;
            }
            if (!shown) [self logLine:@""];
        } else {
            [self logLine:@""];
        }
    }
}

// 顺手从 UIApplication 链取 AppViewController->Module（跟 04_文档 的 kVtblModule 对得上）
- (void)probeModuleBase {
    uint64_t clsApp = remote_getClass(g_rc, "UIApplication");
    if (!clsApp) return;
    uint64_t app = remote_msg(g_rc, clsApp, remote_sel(g_rc, "sharedApplication"), 0, 0, 0, 0);
    if (!app) return;

    uint64_t win = remote_msg(g_rc, app, remote_sel(g_rc, "keyWindow"), 0, 0, 0, 0);
    if (!win) {
        uint64_t wins = remote_msg(g_rc, app, remote_sel(g_rc, "windows"), 0, 0, 0, 0);
        if (wins) win = remote_msg(g_rc, wins, remote_sel(g_rc, "firstObject"), 0, 0, 0, 0);
    }
    if (!win) { [self logLine:@""]; return; }

    uint64_t vc = remote_msg(g_rc, win, remote_sel(g_rc, "rootViewController"), 0, 0, 0, 0);
    [self logLine:@"", vc];
    if (!jf_plausible(vc)) return;

    uint64_t module = jf_rd64(vc + 0x08);   // AppViewController->Module
    [self logLine:@"", module];
    if (jf_execptr(module)) _moduleBase = module;
}

// 诊断：说清楚到底断在链的哪一级。这是区分「偏移错」和「场景不对」的关键。
// v132：判据交给 JFWorld（相机链 + 玩家数组成型），不再只看 +0x1C0 是不是非 0。
- (NSString *)diagnoseUWorld:(uint64_t)u {
    jfWorldHook();
    if (!jf_plausible(u)) return @"候选指针不可信";
    JFWorldDiag d;
    jfWorldScore(u, &d);
    g_gsOff = jfwObjOff;
    // ★ v213.37：抄 Core-SET 的"假世界闸门"——`num <= 0 || num > 256` 直接判假。
    //   jf_run 5.log 里那个 world=0x134372480 的 GameState Num=148518516 就是假的，
    //   我们以前还把它判成"正常"并采用，结果相机永远读不出来、丢世界、找不回来。
    if (d.arrOK && d.num > 256) {
        [self logLine:@"", d.num];
        return NO;
    }
    if (d.camOK && d.arrOK)
        return [NSString stringWithFormat:@"OK 相机FOV=%.1f Num=%u 元素像=%d 分=%d",
                d.fov, d.num, d.entriesOK, d.score];
    if (d.camOK)
        return [NSString stringWithFormat:@"相机OK(FOV=%.1f) 但 world+0x%X 不像玩家数组（Num=%u 元素像=%d）",
                d.fov, jfwObjOff, d.num, d.entriesOK];
    if (d.arrOK)
        return [NSString stringWithFormat:@"数组成型 Num=%u 元素像=%d，但相机链不通（世界可能被拆了）",
                d.num, d.entriesOK];
    return [NSString stringWithFormat:@"两套指纹都没过：world+0x%X=0x%llX world+0x220=0x%llX vtable=0x%llX",
            jfwObjOff,
            (unsigned long long)jf_rd64(u + jfwObjOff),
            (unsigned long long)jf_rd64(u + 0x220),
            (unsigned long long)jf_rd64(u)];
}

// 链验证：相机链通过，或者玩家数组成型且至少一个元素像 PlayerState 就算真世界。
// ★ v213.7：真世界闸门（v257 的 worldHasLiveActor 严格版）。
//   17:xx/22:xx 的日志里，探槽/扫描会给出 world=0x131940920、obj=0x300000002750、
//   PlayerArray Num=0 的假世界，然后被 autoFinish 记住，整场都用它（相机永远读不出来）。
//   判据只做减法：obj 必须是有效指针、数组 Num 在 1..256、至少一条有效角色坐标非零。
- (BOOL)worldIsReal:(uint64_t)u {
    if (!jf_plausible(u)) return NO;
    JFWorldDiag d;
    memset(&d, 0, sizeof(d));
    if (!jfWorldDiagCopy(u, &d)) jfWorldScore(u, &d);
    d.world = u;
    if (!jf_plausible(d.obj)) return NO;
    if (!d.arrOK) return NO;
    if (d.num == 0 || d.num > 256) return NO;
    JFPlayerData tmp[32];
    memset(tmp, 0, sizeof(tmp));
    int n = jfWorldPlayers(&d, tmp, 32);
    if (n <= 0) return NO;
    int live = 0;
    for (int i = 0; i < n; i++) {
        if (!tmp[i].valid) continue;
        live++;
        if (fabsf(tmp[i].pos[0]) > 1.0f || fabsf(tmp[i].pos[1]) > 1.0f ||
            fabsf(tmp[i].pos[2]) > 1.0f) return YES;
    }
    static CFAbsoluteTime g_lastWhy = 0;
    CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
    if (t - g_lastWhy >= 2.0) {
        g_lastWhy = t;
        [self logLine:@"",
                (unsigned long long)u, (unsigned long long)d.obj, d.num, live];
    }
    return NO;
}

- (BOOL)validateUWorld:(uint64_t)u {
    jfWorldHook();
    if (!jf_plausible(u)) return NO;
    // 每次验收都用**锁定布局**重来（0x1C0/0x2E0/0x2E8 是反射表实证值）
    if (_layObj) { jfwObjOff = _layObj; jfwDataOff = _layData; jfwNumOff = _layNum; }
    else         { jfwObjOff = 0x1C0;     jfwDataOff = 0x2E0;   jfwNumOff = 0x2E8; }

    // ★ v217.6：验收标准改成**和直装 GetCamera() 一模一样**：
    //   ① 精确相机链能读出 POV（fov 落在 10..180）→ 这就是 UWorld，直接采用；
    //   ② 相机还没成型（大厅/换图那一瞬）就退一步：GameState→PlayerArray 的
    //      Num 在 1..64 且至少一条能读出角色坐标 → 也算真世界（等相机下一帧再说）。
    //   以前这里是 `if (YES) { return NO; }` —— 一个字面量把整条槽位快路径废掉，
    //   世界只能靠后台扫 24MB 内存去找，这就是"获取慢 + 老抓假世界"的根。
    float fov = 0;
    if (jfWorldCameraTrace(u, NULL, NULL, &fov)) {
        JFWorldDiag d;
        jfWorldScore(u, &d);
        g_gsOff = jfwObjOff;
        return YES;
    }

    JFWorldDiag d;
    memset(&d, 0, sizeof(d));
    jfWorldScore(u, &d);
    g_gsOff = jfwObjOff;
    // ★ v251：**相机没通时，Num=1 的世界不再采用**（那是大厅/半加载世界，
    //   采用后 camera 永远不通、猎手停掉，就是"第三次重进啥都不画"）。
    //   真对局的数组 ≥2；只有自己一人的训练场等相机通了会走上面的相机分支。
    if (d.arrOK && d.num >= 2 && d.num <= 64 && d.entriesOK > 0) {
        JFPlayerData tmp[16];
        memset(tmp, 0, sizeof(tmp));
        int n = jfWorldPlayers(&d, tmp, 16);
        for (int i = 0; i < n; i++) {
            if (!tmp[i].valid) continue;
            if (fabsf(tmp[i].pos[0]) > 1.0f || fabsf(tmp[i].pos[1]) > 1.0f ||
                fabsf(tmp[i].pos[2]) > 1.0f) return YES;
        }
    }
    return NO;
}

// ★ v213.23：**采用世界的唯一硬标准 = 相机真的读得出来**。
//   直装版 GetCamera() 的验收就是这一条（c.ok = fov ∈ (10,180)）。
//   我们以前用 jfWorldScore 的 arrOK 当硬指纹，那玩意会被"某个偏移上刚好有个 5 元素的数组"
//   骗过去 —— log 7 里那个 0x1211D6400 就是这么进来的。
- (BOOL)worldCameraAlive:(uint64_t)u {
    if (!jf_plausible(u)) return NO;
    float fov = 0;
    if (jfWorldCameraOK(u, &fov)) return YES;      // 标准链：world+0x220 → PC → CameraHost → POV
    // 老链断了再给一次 POV 形状自标定的机会（jfWorldCamera 内部有，5 秒一次）
    float loc[3] = {0}, rot[3] = {0}, f2 = 90;
    if (jfWorldCamera(u, loc, rot, &f2)) return YES;
    return NO;
}

// ★ 快路径：直接读已知 GWorld 全局槽。命中就是毫秒级。
- (uint64_t)probeKnownSlots { return [self probeKnownSlotsVerbose:YES twoHop:YES]; }

// verbose=NO：不打逐槽日志、不打 dump（后台自动找世界用）
// twoHop=NO  ：跳过"槽对象 +0x3000 二跳探槽"（那个要读 1500 次，别每 1.5 秒跑一次）
// ★ v163：这个函数的注释写着「本函数自己的 logLine 也按 verbose 输出」，但代码里
//   一次都没判 verbose —— 后台猎手每 1.5 秒探一次槽，这十行日志就每 1.5 秒灌一次：
//   UI 那边的 UILabel.text 整段重排 + 每行一次 F_FULLFSYNC 落盘。ESP 正开着的时候
//   这就是实打实的掉帧/卡顿来源，跟渲染无关。
- (void)slotLogVerbose:(BOOL)verbose fmt:(NSString *)fmt, ... {
    if (!verbose || !fmt) return;
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    [self logLine:@"", s];
}

- (uint64_t)probeKnownSlotsVerbose:(BOOL)verbose twoHop:(BOOL)twoHop {
    jfWorldHook();
    if (!_mainBase) return 0;
    // ★ v213.7：真世界闸门不通过时，把布局偏移回滚，别让假世界污染后面的探槽
    uint32_t saveObj = jfwObjOff, saveD = jfwDataOff, saveN = jfwNumOff;
    // ★ v213.30：布局锁死。这份 build 的实证只有 world+0x1C0 / +0x2E0 / +0x2E8 一套。
    //   指纹解出的 objOff 和"自标定"在读通道抖动时会给出错误布局
    //   （log 里 +0x3A0/+0xA0 就是这么来的 —— 读出来 8 个玩家坐标全是 0、hp 全 0，
    //    框自然陷地/乱飞）。宁可这一轮找不到世界，也不拿错布局画。
    jfwObjOff = 0x1C0; jfwDataOff = 0x2E0; jfwNumOff = 0x2E8;
    _layObj = 0x1C0; _layData = 0x2E0; _layNum = 0x2E8;
    const BOOL kLayoutPinned = YES;
    jfWorldSetImageRange(_mainBase, 0xA840000);    // CodeV 1.25.0 整份镜像 vmsize（日志里标"镜像/堆"用）
    // vtable 段 = __DATA.__const（静态 0x10893CA80..0x1097EABAF）。UObject 头校验要用：
    // 真 UObject 的 vt 和 ClassPrivate 必须落在这里面 —— 这条判据跟游戏版本无关。
    // ★ v230.37：**vtable 范围放宽**。原来只认 [base+0x893CA80, +0xEB0000)，
    //   而 jf_run 21 里真世界的 vtable 是 0x10E239790（RVA 0xE239790）—— 正好落在范围外，
    //   于是"槽里就是真 UObject"这条判据永远失败，程序退到"把 cell 当 world"的坏兜底上。
    //   现在覆盖 0x8000000~0x11000000（__DATA_CONST + 周边），仍然排除堆地址。
    jfWorldSetVtableRange(_mainBase + 0x893CA80ULL, 0xEB0000ULL);

    // 静默模式：把 JFWorld 的逐槽日志吞掉；本函数自己的 logLine 也按 verbose 输出
    BOOL oldMute = g_jfwMute;
    if (!verbose) g_jfwMute = YES;

    // 0) 指纹：读游戏主程序里那个 GWorld 访问点（静态 +0x49C4850）的 12 字节。
    //    这一步不只是"校验 build"，它**直接从指令里解出槽地址和 world 字段偏移**
    //    （ADRP + LDR 解码），所以版本一变，槽和偏移跟着变 —— 不再硬编码。
    uint32_t fpObjOff = 0;
    uint64_t fpSlot = jfWorldSlotFromFingerprint(_mainBase, &fpObjOff);
    if (fpSlot) {
        _slotOff = (uint32_t)(fpSlot - _mainBase);      // ★ v213.22：留着自己每帧读
        // ★ v230.24：**把"这个槽真的能取出世界"记到磁盘**。
        //   用户问的核心问题："全部停止之后，下次重新开游戏，怎么精确捕捉世界/相机？"
        //   答案：UWorld 指针每次都变，但**保存它的全局槽的模块内偏移不变**。
        //   所以把验证通过的槽偏移记下来，下次游戏一开，读这一次 8 字节就有世界，
        //   不用枚举、不用扫堆、不用等后台猎手。
        {
            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
            [ud setObject:@(_slotOff) forKey:@"jf.gworld.slot"];
            [ud synchronize];
        }
        [self slotLogVerbose:verbose fmt:@"    主程序指纹 ✅ 与本地 1.25.0/3465 一致；槽=0x%llX（+0x%llX）world字段=+0x%X（锁死用 +0x1C0）",
                (unsigned long long)fpSlot, (unsigned long long)(fpSlot - _mainBase), fpObjOff];
        if (fpObjOff != 0x1C0) {
            [self slotLogVerbose:verbose fmt:@"    ⚠️ 指纹解出的 world 字段 +0x%X 与实证不符 → 不采用，继续用 +0x1C0", fpObjOff];
        }
        g_gsOff = jfwObjOff;
    } else {
        [self slotLogVerbose:verbose fmt:@"    ⚠️ 指纹解不出槽（读通道抖了一下 / 不是这份 build）→ 退回硬编码槽表"];
    }
    // ★ v213.25：无论指纹成不成，_slotOff 都必须有一个"已知真值"，否则每帧现读槽整条失效。
    if (!_slotOff) {
        _slotOff = (uint32_t)kUWorldSlotHints[0];
        if (!_layObj) { _layObj = 0x1C0; _layData = 0x2E0; _layNum = 0x2E8; }
    }

    // 1) 槽表：★ v217.6 —— **直装验证过的 hint 排前面**，指纹给的槽放最后。
    //    jf_run 14 的指纹解出 0x9ECD5F0（FGlobalTabmanager，恒 0），它排第一时
    //    每一轮探槽都先在一个空槽上浪费一次、还会把它记成 _slotOff。
    uint64_t slots[12];
    int n = 0;
    for (size_t k = 0; k < JFW_SLOT_COUNT && n < 11; k++) slots[n++] = kUWorldSlotHints[k];
    if (fpSlot && fpSlot > _mainBase) {
        uint32_t rel = (uint32_t)(fpSlot - _mainBase);
        BOOL dup = NO;
        for (int i = 0; i < n; i++) if (slots[i] == rel) { dup = YES; break; }
        if (!dup) slots[n++] = rel;
    }

    JFWorldDiag d;
    uint64_t w = jfWorldFromSlots(_mainBase, slots, n, &d);
    g_gsOff = jfwObjOff;

    // ★ v226.9：槽值**可能是 cell**（`*(u64*)cell == UWorld`，IDA 0x10743b280）。
    //   下面第 2/3 步都是"拿槽值当对象用"，所以先归一化一次；归一不了才退回原值。
    uint64_t slotObj = d.slotValue;
    {
        uint64_t sw = 0; const char *sl = "?";
        if (jfWorldResolveCandidate(d.slotValue, &sw, &sl)) slotObj = sw;
    }

    // 2) 槽值通过不了指纹，但"指针形态"是真的对象 → 在这个对象身上自标定 world 字段偏移再打一次
    //    （临时采用 → 重新打分 → 不达标就回滚，和 validateUWorld 同一套规矩）
    if (!kLayoutPinned && !w && jf_plausible(slotObj)) {
        [self slotLogVerbose:verbose fmt:@"    槽值 0x%llX（→对象 0x%llX）没通过指纹 → 在它自己身上自标定 world 字段偏移…",
                (unsigned long long)d.slotValue, (unsigned long long)slotObj];
        uint32_t oO = jfwObjOff, oD = jfwDataOff, oN = jfwNumOff;
        JFWorldDiag cal;
        if (jfWorldCalibrateObjOff(slotObj, &cal) >= 0) {
            jfWorldAdopt(&cal);
            JFWorldDiag s2;
            jfWorldScore(slotObj, &s2);
            if (s2.camOK || (s2.arrOK && s2.entriesOK > 0) || (s2.localOK && s2.pawnAlive)) {
                w = slotObj; d = s2;
            } else {
                jfwObjOff = oO; jfwDataOff = oD; jfwNumOff = oN;
            }
        }
    }

    // 3) 还没找到：看"二跳"——世界可能挂在槽对象的某个成员上（+0x1B8/+0x1D8... 随便哪个）
    if (!kLayoutPinned && twoHop && !w && jf_plausible(slotObj)) {
        JFWorldDiag child;
        uint32_t childOff = 0;
        int cs = jfWorldBestChild(slotObj, 0x3000, &child, &childOff);
        if (cs >= 45 && (child.camOK || (child.arrOK && child.entriesOK > 0))) {
            jfWorldAdopt(&child);
            w = child.world;
            d = child;
            [self slotLogVerbose:verbose fmt:@"    ★ 二跳命中：槽对象+0x%X → 0x%llX 分=%d",
                    childOff, (unsigned long long)w, cs];
        } else if (cs > 0) {
            [self slotLogVerbose:verbose fmt:@"    二跳最高分：槽对象+0x%X → 0x%llX 分=%d（<45 不采用）",
                    childOff, (unsigned long long)child.world, cs];
        } else {
            [self slotLogVerbose:verbose fmt:@"    二跳：槽对象前 0x3000 里没有一个字段指向像世界的东西"];
        }
    }

    if (w) {
        jfWorldAdopt(&d);
        g_gsOff = jfwObjOff;
        jfWorldRemember(w, &d);
        [self slotLogVerbose:verbose fmt:@"    ★ world=0x%llX 分=%d 相机=%@ FOV=%.1f 数组Num=%u 元素像=%d "
                       @"布局 +0x%X/+0x%X（world字段 +0x%X）本地链=%@ PC=0x%llX",
                (unsigned long long)w, d.score, d.camOK ? @"✓" : @"✗",
                d.fov, d.num, d.entriesOK, d.arrDataOff, d.arrNumOff, jfwObjOff,
                d.localOK ? @"✓" : @"✗", (unsigned long long)d.pc];
        g_jfwMute = oldMute;          // 成功路径也要把静音还原
        return w;
    }

    // 3.5) ★ v220.5：**跨版本兜底 —— 按结构在 __bss/__common 里反查 GWorld**。
    //       只在"5 个已知槽全空 + 上面各种套路都没成"时跑，30 秒最多一次。
    //       换版本后槽地址变了，这一步能让程序自己找回来，而不是直接躺平。
    if (!w) {
        static CFAbsoluteTime sStructT = 0;
        CFAbsoluteTime tn = CFAbsoluteTimeGetCurrent();
        if (tn - sStructT > 30.0) {
            sStructT = tn;
            uint64_t sc = [self probeGWorldByStructure];
            if (sc) {
                JFWorldDiag sd;
                memset(&sd, 0, sizeof(sd));
                jfWorldScore(sc, &sd);
                if (sd.camOK || (sd.arrOK && sd.entriesOK > 0)) {
                    w = sc;
                    d = sd;
                    _slotOff = 0;                    // 不知道槽在哪，别每帧现读
                    [self logLine:@"",
                                (unsigned long long)sc];
                    [self logLine:@""
                                @"回填 kUWorldSlotHints 就能恢复毫秒级获取"];
                }
            }
        }
    }

    // 4) 全灭也要留现场。
    //    (a) 每个候选槽附近 8 个 qword 都 dump —— 指纹页经常没驻留（读到就失败），
    //        所以不能只在 fpSlot 有效时 dump。
    //    (b) 槽对象本身 +0x1C0/+0x220 到底是什么，一起打出来。
    //    (c) 布局自发现（前 0x2000 全扫）。
    {
        static char raw[1600];
        char *p = raw;
        size_t left = sizeof(raw);
        int wrote = snprintf(p, left, "%s", "");
        if (wrote > 0) { p += wrote; left -= (size_t)wrote; }
        for (int k = 0; k < n && k < 4; k++) {
            uint64_t a = _mainBase + slots[k];
            int w2 = jfWorldDumpQwords(a, 8, p, left);
            if (w2 <= 0) break;
            p += w2; left -= (size_t)w2;
            if (left < 80) break;
        }
        [self slotLogVerbose:verbose fmt:@"    候选槽附近 qword：%s", raw];
    }

    if (jf_plausible(d.slotValue)) {
        // ★ v226.9：槽值多半是 **cell**（`*(u64*)cell == UWorld`），所以两行分开打：
        //   第一行是 cell 自己的字节（cell+0 = UWorld！别把它当 vtable），
        //   第二行才是解引用后的 UWorld 字段。以前混在一起，看日志会误判"槽对象没 vtable"。
        [self slotLogVerbose:verbose fmt:@"    槽单元 cell=0x%llX：cell+0(=UWorld)=0x%llX 槽值归一=%@",
                (unsigned long long)d.slotValue,
                (unsigned long long)jfWorldDeref(d.slotValue),
                d.world ? [NSString stringWithFormat:@"0x%llX", (unsigned long long)d.world] : @"(失败)"];
        if (jf_plausible(d.world)) {
            [self slotLogVerbose:verbose fmt:@"    UWorld 0x%llX：vtable=0x%llX +0x1B8=0x%llX +0x1C0(GS)=0x%llX +0x220(GI)=0x%llX 健康度=%d",
                    (unsigned long long)d.world,
                    (unsigned long long)jfWorldDeref(d.world),
                    (unsigned long long)jfWorldDeref(d.world + 0x1B8),
                    (unsigned long long)jfWorldGameStateStripped(d.world),
                    (unsigned long long)jfWorldDeref(d.world + 0x220),
                    jfWorldHealth(d.world)];
        }
        static char probe[4096];
        int len = jfWorldStructProbe(d.slotValue, probe, sizeof(probe));
        if (len > 0) {
            NSString *ps = [NSString stringWithUTF8String:probe];
            if (ps) [self slotLogVerbose:verbose fmt:@"    布局自发现：%@", ps];
        }
    }
    g_jfwMute = oldMute;
    return 0;
}


// 取某段范围（扫描兜底用）
static BOOL jf_segment_range(RemoteCall *rc, uint64_t hdr, uint32_t ncmds,
                            uint32_t sizeofcmds, const char *want,
                            uint64_t slide, uint64_t *outAddr, uint64_t *outSize) {
    size_t sz = sizeofcmds ? sizeofcmds : 0;
    if (!sz || sz > (8u << 20)) return NO;
    NSMutableData *buf = [NSMutableData dataWithLength:sz];
    if (!jfReadMem(hdr + sizeof(struct mach_header_64), buf.mutableBytes, sz)) return NO;

    uint8_t *p = (uint8_t *)buf.bytes;
    uint8_t *end = p + sz;
    for (uint32_t k = 0; k < ncmds && p + 8 <= end; k++) {
        struct load_command *lc = (struct load_command *)p;
        if (lc->cmdsize < 8 || p + lc->cmdsize > end) break;
        if (lc->cmd == LC_SEGMENT_64) {
            struct segment_command_64 *seg = (struct segment_command_64 *)lc;
            if (strncmp(seg->segname, want, 16) == 0 && seg->vmsize > 0) {
                *outAddr = slide + seg->vmaddr;
                *outSize = seg->vmsize;
                return YES;
            }
        }
        p += lc->cmdsize;
    }
    return NO;
}

// ★ v220.5：**按 section 取范围**（__DATA,__bss / __DATA,__common）。
//   GWorld 这类全局槽只可能在这两个 section 里（__const/__data 是常量初始化数据）。
//   只扫这两个 section（≈5.7MB）比整段 __DATA（25MB）便宜一个数量级。
static BOOL jf_section_range(RemoteCall *rc, uint64_t hdr, uint32_t ncmds,
                             uint32_t sizeofcmds, const char *sectName,
                             uint64_t slide, uint64_t *outAddr, uint64_t *outSize) {
    size_t sz = sizeofcmds ? sizeofcmds : 0;
    if (!sz || sz > (8u << 20)) return NO;
    NSMutableData *buf = [NSMutableData dataWithLength:sz];
    if (!jfReadMem(hdr + sizeof(struct mach_header_64), buf.mutableBytes, sz)) return NO;

    uint8_t *p = (uint8_t *)buf.bytes;
    uint8_t *end = p + sz;
    for (uint32_t k = 0; k < ncmds && p + 8 <= end; k++) {
        struct load_command *lc = (struct load_command *)p;
        if (lc->cmdsize < 8 || p + lc->cmdsize > end) break;
        if (lc->cmd == LC_SEGMENT_64) {
            struct segment_command_64 *seg = (struct segment_command_64 *)lc;
            uint8_t *sp = (uint8_t *)(seg + 1);
            uint8_t *send = p + lc->cmdsize;
            for (uint32_t i = 0; i < seg->nsects && sp + sizeof(struct section_64) <= send; i++) {
                struct section_64 *sec = (struct section_64 *)(sp + i * sizeof(struct section_64));
                if (strncmp(sec->sectname, sectName, 16) == 0 && sec->size > 0) {
                    *outAddr = slide + sec->addr;
                    *outSize = sec->size;
                    return YES;
                }
            }
        }
        p += lc->cmdsize;
    }
    return NO;
}

// ★ v220.5：**结构反查 GWorld（跨版本兜底）**。
//   触发条件：5 个已知槽全 0（说明这个 build 的 GWorld 全局换地方了）。
//   做法：只扫 __bss + __common 的每 8 字节，挑"落在堆里"的指针当候选；
//         对候选验 4 条结构：+0x1C0 是对象 / 该对象 +0x2E8 的 Num ∈ [1,64] /
//         +0x2E0 的 Data 是对象 / 第一个元素 +0x4E8 是对象（Pawn）。
//         5 条同时成立才可能是 UWorld；最后再用相机链确认一次。
//   成本：两段共 ~5.7MB，按 64KB 分块读（≈90 次读），候选验证上限 400 个。
- (uint64_t)probeGWorldByStructure {
    if (!_mainBase || !g_rc) return 0;
    struct mach_header_64 mh = {0};
    if (!jfReadMem(_mainBase, &mh, sizeof(mh))) return 0;

    static const char *kSecs[2] = { "__bss", "__common" };
    uint64_t imgLo = _mainBase, imgHi = _mainBase + 0xA840000ULL;
    uint64_t found = 0;
    int verified = 0;

    for (int si = 0; si < 2 && !found; si++) {
        uint64_t addr = 0, size = 0;
        if (!jf_section_range(g_rc, _mainBase, mh.ncmds, mh.sizeofcmds, kSecs[si],
                              g_mainSlide, &addr, &size)) {
            [self logLine:@"", kSecs[si] + 2];
            continue;
        }
        if (size > (16u << 20)) size = 16u << 20;          // 上限 16MB，防跑飞
        [self logLine:@"",
                    kSecs[si] + 2, (unsigned long long)addr, (double)size / 1048576.0];

        const size_t kChunk = 64 * 1024;
        NSMutableData *buf = [NSMutableData dataWithLength:kChunk];
        for (uint64_t off = 0; off < size && !found; off += kChunk) {
            size_t n = (size_t)MIN((uint64_t)kChunk, size - off);
            if (!jfReadMem(addr + off, buf.mutableBytes, n)) continue;   // 这段没映射，跳过
            const uint64_t *q = (const uint64_t *)buf.bytes;
            size_t nq = n / 8;
            for (size_t i = 0; i < nq; i++) {
                uint64_t c = q[i];
                if (!jf_plausible(c)) continue;
                if (c >= imgLo && c < imgHi) continue;        // 镜像内的指针不是 UWorld
                // ★ v226.9：__bss/__common 里的槽值可能是 **cell**（IDA 0x10171e3e4
                //   `*(u16*)slot = v2` 存的就是 malloc(8) 的 cell），cell+0 才是 UWorld。
                //   以前直接拿 c 读 +0x1C0 → cell 的邻接堆 → 结构判定永远不过 → 兜底形同虚设。
                {
                    uint64_t uw = 0; const char *ul = "?";
                    if (!jfWorldResolveCandidate(c, &uw, &ul)) continue;
                    c = uw;
                }
                // 4 条结构判定
                uint64_t gs = jf_rd64(c + 0x1C0);
                if (!jf_plausible(gs)) continue;
                uint32_t num = jf_rd32(gs + 0x2E8);
                if (num < 1 || num > 64) continue;
                uint64_t data = jf_rd64(gs + 0x2E0);
                if (!jf_plausible(data)) continue;
                uint64_t ps0 = jf_rd64(data);
                if (!jf_plausible(ps0)) continue;
                if (!jf_plausible(jf_rd64(ps0 + 0x4E8))) continue;

                if (++verified > 400) break;
                // 最后一关：相机链（真 UWorld 几乎必过；过了就是它）
                float fv = 0;
                if (jfWorldCameraTrace(c, NULL, NULL, &fv)) {
                    found = c;
                    [self logLine:@"",
                                (unsigned long long)(off + i * 8), (unsigned long long)c, fv];
                    break;
                }
                // 相机没通也先记着（可能是刚换图），后面还有别的候选
                if (!found) {
                    static uint64_t sLastSoft = 0;
                    if (sLastSoft != c) {
                        sLastSoft = c;
                        [self logLine:@"",
                                    (unsigned long long)c, num];
                    }
                }
            }
        }
    }
    if (!found && verified > 0)
        [self logLine:@"", verified];
    return found;
}

// 兜底：扫 __DATA（慢，只在快路径全灭时跑）
- (uint64_t)scanForUWorld {
    // v131：读通道是页表翻译，每页 1 次 L3 命中 + 若干 32 字节内核读，
    // 不走 mach trap、不碰目标 vm_map。扫描 24MB 大约几秒（比原来慢，但不会崩）。
    [self logLine:@""];
    return [self scanForUWorldDisabled];
}

- (uint64_t)scanForUWorldDisabled {
    if (!_mainBase || !g_vmMap) return 0;

    struct mach_header_64 mh = {0};
    if (!jfReadMem(_mainBase, &mh, sizeof(mh))) return 0;

    const char *segs[] = { "__DATA", "__DATA_CONST", "__DATA_DIRTY" };
    uint64_t segAddr[3] = {0}, segSize[3] = {0}, total = 0;
    uint64_t dataStart = UINT64_MAX, dataEnd = 0;
    for (int i = 0; i < 3; i++) {
        if (jf_segment_range(g_rc, _mainBase, mh.ncmds, mh.sizeofcmds,
                             segs[i], g_mainSlide, &segAddr[i], &segSize[i])) {
            total += segSize[i];
            if (segAddr[i] < dataStart) dataStart = segAddr[i];
            if (segAddr[i] + segSize[i] > dataEnd) dataEnd = segAddr[i] + segSize[i];
        }
    }
    [self logLine:@"",
            total / 1048576.0, dataStart, dataEnd];
    if (!total) return 0;

    jfMarkStage("scan:probe");
    // ★ 先探一块：确认 __DATA 的页能读，再往下走
    uint8_t probe[16] = {0};
    if (!jfReadMem(dataStart, probe, sizeof(probe))) {
        [self logLine:@""];
        return 0;
    }
    [self logLine:@"",
            probe[0], probe[1], probe[2], probe[3], probe[4], probe[5], probe[6], probe[7]];

    NSDate *t0 = [NSDate date];
    const size_t kChunk = 128 * 1024;
    uint8_t *chunk = malloc(kChunk);
    if (!chunk) { [self logLine:@""]; return 0; }

    const uint64_t kValCap = 6000000;   /* 24MB/8 ≈ 3M 个 8 字节；给足，别截断（之前 1.5M 截掉一半） */
    uint64_t *vals = malloc((size_t)kValCap * sizeof(uint64_t));
    if (!vals) { free(chunk); [self logLine:@""]; return 0; }

    __block uint64_t nvals = 0;
    __block uint64_t bytesScanned = 0;
    __block uint64_t gSkippedPages = 0;   /* 没映射被跳过的页 */
    __block int entryIdx = 0;
    __block uint64_t nextLog = 4ull << 20;   // 每 4MB 打一次

    jfMarkStage("scan:iterate");
    vmmapiterateentries(g_vmMap, ^(uint64_t st, uint64_t en, uint64_t entry, BOOL *stop) {
        if (en <= st) return;
        if (st >= dataEnd || en <= dataStart) return;

        uint64_t s = (st < dataStart) ? dataStart : st;
        uint64_t e = (en > dataEnd) ? dataEnd : en;
        if (e <= s) return;

        // 防御：异常的巨 entry 直接跳过（之前很可能就是被这种 entry 带崩的）
        if ((e - s) > (64ull << 20)) {
            dispatch_async(dispatch_get_main_queue(), ^{ });
            return;
        }
        entryIdx++;

        for (uint64_t off = s; off < e; off += kChunk) {
            size_t want = (size_t)MIN((uint64_t)kChunk, e - off);

            // ★ 关键：一段里只要有一页没映射（被压缩/换出/洞），整块读就会失败。
            //   以前是 break —— 于是 24MB 只扫了 0.4MB 就停了（19:52 那次）。
            //   现在：整块失败就降到 16K 逐页读，坏的页清零跳过，**保证覆盖整段**。
            if (!jfReadMem(off, chunk, want)) {
                size_t okPages = 0, badPages = 0;
                const size_t pg = 0x4000;
                for (size_t p = 0; p < want; p += pg) {
                    size_t pn = MIN(pg, want - p);
                    if (jfReadMem(off + p, chunk + p, pn)) { okPages++; }
                    else { memset(chunk + p, 0, pn); badPages++; gSkippedPages++; }
                }
                if (badPages && okPages == 0) {
                    // 整块都是洞 → 直接跳过，别浪费 syscall
                }
            }

            for (size_t k = 0; k + 8 <= want; k += 8) {
                uint64_t v = *(uint64_t *)(chunk + k);
                if (jf_plausible(v) && nvals < kValCap) vals[nvals++] = v;
            }
            bytesScanned += want;
        }
    });

    free(chunk);
    [self logLine:@"",
            bytesScanned / 1048576.0, entryIdx,
            (unsigned long long)gSkippedPages, nvals, -[t0 timeIntervalSinceNow]];
    if (!nvals) { free(vals); return 0; }

    qsort(vals, (size_t)nvals, sizeof(uint64_t), jfCmpU64);

    // 按「被引用次数」降序：真正的全局槽会被多处引用，排前面
    // ★ v217.7：**静态数组从 65536 降到 8192**。
    //   65536 × sizeof(jfCand_t)=48 → **3MB 全在 __bss**，一进进程就占着；
    //   而真正用到的只有前面 3000 个（下面 limit 就是 3000）。
    //   原版 v214.2 的 __bss 是 5,341,156，我们 8,480,796 —— 差的就是这 3MB。
    static jfCand_t cands[8192];
    int ncand = 0;
    uint64_t i = 0;
    while (i < nvals) {
        uint64_t v = vals[i];
        uint64_t j = i + 1;
        while (j < nvals && vals[j] == v) j++;
        uint32_t cnt = (uint32_t)(j - i);
        if (cnt >= 2 && ncand < 8192) { cands[ncand].v = v; cands[ncand].c = cnt; ncand++; }
        i = j;
    }
    free(vals);

    // ★ v163：这里以前是插入排序，注释写"8192 以内够快" —— 可 ncand 上限是 65536，
    //   2M 个 8 字节里重复引用的候选轻松过万，O(n²) 就是几亿次比较、把猎手线程钉住好几秒
    //   （正扫着的时候 ESP 每帧都在抢读锁 → 画面顿、日志时间戳也对不上）。换成 qsort。
    qsort(cands, (size_t)ncand, sizeof(jfCand_t), jfCmpCand);
    int limit = ncand < 3000 ? ncand : 3000;
    [self logLine:@"", ncand, limit];

    uint64_t found = 0;
    int triedDeep = 0;
    uint64_t topAddr[3] = {0, 0, 0};
    int topScore[3] = {0, 0, 0};
    for (int k = 0; k < limit; k++) {
        // ★ v226.9：候选先归一化（扫出来的值可能是 cell：`*(u64*)cell == UWorld`）。
        //   不归一的话，cell 的"邻接堆"偶尔能凑出相机链 → 拿到一个 0x… 像世界的东西，
        //   但 `+0x1C0` 永远是 0 —— 这就是"全段扫描能扫到 world、GameState 却读不到"。
        uint64_t cv = cands[k].v;
        {
            uint64_t cw = 0; const char *cl = "?";
            if (jfWorldResolveCandidate(cv, &cw, &cl)) cv = cw;
        }
        // 预筛换成「相机链」：6 跳裸指针 + FOV 落在 10..180。
        // 比原来那句"0x220 像指针"强太多（普通对象拿不住这一整套），
        // 而且只要 ~10 次内核读，几万个候选也跑得动。
        float cfov = 0;
        if (!jfWorldCameraOK(cv, &cfov)) continue;   // 便宜预筛
        triedDeep++;
        {
            JFWorldDiag td;
            int ts = jfWorldScore(cv, &td);
            for (int t = 0; t < 3; t++) {
                if (ts > topScore[t]) {
                    for (int m = 2; m > t; m--) { topScore[m] = topScore[m-1]; topAddr[m] = topAddr[m-1]; }
                    topScore[t] = ts; topAddr[t] = cv;
                    break;
                }
            }
        }
        if ([self validateUWorld:cv]) { found = cv; break; }
        if (triedDeep <= 8) {
            uint32_t oO = jfwObjOff, oD = jfwDataOff, oN = jfwNumOff;
            JFWorldDiag cal;
            if (jfWorldCalibrateObjOff(cv, &cal) >= 0) {
                jfWorldAdopt(&cal);
                JFWorldDiag sc;
                jfWorldScore(cv, &sc);
                if ((sc.camOK && (sc.uobjOK || (sc.localOK && sc.pawnSane))) ||
                    (sc.arrOK && sc.entriesOK > 0)) {
                    jfWorldAdopt(&sc);
                    g_gsOff = jfwObjOff;
                    jfWorldRemember(cv, &sc);
                    [self logLine:@"", jfwDataOff, jfwNumOff];
                } else {
                    jfwObjOff = oO; jfwDataOff = oD; jfwNumOff = oN;   // 回滚
                }
            }
            if ([self validateUWorld:cv]) { found = cv; break; }
        }
    }
    [self logLine:@"", triedDeep, found ? 1 : 0];
    for (int t = 0; t < 3; t++) {
        if (!topAddr[t]) continue;
        [self logLine:@"",
                t + 1, (unsigned long long)topAddr[t], topScore[t],
                (unsigned long long)jfWorldDeref(topAddr[t]),
                (unsigned long long)jfWorldGameStateStripped(topAddr[t]),
                (unsigned long long)jfWorldDeref(topAddr[t] + 0x220)];
    }

    // ★ 最后一条：不经过 UWorld，直接在候选里认玩家数组
    //   （+0x2E0 是 Data、+0x2E8 是 Num、元素 +0x4C0/+0x4CC/+0x4E8 形态对）
    if (!found && !g_gameStateDirect) {
        int gsCand = 0;
        for (int k = 0; k < limit && !g_gameStateDirect; k++) {
            JFWorldDiag gd;
            int sane = jfWorldProbeObj(cands[k].v, &gd);
            if (sane <= 0) continue;
            if (gd.num < 1 || gd.num > 64) continue;
            gsCand++;
            if (gd.pawnOK >= 1) {
                g_gameStateDirect = cands[k].v;
                g_gsOff = jfwObjOff;
                [self logLine:@"",
                        (unsigned long long)g_gameStateDirect, gd.num, sane, gd.pawnOK];
            }
        }
        [self logLine:@"", gsCand];
    }
    [self logLine:@"",
            -[t0 timeIntervalSinceNow]];
    return found;
}

// ── 后台守世界 ──────────────────────────────────────────────────────
// 实测：从我们 app 切出去以后，游戏被压到后台，UWorld 的 GameState/GameInstance
// 会被拆掉（+0x1C0 / +0x220 读出来都是 0），所以"在我们 app 前台时去找世界"永远是空的。
// 反过来：**游戏在前台、我们在后台**（有静音音频保活）时，世界是活的。
// 所以找不到就起一个后台线程，每 1.5 秒试一次，直到找到为止。

// ★ v213.7：当前世界失效（相机/数组读不出来）→ 丢掉并重新找
// ★ v213.18：用**原始读**判断世界是否已经成垃圾（不依赖 jfWorldScore 的缓存/布局）
//   log 里 world/obj 都像真的，但 obj+0x2E8 是 123811444 —— jfWorldScore 会当 arrOK=0 放过，
//   这里直接读 +0x1C0 / +numOff，num>256 或者 data 不像指针就算坏。
// ★ v226.9：**"GameState 还没复制下来"不等于"坏"**。
//   真 UWorld + `+0x1C0 == 0` 是客户端刚 LoadMap 的正常状态（GameState 等服务器复制），
//   这时候把 world 判坏、丢掉、重新探槽，就是"每帧在槽和空之间来回跳，一直画不出来"。
//   现在走 jfWorldHealth：2=活 / 1=活但 GameState 还没到（保） / 0=死（才丢）。
- (BOOL)worldLooksBroken {
    if (!_uworld) return YES;
    int hp = jfWorldHealth(_uworld);
    if (hp == 2) return NO;               // GameState 校验通过 → 铁活
    if (hp == 1) {
        // world 本身还是真 UObject，只是 GameState 还没复制下来 → 保留，继续等
        static CFAbsoluteTime sNoGsLog = 0;
        CFAbsoluteTime tn = CFAbsoluteTimeGetCurrent();
        if (tn - sNoGsLog > 5.0) {
            sNoGsLog = tn;
            [self logLine:@""
                        @"→ 世界保留，继续等（不丢、不重找）", (unsigned long long)_uworld];
        }
        return NO;
    }
    return YES;
}

- (void)dropWorldAndHunt {
    if (_uworld) {
        [self logLine:@""];
        _uworld = 0;
    }
    [self startWorldHunt];
}

// ══════════════════════════════════════════════════════════════════
//  ★ v213.22：每帧现读 GWorld 槽 —— 和直装版 UE4.h GetUWorld() 完全同一个做法
//
//  直装版（游戏进程内）：
//      uintptr_t w = Read<uint64_t>(base + 0xA156538);   // 每帧，一次 8 字节
//      if (!w) { d = DecryptSecurePointer(base + cand); w = Read<uint64_t>(d); }
//  它**没有** "_uworld 缓存"、"失效检测"、"重探槽" 这些东西 —— 因为它从来不记。
//  我们换成外部进程读以后自己加了缓存，于是"换图后还拿旧指针"变成了一个需要修的问题。
//  这里把该做的补上：每帧读一次槽，值变了就验一次并立刻换。
//
//  成本：一次 8 字节页表读（<0.1ms）。只有值变化时才走 validateUWorld。
// ══════════════════════════════════════════════════════════════════
- (void)syncWorldFromSlot {
    if (!_mainBase) return;
    // uobjOK 判据要这两个区间；probe 没跑过时它们是 0 → 谁都验不过
    jfWorldSetImageRange(_mainBase, 0xA840000);
    // ★ v230.43：**这里每帧都把 vtable 范围设回窄的**，把之前放宽的那次覆盖掉了 →
    //   真世界的 vtable[0] 落在 [0x893CA80,0x97ECA80) 之外 → `jfWorldIsUObject` 恒 false
    //   → 槽里明明是真 world 也不被采用（"重进就不行"的另一半原因）。现在与放宽值一致。
    jfWorldSetVtableRange(_mainBase + 0x893CA80ULL, 0xEB0000ULL);

    // ★ v217.6：**把所有已知槽都读一遍**，不再只读 _slotOff 那一个。
    //   jf_run 14 的病根：指纹给的是 0x9ECD5F0（FGlobalTabmanager），那个槽恒为 0，
    //   而这里只读它 → 每帧现读槽这条快路径整场等于没跑，只能靠后台全段扫描。
    //   成本：5 个槽 × 1 次 8 字节页表读 ≈ 0.05ms，每帧都读得起。
    uint64_t cands[8] = {0};
    int nc = 0;
    uint32_t slotOffs[8];
    int ns = 0;
    if (_slotOff) slotOffs[ns++] = _slotOff;
    for (size_t k = 0; k < JFW_SLOT_COUNT && ns < 8; k++) {
        BOOL dup = NO;
        for (int i = 0; i < ns; i++) if (slotOffs[i] == (uint32_t)kUWorldSlotHints[k]) { dup = YES; break; }
        if (!dup) slotOffs[ns++] = (uint32_t)kUWorldSlotHints[k];
    }

    // ★ v227.5：**先用枚举把所有候选算清，按"玩家数组人数"排序选最好的**。
    //   这条快路径取代了原来"一个个候选打分、谁高选谁"的做法 ——
    //   因为打分依赖的判据每局都在变（vtable 位置/cell 邻接内存），而
    //   "这一局的 PlayerArray 里有几个人"是**内容本身**，骗不了人。
    {
        JFWorldCand cl[16];
        int cn2 = jfWorldEnumerate(NULL, slotOffs, ns, _mainBase, cl, 16);
        if (cn2 > 0) {
            static double sEnumLog = 0;
            double tnE = CFAbsoluteTimeGetCurrent();
            bool logNow = (tnE - sEnumLog > 10.0);
            if (logNow) sEnumLog = tnE;
            for (int i = 0; i < cn2; i++) {
                if (logNow) {
                    [self logLine:@""
                                @"GS=0x%llX Num=%u 遍历=%@ 健康=%d",
                                i + 1, cl[i].slotOff, [NSString stringWithUTF8String:cl[i].label],
                                (unsigned long long)cl[i].cell, (unsigned long long)cl[i].world,
                                cl[i].score, (unsigned long long)cl[i].gs, cl[i].num,
                                cl[i].traversable ? @"✅" : @"⛔",
                                cl[i].gsSane + (cl[i].traversable ? 1 : 0)];
                }
            }
            // ★ v227.6：**采用判据照 v213 的 jfwAccept（多指纹投票）**，
            //   不再要求"PlayerArray 能遍历"（那一条在刚进图/换图时会把真世界挡掉）。
            JFWorldCand *best = NULL;
            for (int i = 0; i < cn2; i++) {
                JFWorldDiag dd;
                if (jfWorldScore(cl[i].world, &dd) > 0 && jfWorldAcceptDiag(&dd)) { best = &cl[i]; break; }
            }
            if (!best) for (int i = 0; i < cn2; i++) if (cl[i].traversable) { best = &cl[i]; break; }
            // ★ v228.34：**删掉"兜底用 cl[0]"** —— 这就是"啥也不画"的直接原因。
            //
            //   v228.8（你连玩三把那版）的获取方式很朴素：
            //     槽里读出来是**真 UObject**（vtable[0] 落在 __text）→ 就采用；
            //     相机暂时不通**不算否决条件**（换图/刚进图那一刻相机本来就还没好）。
            //     日志证据：`[世界] ★ 槽里就是真 UObject（vtable 在 __DATA.const）→ 采用 …`
            //
            //   我后来加的枚举路径多了一句 `best = &cl[0]`：只要枚举出一个候选，
            //   哪怕它 Num=2847631354（垃圾）、哪怕 AcceptDiag 全不过，也强行采用。
            //   于是 jf_run 42 出现了 `[世界] ★ 枚举选定 world=… Num=2847631354 分=9`
            //   → 之后一直"相机不通 / 框 0/1"，什么都不画。
            //
            //   现在：枚举**只当诊断**，没有一个候选通过 AcceptDiag 就**什么也不选**，
            //   直接走下去用 probeKnownSlots 的"真 UObject 就采用"（= v228.8 行为）。
            if (best) {
                if (best->world != _uworld) {
                    _uworld = best->world;
                    jfWorldForget();
                    jfWorldSetCurWorld(best->world);
                    [self logLine:@"",
                                (unsigned long long)best->world, best->label,
                                best->num, best->score];
                    [self logChainReport:@"枚举选定"];
                }
                return;
            }
        }
    }

    for (int s = 0; s < ns && nc < 8; s++) {
        uint64_t slot = _mainBase + slotOffs[s];
        uint64_t v = jf_rd64(slot);
        if (!v) continue;                                    // 这个槽是空的，看下一个
        BOOL dupV = NO;
        for (int i = 0; i < nc; i++) if (cands[i] == v) { dupV = YES; break; }
        if (!dupV) cands[nc++] = v;                          // 明文
        uint64_t masked = v & 0x0000FFFFFFFFFFFFULL;
        dupV = NO;
        for (int i = 0; i < nc; i++) if (cands[i] == masked) { dupV = YES; break; }
        if (masked && masked != v && !dupV && nc < 8) cands[nc++] = masked;  // 48 位掩码

        uint8_t flag = 0;
        if (jfReadMem(slot + 0xA0, &flag, 1) && (flag & 1)) {
            uint32_t tbl[8] = {0};
            if (jfReadMem(slot + 0x80, tbl, sizeof(tbl))) {
                uint64_t d = 0;
                for (int i = 0; i < 8; i++) {
                    if (tbl[i] > 0xA0) continue;
                    uint8_t b = 0;
                    if (jfReadMem(slot + tbl[i], &b, 1)) d |= ((uint64_t)b) << (8 * i);
                }
                d &= 0x0000FFFFFFFFFFFFULL;
                dupV = NO;
                for (int i = 0; i < nc; i++) if (cands[i] == d) { dupV = YES; break; }
                if (d && !dupV && nc < 8) cands[nc++] = d;    // 表驱动解密
                uint64_t inner = d ? jf_rd64(d) : 0;
                dupV = NO;
                for (int i = 0; i < nc; i++) if (cands[i] == inner) { dupV = YES; break; }
                if (inner && inner != d && !dupV && nc < 8) cands[nc++] = inner;  // 解密+解引用
            }
        }
    }
    // ★ v222.9：**每个槽一条完整诊断**（5 秒最多一次）。
    //   为什么值得花这点日志：jf_run 17 里只知道"4 个槽有值、一个都没有 +0x1C0/+0x220"，
    //   却看不出"哪个槽才是真 UWorld"。现在每个槽都当场验 3 件事：
    //     · 明文值（以及是不是加密槽：+0xA0 bit0）
    //     · 它 +0x1C0（GameState）与 +0x220（GameInstance）读出来是什么
    //     · 相机精确链通不通
    //   真世界必然同时满足 "+0x1C0 可读" + "相机链通"；一个都不满足就说明这些槽全废，
    //   该走"结构反查/玩家链"那条备胎，而不是在这里死磕。
    {
        static CFAbsoluteTime sSlotDiagT = 0;
        CFAbsoluteTime tn = CFAbsoluteTimeGetCurrent();
        if (tn - sSlotDiagT > 30.0) {    // ★ v224.5：5 秒太吵，30 秒一次足够
            sSlotDiagT = tn;
            for (int s2 = 0; s2 < ns; s2++) {
                uint64_t slotA = _mainBase + slotOffs[s2];
                uint64_t raw = jf_rd64(slotA);
                uint8_t fl = 0;
                BOOL flOk = jfReadMem(slotA + 0xA0, &fl, 1);
                uint64_t dec = 0;
                int dflag = -1, dtbl = 0;
                uint64_t dmask = 0;
                jfWorldDecryptSlotPtr(slotA, &dec, &dflag, &dtbl, &dmask);
                // ★ v226.8：**这里少了一次解引用 —— 这就是"读取问题"的真身**。
                //
                //   IDA 完整反编译 sub_10171E354（57 个调用点全部指向同一个槽 0x10A156538）：
                //     if ((slot[0xA0] & 1) == 0) {
                //         v2 = malloc(8);                       // ← v2 是 cell 指针
                //         ...随机撒字节...
                //         if (++v3 == 101) {
                //             *(u16*)slot = v2;                 // ★ slot+0 存的是 cell 指针副本
                //             slot[2..7] = v2 的高 6 字节;
                //             *(OWORD*)(slot+0x80) = {0,1,2,3}; // 索引表=恒等
                //             *(OWORD*)(slot+0x90) = {4,5,6,7};
                //             slot[0xA0] = 1;
                //         }
                //     }
                //     return gather(slot);                          // 返回 v2(cell)
                //
                //   → `slot+0` / `gather(slot)` 得到的都是 **cell**（8 字节堆单元），
                //     **cell+0 才是 UWorld**。我们以前把 cell 直接当 world 用，
                //     于是 `cell+0x1C0` 读到的是堆上别的东西（0x10A0A3240 这类静态区地址），
                //     GameState/PlayerArray 全错 → 世界永远"假"。
                uint64_t cell = raw ? raw : dec;
                if (!cell) {
                    [self logLine:@"",
                                slotOffs[s2],
                                flOk ? ((fl & 1) ? @"(+0xA0 bit0=1)" : @"(+0xA0 bit0=0)") : @"(+0xA0 读不到)"];
                    continue;
                }
                // ★ v226.9：这些读全是指针字段，必须 strip（PAC 签名会让 UObject/GS 判据假阴性）
                uint64_t use = jfWorldDeref(cell);          // ★ 解引用一次才是 UWorld
                uint64_t vt  = use ? jfWorldDeref(use) : 0;             // *(u64*)world = vtable
                uint64_t gs  = use ? jfWorldGameStateStripped(use) : 0; // world+0x1C0（strip 版）
                uint64_t gi  = use ? jfWorldDeref(use + 0x220) : 0;     // world+0x220（strip 版）
                BOOL uobj = use ? jfWorldIsUObject(use) : NO;
                int  hp   = use ? jfWorldHealth(use) : 0;
                uint32_t arrNum = gs ? (uint32_t)jf_rd32(gs + 0x2E8) : 0;
                float fv = 0;
                BOOL cam = use ? jfWorldCameraTrace(use, NULL, NULL, &fv) : NO;
                [self logLine:@""
                            @"（vtable=0x%llX %@ 健康度=%d）→ GS=0x%llX Num=%u GI=0x%llX 相机=%@ FOV=%.1f",
                            slotOffs[s2], (unsigned long long)cell, dflag, dtbl,
                            (unsigned long long)use, (unsigned long long)vt,
                            uobj ? @"✅UObject" : @"⛔不是UObject", hp,
                            (unsigned long long)gs, arrNum, (unsigned long long)gi,
                            cam ? @"✅" : @"⛔", fv];
            }
        }
    }
    // ★ v225.1：**照 v213 的 5 步取址：一个槽给 4 个候选，不赌哪一种，全部去打分**。
    //
    //   v213（16_v213_clean，唯一验证过"世界能抓到"的版本）的做法是：
    //     明文 / 48位掩码 / 表驱动解密 / 解密+解引用   ← 四个都当候选，交给内容去判
    //   而 v2142 复原版把它简化成了"只用解密值"（后来又加了个解引用覆盖原值），
    //   **等于把 v213 的一半候选丢了**。这就是为什么 v213 抓得到、我们抓不到。
    {
        uint64_t bestW = 0;
        int bestScore = 0;
        const char *bestLabel = "?";
        for (int s2 = 0; s2 < ns; s2++) {
            uint64_t slotA = _mainBase + slotOffs[s2];
            // ★ v226.4：**先验槽指纹**（+0x80 恒等置换表 + 0xA0 flag）。
            //   world-verify：P 是 malloc(8) 出来的堆地址，**每次启动都变**；
            //   指纹对不上就说明我们读的不是本次进程的真槽 → 后面全是垃圾。
            if (!jfWorldSlotFingerprintOK(slotA)) {
                static uint64_t sFpBad[8]; static int sFpBadN = 0;
                BOOL dupf = NO;
                for (int q = 0; q < sFpBadN; q++) if (sFpBad[q] == slotA) { dupf = YES; break; }
                if (!dupf) {
                    if (sFpBadN < 8) sFpBad[sFpBadN++] = slotA;
                    // ★ v250：**这条以前能刷 3 万行**（日志 3.5MB 的元凶）。5 秒最多一条。
                    // ★ v252：每个槽下标只打一次（文件级 mask），从根上杜绝刷屏
                    if (!(g_sFpLoggedMask & (1u << (s2 & 31)))) {
                        g_sFpLoggedMask |= (1u << (s2 & 31));
                        uint32_t t0 = 0; uint8_t f0 = 0;
                        jfMemRead(slotA + 0x80, &t0, 4);
                        jfMemRead(slotA + 0xA0, &f0, 1);
                        [self logLine:@"",
                                    slotOffs[s2], (unsigned)f0, t0];
                    }
                }
                continue;
            }
            uint64_t cand[4] = {0, 0, 0, 0};
            const char *labels[4] = {NULL, NULL, NULL, NULL};
            int cn = jfWorldSlotCandidates(slotA, cand, labels, 4);
            for (int k = 0; k < cn; k++) {
                if (!jf_plausible(cand[k])) continue;
                // ★ v226.9：**先归一化成 UWorld**。
                //   IDA 0x10743b27c `bl sub_10171E354` 返回的是 cell（malloc(8)），
                //   0x10743b280 `ldr x8,[x0]` 才取到 UWorld。所以四个候选里
                //   「明文 / 48位掩码 / 解密」全是 cell，**只有「解密+解引用」是 UWorld**。
                //   以前这里拿 cell 直接过 UObject 判据 → 假阴性（cell+0 是 UWorld 不是 vtable），
                //   于是真槽候选全被弃、世界永远选不上。现在 cell 也能救回来。
                uint64_t candW = 0;
                const char *how = "?";
                if (!jfWorldResolveCandidate(cand[k], &candW, &how)) {
                    static uint64_t sBad[16]; static int sBadN = 0;
                    BOOL dup = NO;
                    for (int q = 0; q < sBadN; q++) if (sBad[q] == cand[k]) { dup = YES; break; }
                    if (!dup) {
                        if (sBadN < 16) sBad[sBadN++] = cand[k];
                        uint64_t vt = jfWorldDeref(cand[k]);
                        [self logLine:@""
                                    @"（打分=%d<5，cell+0=0x%llX）→ 弃",
                                    slotOffs[s2], [NSString stringWithUTF8String:(labels[k] ? labels[k] : "?")],
                                    (unsigned long long)cand[k],
                                    jfWorldObjScore(cand[k]), (unsigned long long)vt];
                    }
                    continue;
                }
                int sc = jfWorldScore(candW, NULL);
                uint64_t gsv = jfWorldGameStateStripped(candW);   // world+0x1C0，带 strip
                BOOL gsPlaus = (gsv > 0x100000000ULL);
                // ★ v227.4：**候选阶段就要过 GameState**，别等选定后再否 ——
                //   否则日志里会出现"选定了 world 又不用"的死循环（jf_run 32 就是）。
                if (gsPlaus && !jfWorldGameStateSane(gsv)) {
                    static uint64_t sGsBadC[8]; static int sGsBadN = 0;
                    BOOL dupg = NO;
                    for (int q = 0; q < sGsBadN; q++) if (sGsBadC[q] == candW) { dupg = YES; break; }
                    if (!dupg) {
                        if (sGsBadN < 8) sGsBadC[sGsBadN++] = candW;
                        uint32_t nBad = 0;
                        jfMemRead(gsv + 0x2E8, &nBad, 4);
                        [self logLine:@""
                                    @"（Num=%u）→ 这个候选不要",
                                    [NSString stringWithUTF8String:(labels[k] ? labels[k] : "?")],
                                    (unsigned long long)candW, (unsigned long long)gsv,
                                    (unsigned)nBad];
                    }
                    continue;
                }
                if (gsPlaus) sc += 20;                      // 能读 GameState 的加分
                if (sc > bestScore) {
                    bestScore = sc;
                    bestW = candW;                          // ★ 记的是 UWorld，不是 cell
                    bestLabel = labels[k] ? labels[k] : "?";
                }
                // 打一行候选日志（每个槽最多 4 条，但只在分数够高时打，避免噪音）
                if (sc >= 60) {
                    // ★ v225.2：**同一条候选只打一次**（jf_run 26 里这行刷了 50+ 次）
                    static uint64_t sSeen[32]; static int sSeenN = 0;
                    BOOL seen = NO;
                    for (int q = 0; q < sSeenN; q++) if (sSeen[q] == cand[k]) { seen = YES; break; }
                    if (!seen) {
                        if (sSeenN < 32) sSeen[sSeenN++] = cand[k];
                        [self logLine:@"",
                                    slotOffs[s2], [NSString stringWithUTF8String:(labels[k] ? labels[k] : "?")],
                                    [NSString stringWithUTF8String:how],
                                    (unsigned long long)cand[k], (unsigned long long)candW, sc,
                                    gsPlaus ? @"✅" : @"⛔", (unsigned long long)gsv];
                    }
                }
            }
        }
        // ★ v226.9：**采用闸门放宽到"真 UObject 就采用"**（v213.25 的宽松度）。
        //   以前要求 bestScore >= 60，而"刚 LoadMap、GameState 还没复制"的真世界只有
        //   uobjOK(30)+vtable(5)=35 分 → 永远不会被采用 → 掉到下面的旧循环里被拉黑 5 秒。
        //   相机不通 / 数组为空都是"这一帧画不了"，不是"世界是假的"。
        // ★ v228.65：**采用闸门加 Num 判据**（用户日志 jf_run 2："读不出呀"）。
        //
        //   1.26.0 实测：`[槽验] +0xA1425E8 → world=0x1349836C0（vtable ✅UObject）Num=1`
        //   而 `[世界] ★ 选定 world=0x13477F6C0（分=45）` —— **45 分、Num=1 的世界被采用了**。
        //   原因就是这里：`jfWorldIsUObject(bestW)` 只要 vtable 在 __TEXT 就放行，
        //   于是"只有自己的空世界"也会被锁死，整局 `框 0/12`、`GI+0x38=0`、相机走备用链乱跳。
        //
        //   现在：Num ∈ [2,64] 才算"可采用"；Num<2 的只在**当前还没有 world**时暂用
        //   （刚进图那一两秒），并且**不锁死**，下一帧继续找更好的。
        BOOL numOkW = NO;
        uint32_t numChkW = 0;
        {
            uint64_t gsW = jfWorldGameStateStripped(bestW);
            if (gsW) jfMemRead(gsW + 0x2E8, &numChkW, 4);
            numOkW = (numChkW >= 4 && numChkW <= 64);   // ★ v270：Num 2/3 的假世界不采用
        }
        // ★ v270：没有世界时，Num<4 的候选必须分数够高（真对局 11090，假世界 45~3090）
        BOOL allowAdopt = numOkW || (!_uworld && bestScore >= 5000);
        if (bestW && allowAdopt && (bestScore >= 60 || jfWorldIsUObject(bestW))) {
            // ★ v226.2：**选定了也要再验 GameState**（换图窗口里 world 合法但 gs 悬垂）
            uint64_t gsChk = jfWorldGameStateStripped(bestW);
            if (gsChk && !jfWorldGameStateSane(gsChk)) {
                static double sGsBadT = 0;
                double tn4 = CFAbsoluteTimeGetCurrent();
                if (tn4 - sGsBadT > 5.0) {
                    sGsBadT = tn4;
                    [self logLine:@""
                                @"（+0x2C8/+0x2D0/+0x2F4 是垃圾）→ 这帧不用（换图窗口），下帧重读槽",
                                (unsigned long long)bestW, (unsigned long long)gsChk];
                }
                return;
            }
            // ★ v226.9：**GameState == 0 不等于世界坏了**。
            //   UE4 客户端刚 LoadMap / 刚进对局时，UWorld 已经是真对象，GameState 还在等服务器复制，
            //   这段窗口里 +0x1C0 就是 0。此时必须**保留 world 继续等**，
            //   否则每帧 槽→丢→再探 循环，框永远出不来（相机也永远没有）。
            BOOL prov = (gsChk == 0);
            if (bestW != _uworld) {
                _uworld = bestW;
                jfWorldForget();
                if (prov) {
                    [self logLine:@""
                                @"GameState 还没复制下来（+0x1C0==0）→ **保留并等它**，不丢不重找",
                                (unsigned long long)bestW,
                                [NSString stringWithUTF8String:bestLabel], bestScore];
                } else {
                    [self logLine:@"",
                                (unsigned long long)bestW,
                                [NSString stringWithUTF8String:bestLabel], bestScore];
                }
                [self logChainReport:@"世界选定"];
            }
            return;
        }
    }
    if (!nc) return;

    for (int i = 0; i < nc; i++) {
        uint64_t c = cands[i];
        if (!jf_plausible(c)) continue;
        // ★ v226.9：这条旧路径里的 cands[] 也是"槽里读出来的东西"（多半是 cell），
        //   所以同样要先归一成 UWorld —— 否则 _uworld 会被写成 cell（GameState 恒 0 的元凶）。
        {
            uint64_t cw = 0; const char *cl = "?";
            if (jfWorldResolveCandidate(c, &cw, &cl)) c = cw;
        }
        if (c == _uworld) return;                       // 没变，最省

        // ★ v226.9：**真 UObject（vtable 在 __DATA.__const）永远不拉黑**。
        //   换图/LoadMap 窗口里它只是"还没长好"；拉黑 5 秒等于把唯一的真世界否决掉，
        //   而这段时间正好是我们最需要它的时候。直接采用、下一帧再说。
        if (jfWorldIsUObject(c)) {
            // ★ v228.20：**"真 UObject 但相机/GameState 永远不通"要能自己出来**。
            //   jf_run 39 就是这样：采用了 0x11ECC5D40，然后 `相机还是不通` 无限循环、
            //   框 0/0 —— 因为"不拉黑 + 一直等"没有上限，而它可能是个主菜单世界。
            //   现在：同一个世界等满 12 秒相机还是不通 → 判它"空壳"，丢掉重找。
            static uint64_t sStuckWorld = 0;
            static CFAbsoluteTime sStuckT = 0;
            if (c != sStuckWorld) { sStuckWorld = c; sStuckT = CFAbsoluteTimeGetCurrent(); }
            double stuckSec = CFAbsoluteTimeGetCurrent() - sStuckT;
            // 用"读相机成功过没有"当判断（g_camEverOK 是 JFWorld 侧的全局，这里用 core 自己记）
    // ★ v228.21：**这条超时默认关闭**（用户："别自己创新乱改"）。
            //   v228.8 的行为就是"真 UObject 就一直等、不拉黑" —— 那版用户连玩三把没问题。
            //   我加的 12 秒超时属于未经同意的改动，先关。要开就把它改 1。
            static const int G_STUCK_TIMEOUT = 0;
            if (G_STUCK_TIMEOUT && stuckSec > 12.0 && !jfCamEverOK()) {
                [self logLine:@""
                            @"→ 丢掉重找", (unsigned long long)c, stuckSec];
                sStuckWorld = 0; sStuckT = 0;
                _uworld = 0;
                jfWorldForget();
                return;
            }
            if (c != _uworld) {
                uint64_t old = _uworld;
                _uworld = c;
                _slotBadN = 0;
                jfWorldForget();
                jfCamEverReset();
                jfWorldSetCurWorld(c);       // ★ v228.39：可见性要用它的 GameState 时间
                [[NSUserDefaults standardUserDefaults] setObject:@(c) forKey:kLastUWorldKey];
                [self logLine:@""
                            @"0x%llX（旧 0x%llX）；相机/GameState 不通就等（12 秒上限）",
                            (unsigned long long)c, (unsigned long long)old];
            }
            return;
        }
        // 否决记录 5 秒过期：换图瞬间新世界可能还没成型，验失败一次不能把它永久拉黑
        CFAbsoluteTime nowT = CFAbsoluteTimeGetCurrent();
        BOOL bad = NO;
        for (int k = 0; k < _slotBadN; k++) {
            if (_slotBad[k] == c && (nowT - _slotBadT[k]) < 5.0) { bad = YES; break; }
        }
        if (bad) continue;

        // ★ v213.25 采用条件（按直装版 GetUWorld 的宽松度走，但用更硬的 UObject 头）：
        //   槽里读出来的是**真 UObject**（vt / ClassPrivate 都落在 __DATA.__const）就采用，
        //   **不要求"相机此刻通"** —— 相机不通是"这一帧画不了"的状态，不是"世界是假的"。
        //   log 8 就是拿相机当闸 → 槽里明明有真值也被拒 → world 永远 0。
        // ★ v218.6：判定抽成 jfWorldPickFromDiag()（纯函数、有单测），三种结果：
        //   ACCEPT=采用 / WAIT=再看一帧（不拉黑）/ REJECT=拉黑 5 秒
        BOOL use = NO;
        {
            JFWorldDiag vd;
            memset(&vd, 0, sizeof(vd));
            jfWorldScore(c, &vd);
            jfwPick pk = jfWorldPickFromDiag(&vd, 0);
            if (pk == JFW_PICK_REJECT) {
                int valOK = [self validateUWorld:c] ? 1 : 0;
                pk = jfWorldPickFromDiag(&vd, valOK);
            }
            if (pk == JFW_PICK_ACCEPT) {
                use = YES;
            } else if (pk == JFW_PICK_WAIT) {
                // 换图瞬间：世界还没成型。**不拉黑**，下一帧接着试，
                // 否则就是历史上那个"换图后 5 秒抓不到世界"的老毛病。
                static CFAbsoluteTime sWaitLog = 0;
                CFAbsoluteTime wn = CFAbsoluteTimeGetCurrent();
                if (wn - sWaitLog > 3.0) {
                    sWaitLog = wn;
                    [self logLine:@""];
                }
                return;
            }
        }
        if (!use) use = [self validateUWorld:c];
        if (use) {
            uint64_t old = _uworld;
            _uworld = c;
            _slotBadN = 0;
            jfWorldForget();                            // 布局缓存按旧 world 算的，作废
            [[NSUserDefaults standardUserDefaults] setObject:@(c) forKey:kLastUWorldKey];
            static CFAbsoluteTime g_lastSlotLog = 0;
            CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
            if (t - g_lastSlotLog > 0.5) {
                g_lastSlotLog = t;
                [self logLine:@"",
                        (unsigned long long)old, (unsigned long long)c];
            }
            return;
        }
        if (_slotBadN < 4) { _slotBad[_slotBadN] = c; _slotBadT[_slotBadN] = nowT; _slotBadN++; }
        else { _slotBad[0] = c; _slotBadT[0] = nowT; }   // 满了就顶掉最老的
    }
}

// ★ v213.19：世界失效的**唯一**正确处理 = 丢掉 + 立刻同步重探槽（再交给后台猎手）。
//   为什么不再让 worldLooksBroken 当门：
//     UE 换图（大厅→对局 / 回大厅）会把 UWorld **整个重建**。旧指针释放后又被别的对象复用，
//     于是 world+0x1C0 读出来的 obj 依然"像个指针"，obj+0x2E8 读出来是别的字段
//     （log 4 里就是 Num=123811444 / data=1）。任何"字段形态"判据都有概率放过它，
//     而**相机连续读不出来本身就是死世界的直接证据** —— 不需要二次证明。
//   探槽是毫秒级（GWorld 槽里存的就是最新 UWorld，换图后游戏自己会更新它），
//   所以这里同步探一次；探不到才交给后台猎手（1.5s 一轮）。
//   返回 YES = 已经拿到新世界，可以立刻接着画。
- (BOOL)dropWorldAndRefind {
    uint64_t old = _uworld;

    // ★ v226.9：**丢世界之前必过健康度**，这是"刚 LoadMap 那几秒白等"的根治点。
    //   health==1（真 UWorld + GameState 还没复制下来）：保留，不丢、不重找。
    //   相机此刻读不出来是必然的（相机在 PC 上，PC 还没拿到），等 GameState 到了相机自然通。
    //   但**不能无限等**：如果 45 秒过去 +0x1C0 还是 0，多半是我们认错对象了 → 允许丢。
    if (old) {
        int hp = jfWorldHealth(old);
        if (hp == 1) {
            static uint64_t   sWaitWorld = 0;
            static CFAbsoluteTime sWaitSince = 0;
            CFAbsoluteTime tn = CFAbsoluteTimeGetCurrent();
            if (sWaitWorld != old) { sWaitWorld = old; sWaitSince = tn; }
            if (tn - sWaitSince < 45.0) {
                static CFAbsoluteTime sWaitLog = 0;
                if (tn - sWaitLog > 5.0) {
                    sWaitLog = tn;
                    [self logLine:@""
                                @"→ **保留世界，继续等**，不丢不重找",
                                (unsigned long long)old, tn - sWaitSince];
                }
                return NO;
            }
            [self logLine:@"",
                    (unsigned long long)old, tn - sWaitSince];
            sWaitWorld = 0;
        }
        [self logLine:@"",
                (unsigned long long)old];
    }
    _uworld = 0;
    _forcedUWorld = 0;
    g_gameStateDirect = 0;
    jfWorldForget();
    jfWorldTeamSrcReset();      // ★ v218.4：换了世界就重新判定队伍字段来源
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:kLastUWorldKey];
    [[NSUserDefaults standardUserDefaults] synchronize];

    if (!_attached || !_mainBase) {
        [self startWorldHunt];
        return NO;
    }

    // ★ v213.23：**只重读槽**。以前这里还会 probeKnownSlots 另找一个世界，
    //   结果"槽里的 A"和"探到的 B"每 120 帧互相顶，两个相机都不通 → 死循环（log 7）。
    //   直装版只信槽，这里也一样：槽变了就用新的，槽没变就安静等游戏写。
    _slotBadN = 0;                       // 允许重新验收同一个槽值
    CFTimeInterval t0 = CFAbsoluteTimeGetCurrent();
    [self syncWorldFromSlot];
    if (_uworld) {
        [self logLine:@"",
                (unsigned long long)_uworld, (CFAbsoluteTimeGetCurrent() - t0) * 1000.0];
        return YES;
    }
    [self logLine:@""];
    if (!old) [self startWorldHunt];
    return NO;
}

// ★ v213.7：游戏重启/被杀重开后，g_vmMap 会变成旧进程的野指针 —— 读通道全是失败。
//   这里按 pid 比对，发现变了就重新 stepAttach（只读内核，不注入游戏）。
- (BOOL)reattachIfNeeded {
    if (!_ready) return NO;
    NSString *nmX = nil;
    uint64_t proc = [self findGameProcLoose:&nmX];
    if (!proc || !ds_isvalid(proc)) return NO;
    int pid = off_proc_p_pid ? (int)ds_kread32(proc + off_proc_p_pid) : 0;
    if (!pid) return NO;
    if (_codevPid == pid) return NO;
    [self logLine:@"", _codevPid, pid];
    jfWorldResetAll();          // ★ v245：旧进程的 ASC/名字/骨骼/相机缓存全部作废
    if ([self stepAttach]) {
        // ★ v247：新进程的主镜像必须重扫（base/slide 都变了）
        [self findMainImage];
        // ★ v244：重挂成功后，把 ESP 的旧缓存/宿主叠层也一起重臂 ——
        //   只换读通道不够：槽、骨骼缓存、SpringBoard 画布都可能还停在上一局。
        [[JFESP shared] lifecycleForeground:YES];
        jfHostForceNextFrame();
    }
    return YES;
}

// ══════════════════════════════════════════════════════════════════
// ★ v223.2：**自动挂载驾驶（AutoPilot）** —— 用户要的"全面化"：
//   起爆前后、游戏开不开都无所谓；悬浮球一开就能用；
//   游戏一起来（后台检测到 CodeV 进程）→ 自动挂载 + 自动找世界 + 自动开始画；
//   游戏退出 → 自动摘掉，球还在，等下次游戏起来再自动挂回来。
//
//   设计约束：
//     · 只在 KRW 已就绪时自动挂载（没起爆就没有读通道，挂了也读不到，白折腾）；
//     · 每 1.5 秒一轮，成本 = 一次 procbyname（几十微秒）；
//     · 不碰 SpringBoard 注册（那是 ESP 的事，保证"球自己能活"）。
// ══════════════════════════════════════════════════════════════════
// ══════════════════════════════════════════════════════════════════
// ★ v225.0：**绘制链路体检报告**（一条直线，卡在哪一眼就看出来）
//
//   用户的实际流程：起爆成功 → 开悬浮球 → 进游戏 → 开绘制 → 进对局要立刻出框。
//   所以这里把整条链拆成 9 步，每步打 ✅/⛔ + 关键值，状态变化时打一次（不刷屏）。
//   以后不需要任何人去翻几十行日志对号 —— 直接把这一段贴出来就行。
// ══════════════════════════════════════════════════════════════════
- (void)logChainReport:(NSString *)why {
    static unsigned long long sLastSig = 0;
    unsigned long long sig = 0;
    int step = 0;                      // 走到第几步
    NSMutableString *body = [NSMutableString string];

    // 1 读通道
    BOOL memOK = jfMemReady();
    [body appendFormat:@" 1 读通道   %@ %@\n", memOK ? @"✅" : @"⛔",
        memOK ? @"页表翻译就绪" : [NSString stringWithUTF8String:jfMemLastDiag()]];
    if (memOK) step = 1;

    // 2 游戏进程
    BOOL pidOK = (_codevPid > 0);
    [body appendFormat:@" 2 游戏进程 %@ pid=%d\n", pidOK ? @"✅" : @"⛔（游戏没开？）", _codevPid];
    if (pidOK) step = 2;

    // 3 主镜像
    BOOL imgOK = (_mainBase != 0);
    [body appendFormat:@" 3 主镜像   %@ base=0x%llX\n", imgOK ? @"✅" : @"⛔", _mainBase];
    if (imgOK) step = 3;

    // 4 GWorld（加密槽 → cell → world）
    BOOL wOK = (_uworld != 0);
    [body appendFormat:@" 4 W 世界   %@ world=0x%llX\n", wOK ? @"✅" : @"⛔（还没找到）", _uworld];
    if (wOK) step = 4;

    // 5 GameState
    uint64_t gs = wOK ? jfWorldGameStateStripped(_uworld) : 0;
    BOOL gsOK = (gs > 0x100000000ULL);
    [body appendFormat:@" 5 GameState %@ 0x%llX\n", gsOK ? @"✅" : @"⛔（+0x1C0 读不到）", gs];
    if (gsOK) step = 5;

    // 6 玩家数组
    uint32_t arrNum = 0;
    uint64_t arrData = 0;
    if (gsOK) {
        uint64_t v = 0;
        if ([self kwRead:gs + 0x2E0 buf:&v len:8]) arrData = jfWorldDeref(v);   // Data 是数组指针，strip 一次
        uint32_t n = 0;
        if ([self kwRead:gs + 0x2E8 buf:&n len:4]) arrNum = n;
    }
    BOOL arrOK = (arrNum >= 1 && arrNum <= 256 && arrData > 0x100000000ULL);
    [body appendFormat:@" 6 玩家数组 %@ Num=%u Data=0x%llX\n", arrOK ? @"✅" : @"⛔", arrNum, arrData];
    if (arrOK) step = 6;

    // 7 玩家 0（pawn/root/坐标）
    uint64_t ps0 = 0, pawn0 = 0, root0 = 0;
    float pos0[3] = {0};
    if (arrOK) {
        uint64_t v = 0;
        if ([self kwRead:arrData buf:&v len:8]) ps0 = jfWorldDeref(v);
        if (ps0) {
            v = 0;
            if ([self kwRead:ps0 + 0x328 buf:&v len:8]) pawn0 = jfWorldDeref(v);
            if (pawn0) {
                v = 0;
                if ([self kwRead:pawn0 + 0x198 buf:&v len:8]) root0 = jfWorldDeref(v);
                if (root0) [self kwRead:root0 + 0x1F0 buf:pos0 len:12];
            }
        }
    }
    BOOL pOK = (pawn0 > 0x100000000ULL && root0 > 0x100000000ULL &&
                isfinite(pos0[0]) && fabsf(pos0[0]) < 2e6f);
    [body appendFormat:@" 7 玩家0    %@ PS=0x%llX pawn=0x%llX pos=(%.0f,%.0f,%.0f)\n",
        pOK ? @"✅" : @"⛔", ps0, pawn0, (double)pos0[0], (double)pos0[1], (double)pos0[2]];
    if (pOK) step = 7;

    // 8 相机
    float cl[3] = {0}, cr[3] = {0}, cf = 0;
    BOOL camOK = [self readCameraLoc:cl rot:cr fov:&cf];
    [body appendFormat:@" 8 相机     %@ FOV=%.1f loc=(%.0f,%.0f,%.0f)\n",
        camOK ? @"✅" : @"⛔（看 [相机链] 断点）", (double)cf,
        (double)cl[0], (double)cl[1], (double)cl[2]];
    if (camOK) step = 8;

    // 9 投影（用玩家 0 试算一次屏幕坐标）
    BOOL projOK = NO;
    float sx = 0, sy = 0;
    if (camOK && pOK) {
        float th = tanf(cf * 0.5f * (float)M_PI / 180.f);
        if (th > 0.01f) {
            float W = 874.f, H = 402.f;
            if (jfW2S(pos0, cl, cr, th, th * H / W, W, H, &sx, &sy, NULL)) {
                projOK = (sx > -W && sx < 2 * W && sy > -H && sy < 2 * H);
            }
        }
    }
    [body appendFormat:@" 9 投影     %@ 屏幕=(%.0f,%.0f)\n", projOK ? @"✅" : @"⛔（相机有了但投影不出）", (double)sx, (double)sy];
    if (projOK) step = 9;

    sig = (unsigned long long)step * 1000000007ULL ^ (gs * 31) ^ (uint64_t)(camOK ? 1 : 2) ^ (arrNum << 8);
    if (sig == sLastSig) return;      // 状态没变，不刷
    sLastSig = sig;

    [self logLine:@"", why ?: @"-", step];
    for (NSString *ln in [body componentsSeparatedByString:@"\n"]) {
        if (ln.length) [self logLine:@"", ln];
    }
    if (step >= 9)      [self logLine:@""];
    else if (step >= 8) [self logLine:@""];
    else if (step >= 6) [self logLine:@""];
    else if (step == 5 || step == 4) {
        [self logLine:@""
                    @"看 [槽验] 里 +0x1C0 的值是不是堆地址（0x13…/0x30…）", step];
    } else if (step <= 3) {
        [self logLine:@"", step];
    }
    [self logLine:@""];
}

- (void)autoPilotTick {
    @autoreleasepool {
        if (!_ready) {
            // ★ v246：**不重提权也能自愈**。游戏退出/切后台后 ds 的 ready 可能掉；
            //   KRW 原语已经 stash 在 launchd，recover_krw_primitives 能把它取回来。
            //   取回来就继续走，等于"免重提权"。
            static BOOL sKrwTry = NO;
            if (!sKrwTry) {
                sKrwTry = YES;
                if (recover_krw_primitives()) {
                    _ready = ds_is_ready();
                    if (_ready) [self logLine:@""];
                }
            }
            if (!_ready) return;                   // 没起爆：什么都不做（球/菜单照常用）
        }

        static int sLastPid = 0;
        static CFAbsoluteTime sLastTry = 0;
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();

        // ★ v225.2：**每一轮都试一次跨进程球注册**（不管游戏开没开、功能开没开）。
        //   用户反馈"必须开功能才跨进程" —— 因为起爆成功那次注册常因 SB 未就绪失败，
        //   而失败后只有"检测到游戏"才会再试。现在每 5 秒无条件试一次（自带退避）。
        // ★ v228.17：**限次数！** 用户实机"一进对局就注销屏幕"，连挂两次。
        //   根因就是这里：起爆后每 5 秒无条件往 SpringBoard 发一次注册，
        //   每次失败都是在 SB 里把 SBSAccessibilityWindowHostingController 建一半，
        //   叠几次 SB 就挂了 → 注销屏幕。进对局时 autoPilot 跑得最勤，正好撞上。
        //   现在：最多试 6 次（30 秒），之后彻底停手，交给"开球/回前台"两个用户动作触发。
        // ★ v230.7：**彻底停掉 autoPilot 里的自动球注册**。
        //   这段返回是"一进对局就注销屏幕"的根源（v228.17 的注释原话：
        //   "每次失败都是在 SB 里把 SBSAccessibilityWindowHostingController 建一半，
        //    叠几次 SB 就挂了 → 注销屏幕"）。限 6 次只是延缓：App 重启几次又攒满，
        //   起爆后再撞上批量注册就注销。
        //   现在只由两个**用户动作**触发注册：点圆开球、起爆流程里那一次。
        (void)0;

        NSString *nmX = nil;
        uint64_t proc = [self findGameProcLoose:&nmX];
        int pid = 0;
        if (proc && ds_isvalid(proc) && off_proc_p_pid) pid = (int)ds_kread32(proc + off_proc_p_pid);

        if (!pid) {
            // 游戏没在跑
            if (_attached) {
                _attached = NO;
                _uworld = 0;
                _codevPid = 0;
                _camPawn = 0;
                jfWorldForget();
                jfWorldResetAll();   // ★ v245：下次进游戏从零开始
                [[JFESP shared] clearDrawingAfterGameGone];   // ★ v249：立刻清掉残留画布
                [self stopWorldHunt];
                [self logLine:@""
                            @"下次游戏起来会自动再挂）"];
            }
            sLastPid = 0;
            return;
        }

        // 游戏在跑
        [self logChainReport:@"自动巡检"];
        // ★ v223.3：**检测到游戏 pid 就自动把跨进程球挂上**（用户要的"不用开功能才挂"）。
        //   球注册只需要 CAContext，不需要 KRW；用非强制模式（自带退避），
        //   所以就算 SB 一时不给，也不会反复折腾它。
        {
            static CFAbsoluteTime sBallT = 0;
            if ((now - sBallT) > 5.0) {
                sBallT = now;
                [[JFESP shared] ballRegTick:@"检测到游戏（自动）" force:NO];
            }
        }
        // ★ v230.29：**"已挂好了"也要看世界还在不在**（用户要的人性化逻辑）。
        //   以前只要 `_attached && _codevPid == pid` 就直接 return ——
        //   游戏重启后如果 pid 被复用、或者世界被 GC/换图，我们就"挂着但永远没世界"，
        //   表现就是"第二次不工作，得手动全部停止再来一次"。
        //   现在：已挂但 3 秒还没世界 → 自动重新后台找；世界在就静默。
        if (_attached && _codevPid == pid) {
            // ★ 回滚到 v230.39：这里不再自动重启猎手（扫堆重读会把内核搅脏 → 注销）
            return;
        }
        if (_codevPid && _codevPid != pid) {
            // ★ v230.47：**pid 变了就当成"重新起爆"来清**（用户实测：重新起爆能画，重进游戏不能）。
            //   只清 _uworld 不够 —— 相机链、本地 pawn、骨骼映射、槽都还指着旧进程的内存，
            //   于是"挂上了、但一个框不画"。这里把进程相关的一切都作废。
            [self logLine:@"",
                        _codevPid, pid];
            _uworld = 0;
            jfWorldForget();
            jfWorldResetAll();      // ★ v245
        }

        // 进程变了 / 还没挂 → 挂一次（10 秒内不重复尝试，避免游戏加载中反复打断）
        if ((now - sLastTry) < 10.0 && sLastPid == pid) return;
        sLastPid = pid;
        sLastTry = now;

        [self logLine:@"", pid,
            (_attached ? @"（进程变了，重挂）" : @"")];
        if ([self stepAttach]) {
            // ★ v248：新进程的主镜像**立刻**重扫（stepAttach 已经把 _mainBase 清了），
            //   不等猎手 cycle%4。这一步把 base/slide/镜像范围都按新 vm_map 重算。
            [self findMainImage];
            // ★ v260：**每次自动挂载都清 ESP 的旧缓存/宿主画布**。
            //   只在 reattachIfNeeded 清不够：游戏重启常走 autoPilot 的 stepAttach 这条路，
            //   旧 pawn 的骨头缓存被新 pawn 地址复用 → 幽灵框/突脸大框。
            [[JFESP shared] lifecycleForeground:YES];
            jfHostForceNextFrame();
            [self logLine:@""];
            [self startWorldHunt];
            [self logChainReport:@"挂载成功"];
        } else {
            [self logLine:@""
                        @"同时球和菜单不受影响"];
        }
    }
}

- (void)startAutoPilot {
    static int sStarted = 0;
    if (sStarted) return;
    sStarted = 1;
    dispatch_queue_t q = dispatch_queue_create("jf.autopilot", DISPATCH_QUEUE_SERIAL);
    dispatch_source_t tm = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    uint64_t iv = (uint64_t)(1.5 * NSEC_PER_SEC);
    dispatch_source_set_timer(tm, dispatch_time(DISPATCH_TIME_NOW, iv), iv, iv / 4);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(tm, ^{ [weakSelf autoPilotTick]; });
    dispatch_resume(tm);
    [self logLine:@""];
}

- (void)startWorldHunt {
    // ★ v163：改成「代号 + 原子标志」。老写法有三个坑：
    //   ① clearRuntimeCache 把 g_huntStop 立起来之后，旧线程还没退出（还在 sleep 1.5s），
    //      g_hunting 仍是 1 → 新一轮想启动直接被这里挡掉，于是整场都没人找了；
    //   ② 就算硬启动，g_huntStop 被新线程清成 0，旧线程的 while 又变成真 → 两条猎手同时在跑，
    //      互相切读目标（就是那堆「读玩家 0 条」）；
    //   ③ g_hunting 的检查/置位本身不是原子的。
    //   现在每启一轮 gen+1，旧线程看到代号变了就自己退；退出时也只清自己那一代。
    if (__atomic_load_n(&g_hunting, __ATOMIC_SEQ_CST)) {
        [self logLine:@""];
        return;
    }
    const int myGen = __atomic_add_fetch(&g_huntGen, 1, __ATOMIC_SEQ_CST);
    __atomic_store_n(&g_hunting, 1, __ATOMIC_SEQ_CST);
    g_huntStop = 0;
    [self logLine:@""];
    [self logLine:@""];

    dispatch_queue_t q = dispatch_queue_create("jf.worldhunt", DISPATCH_QUEUE_SERIAL);
    __weak JFCore *weakSelf = self;
    dispatch_async(q, ^{
        JFCore *me = weakSelf;
        if (!me) return;
        int cycle = 0;
        CFTimeInterval t0 = CFAbsoluteTimeGetCurrent();

        while (!g_huntStop && __atomic_load_n(&g_huntGen, __ATOMIC_SEQ_CST) == myGen) {
            // ★ v163：主镜像没定位上（vm_map 遍历偶尔失败）时猎手自己补一次 ——
            //   以前 _mainBase=0 之后探槽直接返回 0，整轮永远找不到世界，界面也不说原因。
            if (!me->_mainBase && (cycle % 4) == 0) [me findMainImage];   // ★ v214.3：12s → 6s
            if ([me reattachIfNeeded]) { /* 已重新挂载，下一轮继续 */ }
            if (![me attachedNow]) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [me logLine:@""];
                });
                break;
            }

            // 已经有世界 + 它还有效 → 直接收工
            // ★ v226.9：**"验不过"不等于"该丢"**。
            //   真 UWorld + GameState 还没复制（+0x1C0==0）时 validateUWorld 必然不过
            //   （它看相机/数组），但世界是对的 —— 以前这里直接 `me->_uworld = 0`，
            //   把好端端的世界丢掉重新找，找回来还是同一个（还是 0）→ 死循环。
            //   现在只丢"健康度 0"的世界；健康度 1（等 GameState）保留并直接收工。
            if (me->_uworld) {
                BOOL om = g_jfwMute; g_jfwMute = YES;
                BOOL ok = [me validateUWorld:me->_uworld];
                g_jfwMute = om;
                if (ok) break;
                int hp = jfWorldHealth(me->_uworld);
                if (hp >= 1) {
                    // 1 = world 是真的、GameState 还没到；2 = GameState 正常（只是相机这一帧不通）
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [me logLine:@""
                                    @"（GameState/相机到了自然就画）",
                                    (unsigned long long)me->_uworld, hp];
                    });
                    break;
                }
                me->_uworld = 0;
            }

            // ① 静默探槽（每 1.5s）；每 4 轮带一次"二跳探槽"
            //    ★ SpringBoard 操作期间让路：读通道的目标 vm_map 是全局单值，
            //      我们一读 CodeV 就把目标抢走，SB 那边下一次读就会读错 →
            //      远程调用返回值变成 0（`[obj init] = 0x0` 就是这么来的）。
            if (g_sbBusy) { usleep(300 * 1000); continue; }
            // v214.2 原样：静默探槽
            uint64_t u = [me probeKnownSlotsVerbose:NO twoHop:(cycle % 4) == 0];

            // ★ v265：**后台自动全段扫描已删除**（用户：别乱加扫描逻辑，一跑就注销屏幕）。
            //   一次 __DATA 全扫 = 24MB 页表翻译，核心/系统压力大；只保留 7 次读的静默探槽。
            //   真要全扫，用户自己点「只找世界」（手动动作，自己承担）。

            if (u) {
                me->_uworld = u;
                [[NSUserDefaults standardUserDefaults] setObject:@(u) forKey:kLastUWorldKey];
                [[NSUserDefaults standardUserDefaults] synchronize];
                CFTimeInterval dt = CFAbsoluteTimeGetCurrent() - t0;
                dispatch_async(dispatch_get_main_queue(), ^{
                    [me logLine:@"",
                            u, cycle, dt];
                    [me dumpPlayers];
                });
                // ★ v202：找到世界就**自己收尾**（挂 SpringBoard 通道 + 按当前开关决定要不要开画）。
                //   以前这里写的是"下一步：点「悬浮窗」→「开ESP」"—— 那两个按钮 v184 就删了，
                //   于是"后台自动找到世界"这条路永远停在日志上，用户开了绘制也不生效。
                //   autoFinish 内部有"功能全关 → 先不建窗"的门控，所以这里调它是安全的。
                [me autoFinish:u];
                break;
            }

            if (cycle && cycle % 20 == 0) {
                CFTimeInterval dt = CFAbsoluteTimeGetCurrent() - t0;
                dispatch_async(dispatch_get_main_queue(), ^{
                    [me logLine:@"",
                            cycle, dt];
                });
            }

            cycle++;
            // ★ v214.4：1.5s → 0.5s。一次探槽只有 7 次内核读（微秒级），
            //   1.5 秒一轮意味着"世界通了以后最多还要等 1.5 秒才出框"，
            //   而 jf_run 12 里用户等了 40 秒。0.5 秒一轮，代价可以忽略。
            usleep(1500 * 1000);   // ★ v216.1 SAFE：回到 v214.2 的 1.5 秒
        }

        // ★ v163：只清自己那一代的标志（新一代猎手已经在跑的话别把它的互斥清掉）
        if (__atomic_load_n(&g_huntGen, __ATOMIC_SEQ_CST) == myGen) {
            __atomic_store_n(&g_hunting, 0, __ATOMIC_SEQ_CST);
        }
        if (g_huntStop && __atomic_load_n(&g_huntGen, __ATOMIC_SEQ_CST) == myGen) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [me logLine:@""];
            });
        }
    });
}

// 把读通道目标钉到 SpringBoard（造视图/改属性之前必须做）
// ★ v163：切目标必须和「切目标+读」用同一把读锁（g_rdLock）。
//   以前这里直接 jfMemSetTargetVM，正好撞上另一条线程在锁里做「切好目标 + 一大串读」：
//   目标中途被换掉，读的就是另一个进程的 pmap → 页表走出来的物理页是别人的 /
//   甚至没映射 → 读到垃圾地址、内核 BADACCESS → SpringBoard 注销重启。
- (BOOL)pinSpringBoardTarget {
    // ★ v197：先按 pid 判一遍"这是不是现在这个 SpringBoard 的 vm_map"
    {
        int prevPid = g_sbVMPid;
        if (jfSBVMRefreshIfPidChanged() && prevPid != 0)
            [self logLine:@"",
                        prevPid, g_sbVMPid];
    }
    if (!g_sbVMMap || !ds_isvalid(g_sbVMMap)) {
        uint64_t proc = procbyname("SpringBoard");
        if (proc && ds_isvalid(proc)) {
            uint64_t task = proc_task(proc);
            if (ds_isvalid(task)) {
                g_sbVMMap = task_get_vm_map(task);
                if (off_proc_p_pid) g_sbVMPid = (int)ds_kread32(proc + off_proc_p_pid);
            }
        }
    }
    if (!g_sbVMMap || !ds_isvalid(g_sbVMMap)) return NO;
    pthread_mutex_lock(&g_rdLock);
    BOOL ok = jfMemSetTargetVM(g_sbVMMap) ? YES : NO;
    pthread_mutex_unlock(&g_rdLock);
    return ok;
}

// 用完切回 CodeV
- (void)pinCodeVTarget {
    if (!g_vmMap || !ds_isvalid(g_vmMap)) return;
    pthread_mutex_lock(&g_rdLock);          // ★ v163：同上，切目标不持锁 = 读到别人进程
    jfMemSetTargetVM(g_vmMap);
    pthread_mutex_unlock(&g_rdLock);
}

// RemoteCall 返回 0（被用废）时：丢掉重建一个，让调用方重试一次
// ── v153：CodeV 的 RemoteCall（触摸注入必需）──
// 以前整条链是"零注入"（只用页表读），所以 g_rc 一直是 nil。
// 触摸自瞄要在游戏进程里调 UIKit，必须有一条 CodeV 的远程调用通道。
// 代价：RemoteCall 会在游戏里建一条线程 —— 这是唯一能做触摸注入的代价，日志里明说。
// ── v156：干净收尾 ────────────────────────────────────────────────
// 起爆之后内核被改过、KRW socket 挂在本进程、SpringBoard 那边还留着
// RemoteCall 的异常端口和线程状态。**本进程被划掉/被系统杀**时，
// 这些东西来不及还原 → SpringBoard 卡死/崩溃 → 注销。
// 所以退出前先：停 ESP → 销毁 SpringBoard RemoteCall（把线程状态还回去）。
- (void)destroySpringBoardRC {
    if (!g_rcSB) return;
    [g_rcSB destroyRemoteCall];
    g_rcSB = nil;
    g_sbHostWindow = 0;
    g_sbHostView = 0;
    // ★ v197：通道都没了，vm_map 也别留着（下次 pin 会重新取当前 SpringBoard 的）
    g_sbVMMap = 0;
    g_sbVMPid = 0;
    [self logLine:@""];
}

- (void)shutdownClean {
    [[JFESP shared] stop];
    // ★ v203：**不再销毁 SpringBoard 的 RemoteCall**。
    //   destroyRemoteCall 要在 SB 里拆掉我们那条线程/异常端口，拆不干净就是
    //   "点「全部停止」→ 从后台划掉 app → 注销"。通道留着只是没人用，
    //   系统回收比我们硬拆安全得多（和"远程视图不 release"是同一个道理）。
    // [self destroySpringBoardRC];   ← 保留函数，但全部停止不再调用
    jfMarkStage("shutdown:soft");
    [self logLine:@""];
    [self logLine:@""];
    [self logLine:@""];
}

// ★ v273：**游戏内掩体判断**（新版 1.26 的整数 ABI 入口）。
//   2026-11-30 IDA 实证（base 0x100000000）：
//     sub_102248218(base+0x2248218)：__int64 f(observerActor, float* start, float* end,
//                                              uint8 channel, params*)
//        内部自己 GetWorld()（vtable+352）→ sub_1062C50E4 → sub_1062B77BC；
//        返回 0 = 射线没打到（看得见），非 0 = 打到了（被挡）。
//     sub_1062A058C(base+0x62A058C)：params 构造器 (params, FName tag, ?, uint8, ignoredActor)
//     sub_1062A5794(base+0x62A5794)：AddIgnoredActor(params, actor)
//   浮点 ABI 的 LineOfSightTo 跨进程调不了（RemoteCall 只写 x0-x7），
//   但这条收的是 float*，把 start/end 写进目标 scratch 就能调。
static uint64_t g_coverScratch = 0;   // 目标进程里的一页 RW scratch
static int g_coverSig = 0;            // 0=没验 1=通过 2=不通过
static int g_coverFuse = 0;           // 连续失败次数，3 次熔断

- (int)coverLosFrom:(const float[3])from to:(const float[3])to2
           localPawn:(uint64_t)local targetPawn:(uint64_t)target {
    if (!_ready || !_attached || !_mainBase) return -1;
    if (!local || !target) return -1;
    if (g_coverSig == 2) return -1;
    if (![self ensureCodeVRC]) return -1;
    RemoteCall *rc = g_rc;
    if (!rc || rc.pid <= 0 || !rc.trojanMem) return -1;

    if (g_coverSig == 0) {
        static const uint8_t s1[8] = {0xff,0xc3,0x05,0xd1,0xfc,0x6f,0x12,0xa9};
        static const uint8_t s2[8] = {0x1f,0x10,0x00,0xf9,0x1f,0x28,0x00,0xb9};
        uint8_t g1[8] = {0}, g2[8] = {0}, g3[8] = {0};
        BOOL ok = jfMemRead(_mainBase + 0x2248218, g1, 8) && memcmp(g1, s1, 8) == 0;
        ok = ok && jfMemRead(_mainBase + 0x62A058C, g2, 8) && memcmp(g2, s2, 8) == 0;
        ok = ok && jfMemRead(_mainBase + 0x62A5794, g3, 8);   // AddIgnoredActor 只验可读
        g_coverSig = ok ? 1 : 2;
        [self logLine:@"", ok ? @"✅" : @"⛔ 不符 → 整体关闭"];
        if (!ok) return -1;
    }

    if (!g_coverScratch) {
        void *mmapFn = dlsym(RTLD_DEFAULT, "mmap");
        if (!mmapFn) return -1;
        uint64_t p = RemoteArbCallWithTimeout(100, rc, (void *)mmapFn, 0, 0x4000,
                                              PROT_READ | PROT_WRITE,
                                              MAP_PRIVATE | MAP_ANON, (uint64_t)-1, 0);
        if (!p || p == UINT64_MAX) return -1;
        g_coverScratch = p;
        [self logLine:@"", (unsigned long long)p];
    }

    uint64_t paramsAddr = g_coverScratch + 0x000;
    uint64_t startAddr  = g_coverScratch + 0x200;
    uint64_t endAddr    = g_coverScratch + 0x210;
    if (![rc remote_write:startAddr from:from size:12]) return -1;
    if (![rc remote_write:endAddr   from:to2  size:12]) return -1;

    uint64_t fnCtor = _mainBase + 0x62A058C;
    uint64_t fnAdd  = _mainBase + 0x62A5794;
    uint64_t fnLos  = _mainBase + 0x2248218;

    // params: FName=0, a3=0, a4=1(trace complex), a5=0
    uint64_t ctor = RemoteArbCallWithTimeout(100, rc, (void *)fnCtor,
                                             paramsAddr, 0, 0, 1, 0);
    if (ctor != paramsAddr) { if (++g_coverFuse >= 3) g_coverSig = 2; return -1; }
    RemoteArbCallWithTimeout(100, rc, (void *)fnAdd, paramsAddr, local, 0);
    RemoteArbCallWithTimeout(100, rc, (void *)fnAdd, paramsAddr, target, 0);

    uint64_t r = RemoteArbCallWithTimeout(100, rc, (void *)fnLos,
                                          local, startAddr, endAddr, 3, paramsAddr);
    if (r == UINT64_MAX) { if (++g_coverFuse >= 3) g_coverSig = 2; return -1; }
    g_coverFuse = 0;
    return (r == 0) ? 0 : 1;
}

- (BOOL)ensureCodeVRC {
    NSString *nmX = nil;
    uint64_t proc = [self findGameProcLoose:&nmX];
    if (!proc || !ds_isvalid(proc)) {
        [self logLine:@""];
        return NO;
    }
    int pid = off_proc_p_pid ? (int)ds_kread32(proc + off_proc_p_pid) : 0;
    if (g_rc && pid && g_rc.pid == pid) return YES;

    [self logLine:@""];
    g_rc = nil;
    g_rc = [[RemoteCall alloc] initWithProcess:@"CodeV" useMigFilterBypass:YES];
    if (!g_rc) {
        [self logLine:@"", [RemoteCall lastInitError] ?: @"(无信息)"];
        return NO;
    }
    [RemoteCall setSafeReader:jfSafeReadForVM];
    [self logLine:@"", g_rc.pid];
    {
        static int sCapLogged = 0;
        if (!sCapLogged) {
            sCapLogged = 1;
            char cap2[400] = {0};
            jfWorldCapabilities(cap2, sizeof(cap2));
            [self logLine:@"", [NSString stringWithUTF8String:cap2]];
        }
    }
    return YES;
}

// ★ v217.0：**SpringBoard RemoteCall 全局只允许建一次，失败就永远不建**。
//   jf_run 4 只有 11 行，其中 5 行是 `[RC] 重建 SpringBoard 失败`，然后整机注销。
//   建 RemoteCall = 挂起 SB 的一条线程 + 设异常端口 + 在里面跑代码。失败时那条线程
//   可能停在半路，SpringBoard 直接被看门狗判死 → 就是"注销屏幕"。
//   一次就够：成不成都不再试。功能上少的是"悬浮球显示在桌面/别人 app 上"，
//   这个代价远比注销小。
static int g_rcSB_Tries = 0;
static int g_rcSB_Dead = 0;
static double g_rcSB_LastT = 0;
- (BOOL)rebuildSpringBoardRC {
    if (g_rcSB_Dead) return NO;
    // ★ v217.2：**启动那一下失败很正常**（SpringBoard 刚被我们的窗口折腾过）。
    //   jf_run 8：第 1 次就失败 → 被"之后不再尝试"永久判死 → 后面所有注册全失败
    //   →「球只在 app 内可见」「画不会显示」。这不是 SB 坏了，是我们下手太早。
    //   现在：最多 8 次、每次至少隔 3 秒，8 次都失败才认死。
    // ★ v217.6：这里的上限以前写成了 1000000（注释说 8 次）——等于"每 3 秒无限重试"。
    //   每次失败都要挂 SB 一条线程 + 设异常端口，这正是整机注销的来源之一。
    //   现在真按 8 次算，而且退避：3s → 6s → 12s → …（上限 60s）。
    if (g_rcSB_Tries >= 8) { g_rcSB_Dead = 1; return NO; }
    double tn = CFAbsoluteTimeGetCurrent();
    double backoff = 3.0;
    for (int i = 1; i < g_rcSB_Tries && i < 6; i++) backoff *= 2.0;
    if (backoff > 60.0) backoff = 60.0;
    if (g_rcSB_Tries > 0 && (tn - g_rcSB_LastT) < backoff) return NO;
    g_rcSB_LastT = tn;
    g_rcSB_Tries++;
    g_rcSB = nil;
    g_rcSB = [[RemoteCall alloc] initWithProcess:@"SpringBoard" useMigFilterBypass:YES];
    if (!g_rcSB) {
        [self logLine:@""];
        return NO;
    }
    [self logLine:@"", g_rcSB.pid];
    return YES;
}

- (void)stopWorldHunt {
    g_huntStop = 1;
    [self logLine:@""];
}

- (BOOL)stepLocate {
    [self logLine:@""];
    if (!_attached) { [self logLine:@""]; return NO; }

    if (!_mainBase) [self findMainImage];

    // ★ v226.9：手填 / 缓存里的地址**可能是上一版存进去的 cell**（旧版本把 cell 当 world 存过）。
    //   先归一化：cell → *(u64*)cell。归一不了就用原值，行为不变。
    uint64_t nf = 0; const char *nl = "?";
    if (_forcedUWorld && jfWorldResolveCandidate(_forcedUWorld, &nf, &nl)) _forcedUWorld = nf;

    // 0) 手填优先
    if (_forcedUWorld) {
        _uworld = _forcedUWorld;
        [self logLine:@"", _uworld];
        if ([self validateUWorld:_uworld]) {
            [self logLine:@""];
            [self dumpPlayers];
            return YES;
        }
        [self logLine:@""];
    }

    // 1) 上次记住的
    uint64_t last = [[[NSUserDefaults standardUserDefaults] objectForKey:kLastUWorldKey] unsignedLongLongValue];
    if (last) {
        // ★ v226.9：缓存里的也可能是 cell（历史版本写过），归一化后再验
        uint64_t lw = 0; const char *ll = "?";
        if (jfWorldResolveCandidate(last, &lw, &ll)) {
            if (lw != last) {
                [self logLine:@"",
                        (unsigned long long)last, (unsigned long long)lw];
            }
            last = lw;
        }
        [self logLine:@"", last];
        // ★ v213.24：记住的地址也要过"相机真的能读"这道闸 ——
        //   地址被游戏复用以后 validateUWorld 会假阳性，这就是"启动就用了一个假世界"。
        if ([self validateUWorld:last]) {
            _uworld = last;
            [self logLine:@""];
            [self dumpPlayers];
            return YES;
        }
        [self logLine:@""];
    }

    // 2) 已知全局槽
    _uworld = [self probeKnownSlots];
    if (_uworld && ![self worldCameraAlive:_uworld]) {
        // 探到了但相机此刻不通：留着（它就是槽里的真值），只是这一帧画不了
        [self logLine:@"",
                (unsigned long long)_uworld];
    }
    if (!_uworld) {
        // 3) 兜底扫描
        _uworld = [self scanForUWorld];
        if (_uworld && ![self worldCameraAlive:_uworld]) {
            [self logLine:@"", (unsigned long long)_uworld];
        }
    }

    if (!_uworld && g_gameStateDirect) {
        [self logLine:@""];
        [self dumpPlayers];
        return YES;
    }

    if (!_uworld) {
        [self logLine:@""];
        [self logLine:@""];
        [self startWorldHunt];
        return NO;
    }

    // ★ v214.4：**相机不通的世界绝不写进缓存**。
    //   jf_run 12 就是这么翻车的：探槽探到一个"指针形态对、但相机/玩家数组都是空"的
    //   假世界 → 存了缓存 → ESP 用这个假世界起画 → 6 秒后自己丢掉 → 再存一次假地址…
    //   整场都在这个循环里，一个框都出不来，而且下次开局还会拿这个假地址去"秒开"。
    if (![self worldCameraAlive:_uworld]) {

        [self startWorldHunt];
        return NO;
    }
    [[NSUserDefaults standardUserDefaults] setObject:@(_uworld) forKey:kLastUWorldKey];
    [self logLine:@"", _uworld];
    [self dumpPlayers];
    return YES;
}

#pragma mark - 读玩家

- (void)dumpPlayers {
    jfWorldHook();
    JFWorldDiag d;
    memset(&d, 0, sizeof(d));
    d.world = _uworld;
    if (jf_plausible(_uworld)) jfWorldScore(_uworld, &d);
    if (!jf_plausible(d.obj)) {
        if (jf_plausible(g_gameStateDirect)) {
            d.world = _uworld;                       // ProbeObj 内部会保留 world
            jfWorldProbeObj(g_gameStateDirect, &d);
        } else if (jf_plausible(_uworld)) {
            d.obj = jf_rd64(_uworld + jfwObjOff);
        }
    }
    if (jf_plausible(d.obj)) jfWorldRemember(_uworld, &d);
    if (!jf_plausible(d.obj)) {
        [self logLine:@""];
        return;
    }
    [self logLine:@"",
            (unsigned long long)d.obj, (unsigned long long)d.data, d.num, jfwObjOff];

    // ★ 如果宿主 +0x2E0/+0x2E8 那条（PC 版）不成立，就找 UE4 的 Actors 数组：
    //   world 本身 或 world+0x1C0（PersistentLevel）里，那个"元素全是 UObject"的 TArray。
    if (!d.arrOK || d.num == 0 || d.entriesOK == 0) {
        uint32_t dOff = 0, nOff = 0, num = 0;
        uint64_t data = 0;
        int uo = jfWorldProbeUObjArray(_uworld, 0x2000, &dOff, &nOff, &data, &num);
        [self logLine:@"",
                uo, dOff, nOff, num, (unsigned long long)data];
        if (uo <= 0 && jf_plausible(d.obj)) {
            uo = jfWorldProbeUObjArray(d.obj, 0x2000, &dOff, &nOff, &data, &num);
            [self logLine:@"",
                    (unsigned long long)d.obj, uo, dOff, nOff, num, (unsigned long long)data];
        }
        if (uo > 0) {
            d.arrOK = 1; d.arrDataOff = dOff; d.arrNumOff = nOff;
            d.data = data; d.num = num;
            [self logLine:@""];
        }
    }

    JFPlayerData ps[16];
    memset(ps, 0, sizeof(ps));
    int n = jfWorldPlayers(&d, ps, 16);
    char orig[16][64];
    memset(orig, 0, sizeof(orig));
    for (int i = 0; i < n && i < 16; i++) strncpy(orig[i], ps[i].name, 63);
    jfRepairNames(ps, n);      // ★ v137：双重编码的名字在这里回修
    for (int i = 0; i < n; i++) {
        JFPlayerData *p = &ps[i];
        // ★ v217.6：名字用 %s 打印 = 按系统编码解释 UTF-8 → 日志里全是
        //   "ÂîâÂ§™Èöæ‰∫Ü" 这种乱码。%@ 走 NSString 才有正确编码。
        NSString *nmStr = [NSString stringWithUTF8String:p->name] ?: @"";
        // ★ v217.6：把 pawn / RootComponent / Mesh 三跳的地址也打出来。
        //   "pawn 全是 0x1000 对齐" 这种异常一眼就能看见（正常堆对象不会都对齐到页）。
        uint64_t pRoot = p->pawn ? jf_rd64(p->pawn + 0x198) : 0;
        uint64_t pMesh = p->pawn ? jf_rd64(p->pawn + 0x328) : 0;
        // ★ v218.3：血量链也打出来（ASC 0x6E8 → AttributeBasic 1.26=0x2110 / 1.25=0x20F8）。
        //   两个都是反射记录实证过的；hp 读成 0 时能立刻分清是"人没血"还是"链断了"。
        uint64_t pAsc  = p->pawn ? jf_rd64(p->pawn + 0x6E8) : 0;
        uint64_t pAttr = pAsc ? (jf_rd64(pAsc + 0x2110) ?: jf_rd64(pAsc + 0x20F8)) : 0;
        [self logLine:@""
                       @"pos=(%.1f,%.1f,%.1f) pawn=0x%llX root=0x%llX mesh=0x%llX asc=0x%llX attr=0x%llX name=%@%@",
                i, p->team, p->agent, p->hp, p->hpMax, p->shield, p->shieldMax,
                p->weaponId, p->isBot, p->pos[0], p->pos[1], p->pos[2],
                (unsigned long long)p->pawn, (unsigned long long)pRoot, (unsigned long long)pMesh,
                (unsigned long long)pAsc, (unsigned long long)pAttr,
                nmStr, p->local ? @"  ←自己" : @""];
        if (i < 16 && orig[i][0] && strcmp(orig[i], p->name) != 0) {
            [self logLine:@"",
                    ([NSString stringWithUTF8String:orig[i]] ?: @""), nmStr];
        }
    }
    {
        uint64_t sOk = 0, sAb = 0, sRt = 0;
        jfWorldSnapStats(&sOk, &sAb, &sRt);
        // ★ v219.6：快照"作废次数"高 = 读通道在抖 / 一直换图；重读次数高 = 抖动但救回来了
        [self logLine:@"",
                    n, (unsigned long long)sOk, (unsigned long long)sAb, (unsigned long long)sRt];
    }
    // 名字诊断紧跟着名单再打一遍（往上翻找不到的那批，这里补上）
    jfWorldReplayNameDiag();
}

#pragma mark - 5. SpringBoard 悬浮窗

#pragma mark - SpringBoard 建窗（按原思路，稳版）

// 从 SpringBoard 自己已有的 window 上取一个「真的 UIWindowScene」。
// 上次崩的原因就是拿到了非 UIWindowScene 的对象去 initWithWindowScene:，
// 主线程抛未捕获异常 → SpringBoard 被杀 → 注销。
- (uint64_t)validWindowSceneWith:(RemoteCall *)rc app:(uint64_t)app {
    uint64_t clsScene = jfCls(rc, "UIWindowScene");

    // 路线 A：拿已有 window 的 windowScene（最可靠）
    uint64_t wins = jfMsg(rc, app, "windows", 0, 0, 0, 0);
    uint64_t wcount = wins ? jfMsg(rc, wins, "count", 0, 0, 0, 0) : 0;
    [self logLine:@"", wcount];
    for (uint64_t i = 0; i < wcount && i < 64; i++) {
        uint64_t w = jfMsg(rc, wins, "objectAtIndex:", i, 0, 0, 0);
        if (!jfPtrOK(w)) continue;
        uint64_t sc = jfMsg(rc, w, "windowScene", 0, 0, 0, 0);
        if (!jfPtrOK(sc)) continue;
        BOOL kind = clsScene ? (jfMsg(rc, sc, "isKindOfClass:", clsScene, 0, 0, 0) != 0) : NO;
        [self logLine:@"", i, w, sc, (int)kind];
        if (kind) return sc;
    }

    // 路线 B：connectedScenes 里挑一个类型对的
    uint64_t scenes = jfMsg(rc, app, "connectedScenes", 0, 0, 0, 0);
    if (scenes) {
        uint64_t arr = jfMsg(rc, scenes, "allObjects", 0, 0, 0, 0);
        uint64_t n = arr ? jfMsg(rc, arr, "count", 0, 0, 0, 0) : 0;
        [self logLine:@"", n];
        for (uint64_t i = 0; i < n && i < 32; i++) {
            uint64_t sc = jfMsg(rc, arr, "objectAtIndex:", i, 0, 0, 0);
            if (!jfPtrOK(sc)) continue;
            BOOL kind = clsScene ? (jfMsg(rc, sc, "isKindOfClass:", clsScene, 0, 0, 0) != 0) : NO;
            [self logLine:@"", i, sc, (int)kind];
            if (kind) return sc;
        }
    }
    return 0;
}

// 挂到 SpringBoard「已有窗口」上，不再调用 initWithWindowScene:
// —— 那个构造器一调 SpringBoard 主线程就抛异常 → 注销。
// 改用：找 windowLevel 最高的既有窗口 → 抬高一点 → addSubview 我们的容器视图。
- (BOOL)stepSpringBoardHUD {
    // ★ v163：走 jfSBHold/jfSBRelease 的嵌套计数，别再直接写 g_sbBusy
    //   （直接清零会把 ESP 外层还举着的 hold 一起清掉，猎手就趁这几毫秒抢读目标）
    jfSBHold();                        // 整段 SB 操作期间，后台猎手让路
    BOOL ok = [self stepSpringBoardHUDImpl];
    jfSBRelease();
    return ok;
}

- (BOOL)stepSpringBoardHUDImpl {
    // ── v148 ────────────────────────────────────────────────────────
    // 以前这里做的是「拿 windows.lastObject 当画布」，两个致命后果：
    //   · 那个窗口可能是隐藏 / 1x1 / 屏幕外的 → 挂上去也没有任何东西（"没效果"）
    //   · 往里造 UIView 用的是劫持来的杂线程 → CA 主线程断言 → SpringBoard abort（注销）
    // 现在窗口由 JFESP 在第一次绘制时用 JFUI 建（自己的 UIWindow +
    // SBMainWorkspace.mainWindowScene + level 10000010），这里只负责把通道打通。
    [self logLine:@""];
    if (!_ready) { [self logLine:@""]; return NO; }

    [RemoteCall setSafeReader:jfSafeReadForVM];
    [RemoteCall lastInitError];
    // ★ v158：SpringBoard 换进程了（注销过）就把旧通道丢掉重建，
    //   否则我们拿着死 pid 的句柄发消息 —— 表现就是"点啥都没反应"。
    {
        uint64_t spr = procbyname("SpringBoard");
        int realPid = (spr && off_proc_p_pid) ? (int)ds_kread32(spr + off_proc_p_pid) : 0;
        if (g_rcSB && realPid && g_rcSB.pid != realPid) {
            [self logLine:@"", g_rcSB.pid, realPid];
            [g_rcSB destroyRemoteCall];
            g_rcSB = nil;
        }
    }
    if (!g_rcSB) {
        g_rcSB = [[RemoteCall alloc] initWithProcess:@"SpringBoard" useMigFilterBypass:YES];
    }
    if (!g_rcSB) {
        [self logLine:@"", [RemoteCall lastInitError] ?: @"(无信息)"];
        return NO;
    }
    RemoteCall *rc = g_rcSB;
    [self logLine:@"", rc.pid];

    uint64_t wsCls = jfUICls(rc, "SBMainWorkspace");
    uint64_t scene = 0;
    if (wsCls) {
        uint64_t ws = jfUIGetObj(rc, wsCls, "sharedInstance");
        if (ws) scene = jfUIGetObj(rc, ws, "mainWindowScene");
    }
    [self logLine:@"",
            wsCls, scene, scene ? @"✅ 通道正常" : @"❌ 拿不到场景（RemoteCall 不健康）"];

    g_sbHostWindow = 0;
    g_sbHostView = 0;
    if (!scene) return NO;

    [self logLine:@""];
    [self logLine:@""];
    return YES;
}

// ═══════════════════════════════════════════════════════════════
//  ★ v51：**提权进度 + 内存闸给 UI 用**
//    进度按 "阶段标记" 推进（不假造百分比，只用真实阶段数）：
//      stage 计数 / 12 → 0.0~0.95；ready 之后 = 1.0
// ═══════════════════════════════════════════════════════════════
double jfSelfAvailMBValue(void) { jfSelfMem m; jfSelfMemGet(&m); return m.availMB; }
double jfSelfFootMBValue(void)  { jfSelfMem m; jfSelfMemGet(&m); return m.footprintMB; }

// ★ v238：0=不够 1=勉强（警告线） 2=够。UI 和门禁共用同一份门槛。
int jfBootMemoryVerdict(void) {
    if (g_gateForce) return 2;
    jfSelfMem m; jfSelfMemGet(&m);
    double freeMB = jfFreeMemoryMB();
    jfMemNeed n = jfMemNeedPlan(m.availMB, m.footprintMB, freeMB);
    BOOL availOK  = (m.availMB <= 0.0) ? YES : (m.availMB >= n.needAvail);
    if (freeMB >= n.needFree && availOK) return 2;
    BOOL warmOK = (m.availMB <= 0.0) ? YES : (m.availMB >= n.warnAvail);
    if (freeMB >= n.warnFree && warmOK) return 1;
    return 0;
}

BOOL jfBootMemOK(void) { return jfBootMemoryVerdict() > 0; }

double jfBootNeedAvailMB(void) {
    jfSelfMem m; jfSelfMemGet(&m);
    return jfMemNeedPlan(m.availMB, m.footprintMB, jfFreeMemoryMB()).needAvail;
}
double jfBootNeedFreeMB(void) {
    jfSelfMem m; jfSelfMemGet(&m);
    return jfMemNeedPlan(m.availMB, m.footprintMB, jfFreeMemoryMB()).needFree;
}

// ★ v238：**深度清理**（UI 上那颗「清理内存」按钮，以及门禁不够时自动跑一次）
//   做三件事，顺序不能换：
//     ① 把 malloc zone 里已 free 的空闲页还给系统（否则 footprint 不掉，avail 不动）
//     ② 放掉我们自己可重建的绘制缓存（位图通道 / 字体图集）
//     ③ 抱一块大内存逐页碰，逼内核回收文件缓存，再 free + relief
BOOL jfBootDeepTrim(void) {
    jfSelfMem m0; jfSelfMemGet(&m0);
    jfMemNeed n0 = jfMemNeedPlan(m0.availMB, m0.footprintMB, jfFreeMemoryMB());

    jfMallocRelief();                                  // ①
    @try {
        if ([[JFESP shared] respondsToSelector:@selector(purgeSoftCaches)]) {
            [[JFESP shared] purgeSoftCaches];          // ②
        }
    } @catch (__unused NSException *e) {}
    jfTryPurgeTo(n0.purgeTarget);                      // ③
    jfMallocRelief();

    return jfBootMemoryVerdict() > 0;
}

// ★ v65：给 UI 流程用 —— 主动打一个阶段（起爆流水线每一步都打一次）
void jfBootMark(const char *stage) {
    if (!stage) return;
    jfBootStageBump();
    snprintf(g_bootStageName, sizeof(g_bootStageName), "%s", stage);
}

const char *jfBootStageName(void) {
    return g_bootStageName;
}

double jfBootProgress(void) {
    JFCore *c = [JFCore shared];
    // ★ v230.55：**失败后一律 0**（否则定时器会把 20%/40% 又画回来）
    if (g_bootFailed && ![c ready]) return 0.0;
    // ★ v64：**不再用"时间越久越接近 0.95"这种假进度**（那是卡在 95% 的原因）。
    //   现在只按真实阶段算：jfMarkStage 每走一个阶段 +1（共 10 档）。
    //   ready 才算 100%。
    // ★ v229.3：**球挂上才算 100%**（用户定的规矩：挂载成功 = 提权成功）
    if ([c ready]) return jfHostFullyRegistered() ? 1.0 : 0.95;
    int st = g_bootStageNo;
    if (st <= 0) return 0.0;
    if (st >= 9) return 0.90;         // 阶段走完还没 ready = 在收尾/失败，不冒充 95%
    return (double)st / 10.0;
}

// ═══════════════════════════════════════════════════════════════
//  ★ v238：**起爆失败翻译成人话**
//    以前弹窗只显示 "exploit:abort-symbols-not-current" 这种内部阶段名，
//    用户看不懂、只能截图问人，看起来就像"莫名其妙提权失败"。
//    这里把每一类真实失败翻译成「怎么坏的 + 现在该做什么」。
// ═══════════════════════════════════════════════════════════════
const char *jfBootStageCN(const char *stage) {
    if (!stage || !stage[0]) return "还没开始";
    if (strstr(stage, "insufficient-memory"))  return "内存不够";
    if (strstr(stage, "abort-offsets-zero"))   return "偏移表是空的";
    if (strstr(stage, "symbols-not-current"))  return "内核符号与系统版本不匹配";
    if (strstr(stage, "abort-no-kernproc"))    return "内核符号缺失（kernproc）";
    if (strstr(stage, "iosurface-FAILED"))     return "内核页固定失败";
    if (strstr(stage, "iosurface-ok"))         return "内核页已固定";
    if (strstr(stage, "ds_run-start"))         return "正在写内核（最脆的一步）";
    if (strstr(stage, "ds_return"))            return "内核起爆返回失败";
    if (strstr(stage, "xpf-done"))             return "内核缓存已解出";
    if (strstr(stage, "savereader"))           return "读通道建立完成";
    if (strstr(stage, "offsets"))              return "正在准备偏移";
    if (strstr(stage, "ball-not-hosted"))      return "内核好了，悬浮球没挂上";
    if (strstr(stage, "boot:exploit"))         return "正在起爆";
    if (strstr(stage, "not-ready"))            return "内核没起来";
    return stage;
}

NSString *jfBootFailReasonCN(void) {
    NSString *st = jfBootStageName() ? [NSString stringWithUTF8String:jfBootStageName()] : @"";
    NSString *ds = jfLastDsStage()   ? [NSString stringWithUTF8String:jfLastDsStage()]   : @"";
    NSString *all = [NSString stringWithFormat:@"%@ %@", st ?: @"", ds ?: @""];

    if ([all rangeOfString:@"insufficient-memory"].location != NSNotFound
        || jfBootMemoryVerdict() == 0) {
        return [NSString stringWithFormat:
                @"内存不够，流程没启动。\n"
                 "现在可用 %.0f MB，这一版起爆要 %.0f MB。\n"
                 "先把后台 app 全部划掉 → 点「清理内存」→ 再点提权；\n"
                 "还不够就重启手机，开机后只开本 app 直接点提权。",
                jfSelfAvailMBValue(), jfBootNeedAvailMB()];
    }
    if ([all rangeOfString:@"abort-offsets-zero"].location != NSNotFound) {
        return @"偏移表是空的：云端配置没下来，或本地缓存被清掉了。\n"
                "先确认网络正常、点一次「续时」重新拉配置，再点提权。";
    }
    if ([all rangeOfString:@"symbols-not-current"].location != NSNotFound) {
        return @"内核符号和这台手机的系统版本对不上。\n"
                "这一般是系统升级后还没适配——把手机型号 + 系统版本发我，我补偏移。";
    }
    if ([all rangeOfString:@"abort-no-kernproc"].location != NSNotFound) {
        return @"内核符号表缺项（kernproc 没找到）。\n"
                "多半是内核缓存不完整：重启手机后只开本 app，让它重新解一次内核缓存。";
    }
    if ([all rangeOfString:@"iosurface-FAILED"].location != NSNotFound) {
        return @"内核页固定失败（IOSurface 那一步）。\n"
                "两种可能：内存不够，或者签名/权限不对。\n"
                "先按内存处理（划后台 → 清理内存 → 重启），仍然是这一步就检查签名 entitlements。";
    }
    if ([all rangeOfString:@"ds_return"].location != NSNotFound
        || [all rangeOfString:@"ds_run-start"].location != NSNotFound) {
        return @"内核起爆这一步没成功（最常见：系统版本不支持这套写入，或本次开机已经起爆过一次）。\n"
                "重启手机 → 只开本 app → 直接点提权，不要先开别的 app。";
    }
    if ([all rangeOfString:@"ball-not-hosted"].location != NSNotFound) {
        return @"内核已经起来了，只是悬浮球还没被系统收下。\n"
                "点一下「悬浮球」开关，让它重新挂一次就行，不用重新提权。";
    }
    if (jfDsRanOnce() && ![[JFCore shared] ready]) {
        return @"这台手机本次开机已经跑过一遍内核起爆了。\n"
                "同样的写入再来一遍很容易直接重启，所以别再点。\n"
                "重启手机 → 只开本 app → 直接点提权。";
    }
    if (st.length == 0) {
        return @"流程没走起来（停在第一步）。\n"
                "先确认已激活、云端偏移已到，然后点提权重试一次。";
    }
    return [NSString stringWithFormat:
            @"没成功，卡在「%s」。\n"
             "再点一次提权会强制重试（不再拦内存）；连续失败就重启手机，只开本 app 再来。",
            jfBootStageCN(jfBootStageName())];
}

- (void)runAll {
    jfMarkStage("runall:enter");
    jfLogBlockSet(self.logger);   // ★ v163：走锁内赋值

    [self logLine:@""];
    [self clearRuntimeCache];

    // ★ v164：硬闸放在最前面 —— 内存不够时连「偏移/起爆」的第一步都不跑。
    if (!jfMemoryGate()) {
        [self logLine:@""];
        jfMarkStage("runall:gated-insufficient-memory");
        return;
    }

    if (![self stepOffsets]) { [self logLine:@""]; return; }
    if (![self stepExploit]) { [self logLine:@""]; return; }

    [self logLine:@""];
    // ★ v224.9：**起爆成功就把跨进程悬浮球挂上**（用户要求的：起爆后就直接跨进程，
    //   不等开功能、不等开游戏）。球只需要 CAContext，和游戏进程毫无关系。
    // ★ v225.9：**不能"发一次就走"**。起爆刚回来这一刻 SpringBoard 的 RemoteCall 还没
    //   rebuild 出来，registerHostWindowsNow 会死在 `if (!jfUIAlive(sb)) return NO;` 上；
    //   旧代码把这次失败当成"已注册"，之后每一次 force 都在 ballRegTick 早退 ——
    //   于是球要等用户"开绘制"（那时 SB 早好了）才真被挂上。
    //   现在：后台线程每 500ms 探一次 SB，一可用就发 A+B，两扇都成才算成功（最多 15 秒）。
    // ★ v228.36：**用户定的规矩 —— 悬浮球跨进程挂载成功，才算起爆成功。**
    //   所以这里不再"发一次就走"，而是**等它真挂上**（内部限 3 次 + 先缓 3 秒，最多约 9 秒）。
    [self logLine:@""];
    {
        CFAbsoluteTime tw0 = CFAbsoluteTimeGetCurrent();
        [[JFESP shared] registerBothWhenSBReadySync:@"起爆" timeout:14.0];
        BOOL ballOK = jfHostFullyRegistered();
        double took = CFAbsoluteTimeGetCurrent() - tw0;
        if (ballOK) {
            [self logLine:@"", took];
        } else {
            [self logLine:@""
                        @"→ 球只在 app 内可见；再点一次「一键开整」重试（不会注销屏幕）",
                jfHostRegA() ? @"✅" : @"⛔", jfHostRegB() ? @"✅" : @"⛔"];
            jfMarkStage("runall:ball-not-hosted");
            return;
        }
    }

    // 起爆后如果游戏没开，先挂着 KRW 等游戏
    if (![self stepAttach]) {
        [self logLine:@""];
        return;
    }
    if (![self stepLocate]) {
        [self logLine:@""];
        return;
    }
    [self autoFinish:_uworld];
    [self logLine:@""];
}

#pragma mark - 内部接口（给 JFESP 用）

- (id)rcBackboardd {
    // ★ v19：backboardd 的 RemoteCall（真·digitizer 服务上报事件的入口）
    static RemoteCall *sBB = nil;
    static double sT = 0;
    if (sBB && jfUIAlive(sBB)) return sBB;
    double tn = CFAbsoluteTimeGetCurrent();
    if (tn - sT < 3.0) return sBB;
    sT = tn;
    if (!jfMemReady()) return nil;
    sBB = [[RemoteCall alloc] initWithProcess:@"backboardd" useMigFilterBypass:YES];
    if (sBB && !jfUIAlive(sBB)) { sBB = nil; }
    return sBB;
}

- (id)rcCodeV { return g_rc; }
- (uint64_t)mainImageBase { return _mainBase; }
- (id)rcSpringBoard { return g_rcSB; }
- (uint64_t)sbHostWindow { return g_sbHostWindow; }
- (uint64_t)sbHostView { return g_sbHostView; }

// ★ v197：SpringBoard pid 的短缓存（250ms）。
//   为什么要缓存：注销之后"旧句柄继续往死进程发消息"的窗口，以前只有 2 秒一次的检测，
//   那 2 秒足够把刚起来的新 SB 再打死一次（而且 jfUIAlive 只看 trojanMem，SB 死了它照样
//   返回 YES）。现在 tick 每帧都问这个（走缓存，0.25 秒才真正读一次内核），
//   发现 pid 变了立刻走熔断，不再"装作还活着"。
- (int)sbPidCached {
    static CFAbsoluteTime t = 0;
    static int pid = -1;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (pid != 0 && now - t < 0.25 && t != 0) return pid;
    t = now;
    pid = [self sbPidNow];
    return pid;
}

// ★ v201：把 "world → GameInstance → LocalPlayers[0] → PlayerController → CameraHost → POV"
//   每一跳的值都打出来。相机读不出来时调它，一眼看出断在哪一跳（也能直接判断 world 是不是假的）。
- (void)traceWorldChain {
    if (!_uworld) { [self logLine:@""]; return; }
    [self pinCodeVTarget];
    uint64_t w = _uworld;
    // ★ v226.9：这条链每一跳都是**指针**，必须 strip（arm64e 上带签名的高位会让
    //   "像指针"判定失败，日志就会把一条通的链写成"断在第N跳"）。
    uint64_t gi  = jfWorldDeref(w + 0x220);      // GameInstance
    uint64_t giB = jfWorldDeref(w + 0x1E0);      // 备胎
    uint64_t gs  = jfWorldGameStateStripped(w);  // GameState（+0x1C0）
    uint64_t lpD = jf_plausible(gi) ? jfWorldDeref(gi + 0x38) : 0;   // LocalPlayers.Data
    uint64_t lpDB= jf_plausible(gi) ? jfWorldDeref(gi + 0x3C) : 0;
    uint64_t lp  = jf_plausible(lpD) ? jfWorldDeref(lpD) : 0;
    uint64_t pc  = jf_plausible(lp) ? jfWorldDeref(lp + 0x30) : 0;
    uint64_t pcB = jf_plausible(lp) ? jfWorldDeref(lp + 0x38) : 0;
    uint64_t pawn= jf_plausible(pc) ? jfWorldDeref(pc + 0x2F8) : 0;
    uint64_t host= jf_plausible(pc) ? jfWorldDeref(pc + 0x360) : 0;
    uint64_t hostB=jf_plausible(pc) ? jfWorldDeref(pc + 0x2F0) : 0;
    [self logLine:@"",
            w, gi, giB, gs, jfWorldHealth(w)];
    [self logLine:@"",
            lpD, lpDB, lp];
    [self logLine:@"",
            pc, pcB, pawn, host, hostB];
    // POV：候选 0x350 / 0x21F0 / 0x21E8，直接读 10 个 float 看 fov（第 10 个）
    for (int i = 0; i < 2; i++) {
        uint64_t h = (i == 0) ? host : hostB;
        if (!jf_plausible(h)) continue;
        static const uint32_t kPov[3] = { 0x350, 0x21F0, 0x21E8 };
        for (int k = 0; k < 3; k++) {
            float buf[10] = {0};
            if (!jfMemRead(h + kPov[k], buf, sizeof(buf))) continue;
            [self logLine:@"",
                    i == 0 ? @"" : @"(备)", kPov[k], buf[0], buf[1], buf[2], buf[6], buf[7], buf[8], buf[9],
                    (buf[9] > 10 && buf[9] < 180) ? @"  ← 这个像真的" : @"（fov 不合法）"];
        }
    }
}

// ★ v201：世界失效自愈。相机 + 玩家数组同时读不出来 = 这个 world 已经死了
//   （游戏重启过 / 换图 / 回大厅）。以前只会一直打"相机读不出来"，永远不自己救。
- (void)markWorldStale {
    if (!_uworld && !g_gameStateDirect) return;
    [self logLine:@""];
    [self traceWorldChain];
    // ★ v213.19：三条 tick 全部走同一个自愈口，别再各写一套
    [self dropWorldAndRefind];
}

// 当前 SpringBoard 的 pid（重启后会变）—— 用来判断"上一步是不是把它弄死了"
- (int)sbPidNow {
    uint64_t pr = procbyname("SpringBoard");
    if (!pr || !ds_isvalid(pr)) return -1;
    if (!off_proc_p_pid) return -2;
    return (int)ds_kread32(pr + off_proc_p_pid);
}
- (uint64_t)uworldAddr { return _uworld; }
- (BOOL)attachedNow { return _attached; }

// ★ v213.20：写目标进程内存（自瞄写 ControlRotation 用）。
//   走 ds_kwrite（内核写原语），不建 RemoteCall、不注入游戏线程。
- (BOOL)kwWrite:(uint64_t)addr buf:(const void *)buf len:(size_t)len {
    if (!addr || !buf || !len) return NO;
    if (!_ready) return NO;
    // ★ v213.24 严重修正：ds_kwrite 吃的是**内核 VA**，不是目标进程的用户 VA。
    //   以前直接把游戏 VA 喂进去 = 往内核地址空间的错误位置写 → 轻则没效果，重则 panic。
    //   正确路径：用户 VA --页表--> PA --papt--> 内核 VA --> ds_kwrite。
    //   按页边界切段（一条 ptov 项最长也就 16K~1MB，跨页会翻错）。
    size_t done = 0;
    int pages = 0;
    while (done < len) {
        if (++pages > 64) break;                 // 防跑飞
        uint64_t va = addr + (uint64_t)done;
        uint64_t pa = 0;
        if (!jfPTTranslate(va, &pa)) break;
        size_t room = 0x4000 - (size_t)(pa & 0x3FFF);
        size_t n = len - done;
        if (n > room) n = room;
        uint64_t kva = 0;
        if (!jfPTPaToKva(pa, (uint64_t)n, &kva) || !kva) break;
        ds_kwrite(kva, (void *)((const uint8_t *)buf + done), (uint64_t)n);
        done += n;
    }
    if (done != len) {
        static int g_wlog = 0;
        if (g_wlog < 6) {
            g_wlog++;
            [self logLine:@"",
                    done, len, (unsigned long long)addr];
        }
        return NO;
    }
    return YES;
}
- (BOOL)kwRead:(uint64_t)addr buf:(void *)buf len:(size_t)len {
    if (!addr || !buf || !len) return NO;
    return jfMemRead(addr, buf, len) ? YES : NO;
}

- (void)selfCheckAgainstCamera {
    // 目的：在**不画任何东西**的前提下，判断"内存到底读得对不对"。
    // 思路：把读数投影到"你在游戏里眼睛看到的东西"上，看对不对得上。
    //   ① 你走一步 → 自己的位移方向必须和视角朝向一致
    //   ② 别人在你左还是右、多远 → 你抬头看一眼就知道准不准
    [self logLine:@""];
    if (!_attached || (!_uworld && !g_gameStateDirect)) {
        [self logLine:@""];
        return;
    }

    JFPlayerData a[16]; memset(a, 0, sizeof(a));
    float cam0[3] = {0}, rot0[3] = {0}, fov = 90;
    int n0 = [self readPlayersInto:a max:16];
    BOOL camOK = [self readCameraLoc:cam0 rot:rot0 fov:&fov];
    [self logLine:@"",
             n0, camOK ? @"✅" : @"❌", camOK ? fov : 0, cam0[0], cam0[1], cam0[2]];

    int me = -1;
    for (int i = 0; i < n0; i++) if (a[i].local) { me = i; break; }
    if (me >= 0) {
        [self logLine:@"",
                 a[me].pos[0], a[me].pos[1], a[me].pos[2], a[me].hp, a[me].hpMax,
                 ([NSString stringWithUTF8String:a[me].name] ?: @"")];
    } else {
        [self logLine:@""];
    }

    // 别人的距离/方位（对着屏幕看就知道准不准）
    if (me >= 0 && camOK) {
        const float D2R = (float)(M_PI / 180.0), R2D = (float)(180.0 / M_PI);
        float yaw = rot0[1] * D2R;
        for (int i = 0; i < n0; i++) {
            if (i == me || !a[i].valid) continue;
            float dx = a[i].pos[0] - a[me].pos[0];
            float dy = a[i].pos[1] - a[me].pos[1];
            float dz = a[i].pos[2] - a[me].pos[2];
            float dist = sqrtf(dx*dx + dy*dy + dz*dz);
            if (dist < 1.0f || dist > 30000.0f) continue;
            float bearing = atan2f(dy, dx) * R2D;          // 世界方位
            float c = cosf(yaw), sn = sinf(yaw);
            float fx = dx * c + dy * sn;                   // 前
            float rx = -dx * sn + dy * c;                  // 右
            float ang = atan2f(rx, fx) * R2D;              // +右 −左
            [self logLine:@"",
                     i, dist / 100.0f, ang >= 0 ? "右" : "左", fabsf(ang),
                     dz / 100.0f, a[i].hp];
            (void)bearing;
        }
    }

    // 走一步再读一次：自己位移方向 vs 视角朝向
    [self logLine:@""];
    usleep(1500 * 1000);
    JFPlayerData b[16]; memset(b, 0, sizeof(b));
    float cam1[3] = {0}, rot1[3] = {0}, fov1 = 90;
    int n1 = [self readPlayersInto:b max:16];
    BOOL camOK1 = [self readCameraLoc:cam1 rot:rot1 fov:&fov1];
    // ★ v163：以前只比序号（me < n1），没查这两条记录本身可不可用。
    //   第二轮读晚了/读丢了（b[me] 全 0）时，位移会被算成"你往回瞬移了一大截"，
    //   于是日志一口咬定「坐标链不对」——最容易被误判成"读得不准"的假警报。
    if (me >= 0 && me < n0 && me < n1 && camOK1 && a[me].valid && b[me].valid) {
        float dx = b[me].pos[0] - a[me].pos[0];
        float dy = b[me].pos[1] - a[me].pos[1];
        float dz = b[me].pos[2] - a[me].pos[2];
        float len = sqrtf(dx*dx + dy*dy);
        const float D2R = (float)(M_PI / 180.0), R2D = (float)(180.0 / M_PI);
        float yaw = rot1[1] * D2R;
        float fx = cosf(yaw), fy = sinf(yaw);
        if (len < 5.0f) {
            [self logLine:@"", len / 100.0f];
        } else {
            float dot = (dx * fx + dy * fy) / len;
            float ang = acosf(fmaxf(-1.0f, fminf(1.0f, dot))) * R2D;
            [self logLine:@"",
                     len / 100.0f, ang,
                     ang < 35 ? @"✅ 坐标链可信" : (ang < 70 ? @"⚠️ 大致对（可能斜着走）" : @"❌ 坐标链不对")];
            [self logLine:@"", dz / 100.0f];
        }
    } else {
        [self logLine:@""];
    }
    [self logLine:@""];
}

// ★ v171：给 ESP 的统计行用的"为什么 0 个玩家"体检。
//   不改变任何状态，只把当前 world / obj / 数组 Num / 通道状态串成一行。
// ═══════════════════════════════════════════════════════════════════
//  ★ v213.36：给**游戏**挂真后台（跨进程保活）
//
//  为什么会需要：我们一进前台，游戏就退后台 → SpringBoard 立刻 suspend 它 →
//  UWorld 被重建 / 页被压缩 → 回来时世界要重找。用户体感就是"切一下就不正常"。
//
//  三条路，这版做①②：
//   ① BKSProcessAssertion（preventSuspend）：SB 替游戏持一条断言 → task 不被冻结；
//   ② SBApplication -setBackgrounded:NO / -_setActive:YES：把"前台状态"钉回去
//      （UE 自己在 -applicationDidEnterBackground: 里会停 tick，只做①它还是不动）；
//   ③ 内核级：把 task->suspend_count 钉 0 + 抬 jetsam 优先级（这条要自标定
//      struct task 里的 offset，属下一版）。
//
//  安全：每个远程调用都先 respondsToSelector 判断，失败只打日志；断言对象永不释放，
//  撤销走 -invalidate。
// ═══════════════════════════════════════════════════════════════════
uint64_t jfMsgSendN(RemoteCall *rc, uint64_t obj, uint64_t sel, const uint64_t *args, int n) {
    if (!rc || !obj || !sel) return 0;
    static uint64_t sSend = 0;
    static uint64_t sSendPid = 0;
    if (!sSend || sSendPid != (uint64_t)rc.pid) {
        // dlsym(RTLD_DEFAULT, "objc_msgSend")：-2 = RTLD_DEFAULT
        uint64_t str = remote_alloc_str(rc, "objc_msgSend");
        if (!str) return 0;
        sSend = RemoteArbCallWithTimeout(3, rc, (void *)dlsym, (uint64_t)-2, str);
        RemoteArbCallWithTimeout(3, rc, (void *)free, str, 0);
        sSendPid = (uint64_t)rc.pid;
    }
    if (!sSend) return 0;
    switch (n) {
        case 5: return RemoteArbCallWithTimeout(3, rc, (void *)sSend, obj, sel,
                                                args[0], args[1], args[2], args[3], args[4]);
        case 4: return RemoteArbCallWithTimeout(3, rc, (void *)sSend, obj, sel,
                                                args[0], args[1], args[2], args[3]);
        default: return 0;
    }
}

static uint64_t g_bgAssert = 0;      // BKSProcessAssertion 对象（永不释放）
static int      g_bgAssertPid = 0;

- (uint64_t)sbAppObjectForBundle:(NSString *)bundle {
    RemoteCall *rc = [self rcSpringBoard];
    if (!rc || !jfUIAlive(rc)) return 0;
    uint64_t cls = jfCls(rc, "SBApplicationController");
    if (!cls) { [self logLine:@""]; return 0; }
    uint64_t ctl = jfMsg(rc, cls, "sharedInstance", 0, 0, 0, 0);
    if (!ctl) { [self logLine:@""]; return 0; }
    uint64_t sel = jfCacheSel(rc, "applicationWithBundleIdentifier:");
    if (!sel) return 0;
    uint64_t str = jfUIString(rc, bundle.UTF8String);
    if (!str) return 0;
    uint64_t app = jfMsg(rc, ctl, "applicationWithBundleIdentifier:", str, 0, 0, 0);
    return app;
}

- (BOOL)setGameBackgroundResident:(BOOL)on {
    RemoteCall *rc = [self rcSpringBoard];
    if (!rc || !jfUIAlive(rc)) {
        [self logLine:@""];
        return NO;
    }
    NSString *nmX = nil;
    uint64_t proc = [self findGameProcLoose:&nmX];
    int pid = (proc && off_proc_p_pid) ? (int)ds_kread32(proc + off_proc_p_pid) : 0;
    if (!pid) { [self logLine:@""]; return NO; }

    if (!on) {
        if (g_bgAssert) {
            jfMsg(rc, g_bgAssert, "invalidate", 0, 0, 0, 0);
            [self logLine:@"", g_bgAssertPid];
            g_bgAssert = 0; g_bgAssertPid = 0;
        }
        return YES;
    }

    // ① 断言：preventSuspend | preventThrottleDownUI | preventThrottleDownCPU = 1|2|4
    if (!g_bgAssert || g_bgAssertPid != pid) {
        uint64_t cls = jfCls(rc, "BKSProcessAssertion");
        if (!cls) {
            [self logLine:@""];
        } else {
            uint64_t name = jfCacheKeyStr(rc, "jf-bg");
            uint64_t alloced = jfMsg(rc, cls, "alloc", 0, 0, 0, 0);
            uint64_t obj = 0;
            if (alloced) {
                uint64_t flags = 1 | 2 | 4;
                uint64_t sel5 = jfCacheSel(rc, "initWithPID:flags:reason:name:withHandler:");
                if (sel5) {
                    uint64_t a[5] = { (uint64_t)pid, flags, (uint64_t)1, name, 0 };
                    obj = jfMsgSendN(rc, alloced, sel5, a, 5);
                }
                if (!obj) {
                    uint64_t sel4 = jfCacheSel(rc, "initWithPID:flags:reason:name:");
                    if (sel4) {
                        uint64_t a[4] = { (uint64_t)pid, flags, (uint64_t)1, name };
                        obj = jfMsgSendN(rc, alloced, sel4, a, 4);
                    }
                }
            }
            if (obj) {
                uint64_t r = jfMsg(rc, obj, "acquire", 0, 0, 0, 0);
                g_bgAssert = obj;
                g_bgAssertPid = pid;
                [self logLine:@"",
                      pid, (unsigned long long)r];
            } else {
                [self logLine:@""];
            }
        }
    } else {
        [self logLine:@"", g_bgAssertPid];
    }

    // ② 把前台状态钉回去
    {
        uint64_t app = [self sbAppObjectForBundle:@"com.tencent.tmgp.codev"];
        if (!app) {
            [self logLine:@""];
        } else {
            uint64_t selBg = jfCacheSel(rc, "setBackgrounded:");
            if (selBg && jfMsg(rc, app, "respondsToSelector:", selBg, 0, 0, 0)) {
                jfMsg(rc, app, "setBackgrounded:", 0, 0, 0, 0);
                [self logLine:@""];
            } else {
                [self logLine:@""];
            }
            uint64_t selAct = jfCacheSel(rc, "_setActive:");
            if (selAct && jfMsg(rc, app, "respondsToSelector:", selAct, 0, 0, 0)) {
                jfMsg(rc, app, "_setActive:", 1, 0, 0, 0);
                [self logLine:@""];
            } else {
                [self logLine:@""];
            }
        }
    }
    return g_bgAssert != 0;
}

// ══════════════════════════════════════════════════════════════════
//  ★ v219.9：**一键验收自检**
//  菜单上一个按钮，跑完整条链并逐项打 ✅/❌。上机时不用再描述"我这边看到什么" ——
//  截图这一屏就能直接定位到哪一环没通。
// ══════════════════════════════════════════════════════════════════
// ══════════════════════════════════════════════════════════════════
//  ★ v220.0：**一键导出反馈包**
//  跑一遍验收自检，然后把「设备信息 + 验收结果 + 最近日志」写成一个 UTF-8 文本，
//  落在 Documents/。用户只需要把这一个文件发出来，不用再描述现象、也不用翻日志。
// ══════════════════════════════════════════════════════════════════
- (void)exportFeedbackBundle {
    [self logLine:@""];
    [self runAcceptanceCheck];

    NSMutableString *o = [NSMutableString string];
    [o appendString:@"# Aurorion 反馈包\n"];
    [o appendString:@"# 直接把这个文件发出来就行：里面有设备信息 + 14 项验收 + 6 条上机结论 + 最近 300 行日志。\n"];

    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    [o appendFormat:@"时间：%@\n", [df stringFromDate:[NSDate date]]];
    [o appendFormat:@"机型：%@\n", jfSysctlStr("hw.machine") ?: @"?"];
    [o appendFormat:@"系统：%@ (%@)\n", jfSysctlStr("kern.osversion") ?: @"?", jfSysctlStr("kern.osproductversion") ?: @"?"];
    [o appendFormat:@"进程：ready=%d attached=%d mainBase=0x%llX uworld=0x%llX\n",
        (int)_ready, (int)_attached, (unsigned long long)_mainBase, (unsigned long long)_uworld];
    {
        uint64_t sOk = 0, sAb = 0, sRt = 0, cHit = 0, cTry = 0;
        jfWorldSnapStats(&sOk, &sAb, &sRt);
        jfWorldCamRetryStats(&cHit, &cTry);
        [o appendFormat:@"数组快照：成功 %llu · 作废 %llu · 重读 %llu\n",
            (unsigned long long)sOk, (unsigned long long)sAb, (unsigned long long)sRt];
        [o appendFormat:@"相机重读：命中 %llu / 尝试 %llu\n",
            (unsigned long long)cHit, (unsigned long long)cTry];
        [o appendFormat:@"叠层合成面积：%.0f%% · 诊断档=%d\n",
            jfHostCoverage() * 100.0, [[JFESP shared] diagMode]];
        [o appendFormat:@"悬浮球注册：%@ · 宿主就绪：%@\n",
            jfHostRegistered() ? @"hosted" : @"detached", jfHostReady() ? @"yes" : @"no"];
    }

    // ★ v221.5：把 6 条"只能上机确认"的当前值也写进文件（不用去日志里找）
    {
        const char *teamS = (jfWorldTeamSrc() == 1) ? "TeamID(0x4B8)"
                          : (jfWorldTeamSrc() == 2) ? "CampID(0x4C0)" : "未定";
        [o appendString:@"\n===== 6 条上机结论（当前值）=====\n"];
        [o appendFormat:@"① 框高低 zFix = %.0f（0 或 ±88 正常；20~70 = pos 语义半对半错）\n", jfEspZFix()];
        [o appendFormat:@"② 合成面积 = %.0f%%（静默档看帧数回没回 110~120）\n", jfHostCoverage() * 100.0];
        [o appendFormat:@"③ 队伍字段 = %s\n", teamS];
        [o appendFormat:@"④ 屏外预警开关 = %@\n", [[JFESP shared] showWarn] ? @"开" : @"关"];
        [o appendFormat:@"⑤ 悬浮球注册 = %@\n", jfHostRegistered() ? @"hosted（别的 app 上也可见）" : @"detached"];
        [o appendString:@"⑥ 换版本兜底：看上文 4b（槽全 0 时才出现）\n"];
        [o appendFormat:@"诊断档 = %d · tick 上限 60Hz · 读人频率见日志 [节流]\n", [[JFESP shared] diagMode]];
    }

    [o appendString:@"\n===== 验收自检（同上文日志里那 14 项）=====\n"];
    [o appendFormat:@"%@\n", [self recentLogTextLines:300]];
    [o appendString:@"\n===== 说明 =====\n"];
    [o appendString:@"对着 日志速查表_v2198.md 看：[相机链]/[队伍]/[骨骼]/合成%/CPU% 分别指哪一环。\n"];

    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *ts = [df stringFromDate:[NSDate date]];
    ts = [[ts stringByReplacingOccurrencesOfString:@" " withString:@"_"]
             stringByReplacingOccurrencesOfString:@":" withString:@"-"];
    NSString *path = [docs stringByAppendingPathComponent:[NSString stringWithFormat:@"jf_feedback_%@.txt", ts]];
    NSError *err = nil;
    if (!_ready || !_attached) {
        [o appendFormat:@"\n===== 注意 =====\n当前状态：ready=%d attached=%d —— "
                        @"这份包是在没起爆/没挂游戏的情况下导出的，验收项大面积失败是正常的。\n",
                        (int)_ready, (int)_attached];
    }
    if ([o writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&err]) {
        [self logLine:@"", path];
        [self logLine:@""];
    } else {
        [self logLine:@"", err.localizedDescription ?: @"?"];
    }
}

- (void)runAcceptanceCheck {
    [self logLine:@""];

    // ── 1) 采集（判定规则在 JFWorld.h 的 jfAcceptEvaluate，可主机端单测）──
    JFAcceptInput in;
    memset(&in, 0, sizeof(in));
    in.ready      = _ready ? 1 : 0;
    in.attached   = _attached ? 1 : 0;
    in.mainBaseOK = (_mainBase != 0) ? 1 : 0;
    in.memReady   = jfMemReady() ? 1 : 0;
    in.world      = _uworld;

    char cap1[400] = {0};
    jfWorldCapabilities(cap1, sizeof(cap1));
    [self logLine:@"", [NSString stringWithUTF8String:cap1]];

    // 槽：5 个已知槽都打一遍；全 0 时顺手跑结构兜底
    {
        NSMutableString *ss = [NSMutableString string];
        int slotZero = 1;
        for (size_t k = 0; k < JFW_SLOT_COUNT; k++) {
            uint64_t v = _mainBase ? jf_rd64(_mainBase + kUWorldSlotHints[k]) : 0;
            if (v) { slotZero = 0; [ss appendFormat:@"+0x%llX=0x%llX ", (unsigned long long)kUWorldSlotHints[k], (unsigned long long)v]; }
        }
        [self logLine:@"", ss.length ? ss : @"(全部为 0)"];
        if (slotZero) {
            [self logLine:@""];
            uint64_t sc = [self probeGWorldByStructure];
            if (sc) {
                _uworld = sc;
                in.world = sc;
                jfWorldForget();
                [self logLine:@"",
                            (unsigned long long)sc];
            } else {
                [self logLine:@""];
            }
        }
    }

    // 相机
    float loc[3] = {0}, rot[3] = {0}, fov = 0;
    in.camOK = (in.world && jfWorldCameraTrace(in.world, loc, rot, &fov)) ? 1 : 0;
    in.fov = fov;

    // 玩家
    JFPlayerData ps[32];
    memset(ps, 0, sizeof(ps));
    int n = [self readPlayersInto:ps max:32];
    if (n < 0) n = 0;
    if (n > 32) n = 32;
    in.players = n;
    for (int i = 0; i < n; i++) {
        if (ps[i].pawn) in.withPawn++;
        if (ps[i].hpMax > 1.0f) {
            in.withHp++;
            if (ps[i].hp > ps[i].hpMax * 1.5f + 5.0f) in.hpBad++;
        }
        if (ps[i].name[0]) in.withName++;
    }

    // 骨骼（第一个有 Pawn 的）
    char whyB[400] = {0};
    for (int i = 0; i < n && in.boneCount <= 0; i++) {
        if (!ps[i].pawn) continue;
        float b[19][3];
        memset(b, 0, sizeof(b));
        int nb = jfWorldReadBones(ps[i].pawn, b);
        if (nb > 0) {
            in.boneCount = nb;
            in.boneGeomOK = jfWorldBoneSelfCheck(b, whyB, sizeof(whyB));
        }
    }

    in.hostRegistered = jfHostRegistered() ? 1 : 0;
    in.hostReady      = jfHostReady() ? 1 : 0;

    // ── 2) 判定 ──
    int ok[JF_ACC_ITEMS];
    jfAcceptEvaluate(&in, ok);
    int pass = 0, fail = 0;
    for (int i = 0; i < JF_ACC_ITEMS; i++) { if (ok[i]) pass++; else fail++; }

    // ── 3) 打印 ──
#define JFONE(i, ...) do {     if (ok[i]) { [self logLine:@"" __VA_ARGS__]; }     else       { [self logLine:@"" __VA_ARGS__]; } } while (0)
    JFONE(JF_ACC_READY,     @"1 起爆就绪（kernel r/w）");
    JFONE(JF_ACC_ATTACHED,  @"2 已挂上游戏进程（mainBase=0x%llX）", _mainBase);
    JFONE(JF_ACC_MEM,       @"3 读通道就绪");
    JFONE(JF_ACC_WORLD,     @"4 UWorld 已确定（world=0x%llX）", in.world);
    JFONE(JF_ACC_CAMERA,    @"5 相机链（fov=%.1f loc=(%.0f,%.0f,%.0f) rot=(%.1f,%.1f)）",
                            fov, loc[0], loc[1], loc[2], rot[0], rot[1]);
    if (!ok[JF_ACC_CAMERA] && in.world) {
        char d[512] = {0};
        jfWorldCamDiag(d, sizeof(d));
        [self logLine:@"", [NSString stringWithUTF8String:d]];
    }
    {
        uint64_t sOk = 0, sAb = 0, sRt = 0;
        jfWorldSnapStats(&sOk, &sAb, &sRt);
        JFONE(JF_ACC_PLAYERS, @"6 玩家数组读到 %d 条（快照 成功 %llu · 作废 %llu · 重读 %llu）",
              n, (unsigned long long)sOk, (unsigned long long)sAb, (unsigned long long)sRt);
    }
    JFONE(JF_ACC_PAWN,      @"7 有身体的 %d/%d（Pawn 链）", in.withPawn, n);
    JFONE(JF_ACC_HP,        @"8 有血量的 %d/%d（ASC→AttributeBasic 链）", in.withHp, n);
    JFONE(JF_ACC_HP_SANE,   @"8b 血量自洽（hp ≤ hpMax）：%d/%d 异常", in.hpBad, in.withHp);
    JFONE(JF_ACC_NAME,      @"9 有名字的 %d/%d（FString 名字链）", in.withName, n);
    JFONE(JF_ACC_BONES,     @"10 骨骼读到 %d 根", in.boneCount);
    if (in.boneCount > 0) {
        if (ok[JF_ACC_BONE_GEOM])
            [self logLine:@""];
        else
            [self logLine:@"", [NSString stringWithUTF8String:whyB]];
    } else {
        [self logLine:@""];
    }
    JFONE(JF_ACC_HOST_REG,   @"12 宿主窗已注册给 SpringBoard（球/画布在别的 app 上也可见）");
    JFONE(JF_ACC_HOST_READY, @"13 宿主画布就绪");
#undef JFONE

    {
        uint64_t rHit = 0, rTry = 0;
        jfWorldCamRetryStats(&rHit, &rTry);
        [self logLine:@"",
                    jfHostCoverage() * 100.0, [[JFESP shared] diagMode],
                    (unsigned long long)rHit, (unsigned long long)rTry];
        [self logLine:@""];
    }
    [self logLine:@"", pass, fail];

    // ★ v221.4：剩下这 6 条**只能上机确认**。这里把"看哪、期望什么、当前值"一次列清，
    //   免得还要自己去翻日志速查表对号。
    {
        const char *teamS = (jfWorldTeamSrc() == 1) ? "TeamID(0x4B8)"
                          : (jfWorldTeamSrc() == 2) ? "CampID(0x4C0)" : "未定";
        [self logLine:@""];
        [self logLine:@"",
                    jfEspZFix()];
        [self logLine:@""
                    @"（当前合成面积 %.0f%%）", jfHostCoverage() * 100.0];
        [self logLine:@"", teamS];
        [self logLine:@""];
        [self logLine:@"",
                    jfHostRegistered() ? @"hosted" : @"detached"];
        [self logLine:@""];
    }
}

- (NSString *)espReadSummary {
    if (!_attached) return @"未挂游戏";
    if (!jfMemReady()) return @"读通道没就绪";
    if (!_uworld) return @"world=0（先点「只找世界」）";

    uint64_t obj = 0;
    {
        JFWorldDiag d;
        if (jfWorldDiagCopy(_uworld, &d)) obj = d.obj;
    }
    uint64_t o2 = jf_rd64(_uworld + (jfwObjOff ? jfwObjOff : 0x1C0));
    if (jf_plausible(o2)) obj = o2;

    uint32_t num = 0, data = 0;
    if (jf_plausible(obj)) {
        num  = jf_rd32(obj + (jfwNumOff ? jfwNumOff : 0x2E8));
        data = (uint32_t)(jf_rd64(obj + (jfwDataOff ? jfwDataOff : 0x2E0)) != 0);
    }
    // ★ v171：直接给结论，不用人再去解读三个数字
    // ★ v201：中文结论以前用 C 字符串 + %s → NSString 按系统编码解释 → 日志里全是
    //   "Ei¨æÁºÑ" 这种乱码（和 jfMemStatusStr 同一个坑）。改成 NSString + %@。
    NSString *verdict = @"正常";
    if (!obj)                  verdict = @"GameState 读不到 → 点「只找世界」（或游戏没运行）";
    else if (num == 0)         verdict = @"数组 Num=0 → 世界失效/还在大厅，进对局重新找世界";
    // ★ v214.3：Core-SET 的假世界闸门（和平逆向/recon/ESPCore_Recon.c:95）
    //   `if (num <= 0 || num > 256) return 0;` —— num 离谱就是抓到了假世界/半个世界，
    //   老代码这里还照样打"正常"，等于骗自己（jf_run 10 里 num=866185216 打的就是"正常"）。
    else if (num > 256)        verdict = @"数组 Num 离谱（>256）→ 假世界，整帧丢弃";
    else if (num <= 1)         verdict = @"数组只有 1 个（自己）→ 没进对局/训练场没有别人";
    else if (!data)            verdict = @"Num>0 但 Data=0 → 数组布局不对，点「对账自检」";
    // ★ v213.34：把 GWorld 槽的原始值一起打出来 —— "获取不到"的时候，
    //   到底是槽里没值、槽里是垃圾、还是槽值有效但布局不对，看这一行就能分开。
    // ★ v217.6：把**每个已知槽**的值都打出来（哪个槽真有世界一眼可见）。
    //   以前只打 _slotOff 一个（指纹给的那个恒 0 的假槽），于是日志永远"slot=0x0"。
    NSMutableString *slotStr = [NSMutableString string];
    if (_mainBase) {
        for (size_t k = 0; k < JFW_SLOT_COUNT; k++) {
            uint64_t v = jf_rd64(_mainBase + kUWorldSlotHints[k]);
            if (v) [slotStr appendFormat:@"+0x%llX=0x%llX ", (unsigned long long)kUWorldSlotHints[k], (unsigned long long)v];
        }
    }
    if (slotStr.length == 0) [slotStr appendString:@"(全部为 0)"];
    return [NSString stringWithFormat:@"槽[%@] world=0x%llx obj=0x%llx num=%u data=%d 布局+0x%X/+0x%X → %@",
            slotStr, _uworld, obj, num, data, jfwObjOff, jfwNumOff, verdict];
}

- (BOOL)readCameraLoc:(float[3])loc rot:(float[3])rot fov:(float *)fov {
    if (!_attached || !jfMemReady()) return NO;
    [self syncWorldFromSlot];              // 每帧先对齐槽（现在会把 5 个已知槽全读一遍）
    jfWorldHook();

    // ★ v223.0：**UWorld 链拿不到时，走"Pawn → Controller → CameraManager"那条链**。
    //   这条链是 cam-alt 用反射记录实证出来的（APawn::Controller = 0x300），
    //   4 跳就到 POV，而且每跳都有回指可自证 —— 大厅/换图/观战照样有相机。
    //   这也是"人家大厅开绘制、进游戏也能显示"的关键：人家的相机不绑在 UWorld 上。
    BOOL gotCam = NO;
    if (_uworld && jfWorldCamera(_uworld, loc, rot, fov)) {
        gotCam = YES;
    } else {
        // ★ v224.7：**先试"从本地 PC 直读相机"**（这条不需要 GameState / PlayerArray）。
        //   jf_run 23 就是死在这里：world 的 GameState 读不到，但本地链已经拿到了 PC
        //   （`本地链=✓ PC=0x1305C2CA0`），相机根本不需要 GameState。
        uint64_t pcFast = jfWorldLocalPC();
        if (pcFast && jfWorldCameraFromPC(pcFast, loc, rot, fov)) {
            gotCam = YES;
            _camPawn = 0;                 // 这条不用 pawn
            static double sPcFastLog = 0;
            double tnF = CFAbsoluteTimeGetCurrent();
            if (tnF - sPcFastLog > 10.0) {
                sPcFastLog = tnF;
                [self logLine:@"",
                            (unsigned long long)pcFast, (double)*fov];
            }
        }
    }
    if (!gotCam) {
        // 候选 pawn：上次走通的 → 本地 pawn → 玩家表里前 8 个
        uint64_t cands[10];
        int n = 0;
        // ★ v243：**备用相机链只能用"本地玩家"**。
        //   以前 cands 里塞了玩家表里前 8 个 pawn（包括敌人/队友）：
        //   本地 pawn 链一失败，就可能读到**别人的相机** → 整屏框位置全错、
        //   一会有一会没（日志里"读数突变 pos Δ9989 / yaw Δ85"就是读到别的对象）。
        if (_camPawn && (!_localPawn || _camPawn == _localPawn)) cands[n++] = _camPawn;
        if (_localPawn && _localPawn != _camPawn) cands[n++] = _localPawn;
        {
            JFPlayerData tmp[12];
            memset(tmp, 0, sizeof(tmp));
            int m = _uworld ? [self readPlayersInto:tmp max:12] : 0;
            for (int i = 0; i < m && n < 9; i++)
                if (tmp[i].pawn && tmp[i].local) cands[n++] = tmp[i].pawn;   // ★ 只要本地
        }
        static CFAbsoluteTime sCamAltLog = 0;
        for (int i = 0; i < n && !gotCam; i++) {
            char why[256] = {0};
            if (jfWorldCameraFromPawn(cands[i], loc, rot, fov, why, sizeof(why))) {
                _camPawn = cands[i];
                gotCam = YES;
                CFAbsoluteTime tn2 = CFAbsoluteTimeGetCurrent();
                if (tn2 - sCamAltLog > 5.0) {
                    sCamAltLog = tn2;
                    [self logLine:@"", 
                                [NSString stringWithUTF8String:why]];
                }
            } else if (i == 0 && why[0]) {
                CFAbsoluteTime tn2 = CFAbsoluteTimeGetCurrent();
                if (tn2 - sCamAltLog > 5.0) {
                    sCamAltLog = tn2;
                    [self logLine:@"", [NSString stringWithUTF8String:why]];
                }
            }
        }
    }
    if (!gotCam) { _camPawn = 0; return NO; }    // 这条 pawn 走不通了 → 下帧重新找
    if (1) {
        // ★ v218.2：帧间突变闸。
        //   相机读错结构时最典型的不是"一直错"，而是**偶发一帧跳到别处**（读通道抖/页被换出，
        //   读回来的是别的对象）。那一帧如果照用，整屏框会被带到天上或反向 —— 这就是
        //   "偶发一次乱、下一秒又好了"。现在拿它和上一次**被接受**的相机比：
        //     · 位置一秒最多跑 4000 单位（角色/相机极限）+300 余量
        //     · 角度一秒最多转 1080°（甩枪极限）+45° 余量
        //   超了就丢掉这一帧（调用方有 2 帧旧相机顶着），连续 3 次都超才认（传送/换局）。
        static float  sOkLoc[3], sOkRot[3];
        static double sOkT = 0;
        static int    sSpike = 0;
        double nowC = CFAbsoluteTimeGetCurrent();
        BOOL accept = YES;
        if (sOkT > 0) {
            double dt = nowC - sOkT;
            if (dt < 0.002) dt = 0.002;
            if (dt > 1.0)   dt = 1.0;
            float dx = loc[0] - sOkLoc[0], dy = loc[1] - sOkLoc[1], dz = loc[2] - sOkLoc[2];
            float dpos = sqrtf(dx * dx + dy * dy + dz * dz);
            float dyaw = fabsf(remainderf(rot[1] - sOkRot[1], 360.0f));
            float dpit = fabsf(rot[0] - sOkRot[0]);
            float maxPos = (float)(4000.0 * dt) + 300.0f;
            float maxAng = (float)(1080.0 * dt) + 45.0f;
            if (dpos > maxPos || dyaw > maxAng || dpit > maxAng) {
                // ★ v231：**别 3 帧就认坏相机**。日志里常见"偶发 1 帧 yaw 跳 178°"，
                //   以前连续 3 帧就接受 → 那一帧整屏框跟着跳/消失，下一帧又回来 = 闪。
                //   现在：连续 8 帧、并且离上次接受已经 >0.8s，才当真的传送/换局接受。
                // ★ v283：**只挡单帧抖动**。v231 的"连续 8 帧 + 0.8 秒"会把真实的甩视角/
                //   换位当成坏相机，连续 30~83 帧丢掉 → 绘制一直用旧相机 → 幽灵框/错位。
                //   真相机连续 2 帧一致就认；单帧毛刺仍然丢。
                sSpike++;
                if (sSpike < 2) accept = NO;
            } else {
                sSpike = 0;
            }
        }
        if (!accept) {
            __atomic_add_fetch(&g_camSpikeN, 1, __ATOMIC_RELAXED);
            static CFAbsoluteTime sSpikeLog = 0;
            if (nowC - sSpikeLog > 2.0) {
                sSpikeLog = nowC;
                [self logLine:@"",
                        (double)sqrtf((loc[0]-sOkLoc[0])*(loc[0]-sOkLoc[0]) +
                                      (loc[1]-sOkLoc[1])*(loc[1]-sOkLoc[1]) +
                                      (loc[2]-sOkLoc[2])*(loc[2]-sOkLoc[2])),
                        (double)remainderf(rot[1]-sOkRot[1], 360.0f),
                        (double)(rot[0]-sOkRot[0])];
            }
            return NO;
        }
        memcpy(sOkLoc, loc, sizeof(sOkLoc));
        memcpy(sOkRot, rot, sizeof(sOkRot));
        sOkT = nowC;
        sSpike = 0;
        return YES;
    }

    // ★ v217.6：读不出来时，把**精确链断在哪一跳**打出来（2 秒一次）。
    //   这是"到底是读取问题还是函数/偏移错了"的唯一可靠判据：
    //     · 断在第 1~5 跳  → 偏移/版本问题（某个字段不是我们以为的东西）
    //     · 五跳全通、POV 不像相机 → POV 在 PCM 里的位置变了
    //     · world=0        → 槽里没值（游戏没进对局 / 进程不对）
    static CFAbsoluteTime sLastDiag = 0;
    CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
    if (t - sLastDiag >= 2.0) {
        sLastDiag = t;
        char diag[512] = {0};
        jfWorldCamDiag(diag, sizeof(diag));
        uint64_t rHit = 0, rTry = 0;
        jfWorldCamRetryStats(&rHit, &rTry);
        [self logLine:@"", [NSString stringWithUTF8String:diag]];
        // ★ v219.5：同址重读命中率 —— 高 = 读通道在抖（不是链坏了）；0/0 = 一次都没用到
        if (rTry > 0)
            [self logLine:@"",
                (unsigned long long)rHit, (unsigned long long)rTry,
                (double)rTry ? (double)rHit * 100.0 / (double)rTry : 0.0];
    }
    return NO;
}

- (int)readPlayersInto:(JFPlayerData *)out max:(int)max {
    if (!_attached || !jfMemReady() || !out || max <= 0) return 0;
    [self syncWorldFromSlot];
    // ★ 恢复原状：world → diag 打分（这段是原来就有的获取逻辑，不是我加的）
    JFWorldDiag d;
    memset(&d, 0, sizeof(d));
    d.world = _uworld;
    if (jf_plausible(_uworld)) jfWorldScore(_uworld, &d);
    d.world = _uworld;

    // 对象地址永远重读（除非这个世界的数组直接挂在 world 上）
    if (jf_plausible(_uworld) && d.obj != _uworld) {
        uint64_t o = jf_rd64(_uworld + (d.objOff ? d.objOff : jfwObjOff));
        if (jf_plausible(o)) d.obj = o;
        else if (jf_plausible(g_gameStateDirect)) d.obj = g_gameStateDirect;
        else { jfWorldUnpin(); return 0; }   // ★ v163：作废也走锁
    } else if (!jf_plausible(d.obj)) {
        if (jf_plausible(g_gameStateDirect)) d.obj = g_gameStateDirect;
    }
    if (!jf_plausible(d.obj)) return 0;

    int got = jfWorldPlayers(&d, out, max);
    if (got > 0) {
        jfRepairNames(out, got);              // ★ v137：ESP 用的名字也走同一套回修
    } else {
        // ★ v171：world 有效（相机链在读）但一个玩家都读不出来 → 把布局缓存作废，
        //   下一帧重新 jfWorldScore 一次。换图/换局/进场馆都可能让
        //   GameState/数组布局换上新的对象，缓存一直复用就会"永远 0 个框"。
        jfWorldForget();
    }
    return got;
}

@end



@implementation JFCore (GameProc)

// 新赛季/改名兜底：CodeV 的进程名可能变，也可能当前没开。
// 这里做一个"宽松查找"：先精确 CodeV，再按已知别名列表试，最后给出明确诊断。
//  （procbyname 是精确匹配，失败就一定是名字不对或进程不存在）
- (uint64_t)findGameProcLoose:(NSString **)nameOut {
    static const char *kNames[] = {
        "CodeV", "codev", "CodeV2", "Codev", "CODEV",
        "Valorant", "valorant", "VALORANT",
        "TGPASimulator", "tgpa",      // 部分包名/模拟器残留
        NULL
    };
    for (int i = 0; kNames[i]; i++) {
        uint64_t p = procbyname(kNames[i]);
        if (p && ds_isvalid(p)) {
            int pid = off_proc_p_pid ? (int)ds_kread32(p + off_proc_p_pid) : 0;
            if (pid > 0) {
                if (nameOut) *nameOut = [NSString stringWithUTF8String:kNames[i]];
                return p;
            }
        }
    }
    if (nameOut) *nameOut = nil;
    return 0;
}

@end
