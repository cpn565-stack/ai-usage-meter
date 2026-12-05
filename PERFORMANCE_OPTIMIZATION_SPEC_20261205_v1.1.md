# AI Usage Meter｜效能優化實作規格書

| 欄位 | 內容 |
|---|---|
| 文件版本 | v1.2（對齊本機 12/03 新版 UI 工作樹、納入 2 項現存隱藏 Bug 修復與實作銜接細節；原檔名保留 v1.1 供參照） |
| 日期 | 2026-12-05 |
| Repository | [cpn565-stack/ai-usage-meter](https://github.com/cpn565-stack/ai-usage-meter) |
| 程式碼基準 | 本機 `main @ b33078225da405f8a37cda8f90a00c6312da7ac9`（已完成 Stage 0：在原 `f7346b4` 上獨立 commit 12/03 新版 UI `UI_REFRESH_SPEC_20261203.md` 與 `UI_COLOR_SURFACE_SPEC_20261203.md`） |
| 上游規格 | [OPTIMIZATION_SPEC_20261125.md §2.4–2.6](https://github.com/cpn565-stack/ai-usage-meter/blob/f7346b4871ae209351cc648c11c43f03af764da9/OPTIMIZATION_SPEC_20261125.md#L111-L176)（OPT-06／07／08）、`UI_REFRESH_SPEC_20261203.md`、`UI_COLOR_SURFACE_SPEC_20261203.md` |
| 適用環境 | macOS 13+、SwiftPM（Swift tools 5.9）、AppKit、Combine、Apple Silicon；主要驗收機 M1 Max／32 GB |
| 本次交付 | 效能改善規格、螢幕自適應面板高度（PERF-09）、本機新版 UI 銜接規則、實作順序、測試案例、量測方法與發版門檻；不包含實際程式碼變更 |

> **核心目標：選單列面板點一下就出現，並在螢幕容許的範圍內盡可能完整顯示用量。** 資料刷新可慢，介面不能卡；維持原有五家來源、多帳號、顯示設定、安全機制及刷新頻率，不以刪減功能或降低更新頻率換取速度。

**v1.1 修訂摘要（2026-12-05）：** 新增 PERF-09，取代原 PERF-07 中保留固定 `listMaxHeight=460` 的條款。同步更新架構原則、量測指標、檔案對照、實作階段、T21–T26、實機 benchmark、發版 gate 及 Codex 執行指令。其餘 v1.0 規格保留。

**v1.2 修訂摘要（2026-12-05 晚間）：** 完成本機工作樹實地核對，確認工作區已有約 3,000 行尚未 commit 的 12/03 介面與色彩改版（`panelWidth=320`、`barLabelWidth=86`、`Theme.swift`、`MenuBarRenderer.swift`、`AccountCardView` 微卡片、`attentionHost` 頂部 ≥90% 注意橫幅、`AppearanceMode` 與 D2 Popover 啟用態材質鎖定）。據此增補：(1) **Stage 0 前置基準 commit 要求**；(2) **PERF-09 `fixedH` 納入 `attentionBlockH`**；(3) **PERF-01/02 對齊 `MenuBarRenderer` 整數百分比去重與 `enforceActivePopoverSurface()` 材質鎖定**；(4) **PERF-07 採 Header 快速路徑＋Slot 級 `Equatable` 卡片快照比對＋Layout Signature 快取**；(5) **一併根治靜態審查新抓出的 2 個現存隱藏 Bug**（`Prefs.effectiveEnabled` 空桶誤覆寫成永久全關、`UsageStore.refreshCodex` 非 `ProviderError` 離線錯誤誤走成功分支清空舊值並誤設成功時間）。

---

## 1. 問題定義與成功條件

### 1.1 現況

使用者回報：點擊 macOS 選單列的 UsageMeter 圖示後，約出現 3 秒旋轉彩球，然後才顯示／恢復操作。這是主觀觀察，尚非 signpost 或 Instruments 實測；不能據此斷定 CPU、記憶體耗用或某個函式是唯一根因。

本 App 已由 SwiftUI MenuBarExtra 改用原生 AppKit NSStatusItem + NSPopover；已有 URLSession 非同步網路請求、Gemini 背景探索、部分增量同步及 Keychain 快取等改善。現階段不需重寫框架。靜態原始碼顯示最重要的風險在：主執行緒同步檔案探索、全量 UI 重建、隱藏視窗持續渲染、Combine 更新放大、讀取 Prefs 時的發布副作用，以及不同來源串行刷新。

使用者補充回報（2026-12-05 21:54 截圖）：兩個 Codex 帳號及多個 Gemini 帳號顯示至一半就需向下捲動，使用者指出螢幕下方仍有空間。經核對本機工作樹，截圖對應本機已完成但尚未 commit 的 12/03 介面與色彩改版（`MenuView.swift` L4–5 為 `panelWidth = 320`、`listMaxHeight = 460`，L411 以 `min(max(stackH, 1), listMaxHeight)` 限制清單）。故應取消固定 460 pt 上限，改依觸發選單列所在螢幕、實際可用空間（扣除 Header、動態注意橫幅 `attentionHost`、分隔線與 Footer）及內容自然高度計算。**實作前必須先將本機工作樹的 12/03 新版 UI 獨立 commit，嚴禁用 GitHub `f7346b4` 舊版畫面覆蓋現有微卡片與語意色彩樣式。**

### 1.2 指標與驗收目標（PERF-00）

定義如下；所有時間使用 monotonic clock（如 DispatchTime 或 signpost interval），不以牆上時鐘計算。

| 指標 | 建議目標（M1 Max，Release build） | 量測口徑 |
|---|---|---|
| Warm open，已有資料、一般負載 | **p95 ≤ 100 ms，p50 ≤ 50 ms** | 真實點擊事件至首個可見且可操作的面板；不可只測 show() 返回 |
| Warm open，刷新進行中／資料超過 60 秒／離線 | **p95 ≤ 150 ms**；個別樣本 ≤ 250 ms | 同上；模擬 API 等待 25 秒仍應能開啟、關閉及捲動 |
| 首次開啟，尚無資料 | p95 ≤ 250 ms（App 已啟動、status item 已可點擊） | 顯示骨架或 placeholder，不能等待登入、掃描或網路 |
| 系統彩球及 UI 無回應 | 驗收情境 0 次 | 真實 UI 操作與 Time Profiler / Hangs；不以單一 CPU 數值替代 |
| 隱藏 Popover／關閉 Settings 的 UI 重建 | 各 0 次 | 隱藏期間的 rebuild / row allocation / layout 計數，不含明確測試 probe |
| 相同顯示快照 | 0 次 row rebuild、0 次 resize | 相同語意資料或僅刷新 timestamp；header 可更新 |
| 單批變更的 render | 同一批事件最多 1 次 render flush；連續 burst 節流上限約 20 Hz | 50 ms 合併窗；不得永久延後，最後一筆必須呈現 |
| 主執行緒 I/O | 開啟、重建、設定畫面讀取路徑 0 次同步檔案／Keychain／外部 Process 探索 | 靜態檢查 + Time Profiler call tree；不把 I/O 移到 MainActor Task 就當作完成 |
| 閒置 CPU | 平均 < 0.5%，5 分鐘無操作／無刷新區間 | Activity Monitor 或一致的 process sampling；以單核心 100% 為口徑 |
| 常駐記憶體 | 建議 physical footprint ≤ 80 MB；相同 fixture 下不高於 baseline 的 110%，以兩者差異說明 | 5 分鐘穩定後，另記錄 100 次開關後 footprint；排除短暫刷新峰值，監測是否持續成長 |
| 自適應面板高度 | 清單自然高度可容納時，全部顯示、無需捲動；超出時只捲動清單，header/footer 固定可見 | 依觸發螢幕可用 frame；內容／螢幕相同時 0 次多餘 resize；不得犧牲 open p95 |
| 刷新完整耗時 | 獨立 Provider 並行後接近最慢來源，而非各家相加；固定 mock 測試見 §7 | 另外記錄首家結果耗時與每家結果耗時，不與面板開啟時間混用 |

若原本 3 秒觀察經實測成立，warm open 100 ms 代表約 96.7% 延遲縮減（30 倍速度）；這是目標換算，不是已實現的效益。若實機無法達標，須提供 trace、實測數據與剩餘瓶頸，不可僅因 self-test 通過就宣稱完成。CPU／記憶體是初始工程預算，可依實測與 Sparkle/系統開銷提出有證據的調整；互動延遲是主要發版門檻。

---

## 2. 基準程式碼盤點與舊規格承接

以下同時標註本機現行工作樹（含 12/03 UI Refresh 未提交變更）之實地核對結果與行號。

| 原規格 / 新需求 | 基準狀況（本機工作樹核對結果） | 新規格 ID |
|---|---|---|
| OPT-06：跨 Provider 並行 | 未完成。`refreshAll`（`UsageStore.swift` L137–150）仍逐家串行 `await`；Codex/Gemini 各自的多帳號抓取已使用 TaskGroup。 | PERF-05 |
| OPT-06：失敗保留用量（含現存 Codex 隱藏 Bug） | 部分完成。Gemini 已保留既有 buckets/plan；Codex 的 `refreshCodex`（`UsageStore.swift` L260–275）仍用 `CodexProvider.failed()` 空桶當 failure base，**且非 `ProviderError`（如 `URLError` 斷線／逾時）回傳 `error = nil`，會誤走成功分支洗空舊 buckets、誤寫 `lastSuccessfulRefresh = Date()` 並清掉 backoff**。 | PERF-06 |
| OPT-06：喚醒 | 已有 3 秒可取消 debounce、observer 清理；保留，不重寫。全來源網路失敗後一次延遲重試待驗證／補齊。`skipInitialRefresh` 目前仍會執行 L61–64 的 timer 訂閱與 reschedule，須修正測試隔離。 | PERF-06、08 |
| OPT-06：Grok retry/timeout | Net 基準 timeout 為 25s。`GrokProvider.swift` L209–215 空殼重試尚未加延遲，按需求補可取消 600ms sleep 及 timeout 預算；不是彩球的直接修復。 | PERF-06 |
| OPT-07：Prefs 純讀取（含現存空桶清空 Bug） | 未完成。`Prefs.swift` L205–232 `effectiveEnabled` 會直接修改 `@Published` 的 `seenBuckets`、`enabled` 並寫入 UserDefaults；**且當傳入空 `buckets`（如初始 placeholder）時，L219 `kept.isEmpty` 成立會把既有儲存覆寫成空陣列 `[]`，導致後續被 L217 誤判為「手動全關」而永久消失**；L240 `toggle` 亦未納入 `enabled[legacy]`。 | PERF-03 |
| OPT-08：Settings 隱藏時不 rebuild | 未完成。`SettingsView.swift` L25–45 視窗常駐（`isReleasedWhenClosed = false`）、三個訂閱無可見性閘門仍重建整棵視圖樹，且 L238 同步呼叫 `CodexProvider.discover()`。 | PERF-02、04 |
| OPT-08：背景帳號探索 | 部分完成。Gemini `refreshGemini` / `performSyncGeminiFromDisk` 已 detached；但 Codex `refreshIfStale`（L121）、`refreshCodex`（L223）、啟動 `seedCodexPlaceholders`（L498）、`seedGeminiPlaceholders`（L513）及 Settings rebuild（L238、L261）仍同步掃磁碟。 | PERF-04 |
| OPT-08：其他 UI 安全 | 新版 `InteractiveTintBoxView.mouseUp` 與 `FooterActionButton.mouseUp` 已檢查 `bounds.contains(pt)`；`MaintenanceNotifier` 與其他安全規則維持不退化。 | 回歸 guardrail |
| 新：Popover 打開就 rebuild | `MenuView.swift` L200–204 `viewWillAppear` 直接呼叫 `rebuild()`，清除並重建 `attentionHost`、所有 `AccountCardView`（含漸層與圖塊 layer）、`footerStack` 與兩輪 Auto Layout。 | PERF-01、07 |
| 新：Popover 隱藏仍重建 | `MenuView.swift` L183–198 共 **9 個訂閱**（含 `accessibilityDisplayOptionsDidChangeNotification`）沒有可見性閘門；載入後即使關閉仍排程完整 `rebuild()`。 | PERF-02 |
| 新：Combine 更新放大 | 每次狀態發布都 `new Task` 到 MainActor；每個帳號與多個欄位連續更新，加上 `Prefs.effectiveEnabled` 反向寫回觸發二次 `objectWillChange`，形成 render storm。 | PERF-02、03、07 |
| 新：選單列與 aisw 熱路徑 | `App.swift` L58–75 每次通知都透過 `MenuBarRenderer.apply` 重建 SF Symbol `NSImage` 與屬性字串；`orderedUsages()` 多次排序、逐 bucket 重算偏好；`MenuView.swift` L55 `isAiswAvailable` 逐列同步掃 `$PATH`。 | PERF-02、04、07 |
| 新：面板高度固定上限 | 本機新版 `MenuView.swift` L4–5 為 `panelWidth=320`、固定 `listMaxHeight=460`，L411 用 `min(max(stackH, 1), listMaxHeight)` 限制清單，未使用觸發螢幕之 `NSScreen.visibleFrame`。 | PERF-09 |

### 2.1 主要程式碼證據（對齊本機 12/03 UI 工作樹行號）

- `Sources/UsageMeter/App.swift` L20–105：App 啟動、status item、3 個外觀監聽、2 個選單列標題訂閱（呼叫 `MenuBarRenderer.apply`）、`togglePopover()`（含 D2 啟用態鎖定 `NSApp.activate` + `makeKey()` + `enforceActivePopoverSurface()`）；`Task { await store.refreshIfStale(60) }` 繼承 `@MainActor`，其中同步探索仍在主執行緒執行。
- `Sources/UsageMeter/MenuBarRenderer.swift` L50–58：`MenuBarRenderer.apply(to:percent:)` 每次重建五段儀表指針 SF Symbol 與 `NSAttributedString`。
- `Sources/UsageMeter/MenuView.swift` L4–23、L183–204、L258–423：`panelWidth = 320`、`listMaxHeight = 460`、`barLabelWidth = 86`；9 個無閘門訂閱與 `viewWillAppear()` 無條件 `rebuild()`；清除重建 `attentionHost`（≥90% 注意橫幅）、`providerStack` 所有 `AccountCardView` 與 `footerStack`；`updateContentSize()` 先將 `scrollHeight.constant = 1`，量測 `attentionBannerView`、逐列 `fittingSize`、再套回 `min(max(stackH, 1), listMaxHeight)`。
- `Sources/UsageMeter/MenuView.swift` L55、L718 與 `Sources/UsageMeter/GeminiProvider.swift` L769–801：`isAiswAvailable` 逐列重複對 `$PATH` 執行同步 `FileManager` 存在與可執行檢查。
- `Sources/UsageMeter/SettingsView.swift` L25–45、L90–193、L237–268：設定視窗關閉後常駐不釋放，3 個訂閱無 `isVisible` 閘門即觸發 `rebuild()`，並在主執行緒同步呼叫 `CodexProvider.discover()` 與首次 Gemini 磁碟 fallback。
- `Sources/UsageMeter/UsageStore.swift` L38–150：啟動同步 seed、`skipInitialRefresh` 未隔離之 `reschedule`（L61–64）、喚醒、`refreshIfStale` 同步探索 Codex（L121）及串行 `refreshAll`（L141–147）。
- `Sources/UsageMeter/UsageStore.swift` L222–278：`refreshCodex` 主執行緒探索、以 `CodexProvider.failed()` 空桶為錯誤基底，以及 L262–275 非 `ProviderError` 誤走成功分支之隱藏 Bug。
- `Sources/UsageMeter/UsageStore.swift` L286–460：既有 Gemini 增量同步、`pendingGeminiDiskSync` 與錯誤保留路徑，不可回歸；部分無變動賦值仍可能發布。
- `Sources/UsageMeter/CodexProvider.swift` L141–173、L211–257：掃描家目錄 `contentsOfDirectory`、讀取 `auth.json`、解析 JWT、canonical home 去重。
- `Sources/UsageMeter/Prefs.swift` L205–243：`effectiveEnabled` 讀取觸發寫入與 `objectWillChange`、空 `buckets` 誤覆寫 `enabled` 為 `[]`，以及 `toggle` 未納入 `enabled[legacy]`。
- `Sources/UsageMeter/UsageStore.swift` L558–700：`orderedUsages()`、排序（`geminiUsageScore` 反覆呼叫 `enabledBuckets`）及可見帳號計算反覆執行。
- `Sources/UsageMeter/Net.swift` L26–35：使用 `URLSession.shared.data(for:)`，等待網路本身是非同步，不應直接等同 UI 阻塞。

---

## 3. 目標架構與不可違反的原則

```mermaid
flowchart TD
    CLICK[點擊 Status Item] --> VIEW[立即顯示已快取面板／placeholder]
    CLICK --> INTENT[送出非阻塞刷新意圖]
    TIMER[Timer / Wake / Watcher / 手動] --> INTENT
    INTENT --> COORD[Refresh Coordinator：去重、節流、取消與並行上限]
    COORD --> IO[背景探索、網路、JSON、憑證及檔案 I/O]
    IO --> STORE[MainActor：驗證世代、合併結果、維護 prefs]
    STORE --> SNAP[顯示快照與語意 diff]
    SNAP --> MENU[選單列：必要時才變更標題]
    SNAP --> GATE{視窗是否可見}
    GATE -->|否| DIRTY[只記最新快照／dirty flag]
    GATE -->|是| RENDER[合併 render，局部更新 row]
    DIRTY -->|再次開啟| VIEW
```

1. MainActor 只負責 AppKit、狀態整合和小量顯示運算；阻塞性 I/O、憑證讀取、外部 Process 與重解析不得出現在互動熱路徑。`Task {}` 和 `async` 不等於背景執行，需確認 actor isolation 及 executor。
2. UI 不依賴刷新完成；已有快取立即顯示，沒有快取則顯示 placeholder。資料是否 stale、loading、failed 與面板可否操作必須是獨立狀態。
3. 保留既有 AppKit、NSPopover、寬度、視覺樣式及多語系；唯一新增高度行為是 PERF-09 的螢幕自適應，不改 API endpoint、帳號 canonical 去重、憑證存放規則、OAuth 權限或更新頻率來達成效能目標。
4. 網路更新仍逐來源呈現，不能改成等最慢 Provider 完成才發布。所有快照與排序使用穩定 ID；UI 從純讀取 view model 建構，render 不寫入 Store/Prefs。
5. 先做可量測的最小修正，再做局部 row diff 及跨來源並行。不要在同一 commit 混入安全、UI 風格、功能或發版流程的大型重構。

---

## 4. P0：先消除開啟卡頓及無效 UI 工作

### PERF-00｜加入低負擔量測及取得 baseline

**優先度：P0，先於其他修改。**

新增 `PerformanceMetrics.swift`（或同等小型模組），以 `OSLog` / `os_signpost` 記錄以下 interval / event：

| Signpost 名稱（建議） | 範圍 |
|---|---|
| `PopoverOpen` | status action entry → 真實畫面可見並可處理事件（另記 `show` 返回、`viewDidAppear` / popover didShow、下一次 run loop） |
| `PanelRender` / `SettingsRender` | UI 更新開始至結束，另記 full/incremental、row count、visibility |
| `PanelLayout` | 強制 layout 與 fitting 計算，含 resize 次數 |
| `Discovery` | 各來源探索；記錄是否 off-main、耗時與帳號數 |
| `RefreshRound` / `ProviderRefresh` | 刷新觸發原因、等待與抓取耗時、結果類別 |
| `RenderScheduled` / `RenderCoalesced` | 通知數、render flush 數及被合併次數 |

測試模式提供 counters：full rebuild、row create/update/remove、resize、隱藏重建、Prefs writes、API/discovery calls、in-flight concurrency。不得在正式版每次 draw 都輸出文字 log；詳細計數僅 debug／環境變數開關／benchmark 模式開啟。禁止記錄 email、token、auth JSON、完整家目錄路徑或 Keychain 內容。

真實 click-to-visible 需另以 Instruments、可用的 accessibility UI harness 或錄影佐證；signpost 的 action-to-didShow 不等於 OS 真實首幀，應分開報告。先對 baseline 執行 §7 量測再修正，使用同一份 fixture、同機、同版本 macOS、同 Release 編譯設定。

### PERF-01｜Cache-first Popover 開啟路徑

**檔案：`App.swift`、`MenuView.swift`、`UsageStore.swift`。**

- `togglePopover()` 保留原本關閉行為；開啟時以既有視圖及最新記憶體顯示快照立即 `popover.show(...)`，再排程 refresh intent，不等待刷新、Keychain、帳號探索或外部 Process。
- 以 lightweight placeholder 初始化面板，App 啟動後於可控的 run-loop idle 時預備 AppKit skeleton／初始 layout；不得為預建而阻塞 status item 出現。首次開啟也應可顯示，不要求已有真實用量。
- `viewWillAppear` 不再無條件全量 `rebuild()`。如果顯示快照未變，重用整棵 view tree；若已 dirty，先顯示快取或 placeholder，再於合適的 UI pass 套用最新快照；避免過時狀態被誤認為最新。
- 快取只需記憶體中的已提交結果與顯示 model，無須在 P0 新增持久化磁碟 cache（若後續有跨程序啟動需求，另設安全規格）。
- 保留原有 click-to-refresh-if-stale 60 秒規則與新帳號發現能力；資料新鮮時的同步檢查改成背景、有節流的意圖，不能為了速度直接移除。
- 快速連點／立即關閉、外部 click dismiss、失去 active 等路徑都要一致維護顯示狀態。背景回傳結果不得自行重新打開面板。
- **保留本機新版 D2 穩定啟用態材質鎖定（不可退化）：** `App.swift` L91–103 為解決 `.accessory` app 點開時 `NSPopoverFrame` 掉入 `#4F4F4F` 未啟用暗灰材質並支援開啟即按快捷鍵（`⌘R / ⌘, / ⌘Q / Esc`），設有 `applyAppearance()`、`NSApp.activate(ignoringOtherApps: true)`、`makeKey()` 及下一個 runloop tick 補呼叫 `panel.enforceActivePopoverSurface()`。重構 `togglePopover()` 時必須完整保留此三道公開 API 保險。

示意（非可直接編譯 patch，實際方法依 controller lifecycle 調整）：

```swift
@MainActor
@objc private func togglePopover() {
    guard let button = statusItem.button else { return }
    if popover.isShown {
        closePopover()
        return
    }
    applyAppearance()
    let geometry = currentAnchorScreenGeometry(for: button)
    panel.prepareForOpenFromCachedSnapshot(geometry: geometry) // 有效快取／輕量 placeholder；無 I/O
    NSApp.activate(ignoringOtherApps: true)
    popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    popover.contentViewController?.view.window?.makeKey()
    panel.enforceActivePopoverSurface()
    DispatchQueue.main.async { [weak self] in
        guard let self, self.popover.isShown else { return }
        self.popover.contentViewController?.view.window?.makeKey()
        self.panel.enforceActivePopoverSurface()
    }
    store.requestRefresh(reason: .popoverOpened) // 同步只送意圖，不做主執行緒探索
}
```

`requestRefresh` 必須 quick return；真正重工作需切換至合適的 worker，不能只把原本同步探索包一層 `Task`。不得把 `prepareForOpen` 變成原本 `rebuild` 的新名稱。

### PERF-02｜可見性閘門、合併 Combine 訂閱、按需求更新

**檔案：`MenuView.swift`、`SettingsView.swift`、`App.swift`、`MenuBarRenderer.swift`；必要時新增 `RenderScheduler.swift`。**

現有 **9 個** panel subscriptions（含 `accessibilityDisplayOptionsDidChangeNotification`）、3 個 settings subscriptions、3 個 `App.swift` 外觀監聽及 2 個選單列標題 subscriptions 不應每次各自排一個完整 UI Task。改成共同 `scheduleRender(reason:)`（或合併 publisher 後統一排程），統一檢查 dirty flags 和 visibility。

#### 行為規格

| 狀態 | 訂閱回呼處理 | 渲染方式 |
|---|---|---|
| Popover 未開啟／未載入 | 更新最新語意快照或 dirty bit，不觸發 loadView | 0 次 UI rebuild、layout、resize |
| Popover 即將開啟 | lifecycle 提供 preparing/opening 狀態；使用最新可用快照 | 不等待 timer，不因九個初始 publisher 同步值而多次重建 |
| Popover 可見 | 同一短時間批次合併，一次 flush 讀取最新 model | header-only／incremental／必要的 structural rebuild |
| Settings 關閉 | 僅 dirty；不要為通知讀本機帳號 | 0 次 UI rebuild |
| Settings 重新開啟 | 如 dirty 就以 Store 的 discovery snapshot 重建一次 | 顯示現有資料，無背景 I/O 等待 |
| 選單列 status item（`MenuBarRenderer`） | 仍需常駐更新，但獨立 coalesce 並快取上一次渲染之四捨五入整數百分比 `Int?`（`nil` 或 `0...100`） | 若四捨五入後整數百分比未變，直接跳過 `MenuBarRenderer.apply`，零 SF Symbol `NSImage` 與 `NSAttributedString` 重建 |

- 採約 50 ms 合併窗（可用 pending Task 或 Combine throttle/latest）；不能使用無上限的純 debounce 使連續通知永遠無法顯示。首次顯示／使用者直接操作（例如切語系、切換按鈕狀態）可要求立即 flush，但仍需消除同批重複。
- 任一時間每個 controller 最多一個 pending flush。關閉時取消 pending flush／invalidate generation，保留 dirty；再次打開後抓最新版本，不讓舊 closure 覆蓋新畫面。
- `@Published` 的 willSet 發送時機：不要在 sink 當下讀尚未寫入的新 store 值；傳遞新快照或在批次結束後讀一致狀態。任何 render 不能反向改 Prefs 或 Store。
- 使用 `NSPopoverDelegate` + `viewWillAppear`/`viewDidDisappear` 或同等方式管理 lifecycle；Settings 由 window delegate/show/close 管理，避免單靠 `view.window != nil`（載入但不可見也可能成立）。
- 保留 self-test 用 `probeLayoutForTest()` 的顯式同步強制渲染能力；測試路徑和一般 hidden-render counters 分開，不能為通過 layout test 破壞 visibility gate。
- header loading、lastRefresh/lastSuccess、error count、更新時間變化不得觸發整列重建。footer 建立一次；語系變更只更新相關文字（必要時才重新 layout）。

### PERF-03｜Prefs 純讀取、一次性 reconcile（承接 OPT-07）

**檔案：`Prefs.swift`、`UsageStore.swift`、現有 Prefs/layout self-tests。**

建立兩個明確的 API：

- `effectiveEnabled(slotID:buckets:) -> Set<String>`：只計算，零 `@Published` 寫入、零 UserDefaults 寫入；也可保留原方法標籤以減少改動。
- `reconcileBuckets(slotID:buckets:)`：只有結果被 Store 接納、新 schema 需要遷移、使用者操作或測試 fixture 進入時才呼叫；算出新值後比較再提交，對相同輸入須 idempotent。排序輸出 keys，使儲存 deterministic。

#### 狀態規則

| 狀態 | 規定 |
|---|---|
| 沒有 saved preference | 依 defaultOn；記錄已見桶但不強迫建立不必要的 override |
| saved 是明確空集合 | 一律保留全關，不因刷新、新桶、語系或暫時錯誤重置 |
| 部分重疊 | 保留已選及使用者曾見但尚未回傳的 keys；新且 defaultOn 的桶自動加入；已見但關閉者不可復活 |
| 完全不重疊 | 區分真正 schema 遷移與暫時 fallback／空桶；既有規格要求真正遷移可回退 defaultOn，不能單憑一次空或不完整回應破壞設定 |
| 多帳號 legacy fallback | 第一次修改 slot 時沿用對應 provider 的 saved／seen 規則；不覆寫其他帳號的設定 |
| 空 placeholder 或抓取失敗 | **嚴禁進行破壞性遷移**：`reconcileBuckets` 開頭必須守衛 `guard !buckets.isEmpty else { return }`，修復現行 `Prefs.swift` L218–223 在 `buckets` 為空時因 `kept.isEmpty` 將既有 `enabled[slot]` 覆寫成 `[]`（導致後續被誤判為手動全關）的隱藏 Bug；`effectiveEnabled` 遇到空 `buckets` 時亦純回傳 `[]` 且不改狀態 |

實作 `toggle` 時須先呼叫一次 `reconcileBuckets(slotID: provider, buckets: buckets)`（確保未經 `UsageStore` 直接對 `Prefs` 操作的既有單元測試如 `testStaleSubsetReshowsNewBuckets` 完全相容），再把 `enabled[slot] ?? enabled[legacy]` 與有效顯示集合合併修改，保留 fallback 未回傳的 keys。但若本次使用者明確關閉全部可用細項，仍須正確處理顯式全關的語意，不可因歷史隱藏 key 而誤判；可依現有資料模型補充 migration/state 測試，避免直接套公式造成回歸。

每次 render 對每個 slot 只算一次 enabled set，不可逐 bucket 重做 `effectiveEnabled()`。偏好 reconcile 在一致 Store transaction 中完成；允許持久化必要變更，但不可在每次重繪寫入整份 JSON。若設計成延後儲存，需在退出前 flush，不能造成設定遺失。`effectiveEnabled` 重複呼叫 100 次不得發出任何 `objectWillChange`。

### PERF-04｜所有互動熱路徑的背景探索（承接 OPT-08）

**檔案：`UsageStore.swift`、`CodexProvider.swift`、`GeminiProvider.swift`、`SettingsView.swift`、`MenuView.swift`、`App.swift`。**

1. Codex：把 `refreshIfStale` 及 `refreshCodex()` 的 `CodexProvider.discover()` 移至共用背景 discovery worker。啟動 `seedCodexPlaceholders` 也不在 MainActor 同步掃家目錄。Settings 一律讀 `store.codexDiscovery`；必要時觸發背景更新，不能為空資料同步 fallback。
2. Gemini：保留 `discoverForApp` 已 detached 的路徑及現有 `AiswWatcher`、`pendingGeminiDiskSync`、metadata-only 零網路行為；移除啟動與 Settings 的同步磁碟 fallback。保留 file-only / Keychain opt-in 語意，不為偵測而引發授權視窗。
3. aisw binary：將 `isAiswInstalled` / PATH 檔案探測移至背景，在 store 內保存可用性；每次 render 讀 Bool。於啟動、合理 TTL（初始建議 60s）或使用者要求刷新時重新檢查；真正切換帳號時仍需驗證執行檔存在與原本輸入驗證。
4. Codex 帳號探索快取 TTL 初始建議 30s；已有 filesystem change 通知、手動刷新、喚醒、已知 credential/config 變動時可失效，否則短時間連點復用 discovery snapshot。加入 single-flight 以共用在途工作；首次探索不可阻擋 Popover。既有 freshness threshold 60s 不變，TTL 只限制探索成本，不限制資料刷新。若新增 Codex watcher，需處理 auth.json atomic rename、增刪 home、合併事件與 fd 清理；非 P0 必要，可先用 TTL + 強制刷新。
5. 背景 worker：可以用專用 utility queue 包裝同步 FileManager/Keychain 工作並以 continuation 返回，或經驗證適合的非 MainActor executor。對短小、可控同步工作可用 `Task.detached(priority: .utility)`；不可用 detached 捕獲並跨執行緒修改 AppKit、Prefs 或 Store。跨隔離傳遞不可變且 Sendable-safe 的 metadata／DTO；不可用 `@unchecked Sendable` 壓掉真實競態。阻塞性 I/O 避免占滿 cooperative executor。
6. 啟動 `AtomicSecureFile.convergeUserCredentialPermissions()` 及 watcher 初始化也須量測。若掃描明顯耗時，可搬到 worker，但所有 credential access 必須等待相應安全準備完成；status item 可以先顯示，不可以先讀未完成安全收斂的憑證。保留既有安全寫回鎖和順序。
7. 探索成功後在 MainActor 確認啟用狀態、generation、account keys 仍有效再提交。若背景結果過期或來源已停用，忽略該結果；不得讓晚到結果復活已停用的 provider／帳號。
8. 既有測試 `aiswInstalledOverrideForTest` 與測試 discovery fixture 繼續可用，且 fixture 不查本機 PATH、帳號或 Keychain。

**P0 完成定義：** 真實 click-to-visible 達到 §1.2 互動門檻；隱藏視窗零 UI 重建；Prefs 純讀；互動路徑不做同步帳號／aisw 探索；現有功能與 layout self-tests 通過。P0 若未達標，以 PERF-00 trace 決定下一步，優先解決熱路徑，不先改網路 timeout。

---

## 5. P1：刷新韌性及局部渲染

### PERF-05｜跨 Provider 並行刷新與單一協調器（承接 OPT-06）

**檔案：`UsageStore.swift`，必要時新增 `RefreshCoordinator.swift`。**

- 將 `refreshAll` 由串行迴圈改為 structured concurrency / TaskGroup，獨立的 Claude、Codex、Gemini、Grok、Grok Bot 同時進入刷新協調器，結果各自可提交；不可等整輪完成才更新 UI。
- 既有 Codex/Gemini 多帳號 TaskGroup 保留或改成共用 bounded scheduler。初始建議全域同時抓取上限 6 個 account/network fetch；每個多帳號 provider 上限 3 個（可由 fixture 與實測調整）。限制的是實際 fetch 工作，不能在持有全域 permit 的父 provider 下再讓子任務等待同一組 permit，避免 deadlock。
- `isRefreshing` 表示整輪／使用者可見的 active refresh，`inFlightProviders` 與 per-slot 狀態保證同 provider/slot 不重複抓。整輪重入、manual、timer、wake、watcher、popover open 的同時觸發要 join / coalesce；需要重新讀最新 metadata 時標記 pending，不能吞掉新增帳號事件。背景刷新期間使用者手動刷新應 join 或排一輪合理補抓，不可無限並發。
- 快照化啟用 providers / accounts / Keychain policy；偏好中途變化可取消或 invalidate 舊工作，commit 時重新核對 generation 與偏好。對單家手動／增量刷新也適用。
- 保留每 slot 的 429 backoff 與既有 token refresh mutex；不要跨來源共用會導致無關來源被鎖住的 credential lock。審查 Provider 靜態 mutable state、共享 cache、備份及寫回順序，驗證並行不導致 refresh token 競態；維持相同 canonical credential key 的寫入序列化。
- 每家結果回來就交給 MainActor 小量 transaction（§6），不做同步 I/O。`defer` 或等價路徑確保成功、失敗、取消時的 refreshing / permit / in-flight 清理；不要由舊一輪清掉新一輪的 flag。
- 保留原本 10 分／30 分／手動模式，及原有啟動、喚醒、點開刷新行為。不要悄悄縮短輪詢來增加 API 壓力。

建議採用 typed refresh reason，例如 `.startup`, `.poll`, `.popoverOpened`, `.manual`, `.wake`, `.diskChanged(provider)`，共用 freshness policy 與 metrics。`lastRefresh`（嘗試／整輪結束）與 `lastSuccessfulRefresh`（成功資料時間）須分離，避免整輪失敗仍顯示資料剛成功更新；若新增 per-slot success timestamp，須保留既有 UI 標籤並正確呈現 stale/error。

### PERF-06｜錯誤保留、timeout 與喚醒（承接 OPT-06）

**檔案：`UsageStore.swift`、`Net.swift`、`GrokProvider.swift`；必要時 Provider 測試。**

- Codex `refreshCodex` 的 failure base 改用 `results[slot] ?? placeholder`，而非 `CodexProvider.failed()` 清空 buckets 的結果。**同時必須修復現行 `UsageStore.swift` L262–275 的隱藏 Bug**：現行 `catch` 對非 `ProviderError`（如 `URLError` 離線／逾時）回傳 `(slot, failedUsage, nil)`，導致外層 `for await` 因 `error == nil` 誤走成功分支，不僅洗空舊 buckets，還錯誤寫入 `lastSuccessfulRefresh = Date()` 並清除 `backoffStep`/`backoffUntil`。應比照 `GeminiFetchOutcome` 改為明確的結果 enum（`.success` / `.providerError` / `.otherError`），對 typed `ProviderError` 和一般 `Error` 均保留最後成功用量、plan、planAccessory、帳號標籤及既有 `lastSuccessfulRefresh`，僅更新 `error` 和 attempt time。Gemini 已有相近行為，保留並回歸測試。
- 單家失敗不影響其他家；401/429、離線、timeout、解析錯誤分開分類。原有 429 backoff 不被 UI 開啟、重複通知或無關 provider 刷新繞過；真正 credential 變動才依既有政策清除相關 backoff。保留 MaintenanceNotifier 行為但不得通知風暴。
- 保留 `scheduleWakeRefresh()` 現有可取消 3 秒睡眠；它是非阻塞防抖，不是 3 秒彩球的證據。若喚醒後所有本輪啟用的**連網**來源均因網路 transport error 失敗，10 秒後排一次補抓，exclude local-only Grok Bot、disabled、backoff-skipped 或非網路錯誤；新輪/退出取消舊重試，不無限重試。
- 保留 Net 的非同步 URLSession；先量測每 endpoint 的延遲/重試。舊規格建議單次 request timeout 約 15 秒（基準為 25 秒），可作為可配置預設候選，但先驗證慢網路、OAuth refresh 及 fallback 正確性再調整。網路 timeout 不是 UI latency 的替代手段；避免用過短 timeout 造成正常請求失敗。必要時依 endpoint 設獨立預算。
- 檢查 Grok null billing 空殼重試路徑，若尚未有延遲，在確認安全重試語意後用可取消 `Task.sleep` 約 600ms 再重試；不得用 `Thread.sleep`／semaphore 阻塞 MainActor。保留 fallback endpoint 和現有資料來源。
- 若 task 被取消，不得把 CancellationError 當一般失敗蓋上 error／觸發通知；不得讓被停用來源的舊回傳覆蓋現有資料。
- 只有使用者停用／已確認帳號刪除或登出等結構性變更才移除相應 row；暫時 discovery 空結果或讀取失敗應區分 transient failure 與權威空集合，避免剛喚醒就清空全部 rows。不得顯示已移除帳號的資料為有效使用中。

### PERF-07｜以 slot 為單位更新 UI，減少 layout 與計算

**檔案：`MenuView.swift`、`UsageStore.swift`、`SettingsView.swift`、`App.swift`、可新增 `PanelSnapshot.swift` / `ProviderRowView.swift`。**

建立 immutable display snapshot（名稱可調整），將 header、rows、footer、layout signature 分離。以 `ProviderUsage.slotID` 作 row identity，以 bucket key 作進度條 identity；Codex/Gemini 多帳號不可用陣列 index 當 ID。

| 更新類型 | 行為 | 不得發生 |
|---|---|---|
| 只有 header（loading、時間、錯誤數） | 更新相應 label/spinner | 移除 provider rows／footer；除非 header 尺寸確實改變，不 resize |
| percent/reset 值變更 | 更新該 bucket label、bar fill、色彩、tooltip | 重建無關 row／全量 layout |
| row metadata（plan、error、active/live badge、aisw switch） | 更新該 row；必要時局部重建該 row | 重建其他 provider 或無條件重算所有尺寸 |
| bucket 勾選、帳號新增／刪除、排序變更 | 按 stable ID 插入、移除、移動、調整受影響 row | 用 delete-all + add-all 實作一般資料更新 |
| locale、主題、全新 schema | 依需要一次 structural render | 同一事件造成連續重建 |
| 只變 timestamp / 相同資料 | 若 header 與 countdown 顯示未變，跳過渲染 | 所有 row 重新配置 |

實作要點（對齊本機 12/03 新版微卡片架構）：

- **採穩健三層局部更新策略，避免拆碎新版微卡片造成視覺回歸**：本機現行 `AccountCardView` 含品牌漸層圖塊（`ProviderTileView`）、使用中綠框頂部漸層、共用重置倒數合併（`sharedResetDate`）、模型識別圓點（`ModelDotView`）、節奏刻度與危急光暈（`BarView`）。優先採用：
  1. **Header 快速路徑**：僅 `isRefreshing`、`lastRefresh`、`lastSuccessfulRefresh`、錯誤計數或時間文字變動時，直接就地更新 `statusLabel`、`errorBadge` 與 `spinner`，完全不動 `attentionHost`、`providerStack` 與 `footerStack`，亦不呼叫 `updateContentSize()`。
  2. **頂部注意橫幅（`attentionHost`）快照比對**：以 `Equatable` 的 `AttentionInfo?` 比對前後狀態，未變則保留現有橫幅視圖；僅在新增／消失／內容變更時更新 `attentionHost`。
  3. **Slot 級（`slotID`）`Equatable` 卡片快照比對與重用（`rowViewsBySlot`）**：比對每個可見 `slotID` 的 `CardSnapshot`（含排序位置、顯示 buckets、百分比／倒數、徽章、`aisw` 按鈕狀態、錯誤訊息、語系與外觀）；未變更的 `slotID` 直接重用既有 `AccountCardView` 實例，僅針對有變動的 `slotID` 就地更新或單張替換，嚴禁一般刷新使用 delete-all + add-all。`footerStack` 僅建立一次，語系變更時更新文字即可。
- **Layout Signature 與尺寸快取**：Layout signature 包含會影響高度的結構因子（可見 `slotID` 順序、各卡顯示行數／skeleton 狀態、是否有 error row 或 Gemini switch error banner、頂部 `attentionBanner` 是否顯示、語系）。百分比數值變化（如 `42% -> 45%`，且未跨越 `<90%` 與 `≥90%` 導致頂部 `attentionBanner` 顯隱改變）不影響卡片高度，不得標記 layout dirty。**以本機現行新版常數為準：`panelWidth = 320`、`headerHorizontalPad = 14`、`cardOuterPad = 10`、`barLabelWidth = 86`（含 `modelDotDiameter = 5.5` + `modelDotSpacing = 5`）**、height 可縮小的設計及 scroll 位置。固定 `listMaxHeight = 460` 改為 PERF-09 的螢幕自適應上限；不得保留 460 作一般上限。維持既有「不直接改 popover view frame」的裁切防護。
- `updateContentSize()` 僅在 layout signature 或螢幕可用高度上限（`maxContentH`）失效時執行；先保留原有已驗證的分段加總量測方法，再由 profile 決定是否快取每張 `AccountCardView` 的自然 fitting height。若新 `contentSize` 與舊值相同則不再指派 `preferredContentSize` 和 `popover.contentSize`。
- snapshot build 時只呼叫一次 `orderedUsages()`，一次算各 slot 的 visible buckets、可見帳號數、active/error count、排序 key；Gemini lowest-usage score 先計算再 sort，不能每次 comparator 反覆讀 Prefs。避免為選單列 `MenuBarRenderer` 重算整個 panel snapshot；可獨立計算或共用已算結果。
- DateFormatter / ISO formatter 若出現在量測熱點，依 locale/timezone 與執行緒安全快取；倒數格式以目前時間計算，不能因 timestamp-only diff 永久凍結 countdown。使用與既有功能等效的顯示時間粒度；隱藏面板不另啟高頻 timer。
- 面板更新不搶走焦點、不重設使用者捲動位置；列表結構變化才合理 clamp。切換帳號按鈕與錯誤 banner 正確更新，loading spinner 不重複 start/stop。

### PERF-09｜螢幕自適應面板高度（新增需求，P1 必做）

**檔案：`App.swift`、`MenuView.swift`、`PanelLayoutSelfTests.swift`；可新增小型 `PopoverHeightPolicy.swift`。** 本任務與 PERF-01 / PERF-02 / PERF-07 共用 layout invalidation 與快取，不可重新引入全量重建或延遲開啟。需求是使用更多可用高度，而非新增版面風格、縮字、改寬或改變帳號資訊。

#### 9A. 功能行為

- 移除正常情境的固定清單高度 `listMaxHeight = 460`（不可只是換成另一個固定數字，例如 800 或 1000）。清單短時面板仍隨內容縮小，不強制填滿螢幕；清單長時盡量往下展開，直到本螢幕安全可用高度才需要捲動。
- 只讓 provider list 捲動，標題、更新／刷新控制、**頂部注意橫幅（`attentionHost`，有 ≥90% 項目時顯示）**與底部偏好設定、結束動作保持固定可見且可操作。當全部清單都放得下時不出現可用的垂直捲動範圍；scroller 尊重系統顯示偏好（可設 `autohidesScrollers`），不要強制顯示不必要的捲軸或改動原有卡片／進度條寬度。
- 以實際觸發的 status item 所在螢幕為準，而非一律使用 `NSScreen.main` 或主螢幕高度。需支援 MacBook、外接螢幕、不同解析度／顯示縮放、Dock 底部／左右／自動隱藏、選單列／瀏海及多螢幕不同原點（含負座標）。使用 AppKit logical points，不以 Retina pixel 直接計算高度。
- 帳號數量、bucket 勾選、**頂部 ≥90% 注意橫幅顯隱**、錯誤 banner、語系與顯示設定改變時，內容需要變高就展開，需要縮小就縮回；一般背景用量百分比變化（未改變橫幅顯隱時）不應造成面板上下跳動。若面板已超過可用範圍則保留正常捲動；使用者捲動位置盡量維持，內容變短時才 clamp。
- 不新增額外設定開關，預設自動適應。不因本次改動移除現有高度縮小、header/footer 不裁切與 bar label fit 防護。

#### 9B. 高度計算與螢幕定位

建議以可注入的純幾何 policy 實作，便於不依賴真實螢幕的 fixture 測試；AppDelegate 負責提供 anchor/screen geometry，Panel controller 負責自然內容高度及 layout。不要在每一列或每次 render 反覆查詢螢幕。

1. 點擊 status item 時，從 `button.window` 取得 screen 並將 `button.bounds` 經 `button.convert(..., to: nil)`、`window.convertToScreen(...)` 轉為全域 AppKit 座標。優先核對 anchor 與候選 `NSScreen.frame` 的交集，必要時用 window.screen；若都不可用才用合理 fallback（例如已知最近一次 geometry／主螢幕）。絕不能一律取主螢幕；anchor、screen 的 frame/visibleFrame 必須在同一座標系。
2. 使用該螢幕當下 `visibleFrame` 排除 Dock、選單列等保留空間。優先沿 `preferredEdge: .minY` 下方展開；AppKit y 軸向上，anchor 下方可用距離為 `min(anchorRect.minY, visibleFrame.maxY) - visibleFrame.minY`。需考慮 NSPopover 箭頭、外部邊框／陰影與安全留白，避免把整個螢幕高度當作可用 content 高度。系統可能調整最終 popover 位置；以實機驗證，不自行移動 popover window 或改 view frame。
3. 建議起始安全預算：底部留白 12 pt，系統 popover chrome／箭頭等額外 12–20 pt（先用 16 pt，依實際 AppKit 幾何量測校準）；已由 `visibleFrame` 排除的 Dock/選單列不再重複扣除。內容內部 `headerStack`（含 `headerTopPad=14`、`headerBottomPad=11`）、**動態注意橫幅區塊 `attentionBlockH`（有橫幅時為 `bannerH + attentionBottomGap(10)`，無橫幅時為 `0`）**、分隔線間距（`7 + 1 + 5 = 13 pt`）及 `footerStack` 必須使用本機新版實際 fitting height。
4. 在足夠容納固定 header/attention/footer 的一般螢幕情況下，計算：

   ```swift
   // 示意：純幾何計算；均為 AppKit points，對齊本機 MenuView.swift L384–420 分段結構。
   let below = max(0, min(anchorRect.minY, visibleFrame.maxY) - visibleFrame.minY)
   let maxContentH = floor(max(0, below - bottomMargin - systemPopoverChrome))
   let fixedH = ceil(headerH + attentionBlockH + internalGapsAndSeparator + footerH)
   let maxListH = max(0, maxContentH - fixedH)
   let targetListH = min(max(ceil(naturalListH), 1), maxListH)
   let targetContentH = fixedH + targetListH
   ```

   `naturalListH` 是所有可見卡片（含可能出現的 Gemini switch error banner）的自然 fitting heights 加 `providerStack.spacing(7)` 與底部留白（`3 pt`），不是當前被截斷的 scroll viewport 高度；**`fixedH` 必須包含 `attentionBlockH`，否則當 `≥90%` 注意橫幅出現（約 36–38 pt）時面板總高度會超出 `maxContentH`**。最終取整時不得因 `ceil` 多出 1 pt 超過安全上限。若正常 screen geometry 暫時取不到，使用保守的 460 pt **僅作暫時 fallback**，在 anchor/screen 可得後立即合併更新；不可永久落回固定 460。極小可用區域（例如縮放／特殊顯示器致固定控制本身放不下）須由 AppKit 安全定位並採明確的小螢幕 fallback，優先保證重要控制可操作；不可藉由無條件 `max(totalH, 100)` 使內容突破可用高度，需記錄並實機驗證此例外。
5. 只更新 `scrollHeight.constant`、`preferredContentSize` 與必要時的 `popover.contentSize`，延續基準的防裁切策略。保持 `contentSizeDidChange` 呼叫為有變更才發出，不強制設定 popover window frame／controller root view frame；實際 presentation frame 若因系統定位超出可用區域，應依量測結果保守修正一次，避免來回 resize loop。

#### 9C. Lifecycle、快取與效能保護

- `App.swift` 在 `popover.show(...)` 前將本次已知 screen geometry 傳入 panel；取得 geometry 與純高度運算應為小量 MainActor 工作，不掃檔、不等待網路、不為取 screen size 重建整個 view tree。已有快取自然高度／已提交尺寸時，在 show 前直接套用正確高度；無資料首次開啟仍用 placeholder，隨資料在下一個合併 UI pass 擴展。
- 依 PERF-07 快取自然高度與 fixed chrome 尺寸（依 layout signature）；螢幕換了但 row 結構不變只重新計算上限及 scroll constraint，不重建 rows。若結構與 geometry 均未變，跳過 layout/resize；不得每次開啟都執行 `scrollHeight.constant=1` 再對所有 row fitting，除非尺寸快取確實失效且經量測必要。
- 訂閱 `NSApplication.didChangeScreenParametersNotification` 或等價可用事件；如可見面板的 anchor/window 所在螢幕或 visibleFrame 變動（含 Dock/解析度），合併觸發尺寸 invalidation；以合適的 window/anchor lifecycle／顯示事件補足未觸發的情況。不開高頻 polling timer；每次重開必重新取得當下 geometry，並處理 display disconnect。隱藏時只標記 dirty、不可 resize 或 rebuild，重開時使用新 geometry。observer 與 pending resize 退出時須清理。
- 大資料量下不可為了精確高度在每個 tick 重排所有 row；沿用 PERF-07 row diff、50 ms 合併與 layout signature。大型清單如經實測仍耗時，評估每 row height cache 或延後非可見部分配置，但不得犧牲資料完整性及首屏可見速度。
- 量測 `PanelLayout`、`PopoverOpen`、`resizeCount` 及 row allocation；調整高度後仍須滿足 §1.2 p95 和 hidden-render 零次標準。若 adaptive height 增加成本，先改善 layout/快取，不恢復固定 460 來掩蓋問題。

#### 9D. 驗收

- 用同一組多帳號 fixture 比較高度受限與高螢幕：若完整內容自然高度為 620 pt、固定內部區域 110 pt、螢幕安全可用 content 高度為 900 pt，則清單為 620 pt、面板 730 pt，無須捲動；若安全可用 content 高度為 550 pt，則清單為 440 pt、面板 550 pt，僅清單可捲動。以上是純幾何示例，不是實際螢幕量測。
- 驗證較高螢幕可突破 460 pt 清單高度，較低螢幕可小於 460 pt；內容短時面板保持緊湊。多螢幕、Dock、縮放、換螢幕、資料動態變化及快速開關案例見 T21–T26。
- 使用者截圖中的帳號卡片、badge、進度條、重置時間、切換按鈕、頂部及底部區域須保留本機當前設計；改善後在同樣螢幕與帳號數下，能看到的完整列應增加（實際取決於螢幕空間及自然內容高度）。

---

## 6. 狀態發布、檔案範圍與實作順序

### PERF-08｜單一狀態提交邊界及測試隔離

在 `UsageStore` 建立小型 commit helper（例如 `applyResults(upserts:removals:metadata:)`），禁止散落的 `results[slot] = ...` 為每個微小動作任意發布。每個 logical batch 先 copy／修改 next map，做必要的 prefs reconcile、比較舊值，再一次發布；僅 timestamp 變動不應引起 row diff。保留獨立來源逐步到達，不可把所有 Provider 結果延後到整輪完成。

`results`、`geminiDiscovery` 等 equality 可用語意比較（必要時排除純 attempt time）；即使寫入 nil 給不存在的 key 也要避免無效發布。保持 header 狀態與 rows 的版本一致。對於尚未能合併的多個 @Published 欄位，PERF-02 的 scheduler 是最後一道保護。

`skipInitialRefresh: true` 必須停用 timer、watcher、wake observer、背景 discovery 和真實網路；目前 init 的 timer 訂閱與 reschedule 位於條件區塊外，要處理。測試用 Prefs 應用注入 UserDefaults suite/記憶體資料，不污染真實偏好；`replaceResultsForTest` 需走相同 reconcile/commit 語意，但不得觸發真實 I/O。所有 Task、observer、timer 退出後可清理。

### 6.1 修改檔案對照

| 檔案 | 必要修改 |
|---|---|
| `App.swift` / `MenuBarRenderer.swift` | cache-first 點開（完整保留 D2 `NSApp.activate` + `makeKey()` + `enforceActivePopoverSurface()` 材質鎖定）、popover lifecycle、選單列 `MenuBarRenderer` 依四捨五入整數百分比 `Int?` 去重、外觀觀察合併、啟動非阻塞與安全順序；取得 status item anchor/screen geometry、處理螢幕變化 |
| `MenuView.swift` / `Theme.swift` | 9 個訂閱統一納入 visibility/dirty 與 render scheduler、Header 快速路徑、注意橫幅與 `slotID` 卡片快照局部更新、重用 `footerStack`、layout signature、快取 aisw availability；移除固定 460 pt 上限、納入 `attentionBlockH` 依 screen budget 計算尺寸；維持 `Theme.swift` 配色與 WCAG 對比不變 |
| `SettingsView.swift` | `window?.isVisible` hidden gate、一律讀 `store.codexDiscovery` / `store.geminiDiscovery`（移除 UI 同步磁碟探索）、合併更新、保留既有捲動位置還原（S-5） |
| `UsageStore.swift` | discovery worker/TTL、refresh intent/coordination、批次提交、修復 Codex 非 `ProviderError` 錯誤保留與成功時間誤寫 Bug、`skipInitialRefresh` 測試隔離 |
| `Prefs.swift` | pure `effectiveEnabled`、`reconcileBuckets`（含 `guard !buckets.isEmpty` 防空桶誤覆寫全關）、`toggle` 先 reconcile 並納入 legacy fallback、只寫有變更值 |
| `CodexProvider.swift` / `GeminiProvider.swift` | 只在必要時新增安全 worker/DTO/測試注入；不改既有 token、canonical home、Keychain 安全規則 |
| `Net.swift` / `GrokProvider.swift` | 量測、可配置 timeout／必要的空殼 600ms 可取消 retry；非 P0 開啟效能修復 |
| 建議新增 `PerformanceMetrics.swift`、`RenderScheduler.swift`、`PanelSnapshot.swift`、`PerformanceSelfTests.swift`、`PopoverHeightPolicy.swift` | 依最小設計合併或拆檔；避免無謂抽象 |
| `PanelLayoutSelfTests.swift`、`ParserSelfTests.swift`、`main.swift`、`scripts/verify.sh` | 保留既有 CLI、全部 36 項 UI/parser 自測入口，新增 `--self-test-performance` 與 fixture-based regression |
| `.github/workflows/build.yml` / `release.yml` | 確保新增 deterministic self-tests 被現有 `--self-test` 覆蓋；不必改簽章或發版流程 |

### 6.2 分階段實作（含前置基準整理，每階段獨立 commit）

| 階段 | 任務 | 退出條件 |
|---|---|---|
| **0（已完成）** | **整理並獨立 commit 本機現有 12/03 新版 UI 工作樹（`b330782`）** | `swift build -c release` 與現有 `--self-test`（36 項 UI/色彩/parser 測試）已全數通過並獨立提交為 `b33078225da405f8a37cda8f90a00c6312da7ac9`，作為 Stage A 唯一基準 |
| A | PERF-00 baseline、signposts、測試注入 | 在 Stage 0 基準上取得同機 Release 基準；可重現彩球或記錄未重現的情境 |
| B | PERF-03 pure prefs（含空桶防護）+ PERF-08 最小提交 helper / 測試隔離 | 重複讀取零副作用、空桶不覆寫設定；偏好與既有 36 項自測過關 |
| C | PERF-01、PERF-02、PERF-04 | cache-first（保留 D2 材質鎖定）、隱藏零重建、選單列 `Int?` 去重、通知合併、同步探索離開 UI；重測 p95 |
| D | PERF-07 Slot 級局部更新及尺寸 invalidation + PERF-09 螢幕自適應高度（含 `attentionBlockH`） | header-only 零卡片重建；只更新變化 slot；依螢幕可用空間顯示完整清單、必要才捲動；布局及效能測試過關 |
| E | PERF-05、PERF-06 | 跨來源並行、限流、Codex/Gemini 全類型錯誤保留、喚醒 retry；通過 race/取消測試 |
| F | 全量 regression、實機 benchmark、長時間穩定性 | §7–8 驗收報告與發版 gate 達標 |

B/C 若無法完全達到延遲目標，優先用 signpost 定位，再拉前 D 的必要改動；不應盲目調整刷新頻率或用 CPU/memory 優化掩蓋 UI 卡頓。A–C 是止血重點，D–F 確保長期穩定。

---

## 7. 驗收與測試計畫

### 7.1 可重現的 fixture 測試（禁止真實 API／憑證）

新增 `PerformanceSelfTests`，透過注入 clock、provider fetcher、discovery worker、fake scheduler、Prefs store、render counters 來測試；新增 `--self-test-performance`，並納入 `--self-test`。CI 跑確定性功能／計數門檻，不以不同 CI 硬體的絕對 ms 當作唯一品質判斷。

| ID | 測試案例 | 預期 |
|---|---|---|
| T01 | 已有快取連續開關 100 次，資料未變 | 0 次不必要 full rebuild；無新增 provider row allocation；無線性記憶體成長 |
| T02 | Popover 隱藏，Settings 已開過再關閉；注入 100 次 results/Prefs/discovery 通知 | 兩視窗均 0 次 rebuild/resize；重開顯示最後一次結果，最多一次必要的結構更新 |
| T03 | 可見面板同一 50ms 窗內連發 100 次通知 | 合併為 1 次 flush（以 fake clock 控制）；顯示最後版本，不產生 100 個 Task |
| T04 | 持續 1 秒、每 10ms 有結果 | 有界節流，約每 50ms 最多一次 flush，最後一筆在安靜後 100ms 內呈現；不 starvation |
| T05 | 只變 `lastRefresh`、loading 或 success timestamp | provider row create/remove/full rebuild 均為 0；header 正常更新 |
| T06 | 單一 slot 的單一 bucket 百分比變化 | 不重建其他 rows；大小不變時 resize 0 次；顏色與數字正確 |
| T07 | 新／刪帳號、active-first/lowest-usage 重排序、切換語系 | stable ID、順序、badge、tooltip、layout 與既有設計一致；無裁切 |
| T08 | 重複呼叫 `effectiveEnabled` 100 次 | `objectWillChange` 和 persistence writes 都是 0；reconcile 同輸入第二次零寫入 |
| T09 | Prefs 全關、legacy 多帳號、new defaultOn bucket、fallback 缺桶、schema 改變、**以及已有自訂設定時傳入空 `buckets = []`（初始 placeholder／失敗）** | 使用者選擇不遺失（空 `buckets` 絕不將 `enabled` 覆寫成 `[]`）；新桶按規則顯示；原有 `testStaleSubsetReshowsNewBuckets` 與新邊界案例皆過 |
| T10 | discovery fixture 延遲 3 秒，API fixture 延遲 25 秒或失敗 | Popover 立即顯示快取／placeholder，可關閉、捲動、按設定；主執行緒不等待 I/O |
| T11 | 5 家來源各延遲 1 秒，僅各 1 帳號、上限 ≥5 | 在假 clock 的模型約 1 秒完成；實際 mock 測試建議 ≤1.5 秒（相對串行約 5 秒）；首家先回即顯示 |
| T12 | 10 個 Codex + 10 個 Gemini 帳號，其他來源啟用 | 不超過設定並行上限；無死鎖、重複 slot fetch、佇列飢餓；全部結果可達 |
| T13 | 同時觸發 manual、timer、wake、watcher、popover，並於途中停用／移除帳號 | 去重、pending 不遺失；舊世代不得覆蓋或復活；退出後任務清理 |
| T14 | Codex/Gemini 成功後發生 429、`URLError` 離線／逾時、未知一般 `Error` | 保留最後成功 buckets、plan、accessory；**非 `ProviderError` 亦不得誤更新 `lastSuccessfulRefresh` 或清除既有 backoff**；錯誤提示正常；其他來源不受影響 |
| T15 | 多次 sleep/wake 事件、網路全部失敗、稍後恢復 | 3 秒防抖可取消；符合條件才 10 秒補抓一次；Grok Bot 不參與網路失敗判斷 |
| T16 | 開啟 Keychain opt-in 關閉／允許的不同 fixture | 既有 Keychain 隔離、文件型 fallback、拒絕存取與 mutex 行為不回歸；不額外授權 |
| T17 | `skipInitialRefresh: true`、結束 app/store | timer、watcher、observer、網路／磁碟探索 0；無 leak／dangling task；Prefs 不污染實機 |
| T18 | 顯示資料新鮮但 aisw/Codex home 有異動；連續點開 | 背景同步、TTL/single-flight 生效；真正新增或換帳號可發現；metadata-only 不打 API（Gemini） |
| T19 | 面板全部關閉、只剩 error/empty、再恢復正常 | 不裁 header、進度條／按鈕可見、高度正確縮小恢復；scroll 位置合理 |
| T20 | background result 在 close / reopen 之間到達 | 不重新打開視窗、不覆蓋新快照，重開顯示最新可用狀態 |
| T21 | 注入高螢幕安全可用 content 900 pt、fixed 110 pt（含無橫幅／有 `attentionBlockH` 38 pt 兩種情境）、自然 list 620 pt；再注入短清單 180 pt | 高螢幕清單 620 pt（突破 460）、總高 730 pt（有注意橫幅時為 768 pt），無捲動；短清單總高 290 pt，無多餘留白 |
| T22 | 同一自然 list 620 pt、fixed 110 pt（及含 `attentionBlockH` 148 pt），低螢幕安全可用 content 550 pt；再測極小可用區域 | 清單 440 pt（含注意橫幅時為 402 pt）、總高嚴格 ≤550 pt，超出部分可捲動；header/注意橫幅/footer/按鈕可見；極小螢幕走安全 fallback，不出現負 constraint／迴圈 |
| T23 | 主／外接螢幕不同 visibleFrame、anchor 負座標、Dock 位於底／左／右、縮放；幾何可注入 | 選取觸發螢幕，依其安全空間計算，不以主螢幕或 Retina pixels 誤算；可見面板在實機不越界 |
| T24 | 高度／螢幕參數變動時面板可見、隱藏及重新開啟；模擬 display disconnect／anchor nil | 可見時合併尺寸更新；隱藏時 resize/rebuild 均 0；重開套用當下 geometry；暫時 fallback 在 geometry 恢復後解除 |
| T25 | 帳號增加／刪除、桶全開／減少、**跨越 ≥90% 觸發頂部 `attentionBanner` 顯隱**、語系／error banner 變更，並在清單中段捲動 | 自然高度或 `fixedH` 增加／縮回且總高不越界，header/注意橫幅/footer 不裁切，全部可達；非結構性更新保持捲動位置，必要時 clamp；scroll 無水平裁切 |
| T26 | 有快取、screen geometry 不變，連續開關 100 次及注入 100 次 percent/header-only 通知；另測只換螢幕 | 不額外重建 row；尺寸不變時 resize 0；只換螢幕時復用自然高度、合併必要 resize；仍符合互動延遲門檻 |

### 7.2 實機 benchmark（M1 Max / 32 GB）

用 Release build 及已裝的測試版進行；對舊 commit 與優化版用相同 macOS、電源模式、其他 app 負載、資料 fixture。避免用 debug build 的配置成本誤導數字。建議先關閉真實輪詢、用離線 mock 建立 deterministic cases，再跑真實帳號 smoke test（須經使用者授權，不修改正式憑證或擷取敏感資料）。

| 情境 | 樣本數 | 觀察項目 |
|---|---:|---|
| A. Warm，資料新鮮，面板與設定皆關閉 | 50 | p50/p95/max click-to-visible、render count |
| B. Warm，資料 stale，點擊觸發刷新 | 50 | 同上、刷新是否阻塞、API 次數 |
| C. 25 秒慢網路／離線／單來源 timeout | 各 30 | 可開關、可操作、error/舊資料保留、p95 |
| D. App 啟動後首次點開（未有用量） | 30 次獨立啟動 | placeholder、首次顯示、startup latency |
| E. Settings 曾開啟且關閉／Settings 可見 | 各 30 | 兩視窗 rebuild count、UI responsiveness |
| F. 2 個 Codex + 多 Gemini profile（代表實際工作負載） | 50 | latency、每 slot fetch、CPU、allocation |
| G. 10 Codex + 10 Gemini，全部 providers | 30 | 壓力、concurrency、p95、最慢樣本 trace |
| H. 閒置與 100 次開關後 | 各 5 分鐘；另 60 分鐘 endurance | 平均 CPU、physical footprint、leak、timer／重試風暴 |
| I. 同一多帳號 fixture，高／低螢幕、內建／外接、Dock/縮放變更 | 各 30 次開啟；可見／隱藏換螢幕各測 | 實際 anchor、visibleFrame、popover frame、安全邊距、可見完整列數、是否需要捲動、p95、resize/layout counters |

計算 p95 使用排序後 nearest-rank（ceil(0.95 × N)），另列 max 及 sample count；排除異常樣本必須註明原因，不得刪掉彩球樣本。壓力情境 G 不必套用一般負載的 100ms 目標，但應無彩球、p95 建議 ≤250ms、個別卡頓需分析。H 的閒置窗口排除有意排程的刷新，另外記錄包含正常輪詢的長時間平均。

### 7.3 實機診斷工具

```bash
# 使用當前分支；必要時先按 repository README 配置本機 build 依賴。
# 使用 pid 取樣，避免名稱匹配錯誤；確認為目標程序。
pgrep -x UsageMeter
sample UsageMeter 10 -file ~/Desktop/usage-meter-sample.txt
# 在 10 秒內連續點開面板，重現問題；如名稱無法匹配，用實際 PID。

swift build -c release
swift run -c release UsageMeter --self-test
# 下列為此次規格要求新增的入口，尚非目前已有功能：
swift run -c release UsageMeter --self-test-performance
```

搭配 Activity Monitor（CPU／記憶體／Sample Process）、Instruments Time Profiler、Points of Interest/signposts、Hangs 及 Allocations。重點看 Main Thread 的 `PanelViewController.rebuild`、`updateContentSize`、`SettingsWindowController.rebuild`、`CodexProvider.discover`、`Prefs.effectiveEnabled`、FileManager／Keychain wait、AppKit Auto Layout solver；慢網路測試同時確認 UI 執行緒空閒。分享 sample 或 trace 前去除 username/home path、email、token 或其他私人內容。

注意 `scripts/verify.sh` 目前最後會執行 `--diagnose` 讀本機憑證狀態；CI / fixture tests 不需要使用正式憑證。執行真實診斷請在有授權的本機且不要把敏感輸出加入 Git。

---

## 8. 發版門檻與交付內容

### 8.1 必須全數確認

- [ ] 已在同一台 Mac 取得 baseline 與優化後數據（含 commit、OS、build、fixture、帳號規模）；warm open p95 ≤100 ms，stale/slow/offline p95 ≤150 ms，首次開啟 p95 ≤250 ms。
- [ ] 測試期間無彩球；網路 pending 期間仍可操作；無 MainActor credential discovery、同步 Keychain/Process 或重複磁碟掃描。
- [ ] 隱藏 Popover／Settings 更新計數均為零；無變更開啟不 rebuild；header-only 不改 provider rows；合併批次不遺失最後資料。
- [ ] 新增與既有 self-tests 全過：`swift run UsageMeter --self-test`、`swift run -c release UsageMeter --self-test`、`--self-test-performance`；UI layout shrink、header 不裁、bar labels fit（86pt 含模型圓點）、兩個 Codex、Gemini 多帳號、Gemini 排序、transient error，以及 **12/03 新版 UI 既有測試（WCAG AA 對比、節奏刻度、共用倒數合併、≥90% 注意橫幅、選單列動態儀表指針、設定捲動位置保留、D2 `NSVisualEffectView.state = .active` 鎖定）** 等全部 36 項原有測試不能弱化。
- [ ] PERF-09 已實作：高螢幕有空間時清單可超過 460 pt 且無需多餘捲動；短清單自動縮小；低螢幕只在必要時捲動，`fixedH` 正確納入動態 `attentionBlockH`，header/注意橫幅/footer 不裁；多螢幕、Dock/縮放與 display disconnect 測試通過。尺寸未變不 resize，geometry 改變不重建 rows；實機依 §7.2 I 記錄原始幾何與 latency。
- [ ] 保留 Claude、Codex、Gemini/Antigravity、Grok CLI、Grok Bot 五種來源；多帳號開關、manual reset credits、bucket 顯示選擇、語系、外觀模式（跟隨系統／淺色／深色）、Menu bar 顯示來源與動態圖示、aisw 切換、啟動登入、Sparkle 與原刷新頻率。
- [ ] 失敗保留（含 Codex 非 `ProviderError` 離線錯誤不洗空舊值、不誤寫 `lastSuccessfulRefresh`）、`Prefs` 空桶不誤覆寫全關、429 backoff、token refresh mutex、credential file `0600` / directory `0700`、原子寫回、備份、安全通知、canonical 去重及 Keychain opt-in 不回歸；並行無競態、無已停用帳號復活。
- [ ] Idle CPU／footprint 目標達成或有經量測支持的偏差說明；100 次面板切換與 endurance 無持續 memory growth／task leak。
- [ ] GitHub Actions build 和 Release 自測通過；未經實機效能驗收不得直接 tag 或更新 Sparkle appcast。

### 8.2 效能實測報告模板

建議另存 `docs/PERFORMANCE_BENCHMARK_20261205.md`（實作後可改成實際日期），附原始去識別化 CSV/JSON（可在本地留存大檔 trace）。不得填入推測值當實測。

| 指標 | Baseline | Optimized | 改善幅度 | PASS/FAIL |
|---|---:|---:|---:|---|
| Warm open p50/p95/max | 待測 | 待測 | — | — |
| Stale/slow/offline open p95 | 待測 | 待測 | — | — |
| 首次 open p95 | 待測 | 待測 | — | — |
| 100 次開關 full rebuild count | 待測 | 待測 | — | — |
| Hidden panel/settings rebuild count | 待測 | 待測 | — | — |
| 100 通知 burst → render flush count | 待測 | 待測 | — | — |
| 五來源 mock round / first result | 待測 | 待測 | — | — |
| Idle CPU 平均 | 待測 | 待測 | — | — |
| Physical footprint 初始/100 次後 | 待測 | 待測 | — | — |
| 彩球／hang 次數 | 待測 | 待測 | — | — |
| 高螢幕清單高度／完整可見列數／是否需捲動（同 fixture） | 待測 | 待測 | — | — |
| 螢幕 geometry 未變時 resize 次數／換螢幕重建 row 次數 | 待測 | 待測 | — | — |

延遲改善百分比 = (baseline − optimized) / baseline × 100%；速度倍率 = baseline / optimized。零基準不得計算比例。完整附測試結果、重要 trace、未達目標項目與例外原因。

### 8.3 風險與回滾

| 風險 | 防護措施 |
|---|---|
| Cache-first 顯示舊資料 | 明確 last successful update／error/loading，後台按原頻率刷新，不把舊值當新值 |
| 合併通知遺失狀態或卡在 dirty | trailing flush、generation、lifecycle 測試、fake clock；重新開啟重讀最新快照 |
| 局部 row 更新造成裁切、排序、scroll 異常 | 保留既有 layout probes；對結構／尺寸變化才強制 layout；必要時單次安全 structural rebuild |
| 自適應高度造成越界、畫面跳動、重複 layout 或延遲 | 依 anchor screen/visibleFrame、區分固定與系統 chrome、自然高度快取、尺寸去重及 lifecycle 合併；T21–T26 與實機 I 驗收 |
| Prefs 遷移丟失歷史 bucket | 合併 legacy keys、顯式全關、不完整回應測試；保留 UserDefaults schema 或可逆遷移 |
| 並行造成 token refresh 或憑證寫入競態 | 保留 keyed mutex、atomic secure file/backup、bounded concurrency、generation 檢查 |
| CI 測試受硬體與真實 API 影響 | fixture/counters 作 deterministic gate；實機 Release 延遲作獨立 release gate |

採分階段 commits／PR，必要時 revert 特定 UI 或 concurrency 改動，不要回滾安全修正。若已發布版本發生嚴重回歸，依原規格停止問題版 appcast 推送並發布 build number 更高的修補版；不要假設已升級的 Sparkle 客戶端會自動降級。保留原有自動更新簽章與 release workflow。

---

## 9. 可直接交付 Codex／Agent 的執行指令

> 請依 `PERFORMANCE_OPTIMIZATION_SPEC_20261205_v1.1.md`（內文 v1.2 版）實作 AI Usage Meter 效能優化，以 warm Popover p95 ≤100ms 為核心驗收目標。**先執行 §6.2 Stage 0：檢查本機工作樹中已落地的 12/03 新版 UI（`UI_REFRESH_SPEC_20261203.md`、`UI_COLOR_SURFACE_SPEC_20261203.md`），確認 `swift build -c release` 與既有 `--self-test` 全數通過後先獨立 commit，嚴禁用舊版畫面覆蓋現有 320pt 微卡片、語意色彩或移除 D2 `enforceActivePopoverSurface()` 材質鎖定。** 讀取原 `OPTIMIZATION_SPEC_20261125.md` 的 OPT-06/07/08，若已實作則保留並補測，不重做。先在 Stage 0 新基準上建立 PERF-00 量測與測試 counters，按 §6.2 A→F 分階段獨立 commit 完成。優先消除隱藏 UI 重建、9 個面板訂閱與通知放大、選單列 `MenuBarRenderer` 整數百分比去重、`Prefs.effectiveEnabled` 讀取副作用（含修復空 `buckets` 誤覆寫 `enabled = []` 之隱藏 Bug）及 MainActor 同步帳號／aisw 探索；之後實作 PERF-07（Header 快速路徑＋`attentionHost` 與 `slotID` 卡片級快照比對＋Layout Signature 快取）、PERF-09 螢幕自適應高度（移除固定 460pt 上限，依觸發螢幕 `visibleFrame` 自動展開、短清單縮小、超出才捲動，且 `fixedH` 必須納入動態 `attentionBlockH`）與 PERF-05/06 跨 provider 並行及錯誤保留（含修復 `UsageStore.refreshCodex` 非 `ProviderError` 離線錯誤誤走成功分支清空舊值與誤設 `lastSuccessfulRefresh` 之隱藏 Bug）。保留所有五家來源、多帳號、外觀設定、刷新頻率、Keychain 政策及憑證安全機制。新增可離線執行的 `--self-test-performance`（不用真實帳號或憑證），且不弱化既有 36 項 self-tests。每階段獨立 commit，列出測試結果及剩餘問題；最終輸出前後 benchmark 和未達目標的 trace。若環境無 macOS GUI 或無法取得實機 baseline，清楚標明未驗證，不能捏造數據或宣稱已達 100ms；不自動打 tag 或發布新版本。

### 9.1 本規格的證據與限制

本文件 v1.2 已完成對本機現行工作樹（`main @ f7346b4` 加上未提交之 12/03 UI Refresh 與色彩改版，共 16 個修改檔與 `Theme.swift`、`MenuBarRenderer.swift`）之逐行靜態核對，並與 11/25 舊規格及使用者 21:54 截圖交叉驗證一致。目前尚未執行實機 CPU／記憶體取樣、Time Profiler 或正式 Release benchmark，故列出的瓶頸是已確認的程式碼結構性風險與現存邏輯錯誤，最終耗時排序仍須於 Stage A 實測確認。100ms、50ms 合併窗、TTL、並行上限及資源預算均為工程初始值，需經量測校準。此文件不直接修改程式原始碼，亦不取代 11/25 安全／發版等其他 OPT 項目；其效能與自適應高度條款以本文件為準。
