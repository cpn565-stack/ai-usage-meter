#!/bin/bash
# 建置並打包成 menu bar .app(無 Dock 圖示),嵌入 Sparkle.framework。
# 因專案在 Google Drive,建置產物導到本機磁碟避免 sqlite I/O error。
set -euo pipefail
cd "$(dirname "$0")"

SCRATCH="${SCRATCH:-$HOME/Library/Caches/usagemeter-build}"
APP="UsageMeter.app"
if [ -z "${VERSION:-}" ]; then
  if git describe --tags --abbrev=0 >/dev/null 2>&1; then
    VERSION="$(git describe --tags --abbrev=0 | sed 's/^v//')"
  else
    VERSION="0.1"
  fi
fi
if [ -z "${BUILD_NUMBER:-}" ]; then
  BUILD_NUMBER="$(git rev-list --count HEAD 2>/dev/null || echo 1)"
fi

# Sparkle appcast + EdDSA 公鑰(generate_keys -p 產出;私鑰在 secrets/ 或 Actions secret)
SPARKLE_PUBLIC_ED_KEY="${SPARKLE_PUBLIC_ED_KEY:-+M0RGQsB7Ivk8ZCt96TeHj1PMqcFa39r8ShE+l4FXts=}"
SU_FEED_URL="${SU_FEED_URL:-https://raw.githubusercontent.com/cpn565-stack/ai-usage-meter/main/appcast/appcast.xml}"

# 確保重新建立的本機發版資料也只有本人可讀。
if [[ -d secrets && ! -L secrets ]]; then
  chmod 700 secrets
  if [[ -f secrets/sparkle_ed_private.key && ! -L secrets/sparkle_ed_private.key ]]; then
    chmod 600 secrets/sparkle_ed_private.key
  fi
fi
if [[ -f Sources/UsageMeter/Secrets.swift && ! -L Sources/UsageMeter/Secrets.swift ]]; then
  chmod 600 Sources/UsageMeter/Secrets.swift
fi

echo "▶ 建置 (release, version $VERSION build $BUILD_NUMBER)…"
swift build -c release --scratch-path "$SCRATCH"
BIN="$SCRATCH/release/UsageMeter"

# 找 Sparkle.framework(SwiftPM binary artifact)
FRAMEWORK=""
for cand in \
  "$SCRATCH/arm64-apple-macosx/release/Sparkle.framework" \
  "$SCRATCH/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" \
  ".build/arm64-apple-macosx/release/Sparkle.framework" \
  ".build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
do
  if [ -d "$cand" ]; then FRAMEWORK="$cand"; break; fi
done
if [ -z "$FRAMEWORK" ]; then
  FRAMEWORK="$(find .build "$SCRATCH" -path '*/Sparkle.framework' -type d 2>/dev/null | head -1 || true)"
fi
if [ -z "$FRAMEWORK" ] || [ ! -d "$FRAMEWORK" ]; then
  echo "✗ 找不到 Sparkle.framework — 請先 swift build" >&2
  exit 1
fi
echo "  Sparkle: $FRAMEWORK"

echo "▶ 組裝 $APP …"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/UsageMeter"
if [ -f "Assets/AppIcon.icns" ]; then
  cp "Assets/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi

# 嵌入 Sparkle(必須在 codesign 前;用 cp -a 保留 Versions/Current 等所有符號連結)
cp -a "$FRAMEWORK" "$APP/Contents/Frameworks/"
# 執行時從 Frameworks 載入
install_name_tool -add_rpath @executable_path/../Frameworks "$APP/Contents/MacOS/UsageMeter" 2>/dev/null || true

