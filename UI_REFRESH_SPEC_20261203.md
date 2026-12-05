# UI Refresh 規格 — 面板／選單列／偏好設定（2026-12-03）

> 狀態：**已實作完成（A–F 階段全數落地，debug / release build、33 項 self-test 與 2x 明暗視覺 QA 均通過；`Assets/screenshots/` 待實際打包後以含 macOS 視窗外框截圖更新）**。範圍只動 UI 呈現與互動，不動任何 provider 抓取、憑證、更新邏輯。

## 0. 設計原則（這次改版的「美學立場」）

1. **平靜是預設，顏色只在需要你注意時出現。** 一般用量不該滿版綠色；只有接近上限（≥70%）才上色，≥90% 才主動提醒。沒有顏色 = 沒事。
2. **數字是主角，標籤是配角。** 使用者打開面板是要看「還剩多少、何時恢復」，所以百分比用主文字色＋中等字重，標籤與倒數退到次要/三級灰。
3. **一件事只說一次。** 目前時間在 header 出現兩次、同一家 4 列寫著同一個「↻2d22h」——重複就是雜訊。
4. **用留白分組，不用框線。** 家與家之間用較大間距分隔，家內各列緊湊；不加卡片底色、不加多餘分隔線。
5. **原生優先。** 保留 NSPopover 的 vibrancy、系統字體、明暗外觀自動跟隨；不強塞品牌色到系統元件。

---

## 1. 現況問題清單（依截圖 `Assets/screenshots/*.png` 與 `MenuView.swift` / `SettingsView.swift`）

### 面板（Popover）
| # | 問題 | 位置 |
|---|---|---|
| P-1 | 綠/橙/紅三色在 <70% 也是綠色 → 整片綠，真正危險的紅色反而不夠跳 | `barColor(_:)` |
| P-2 | header 右側 `19:19` 與狀態列「19:19 更新」重複 | `rebuild()` timeLabel |
| P-3 | 每列都有 `↻` 符號＋倒數；同一家多列倒數完全相同（Grok 4 列皆 2d22h）| `makeBarRow` reset |
| P-4 | 標籤、百分比、倒數都是主文字色，視線沒有落點 | `makeBarRow` |
| P-5 | 家與家間距 10pt、家內 6pt，分組感弱 | `providerStack.spacing` / `col.spacing` |
| P-6 | Footer 兩個全寬選單列（偏好設定／結束）佔 ~54pt，比單一家的用量還高 | footerStack |
| P-7 | 進度條只告訴你「用了多少」，不告訴你「照這速度會不會撐不到重置」 | `BarView` |
| P-8 | 已到上限（Codex 5h 100%）只靠一條紅條表達，沒有「何時恢復」的明確一句話 | — |
| P-9 | 倒數只有相對時間，沒有絕對重置時刻 | `formatReset` |
| P-10 | 面板內沒有鍵盤操作（⌘R / ⌘, / ⌘Q）| — |
| P-11 | Bar 沒有 accessibility value，VoiceOver 只念到標籤 | `BarView` |

### 選單列（Status item）
| # | 問題 |
|---|---|
| M-1 | 圖示永遠是 50% 指針，與實際用量無關 |
| M-2 | 標題用一般字體，百分比位數變動（9% → 32% → 100%）時寬度跳動，擠動旁邊圖示 |
| M-3 | 用 `" " + text` 的前導空白對齊，間距不精準 |

### 偏好設定
| # | 問題 |
|---|---|
| S-1 | 「選單列顯示」區塊標題與第一列標籤完全相同（截圖：メニューバー表示 ×2）|
| S-2 | 「讀取來源」與「顯示細項」是兩份按 provider 排列的清單，同一家要上下跳著設定 |
| S-3 | 版本號與「檢查更新」放在「一般」中間，打斷設定流 |
| S-4 | 全部是左對齊 checkbox 長清單，視窗固定 380×560，細項多時要捲很長 |
| S-5 | 每次 Prefs 變動就整頁重建 → **需驗證**捲動位置是否會跳回頂端 |
| S-6 | 選單列設定沒有預覽，改了要去看選單列才知道效果 |

---

## 2. 面板改版規格

### 2.1 版面草圖

