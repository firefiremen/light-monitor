#!/bin/bash
# 轻监测：本地编译并安装到 ~/Applications，然后启动。
# 全程离线，只用系统自带 swiftc；不下载任何东西，不改系统设置。
set -u
cd "$(dirname "$0")" || exit 1

echo "=== 轻监测 LightMonitor 安装 ==="
echo

if ! command -v swiftc >/dev/null 2>&1; then
  echo "没找到 swiftc（Xcode 命令行工具）。正在打开系统安装器，装完后重新双击本文件。"
  xcode-select --install 2>/dev/null || true
  echo
  read -r -p "按回车关闭窗口…"
  exit 1
fi

ARCH="$(uname -m)"
if [ "$ARCH" = "arm64" ]; then
  TARGET="arm64-apple-macosx13.0"
else
  TARGET="x86_64-apple-macosx13.0"
fi
echo "架构：$ARCH    目标：$TARGET"

BUILD_DIR="$(pwd)/.build-app"
APP_BUILD="$BUILD_DIR/轻监测.app"
INSTALL_DIR="$HOME/Applications"
APP_INSTALL="$INSTALL_DIR/轻监测.app"

rm -rf "$BUILD_DIR"
mkdir -p "$APP_BUILD/Contents/MacOS" "$APP_BUILD/Contents/Resources" "$INSTALL_DIR"
cp Info.plist "$APP_BUILD/Contents/Info.plist"

# 图标（失败也不影响使用；没有现成图标时用 Swift 现场生成）
if [ ! -f AppIcon.png ] && [ -f Tools/make-icon.swift ]; then
  swift Tools/make-icon.swift AppIcon.png >/dev/null 2>&1 || true
fi
if [ -f AppIcon.png ] && command -v iconutil >/dev/null 2>&1 && command -v sips >/dev/null 2>&1; then
  ICONSET="$BUILD_DIR/AppIcon.iconset"
  mkdir -p "$ICONSET"
  for SIZE in 16 32 64 128 256 512 1024; do
    sips -z "$SIZE" "$SIZE" AppIcon.png --out "$ICONSET/icon_${SIZE}x${SIZE}.png" >/dev/null 2>&1 || true
  done
  cp "$ICONSET/icon_32x32.png"    "$ICONSET/icon_16x16@2x.png"   2>/dev/null || true
  cp "$ICONSET/icon_64x64.png"    "$ICONSET/icon_32x32@2x.png"   2>/dev/null || true
  cp "$ICONSET/icon_256x256.png"  "$ICONSET/icon_128x128@2x.png" 2>/dev/null || true
  cp "$ICONSET/icon_512x512.png"  "$ICONSET/icon_256x256@2x.png" 2>/dev/null || true
  cp "$ICONSET/icon_1024x1024.png" "$ICONSET/icon_512x512@2x.png" 2>/dev/null || true
  iconutil -c icns "$ICONSET" -o "$APP_BUILD/Contents/Resources/AppIcon.icns" 2>/dev/null || true
fi

echo "正在编译（约十几秒）…"
if ! swiftc -O -target "$TARGET" Sources/main.swift -o "$APP_BUILD/Contents/MacOS/LightMonitor"; then
  echo
  echo "编译失败。把上面红色的报错截图发给小火，我来修。"
  read -r -p "按回车关闭窗口…"
  exit 1
fi

chmod +x "$APP_BUILD/Contents/MacOS/LightMonitor"
xattr -dr com.apple.quarantine "$APP_BUILD" 2>/dev/null || true
codesign --force --deep --sign - "$APP_BUILD" >/dev/null 2>&1 || true

# 停掉旧版再替换，避免运行中的程序被覆盖
pkill -x LightMonitor 2>/dev/null || true
sleep 1
rm -rf "$APP_INSTALL"
cp -R "$APP_BUILD" "$APP_INSTALL"
xattr -dr com.apple.quarantine "$APP_INSTALL" 2>/dev/null || true

echo "已安装到：$APP_INSTALL"
echo "正在启动，看菜单栏右上角的 CPU / MEM 数字…"
open "$APP_INSTALL"

echo
echo "完成。点菜单栏数字打开面板，里面有「清理内存」按钮。"
echo "想开机自启：面板底部「自启：关」点一下变「自启：开」。"
echo "卸载：面板里退出后，把 ~/Applications/轻监测.app 拖到废纸篓即可。"
echo
read -r -p "按回车关闭窗口…"
