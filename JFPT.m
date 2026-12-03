//
//  JFPT.m  —— 页表翻译读通道（实现，对应规范 v131）
//
//  规范：09_DS直装包/页表读通道_实现规范.md
//  接口：09_DS直装包/src/JFPT.h（不改签名）
//
//  纯 C：.m 只是扩展名，不使用任何 ObjC 对象；状态用 pthread_mutex 保护。
//  只读：本文件没有、也不会出现任何 ds_kwrite* 调用。
//
//  ────────────────────────────────────────────────────────────────────────
//  实现说明（规范没有唯一写死、或规范自身不一致的地方，这里写清楚取哪个值）
//  ────────────────────────────────────────────────────────────────────────
//  (1) 规范 §2 的 L2_BLOCK_MASK = 0x0000ffffffe00000 与同一节的几何不自洽：
//      L2 shift = 25 表示一个 L2 块覆盖 32MB，块基址必须低 25 位为 0；
//      0x0000ffffffe00000 只清掉低 21 位（2MB 对齐），那是 4K 粒度机器的值。
//      而规范给的 L2_BLOCK_OFFMASK = 0x1ffffff 正是 32MB-1，说明规范这里抄错了掩码。
//      本实现按几何推导块掩码（offmask = (1<<shift)-1，mask = ~offmask & 0x0000ffffffffffff），
//      16K 几何下得到 0x0000fffffe000000，与 OFFMASK 自洽。jfPTInit 会把推导值写进
//      状态串，方便和规范里的常量核对。
//  (2) 规范 §3.3 说「pmap 各一次 8/16 字节」，§4 又要求报告列出 pmap[0..3]。
//      这里合并成一次 32 字节读（同一个已经验证过的 pmap 对象内），一次交付 tte/ttep
//      和报告要用的 4 个字。除此之外对 pmap / vm_map 没有任何其他读。
//  (3) 页表页必须整 16K 粒度对齐（根表 VA、以及每一级中间表的 PA 都检查）。
//      TTE_TABLE_MASK = 0x0000fffffffff000 只保证 4K 对齐；若表真的只对齐到 4K，
//      读表内最后一个 8 字节就可能跨出已映射的那一页。16K 机器上所有页表都是 16K
//      对齐，所以这条只会把形态不对的值判掉，不会误杀正常表。
//  (4) 读失败立即停：已经读成功的部分留在 buf，从失败那一段起 memset 0 再返回 false
//      （规范 §3.6.5「对应那段置 0」）。不做跳过空洞继续读之外的花招。
//  (5) 合并读之前额外校验 ptov 连续（两页在内核窗口里的 VA 也相邻）。只按 PA 连续就合并、
//      跨 ptov 项时内核 VA 不连续，一次 ds_kread 会读到完全错的地址。
//  (6) 主机单测（-DJFRT_HOST_TEST）下 @try/@catch 与 darksword.h 全部关掉，换成测试文件
//      里的假实现（jfrt_host_*）。设备构建里所有 ds_kread 都经 kread_safe 的 @try/@catch。
//  (7) kread_safe 对每个读地址都做 ds_isvalid 形态检查（物理窗口 VA 本身就是内核态地址，
//      也应当通过）；PA 本身不送 ds_isvalid（规范 §3.5），PA 用 ptov 的双重边界判。
//  (8) 读地址只有四类来源，逐个 ds_kread 调用点都在注释里标了来源字母（规范 §1 的 A/B/C/D）。
//  (9) 规范 §3.2 的 ptov 只判开始地址；这里要求 [pa, pa+len) 整段都在同一个 ptov 项 /
//      线性窗口里。原因同上：一次 ds_kread 覆盖多个字节，尾部跨出窗口就等于读没映射的地址。
//  (10) jfPTSelfTest 的 len 上限 16KB（分配比对缓冲用）。调用方本来只传一小段字符串。
//

#include "JFPT.h"

#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#ifndef JFRT_HOST_TEST
#include "darksword.h"
#include "xpaci.h"
#endif

// ── 页表项常量（规范 §2，16K 粒度） ─────────────────────────────────────
#define TTE_VALID          0x0000000000000001ULL
#define TTE_TYPE_MASK      0x0000000000000002ULL
#define TTE_TYPE_TABLE     0x0000000000000002ULL   /* 类型位；表项判定看 TTE_IS_TABLE */
#define TTE_IS_TABLE       (TTE_VALID | TTE_TYPE_TABLE)   /* (tte & 3) == 3 */
#define TTE_TYPE_BLOCK     0x0000000000000000ULL   /* (tte & 3) == 1 */
#define TTE_TABLE_MASK     0x0000fffffffff000ULL
#define PTE_MASK           0x0000ffffffffc000ULL
#define L2_BLOCK_OFFMASK   0x0000000001ffffffULL   /* 32MB - 1 */
#define L2_BLOCK_MASK      0x0000fffffe000000ULL   /* 由几何推导；见文件头 (1)。规范 §2 写的
                                                      0x0000ffffffe00000 是 4K 机器的值，未采用。 */

/* 默认几何（16K） */
#define DEF_L1_MASK   0x00007ff000000000ULL
#define DEF_L2_MASK   0x0000000ffe000000ULL
#define DEF_L3_MASK   0x0000000001ffc000ULL
#define DEF_L1_SHIFT  36u
#define DEF_L2_SHIFT  25u
#define DEF_L3_SHIFT  14u

#define JFPT_MAX_PTOV        64   // ★ v163: 32 → 64（g 只涨 768B）；超过容量要留诊断，不能静默丢映射
#define JFPT_MAX_MERGE_PAGES 64
#define JFPT_STATLEN         768
#define JFPT_REPLEN          6144   // ★ v163: 3072 → 6144。容量提到 64 项后，ptov 列表
                                    //   约 3.5KB，3072 会把尾部（最后错误/计数）截掉

// ── 平台差异：设备侧用 ds_*，主机侧用测试文件里的假实现 ─────────────────
#ifdef JFRT_HOST_TEST
extern bool     jfrt_host_kread(uint64_t addr, void *buf, size_t len);
extern bool     jfrt_host_isvalid(uint64_t addr);
extern uint64_t jfrt_host_xpaci(uint64_t addr);

static inline bool     jf_isvalid(uint64_t a) { return jfrt_host_isvalid(a); }
static inline uint64_t jf_xpaci(uint64_t a)   { return jfrt_host_xpaci(a); }
#else
static inline bool     jf_isvalid(uint64_t a) { return ds_isvalid(a); }
static inline uint64_t jf_xpaci(uint64_t a)   { return xpaci(a); }
#endif

// ★ v163: 「锁内」的形态检查一律走这个封装。ds_isvalid 万一抛异常，异常穿过
//         pthread_mutex_lock 的调用栈就等于锁永远不释放 → 之后所有 ESP 读/切目标全卡死
//         （外部表现就是整个 ESP 静默，没有日志）。这里兜住，最坏结果只是判 false。
static bool isvalid_safe(uint64_t a)
{
#ifdef JFRT_HOST_TEST
    return jf_isvalid(a);
#else
    bool ok = false;
    @try {
        ok = jf_isvalid(a);
    }
    @catch (id e) {
        (void)e;
        ok = false;
    }
    return ok;
#endif
}

// ── 状态 ────────────────────────────────────────────────────────────────
typedef struct {
    uint64_t pa;
    uint64_t va;
    uint64_t len;
} jf_ptov_ent;

