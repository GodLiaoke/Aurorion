//
//  JFMem.m  （v131 —— 页表翻译读通道的门面，实现在 JFPT.m）
//
//  v130 及以前这里是 ipc 端口改名 + vm_read_overwrite。那条路的问题：
//    · 要在目标的 ipc_space 里扫 entry（最多 0x4000 条），读的是「算出来的地址」
//    · 偏移哪怕只错一个字段，扫的就是随机内核地址 → 缺页 → 重启
//  实测这台机器上 proc_task() 给的都不是真 task，所以那条路从根上就没稳住过。
//
//  现在这一层只是把 XPF 现算的常量喂给 JFPT，然后把 Read 转发过去。
//  所有读地址的来源、边界、校验都在 JFPT.m 里，见那里的注释。
//

#import "JFMem.h"
#import "JFPT.h"

#include <stdio.h>
#include <string.h>

#include "darksword.h"
#include "utils.h"

// ── 状态 ─────────────────────────────────────────────────────────────

static jfPTConfig g_cfg;
static bool       g_inited = false;
static bool       g_ready  = false;

// 当前读的目标 vm_map（SpringBoard 悬浮窗那条路会临时切目标再切回来）
static uint64_t   g_targetVM = 0;
static char       g_lastDiag[512] = "未初始化";

// 自检用的已知串（.rodata，地址就是它自己）
static const char jf_mem_probe[] __attribute__((used)) =
    "JF-PT-SELFTEST-7a1c-4e9b-<page-table-walk>";

// ── 配置入口 ─────────────────────────────────────────────────────────

void jfMemSetKernelOffsets(uint32_t itkSpace, uint32_t vmMapPmap) {
    (void)itkSpace;                 // 页表通道完全不碰 ipc_space
    if (vmMapPmap >= 8 && vmMapPmap < 0x400 && (vmMapPmap % 8) == 0) {
        g_cfg.vmMapPmapOff = vmMapPmap;
    }
}

void jfMemSetPhysWindow(uint64_t gPhysBase, uint64_t gVirtBase,
                        uint64_t gPhysSize, uint64_t ptovTableVa) {
    g_cfg.gPhysBase    = gPhysBase;
    g_cfg.gVirtBase    = gVirtBase;
    g_cfg.gPhysSize    = gPhysSize;
    g_cfg.ptovTableVa  = ptovTableVa;
}

void jfMemSetPaptMeta(uint64_t metaVa) {
    g_cfg.paptMetaVa = metaVa;
}

void jfMemSetPageGeometry(uint64_t l1Mask, uint64_t l2Mask, uint64_t l3Mask,
                          uint32_t l1Shift, uint32_t l2Shift, uint32_t l3Shift) {
    g_cfg.armL1IndexMask = l1Mask;
    g_cfg.armL2IndexMask = l2Mask;
    g_cfg.armL3IndexMask = l3Mask;
    g_cfg.armL1Shift = l1Shift;
    g_cfg.armL2Shift = l2Shift;
    g_cfg.armL3Shift = l3Shift;
}

// ── 生命周期 ─────────────────────────────────────────────────────────

bool jfMemInit(void) {
    if (g_inited) return g_ready;
    g_inited = true;

    if (!g_cfg.vmMapPmapOff) {
        snprintf(g_lastDiag, sizeof(g_lastDiag),
                 "没有 vm_map->pmap 偏移（XPF 没算出来）");
        g_ready = false;
        g_inited = false;           /* 允许下次重试 */
        return false;
    }
    if (!g_cfg.paptMetaVa && !g_cfg.ptovTableVa) {
        snprintf(g_lastDiag, sizeof(g_lastDiag),
                 "没有 PA→VA 表：papt 元数据地址和 ptov_table 都是 0（读通道不启用）");
        g_ready = false;
        g_inited = false;
        return false;
    }
    g_ready = jfPTInit(&g_cfg);
    if (!g_ready) {
        snprintf(g_lastDiag, sizeof(g_lastDiag), "JFPT 初始化失败：%s", jfPTStatus());
        g_inited = false;           /* 允许下次重试（比如 xpf 这轮没起来） */
    } else {
        snprintf(g_lastDiag, sizeof(g_lastDiag), "JFPT 初始化完成，等待自检");
    }
    return g_ready;
}

bool jfMemReady(void) { return g_ready && jfPTReady(); }

// ★ v244：游戏进程重启后，旧的 vm_map/目标缓存必须作废；下一次 jfMemInit 重新初始化。
void jfMemReset(void) {
    g_inited = false;
    g_ready = false;
    g_targetVM = 0;
}

// ★ v223.1：把"为什么没起来"的**一句话原因**暴露出去（jfMemStatusStr 里有时被 JFPT 覆盖掉）
const char *jfMemLastDiag(void) { return g_lastDiag; }

