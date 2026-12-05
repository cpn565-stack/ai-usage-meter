# AI Usage Meter｜下一階段功能體驗、省電網路與 v0.3.0 發版實作規格書

| 欄位 | 內容 |
|---|---|
| 文件版本 | v1.0 |
| 日期 | 2026-12-06 |
| Repository | [cpn565-stack/ai-usage-meter](https://github.com/cpn565-stack/ai-usage-meter) |
| 程式碼基準 | `main @ a2abe90`（已完成 UI v2 `b330782` 與 Popover 效能重構 PR #6 `281236e`，共 40 項 `--self-test` 全數通過） |
| 前置規格參照 | `UI_REFRESH_SPEC_20261203.md`、`UI_COLOR_SURFACE_SPEC_20261203.md`、`PERFORMANCE_OPTIMIZATION_SPEC_20261205_v1.1.md` |
| 適用環境 | macOS 13+、SwiftPM（Swift tools 5.9）、AppKit、Combine、Apple Silicon |
| 涵蓋範圍 | **一、多帳號體驗與功能（OPT-01～03）**、**二、效能、省電與網路細節（OPT-04～06）**、**三、編譯器零警告與 v0.3.0 發版（OPT-07～08）** |

> **核心目標：** 在不退化既有快取優先開啟延遲（warm p95 ≤ 100ms）、隱藏視窗零重建與 `0600` 憑證安全邊界的前提下，解決**重度多帳號（如 2 個 Codex ＋ 8 個 Gemini `aisw` 設定檔）**日常切換與瀏覽痛點，補齊額度重置精準更新、API 並行與背景省電細節，達成 Release 零編譯警告並完成 `v0.3.0` 發版準備。

---

## 0. 不可違反的架構與安全守則（Guardrails）

1. **維持 PR #6 效能不變量**：
   - `Prefs` 讀取路徑（含新增選項與選單列計算）必須維持 100% 純讀取（0 次 `objectWillChange`、0 次 `UserDefaults` 寫入）。
   - Popover 與偏好設定視窗關閉期間維持 **0 次 UI rebuild / layout / resize**；面板可見時維持 50ms 合併窗與 `CardStructure` 結構快取，純百分比變動必須走原位閉包更新（0 次卡片重建）。
   - 完整保留 D2 啟用態材質鎖定（`NSApp.activate` + `makeKey()` + `enforceActivePopoverSurface()`）與 `PopoverHeightPolicy` 螢幕自適應高度。
2. **維持憑證隔離與零多餘 Keychain 彈窗**：
   - Gemini 續期與監聽在 `readAiswKeyringProfiles == false`（預設）且存在檔案型設定檔時，**0 次 macOS Keychain 呼叫**；新 token 只寫自家 `0600` 快取。
   - 新增的本機檔案監聽器絕不監聽整個 `$HOME` 根目錄（避免高频 I/O 喚醒與 macOS TCC 隱私彈窗），且在 `skipInitialRefresh == true` 測試模式下 **0 個 FD / Timer / 網路請求**。
3. **既有 40 項 `--self-test` 全數保留且不得弱化**：所有新增行為均須補入離線 deterministic 測試。

---

## 1. 第一部分：多帳號體驗與功能（OPT-01 ～ OPT-03）

### OPT-01｜選單列動態跟隨「使用中 Gemini 帳號」與 `all` 主力口徑對齊

#### 1.1 現況問題與程式碼定位
- `Sources/UsageMeter/UsageStore.swift` L953–979（`menuSources`）與 L982–1010（`menuBarPercent`）：選單列目前僅支援 `"all"`（全部最高）、`"gemini"`（全部 Gemini 帳號最高）或固定單一帳號 `"gemini:<accountKey>"`。
- 當使用者擁有 8 個 Gemini `aisw` 設定檔，將已用滿 `100%` 的帳號 A 透過 `aisw` 切換至帳號 B（`0%`）後：
  1. 若選單列設為 `"gemini"` 或 `"all"`，選單列仍會被已切走的備用帳號 A 卡死在 `100%`。
  2. 對照 `Sources/UsageMeter/MenuView.swift` L670–674，`attentionBannerInfo` 已明確實作「多帳號 Gemini 已切走的備用帳號不霸佔頂部注意橫幅，僅提醒 `isActiveAccount || isLiveAccount`」，選單列卻尚未對齊同一口徑。
  3. `Sources/UsageMeter/SettingsView.swift` L601–610（`menuWindowUsage`）目前對多帳號 `"gemini"` 隱藏「窗口」下拉選單，無法設定「跟隨使用中 Gemini 帳號的特定窗口（如 Claude 5 小時）」。

#### 1.2 實作規格
1. **新增動態來源識別常數**（`UsageStore.swift`）：
   ```swift
   static let activeGeminiMenuID = "gemini:__active__"
   ```
2. **使用中 Gemini 帳號解析函式 `activeGeminiUsage() -> ProviderUsage?`**（`UsageStore.swift`）：
   - 若 `!Prefs.shared.isProviderEnabled(.gemini)` 回傳 `nil`。
   - 取所有已啟用之 Gemini slots（過濾 `isGeminiAccountEnabled`）：
     1. 優先回傳 `isActiveAccount == true`（或 `!accountKey.isEmpty && accountKey == geminiDiscovery.accounts.first(where: \.isActive)?.accountKey`）之項目；
     2. 若無（例如尚未使用 `aisw` 標記 active，但有共用登入），回傳 `isLiveAccount == true` 之項目；
     3. 若仍無，回傳 `orderedUsages()` 中第一筆已啟用的 Gemini 項目。
3. **選單列來源清單 `menuSources(lang:)` 更新**：
   - 當 `p == .gemini` 且已啟用之 `slots.count > 1` 時，依序加入：
     1. `MenuSource(id: Self.activeGeminiMenuID, title: Loc.tr("menu.gemini.active", lang))`
     2. `MenuSource(id: "gemini", title: Loc.tr("menu.gemini.max", lang))`
     3. 各別固定帳號 `MenuSource(id: usage.slotID, title: ...)`
   - 若 `slots.count <= 1`，但 `Prefs.shared.menuProvider == Self.activeGeminiMenuID`：在單帳號狀態下應將其視為指向該唯一 Gemini 帳號（或於選單保留選中相容），不丟失使用者設定。
4. **`menuWindowUsage()`（`SettingsView.swift` L601–610）與 `menuBarPercent`（`UsageStore.swift` L982–1010）同步支援**：
   - 當 `menuProvider == UsageStore.activeGeminiMenuID`：
     - `menuWindowUsage()` 回傳 `store.activeGeminiUsage()`，讓偏好設定顯示「窗口」下拉選單（最高 / Gemini 5 小時 / Gemini 週 / Claude 5 小時 / Claude 週…）。
     - `menuBarPercent` 取 `activeGeminiUsage()`：若 `!prefs.menuBucketKey.isEmpty` 且該帳號之 `enabledBuckets` 含有對應 `key`，回傳該桶 `usedPercent`；若切換後的新帳號暫無該 bucket（如尚在骨架載入或無 Argon 桶），**不清空 `prefs.menuBucketKey`**，當輪安全回退該帳號 `enabledBuckets.map(\.usedPercent).max()`。
   - 當 `menuProvider == "all"`：
     - 對齊 `MenuView.attentionBannerInfo` 口徑：若 `visibleGeminiCount > 1` 且已啟用 Gemini slots 中**至少存在一筆** `isActiveAccount || isLiveAccount`，則 `"all"` 計算時對 `.gemini` 僅納入 `isActiveAccount || isLiveAccount` 的項目；若全部 Gemini 項目皆未標記 active/live，則維持納入全部已啟用 Gemini 項目。
   - 當 `menuProvider == "gemini"`：維持原語意「全部已啟用 Gemini 帳號取最高」，提供需要監看全池最高值的使用者選用。
5. **停用保護相容性**：
   - `Prefs.setProvider(.gemini, enabled: false)` 既有條件 `menuProvider.hasPrefix("gemini:")` 已涵蓋 `"gemini:__active__"`，停用 Gemini 時會自動退回 `"all"`。
   - `Prefs.setGeminiAccount(key, enabled: false)` **不應**重置 `"gemini:__active__"`（因為它並非綁死該被停用帳號，而是自動指向剩餘使用中帳號）。
6. **多語系字串**（`Localization.swift`）：
   - `"menu.gemini.active"`: `[.zhHant: "Gemini(使用中)", .ja: "Gemini(使用中)", .en: "Gemini (active)"]`

---

### OPT-02｜多帳號備用卡片智慧收折（Compact Backup Cards）

#### 1.3 現況問題與程式碼定位
- `Sources/UsageMeter/MenuView.swift` L330–378、L839–1035：每個 Gemini 帳號皆渲染完整卡片（標題列 ＋ 4～6 條進度條，單張高約 96～116pt）。8 個 Gemini ＋ 2 個 Codex 全展開總高約 950～1,100pt，即便有 `PopoverHeightPolicy` 自適應螢幕高度，在 14 吋／16 吋筆電內建螢幕上仍需捲動才能看完。
- 使用者平時最關心的是「使用中帳號」、「高用量／有錯誤帳號」，其餘 `0%` 或低用量的備用帳號只需一眼看到「帳號名 ＋ 最高百分比 ＋ 一鍵切換按鈕」，點擊即可展開明細。

#### 1.4 實作規格
1. **偏好設定開關**（`Prefs.swift`、`SettingsView.swift`、`Localization.swift`）：
   - `Prefs` 新增 `@Published var compactIdleGeminiCards: Bool`（UserDefaults key: `"compactIdleGeminiCards"`，**預設 `false`**，確保升級與既有 40 項布局／效能測試 100% 行為一致，開啟後生效；亦納入 `Prefs.Snapshot`、`snapshotForTest`、`restoreForTest` 與 `applyTestDisplay` 預設 `false`）。
   - `SettingsView.buildProviderBlock(.gemini)` 在排序選單下方新增 checkbox：
     - `"gemini.compact.idle"`: `[.zhHant: "精簡收折備用帳號（點擊卡片可展開）", .ja: "予備アカウントをコンパクト表示（クリックで展開）", .en: "Compact backup accounts (click card to expand)"]`
2. **收折判定規則**（`PanelViewController`）：
   - 新增面板記憶體狀態 `private var expandedCompactSlots = Set<String>()`（點擊收折卡片可切換展開／收合；在 `presentationDidClose()` 時保留或維持穩定，若帳號本身變為 active 則移出集合）。
   - 對任一可見項目 `entry`，僅當**同時滿足以下全部條件**時以緊湊模式（`isCompact = true`）渲染：
     1. `Prefs.shared.compactIdleGeminiCards == true`
     2. `usage.provider == .gemini && multiGemini`
     3. `!usage.isActiveAccount && !usage.isLiveAccount`
     4. `usage.error == nil`
     5. `!entry.shown.isEmpty`（尚在讀取中的 skeleton 維持原樣或精簡顯示，無錯誤且有桶才收折）
     6. `store.switchingGeminiProfile != usage.aiswProfileName`（正在切換中的目標卡片不收折）
     7. `!expandedCompactSlots.contains(usage.slotID)`
3. **緊湊微卡片視覺與互動規格（單行 ~34pt）**：
   ```
   ┌ [✦] waku35322                  14% ▾ [切換] ┐
   └─────────────────────────────────────────────┘
   ```
   - 外層仍使用 `AccountCardView(style: .normal)`，內距上下縮小為 `6pt`（原 `cardInnerVPad = 9pt`），維持 `panelWidth = 320` 與左右對齊一致。
   - 單行 `head` 內容：
     - 左側：`16pt ProviderTileView(.gemini)` ＋ `帳號標題`（單行尾端省略，tooltip 顯示完整 email 與各桶摘要）。
     - 右側：`spacer` ＋ **最高已顯示桶百分比標籤**（`12pt monospacedDigit`，≥70% `semibold` 並依 `Theme.percentTextColor(for:)` 著色，所以即使備用帳號是 `100%` 也會醒目顯示紅字 `100%`！）＋ `9pt` 次要灰展開指示符 `chevron.right`（SF Symbol）＋ 原有的 `[切換]` `PillButton`（若 `isAiswAvailable`）。
   - **點擊展開／收合互動**：
     - 在緊湊卡片（及已手動展開之備用卡片標題列右側加 `chevron.down` 按鈕或點擊標題區）綁定點擊事件切換 `expandedCompactSlots` 並呼叫 `rebuild()`（使用者直接操作立即更新，不需等 50ms），**注意不可攔截 `[切換]` `PillButton` 的點擊事件**（`hitTest` 或獨立透明按鈕避開 `PillButton`）。
4. **與 PR #6 增量渲染架構整合**：
   - `CardStructure` 新增欄位 `var compact: Bool`。
   - 當 `compact == true` 且結構未變、僅 bucket 數值更新時，`makeCompactGeminiCard(...)` 回傳的 `update: ([UsageBucket], Date) -> Void` 閉包原地更新最高百分比文字、字重、語意顏色與匯總 tooltip，維持 **0 次 `cardCreate`、0 次 `panelLayout`**。
   - 當 `compact` 在 `true ↔ false` 切換時，`CardStructure` 不相等，自動重建該張卡片並標記 `layoutDirty = true` 重新量測高度與保留捲動位置。

---

### OPT-03｜`Grok Bot` 與 `Codex` 輕量本機目錄監聽（`LocalStoreWatcher`）

#### 1.5 現況問題與程式碼定位
- `Sources/UsageMeter/AiswWatcher.swift` 已用 `DispatchSourceFileSystemObject`（`O_EVTONLY`）實現 Gemini 零輪詢即時同步；但純讀本機快取的 `GrokBotProvider`（`~/Library/Application Support/Grok Bot/sand-client-persistence`）與多帳號 `CodexProvider`（`~/.codex`、`~/.codex-*`）仍只能靠定時輪詢或開啟面板滿 30 秒才更新。

#### 1.6 實作規格
1. **新增通用目錄監聽元件 `DirectoryWatcher`（或 `LocalStoreWatcher.swift`）**：
   - 複用 `AiswWatcher` 已經驗證的成熟機制：`O_EVTONLY` 開啟目錄 FD、`fstat` 記錄 `(st_dev, st_ino)`、監聽 `[.write, .rename, .delete, .extend, .attrib]`、`.delete`/`.rename` 自動重掛、`DispatchWorkItem` 去抖動、`fdGroup` 確保 `stop()` 關閉全部 FD 無洩漏。
   - **安全紅線**：
     - **嚴禁監聽 `$HOME` 家目錄根路徑**（避免桌面／下載／快取變動頻繁喚醒背景佇列或觸發 macOS 權限詢問）。
     - `UsageStore(skipInitialRefresh: true)` 測試與 fixture 模式下**絕不建立或啟動任何 watcher**。
2. **Grok Bot 快取即時同步**：
   - 監聽路徑：`~/Library/Application Support/Grok Bot/sand-client-persistence`（若該目錄尚不存在，但父目錄 `~/Library/Application Support/Grok Bot` 存在，則監聽父目錄，待子目錄建立時自動掛載；兩者皆不存在則不掛載，待例行刷新再重檢）。
   - 去抖時間：`0.6s`。
   - 回呼行為：僅當 `Prefs.shared.isProviderEnabled(.grokBot)` 時，觸發 `await refresh(.grokBot)`（純本機讀檔，不走網路、不佔網路退避，立即更新選單列與面板）。
3. **Codex 憑證目錄異動偵測**：
   - 監聽路徑：已知存在的 `~/.codex` 以及每次 `discoverCodex` 發現到的 `~/.codex-*` 目錄（動態同步監聽集合）。
   - 去抖時間：`1.0s`。
   - **防無效刷新過濾（關鍵！）**：Codex CLI 執行期間可能會在 `~/.codex` 目錄下寫入 history / log / session 暫存檔，導致目錄產生 `.write` 事件。因此回呼觸發時，先在背景 `BlockingDiscovery` 讀取各監聽目錄內 `auth.json` 的輕量指紋（檔案存在性 ＋ `contentModificationDate` ＋ `accountId`）：
     - **只有當 `auth.json` 本身的修改時間或帳號集合與上次記錄不同時**，才呼叫 `await refresh(.codex)`；若僅其他非 `auth.json` 檔案變動，**0 次 API 呼叫、0 次狀態發布**。

---

## 2. 第二部分：效能、省電與網路細節（OPT-04 ～ OPT-06）

### OPT-04｜背景輪詢 `Timer.tolerance` 省電合併 ＋ 額度重置到期（`resetsAt`）精準補抓

#### 2.1 現況問題與程式碼定位
- `Sources/UsageMeter/UsageStore.swift` L202–209：`Timer.scheduledTimer(withTimeInterval: secs, repeats: true)` 未設 `tolerance`，macOS 無法將其與系統其他背景計時器合併喚醒。
- 當使用者將更新頻率設為 `30 分鐘`（`thirtyMin`），若某個 5 小時窗口在 `95%` 或 `100%` 時於第 2 分鐘到達 `resetsAt` 重置時間，選單列與注意橫幅最長會延遲 **28 分鐘** 才解除警報變回 `0%`。

#### 2.2 實作規格
1. **`Timer.tolerance` 省電設定**：
   - 於 `UsageStore.reschedule(_ iv: PollInterval)` 建立 `timer` 後，設定：
     ```swift
     timer?.tolerance = min(max(secs * 0.1, 15), 180)
     ```
     （10 分鐘輪詢容許 60s 彈性、30 分鐘輪詢容許 180s 彈性，符合 Apple Energy Efficiency Guide 建議之 10% 法則）。
2. **額度重置到期單發補抓（Reset-Boundary Wakeup）**：
   - 新增 `private var resetRefreshTask: Task<Void, Never>?` 與 `private var lastResetTriggeredAt: [ProviderID: Date] = [:]`（最小冷卻 `60s`）。
   - **排程條件 `scheduleNextResetWakeupIfNeeded(now: Date = Date())`**（於 `commitResults`、`reschedule` 及選單列／啟用來源偏好變更後評估）：
     1. 若 `isFixture`（`skipInitialRefresh == true`）或 `Prefs.shared.pollInterval == .manual`：**立即取消 `resetRefreshTask` 並返回**（嚴格尊重「手動」模式不自動連網的承諾）。
     2. 掃描目前 `results` 中所有**已啟用的網路型來源與帳號**（排除 `.grokBot`，且排除 `backoffUntil[slot] > now` 的項目）：
        - 篩選該 slot 已啟用之 bucket 中，滿足 **`b.usedPercent >= 50` 或該 bucket 目前正決定選單列百分比且 `b.usedPercent > 0`**，且擁有明確 `resetsAt > now` 的項目。
     3. 取最早到期的一筆 `(provider, fireDate = resetsAt.addingTimeInterval(5.0))`（加 **5 秒緩衝**，避免本機與伺服器時鐘微小偏差導致提早 0.5 秒打 API 仍拿到舊窗口）。
     4. 若存在例行 `nextRefresh` 且 `fireDate >= nextRefresh`：無需額外排程（例行輪詢會先到）。
     5. 若該 `provider` 在過去 `60s` 內剛因 `resetRefreshTask` 觸發過，`fireDate = max(fireDate, lastTriggered.addingTimeInterval(60))`（**防迴圈保護**：避免伺服器回傳滯後的 `resetsAt` 導致密集重試）。
     6. 取消舊 `resetRefreshTask`（若目標 `(provider, fireDate)` 相差 `< 1s` 則免重建），以可取消 `Task.sleep` 等待至 `fireDate` 後，記錄 `lastResetTriggeredAt[provider] = Date()` 並**僅單獨呼叫 `await refresh(provider)`**（不打擾其他未到重置時間的 4 家供應商）。
   - 於 `deinit` 與對應來源停用時取消 `resetRefreshTask`。
   - 為可測試性，透過 `UsageStoreDependencies` 注入可替換的 sleep / clock 或暴露純計算函式 `UsageStore.nextResetWakeupCandidate(...) -> (ProviderID, Date)?` 供單元測試直接驗證所有邊界。

---

### OPT-05｜Codex 單帳號雙 API 並行化與 `showCodexResetCredits` 條件短路

#### 2.3 現況問題與程式碼定位
- `Sources/UsageMeter/CodexProvider.swift` L329–366：`fetch(account:)` 先 `await callUsage(token, accountId)`，等完整 HTTP 往返結束後才序列呼叫 `await callResetCredits(token, accountId)`，且即使使用者在偏好設定關閉了「顯示重置數量」（`Prefs.shared.showCodexResetCredits == false`），仍無條件多打一支 `/wham/rate-limit-reset-credits` API。

#### 2.4 實作規格
1. **參數化重置額度查詢**：
   - `CodexProvider.fetch(account: CodexAccount, includeResetCredits: Bool = true) async throws -> ProviderUsage`（保留預設值 `true` 相容既有外部呼叫點）。
   - `UsageStoreDependencies.codexFetch` 簽章擴充為 `@Sendable (CodexAccount, Bool) async throws -> ProviderUsage`；`UsageStore.refreshCodex` 在 `@MainActor` 先讀取 `let includeReset = Prefs.shared.showCodexResetCredits`，傳入各帳號抓取任務。
2. **雙端點 `async let` 並行請求**：
   - 在 `CodexProvider.fetch(account:includeResetCredits:)` 取得有效 `token` 後：
     - 當 `includeResetCredits == false`：只打 `callUsage(token, accountId)`（401 時 `refreshAndPersist` 重試一次），省去 50% 請求數。
     - 當 `includeResetCredits == true`：以 `async let usageCall = callUsage(token, accountId)` 與 `async let resetCall: (Int, Data)? = try? callResetCredits(token, accountId)` **同時並行發出**！
     - 若 `usageCall` 回傳 `401`：忽略首輪 `resetCall`，執行一次 `refreshAndPersist(auth, path: path)` 取得新 `token` 後，再次並行發出 `callUsage` 與 `callResetCredits`。
     - `callResetCredits` 失敗或非 `200` 時維持原容錯語意：不影響主用量結果，保留 `parseUsageResponse` 從主 JSON 解析出的 count-only `planAccessory`（若有）。
3. **偏好開關重新開啟時補齊資料**：
   - `SettingsView.codexResetShowToggled`（L746–748）：當使用者將 `showCodexResetCredits` 從 `false` 切為 `true`，若目前任一已啟用 Codex slot 的 `planAccessory == nil` 且無錯誤，呼叫 `store.providerSettingsChanged(.codex)` 背景補抓一次重置徽章。

---

### OPT-06｜共用執行緒安全 `ISO8601DateFormatter` 與單槽同步憑證 I/O／解密背景化

#### 2.5 現況問題與程式碼定位
- `Sources/UsageMeter/Net.swift` L41–51：`Date.fromISO(_:)` 每次呼叫都建立新的 `ISO8601DateFormatter()`（Foundation 初始化成本高；8 個 Gemini 帳號 × 多個模型每次刷新會重複建構數十次）；`CodexProvider.swift` 與 `GrokProvider.swift` L157 續期寫回時亦重複建立。
- `ClaudeProvider.fetch()`（讀 `config.json` ＋ CommonCrypto PBKDF2/AES 解密 `Crypto.decryptElectronV10`）、`GrokProvider.fetch()`（讀 `~/.grok/auth.json`）與 `GrokBotProvider.fetch()`（掃描 `sand-client-persistence` 目錄與多個 base32 `.blob` 檔）目前直接在 Swift Concurrency cooperative thread pool 內同步執行檔案／Keychain／解密工作。

#### 2.6 實作規格
1. **執行緒安全 `ISO8601DateFormatter` 快取**（`Net.swift`）：
   - 在 `Date` extension 內以私有 `NSLock` 保護兩組靜態單例（`withFractionalSeconds` 與標準無小數秒格式），提供：
     - `Date.fromISO(_ s: String?) -> Date?`（行為與回傳值 100% 相容既有測試）
     - `Date.toISOString(_ date: Date, fractional: Bool = true) -> String`（供 `CodexProvider` 與 `GrokProvider` 續期寫回共用）
2. **單槽同步憑證讀取與解密移至 `BlockingDiscovery`**：
   - `GrokBotProvider.fetch()`：改為 `try await BlockingDiscovery.run { try load(directory: persistenceDirectory) }`（或 `BlockingDiscovery` 新增 `runThrowing` 輔助函式）。
   - `ClaudeProvider.fetch()` 與 `GrokProvider.fetch()`：將初始 `loadStore()` 包裝於 `BlockingDiscovery.runThrowing { try loadStore() }`，確保檔案 I/O、首次 Keychain 讀取與 Electron v10 解密不佔用 cooperative executor 執行緒。

---

## 3. 第三部分：編譯器零警告與 `v0.3.0` 版本發佈（OPT-07 ～ OPT-08）

### OPT-07｜消除 `MaintenanceNotifier` Sendable 編譯警告與系統通知三語系化

#### 3.1 現況問題與程式碼定位
- `Sources/UsageMeter/MaintenanceNotifier.swift` L2、L32–35：在 Xcode MacOSX 26.5 SDK 下，`swift build` 與 `swift build -c release` 會產生全專案僅剩的 2 條編譯警告：
  - `capture of 'center' with non-Sendable type 'UNUserNotificationCenter' in a '@Sendable' closure`
  - `capture of 'request' with non-Sendable type 'UNNotificationRequest' in a '@Sendable' closure`
- 同檔 L21–22 通知標題與內文寫死繁體中文（`"AI Usage Meter 需要更新"`），未跟隨 `Prefs.shared.language`（例如使用者設定日文 `ja` 或英文 `en` 時仍顯示中文）。

#### 3.2 實作規格
1. **清零編譯器警告**：
   - 將 `MaintenanceNotifier.swift` L2 `import UserNotifications` 改為 `@preconcurrency import UserNotifications`（若未來開啟更高 concurrency 檢查，也可在授權回呼內重新呼叫 `UNUserNotificationCenter.current().add(request)`），確保 Debug 與 Release 建置皆達成 **0 warnings**。
2. **系統通知多語系化**（`Localization.swift`、`MaintenanceNotifier.swift`）：
   - 新增三語翻譯鍵：
     - `"notify.maintenance.title"`:
       - `.zhHant`: `"AI Usage Meter 需要更新"`
       - `.ja`: `"AI Usage Meter のアップデートが必要です"`
       - `.en`: `"AI Usage Meter Update Needed"`
     - `"notify.maintenance.body"`:
       - `.zhHant`: `"%@ 用量讀取失敗，供應商 API 可能已變更。%@"`
       - `.ja`: `"%@ の使用量を読み取れませんでした。API の仕様が変更された可能性があります。%@"`
       - `.en`: `"Failed to read %@ usage; the provider API may have changed. %@"`
   - `MaintenanceNotifier.notifyIfNeeded`（已標註 `@MainActor`）改用 `Prefs.shared.language` 格式化上述標題與內文。

---

### OPT-08｜文件同步（`CHANGELOG.md` / `README.md`）與 `v0.3.0` 正式發版流程

#### 3.3 現況問題與版本號決策
- 上一版正式 GitHub Release 與 Sparkle `appcast.xml` 停留在 `v0.2.8`（build 41，2026-07-25）。
- 其後已累積重大功能與架構升級：Grok Bot 本機快取、Codex 多帳號、Gemini `aisw` 完整整合與即時切換、0600 原子安全寫入與由內而外簽章、UI v2 微卡片與語意漸層色、Popover 快取優先與螢幕自適應高度（PR #6），以及本規格之 OPT-01～07。依 Semantic Versioning 應定名為 **`v0.3.0`**。

#### 3.4 實作與發版規格
1. **更新 `CHANGELOG.md`**：
   - 保留頂部空的 `## [Unreleased]`，將既有未發佈條目連同 **Popover 效能重構與螢幕自適應高度（PR #6）** 及 **OPT-01～07** 完整整理至 `## [0.3.0] - 2026-12-06`（按 `Added` / `Changed` / `Fixed` / `Security` 分類）。
2. **更新 `README.md`**：
   - Features / Build from source 章節補上：
     - 選單列支援 `Gemini (active)` 動態跟隨使用中 `aisw` 帳號與備用帳號精簡收折。
     - 外觀模式（System / Light / Dark）與螢幕自適應面板高度。
     - `--self-test-performance` 與 `--render-preview <dir>` 開發驗證指令說明。
   - 若需更新 `Assets/screenshots/`，可使用 `--render-preview` 或實機擷取新版 UI v2 畫面（注意先確認不含個人敏感資訊或使用測試 fixture）。
3. **發版前本機強制驗證 Gate（必跑）**：
   ```bash
   SCRATCH="$HOME/Library/Caches/usagemeter-build"
   swift build --scratch-path "$SCRATCH"
   "$SCRATCH/debug/UsageMeter" --self-test
   swift build -c release --scratch-path "$SCRATCH"
   "$SCRATCH/release/UsageMeter" --self-test
   ./package.sh
   codesign --verify --deep --strict --verbose=2 UsageMeter.app
   ```
   - 驗證條件：Debug / Release 編譯 **0 errors、0 warnings**；既有 40 項 ＋ 本次新增自測全數 `✓`；`UsageMeter.app` 巢狀簽章驗證通過。
4. **CI Dry-Run 與 Tag 發佈步驟（需使用者最終確認才推 Tag）**：
   - **步驟 A（程式碼推上 `main`）**：完成 Stage 1～4 commits 並 `git push origin main`，確認 GitHub Actions `Build` workflow 全綠。
   - **步驟 B（選用 Release Dry-Run）**：執行 `gh workflow run release.yml`，驗證遠端 secrets（`SPARKLE_PRIVATE_KEY`、`GEMINI_CLIENT_ID`、`GEMINI_CLIENT_SECRET`）齊備且能成功產出簽章 DMG 與 `appcast.xml` artifact（不影響線上正式版）。
   - **步驟 C（正式發佈 `v0.3.0`）**：經使用者明確指示發版後，執行：
     ```bash
     git tag v0.3.0
     git push origin v0.3.0
     ```
     由 `.github/workflows/release.yml` 自動發佈 GitHub Release `v0.3.0` 並將新 `BUILD_NUMBER` 的簽章 `appcast/appcast.xml` 寫回 `main`，隨後 `git pull --rebase` 同步回本機並更新 `/Applications/UsageMeter.app`。

---

## 4. 檔案異動對照表

| 檔案 | 對應規格 | 變更摘要 |
|---|---|---|
| `Sources/UsageMeter/Net.swift` | OPT-06 | `NSLock` 保護靜態 `ISO8601DateFormatter` 快取（`fromISO` / `toISOString`） |
| `Sources/UsageMeter/UsageStoreDependencies.swift` | OPT-04、05、06 | 新增 `BlockingDiscovery.runThrowing`、`codexFetch` 傳遞 `includeResetCredits` |
| `Sources/UsageMeter/MaintenanceNotifier.swift` | OPT-07 | `@preconcurrency import UserNotifications` 清零警告；通知文案改走 `Loc.tr` |
| `Sources/UsageMeter/Localization.swift` | OPT-01、02、07 | 新增 `menu.gemini.active`、`gemini.compact.idle`、`notify.maintenance.*` 三語字串 |
| `Sources/UsageMeter/Prefs.swift` | OPT-01、02 | 新增 `compactIdleGeminiCards`（含測試快照隔離）；確認 `gemini:__active__` 停用回退相容 |
| `Sources/UsageMeter/CodexProvider.swift` | OPT-05、06 | `callUsage` 與 `callResetCredits` 改 `async let` 並行、支援 `includeResetCredits` 短路、背景 `loadStore` |
| `Sources/UsageMeter/ClaudeProvider.swift` | OPT-06 | `fetch()` 初始 `loadStore()` 移入 `BlockingDiscovery.runThrowing` |
| `Sources/UsageMeter/GrokProvider.swift` | OPT-06 | `fetch()` 初始 `loadStore()` 移入 `BlockingDiscovery.runThrowing`；共用 `Date.toISOString` |
| `Sources/UsageMeter/GrokBotProvider.swift` | OPT-06 | `fetch()` 磁碟掃描移入 `BlockingDiscovery.runThrowing` |
| `Sources/UsageMeter/LocalStoreWatcher.swift`（新增） | OPT-03 | 輕量 `O_EVTONLY` 目錄監聽（Grok Bot 快取目錄與已知 `.codex*` 憑證目錄＋`auth.json` 指紋過濾） |
| `Sources/UsageMeter/UsageStore.swift` | OPT-01、03、04、05 | `activeGeminiMenuID` 與 `all` 主力口徑、`Timer.tolerance`、`resetsAt` 到期單發補抓＋60s 冷卻、掛載 `LocalStoreWatcher` |
| `Sources/UsageMeter/MenuView.swift` | OPT-02 | 備用 Gemini 帳號單行緊湊微卡片（點擊展開／收合、支援 `CardStructure` 與原位數值更新閉包） |
| `Sources/UsageMeter/SettingsView.swift` | OPT-01、02、05 | `menuWindowUsage` 支援 `gemini:__active__`、新增備用帳號收折開關、開啟重置數量時補抓 |
| `Sources/UsageMeter/PanelLayoutSelfTests.swift` | 測試 | 新增選單列跟隨、緊湊卡片布局／展開／不截斷與新增三語字串測試 |
| `Sources/UsageMeter/PerformanceSelfTests.swift` | 測試 | 新增緊湊卡片原位更新 0 重建、`resetsAt` 補抓與防迴圈、Codex 雙 API 並行與短路、watcher 指紋過濾測試 |
| `CHANGELOG.md`、`README.md` | OPT-08 | 整理 `v0.3.0` 發行紀錄與功能／指令文件更新 |

---

## 5. 分階段實作順序（建議每階段獨立 Commit）

| 階段 | 納入項目 | 驗收重點 |
|---|---|---|
| **Stage 1** | **OPT-06、OPT-07**（底層清理與零警告） | Debug / Release 建置 **0 warnings**；ISO8601 解析與三語系自測通過 |
| **Stage 2** | **OPT-04、OPT-05**（省電排程與網路並行） | `Timer.tolerance` 生效；`resetsAt` 補抓（含手動模式隔離與 60s 冷卻）及 Codex 並行／短路單元測試通過 |
| **Stage 3** | **OPT-01、OPT-02、OPT-03**（多帳號體驗與本機監聽） | `gemini:__active__` 與 `all` 主力口徑、備用卡片收折／點擊展開（維持 0 次多餘重建）、Grok Bot / Codex `auth.json` 精準監聽測試全過 |
| **Stage 4** | **OPT-08**（文件整理與本機重新打包） | `CHANGELOG.md` 與 `README.md` 更新完成，全量 `--self-test` 通過並 `./package.sh` 更新本機 App；待使用者確認後再推 `v0.3.0` tag |

---

## 6. 離線自動化測試矩陣（新增 N01 ～ N12，禁碰真實網路／憑證）

所有新測試均須在 `--self-test` 中離線執行，使用注入之 `UsageStoreDependencies`、暫存目錄與測試專用 `UserDefaults` suite：

| ID | 測試案例 | 預期結果 |
|---|---|---|
| **N01** | 2+ 個 Gemini 帳號（A=100% 非使用中，B=14% `isActiveAccount=true`），測試 `menuProvider = "gemini:__active__"`、`"all"`、`"gemini"` | `"gemini:__active__"` 回傳 `14%`（且指定 `menuBucketKey` 時回傳 B 對應桶；缺桶安全回退 B 最高且不洗掉 `menuBucketKey`）；`"all"` 對 Gemini 只取 B（與其他啟用家取 max，不被已切走的 A=100% 卡死）；`"gemini"` 維持回傳全池最高 `100%` |
| **N02** | `menuProvider = "gemini:__active__"` 下模擬 `aisw` 切換使 C（`5%`）變為 `isActiveAccount=true`；另測全部 Gemini 皆無 active/live 標記 | 選單列百分比自動更新為 `5%`；若全無 active/live 標記則安全回退排序首筆（`"all"` 回退全納入），不回傳 `nil` |
| **N03** | 開啟 `compactIdleGeminiCards = true`，注入 1 個使用中 Gemini（4 桶）、1 個有錯誤備用 Gemini、3 個無錯誤備用 Gemini（含 0% 與 100%） | 使用中與有錯誤卡片維持完整展開；3 個無錯誤備用帳號收折為單行緊湊卡片（高度顯著低於完整卡，總面板高度下降），100% 備用卡仍以紅字顯示 `100%` 且 `[切換]` 按鈕與寬度不裁切（`maxX <= 320`） |
| **N04** | 緊湊卡片點擊展開／再點擊收合，以及在緊湊態下連續更新 bucket 百分比 50 次 | 點擊標題區可獨立展開／收合單張卡片並正確更新面板高度，點擊 `[切換]` 不誤觸展開；緊湊態純數值更新 `cardCreate == 0`、`panelLayout == 0` |
| **N05** | 暫存目錄模擬 Grok Bot `sand-client-persistence` 寫入新 `weekly-usage.cache` blob | `LocalStoreWatcher` 去抖後自動觸發單次 `.grokBot` 本機重讀並更新百分比；`skipInitialRefresh == true` 時 0 個監聽器啟動 |
| **N06** | 暫存 `.codex` 目錄先寫入無關 `history.jsonl`，再修改 `auth.json` | 寫入無關檔案 **0 次** Codex API 呼叫；修改 `auth.json` 去抖後觸發 **1 次** Codex 刷新；`stop()` 後所有 FD 完整釋放 |
| **N07** | `resetsAt` 到期補抓：注入 `pollInterval = .thirtyMin`、高用量桶 `resetsAt = now + 20s` | `nextResetWakeupCandidate` 回傳 `(provider, resetsAt + 5s)`；觸發時僅刷新該單一 provider，不觸發其他 4 家 |
| **N08** | `resetsAt` 保護邊界：`pollInterval = .manual`、`.grokBot`、處於 429 `backoffUntil` 內、或剛在 60s 內觸發過補抓 | `manual`／`.grokBot`／backoff 內皆不排程；重複未推進之 `resetsAt` 受 60s 冷卻保護，不形成重試迴圈 |
| **N09** | Codex 單帳號 mock：`callUsage` 與 `callResetCredits` 各延遲 80ms，分別測 `showCodexResetCredits = true` 與 `false` | `true` 時兩請求並行（總耗時明顯小於串行 160ms，peak overlap == 2）且帶出重置徽章；`false` 時 `callResetCredits` 呼叫次數為 **0** |
| **N10** | Codex 首輪 `callUsage` 回 `401`，續期成功後重試 | 僅執行 1 次 `refreshAndPersist`，重試後主用量與重置徽章均正確回傳 |
| **N11** | `Date.fromISO` 與 `Date.toISOString` 跨多執行緒並行呼叫 500 次（含帶小數秒、不帶小數秒、非法字串） | 0 crash、0 資料競爭，解析結果與舊版完全一致 |
| **N12** | 三語系（`zh-Hant` / `ja` / `en`）完整性檢查與 Release 建置警告檢查 | 新增之 `menu.gemini.active`、`gemini.compact.idle`、`notify.maintenance.*` 三語皆非空且不含 fallback key；`swift build -c release` 輸出 **0 warnings** |

---

## 7. 可直接交付 Agent／Codex 的執行指令

> 請依 `OPTIMIZATION_SPEC_20261206.md` 按 §5 Stage 1 → Stage 4 順序分階段實作並獨立 commit：
> 1. **Stage 1（OPT-06、OPT-07）**：快取執行緒安全的 `ISO8601DateFormatter`、將單槽 `loadStore`／本機快取讀取移入 `BlockingDiscovery.runThrowing`，並以 `@preconcurrency import UserNotifications` 與 `Loc.tr` 消除 `MaintenanceNotifier` 編譯警告及完成三語系化，確認 `swift build -c release` 達 **0 warnings**。
> 2. **Stage 2（OPT-04、OPT-05）**：補上 `Timer.tolerance`、實作 `resetsAt + 5s` 單發到期補抓（嚴格排除 `manual` 模式、`.grokBot` 與 `backoffUntil`，並附 60s 冷卻防迴圈），以及將 `CodexProvider` 的 `callUsage` 與 `callResetCredits` 改為 `async let` 並行並在 `showCodexResetCredits == false` 時跳過第二支 API。
> 3. **Stage 3（OPT-01、OPT-02、OPT-03）**：新增選單列 `gemini:__active__`（「Gemini(使用中)」動態跟隨，支援窗口選擇）並對齊 `menuProvider == "all"` 的多帳號 Gemini 主力口徑；新增 `compactIdleGeminiCards` 備用帳號單行緊湊微卡片（支援點擊展開／收合與 `CardStructure` 原位數值更新，預設 `false` 不影響既有布局測試）；新增 `LocalStoreWatcher` 監聽 Grok Bot 快取目錄與已知 `.codex*` 目錄（以 `auth.json` 指紋過濾無關寫入，嚴禁監聽 `$HOME` 根目錄，測試模式零啟動）。
> 4. **Stage 4（OPT-08）**：補齊 N01～N12 離線自我測試，確認既有 40 項 ＋ 新增 12 項 `--self-test` 於 Debug 與 Release（使用 `--scratch-path "$HOME/Library/Caches/usagemeter-build"`）全數通過且 **0 warnings**；更新 `CHANGELOG.md`（歸檔 `0.3.0`）與 `README.md`，執行 `./package.sh` 完成簽章驗證並更新 `/Applications/UsageMeter.app`。**注意：停在推送 `v0.3.0` tag 之前向使用者回報，待使用者確認後再打 tag 觸發正式 Release。**
