# UI 色彩與底色規格 v2 — 鎖定啟用態底色 × 語意色階 × 微卡片（2026-12-03）

> 狀態：**已實作完成（A–F 階段全數落地，debug / release 建置、36 項 self-test 與 2x 明暗離線預覽視覺 QA 均通過）**。延續 `UI_REFRESH_SPEC_20261203.md`（版面、節奏刻度、倒數合併等已落地），本份處理 **底色穩定化／語意與品牌色彩／低調微卡片／外觀偏好**，不動任何 provider 抓取、憑證、更新邏輯。
> 定案預覽圖：[`docs/mockups/ui_color_surface_20261203.png`](docs/mockups/ui_color_surface_20261203.png)（原始 HTML 同目錄）。

![mockup](docs/mockups/ui_color_surface_20261203.png)

---

## 0. 已確認決策一覽（2026-12-03 拍板）

| # | 項目 | 定案結果 |
|---|---|---|
| **D1** | 進度條配色 | **A 語意色階漸層**（`<70%` 青綠→天藍、`70–89%` 琥珀→橘、`≥90%` 紅＋微光暈）；品牌色只用於小圖塊、模型圓點與方案徽章 |
| **D2** | 面板形式與底色穩定 | **保留原生 `NSPopover`（含頂部小箭頭），強制維持啟用（Active）狀態**，修掉未啟用時掉成 `#4F4F4F` 暗灰的 bug |
| **D3** | 背景材質切換選項 | **不提供**（偏好設定不額外做半透明／實色切換，單一固定模式）|
| **D4** | 預設外觀 | **跟隨系統**（偏好設定新增「一般 › 外觀：跟隨系統｜淺色｜深色」）|
| **D5** | 帳號分組卡片 | **微卡片化（稍微分開、不用太明顯）**：低對比柔白／微亮色塊、不畫重框線，「使用中」僅淡綠細邊點綴 |
| **D6** | 淺色底色調 | **維持截圖 2 的啟用態霧灰（`~#D6D7D9`）**，所有文字與進度條依 `#D6D7D9`／微卡片 `#E3E4E5` 重新驗算 WCAG AA 對比 |

---

## 1. 現況診斷與根因驗證（macOS 26.6 實測確認）

同一個面板、同樣在黑色終端機背景前，實機出現兩種截然不同的底色：

| | 截圖 1（「秀斗」未啟用態）| 截圖 2（正常啟用態，使用者偏好）|
|---|---|---|
| 背景取樣 | `#4F4F4F`（深灰，中段被終端機綠字染成 `#4F514E`）| `#D6D7D9`（均勻淺霧灰色塊）|
| 主文字對比 | 黑字 on `#4F4F4F` ≈ **2.6 : 1** ❌ | ≈ 12.5 : 1 ✅ |
| 標題對比 | `#171717` ≈ **2.2 : 1** ❌ | ✅ |
| Bar 軌道 vs 背景 | `#434343` vs `#4F4F4F` ≈ **1.2 : 1**（軌道消失）| 清晰可辨 ✅ |

**實測確認根因（透過 AppKit 視圖階層檢測驗證）：**
1. `App.swift` 的 `togglePopover()` 呼叫 `popover.show(...)` 時**未呼叫 `NSApp.activate`**。本 app 為 `.accessory`（無 Dock 圖示），從其他 app 點擊選單列圖示時 `NSApp.isActive == false`、`_NSPopoverWindow.isKeyWindow == false`。
2. `NSPopover` 外框 `NSPopoverFrame`（繼承自 `NSVisualEffectView`）預設 `state == .followsWindowActiveState (0)`；未啟用時內層 `NSGlassView` 在黑底視窗前會退化為深灰暗透材質（`#4F4F4F`），但 `effectiveAppearance` 仍為淺色 `VibrantLight`，造成黑字疊深灰。
3. 在未啟用的 `.accessory` transient popover 內點擊一般文字或背景不會觸發 `NSApp.activate`，所以「按它也不會變回淺色底」；只有先前開過偏好設定（`openSettings()` 有呼叫 `NSApp.activate`）讓 app 處於 active 時，才會呈現截圖 2 的 `#D6D7D9`。