// ★ v223.1：**用指定 vm_map 读指定 VA 的已知内容做自检**。
//   场景：预装/挂游戏时拿不到"我们自己"的 task->vm_map（jf_run 16/18 就是这个：
//   `vm_map=0x0 pmap=0x0`，于是整条读通道永远起不来）。但**目标进程的 vm_map 我们是有的**，
//   而页表翻译本来就是"用目标 vm_map 翻译目标地址"——拿主镜像的 mach magic 当已知串，
//   验证效果完全等价，而且不需要我们自己的 task。
bool jfMemSelfTestAt(uint64_t vmMap, uint64_t va, const void *known, size_t len) {
    if (!g_inited) jfMemInit();
    if (!g_ready) return false;
    if (!vmMap || !va || !known || len == 0) return false;
    bool ok = jfPTSelfTest(vmMap, (const void *)(uintptr_t)va, len);
    if (!ok) {
        snprintf(g_lastDiag, sizeof(g_lastDiag), "按指定 vm_map 自检失败：%s", jfPTStatus());
        return false;
    }
    g_ready = true;
    snprintf(g_lastDiag, sizeof(g_lastDiag), "按指定 vm_map 自检通过（va=0x%llX）",
             (unsigned long long)va);
    return true;
}

bool jfMemSelfTest(uint64_t selfVM) {
    if (!g_inited) jfMemInit();
    if (!g_ready) return false;

    if (!selfVM) {
        uint64_t t = ds_get_our_task();
        if (t) selfVM = task_get_vm_map(t);
    }
    if (!selfVM) {
        snprintf(g_lastDiag, sizeof(g_lastDiag), "自检拿不到我们自己的 vm_map");
        g_ready = false;
        return false;
    }

    uint64_t va = (uint64_t)(uintptr_t)jf_mem_probe;
    bool ok = jfPTSelfTest(selfVM, (const void *)(uintptr_t)va, sizeof(jf_mem_probe));
    // ★ v163: 自检会把 JFPT 的当前目标换成「我们自己进程」的 pmap（这是它的标定副作用），
    //         这一步不经过本层，所以 g_targetVM 必须跟着改。否则 JFCore 的 jfReadMem /
    //         jfSafeReadForVM 会拿「jfMemTargetVM() == 目标 vm_map」这条快路径跳过切目标，
    //         然后按我们自己的页表去翻译游戏/SpringBoard 的地址 —— 读出来是错数据或直接失败。
    g_targetVM = ok ? selfVM : 0;   // ★ v163: 失败连目标一起清，不留旧值骗上层
    snprintf(g_lastDiag, sizeof(g_lastDiag), "%s", jfPTStatus());
    if (!ok) g_ready = false;
    return ok;
}

// ── 目标 ─────────────────────────────────────────────────────────────

bool jfMemSetTargetVM(uint64_t vmMap) {
    if (!g_inited) jfMemInit();
    if (!g_ready) {
        snprintf(g_lastDiag, sizeof(g_lastDiag), "通道没就绪：%s", jfPTStatus());
        return false;
    }
    bool ok = jfPTSetTarget(vmMap);
    g_targetVM = ok ? vmMap : 0;    /* 失败一定要清掉，否则切换判断会跳过重试 */
    snprintf(g_lastDiag, sizeof(g_lastDiag), "%s", jfPTStatus());
    return ok;
}

bool jfMemSetTargetTask(uint64_t task) {
    if (!task) return false;
    uint64_t vm = task_get_vm_map(task);
    return jfMemSetTargetVM(vm);
}

uint64_t jfMemTargetVM(void) { return g_targetVM; }

bool jfMemRead(uint64_t va, void *buf, size_t len) {
    if (!buf || !len) return false;
    // ★ v228.18：**所有跨进程读的总入口都要挡地址范围**（防内核 panic / 注销屏幕）。
    //   用户实机："开了功能，一进对局准备绘制就注销" —— 崩溃点在 AutoPilot 首次 attach 的
    //   页表翻译上。某个偏移读到垃圾（0xFFFFFFFF / 内核地址）就直接交给翻译，
    //   最坏情况把内核搞崩。这里挡死：只允许 iOS 用户空间 + 不跨太多页。
    if (va < 0x100000000ULL || va >= 0x8000000000ULL) return false;
    if (len > 0x10000) return false;
    if ((va & 0xFFF) + len > 0x4000) return false;
    if (!jfMemReady()) return false;
    return jfPTRead(va, buf, len);
}

// ── 诊断 ─────────────────────────────────────────────────────────────

const char *jfMemStatus(void) {
    return jfPTStatus();
}

const char *jfMemReport(void) {
    return jfPTReport();
}
