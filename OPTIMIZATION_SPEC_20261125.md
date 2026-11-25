# ai-usage-meter 優化改善技術規格書

- **制定日期**：2026-11-25
- **關聯建議書**：`IMPROVEMENT_PROPOSAL_20261125.md`
- **涵蓋項目**：`OPT-01` ～ `OPT-10`（P0 × 3、P1 × 4、P2 × 3）

---

## 1. 規格範疇與目標

### 1.1 核心目標
1. **資安與憑證完整性（`OPT-01`, `OPT-04`）**：確保所有本機憑證寫回與快取檔案嚴格維持 `0o600`（目錄 `0o700`），消除與官方桌面端／CLI 並行運作時的設定覆蓋與 Refresh Token 搶輪替（TOCTOU）問題，並消除非同步快取的執行緒競態。
2. **發版、簽章與自動更新可靠性（`OPT-02`, `OPT-03`, `OPT-05`）**：確保未通過 `--self-test` 的版本絕無法發布 DMG 或污染 `main` 的 `appcast.xml`；修正 Sparkle 2 巢狀簽章使其符合 Apple Notarization 規範；消除 `appcast/_staging/` 殘留與主／備 appcast 欄位落差。
3. **執行期韌性與介面體驗（`OPT-06`, `OPT-07`, `OPT-08`, `OPT-09`, `OPT-10`）**：實現五家來源並行刷新、睡眠喚醒防抖動、多帳號暫時性錯誤保留最後已知額度、純函式化偏好讀取、修復選單誤觸與多語系缺口，並清理過期腳本。

### 1.2 非目標（Non-goals）
- 不變更現有 `Bundle Identifier`（`com.mike.usagemeter`）、Sparkle EdDSA 公鑰或 `UserDefaults` 既有欄位名稱。
- 不更改各供應商已驗證正常的官方 API 端點（如 Gemini `daily-cloudcode-pa` 與 `antigravity/cli/1.4.0` User-Agent）。
- 不引入任何新的 SwiftPM 第三方套件，亦不將 AppKit 介面改寫為 SwiftUI。

---

## 2. 模組化技術規格

### 2.1 安全檔案寫入與快取權限規格（對應 `OPT-01`）

#### 新增共用工具：`Sources/UsageMeter/SecureFileIO.swift`（或擴充於 `FileBackups.swift`）
```swift
enum SecureFileIO {
    /// 確保目錄存在並強制設定 POSIX 0o700（僅擁有者可進入與列舉）。
    static func ensurePrivateDirectory(at url: URL, fileManager: FileManager = .default) throws

    /// 在相同父目錄建立 0o600 暫存檔寫入資料後，以 replaceItemAt / rename 原子替換目標檔。
    /// - Parameter preservePermissions: 若目標檔已存在且 preservePermissions 為 true，保留原檔權限與 0o600 取嚴格值（`mode & 0o600` 或預設 `0o600`）。
    static func writePrivateData(_ data: Data, to filePath: String, fileManager: FileManager = .default) throws
}
```
- **處理流程**：
  1. `writePrivateData` 在目標檔同目錄以 `open(tmpPath, O_WRONLY | O_CREAT | O_EXCL, 0o600)` 建立唯一暫存檔（避免 `Data.write(options: .atomic)` 先以 `0o644` 落地的時間窗），寫入完整 bytes 並 `fsync` 後呼叫 `rename(tmpPath, filePath)`，失敗時 `unlink(tmpPath)`。
  2. `AppSupportCache.directory` 與 `FileBackups.backupBeforeWrite` 改呼叫 `SecureFileIO.ensurePrivateDirectory(at:)`（對既有 `0o755` 目錄亦主動 `setAttributes([.posixPermissions: 0o700])` 收緊權限）。
  3. `CodexProvider.refreshAndPersist`、`ClaudeProvider.refreshAndPersist`、`GrokProvider.refreshAndPersist` 與 `AppSupportCache.writeData` 統一改用 `SecureFileIO.writePrivateData`。

---

### 2.2 憑證續期 TOCTOU 防護與靜態快取鎖規格（對應 `OPT-04`）