**色彩面的現況問題：**

| # | 問題 |
|---|---|
| C-1 | `<70%` 全部是石墨灰，整個面板只有「紅」一個顏色；多個帳號長得一模一樣，掃視缺乏錨點 |
| C-2 | 「使用中」帳號只有小綠字徽章，與備用帳號區隔略弱 |
| C-3 | `Gemini・週間 / Gemini・5時間 / Claude・週間` 每組重複，模型名稱只能靠讀字分辨 |
| C-4 | 方案徽章（Plus / Business）與「重置 ×2」同一種灰，資訊層級相同 |
| C-5 | 多帳號清單純靠留白分隔，加上低調微卡片能稍微拉出區塊感又不顯雜亂 |

---

## 2. 底色穩定化規格（D2、D3、D6）

保留原生 `NSPopover`（維持系統圓角與頂部箭頭，無接縫、無私有 API 風險），以 **3 道公開 API 保險** 讓面板永遠鎖定在截圖 2 的啟用態底色：

| 步驟 | 位置 | 做法 | 效果 |
|---|---|---|---|
| 1 | `App.swift` `togglePopover()` | `popover.show(...)` 前後呼叫 `NSApp.activate(ignoringOtherApps: true)`，並對 `popover.contentViewController?.view.window` 呼叫 `makeKey()` | 點開瞬間即為 active + key window，不再落入 `#4F4F4F`；同時 `⌘R / ⌘, / ⌘Q / Esc` 一打開就能直接按 |
| 2 | `MenuView.swift` `PanelRootView` | 覆寫 `viewDidMoveToWindow()`：沿 `superview` 鏈找到外層 `NSVisualEffectView`（即 `NSPopoverFrame`），設定 `state = .active` | 即使視窗短暫失焦，外框與箭頭材質也強制維持 active 色塊，不會閃回暗灰 |
| 3 | `App.swift` 外觀同步 | 依偏好設定（跟隨系統／淺色／深色）將 `popover.appearance` 明確設為非 vibrant 的 `NSAppearance(named: .aqua)` 或 `.darkAqua` | 避免 `VibrantLight` 過度透色，鎖住淺色 `~#D6D7D9`／深色 `~#232428` 穩定霧面底色 |

> 備註：不在偏好設定提供半透明／實色切換（D3）。若未來 macOS 大改版改變 `NSPopover` 行為，再評估切換為自繪無箭頭 `NSPanel`。

---

## 3. Design Tokens（新檔 `Theme.swift`）

集中於 `Sources/UsageMeter/Theme.swift`，全部透過 `NSColor(name: nil) { appearance in ... }` 依 `effectiveAppearance` 動態解析（遵守既有 `NSColor.dynamic` 規範，避免靜態烘焙 Aqua 黑色）。

### 3.1 表面、微卡片與文字（針對 `#D6D7D9` 淺色底校準）

| Token | 淺色（底 `~#D6D7D9`）| 深色（底 `~#232428`）| 用途 |
|---|---|---|---|
| `card.fill` | `white 32%`（合成約 `#E3E4E5`）| `white 4.5%`（合成約 `#2D2E32`）| 帳號微卡片底（稍微分開、不明顯）|
| `card.border` | `white 38%` | `white 4.5%` | 微卡片 1px 柔和邊 |
| `card.activeFill` | `#1A8732` `3.5%` → `card.fill` | `#32D74B` `4%` → `card.fill` | 使用中帳號極淡頂部漸層 |
| `card.activeBorder` | `#1A8732` `22%` | `#32D74B` `24%` | 使用中帳號低調細邊 |
| `card.errorBorder` | `systemOrange` `30%` | `systemOrange` `32%` | 有錯誤的帳號卡片細邊 |
| `separator` | `black 8%` | `white 8%` | Footer 上方分隔線 |
| `text.primary` | `#16171A` | `#F3F4F6` | 標題、帳號名、正常百分比 |
| `text.secondary` | `#464951` | `#B4B8C2` | 列標籤、狀態列、Footer 按鈕 |
| `text.tertiary` | `#555962` | `#989DA8` | 重置倒數、快捷鍵、`·` 分隔點 |
| `track` | `black 8.5%` | `white 10%` | 進度條軌道 |
| `tick` / `tick.over` | `black 42%` / `82%` | `white 55%` / `92%` | 時間節奏刻度（正常／超速）|

