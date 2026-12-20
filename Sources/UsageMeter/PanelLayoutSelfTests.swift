import Foundation
import AppKit

/// Popover 布局回歸測試:不連網,用固定 fixture 驗證:
/// 1. 寬度固定、右側不被裁切
/// 2. header / 重新整理按鈕在面板內可見
/// 3. 取消細項後高度會變矮(不再留空白也不裁 header)
enum PanelLayoutSelfTests {
    struct Failure: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    @MainActor
    static func run() throws -> [String] {
        // AppKit 布局需要 shared application。
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)

        let prefsBackup = Prefs.shared.snapshotForTest()
        defer { Prefs.shared.restoreForTest(prefsBackup) }

        let store = UsageStore(skipInitialRefresh: true)
        let fixture = makeFixture()
        store.replaceResultsForTest(fixture)

        // 全部細項開啟
        Prefs.shared.applyTestDisplay(
            enabledProviders: ProviderID.allCases,
            buckets: fixture.mapValues { $0.buckets.map(\.key) }
        )
        Prefs.shared.language = .zhHant

        let panel = PanelViewController(store: store, openSettings: {})
        let full = panel.probeLayoutForTest()
        try assertBasicLayout(full, label: "full")

        // 只留每家一條 bucket → 高度必須明顯下降
        var leanBuckets: [ProviderID: [String]] = [:]
        for (p, usage) in fixture {
            leanBuckets[p] = usage.buckets.first.map { [$0.key] } ?? []
        }
        Prefs.shared.applyTestDisplay(enabledProviders: ProviderID.allCases, buckets: leanBuckets,
                                      seen: fixture.mapValues { $0.buckets.map(\.key) })
        let lean = panel.probeLayoutForTest()
        try assertBasicLayout(lean, label: "lean")

        let shrink = full.contentSize.height - lean.contentSize.height
        try expect(shrink >= 40,
                   "取消細項後高度應至少矮 40pt,實際 full=\(Int(full.contentSize.height)) lean=\(Int(lean.contentSize.height)) delta=\(Int(shrink))")

        // 再加回全部,高度應回升(防「只會長大不會縮小」或「卡住」)
        Prefs.shared.applyTestDisplay(
            enabledProviders: ProviderID.allCases,
            buckets: fixture.mapValues { $0.buckets.map(\.key) }
        )
        let fullAgain = panel.probeLayoutForTest()
        try assertBasicLayout(fullAgain, label: "full-again")
        try expect(abs(fullAgain.contentSize.height - full.contentSize.height) < 8,
                   "恢復全部細項後高度應回到接近原值 full=\(Int(full.contentSize.height)) again=\(Int(fullAgain.contentSize.height))")

        // formatReset 長度:確保 bar row 設計寬度夠放
        let resetSample = formatReset(Date().addingTimeInterval(6 * 86400 + 7 * 3600), lang: .zhHant)
        try expect(resetSample.count >= 4, "formatReset 應產出可顯示字串,得 \(resetSample)")

        // 回歸：確保所有語系的 Gemini / Claude 標籤都能完整塞進 barLabelWidth 不被截成 `...`
        try assertBarLabelsFit(fixture)

        // 回報案回歸:API 正常回 4 桶，但 enabledBuckets 存著 fallback 時代的舊子集，
        // 週額度被過濾掉。舊子集 + 新桶 → 新桶要自動顯示；親手關的 → 維持關閉。
        try testStaleSubsetReshowsNewBuckets()
        try testTwoCodexRowsLayout()
        try testMultiSeatCodexPreferencesAndVisibility()
        try testMultiGeminiLayoutWithBadgesAndSwitch()
        try testGeminiSortOrderActiveThenLowestUsage()
        try testGeminiTransientErrorPreservesBuckets()
        try testPaceTickMathAndAccessibility()
        try testSharedResetConsolidation()
        try testAttentionBannerLayoutAndLines()
        try testTriLingualNewLocalizationKeys()
        try testMenuBarGaugeSymbols()
        try testSettingsScrollPreservation(fixture: fixture)
        try testThemeWCAGContrastGate()
        try testBrandAndModelIdentityMapping()
        try testActivePopoverSurfaceEnforcement()
        try testActiveGeminiMenuBarAndAllAlignment()
        try testCompactBackupGeminiCardsLayout()

