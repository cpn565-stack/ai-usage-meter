# ai-usage-meter 優化改善建議書

- **檢視日期**：2026-11-25
- **目標專案**：`ai-usage-meter`（Bundle ID：`com.mike.usagemeter`，最新標籤：`v0.2.8` + `[Unreleased]`）
- **配套規格書**：`OPTIMIZATION_SPEC_20261125.md`

---

## 1. 專案定位與現況盤點

### 1.1 技術棧與核心架構
- **定位**：macOS 13+（arm64）常駐選單列（Menu Bar）AI 訂閱額度監控工具，整合 **Claude**、**Codex（ChatGPT 支援多 `CODEX_HOME`）**、**Gemini（Antigravity Keychain 與 `aisw` 多 Profile）**、**Grok（SuperGrok CLI）**、**Grok Bot（本機快取唯讀）** 五大來源的 5 小時與週配額視窗。
- **技術棧**：Swift 5.9（SwiftPM executable target）、原生 AppKit（`NSStatusItem` + `NSPopover` + `NSStackView`）、Combine、CommonCrypto（Electron `safeStorage` v10 AES-128-CBC 加解密）、Security（Keychain）、ServiceManagement（`SMAppService` 登入啟動）、UserNotifications、Sparkle 2.6+（EdDSA 自動更新）。
- **核心入口與模組分工**：
  - 啟動與 CLI：`Sources/UsageMeter/main.swift`（支援 `--self-test`、`--diagnose`、`--once`、`--refresh-claude` 與預設 AppKit GUI 模式）、`Sources/UsageMeter/App.swift`（`AppDelegate`）。
  - 狀態與偏好：`Sources/UsageMeter/UsageStore.swift`（排程、喚醒重抓、429 退避、多帳號結果聚合）、`Sources/UsageMeter/Prefs.swift`（`UserDefaults` 持久化與新舊 bucket 遷移）。
  - 供應商存取：`ClaudeProvider.swift`、`CodexProvider.swift`、`GeminiProvider.swift`、`GrokProvider.swift`、`GrokBotProvider.swift`，搭配 `AppSupportCache.swift`、`FileBackups.swift`、`Crypto.swift`、`Keychain.swift`、`Net.swift`。
  - 介面與測試：`MenuView.swift`、`SettingsView.swift`、`Localization.swift`、`ParserSelfTests.swift`、`PanelLayoutSelfTests.swift`。
  - 打包與發版：`package.sh`、`make-dmg.sh`、`setup-signing.sh`、`scripts/generate-appcast.sh`、`scripts/notarize.sh`、`scripts/verify.sh`、`.github/workflows/{build,release}.yml`。

### 1.2 已核對之既有文件與工作區脈絡
已完整核對 `README.md`、`CHANGELOG.md`、`docs/DISTRIBUTION.md` 與近期 Git 紀錄（`v0.2.4`～`c514b03`），確認以下既有設計取捨（**不重複列為問題**）：
1. **原生 AppKit 取代 SwiftUI**：為降低常駐記憶體並解決 Popover 高度縮放與裁切問題而刻意採用，並設有 `PanelLayoutSelfTests.swift` 幾何探測保護。
2. **Application Support 檔案快取取代頻繁讀 Keychain**：`0.2.6` 起將 `Claude Safe Storage` 金鑰副本與 Gemini OAuth 快取改存 `~/Library/Application Support/UsageMeter/`，避免重裝或 ad-hoc 簽章變更時反覆彈出系統密碼框。
3. **Gemini 多帳號不回寫外部檔案、Grok Bot 純離線讀取**：`[Unreleased]` 已明確設計 Gemini 續期僅寫自家快取（不動 `aisw` 或共用 Keychain），Grok Bot 僅讀 `weekly-usage.cache` 明文 blob（不解密 `Grok Bot Safe Storage`、不連網）。
4. **目前工作區狀態留存兩處異動**：
   - `M Sources/UsageMeter/Prefs.swift`（第 178-179 行未提交修改，處理全部取消勾選時的空陣列行為）。
   - `?? appcast/_staging/`（`scripts/generate-appcast.sh` 執行後殘留之未追蹤目錄與舊版 DMG／XML）。

---

## 2. 優化改善項目總覽表