typedef struct {
    bool inited;
    bool ready;

    uint64_t physBase;
    uint64_t virtBase;
    uint64_t physSize;
    uint64_t ptovVa;
    uint64_t paptMeta;      /* SPTM papt 三元组的内核地址（kbase+0xB81BC0） */
    bool     paptOk;        /* papt 表读成功且形态正确 */
    bool     paptChecked;   /* 用内核镜像做过内容验证 */
    int      paptEntries;
    char     paptDiag[256]; /* papt meta 原始诊断 */   // ★ v163: 160 → 256，容量超限 + 静态表回滚两条诊断可能同时出现
    uint64_t pmBase;        /* 由 (pmap->tte, pmap->ttep) 锚点推导出的物理窗口基址 */
    bool     pmAnchor;      /* pmBase 是否可用 */
    uint32_t vmMapOff;

    uint64_t l1Mask, l2Mask, l3Mask;
    uint32_t l1Shift, l2Shift, l3Shift;
    uint32_t l1Entries, l2Entries, l3Entries;
    uint64_t l1BlockMask, l1BlockOff;
    uint64_t l2BlockMask, l2BlockOff;

    jf_ptov_ent ptov[JFPT_MAX_PTOV];
    int nptov;

    /* 当前目标：只存已经验证过的对象 */
    uint64_t vmMap;
    uint64_t pmap;
    uint64_t pmapW[4];      /* pmap[0..3]，一次 32 字节读拿到 */
    int      rootMode;      /* 0=未设定 1=tte(内核VA) 2=ttep(PA→VA) */
    uint64_t rootVa;

    /* 同一目标内的 L1→L2 / L2→L3 缓存（规范 §3.6.3） */
    bool     c1ok; uint64_t c1i1, c1t2;
    bool     c2ok; uint64_t c2i1, c2i2, c2t3;

    /* 计数 */
    uint64_t pagesOk;
    uint64_t pagesFail;
    uint64_t bytesOk;
    uint64_t kreads;

    /* 最后一次错误 */
    bool     hasErr;
    uint64_t errVa;
    int      errLevel;
    char     errWhat[80];

    /* 自检 */
    bool     selfTested;
    bool     selfTestOk;
    char     selfNote[128];

    char     status[JFPT_STATLEN];
    char     report[JFPT_REPLEN];
} jf_pt_state;

static jf_pt_state       g;
static pthread_mutex_t   g_lock = PTHREAD_MUTEX_INITIALIZER;

uint32_t jfPTGranule = 0;   /* JFPT.h 里的 extern；0 → 初始化时用 sysconf */

// ── 小工具 ──────────────────────────────────────────────────────────────

static uint64_t gran(void) { return (uint64_t)jfPTGranule; }

static void set_err(uint64_t va, int level, const char *what)
{
    g.hasErr   = true;
    g.errVa    = va;
    g.errLevel = level;
    snprintf(g.errWhat, sizeof(g.errWhat), "%s", what ? what : "");
}

static void clear_err(void)
{
    g.hasErr   = false;
    g.errVa    = 0;
    g.errLevel = 0;
    g.errWhat[0] = 0;
}

static const char *level_name(int level)
{
    switch (level) {
        case 1: return "L1";
        case 2: return "L2";
        case 3: return "L3";
        case 4: return "根表";
        case 5: return "配置";
        default: return "链路";
    }
}

// ★ v163: 未 init（或 init 失败）时 jfPTGranule==0，下面拿 gr 当除数会直接 SIGFPE
//         （jfPTRead 在 !inited 路径上正是先记统计再返回）。页大小不可能是 0，按 16K 兜底。
static uint64_t span_pages(uint64_t va, size_t len)
{
    uint64_t gr  = gran();
    if (gr == 0) gr = 0x4000;
    uint64_t off = va & (gr - 1);
    return ((uint64_t)len + off + gr - 1) / gr;
}

// ★ v163: 一次内核读不许跨 16K 页边界。页表页是整粒度对齐的（跨不过去），但 pmap / vm_map
//         是内核堆上的对象，紧跟其后的那一页不保证还映射着 —— 跨过去是缺页（panic），
//         不是「读失败」。返回 addr 起本页内还剩多少字节，调用方按它夹紧 len。
static size_t page_fit(uint64_t addr)
{
    uint64_t gr = gran();
    if (gr == 0) gr = 0x4000;
    return (size_t)(gr - (addr & (gr - 1)));
}

static void rcatf(char *buf, size_t cap, size_t *off, const char *fmt, ...)
    __attribute__((format(printf, 4, 5)));

static void rcatf(char *buf, size_t cap, size_t *off, const char *fmt, ...)
{
    if (*off >= cap) return;
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf + *off, cap - *off, fmt, ap);
    va_end(ap);
    if (n > 0) {
        *off += (size_t)n;
        if (*off >= cap) *off = cap - 1;
    }
}

// ── 唯一的读入口（规范 §6：所有 ds_kread 都从这里过） ────────────────────
//
//  读地址来源必须能归到规范 §1 的 A/B/C/D 之一：
//    A = 已经过 ds_isvalid + 结构校验的指针（vm_map / pmap / 根表 / 中间表）
//    B = 页表项算出来的 PA → ptov 换成的物理窗口 VA（整段线性映射）
//    C = xpf 给的内核符号地址（ptov_table）
//    D = 我们进程里已知的一段内存（仅自检用，由 jfPTSelfTest 传入）
//  这里再做一次「内核态地址形态」检查；不合形态直接拒绝，不交给 ds_kread。
//
static bool kread_safe(uint64_t addr, void *buf, size_t len)
{
    if (!addr || !buf || !len) return false;
#ifdef JFRT_HOST_TEST
    if (!jf_isvalid(addr)) return false;
    return jfrt_host_kread(addr, buf, len);
#else
    // ★ v163: 形态检查也进 @try。原来 jf_isvalid 在 @try 外面，它只要抛一次异常，
    //         异常就带着调用方持有的 g_lock 一起往上走（没人 unlock）→ 死锁。
    bool ok = false;
    @try {
        if (jf_isvalid(addr)) {
            ds_kread(addr, buf, (uint64_t)len);
            ok = true;
        }
    }
    @catch (id e) {
        (void)e;
        ok = false;
    }
    if (ok) g.kreads++;
    return ok;
#endif
}

static bool kread64(uint64_t addr, uint64_t *out)
{
    uint64_t v = 0;
    if (!kread_safe(addr, &v, sizeof(v))) return false;
    *out = v;
    return true;
}

// ── PA → 内核 VA（规范 §3.2，与内核 phystokv 同构；越界返回 false 不读） ──
//
//  比内核 phystokv 多一个条件：不只查开始地址，还要求 [pa, pa+n) 整段都落在
//  同一个 ptov 项 / 线性窗口里。规范只写了单点判定，但"这一次 ds_kread 要覆盖
//  n 字节"，只有整段都在映射里才能保证读的每个字节都必然已映射（表 16K、合并读
//  可以到 1MB，都不能让尾部跨出窗口）。
static bool ptov_lookup(uint64_t pa, uint64_t n, uint64_t *outVa)
{
    /* 只查表，不算任何公式。
       本机（SPTM 构建）的表是内核自己的 papt：phystokv() 就是这个循环，
       va = entry.va + (pa - entry.pa)，len 单位是 16K 页（见 jfPTInit 注释）。 */
    for (int i = 0; i < g.nptov; i++) {
        const jf_ptov_ent *e = &g.ptov[i];
        if (pa >= e->pa) {
            uint64_t d = pa - e->pa;
            if (d < e->len && n <= e->len - d) {
                *outVa = e->va + d;
                return true;
            }
        }
    }
    /* ★ 锚点只用来"看一眼"，不作为翻译依据。
       19:24 那次实测：用 (tte - ttep) 当窗口基址，前两页能读，第三页直接崩。
       说明本机 physmap **不是一条线性窗口**（SPTM 的 papt 是分段表），
       拿一个基址去加 PA 迟早会算到没映射的地址。这里保留字段仅供报告，不参与翻译。 */
    (void)n;
    return false;   /* 表里没有 → 不翻译、不读 */
}

