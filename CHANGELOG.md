# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed
- Gemini 使用中的帳號固定置頂。備用帳號預設依 Gemini 週額度重置時間由晚到早排列，最快重置的排在最下面。查不到時間的排在有時間的帳號之前。
- 建議切換的備用帳號會在「切換」旁標示 ★：預設週重置模式只看 Gemini 並以週額度為主（兼顧剩餘週額度與到期緊迫度，`5h` 超過 70% 時降權，略過 `≥90%` 高用量、資料過期、缺桶或查詢失敗的帳號）；模型剩餘額度排序模式則標示該模型可用餘額最高者。仍由使用者手動切換。
- 切換後重新核對 CLI 選擇並查詢目標帳號，區分「CLI 已選」與「CLI 已核對」。登入不符時隱藏使用中帳號的百分比。更新失敗時保留最後成功的時間。
- 分開保存 Gemini 各帳號、設定檔與登入模式的快取。加強 Codex 同一工作區不同席位的核對，避免續期時覆蓋其他程序剛更新的登入資料。
- 新增無視窗的離線驗證，並在標籤發版前檢查 Gemini OAuth 設定。

## [0.3.0] - 2026-12-06

### Added
- **選單列使用中 Gemini 動態跟隨與 `all` 主力口徑對齊（OPT-01）**：多帳號 Gemini 新增 `Gemini(使用中)`（`gemini:__active__`）來源並支援選擇特定額度窗口（切換後若新帳號暫缺該桶則安全回退該帳號最高百分比，不洗掉原窗口設定）；`全部(最高)`（`all`）在多帳號 Gemini 存在使用中／實際登入帳號時僅納入主力帳號，不再被已切走的 `100%` 備用帳號卡住。
- **多帳號 Gemini 備用卡片智慧收折（OPT-02）**：偏好設定新增「精簡收折備用帳號（點擊卡片可展開）」（預設關閉），將非使用中、無錯誤之備用帳號收折為單行微卡片（顯示最高百分比與語意色、展開箭頭及 `[切換]` 按鈕，100% 備用帳號仍醒目顯示紅字），支援點擊標題區獨立展開／收合且不攔截 `[切換]` 按鈕，緊湊態下純數值變動走原位更新（0 次卡片重建）。
- **Grok Bot 與 Codex 輕量本機目錄與檔案監聽（OPT-03）**：新增 `LocalStoreWatcher`（目錄＋目標檔案雙層 `O_EVTONLY` vnode 監聽＋去抖動），即時捕捉 Grok Bot `sand-client-persistence` 用量相關 `.blob`（僅追蹤 `account-slot` 與 `*.weekly-usage.cache`，忽略無關設定 `.blob` 以節省 FD 與背景喚醒）及已知 `~/.codex`／`~/.codex-*` `auth.json` 的原子替換與原地覆寫（含父目錄自動掛載、目錄移除後重建自動重掛、自寫 token 精準比對不吞併發切換，並對字面路徑、符號連結解析路徑及已開啟目錄／檔案 FD 之 `F_GETPATH` 與 `(st_dev, st_ino)` 實體父目錄身分強制 fail-closed 核驗以阻擋 `$HOME` 及其上層目錄，測試模式零啟動）。
- **額度重置到期精準補抓（OPT-04）**：自動針對高用量桶（`≥50%`）或正決定選單列百分比之桶，於 `resetsAt + 5s` 精準補抓到期供應商（支援多家同時到期單次合併補抓、同供應商補抓完成後立即續排次一到期窗口、跨供應商補抓飛行期間不延遲其他已啟用或新啟用窗口之喚醒、依計時器實際下次觸發時間比對、停用窗口即時取消排程與喚醒前二次資格驗證；嚴格排除手動模式、Grok Bot 與 429 退避，並附 60 秒防迴圈冷卻）。
- **Grok Bot**：選單多一列，只讀 Grok Bot 寫在本機的週用量快取（`~/Library/Application Support/Grok Bot/sand-client-persistence` 裡的 `weekly-usage.cache`）。不打 API、不解密 Keychain。數字跟 Grok CLI 的額度分開；快取要等 Grok Bot 自己更新，過期仍顯示最後一次百分比。沒開過 Grok Bot 時提示先開啟。
- **Codex 多帳號**：自動發現 `~/.codex` 與 `~/.codex-*`（`CODEX_HOME`，例如 `codex-work`），依 ChatGPT `account_id` 去重後並排顯示（`Codex · 預設` / `Codex · work`）。同一帳號的複本只認一份 canonical home（`~/.codex` 優先），refresh token 只寫回那份 `auth.json`。偏好設定可單獨開關帳號；選單列可鎖定其中一個或取 Codex 最高。
- **Gemini / aisw 深度整合（Antigravity）**：
  - 支援 `$AISW_HOME` 與 `config.json`（自訂 `label`、跳過 `auth_method == "api_key"`）、`go-keyring-encoded:`（hex）與原始 JSON（`~/.gemini/jetski-standalone-oauth-token`）；啟用 Keychain 讀取選項時另與共用 Keychain `gemini/antigravity` 做帳號並集去重與 live 不一致偵測；續期只寫入 UsageMeter 自家 `0600` 快取，絕不回寫 `aisw`、jetski 或共用 Keychain。
  - 新增 `AiswWatcher` 即時監聽 `$AISW_HOME` 與 `~/.gemini` 目錄變動（去抖動），增量同步帳號狀態（僅改 metadata 不觸發網路請求）。
  - 選單內標示 `aisw` 使用中／live 狀態與不一致提示，並提供一鍵 `aisw use antigravity <profile>` 切換（附輸入驗證與逾時保護）。
  - 偏好設定新增 Gemini 帳號排序（依名稱／依最低用量優先）與 macOS Keychain 讀取開關（同時控制共用即時登入 `gemini/antigravity` 並集／救援與 `aisw` `system_keyring` 設定檔，預設關閉以確保檔案型設定檔零鑰匙圈彈窗，啟用時附 session 拒絕存取守衛）；暫時性錯誤時保留既有額度條。

