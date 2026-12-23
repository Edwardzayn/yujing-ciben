#!/bin/bash
# 构建 macOS 应用：./build.sh  → 生成 语境词本.app
set -euo pipefail
cd "$(dirname "$0")"

# 产物放在 .noindex 文件夹里：Spotlight 不收录，系统也不会把 yjcb:// 交给这个副本
OUT="build.noindex"
APP="$OUT/语境词本.app"
BUILD="$OUT/tmp"
rm -rf "$APP" "$BUILD"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$BUILD/AppIcon.iconset"

echo "▸ 编译程序（Apple 芯片 + Intel 通用版）…"
for arch in arm64 x86_64; do
  swiftc -O -target "$arch-apple-macos12.0" -o "$BUILD/YJCB-$arch" app/main.swift app/booktext.swift
done
lipo -create "$BUILD/YJCB-arm64" "$BUILD/YJCB-x86_64" -output "$APP/Contents/MacOS/YJCB"

echo "▸ 生成图标…"
swift app/make_icon.swift "$BUILD/icon.png"
for s in 16 32 128 256 512; do
  sips -z $s $s "$BUILD/icon.png" --out "$BUILD/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$BUILD/icon.png" --out "$BUILD/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$BUILD/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"

cp index.html "$APP/Contents/Resources/index.html"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>语境词本</string>
  <key>CFBundleDisplayName</key><string>语境词本</string>
  <key>CFBundleIdentifier</key><string>local.yjcb.app</string>
  <key>CFBundleExecutable</key><string>YJCB</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.1.0</string>
  <key>CFBundleVersion</key><string>3</string>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.education</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSHumanReadableCopyright</key><string>在语境里记生词</string>
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
  <key>CFBundleURLTypes</key>
  <array><dict>
    <key>CFBundleURLName</key><string>local.yjcb.app</string>
    <key>CFBundleURLSchemes</key><array><string>yjcb</string></array>
  </dict></array>
</dict>
</plist>
PLIST

# 固定的签名要求（只认 bundle id）：以后重新编译，「辅助功能」授权不会失效
codesign --force --deep -s - -r='designated => identifier "local.yjcb.app"' "$APP" 2>/dev/null
rm -rf "$BUILD"
echo "✓ 已生成 $(pwd)/$APP"