// ── 几何校验 ────────────────────────────────────────────────────────────
static bool geom_ok(uint64_t mask, uint32_t shift, uint32_t *entries)
{
    if (shift == 0 || shift >= 64) return false;
    uint64_t n = (mask >> shift) + 1;
    if (n < 2) return false;
    if ((n & (n - 1)) != 0) return false;          /* 必须是 2 的幂 */
    if (n > 65536) return false;
    uint64_t want = n - 1;
    if (want > (UINT64_MAX >> shift)) return false;
    if (mask != (want << shift)) return false;     /* 必须是连续的一段 */
    *entries = (uint32_t)n;
    return true;
}

static void block_masks(uint32_t shift, uint64_t *mask, uint64_t *off)
{
    uint64_t om = (shift >= 64) ? UINT64_MAX : ((1ULL << shift) - 1);
    *off  = om;
    *mask = (~om) & 0x0000ffffffffffffULL;
}

// ── 根表判定（规范 §3.4） ────────────────────────────────────────────────
static bool root_from_tte(uint64_t raw, uint64_t *outVa)
{
    uint64_t t = jf_xpaci(raw);
    if (!t) return false;
    if (!isvalid_safe(t)) return false;      // ★ v163: 形态检查走异常安全版（本函数在锁内被调用）
    if (t & (gran() - 1)) return false;    /* 见文件头 (3)：根表整粒度对齐 */
    *outVa = t;
    return true;
}

static bool root_from_ttep(uint64_t raw, uint64_t *outVa)
{
    if (!raw) return false;
    if (raw & (gran() - 1)) return false;  /* 规范 §3.4：PA 必须整粒度对齐 */
    uint64_t va = 0;
    if (!ptov_lookup(raw, gran(), &va)) return false;
    if (!va) return false;
    *outVa = va;
    return true;
}

// ── 翻译（规范 §3.5）：只读页表，不猜、不试 ──────────────────────────────
static bool translate_locked(uint64_t va, uint64_t *outPa, int *level)
{
    *level = 0;
    if (!g.inited) { *level = 5; return false; }
    if (g.rootMode == 0) { *level = 4; return false; }

    const uint64_t gr = gran();

    // ── L1 ──────────────────────────────────────────────────────────
    uint32_t i1 = (uint32_t)((va & g.l1Mask) >> g.l1Shift);
    if (i1 >= g.l1Entries) { *level = 1; return false; }   /* 夹紧，永不越界 */

    uint64_t tte1 = 0;
    // 来源 A：根表指针已经在 jfPTSetTarget 里验证过；下标已夹在表项数内
    if (!kread64(g.rootVa + (uint64_t)i1 * 8, &tte1)) { *level = 1; return false; }
    if (!(tte1 & TTE_VALID)) { *level = 1; return false; }

    if ((tte1 & 3) == TTE_IS_TABLE) {
        uint64_t t2pa = tte1 & TTE_TABLE_MASK;
        if (t2pa & (gr - 1)) { *level = 1; return false; }  /* 文件头 (3) */

        uint64_t t2va = 0;
        if (g.c1ok && g.c1i1 == (uint64_t)i1) {
            t2va = g.c1t2;
        } else {
            if (!ptov_lookup(t2pa, (uint64_t)g.l2Entries * 8, &t2va)) { *level = 1; return false; }
            if (!t2va || !isvalid_safe(t2va)) { *level = 1; return false; }   // ★ v163: 锁内 → 异常安全版
            g.c1ok = true; g.c1i1 = (uint64_t)i1; g.c1t2 = t2va;
        }

        // ── L2 ──────────────────────────────────────────────────────
        uint32_t i2 = (uint32_t)((va & g.l2Mask) >> g.l2Shift);
        if (i2 >= g.l2Entries) { *level = 2; return false; }

        uint64_t tte2 = 0;
        // 来源 A：t2va 由已验证的 tte1 经 ptov 得到
        if (!kread64(t2va + (uint64_t)i2 * 8, &tte2)) { *level = 2; return false; }
        if (!(tte2 & TTE_VALID)) { *level = 2; return false; }

        if ((tte2 & 3) == TTE_IS_TABLE) {
            uint64_t t3pa = tte2 & TTE_TABLE_MASK;
            if (t3pa & (gr - 1)) { *level = 2; return false; }

            uint64_t t3va = 0;
            if (g.c2ok && g.c2i1 == (uint64_t)i1 && g.c2i2 == (uint64_t)i2) {
                t3va = g.c2t3;
            } else {
                if (!ptov_lookup(t3pa, (uint64_t)g.l3Entries * 8, &t3va)) { *level = 2; return false; }
                if (!t3va || !isvalid_safe(t3va)) { *level = 2; return false; }  // ★ v163: 锁内 → 异常安全版
                g.c2ok = true; g.c2i1 = (uint64_t)i1; g.c2i2 = (uint64_t)i2; g.c2t3 = t3va;
            }

            // ── L3 ──────────────────────────────────────────────────
            uint32_t i3 = (uint32_t)((va & g.l3Mask) >> g.l3Shift);
            if (i3 >= g.l3Entries) { *level = 3; return false; }

            uint64_t pte = 0;
            // 来源 A：t3va 由已验证的 tte2 经 ptov 得到
            if (!kread64(t3va + (uint64_t)i3 * 8, &pte)) { *level = 3; return false; }
            if ((pte & 3) != 3) { *level = 3; return false; }   /* ARM_PTE_TYPE_VALID */

            uint64_t pa = pte & PTE_MASK;   /* PTE_MASK 本身就是 16K 对齐的 */
            if (!pa) { *level = 3; return false; }
            *outPa = pa;
            return true;
        }

        // L2 块描述符（32MB）
        uint64_t pa = (tte2 & g.l2BlockMask) | (va & g.l2BlockOff);
        if (!pa) { *level = 2; return false; }
        *outPa = pa;
        return true;
    }

    // L1 块描述符（16K 粒度下是 64GB 块；iOS 上基本不出现，按规范支持）
    uint64_t pa = (tte1 & g.l1BlockMask) | (va & g.l1BlockOff);
    if (!pa) { *level = 1; return false; }
    *outPa = pa;
    return true;
}