### Changed
- **Popover 快取優先效能重構與螢幕自適應高度（PR #6，見 `PERFORMANCE_OPTIMIZATION_SPEC_20261205_v1.1.md`）**：
  - `Prefs` 讀取路徑全面純函式化（0 次寫入或通知）；Popover 與偏好設定關閉期間維持 0 次 UI 重建／排版，可見時採 50ms 合併更新窗。
  - 引入 `CardStructure` 結構快取與原位數值更新閉包，複用卡片、進度條與 `CALayer` 實例，並依狀態列圖示所在螢幕動態計算 `PopoverHeightPolicy` 自適應高度。
  - 多供應商並行刷新搭配 `FetchGate` 併發上限（全域 6、Codex/Gemini 各 3）、設定世代檢查（generation guard）與連續兩次缺檔確認才移除登出帳號。
- **省電排程、Codex 雙端點並行與背景憑證 I/O（OPT-04～06）**：
  - 例行輪詢計時器加入 `Timer.tolerance`（10% 彈性、上限 180 秒），讓 macOS 合併背景喚醒以節省電力。
  - `CodexProvider` 將 `/codex/usage` 與 `/wham/rate-limit-reset-credits` 改為並行請求（主請求回傳 `401` 時立即取消舊副請求、不等待其結束即啟動續期重試），並在關閉「顯示重置數量」時短路跳過第二支 API（重新開啟時自動背景補抓）。
  - `Date.fromISO`／`Date.toISOString` 改以 `NSLock` 快取靜態 `ISO8601DateFormatter`；Claude、Codex、Grok 與 Grok Bot 初始憑證讀取／解密移入 `BlockingDiscovery.runThrowing` 背景佇列。