| 編號 | 優先級 | 類別 | 問題摘要 | 證據位置（`檔案:行號`） | 預估規模 |
| :--- | :---: | :--- | :--- | :--- | :---: |
| `OPT-01` | **P0** | 資安與憑證權限 | OAuth 續期原子寫回漏設 `0o600`，導致 `~/.codex/auth.json` 等明文憑證降級為 `0o644` 全域可讀；快取與備份目錄未鎖 `0o700` | `Sources/UsageMeter/CodexProvider.swift:74-77`<br>`Sources/UsageMeter/ClaudeProvider.swift:109-112`<br>`Sources/UsageMeter/AppSupportCache.swift:9-11,24-29`<br>`Sources/UsageMeter/FileBackups.swift:9-16` | **S** |
| `OPT-02` | **P0** | CI/CD 發版防線 | `release.yml` 於 `v*` tag 發版時未跑 `--self-test` 即發布 DMG 並更新 `main` 的 `appcast.xml`；`build.yml` 賦予過高 `contents: write` 權限 | `.github/workflows/release.yml:22-26,94-101,154-188`<br>`.github/workflows/build.yml:8-11`<br>`README.md:63` | **S** |
| `OPT-03` | **P0** | 簽章與公證機制 | `package.sh` 對 Sparkle 2 使用 `--deep` 抹除內嵌元件設定，且簽章失敗 `\|\|` fallback 靜默拔除 `runtime` 與 `timestamp` 必致公證失敗；`notarize.sh` 重複建置兩次 | `package.sh:91-99`<br>`scripts/notarize.sh:29-36`<br>`make-dmg.sh:20` | **M** |
| `OPT-04` | **P1** | 憑證同步與併發 | 續期寫回存在 TOCTOU 競態（易覆蓋官方 App 新設定或與官方端搶輪替 Token）；`cachedCreds` / `cachedKey` 靜態變數無鎖讀寫存在 Data Race | `Sources/UsageMeter/ClaudeProvider.swift:19,47-51,83-112,126-138`<br>`Sources/UsageMeter/CodexProvider.swift:54-78,271-285`<br>`Sources/UsageMeter/GrokProvider.swift:90-128,150-161`<br>`Sources/UsageMeter/GeminiProvider.swift:33-38,403-444` | **M** |
| `OPT-05` | **P1** | 自動更新腳本 | `generate-appcast.sh` 殘留未追蹤 `appcast/_staging/`、主路徑提前 `exit 0` 繞過 `REQUIRE_ED_SIGNATURE=1` 檢查、遺失更新說明，且備援 XML 漏標 `arm64` 限制 | `scripts/generate-appcast.sh:30-31,41-58,95-128`<br>`appcast/appcast.xml:5-13`<br>`.gitignore:1-21` | **S** |
| `OPT-06` | **P1** | 刷新韌性與效能 | `UsageStore.refreshAll` 串行阻塞（單家逾時退回最長卡 75 秒）、睡眠喚醒 0 秒搶跑造成假性斷網紅字，且多帳號失敗時清空既有進度條 | `Sources/UsageMeter/UsageStore.swift:47-51,99-111,186-196,249-259`<br>`Sources/UsageMeter/GrokProvider.swift:157-178`<br>`Sources/UsageMeter/GeminiProvider.swift:547-565` | **M** |
| `OPT-07` | **P1** | 偏好設定狀態機 | `Prefs.effectiveEnabled` 於 UI 渲染期間寫入 `@Published` 引發重入重建、`toggle` 漏接多帳號舊設定鍵，且未提交修改缺回歸測試 | `Sources/UsageMeter/Prefs.swift:48-64,167-205`<br>`Sources/UsageMeter/MenuView.swift:231`<br>`Sources/UsageMeter/SettingsView.swift:128,158` | **S** |
| `OPT-08` | **P2** | 介面與執行穩定 | 偏好設定關閉後仍隨輪詢重建視圖並同步掃描磁碟、`MenuRowView` 拖出列外放開誤觸結束、`MaintenanceNotifier` 於無 `.app` CLI 模式可能崩潰 | `Sources/UsageMeter/SettingsView.swift:26-28,57-106`<br>`Sources/UsageMeter/MenuView.swift:248,497`<br>`Sources/UsageMeter/MaintenanceNotifier.swift:25-36` | **S** |
| `OPT-09` | **P2** | 語系在地化 | Codex 重置額度徽章在抓取階段寫死 `.system` 語系而無法隨設定切換；`ProviderError` 與通知文案硬編碼正體中文 | `Sources/UsageMeter/CodexProvider.swift:301,357,413-422`<br>`Sources/UsageMeter/Models.swift:135-145`<br>`Sources/UsageMeter/GrokBotProvider.swift:13` | **S** |
| `OPT-10` | **P2** | 腳本與目錄衛生 | `scripts/*.py` 殘留已失效 404 端點、被擋 User-Agent、硬編碼個人路徑與無備份覆寫邏輯；根目錄混放多個歷史 `.dmg` 產物 | `scripts/spike_usage.py:68`<br>`scripts/spike_claude_refresh.py:6,27,80-83`<br>`scripts/probe_gemini_auth.py:63,107,147`<br>`scripts/probe_grok_billing.py:27,89` | **S** |

