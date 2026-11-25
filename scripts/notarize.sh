#!/bin/bash
# 本機 / CI 標準公證與釘合(Staple)腳本 — 零重複編譯。
# 需要:
#   APPLE_CODESIGN_IDENTITY  e.g. "Developer ID Application: Your Name (TEAMID)"
#   以及下列三擇一 notarytool 認證:
#     A) APPLE_API_KEY_PATH + APPLE_API_KEY_ID + APPLE_API_ISSUER
#     B) NOTARYTOOL_PROFILE
#     C) APPLE_ID + APPLE_APP_SPECIFIC_PASSWORD + APPLE_TEAM_ID
set -euo pipefail
cd "$(dirname "$0")/.."

if [ -z "${APPLE_CODESIGN_IDENTITY:-}" ]; then
  echo "✗ 請設定 APPLE_CODESIGN_IDENTITY (Developer ID Application: …)" >&2
  echo "  目前僅能 ad-hoc / self-signed,無法公證。" >&2
  exit 2
fi

NOTARY_ARGS=()
if [ -n "${APPLE_API_KEY_PATH:-}" ] && [ -n "${APPLE_API_KEY_ID:-}" ] && [ -n "${APPLE_API_ISSUER:-}" ]; then
  if [ ! -f "$APPLE_API_KEY_PATH" ]; then
    echo "✗ 找不到 APPLE_API_KEY_PATH: $APPLE_API_KEY_PATH" >&2
    exit 3
  fi
  NOTARY_ARGS=(--key "$APPLE_API_KEY_PATH" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER")
elif [ -n "${NOTARYTOOL_PROFILE:-}" ]; then
  NOTARY_ARGS=(--keychain-profile "$NOTARYTOOL_PROFILE")
elif [ -n "${APPLE_ID:-}" ] && [ -n "${APPLE_APP_SPECIFIC_PASSWORD:-}" ] && [ -n "${APPLE_TEAM_ID:-}" ]; then
  NOTARY_ARGS=(--apple-id "$APPLE_ID" --password "$APPLE_APP_SPECIFIC_PASSWORD" --team-id "$APPLE_TEAM_ID")
else
  cat >&2 <<'EOF'
✗ 未設定 notarytool 認證。任選一種:

  A) App Store Connect API key (推薦 CI):
     APPLE_API_KEY_PATH / APPLE_API_KEY_ID / APPLE_API_ISSUER

  B) 本機 keychain profile:
     xcrun notarytool store-credentials "usage-meter-notary" ...
     NOTARYTOOL_PROFILE=usage-meter-notary

  C) Apple ID + app-specific password:
     APPLE_ID / APPLE_APP_SPECIFIC_PASSWORD / APPLE_TEAM_ID

詳見 docs/DISTRIBUTION.md
EOF
  exit 3
fi

DMG="${1:-}"
MOUNT_DIR=""
cleanup_mount() {
  if [ -n "$MOUNT_DIR" ] && [ -d "$MOUNT_DIR" ]; then
    hdiutil detach "$MOUNT_DIR" -quiet 2>/dev/null || hdiutil detach "$MOUNT_DIR" -force -quiet 2>/dev/null || true
    rmdir "$MOUNT_DIR" 2>/dev/null || true
  fi
}
trap cleanup_mount EXIT INT TERM

# 檢查傳入之 DMG 內的 UsageMeter.app 是否已具備有效 Developer ID + Hardened Runtime 簽章
is_dmg_inner_app_ready() {
  local dmg_path="$1"
  [ -f "$dmg_path" ] || return 1
  MOUNT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/usagemeter-verify.XXXXXX")"
  if ! hdiutil attach "$dmg_path" -nobrowse -readonly -mountpoint "$MOUNT_DIR" >/dev/null 2>&1; then
    rmdir "$MOUNT_DIR" 2>/dev/null || true
    MOUNT_DIR=""
    return 1
  fi
  local app_in_dmg="$MOUNT_DIR/UsageMeter.app"
  local ok=0
  if [ -d "$app_in_dmg" ] && codesign --verify --deep --strict "$app_in_dmg" 2>/dev/null; then
    local info
    info="$(codesign -dvv "$app_in_dmg" 2>&1 || true)"
    if printf '%s\n' "$info" | grep -q "Authority=Developer ID Application" \
       && printf '%s\n' "$info" | grep -Eq "flags=0x[0-9a-fA-F]+\(.*runtime"; then
      ok=1
    fi
  fi
  cleanup_mount
  MOUNT_DIR=""
  [ "$ok" -eq 1 ]
}

export APPLE_CODESIGN_IDENTITY
NEED_BUILD=1
if [ "${FORCE_REBUILD:-0}" != "1" ] && [ -n "$DMG" ] && [ -f "$DMG" ]; then
  if is_dmg_inner_app_ready "$DMG"; then
    echo "✓ 偵測到已具備 Developer ID + Hardened Runtime 簽章之映像檔，免重複編譯: $DMG"
    NEED_BUILD=0
    if ! codesign -dvv "$DMG" 2>&1 | grep -q "Authority=Developer ID Application"; then
      echo "▶ 補簽外層 DMG: $DMG"
      codesign --force --timestamp --identifier "com.mike.usagemeter.dmg" --sign "$APPLE_CODESIGN_IDENTITY" "$DMG"
    fi
  else
    echo "▶ $DMG 內部並非 Developer ID Hardened Runtime 簽章，執行單次重編與打包…"
  fi
fi

if [ "$NEED_BUILD" -eq 1 ]; then
  if [ -n "$DMG" ] && [ -z "${VERSION:-}" ]; then
    VERSION="$(basename "$DMG" | sed -E 's/^UsageMeter-//;s/\.dmg$//')"
    export VERSION
  fi
  DMG_OUT="${DMG:-}"
  if [ -n "$DMG_OUT" ]; then
    DMG_NAME="$DMG_OUT" ./make-dmg.sh
    DMG="$DMG_OUT"
  else
    ./make-dmg.sh
    VERSION_BUILT="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' UsageMeter.app/Contents/Info.plist)"
    DMG="UsageMeter-${VERSION_BUILT}.dmg"
  fi
fi

echo "▶ 提交 Apple 公證: $DMG …"
xcrun notarytool submit "$DMG" "${NOTARY_ARGS[@]}" --wait

echo "▶ 釘合公證票據 (staple) …"
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"
spctl -a -t open --context context:primary-signature -v "$DMG" || true

if [ -f "UsageMeter.dmg" ] && [ "$DMG" != "UsageMeter.dmg" ]; then
  cp -f "$DMG" "UsageMeter.dmg"
fi

echo "✓ 公證與釘合完成: $DMG"