- **UI v2 色彩、微卡片與底色啟用態鎖定（見 `UI_COLOR_SURFACE_SPEC_20261203.md`）**：
  - **底色啟用態穩定化**：`togglePopover()` 顯示時主動啟用 `.accessory` app 並呼叫 `makeKey()`，`PanelRootView` 掛載進視窗後將外層 `NSPopoverFrame`（`NSVisualEffectView`）鎖定為 `state = .active`，並明確設定非 vibrant 的 `.aqua`／`.darkAqua` 外觀，徹底修掉 macOS 26 下未啟用時掉成 `#4F4F4F` 暗灰導致黑字對比崩潰的問題（同時讓 `⌘R`／`⌘,`／`⌘Q`／`Esc` 一點開就能直接按）。
  - **語意漸層色階與品牌小面積識別**：抽離 `Theme.swift`，進度條改用 `CAGradientLayer` 語意漸層（`<70%` 青綠→天藍、`70–89%` 琥珀→橘、`≥90%` 紅＋柔和光暈、刻度加粗至 `2pt`）；Header 新增 25pt App 漸層圖塊，各家卡片標題列加入 16pt 向量品牌圖塊與品牌色方案徽章，Gemini 多模型卡片內依 bucket key 前綴顯示 5.5pt Gemini／Claude 模型圓點並精簡列標籤。
  - **低調微卡片分組**：每個帳號獨立微卡片（淺色 `white 32%` 柔白塊於 `#D6D7D9` 底、深色 `white 4.5%` 微亮塊於 `#232428` 底），使用中帳號以淡綠細邊＋頂部極淡綠漸層與綠點徽章區隔，切換按鈕改輕量描邊膠囊；所有文字與進度條 Token 皆以 WCAG AA 對比自動自測守門。
  - **外觀偏好設定**：偏好設定「一般」新增「外觀」三段切換（跟隨系統／淺色／深色），即時同步至面板與設定視窗並支援三語系。
- **UI Refresh（面板／選單列／偏好設定全面改版，見 `UI_REFRESH_SPEC_20261203.md`）**：
  - **平靜優先配色與資訊層級**：正常用量（<70%）進度條改為支援明暗外觀動態解析的石墨中性色，70–89% 橙色、≥90% 紅色；百分比以 12pt medium 等寬字為主體，標籤退為次要灰、倒數為三級灰（<1 小時轉橙）。
  - **時間節奏刻度與詳細 tooltip**：各家 provider 填入 `UsageBucket.windowSeconds`，進度條疊加窗口已過時間刻度（超出節奏自動提高對比）；滑過整列顯示已過／已用比例與絕對重置時刻。
  - **去重與降噪**：移除 header 重複時間改為僅在有錯時顯示橙色錯誤徽章；同家顯示中項目重置時間差 <60 秒時合併至標題列右側並保留列對齊；面板底部動作列精簡為單列並支援 `⌘R`／`⌘,`／`⌘Q`／`Esc`；無資料改骨架列、錯誤列加警示圖示、`BarView` 補齊 VoiceOver `levelIndicator` 語意。
  - **注意橫幅**：任一顯示中項目 ≥90% 時在 header 下方呈現紅色提示列（最多前 2 筆，點擊捲動至該來源）。
  - **選單列動態儀表**：抽離 `MenuBarRenderer`，依用量切換 5 段 `gauge.with.dots.needle.*` 指針與等寬數字標題，無資料時僅顯示半透明圖示。
  - **偏好設定分組表單**：440pt 寬、對齊 macOS 系統設定卡片樣式，修正選單列區塊重複標題並新增即時選單列預覽；合併「讀取來源」與「顯示項目」為單一卡片（`NSSwitch` 關閉即整塊收起、細項橫向自動換行、Gemini 鑰匙圈說明改 `ⓘ` popover）；版本與檢查更新移至底部置中；重建時保留捲動位置。
  - **面板拋光**：header 上緣改為明確 16pt（之前貼邊太擠；注意 NSStackView 橫向排列時上下 edgeInsets 會被取成 `min(top, bottom)` 兩邊通用，所以上下留白改用外層 constraint 常數）、標題/狀態列間距、provider 段落與列間距放寬、進度條 7→8pt 藥丸形、底部動作列留白增加。

