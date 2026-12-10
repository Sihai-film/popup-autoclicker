#!/bin/bash
# 在 Mac 上编译「弹窗自动点击」：生成 build/弹窗自动点击.app 和 build/PopupClicker-mac.zip
# 只需要 Xcode 命令行工具（终端里运行 xcode-select --install 安装），不需要完整 Xcode。
set -euo pipefail
cd "$(dirname "$0")"
APP="build/弹窗自动点击.app"
rm -rf build && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "== 编译（Apple 芯片 + Intel 通用版）"
for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -target "$arch-apple-macos13.0" Sources/main.swift -o "build/PopupClicker-$arch"
done
lipo -create build/PopupClicker-arm64 build/PopupClicker-x86_64 -output "$APP/Contents/MacOS/PopupClicker"
rm build/PopupClicker-arm64 build/PopupClicker-x86_64

echo "== 图标"
swift Sources/MakeIcon.swift build/AppIcon.iconset
iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
rm -r build/AppIcon.iconset

cp Info.plist "$APP/Contents/Info.plist"
echo "== 本机签名（ad-hoc，没有 Apple 开发者证书）"
codesign --force --deep --sign - "$APP"

echo "== 打包 zip"
(cd build && ditto -c -k --sequesterRsrc --keepParent "弹窗自动点击.app" PopupClicker-mac.zip)
echo "完成：$(pwd)/$APP"
echo "      $(pwd)/build/PopupClicker-mac.zip"
