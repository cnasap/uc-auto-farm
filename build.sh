#!/bin/bash
# Local build on macOS with Xcode command line tools installed.
# Usage:  chmod +x build.sh && ./build.sh
set -e

SDK=$(xcrun --sdk iphoneos --show-sdk-path)
echo "SDK: $SDK"

clang -dynamiclib \
  -target arm64-apple-ios12.0 \
  -isysroot "$SDK" \
  -fobjc-arc \
  -fobjc-runtime=ios-12.0 \
  -framework Foundation \
  -framework UIKit \
  -framework WebKit \
  -o UCAutoFarm.dylib \
  UCAutoFarm.m

echo "Built: $(pwd)/UCAutoFarm.dylib"
file UCAutoFarm.dylib
ls -lh UCAutoFarm.dylib