**Before（現況）**
```
AI 使用量                       19:19 ⟳
19:19 更新 · 下次 19:49
Claude [Pro]
5 小時   ███░░░░░░░    32%   ↻4h10m
週       ▌░░░░░░░░░     5%   ↻5d22h
Codex [team]
5 小時   ██████████   100%   ↻3h3m
...
Grok [SuperGrok]
週       █████░░░░░    54%   ↻2d22h
Grok Build ███░░░░░    33%   ↻2d22h
對話     ██░░░░░░░░    17%   ↻2d22h
Imagine  ▌░░░░░░░░░     4%   ↻2d22h
──────────────────────────────────
偏好設定…
結束
```

**After（提案）**
```
AI 用量                                 ⟳
更新於 19:19 · 下次 19:49

┌ ● Codex 5 小時已用完 · 3h03m 後恢復 ┐      ← 只在有 ≥90% 時出現（淡紅底）
└─────────────────────────────────────┘

Claude  Pro
5 小時     ━━━━━┃━━━━━━━━   32%   4h10m      ← ┃ = 時間節奏刻度
週         ━┃━━━━━━━━━━━━    5%   5d22h

Codex  team
5 小時     ━━━━━━━━━━━━━━  100%   3h03m      ← 紅
週         ━━━┃━━━━━━━━━━   16%   6d22h

Grok  SuperGrok                     2d22h    ← 全家同一重置 → 只在標題列顯示一次
週         ━━━━━━━━┃━━━━━   54%
Grok Build ━━━━━┃━━━━━━━━   33%
對話       ━━━┃━━━━━━━━━━   17%
Imagine    ━┃━━━━━━━━━━━━    4%

偏好設定…  ⌘,                    結束  ⌘Q     ← 單列、次要灰、hover 才變色
```

### 2.2 尺寸與節奏（8pt 格線）

| 項目 | 現況 | 提案 |
|---|---|---|
| `panelWidth` | 300 | **320** |
| 左右外距 | 12 | **16** |
| header 上 / 下 | 16 / 10 | 16 / **12** |
| 家與家間距 | 10 | **16** |
| 家標題 → 第一列 | 6 | **8** |
| 家內列距 | 6 | **5** |
| Bar 高度 / 圓角 | 8 / 4 | **6 / 3** |
| Bar track 透明度 | gray 0.22 | `labelColor` 0.10（明暗皆自然）|
| 標籤欄寬 `barLabelWidth` | 110 | 110（不變，self-test 仍守）|
| 百分比欄寬 | 36 | 38 |
| 倒數欄寬 | 52 | **44**（去掉 `↻` 後足夠）|

> 結果：bar 實際寬度由 ~54pt → ~78pt，比例更好讀。

### 2.3 字體層級

| 元素 | 字級 / 字重 / 顏色 |
|---|---|
| 面板標題 | 13 semibold / `labelColor` |
| 狀態列 | 10.5 regular / `secondaryLabelColor` |
| Provider 名稱 | 13 semibold / `labelColor` |
| Plan badge | 10 medium / `secondaryLabelColor` on `labelColor` 0.07 |
| 列標籤 | 11 regular / **`secondaryLabelColor`**（原為主色）|
| 百分比 | 12 **medium**，monospaced digits / `labelColor`；≥70% 時跟 bar 同色 |
| 倒數 | 10.5 regular，monospaced digits / **`tertiaryLabelColor`** |

### 2.4 顏色（P-1）

| 用量 | Bar 填色 | 百分比文字 |
|---|---|---|
| < 70% | **`labelColor` 0.55（石墨中性色）** | `labelColor` |
| 70–89% | `systemOrange` | `systemOrange` |
| ≥ 90% | `systemRed` | `systemRed` |

> 決策點 D1：中性色 vs 保留綠色 vs 品牌暖色，見 §6。

### 2.5 時間節奏刻度（P-7，「好用」的核心新功能）

- 在 bar 上畫一條 1.5pt 寬、高度 = bar 高 + 4pt 的直線刻度，位置 = **此窗口已經過的時間比例**。
  - `elapsed = 1 − (resetsAt − now) / windowSeconds`，clamp 到 0…1。