#### A. 執行緒安全鎖
- **`ClaudeProvider.swift`**：新增 `private static let keyLock = NSLock()`，封裝 `readMemoryKey()` / `writeMemoryKey(_:)`，所有對 `cachedKey` 的讀寫一律加鎖。
- **`GeminiProvider.swift`**：將單帳號 `private static var cachedCreds: Creds?` 納入既有 `memLock` 保護（新增 `liveMemoryCreds()` / `setLiveMemoryCreds(_:)`，禁止在鎖外直接存取 `cachedCreds`）。
- **序列化同供應商續期**：新增輕量 `RefreshGate`（`actor` 或依鍵鎖定的 in-flight `Task` 表），確保同一憑證檔（如 `claude`、`codex:<path>`、`grok`）不會被兩個並行呼叫同時發起 OAuth Refresh。

#### B. 續期前重讀（Pre-refresh Re-check）與寫回前合併（Just-in-time Merge）
1. **續期前重讀**：
   - `ClaudeProvider.refreshAndPersist(_ store: Store)`：發送 `POST /v1/oauth/token` 前，重新執行一次 `loadStore()`。若重讀後的 `entry["token"]` 與傳入 `store` 不同，且 `expiresAt` 距離現在 `> 120` 秒，代表 `Claude.app` 剛剛已完成輪替，直接回傳重讀的新 `(token, freshStore)`，**不發送**網路續期請求。
   - `CodexProvider.refreshAndPersist(_ auth: Auth, path: String)`：發送請求前重讀 `loadAuth(path: path)`；若磁碟 `access_token` 已變更且 `jwtExpiry > now + 300s`，直接回傳磁碟新 token。
   - `GrokProvider.refreshAndPersist(_ store: Store)`：發送請求前重讀 `loadStore()`；若磁碟 `accessToken` 已變更且 `expiresAt > now + 120s`，直接回傳磁碟新 `Store`。
2. **寫回前合併**：
   - 網路續期取得新 token 後、寫回磁碟前，重新讀取目標 JSON 檔最新內容為基底字典（若讀取失敗才退回記憶體快照）：
     - `ClaudeProvider`：以最新 `config.json` 的 `cfg` 字典僅更新 `cfg[s.cacheKey] = encB64`（且加密前亦以最新解密出的 `tokenCache` 僅覆寫 `tc[s.ccKey] = entry`），確保不覆蓋 Claude Desktop 於網路等待期間修改的視窗／MCP 設定。
     - `CodexProvider`：以最新 `auth.json` 的 `root` 僅更新 `root["tokens"]` 與 `root["last_refresh"]`。
     - `GrokProvider`：以最新 `~/.grok/auth.json` 的 `root` 僅更新 `root[s.scopeKey] = entry`。

---

### 2.3 CI/CD、Sparkle 2 簽章與 Appcast 管線規格（對應 `OPT-02`, `OPT-03`, `OPT-05`）

#### A. GitHub Actions Workflows
1. **`.github/workflows/build.yml`**：
   - 將 `permissions: contents: write` 改為 `permissions: contents: read`。
   - 移除 `on.push.tags`（避免與 `release.yml` 重複啟動雙倍 macOS runner）。
2. **`.github/workflows/release.yml`**：
   - 於 `Provide Secrets.swift` 後、`Package DMG` 前新增步驟：
     ```yaml
     - name: Build & run self-tests (release)
       run: |
         swift build -c release
         swift run -c release UsageMeter --self-test
     ```
   - `Provide Secrets.swift` 改以環境變數經 Python／`jq` 安全轉義寫入，避免特殊字元破壞 Swift 字串字面值。
   - `Generate appcast` 將私鑰寫入 `"$RUNNER_TEMP/sparkle_ed_private.key"` 並設 `chmod 600`，透過 `SPARKLE_PRIVATE_KEY_FILE="$RUNNER_TEMP/sparkle_ed_private.key"` 傳入腳本，不在工作目錄建立 `secrets/`。
   - `Commit appcast to main` 加入最多 3 次 `git fetch origin main && git rebase origin/main` 重試迴圈，防止公證等待期間 `main` 前進導致 push 失敗。