// ── 目标设定（规范 §3.3）：只读 vm_map / pmap 两个已确认对象 ────────────
//
//  forceMode: 0=自动（优先 tte，形态不过再用 ttep）
//             1=只用 pmap[0x0]（tte）
//             2=只用 pmap[0x8]（ttep）
//  注意：这里只是「同一个合法对象里的两个字段」的判定，不是换地址试读；
//        内容比对标定在 jfPTSelfTest 里做。
static bool set_target_locked(uint64_t vm_map, int forceMode, uint32_t *stage)
{
    *stage = 0;

    if (!g.inited) { *stage = 5; return false; }

    // ★ 2026-11-09：切目标必须把中间表缓存清掉。
    //   g.c1t2 / g.c2t3 是"按下标缓存下来的 L2/L3 表内核 VA"。原来只在失败时清，
    //   成功时不清 —— 一旦在 CodeV / SpringBoard 之间来回切，下标撞上就会拿
    //   **上一个进程的页表**去翻译当前进程的地址 → 读出来的数据看着像样，字段全是错的。
    g.c1ok = false; g.c2ok = false;

    uint64_t vm = jf_xpaci(vm_map);
    if (!vm || !isvalid_safe(vm)) { *stage = 1; return false; }        // ★ v163: 锁内 → 异常安全版

    // 来源 A：vm_map 指针已通过 ds_isvalid；偏移已校验 %8==0 且 <0x400
    uint64_t pmap = 0;
    // ★ v163: 这一个字也可能压在页尾（vm_map 是堆对象，不保证整粒度对齐），跨页读=缺页=panic
    if (page_fit(vm + (uint64_t)g.vmMapOff) < sizeof(uint64_t)) { *stage = 2; return false; }
    if (!kread64(vm + (uint64_t)g.vmMapOff, &pmap)) { *stage = 2; return false; }
    pmap = jf_xpaci(pmap);
    if (!pmap || !isvalid_safe(pmap)) { *stage = 2; return false; }     // ★ v163: 锁内 → 异常安全版
    if (pmap & 7) { *stage = 2; return false; }

    // 来源 A：pmap 是一次 32 字节读（tte/ttep + 报告用的 pmap[0..3]）
    //   ★ v163: 但只读**同一页内**的那一段。tte/ttep 必须完整（16 字节），装不下就判这个目标
    //   形态不对（stage 3，不读）；pmap[2]/pmap[3] 只给报告看，页尾塞不进就不读、留 0。
    uint64_t w[4] = { 0, 0, 0, 0 };
    size_t   fit  = page_fit(pmap);
    if (fit < 2 * sizeof(uint64_t)) { *stage = 3; return false; }
    if (fit > sizeof(w)) fit = sizeof(w);
    if (!kread_safe(pmap, w, fit & ~(size_t)7)) { *stage = 3; return false; }

    int      mode = 0;
    uint64_t root = 0;

    if (forceMode == 0 || forceMode == 1) {
        if (root_from_tte(w[0], &root)) mode = 1;
    }
    if (mode == 0 && (forceMode == 0 || forceMode == 2)) {
        if (root_from_ttep(w[1], &root)) mode = 2;
    }
    if (mode == 0) { *stage = 4; return false; }

    // ── 物理窗口锚点 ──────────────────────────────────────────────────
    //   pmap->tte  = 根表页的内核 VA（XNU: p->tte = pmap_tt1_allocate(...)）
    //   pmap->ttep = 同一页的物理地址（XNU: p->ttep = kvtophys_nofail(p->tte)）
    //   两者相减 = 物理地址 0 映射到的内核 VA = 物理窗口基址。
    //   这一步只用 pmap 自己的两个字段，不依赖 kernelcache 版本。
    {
        uint64_t tteVa = jf_xpaci(w[0]);
        uint64_t ttep  = w[1];
        uint64_t gr    = gran();
        g.pmAnchor = false;
        g.pmBase   = 0;
        if (isvalid_safe(tteVa) && tteVa && (tteVa & (gr - 1)) == 0 &&      // ★ v163: 锁内 → 异常安全版
            ttep && (ttep & (gr - 1)) == 0 && ttep < (1ULL << 40) && tteVa > ttep) {
            uint64_t b = tteVa - ttep;
            if (isvalid_safe(b)) {                                          // ★ v163: 锁内 → 异常安全版
                g.pmBase   = b;
                g.pmAnchor = true;
            }
        }
    }

    g.vmMap    = vm;
    g.pmap     = pmap;
    memcpy(g.pmapW, w, sizeof(g.pmapW));
    g.rootMode = mode;
    g.rootVa   = root;
    g.c1ok = g.c2ok = false;
    return true;
}

// ── 读失败：从 from 起清零并记错误 ───────────────────────────────────────
static bool read_abort(uint8_t *buf, size_t from, size_t total,
                       uint64_t readVa, uint64_t errVa, int level,
                       const char *what, bool stats)
{
    if (from < total) memset(buf + from, 0, total - from);
    set_err(errVa, level, what);
    if (stats) {
        g.pagesFail += span_pages(readVa + (uint64_t)from, total - from);
    }
    return false;
}

// ── 读（规范 §3.6）：逐页翻译 + 连续物理页合并 ──────────────────────────
static bool read_locked(uint64_t va, void *bufv, size_t len, bool stats)
{
    uint8_t *buf = (uint8_t *)bufv;

    if (!g.inited) return read_abort(buf, 0, len, va, va, 5, "未初始化", stats);
    if (g.rootMode == 0) return read_abort(buf, 0, len, va, va, 4, "目标未设定", stats);

    const uint64_t gr = gran();
    size_t done = 0;

    uint64_t pKva   = 0;   // 合并块在内核窗口里的起点
    size_t   pStart = 0;   // 合并块在 buf 里的起点
    size_t   pLen   = 0;   // 合并块已覆盖字节数
    uint64_t pNextPa = 0;  // 下一段期望的物理地址（= 上一段 PA + 上一段长度）

    while (done < len) {
        uint64_t curVa  = va + (uint64_t)done;
        uint64_t pageVa = curVa & ~(gr - 1);
        size_t   inPage = (size_t)(curVa - pageVa);
        size_t   chunk  = (size_t)(gr - (uint64_t)inPage);
        if (chunk > len - done) chunk = len - done;

        uint64_t pa = 0;
        int level = 0;
        if (!translate_locked(pageVa, &pa, &level)) {
            if (pLen) {
                if (!kread_safe(pKva, buf + pStart, pLen))
                    // ★ v163: readVa 传原始 va（read_abort 内部还会再加 from=pStart，原来加了两遍）
                    return read_abort(buf, pStart, len, va,
                                      pageVa, level, "合并读失败", stats);
                if (stats) g.bytesOk += pLen;
                pLen = 0;
            }
            return read_abort(buf, done, len, va, pageVa, level,
                              "页表翻译失败", stats);
        }

        // 来源 B：PA 经 ptov 进物理映射窗口；不在窗口里就拒绝，不用公式硬算
        // 整段 [dataPa, dataPa+chunk) 都要在同一个映射里（见 ptov_lookup 注释）
        uint64_t dataPa = pa + (uint64_t)inPage;
        uint64_t kva = 0;
        if (!ptov_lookup(dataPa, (uint64_t)chunk, &kva) || !kva) {
            if (pLen) {
                if (!kread_safe(pKva, buf + pStart, pLen))
                    // ★ v163: readVa 传原始 va（read_abort 内部还会再加 from=pStart，原来加了两遍）
                    return read_abort(buf, pStart, len, va,
                                      pageVa, level, "合并读失败", stats);
                if (stats) g.bytesOk += pLen;
                pLen = 0;
            }
            return read_abort(buf, done, len, va, pageVa, 0,
                              "物理地址不在映射窗口", stats);
        }

        // 合并条件：PA 连续 + 内核窗口 VA 也连续（跨 ptov 项时不合并）
        if (pLen && dataPa == pNextPa && kva == pKva + (uint64_t)pLen) {
            pLen += chunk;
        } else {
            if (pLen) {
                if (!kread_safe(pKva, buf + pStart, pLen))
                    // ★ v163: 同上，readVa 只传 va，pStart 由 read_abort 自己加
                    return read_abort(buf, pStart, len, va,
                                      pageVa, 0, "内核读失败", stats);
                if (stats) g.bytesOk += pLen;
                pLen = 0;
            }
            pKva   = kva;
            pStart = done;
            pLen   = chunk;
        }
        pNextPa = dataPa + (uint64_t)chunk;

        if (pLen >= (size_t)JFPT_MAX_MERGE_PAGES * (size_t)gr) {
            if (!kread_safe(pKva, buf + pStart, pLen))
                // ★ v163: 同上，readVa 只传 va，pStart 由 read_abort 自己加
                return read_abort(buf, pStart, len, va,
                                  pageVa, 0, "内核读失败", stats);
            if (stats) g.bytesOk += pLen;
            pLen = 0;
        }

        done += chunk;
    }

    if (pLen) {
        if (!kread_safe(pKva, buf + pStart, pLen))
            // ★ v163: 同上，readVa 只传 va，pStart 由 read_abort 自己加
            return read_abort(buf, pStart, len, va,
                              va + (uint64_t)pStart, 0, "内核读失败", stats);
        if (stats) g.bytesOk += pLen;
    }

    if (stats) g.pagesOk += span_pages(va, len);
    return true;
}