- 讀法：填色在刻度**左邊** = 照這速度撐得到重置；**超過刻度** = 用得比時間快。
- 刻度顏色 `labelColor` 0.45；填色超過刻度時刻度改 `labelColor` 0.8，確保看得見。
- 只有已知窗口長度時才畫；未知（`windowSeconds == nil` 或 `resetsAt == nil`）就不畫，不猜。
- Tooltip（滑過整列）：
  `5 小時窗口 · 已過 41% · 已用 32% · 重置於 今天 23:29`
- **資料模型**：`UsageBucket` 新增 `var windowSeconds: TimeInterval? = nil`（有預設值，不破壞既有初始化）。
  - Claude / Codex：`5h` → 18 000；`week`、`weekly.*` → 604 800。
  - Gemini：`*.5h` → 18 000；`*.week` → 604 800。
  - Grok / Grok Bot：`week` → 604 800；子限額（chat/build/imagine/…）若 `resetsAt` 與同家 `week` 相同才視為週窗，否則 nil。
  - 由各 Provider 建 bucket 時填入；不在 UI 層用字串猜。

### 2.6 重置倒數合併（P-3、P-9）

- 拿掉每列的 `↻` 前綴（`formatReset` 新增參數 `glyph: Bool = true`，面板呼叫時傳 `false`，其他呼叫點行為不變）。
- 同一家所有**顯示中**的 bucket `resetsAt` 差距 < 60 秒 → 倒數只顯示在 provider 標題列最右側，各列的倒數欄**保留寬度但留空**（bar 對齊不亂）。
- 倒數 < 1 小時時改用 `systemOrange`（快恢復了，值得注意）。
- 絕對時刻放在 tooltip：今天 → `今天 23:29`；明天 → `明天 09:00`；其他 → `12/08（一）14:30`。

### 2.7 注意橫幅（P-8）

- 任一顯示中 bucket ≥ 90% → 在 header 下方插入一條橫幅（沿用 `makeSwitchErrorBanner` 的 TintBox 樣式，紅色 0.12 底）。
- 文案（最多 2 筆，取最緊繃的；超過顯示「另 N 項」）：
  - 100%：`Codex 5 小時已用完 · 3h03m 後恢復`
  - 90–99%：`Claude 週 已用 93% · 2d4h 後重置`
- 點橫幅 = 捲動到該家（小加分，可延後）。
- 與 Gemini 切換錯誤橫幅並存時，錯誤橫幅維持原位（Gemini 區塊上方），注意橫幅在最上方。

### 2.8 Header（P-2）

- 移除右上角重複的時間 `timeLabel`；**只在有錯誤時**顯示為橙色小 badge：`⚠ 2`（tooltip 列出哪幾家）。
- 狀態列維持「更新於 19:19 · 下次 19:49」。資料過舊（距上次成功 > 2× 更新頻率）時狀態列改橙色並加「· 資料可能過舊」。
- 重新整理按鈕：`arrow.clockwise`，`secondaryLabelColor`，hover 轉 `labelColor`；更新中時 spinner 取代（現行行為）。

### 2.9 Footer（P-6、P-10）

- 改成**單列**：左「偏好設定…  ⌘,」、右「結束  ⌘Q」；文字 12pt `secondaryLabelColor`，快捷鍵提示 `tertiaryLabelColor`。
- Hover：文字轉 `labelColor` ＋ 圓角 5 的 `labelColor` 0.08 底（不再用整條藍色 accent 底，降低視覺重量）。
- 高度約 28pt（現況 ~54pt）。
- 鍵盤：面板開啟時 `⌘R` 重新整理、`⌘,` 偏好設定、`⌘Q` 結束、`Esc` 關閉（透過 panel view 的 `performKeyEquivalent`）。

### 2.10 其他細節

- 錯誤列：前面加 `exclamationmark.triangle.fill` 10pt 圖示，文字維持 2 行截斷 + tooltip 全文。
- 「讀取中…」改成 2 列骨架 bar（track 色、無填色、標籤欄淡灰塊），避免面板高度在載入後跳動太大。
- Accessibility：`BarView` 設 `accessibilityRole = .levelIndicator`、`accessibilityValue = "32%"`、`accessibilityLabel = "<家> <標籤>"`，倒數加入 `accessibilityHelp`。

