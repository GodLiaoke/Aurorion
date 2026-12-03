#!/bin/bash
# 09_DS直装包 / build.sh
# 产出未签名 IPA：build/Aurorion.ipa
# 依赖：Xcode + 08_DarkSpeed/DarkSpeed-main/Vendor 里的 DS 链
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
SRC="$ROOT"        # 源码就在本目录
VENDOR_DEFAULT="$(cd "$ROOT/../08_DarkSpeed/DarkSpeed-main" 2>/dev/null && pwd || true)"
# 仓库内自带 DS 链（Vendor/darksword-kexploit）时优先用它，纯净检出也能直接编
if [ -d "$ROOT/Vendor/darksword-kexploit" ]; then VENDOR_DEFAULT="$ROOT"; fi
VENDOR="${VENDOR:-$VENDOR_DEFAULT}"
KX="$VENDOR/Vendor/darksword-kexploit"

[ -d "$KX" ] || { echo "找不到 DS 链：$KX"; echo "先设置 VENDOR=/path/to/DarkSpeed-main 再跑"; exit 1; }

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
OUT="${OUT:-$ROOT/build}"   # 想留旧产物：OUT=$ROOT/build_v133 ./build.sh
APP="$OUT/Payload/Aurorion.app"
EXE_NAME="Aurorion"
OBJ="$OUT/obj"

rm -rf "$OUT"
mkdir -p "$APP/Frameworks" "$OBJ"

# 正式版默认走真卡密校验；要开发者版（无卡密/本地预置偏移）显式传：
#   DEV_NOAUTH=1 OUT=... ./build_pure.sh
DEV_DEF=""
if [ "${DEV_NOAUTH:-0}" = "1" ]; then
  DEV_DEF="-DJF_DEV_NOAUTH=1"
  echo "== ⚠️ DEV_NOAUTH=1：本包跳过卡密校验（仅供自己调试，不要外发）"
else
  echo "== 正式版：卡密校验生效"
fi

CFLAGS=(
  ${DEV_DEF}
  -target arm64e-apple-ios15.0 -isysroot "$SDK"
  -O2 -fobjc-arc -fmodules -fcxx-modules -w
  -fvisibility=hidden
  -I"$KX" -I"$KX/pe" -I"$KX/TaskRop"
  -I"$VENDOR/Vendor/darksword-headers"
  -I"$VENDOR/Vendor/darksword-lib/choma"
  -I"$ROOT/src"
)
LDFLAGS=(
  -target arm64e-apple-ios15.0 -isysroot "$SDK"
  -framework Foundation -framework UIKit -framework CoreGraphics -framework CoreText -framework AVFoundation -framework Security -framework JavaScriptCore
  -L"$VENDOR/Vendor/darksword-lib-thin" -lxpf -lgrabkernel2
  -Wl,-rpath,@executable_path/Frameworks
)
# ★ v213.1：弱链接 SpringBoardServices，宿主注册要用它的类
if [ -f "$VENDOR/libraries/SpringBoardServices.tbd" ]; then
  LDFLAGS+=("-Wl,-weak_library,$VENDOR/libraries/SpringBoardServices.tbd")
  echo "== SBS (weak): $VENDOR/libraries/SpringBoardServices.tbd"
fi

echo "== SDK: $SDK"
echo "== VENDOR: $VENDOR"

# ── 1. DS 链（Sources.list 的 11 个 + 依赖） ──────────────────────
DS_SRCS=(darksword.m offsets.m utils.m decrypt.m persistence.m
         pe/vfs.m pe/sbx.m pe/vnode.m
         TaskRop/RemoteCall.m TaskRop/exc.m TaskRop/thread.m
         TaskRop/vm.m TaskRop/pac.m TaskRop/findcachedataoff.m)

OBJS=()
for f in "${DS_SRCS[@]}"; do
  o="$OBJ/ds_$(echo "$f" | tr / _).o"
  echo "  [ds] $f"
  clang -c "${CFLAGS[@]}" "$KX/$f" -o "$o"
  OBJS+=("$o")
done