### Fixed
- **編譯器零警告與系統維護通知三語系化（OPT-07）**：`MaintenanceNotifier` 改用 `@preconcurrency import UserNotifications` 消除 Xcode MacOSX 26.5 SDK 下的 Sendable 閉包擷取警告（Debug／Release 建置皆達 0 warnings），並將 API 變更維護通知標題、內文與 HTTP／結構變更錯誤明細完整納入繁中／日／英三語系。
- **Gemini 喚醒／續期重複跳出 macOS 鑰匙圈密碼詢問**：`discoverForApp` 與 400/401 救援原本在關閉 Keychain 讀取時仍會讀取 `gemini/antigravity`，導致系統喚醒或 `agy`／`aisw` 更新 Keychain ACL 後反覆彈窗。現在預設關閉 Keychain 讀取時，只要存在檔案型 `aisw`／`jetski` 帳號就完全不呼叫 macOS Keychain；同時為 `NSWorkspace.didWakeNotification` 加入 3 秒可取消去抖（且跳過測試模式註冊），避免喚醒瞬間搶跑重整。
- **Gemini 用量讀不到**：2026-10-17 起 `daily-cloudcode-pa` 的 `retrieveUserQuotaSummary` 依 User-Agent 過濾群組。舊的 `antigravity/windows/amd64` 只回 Claude/GPT，Gemini Models 整組消失（回應仍是 200，所以不會退回 models）。改送 `antigravity/cli/…`（與 `agy` 1.4.0 相同的 cli subclient）後，Gemini 週 / 5 小時與獨立的 Gemini 4 Argon 週額度都會回來。Argon 顯示名含 “Gemini”，解析時先認成自己的池，避免被併進 Gemini 週額度。
- **Gemini 數字與官方不符**：改打 `daily-cloudcode-pa.googleapis.com`（官方 UI 與 `agy` CLI 用的 channel）。舊的 stable host 回的 Gemini 池與官方不一致（週 62% vs 86%、5h 100% vs 78%，reset 也不同窗），3p 池兩邊則一致。用 proxy 追 `agy` 的連線目標確認。
- **Gemini 週額度消失**：API 其實正常回傳 4 個桶，是 `enabledBuckets` 存著 fallback 時代的舊子集（只有兩個 5h），0.2.8 新增週額度後因部分重疊仍沿用舊子集，週額度被過濾掉。Prefs 現在記住各家「看過的桶」，沒看過的新桶走 `defaultOn` 自動顯示，親手關掉的維持關閉；fallback（桶不全）時開關也不再丟掉沒看到的桶的選擇。升級後下次刷新自動恢復顯示，無需手動重勾。
- **Gemini 標籤被截斷**：用量列標籤欄從 74pt 放寬到 110pt（`Claude/GPT · 5 小時` 需約 106pt），並加上 tooltip。

### Security
- **0600 原子憑證寫入、跨行程續期 CAS 防競態與 Sparkle 由內而外簽章**：新增 `AtomicSecureFile`（`0700` 私有目錄、`0600` 原子寫入、保留符號連結並阻擋 symlink loop、啟動時自動收斂既有憑證與備份權限）；Claude、Codex 與 Grok 續期導入 `KeyedAsyncMutex` 單飛去重、續期前強制磁碟重讀與完整帳號聲明核驗（含 `access_token` 內 `chatgpt_account_id` 衝突與登出缺檔阻擋，無法確認帳號時絕不送出續期請求）、400/401 同帳號救援，以及基於一致性快照＋`renamex_np(..., RENAME_SWAP)` 置換後舊檔核驗回滾之兩輪 CAS 寫回（消除版本檢查、序列化、備份至最終替換間的跨行程競態）；`package.sh` 改用 Sparkle 2 標準由內而外（Inside-Out）簽章並強制通過 `codesign --verify --deep --strict`。