---

## 3. 選單列規格

| 項目 | 規格 |
|---|---|
| M-1 圖示 | 依 `menuBarText` 對應的百分比切換 SF Symbol：`gauge.with.dots.needle.0percent` (<17) / `33percent` (<50) / `50percent` (<67) / `67percent` (<90) / `100percent` (≥90)。仍為 template image（單色，符合 macOS 選單列慣例）|
| M-2 文字 | `attributedTitle` 使用 `monospacedDigitSystemFont(ofSize: 0 /*系統預設*/, weight: .regular)`，寬度不再隨位數跳 |
| M-3 間距 | 移除前導空白，改用 `imageHugsTitle = true` + 標題前 `\u{2009}`（thin space）或 attributed `kern` 控制 4pt 間距 |
| 無資料 | 只顯示圖示（0percent 指針，`alphaValue` 0.5），不顯示 `--` |

> ≥90% 是否把文字變紅？**不建議**（選單列彩色文字在淺色/深色/桌布 tint 下都很突兀，也違反 template 慣例）；改由指針 + 面板內橫幅表達。見決策點 D3。

---

## 4. 偏好設定規格

### 4.1 結構（對齊 macOS「系統設定」分組表單）

```
┌ 一般 ───────────────────────────────────┐
│ 語言                      [ 繁體中文  ⌄ ] │
│─────────────────────────────────────────│
│ 更新頻率                  [ 30 分鐘   ⌄ ] │
│─────────────────────────────────────────│
│ 開機自動啟動                       (●  ) │  ← NSSwitch
└─────────────────────────────────────────┘

┌ 選單列 ─────────────────────────────────┐
│ 預覽                          ◔ 32%     │  ← 即時預覽（S-6）
│─────────────────────────────────────────│
│ 顯示來源                  [ 全部(最高) ⌄ ] │
│ 窗口                      [ 最高      ⌄ ] │  ← 只在鎖定單一來源時出現
└─────────────────────────────────────────┘

來源與顯示項目                                ← S-2：合併兩份清單
┌─────────────────────────────────────────┐
│ Claude   Pro                       (●  ) │
│   ☑ 5 小時   ☑ 週   ☑ Fable              │  ← 細項橫向排列，自動換行
├─────────────────────────────────────────┤
│ Codex    team                      (●  ) │
│   帳號：☑ 預設 · team  ☑ work · plus      │
│   ☑ 5 小時   ☑ 週   ☑ 重置數量            │
├─────────────────────────────────────────┤
│ Gemini   Antigravity               (●  ) │
│   帳號：☑ alice  ☑ bob · 使用中          │
│   帳號排序                [ 使用中優先 ⌄ ] │
│   ☐ 讀取 macOS 鑰匙圈 ⓘ                  │
│   ☑ Gemini · 5 小時  ☑ Gemini · 週 …     │
├─────────────────────────────────────────┤
│ Grok     SuperGrok                 (   ●)│  ← 關閉時細項整塊收起
└─────────────────────────────────────────┘

        UsageMeter 0.2.4 (21) · [檢查更新…]       ← S-3：移到最底，置中、次要灰
```

### 4.2 規則

- **分組容器**：圓角 8、底色 `labelColor` 0.04（深色）/ `controlBackgroundColor`（淺色），列間 hairline 分隔線 `separatorColor`，列高 ≥ 28pt，內距 12pt。
- **S-1**：區塊標題改「選單列」，第一列標籤改「顯示來源」。新增 Loc key `set.menubar.section`、`set.menubar.source`、`set.menubar.preview`。
- **Provider 啟用**：checkbox → `NSSwitch`（右對齊）。關閉時該家的帳號／細項整塊隱藏（不是只顯示「已停用」）。
- **細項**：同一家的 bucket checkbox 用 flow layout 橫排（每列塞到寬度滿就換行），取代每項一整列 → 長度約減半。
- **Gemini 鑰匙圈選項**：tooltip 很長 → 改成 checkbox 旁一個 `info.circle` 小按鈕，點擊彈出 NSPopover 顯示說明（tooltip 保留）。
- **視窗**：寬 380 → **440**，高度依內容自適應（上限 720，超過才捲動）；`styleMask` 不變。
- **S-5 捲動位置**：rebuild 前記下 `scrollView.contentView.bounds.origin`，重建後還原。若驗證後發現目前已不會跳動，則只加保險碼。
- **S-6 預覽**：預覽列用與選單列相同的 icon + attributed title 產生邏輯（抽成 `MenuBarRenderer`，App.swift 與 Settings 共用）。