#### B. Sparkle 2 由內而外簽章規格（`package.sh`、`make-dmg.sh`、`scripts/notarize.sh`）
1. **`package.sh` Developer ID 簽章流程**：
   - 移除 `--deep` 與 `||` 無 timestamp 降級分支（簽章失敗必須直接非 0 退出）。
   - 定義內層簽章參數：`INNER_ARGS=(--force --options runtime --timestamp --sign "$APPLE_CODESIGN_IDENTITY")`
   - 依序簽署 `Sparkle.framework` 內部執行單元（使用 `--preserve-metadata=entitlements` 保留 `Autoupdate` 等原生宣告）：
     1. `"$SPARKLE/Versions/B/XPCServices/Installer.xpc"`（若存在）
     2. `"$SPARKLE/Versions/B/XPCServices/Downloader.xpc"`（若存在）
     3. `"$SPARKLE/Versions/B/Autoupdate"`
     4. `"$SPARKLE/Versions/B/Updater.app"`
     5. `"$SPARKLE"`（`Sparkle.framework` 本體）
   - 最後簽署主程式 `$APP`：`codesign "${INNER_ARGS[@]}" ${ENTITLEMENTS:+--entitlements "$ENTITLEMENTS"} "$APP"`。
   - 簽章完成後立即執行 `codesign --verify --deep --strict "$APP"` 自我檢驗。
2. **`make-dmg.sh` 與 `scripts/notarize.sh`**：
   - `make-dmg.sh`：新增 `if [ "${SKIP_PACKAGE:-0}" != "1" ]; then ./package.sh; fi`；若環境變數 `APPLE_CODESIGN_IDENTITY` 非空，對產出的 `$DMG` 補執行 `codesign --force --timestamp --sign "$APPLE_CODESIGN_IDENTITY" "$DMG"`。
   - `scripts/notarize.sh`：若呼叫端未傳入已簽妥之 DMG 或指定 `--rebuild`，執行一次 `./make-dmg.sh`（內部執行一次 `package.sh`），徹底刪除目前先跑 `./package.sh` 又跑 `./make-dmg.sh` 的重複編譯。

#### C. `scripts/generate-appcast.sh` 與 `.gitignore`
1. `.gitignore` 新增 `appcast/_staging/` 與 `dist/`；清理現有殘留的 `appcast/_staging/`。
2. `scripts/generate-appcast.sh`：
   - 以 `STAGE="$(mktemp -d)"` 搭配 `trap 'rm -rf "$STAGE"' EXIT` 取代固定 `appcast/_staging`。
   - 若 `$OUT` 已存在，先複製一份至 `$STAGE/appcast.xml` 供 `generate_appcast` 保留近期版本項目（預設保留上限由 `generate_appcast` 控制）。
   - 呼叫 `generate_appcast` 時帶入 `--full-release-notes-url "https://github.com/cpn565-stack/ai-usage-meter/releases/tag/v${VERSION}"`。
   - **移除第 57 行的提前 `exit 0`**：無論走 `generate_appcast` 主路徑或手寫 fallback，最後統一執行簽章與欄位校驗：
     - 當 `REQUIRE_ED_SIGNATURE=1` 時，檢查 `$OUT` 必須包含非空 `sparkle:edSignature="..."`，否則 `exit 1`。
     - 手寫 fallback 模板補齊 `<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>` 與 `<sparkle:releaseNotesLink>`。

---

### 2.4 `UsageStore` 並行刷新、錯誤保留與喚醒防抖規格（對應 `OPT-06`）

1. **並行 `refreshAll()`**：
   ```swift
   func refreshAll() async {
       if isRefreshing { return }
       isRefreshing = true
       defer {
           isRefreshing = false
           lastRefresh = Date()
       }
       let providers = ProviderID.allCases
       for p in providers where !Prefs.shared.isProviderEnabled(p) {
           disableProvider(p)
       }
       let enabled = providers.filter { Prefs.shared.isProviderEnabled($0) }
       await withTaskGroup(of: Void.self) { group in
           for p in enabled {
               group.addTask { await self.refresh(p) }
           }
       }
   }
   ```
2. **多帳號失敗時保留最後已知 `buckets`**：
   - 在 `refreshCodex()`（`UsageStore.swift:180-203`）與 `refreshGemini()`（`UsageStore.swift:242-266`）中，TaskGroup 回傳 `(slot: String, result: Result<ProviderUsage, Error>, fallback: ProviderUsage)`：
     - 成功時：`results[slot] = usage`，並呼叫 `Prefs.shared.reconcileBuckets(slotID: slot, buckets: usage.buckets)`。
     - 失敗時：以 `let base = results[slot] ?? fallback`（保留上次成功的 `buckets`、`plan`、`planAccessory`）作為 `existing` 傳入 `applyFailure`（非 `ProviderError` 亦保留 `base.buckets` 並填入 `error`）。
