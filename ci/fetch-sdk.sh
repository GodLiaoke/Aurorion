#!/bin/bash
# 取 iPhoneOS SDK 头文件（Linux / 无 Xcode 环境用）
# 只 sparse 拉 Frameworks/PrivateFrameworks/usr 里的头，不下整包。
# 用法： SDK_VER=16.5 bash ci/fetch-sdk.sh
#       拉好后 SDK=/path/to/.sdk/iPhoneOS16.5.sdk bash ci/compile-check.sh
set -euo pipefail

SDK_VER="${SDK_VER:-16.5}"
DEST="${DEST:-$PWD/.sdk}"
NAME="iPhoneOS${SDK_VER}.sdk"

if [ -d "$DEST/$NAME/System/Library/Frameworks/UIKit.framework" ]; then
  echo "== SDK 已就绪: $DEST/$NAME"
  exit 0
fi

WORK="$(mktemp -d)"
mkdir -p "$DEST"

echo "== 拉取 $NAME 头文件（sparse）"
git clone --depth 1 --filter=blob:none --sparse \
  https://github.com/xybp888/iOS-SDKs.git "$WORK/sdks"
cd "$WORK/sdks"
git sparse-checkout set \
  "$NAME/usr" \
  "$NAME/System/Library/Frameworks" \
  "$NAME/System/Library/PrivateFrameworks"

echo "== 复制到 $DEST"
mv "$WORK/sdks/$NAME" "$DEST/$NAME"
cd /; rm -rf "$WORK"
du -sh "$DEST/$NAME"
echo "== OK: $DEST/$NAME"