---

## 5. 實作計畫（確認後執行）

| 階段 | 內容 | 主要檔案 |
|---|---|---|
| A | 資料模型：`UsageBucket.windowSeconds`；各 provider 填值；`formatReset(glyph:)` | `Models.swift`、`*Provider.swift`、`Prefs.swift` |
| B | 面板：尺寸/字體/顏色、節奏刻度、倒數合併、注意橫幅、header、footer、鍵盤、a11y | `MenuView.swift` |
| C | 選單列：動態指針、等寬數字、`MenuBarRenderer` | `App.swift`（＋新檔 `MenuBarRenderer.swift`）|
| D | 偏好設定：分組表單、合併來源/細項、NSSwitch、flow layout、預覽、捲動保留 | `SettingsView.swift` |
| E | 文案：新增 Loc key（zh-Hant / ja / en 三語）| `Localization.swift` |
| F | 測試與素材 | `PanelLayoutSelfTests.swift`、`ParserSelfTests.swift`、`Assets/screenshots/`、`README.md`、`CHANGELOG.md` |

### 5.1 Self-test 增修

- 既有 `assertBasicLayout` 全數保留（`panelWidth` 改 320 後自動跟隨）。
- 新增：
  1. **節奏刻度數學**：5h 窗、剩 3h → elapsed = 0.4；`resetsAt` 已過 → 1.0；`windowSeconds == nil` → 不畫。
  2. **倒數合併**：同家 4 個 bucket 同重置 → 列內倒數為空、標題列有值；有一個不同 → 全部逐列顯示。
  3. **注意橫幅**：fixture 中 Codex 5h = 100% → 橫幅存在且在 header 之下、provider 列之上、不超出右緣。
  4. **三語系** Loc 新 key 都有值；注意橫幅文案在 ja / en 下不超過 2 行。
  5. **選單列指針對照**：0 / 16 / 17 / 49 / 50 / 89 / 90 / 100 → 對應 symbol 名稱。
- 驗收指令：`swift build` ＋ `.build/debug/UsageMeter --self-test` 全綠。

### 5.2 手動驗收清單

- [ ] 深色 / 淺色外觀各截一張面板與偏好設定圖，更新 `Assets/screenshots/`
- [ ] 三語系切換各看一次，無截斷（特別是 ja 的長標籤與橫幅）
- [ ] 全部 <70% 時面板「沒有顏色」；製造一個 ≥90% 時橫幅與紅條同時出現
- [ ] 選單列百分比 9% ↔ 100% 變化時圖示位置不跳
- [ ] 偏好設定捲到底部切換一個細項 → 捲動位置不變
- [ ] VoiceOver 念出「Claude 5 小時，32%」

---

## 6. 需要你決定的事

| # | 問題 | 選項（★ = 建議）|
|---|---|---|
| D1 | 正常用量（<70%）的 bar 顏色 | ★ **A 石墨中性色**（平靜、紅橙更醒目）／ B 保留系統綠 ／ C Claude 暖陶土色（有品牌感，但與橙色警示太接近）|
| D2 | 時間節奏刻度 | ★ **做**（核心「好用」改進）／ 先不做 |
| D3 | 選單列 ≥90% 是否變色 | ★ **不變色，只換指針** ／ 文字變紅 |
| D4 | Provider 名稱用 New York 襯線字（更接近 Claude 的書卷氣）| ★ **不用**，維持系統字，原生一致 ／ 用（僅 provider 名稱）|
| D5 | 偏好設定改版幅度 | ★ **完整分組表單（§4）** ／ 只修 S-1、S-3、S-5 小改 |
| D6 | 實作順序 | ★ **先 A+B+C（面板與選單列，最常看到），再 D** ／ 一次全做 |
