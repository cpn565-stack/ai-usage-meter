# AI Usage Meter

[![Build](https://github.com/cpn565-stack/ai-usage-meter/actions/workflows/build.yml/badge.svg)](https://github.com/cpn565-stack/ai-usage-meter/actions/workflows/build.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

A lightweight macOS **menu bar** app that shows your **Claude**, **Codex (ChatGPT)**, **Gemini (Antigravity)**, **Grok (SuperGrok)**, and **Grok Bot** usage — 5‑hour and weekly windows — at a glance, so you never blindly hit a rate limit.

Built with native AppKit (`NSStatusItem` + `NSPopover`). No Dock icon, no background server, no third‑party telemetry. It reads the credentials already stored on your machine by the official desktop apps / CLIs and calls each provider's own usage endpoint. Grok Bot is local-only: the weekly percent Grok Bot already saved on disk.

<p align="center">
  <img src="Assets/screenshots/popover.png" width="370" alt="Menu bar popover showing Claude, Codex, Gemini and Grok usage bars">
  <img src="Assets/screenshots/preferences.png" width="350" alt="Preferences window: language, poll interval, providers and visible buckets">
</p>

## Install (prebuilt)

1. Download `UsageMeter-*.dmg` from [Releases](../../releases).
2. Open the DMG and drag **UsageMeter** to Applications.
3. First launch is blocked by Gatekeeper (**self-signed, not notarized**):
   - System Settings → Privacy & Security → **Open Anyway**, or  
   - `xattr -dr com.apple.quarantine /Applications/UsageMeter.app`
4. On first fetch, macOS Keychain will ask for access — choose **Always Allow**.

**Requirements:** macOS 13+ (Apple Silicon / arm64). Sign in to each official app/CLI you want to track (see below).

## Features

- **Five providers** — Claude, Codex, Gemini, Grok, and Grok Bot side by side. Codex shows each unique ChatGPT account from `~/.codex` and `~/.codex-*` (`CODEX_HOME`). Gemini tracks Antigravity accounts from file-backed `aisw` profiles (`$AISW_HOME` or `~/.aisw`) and `~/.gemini/jetski-standalone-oauth-token` with zero Keychain prompts by default, plus optional opt-in macOS Keychain reading (live `gemini/antigravity` union/rescue and `aisw` `system_keyring` profiles), live file watching, one-click `aisw` switching, active/live mismatch indicators, sort options, and optional **compact single-line backup cards** (click a card to expand/collapse). Grok Bot is one weekly bar from its on-disk cache, separate from the Grok CLI row.
- **Official numbers & instant local sync** — polls each vendor's real usage API (not a local token estimate) with `Timer.tolerance` power coalescing and precision `resetsAt + 5s` single-provider boundary wakeups, while watching `aisw` / `~/.gemini`, `.codex*` (`auth.json` fingerprinted), and Grok Bot `sand-client-persistence` locally for zero-polling updates.
- **Per-bucket detail** — 5h / weekly windows, Claude scoped limits, Gemini family pools (Gemini + Argon + Claude/GPT × week/5h), Grok weekly split (Chat / Build / Imagine / Other).
- **Menu-bar percentage** — show `All (max)` (aligned to active/live Gemini accounts when using multi-account `aisw`), dynamically follow `Gemini (active)` (with optional window selection), or lock to a specific provider/account/bucket.
- **Auto token refresh** — refreshes OAuth tokens and writes them back atomically (`0600`) when needed.
- **Configurable & adaptive UI** — Appearance mode (`System` / `Light` / `Dark`), screen-adaptive popover height (`PopoverHeightPolicy`), poll interval, launch at login, visible buckets, and UI language (繁體中文 / 日本語 / English).

### Choosing a Gemini profile

The selected profile stays at the top. The default order puts backups with an unknown weekly reset next, followed by the latest Gemini weekly reset down to the soonest at the bottom. Only the Gemini weekly reset moves these cards. The five-hour window, other models and usage percentages have no effect on this order. You can change the order in Preferences.

A **★** on a Switch button marks the recommended eligible backup. In the default Gemini weekly-reset mode, UsageMeter considers Gemini quota only and prioritizes weekly remaining quota weighted by reset urgency (`effectiveRemaining / (hoursUntilReset + 24)`), throttling five-hour windows above 70% used and skipping critical (≥90%), failed, expired, incomplete or exhausted readings. In model-remaining sort modes, it marks the backup with the most quota left for the chosen model (Argon can report a weekly limit alone). Switching is always manual.

**CLI selected** means that `aisw` selected the profile. **CLI verified** means the observed login also matches. UsageMeter checks the selection again and requests fresh quota after switching. A mismatch hides the active percentage and suggestions. Failed requests keep the time of the last successful reading.

To keep Antigravity desktop and CLI logins separate, enable CLI isolation in Preferences and use `AGY_UNIFIED_LOGIN=0` in shells running `agy`. A profile change does not tell you which account an already running job uses.

## Requirements (per provider)

| Provider | Sign in with | Local credential source |
|----------|--------------|-------------------------|
| **Claude** | Claude desktop app | `~/Library/Application Support/Claude/config.json` + Keychain `Claude Safe Storage` |
| **Codex** | Codex CLI (`CODEX_HOME` aliases OK) | `~/.codex/auth.json` and `~/.codex-*/auth.json` |
| **Gemini** | [Antigravity](https://antigravity.google) / `agy`, or `aisw` profiles | File-backed `aisw` profiles under `$AISW_HOME` / `~/.aisw` and `~/.gemini/jetski-standalone-oauth-token` (zero Keychain prompts by default); optional opt-in Keychain `gemini`/`antigravity` & `aisw` `system_keyring` |
| **Grok** | [Grok Build CLI](https://x.ai) (`grok login`) | `~/.grok/auth.json` |
| **Grok Bot** | [Grok Bot](https://x.ai) desktop app, opened at least once | `~/Library/Application Support/Grok Bot/sand-client-persistence` weekly cache (no network, no Keychain) |

You only need the apps for the providers you enable in Preferences.

## Build from source

```sh
cp Secrets.example.swift Sources/UsageMeter/Secrets.swift   # first time only
# 編輯 Secrets.swift:填入 Antigravity 桌面 OAuth client id/secret
# (從本機 Antigravity IDE.app 的 oauthClient 模組可見;公開 desktop client,非個人密碼)
./scripts/verify.sh --offline # routine Debug and Release checks with fixtures, no UI or live logins
./scripts/verify.sh           # full release verification, includes AppKit tests and credential diagnostics
./package.sh                  # → UsageMeter.app
./make-dmg.sh                 # → UsageMeter-<version>.dmg
VERSION=0.3.0 ./make-dmg.sh

swift run UsageMeter --once                    # fetch once to terminal
swift run UsageMeter --diagnose                # read-only credential check
swift run UsageMeter --self-test               # full suite including AppKit layout and performance
swift run UsageMeter --self-test-performance   # performance, concurrency & watcher regression tests only
swift run UsageMeter --render-preview /tmp/um  # render offline Light/Dark popover & settings PNGs
```

Release automation: push a tag `v*` (e.g. `v0.3.0`). CI runs `--self-test`, packages the DMG, and publishes a GitHub Release.

**Do not tag a release unless `./scripts/verify.sh` is green.**

### Gemini secrets for CI / public DMG

GitHub **push protection** blocks committing Google OAuth client strings. Keep them out of git:

1. Repo → **Settings → Secrets and variables → Actions**
2. Add repository secrets:
   - `GEMINI_CLIENT_ID` — Antigravity legacy desktop OAuth client id (`….apps.googleusercontent.com`)
   - `GEMINI_CLIENT_SECRET` — matching `GOCSPX-…` secret from the legacy desktop client
   - `GEMINI_UNIFIED_CLIENT_ID` — Antigravity unified (`agy 1.5.30+`) OAuth client id (`….apps.googleusercontent.com`)
   - `GEMINI_UNIFIED_CLIENT_SECRET` — matching `GOCSPX-…` secret from the unified client
3. Tag release builds inject these into `Secrets.swift` before packaging (see `.github/workflows/release.yml`).

Tag builds stop before packaging if any of the four settings is missing, malformed or a placeholder. Development builds can still use the example file for offline checks.

## How it works

- **Claude** — decrypts Electron `safeStorage` token cache (`oauth:tokenCacheV2` / legacy), calls `GET /api/oauth/usage`, refreshes via `platform.claude.com`.
- **Codex** — discovers unique ChatGPT accounts in `~/.codex` and sibling `~/.codex-*` homes (grouped by workspace and user seat, with nested copies inside `~/.codex/` ignored), calls the ChatGPT backend usage API per account, refreshes via `auth.openai.com`, and writes rotated tokens only to that account's canonical `auth.json`.
- **Gemini** — By default reads only file-backed `aisw` Antigravity profiles (`$AISW_HOME` / `~/.aisw`, reading `config.json` labels, skipping `api_key` profiles) and `~/.gemini/jetski-standalone-oauth-token`, without reading the macOS Keychain. Opting in via Preferences also unions/rescues the live `gemini/antigravity` Keychain session (enabling live-mismatch detection) and `aisw` `system_keyring` profiles (deduped by email; active `aisw` profile wins ties). Watches `aisw` / `~/.gemini` directories for instant incremental sync and supports one-click `aisw use antigravity <profile>` switching with weekly reset, name, usage and model-specific remaining quota sorting. Calls Cloud Code `retrieveUserQuotaSummary` (official **Gemini Models** / **Claude and GPT models** × weekly + 5h); falls back to `fetchAvailableModels` if needed. Refresh uses the configured Antigravity OAuth client and caches renewed credentials separately by account, profile, source and login mode in private `0600` files (never writes back to `aisw` files, `jetski`, or shared Keychain).
- **Grok** — `~/.grok/auth.json` → `cli-chat-proxy.grok.com/v1/billing?format=credits` (weekly total + product split).
- **Grok Bot** — reads the plaintext `weekly-usage.cache` blob Grok Bot stores under `sand-client-persistence` (base32 filename). One weekly percent, plan label, and reset time. Picks the cache for the active account slot when that file exists. Does not call the sand API and does not decrypt "Grok Bot Safe Storage". A stale cache is still shown; it updates only after Grok Bot itself refreshes.

## Security & disclaimer

- **Personal, local, read-mostly dashboard.** Credentials stay on your Mac; traffic only goes to each vendor's own API. Grok Bot sends nothing: UsageMeter only reads the cache file.
- OAuth `client_id` / `client_secret` for desktop clients are **public app-level identifiers** (native OAuth cannot keep a secret). They are **not** your personal account password.
- Unofficial / undocumented endpoints may change or break without notice. **Use at your own risk.**
- Writing refreshed tokens back to Claude/Codex/Grok local stores can affect the official apps if something goes wrong; backups are kept under `.UsageMeterBackups` next to those files.

## Troubleshooting

| Symptom | What to try |
|---------|-------------|
| Gatekeeper blocks open | Privacy & Security → Open Anyway, or `xattr -dr com.apple.quarantine …` |
| Keychain prompt loops | Choose **Always Allow** for UsageMeter; for Gemini with file-backed `aisw` profiles, keep **Read macOS Keychain** off in Preferences (default) for zero prompts |
| Gemini 401 / empty | Open Antigravity and sign in; wait for token refresh; `swift run UsageMeter --diagnose` |
| Grok missing | Run `grok login` so `~/.grok/auth.json` exists |
| Grok Bot missing | Open Grok Bot and let it load once so the local weekly cache exists. This row is not the Grok CLI quota. |
| Only one Codex account | Homes are `~/.codex` and `~/.codex-*`. Nested folders like `~/.codex/foo/auth.json` are ignored. Two homes with the same ChatGPT account are shown once. |
| Only one Gemini account | Extra accounts come from aisw profiles in `~/.aisw/profiles/antigravity/`. Add one with `aisw add`, then refresh UsageMeter (or reopen the menu). Two profiles for the same Google account are shown once. With no aisw profiles, only the live Keychain login is shown. |
| Claude missing | Sign in to Claude desktop; allow Keychain access to `Claude Safe Storage` |

```sh
swift run UsageMeter --diagnose   # credential status only
swift run UsageMeter --once       # live fetch printout
```

## Auto-update (Sparkle) & notarization

- In-app: **Preferences → 檢查更新…** (Sparkle 2).
- Feed: `appcast/appcast.xml` on `main` (see `SUFeedURL` in packaged Info.plist).
- Full setup (EdDSA keys, appcast generation, Developer ID, notarization CI secrets): **[docs/DISTRIBUTION.md](docs/DISTRIBUTION.md)**.

## Contributing / public roadmap

1. ✅ Sparkle integration + appcast pipeline  
2. ✅ `SPARKLE_PRIVATE_KEY` on Actions; signed appcast enforced on each tag (CI fails if unsigned)  
3. ⬜ Apple Developer ID + notarization secrets (see `docs/DISTRIBUTION.md`)  
4. ✅ README screenshots  
5. ⬜ Optional universal binary  

PRs welcome. Please run `./scripts/verify.sh` before opening a PR.

## License

[MIT](LICENSE)