---

## 3. 逐項深度診斷與建議

### `OPT-01` [P0] OAuth 憑證原子寫回與快取目錄未鎖定 POSIX 權限（`0o600` / `0o700`）

- **【事實與程式碼證據】**
  1. `Sources/UsageMeter/CodexProvider.swift:74-77`：續期寫回 `~/.codex/auth.json` 時執行 `try data.write(to: URL(fileURLWithPath: path), options: .atomic)` 後直接返回，未設定 `0o600` 權限（反觀 `Sources/UsageMeter/GrokProvider.swift:125-127` 與測試輔助函式 `Sources/UsageMeter/ParserSelfTests.swift:234-235` 皆有明確設定 `0o600`）。
  2. `Sources/UsageMeter/ClaudeProvider.swift:109-112`：以 `.atomic` 覆寫 `~/Library/Application Support/Claude/config.json` 時，同樣未保留原檔 POSIX 權限或收緊為 `0o600`。
  3. `Sources/UsageMeter/AppSupportCache.swift:9-11, 24-29` 與 `Sources/UsageMeter/FileBackups.swift:9-16`：建立 `~/Library/Application Support/UsageMeter`（存放明文 `claude-safe-storage.key`、`gemini-creds.json` 及含使用者 Email slug 的 `gemini-acct-<slug>.json`，見 `GeminiProvider.swift:244-249`）與 `.UsageMeterBackups` 目錄時未傳入 `[.posixPermissions: 0o700]`；且 `writeData` 先以 `.atomic` 落地後才呼叫 `setAttributes([.posixPermissions: 0o600])`。
- **【風險與影響】**
  - macOS `Data.write(options: .atomic)` 會以 `0666 & ~umask`（預設 `0o644`）建立暫存檔再 `rename` 覆蓋目標檔。一旦 UsageMeter 觸發一次 Codex 續期，原本 Codex CLI 建立為 `0o600` 的 `~/.codex/auth.json`（內含明文 `access_token`、`refresh_token`、`id_token`）即永久降級為 `-rw-r--r--`。
  - 【待環境確認：若執行於多人共用 Mac，或本機裝有其他未沙盒化第三方工具】本機其他帳號或一般權限程序可直接讀取明文 OAuth Refresh Token，並可列舉 `0o755` 的 `UsageMeter` 快取目錄得知所有 Antigravity 帳號 Email。
- **【具體改善方向】**
  1. 抽出共用安全寫檔輔助函式（例如 `AtomicSecureFile.write`），在確保父目錄權限（自建快取與備份目錄強制 `0o700`）後，對憑證檔在寫入暫存檔或覆寫完成時保留原檔權限（若為憑證檔則強制 `0o600`）。
  2. `AppSupportCache.directory` 與 `FileBackups.backupBeforeWrite` 在建立與存取目錄時一律補齊 `0o700` 權限收斂。

---

### `OPT-02` [P0] Tag 發版流程（`release.yml`）未執行 `--self-test` 且 `build.yml` 權限過寬

- **【事實與程式碼證據】**
  1. `.github/workflows/release.yml:22-26, 94-101, 154-188`：當推送 `v*` tag 時，`release.yml` 直接執行 `./make-dmg.sh` → `./package.sh`（僅做 `swift build -c release`），全程未執行 `swift run UsageMeter --self-test` 或 `./scripts/verify.sh`，與 `README.md:63` 文件宣稱不一致。
  2. `.github/workflows/build.yml:4-11`：雖同樣在 `tags: ["v*"]` 觸發並執行 `--self-test`，但與 `release.yml` 為平行獨立 Workflow，互不阻斷；且 `build.yml` 宣告了 `permissions: contents: write`（含 `pull_request` 觸發情境），卻無任何寫入動作。
