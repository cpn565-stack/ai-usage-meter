import AppKit
import Combine
import Foundation

enum PerformanceSelfTests {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    @MainActor private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw Failure(message: message) }
    }

    private static func bucket(_ key: String, _ value: Double, reset: Date? = nil) -> UsageBucket {
        UsageBucket(key: key, label: "win.5h", usedPercent: value, resetsAt: reset, defaultOn: true)
    }

    @MainActor static func run() async throws -> [String] {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let prefs = Prefs.shared
        let backup = prefs.snapshotForTest()
        defer { prefs.restoreForTest(backup) }
        try testPrefs()
        try testHeight()
        try await testRendering()
        try await testRefresh()
        try await testResetBoundaryWakeup()
        try await testCodexParallelAndShortCircuit()
        try testCompactCardInteractionAndInPlaceUpdate()
        try await testLocalStoreWatchersAndFiltering()
        return [
            "✓ Performance: pure preferences, empty/partial fallback and explicit schema migration",
            "✓ Performance: screen geometry, fixed attention budget and adaptive height",
            "✓ Performance: hidden render gate, coalescing, stable card/bar/layer identity and value updates",
            "✓ Performance: offline parallel fetches, bounded permits, Codex errors and disabled-generation rejection",
            "✓ N07 & N08: Timer.tolerance, resetsAt + 5s single-provider wakeup, manual/grokBot/backoff/60s anti-loop guards",
            "✓ N09 & N10: Codex dual-endpoint async let parallelism, reset-credits short-circuit, backfill and 401 single-refresh retry",
            "✓ N04: Compact Gemini card click expand/collapse, PillButton hitTest isolation & 50x 0-rebuild value updates",
            "✓ N05 & N06: LocalStoreWatcher Grok Bot reload, Codex auth.json fingerprint filter, $HOME/fixture guards & FD cleanup",
        ]
    }

    @MainActor private static func testPrefs() throws {
        let prefs = Prefs.shared
        let a = bucket("old", 10), b = bucket("new", 12)
        prefs.applyTestDisplay(enabledProviders: [.codex], buckets: [.codex: ["old"]])
        PerfMetrics.resetForTest()
        var publishes = 0
        let subscription = prefs.objectWillChange.sink { _ in publishes += 1 }
        for _ in 0..<100 {
            _ = prefs.effectiveEnabled("codex", buckets: [])
            _ = prefs.effectiveEnabled("codex", buckets: [a, b])
        }
        try expect(publishes == 0 && PerfMetrics.snapshot()["prefsWrite", default: 0] == 0, "Prefs reads must be pure")
        let original = prefs.snapshotForTest()
        prefs.reconcileBuckets(slotID: "codex", buckets: [])
        try expect(prefs.snapshotForTest().enabled == original.enabled, "empty response erased prefs")
        prefs.reconcileBuckets(slotID: "codex", buckets: [b])
        try expect(prefs.effectiveEnabled("codex", buckets: [a]) == ["old"], "partial response erased saved key")
        let count = PerfMetrics.snapshot()["prefsWrite", default: 0]
        prefs.reconcileBuckets(slotID: "codex", buckets: [b])
        try expect(PerfMetrics.snapshot()["prefsWrite", default: 0] == count, "reconcile not idempotent")
        prefs.applyTestDisplay(enabledProviders: [.codex], buckets: [.codex: ["old"]])
        prefs.reconcileBuckets(slotID: "codex", buckets: [b], authoritativeSchemaChange: true)
        try expect(prefs.snapshotForTest().enabled["codex"] == ["new"], "authoritative schema migration")
        prefs.applyTestDisplay(enabledProviders: [.codex], buckets: [.codex: []])
        prefs.reconcileBuckets(slotID: "codex", buckets: [b])
        try expect(prefs.effectiveEnabled("codex", buckets: [b]).isEmpty, "explicit off must remain off")
        withExtendedLifetime(subscription) {}
    }

    @MainActor private static func testHeight() throws {
        let high = PopoverHeightPolicy.size(naturalList: 620, fixed: 110, budget: 900)
        let low = PopoverHeightPolicy.size(naturalList: 620, fixed: 148, budget: 550)
        let short = PopoverHeightPolicy.size(naturalList: 180, fixed: 110, budget: 900)
        try expect(high.list == 620 && high.content == 730, "high screen should exceed 460")
        try expect(low.list == 402 && low.content == 550, "attention must consume fixed budget")
        try expect(short.content == 290, "short list must shrink")
        let frame = CGRect(x: -1440, y: -900, width: 1440, height: 850)
        let anchor = CGRect(x: -80, y: -35, width: 20, height: 24)
        try expect(PopoverHeightPolicy.budget(anchor: anchor, visibleFrame: frame) == 822, "negative origin geometry")
    }

    @MainActor private static func findBar(_ view: NSView) -> BarView? {
        if let bar = view as? BarView { return bar }
        for child in view.subviews {
            if let found = findBar(child) { return found }
        }
        return nil
    }

    @MainActor private static func testRendering() async throws {
        Prefs.shared.applyTestDisplay(enabledProviders: [.claude], buckets: [.claude: ["5h"]])
        Prefs.shared.language = .en
        let store = UsageStore(skipInitialRefresh: true)
        let clock = Date()
        var usage = ProviderUsage(provider: .claude, buckets: [bucket("5h", 42)], plan: "Pro", error: nil, updatedAt: clock)
        store.replaceResultsForTest([usage])
        let panel = PanelViewController(store: store, openSettings: {})
        panel.setScreenContentBudget(900)
        panel.renderForPerformanceTest(now: clock)
        guard let card = panel.cardForPerformanceTest(slot: usage.slotID),
              let bar = findBar(card) else { throw Failure(message: "fixture card/bar missing") }
        let originalLayers = bar.layer?.sublayers?.map(ObjectIdentifier.init) ?? []
        PerfMetrics.resetForTest()
        for _ in 0..<100 { panel.renderForPerformanceTest(now: clock) }
        try expect(PerfMetrics.snapshot()["cardCreate", default: 0] == 0 &&
                   PerfMetrics.snapshot()["barCreate", default: 0] == 0 &&
                   PerfMetrics.snapshot()["panelLayout", default: 0] == 0 &&
                   PerfMetrics.snapshot()["panelResize", default: 0] == 0, "unchanged card rendered structurally")
        usage.buckets[0].usedPercent = 45
        store.replaceResultsForTest([usage])
        panel.renderForPerformanceTest(now: clock)
        try expect(panel.cardForPerformanceTest(slot: usage.slotID) === card && findBar(card) === bar, "value update replaced card/bar")
        try expect(bar.percent == 45 && (bar.layer?.sublayers?.map(ObjectIdentifier.init) ?? []) == originalLayers, "bar layers not reused")
        try expect(PerfMetrics.snapshot()["cardCreate", default: 0] == 0 &&
                   PerfMetrics.snapshot()["panelLayout", default: 0] == 0, "value update caused full layout")
        let oldColor = PerfMetrics.snapshot()["barPaletteWrite", default: 0]
        bar.apply(percent: 69.9, elapsed: 0.7)
        bar.apply(percent: 70.1, elapsed: 0.7)
        bar.apply(percent: 89.9, elapsed: nil)
        bar.apply(percent: 90.1, elapsed: 0.8)
        try expect(PerfMetrics.snapshot()["barPaletteWrite", default: 0] >= oldColor + 4, "raw thresholds/pace must invalidate palette")
        let palette = PerfMetrics.snapshot()["barPaletteWrite", default: 0]
        let geom = PerfMetrics.snapshot()["barGeometryWrite", default: 0]
        for _ in 0..<100 { bar.apply(percent: 90.1, elapsed: 0.8) }
        try expect(PerfMetrics.snapshot()["barPaletteWrite", default: 0] == palette &&
                   PerfMetrics.snapshot()["barGeometryWrite", default: 0] == geom, "same bar state writes layers")

        // Reuse view on warm open; while hidden no scheduled rebuild may occur.
        panel.presentationDidClose()
        let settings = SettingsWindowController(store: store)
        PerfMetrics.resetForTest()
        for _ in 0..<100 { store.lastRefresh = Date() }
        try await Task.sleep(nanoseconds: 100_000_000)
        try expect(PerfMetrics.snapshot()["panelRender", default: 0] == 0 &&
                   PerfMetrics.snapshot()["settingsRender", default: 0] == 0, "hidden window rendered")
        withExtendedLifetime(settings) {}
        panel.prepareForOpen()
        PerfMetrics.resetForTest()
        for _ in 0..<100 { store.lastRefresh = Date() }
        let scheduled = PerfMetrics.snapshot()["panelFlushScheduled", default: 0]
        try expect(scheduled == 1, "burst scheduled \(scheduled) flushes instead of one")
        await panel.awaitPendingRenderForTest()
        let rendered = PerfMetrics.snapshot()["panelRender", default: 0]
        try expect(rendered == 1, "burst rendered \(rendered) times instead of once")
        panel.presentationDidClose()
    }

    private actor Probe {
        var active = 0
        var peak = 0
        var count = 0
        func fetch(_ provider: ProviderID) async throws -> ProviderUsage {
            active += 1
            peak = max(peak, active)
            count += 1
            defer { active -= 1 }
            try await Task.sleep(nanoseconds: 80_000_000)
            return ProviderUsage(provider: provider, buckets: [UsageBucket(key: "5h", label: "win.5h", usedPercent: 25, resetsAt: nil)], plan: nil, error: nil, updatedAt: Date())
        }
    }

    private final class DiscoveryProbe: @unchecked Sendable {
        private let lock = NSLock()
        private let codex: CodexAccount
        private var found = true
        private var absent = false
        init(codex: CodexAccount) { self.codex = codex }
        func set(found: Bool, absent: Bool) {
            lock.lock(); defer { lock.unlock() }
            self.found = found; self.absent = absent
        }
        func read() -> CodexDiscovery {
            lock.lock(); defer { lock.unlock() }
            return CodexDiscovery(accounts: found ? [codex] : [], skipped: [])
        }
        func isAbsent() -> Bool {
            lock.lock(); defer { lock.unlock() }
            return absent
        }
    }

    @MainActor private static func testRefresh() async throws {
        let prefs = Prefs.shared
        prefs.applyTestDisplay(enabledProviders: ProviderID.allCases, buckets: [:])
        let probe = Probe()
        let codex = CodexAccount(accountId: "fixture", email: nil, planHint: nil, homePath: "/fixture", homeLabel: "fixture", isDefault: true, lastRefresh: .distantPast)
        let gemini = GeminiAccount(accountKey: "fixture-g", email: nil, profileName: "g", displayLabel: "g", aiswProfileName: nil, source: .aiswFile, secretPath: "/fixture", isActive: true, isLiveActive: false, secretModified: .distantPast)
        var deps = UsageStoreDependencies.offline
        deps.codexDiscovery = { CodexDiscovery(accounts: [codex], skipped: []) }
        deps.geminiDiscovery = { _ in GeminiDiscovery(accounts: [gemini], skipped: []) }
        deps.singleFetch = { try await probe.fetch($0) }
        deps.codexFetch = { account, _ in
            var usage = try await probe.fetch(.codex)
            usage.accountKey = account.accountId
            return usage
        }
        deps.geminiFetch = { _, _ in try await probe.fetch(.gemini) }
        let store = UsageStore(skipInitialRefresh: true, dependencies: deps)
        await store.refreshAll()
        let peak = await probe.peak
        let count = await probe.count
        try expect(peak >= 2 && peak <= 6 && count == 5, "expected five independent fetches and bounded overlap")

        let gate = FetchGate(limit: 3)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    _ = try? await gate.run {
                        try await Task.sleep(nanoseconds: 2_000_000)
                        return true
                    }
                }
            }
        }
        let gatePeak = await gate.peak
        try expect(gatePeak <= 3 && gatePeak >= 2, "permit bound failed")

        // Exercise the real Codex refresh code with a non-ProviderError result.
        var failureDeps = deps
        failureDeps.codexFetch = { _, _ in throw URLError(.timedOut) }
        let failureStore = UsageStore(skipInitialRefresh: true, dependencies: failureDeps)
        let old = ProviderUsage(provider: .codex, accountKey: codex.accountId, accountLabel: "fixture", buckets: [bucket("5h", 42)], plan: "Business", planAccessory: "×2", error: nil, updatedAt: Date())
        failureStore.replaceResultsForTest([old])
        let lastSuccess = failureStore.lastSuccessfulRefresh
        await failureStore.refresh(.codex)
        let result = failureStore.usage(slotID: old.slotID)
        try expect(result?.buckets == old.buckets && result?.planAccessory == old.planAccessory &&
                   result?.error != nil && failureStore.lastSuccessfulRefresh == lastSuccess, "Codex generic error lost cached result or false success")

        // A temporary/partial discovery is not a confirmed logout.
        let discoveryState = DiscoveryProbe(codex: codex)
        var discoveryDeps = deps
        discoveryDeps.codexDiscovery = { discoveryState.read() }
        discoveryDeps.credentialAbsent = { _ in discoveryState.isAbsent() }
        let discoveryStore = UsageStore(skipInitialRefresh: true, dependencies: discoveryDeps)
        await discoveryStore.refresh(.codex)
        discoveryState.set(found: false, absent: false)
        await discoveryStore.refresh(.codex)
        await discoveryStore.refresh(.codex)
        try expect(discoveryStore.usage(slotID: old.slotID)?.buckets.isEmpty == false &&
                   discoveryStore.usage(slotID: old.slotID)?.error != nil, "unconfirmed discovery loss erased cache")
        discoveryState.set(found: false, absent: true)
        await discoveryStore.refresh(.codex)
        try expect(discoveryStore.usage(slotID: old.slotID) != nil, "first missing observation erased cache")
        await discoveryStore.refresh(.codex)
        try expect(discoveryStore.usage(slotID: old.slotID) == nil, "confirmed logout did not remove stale slot")

        // Disable during an in-flight result; the generation guard rejects it.
        var slow = UsageStoreDependencies.offline
        slow.singleFetch = { try await probe.fetch($0) }
        let generationStore = UsageStore(skipInitialRefresh: true, dependencies: slow)
        let job = Task { @MainActor in await generationStore.refresh(.claude) }
        try await Task.sleep(nanoseconds: 20_000_000)
        prefs.setProvider(.claude, enabled: false)
        generationStore.providerSettingsChanged(.claude)
        await job.value
        try expect(generationStore.usage(slotID: "claude")?.buckets.isEmpty == true, "disabled provider was resurrected")
    }

    private actor ProviderCallTracker {
        var counts: [ProviderID: Int] = [:]
        var sleepTargets: [Date] = []
        func recordFetch(_ p: ProviderID) { counts[p, default: 0] += 1 }
        func recordSleep(_ d: Date) { sleepTargets.append(d) }
        func snapshot() -> ([ProviderID: Int], [Date]) { (counts, sleepTargets) }
    }

    private actor EndpointOverlapProbe {
        var active = 0
        var peak = 0
        var usageCalls = 0
        var resetCalls = 0
        var refreshCalls = 0

        func enterUsage() -> Int {
            active += 1
            peak = max(peak, active)
            usageCalls += 1
            return usageCalls
        }
        func exit() { active -= 1 }
        func enterReset() -> Int {
            active += 1
            peak = max(peak, active)
            resetCalls += 1
            return resetCalls
        }
        func recordRefresh() -> Int {
            refreshCalls += 1
            return refreshCalls
        }
    }

    private static func makeCodexJWT(expOffset: TimeInterval, accountId: String = "acct_codex") throws -> String {
        func b64url(_ data: Data) -> String {
            data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let header = try JSONSerialization.data(withJSONObject: ["alg": "RS256", "typ": "JWT"])
        let payloadObj: [String: Any] = [
            "exp": Int(Date().addingTimeInterval(expOffset).timeIntervalSince1970),
            "https://api.openai.com/auth": ["chatgpt_account_id": accountId]
        ]
        let payload = try JSONSerialization.data(withJSONObject: payloadObj)
        return "\(b64url(header)).\(b64url(payload)).sig"
    }

    @MainActor private static func testResetBoundaryWakeup() async throws {
        let prefs = Prefs.shared
        try expect(UsageStore.timerTolerance(for: 600) == 60, "10m tolerance should be 60s")
        try expect(UsageStore.timerTolerance(for: 1800) == 180, "30m tolerance should be 180s")
        try expect(UsageStore.timerTolerance(for: 60) == 15, "min tolerance should clamp to 15s")

        let tolStore = UsageStore(skipInitialRefresh: true)
        defer { tolStore.applyPollIntervalForTest(.manual) }
        tolStore.applyPollIntervalForTest(.tenMin)
        try expect(tolStore.timerToleranceForTest == 60, "scheduled 10m Timer.tolerance mismatch")
        tolStore.applyPollIntervalForTest(.thirtyMin)
        try expect(tolStore.timerToleranceForTest == 180, "scheduled 30m Timer.tolerance mismatch")
        tolStore.applyPollIntervalForTest(.manual)
        try expect(tolStore.timerToleranceForTest == nil, "manual mode must have nil timer")

        // N07: thirtyMin interval + high-usage bucket at now + 20s -> candidate is (provider, resetsAt + 5s)
        // and firing refreshes ONLY that single provider.
        let baseNow = Date(timeIntervalSince1970: 1_800_000_000)
        let tracker = ProviderCallTracker()
        var deps = UsageStoreDependencies.offline
        deps.now = { baseNow }
        deps.sleepUntil = { target in
            await tracker.recordSleep(target)
            if target > baseNow.addingTimeInterval(30) {
                try await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
        deps.singleFetch = { p in
            await tracker.recordFetch(p)
            return ProviderUsage(
                provider: p,
                buckets: [UsageBucket(key: "5h", label: "win.5h", usedPercent: 0, resetsAt: baseNow.addingTimeInterval(5 * 3600))],
                plan: "Pro", error: nil, updatedAt: baseNow.addingTimeInterval(25)
            )
        }
        deps.codexDiscovery = {
            CodexDiscovery(accounts: [CodexAccount(accountId: "c1", email: nil, planHint: nil, homePath: "/fixture", homeLabel: "default", isDefault: true, lastRefresh: .distantPast)], skipped: [])
        }
        deps.codexFetch = { acct, _ in
            await tracker.recordFetch(.codex)
            return ProviderUsage(provider: .codex, accountKey: acct.accountId, buckets: [], plan: nil, error: nil, updatedAt: baseNow)
        }
        deps.geminiDiscovery = { _ in
            GeminiDiscovery(accounts: [GeminiAccount(accountKey: "g1", email: nil, profileName: "g1", displayLabel: "g1", aiswProfileName: nil, source: .aiswFile, secretPath: "/fixture", isActive: true, isLiveActive: false, secretModified: .distantPast)], skipped: [])
        }
        deps.geminiFetch = { _, _ in
            await tracker.recordFetch(.gemini)
            return ProviderUsage(provider: .gemini, accountKey: "g1", buckets: [], plan: nil, error: nil, updatedAt: baseNow)
        }

        prefs.applyTestDisplay(enabledProviders: ProviderID.allCases, buckets: [
            .claude: ["5h"], .codex: ["5h"], .gemini: ["5h"], .grok: ["week"], .grokBot: ["week"]
        ])
        prefs.pollInterval = .thirtyMin
        prefs.menuProvider = "all"
        prefs.menuBucketKey = ""

        let store = UsageStore(skipInitialRefresh: true, dependencies: deps)
        let claudeSoon = ProviderUsage(
            provider: .claude,
            buckets: [UsageBucket(key: "5h", label: "win.5h", usedPercent: 95, resetsAt: baseNow.addingTimeInterval(20))],
            plan: "Pro", error: nil, updatedAt: baseNow
        )
        let grokLater = ProviderUsage(
            provider: .grok,
            buckets: [UsageBucket(key: "week", label: "win.week", usedPercent: 80, resetsAt: baseNow.addingTimeInterval(600))],
            plan: "SuperGrok", error: nil, updatedAt: baseNow
        )
        let grokBotSoon = ProviderUsage(
            provider: .grokBot,
            buckets: [UsageBucket(key: "week", label: "win.week", usedPercent: 99, resetsAt: baseNow.addingTimeInterval(5))],
            plan: "SuperGrok", error: nil, updatedAt: baseNow
        )
        store.replaceResultsForTest([claudeSoon, grokLater, grokBotSoon])
        store.lastRefresh = baseNow

        let cand = store.nextResetWakeupCandidate(now: baseNow)
        try expect(cand?.provider == .claude && cand?.fireDate == baseNow.addingTimeInterval(25),
                   "N07 candidate should pick .claude at resetsAt+5s (ignoring earlier .grokBot), got \(String(describing: cand))")

        // Execute wakeup task and verify ONLY .claude is refreshed (and next wakeup chains to .grok at +605s without firing yet)
        store.allowResetWakeupInFixtureForTest = true
        store.scheduleNextResetWakeupIfNeeded(now: baseNow)
        await store.awaitResetRefreshTaskForTest()
        let (counts, sleeps) = await tracker.snapshot()
        try expect(sleeps.first == baseNow.addingTimeInterval(25), "N07 sleep target mismatch: \(sleeps)")
        try expect(counts == [.claude: 1], "N07 wakeup must refresh only .claude, got \(counts)")
        try expect(store.usage(slotID: "claude")?.buckets.first?.usedPercent == 0, "N07 .claude should update to 0% after wakeup")
        store.allowResetWakeupInFixtureForTest = false
        store.scheduleNextResetWakeupIfNeeded(now: baseNow)

        // N08: guard boundaries (manual, grokBot-only, backoffUntil, routine nextRefresh, 60s anti-loop cooldown)
        let guardStore = UsageStore(skipInitialRefresh: true, dependencies: deps)
        guardStore.replaceResultsForTest([claudeSoon, grokBotSoon])
        guardStore.lastRefresh = baseNow

        prefs.pollInterval = .manual
        try expect(guardStore.nextResetWakeupCandidate(now: baseNow) == nil, "N08 manual mode must never schedule reset wakeup")
        prefs.pollInterval = .thirtyMin

        // Only grokBot has high usage -> nil
        guardStore.replaceResultsForTest([grokBotSoon])
        guardStore.lastRefresh = baseNow
        try expect(guardStore.nextResetWakeupCandidate(now: baseNow) == nil, "N08 .grokBot must be excluded from reset wakeup")

        // Backoff active on claude -> nil
        guardStore.replaceResultsForTest([claudeSoon])
        guardStore.lastRefresh = baseNow
        guardStore.setBackoffForTest(slot: "claude", until: baseNow.addingTimeInterval(120))
        try expect(guardStore.nextResetWakeupCandidate(now: baseNow) == nil, "N08 slot inside backoffUntil must not schedule")
        guardStore.setBackoffForTest(slot: "claude", until: nil)

        // Routine nextRefresh arrives before fireDate -> nil
        let claudeFar = ProviderUsage(
            provider: .claude,
            buckets: [UsageBucket(key: "5h", label: "win.5h", usedPercent: 95, resetsAt: baseNow.addingTimeInterval(1900))],
            plan: "Pro", error: nil, updatedAt: baseNow
        )
        guardStore.replaceResultsForTest([claudeFar])
        guardStore.lastRefresh = baseNow
        try expect(guardStore.nextResetWakeupCandidate(now: baseNow) == nil, "N08 should skip when routine nextRefresh arrives first")

        // 60s cooldown anti-loop protection:
        // 1) Stale un-advanced resetsAt <= now -> nil
        guardStore.replaceResultsForTest([claudeSoon])
        guardStore.lastRefresh = baseNow
        let afterReset = baseNow.addingTimeInterval(25)
        try expect(guardStore.nextResetWakeupCandidate(now: afterReset) == nil, "N08 past/unadvanced resetsAt must not reschedule")
        // 2) Slightly-ahead resetsAt right after a recent trigger (10s ago) -> pushed to lastTriggered + 60s
        let lastTrig = baseNow.addingTimeInterval(-10)
        guardStore.recordResetTriggerForTest(provider: .claude, at: lastTrig)
        let throttled = guardStore.nextResetWakeupCandidate(now: baseNow)
        try expect(throttled?.provider == .claude && throttled?.fireDate == lastTrig.addingTimeInterval(60),
                   "N08 60s cooldown should push fireDate to lastTriggered+60s, got \(String(describing: throttled))")
    }

    @MainActor private static func findCheckbox(in view: NSView, title: String) -> NSButton? {
        if let btn = view as? NSButton, btn.title == title { return btn }
        for sub in view.subviews {
            if let found = findCheckbox(in: sub, title: title) { return found }
        }
        return nil
    }

    @MainActor private static func testCodexParallelAndShortCircuit() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("um-codex-opt05-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let validJWT = try makeCodexJWT(expOffset: 7200)
        let refreshedJWT = try makeCodexJWT(expOffset: 10800)
        let authURL = tmpDir.appendingPathComponent("auth.json")
        let seedAuth: [String: Any] = [
            "tokens": [
                "access_token": validJWT,
                "refresh_token": "rt_initial",
                "account_id": "acct_codex"
            ]
        ]
        try JSONSerialization.data(withJSONObject: seedAuth).write(to: authURL)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authURL.path)

        let account = CodexAccount(
            accountId: "acct_codex",
            email: "codex@example.com",
            planHint: "team",
            homePath: tmpDir.path,
            homeLabel: "default",
            isDefault: true,
            lastRefresh: Date()
        )
        let usageBody = Data("""
        {
          "plan_type": "team",
          "rate_limit": {
            "primary_window": {"used_percent": 34, "limit_window_seconds": 18000, "reset_at": 1800018000}
          }
        }
        """.utf8)
        let creditsBody = Data("""
        {
          "available_count": 3,
          "credits": [
            {"status": "available", "expires_at": "2026-12-20T00:00:00Z"}
          ]
        }
        """.utf8)

        // N09(a): includeResetCredits = true -> parallel overlap == 2, total duration < 150ms, badge present
        let probeTrue = EndpointOverlapProbe()
        let t0 = Date()
        let resTrue = try await CodexProvider.fetch(
            account: account,
            includeResetCredits: true,
            usageCaller: { _, _ in
                _ = await probeTrue.enterUsage()
                defer { Task { await probeTrue.exit() } }
                try await Task.sleep(nanoseconds: 80_000_000)
                return (200, usageBody)
            },
            resetCreditsCaller: { _, _ in
                _ = await probeTrue.enterReset()
                defer { Task { await probeTrue.exit() } }
                try await Task.sleep(nanoseconds: 80_000_000)
                return (200, creditsBody)
            }
        )
        let elapsedTrue = Date().timeIntervalSince(t0)
        let peakTrue = await probeTrue.peak
        let resetCallsTrue = await probeTrue.resetCalls
        try expect(peakTrue == 2, "N09 expected peak overlap == 2 for parallel Codex endpoints, got \(peakTrue)")
        try expect(elapsedTrue < 0.155, "N09 parallel Codex fetch took \(String(format: "%.3f", elapsedTrue))s (expected < 0.155s)")
        try expect(resetCallsTrue == 1 && resTrue.planAccessory?.contains("3") == true,
                   "N09 reset credits badge missing: \(String(describing: resTrue.planAccessory))")

        // N09(b): includeResetCredits = false -> resetCreditsCaller called 0 times, planAccessory == nil
        let probeFalse = EndpointOverlapProbe()
        let resFalse = try await CodexProvider.fetch(
            account: account,
            includeResetCredits: false,
            usageCaller: { _, _ in
                _ = await probeFalse.enterUsage()
                return (200, usageBody)
            },
            resetCreditsCaller: { _, _ in
                _ = await probeFalse.enterReset()
                return (200, creditsBody)
            }
        )
        let resetCallsFalse = await probeFalse.resetCalls
        try expect(resetCallsFalse == 0 && resFalse.planAccessory == nil,
                   "N09 short-circuit failed: resetCalls=\(resetCallsFalse), accessory=\(String(describing: resFalse.planAccessory))")

        // Settings backfill when toggling showCodexResetCredits false -> true while planAccessory == nil
        let prefs = Prefs.shared
        prefs.applyTestDisplay(enabledProviders: [.codex], buckets: [.codex: ["5h"]])
        prefs.language = .en
        prefs.showCodexResetCredits = false
        let backfillProbe = EndpointOverlapProbe()
        var backfillDeps = UsageStoreDependencies.offline
        backfillDeps.codexDiscovery = { CodexDiscovery(accounts: [account], skipped: []) }
        backfillDeps.codexFetch = { acct, inc in
            if inc { _ = await backfillProbe.enterReset() }
            return ProviderUsage(
                provider: .codex, accountKey: acct.accountId, accountLabel: acct.homeLabel,
                buckets: [UsageBucket(key: "5h", label: "win.5h", usedPercent: 34, resetsAt: nil)],
                plan: "Business", planAccessory: inc ? "×3 · 12/20" : nil, error: nil, updatedAt: Date()
            )
        }
        let backfillStore = UsageStore(skipInitialRefresh: true, dependencies: backfillDeps)
        await backfillStore.refresh(.codex)
        try expect(backfillStore.usage(slotID: "codex:acct_codex")?.planAccessory == nil, "initial accessory should be nil")
        let wc = SettingsWindowController(store: backfillStore)
        defer { wc.close() }
        guard let cv = wc.window?.contentView,
              let cb = findCheckbox(in: cv, title: Loc.tr("codex.reset.show", .en)) else {
            throw Failure(message: "codex.reset.show checkbox not found in SettingsWindowController")
        }
        cb.performClick(nil)
        await backfillStore.awaitSettingsRefreshForTest(.codex)
        try expect(prefs.showCodexResetCredits == true, "checkbox click should set showCodexResetCredits = true")
        try expect(backfillStore.usage(slotID: "codex:acct_codex")?.planAccessory == "×3 · 12/20",
                   "toggling showCodexResetCredits true should backfill planAccessory")

        // N10: First callUsage returns 401 -> 1 refreshAndPersist -> retry returns both usage & reset badge
        let probe401 = EndpointOverlapProbe()
        let res401 = try await CodexProvider.fetch(
            account: account,
            includeResetCredits: true,
            usageCaller: { tok, _ in
                let callNum = await probe401.enterUsage()
                if callNum == 1 { return (401, Data()) }
                if tok != refreshedJWT { throw Failure(message: "retry must use refreshed token") }
                return (200, usageBody)
            },
            resetCreditsCaller: { tok, _ in
                let callNum = await probe401.enterReset()
                if callNum == 1 { return (401, Data()) }
                if tok != refreshedJWT { throw Failure(message: "reset retry must use refreshed token") }
                return (200, creditsBody)
            },
            postToken: { _, _, _ in
                _ = await probe401.recordRefresh()
                let resp: [String: Any] = [
                    "access_token": refreshedJWT,
                    "refresh_token": "rt_rotated",
                    "expires_in": 7200
                ]
                return (200, try JSONSerialization.data(withJSONObject: resp))
            }
        )
        let refreshes = await probe401.refreshCalls
        let totalUsageCalls = await probe401.usageCalls
        try expect(refreshes == 1 && totalUsageCalls == 2,
                   "N10 expected 1 refreshAndPersist and 2 usage calls, got refreshes=\(refreshes) usageCalls=\(totalUsageCalls)")
        try expect(res401.buckets.first?.usedPercent == 34 && res401.planAccessory?.contains("3") == true,
                   "N10 401 retry did not recover usage + reset badge: \(res401)")
    }

    @MainActor private static func collectTextFields(_ view: NSView) -> [NSTextField] {
        var out: [NSTextField] = []
        if let tf = view as? NSTextField { out.append(tf) }
        for c in view.subviews { out.append(contentsOf: collectTextFields(c)) }
        return out
    }

    @MainActor private static func collectButtons(_ view: NSView) -> [NSButton] {
        var out: [NSButton] = []
        if let btn = view as? NSButton { out.append(btn) }
        for c in view.subviews { out.append(contentsOf: collectButtons(c)) }
        return out
    }

    @MainActor private static func testCompactCardInteractionAndInPlaceUpdate() throws {
        let prefs = Prefs.shared
        let clock = Date()
        let reset = clock.addingTimeInterval(3600)
        func geminiSlot(key: String, label: String, pct: Double, active: Bool) -> ProviderUsage {
            ProviderUsage(
                provider: .gemini,
                accountKey: key,
                accountLabel: label,
                accountEmail: key,
                buckets: [
                    UsageBucket(key: "gemini.5h", label: "gemini.bucket.gemini.5h", usedPercent: pct, resetsAt: reset, defaultOn: true),
                    UsageBucket(key: "gemini.week", label: "gemini.bucket.gemini.week", usedPercent: max(0, pct - 5), resetsAt: reset, defaultOn: true),
                    UsageBucket(key: "partner.5h", label: "gemini.bucket.partner.5h", usedPercent: 0, resetsAt: reset, defaultOn: true),
                ],
                plan: "Antigravity",
                error: nil,
                updatedAt: clock,
                aiswProfileName: label,
                isActiveAccount: active,
                isLiveAccount: active,
                geminiSource: .aiswFile
            )
        }

        let active = geminiSlot(key: "active@example.com", label: "active_p", pct: 24, active: true)
        var backup1 = geminiSlot(key: "b1@example.com", label: "backup_1", pct: 12, active: false)
        let backup2 = geminiSlot(key: "b2@example.com", label: "backup_2", pct: 8, active: false)

        prefs.applyTestDisplay(
            enabledProviders: [.gemini],
            buckets: [.gemini: ["gemini.5h", "gemini.week", "partner.5h"]],
            compactIdleGeminiCards: true
        )
        prefs.language = .zhHant

        let store = UsageStore(skipInitialRefresh: true)
        store.replaceResultsForTest([active, backup1, backup2])
        let panel = PanelViewController(store: store, openSettings: {})
        panel.aiswInstalledOverrideForTest = true
        panel.setScreenContentBudget(1200)
        panel.renderForPerformanceTest(now: clock)
        panel.view.layoutSubtreeIfNeeded()

        let compactHeight = panel.preferredContentSize.height
        try expect(panel.isSlotCompactForTest(backup1.slotID) && panel.isSlotCompactForTest(backup2.slotID),
                   "N04 backup1 & backup2 should start compact")

        guard let card1 = panel.cardForPerformanceTest(slot: backup1.slotID),
              let cardSuper = card1.superview,
              let switchBtn = collectButtons(card1).first,
              let titleField = collectTextFields(card1).first(where: { $0.stringValue.contains("backup_1") }) else {
            throw Failure(message: "N04 compact card subviews missing")
        }

        // 1) 點擊 [切換] PillButton 必須命中按鈕本身，絕不誤觸展開
        let btnPtInSuper = switchBtn.convert(NSPoint(x: switchBtn.bounds.midX, y: switchBtn.bounds.midY), to: cardSuper)
        let hitOnBtn = card1.hitTest(btnPtInSuper)
        try expect(hitOnBtn === switchBtn && !(hitOnBtn is CompactToggleSurfaceView),
                   "N04 clicking [切換] PillButton must hit NSButton directly, got \(String(describing: hitOnBtn))")
        try expect(panel.isSlotCompactForTest(backup1.slotID), "N04 [切換] hitTest must keep card compact")

        // 2) 點擊標題區域命中 CompactToggleSurfaceView -> 單張展開且面板高度增加
        let titlePtInSuper = titleField.convert(NSPoint(x: titleField.bounds.midX, y: titleField.bounds.midY), to: cardSuper)
        guard let expandSurface = card1.hitTest(titlePtInSuper) as? CompactToggleSurfaceView else {
            throw Failure(message: "N04 title click did not hit CompactToggleSurfaceView")
        }
        expandSurface.performToggleForTest()
        panel.view.layoutSubtreeIfNeeded()
        let expandedHeight = panel.preferredContentSize.height
        try expect(!panel.isSlotCompactForTest(backup1.slotID) && panel.isSlotCompactForTest(backup2.slotID),
                   "N04 clicking backup1 title should expand only backup1")
        try expect(expandedHeight > compactHeight + 35,
                   "N04 expanding backup1 should increase panel height (\(compactHeight) -> \(expandedHeight))")

        // 3) 展開態下點擊標題列再收合（且展開態 [切換] 仍獨立不攔截）
        guard let expandedCard1 = panel.cardForPerformanceTest(slot: backup1.slotID),
              let expCardSuper = expandedCard1.superview,
              let expSwitchBtn = collectButtons(expandedCard1).first,
              let expTitleField = collectTextFields(expandedCard1).first(where: { $0.stringValue.contains("backup_1") }) else {
            throw Failure(message: "N04 expanded card subviews missing")
        }
        let expBtnPt = expSwitchBtn.convert(NSPoint(x: expSwitchBtn.bounds.midX, y: expSwitchBtn.bounds.midY), to: expCardSuper)
        try expect(expandedCard1.hitTest(expBtnPt) === expSwitchBtn,
                   "N04 expanded card [切換] button must still receive direct hitTest")
        let expTitlePt = expTitleField.convert(NSPoint(x: expTitleField.bounds.midX, y: expTitleField.bounds.midY), to: expCardSuper)
        guard let collapseSurface = expandedCard1.hitTest(expTitlePt) as? CompactToggleSurfaceView else {
            throw Failure(message: "N04 expanded header click did not hit CompactToggleSurfaceView")
        }
        collapseSurface.performToggleForTest()
        panel.view.layoutSubtreeIfNeeded()
        try expect(panel.isSlotCompactForTest(backup1.slotID), "N04 second header click should collapse backup1")
        try expect(abs(panel.preferredContentSize.height - compactHeight) < 1,
                   "N04 collapsing backup1 should restore compact height")

        // 4) 緊湊態下連續更新 bucket 百分比 50 次 -> cardCreate == 0, panelLayout == 0, 原地更新文字與紅字語意色
        guard let reCollapsedCard = panel.cardForPerformanceTest(slot: backup1.slotID) else {
            throw Failure(message: "N04 re-collapsed card missing")
        }
        PerfMetrics.resetForTest()
        for step in 1...50 {
            backup1.buckets[0].usedPercent = Double(step * 2) // 2% ... 100%
            store.replaceResultsForTest([active, backup1, backup2])
            panel.renderForPerformanceTest(now: clock)
        }
        let snap = PerfMetrics.snapshot()
        try expect(snap["cardCreate", default: 0] == 0 &&
                   snap["barCreate", default: 0] == 0 &&
                   snap["panelLayout", default: 0] == 0 &&
                   snap["panelResize", default: 0] == 0,
                   "N04 50x compact value updates caused structural work: \(snap)")
        try expect(panel.cardForPerformanceTest(slot: backup1.slotID) === reCollapsedCard,
                   "N04 compact card view identity must remain stable across 50 value updates")
        let updatedPctField = collectTextFields(reCollapsedCard).first { $0.stringValue == "100%" }
        try expect(updatedPctField != nil && updatedPctField?.textColor == Theme.criticalText,
                   "N04 compact card should update in-place to 100% with criticalText color")
    }

    private actor AsyncSignal {
        private var count = 0
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func signal() {
            count += 1
            let current = waiters
            waiters.removeAll()
            for w in current { w.resume() }
        }

        func waitForAtLeast(_ target: Int) async {
            if count >= target { return }
            await withCheckedContinuation { cont in
                if count >= target {
                    cont.resume()
                } else {
                    waiters.append(cont)
                }
            }
        }

        func currentCount() -> Int { count }
    }

    @MainActor private static func testLocalStoreWatchersAndFiltering() async throws {
        // Guardrail: skipInitialRefresh == true must start 0 watchers, and $HOME / "/" must be rejected
        let fixtureStore = UsageStore(skipInitialRefresh: true)
        try expect(fixtureStore.activeWatcherFDCountForTest == 0, "N05 fixture UsageStore must start 0 watchers")
        try expect(!DirectoryWatcher.isSafeWatchPath(NSHomeDirectory()), "N05 $HOME root must be forbidden")
        try expect(!DirectoryWatcher.isSafeWatchPath("/"), "N05 '/' root must be forbidden")
        try expect(!DirectoryWatcher.isSafeWatchPath(NSTemporaryDirectory()), "N05 temp root must be forbidden")

        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory.appendingPathComponent("um-localwatch-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        // ── N05: Grok Bot sand-client-persistence watcher (including parent fallback -> child mount + debounce) ──
        let grokParent = tmpRoot.appendingPathComponent("Library/Application Support/Grok Bot", isDirectory: true)
        let grokPersistence = grokParent.appendingPathComponent("sand-client-persistence", isDirectory: true)
        try fm.createDirectory(at: grokParent, withIntermediateDirectories: true)

        func writeGrokBlob(percent: Double, readAt: Double) throws {
            let key = "sand.client.slice.account.grok%7Cuser1.weekly-usage.cache"
            let file = grokPersistence.appendingPathComponent(GrokBotProvider.encodePersistenceKey(key) + ".blob")
            let json = """
            {"schemaVersion":2,"value":{"kind":"present","reading":{"usage":{"percentUsed":\(percent),"nextResetMs":1893456000000,"grokPlanLabel":"SuperGrok"},"readAtMs":\(readAt)}}}
            """
            try Data(json.utf8).write(to: file, options: .atomic)
        }

        let prefs = Prefs.shared
        prefs.applyTestDisplay(enabledProviders: [.grokBot, .codex], buckets: [.grokBot: ["week"], .codex: ["5h"]])

        let grokDone = AsyncSignal()
        let grokFetchCounter = ProviderCallTracker()
        var grokDeps = UsageStoreDependencies.offline
        let persistencePath = grokPersistence.path
        grokDeps.singleFetch = { p in
            await grokFetchCounter.recordFetch(p)
            return try GrokBotProvider.load(directory: persistencePath)
        }
        let grokStore = UsageStore(skipInitialRefresh: true, dependencies: grokDeps)
        let grokWatcher = GrokBotStoreWatcher(
            persistenceDirectory: grokPersistence.path,
            homeDirectory: tmpRoot.path,
            debounceSeconds: 0.12,
            onChange: {
                Task { @MainActor in
                    await grokStore.refresh(.grokBot)
                    await grokDone.signal()
                }
            }
        )
        grokWatcher.start()
        defer { grokWatcher.stop() }
        try expect(grokWatcher.watchedPathCountForTest == 1, "N05 should watch parent Grok Bot dir before persistence dir exists")

        // Create sand-client-persistence & write burst of 2 cache blobs -> debounced to 1 reload with 64%
        try fm.createDirectory(at: grokPersistence, withIntermediateDirectories: true)
        try writeGrokBlob(percent: 18, readAt: 100)
        try writeGrokBlob(percent: 64, readAt: 200)

        await grokDone.waitForAtLeast(1)
        try await Task.sleep(nanoseconds: 200_000_000)
        let (grokCounts, _) = await grokFetchCounter.snapshot()
        try expect(grokCounts[.grokBot] == 1, "N05 burst should debounce into 1 .grokBot reload, got \(grokCounts)")
        try expect(grokStore.usage(slotID: "grokBot")?.buckets.first?.usedPercent == 64,
                   "N05 Grok Bot percent should update to 64%, got \(String(describing: grokStore.usage(slotID: "grokBot")))")
        try expect(grokWatcher.watchedPathsForTest == [grokPersistence.standardizedFileURL.path],
                   "N05 watcher should auto-switch to sand-client-persistence subdir: \(grokWatcher.watchedPathsForTest)")
        grokWatcher.stop()
        try expect(grokWatcher.watchedPathCountForTest == 0, "N05 grokWatcher.stop() must close watched FDs")

        // ── N06: Codex .codex watcher ignores history.jsonl, fires once on auth.json change, cleans up all FDs ──
        let baselineFDs = (try? fm.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
        let fakeHome = tmpRoot.appendingPathComponent("codex-home", isDirectory: true)
        let dotCodex = fakeHome.appendingPathComponent(".codex", isDirectory: true)
        try fm.createDirectory(at: dotCodex, withIntermediateDirectories: true)

        let jwt1 = try makeCodexJWT(expOffset: 7200, accountId: "acct_n06")
        let jwt2 = try makeCodexJWT(expOffset: 10800, accountId: "acct_n06")
        func writeCodexAuthFile(token: String, stamp: String) throws {
            let root: [String: Any] = [
                "last_refresh": stamp,
                "tokens": [
                    "access_token": token,
                    "refresh_token": "rt_n06",
                    "account_id": "acct_n06"
                ]
            ]
            try JSONSerialization.data(withJSONObject: root).write(to: dotCodex.appendingPathComponent("auth.json"), options: .atomic)
        }
        try writeCodexAuthFile(token: jwt1, stamp: "2026-12-06T00:00:00Z")

        let codexEvents = AsyncSignal()
        let codexAPICounter = ProviderCallTracker()
        let fakeHomePath = fakeHome.path
        var codexDeps = UsageStoreDependencies.offline
        codexDeps.codexDiscovery = { CodexProvider.discover(homeDirectory: fakeHomePath) }
        codexDeps.codexFetch = { acct, _ in
            await codexAPICounter.recordFetch(.codex)
            return ProviderUsage(
                provider: .codex, accountKey: acct.accountId, accountLabel: acct.homeLabel,
                buckets: [UsageBucket(key: "5h", label: "win.5h", usedPercent: 27, resetsAt: nil)],
                plan: "Plus", error: nil, updatedAt: Date()
            )
        }
        let codexStore = UsageStore(skipInitialRefresh: true, dependencies: codexDeps)
        var storePublishes = 0
        let pubSub = codexStore.$results.dropFirst().sink { _ in storePublishes += 1 }
        defer { withExtendedLifetime(pubSub) {} }

        let codexWatcher = CodexStoreWatcher(
            homeDirectory: fakeHome.path,
            debounceSeconds: 0.12,
            onAuthChange: {
                Task { @MainActor in
                    await codexStore.refresh(.codex)
                    await codexEvents.signal()
                }
            }
        )
        codexWatcher.start()
        defer { codexWatcher.stop() }

        try expect(codexWatcher.watchedPathsForTest == [dotCodex.standardizedFileURL.path],
                   "N06 CodexStoreWatcher must watch .codex and never watch fakeHome root: \(codexWatcher.watchedPathsForTest)")

        // Step 1: Write unrelated history.jsonl & session.log -> 0 API calls, 0 state publishes
        try Data(#"{"cmd":"help"}"#.utf8).write(to: dotCodex.appendingPathComponent("history.jsonl"))
        try Data("log line\n".utf8).write(to: dotCodex.appendingPathComponent("session.log"))
        try await Task.sleep(nanoseconds: 300_000_000)
        let (countsAfterNoise, _) = await codexAPICounter.snapshot()
        let eventsAfterNoise = await codexEvents.currentCount()
        try expect(eventsAfterNoise == 0 && countsAfterNoise[.codex, default: 0] == 0 && storePublishes == 0,
                   "N06 unrelated history.jsonl write must trigger 0 Codex refreshes/publishes, got events=\(eventsAfterNoise) counts=\(countsAfterNoise) publishes=\(storePublishes)")

        // Step 2: Modify auth.json -> debounces into 1 Codex refresh
        try writeCodexAuthFile(token: jwt2, stamp: "2026-12-06T01:00:00Z")
        await codexEvents.waitForAtLeast(1)
        try await Task.sleep(nanoseconds: 200_000_000)
        let (countsAfterAuth, _) = await codexAPICounter.snapshot()
        try expect(countsAfterAuth[.codex] == 1,
                   "N06 modifying auth.json should trigger exactly 1 Codex refresh, got \(countsAfterAuth)")
        try expect(codexStore.usage(slotID: "codex:acct_n06")?.buckets.first?.usedPercent == 27,
                   "N06 Codex slot should update after auth.json change")

        // Step 3: stop() releases all FDs cleanly
        codexWatcher.stop()
        try expect(codexWatcher.watchedPathCountForTest == 0, "N06 codexWatcher.stop() must clear all watched paths")
        let afterFDs = (try? fm.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
        if baselineFDs > 0 && afterFDs > 0 {
            try expect(afterFDs <= baselineFDs + 1,
                       "N06 FD leak after CodexStoreWatcher.stop(): baseline=\(baselineFDs), after=\(afterFDs)")
        }
    }
}
