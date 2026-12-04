// ─────────────────────────────────────────────────────────────
// 仅用于 CI 语法检查的声明垫片，不参与编译产物、不参与链接。
//
// 真实的 xpf.h 随 DarkSpeed 的 Vendor/darksword-headers 一起分发，
// 不在本仓库内。本文件只按代码里的实际调用点补上声明，
// 让 CI 能把 offsets.m / utils.m 跑过类型检查。
//
// 实机构建请用官方头文件覆盖本路径（或把 -I 指到官方目录）。
// ─────────────────────────────────────────────────────────────
#ifndef JF_CI_XPF_SHIM_H
#define JF_CI_XPF_SHIM_H

#include <stdint.h>
#include <xpc/xpc.h>

int          xpf_start_with_kernel_path(const char *kernelPath);
uint64_t     xpf_item_resolve(const char *name);
uint64_t     xpf_gett1szboot(void);
xpc_object_t xpf_construct_offset_dictionary(const char *sets[]);
const char  *xpf_get_error(void);
void         xpf_stop(void);

#endif
