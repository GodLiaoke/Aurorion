# Aurorion

iOS 端 KRW 起爆 + 宿主渲染工程（SpringBoard CAContext 绘制），目标 iOS 15.0+ (arm64e)。
当前版本：**v238**（内存闸合并 / 起爆失败中文诊断 / UI 与 ESP 绘制优化）。

---

## 1. 目录结构

```
.
├── JFCore.m / JFPT.m / JFMem.m …   主工程源码（20 个 .m + 头文件）
├── main.m                           入口
├── res/                             Info.plist / ents.plist / 图标 / 字体 / kernelcache
├── tests/                           offset_audit.py（偏移对账）、preflight.sh、jf_world_test.c
├── tools/                           diff_versions.py
├── Vendor/darksword-kexploit/       DS 链源码（darksword / offsets / utils / pe / TaskRop）
├── ci/compile_check.py              编译检查脚本（CI 用，Python）
├── ci/compat-headers/               仅语法检查用的声明垫片（不参与链接）
├── build_pure.sh                    构建脚本 → build/Aurorion.ipa（未签名）
└── .github/workflows/build.yml      CI：编译检查 + 打包
```

---

## 2. 构建依赖

| 依赖 | 说明 |
|---|---|
| macOS + Xcode | 需要 `xcrun --sdk iphoneos --show-sdk-path` 可用 |
| `Vendor/darksword-kexploit/` | **已随仓库提供**（DS 链源码） |
| `Vendor/darksword-headers/` | ⚠️ 未随仓库提供，来自 DarkSpeed 包 |
| `Vendor/darksword-lib/choma/` | ⚠️ 未随仓库提供 |
| `Vendor/darksword-lib-thin/libxpf.dylib` | ⚠️ 未随仓库提供（预编译 thin 库） |
| `Vendor/darksword-lib-thin/libgrabkernel2.dylib` | ⚠️ 未随仓库提供（预编译 thin 库） |

带 ⚠️ 的四项是第三方预编译件，**本仓库不含**。把它们按上面的路径放进 `Vendor/` 即可。

> 注意：公共仓库里能搜到的 XPF（`opa334/XPF`）是 C++ 三参数版本，
> 跟本工程用的单参数 C 版 `xpf_start_with_kernel_path(const char *)` **API 不兼容**，
> 不能拿来顶替，必须用 DarkSpeed 包内的 `darksword-headers` + `darksword-lib-thin`。

---

## 3. 构建

```bash
# 直接编（仓库内自带 DS 链，会自动识别）
OUT=$PWD/build_v238 ./build_pure.sh

# 想用外部 DarkSpeed-main：
VENDOR=/path/to/DarkSpeed-main OUT=$PWD/build_v238 ./build_pure.sh

# 开发者版（跳过卡密校验，只给自己调）
DEV_NOAUTH=1 OUT=$PWD/build_dev ./build_pure.sh
```

产物：`build_v238/Aurorion.ipa`（**未签名**），签名用你自己的证书，
entitlements 见 `res/ents.plist`。装机器前先确认机型与 iOS 版本在偏移表覆盖范围内。

---

## 4. 编译检查（无需真机）

```bash
python3 ci/compile_check.py     # 逐文件 clang -fsyntax-only，全过输出 COMPILE_OK
```

CI（`.github/workflows/build.yml`）在每次 push 时跑这个检查；
`Vendor/` 里预编译件齐全时，还会顺手打包出 ipa 作为构建产物（Artifact）。

---

## 5. 离线自检

```bash
python3 tests/offset_audit.py   # 偏移常量 vs IDA 实证值，共 75 条
bash tests/run.sh               # 对账 + 世界链/相机/骨骼单元测试
```

---

## 6. v238 改动摘要

1. **内存不足启动不了**：UI 的 `jfBootMemOK` 与起爆闸 `jfMemoryGate` 两套阈值合并为一份 `jfMemNeedPlan`；
   清理走 `malloc_zone_pressure_relief` 真正归还页（`free()` 在 iOS 上不减 footprint）；
   新增深度清理（还 zone → 释放可重建绘制缓存 → 逼内核回收文件缓存）；内存不够不再自动重试。
2. **起爆失败提示**：新增 `jfBootFailReasonCN`，按失败分类给中文原因 + 处置建议，不再只抛英文阶段名。
3. **UI / 绘制**：主按钮 16pt 连续圆角 + 外发光 + 顶部高光 + 闪电图标；面板深色渐变；
   悬浮菜单外阴影；游戏内方框保留原黑垫底白线，增加四角角标（小框不画）。

详细逐条对照见 `修复说明_v238.md`。

---

## 7. 免责

仅供自有设备研究与调试使用。