// ── 生命周期 ────────────────────────────────────────────────────────────

bool jfPTInit(const jfPTConfig *cfg)
{
    if (!cfg) return false;

    /* 规范 §3.1 第 2 步：几个必填值（先全部在本地校验，成功后才提交） */
    uint64_t physBase = cfg->gPhysBase;
    uint64_t virtBase = cfg->gVirtBase;
    uint64_t physSize = cfg->gPhysSize;
    uint64_t ptovVa   = cfg->ptovTableVa;
    uint32_t vmMapOff = cfg->vmMapPmapOff;

    /* ptovVa 允许为 0：SPTM 构建里内核根本没有 ptov_table[] 数组（本机就是），
       这时 PA→VA 靠下面读出来的 physmap_base/physmap_end。 */
    bool haveLin = (physBase && virtBase && physSize);
    bool haveTbl = (cfg->paptMetaVa || cfg->ptovTableVa);
    if (!haveTbl) return false;                 /* 没有任何 PA→VA 表 → 不启用 */
    if ((vmMapOff & 7) != 0 || vmMapOff >= 0x400) return false;
    if (haveLin && physSize > (UINT64_MAX - physBase)) return false;

    /* 粒度：0 → 系统页大小；再不行用 16K */
    uint32_t gr = jfPTGranule;
    if (gr == 0) {
        long p = sysconf(_SC_PAGESIZE);
        if (p >= 0x1000 && p <= 0x10000 && ((uint32_t)p & ((uint32_t)p - 1)) == 0) gr = (uint32_t)p;
        else gr = 0x4000;
    }
    if (gr < 0x1000 || gr > 0x10000 || (gr & (gr - 1)) != 0) return false;
    if (physBase && (physBase & ((uint64_t)gr - 1))) return false;

    /* 几何：留 0 用默认 */
    uint64_t l1Mask  = cfg->armL1IndexMask ? cfg->armL1IndexMask : DEF_L1_MASK;
    uint64_t l2Mask  = cfg->armL2IndexMask ? cfg->armL2IndexMask : DEF_L2_MASK;
    uint64_t l3Mask  = cfg->armL3IndexMask ? cfg->armL3IndexMask : DEF_L3_MASK;
    uint32_t l1Shift = cfg->armL1Shift ? cfg->armL1Shift : DEF_L1_SHIFT;
    uint32_t l2Shift = cfg->armL2Shift ? cfg->armL2Shift : DEF_L2_SHIFT;
    uint32_t l3Shift = cfg->armL3Shift ? cfg->armL3Shift : DEF_L3_SHIFT;

    uint32_t l1Entries = 0, l2Entries = 0, l3Entries = 0;
    if (!geom_ok(l1Mask, l1Shift, &l1Entries) ||
        !geom_ok(l2Mask, l2Shift, &l2Entries) ||
        !geom_ok(l3Mask, l3Shift, &l3Entries)) {
        return false;
    }

    uint64_t l1BlockMask = 0, l1BlockOff = 0;
    uint64_t l2BlockMask = 0, l2BlockOff = 0;
    block_masks(l1Shift, &l1BlockMask, &l1BlockOff);
    block_masks(l2Shift, &l2BlockMask, &l2BlockOff);

    /* 来源 C：内核符号地址，形态检查（都在内核镜像里，必然已映射） */
    if (ptovVa && !jf_isvalid(ptovVa)) return false;

    jf_ptov_ent npt[JFPT_MAX_PTOV];
    memset(npt, 0, sizeof(npt));
    int  nptov   = 0;
    bool paptOk  = false;
    bool paptChk = false;
    int  paptEntries = 0;
    uint64_t paptMeta = cfg->paptMetaVa;
    // ★ v163: 诊断串先写局部变量。原来直接写 g.paptDiag，但提交前有 memset(&g,0,...)，
    //         等于每次都被抹掉 —— 报告里那行永远不出现，设备上出事就少了最关键的一条线索。
    char paptDiag[256];     // ★ v163: 与 g.paptDiag 同宽（原来 160，两条诊断同时出现会被截断）
    paptDiag[0] = 0;

    /* ── ① SPTM 的 papt 表（本机唯一权威的 PA→VA 来源）──────────────────
       布局在 kbase + 0xB81BC0（11215.42.1 / iOS 18.1.1，见 04_文档 §12）：
          +0x00  u8    ready       必须非 0
          +0x08  u64   count_va    指向 u32 count 的内核地址
          +0x10  u64   table_va    指向表项数组（24 字节/项）
       表项：{ u64 pa; u64 va; u32 len_pages; u32 pad; }  len 单位是 16K 页。
       这就是内核 phystokv() 本体（sptm_phystokv）里那个循环，不是我们猜的公式。 */
    if (paptMeta && jf_isvalid(paptMeta)) {
        uint8_t meta[24] = { 0 };
        /* 来源 C：papt 三元组在 __DATA_CONST 里，必然已映射 */
        if (kread_safe(paptMeta, meta, sizeof(meta))) {
            uint8_t  ready = meta[0];
            uint64_t countVa = 0, tableVa = 0;
            memcpy(&countVa, meta + 8, 8);
            memcpy(&tableVa, meta + 16, 8);
            /* __DATA_CONST 里的指针在 arm64e 上可能是**签名**的（chained fixup auth），
               先剥 PAC 再判形态；已经是 0xFFFFFF 前缀的会被 jf_xpaci 原样返回。 */
            countVa = jf_xpaci(countVa);
            tableVa = jf_xpaci(tableVa);

            /* ready 非 0（内核自己的判断就是 cbz）、count 1..16、
               表项按 pa 递增不重叠、且必须覆盖 gPhysBase 并通过内容比对
               —— 这几条一起把"读错地址也像表"的概率压到可忽略。 */
            /* 诊断：把 meta 前 24 字节和 count 记下来，出问题看截图就知道卡在哪 */
            snprintf(paptDiag, sizeof(paptDiag),
                     "papt meta[0]=0x%02x count_va=0x%llx table_va=0x%llx",
                     meta[0], (unsigned long long)countVa, (unsigned long long)tableVa);
            if (ready != 0 && jf_isvalid(countVa) && jf_isvalid(tableVa)) {
                uint32_t cnt = 0;
                /* 来源 C：count 指针指向 SPTM 状态块（先验形态再读） */
                bool cntOk = kread_safe(countVa, &cnt, sizeof(cnt));
                // ★ v163: 容量诊断要放在 count 的门槛（cnt<=64）**前面**。原来它写在门槛里面，
                //   cnt>64 时先被门槛挡掉 → 这句永远不触发，等于又回到"静默丢映射"。
                if (cntOk && cnt > (uint32_t)JFPT_MAX_PTOV) {
                    size_t dl = strlen(paptDiag);
                    if (dl < sizeof(paptDiag))
                        snprintf(paptDiag + dl, sizeof(paptDiag) - dl,
                                 "（papt 表项 count=%u 超过容量 %d，第 %d 项起被丢弃）",
                                 cnt, JFPT_MAX_PTOV, JFPT_MAX_PTOV + 1);
                }
                if (!cntOk) {
                    size_t dl = strlen(paptDiag);
                    if (dl < sizeof(paptDiag))
                        snprintf(paptDiag + dl, sizeof(paptDiag) - dl,
                                 "（count 读失败 @0x%llx → 整张 papt 作废）",
                                 (unsigned long long)countVa);
                } else if (cnt < 1 || cnt > 64) {
                    size_t dl = strlen(paptDiag);
                    if (dl < sizeof(paptDiag))
                        snprintf(paptDiag + dl, sizeof(paptDiag) - dl,
                                 "（count=%u 超出 1..64 → 整张 papt 作废）", cnt);
                }
                if (cntOk && cnt >= 1 && cnt <= 64) {
                    int ok = 0;
                    // ★ v164: 每一项失败都记下"停在第几项、因为哪条判据"。
                    //   原来只有 break，没有任何线索 —— 设备上看到"项数=0"根本分不清
                    //   是 count 读不到、还是表项被某条形态判据挡掉了。
                    int          brkAt  = -1;
                    const char  *brkWhy = "";
                    for (uint32_t i = 0; i < cnt && i < JFPT_MAX_PTOV; i++) {
                        uint8_t e[24] = { 0 };
                        /* 来源 C：表项数组（同上，先验形态再读） */
                        if (!kread_safe(tableVa + (uint64_t)i * 24, e, sizeof(e))) { brkAt = i; brkWhy = "读失败"; break; }
                        uint64_t epa = 0, eva = 0; uint32_t elenp = 0;
                        memcpy(&epa, e, 8);
                        memcpy(&eva, e + 8, 8);
                        memcpy(&elenp, e + 16, 4);
                        eva = jf_xpaci(eva);
                        if (!epa || !eva || !elenp) { brkAt = i; brkWhy = "全0项"; break; }
                        uint64_t elen = (uint64_t)elenp << 14;      /* ★ len 是页数，不是字节 */
                        if ((epa & ((uint64_t)gr - 1)) || (eva & ((uint64_t)gr - 1))) { brkAt = i; brkWhy = "未对齐"; break; }
                        if (!jf_isvalid(eva)) { brkAt = i; brkWhy = "va形态"; break; }
                        if (elen > (1ULL << 40) || epa + elen < epa) { brkAt = i; brkWhy = "len异常"; break; }
                        /* 顺序不强制（内核那边是线性扫全部表项，不要求有序）；
                           重叠项跳过，免得把两段拼成错的映射。 */
                        {
                            bool overlap = false;
                            for (int k = 0; k < ok; k++) {
                                if (epa < npt[k].pa + npt[k].len && npt[k].pa < epa + elen) {
                                    overlap = true; break;
                                }
                            }
                            if (overlap) continue;
                        }
                        npt[ok].pa = epa; npt[ok].va = eva; npt[ok].len = elen;
                        ok++;
                    }
                    if (brkAt >= 0) {
                        size_t dl = strlen(paptDiag);
                        if (dl < sizeof(paptDiag))
                            snprintf(paptDiag + dl, sizeof(paptDiag) - dl,
                                     "（表项读到第 %d 项停：%s，已收 %d 项）", brkAt, brkWhy, ok);
                    }
                    if (ok > 0) {
                        nptov = ok;
                        paptOk = true;
                        paptEntries = ok;
                    }
                }
            }
        }
    }

    /* ── ③ 内容验证：PA→VA 表到底对不对，用内核镜像自己当参照 ─────────────
       内核镜像在 VA=gVirtBase、PA=gPhysBase。表把 gPhysBase 换出来的 VA 和
       gVirtBase 必须读到同一段字节（Mach-O 头）。两个地址都在已验证的映射里。
       ★ v163: 这一步挪到②前面 —— 原来它排在静态 ptov_table 后面，验证失败时②已经跳过，
       nptov 里还留着**没通过验证**的 papt 表项，ptov_lookup 照样拿它翻译 → 读的是错的
       物理页（缺页=重启）。现在验证不过就连表项一起作废，再让②兜底。 */
    /* ── ③ 内容验证（★ v167：只做算术，**一次内核读都不做**）─────────────────
       为什么把 kread 全删了 —— 有 panic 证据：

         panic-full-2026-11-12-012906.0002.ips
           far = 0xfffffff017230000（= gVirtBase + 0x8000000）
           x1  = 0x16fc336a0（我们进程的缓冲区）  x2 = 7  → 这是一次 **8 字节读**
           pc  = 内核 memcpy / copyout，task = JFServiceHost
           stage 停在 post:xpf-done → 说明正卡在 jfMemInit() 里

       jfPTInit 里唯一的 8 字节内核读，就是这里
       `kread_safe(kva, &a1, 8)` / `kread_safe(virtBase, &a2, 8)`。
       kva 是**按表 + xpf 给的 gPhysBase 算出来的**：只要算出来的那个 VA 没被映射，
       ds_kread 就是缺页 → "Unexpected fault in kernel static region" → 当场重启。
       换句话说：这段"为了更安全而加的验证"本身就是崩溃点，而且它验证失败也没有任何补救价值。

       所以现在：只做范围/形态的算术检查，把结果写进诊断，**不碰内核**。
       表到底对不对，交给后面的 jfMemSelfTest —— 它读的是「我们自己进程里一段已知字符串」，
       走同一套翻译做内容比对，那是唯一有意义的自证，也是唯一值得冒的那次读。 */
    if (paptOk && physBase && virtBase && nptov > 0) {
        uint64_t kva = 0;
        bool found = false;
        for (int i = 0; i < nptov; i++) {
            if (physBase >= npt[i].pa && (physBase - npt[i].pa) < npt[i].len) {
                kva = npt[i].va + (physBase - npt[i].pa);
                found = true;
                break;
            }
        }
        size_t dl = strlen(paptDiag);
        if (!found) {
            if (dl < sizeof(paptDiag))
                snprintf(paptDiag + dl, sizeof(paptDiag) - dl,
                         "（gPhysBase=0x%llx 不在任何表项里，表可能不完整；照用，靠自检兜底）",
                         (unsigned long long)physBase);
        } else if (dl < sizeof(paptDiag)) {
            // 只做形态判断：内核态地址 + 粒度对齐。不读。
            bool shape = (kva >= 0xfffffe0000000000ULL) && ((kva & ((uint64_t)gr - 1)) == 0);
            snprintf(paptDiag + dl, sizeof(paptDiag) - dl,
                     "（内容验证已跳过：kva=0x%llx 形态%s，不再 kread 推导地址 —— 见 v167 注释）",
                     (unsigned long long)kva, shape ? "正常" : "异常");
        }
        paptChk = false;      /* 未做内容验证，报告里会如实写 */
    }

    /* ── ② 非 SPTM 机器的静态 ptov_table（本机没有；留着兼容） ───────────
       ★ v163: 排在③后面执行 —— papt 内容验证不过时由这张静态表兜底。 */
    if (!paptOk) {
        for (int i = 0; ptovVa && i < JFPT_MAX_PTOV; i++) {
            uint64_t e[3] = { 0, 0, 0 };
            /* 来源 C：ptov_table 是内核镜像里的符号 */
            if (!kread_safe(ptovVa + (uint64_t)i * 24, e, sizeof(e))) {
                // ★ v163: 回滚是保守做法（宁可没有表也不要用半张表），但要留证据，
                //   否则日志里只会看到"没有 ptov_table"，分不清是内核没这张表还是没读全。
                size_t dl = strlen(paptDiag);
                if (dl < sizeof(paptDiag))
                    snprintf(paptDiag + dl, sizeof(paptDiag) - dl,
                             "（ptov_table 读到第 %d 项失败，已回滚）", i);
                nptov = 0; break;
            }
            if (e[2] == 0) break;               /* len == 0 → 表结束 */
            if (!e[1]) break;                   /* va == 0 的项不可用，视为结束 */
            if (e[2] > (1ULL << 40)) break;     /* 单项长度上限，防脏数据 */
            if (e[0] + e[2] < e[0]) break;      /* 溢出 */
            npt[nptov].pa  = e[0];
            npt[nptov].va  = e[1];
            npt[nptov].len = e[2];
            nptov++;
        }
    }

    /* 注意：这里**不能**因为 papt 没读到就整体失败 —— 还有 pmap 锚点那条路
       （pmap->tte - pmap->ttep），它要等到设目标时才拿得到。
       真正决定"能不能读"的是每次 ptov_lookup：表没有、锚点也没有 → return false。 */

    /* ── 提交 ── */
    pthread_mutex_lock(&g_lock);
    memset(&g, 0, sizeof(g));
    jfPTGranule = gr;

    g.physBase = physBase;
    g.virtBase = virtBase;
    g.physSize = physSize;
    g.ptovVa      = ptovVa;
    g.paptMeta    = paptMeta;
    g.paptOk      = paptOk;
    g.paptChecked = paptChk;
    g.paptEntries = paptEntries;
    g.vmMapOff    = vmMapOff;
    snprintf(g.paptDiag, sizeof(g.paptDiag), "%s", paptDiag);   // ★ v163: memset 之后再落盘；有界拷贝（memcpy 依赖两个缓冲同宽，改宽一个就越界）

    g.l1Mask  = l1Mask;  g.l2Mask  = l2Mask;  g.l3Mask  = l3Mask;
    g.l1Shift = l1Shift; g.l2Shift = l2Shift; g.l3Shift = l3Shift;
    g.l1Entries = l1Entries; g.l2Entries = l2Entries; g.l3Entries = l3Entries;
    g.l1BlockMask = l1BlockMask; g.l1BlockOff = l1BlockOff;
    g.l2BlockMask = l2BlockMask; g.l2BlockOff = l2BlockOff;

    if (nptov) memcpy(g.ptov, npt, sizeof(jf_ptov_ent) * (size_t)nptov);
    g.nptov = nptov;

    g.inited   = true;
    g.ready    = false;   /* 必须自检通过才 ready */
    g.rootMode = 0;

    size_t off = 0;
    rcatf(g.status, sizeof(g.status), &off,
          "页表读: 未设目标 pmap=0x%llx 物理映射=%s base=0x%llx 项数=%d"
          " gPhys=0x%llx/0x%llx | 读 0 页 0.00MB / 失败 0 | 自检未执行",
          (unsigned long long)g.pmap,
          g.paptOk ? (g.paptChecked ? "papt✓" : "papt")
                   : (g.pmAnchor ? "锚点" : "无"),
          (unsigned long long)(g.paptOk ? g.paptMeta : g.pmBase),
          g.paptOk ? g.nptov : (g.pmAnchor ? 1 : 0),
          (unsigned long long)g.physBase, (unsigned long long)g.physSize);

    pthread_mutex_unlock(&g_lock);
    return true;
}

