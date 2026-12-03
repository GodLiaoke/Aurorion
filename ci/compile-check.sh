#!/bin/bash
# ─────────────────────────────────────────────────────────────
# 编译检查（arm64e / iPhoneOS SDK）
#
# 只做 -fsyntax-only：不链接、不打包、不产出 ipa。
#
# 两组文件：
#   GROUP=project  → 本项目 20 个 .m（必须 0 error，作为 CI 门禁）
#   GROUP=vendor   → DS 链 14 个 .m（需要 DarkSpeed 包里的私有头，
#                    缺头会报错，仅作参考，不影响门禁）
#   GROUP=all      → 两组都跑
#
# 用法：
#   bash ci/compile-check.sh                       # macOS + Xcode
#   SDK=/path/iPhoneOS16.5.sdk NO_MODULES=1 \
#     bash ci/compile-check.sh                     # Linux 交叉检查
# 退出码：0 = 门禁组全过；非 0 = 门禁组失败数
# ─────────────────────────────────────────────────────────────
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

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

INC=(
  -I"$KX" -I"$KX/pe" -I"$KX/TaskRop"
  -I"$ROOT/ci/compat-headers"
  -I"$ROOT/src"
)
# DarkSpeed 官方头文件存在时优先用它，垫片自然被覆盖
[ -d "$ROOT/Vendor/darksword-headers" ] && INC+=(-I"$ROOT/Vendor/darksword-headers")
[ -d "$ROOT/Vendor/darksword-lib/choma" ] && INC+=(-I"$ROOT/Vendor/darksword-lib/choma")

FLAGS=(
  -target arm64e-apple-ios15.0 -isysroot "$SDK"
  -O2 -fobjc-arc -w
  -fvisibility=hidden
)
if [ "${NO_MODULES:-0}" != "1" ]; then
  FLAGS+=(-fmodules -fcxx-modules)
fi

PROJECT_SRCS=(
  JFCore.m JFPT.m JFMem.m JFWorld.m JFESP.m JFUI.m
  JFImg.m JFHost.m JFLuminMenu.m JFSecure.m JFTrap.m
  JFBundle.m JFAnti.m JFExpire.m JFPin.m JFCard.m
  JFLicenseGate.m JFTouch.m JFKeepAlive.m main.m
)
VENDOR_SRCS=(
  darksword.m offsets.m utils.m decrypt.m persistence.m
  pe/vfs.m pe/sbx.m pe/vnode.m
  TaskRop/RemoteCall.m TaskRop/exc.m TaskRop/thread.m
  TaskRop/vm.m TaskRop/pac.m TaskRop/findcachedataoff.m
)

run_group() {
  local label="$1"; shift
  local -a list=("$@")
  local fail=0 pass=0 failed=()
  echo "──── $label（${#list[@]} 个文件）────"
  for f in "${list[@]}"; do
    [ -f "$f" ] || { echo "❌ 缺文件: $f"; fail=$((fail+1)); failed+=("$f(缺失)"); continue; }
    OUT="$(clang -fsyntax-only "${FLAGS[@]}" "${INC[@]}" "$f" 2>&1)"
    if [ $? -ne 0 ]; then
      N=$(printf '%s\n' "$OUT" | grep -c "error:")
      echo "❌ $f  ($N error)"
      printf '%s\n' "$OUT" | grep "error:" | head -6 | sed 's/^/     /'
      fail=$((fail+1)); failed+=("$f($N)")
    else
      pass=$((pass+1))
    fi
  done
  echo "→ 通过 $pass / ${#list[@]}，失败 $fail"
  [ "$fail" -gt 0 ] && echo "  失败清单: ${failed[*]}"
  echo
  return "$fail"
}

echo "== SDK: $SDK"
echo "== GROUP: $GROUP"
echo

GATE_FAIL=0

case "$GROUP" in
  project)
    run_group "项目源码" "${PROJECT_SRCS[@]}" || GATE_FAIL=$?
    ;;
  vendor)
    run_group "DS 链（参考组，不进 CI 门禁）" "${VENDOR_SRCS[@]/#/Vendor/darksword-kexploit/}" || true
    ;;
  all)
    run_group "项目源码" "${PROJECT_SRCS[@]}" || GATE_FAIL=$?
    run_group "DS 链（参考组，不进 CI 门禁）" "${VENDOR_SRCS[@]/#/Vendor/darksword-kexploit/}" || true
    ;;
  *)
    echo "未知 GROUP: $GROUP（project / vendor / all）"
    exit 1
    ;;
esac

echo "════════════════════════════════════"
if [ "$GROUP_FAIL" ]; then :; fi
if [ "$GROUP" = "vendor" ]; then
  echo " 参考组跑完（不进门禁）"
  echo " COMPILE_OK"
  exit 0
fi
if [ "$GATE_FAIL" -eq 0 ]; then
  echo " 门禁组全部通过"
  echo " COMPILE_OK"
  exit 0
else
  echo " 门禁组失败 $GATE_FAIL 个文件"
  echo " COMPILE_FAIL"
  exit "$GATE_FAIL"
fi