        return [
            "✓ Panel layout full \(Int(full.contentSize.width))×\(Int(full.contentSize.height))",
            "✓ Panel layout lean \(Int(lean.contentSize.width))×\(Int(lean.contentSize.height)) (Δ\(Int(shrink))pt)",
            "✓ Panel shrinks when buckets hidden",
            "✓ Header + refresh button inside bounds",
            "✓ Content width not clipped past panel",
            "✓ Bar labels (+ Gemini model dot) fit label column",
            "✓ Stale bucket subset still shows new buckets",
            "✓ Two Codex account rows layout",
            "✓ Multi-seat Codex discovery, Preferences toggles & independent visibility",
            "✓ Multi-account Gemini badges + switch button fit panelWidth",
            "✓ Gemini sort order (active + lowest usage + nil last)",
            "✓ Gemini transient error preserves existing buckets",
            "✓ Pace tick math & BarView accessibility",
            "✓ Shared reset countdown consolidation",
            "✓ Attention banner placement & <=2 lines across zh-Hant/ja/en",
            "✓ N12: Tri-lingual UI Refresh, Appearance & v0.3.0 localization keys",
            "✓ Menu bar dynamic gauge symbol mapping",
            "✓ Settings grouped form preserves scroll position on rebuild",
            "✓ Theme WCAG AA contrast gate (Light #D6D7D9/#E3E4E5 & Dark #232428/#2D2E32)",
            "✓ Brand & Gemini bucket model identity mapping",
            "✓ PanelRootView enforces NSVisualEffectView.state = .active",
            "✓ N01 & N02: Menu bar gemini:__active__ tracking, window fallback & 'all' primary alignment",
            "✓ N03: Compact backup Gemini cards layout, 100% critical red text & <=320pt bounds",
        ]
    }

    /// 所有語系下已知的 bucket 標籤都必須塞進 barLabelWidth，否則會被截成 `...`。
    @MainActor
    private static func assertBarLabelsFit(_ fixture: [ProviderID: ProviderUsage]) throws {
        let font = NSFont.systemFont(ofSize: 11)
        var keys = Set<String>()
        for usage in fixture.values { for b in usage.buckets { keys.insert(b.label) } }
        keys.formUnion(["win.5h", "win.week",
                        "gemini.bucket.gemini.5h", "gemini.bucket.gemini.week",
                        "gemini.bucket.argon.5h", "gemini.bucket.argon.week",
                        "gemini.bucket.partner.5h", "gemini.bucket.partner.week",
                        "grok.chat", "grok.build", "grok.imagine", "grok.other"])
        for lang in [AppLanguage.zhHant, AppLanguage.ja, AppLanguage.en] {
            for key in keys {
                let s = Loc.tr(key, lang)
                let textW = (s as NSString).size(withAttributes: [.font: font]).width
                let dotOverhead: CGFloat = key.hasPrefix("gemini.bucket.") ? (modelDotDiameter + modelDotSpacing) : 0
                let totalW = textW + dotOverhead
                try expect(totalW <= barLabelWidth,
                           "標籤欄太窄:[\(lang.rawValue)]「\(s)」需 \(Int(ceil(totalW)))pt (含圓點 \(Int(ceil(dotOverhead)))pt),欄寬僅 \(Int(barLabelWidth))")
            }
        }
    }

    /// 舊顯示子集 + API 新增桶 → 新桶自動顯示；親手關掉的維持關閉；
    /// fallback（桶不全）時開關不丟掉沒看到的桶的選擇。
    @MainActor
    private static func testStaleSubsetReshowsNewBuckets() throws {
        let reset = Date().addingTimeInterval(3600)
        func bucket(_ key: String) -> UsageBucket {
            UsageBucket(key: key, label: key, usedPercent: 10, resetsAt: reset, defaultOn: true)
        }
        let four = [bucket("gemini.week"), bucket("gemini.5h"),
                    bucket("partner.week"), bucket("partner.5h")]
        let fullKeys = Set(four.map(\.key))
        // 模擬回報案：存檔是 fallback 時代的舊子集，週額度從沒看過
        Prefs.shared.applyTestDisplay(enabledProviders: [.gemini],
                                      buckets: [.gemini: ["gemini.5h", "partner.5h"]])
        var eff = Prefs.shared.effectiveEnabled("gemini", buckets: four)
        try expect(eff == fullKeys, "舊子集 + 新桶應自動顯示新桶，得 \(eff.sorted())")
        // 親手關掉 partner.week → 下次刷新仍維持關閉
        Prefs.shared.toggle("gemini", "partner.week", on: false, buckets: four)
        eff = Prefs.shared.effectiveEnabled("gemini", buckets: four)
        try expect(eff == fullKeys.subtracting(["partner.week"]),
                   "親手關掉的桶應維持關閉，得 \(eff.sorted())")
        // fallback（桶不全）時開 "gemini.5h"，不應丟掉沒看到的 gemini.week
        Prefs.shared.toggle("gemini", "gemini.5h", on: true,
                            buckets: [bucket("gemini.5h"), bucket("partner.5h")])
        eff = Prefs.shared.effectiveEnabled("gemini", buckets: four)
        try expect(eff == fullKeys.subtracting(["partner.week"]),
                   "fallback 時開關不應丟失週額度，得 \(eff.sorted())")
    }

    /// 兩個獨立 Codex 帳號應並排成兩列，且不裁切。
    @MainActor
    private static func testTwoCodexRowsLayout() throws {
        let reset = Date().addingTimeInterval(3600)
        func buckets() -> [UsageBucket] {
            [
                UsageBucket(key: "5h", label: "win.5h", usedPercent: 10, resetsAt: reset, defaultOn: true),
                UsageBucket(key: "week", label: "win.week", usedPercent: 20, resetsAt: reset, defaultOn: true),
            ]
        }
        let plus = ProviderUsage(provider: .codex, accountKey: "acct-plus", accountLabel: "default",
                                 buckets: buckets(), plan: "Plus", error: nil, updatedAt: Date())
        let work = ProviderUsage(provider: .codex, accountKey: "acct-work", accountLabel: "work",
                                 buckets: buckets(), plan: "Business", error: nil, updatedAt: Date())
        let claude = ProviderUsage(provider: .claude, buckets: buckets(), plan: "Pro", error: nil, updatedAt: Date())
        let store = UsageStore(skipInitialRefresh: true)
        store.replaceResultsForTest([plus, work, claude])
        Prefs.shared.applyTestDisplay(enabledProviders: [.codex, .claude],
                                      buckets: [.codex: ["5h", "week"], .claude: ["5h", "week"]])
        Prefs.shared.language = .zhHant
        let panel = PanelViewController(store: store, openSettings: {})
        let probe = panel.probeLayoutForTest()
        try assertBasicLayout(probe, label: "two-codex")
        try expect(store.visibleCodexCount == 2, "visible Codex count should be 2")
        try expect(plus.rowTitle(multiCodex: true, lang: .zhHant) == "Codex · 預設",
                   "default account title")
        try expect(work.rowTitle(multiCodex: true, lang: .zhHant) == "Codex · work",
                   "work account title")
    }

    /// 同一 Team/Business workspace 多席位 + 跨方案多組 Codex 帳號：偏好設定可逐一勾選隱藏，不連坐同 workspace 其他帳號。
    @MainActor
    private static func testMultiSeatCodexPreferencesAndVisibility() throws {
        let reset = Date().addingTimeInterval(3600)
        func buckets(_ p: Double) -> [UsageBucket] {
            [
                UsageBucket(key: "5h", label: "win.5h", usedPercent: p, resetsAt: reset, defaultOn: true),
                UsageBucket(key: "week", label: "win.week", usedPercent: max(1, p - 10), resetsAt: reset, defaultOn: true),
            ]
        }

        let sharedTeam = "6fb443ea-team"
        let accounts: [CodexAccount] = [
            CodexAccount(accountId: sharedTeam, seatIdentity: "user-jimmy", userId: "user-jimmy",
                         email: "jimmy@example.com", planHint: "team", homePath: "/Users/test/.codex",
                         homeLabel: "default", aliasLabel: "jimmy", alternateHomePaths: ["/Users/test/.codex-jimmy"],
                         isDefault: true, lastRefresh: Date()),
            CodexAccount(accountId: sharedTeam, seatIdentity: "user-doris", userId: "user-doris",
                         email: "doris@example.com", planHint: "team", homePath: "/Users/test/.codex-doris",
                         homeLabel: "doris", isDefault: false, lastRefresh: Date()),
            CodexAccount(accountId: sharedTeam, seatIdentity: "user-mike", userId: "user-mike",
                         email: "mike@example.com", planHint: "team", homePath: "/Users/test/.codex-mikehuang333",
                         homeLabel: "mikehuang333", isDefault: false, lastRefresh: Date()),
            CodexAccount(accountId: "6c7052b2-plus", seatIdentity: "user-mike", userId: "user-mike",
                         email: "mike@example.com", planHint: "plus", homePath: "/Users/test/.codex-personal",
                         homeLabel: "personal", isDefault: false, lastRefresh: Date()),
            CodexAccount(accountId: "d0b87716-work", seatIdentity: "user-work", userId: "user-work",
                         email: "work@example.com", planHint: "team", homePath: "/Users/test/.codex-work",
                         homeLabel: "work", isDefault: false, lastRefresh: Date()),
        ]
        let usages: [ProviderUsage] = zip(accounts, [99.0, 20.0, 5.0, 78.0, 65.0]).map { acct, pct in
            var u = CodexProvider.placeholder(acct)
            u.buckets = buckets(pct)
            u.updatedAt = Date()
            return u
        }

        let store = UsageStore(skipInitialRefresh: true)
        store.codexDiscovery = CodexDiscovery(accounts: accounts, skipped: [])
        store.replaceResultsForTest(usages)
        Prefs.shared.applyTestDisplay(enabledProviders: [.codex], buckets: [.codex: ["5h", "week"]])
        Prefs.shared.language = .zhHant

        let panel = PanelViewController(store: store, openSettings: {})
        let probeAll = panel.probeLayoutForTest()
        try assertBasicLayout(probeAll, label: "five-codex-all")
        try expect(store.visibleCodexCount == 5, "all 5 Codex seats should be visible initially, got \(store.visibleCodexCount)")

        let wc = SettingsWindowController(store: store)
        defer { wc.close() }
        guard let rootView = wc.window?.contentView else {
            throw Failure(message: "SettingsWindowController missing contentView")
        }
        func collectButtons(_ v: NSView) -> [NSButton] {
            var res: [NSButton] = []
            if let b = v as? NSButton { res.append(b) }
            for sub in v.subviews { res.append(contentsOf: collectButtons(sub)) }
            return res
        }
        let codexCheckboxes = collectButtons(rootView).filter {
            ($0.identifier?.rawValue ?? "").hasPrefix("codexAccount|")
        }
        try expect(codexCheckboxes.count == 5,
                   "Preferences must render 5 Codex account checkboxes, got \(codexCheckboxes.map(\.title))")
        try expect(codexCheckboxes.map(\.title) == [
            "jimmy · Business",
            "doris · Business",
            "mikehuang333 · Business",
            "personal · Plus",
            "work · Business",
        ], "unexpected Codex checkbox titles: \(codexCheckboxes.map(\.title))")

        // Uncheck doris (which shares `sharedTeam` accountId with jimmy & mikehuang333)
        let dorisKey = accounts[1].accountKey
        guard let dorisCb = codexCheckboxes.first(where: { $0.identifier?.rawValue == "codexAccount|\(dorisKey)" }) else {
            throw Failure(message: "missing doris checkbox")
        }
        dorisCb.state = .off
        _ = dorisCb.target?.perform(dorisCb.action, with: dorisCb)

        try expect(!Prefs.shared.isCodexAccountEnabled(dorisKey), "doris should be disabled in Prefs")
        try expect(Prefs.shared.isCodexAccountEnabled(accounts[0].accountKey)
                   && Prefs.shared.isCodexAccountEnabled(accounts[2].accountKey),
                   "disabling doris must NOT disable jimmy or mikehuang333 in the same Team workspace")
        try expect(store.visibleCodexCount == 4,
                   "visibleCodexCount should drop from 5 to 4 after unchecking doris, got \(store.visibleCodexCount)")

        let probeAfter = panel.probeLayoutForTest()
        try assertBasicLayout(probeAfter, label: "five-codex-hide-doris")
    }

    /// 多帳號 Gemini 含長 profile 名（longprofilename）、使用中/實際登入徽章與一鍵切換按鈕時，
    /// 任何語系與切換中狀態皆不可超出 panelWidth，也不得裁切 header。
    @MainActor
    private static func testMultiGeminiLayoutWithBadgesAndSwitch() throws {
        let reset = Date().addingTimeInterval(3600)
        func geminiBuckets(_ pct: Double) -> [UsageBucket] {
            [
                UsageBucket(key: "gemini.5h", label: "gemini.bucket.gemini.5h", usedPercent: pct, resetsAt: reset, defaultOn: true),
                UsageBucket(key: "partner.5h", label: "gemini.bucket.partner.5h", usedPercent: pct + 5, resetsAt: reset, defaultOn: true),
            ]
        }

        let activeLong = ProviderUsage(
            provider: .gemini,
            accountKey: "longprofilename@example.com",
            accountLabel: "longprofilename",
            accountEmail: "longprofilename@example.com",
            buckets: geminiBuckets(45),
            plan: "Antigravity",
            error: nil,
            updatedAt: Date(),
            aiswProfileName: "longprofilename",
            isActiveAccount: true,
            isLiveAccount: false,
            geminiSource: .aiswFile
        )
        let liveMismatchLong = ProviderUsage(
            provider: .gemini,
            accountKey: "longprofilename-alt@example.com",
            accountLabel: "longprofilename-alt",
            accountEmail: "longprofilename-alt@example.com",
            buckets: geminiBuckets(15),
            plan: "Antigravity",
            error: nil,
            updatedAt: Date(),
            aiswProfileName: "longprofilename-alt",
            isActiveAccount: false,
            isLiveAccount: true,
            geminiSource: .aiswFile
        )
        let inactive = ProviderUsage(
            provider: .gemini,
            accountKey: "account4@example.com",
            accountLabel: "account4",
            accountEmail: "account4@example.com",
            buckets: geminiBuckets(10),
            plan: "Antigravity",
            error: nil,
            updatedAt: Date(),
            aiswProfileName: "account4",
            isActiveAccount: false,
            isLiveAccount: false,
            geminiSource: .aiswFile
        )
        let liveOnly = ProviderUsage(
            provider: .gemini,
            accountKey: "liveonly@example.com",
            accountLabel: "live",
            accountEmail: "liveonly@example.com",
            buckets: geminiBuckets(20),
            plan: "Antigravity",
            error: nil,
            updatedAt: Date(),
            aiswProfileName: nil,
            isActiveAccount: false,
            isLiveAccount: true,
            geminiSource: .liveKeychain
        )

        let store = UsageStore(skipInitialRefresh: true)
        store.geminiDiscovery = GeminiDiscovery(
            accounts: [],
            skipped: [],
            aiswActiveProfile: "longprofilename",
            liveEmail: "longprofilename-alt@example.com",
            liveMismatch: true,
            hasKeyringProfiles: false
        )
        store.replaceResultsForTest([activeLong, liveMismatchLong, inactive, liveOnly])
        store.geminiSwitchError = "aisw use failed: mock switch error banner"
        Prefs.shared.applyTestDisplay(
            enabledProviders: [.gemini],
            buckets: [.gemini: ["gemini.5h", "partner.5h"]]
        )

        let panel = PanelViewController(store: store, openSettings: {})
        panel.aiswInstalledOverrideForTest = true

        for lang in [AppLanguage.zhHant, AppLanguage.ja, AppLanguage.en] {
            Prefs.shared.language = lang
            store.switchingGeminiProfile = nil
            let probe = panel.probeLayoutForTest()
            try assertBasicLayout(probe, label: "multi-gemini-\(lang.rawValue)")
            try expect(probe.rightmostContentX <= probe.panelWidth,
                       "[multi-gemini-\(lang.rawValue)] header/content 超出 panelWidth: rightmost=\(probe.rightmostContentX) width=\(probe.panelWidth)")

            // 切換中狀態（Switching… / 切換中… 較寬）也必須不超出 panelWidth
            store.switchingGeminiProfile = "longprofilename-alt"
            let switchingProbe = panel.probeLayoutForTest()
            try assertBasicLayout(switchingProbe, label: "multi-gemini-switching-\(lang.rawValue)")
            try expect(switchingProbe.rightmostContentX <= switchingProbe.panelWidth,
                       "[multi-gemini-switching-\(lang.rawValue)] 切換中狀態超出 panelWidth: rightmost=\(switchingProbe.rightmostContentX) width=\(switchingProbe.panelWidth)")
        }
    }

    /// `GeminiSortOrder.activeThenLowestUsage`：使用中永遠第一、用量最低優先、無資料/錯誤墊底。
    @MainActor
    private static func testGeminiSortOrderActiveThenLowestUsage() throws {
        let reset = Date().addingTimeInterval(3600)
        func usage(key: String, label: String, pct: Double?, active: Bool = false, live: Bool = false, error: String? = nil) -> ProviderUsage {
            let buckets = pct.map {
                [UsageBucket(key: "gemini.5h", label: "gemini.bucket.gemini.5h", usedPercent: $0, resetsAt: reset, defaultOn: true)]
            } ?? []
            return ProviderUsage(
                provider: .gemini,
                accountKey: key,
                accountLabel: label,
                accountEmail: key,
                buckets: buckets,
                plan: "Antigravity",
                error: error,
                updatedAt: Date(),
                aiswProfileName: label,
                isActiveAccount: active,
                isLiveAccount: live,
                geminiSource: .aiswFile
            )
        }

        let store = UsageStore(skipInitialRefresh: true)
        let activeHigh = usage(key: "active@example.com", label: "zeta", pct: 92, active: true, live: true)
        let low = usage(key: "low@example.com", label: "delta", pct: 15)
        let midA = usage(key: "midA@example.com", label: "alpha", pct: 50)
        let midB = usage(key: "midB@example.com", label: "bravo", pct: 50)
        let errored = usage(key: "err@example.com", label: "aaa-err", pct: nil, error: "HTTP 503")
        store.replaceResultsForTest([errored, midB, low, activeHigh, midA])

        Prefs.shared.applyTestDisplay(
            enabledProviders: [.gemini],
            buckets: [.gemini: ["gemini.5h"]],
            geminiSortOrder: .activeThenLowestUsage
        )
        let byUsage = store.usages(for: .gemini).map(\.accountKey)
        let expectedByUsage = [
            "active@example.com",
            "low@example.com",
            "midA@example.com",
            "midB@example.com",
            "err@example.com",
        ]
        try expect(byUsage == expectedByUsage,
                   "activeThenLowestUsage 排序錯誤：預期 \(expectedByUsage)，實際 \(byUsage)")

        // 切回 activeThenName：使用中第一，其餘按名稱排序
        Prefs.shared.geminiSortOrder = .activeThenName
        let byName = store.usages(for: .gemini).map(\.accountKey)
        let expectedByName = [
            "active@example.com",
            "err@example.com",
            "midA@example.com",
            "midB@example.com",
            "low@example.com",
        ]
        try expect(byName == expectedByName,
                   "activeThenName 排序錯誤：預期 \(expectedByName)，實際 \(byName)")

        // liveMismatch 時：使用中第一、實際登入第二，其餘依排序規則
        let liveMismatchAcct = usage(key: "live@example.com", label: "omega", pct: 80, active: false, live: true)
        store.geminiDiscovery = GeminiDiscovery(
            accounts: [],
            skipped: [],
            aiswActiveProfile: "zeta",
            liveEmail: "live@example.com",
            liveMismatch: true,
            hasKeyringProfiles: false
        )
        store.replaceResultsForTest([errored, low, activeHigh, liveMismatchAcct])
        Prefs.shared.geminiSortOrder = .activeThenLowestUsage
        let withMismatch = store.usages(for: .gemini).map(\.accountKey)
        let expectedMismatch = [
            "active@example.com",
            "live@example.com",
            "low@example.com",
            "err@example.com",
        ]
        try expect(withMismatch == expectedMismatch,
                   "liveMismatch 排序錯誤：預期 \(expectedMismatch)，實際 \(withMismatch)")
    }

    /// Gemini 帳號遭遇暫時性錯誤（ProviderError / 非 ProviderError）時，必須保留先前已載入的 buckets 與 plan。
    @MainActor
    private static func testGeminiTransientErrorPreservesBuckets() throws {
        let reset = Date().addingTimeInterval(3600)
        let initialBuckets = [
            UsageBucket(key: "gemini.5h", label: "gemini.bucket.gemini.5h", usedPercent: 25, resetsAt: reset, defaultOn: true),
            UsageBucket(key: "partner.week", label: "gemini.bucket.partner.week", usedPercent: 60, resetsAt: reset, defaultOn: true),
        ]
        let account = GeminiAccount(
            accountKey: "acct@example.com",
            email: "acct@example.com",
            profileName: "account1",
            displayLabel: "Work Label",
            aiswProfileName: "account1",
            source: .aiswFile,
            secretPath: "/tmp/mock/keyring-secret.json",
            isActive: true,
            isLiveActive: true,
            secretModified: Date()
        )
        let initial = ProviderUsage(
            provider: .gemini,
            accountKey: account.accountKey,
            accountLabel: "account1",
            accountEmail: account.email,
            buckets: initialBuckets,
            plan: "Antigravity",
            error: nil,
            updatedAt: Date(),
            aiswProfileName: "account1",
            isActiveAccount: false,
            isLiveAccount: false,
            geminiSource: .aiswFile
        )

        let store = UsageStore(skipInitialRefresh: true)
        store.replaceResultsForTest([initial])

        // 1) ProviderError（如 HTTP 503）
        store.applyGeminiFailureForAccount(account, error: ProviderError.http(503))
        guard let afterProviderErr = store.usage(slotID: initial.slotID) else {
            throw Failure(message: "ProviderError 後 slot 不應消失")
        }
        try expect(afterProviderErr.buckets == initialBuckets,
                   "ProviderError 不應清空既有 buckets")
        try expect(afterProviderErr.plan == "Antigravity",
                   "ProviderError 不應清空 plan")
        try expect(afterProviderErr.error != nil,
                   "ProviderError 應設定 error 訊息")
        try expect(afterProviderErr.accountLabel == "Work Label" && afterProviderErr.isActiveAccount,
                   "ProviderError 應同步更新帳號 metadata")

        // 2) 非 ProviderError（如網路逾時 URLError）
        store.applyGeminiFailureForAccount(account, error: URLError(.timedOut))
        guard let afterOtherErr = store.usage(slotID: initial.slotID) else {
            throw Failure(message: "URLError 後 slot 不應消失")
        }
        try expect(afterOtherErr.buckets == initialBuckets,
                   "非 ProviderError 不應清空既有 buckets")
        try expect(afterOtherErr.plan == "Antigravity",
                   "非 ProviderError 不應清空 plan")
        try expect(afterOtherErr.error != nil,
                   "非 ProviderError 應設定 error 訊息")
    }

    /// 1) 節奏刻度數學與 BarView accessibility。
    @MainActor
    private static func testPaceTickMathAndAccessibility() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // 5h 窗、剩 3h → elapsed = 0.4
        let b5h = UsageBucket(
            key: "5h", label: "win.5h", usedPercent: 32,
            resetsAt: now.addingTimeInterval(3 * 3600),
            defaultOn: true, windowSeconds: 5 * 3600
        )
        guard let elapsed = b5h.elapsedFraction(now: now) else {
            throw Failure(message: "5h 窗應計算出 elapsedFraction")
        }
        try expect(abs(elapsed - 0.4) < 0.0001, "5h 剩 3h 應為 0.4，得 \(elapsed)")

        // resetsAt 已過 → 1.0
        let bExpired = UsageBucket(
            key: "5h", label: "win.5h", usedPercent: 50,
            resetsAt: now.addingTimeInterval(-120),
            defaultOn: true, windowSeconds: 5 * 3600
        )
        try expect(bExpired.elapsedFraction(now: now) == 1.0,
                   "已過期應 clamp 為 1.0，得 \(String(describing: bExpired.elapsedFraction(now: now)))")

        // windowSeconds == nil → nil（不畫）
        let bUnknown = UsageBucket(
            key: "custom", label: "Custom", usedPercent: 25,
            resetsAt: now.addingTimeInterval(3600),
            defaultOn: true, windowSeconds: nil
        )
        try expect(bUnknown.elapsedFraction(now: now) == nil, "未知窗口長度不應猜測 elapsedFraction")

        // BarView accessibility
        let bar = BarView(frame: NSRect(x: 0, y: 0, width: 80, height: 10))
        bar.percent = 32
        bar.elapsedFraction = elapsed
        bar.setAccessibilityLabel("Claude 5 小時")
        bar.layoutSubtreeIfNeeded()
        try expect(bar.isAccessibilityElement(), "BarView 應為 accessibility element")
        try expect(bar.accessibilityRole() == .levelIndicator, "BarView role 應為 levelIndicator")
        try expect((bar.accessibilityValue() as? String) == "32%",
                   "BarView accessibilityValue 應為 32%，得 \(String(describing: bar.accessibilityValue()))")

        // 深淺外觀動態解析回歸測試：確保 <70% 石墨中性色在深色模式下為亮灰而非黑塊
        let neutral = PanelViewController.barColor(30)
        var darkLum: CGFloat = 0
        var lightLum: CGFloat = 1
        NSAppearance(named: .darkAqua)?.performAsCurrentDrawingAppearance {
            if let rgb = neutral.usingColorSpace(.sRGB) {
                darkLum = rgb.redComponent * 0.299 + rgb.greenComponent * 0.587 + rgb.blueComponent * 0.114
            }
        }
        NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
            if let rgb = neutral.usingColorSpace(.sRGB) {
                lightLum = rgb.redComponent * 0.299 + rgb.greenComponent * 0.587 + rgb.blueComponent * 0.114
            }
        }
        try expect(darkLum > 0.5, "深色模式下中性 barColor 應為亮灰，得亮度 \(darkLum)")
        try expect(lightLum < 0.5, "淺色模式下中性 barColor 應為深灰，得亮度 \(lightLum)")
    }

    /// 2) 倒數合併：同家 4 桶同重置（差 <60s）→ 合併到標題列；有一個不同 → 逐列顯示；單桶不合併。
    @MainActor
    private static func testSharedResetConsolidation() throws {
        let base = Date().addingTimeInterval(2 * 86_400 + 22 * 3600)
        let same4 = [
            UsageBucket(key: "week", label: "win.week", usedPercent: 54, resetsAt: base, defaultOn: true),
            UsageBucket(key: "build", label: "grok.build", usedPercent: 33, resetsAt: base.addingTimeInterval(15), defaultOn: true),
            UsageBucket(key: "chat", label: "grok.chat", usedPercent: 17, resetsAt: base.addingTimeInterval(30), defaultOn: true),
            UsageBucket(key: "imagine", label: "grok.imagine", usedPercent: 4, resetsAt: base.addingTimeInterval(45), defaultOn: true),
        ]
        try expect(PanelViewController.sharedResetDate(for: same4) != nil,
                   "同家 4 個 bucket 重置差 <60s 應合併到標題列")

        var diff4 = same4
        diff4[3].resetsAt = base.addingTimeInterval(3600)
        try expect(PanelViewController.sharedResetDate(for: diff4) == nil,
                   "有一個 bucket 重置時間不同時不應合併")

        let single = [same4[0]]
        try expect(PanelViewController.sharedResetDate(for: single) == nil,
                   "單一 bucket 不應合併到標題列")

        // 驗證 formatReset(glyph: false) 不含 ↻，且時間小於 10 分鐘時零補齊
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let threeOhThree = formatReset(now.addingTimeInterval(3 * 3600 + 3 * 60 + 10),
                                       lang: .zhHant, glyph: false, now: now)
        try expect(threeOhThree == "3h03m", "無符號倒數格式錯誤：得 \(threeOhThree)")
        let withGlyph = formatReset(now.addingTimeInterval(3 * 3600 + 3 * 60 + 10),
                                    lang: .zhHant, glyph: true, now: now)
        try expect(withGlyph == "↻3h03m", "含符號倒數格式錯誤：得 \(withGlyph)")
    }

    /// 3) 注意橫幅：≥90% 時存在於 header 下方、provider 上方且不超出右緣；全 <90% 時隱藏；ja/en 不超過 2 行。
    @MainActor
    private static func testAttentionBannerLayoutAndLines() throws {
        let store = UsageStore(skipInitialRefresh: true)
        let fixture = makeFixture()
        store.replaceResultsForTest(fixture)
        Prefs.shared.applyTestDisplay(
            enabledProviders: ProviderID.allCases,
            buckets: fixture.mapValues { $0.buckets.map(\.key) }
        )

        let panel = PanelViewController(store: store, openSettings: {})
        for lang in [AppLanguage.zhHant, AppLanguage.ja, AppLanguage.en] {
            Prefs.shared.language = lang
            let probe = panel.probeLayoutForTest()
            try assertBasicLayout(probe, label: "attention-\(lang.rawValue)")
            guard let bannerFrame = probe.attentionBannerFrame else {
                throw Failure(message: "[\(lang.rawValue)] Codex 5h=100% 時應顯示注意橫幅")
            }
            // AppKit y↑：header 在最上，橫幅在 header 下方，scrollView（provider 列）在橫幅下方
            try expect(bannerFrame.maxY <= probe.headerMinY + 0.5,
                       "[\(lang.rawValue)] 注意橫幅應在 header 之下 bannerMaxY=\(bannerFrame.maxY) headerMinY=\(probe.headerMinY)")
            try expect(probe.scrollViewFrame.maxY <= bannerFrame.minY + 0.5,
                       "[\(lang.rawValue)] 注意橫幅應在 provider 列之上 scrollMaxY=\(probe.scrollViewFrame.maxY) bannerMinY=\(bannerFrame.minY)")
            try expect(bannerFrame.maxX <= probe.panelWidth + 0.5,
                       "[\(lang.rawValue)] 注意橫幅超出右緣 maxX=\(bannerFrame.maxX) width=\(probe.panelWidth)")
            // 單行精簡橫幅（~26–30pt），不應膨脹超過 36pt
            try expect(bannerFrame.height <= 36,
                       "[\(lang.rawValue)] 注意橫幅應維持單行精簡高度 height=\(bannerFrame.height)")
        }

        // 多帳號 Gemini：已切走的備用帳號 100% 不觸發頂部橫幅；使用中帳號 100% 才顯示，且不超出寬度
        let reset = Date().addingTimeInterval(3 * 3600 + 52 * 60)
        let activeFresh = ProviderUsage(
            provider: .gemini, accountKey: "active@example.com", accountLabel: "waku35322",
            buckets: [UsageBucket(key: "partner.week", label: "gemini.bucket.partner.week", usedPercent: 14, resetsAt: reset, defaultOn: true, windowSeconds: 7 * 86_400)],
            plan: "Antigravity", error: nil, updatedAt: Date(),
            aiswProfileName: "waku35322", isActiveAccount: true, isLiveAccount: true, geminiSource: .aiswFile
        )
        let inactiveFull = ProviderUsage(
            provider: .gemini, accountKey: "backup@example.com", accountLabel: "wakuwakuteaching",
            buckets: [UsageBucket(key: "partner.week", label: "gemini.bucket.partner.week", usedPercent: 100, resetsAt: reset, defaultOn: true, windowSeconds: 7 * 86_400)],
            plan: "Antigravity", error: nil, updatedAt: Date(),
            aiswProfileName: "wakuwakuteaching", isActiveAccount: false, isLiveAccount: false, geminiSource: .aiswFile
        )
        store.replaceResultsForTest([activeFresh, inactiveFull])
        Prefs.shared.applyTestDisplay(enabledProviders: [.gemini], buckets: [.gemini: ["partner.week"]])
        let inactiveProbe = panel.probeLayoutForTest()
        try assertBasicLayout(inactiveProbe, label: "multi-gemini-inactive-full")
        try expect(inactiveProbe.attentionBannerFrame == nil,
                   "多帳號 Gemini 僅備用帳號 100% 時不應顯示頂部注意橫幅")

        var activeFull = activeFresh
        activeFull.accountLabel = "wakuwakuteaching"
        activeFull.buckets[0].usedPercent = 100
        store.replaceResultsForTest([activeFull, inactiveFull])
        Prefs.shared.language = .ja
        let activeProbe = panel.probeLayoutForTest()
        try assertBasicLayout(activeProbe, label: "multi-gemini-active-full-ja")
        try expect(activeProbe.attentionBannerFrame != nil && (activeProbe.attentionBannerFrame?.height ?? 99) <= 36,
                   "使用中 Gemini 帳號 100% 時應顯示精簡單行橫幅")

        // 全部 <90% 時不顯示橫幅
        let calm = ProviderUsage(
            provider: .claude,
            buckets: [UsageBucket(key: "5h", label: "win.5h", usedPercent: 32,
                                  resetsAt: Date().addingTimeInterval(7200), defaultOn: true,
                                  windowSeconds: 5 * 3600)],
            plan: "Pro", error: nil, updatedAt: Date()
        )
        store.replaceResultsForTest([calm])
        Prefs.shared.applyTestDisplay(enabledProviders: [.claude], buckets: [.claude: ["5h"]])
        let calmProbe = panel.probeLayoutForTest()
        try assertBasicLayout(calmProbe, label: "calm-no-banner")
        try expect(calmProbe.attentionBannerFrame == nil, "全部 <90% 時不應顯示注意橫幅")
    }

    /// 4) 所有 UI Refresh 新增 Loc key 在三語系下皆有翻譯。
    @MainActor
    private static func testTriLingualNewLocalizationKeys() throws {
        let newKeys = [
            "banner.exhausted.reset", "banner.exhausted",
            "banner.high.reset", "banner.high", "banner.more", "banner.status.exhausted",
            "status.stale",
            "tip.elapsed", "tip.used", "tip.resetsAt",
            "date.today", "date.tomorrow",
            "set.menubar.section", "set.menubar.source", "set.menubar.preview",
            "set.sourcesAndItems", "set.accounts",
            "pref.appearance", "pref.appearance.system", "pref.appearance.light", "pref.appearance.dark",
            "menu.gemini.active", "gemini.compact.idle",
            "notify.maintenance.title", "notify.maintenance.body",
        ]
        for lang in [AppLanguage.zhHant, AppLanguage.ja, AppLanguage.en] {
            for key in newKeys {
                let value = Loc.tr(key, lang)
                try expect(!value.isEmpty && value != key,
                           "[\(lang.rawValue)] 缺少本地化 key：\(key)")
            }
            let notice = MaintenanceNotifier.formatNotice(provider: .gemini, hint: "HTTP 404", lang: lang)
            try expect(!notice.title.isEmpty && notice.body.contains("Gemini") && notice.body.contains("HTTP 404"),
                       "[\(lang.rawValue)] MaintenanceNotifier 格式化錯誤：\(notice)")
        }

        let prodErrors: [ProviderError] = [
            .http(404),
            .http(410),
            .http(422),
            .apiChanged("Codex usage 回應缺少 rate_limit。"),
            .apiChanged("Grok Bot 週用量快取不是 JSON。"),
            .apiChanged("未知結構欄位變更"),
        ]
        for err in prodErrors {
            let enOpt = MaintenanceNotifier.formatNotice(provider: .codex, error: err, lang: .en)
            let jaOpt = MaintenanceNotifier.formatNotice(provider: .codex, error: err, lang: .ja)
            let zhOpt = MaintenanceNotifier.formatNotice(provider: .codex, error: err, lang: .zhHant)
            try expect(enOpt != nil && jaOpt != nil && zhOpt != nil,
                       "MaintenanceNotifier.formatNotice returned nil for \(err)")
            let enNotice = enOpt!, jaNotice = jaOpt!, zhNotice = zhOpt!
            try expect(!enNotice.body.contains("回傳") && enNotice.title.unicodeScalars.allSatisfy(\.isASCII)
                       && enNotice.body.unicodeScalars.allSatisfy(\.isASCII),
                       "[en] 維護通知不得夾雜中文或非 ASCII 字元：\(enNotice)")
            try expect(!jaNotice.body.contains("回傳"),
                       "[ja] 日文維護通知不得夾雜繁中『回傳』：\(jaNotice)")
            try expect(!zhNotice.title.isEmpty && !zhNotice.body.isEmpty,
                       "[zh-Hant] 繁中維護通知不得為空：\(zhNotice)")
        }
    }

    /// 5) 選單列指針對照表與 SF Symbol 存在性。
    @MainActor
    private static func testMenuBarGaugeSymbols() throws {
        let cases: [(Double?, String)] = [
            (nil, "gauge.with.dots.needle.0percent"),
            (0,   "gauge.with.dots.needle.0percent"),
            (16,  "gauge.with.dots.needle.0percent"),
            (17,  "gauge.with.dots.needle.33percent"),
            (49,  "gauge.with.dots.needle.33percent"),
            (50,  "gauge.with.dots.needle.50percent"),
            (66,  "gauge.with.dots.needle.50percent"),
            (67,  "gauge.with.dots.needle.67percent"),
            (89,  "gauge.with.dots.needle.67percent"),
            (90,  "gauge.with.dots.needle.100percent"),
            (100, "gauge.with.dots.needle.100percent"),
        ]
        for (pct, expected) in cases {
            let actual = MenuBarRenderer.symbolName(for: pct)
            try expect(actual == expected,
                       "percent=\(String(describing: pct)) 應為 \(expected)，得 \(actual)")
            try expect(MenuBarRenderer.iconImage(for: pct) != nil,
                       "無法載入 SF Symbol：\(actual)")
        }
        try expect(MenuBarRenderer.attributedTitle(for: nil).string.isEmpty,
                   "無資料時選單列標題應為空字串（僅圖示）")
        try expect(MenuBarRenderer.attributedTitle(for: 32).string.hasSuffix("32%"),
                   "選單列標題應含百分比文字")
    }

    /// 6) 偏好設定重建時應保留捲動位置（不跳回頂端）且符合新寬度 440。
    @MainActor
    private static func testSettingsScrollPreservation(fixture: [ProviderID: ProviderUsage]) throws {
        let store = UsageStore(skipInitialRefresh: true)
        store.replaceResultsForTest(fixture)
        Prefs.shared.applyTestDisplay(
            enabledProviders: ProviderID.allCases,
            buckets: fixture.mapValues { $0.buckets.map(\.key) }
        )
        Prefs.shared.language = .zhHant
        let wc = SettingsWindowController(store: store)
        // 若內容夠長可捲動，驗證捲動位置保留；即使不需捲動（全展開 ≤720），afterY 也應穩定等於 beforeY
        let res = wc.probeScrollAndRebuildForTest(scrollToY: 80)
        try expect(abs(res.windowWidth - 440) < 1,
                   "偏好設定視窗寬度應為 440，得 \(res.windowWidth)")
        try expect(abs(res.afterY - res.beforeY) < 1,
                   "偏好設定重建後捲動位置不應跳動 before=\(res.beforeY) after=\(res.afterY)")
        wc.close()
    }

    /// 7) WCAG 2.x 對比自動守門：在明/暗外觀下解析 Theme Token，驗算於啟用態底色與微卡片上的對比度。
    @MainActor
    private static func testThemeWCAGContrastGate() throws {
        func resolveSRGB(_ color: NSColor, appearance: NSAppearance) -> (r: Double, g: Double, b: Double, a: Double) {
            var out: (Double, Double, Double, Double) = (0, 0, 0, 1)
            appearance.performAsCurrentDrawingAppearance {
                if let c = color.usingColorSpace(.sRGB) {
                    out = (Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent), Double(c.alphaComponent))
                }
            }
            return out
        }
        func composite(fg: (r: Double, g: Double, b: Double, a: Double),
                       bg: (r: Double, g: Double, b: Double, a: Double)) -> (r: Double, g: Double, b: Double, a: Double) {
            let a = fg.a
            return (bg.r * (1 - a) + fg.r * a, bg.g * (1 - a) + fg.g * a, bg.b * (1 - a) + fg.b * a, 1.0)
        }
        func luminance(_ c: (r: Double, g: Double, b: Double, a: Double)) -> Double {
            func lin(_ v: Double) -> Double { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b)
        }
        func contrast(_ a: (r: Double, g: Double, b: Double, a: Double),
                      _ b: (r: Double, g: Double, b: Double, a: Double)) -> Double {
            let la = luminance(a), lb = luminance(b)
            return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
        }

        Theme.increaseContrastOverrideForTest = false
        defer { Theme.increaseContrastOverrideForTest = nil }

        for (name, label) in [(NSAppearance.Name.aqua, "light"), (NSAppearance.Name.darkAqua, "dark")] {
            guard let app = NSAppearance(named: name) else {
                throw Failure(message: "無法建立外觀 \(name.rawValue)")
            }
            let base = resolveSRGB(Theme.referencePopoverBase, appearance: app)
            let card = composite(fg: resolveSRGB(Theme.cardFill, appearance: app), bg: base)

            // 文字對比門檻 ≥ 4.5:1（同時驗證面板底與微卡片）
            for (tName, tColor) in [
                ("textPrimary", Theme.textPrimary),
                ("textSecondary", Theme.textSecondary),
                ("textTertiary", Theme.textTertiary),
            ] {
                let fg = resolveSRGB(tColor, appearance: app)
                let crCard = contrast(fg, card)
                let crBase = contrast(fg, base)
                try expect(crCard >= 4.5, "[\(label)] \(tName) on card 對比不足：\(String(format: "%.2f", crCard)) < 4.5")
                try expect(crBase >= 4.5, "[\(label)] \(tName) on base 對比不足：\(String(format: "%.2f", crBase)) < 4.5")
            }

            for (tName, tColor) in [
                ("warningText", Theme.warningText),
                ("criticalText", Theme.criticalText),
            ] {
                let fg = resolveSRGB(tColor, appearance: app)
                let crCard = contrast(fg, card)
                try expect(crCard >= 4.5, "[\(label)] \(tName) on card 對比不足：\(String(format: "%.2f", crCard)) < 4.5")
            }

            // 進度條漸層深端對比門檻 ≥ 3.0:1
            for (bName, pct) in [("normal", 30.0), ("warning", 78.0), ("critical", 96.0)] {
                let grad = Theme.barGradient(for: pct)
                let crStart = contrast(resolveSRGB(grad.start, appearance: app), card)
                let crEnd = contrast(resolveSRGB(grad.end, appearance: app), card)
                let best = max(crStart, crEnd)
                try expect(best >= 3.0, "[\(label)] \(bName) bar on card 對比不足：\(String(format: "%.2f", best)) < 3.0")
            }
        }

        // Increase Contrast 模式：textTertiary 升級至 textSecondary、bar 轉單色高對比端
        Theme.increaseContrastOverrideForTest = true
        if let lightApp = NSAppearance(named: .aqua) {
            let t3 = resolveSRGB(Theme.textTertiary, appearance: lightApp)
            let t2 = resolveSRGB(Theme.textSecondary, appearance: lightApp)
            try expect(abs(t3.r - t2.r) < 0.001 && abs(t3.g - t2.g) < 0.001,
                       "Increase Contrast 時 textTertiary 應升級為 textSecondary")
            let g = Theme.barGradient(for: 30)
            let gs = resolveSRGB(g.start, appearance: lightApp)
            let ge = resolveSRGB(g.end, appearance: lightApp)
            try expect(abs(gs.r - ge.r) < 0.001 && abs(gs.b - ge.b) < 0.001,
                       "Increase Contrast 時進度條應改單色高對比端")
        }
    }

    /// 8) Provider 品牌識別與 Gemini 多模型 bucket key 前綴對照。
    @MainActor
    private static func testBrandAndModelIdentityMapping() throws {
        try expect(Theme.brand(for: .codex) == .codex, "Codex brand 應為 .codex")
        try expect(Theme.brand(for: .gemini) == .gemini, "Gemini brand 應為 .gemini")
        try expect(Theme.brand(for: .claude) == .claude, "Claude brand 應為 .claude")
        try expect(Theme.brand(for: .grok) == .grok && Theme.brand(for: .grokBot) == .grok, "Grok/GrokBot brand 應為 .grok")

        let gWeek = UsageBucket(key: "gemini.week", label: "gemini.bucket.gemini.week", usedPercent: 20, resetsAt: nil)
        let p5h = UsageBucket(key: "partner.5h", label: "gemini.bucket.partner.5h", usedPercent: 10, resetsAt: nil)
        let aWeek = UsageBucket(key: "argon.week", label: "gemini.bucket.argon.week", usedPercent: 5, resetsAt: nil)
        let codex5h = UsageBucket(key: "5h", label: "win.5h", usedPercent: 30, resetsAt: nil)

        try expect(Theme.modelIdentity(for: gWeek, provider: .gemini) == .gemini, "gemini.week 應對應 .gemini")
        try expect(Theme.modelIdentity(for: p5h, provider: .gemini) == .claude, "partner.5h 應對應 .claude")
        try expect(Theme.modelIdentity(for: aWeek, provider: .gemini) == .gemini, "argon.week 應對應 .gemini")
        try expect(Theme.modelIdentity(for: codex5h, provider: .codex) == nil, "Codex 單模型不應顯示圓點")
        try expect(Theme.modelIdentity(for: codex5h, provider: .claude) == nil, "Claude 單模型不應顯示圓點")
    }

    /// 9) D2 啟用態鎖定：PanelRootView 掛入視窗後應將外層 NSVisualEffectView.state 設為 .active。
    @MainActor
    private static func testActivePopoverSurfaceEnforcement() throws {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let vev = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        vev.state = .followsWindowActiveState
        let root = PanelRootView(frame: vev.bounds)
        vev.addSubview(root)
        win.contentView = vev
        try expect(vev.state == .active,
                   "PanelRootView 掛載進視窗後應強制外層 NSVisualEffectView.state = .active，實際 rawValue=\(vev.state.rawValue)")
        win.orderOut(nil)
    }

    @MainActor
    private static func findTextFields(in view: NSView) -> [NSTextField] {
        var out: [NSTextField] = []
        if let tf = view as? NSTextField { out.append(tf) }
        for sub in view.subviews { out.append(contentsOf: findTextFields(in: sub)) }
        return out
    }

    @MainActor
    private static func findButtons(in view: NSView) -> [NSButton] {
        var out: [NSButton] = []
        if let btn = view as? NSButton { out.append(btn) }
        for sub in view.subviews { out.append(contentsOf: findButtons(in: sub)) }
        return out
    }

    /// N01 & N02：選單列動態跟隨使用中 Gemini 帳號（`gemini:__active__`）與 `all` 主力口徑對齊。
    @MainActor
    private static func testActiveGeminiMenuBarAndAllAlignment() throws {
        let prefs = Prefs.shared
        let reset = Date().addingTimeInterval(3600)
        func makeGemini(key: String, label: String, gem5h: Double, partner5h: Double,
                        active: Bool, live: Bool = false) -> ProviderUsage {
            ProviderUsage(
                provider: .gemini,
                accountKey: key,
                accountLabel: label,
                accountEmail: key,
                buckets: [
                    UsageBucket(key: "gemini.5h", label: "gemini.bucket.gemini.5h", usedPercent: gem5h, resetsAt: reset, defaultOn: true),
                    UsageBucket(key: "partner.5h", label: "gemini.bucket.partner.5h", usedPercent: partner5h, resetsAt: reset, defaultOn: true),
                ],
                plan: "Antigravity",
                error: nil,
                updatedAt: Date(),
                aiswProfileName: label,
                isActiveAccount: active,
                isLiveAccount: live,
                geminiSource: .aiswFile
            )
        }

        let acctA = makeGemini(key: "a@example.com", label: "acctA", gem5h: 100, partner5h: 100, active: false)
        let acctB = makeGemini(key: "b@example.com", label: "acctB", gem5h: 14, partner5h: 8, active: true, live: true)
        let acctC = makeGemini(key: "c@example.com", label: "acctC", gem5h: 5, partner5h: 2, active: false)
        let claude = ProviderUsage(
            provider: .claude,
            buckets: [UsageBucket(key: "5h", label: "win.5h", usedPercent: 30, resetsAt: reset, defaultOn: true)],
            plan: "Pro", error: nil, updatedAt: Date()
        )

        let store = UsageStore(skipInitialRefresh: true)
        store.replaceResultsForTest([acctA, acctB, acctC, claude])
        prefs.applyTestDisplay(
            enabledProviders: [.gemini, .claude],
            buckets: [.gemini: ["gemini.5h", "partner.5h"], .claude: ["5h"]]
        )
        prefs.language = .zhHant

        // menuSources 包含 gemini:__active__、gemini、以及各帳號
        let sourceIDs = store.menuSources(lang: .zhHant).map(\.id)
        try expect(sourceIDs.contains(UsageStore.activeGeminiMenuID) && sourceIDs.contains("gemini"),
                   "menuSources 應同時包含 gemini:__active__ 與 gemini：\(sourceIDs)")

        // N01(a): gemini:__active__ 指向 B(14%)，指定窗口回 8%，缺桶安全回退 14% 且不清空 menuBucketKey
        prefs.menuProvider = UsageStore.activeGeminiMenuID
        prefs.menuBucketKey = ""
        try expect(store.menuBarPercent == 14, "N01 gemini:__active__ 最高應為 B=14%，得 \(String(describing: store.menuBarPercent))")

        prefs.menuBucketKey = "partner.5h"
        try expect(store.menuBarPercent == 8, "N01 gemini:__active__ 指定 partner.5h 應為 8%，得 \(String(describing: store.menuBarPercent))")

        prefs.menuBucketKey = "argon.week"
        PerfMetrics.resetForTest()
        for _ in 0..<50 { _ = store.menuBarPercent }
        try expect(store.menuBarPercent == 14, "N01 缺桶時應安全回退 B 最高 14%，得 \(String(describing: store.menuBarPercent))")
        try expect(prefs.menuBucketKey == "argon.week", "N01 缺桶時不得洗掉 menuBucketKey")
        try expect(PerfMetrics.snapshot()["prefsWrite", default: 0] == 0, "N01 menuBarPercent 必須維持純讀取")

        // SettingsWindowController 在 gemini:__active__ 下應顯示「窗口」下拉列
        let wc = SettingsWindowController(store: store)
        defer { wc.close() }
        if let cv = wc.window?.contentView {
            let labels = findTextFields(in: cv).map(\.stringValue)
            try expect(labels.contains(Loc.tr("menu.window", .zhHant)),
                       "N01 gemini:__active__ 時偏好設定應顯示「窗口」選單")
        }

        // N01(b): menuProvider = "all" 不被已切走的 A=100% 卡死（與 Claude=30% 取 max 得 30%；停用 Claude 得 14%）
        prefs.menuProvider = "all"
        prefs.menuBucketKey = ""
        try expect(store.menuBarPercent == 30, "N01 'all' 應為 max(B=14%, Claude=30%)=30%，不被備用 A=100% 卡死，得 \(String(describing: store.menuBarPercent))")
        prefs.setProvider(.claude, enabled: false)
        try expect(store.menuBarPercent == 14, "N01 僅啟用 Gemini 時 'all' 應回傳使用中 B=14%，得 \(String(describing: store.menuBarPercent))")
        prefs.setProvider(.claude, enabled: true)

        // N01(c): menuProvider = "gemini" 維持全池最高 100%
        prefs.menuProvider = "gemini"
        try expect(store.menuBarPercent == 100, "N01 'gemini' 應維持全池最高 100%，得 \(String(describing: store.menuBarPercent))")

        // N02(a): aisw 切換使 C(5%) 變為 isActiveAccount = true -> gemini:__active__ 自動更新為 5%
        prefs.menuProvider = UsageStore.activeGeminiMenuID
        prefs.menuBucketKey = ""
        var bInactive = acctB; bInactive.isActiveAccount = false; bInactive.isLiveAccount = false
        var cActive = acctC; cActive.isActiveAccount = true; cActive.isLiveAccount = true
        store.replaceResultsForTest([acctA, bInactive, cActive, claude])
        try expect(store.menuBarPercent == 5, "N02 切換至 C 後 gemini:__active__ 應自動變為 5%，得 \(String(describing: store.menuBarPercent))")

        // 停用非當前帳號 A 不應重置 gemini:__active__；停用整個 Gemini 才退回 all
        prefs.setGeminiAccount("a@example.com", enabled: false)
        try expect(prefs.menuProvider == UsageStore.activeGeminiMenuID, "停用單一 Gemini 帳號不應洗掉 gemini:__active__")
        prefs.setGeminiAccount("a@example.com", enabled: true)

        // 單帳號相容：停用 A、B 只剩 C 時，gemini:__active__ 仍指向 C(5%) 且保留於 menuSources
        prefs.setGeminiAccount("a@example.com", enabled: false)
        prefs.setGeminiAccount("b@example.com", enabled: false)
        try expect(store.menuBarPercent == 5, "單帳號狀態下 gemini:__active__ 應指向唯一啟用帳號 C=5%")
        try expect(store.menuSources(lang: .zhHant).map(\.id).contains(UsageStore.activeGeminiMenuID),
                   "單帳號但已選中 gemini:__active__ 時應保留於 menuSources 相容")
        prefs.setGeminiAccount("a@example.com", enabled: true)
        prefs.setGeminiAccount("b@example.com", enabled: true)

        // N02(b): 全部 Gemini 皆無 active/live 標記時安全回退（不回 nil）
        var cPlain = cActive; cPlain.isActiveAccount = false; cPlain.isLiveAccount = false
        store.replaceResultsForTest([acctA, bInactive, cPlain])
        prefs.applyTestDisplay(enabledProviders: [.gemini], buckets: [.gemini: ["gemini.5h", "partner.5h"]])
        prefs.geminiSortOrder = .activeThenName
        prefs.menuProvider = UsageStore.activeGeminiMenuID
        // activeThenName 首筆為 acctA (100%)
        try expect(store.menuBarPercent == 100, "N02 全無 active/live 時 gemini:__active__ 應回退排序首筆 acctA=100%，得 \(String(describing: store.menuBarPercent))")
        prefs.menuProvider = "all"
        try expect(store.menuBarPercent == 100, "N02 全無 active/live 時 'all' 應全數納入回傳 100%，得 \(String(describing: store.menuBarPercent))")
    }

    /// N03：開啟 `compactIdleGeminiCards = true` 時，使用中與有錯誤備用卡維持展開，
    /// 無錯誤備用卡收折為單行微卡片，100% 備用卡紅字顯示且不超出 320pt。
    @MainActor
    private static func testCompactBackupGeminiCardsLayout() throws {
        let prefs = Prefs.shared
        let reset = Date().addingTimeInterval(3600)
        func fourBuckets(_ maxPct: Double) -> [UsageBucket] {
            [
                UsageBucket(key: "gemini.week", label: "gemini.bucket.gemini.week", usedPercent: max(0, maxPct - 10), resetsAt: reset, defaultOn: true),
                UsageBucket(key: "gemini.5h", label: "gemini.bucket.gemini.5h", usedPercent: maxPct, resetsAt: reset, defaultOn: true),
                UsageBucket(key: "partner.week", label: "gemini.bucket.partner.week", usedPercent: min(100, maxPct / 2), resetsAt: reset, defaultOn: true),
                UsageBucket(key: "partner.5h", label: "gemini.bucket.partner.5h", usedPercent: 0, resetsAt: reset, defaultOn: true),
            ]
        }

        let activeAcct = ProviderUsage(
            provider: .gemini, accountKey: "active@example.com", accountLabel: "active-work",
            accountEmail: "active@example.com", buckets: fourBuckets(32), plan: "Antigravity",
            error: nil, updatedAt: Date(), aiswProfileName: "active-work",
            isActiveAccount: true, isLiveAccount: true, geminiSource: .aiswFile
        )
        let erroredBackup = ProviderUsage(
            provider: .gemini, accountKey: "err@example.com", accountLabel: "backup-err",
            accountEmail: "err@example.com", buckets: fourBuckets(20), plan: "Antigravity",
            error: "HTTP 503", updatedAt: Date(), aiswProfileName: "backup-err",
            isActiveAccount: false, isLiveAccount: false, geminiSource: .aiswFile
        )
        let backupZero = ProviderUsage(
            provider: .gemini, accountKey: "zero@example.com", accountLabel: "backup-zero",
            accountEmail: "zero@example.com", buckets: fourBuckets(0), plan: "Antigravity",
            error: nil, updatedAt: Date(), aiswProfileName: "backup-zero",
            isActiveAccount: false, isLiveAccount: false, geminiSource: .aiswFile
        )
        let backupMid = ProviderUsage(
            provider: .gemini, accountKey: "mid@example.com", accountLabel: "waku35322-longprofile",
            accountEmail: "mid@example.com", buckets: fourBuckets(14), plan: "Antigravity",
            error: nil, updatedAt: Date(), aiswProfileName: "waku35322-longprofile",
            isActiveAccount: false, isLiveAccount: false, geminiSource: .aiswFile
        )
        let backupFull = ProviderUsage(
            provider: .gemini, accountKey: "full@example.com", accountLabel: "backup-exhausted",
            accountEmail: "full@example.com", buckets: fourBuckets(100), plan: "Antigravity",
            error: nil, updatedAt: Date(), aiswProfileName: "backup-exhausted",
            isActiveAccount: false, isLiveAccount: false, geminiSource: .aiswFile
        )

        let store = UsageStore(skipInitialRefresh: true)
        store.replaceResultsForTest([activeAcct, erroredBackup, backupZero, backupMid, backupFull])
        let panel = PanelViewController(store: store, openSettings: {})
        panel.aiswInstalledOverrideForTest = true
        panel.setScreenContentBudget(1200)

        prefs.applyTestDisplay(
            enabledProviders: [.gemini],
            buckets: [.gemini: ["gemini.week", "gemini.5h", "partner.week", "partner.5h"]],
            compactIdleGeminiCards: false
        )
        prefs.language = .zhHant
        let expandedProbe = panel.probeLayoutForTest()

        prefs.compactIdleGeminiCards = true
        for lang in [AppLanguage.zhHant, AppLanguage.ja, AppLanguage.en] {
            prefs.language = lang
            let compactProbe = panel.probeLayoutForTest()
            try assertBasicLayout(compactProbe, label: "compact-gemini-\(lang.rawValue)")
            try expect(compactProbe.rightmostContentX <= compactProbe.panelWidth,
                       "N03 [\(lang.rawValue)] 緊湊卡片超出 panelWidth: maxX=\(compactProbe.rightmostContentX)")
            try expect(!panel.isSlotCompactForTest(activeAcct.slotID), "N03 使用中帳號不得收折")
            try expect(!panel.isSlotCompactForTest(erroredBackup.slotID), "N03 有錯誤備用帳號不得收折")
            try expect(panel.isSlotCompactForTest(backupZero.slotID)
                       && panel.isSlotCompactForTest(backupMid.slotID)
                       && panel.isSlotCompactForTest(backupFull.slotID),
                       "N03 三張無錯誤備用帳號皆應收折為緊湊卡片")
            if lang == .zhHant {
                let savedHeight = expandedProbe.contentSize.height - compactProbe.contentSize.height
                try expect(savedHeight >= 150,
                           "N03 收折 3 張 4 桶備用卡後面板總高應顯著下降 >=150pt，實際 expanded=\(expandedProbe.contentSize.height) compact=\(compactProbe.contentSize.height)")
            }
        }

        // 驗證單張緊湊卡片高度顯著低於完整卡，且 100% 備用卡紅字顯示 + [切換] 按鈕可見不裁切
        guard let activeCard = panel.cardForPerformanceTest(slot: activeAcct.slotID),
              let fullBackupCard = panel.cardForPerformanceTest(slot: backupFull.slotID) else {
            throw Failure(message: "N03 找不到 active 或 100% 備用卡片視圖")
        }
        try expect(fullBackupCard.fittingSize.height <= 42 && activeCard.fittingSize.height >= 90,
                   "N03 緊湊卡高度(\(fullBackupCard.fittingSize.height))應顯著低於完整卡(\(activeCard.fittingSize.height))")

        let labelsInFullBackup = findTextFields(in: fullBackupCard)
        guard let pctField = labelsInFullBackup.first(where: { $0.stringValue == "100%" }) else {
            throw Failure(message: "N03 100% 緊湊備用卡未顯示 100% 標籤")
        }
        try expect(pctField.textColor == Theme.criticalText, "N03 100% 緊湊備用卡應以 Theme.criticalText 紅字著色")
        let buttonsInFullBackup = findButtons(in: fullBackupCard)
        try expect(buttonsInFullBackup.count == 1, "N03 緊湊備用卡應保留 [切換] 按鈕")

        // 正在切換中的目標卡片不得收折
        store.switchingGeminiProfile = "backup-zero"
        _ = panel.probeLayoutForTest()
        try expect(!panel.isSlotCompactForTest(backupZero.slotID), "N03 正在切換中的目標備用卡不應收折")
        store.switchingGeminiProfile = nil
    }

    @MainActor
    private static func assertBasicLayout(_ p: PanelLayoutProbe, label: String) throws {
        try expect(abs(p.contentSize.width - panelWidth) < 0.5,
                   "[\(label)] width 應為 \(Int(panelWidth)),得 \(Int(p.contentSize.width))")
        try expect(p.contentSize.height >= 120,
                   "[\(label)] height 過矮 \(Int(p.contentSize.height)) — header 可能被裁")
        try expect(p.headerHeight >= 28,
                   "[\(label)] header 高度異常 \(Int(p.headerHeight)) — 狀態列可能被擠扁")
        try expect(p.headerMinY >= -0.5,
                   "[\(label)] header 被裁到面板上方 minY=\(p.headerMinY)")
        // AppKit 座標:y 向上。標題應在狀態列「上面」→ titleMinY > statusMinY。
        // 兩者都必須落在 [0, contentSize.height] 內,否則 popover 會裁切。
        let contentH = p.contentSize.height
        try expect(p.titleMinY >= 0,
                   "[\(label)] 標題被裁到面板下方 titleMinY=\(p.titleMinY)")
        try expect(p.titleMinY + 12 <= contentH + 0.5,
                   "[\(label)] 標題被裁到面板上方 titleMinY=\(p.titleMinY) contentH=\(contentH)")
        try expect(p.statusMinY >= 0,
                   "[\(label)] 狀態列被裁到面板下方 statusMinY=\(p.statusMinY)")
        try expect(p.statusMinY + p.statusHeight <= contentH + 0.5,
                   "[\(label)] 狀態列被裁切 statusMaxY=\(p.statusMinY + p.statusHeight) contentH=\(contentH)")
        try expect(p.titleMinY > p.statusMinY,
                   "[\(label)] 標題應在狀態列上方(AppKit y↑) titleMinY=\(p.titleMinY) statusMinY=\(p.statusMinY)")
        try expect(p.statusHeight >= 10,
                   "[\(label)] 狀態列高度被擠扁 statusHeight=\(p.statusHeight)")
        try expect(p.headerMinY >= 0,
                   "[\(label)] header 底部應在面板內 headerMinY=\(p.headerMinY)")
        try expect(p.headerMinY + p.headerHeight <= contentH + 1,
                   "[\(label)] header 頂部超出 contentSize headerMaxY=\(p.headerMinY + p.headerHeight) contentH=\(contentH)")
        try expect(p.refreshVisible,
                   "[\(label)] 重新整理按鈕應可見")
        try expect(p.refreshMinY >= 0,
                   "[\(label)] 重新整理按鈕被裁到面板上方 minY=\(p.refreshMinY)")
        try expect(p.refreshMaxX <= p.panelWidth + 0.5,
                   "[\(label)] 重新整理超出右緣 maxX=\(p.refreshMaxX) width=\(p.panelWidth)")
        // 允許 scroller 等 1–2pt 誤差,但不可大段超出。
        try expect(p.rightmostContentX <= p.panelWidth + 2,
                   "[\(label)] 內容超出右緣 rightmost=\(p.rightmostContentX) width=\(p.panelWidth)")
    }

    private static func makeFixture() -> [ProviderID: ProviderUsage] {
        let reset5h = Date().addingTimeInterval(3 * 3600 + 3 * 60)
        let resetWeek = Date().addingTimeInterval(3 * 86400 + 6 * 3600)
        func buckets(_ items: [(String, String, Double, Date, TimeInterval?)]) -> [UsageBucket] {
            items.map {
                UsageBucket(key: $0.0, label: $0.1, usedPercent: $0.2,
                            resetsAt: $0.3, defaultOn: true, windowSeconds: $0.4)
            }
        }
        return [
            .claude: ProviderUsage(
                provider: .claude,
                buckets: buckets([
                    ("5h", "win.5h", 32, reset5h, 5 * 3600),
                    ("week", "win.week", 5, resetWeek, 7 * 86_400),
                    ("weekly.fable", "Fable", 8, resetWeek, 7 * 86_400),
                ]),
                plan: "Pro", error: nil, updatedAt: Date()),
            .codex: ProviderUsage(
                provider: .codex,
                buckets: buckets([
                    ("5h", "win.5h", 100, reset5h, 5 * 3600),
                    ("week", "win.week", 24, resetWeek, 7 * 86_400),
                ]),
                plan: "Business",
                planAccessory: "重置 ×2 · 7/26",
                error: nil, updatedAt: Date()),
            .gemini: ProviderUsage(
                provider: .gemini,
                buckets: buckets([
                    ("gemini.week", "gemini.bucket.gemini.week", 20, resetWeek, 7 * 86_400),
                    ("gemini.5h", "gemini.bucket.gemini.5h", 10, reset5h, 5 * 3600),
                    ("partner.week", "gemini.bucket.partner.week", 40, resetWeek, 7 * 86_400),
                    ("partner.5h", "gemini.bucket.partner.5h", 30, reset5h, 5 * 3600),
                ]),
                plan: "Antigravity", error: nil, updatedAt: Date()),
            .grok: ProviderUsage(
                provider: .grok,
                buckets: buckets([
                    ("week", "win.week", 54, resetWeek, 7 * 86_400),
                    ("chat", "grok.chat", 17, resetWeek, 7 * 86_400),
                    ("build", "grok.build", 33, resetWeek, 7 * 86_400),
                    ("imagine", "grok.imagine", 4, resetWeek, 7 * 86_400),
                ]),
                plan: "SuperGrok", error: nil, updatedAt: Date()),
            .grokBot: ProviderUsage(
                provider: .grokBot,
                buckets: buckets([
                    ("week", "win.week", 11, resetWeek, 7 * 86_400),
                ]),
                plan: "SuperGrok", error: nil, updatedAt: Date()),
        ]
    }

    /// 離線渲染預覽圖（明/暗外觀 × 面板/偏好設定，2x Retina PNG），供人工視覺 QA 與截圖更新。
    @MainActor
    static func renderPreviews(to directory: URL) throws -> [String] {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let prefsBackup = Prefs.shared.snapshotForTest()
        let appAppearanceBackup = NSApp.appearance
        defer {
            Prefs.shared.restoreForTest(prefsBackup)
            NSApp.appearance = appAppearanceBackup
        }

        func captureView(_ view: NSView, appearanceName: NSAppearance.Name, size: NSSize,
                         backgroundColor: NSColor, cornerRadius: CGFloat, to file: URL) throws {
            let appearance = NSAppearance(named: appearanceName)
            NSApp.appearance = appearance

            let win = NSWindow(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.appearance = appearance
            win.isOpaque = false
            win.backgroundColor = .clear

            let host = NSView(frame: NSRect(origin: .zero, size: size))
            host.appearance = appearance
            host.wantsLayer = true
            appearance?.performAsCurrentDrawingAppearance {
                host.layer?.backgroundColor = backgroundColor.cgColor
            }
            host.layer?.cornerRadius = cornerRadius
            host.layer?.masksToBounds = true

            view.appearance = appearance
            view.frame = NSRect(origin: .zero, size: size)
            host.addSubview(view)
            win.contentView = host
            host.layoutSubtreeIfNeeded()
            func notify(_ v: NSView) {
                v.viewDidChangeEffectiveAppearance()
                v.needsLayout = true
                v.layoutSubtreeIfNeeded()
                for c in v.subviews { notify(c) }
            }
            notify(host)

            let scale: CGFloat = 2
            let pxW = Int(ceil(size.width * scale))
            let pxH = Int(ceil(size.height * scale))
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: pxW, pixelsHigh: pxH,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ) else { throw Failure(message: "無法建立 bitmap") }
            rep.size = size
            NSGraphicsContext.saveGraphicsState()
            if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                NSGraphicsContext.current = ctx
                appearance?.performAsCurrentDrawingAppearance {
                    host.displayIgnoringOpacity(host.bounds, in: ctx)
                }
            }
            NSGraphicsContext.restoreGraphicsState()
            win.orderOut(nil)
            guard let png = rep.representation(using: .png, properties: [:]) else {
                throw Failure(message: "無法編碼 PNG")
            }
            try png.write(to: file)
        }

        let fixture = makeFixture()
        let store = UsageStore(skipInitialRefresh: true)
        store.replaceResultsForTest(fixture)
        Prefs.shared.applyTestDisplay(
            enabledProviders: [.claude, .codex, .gemini, .grok],
            buckets: fixture.mapValues { $0.buckets.map(\.key) }
        )
        Prefs.shared.language = .zhHant

        var outputs: [String] = []

        // 1) Popover Dark（含 100% 注意橫幅、78% 注意色、節奏刻度、Grok 合併倒數、微卡片）
        NSApp.appearance = NSAppearance(named: .darkAqua)
        var darkFixture = fixture
        darkFixture[.claude] = ProviderUsage(
            provider: .claude,
            buckets: [
                UsageBucket(key: "5h", label: "win.5h", usedPercent: 78,
                            resetsAt: Date().addingTimeInterval(2 * 3600 + 45 * 60),
                            defaultOn: true, windowSeconds: 5 * 3600),
                UsageBucket(key: "week", label: "win.week", usedPercent: 22,
                            resetsAt: Date().addingTimeInterval(3 * 86_400 + 6 * 3600),
                            defaultOn: true, windowSeconds: 7 * 86_400),
            ],
            plan: "Pro", error: nil, updatedAt: Date()
        )
        let darkStore = UsageStore(skipInitialRefresh: true)
        darkStore.replaceResultsForTest(darkFixture)
        let darkPanel = PanelViewController(store: darkStore, openSettings: {})
        _ = darkPanel.probeLayoutForTest()
        let darkURL = directory.appendingPathComponent("popover-dark.png")
        try captureView(darkPanel.view, appearanceName: .darkAqua, size: darkPanel.preferredContentSize,
                        backgroundColor: Theme.referencePopoverBase, cornerRadius: 16, to: darkURL)
        outputs.append(darkURL.path)

        // 2) Popover Light（鎖定啟用態 #D6D7D9 底 ＋ 微卡片 ＋ 多帳號 Gemini 使用中/切換按鈕 ＋ 78%/100% 色階）
        NSApp.appearance = NSAppearance(named: .aqua)
        let reset5h = Date().addingTimeInterval(2 * 3600 + 45 * 60)
        let resetWeek = Date().addingTimeInterval(5 * 86_400 + 9 * 3600)
        let lightEntries: [ProviderUsage] = [
            ProviderUsage(
                provider: .codex, accountKey: "acct-default", accountLabel: "default",
                buckets: [
                    UsageBucket(key: "5h", label: "win.5h", usedPercent: 29, resetsAt: reset5h, defaultOn: true, windowSeconds: 5 * 3600),
                    UsageBucket(key: "week", label: "win.week", usedPercent: 43, resetsAt: resetWeek, defaultOn: true, windowSeconds: 7 * 86_400),
                ],
                plan: "Business", planAccessory: "重置 ×2 · 12/13", error: nil, updatedAt: Date()
            ),
            ProviderUsage(
                provider: .gemini, accountKey: "cpn565@example.com", accountLabel: "cpn565",
                buckets: [
                    UsageBucket(key: "gemini.week", label: "gemini.bucket.gemini.week", usedPercent: 53, resetsAt: resetWeek, defaultOn: true, windowSeconds: 7 * 86_400),
                    UsageBucket(key: "gemini.5h", label: "gemini.bucket.gemini.5h", usedPercent: 0, resetsAt: reset5h, defaultOn: true, windowSeconds: 5 * 3600),
                    UsageBucket(key: "partner.week", label: "gemini.bucket.partner.week", usedPercent: 20, resetsAt: Date().addingTimeInterval(13 * 3600), defaultOn: true, windowSeconds: 7 * 86_400),
                ],
                plan: "Antigravity", error: nil, updatedAt: Date(),
                aiswProfileName: "cpn565", isActiveAccount: true, isLiveAccount: true, geminiSource: .aiswFile
            ),
            ProviderUsage(
                provider: .gemini, accountKey: "waketeach29@example.com", accountLabel: "waketeach29",
                buckets: [
                    UsageBucket(key: "gemini.week", label: "gemini.bucket.gemini.week", usedPercent: 78, resetsAt: resetWeek, defaultOn: true, windowSeconds: 7 * 86_400),
                    UsageBucket(key: "partner.week", label: "gemini.bucket.partner.week", usedPercent: 100, resetsAt: reset5h, defaultOn: true, windowSeconds: 7 * 86_400),
                ],
                plan: "Antigravity", error: nil, updatedAt: Date(),
                aiswProfileName: "waketeach29", isActiveAccount: false, isLiveAccount: false, geminiSource: .aiswFile
            ),
        ]
        let calmStore = UsageStore(skipInitialRefresh: true)
        calmStore.replaceResultsForTest(lightEntries)
        Prefs.shared.applyTestDisplay(
            enabledProviders: [.codex, .gemini],
            buckets: [.codex: ["5h", "week"], .gemini: ["gemini.week", "gemini.5h", "partner.week"]]
        )
        let lightPanel = PanelViewController(store: calmStore, openSettings: {})
        lightPanel.aiswInstalledOverrideForTest = true
        _ = lightPanel.probeLayoutForTest()
        let lightURL = directory.appendingPathComponent("popover-light.png")
        try captureView(lightPanel.view, appearanceName: .aqua, size: lightPanel.preferredContentSize,
                        backgroundColor: Theme.referencePopoverBase, cornerRadius: 16, to: lightURL)
        outputs.append(lightURL.path)
        // 還原預設 4 provider 供下方 Settings 預覽使用
        Prefs.shared.applyTestDisplay(
            enabledProviders: [.claude, .codex, .gemini, .grok],
            buckets: fixture.mapValues { $0.buckets.map(\.key) }
        )

        // 3) Settings Dark & Light（直接在該外觀下建立視窗，保留真實 NSWindow 讓 AppKit 控件正確套用深淺色）
        for (appName, fileName, bg) in [
            (NSAppearance.Name.darkAqua, "settings-dark.png", NSColor(calibratedWhite: 0.15, alpha: 1.0)),
            (NSAppearance.Name.aqua,     "settings-light.png", NSColor(calibratedWhite: 0.95, alpha: 1.0)),
        ] {
            let appearance = NSAppearance(named: appName)
            NSApp.appearance = appearance
            let wc = SettingsWindowController(store: store)
            if let win = wc.window, let cv = win.contentView {
                win.appearance = appearance
                cv.appearance = appearance
                let sz = win.contentLayoutRect.size
                let url = directory.appendingPathComponent(fileName)
                try captureView(cv, appearanceName: appName, size: sz,
                                backgroundColor: bg, cornerRadius: 10, to: url)
                outputs.append(url.path)
            }
            wc.close()
        }

        return outputs
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message: message) }
    }
}

struct PanelLayoutProbe {
    var contentSize: NSSize
    var headerHeight: CGFloat
    var headerMinY: CGFloat
    var titleMinY: CGFloat
    var statusMinY: CGFloat
    var statusHeight: CGFloat
    var refreshVisible: Bool
    var refreshMaxX: CGFloat
    var refreshMinY: CGFloat
    var rightmostContentX: CGFloat
    var panelWidth: CGFloat
    var attentionBannerFrame: NSRect?
    var scrollViewFrame: NSRect
}