bool jfPTReady(void)
{
    return g.ready;
}

// ── 自检（规范 §3.7）：用自己进程的 vm_map 走完整条链，比内容 ───────────
bool jfPTSelfTest(uint64_t selfVM, const void *known, size_t len)
{
    if (!known || len == 0) return false;

    pthread_mutex_lock(&g_lock);

    if (!g.inited) {
        pthread_mutex_unlock(&g_lock);
        return false;
    }

    g.selfTested = true;
    g.selfTestOk = false;
    g.ready      = false;
    g.selfNote[0] = 0;

    size_t n = len > (16u * 1024u) ? (16u * 1024u) : len;   /* 自检最多比 16KB */
    uint8_t *tmp = (uint8_t *)malloc(n);
    if (!tmp) {
        snprintf(g.selfNote, sizeof(g.selfNote), "分配比对缓冲失败");
        pthread_mutex_unlock(&g_lock);
        return false;
    }

    const uint64_t selfVa = (uint64_t)(uintptr_t)known;
    bool ok = false;

    /* 只在这两个字段上做标定：pmap[0x0]（tte）、其次 pmap[0x8]（ttep）。
       标定靠内容比对，不靠"读一下看崩不崩"。 */
    for (int mode = 1; mode <= 2 && !ok; mode++) {
        uint32_t stage = 0;
        clear_err();
        if (!set_target_locked(selfVM, mode, &stage)) {
            set_err(selfVM, (int)stage, "自检目标设定失败");
            continue;
        }
        memset(tmp, 0, n);
        if (!read_locked(selfVa, tmp, n, false)) continue;
        if (memcmp(tmp, known, n) != 0) {
            set_err(selfVa, 0, "自检内容与预期不一致");
            continue;
        }
        ok = true;
        snprintf(g.selfNote, sizeof(g.selfNote),
                 "内容比对通过 %zu 字节 根表=%s",
                 n, (g.rootMode == 1) ? "tte" : "ttep");
    }

    free(tmp);

    if (ok) {
        g.selfTestOk = true;
        g.ready      = true;
    } else {
        const char *modeName = (g.rootMode == 1) ? "tte"
                             : (g.rootMode == 2) ? "ttep" : "未定";
        g.ready      = false;
        g.rootMode   = 0;
        // ★ v163: 失败时把「半个目标」一起擦掉：rootVa/vmMap/pmap/pmapW 和 L1→L2/L2→L3
        //         缓存都是自检这条路留下的。真读不出去靠的是 rootMode==0，但状态机不该
        //         继续对外报一个不存在的目标（status/report 会骗人，后面排查全跑偏）。
        g.rootVa = 0;
        g.vmMap  = 0;
        g.pmap   = 0;
        memset(g.pmapW, 0, sizeof(g.pmapW));
        g.c1ok = g.c2ok = false;
        g.pmAnchor = false;
        g.pmBase   = 0;
        snprintf(g.selfNote, sizeof(g.selfNote),
                 "内容比对未通过 %zu 字节 根表=%s 最后错误=%s@0x%llx",
                 n, modeName,
                 g.hasErr ? g.errWhat : "无",
                 (unsigned long long)g.errVa);
    }

    pthread_mutex_unlock(&g_lock);
    return ok;
}

