#!/usr/bin/env bash
#
# 把 SwiftPM 产物组装成 .app bundle、嵌入 Sparkle、签名。
#
# 为什么需要这一步：项目用 SwiftPM 而不是 .xcodeproj/xcodebuild。而辅助功能
# 权限（TCC）认的是**进程身份**（bundle id + 签名），裸二进制没有稳定身份，
# 授权会莫名其妙失效——所以必须包成一个签名的 .app。
#
# 用法：
#   Scripts/build-app.sh [debug|release]      # 默认 release
#
# 版本：
#   CHORD_VERSION=0.1.1 Scripts/build-app.sh   # 发布前由 release.sh 传入
#   不传则默认 0.1.0；CFBundleVersion 默认与版本号相同（Sparkle 按它比新旧）。
#
# 更新源（开发时可覆盖）：
#   CHORD_FEED_URL=http://127.0.0.1:8765/appcast.xml \
#   CHORD_ALLOW_HTTP_FEED=1 Scripts/build-app.sh
#
# 签名身份：优先用环境变量 CODESIGN_IDENTITY；否则用钥匙串里第一个
# 可用的 codesigning 身份；都没有则退化为 ad-hoc（-）。
# **自动更新要求新旧版本用同一张证书**：Sparkle 会比对新包和旧包的
# designated requirement。ad-hoc 的 cdhash 每次构建都变，更新会被拒，
# TCC 授权也会失效。正式发布必须显式传 CODESIGN_IDENTITY。
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="${1:-release}"
APP_NAME="Chord"
BUNDLE_ID="com.hiauhong.chord"
VERSION="${CHORD_VERSION:-0.1.0}"
BUILD_NUMBER="${CHORD_BUILD_NUMBER:-$VERSION}"
FEED_URL="${CHORD_FEED_URL:-https://github.com/hiauhong/chord/releases/latest/download/appcast.xml}"
# Sparkle EdDSA 公钥（私钥在登录钥匙串，别提交/导出到仓库）。
SPARKLE_PUBLIC_KEY="r5X2LU7FhPyR+TpQa77m3WNS5kzZY06JczBg1zR2hu8="
SPARKLE_FRAMEWORK="$ROOT/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"

# 本地测试 feed 走 http 时，Sparkle 的 URLSession 会被 ATS 拦下；只在测试构建里开例外。
ATS_PLIST=""
if [ "${CHORD_ALLOW_HTTP_FEED:-0}" = "1" ]; then
  ATS_PLIST='    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key>        <true/>
    </dict>'
fi

echo "==> 构建 ($CONFIG)"
swift build -c "$CONFIG" --package-path "$ROOT"

BIN_DIR="$(swift build -c "$CONFIG" --package-path "$ROOT" --show-bin-path)"
BIN="$BIN_DIR/$APP_NAME"
[ -x "$BIN" ] || { echo "找不到产物：$BIN" >&2; exit 1; }

APP="$ROOT/build/$APP_NAME.app"
echo "==> 组装 $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/$APP_NAME"
cp "$ROOT/assets/appicon/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$ROOT/assets/Sparkle-LICENSE.txt" "$APP/Contents/Resources/Sparkle-LICENSE.txt"

# Sparkle.framework 由 SwiftPM 的 binaryTarget 下载，SwiftPM 不会替可执行
# 目标把框架拷进 .app，所以这里手动嵌。ditto 保留 framework 里的符号链接，
# 否则签名会坏。
[ -d "$SPARKLE_FRAMEWORK" ] || {
  echo "找不到 Sparkle.framework：$SPARKLE_FRAMEWORK" >&2
  echo "先跑一次 swift package resolve。" >&2
  exit 1
}
ditto "$SPARKLE_FRAMEWORK" "$APP/Contents/Frameworks/Sparkle.framework"

# 二进制里是 @rpath/Sparkle.framework/...，但 SwiftPM 不会加 app 的相对 rpath。
install_name_tool -add_rpath @executable_path/../Frameworks \
  "$APP/Contents/MacOS/$APP_NAME" 2>/dev/null || true

# SwiftPM 还会把 Xcode 工具链的 Swift 运行时目录写进 rpath（开发期用）。
# 正式分发包里这条路径不存在，Xprotect 扫描更新时会逐条解析
# @rpath/Sparkle.framework，解析失败会记 error；去掉它，保留系统 /usr/lib/swift。
XB_RPATHS="$(otool -l "$APP/Contents/MacOS/$APP_NAME" \
  | awk '/LC_RPATH/{flag=1; next} flag && /path /{print $2; flag=0}' \
  | grep '/Xcode.app/' || true)"
for rp in $XB_RPATHS; do
  install_name_tool -delete_rpath "$rp" "$APP/Contents/MacOS/$APP_NAME" 2>/dev/null || true