3. **睡眠喚醒防抖與 Observer 生命週期**：
   - `UsageStore` 新增 `private var wakeObserver: NSObjectProtocol?` 與 `private var wakeTask: Task<Void, Never>?`。
   - 僅當 `!skipInitialRefresh` 時啟動排程 `Timer` 與註冊 `didWakeNotification`；`deinit` 內移除 `wakeObserver` 並取消 `timer`／`wakeTask`。
   - 收到 `didWakeNotification` 時取消前一個 `wakeTask`，新建 `Task` 先 `try? await Task.sleep(nanoseconds: 3_000_000_000)`（3 秒等待 Wi-Fi 恢復）再呼叫 `await refreshAll()`；若喚醒後該輪所有啟用的連網來源皆因 `URLError` 失敗，排程 10 秒後自動重試一次。
4. **`GrokProvider` 重試退避微調**：
   - `GrokProvider.swift:171` 在首次拿到空殼 `creditUsagePercent == null` 重試前，插入 `try? await Task.sleep(nanoseconds: 600_000_000)`（0.6 秒），並將單次請求逾時維持合理範圍（例如 `Net` 預設 15 秒取代 25 秒），避免單家異常拖長背景任務。

---

### 2.5 `Prefs` 純函式讀取與狀態遷移規格（對應 `OPT-07`）

1. **分離「狀態對帳寫入」與「UI 讀取」**：
   - 新增 `@MainActor func reconcileBuckets(slotID: String, buckets: [UsageBucket])`：
     - 當 `UsageStore` 寫入新的 `results[slotID]`（以及 `replaceResultsForTest` / `applyTestDisplay`）時呼叫。
     - 負責計算 `fresh = available.subtracting(seen)`、更新 `seenBuckets[slotID]`，並在 schema 完全不重疊（`!saved.isEmpty && kept.isEmpty`）或有未見過的預設桶（`!saved.isEmpty && !newcomers.isEmpty`）時一次性更新 `enabled[slotID]`。
     - **明確定義 `saved.isEmpty` 邊界**：當使用者曾親手將某來源所有細項全部取消勾選（`saved.isEmpty == true`），維持回傳 `[]`（尊重全關選擇，不因重整重置回 `defaultOn`）。
   - 修改 `effectiveEnabled(_ provider: String, buckets: [UsageBucket]) -> Set<String>`：
     - **改為純計算函式（Pure Read）**：絕不寫入 `self.seenBuckets` 或 `self.enabled`，消除 `MenuView.rebuild()` / `SettingsView.rebuild()` 期間觸發 `objectWillChange` 的重入迴圈。
2. **修正多帳號 `toggle` 回退**：
   - `Prefs.swift:200-205` 改為：
     ```swift
     func toggle(_ provider: String, _ key: String, on: Bool, buckets: [UsageBucket]) {
         reconcileBuckets(slotID: provider, buckets: buckets)
         let prior = enabled[provider] ?? enabled[legacyPrefsKey(provider)] ?? []
         var set = Set(prior).union(effectiveEnabled(provider, buckets: buckets))
         if on { set.insert(key) } else { set.remove(key) }
         enabled[provider] = Array(set).sorted()
     }
     ```

---

### 2.6 介面穩定性、多語系與腳本整潔規格（對應 `OPT-08`, `OPT-09`, `OPT-10`）

1. **`SettingsWindowController` 惰性更新與移除主執行緒磁碟掃描（`OPT-08`）**：
   - 新增 `private var needsRebuild = false`；Combine 訂閱回呼若判斷 `window?.isVisible != true`，僅設 `needsRebuild = true` 直接返回；覆寫 `showWindow(_:)` 與 `windowDidBecomeKey(_:)`，當 `needsRebuild` 為真時執行 `rebuild()`。
   - `SettingsView.swift:81, 94` 改讀 `store.codexDiscovery.accounts` 與 `store.geminiDiscovery.accounts`，不在 UI 重建時重掃磁碟。
   - `UsageStore.refreshIfStale` 將 `CodexProvider.discover()` 與 `GeminiProvider.discover()` 移至 `Task.detached` 背景執行後回到 `@MainActor` 比對。