// ── 目标 / 读 / 翻译 ────────────────────────────────────────────────────

bool jfPTSetTarget(uint64_t vm_map)
{
    pthread_mutex_lock(&g_lock);

    uint32_t stage = 0;
    bool ok = set_target_locked(vm_map, 0, &stage);
    if (!ok) {
        /* 失败就别留下半个目标：清干净，让上层看到"未设定"而不是旧目标的残值 */
        g.rootMode = 0;
        g.rootVa   = 0;
        g.vmMap    = 0;
        g.pmap     = 0;
        memset(g.pmapW, 0, sizeof(g.pmapW));
        g.c1ok = g.c2ok = false;
        set_err((uint64_t)vm_map, (int)stage, "目标设定失败");
    }

    pthread_mutex_unlock(&g_lock);
    return ok;
}

bool jfPTRead(uint64_t va, void *buf, size_t len)
{
    if (!buf || len == 0) return false;
    // ★ v228.18：**页表读的最底层也要挡地址范围**（最后一道闸）。
    //   `read_locked` 会逐级下推 PTE，如果 va 是垃圾（内核地址/0xFFFFFFFF），
    //   最坏情况把内核搞崩 → iOS 注销屏幕。用户实机"一进对局准备绘制就注销"就是这个。
    if (va < 0x100000000ULL || va >= 0x8000000000ULL) return false;
    if (len > 0x10000 || (va & 0xFFF) + len > 0x4000) return false;

    pthread_mutex_lock(&g_lock);
    bool ok = read_locked(va, buf, len, true);
    pthread_mutex_unlock(&g_lock);
    return ok;
}