done

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>          <string>zh_CN</string>
    <key>CFBundleExecutable</key>                 <string>$APP_NAME</string>
    <key>CFBundleIdentifier</key>                 <string>$BUNDLE_ID</string>
    <key>CFBundleIconFile</key>                   <string>AppIcon</string>
    <key>CFBundleInfoDictionaryVersion</key>      <string>6.0</string>
    <key>CFBundleName</key>                       <string>$APP_NAME</string>
    <key>CFBundlePackageType</key>                <string>APPL</string>
    <key>CFBundleShortVersionString</key>         <string>$VERSION</string>
    <key>CFBundleVersion</key>                    <string>$BUILD_NUMBER</string>
    <key>LSMinimumSystemVersion</key>             <string>13.0</string>
    <!-- 状态栏常驻 app，不在 Dock 里出现 -->
    <key>LSUIElement</key>                        <true/>
    <key>NSHighResolutionCapable</key>            <true/>
    <key>NSHumanReadableCopyright</key>           <string>MIT</string>
    <!-- Sparkle：更新源、校验更新包的 EdDSA 公钥、后台自动检查 -->
    <key>SUFeedURL</key>                          <string>$FEED_URL</string>
    <key>SUPublicEDKey</key>                      <string>$SPARKLE_PUBLIC_KEY</string>
    <key>SUEnableAutomaticChecks</key>            <true/>
    <!-- 不提供「自动下载并安装」：菜单栏常驻 app 没有自然的退出时机，
         纯自动模式会把包下好、却等用户退出才装。更新一律让用户点确认。 -->
    <key>SUAllowsAutomaticUpdates</key>           <false/>
$ATS_PLIST
</dict>
</plist>
PLIST

printf 'APPL????' > "$APP/Contents/PkgInfo"

# 身份**写死成 SHA-1**，不再"挑第一个未吊销的 codesigning 身份"。
#
# 2026-12-10 起钥匙串里有两张自签证书（`Hiauhong Local Code Signing` 与旧的
# `MidPaste Local Code Signing`），自动挑选开始变成掷骰子；而换一次证书 =
# 所有用户的 TCC 授权重新来过 + Sparkle 更新链断掉。换身份是**迁移**，不是日常操作，
# 改这里之前先读 `~/projects/private/vibe-toolkit/guides/signing.md`。
#
# 用哈希而不是证书名：security 会把已吊销的身份一并列出（CSSMERR_TP_CERT_REVOKED），
# 同名证书也可能同时存在多张（按名字指定会被 codesign 以歧义拒绝）。
DEFAULT_IDENTITY="F83E5D34E2C4D26C5737148CAAF5F60A904347B3"
IDENTITY="${CODESIGN_IDENTITY:-$DEFAULT_IDENTITY}"
IDENTITY_LABEL=""
if [ "$IDENTITY" = "$DEFAULT_IDENTITY" ]; then
  IDENTITY_LABEL="Hiauhong Local Code Signing"
fi
if [ -n "$IDENTITY" ] && [ "$IDENTITY" != "-" ] \
   && ! security find-identity -v -p codesigning 2>/dev/null | grep -qi "$IDENTITY"; then
  echo "⚠️  钥匙串里找不到签名身份 $IDENTITY" >&2
  echo "    退回 ad-hoc：每次重新构建都会让 TCC 授权失效（见 guides/signing.md）" >&2
  IDENTITY="-"
  IDENTITY_LABEL="ad-hoc"
fi
if [ -z "$IDENTITY" ]; then
  IDENTITY="-"
  echo "==> 签名：ad-hoc（钥匙串里没有 codesigning 身份）"
  echo "    ⚠️ ad-hoc 不能用于自动更新：Sparkle 要求新旧包同一张证书，"
  echo "       cdhash 每次构建都变，更新会被拒；TCC 授权也会失效。"
  echo "    要稳定授权/更新，请在「钥匙串访问 → 证书助理 → 创建证书」造一张"
  echo "    「代码签名」证书，然后 CODESIGN_IDENTITY=\"它的名字\" 重新构建。"
else
  echo "==> 签名：${IDENTITY_LABEL:-$IDENTITY}"
  echo "    身份哈希：$IDENTITY"
  echo "    （自动更新要求以后每个版本都用这同一张证书签）"
fi

# Sparkle 的辅助进程/框架必须由外到内逐层先签，最后签 app 本身。
# 不给它们带 app 的 entitlements；Autoupdate 自带的 application-identifier
# 在非 Apple 证书下没有意义，重签时让它被清掉。
sign_nested() {
  [ -e "$1" ] || return 0
  codesign --force --options runtime --timestamp=none \
           --sign "$IDENTITY" "$1" 2>&1 | sed 's/^/    /'
}
SPARKLE_B="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
sign_nested "$SPARKLE_B/Autoupdate"
sign_nested "$SPARKLE_B/Updater.app"
sign_nested "$SPARKLE_B/XPCServices/Downloader.xpc"
sign_nested "$SPARKLE_B/XPCServices/Installer.xpc"
sign_nested "$APP/Contents/Frameworks/Sparkle.framework"

codesign --force --options runtime --timestamp=none \
         --entitlements "$ROOT/assets/Chord.entitlements" \
         --sign "$IDENTITY" --identifier "$BUNDLE_ID" "$APP" 2>&1 | sed 's/^/    /'

echo "==> 完成"
echo "    app        : $APP"
echo "    二进制自检 : \"$APP/Contents/MacOS/$APP_NAME\" --self-test"
echo "    图形自检   : open \"$APP\""
codesign -dv "$APP" 2>&1 | sed -n 's/^/    /p' | head -6
