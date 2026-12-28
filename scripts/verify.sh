#!/bin/bash
# 發版前本機驗證。失敗則非 0 exit,不要 push / tag。
set -euo pipefail
cd "$(dirname "$0")/.."

if [ ! -f Sources/UsageMeter/Secrets.swift ]; then
  (umask 077; cp Secrets.example.swift Sources/UsageMeter/Secrets.swift)
fi

# 僅使用隔離的測試資料。日常驗證不開 AppKit 視窗、不讀取真實憑證。
if [ "${1:-}" = "--offline" ]; then
  testroot="$(mktemp -d "${TMPDIR:-/tmp}/usagemeter-tests.XXXXXXXX")"
  trap 'rm -r -- "$testroot"' EXIT
  mkdir -p "$testroot/home/.aisw" "$testroot/home/.codex" "$testroot/tmp"
  for config in debug release; do
    swift build --disable-automatic-resolution -c "$config"
    bin="$(swift build --show-bin-path -c "$config")/UsageMeter"
    HOME="$testroot/home" CFFIXED_USER_HOME="$testroot/home" TMPDIR="$testroot/tmp" \
      AISW_HOME="$testroot/home/.aisw" CODEX_HOME="$testroot/home/.codex" \
      "$bin" --self-test-parsers --self-test-accounts
  done
  exit 0
fi

echo "▶ swift build (debug)"
swift build

echo "▶ self-test (debug)"
swift run UsageMeter --self-test

echo "▶ swift build (release)"
swift build -c release

echo "▶ self-test (release)"
swift run -c release UsageMeter --self-test

echo "▶ diagnose (credentials; non-fatal)"
swift run -c release UsageMeter --diagnose || true

echo "✓ verify passed — safe to package / tag"