# ── 2. 我们的代码 ────────────────────────────────────────────────
# ★ v320：混淆 —— 关键文件（授权/陷阱/bundle校验/读取链）单独用 OLLVM 编。
#   装了 OLLVM 就传环境变量：  OLLVM_CLANG=/path/to/ollvm/bin/clang ./build_pure.sh
#   没装就退回系统 clang（功能和稳定性不受影响，只是没平坦化）。
OBF_CLANG="${OLLVM_CLANG:-}"
OBF_FILES="JFCard.m JFBundle.m JFTrap.m JFWorld.m JFSecure.m"
OBF_FLAGS=(-mllvm -fla -mllvm -sub -mllvm -bcf -mllvm -split)
if [ -n "$OBF_CLANG" ] && [ -x "$OBF_CLANG" ]; then
  echo "== OLLVM: $OBF_CLANG（$OBF_FILES 走平坦化）"
else
  echo "== OLLVM: 未配置（用系统 clang；拍平留给有 OLLVM 的机器）"
fi

for f in "$SRC"/JFCore.m "$SRC"/JFPT.m "$SRC"/JFMem.m "$SRC"/JFWorld.m "$SRC"/JFESP.m "$SRC"/JFUI.m "$SRC"/JFImg.m "$SRC"/JFHost.m "$SRC"/JFLuminMenu.m "$SRC"/JFSecure.m "$SRC"/JFTrap.m "$SRC"/JFBundle.m "$SRC"/JFAnti.m "$SRC"/JFExpire.m "$SRC"/JFPin.m "$SRC"/JFCard.m "$SRC"/JFLicenseGate.m "$SRC"/JFTouch.m "$SRC"/JFKeepAlive.m "$SRC"/main.m; do
  o="$OBJ/$(basename "$f").o"
  base="$(basename "$f")"
  if [ -n "$OBF_CLANG" ] && [ -x "$OBF_CLANG" ] && [[ " $OBF_FILES " == *" $base "* ]]; then
    echo "  [app/obf] $base"
    "$OBF_CLANG" -c "${CFLAGS[@]}" "${OBF_FLAGS[@]}" "$f" -o "$o" || \
    clang -c "${CFLAGS[@]}" "$f" -o "$o"
  else
    echo "  [app] $base"
    clang -c "${CFLAGS[@]}" "$f" -o "$o"
  fi
  OBJS+=("$o")
done

# ── 3. 链接 ─────────────────────────────────────────────────────
echo "== link"
# -x = 去掉本地符号（配合 -fvisibility=hidden，让 strings/nm 少看到东西）
clang "${LDFLAGS[@]}" -Wl,-x "${OBJS[@]}" -o "$APP/$EXE_NAME"

# ── 4. 打包 ─────────────────────────────────────────────────────
cp "$ROOT/res/Info.plist" "$APP/Info.plist"
# ★ v312：App 图标（白鸽）拷进包根目录
if [ -d "$ROOT/res/icon" ]; then
  cp "$ROOT"/res/icon/* "$APP/" 2>/dev/null || true
  echo "  [icon] $(ls "$ROOT"/res/icon | tr '\n' ' ')"
fi
# 像素字体（直装版 esp.mm 用的就是它；ESP 字不换这个就永远不像）
if [ -f "$ROOT/res/Minecraft.ttf" ]; then
  cp "$ROOT/res/Minecraft.ttf" "$APP/Minecraft.ttf"
  echo "  [font] Minecraft.ttf"
fi

# 内置 kernelcache（从本机 iOS 18.1.1 / iPhone17,1 的官方 IPSW 提取）
if [ -f "$ROOT/res/kernelcache" ]; then
  cp "$ROOT/res/kernelcache" "$APP/kernelcache"
  echo "  [kc] kernelcache $(du -h "$ROOT/res/kernelcache" | cut -f1)"
fi

cp "$VENDOR/Vendor/darksword-lib-thin/libxpf.dylib"           "$APP/Frameworks/"
cp "$VENDOR/Vendor/darksword-lib-thin/libgrabkernel2.dylib"   "$APP/Frameworks/"

# 抹掉我们的身份串
if [ -x "$ROOT/tools/scrub.sh" ]; then bash "$ROOT/tools/scrub.sh" "$APP/$EXE_NAME"; fi

echo "== 产物"
file "$APP/$EXE_NAME"
ls -la "$APP" "$APP/Frameworks"

cd "$OUT" && rm -f "$OUT/Aurorion.ipa" && zip -qry "$OUT/Aurorion.ipa" Payload
echo "== OK -> $OUT/Aurorion.ipa"
echo "== sha256: $(shasum -a 256 "$OUT/Aurorion.ipa" | cut -d' ' -f1)"
echo "== 签名用你的证书，entitlements: $ROOT/res/ents.plist"