2. **`MenuRowView` 防誤觸與 `MaintenanceNotifier` 防崩潰（`OPT-08`）**：
   - `MenuView.swift:497`：
     ```swift
     override func mouseUp(with event: NSEvent) {
         let pt = convert(event.locationInWindow, from: nil)
         guard bounds.contains(pt) else { return }
         onClick()
     }
     ```
   - `MaintenanceNotifier.swift:10, 26`：開頭加入 `guard Bundle.main.bundleURL.pathExtension == "app", Bundle.main.bundleIdentifier != nil else { return }`；通知 `identifier` 改為 `"ai-usage-meter.\(provider.rawValue).maintenance"`。
3. **動態語系支援（`OPT-09`）**：
   - `Models.swift` 的 `ProviderUsage` 新增 `var codexResetCredits: CodexProvider.ResetCreditsInfo? = nil`（保留 `planAccessory: String?` 供未來其他來源或測試 fixture 相容）。
   - `MenuView.makeProviderRow` 與 `main.swift`（`--once`）當 `usage.provider == .codex` 且 `codexResetCredits != nil` 時，以當下 `Prefs.shared.language` 即時呼叫 `CodexProvider.formatResetAccessory(count:earliest:lang:)`。
   - `Models.swift` 的 `ProviderError` 新增 `func localizedMessage(_ lang: AppLanguage) -> String`，並在 `Localization.swift` 補齊 `err.noCredentials`、`err.rateLimited`、`err.tokenExpired`、`err.http`、`err.decrypt`、`err.parse`、`err.apiChanged` 與 `grokBot.missingCache` 三語條目。
4. **腳本整理（`OPT-10`）**：
   - 將 `scripts/spike_*.py` 歸檔至 `scripts/archive/`，移除 `spike_usage.py` 中的個人硬編碼絕對路徑（改用 `os.path.expanduser`），並在檔頭加註歷史參考警告。
   - 更新 `scripts/probe_gemini_auth.py` 對齊 `daily-cloudcode-pa.googleapis.com`、`antigravity/cli/1.4.0` 與 `~/Library/Application Support/UsageMeter/gemini-creds.json`；更新 `scripts/probe_grok_billing.py` 預設唯讀（需帶 `--refresh-write` 才透過備份＋`0o600` 寫回）。

---

## 3. 逐檔修改清單（File-by-File Change Plan）

