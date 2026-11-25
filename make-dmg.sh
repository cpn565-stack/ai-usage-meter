#!/bin/bash
# 把 UsageMeter.app 包成可分享的 DMG；支援 SKIP_PACKAGE=1 與 Developer ID 外層簽章。
set -euo pipefail
cd "$(dirname "$0")"

APP="UsageMeter.app"

if [ "${SKIP_PACKAGE:-0}" = "1" ]; then
  if [ ! -d "$APP" ] || [ ! -x "$APP/Contents/MacOS/UsageMeter" ]; then
    echo "✗ SKIP_PACKAGE=1 但找不到有效的 $APP — 請先執行 ./package.sh" >&2
    exit 1
  fi
  if [ -z "${VERSION:-}" ]; then
    VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
  fi
else
  if [ -z "${VERSION:-}" ]; then
    if git describe --tags --abbrev=0 >/dev/null 2>&1; then
      VERSION="$(git describe --tags --abbrev=0 | sed 's/^v//')"
    else
      VERSION="0.1"
    fi
  fi
  export VERSION
  ./package.sh
fi

export VERSION
DMG="${DMG_NAME:-UsageMeter-$VERSION.dmg}"
LATEST_DMG="UsageMeter.dmg"
VOL="UsageMeter $VERSION"

echo "▶ 製作 DMG ($DMG)…"
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/usagemeter-dmg.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT INT TERM

# 必須用 cp -a 保留 Sparkle.framework 內部符號連結，否則巢狀簽章封存會失效
cp -a "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -volname "$VOL" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null

if [ -n "${APPLE_CODESIGN_IDENTITY:-}" ]; then
  echo "▶ Developer ID 簽署外層 DMG: $DMG"
  codesign --force --timestamp \
    --identifier "com.mike.usagemeter.dmg" \
    --sign "$APPLE_CODESIGN_IDENTITY" "$DMG"
  codesign --verify --verbose=2 "$DMG"
fi

UPDATE_LATEST=0
if [ -z "${DMG_NAME:-}" ] && [ "$DMG" != "$LATEST_DMG" ]; then
  UPDATE_LATEST=1
  cp -f "$DMG" "$LATEST_DMG"
fi

case "$DMG" in
  /*) DMG_DISPLAY="$DMG" ;;
  *)  DMG_DISPLAY="$(pwd)/$DMG" ;;
esac

echo "✓ 完成:$DMG_DISPLAY  ($(du -h "$DMG" | cut -f1))"
if [ "$UPDATE_LATEST" -eq 1 ]; then
  echo "  也已更新:$(pwd)/$LATEST_DMG"
fi
echo
echo "── 給對方的安裝說明 ──"
echo "1. 打開 UsageMeter.dmg,把 UsageMeter 拖到 Applications。"
echo "2. 第一次開啟被 Gatekeeper 擋時(未公證 app):"
echo "   macOS 15:系統設定 → 隱私權與安全性 → 捲到底「仍要打開」。"
echo "   或終端機執行:xattr -dr com.apple.quarantine /Applications/UsageMeter.app"
echo "3. 首次讀取各家用量時,Keychain 會詢問存取權限,按「一律允許」。"
echo "※ 此 app 為 arm64(Apple Silicon)。Intel Mac 需另做 universal binary。"