> 為什麼不用系統 `tertiaryLabelColor`：在 `#D6D7D9` 底色上系統三級灰只有約 `2.3 : 1`，倒數計時會發虛；改用實色 `#555962`／`#989DA8` 後對比達 `4.9–5.7 : 1`。

### 3.2 語意色階（D1 = A 案，進度條左→右漸層）

| 狀態 | 淺色漸層 | 深色漸層 | 百分比文字色 |
|---|---|---|---|
| 正常 `<70%` | `#0F766E → #0369A1` | `#2DD4BF → #38BDF8` | `text.primary`（medium）|
| 注意 `70–89%` | `#D97706 → #C2410C` | `#FBBF24 → #FB923C` | 淺 `#9A3412`／深 `#FBBF24`（semibold）|
| 危險 `≥90%` | `#E03131 → #B91C1C` | `#FF7A6B → #FF5247` | 淺 `#B91C1C`／深 `#FF6B5E`（semibold）|
| 危險微光暈 | `#C92A2A 24%`，blur 6 | `#FF5247 38%`，blur 7 | — |

### 3.3 品牌識別色（僅用於小面積點綴）

| 對象 | 淺色 | 深色 | 出現位置 |
|---|---|---|---|
| Codex | `#0D9470 → #10B981` | `#10A37F → #34D399` | Provider 16pt 圖塊、方案徽章（Plus / Business）|
| Gemini | `#3B82F6 → #7C5CE6` | `#4796E3 → #9177C7` | Provider 16pt 圖塊、`gemini.*` 模型圓點 |
| Claude | `#C25E3C` | `#D97757` | Provider 16pt 圖塊、`partner.*` 模型圓點、方案徽章 |
| Grok / Grok Bot | `#2B2D31 → #111214` | `#E5E7EB → #9CA3AF` | Provider 16pt 圖塊、方案徽章 |
| 使用中狀態 | `#1A8732` | `#32D74B` | 「使用中」綠點徽章、使用中微卡片細邊 |
| 切換動作 | `#0A66E6` | `#529DFF` | 「切替／切換」膠囊按鈕 |

**模型歸屬規則**（依 `UsageBucket.key` 前綴判定，不靠顯示字串）：
- Gemini 卡片內：`gemini.*`、`argon.*` → Gemini 藍紫圓點；`partner.*` → Claude 陶土圓點。
- 單一模型家族的 Provider（Codex、Claude、Grok、Grok Bot）列標籤前**不加圓點**，保持乾淨。

---

## 4. 元件規格

### 4.1 Header
- 左側新增 **25×25pt App 圖塊**（圓角 `6.5pt`，`135°` 漸層 `ok-a → ok-b → gemini-b`，內繪白色儀表 SF Symbol）。
- 標題 `13pt semibold`（`text.primary`）；狀態列 `10.5pt regular`（`text.secondary`，過期／錯誤維持 `systemOrange`）。
- 外距：上 `14pt`／左右 `14pt`／下 `11pt`。重新整理按鈕 `24×24pt`，hover 底 `text.primary 8%`。