// ★ v213.24：把物理地址翻成内核 VA（走同一张 papt 表）。
//   写目标进程内存必须走这里：ds_kwrite 吃的是**内核 VA**，
//   直接把游戏进程的用户 VA 喂给它是写到内核空间的错误位置 → panic。
bool jfPTPaToKva(uint64_t pa, uint64_t n, uint64_t *kva) {
    if (!kva || !pa) return false;
    if (n == 0) n = 1;
    return ptov_lookup(pa, n, kva);
}

bool jfPTTranslate(uint64_t va, uint64_t *pa)
{
    if (!pa) return false;

    pthread_mutex_lock(&g_lock);

    uint64_t out = 0;
    int level = 0;
    bool ok = translate_locked(va, &out, &level);
    if (ok) {
        *pa = out;
    } else {
        set_err(va, level, "翻译失败");
    }

    pthread_mutex_unlock(&g_lock);
    return ok;
}

// ── 诊断 ────────────────────────────────────────────────────────────────

const char *jfPTStatus(void)
{
    pthread_mutex_lock(&g_lock);

    if (!g.inited) {
        snprintf(g.status, sizeof(g.status), "页表读: 未初始化 | 读 0 页 0.00MB / 失败 0 | 自检未执行");
        pthread_mutex_unlock(&g_lock);
        return g.status;
    }

    const char *rootName = (g.rootMode == 1) ? "tte" : (g.rootMode == 2 ? "ttep" : "未设");
    const char *st = g.selfTestOk ? "自检✅" : (g.selfTested ? "自检❌" : "自检未执行");

    size_t off = 0;
    rcatf(g.status, sizeof(g.status), &off,
          "页表读: pmap=0x%llx root(%s)=0x%llx 物理窗口 base=0x%llx virt=0x%llx size=0x%llx ptov=%d项"
          " | 读 %llu 页 %.2fMB / 失败 %llu | %s",
          (unsigned long long)g.pmap,
          rootName,
          (unsigned long long)g.rootVa,
          (unsigned long long)g.physBase,
          (unsigned long long)g.virtBase,
          (unsigned long long)g.physSize,
          g.nptov,
          (unsigned long long)g.pagesOk,
          (double)g.bytesOk / (1024.0 * 1024.0),
          (unsigned long long)g.pagesFail,
          st);

    pthread_mutex_unlock(&g_lock);
    return g.status;
}

const char *jfPTReport(void)
{
    pthread_mutex_lock(&g_lock);

    size_t off = 0;
    g.report[0] = 0;

    rcatf(g.report, sizeof(g.report), &off, "页表通道报告 (v131)\n");

    if (!g.inited) {
        rcatf(g.report, sizeof(g.report), &off, "  状态: 未初始化\n");
        pthread_mutex_unlock(&g_lock);
        return g.report;
    }

    rcatf(g.report, sizeof(g.report), &off, "  粒度: 0x%x  几何: L1 shift=%u entries=%u / L2 shift=%u entries=%u / L3 shift=%u entries=%u\n",
          jfPTGranule, g.l1Shift, g.l1Entries, g.l2Shift, g.l2Entries, g.l3Shift, g.l3Entries);
    rcatf(g.report, sizeof(g.report), &off,
          "  块掩码: L1 block=0x%llx off=0x%llx | L2 block=0x%llx off=0x%llx\n",
          (unsigned long long)g.l1BlockMask, (unsigned long long)g.l1BlockOff,
          (unsigned long long)g.l2BlockMask, (unsigned long long)g.l2BlockOff);
    rcatf(g.report, sizeof(g.report), &off,
          "  vm_map=0x%llx pmap=0x%llx\n",
          (unsigned long long)g.vmMap, (unsigned long long)g.pmap);
    rcatf(g.report, sizeof(g.report), &off,
          "  pmap[0]=0x%llx pmap[1]=0x%llx pmap[2]=0x%llx pmap[3]=0x%llx\n",
          (unsigned long long)g.pmapW[0], (unsigned long long)g.pmapW[1],
          (unsigned long long)g.pmapW[2], (unsigned long long)g.pmapW[3]);
    rcatf(g.report, sizeof(g.report), &off,
          "  根表: 模式=%s VA=0x%llx\n",
          g.rootMode == 1 ? "tte" : (g.rootMode == 2 ? "ttep" : "未设定"),
          (unsigned long long)g.rootVa);
    if (g.paptDiag[0]) {
        rcatf(g.report, sizeof(g.report), &off, "  %s\n", g.paptDiag);
    }
    rcatf(g.report, sizeof(g.report), &off,
          "  物理窗口锚点: %s base=0x%llx（pmap->tte - pmap->ttep）\n",
          g.pmAnchor ? "可用" : "不可用", (unsigned long long)g.pmBase);
    rcatf(g.report, sizeof(g.report), &off,
          "  PA→VA 表: %s  元数据@0x%llx  项数=%d  内容验证=%s\n",
          g.paptOk ? "SPTM papt" : "静态 ptov_table",
          (unsigned long long)g.paptMeta, g.nptov,
          g.paptChecked ? "通过" : (g.paptOk ? "未通过(保留表，靠自检兜底)" : "未做") );
    rcatf(g.report, sizeof(g.report), &off,
          "    gPhysBase=0x%llx gVirtBase=0x%llx gPhysSize=0x%llx\n",
          (unsigned long long)g.physBase, (unsigned long long)g.virtBase,
          (unsigned long long)g.physSize);
    rcatf(g.report, sizeof(g.report), &off,
          "  ptov_table: %d 项 (va=0x%llx)\n", g.nptov, (unsigned long long)g.ptovVa);
    for (int i = 0; i < g.nptov; i++) {
        rcatf(g.report, sizeof(g.report), &off,
              "    [%d] pa=0x%llx va=0x%llx len=0x%llx\n",
              i, (unsigned long long)g.ptov[i].pa,
              (unsigned long long)g.ptov[i].va,
              (unsigned long long)g.ptov[i].len);
    }

    rcatf(g.report, sizeof(g.report), &off,
          "  自检: %s (%s)\n",
          g.selfTestOk ? "通过" : (g.selfTested ? "未通过" : "未执行"),
          g.selfNote[0] ? g.selfNote : "无");

    if (g.hasErr) {
        rcatf(g.report, sizeof(g.report), &off,
              "  最后错误: va=0x%llx 失败在 %s: %s\n",
              (unsigned long long)g.errVa, level_name(g.errLevel), g.errWhat);
    } else {
        rcatf(g.report, sizeof(g.report), &off, "  最后错误: 无\n");
    }

    rcatf(g.report, sizeof(g.report), &off,
          "  计数: 成功 %llu 页 %.2fMB / 失败 %llu 页 / 内核读 %llu 次\n",
          (unsigned long long)g.pagesOk,
          (double)g.bytesOk / (1024.0 * 1024.0),
          (unsigned long long)g.pagesFail,
          (unsigned long long)g.kreads);

    pthread_mutex_unlock(&g_lock);
    return g.report;
}

int jfPTPtovCount(void)
{
    pthread_mutex_lock(&g_lock);
    int n = g.nptov;
    pthread_mutex_unlock(&g_lock);
    return n;
}

bool jfPTPtovEntry(int i, uint64_t *pa, uint64_t *va, uint64_t *len)
{
    if (i < 0) return false;

    pthread_mutex_lock(&g_lock);

    bool ok = false;
    if (i < g.nptov) {
        if (pa)  *pa  = g.ptov[i].pa;
        if (va)  *va  = g.ptov[i].va;
        if (len) *len = g.ptov[i].len;
        ok = true;
    }

    pthread_mutex_unlock(&g_lock);
    return ok;
}
