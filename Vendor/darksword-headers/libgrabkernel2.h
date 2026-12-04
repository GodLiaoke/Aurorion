// ─────────────────────────────────────────────────────────────
// 仅用于 CI 语法检查的声明垫片，不参与编译产物、不参与链接。
// 真实头文件随 DarkSpeed 的 Vendor/darksword-headers 分发。
// 本仓库源码只 import 它、未直接调用其函数，
// 声明按 libgrabkernel2 公开 API 给出，保证类型检查可过。
// ─────────────────────────────────────────────────────────────
#ifndef JF_CI_LIBGRABKERNEL2_SHIM_H
#define JF_CI_LIBGRABKERNEL2_SHIM_H

#import <Foundation/Foundation.h>

bool grab_kernelcache(NSString *outPath);
bool grab_kernelcache_for(NSString *osStr, NSString *build, NSString *modelIdentifier, NSString *boardConfig, NSString *outPath);
bool grab_kernelcache_for_build_number(NSString *build, NSString *outPath);
bool grab_images(NSString *outDir);
bool grab_images_for(NSString *osStr, NSString *build, NSString *modelIdentifier, NSString *boardConfig, NSString *outDir);
int  grabkernel(char *downloadPath, int isResearchKernel);

#endif
