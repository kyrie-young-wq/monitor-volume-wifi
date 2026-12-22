#!/bin/bash
# MiVolume 构建脚本
set -e
cd "$(dirname "$0")"

APP="build/MiVolume.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "==> 编译"
swiftc -O -target arm64-apple-macos13.0 \
    -o "$APP/Contents/MacOS/MiVolume" \
    Sources/main.swift \
    -framework Cocoa -framework CoreAudio -framework ApplicationServices

cp Info.plist "$APP/Contents/Info.plist"
cp tools/MiVolume.icns "$APP/Contents/Resources/MiVolume.icns"

echo "==> 签名（ad-hoc）"
codesign --force --sign - --options runtime "$APP" 2>/dev/null || codesign --force --sign - "$APP"

echo "==> 完成: $(pwd)/$APP"
ls -la "$APP/Contents/MacOS/"

# ./build.sh --install  构建后直接装到 /Applications 并重启
if [ "${1:-}" = "--install" ]; then
    echo "==> 安装"
    killall MiVolume 2>/dev/null || true
    sleep 1
    rm -rf /Applications/MiVolume.app
    ditto "$APP" /Applications/MiVolume.app
    open -a /Applications/MiVolume.app
    sleep 3
    echo "==> 已安装并启动: /Applications/MiVolume.app (PID $(pgrep -x MiVolume || echo 未启动))"
fi
