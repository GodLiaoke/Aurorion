//
//  JFPT.h  （v131 —— 页表翻译读通道）
//
//  为什么要换掉旧通道：
//    · vmmapremotepage 每读一页改一次目标 vm_map_entry → UAF → panic（已废弃）
//    · ipc 端口改名 + vm_read_overwrite 靠 mach trap，且要在目标 ipc 表里扫
//      entry（读大量地址）→ 一旦偏移算错就是读没映射的内核地址 → panic
//
//  现在这条路一个"猜"的地址都没有：
//
//      vm_map ──+xpf偏移──▶ pmap ──+0x0/0x8──▶ 根页表 ──L1→L2→L3──▶ 物理地址 PA
//      PA ──ptov_table / gPhysBase+gVirtBase──▶ 内核里"永远已映射"的物理映射窗口 VA
//      ds_kread(VA)
//
//  为什么这样读不会崩内核（三条硬性质）：
//    ① 每一个要读的地址，要么来自「已经成功读过一次的合法结构」（task→vm_map→pmap→页表），
//       要么来自「物理地址 → 物理映射窗口」这一步 —— 内核把**整块 DRAM** 都线性映射在内核态，
//       所以 [gPhysBase, gPhysBase+gPhysSize) 里的任何 PA 换出来的 VA 一定已映射。
//    ② 页表项的下标被表大小（16K 粒度的 2048 项 / 根表 8~2048 项）严格夹住，永不越界。
//    ③ 任何一步结构不对（valid 位、type、指针形态、PA 超界）就直接返回 false 打日志，
//       绝不再"换下一个候选地址去试试"。启动时还会用「读自己进程里一段已知字符串」做内容比对标定，
//       标定不过就整个通道不启用。
//
//  也就是说：最坏结果是「读失败」，不是「重启」。
//

#ifndef JFPT_h
#define JFPT_h

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// ── 配置：全部由 XPF 从本机 kernelcache 现算，或由调用方给常量 ──────────────
typedef struct {
    // 物理映射窗口的三元组（内核里 gPhysBase / gVirtBase / gPhysSize 三个变量的**值**）
    uint64_t gPhysBase;
    uint64_t gVirtBase;
    uint64_t gPhysSize;

    // ptov_table[] 的**内核虚拟地址**（xpf kernelSymbol.ptov_table）
    //   每项 24 字节：{ uint64 pa; uint64 va; uint64 len; }，len==0 表示表结束（最多 8 项）
    uint64_t ptovTableVa;

    // vm_map 结构里 pmap 指针的偏移（xpf kernelStruct.vm_map.pmap）
    uint32_t vmMapPmapOff;

    // SPTM 的物理地址换算表（papt）三元组的内核地址 = kernelBase + 0xB81BC0。
    //   本机（iOS 18.1.1 / A18 / __DATA_SPTM）内核里**没有** ptov_table[]，
    //   phystokv() = sptm_phystokv() 就是查这张表：
    //       +0x00 u8  ready  +0x08 u64 count_va  +0x10 u64 table_va
    //       表项 24 字节 { u64 pa; u64 va; u32 len_pages; u32 pad }，len 单位是 16K 页
    //   留 0 = 不用这张表（非 SPTM 机器走 ptov_table）。
    uint64_t paptMetaVa;

    // 16K 粒度页表几何（留 0 用内置默认值）
    //   默认：L1 mask 0x00007ff000000000 shift 36
    //         L2 mask 0x0000000ffe000000 shift 25
    //         L3 mask 0x0000000001ffc000 shift 14
    uint64_t armL1IndexMask;
    uint64_t armL2IndexMask;
    uint64_t armL3IndexMask;
    uint32_t armL1Shift;
    uint32_t armL2Shift;
    uint32_t armL3Shift;
} jfPTConfig;

// 页大小（16K 设备用 0x4000；4K 用 0x1000）。留 0 时用 sysconf 结果。
extern uint32_t jfPTGranule;

// ── 生命周期 ────────────────────────────────────────────────────────────

// 灌配置 + 读 ptov_table（只读内核镜像里的符号，安全）。幂等。
bool jfPTInit(const jfPTConfig *cfg);

// 是否已初始化且自检通过
bool jfPTReady(void);

// 自检：用「我们自己进程的 vm_map」走完整条链，把 known/len 这段我们自己内存读回来比对。
//   selfVM 传 task_get_vm_map(task_self)。
//   这一步同时把 pmap->tte 的偏移（0x0 或 0x8）标定掉。
//   失败返回 false，绝不启用通道。
bool jfPTSelfTest(uint64_t selfVM, const void *known, size_t len);

// ── 目标 ────────────────────────────────────────────────────────────────

// 设定目标进程的 vm_map（调用方用 task_get_vm_map(task) 拿到）。
// 只读 vm_map / pmap / 根页表这三层合法对象，做形态验证后缓存。
bool jfPTSetTarget(uint64_t vm_map);

// 读目标进程内存。成功返回 true 且 buf 填满 len。
bool jfPTRead(uint64_t va, void *buf, size_t len);

// 把 va 翻译成物理地址（诊断用；不读内存）
bool jfPTTranslate(uint64_t va, uint64_t *pa);

// ★ v213.24：物理地址 → 内核 VA（写目标进程内存用；要求 [pa,pa+n) 整段在同一映射里）
bool jfPTPaToKva(uint64_t pa, uint64_t n, uint64_t *kva);

// ── 诊断 ────────────────────────────────────────────────────────────────

// 一行状态：链路上的地址 + 计数 + 最后一次错误
const char *jfPTStatus(void);

// 多行报告（给日志用）；只包含已经读过/已验证的值，不含任何"候选"
const char *jfPTReport(void);

// 遍历 ptov_table 的结果（启动日志用）
int  jfPTPtovCount(void);
bool jfPTPtovEntry(int i, uint64_t *pa, uint64_t *va, uint64_t *len);

#ifdef __cplusplus
}
#endif

#endif /* JFPT_h */
