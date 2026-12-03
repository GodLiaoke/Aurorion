#!/bin/bash
# ─────────────────────────────────────────────────────────────
# 编译检查（arm64e / iPhoneOS SDK）
#   ★ 兼容 macOS 自带的 bash 3.2（不用数组传参、不用 local -a）
#
# 只做 -fsyntax-only：不链接、不打包、不产出 ipa。
#
#   GROUP=project  本项目 20 个 .m（门禁，必须 0 error）【默认】
#   GROUP=vendor   DS 链 14 个 .m（缺 DS 私有头会报错，仅参考）
#   GROUP=all      两组都跑，只有 project 决定退出码
#
# 用法：
#   bash ci/compile-check.sh
#   SDK=/path/iPhoneOS16.5.sdk NO_MODULES=1 bash ci/compile-check.sh   # Linux
# 退出码：0 = 门禁组全过；>0 = 门禁组失败文件数
# ─────────────────────────────────────────────────────────────
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1

GROUP="${GROUP:-project}"

SDK="${SDK:-$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null || true)}"
if [ -z "$SDK" ] || [ ! -d "$SDK" ]; then
  echo "找不到 iPhoneOS SDK（设 SDK= 或 xcrun --sdk iphoneos --show-sdk-path 失败）"
  echo "COMPILE_FAIL"
  exit 1
fi

KX="$ROOT/Vendor/darksword-kexploit"
if [ ! -d "$KX" ]; then
  echo "找不到 DS 链：$KX"
  echo "COMPILE_FAIL"
  exit 1
fi

INC="-I$KX -I$KX/pe -I$KX/TaskRop -I$ROOT/ci/compat-headers -I$ROOT/src"
# DarkSpeed 官方头文件/库存在时优先用它们，垫片自然退居其后
[ -d "$ROOT/Vendor/darksword-headers" ] && INC="$INC -I$ROOT/Vendor/darksword-headers"
[ -d "$ROOT/Vendor/darksword-lib/choma" ] && INC="$INC -I$ROOT/Vendor/darksword-lib/choma"

FLAGS="-target arm64e-apple-ios15.0 -isysroot $SDK -O2 -fobjc-arc -w -fvisibility=hidden"
if [ "${NO_MODULES:-0}" != "1" ]; then
  FLAGS="$FLAGS -fmodules -fcxx-modules"
fi

PROJECT_SRCS="JFCore.m JFPT.m JFMem.m JFWorld.m JFESP.m JFUI.m
JFImg.m JFHost.m JFLuminMenu.m JFSecure.m JFTrap.m
JFBundle.m JFAnti.m JFExpire.m JFPin.m JFCard.m
JFLicenseGate.m JFTouch.m JFKeepAlive.m main.m"

VENDOR_SRCS="darksword.m offsets.m utils.m decrypt.m persistence.m
pe/vfs.m pe/sbx.m pe/vnode.m
TaskRop/RemoteCall.m TaskRop/exc.m TaskRop/thread.m
TaskRop/vm.m TaskRop/pac.m TaskRop/findcachedataoff.m"

echo "== SDK: $SDK"
echo "== GROUP: $GROUP"
echo

GATE_FAIL=0

# ── 第一轮：项目源码（门禁）────────────────────────────────
if [ "$GROUP" = "project" ] || [ "$GROUP" = "all" ]; then
  N=0; PASS=0; FAIL=0; FAILED=""
  echo "──── 项目源码 ────"
  for f in $PROJECT_SRCS; do
    N=$((N + 1))
    if [ ! -f "$f" ]; then
      echo "❌ 缺文件: $f"; FAIL=$((FAIL + 1)); FAILED="$FAILED $f(缺失)"; continue
    fi
    OUT="$(clang -fsyntax-only $FLAGS $INC "$f" 2>&1)"
    if [ $? -ne 0 ]; then
      E=$(printf '%s\n' "$OUT" | grep -c "error:")
      echo "❌ $f  ($E error)"
      printf '%s\n' "$OUT" | grep "error:" | head -6 | sed 's/^/     /'
      FAIL=$((FAIL + 1)); FAILED="$FAILED $f($E)"
    else
      PASS=$((PASS + 1))
    fi
  done
  echo "→ 通过 $PASS / $N，失败 $FAIL"
  [ "$FAIL" -gt 0 ] && echo "  失败清单:$FAILED"
  echo
  GATE_FAIL=$FAIL
fi

# ── 第二轮：DS 链（参考组，不影响退出码）───────────────────
if [ "$GROUP" = "vendor" ] || [ "$GROUP" = "all" ]; then
  N=0; PASS=0; FAIL=0; FAILED=""
  echo "──── DS 链（参考组，不进 CI 门禁）────"
  for f in $VENDOR_SRCS; do
    N=$((N + 1))
    P="Vendor/darksword-kexploit/$f"
    if [ ! -f "$P" ]; then
      echo "❌ 缺文件: $P"; FAIL=$((FAIL + 1)); FAILED="$FAILED $f(缺失)"; continue
    fi
    OUT="$(clang -fsyntax-only $FLAGS $INC "$P" 2>&1)"
    if [ $? -ne 0 ]; then
      E=$(printf '%s\n' "$OUT" | grep -c "error:")
      echo "❌ $P  ($E error)"
      printf '%s\n' "$OUT" | grep "error:" | head -4 | sed 's/^/     /'
      FAIL=$((FAIL + 1)); FAILED="$FAILED $f($E)"
    else
      PASS=$((PASS + 1))
    fi
  done
  echo "→ 通过 $PASS / $N，失败 $FAIL"
  [ "$FAIL" -gt 0 ] && echo "  失败清单:$FAILED"
  echo
fi

echo "════════════════════════════════════"
if [ "$GROUP" = "vendor" ]; then
  echo " 参考组跑完（不进门禁）"
  echo " COMPILE_OK"
  exit 0
fi
if [ "$GATE_FAIL" -eq 0 ]; then
  echo " 门禁组全部通过"
  echo " COMPILE_OK"
  exit 0
fi
echo " 门禁组失败 $GATE_FAIL 个文件"
echo " COMPILE_FAIL"
exit "$GATE_FAIL"