| 動作 | 檔案相對路徑 | 目標函式／區塊 | 修改重點摘要 | 對應編號 |
| :---: | :--- | :--- | :--- | :---: |
| **新增** | `Sources/UsageMeter/SecureFileIO.swift` | `SecureFileIO` | 實作 `ensurePrivateDirectory`（`0o700`）與 `writePrivateData`（同目錄 `0o600` 暫存檔寫入＋`fsync`＋`rename` 原子替換） | `OPT-01` |
| **修改** | `Sources/UsageMeter/AppSupportCache.swift` | `directory`, `writeData` | 目錄強制 `0o700`；寫檔改呼叫 `SecureFileIO.writePrivateData` | `OPT-01` |
| **修改** | `Sources/UsageMeter/FileBackups.swift` | `backupBeforeWrite` | `.UsageMeterBackups` 目錄強制 `0o700`；備份複製後確保 `0o600` | `OPT-01` |
| **修改** | `Sources/UsageMeter/ClaudeProvider.swift` | `cachedKey`, `safeStorageKey`, `refreshAndPersist` | 補 `keyLock` 保護 `cachedKey`；續期前重讀 `config.json` 避免重複輪替；寫回前重讀最新 `cfg` 合併後以 `SecureFileIO.writePrivateData` 寫入 | `OPT-01`<br>`OPT-04` |
| **修改** | `Sources/UsageMeter/CodexProvider.swift` | `jwtExpiry`, `refreshAndPersist`, `fetch(account:)`, `parseUsageResponse` | 續期前重讀 `auth.json`、寫回前合併最新 `root` 並以 `0o600` 原子寫入；將 `ResetCreditsInfo` 存入 `usage.codexResetCredits` 支援動態切換語系 | `OPT-01`<br>`OPT-04`<br>`OPT-09` |
| **修改** | `Sources/UsageMeter/GrokProvider.swift` | `refreshAndPersist`, `fetch` | 續期前重讀與寫回前合併 `~/.grok/auth.json` 並用 `SecureFileIO`；空殼重試前加入 0.6s 退避延遲 | `OPT-01`<br>`OPT-04`<br>`OPT-06` |
| **修改** | `Sources/UsageMeter/GeminiProvider.swift` | `cachedCreds`, `ensureCreds`, `invalidateCredsCache` | 將單帳號 `cachedCreds` 讀寫全數納入 `memLock` 保護 | `OPT-04` |
| **修改** | `Sources/UsageMeter/Net.swift` | `send` | 將預設 `timeoutInterval` 由 25s 調整為 15s，降低退回鏈最壞等待時間 | `OPT-06` |
| **修改** | `Sources/UsageMeter/UsageStore.swift` | `init`, `deinit`, `refreshIfStale`, `refreshAll`, `refreshCodex`, `refreshGemini`, `applyFailure` | `refreshAll` 改 `withTaskGroup` 並行；多帳號失敗保留既有 `buckets`；喚醒加 3s 防抖與 observer 清理；背景執行 `discover()`；寫入結果時呼叫 `Prefs.reconcileBuckets` | `OPT-06`<br>`OPT-07`<br>`OPT-08` |
| **修改** | `Sources/UsageMeter/Prefs.swift` | `reconcileBuckets`, `effectiveEnabled`, `toggle` | 將 `@Published` 寫入拆至 `reconcileBuckets`，使 `effectiveEnabled` 純函式化；補齊 `toggle` 的 `legacyPrefsKey` 回退；收斂 `saved.isEmpty` 邏輯 | `OPT-07` |
| **修改** | `Sources/UsageMeter/Models.swift` | `ProviderUsage`, `ProviderError` | 新增 `codexResetCredits` 欄位；新增 `ProviderError.localizedMessage(_:)` | `OPT-09` |
| **修改** | `Sources/UsageMeter/GrokBotProvider.swift` | `missingCacheHint`, `load`, `parseWeeklyCache` | 提示文案改走語系鍵 `grokBot.missingCache` | `OPT-09` |
| **修改** | `Sources/UsageMeter/Localization.swift` | `Loc.table` | 新增錯誤訊息與 `grokBot.missingCache` 之中／日／英翻譯 | `OPT-09` |
| **修改** | `Sources/UsageMeter/MenuView.swift` | `makeProviderRow`, `BarView.layout`, `MenuRowView.mouseUp` | Codex 徽章依當前語系即時格式化；`BarView` 對百分比做 `0...1` 夾限；`mouseUp` 檢查 `bounds.contains` 防誤觸結束 | `OPT-08`<br>`OPT-09` |
| **修改** | `Sources/UsageMeter/SettingsView.swift` | `init`, `showWindow`, `rebuild` | 視窗不可見時跳過 `rebuild()`；改讀 `store.codexDiscovery` / `store.geminiDiscovery` 免除同步磁碟掃描 | `OPT-08` |
| **修改** | `Sources/UsageMeter/MaintenanceNotifier.swift` | `notifyIfNeeded` | 新增 `.app` bundle 守衛防止 CLI 崩潰；改用固定通知 ID 覆蓋同來源舊通知 | `OPT-08`<br>`OPT-09` |
| **修改** | `Sources/UsageMeter/main.swift` | `--once` 區塊 | 配合 `codexResetCredits` 動態語系格式化輸出 | `OPT-09` |
| **修改** | `Sources/UsageMeter/ParserSelfTests.swift` | `run` + 新增測試函式 | 新增 `SecureFileIO` `0o600`/`0o700` 權限測試、Codex 徽章切換語系測試、續期前重讀跳過測試 | `OPT-01`<br>`OPT-04`<br>`OPT-09` |
| **修改** | `Sources/UsageMeter/PanelLayoutSelfTests.swift` | `testStaleSubsetReshowsNewBuckets` + 新增測試 | 新增 `saved.isEmpty` 全取消勾選不回彈測試、多帳號錯誤保留進度條測試 | `OPT-06`<br>`OPT-07` |
| **修改** | `.gitignore` | 忽略規則 | 新增 `appcast/_staging/`、`dist/` | `OPT-05`<br>`OPT-10` |
| **修改** | `.github/workflows/build.yml` | `on`, `permissions` | 改為 `permissions: contents: read`；移除重複的 `tags: ["v*"]` | `OPT-02` |
| **修改** | `.github/workflows/release.yml` | `Provide Secrets`, `Self-tests`, `Generate appcast`, `Commit appcast` | 打包前強制跑 release `--self-test`；私鑰改放 `$RUNNER_TEMP`（`0600`）；`git push` 前加 `pull --rebase` 重試 | `OPT-02`<br>`OPT-05` |
| **修改** | `package.sh` | 簽章區塊 | 移除 `--deep` 與無 `runtime` fallback，改為 Sparkle 2 由內而外逐項簽章＋`codesign --verify --deep --strict` | `OPT-03` |
| **修改** | `make-dmg.sh` | 建置與 DMG 簽章 | 支援 `SKIP_PACKAGE=1` 與可選 `DIST_DIR`；有 `APPLE_CODESIGN_IDENTITY` 時補簽 DMG | `OPT-03`<br>`OPT-10` |
| **修改** | `scripts/notarize.sh` | 打包與公證流程 | 移除重複的 `./package.sh` 呼叫，支援直接公證既有已簽章 DMG 或單次建置 | `OPT-03` |
| **修改** | `scripts/generate-appcast.sh` | 暫存、簽章驗證、fallback XML | 改用 `mktemp -d` + `trap` 清理；補 `--full-release-notes-url`；移除提前 `exit 0` 統一強制驗證 `edSignature`；fallback 補 `arm64` 標籤 | `OPT-05` |
| **移動／修改** | `scripts/spike_*.py` → `scripts/archive/spike_*.py`<br>`scripts/probe_*.py` | 探測與實驗腳本 | 歸檔舊 spike 並移除硬編碼路徑；更新 `probe_gemini_auth.py` 端點／UA 與 `probe_grok_billing.py` 預設唯讀安全行為 | `OPT-10` |

