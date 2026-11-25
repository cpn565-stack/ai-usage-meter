#!/bin/bash
# 從 Release DMG 產生 Sparkle appcast.xml（零工作區污染、主/備路徑統一驗簽）
#
# 用法:
#   VERSION=0.2.8 ./scripts/generate-appcast.sh UsageMeter-0.2.8.dmg
#
# 環境變數:
#   SPARKLE_PRIVATE_KEY_FILE  私鑰檔(預設 secrets/sparkle_ed_private.key)
#   APPCAST_OUT               輸出路徑(預設 appcast/appcast.xml)
#   REQUIRE_ED_SIGNATURE=1    無法產生有效 EdDSA 簽章時直接以非 0 退出且不覆寫目標檔(CI 用)
#   DOWNLOAD_BASE_URL         enclosure 下載前綴
#   RELEASE_NOTES_URL         完整更新說明連結
set -euo pipefail
cd "$(dirname "$0")/.."

DMG="${1:-}"
if [ -z "$DMG" ] || [ ! -f "$DMG" ]; then
  echo "用法: $0 <UsageMeter-x.y.z.dmg>" >&2
  exit 1
fi

DMG_BASENAME="$(basename "$DMG")"
VERSION="${VERSION:-}"
if [ -z "$VERSION" ]; then
  VERSION="$(printf '%s' "$DMG_BASENAME" | sed -E 's/^UsageMeter-//;s/\.dmg$//')"
fi
BUILD_NUMBER="${BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
KEY_FILE="${SPARKLE_PRIVATE_KEY_FILE:-secrets/sparkle_ed_private.key}"
OUT="${APPCAST_OUT:-appcast/appcast.xml}"
DOWNLOAD_BASE="${DOWNLOAD_BASE_URL:-https://github.com/cpn565-stack/ai-usage-meter/releases/download/v${VERSION}}"
DOWNLOAD_PREFIX="${DOWNLOAD_BASE%/}/"
RELEASE_NOTES_URL="${RELEASE_NOTES_URL:-https://github.com/cpn565-stack/ai-usage-meter/releases/tag/v${VERSION}}"
TITLE="${APPCAST_TITLE:-UsageMeter $VERSION}"
NOTES_HTML="${APPCAST_NOTES_HTML:-<p>See <a href=\"${RELEASE_NOTES_URL}\">release notes</a>.</p>}"

SCRATCH_DIR="${SCRATCH:-$HOME/Library/Caches/usagemeter-build}"
GEN_APPCAST=""
for cand in \
  .build/artifacts/sparkle/Sparkle/bin/generate_appcast \
  "$SCRATCH_DIR/artifacts/sparkle/Sparkle/bin/generate_appcast" \
  "$HOME/Library/Caches/usagemeter-build/artifacts/sparkle/Sparkle/bin/generate_appcast"
do
  if [ -x "$cand" ]; then GEN_APPCAST="$cand"; break; fi
done

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/usagemeter-appcast.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT INT TERM
CANDIDATE_XML="$STAGE/candidate-appcast.xml"

GENERATED_PRIMARY=0
if [ -n "$GEN_APPCAST" ] && [ -f "$KEY_FILE" ]; then
  echo "▶ generate_appcast --ed-key-file（使用隔離暫存目錄）…"
  ARCHIVE_DIR="$STAGE/archives"
  mkdir -p "$ARCHIVE_DIR"
  cp "$DMG" "$ARCHIVE_DIR/$DMG_BASENAME"
  if "$GEN_APPCAST" \
      --ed-key-file "$KEY_FILE" \
      --download-url-prefix "$DOWNLOAD_PREFIX" \
      --full-release-notes-url "$RELEASE_NOTES_URL" \
      -o "$CANDIDATE_XML" \
      "$ARCHIVE_DIR"; then
    if [ -s "$CANDIDATE_XML" ] && grep -Fq "<enclosure" "$CANDIDATE_XML"; then
      GENERATED_PRIMARY=1
    fi
  else
    echo "⚠ generate_appcast 執行失敗，改嘗試手寫 fallback…" >&2
  fi
fi

