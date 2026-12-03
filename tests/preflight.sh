#!/bin/bash
# 发布前检查（在 run.sh 之上再加三道）
#   1) 源码/头文件能编译（clang -fsyntax-only，不依赖手机）
#   2) build_v2176/Aurorion.ipa 必须比所有源文件新（防止"改了没重编"）
#   3) 文档里声明的数字（对账条数 / 断言数）必须和实际一致
#
# 用法：./tests/preflight.sh
set -u
cd "$(dirname "$0")/.."
ROOT="$PWD"
FAIL=0
say(){ printf "%s\n" "$*"; }
bad(){ printf "❌ %s\n" "$*"; FAIL=$((FAIL+1)); }
ok(){  printf "✅ %s\n" "$*"; }

say "══════ 发布前检查 ══════"

# ── 1) 编译 ───────────────────────────────────────────────
VENDOR="${VENDOR:-/Users/mobai/Desktop/无畏契约逆向/08_DarkSpeed/DarkSpeed-main}"
KX="$VENDOR/Vendor/darksword-kexploit"
SDK="$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null || true)"
if [ -z "$SDK" ]; then
  bad "找不到 iOS SDK（xcrun --sdk iphoneos --show-sdk-path 失败）"
else
  ERRS=0
  for f in JFWorld.m JFCore.m JFESP.m JFHost.m JFGPU.m JFPT.m JFMem.m JFUI.m \
           JFImg.m JFLuminMenu.m JFTouch.m JFKeepAlive.m main.m; do
    n=$(clang -fsyntax-only -target arm64e-apple-ios15.0 -isysroot "$SDK" \
          -O2 -fobjc-arc -fmodules -fcxx-modules -w \
          -I"$KX" -I"$KX/pe" -I"$KX/TaskRop" \
          -I"$VENDOR/Vendor/darksword-headers" -I"$VENDOR/Vendor/darksword-lib/choma" \
          -I"$ROOT/src" "$f" 2>&1 | grep -c "error")
    if [ "$n" != "0" ]; then bad "$f 编译有 $n 个 error"; ERRS=$((ERRS+1)); fi
  done
  [ "$ERRS" = "0" ] && ok "13 个源文件全部 0 error"
fi

# ── 1.5) 文档声明 ↔ 代码实存 ──────────────────────────────
CLAIMS="$(python3 tests/claims_check.py 2>&1)"; RC_C=$?
CLAIM_N=$(printf "%s" "$CLAIMS" | sed -n 's/.*共*\([0-9]*\) 条全部命中.*/\1/p' | tail -1)
if [ -z "$CLAIM_N" ]; then
  CLAIM_N=$(printf "%s" "$CLAIMS" | sed -n 's/.*一致：\([0-9]*\) 条.*/\1/p' | tail -1)
fi
[ "$RC_C" = "0" ] && ok "文档 ${CLAIM_N:-?} 条声明在代码里全部命中" || { bad "文档声明与代码不符"; printf "%s\n" "$CLAIMS" | grep "❌" | head -5; }

# ── 2) 对账 + 单测 ────────────────────────────────────────
OUT_AUDIT="$(python3 tests/offset_audit.py 2>&1)"; RC_A=$?
AUDIT_N=$(printf "%s" "$OUT_AUDIT" | sed -n 's/.*共检查 \([0-9]*\) 条.*/\1/p' | tail -1)
[ "$RC_A" = "0" ] && ok "偏移对账全部一致（$AUDIT_N 条）" || bad "偏移对账失败：$OUT_AUDIT"

OUT_T="$(./tests/run.sh 2>&1)"; RC_T=$?
TEST_N=$(printf "%s" "$OUT_T" | grep -c "✅")
if [ "$RC_T" = "0" ]; then ok "单元测试全部通过（$TEST_N 项断言）"; else bad "单元测试失败"; fi

# ── 3) 构建产物必须比源文件新 ─────────────────────────────
IPA="build_v2176/Aurorion.ipa"
if [ ! -f "$IPA" ]; then
  bad "没有构建产物 ${IPA}（先跑：VENDOR=… OUT=\$PWD/build_v2176 ./build_pure.sh）"
else
  # 只看会被编进产物里的源文件（tests/ 不参与构建）
  NEWEST_SRC=$(ls -t *.m *.h 2>/dev/null | head -1)
  if [ "$IPA" -nt "$NEWEST_SRC" ]; then
    ok "构建产物比所有源文件新（${IPA}）"
  else
    bad "构建产物比 $NEWEST_SRC 旧 → 改了没重编，先跑 build_pure.sh"
  fi
fi

# ── 4) 文档数字一致 ───────────────────────────────────────
DOC="改动总览_v2213.md"
if [ -f "$DOC" ]; then
  MARK="$(grep -o 'AUDIT:[0-9]* TESTS:[0-9]*' "$DOC" | head -1)"
  if [ -z "$MARK" ]; then
    bad "$DOC 缺计数标记（应为 <!-- AUDIT:$AUDIT_N TESTS:$TEST_N -->）"
  else
    MA=$(printf "%s" "$MARK" | sed 's/AUDIT:\([0-9]*\).*/\1/')
    MT=$(printf "%s" "$MARK" | sed 's/.*TESTS:\([0-9]*\)/\1/')
    if [ "$MA" = "$AUDIT_N" ] && [ "$MT" = "$TEST_N" ]; then
      ok "文档计数一致（对账 $MA 条 / 断言 $MT 项）"
    else
      bad "文档计数过期：写着 对账 $MA / 断言 ${MT}，实际 对账 $AUDIT_N / 断言 $TEST_N"
      say "   改成：<!-- AUDIT:$AUDIT_N TESTS:$TEST_N -->"
    fi
  fi
else
  bad "缺 $DOC"
fi

say "══════ $( [ "$FAIL" = "0" ] && echo '全部通过，可以发布' || echo "有 $FAIL 项不通过" ) ══════"
exit $([ "$FAIL" = "0" ] && echo 0 || echo 1)