---

## 4. 向下相容、備份遷移與回滾策略

### 4.1 向下相容與平滑遷移
1. **偏好設定（`UserDefaults`）100% 相容**：`enabledBuckets`、`seenBucketKeys`、`disabledProviders`、`disabledCodexAccounts`、`disabledGeminiAccounts`、`menuProvider`、`menuBucketKey` 鍵名與 JSON 格式完全不變；升級後首次刷新透過 `reconcileBuckets` 無縫承接既有勾選狀態。
2. **本機快取與憑證權限自動收斂**：升級後首次啟動存取 `AppSupportCache.directory` 時，會自動將既有 `~/Library/Application Support/UsageMeter` 目錄權限由 `0o755` 收緊為 `0o700`；下次各家憑證寫回時自動將檔案權限收斂回 `0o600`，無須使用者重新登入或重新授權 Keychain。
3. **程式碼簽章身分平滑延續**：本機自簽分支仍維持優先使用 `UsageMeter Self-Signed`（`--timestamp=none`），僅在設定 `APPLE_CODESIGN_IDENTITY` 時啟用嚴格的 Developer ID 由內而外 Hardened Runtime 簽章，既有本機 Keychain「永遠允許」授權不會失效。
4. **Sparkle Appcast 相容性**：`CFBundleVersion` 維持 `git rev-list --count HEAD` 單調遞增，既有 `v0.2.4`～`v0.2.8` 用戶皆可正常透過 `SUFeedURL` 驗證 EdDSA 簽章升級。

### 4.2 緊急回滾策略（Rollback Plan）
- **本機憑證寫回異常時**：`FileBackups` 在每次寫回 `Claude/config.json`、`~/.codex*/auth.json`、`~/.grok/auth.json` 前皆保留最近 3 份 `.UsageMeterBackups/<filename>.<tag>.<timestamp>.bak`（`0o600`），可直接覆蓋還原。
- **簽章或發版腳本異常時**：
  1. 若新發布版本出現回歸問題，於 GitHub Releases 下架問題 DMG，並將 `main` 分支的 `appcast/appcast.xml` `git revert` 回上一穩定版 commit（Sparkle 對高於 appcast build 號的少數已升級端不會降級崩潰，尚未升級端則立即停止接收問題版）。
  2. 修復後打下一個 patch tag（`CFBundleVersion` 自然隨 commit 數遞增），由 `release.yml` 重新通過 `--self-test` 後發布。

---

## 5. 驗收標準（Acceptance Criteria）與測試計畫

