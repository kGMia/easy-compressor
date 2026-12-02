#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [ -d EasyCompressor.xcodeproj ]; then
    printf '%s\n' '此工程已切换至 Xcode 构建。请打开 EasyCompressor.xcodeproj，使用 Run 或 Archive；旧打包脚本不处理 Xcode 的图标、版本和签名设置。' >&2
    exit 2
fi
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export CLANG_MODULE_CACHE_PATH="${TMPDIR:-/tmp}/compressor-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
swift build -c release --disable-sandbox --scratch-path .build
BIN_DIR=$(swift build -c release --disable-sandbox --scratch-path .build --show-bin-path)
mkdir -p dist
STAGING=$(mktemp -d "$PWD/dist/.package-XXXXXX")
trap 'rm -rf "$STAGING"' EXIT
APP="$STAGING/Compressor.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Compressor" "$APP/Contents/MacOS/Compressor"
cp Config/Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
if [ -d dist/Compressor.app ]; then
    PREVIOUS="dist/Compressor-previous-$(date +%Y%m%d-%H%M%S).app"
    mv dist/Compressor.app "$PREVIOUS"
fi
mv "$APP" dist/Compressor.app
printf 'Built %s/dist/Compressor.app\n' "$PWD"
