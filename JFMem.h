//
//  JFMem.h  （v131 —— 页表翻译读通道的门面）
//
//  这一层只做三件事：
//    1. 收下 XPF 从本机 kernelcache 现算的物理窗口/pmap 偏移（以及 16K 页表几何）
//    2. 把「目标进程 vm_map」交给 JFPT
//    3. 转发读请求 / 状态
//
//  它已经**不再**：
//    · 碰 ipc_space / ipc_entry（那条路要在目标 ipc 表里扫 entry，偏移错一次就重启）
//    · 用 mach_vm_read_overwrite（iOS 18 的 mach trap 过滤一旦生效就全废）
//    · 做任何「换个候选偏移再读一次」的试探
//

#ifndef JFMem_h
#define JFMem_h

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/// XPF 现算的结构偏移。itkSpace 参数已不再使用（保留只为不改老调用点）。
void jfMemSetKernelOffsets(uint32_t itkSpace, uint32_t vmMapPmap);

/// 物理映射窗口三元组（内核里 gPhysBase / gVirtBase / gPhysSize 三个变量的**值**）
/// 以及 ptov_table[] 的内核虚拟地址。
void jfMemSetPhysWindow(uint64_t gPhysBase, uint64_t gVirtBase,
                        uint64_t gPhysSize, uint64_t ptovTableVa);

/// SPTM 的 papt 表元数据地址（= kernel_base + 0xB81BC0）。
/// 本机（iOS 18.1.1 / A18 / __DATA_SPTM）没有 ptov_table[]，phystokv 就是查这张表。
void jfMemSetPaptMeta(uint64_t metaVa);

/// 16K 粒度页表几何（全 0 用默认：L1 36/0x00007ff000000000…）
void jfMemSetPageGeometry(uint64_t l1Mask, uint64_t l2Mask, uint64_t l3Mask,
                          uint32_t l1Shift, uint32_t l2Shift, uint32_t l3Shift);

/// 初始化（读 ptov_table，只读内核符号，安全）。幂等。
bool jfMemInit(void);

/// 通道是否可用（自检通过后为 true）
bool jfMemReady(void);

/// ★ v244：清掉通道的"已初始化/就绪/目标"状态，下一次 jfMemInit 会重新建页表通道。
///   用途：游戏进程重启（同一次提权）后，旧的 vm_map/目标缓存不能再用。
void jfMemReset(void);

/// 自检：用**我们自己进程**的 vm_map 走完整条链，把本模块里一段已知字符串读回来比对。
/// selfVM 传 task_get_vm_map(task_self)。失败不会启用通道。
bool jfMemSelfTest(uint64_t selfVM);

/// ★ v223.1：用**指定 vm_map** 读指定 VA 的已知内容做自检。
/// 拿不到自己 task->vm_map 时用目标进程的 vm_map + 主镜像 magic，效果等价。
bool jfMemSelfTestAt(uint64_t vmMap, uint64_t va, const void *known, size_t len);

/// 设定目标进程的 vm_map（调用方用 task_get_vm_map(task) 拿到）
bool jfMemSetTargetVM(uint64_t vmMap);

/// 兼容老调用：给 task，内部 task_get_vm_map
bool jfMemSetTargetTask(uint64_t task);

/// 当前读的目标 vm_map（没设过返回 0）
uint64_t jfMemTargetVM(void);

/// 读目标进程内存
bool jfMemRead(uint64_t va, void *buf, size_t len);

/// 一行状态（给日志）
const char *jfMemStatus(void);

/// ★ v223.1：最后一条失败原因（一句话），jfMemStatus 被底层覆盖时看这个
const char *jfMemLastDiag(void);

/// 多行报告（只含已验证事实）
const char *jfMemReport(void);

#ifdef __cplusplus
}
#endif

#endif /* JFMem_h */
