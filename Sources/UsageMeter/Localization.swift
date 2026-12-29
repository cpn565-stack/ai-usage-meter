import Foundation

enum AppLanguage: String, CaseIterable, Identifiable {
    case system, zhHant = "zh-Hant", ja, en
    var id: String { rawValue }
    var nativeName: String {
        switch self {
        case .system: return "system"
        case .zhHant: return "繁體中文"
        case .ja:     return "日本語"
        case .en:     return "English"
        }
    }
}

enum Loc {
    /// system → 依系統偏好語言對應到實際語言。
    static func resolve(_ lang: AppLanguage) -> AppLanguage {
        guard lang == .system else { return lang }
        for code in Locale.preferredLanguages {
            let c = code.lowercased()
            if c.hasPrefix("ja") { return .ja }
            if c.hasPrefix("zh") { return .zhHant }
            if c.hasPrefix("en") { return .en }
        }
        return .zhHant
    }

    static func tr(_ key: String, _ lang: AppLanguage) -> String {
        let l = resolve(lang)
        guard let row = table[key] else { return key }   // 未知 key 原樣回傳(如模型名)
        return row[l] ?? row[.en] ?? key
    }

    private static let table: [String: [AppLanguage: String]] = [
        "app.title":   [.zhHant: "AI 用量",   .ja: "AI 使用量",       .en: "AI Usage"],
        "win.5h":      [.zhHant: "5 小時",    .ja: "5時間",          .en: "5h"],
        "win.day":     [.zhHant: "日",        .ja: "日",             .en: "Day"],
        "win.week":    [.zhHant: "週",        .ja: "週間",           .en: "Week"],
        "win.month":   [.zhHant: "月",        .ja: "月",             .en: "Month"],
        "row.loading": [.zhHant: "讀取中…",   .ja: "読み込み中…",     .en: "Loading…"],
        "row.disabled":[.zhHant: "已停用",    .ja: "無効",           .en: "Disabled"],
        "row.noProviders":[.zhHant:"沒有啟用的來源", .ja:"有効な読み取り元なし", .en:"No enabled sources"],
        "status.refreshing":[.zhHant:"更新中…", .ja:"更新中…",       .en:"Refreshing…"],
        "status.noProviders":[.zhHant:"沒有啟用的來源", .ja:"有効な読み取り元なし", .en:"No sources enabled"],
        "status.errors":[.zhHant:"%d 個來源需要確認", .ja:"%d件の読み取り元を確認", .en:"%d sources need attention"],
        "status.updated":[.zhHant:"更新於 %@", .ja:"%@に更新",       .en:"Updated %@"],
        "status.next": [.zhHant:"下次 %@",     .ja:"次回 %@",        .en:"next %@"],
        "foot.updated":[.zhHant: "更新於",    .ja: "更新",           .en: "Updated"],
        "foot.never":  [.zhHant: "尚未更新",  .ja: "未更新",         .en: "Not updated"],
        "btn.refresh": [.zhHant: "重新整理",  .ja: "更新",           .en: "Refresh"],
        "btn.quit":    [.zhHant: "結束",      .ja: "終了",           .en: "Quit"],
        "btn.prefs":   [.zhHant: "偏好設定…", .ja: "環境設定…",      .en: "Preferences…"],
        "set.title":   [.zhHant: "偏好設定",  .ja: "環境設定",       .en: "Preferences"],
        "set.general": [.zhHant: "一般",      .ja: "一般",           .en: "General"],
        "set.language":[.zhHant: "語言",      .ja: "言語",           .en: "Language"],
        "set.launch":  [.zhHant: "開機自動啟動", .ja: "ログイン時に起動", .en: "Launch at login"],
        "set.providers":[.zhHant: "讀取來源", .ja: "読み取り元",      .en: "Providers"],
        "set.version": [.zhHant: "版本",      .ja: "バージョン",      .en: "Version"],
        "lang.system": [.zhHant: "跟隨系統",  .ja: "システムに従う",  .en: "System"],
        "reset.now":   [.zhHant: "重置中",    .ja: "リセット中",      .en: "resetting"],
        "set.interval":[.zhHant: "更新頻率",  .ja: "更新頻度",        .en: "Update interval"],
        "interval.10m":[.zhHant: "10 分鐘",   .ja: "10分",           .en: "10 min"],
        "interval.30m":[.zhHant: "30 分鐘",   .ja: "30分",           .en: "30 min"],
        "interval.manual":[.zhHant:"手動",    .ja: "手動",           .en: "Manual"],
        "set.menubar": [.zhHant: "選單列顯示",.ja: "メニューバー表示",.en: "Menu bar shows"],
        "menu.all":    [.zhHant: "全部(最高)",.ja: "すべて(最大)",   .en: "All (max)"],
        "menu.codex.max":[.zhHant: "Codex(最高)", .ja: "Codex(最大)", .en: "Codex (max)"],
        "menu.gemini.active":[.zhHant: "Gemini(使用中)", .ja: "Gemini(使用中)", .en: "Gemini (active)"],
        "menu.gemini.max":[.zhHant: "Gemini(最高)", .ja: "Gemini(最大)", .en: "Gemini (max)"],
        "gemini.profile.active":[.zhHant: "使用中", .ja: "使用中", .en: "active"],
        "gemini.profile.live":  [.zhHant: "目前登入", .ja: "現在のログイン", .en: "Live"],
        "gemini.profile.standalone":[.zhHant: "獨立登入", .ja: "スタンドアロン", .en: "Standalone"],
        "gemini.profile.liveBadge":[.zhHant: "實際登入", .ja: "ログイン中", .en: "live"],
        "gemini.action.switch": [.zhHant: "切換", .ja: "切替", .en: "Switch"],
        "gemini.action.sync":   [.zhHant: "同步", .ja: "同期", .en: "Sync"],
        "gemini.action.switching":[.zhHant: "切換中…", .ja: "切替中…", .en: "Switching…"],
        "gemini.sort.label":    [.zhHant: "帳號排序", .ja: "アカウント並び順", .en: "Account sort"],
        "gemini.sort.weeklyReset": [.zhHant: "Gemini 週重置 · 最快在下", .ja: "Gemini 週リセット・近い順に下", .en: "Gemini weekly reset · soonest last"],
        "gemini.sort.gemini": [.zhHant: "Gemini 剩餘額度最多", .ja: "Gemini 残量順", .en: "Most Gemini remaining"],
        "gemini.sort.argon": [.zhHant: "Argon 剩餘額度最多", .ja: "Argon 残量順", .en: "Most Argon remaining"],
        "gemini.sort.partner": [.zhHant: "Claude/GPT 剩餘額度最多", .ja: "Claude/GPT 残量順", .en: "Most Claude/GPT remaining"],
        "gemini.recommend": [.zhHant: "★ 切換", .ja: "★ 切替", .en: "★ Switch"],
        "gemini.suggestTip": [.zhHant: "%@ 可用餘額最高，按一下切換", .ja: "%@ の残量が最も多いアカウントに切替", .en: "Switch to the account with the most %@ remaining"],
        "gemini.suggestTip.weekly": [.zhHant: "優先消耗快重置且 Gemini 週額度充足的帳號，按一下切換", .ja: "週リセットが近く Gemini 残量に余裕があるアカウントに切替", .en: "Switch to a backup with sufficient Gemini weekly quota resetting soon"],
        "gemini.cli.selected": [.zhHant: "CLI 已選", .ja: "CLI 選択中", .en: "CLI selected"],
        "gemini.cli.verified": [.zhHant: "CLI 已核對", .ja: "CLI 確認済", .en: "CLI verified"],
        "gemini.cli.unknown": [.zhHant: "已選擇設定檔，尚無法確認 CLI 登入身分。", .ja: "プロファイルを選択しました。CLI のログインは未確認です。", .en: "Profile selected. CLI login is unverified."],
        "gemini.cli.different": [.zhHant: "選定帳號與目前登入不一致，請先確認。", .ja: "選択とログインが一致しません。", .en: "The selected profile and the observed login differ."],
        "gemini.cli.notSelected": [.zhHant: "無法確認已選定目標帳號，請檢查 aisw。", .ja: "切替先を確認できません。aisw を確認してください。", .en: "Could not confirm the requested profile. Check aisw."],
        "gemini.backup": [.zhHant: "備用", .ja: "予備", .en: "Backup"],
        "usage.login": [.zhHant: "需要重新登入", .ja: "再ログインが必要", .en: "Sign in again"],
        "usage.stale": [.zhHant: "待更新", .ja: "更新待ち", .en: "Stale"],
        "usage.lastGood": [.zhHant: "上次成功 %@", .ja: "前回成功 %@", .en: "Last success %@"],
        "usage.attempt": [.zhHant: "最近嘗試 %@", .ja: "最終試行 %@", .en: "Last attempt %@"],
        "gemini.mismatch.short": [.zhHant: "登入不符", .ja: "不一致", .en: "Mismatch"],
        "gemini.sort.name":     [.zhHant: "使用中優先 · 名稱", .ja: "使用中優先 · 名前", .en: "Active, then name"],
        "gemini.sort.lowestUsage":[.zhHant: "使用中優先 · 用量最低", .ja: "使用中優先 · 使用率の低い順", .en: "Active, then lowest usage"],
        "gemini.compact.idle":  [.zhHant: "精簡收折備用帳號（點擊卡片可展開）", .ja: "予備アカウントをコンパクト表示（クリックで展開）", .en: "Compact backup accounts (click card to expand)"],
        "gemini.cli.isolate":   [.zhHant: "僅切換 agy CLI 槽位（不動桌面版）", .ja: "agy CLI スロットのみ切替（デスクトップ版を維持）", .en: "Switch agy CLI slot only (keep Desktop app)"],
        "gemini.cli.isolate.tooltip":[.zhHant: "切換與偵測 Antigravity 帳號時自動帶入 AGY_UNIFIED_LOGIN=0，讓 aisw 只寫入舊槽位（gemini/antigravity），不會導致執行中的 Antigravity 桌面版（antigravity-unified）被登出或切走。請同時在 shell（如 ~/.zshrc）設定 export AGY_UNIFIED_LOGIN=0，新開的 agy CLI 才會讀取該槽位。", .ja: "Antigravity アカウントの切替・検出時に AGY_UNIFIED_LOGIN=0 を指定し、aisw が従来スロット（gemini/antigravity）のみを更新するようにします。起動中の Antigravity デスクトップ版（antigravity-unified）はログアウト・切替されません。新しい agy CLI がこのスロットを読むよう、~/.zshrc 等にも export AGY_UNIFIED_LOGIN=0 を設定してください。", .en: "Sets AGY_UNIFIED_LOGIN=0 when switching or inspecting Antigravity accounts so aisw writes only to the legacy slot (gemini/antigravity) without signing out or switching the running Antigravity desktop app (antigravity-unified). Also add export AGY_UNIFIED_LOGIN=0 to your shell profile (e.g. ~/.zshrc) so new agy CLI sessions read that slot."],
        "gemini.keyring.read":  [.zhHant: "讀取 macOS 鑰匙圈（即時登入與 system_keyring）", .ja: "キーチェーンから読み取る（ライブ・system_keyring）", .en: "Read macOS Keychain (live & system_keyring)"],
        "gemini.keyring.tooltip":[.zhHant: "允許從 macOS 鑰匙圈讀取共用即時登入（gemini/antigravity，含並集／救援）及 aisw 的 system_keyring 設定檔（可能觸發系統密碼提示）。維持關閉（預設）時，使用檔案型設定檔絕不存取鑰匙圈、不會彈出密碼詢問。", .ja: "macOS キーチェーンから現在のライブログイン（gemini/antigravity の統合・復旧）と aisw の system_keyring プロファイルを読み取ります（パスワード入力が求められる場合があります）。オフ（既定）のままにすると、ファイル保存プロファイル使用時はキーチェーンにアクセスせずダイアログは表示されません。", .en: "Allow reading both the live Antigravity Keychain login (gemini/antigravity union & rescue) and aisw system_keyring profiles (may trigger Keychain password prompts). Keeping this off (default) guarantees zero Keychain prompts when using file-backed profiles."],
        "gemini.mismatch.tooltip":[.zhHant: "Antigravity 目前實際登入的帳號與 aisw 標記的使用中設定檔不一致", .ja: "Antigravity の実際のログインアカウントと aisw の使用中プロファイルが一致していません", .en: "Live Antigravity Keychain login differs from the active aisw profile"],
        "codex.home.default":[.zhHant: "預設", .ja: "デフォルト", .en: "default"],
        "menu.window": [.zhHant: "窗口",      .ja: "期間",           .en: "Window"],
        "bucket.max":  [.zhHant: "最高",      .ja: "最大",           .en: "Max"],
        "set.display": [.zhHant: "顯示細項",  .ja: "表示する項目",    .en: "Shown items"],
        "btn.checkUpdate":[.zhHant:"檢查更新…",.ja:"アップデートを確認…",.en:"Check for Updates…"],
        "grok.chat":   [.zhHant: "對話",      .ja: "チャット",       .en: "Chat"],
        "grok.build":  [.zhHant: "Grok Build",.ja: "Grok Build",     .en: "Grok Build"],
        "grok.imagine":[.zhHant: "Imagine",   .ja: "Imagine",        .en: "Imagine"],
        "grok.plugins":[.zhHant: "Plugins",   .ja: "Plugins",        .en: "Plugins"],
        "grok.other":  [.zhHant: "其他",     .ja: "その他",       .en: "Other"],
        // Codex 手動重置額度（plan 旁）：「重置 ×2 · 7/26」
        "codex.reset.badge": [.zhHant: "重置 ×%d · %@", .ja: "リセット ×%d · %@", .en: "×%d · %@"],
        "codex.reset.count": [.zhHant: "重置 ×%d",     .ja: "リセット ×%d",     .en: "×%d resets"],
        // 偏好設定「顯示細項」下的勾選（與 5 小時 / 週 同列）
        "codex.reset.show":  [.zhHant: "重置數量",    .ja: "リセット回数",      .en: "Reset credits"],
        // Antigravity 官方 Model Quota：Gemini Models / Claude and GPT models × Weekly + Five Hour
        // 卡片列前已有模型圓點識別，去掉多餘的「·」讓三語皆乾淨不截斷
        "gemini.bucket.gemini.5h":   [.zhHant: "Gemini 5 小時", .ja: "Gemini 5時間", .en: "Gemini 5h"],
        "gemini.bucket.gemini.week": [.zhHant: "Gemini 週",     .ja: "Gemini 週間",  .en: "Gemini Week"],
        "gemini.bucket.argon.5h":    [.zhHant: "Argon 5 小時",  .ja: "Argon 5時間",  .en: "Argon 5h"],
        "gemini.bucket.argon.week":  [.zhHant: "Argon 週",      .ja: "Argon 週間",   .en: "Argon Week"],
        "gemini.bucket.partner.5h":  [.zhHant: "Claude 5 小時", .ja: "Claude 5時間", .en: "Claude 5h"],
        "gemini.bucket.partner.week":[.zhHant: "Claude 週",     .ja: "Claude 週間",  .en: "Claude Week"],
        // UI Refresh: 注意橫幅、狀態過舊、tooltip 節奏與絕對時刻、偏好設定分組
        "banner.exhausted.reset": [.zhHant: "%@ %@ 已用完 · %@ 後恢復",  .ja: "%@ %@ 上限到達 · %@後に回復",   .en: "%@ %@ exhausted · resets in %@"],
        "banner.exhausted":       [.zhHant: "%@ %@ 已用完",              .ja: "%@ %@ 上限到達",                .en: "%@ %@ exhausted"],
        "banner.high.reset":      [.zhHant: "%@ %@ 已用 %d%% · %@ 後重置", .ja: "%@ %@ %d%%使用 · %@後にリセット", .en: "%@ %@ at %d%% · resets in %@"],
        "banner.high":            [.zhHant: "%@ %@ 已用 %d%%",           .ja: "%@ %@ %d%%使用",                .en: "%@ %@ at %d%%"],
        "banner.more":            [.zhHant: "另 %d 項",                  .ja: "ほか%d件",                      .en: "+%d more"],
        "banner.status.exhausted":[.zhHant: "已用完",                    .ja: "上限",                          .en: "100%"],
        "status.stale":           [.zhHant: "資料可能過舊",              .ja: "データが古い可能性",             .en: "may be stale"],
        "tip.elapsed":            [.zhHant: "已過 %d%%",                 .ja: "経過 %d%%",                     .en: "%d%% elapsed"],
        "tip.used":               [.zhHant: "已用 %d%%",                 .ja: "使用 %d%%",                     .en: "%d%% used"],
        "tip.resetsAt":           [.zhHant: "重置於 %@",                 .ja: "%@ にリセット",                 .en: "resets %@"],
        "date.today":             [.zhHant: "今天",                      .ja: "今日",                          .en: "Today"],
        "date.tomorrow":          [.zhHant: "明天",                      .ja: "明日",                          .en: "Tomorrow"],
        "set.menubar.section":    [.zhHant: "選單列",                    .ja: "メニューバー",                  .en: "Menu bar"],
        "set.menubar.source":     [.zhHant: "顯示來源",                  .ja: "表示対象",                      .en: "Source"],
        "set.menubar.preview":    [.zhHant: "預覽",                      .ja: "プレビュー",                    .en: "Preview"],
        "set.sourcesAndItems":    [.zhHant: "來源與顯示項目",            .ja: "ソースと表示項目",              .en: "Sources & items"],
        "set.accounts":           [.zhHant: "帳號",                      .ja: "アカウント",                    .en: "Accounts"],
        // 外觀偏好（UI v2）
        "pref.appearance":        [.zhHant: "外觀",                      .ja: "外観",                          .en: "Appearance"],
        "pref.appearance.system": [.zhHant: "跟隨系統",                  .ja: "システム",                      .en: "System"],
        "pref.appearance.light":  [.zhHant: "淺色",                      .ja: "ライト",                        .en: "Light"],
        "pref.appearance.dark":   [.zhHant: "深色",                      .ja: "ダーク",                        .en: "Dark"],
        // 系統維護通知（OPT-07）
        "notify.maintenance.title": [
            .zhHant: "AI Usage Meter 需要更新",
            .ja: "AI Usage Meter のアップデートが必要です",
            .en: "AI Usage Meter Update Needed",
        ],
        "notify.maintenance.body": [
            .zhHant: "%@ 用量讀取失敗，供應商 API 可能已變更。%@",
            .ja: "%@ の使用量を読み取れませんでした。API の仕様が変更された可能性があります。%@",
            .en: "Failed to read %@ usage; the provider API may have changed. %@",
        ],
        "notify.maintenance.http": [
            .zhHant: "端點回傳 HTTP %d。",
            .ja: "エンドポイントが HTTP %d を返しました。",
            .en: "Endpoint returned HTTP %d.",
        ],
        "notify.maintenance.schema": [
            .zhHant: "回應結構與預期不符。",
            .ja: "応答データの形式が想定と異なります。",
            .en: "Response format did not match the expected schema.",
        ],
    ]
}