# strip 符號(在簽章前做;簽章會封存二進位,事後改動會失效)。
strip -rSTx "$APP/Contents/MacOS/UsageMeter" || true

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>UsageMeter</string>
  <key>CFBundleIdentifier</key><string>com.mike.usagemeter</string>
  <key>CFBundleName</key><string>UsageMeter</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>SUFeedURL</key><string>${SU_FEED_URL}</string>
  <key>SUPublicEDKey</key><string>${SPARKLE_PUBLIC_ED_KEY}</string>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>SUScheduledCheckInterval</key><integer>86400</integer>
  <key>SUAllowsAutomaticUpdates</key><true/>
</dict>
</plist>
PLIST

# 清除雲端同步目錄(如 Google Drive / Finder)可能附著的 extended attributes,避免 codesign --strict / notarytool 報 detritus 錯誤
xattr -cr "$APP"

SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
APP_ENTITLEMENTS_ARGS=()
if [ -n "${ENTITLEMENTS_FILE:-}" ]; then
  if [ ! -f "$ENTITLEMENTS_FILE" ]; then
    echo "✗ ENTITLEMENTS_FILE 指定之檔案不存在: $ENTITLEMENTS_FILE" >&2
    exit 1
  fi
  APP_ENTITLEMENTS_ARGS=(--entitlements "$ENTITLEMENTS_FILE")
fi

# Sparkle 2 標準由內而外(Inside-Out)簽章函式 — 嚴禁使用 --deep 與靜默降級 fallback
sign_inside_out() {
  local identity="$1"
  shift
  local common_flags=(${@+"$@"})

  if [ -d "$SPARKLE/Versions/B/XPCServices/Installer.xpc" ]; then
    codesign --force ${common_flags[@]+"${common_flags[@]}"} --sign "$identity" \
      "$SPARKLE/Versions/B/XPCServices/Installer.xpc"
  fi
  if [ -d "$SPARKLE/Versions/B/XPCServices/Downloader.xpc" ]; then
    codesign --force ${common_flags[@]+"${common_flags[@]}"} --preserve-metadata=entitlements --sign "$identity" \
      "$SPARKLE/Versions/B/XPCServices/Downloader.xpc"
  fi
  if [ -f "$SPARKLE/Versions/B/Autoupdate" ]; then
    codesign --force ${common_flags[@]+"${common_flags[@]}"} --sign "$identity" \
      "$SPARKLE/Versions/B/Autoupdate"
  fi
  if [ -d "$SPARKLE/Versions/B/Updater.app" ]; then
    codesign --force ${common_flags[@]+"${common_flags[@]}"} --sign "$identity" \
      "$SPARKLE/Versions/B/Updater.app"
  fi
  codesign --force ${common_flags[@]+"${common_flags[@]}"} --sign "$identity" "$SPARKLE"
  codesign --force ${common_flags[@]+"${common_flags[@]}"} ${APP_ENTITLEMENTS_ARGS[@]+"${APP_ENTITLEMENTS_ARGS[@]}"} \
    --sign "$identity" "$APP"
}

if [ -n "${APPLE_CODESIGN_IDENTITY:-}" ]; then
  echo "▶ Developer ID 由內而外簽章: $APPLE_CODESIGN_IDENTITY"
  sign_inside_out "$APPLE_CODESIGN_IDENTITY" --options runtime --timestamp
elif security find-identity -v -p codesigning 2>/dev/null | grep -q "UsageMeter Self-Signed"; then
  echo "▶ 用穩定身分由內而外簽章: UsageMeter Self-Signed"
  sign_inside_out "UsageMeter Self-Signed" --timestamp=none
else
  echo "▶ ad-hoc 由內而外簽章(執行 ./setup-signing.sh 或設 APPLE_CODESIGN_IDENTITY 可改善)…"
  sign_inside_out "-"
fi

echo "▶ 驗證巢狀簽章完整性…"
codesign --verify --deep --strict --verbose=2 "$APP"

echo "✓ 完成:$(pwd)/$APP"
echo "  啟動:open \"$APP\"   (或拖到 /Applications)"
echo "  Sparkle feed: $SU_FEED_URL"