if [ "$GENERATED_PRIMARY" -eq 0 ]; then
  # 手寫 fallback:用 sign_update 對 dmg 簽 enclosure(只讀檔案私鑰,絕不讀 Keychain 避免彈窗)
  LENGTH="$(wc -c < "$DMG" | tr -d ' ')"
  PUB_DATE="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"
  ED_SIG=""
  SIGN_UPDATE=""
  for cand in \
    .build/artifacts/sparkle/Sparkle/bin/sign_update \
    "$SCRATCH_DIR/artifacts/sparkle/Sparkle/bin/sign_update" \
    "$HOME/Library/Caches/usagemeter-build/artifacts/sparkle/Sparkle/bin/sign_update"
  do
    if [ -x "$cand" ]; then SIGN_UPDATE="$cand"; break; fi
  done

  if [ -n "$SIGN_UPDATE" ]; then
    if [ ! -f "$KEY_FILE" ]; then
      echo "✗ 缺少私鑰檔 $KEY_FILE — 請用 generate_keys -x 匯出，或設定 SPARKLE_PRIVATE_KEY_FILE" >&2
    else
      echo "▶ sign_update --ed-key-file ${KEY_FILE}（跳過 Keychain）"
      LINE="$("$SIGN_UPDATE" --ed-key-file "$KEY_FILE" "$DMG" 2>/dev/null | tail -1 || true)"
      if [[ "$LINE" == *sparkle:edSignature=* ]]; then
        ED_SIG="$(printf '%s' "$LINE" | sed -E 's/.*sparkle:edSignature="([^"]+)".*/\1/')"
      fi
    fi
  fi

  SIG_ATTR=""
  if [ -n "$ED_SIG" ]; then
    SIG_ATTR="sparkle:edSignature=\"${ED_SIG}\""
  fi

  cat > "$CANDIDATE_XML" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>UsageMeter</title>
    <link>https://github.com/cpn565-stack/ai-usage-meter</link>
    <description>UsageMeter updates</description>
    <language>en</language>
    <item>
      <title>${TITLE}</title>
      <pubDate>${PUB_DATE}</pubDate>
      <sparkle:fullReleaseNotesLink>${RELEASE_NOTES_URL}</sparkle:fullReleaseNotesLink>
      <description><![CDATA[${NOTES_HTML}]]></description>
      <sparkle:version>${BUILD_NUMBER}</sparkle:version>
      <sparkle:shortVersionString>${VERSION}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>
      <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
      <enclosure
        url="${DOWNLOAD_PREFIX}${DMG_BASENAME}"
        sparkle:version="${BUILD_NUMBER}"
        sparkle:shortVersionString="${VERSION}"
        length="${LENGTH}"
        type="application/octet-stream"
        ${SIG_ATTR}
      />
    </item>
  </channel>
</rss>
XML
fi

# ── 統一最終驗簽與結構完整性 Gate（主路徑與 fallback 皆必經此處，通過後才覆寫 $OUT）──
if command -v xmllint >/dev/null 2>&1; then
  if ! xmllint --noout "$CANDIDATE_XML"; then
    echo "✗ 產出之 appcast XML 語法無效" >&2
    exit 1
  fi
fi

if ! grep -Fq "<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>" "$CANDIDATE_XML"; then
  echo "✗ appcast 缺少 <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>" >&2
  exit 1
fi

if ! grep -Fq "url=\"${DOWNLOAD_PREFIX}${DMG_BASENAME}\"" "$CANDIDATE_XML"; then
  echo "✗ appcast enclosure URL 不符預期: ${DOWNLOAD_PREFIX}${DMG_BASENAME}" >&2
  exit 1
fi

EXTRACTED_SIG="$(grep -Eo 'sparkle:edSignature="[A-Za-z0-9+/=]{40,}"' "$CANDIDATE_XML" | head -1 | sed -E 's/^sparkle:edSignature="([^"]+)"$/\1/' || true)"
if [ -z "$EXTRACTED_SIG" ]; then
  echo "⚠ 缺少有效 EdDSA 簽章 (sparkle:edSignature)" >&2
  if [ "${REQUIRE_ED_SIGNATURE:-0}" = "1" ]; then
    echo "✗ REQUIRE_ED_SIGNATURE=1 — 拒絕寫出未簽章 appcast（目標檔 $OUT 保持未修改）" >&2
    exit 1
  fi
else
  echo "  edSignature: ${EXTRACTED_SIG:0:16}…"
fi

mkdir -p "$(dirname "$OUT")"
cp "$CANDIDATE_XML" "$OUT"
echo "✓ 寫入 $OUT"
cat "$OUT"
