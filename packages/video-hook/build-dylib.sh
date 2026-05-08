#!/bin/bash
# build-dylib.sh - 编译 VideoHook.m 为 iOS 动态库
#
# 前提：需要安装 Xcode 并配置好 iOS SDK
#
# 用法: ./build-dylib.sh [arm64|arm64e|both]

set -e

ARCH=${1:-"arm64"}
SDK_PATH=$(xcrun --sdk iphoneos --show-sdk-path)
MIN_IOS="13.0"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
OUTPUT_DIR="$SCRIPT_DIR/build"
SOURCE="$SCRIPT_DIR/VideoHook.m"
INSTALL_NAME="@executable_path/Frameworks/VideoHook.dylib"

mkdir -p "$OUTPUT_DIR"

compile_arch() {
    local arch="$1"
    local output="$2"

    clang -dynamiclib \
        -fobjc-arc \
        -arch "$arch" \
        -isysroot "$SDK_PATH" \
        -mios-version-min="$MIN_IOS" \
        -install_name "$INSTALL_NAME" \
        -framework Foundation \
        -framework UIKit \
        -framework AVFoundation \
        -framework CoreGraphics \
        -framework QuartzCore \
        -o "$output" \
        "$SOURCE"
}

echo "🔨 编译 VideoHook.dylib..."
echo "   架构: $ARCH"
echo "   SDK: $SDK_PATH"
echo "   最低 iOS: $MIN_IOS"

if [ "$ARCH" = "both" ]; then
    compile_arch arm64 "$OUTPUT_DIR/VideoHook_arm64.dylib"
    compile_arch arm64e "$OUTPUT_DIR/VideoHook_arm64e.dylib"

    lipo -create \
        "$OUTPUT_DIR/VideoHook_arm64.dylib" \
        "$OUTPUT_DIR/VideoHook_arm64e.dylib" \
        -output "$OUTPUT_DIR/VideoHook.dylib"

    rm "$OUTPUT_DIR/VideoHook_arm64.dylib" "$OUTPUT_DIR/VideoHook_arm64e.dylib"
else
    compile_arch "$ARCH" "$OUTPUT_DIR/VideoHook.dylib"
fi

echo "✅ 编译完成: $OUTPUT_DIR/VideoHook.dylib"
ls -la "$OUTPUT_DIR/VideoHook.dylib"
