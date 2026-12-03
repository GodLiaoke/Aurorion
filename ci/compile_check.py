#!/usr/bin/env python3
# ─────────────────────────────────────────────────────────────
# 编译检查（arm64e / iPhoneOS SDK）
#   python3 ci/compile_check.py            # 门禁：本项目 20 个源文件
#   GROUP=vendor python3 ci/compile_check.py   # 参考：DS 链 14 个文件
#   GROUP=all    python3 ci/compile_check.py   # 两组都跑
#
# 只做 -fsyntax-only：不链接、不打包、不产出 ipa。
# 环境变量：
#   SDK=/path/iPhoneOS16.5.sdk   （不设就自动 xcrun）
#   NO_MODULES=1                  Linux 交叉检查时关掉 module map
# 退出码：0 = 门禁组全过；>0 = 门禁组失败文件数
# ─────────────────────────────────────────────────────────────
import os
import subprocess
import sys

ROOT = os.path.dirname(os.path.abspath(os.path.dirname(__file__)))
os.chdir(ROOT)

GROUP = os.environ.get("GROUP", "project")

PROJECT_SRCS = [
    "JFCore.m", "JFPT.m", "JFMem.m", "JFWorld.m", "JFESP.m", "JFUI.m",
    "JFImg.m", "JFHost.m", "JFLuminMenu.m", "JFSecure.m", "JFTrap.m",
    "JFBundle.m", "JFAnti.m", "JFExpire.m", "JFPin.m", "JFCard.m",
    "JFLicenseGate.m", "JFTouch.m", "JFKeepAlive.m", "main.m",
]

VENDOR_SRCS = [
    "darksword.m", "offsets.m", "utils.m", "decrypt.m", "persistence.m",
    "pe/vfs.m", "pe/sbx.m", "pe/vnode.m",
    "TaskRop/RemoteCall.m", "TaskRop/exc.m", "TaskRop/thread.m",
    "TaskRop/vm.m", "TaskRop/pac.m", "TaskRop/cachedataoff.m",
]
# findcachedataoff.m 的真实文件名
VENDOR_SRCS[-1] = "TaskRop/findcachedataoff.m"


def find_sdk():
    sdk = os.environ.get("SDK", "").strip()
    if sdk and os.path.isdir(sdk):
        return sdk
    try:
        out = subprocess.run(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"],
                             capture_output=True, text=True, timeout=60)
        p = out.stdout.strip()
        if os.path.isdir(p):
            return p
    except Exception:
        pass
    return ""


def main():
    sdk = find_sdk()
    if not sdk:
        print("找不到 iPhoneOS SDK（设 SDK= 或 xcrun --sdk iphoneos --show-sdk-path 失败）")
        print("COMPILE_FAIL")
        return 1

    kx = os.path.join(ROOT, "Vendor", "darksword-kexploit")
    if not os.path.isdir(kx):
        print("找不到 DS 链：%s" % kx)
        print("COMPILE_FAIL")
        return 1

    inc = ["-I" + kx, "-I%s/pe" % kx, "-I%s/TaskRop" % kx,
           "-I" + os.path.join(ROOT, "ci", "compat-headers"),
           "-I" + os.path.join(ROOT, "src")]
    # DarkSpeed 官方头文件/库存在时优先用它们，垫片自然退居其后
    for d in ("Vendor/darksword-headers", "Vendor/darksword-lib/choma"):
        p = os.path.join(ROOT, d)
        if os.path.isdir(p):
            inc.append("-I" + p)

    flags = ["-target", "arm64e-apple-ios15.0", "-isysroot", sdk,
             "-O2", "-fobjc-arc", "-w", "-fvisibility=hidden"]
    if os.environ.get("NO_MODULES", "0") != "1":
        flags += ["-fmodules", "-fcxx-modules"]

    print("== SDK: %s" % sdk)
    print("== GROUP: %s" % GROUP)
    print()

    gate_fail = 0
    ran = False

    def run(label, files, gate):
        print("──── %s ────" % label)
        passed = failed = 0
        failed_list = []
        for f in files:
            if not os.path.isfile(f):
                print("❌ 缺文件: %s" % f)
                failed += 1
                failed_list.append("%s(缺失)" % f)
                continue
            r = subprocess.run(["clang", "-fsyntax-only"] + flags + inc + [f],
                               capture_output=True, text=True)
            if r.returncode != 0:
                errs = [l for l in (r.stderr or "").splitlines() if "error:" in l]
                print("❌ %s  (%d error)" % (f, len(errs)))
                for l in errs[:6]:
                    print("     " + l.strip())
                failed += 1
                failed_list.append("%s(%d)" % (f, len(errs)))
            else:
                passed += 1
        print("→ 通过 %d / %d，失败 %d" % (passed, len(files), failed))
        if failed_list:
            print("  失败清单: " + " ".join(failed_list))
        print()
        return failed if gate else 0

    if GROUP in ("project", "all"):
        ran = True
        gate_fail = run("项目源码", PROJECT_SRCS, True)
    if GROUP in ("vendor", "all"):
        ran = True
        run("DS 链（参考组，不进 CI 门禁）",
            ["Vendor/darksword-kexploit/" + f for f in VENDOR_SRCS], False)

    if not ran:
        print("未知 GROUP: %s（project / vendor / all）" % GROUP)
        return 1

    print("════════════════════════════════════")
    if GROUP == "vendor":
        print(" 参考组跑完（不进门禁）")
        print(" COMPILE_OK")
        return 0
    if gate_fail == 0:
        print(" 门禁组全部通过")
        print(" COMPILE_OK")
        return 0
    print(" 门禁组失败 %d 个文件" % gate_fail)
    print(" COMPILE_FAIL")
    return gate_fail


if __name__ == "__main__":
    sys.exit(main())