- **【風險與影響】**
  - 若維護者誤將未通過 `--self-test` 的提交打上 `v*` tag，`release.yml` 會在測試失敗的情況下照常產出 DMG、建立 GitHub Release，並把簽妥的 `appcast/appcast.xml` 直接推回 `main`，透過 Sparkle 自動更新推播給全體既有裝機用戶。
  - `build.yml` 的 `contents: write` 擴大了 CI Token 的潛在攻擊面。
- **【具體改善方向】**
  1. 在 `.github/workflows/release.yml` 的 `Package DMG` 步驟前加入 `swift run -c release UsageMeter --self-test` 硬性檢查；並在 `Commit appcast to main` 前改用 `git pull --rebase origin main` 重試機制，避免公證等待期間 `main` 有新提交導致 push 失敗。
  2. 將 `.github/workflows/build.yml` 的 `permissions` 降為 `contents: read`，並移除 `build.yml` 重複的 `tags: ["v*"]` 觸發（由 `release.yml` 單一負責 tag 驗證與發版）。

---

### `OPT-03` [P0] Sparkle 2 簽章使用 `--deep` 與靜默降級 fallback，阻斷未來 Apple Notarization

- **【事實與程式碼證據】**
  1. `package.sh:91-99`：設定 `CODESIGN_ARGS=(--force --deep --options runtime --timestamp --sign "$APPLE_CODESIGN_IDENTITY")`，並執行：
     `codesign "${CODESIGN_ARGS[@]}" "$APP/Contents/Frameworks/Sparkle.framework" || codesign --force --deep --sign "$APPLE_CODESIGN_IDENTITY" "$APP/Contents/Frameworks/Sparkle.framework"`。
  2. 核對專案內 `UsageMeter.app/Contents/Frameworks/Sparkle.framework/Versions/B/`，內含 `XPCServices/Downloader.xpc`、`XPCServices/Installer.xpc`、`Autoupdate`、`Updater.app`。比對原始 SwiftPM 產物與重簽後產物的 `codesign -d --entitlements`，原始 `Autoupdate` 的 `com.apple.application-identifier` 已被 `--deep` 清空；若設定 `ENTITLEMENTS_FILE`，`--deep` 更會把主 App entitlements 污染至所有 Sparkle XPC 服務。
  3. `scripts/notarize.sh:12-36`：腳本接受 `<UsageMeter-x.y.z.dmg>` 參數檢查存在後忽略該檔案，於第 30 行呼叫 `./package.sh`，第 35 行再呼叫 `./make-dmg.sh`（其第 20 行再次呼叫 `./package.sh`），重複完整編譯與簽章兩次。
- **【風險與影響】**
  - 【待環境確認：當專案依 `docs/DISTRIBUTION.md` 導入 Apple Developer ID 與 `notarytool` 公證時】`package.sh:97-98` 的 `||` fallback 一旦因網路抖動連不上 Apple Timestamp Server 而觸發，會靜默產出欠缺 `--options runtime` 與 `--timestamp` 的 framework，導致後續公證 100% 遭到 Apple 拒絕且難以從建置日誌定位原因；錯誤的 `--deep` entitlements 亦可能導致 Sparkle 背景安裝更新器啟動失敗。
- **【具體改善方向】**
  1. 移除 `package.sh` 中的 `--deep` 與危險的 `||` 降級簽章，改依 Sparkle 2 官方規範由內而外逐一簽章：`Installer.xpc` → `Downloader.xpc` → `Versions/B/Autoupdate` → `Versions/B/Updater.app` → `Sparkle.framework` → `UsageMeter.app`（`--entitlements` 僅套用於最外層 `UsageMeter.app`；內層元件保留 `--preserve-metadata=entitlements` 或不帶宿主 entitlements）。
  2. 修正 `make-dmg.sh` 支援 `SKIP_PACKAGE=1`（或僅在未預先建置時呼叫 `package.sh`），並讓 `scripts/notarize.sh` 對打包完成的 `.dmg` 補上 Developer ID 外層簽章後送交公證，消除雙重編譯。

---

### `OPT-04` [P1] 憑證續期寫回存在 TOCTOU 競態，且靜態記憶體快取缺少執行緒同步

