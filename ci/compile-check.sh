#!/bin/bash
# ─────────────────────────────────────────────────────────────
# CI 编译检查（需要 macOS + Xcode 的 iPhoneOS SDK）
#
# 只做语法/类型检查：-fsyntax-only，不链接、不打包、不产出 ipa。
# 目的：每次提交都能确认「所有源文件在 iPhoneOS SDK 下 0 error」，
#      而不用拖着一台 Mac 手点。
#
# 用法： bash ci/compile-check.sh
# 退出码： 0 = 全部通过；非 0 = 有文件报错（数量即失败数）
# ─────────────────────────────────────────────────────────────
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

SDK="${SDK:-$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null || true)}"
if [ -z "$SDK" ]; then
  echo "找不到 iPhoneOS SDK（xcrun --sdk iphoneos --show-sdk-path 失败）"
  echo "COMPILE_FAIL"
  exit 1
fi

KX="$ROOT/Vendor/darksword-kexploit"
if [ ! -d "$KX" ]; then
  echo "找不到 DS 链：$KX"
  echo "COMPILE_FAIL"
  exit 1
fi

INC=(
  -I"$KX" -I"$KX/pe" -I"$KX/TaskRop"
  -I"$ROOT/ci/compat-headers"   # 声明垫片，仅语法检查用，不参与链接
  -I"$ROOT/src"
)

FLAGS=(
  -target arm64e-apple-ios15.0 -isysroot "$SDK"
  -O2 -fobjc-arc -w
  -fvisibility=hidden
)
# Xcode 环境走 module map；Linux 交叉检查（NO_MODULES=1）关掉，避免 module 缓存问题
if [ "${NO_MODULES:-0}" != "1" ]; then
  FLAGS+=(-fmodules -fcxx-modules)
fi

# 1) 本项目源码
SRCS=(
  JFCore.m JFPT.m JFMem.m JFWorld.m JFESP.m JFUI.m
  JFImg.m JFHost.m JFLuminMenu.m JFSecure.m JFTrap.m
  JFBundle.m JFAnti.m JFExpire.m JFPin.m JFCard.m
  JFLicenseGate.m JFTouch.m JFKeepAlive.m main.m
)

# 2) DS 链（与 build_pure.sh 的 DS_SRCS 保持一致）
for f in darksword.m offsets.m utils.m decrypt.m persistence.m \
         pe/vfs.m pe/sbx.m pe/vnode.m \
         TaskRop/RemoteCall.m TaskRop/exc.m TaskRop/thread.m \
         TaskRop/vm.m TaskRop/pac.m TaskRop/findcachedataoff.m; do
  SRCS+=("Vendor/darksword-kexploit/$f")
done

echo "== SDK: $SDK"
echo "== 待检查: ${#SRCS[@]} 个文件"
echo

FAIL=0
PASS=0
FAILED_LIST=()

for f in "${SRCS[@]}"; do
  [ -f "$f" ] || { echo "❌ 缺文件: $f"; FAIL=$((FAIL+1)); FAILED_LIST+=("$f(缺失)"); continue; }
  OUT="$(clang -fsyntax-only "${FLAGS[@]}" "${INC[@]}" "$f" 2>&1)"
  if [ $? -ne 0 ]; then
    N=$(printf '%s\n' "$OUT" | grep -c "error:")
    echo "❌ $f  ($N error)"
    printf '%s\n' "$OUT" | grep "error:" | head -6 | sed 's/^/     /'
    FAIL=$((FAIL+1)); FAILED_LIST+=("$f($N)")
  else
    PASS=$((PASS+1))
  fi
done

echo
echo "════════════════════════════════════"
echo " 通过 $PASS / ${#SRCS[@]}    失败 $FAIL"
if [ "$FAIL" -eq 0 ]; then
  echo " COMPILE_OK"
  exit 0
else
  echo " 失败清单: ${FAILED_LIST[*]}"
  echo " COMPILE_FAIL"
  exit "$FAIL"
fi
