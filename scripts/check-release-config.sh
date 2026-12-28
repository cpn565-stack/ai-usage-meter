#!/bin/bash
# 只檢查環境變數是否有設定，不記錄內容。
set -euo pipefail
for name in GEMINI_CLIENT_ID GEMINI_CLIENT_SECRET GEMINI_UNIFIED_CLIENT_ID GEMINI_UNIFIED_CLIENT_SECRET; do
  value="${!name:-}"
  case "$value" in
    *YOUR_*|*[[:space:]]*|"")
      echo "::error::Missing or invalid $name for release" >&2
      exit 1
      ;;
  esac
done