### 4.2 帳號微卡片（D5：稍微分開、不用太明顯）
| 項目 | 規格 |
|---|---|
| 面板左右外距 | `10pt`（卡片寬 `300pt`）|
| 卡片內距 | 上下 `9pt` ／ 左右 `11pt`（內部可用寬度 `278pt`）|
| 卡片間距 | `7pt`（取代原本純留白 `16pt`，總高與現行相近）|
| 圓角 / 邊框 | `10pt continuous` ／ `1px card.border`（無陰影、無深色框線）|
| 使用中帳號 | `1px card.activeBorder` ＋ `card.activeFill` 極淡漸層 |
| 錯誤帳號 | `1px card.errorBorder`，錯誤訊息列維持三角形圖示 |

### 4.3 卡片標題列
- **Provider 小圖塊**：`16×16pt`、圓角 `4.5pt`、品牌漸層底＋白色向量圖示（Codex `chevron.left.forwardslash.chevron.right`、Gemini 四芒星自繪 path、Claude 星芒、Grok 閃電；不使用官方商標圖檔）。
- **名稱**：`13pt semibold` `text.primary`，帳號分隔符 `·` 用 `text.tertiary`。
- **方案徽章**（Plus / Business / Pro / SuperGrok）：套對應 Provider 識別色（`14%` 淡底＋品牌色字）；次要資訊徽章（如 `重置 ×2 · 12/13`）維持中性灰（`text.primary 7%` 底＋`text.secondary` 字），拉開主次層級。
- **使用中徽章**：`5pt` 實心綠點＋綠字＋`14%` 淡綠底。
- **切換按鈕（「切替／切換」）**：改為輕量描邊膠囊（`accent 9%` 極淡底 ＋ `1px accent 28%` 細邊 ＋ `accent` 字，hover 提升至 `18%` 底）；「同步」維持橘色提示。

### 4.4 用量列
| 欄位 | 規格 |
|---|---|
| 標籤欄 `barLabelWidth` | `86pt`；Gemini 卡片顯示 `5.5pt` 模型圓點＋`5pt` 間距＋文字（文案精簡為 `Gemini 週間` / `Claude 週間`，去掉中間多餘的 `·`，視覺更乾淨且三語皆不截斷）|
| 進度條 `BarView` | 高 `6pt`、圓角 `3pt`；填色改用 `CAGradientLayer`（`startPoint: (0, 0.5) → endPoint: (1, 0.5)`）；`≥90%` 啟用柔和光暈 |
| 時間節奏刻度 | 寬 `2pt`（原 `1.5pt`）、高 `10pt`、圓角 `1pt` |
| 百分比 | `38pt`，`12pt` 等寬數字；`<70%` medium、`≥70%` semibold 並套語意文字色 |
| 重置倒數 | `≥44pt`，`10.5pt` 等寬數字 `text.tertiary`；`<1h` 轉橘色提醒 |

### 4.5 注意橫幅（≥90%）與 Footer
- **注意橫幅**：左右外距對齊微卡片（`10pt`），圓角 `8pt`，危險色 `12%` 底（hover `18%`）＋左側 `3pt` 危險實色飾條，點擊捲動至對應卡片。
- **Footer**：上方 `1px separator`（左右內縮 `14pt`），按鈕文字 `12pt text.secondary`、快捷鍵 `10.5pt text.tertiary`。

---

## 5. 偏好設定新增（D4）

於「一般」分組新增一列：
- **外觀（Appearance）**：分段選擇器 `NSSegmentedControl` — `跟隨系統（預設）｜淺色｜深色`。
- 儲存於 `Prefs.shared.appearanceMode`（`system` / `light` / `dark`），變更時即時更新：
  1. `popover.appearance`（`system` 時依系統當前暗亮解析為 `.aqua` 或 `.darkAqua`；並監聽系統暗亮切換通知即時同步）
  2. `settingsWC?.window?.appearance`
- 新增三語系文案：`pref.appearance`、`pref.appearance.system`、`pref.appearance.light`、`pref.appearance.dark`。