## [0.2.8] - 2026-07-25

### Changed
- **Gemini / Antigravity**：改打官方 `retrieveUserQuotaSummary`，與 Model Quota UI 一致——**Gemini Models** / **Claude and GPT models**，各有 **Weekly** + **Five Hour**（顯示為 `Gemini · 週/5 小時`、`Claude/GPT · 週/5 小時`）。summary 失敗才退回 `fetchAvailableModels` 歸兩池。
- 偏好設定：若已存的 bucket key 與目前 API 桶完全不重疊（schema 變更），回退 `defaultOn`，避免仍列出舊的 per-model 細項。

## [0.2.7] - 2026-07-15

### Fixed
- **Grok billing**: tolerate null `creditUsagePercent` / `productUsage`, products missing `usagePercent` (treat as 0), and fall back to money-format billing so the row does not stay in API-changed error state

## [0.2.6] - 2026-07-13

### Added
- **Codex manual reset credits** next to plan badge (count + soonest expiry via `/wham/rate-limit-reset-credits`)

### Changed
- Codex plan `team` displays as **Business**
- Gemini / Claude credentials cache prefers Application Support files so routine refresh no longer hits Keychain (fewer password prompts)

## [0.2.5] - 2026-07-13

### Fixed
- **Codex window labels** — no longer hardcode primary as「5 小時」/ secondary as「週」. Labels follow API `limit_window_seconds` (e.g. when OpenAI drops the 5h window and only a weekly limit remains). Null windows skipped; int `used_percent` supported.
- **Release CI: Sparkle build number** — `release.yml` used `github.run_number` (would have produced build ~4, lower than the shipped build 21, so Sparkle would never offer the update). Now uses `git rev-list --count HEAD` with `fetch-depth: 0`, matching local `package.sh`.
- **Release CI: unsigned appcast guard** — tagging without `SPARKLE_PRIVATE_KEY` used to silently publish (and commit to `main`) an appcast without `edSignature`, which existing installs would reject. CI now hard-fails instead (`REQUIRE_ED_SIGNATURE=1` in `generate-appcast.sh`).

### Added
- README screenshots (menu bar popover + Preferences).

### Changed
- README screenshots refreshed from 0.2.4 (21) UI (was 0.2.3 in Preferences).
- `release.yml` supports `workflow_dispatch` dry runs: builds DMG + signed appcast and uploads them as an artifact without publishing a Release or touching `main`.
- Moved root-level `spike_*.py` dev scripts into `scripts/`.

## [0.2.4] - 2026-07-11

### Added
- **Sparkle 2** auto-update (`AppUpdater`, Preferences → Check for Updates)
- First **appcast** entry for in-app updates
- `docs/DISTRIBUTION.md` + `release.yml` draft for notarization / signed appcasts

### Notes
- Update feed: `appcast/appcast.xml` on `main`
- Notarization still optional (self-signed until Developer ID secrets are set)

## [0.2.3] - 2026-07-11

### Added
- Grok product category **Other** (`Other` / `GrokOther` → bucket `other`, default hidden)
- MIT `LICENSE`
- CI injection of `GEMINI_CLIENT_ID` / `GEMINI_CLIENT_SECRET` for release DMGs (values stay in Actions secrets)
- Diagnostic scripts: `scripts/probe_gemini_auth.py`, `scripts/probe_grok_billing.py`

### Fixed
- Localization build break (missing `}` in `AppLanguage.nativeName`)
- Gemini: fall back to non-expired Antigravity access token when OAuth refresh fails
- Grok/Other parser self-tests

## [0.2.2] - 2026-07-11

### Added
- Grok SuperGrok weekly usage (Chat / Build / Imagine)
- Popover layout self-tests in CI (`--self-test`)

### Fixed
- Popover header clipping and height when hiding buckets

## [0.2.1] - 2026-07-11

### Fixed
- Early layout regressions around popover content size

## [0.2.0] - 2026-07-02

### Added
- Claude scoped weekly limits
- Release DMG automation on version tags