- **【事實與程式碼證據】**
  1. `Sources/UsageMeter/ClaudeProvider.swift:47-51, 83-112, 126-138`：`fetch()` 開頭將整份 `Claude/config.json` 讀入 `store.cfg`；若隨後續期或遇 401 重試，`refreshAndPersist` 會在網路往返完成後直接把舊 `s.cfg` 寫回 `config.json`，既未在續期前重讀磁碟確認 `Claude.app` 是否已先行輪替單次有效的 `refreshToken`，也未在寫檔前重讀最新 `config.json` 合併非 token 欄位。
  2. `Sources/UsageMeter/CodexProvider.swift:54-78, 271-285` 與 `Sources/UsageMeter/GrokProvider.swift:90-128, 150-161`：同樣在續期前未重讀 `auth.json` 比對磁碟上是否已有更新的 `access_token`，在睡眠喚醒瞬間易與官方客戶端同時發起 Refresh Token 輪替。
  3. `Sources/UsageMeter/GeminiProvider.swift:33-38, 403-444` 與 `Sources/UsageMeter/ClaudeProvider.swift:19, 31-43, 61`：`GeminiProvider` 雖用 `memLock` 保護多帳號 `accountCreds` 與 `projectIDs`，但單帳號 `cachedCreds` 與 `ClaudeProvider.cachedKey` 在 `nonisolated` 非同步函式中無鎖讀寫。
- **【風險與影響】**
  - 當 Claude Desktop 與 UsageMeter 同時運作時，UsageMeter 續期寫回可能覆蓋使用者剛在 Claude Desktop 變更的 MCP 設定或視窗狀態，或因搶用已輪替的 `refreshToken` 造成其中一方被登出（400/401）。
  - 無鎖靜態變數在並行刷新或開啟 Swift 6 嚴格併發檢查時存在記憶體競態風險。
- **【具體改善方向】**
  1. 在 `ClaudeProvider`、`CodexProvider`、`GrokProvider` 進入網路續期前，先重讀磁碟憑證檔：若磁碟上的 `access_token`／`expiresAt` 已比記憶體快照新且未過期，直接採用新 token 不再重複呼叫 OAuth token 端點。
  2. 續期成功準備寫回檔案前，重新讀取磁碟最新 JSON 根物件，僅覆寫對應的 `cacheKey` / `tokens` / `scopeKey` 欄位後再原子寫入。
  3. 將 `GeminiProvider.cachedCreds` 納入既有 `memLock` 保護，並為 `ClaudeProvider.cachedKey` 補上 `NSLock` 同步。

---

### `OPT-05` [P1] `scripts/generate-appcast.sh` 暫存污染、簽章檢查繞過與主／備格式不一致

- **【事實與程式碼證據】**
  1. `scripts/generate-appcast.sh:41-58` 與 `.gitignore:1-21`：腳本建立 `appcast/_staging` 並複製 DMG，於第 57 行 `exit 0` 直接結束而未刪除 `STAGE`，`.gitignore` 亦未忽略 `appcast/_staging/`，導致工作區殘留未追蹤檔案。
  2. `scripts/generate-appcast.sh:47-58` vs `122-128`：主路徑產出 `appcast.xml` 後於第 57 行提前 `exit 0`，跳過檔尾的 `REQUIRE_ED_SIGNATURE=1` 驗證。
  3. `scripts/generate-appcast.sh:30-31, 47-58, 95-119` 與 `appcast/appcast.xml:5-13`：主路徑未使用 `NOTES_HTML` 或 `--full-release-notes-url`，導致正式 `appcast.xml` 無更新說明連結；而手寫 fallback（第 95-119 行）缺少 `<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>`。
- **【風險與影響】**
  - 本機發版容易誤將 `appcast/_staging/` 加入版控；使用者在 Sparkle 更新視窗看不到任何版本變更摘要；萬一 CI 退回手寫 appcast，Intel Mac 可能收到無法執行的 arm64 更新。
- **【具體改善方向】**
  1. 改用 `mktemp -d` 搭配 `trap 'rm -rf "$STAGE"' EXIT` 管理暫存目錄，並將 `appcast/_staging/` 加入 `.gitignore`。
  2. 主路徑傳入 `--full-release-notes-url "https://github.com/cpn565-stack/ai-usage-meter/releases/tag/v${VERSION}"`，並在寫出 `$OUT` 後統一執行檔尾的 `edSignature`、`BUILD_NUMBER` 與 `hardwareRequirements` 驗證（不再提前 `exit 0`）。
  3. 在手寫 fallback XML 補齊 `<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>`。

---

### `OPT-06` [P1] `UsageStore` 串行抓取阻塞、睡眠喚醒零延遲失敗與多帳號錯誤清空進度條

