#!/bin/zsh
# 编译 Pounce，拼成 build/Pounce.app，签名（scripts/.signing 里的证书，没有就临时签名），装到 /Applications 并启动。
#   scripts/build.sh            编译 + 安装 + 启动
#   scripts/build.sh --no-install   只编译打包
set -euo pipefail
cd "${0:A:h}/.."

APP_NAME="Pounce"
BUNDLE_ID="com.yie1d.pounce"
# 签名证书名：环境变量 POUNCE_CERT，或 scripts/.signing 里写一行证书名（这个文件不进 git）
CERT_NAME="${POUNCE_CERT:-$( [ -f scripts/.signing ] && head -1 scripts/.signing || true )}"
APP="build/$APP_NAME.app"
DEST="/Applications/$APP_NAME.app"
# 版本号：发布时由 CI 按标签传进来；本机编译取最近的 v* 标签（检查更新要靠它比新旧）
VERSION="${POUNCE_VERSION:-$(git describe --tags --abbrev=0 --match 'v*' 2>/dev/null | sed 's/^v//' || true)}"
VERSION="${VERSION:-0.0.0}"
BUILD_NO="$(date +%Y%m%d%H%M)"

# 有固定的自签名证书就用它（重新编译后辅助功能权限不丢）；没有就用临时签名，每次重新编译后要重新给权限
SIGN_ID="$CERT_NAME"
# 不加 -v：CI 里导入的自签名证书没有「信任」，-v 会把它滤掉，但 codesign 照样能用它签
if [ -z "$CERT_NAME" ] || ! security find-identity -p codesigning | grep -qF "\"$CERT_NAME\""; then
  echo "提示：没找到代码签名证书${CERT_NAME:+「$CERT_NAME」}，改用临时签名。每次重新编译后，要在 系统设置 → 隐私与安全性 → 辅助功能 里重新勾选 Pounce。" >&2
  echo "      想免掉这一步：在「钥匙串访问」里建一个代码签名证书，把证书名写进 scripts/.signing。" >&2
  SIGN_ID="-"
fi

# SwiftPM 自带沙盒，在受限环境里会失败，所以关掉
swift build -c release --disable-sandbox --product Pounce
BIN="$(swift build -c release --disable-sandbox --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/$APP_NAME" "$APP/Contents/MacOS/$APP_NAME"
cp -R "$BIN/Pounce_PounceCore.bundle" "$APP/Contents/Resources/"

# 图标：assets/AppIcon-1024.png 生成各种尺寸的 .icns；菜单栏用单色模板图
ICONSET="build/AppIcon.iconset"
rm -rf "$ICONSET"; mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s assets/AppIcon-1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) assets/AppIcon-1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
cp assets/MenuBarIcon.png assets/MenuBarIcon@2x.png "$APP/Contents/Resources/"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundleDisplayName</key><string>$APP_NAME</string>
  <key>CFBundleExecutable</key><string>$APP_NAME</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NO</string>
  <key>NSHumanReadableCopyright</key><string>© 2026 yie1d · MIT License</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>NSAppleEventsUsageDescription</key><string>Pounce 要控制终端（iTerm 或系统终端），才能帮你执行命令。</string>
</dict>
</plist>
EOF

codesign --force --sign "$SIGN_ID" --identifier "$BUNDLE_ID" --timestamp=none "$APP"
codesign --verify --strict "$APP"
echo "已生成 $PWD/$APP"

[[ "${1:-}" == "--no-install" ]] && exit 0

pkill -x "$APP_NAME" 2>/dev/null || true
sleep 0.5
# 以前装在 ~/Applications：移到废纸篓，免得留两份（要撤销就从废纸篓拖回去）
OLD="$HOME/Applications/$APP_NAME.app"
if [ -d "$OLD" ]; then
  mv "$OLD" "$HOME/.Trash/$APP_NAME-旧位置-$(date +%Y%m%d%H%M%S).app" && echo "旧的 $OLD 已移到废纸篓"
fi
rm -rf "$DEST"     # 先删再拷，生成新 inode，避免沿用旧签名缓存
cp -R "$APP" "$DEST"
# 只让系统认 /Applications 这一份：build 里的副本不登记，不然系统设置「退出并重新打开」可能打开旧的那份
LSREG=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
"$LSREG" -u "$PWD/$APP" 2>/dev/null || true
"$LSREG" -f "$DEST" 2>/dev/null || true
open "$DEST"
echo "已安装并启动 $DEST"