---

## 6. 無障礙與對比驗算（以 `#D6D7D9` 底 ／ `#E3E4E5` 微卡片實算）

| 組合 | 淺色（微卡片 / 面板底）| 深色（微卡片 / 面板底）| WCAG 門檻 |
|---|---|---|---|
| `text.primary` | **14.1** / 12.5 | **12.3** / 14.1 | ≥ 4.5 ✅ |
| `text.secondary` | **7.1** / 6.3 | **6.8** / 7.8 | ≥ 4.5 ✅ |
| `text.tertiary`（倒數、快捷鍵）| **5.5** / 4.9 | **5.0** / 5.7 | ≥ 4.5 ✅ |
| 注意百分比文字（70–89%）| **5.7** | **8.1** | ≥ 4.5 ✅ |
| 危險百分比文字（≥90%）| **5.1** | **4.9** | ≥ 4.5 ✅ |
| 正常 bar（漸層深端）| **4.7** | **7.3** | ≥ 3.0 ✅ |
| 注意 bar（漸層深端）| **4.1** | **8.1** | ≥ 3.0 ✅ |
| 危險 bar（漸層深端）| **5.1** | **5.3** | ≥ 3.0 ✅ |
| 對照：現況「秀斗」狀態主文字 | **2.6** ❌ | — | |

- **增加對比（Increase Contrast）**開啟時：微卡片邊框加深至 `black 16%` / `white 18%`、`text.tertiary` 升級為 `text.secondary`、進度條改單色深端填滿。
- **VoiceOver**：裝飾性小圖塊與模型圓點設 `setAccessibilityElement(false)`，不干擾朗讀。

---

## 7. 實作計畫（確認後執行）

| 階段 | 內容 | 主要檔案 |
|---|---|---|
| **A** | 建立 `Theme.swift`：表面／微卡片／文字／語意漸層／品牌識別 Token 與 bucket key 對照 | `Sources/UsageMeter/Theme.swift`（新檔）|
| **B** | 底色穩定化與外觀同步：`togglePopover` 啟用與 `makeKey`、`NSPopoverFrame.state = .active`、系統暗亮監聽與 `popover.appearance` 綁定 | `Sources/UsageMeter/App.swift`、`MenuView.swift` |
| **C** | 面板視覺升級：Header 圖塊、帳號微卡片、Provider 小圖塊、模型圓點、方案品牌色徽章、描邊切換鈕 | `Sources/UsageMeter/MenuView.swift` |
| **D** | `BarView` 升級：`CAGradientLayer` 語意漸層、≥90% 柔和光暈、`2pt` 節奏刻度 | `Sources/UsageMeter/MenuView.swift` |
| **E** | 外觀偏好設定與三語系文案（含 Gemini 列標籤精簡）| `Prefs.swift`、`SettingsView.swift`、`Localization.swift` |
| **F** | Self-test 與預覽驗證：WCAG 對比自動守門、模型識別對照、微卡片布局不溢出、`--render-preview` 明暗輸出 | `PanelLayoutSelfTests.swift`、`CHANGELOG.md` |

### 7.1 Self-test 驗收守門
1. **WCAG 對比守門**：在 `.aqua` 與 `.darkAqua` 下解析 `Theme` 所有文字與進度條 Token，自動計算對 `#D6D7D9`／`#E3E4E5` 與 `#232428`／`#2D2E32` 的對比度，低於門檻直接 fail。
2. **微卡片＋圓點欄寬守門**：三語系所有 bucket 標籤（含 `5.5pt` 圓點＋`5pt` 間距）必須完整塞入 `barLabelWidth` 不產生 `...`，且 `rightmostContentX <= panelWidth`。
3. **啟用態設定驗證**：面板掛入視窗後，外層 `NSVisualEffectView`（若存在）之 `state` 必為 `.active`。
4. 既有 33 項布局與邏輯回歸測試全數通過。