- **【事實與程式碼證據】**
  1. `Sources/UsageMeter/UsageStore.swift:99-111`：`refreshAll()` 以 `for p in ProviderID.allCases { await refresh(p) }` 逐家串行等待；搭配 `Net.swift:30` 的 25 秒逾時，若 Gemini 走三段呼叫（`GeminiProvider.swift:547-565`）或 Grok 走三次連續呼叫（`GrokProvider.swift:157-178`），單輪刷新最長可卡住 75 秒以上，連純本機檔案讀取的 `GrokBot` 都無法先顯示。
  2. `Sources/UsageMeter/UsageStore.swift:186-196, 249-259`：多帳號 `refreshCodex` 與 `refreshGemini` 在捕捉錯誤時建立 `buckets: []` 的 `failed(...)` 物件覆寫 `results[slot]`，與單帳號 `refreshSingleSlot`（第 138-145 行保留舊 `results[slot]` 進度條）行為不一致。
  3. `Sources/UsageMeter/UsageStore.swift:47-51`：`NSWorkspace.didWakeNotification` 觸發時以 0 秒延遲直接呼叫 `refreshAll()`，且未保存 observer token。
- **【風險與影響】**
  - 任一家 API 變慢即拖慢整體面板更新並鎖死重新整理按鈕。
  - 筆電開蓋喚醒瞬間 Wi-Fi 尚未連線，立即發起請求會讓所有啟用來源同時失敗，且多帳號 Codex／Gemini 原本正常的進度條與選單列百分比會被洗空為錯誤狀態，直到 10／30 分鐘後才恢復。
- **【具體改善方向】**
  1. 將 `UsageStore.refreshAll()` 改為 `withTaskGroup` 並行觸發各啟用 `ProviderID`（各家憑證完全獨立，互不衝突）。
  2. 修正 `refreshCodex` 與 `refreshGemini` 的失敗路徑：傳入 `results[slot] ?? placeholder` 保留既有 `buckets`、僅更新 `error` 與 `updatedAt`。
  3. 為 `didWakeNotification` 加入約 3 秒去抖動延遲（`Task.sleep` 可取消），若首輪因網路未就緒全部失敗則排入一次短延遲（如 10 秒）補抓；同時保存 observer 並於 `deinit` 移除（`skipInitialRefresh: true` 測試模式不註冊系統計時器與喚醒監聽）。

---

### `OPT-07` [P1] `Prefs` 於讀取期間變動 `@Published` 觸發重入、多帳號設定遷移缺口與未提交修改

- **【事實與程式碼證據】**
  1. `Sources/UsageMeter/Prefs.swift:48-64, 167-194`：`effectiveEnabled(_:buckets:)` 在 `MenuView.rebuild()`（`MenuView.swift:231`）、`SettingsView.rebuild()`（`SettingsView.swift:128, 158`）與 `UsageStore.menuBarText` 計算時被呼叫，卻在內部直接修改 `@Published` 的 `seenBuckets` 與 `enabled`，觸發 `objectWillChange` 與 `UserDefaults` 同步寫入。
  2. `Sources/UsageMeter/Prefs.swift:200-205`：`toggle(_:_:on:buckets:)` 使用 `Set(enabled[provider] ?? [])`，未讀取 `enabled[legacyPrefsKey(provider)]`，導致多帳號 slot 在 fallback 桶不全時第一次切換開關會遺失舊單帳號層級存下的週額度設定。
  3. `Sources/UsageMeter/Prefs.swift:178-179`：目前工作區有未提交變更 `if saved.isEmpty { return [] }`，尚未在 `PanelLayoutSelfTests.swift` 補上「全部取消勾選後重整仍維持全關，且有從未見過的新預設桶時之預期行為」回歸測試。
- **【風險與影響】**
  - 在 UI 繪製期間發布狀態變更會導致多餘的二次 `rebuild()` 與選單列標題重算，增加主執行緒負擔並易引發難以追蹤的狀態抖動。
- **【具體改善方向】**
  1. 將「新桶發現與舊 schema 遷移（更新 `seenBuckets` / `enabled`）」移至 `UsageStore` 收到新 `ProviderUsage` 時呼叫一次（如 `Prefs.shared.reconcileBuckets(slotID:buckets:)`），讓 `effectiveEnabled` 與 `isOn` 成為純函式（零副作用、不寫 `@Published`）。
  2. 在 `toggle` 補上 `enabled[provider] ?? enabled[legacyPrefsKey(provider)] ?? []` 回退，並為 `saved.isEmpty` 補齊單元測試。