### 5.1 驗收勾選清單
- [ ] **【`OPT-01` 權限安全】** 執行 `SecureFileIO` 寫入與模擬續期後，檢查測試目錄下 `auth.json`、`config.json`、`gemini-creds.json` 檔案權限皆為 `0600`（`-rw-------`），且 `UsageMeter` 快取目錄與 `.UsageMeterBackups` 目錄權限皆為 `0700`（`drwx------`），過程中不產生 `0644` 殘留檔。
- [ ] **【`OPT-02` CI 防線】** `.github/workflows/build.yml` 權限為 `contents: read`；`.github/workflows/release.yml` 包含 `swift run -c release UsageMeter --self-test`，若測試失敗則立即中止且不產生 Release 或變更 `main`。
- [ ] **【`OPT-03` Sparkle 簽章】** 執行 `./package.sh` 後，`codesign --verify --deep --strict --verbose=2 UsageMeter.app` 通過；檢視 `package.sh` 無 `||` 拔除 `--options runtime --timestamp` 之分支，且 `Autoupdate` 保留其原生 entitlement；執行 `scripts/notarize.sh` 不再重複編譯兩次。
- [ ] **【`OPT-04` 續期競態與鎖】** 磁碟憑證已在外部更新且未過期時，`refreshAndPersist` 直接回傳磁碟新 token 不打網路；寫回時保留外部在等待期間新增的非 token JSON 鍵；`GeminiProvider` 與 `ClaudeProvider` 無未加鎖之可變 `static var`。
- [ ] **【`OPT-05` Appcast 腳本】** 執行 `./scripts/generate-appcast.sh` 後，`git status --short` 無 `appcast/_staging/` 未追蹤檔案；無私鑰且設 `REQUIRE_ED_SIGNATURE=1` 時無論主／備路徑皆以非 0 退出；產出的 `appcast.xml` 含 `sparkle:edSignature`、`arm64` 與 release notes 連結。
- [ ] **【`OPT-06` 並行與容錯】** `UsageStore.refreshAll()` 並行抓取五家來源；當多帳號 Codex／Gemini 發生網路逾時或 429 錯誤時，先前已載入的進度條（`buckets`）與選單列百分比仍保留顯示並附帶錯誤提示，不被清空為「讀取中…」。
- [ ] **【`OPT-07` 偏好狀態機】** 呼叫 `Prefs.shared.effectiveEnabled` 不觸發 `Prefs.shared.objectWillChange`；使用者將某家細項全部取消勾選後重新整理仍維持全關；多帳號在 fallback 桶不全時切換勾選不遺失舊週額度設定。
- [ ] **【`OPT-08` 介面與通知安全】** 關閉偏好設定視窗後觸發 `store.refreshAll()`，`SettingsWindowController.rebuild()` 不被執行；於「結束」列按住滑鼠拖出列外放開不會關閉程式；未打包執行 `swift run UsageMeter` 觸發維護通知時不崩潰。
- [ ] **【`OPT-09` 多語系一致性】** 在不重新抓取網路的前提下切換偏好語言（繁中／日／英），Codex 重置額度徽章（`重置 ×2 · 7/26` / `リセット ×2 · 7/26` / `×2 · 7/26`）與錯誤訊息即時隨語言切換。
- [ ] **【`OPT-10` 腳本衛生】** `scripts/` 下無硬編碼 `/Users/<username>` 路徑，且執行診斷腳本預設不改寫任何正式憑證檔。

### 5.2 測試指令與驗證步驟

```sh
# 1. 編譯與完整離線回歸測試（Debug + Release，含 Parser、Layout、SecureFileIO、Prefs 狀態機）
./scripts/verify.sh

# 2. 驗證打包與巢狀程式碼簽章完整性
./package.sh
codesign --verify --deep --strict --verbose=2 UsageMeter.app
codesign -d --entitlements :- UsageMeter.app/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate

# 3. 驗證 Appcast 簽章強制檢查與零暫存污染
./make-dmg.sh
SPARKLE_PRIVATE_KEY_FILE=/nonexistent REQUIRE_ED_SIGNATURE=1 ./scripts/generate-appcast.sh UsageMeter.dmg && exit 1 || echo "✓ 無私鑰時正確攔截"
git status --short   # 確認無 ?? appcast/_staging/

# 4. 驗證本機快取目錄權限與唯讀診斷
swift run UsageMeter --diagnose
stat -f "%Sp %N" "$HOME/Library/Application Support/UsageMeter"
```
