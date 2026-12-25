#!/bin/bash
# 在 macOS + Xcode 14.3.1 (iOS 14.4 SDK) 下直接编译 arm64 / arm64e fat dylib（TrollStore 注入用）
set -e
cd "$(dirname "$0")"
python3 pack_js.py

# 优先 Xcode 14.3.1：完整支持 iOS 14.4 部署目标，避免新 SDK 最低版本限制
if [ -d /Applications/Xcode_14.3.1.app/Contents/Developer ]; then
  export DEVELOPER_DIR=/Applications/Xcode_14.3.1.app/Contents/Developer
fi
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
MINOS=${IOS_MIN_VERSION:-14.4}
COMMON="-isysroot $SDK -miphoneos-version-min=$MINOS -fobjc-arc -fobjc-runtime=ios-12.0 -dynamiclib -undefined dynamic_lookup -framework Foundation -framework UIKit -framework WebKit -framework CoreGraphics -O2 -Wall -Wno-deprecated-declarations"

LDID="./ldid"
if [ ! -x "$LDID" ]; then LDID=$(command -v ldid || true); fi

clang -arch arm64 $COMMON -o build_arm64.dylib TBWoolGuard.m
if [ -n "$LDID" ]; then "$LDID" -S build_arm64.dylib; fi

set +e
clang -arch arm64e $COMMON -o build_arm64e.dylib TBWoolGuard.m
RC=$?
set -e
if [ $RC -eq 0 ]; then
  if [ -n "$LDID" ]; then "$LDID" -S build_arm64e.dylib; fi
  lipo -create -output TBWoolGuard.dylib build_arm64.dylib build_arm64e.dylib
  rm -f build_arm64.dylib build_arm64e.dylib
else
  echo "[WARN] arm64e compile failed, fallback to arm64 only"
  mv build_arm64.dylib TBWoolGuard.dylib
  rm -f build_arm64e.dylib
fi

file TBWoolGuard.dylib
echo "OK: TBWoolGuard.dylib ($(stat -f%z TBWoolGuard.dylib) bytes, min iOS $MINOS)"