---

### `OPT-08` [P2] 偏好設定背景無效重建與同步磁碟掃描、選單誤觸結束與 CLI 通知崩潰防護

- **【事實與程式碼證據】**
  1. `Sources/UsageMeter/SettingsView.swift:26-28, 57-106` 與 `Sources/UsageMeter/App.swift:102`：偏好設定開啟一次後即常駐；即便視窗已關閉，每次背景輪詢更新 `store.$results` 仍會在主執行緒重建整棵設定視圖樹，並執行 `CodexProvider.discover()`（第 81 行）與 `GeminiProvider.discover()`（第 94 行）同步讀檔。
  2. `Sources/UsageMeter/MenuView.swift:248, 497`：`MenuRowView.mouseUp` 未判斷 `bounds.contains(convert(event.locationInWindow, from: nil))` 即執行 `onClick()`，在「結束」列按住滑鼠拖出視窗外放開仍會觸發 `NSApp.terminate(nil)`。
  3. `Sources/UsageMeter/MaintenanceNotifier.swift:25-36`：未檢查目前行程是否位於 `.app` bundle 即呼叫 `UNUserNotificationCenter.current()`，且通知 `identifier` 帶入秒級時間戳導致重複通知無法合併覆蓋。
- **【風險與影響】**
  - 常駐背景執行時每輪輪詢產生不必要的主執行緒磁碟 I/O 與 AppKit 物件配置；使用者滑鼠拖離「結束」列仍誤關程式；開發階段直接執行 `swift run UsageMeter` 若遇 API 變更錯誤會因缺少 bundle proxy 而崩潰。
- **【具體改善方向】**
  1. `SettingsWindowController` 於 `window?.isVisible != true` 時僅標記 `needsRebuild = true`，待 `showWindow`／`windowDidBecomeKey` 時再重建，並直接讀取 `store.codexDiscovery.accounts` 與 `store.geminiDiscovery.accounts`。
  2. `MenuRowView.mouseUp` 補上座標範圍檢查。
  3. `MaintenanceNotifier` 加上 `Bundle.main.bundleURL.pathExtension == "app"` 守衛，並將通知 ID 改為固定 `"ai-usage-meter.\(provider.rawValue).maintenance"` 以合併同來源通知。

---

### `OPT-09` [P2] Codex 重置額度徽章忽略應用程式語言設定，且錯誤訊息未納入多語系表

- **【事實與程式碼證據】**
  1. `Sources/UsageMeter/CodexProvider.swift:301, 357, 413-422`：`formatResetAccessory(count:earliest:lang:)` 預設 `lang: AppLanguage = .system`，而在 `fetch` 與 `parseUsageResponse` 呼叫時皆未傳入使用者設定語系，直接把格式化後的字串存入 `ProviderUsage.planAccessory`。
  2. `Sources/UsageMeter/Models.swift:135-145`、`Sources/UsageMeter/GrokBotProvider.swift:13`、`Sources/UsageMeter/MaintenanceNotifier.swift:21-22`：錯誤提示與系統通知文案皆硬編碼正體中文。
- **【風險與影響】**
  - 當使用者在偏好設定切換「繁體中文／日本語／English」時，Codex 的重置次數徽章不會跟隨切換（永遠固定為系統語系）；日文與英文介面在憑證過期或限流時會出現中文錯誤訊息。
- **【具體改善方向】**
  1. 在 `ProviderUsage`（或結構化欄位 `resetCredits: CodexProvider.ResetCreditsInfo?`）保存原始次數與到期 `Date?`，改於 `MenuView` 與 `main.swift --once` 渲染時依當前 `Prefs.shared.language` 即時呼叫 `formatResetAccessory`。
  2. 將 `ProviderError` 常用錯誤字串與 `GrokBotProvider.missingCacheHint` 納入 `Localization.swift` 的 `Loc.table`。

---

### `OPT-10` [P2] 診斷／實驗腳本過期且具覆寫風險，以及根目錄建置產物清理

- **【事實與程式碼證據】**
  1. `scripts/spike_usage.py:68`：硬編碼個人家目錄路徑 `/Users/<REDACTED>/Library/Application Support/Claude/config.json`，且僅讀取舊版 `oauth:tokenCache`。
  2. `scripts/spike_claude_refresh.py:6, 27, 80-83`：連向已停用回 404 的 `console.anthropic.com/v1/oauth/token`，且直接覆寫舊鍵 `oauth:tokenCache`。
  3. `scripts/probe_gemini_auth.py:63, 107, 114, 147`：使用已被官方過濾掉 Gemini Models 的舊 User-Agent `antigravity/windows/amd64`、舊 host `cloudcode-pa.googleapis.com` 與已淘汰的 Keychain 快取服務名 `com.mike.usagemeter.gemini`。
  4. `scripts/probe_grok_billing.py:27, 89`：未優先選取 OIDC key，且續期時無備份、無 `0o600` 直接覆寫 `~/.grok/auth.json`。
  5. 專案根目錄目前留存 `UsageMeter-0.2.4.dmg`～`0.2.7.dmg` 與 `UsageMeter.dmg` 共 5 個映像檔，而 `package.sh:3` 註解指出工作區可能位於雲端同步目錄。
- **【風險與影響】**
  - 開發者日後排錯若誤跑 `scripts/` 內的舊腳本，不僅會得到錯誤的 API 診斷結果（誤判 Gemini 缺額度或憑證損壞），還可能破壞正式 `Claude/config.json` 或 `~/.grok/auth.json` 檔案權限。
- **【具體改善方向】**
  1. 將一次性歷史實驗腳本 `scripts/spike_*.py` 移至 `scripts/archive/` 並標註唯讀歷史參考（或移除硬編碼路徑）；更新 `probe_gemini_auth.py` 與 `probe_grok_billing.py` 對齊現行 host、User-Agent 與唯讀預設行為（除非加 `--write` 否則不改寫本機憑證，並其實已有 `swift run UsageMeter --diagnose` 可取代大部分需求）。
  2. `make-dmg.sh` 支援預設輸出至已 gitignore 的 `dist/` 目錄（保留參數相容性），避免根目錄堆積多版本 DMG。

---

## 4. 明確排除項目（Out of Scope）與建議執行順序

### 4.1 明確排除項目（拒絕過度設計）
1. **不遷移至 SwiftUI `MenuBarExtra` 或導入大型第三方套件**：現行純 AppKit 實作輕量穩定、無外部框架包袱（僅依賴 Sparkle 2），重寫 UI 架構或引入 Alamofire／SQLite 毫無實質收益。
2. **不拆分背景 Daemon／XPC Service 或建立歷史用量資料庫**：本工具核心價值為「即時速率限制預警」，非 Token 帳務統計（同工作區已有專門統計工具），維持單一 Menu Bar 行程最符合低耗能目標。
3. **不將 `--self-test` 改寫為龐大的 Xcode UI Test 專案**：內建 `--self-test` 可在不依賴 Xcode 專案檔與輔助使用權限的前提下於 1 秒內驗證全部 Parser 與 AppKit 實測排版座標，應直接沿用並擴充測試案例。
4. **不逆向解密 `Grok Bot Safe Storage` 或直連私有 Sand API**：維持讀取本機明文週快取即可滿足需求且零額外授權彈窗風險。

### 4.2 建議分階段執行順序
- **第一階段（立即止血與發版防線 — 約 0.5 天）**：完成 **`OPT-01`**（憑證與快取目錄 `0o600`／`0o700` 鎖定）、**`OPT-02`**（`release.yml` 強制跑 `--self-test` 與 `build.yml` 降權）、**`OPT-05`**（修復 `generate-appcast.sh` 與清理 `appcast/_staging/`）及 **`OPT-03`**（修正 `package.sh` Sparkle 2 內而外簽章與 `notarize.sh` 重複建置）。
- **第二階段（核心穩定度與併發強化 — 約 1 天）**：實作 **`OPT-04`**（續期前重讀比對、寫回前合併最新 JSON、補齊靜態快取鎖）、**`OPT-06`**（`UsageStore` 並行抓取、多帳號錯誤保留進度條、喚醒延遲重抓）與 **`OPT-07`**（`Prefs` 讀寫分離與補齊未提交變更測試）。
- **第三階段（體驗拋光與維護清理 — 約 0.5 天）**：處理 **`OPT-08`**（設定視窗惰性重建、`MenuRowView` 防誤觸、`MaintenanceNotifier` bundle 守衛）、**`OPT-09`**（Codex 徽章動態語系與錯誤訊息本地化）與 **`OPT-10`**（整理 `scripts/` 探測腳本與建置產物目錄）。
