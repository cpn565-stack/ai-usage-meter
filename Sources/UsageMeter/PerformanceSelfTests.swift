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
            "✓ N05e/N06h-i/N08g-h: Same-provider & pre-enabled multi-provider reset chaining, Codex claim/logout guards, CAS RENAME_SWAP & fail-closed F_GETPATH",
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
        deps.geminiDiscovery = { _, _ in GeminiDiscovery(accounts: [gemini], skipped: []) }
        deps.singleFetch = { try await probe.fetch($0) }
        deps.codexFetch = { account, _ in
            var usage = try await probe.fetch(.codex)
            usage.accountKey = account.accountId
            return usage
        }
        deps.geminiFetch = { _, _, _ in try await probe.fetch(.gemini) }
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
        var firstEnteredAt: Date?
        var lastExitedAt: Date?
        var usageLegDuration: TimeInterval = 0
        var resetLegDuration: TimeInterval = 0

        func enterUsage() -> (Int, Date) {
            let now = Date()
            if firstEnteredAt == nil { firstEnteredAt = now }
            active += 1
            peak = max(peak, active)
            usageCalls += 1
            return (usageCalls, now)
        }
        func exitUsage(since start: Date) {
            let now = Date()
            usageLegDuration += now.timeIntervalSince(start)
            lastExitedAt = now
            active -= 1
        }
        func exit() { active -= 1 }
        func enterReset() -> (Int, Date) {
            let now = Date()
            if firstEnteredAt == nil { firstEnteredAt = now }
            active += 1
            peak = max(peak, active)
            resetCalls += 1
            return (resetCalls, now)
        }
        func exitReset(since start: Date) {
            let now = Date()
            resetLegDuration += now.timeIntervalSince(start)
            lastExitedAt = now
            active -= 1
        }
        func endpointWindowSpan() -> (span: TimeInterval, serialSum: TimeInterval) {
            let span: TimeInterval
            if let f = firstEnteredAt, let l = lastExitedAt {
                span = max(0, l.timeIntervalSince(f))
            } else {
                span = 0
            }
            return (span, usageLegDuration + resetLegDuration)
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
        deps.geminiDiscovery = { _, _ in
            GeminiDiscovery(accounts: [GeminiAccount(accountKey: "g1", email: nil, profileName: "g1", displayLabel: "g1", aiswProfileName: nil, source: .aiswFile, secretPath: "/fixture", isActive: true, isLiveActive: false, secretModified: .distantPast)], skipped: [])
        }
        deps.geminiFetch = { _, _, _ in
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

        // N08b: Simultaneous expiry (Claude + Grok both expiring at T) refreshes BOTH and leaves no stale 90%
        final class ClockBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Date
            init(_ initial: Date) { self.value = initial }
            func get() -> Date { lock.lock(); defer { lock.unlock() }; return value }
            func set(_ d: Date) { lock.lock(); value = d; lock.unlock() }
        }
        let simClock = ClockBox(baseNow)
        let simTracker = ProviderCallTracker()
        var simDeps = UsageStoreDependencies.offline
        simDeps.now = { simClock.get() }
        simDeps.sleepUntil = { target in
            await simTracker.recordSleep(target)
            simClock.set(target)
        }
        simDeps.singleFetch = { p in
            await simTracker.recordFetch(p)
            let key = (p == .grok) ? "week" : "5h"
            let label = (p == .grok) ? "win.week" : "win.5h"
            return ProviderUsage(
                provider: p,
                buckets: [UsageBucket(key: key, label: label, usedPercent: 0, resetsAt: simClock.get().addingTimeInterval(5 * 3600))],
                plan: "Pro", error: nil, updatedAt: simClock.get()
            )
        }
        let simStore = UsageStore(skipInitialRefresh: true, dependencies: simDeps)
        let sharedReset = baseNow.addingTimeInterval(20)
        simStore.replaceResultsForTest([
            ProviderUsage(provider: .claude, buckets: [UsageBucket(key: "5h", label: "win.5h", usedPercent: 90, resetsAt: sharedReset)], plan: "Pro", error: nil, updatedAt: baseNow),
            ProviderUsage(provider: .grok, buckets: [UsageBucket(key: "week", label: "win.week", usedPercent: 90, resetsAt: sharedReset)], plan: "SuperGrok", error: nil, updatedAt: baseNow),
        ])
        simStore.lastRefresh = baseNow
        simStore.allowResetWakeupInFixtureForTest = true
        simStore.scheduleNextResetWakeupIfNeeded(now: baseNow)
        await simStore.awaitResetRefreshTaskForTest()
        let (simCounts, simSleeps) = await simTracker.snapshot()
        try expect(simCounts[.claude] == 1 && simCounts[.grok] == 1,
                   "N08b simultaneous expiry must refresh both Claude and Grok, got \(simCounts)")
        try expect(simSleeps == [sharedReset.addingTimeInterval(5)],
                   "N08b simultaneous expiry should coalesce into a single wakeup sleep, got \(simSleeps)")
        try expect(simStore.usage(slotID: "claude")?.buckets.first?.usedPercent == 0
                   && simStore.usage(slotID: "grok")?.buckets.first?.usedPercent == 0,
                   "N08b both Claude and Grok must update to 0% after simultaneous expiry")
        try expect(simStore.nextResetWakeupCandidate() == nil,
                   "N08b no remaining candidate expected after both reset")
        simStore.allowResetWakeupInFixtureForTest = false

        // N08c: Changing poll interval (9m after full refresh -> new 30m timer) must NOT skip a reset 25m after change
        let pollClock = ClockBox(baseNow)
        var pollDeps = UsageStoreDependencies.offline
        pollDeps.now = { pollClock.get() }
        let pollStore = UsageStore(skipInitialRefresh: true, dependencies: pollDeps)
        defer { pollStore.applyPollIntervalForTest(.manual) }
        prefs.pollInterval = .tenMin
        pollStore.applyPollIntervalForTest(.tenMin)
        let nineMinLater = baseNow.addingTimeInterval(9 * 60)
        let reset25mFromChange = nineMinLater.addingTimeInterval(25 * 60)
        pollStore.replaceResultsForTest([
            ProviderUsage(provider: .claude, buckets: [UsageBucket(key: "5h", label: "win.5h", usedPercent: 92, resetsAt: reset25mFromChange)], plan: "Pro", error: nil, updatedAt: baseNow)
        ])
        pollStore.lastRefresh = baseNow
        pollClock.set(nineMinLater)
        prefs.pollInterval = .thirtyMin
        pollStore.applyPollIntervalForTest(.thirtyMin)
        let pollCand = pollStore.nextResetWakeupCandidate(now: nineMinLater)
        try expect(pollCand?.provider == .claude && pollCand?.fireDate == reset25mFromChange.addingTimeInterval(5),
                   "N08c poll interval change at +9m must select reset at +34m (< +39m timer), got \(String(describing: pollCand))")

        // N08d: Disabling the last eligible bucket via Prefs.toggle cancels scheduled wakeup with 0 fetches
        let sleepEntered = AsyncSignal()
        let releaseSleep = AsyncSignal()
        let cancelTracker = ProviderCallTracker()
        var cancelDeps = UsageStoreDependencies.offline
        cancelDeps.now = { baseNow }
        cancelDeps.sleepUntil = { target in
            await cancelTracker.recordSleep(target)
            await sleepEntered.signal()
            await releaseSleep.waitForAtLeast(1)
            try Task.checkCancellation()
        }
        cancelDeps.singleFetch = { p in
            await cancelTracker.recordFetch(p)
            return .empty(p)
        }
        let cancelStore = UsageStore(skipInitialRefresh: true, dependencies: cancelDeps)
        let claudeBuckets = [UsageBucket(key: "5h", label: "win.5h", usedPercent: 95, resetsAt: baseNow.addingTimeInterval(20))]
        cancelStore.replaceResultsForTest([
            ProviderUsage(provider: .claude, buckets: claudeBuckets, plan: "Pro", error: nil, updatedAt: baseNow)
        ])
        cancelStore.lastRefresh = baseNow
        cancelStore.allowResetWakeupInFixtureForTest = true
        cancelStore.scheduleNextResetWakeupIfNeeded(now: baseNow)
        await sleepEntered.waitForAtLeast(1)
        prefs.toggle("claude", "5h", on: false, buckets: claudeBuckets)
        try expect(cancelStore.nextResetWakeupCandidate(now: baseNow) == nil,
                   "N08d recomputed candidate must be nil after disabling last eligible bucket")
        await releaseSleep.signal()
        await cancelStore.awaitResetRefreshTaskForTest()
        let (cancelCounts, _) = await cancelTracker.snapshot()
        try expect(cancelCounts.isEmpty,
                   "N08d disabling last eligible bucket must produce 0 fetches, got \(cancelCounts)")
        cancelStore.allowResetWakeupInFixtureForTest = false
        prefs.applyTestDisplay(enabledProviders: ProviderID.allCases, buckets: [
            .claude: ["5h"], .codex: ["5h"], .gemini: ["5h"], .grok: ["week"], .grokBot: ["week"]
        ])

        // N08e: 8 Gemini + 2 Codex candidate evaluation stays sub-millisecond on MainActor
        var manyUsages: [ProviderUsage] = []
        for i in 0..<8 {
            manyUsages.append(ProviderUsage(
                provider: .gemini, accountKey: "g\(i)@example.com", accountLabel: "g\(i)",
                buckets: [
                    UsageBucket(key: "g5h", label: "win.5h", usedPercent: i == 0 ? 35 : 20, resetsAt: baseNow.addingTimeInterval(Double(300 + i * 10))),
                    UsageBucket(key: "gw", label: "win.week", usedPercent: 15, resetsAt: baseNow.addingTimeInterval(7200)),
                    UsageBucket(key: "c5h", label: "win.5h", usedPercent: 10, resetsAt: baseNow.addingTimeInterval(3600)),
                    UsageBucket(key: "cw", label: "win.week", usedPercent: 5, resetsAt: baseNow.addingTimeInterval(9000)),
                ],
                plan: "Pro", error: nil, updatedAt: baseNow,
                isActiveAccount: i == 0, isLiveAccount: i == 0, geminiSource: .aiswFile
            ))
        }
        for i in 0..<2 {
            manyUsages.append(ProviderUsage(
                provider: .codex, accountKey: "c\(i)", accountLabel: i == 0 ? "default" : "work",
                buckets: [
                    UsageBucket(key: "5h", label: "win.5h", usedPercent: 25, resetsAt: baseNow.addingTimeInterval(500)),
                    UsageBucket(key: "week", label: "win.week", usedPercent: 12, resetsAt: baseNow.addingTimeInterval(8000)),
                ],
                plan: "Plus", error: nil, updatedAt: baseNow
            ))
        }
        prefs.applyTestDisplay(enabledProviders: [.gemini, .codex], buckets: [
            .gemini: ["g5h", "gw", "c5h", "cw"], .codex: ["5h", "week"]
        ])
        let scaleStore = UsageStore(skipInitialRefresh: true, dependencies: deps)
        scaleStore.replaceResultsForTest(manyUsages)
        scaleStore.lastRefresh = baseNow
        var evalSamplesMs: [Double] = []
        for _ in 0..<20 {
            let startNs = DispatchTime.now().uptimeNanoseconds
            let c = scaleStore.nextResetWakeupCandidate(now: baseNow)
            let dtMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
            evalSamplesMs.append(dtMs)
            try expect(c?.provider == .gemini, "N08e active menu-driving Gemini slot should be selected")
        }
        evalSamplesMs.sort()
        let p95EvalMs = evalSamplesMs[min(evalSamplesMs.count - 1, 18)]
        try expect(p95EvalMs < 5.0, "N08e 8 Gemini + 2 Codex candidate eval p95 too slow: \(String(format: "%.2f", p95EvalMs)) ms")
        prefs.applyTestDisplay(enabledProviders: ProviderID.allCases, buckets: [
            .claude: ["5h"], .codex: ["5h"], .gemini: ["5h"], .grok: ["week"], .grokBot: ["week"]
        ])

        // N08f: Enabling a Grok window during an in-flight Claude reset refresh must NOT miss Grok
        // (verified for: 1) early finish at +17s, 2) concurrent Grok wakeup at +25s before Claude finishes at +28s,
        //  and 3) overdue drain when Claude finishes at +28s before Grok's sleep wakes)
        enum MidResetCase { case early17, concurrent25Before28, overdueAt28 }
        for mode in [MidResetCase.early17, .concurrent25Before28, .overdueAt28] {
            let stepClock = ClockBox(baseNow)
            let stepTracker = ProviderCallTracker()
            let claudeFetchEntered = AsyncSignal()
            let releaseClaudeFetch = AsyncSignal()
            let grokWakeSleeping = AsyncSignal()
            let releaseGrokSleep = AsyncSignal()

            var stepDeps = UsageStoreDependencies.offline
            stepDeps.now = { stepClock.get() }
            stepDeps.sleepUntil = { target in
                await stepTracker.recordSleep(target)
                let delta = target.timeIntervalSince(baseNow)
                if abs(delta - 15.0) < 0.5 {
                    stepClock.set(target)
                    return
                }
                if abs(delta - 25.0) < 0.5 {
                    await grokWakeSleeping.signal()
                    await releaseGrokSleep.waitForAtLeast(1)
                    try Task.checkCancellation()
                    if stepClock.get() < target {
                        stepClock.set(target)
                    }
                    return
                }
                if target <= stepClock.get() {
                    return
                }
            }
            stepDeps.singleFetch = { p in
                await stepTracker.recordFetch(p)
                if p == .claude {
                    await claudeFetchEntered.signal()
                    await releaseClaudeFetch.waitForAtLeast(1)
                    return ProviderUsage(
                        provider: .claude,
                        buckets: [UsageBucket(key: "5h", label: "win.5h", usedPercent: 0, resetsAt: stepClock.get().addingTimeInterval(5 * 3600))],
                        plan: "Pro", error: nil, updatedAt: stepClock.get()
                    )
                }
                return ProviderUsage(
                    provider: p,
                    buckets: [UsageBucket(key: "week", label: "win.week", usedPercent: 0, resetsAt: stepClock.get().addingTimeInterval(7 * 86_400))],
                    plan: "SuperGrok", error: nil, updatedAt: stepClock.get()
                )
            }

            let grokBuckets = [UsageBucket(key: "week", label: "win.week", usedPercent: 80, resetsAt: baseNow.addingTimeInterval(20))]
            prefs.applyTestDisplay(enabledProviders: [.claude, .grok], buckets: [
                .claude: ["5h"], .grok: []
            ])
            prefs.pollInterval = .thirtyMin

            let stepStore = UsageStore(skipInitialRefresh: true, dependencies: stepDeps)
            stepStore.replaceResultsForTest([
                ProviderUsage(provider: .claude, buckets: [UsageBucket(key: "5h", label: "win.5h", usedPercent: 95, resetsAt: baseNow.addingTimeInterval(10))], plan: "Pro", error: nil, updatedAt: baseNow),
                ProviderUsage(provider: .grok, buckets: grokBuckets, plan: "SuperGrok", error: nil, updatedAt: baseNow),
            ])
            stepStore.lastRefresh = baseNow
            stepStore.allowResetWakeupInFixtureForTest = true
            stepStore.scheduleNextResetWakeupIfNeeded(now: baseNow)

            // Wait until Claude's reset fetch is actively in flight at +15s
            await claudeFetchEntered.waitForAtLeast(1)
            // At +16s (while Claude's reset fetch is still running), enable Grok's week window (resetsAt = +20s, fireDate = +25s)
            stepClock.set(baseNow.addingTimeInterval(16))
            prefs.toggle("grok", "week", on: true, buckets: grokBuckets)
            await grokWakeSleeping.waitForAtLeast(1)
            try expect(stepStore.nextResetWakeupCandidate(now: baseNow.addingTimeInterval(16))?.provider == .grok,
                       "N08f(\(mode)) Grok must become eligible immediately while Claude reset is in flight")

            switch mode {
            case .early17:
                stepClock.set(baseNow.addingTimeInterval(17))
                await releaseClaudeFetch.signal()
                await stepStore.awaitActiveResetExecutionsForTest()
                await releaseGrokSleep.signal()
                await stepStore.awaitResetRefreshTaskForTest()
            case .concurrent25Before28:
                // Grok fires on time at +25s while Claude is still running until +28s
                let grokWakeTask = stepStore.currentSleepingResetTaskForTest
                stepClock.set(baseNow.addingTimeInterval(25))
                await releaseGrokSleep.signal()
                await grokWakeTask?.value
                try expect(stepStore.usage(slotID: "grok")?.buckets.first?.usedPercent == 0,
                           "N08f(concurrent25Before28) Grok should refresh at +25s even before slow Claude finishes")
                stepClock.set(baseNow.addingTimeInterval(28))
                await releaseClaudeFetch.signal()
                await stepStore.awaitResetRefreshTaskForTest()
            case .overdueAt28:
                // Claude finishes at +28s first; Grok's armed deadline must still remain eligible & refresh once
                stepClock.set(baseNow.addingTimeInterval(28))
                await releaseClaudeFetch.signal()
                await stepStore.awaitActiveResetExecutionsForTest()
                await releaseGrokSleep.signal()
                await stepStore.awaitResetRefreshTaskForTest()
            }

            let (stepCounts, _) = await stepTracker.snapshot()
            try expect(stepCounts[.claude] == 1 && stepCounts[.grok] == 1,
                       "N08f(\(mode)) expected 1 Claude + 1 Grok fetch, got \(stepCounts)")
            try expect(stepStore.usage(slotID: "grok")?.buckets.first?.usedPercent == 0,
                       "N08f(\(mode)) Grok must update from 80% to 0%, got \(String(describing: stepStore.usage(slotID: "grok")))")
            stepStore.allowResetWakeupInFixtureForTest = false
        }

        // N08g: Same-provider sequential windows — after Claude refreshes 5h at +15s, its remaining week window (+120s -> +125s)
        // must BOTH compute +125s AND actively schedule resetRefreshTask, refreshing week from 80% to 0% at +125s.
        do {
            let seqClock = ClockBox(baseNow)
            actor TimedFetchLog {
                var claudeSeconds: [Int] = []
                func record(_ sec: Int) { claudeSeconds.append(sec) }
                func snapshot() -> [Int] { claudeSeconds }
            }
            let seqLog = TimedFetchLog()
            let firstDone = AsyncSignal()
            let secondSleeping = AsyncSignal()
            let releaseSecondSleep = AsyncSignal()

            var seqDeps = UsageStoreDependencies.offline
            seqDeps.now = { seqClock.get() }
            seqDeps.sleepUntil = { target in
                let delta = target.timeIntervalSince(baseNow)
                if abs(delta - 15.0) < 0.5 {
                    seqClock.set(target)
                    return
                }
                if abs(delta - 125.0) < 0.5 {
                    await secondSleeping.signal()
                    await releaseSecondSleep.waitForAtLeast(1)
                    try Task.checkCancellation()
                    seqClock.set(target)
                    return
                }
            }
            seqDeps.singleFetch = { p in
                let nowSec = Int(seqClock.get().timeIntervalSince(baseNow).rounded())
                if p == .claude {
                    await seqLog.record(nowSec)
                    if nowSec < 100 {
                        // At +15s: 5h resets to 0%, week remains 80% due at +120s
                        return ProviderUsage(
                            provider: .claude,
                            buckets: [
                                UsageBucket(key: "5h", label: "win.5h", usedPercent: 0, resetsAt: seqClock.get().addingTimeInterval(5 * 3600)),
                                UsageBucket(key: "week", label: "win.week", usedPercent: 80, resetsAt: baseNow.addingTimeInterval(120)),
                            ],
                            plan: "Pro", error: nil, updatedAt: seqClock.get()
                        )
                    } else {
                        // At +125s: week resets to 0%
                        return ProviderUsage(
                            provider: .claude,
                            buckets: [
                                UsageBucket(key: "5h", label: "win.5h", usedPercent: 0, resetsAt: baseNow.addingTimeInterval(5 * 3600)),
                                UsageBucket(key: "week", label: "win.week", usedPercent: 0, resetsAt: seqClock.get().addingTimeInterval(7 * 86_400)),
                            ],
                            plan: "Pro", error: nil, updatedAt: seqClock.get()
                        )
                    }
                }
                return .empty(p)
            }

            prefs.applyTestDisplay(enabledProviders: [.claude], buckets: [.claude: ["5h", "week"]])
            prefs.pollInterval = .thirtyMin
            let seqStore = UsageStore(skipInitialRefresh: true, dependencies: seqDeps)
            seqStore.replaceResultsForTest([
                ProviderUsage(
                    provider: .claude,
                    buckets: [
                        UsageBucket(key: "5h", label: "win.5h", usedPercent: 92, resetsAt: baseNow.addingTimeInterval(10)),
                        UsageBucket(key: "week", label: "win.week", usedPercent: 80, resetsAt: baseNow.addingTimeInterval(120)),
                    ],
                    plan: "Pro", error: nil, updatedAt: baseNow
                )
            ])
            seqStore.lastRefresh = baseNow
            seqStore.allowResetWakeupInFixtureForTest = true
            seqStore.scheduleNextResetWakeupIfNeeded(now: baseNow)

            let firstWakeTask = seqStore.currentSleepingResetTaskForTest
            await firstWakeTask?.value
            await firstDone.signal()
            await secondSleeping.waitForAtLeast(1)

            let nextCand = seqStore.nextResetWakeupCandidate(now: baseNow.addingTimeInterval(15))
            try expect(nextCand?.provider == .claude && nextCand?.fireDate == baseNow.addingTimeInterval(125),
                       "N08g expected next candidate (.claude, +125s), got \(String(describing: nextCand))")
            try expect(seqStore.currentSleepingResetTaskForTest != nil,
                       "N08g resetRefreshTask must be armed for same-provider second window (+125s)")

            let secondWakeTask = seqStore.currentSleepingResetTaskForTest
            await releaseSecondSleep.signal()
            await secondWakeTask?.value

            let claudeFetchSecs = await seqLog.snapshot()
            try expect(claudeFetchSecs == [15, 125],
                       "N08g Claude must fetch at [15, 125], got \(claudeFetchSecs)")
            let finalWeekPct = seqStore.usage(slotID: "claude")?.buckets.first(where: { $0.key == "week" })?.usedPercent
            try expect(finalWeekPct == 0,
                       "N08g Claude week bucket at +125s must update to 0%, got \(String(describing: finalWeekPct))")
            seqStore.allowResetWakeupInFixtureForTest = false
        }

        // N08h: Both Claude (+15s, slow until +28s) and Grok (+25s) ALREADY enabled from t=0:
        // Grok wakeup task must be scheduled immediately at +15s and fire on time at +25s before Claude finishes at +28s.
        do {
            let preClock = ClockBox(baseNow)
            actor PreEnabledLog {
                var grokSeconds: [Int] = []
                var claudeSeconds: [Int] = []
                func record(_ p: ProviderID, sec: Int) {
                    if p == .grok { grokSeconds.append(sec) }
                    if p == .claude { claudeSeconds.append(sec) }
                }
                func snapshot() -> (claude: [Int], grok: [Int]) { (claudeSeconds, grokSeconds) }
            }
            let preLog = PreEnabledLog()
            let claudeInFlight = AsyncSignal()
            let releaseSlowClaude = AsyncSignal()
            let grokSleepingAt15 = AsyncSignal()
            let releaseGrokAt25 = AsyncSignal()

            var preDeps = UsageStoreDependencies.offline
            preDeps.now = { preClock.get() }
            preDeps.sleepUntil = { target in
                let delta = target.timeIntervalSince(baseNow)
                if abs(delta - 15.0) < 0.5 {
                    preClock.set(target)
                    return
                }
                if abs(delta - 25.0) < 0.5 {
                    await grokSleepingAt15.signal()
                    await releaseGrokAt25.waitForAtLeast(1)
                    try Task.checkCancellation()
                    preClock.set(target)
                    return
                }
            }
            preDeps.singleFetch = { p in
                let sec = Int(preClock.get().timeIntervalSince(baseNow).rounded())
                await preLog.record(p, sec: sec)
                if p == .claude {
                    await claudeInFlight.signal()
                    await releaseSlowClaude.waitForAtLeast(1)
                    return ProviderUsage(
                        provider: .claude,
                        buckets: [UsageBucket(key: "5h", label: "win.5h", usedPercent: 0, resetsAt: preClock.get().addingTimeInterval(5 * 3600))],
                        plan: "Pro", error: nil, updatedAt: preClock.get()
                    )
                }
                return ProviderUsage(
                    provider: .grok,
                    buckets: [UsageBucket(key: "week", label: "win.week", usedPercent: 0, resetsAt: preClock.get().addingTimeInterval(7 * 86_400))],
                    plan: "SuperGrok", error: nil, updatedAt: preClock.get()
                )
            }

            prefs.applyTestDisplay(enabledProviders: [.claude, .grok], buckets: [
                .claude: ["5h"], .grok: ["week"]
            ])
            prefs.pollInterval = .thirtyMin
            let preStore = UsageStore(skipInitialRefresh: true, dependencies: preDeps)
            preStore.replaceResultsForTest([
                ProviderUsage(provider: .claude, buckets: [UsageBucket(key: "5h", label: "win.5h", usedPercent: 95, resetsAt: baseNow.addingTimeInterval(10))], plan: "Pro", error: nil, updatedAt: baseNow),
                ProviderUsage(provider: .grok, buckets: [UsageBucket(key: "week", label: "win.week", usedPercent: 85, resetsAt: baseNow.addingTimeInterval(20))], plan: "SuperGrok", error: nil, updatedAt: baseNow),
            ])
            preStore.lastRefresh = baseNow
            preStore.allowResetWakeupInFixtureForTest = true
            preStore.scheduleNextResetWakeupIfNeeded(now: baseNow)

            await claudeInFlight.waitForAtLeast(1)
            await grokSleepingAt15.waitForAtLeast(1)
            try expect(preStore.currentSleepingResetTaskForTest != nil,
                       "N08h Grok wakeup task must already exist at +15s while Claude is in flight")

            let grokTask = preStore.currentSleepingResetTaskForTest
            await releaseGrokAt25.signal()
            await grokTask?.value
            let midSnap = await preLog.snapshot()
            try expect(midSnap.grok == [25] && preStore.usage(slotID: "grok")?.buckets.first?.usedPercent == 0,
                       "N08h pre-enabled Grok must refresh at +25s before slow Claude finishes, got \(midSnap)")

            preClock.set(baseNow.addingTimeInterval(28))
            await releaseSlowClaude.signal()
            await preStore.awaitActiveResetExecutionsForTest()
            let finalSnap = await preLog.snapshot()
            try expect(finalSnap.claude == [15] && finalSnap.grok == [25],
                       "N08h expected Claude=[15] and Grok=[25], got \(finalSnap)")
            preStore.allowResetWakeupInFixtureForTest = false
        }

        prefs.applyTestDisplay(enabledProviders: ProviderID.allCases, buckets: [
            .claude: ["5h"], .codex: ["5h"], .gemini: ["5h"], .grok: ["week"], .grokBot: ["week"]
        ])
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

        // N09(a): includeResetCredits = true -> parallel overlap == 2, endpoint span strictly less than serial sum, badge present
        let probeTrue = EndpointOverlapProbe()
        let bothStarted = AsyncSignal()
        let resTrue = try await CodexProvider.fetch(
            account: account,
            includeResetCredits: true,
            usageCaller: { _, _ in
                let (_, legStart) = await probeTrue.enterUsage()
                await bothStarted.signal()
                await bothStarted.waitForAtLeast(2)
                try await Task.sleep(nanoseconds: 80_000_000)
                await probeTrue.exitUsage(since: legStart)
                return (200, usageBody)
            },
            resetCreditsCaller: { _, _ in
                let (_, legStart) = await probeTrue.enterReset()
                await bothStarted.signal()
                await bothStarted.waitForAtLeast(2)
                try await Task.sleep(nanoseconds: 80_000_000)
                await probeTrue.exitReset(since: legStart)
                return (200, creditsBody)
            }
        )
        let peakTrue = await probeTrue.peak
        let resetCallsTrue = await probeTrue.resetCalls
        let (endpointSpan, serialSum) = await probeTrue.endpointWindowSpan()
        try expect(peakTrue == 2, "N09 expected peak overlap == 2 for parallel Codex endpoints, got \(peakTrue)")
        try expect(serialSum > 0 && endpointSpan < serialSum * 0.85,
                   "N09 parallel Codex endpoints did not overlap (span=\(String(format: "%.3f", endpointSpan))s, serialSum=\(String(format: "%.3f", serialSum))s)")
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
                let (callNum, _) = await probe401.enterUsage()
                if callNum == 1 { return (401, Data()) }
                if tok != refreshedJWT { throw Failure(message: "retry must use refreshed token") }
                return (200, usageBody)
            },
            resetCreditsCaller: { tok, _ in
                let (callNum, _) = await probe401.enterReset()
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

        // N10b: Immediate 401 on usage must NOT wait for a slow (400ms) obsolete reset-credits request
        actor StaleBadgeProbe {
            var staleFinished = false
            var staleFinishedWhenRenewStarted = true
            var usage401At: Date?
            var renewStartedAt: Date?
            var staleFinishedAt: Date?
            var usageAttempt = 0
            var resetAttempt = 0
            func nextUsage() -> Int { usageAttempt += 1; return usageAttempt }
            func nextReset() -> Int { resetAttempt += 1; return resetAttempt }
            func markUsage401() { usage401At = Date() }
            func markStaleFinished() {
                staleFinished = true
                staleFinishedAt = Date()
            }
            func markRenewStart() {
                staleFinishedWhenRenewStarted = staleFinished
                renewStartedAt = Date()
            }
        }
        // Reset seed file back to initial validJWT so pre-flight expiry check doesn't renew early
        try JSONSerialization.data(withJSONObject: seedAuth).write(to: authURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authURL.path)
        let slowProbe = StaleBadgeProbe()
        let staleEntered = AsyncSignal()
        let res401Fast = try await CodexProvider.fetch(
            account: account,
            includeResetCredits: true,
            usageCaller: { tok, _ in
                let n = await slowProbe.nextUsage()
                if n == 1 {
                    await staleEntered.waitForAtLeast(1)
                    await slowProbe.markUsage401()
                    return (401, Data())
                }
                if tok != refreshedJWT { throw Failure(message: "N10b retry must use refreshedJWT") }
                return (200, usageBody)
            },
            resetCreditsCaller: { tok, _ in
                let n = await slowProbe.nextReset()
                if n == 1 {
                    await staleEntered.signal()
                    // Simulate non-cooperative or slow network response (ignores cancellation for 500ms)
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        DispatchQueue.global().asyncAfter(deadline: .now() + 0.50) {
                            cont.resume()
                        }
                    }
                    await slowProbe.markStaleFinished()
                    return (401, Data())
                }
                if tok != refreshedJWT { throw Failure(message: "N10b reset retry must use refreshedJWT") }
                return (200, creditsBody)
            },
            postToken: { _, _, _ in
                await slowProbe.markRenewStart()
                let resp: [String: Any] = [
                    "access_token": refreshedJWT,
                    "refresh_token": "rt_rotated_fast",
                    "expires_in": 7200
                ]
                return (200, try JSONSerialization.data(withJSONObject: resp))
            }
        )
        let staleDoneBeforeRenew = await slowProbe.staleFinishedWhenRenewStarted
        try expect(!staleDoneBeforeRenew,
                   "N10b 401 renewal waited for slow stale reset-credits request: staleDone=\(staleDoneBeforeRenew)")
        try expect(res401Fast.buckets.first?.usedPercent == 34 && res401Fast.planAccessory?.contains("3") == true,
                   "N10b fast 401 renewal must still return refreshed usage + reset badge")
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

        // N05b: In-place overwrite of an ALREADY-EXISTING Grok Bot .blob file (without .atomic) triggers 1 reload
        let existingBlobURL = grokPersistence.appendingPathComponent(
            GrokBotProvider.encodePersistenceKey("sand.client.slice.account.grok%7Cuser1.weekly-usage.cache") + ".blob"
        )
        let inPlaceGrokJSON = """
        {"schemaVersion":2,"value":{"kind":"present","reading":{"usage":{"percentUsed":81,"nextResetMs":1893456000000,"grokPlanLabel":"SuperGrok"},"readAtMs":300}}}
        """
        let grokBeforeInPlace = await grokDone.currentCount()
        let grokHandle = try FileHandle(forWritingTo: existingBlobURL)
        try grokHandle.truncate(atOffset: 0)
        try grokHandle.write(contentsOf: Data(inPlaceGrokJSON.utf8))
        try grokHandle.close()
        await grokDone.waitForAtLeast(grokBeforeInPlace + 1)
        try await Task.sleep(nanoseconds: 200_000_000)
        let (grokCountsAfterInPlace, _) = await grokFetchCounter.snapshot()
        try expect(grokCountsAfterInPlace[.grokBot] == 2 && grokStore.usage(slotID: "grokBot")?.buckets.first?.usedPercent == 81,
                   "N05b in-place overwrite of existing Grok Bot blob must reload 81%, got counts=\(grokCountsAfterInPlace) usage=\(String(describing: grokStore.usage(slotID: "grokBot")))")

        // N05c: 24 unrelated Grok Bot settings .blob files must NOT consume 24 extra FDs or wake on in-place/atomic edits
        var unrelatedURLs: [URL] = []
        for idx in 0..<24 {
            let uKey = "sand.client.slice.ui.unrelated-setting-\(idx)"
            let uURL = grokPersistence.appendingPathComponent(GrokBotProvider.encodePersistenceKey(uKey) + ".blob")
            try Data(#"{"schemaVersion":2,"value":"v\#(idx)"}"#.utf8).write(to: uURL, options: .atomic)
            unrelatedURLs.append(uURL)
        }
        grokWatcher.reconcile()
        try await Task.sleep(nanoseconds: 240_000_000)
        // Only 1 directory FD + 1 weekly-usage.cache FD should be open (never 25+ FDs for unrelated blobs)
        try expect(grokWatcher.totalWatchedFDCountForTest == 2,
                   "N05c 24 unrelated .blob files must not be watched individually (expected 2 FDs, got \(grokWatcher.totalWatchedFDCountForTest))")
        let (grokCountsBeforeUnrelatedEdit, _) = await grokFetchCounter.snapshot()
        let uHandle = try FileHandle(forWritingTo: unrelatedURLs[0])
        try uHandle.truncate(atOffset: 0)
        try uHandle.write(contentsOf: Data(#"{"schemaVersion":2,"value":"in-place-edited"}"#.utf8))
        try uHandle.close()
        try Data(#"{"schemaVersion":2,"value":"atomic-edited"}"#.utf8).write(to: unrelatedURLs[1], options: .atomic)
        try await Task.sleep(nanoseconds: 250_000_000)
        let (grokCountsAfterUnrelatedEdit, _) = await grokFetchCounter.snapshot()
        try expect(grokCountsAfterUnrelatedEdit == grokCountsBeforeUnrelatedEdit,
                   "N05c editing unrelated Grok Bot .blob files must trigger 0 reloads, got \(grokCountsAfterUnrelatedEdit)")

        grokWatcher.stop()
        try expect(grokWatcher.totalWatchedFDCountForTest == 0, "N05 grokWatcher.stop() must close watched FDs")

        // N05d: Symlinks pointing to fixture $HOME (or its ancestors) must be rejected by both isSafeWatchPath and FD open check
        let symFixtureHome = tmpRoot.appendingPathComponent("symlink-fixture-home", isDirectory: true)
        try fm.createDirectory(at: symFixtureHome, withIntermediateDirectories: true)
        let externalLinkToHome = tmpRoot.appendingPathComponent("alias-to-fixture-home")
        try fm.createSymbolicLink(at: externalLinkToHome, withDestinationURL: symFixtureHome)
        let dotCodexLinkToHome = symFixtureHome.appendingPathComponent(".codex-self")
        try fm.createSymbolicLink(at: dotCodexLinkToHome, withDestinationURL: symFixtureHome)
        let dotCodexLinkToParent = symFixtureHome.appendingPathComponent(".codex-parent")
        try fm.createSymbolicLink(at: dotCodexLinkToParent, withDestinationURL: tmpRoot)

        try expect(!DirectoryWatcher.isSafeWatchPath(symFixtureHome.path, homeDirectory: symFixtureHome.path),
                   "N05d direct fixture home must be rejected")
        try expect(!DirectoryWatcher.isSafeWatchPath(externalLinkToHome.path, homeDirectory: symFixtureHome.path),
                   "N05d symlink to fixture home must be rejected by isSafeWatchPath")
        try expect(!DirectoryWatcher.isSafeWatchPath(dotCodexLinkToHome.path, homeDirectory: symFixtureHome.path),
                   "N05d .codex-* symlink pointing to fixture home must be rejected")
        try expect(!DirectoryWatcher.isSafeWatchPath(dotCodexLinkToParent.path, homeDirectory: symFixtureHome.path),
                   "N05d .codex-* symlink pointing to ancestor of fixture home must be rejected")

        let symCodexWatcher = CodexStoreWatcher(
            homeDirectory: symFixtureHome.path,
            initialHomes: [externalLinkToHome.path, dotCodexLinkToHome.path, dotCodexLinkToParent.path],
            debounceSeconds: 0.1,
            onAuthChange: {}
        )
        symCodexWatcher.start()
        try expect(symCodexWatcher.watchedPathCountForTest == 0,
                   "N05d CodexStoreWatcher must mount 0 watches for symlinks to $HOME or ancestors, got \(symCodexWatcher.watchedPathsForTest)")
        symCodexWatcher.stop()

        // N05e: Opened file FD validation must fail-closed when F_GETPATH is unavailable OR when symlinked file's physical parent is $HOME / ancestor
        do {
            let safeCodexSubdir = symFixtureHome.appendingPathComponent(".codex-fileguard", isDirectory: true)
            try fm.createDirectory(at: safeCodexSubdir, withIntermediateDirectories: true)
            let realSafeFile = safeCodexSubdir.appendingPathComponent("real-auth.json")
            try Data("{}".utf8).write(to: realSafeFile)

            let safeFD = Darwin.open(realSafeFile.path, O_EVTONLY)
            try expect(safeFD >= 0, "N05e failed to open safe test file")
            defer { Darwin.close(safeFD) }
            var safeSt = stat()
            try expect(Darwin.fstat(safeFD, &safeSt) == 0, "N05e fstat failed")
            try expect(DirectoryWatcher.isSafeOpenedFile(fd: safeFD, stat: safeSt, homeDirectory: symFixtureHome.path),
                       "N05e legitimate .codex-fileguard/real-auth.json should pass isSafeOpenedFile")
            try expect(!DirectoryWatcher.isSafeOpenedFile(fd: safeFD, stat: safeSt, homeDirectory: symFixtureHome.path, kernelPathResolver: { _ in nil }),
                       "N05e isSafeOpenedFile must fail-closed when F_GETPATH returns nil")

            let safeDirFD = Darwin.open(safeCodexSubdir.path, O_EVTONLY)
            try expect(safeDirFD >= 0, "N05e failed to open safe test dir")
            defer { Darwin.close(safeDirFD) }
            var safeDirSt = stat()
            try expect(Darwin.fstat(safeDirFD, &safeDirSt) == 0, "N05e dir fstat failed")
            try expect(!DirectoryWatcher.isSafeOpenedDirectory(fd: safeDirFD, stat: safeDirSt, homeDirectory: symFixtureHome.path, kernelPathResolver: { _ in nil }),
                       "N05e isSafeOpenedDirectory must also fail-closed when F_GETPATH returns nil")

            let homeRootLeakFile = symFixtureHome.appendingPathComponent("home-root-secret.json")
            let parentRootLeakFile = tmpRoot.appendingPathComponent("parent-root-secret.json")
            try Data("{}".utf8).write(to: homeRootLeakFile)
            try Data("{}".utf8).write(to: parentRootLeakFile)

            let linkAuthInSafeDir = safeCodexSubdir.appendingPathComponent("auth.json")
            try fm.createSymbolicLink(at: linkAuthInSafeDir, withDestinationURL: homeRootLeakFile)

            let leakHomeFD = Darwin.open(linkAuthInSafeDir.path, O_EVTONLY)
            try expect(leakHomeFD >= 0, "N05e failed to open symlink to home file")
            var leakHomeSt = stat()
            _ = Darwin.fstat(leakHomeFD, &leakHomeSt)
            let allowedHomeFile = DirectoryWatcher.isSafeOpenedFile(fd: leakHomeFD, stat: leakHomeSt, homeDirectory: symFixtureHome.path)
            Darwin.close(leakHomeFD)
            try expect(!allowedHomeFile, "N05e file FD whose physical parent is fixture $HOME must be rejected")

            let fileGuardWatcher = CodexStoreWatcher(
                homeDirectory: symFixtureHome.path,
                debounceSeconds: 0.1,
                onAuthChange: {}
            )
            fileGuardWatcher.start()
            try expect(fileGuardWatcher.watchedPathsForTest == [safeCodexSubdir.standardizedFileURL.path],
                       "N05e safe .codex-fileguard directory itself should be watched")
            try expect(fileGuardWatcher.watchedFilePathsForTest.isEmpty,
                       "N05e symlinked auth.json pointing into $HOME root must mount 0 file watches, got \(fileGuardWatcher.watchedFilePathsForTest)")
            fileGuardWatcher.stop()

            try fm.removeItem(at: linkAuthInSafeDir)
            try fm.createSymbolicLink(at: linkAuthInSafeDir, withDestinationURL: parentRootLeakFile)
            let parentGuardWatcher = CodexStoreWatcher(
                homeDirectory: symFixtureHome.path,
                debounceSeconds: 0.1,
                onAuthChange: {}
            )
            parentGuardWatcher.start()
            try expect(parentGuardWatcher.watchedFilePathsForTest.isEmpty,
                       "N05e symlinked auth.json pointing into ancestor of $HOME must mount 0 file watches")
            parentGuardWatcher.stop()
        }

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

        // Step 2b: In-place overwrite of existing auth.json (no .atomic) switching to acct_inplace -> 1 callback
        let jwtInPlace = try makeCodexJWT(expOffset: 10800, accountId: "acct_inplace")
        let inPlaceRoot: [String: Any] = [
            "last_refresh": "2026-12-06T02:00:00Z",
            "tokens": [
                "access_token": jwtInPlace,
                "refresh_token": "rt_inplace",
                "account_id": "acct_inplace"
            ]
        ]
        let inPlaceData = try JSONSerialization.data(withJSONObject: inPlaceRoot)
        let codexAuthURL = dotCodex.appendingPathComponent("auth.json")
        let eventsBeforeInPlace = await codexEvents.currentCount()
        let authHandle = try FileHandle(forWritingTo: codexAuthURL)
        try authHandle.truncate(atOffset: 0)
        try authHandle.write(contentsOf: inPlaceData)
        try authHandle.close()
        await codexEvents.waitForAtLeast(eventsBeforeInPlace + 1)
        try await Task.sleep(nanoseconds: 200_000_000)
        try expect(codexStore.usage(slotID: "codex:acct_inplace")?.buckets.first?.usedPercent == 27,
                   "N06b in-place overwrite of existing Codex auth.json must switch to acct_inplace")

        // Step 2c: Self-persisted renewal via CodexProvider.refreshAndPersist must NOT re-trigger watcher
        let jwtSelfRenew = try makeCodexJWT(expOffset: 14400, accountId: "acct_inplace")
        let eventsBeforeSelfRenew = await codexEvents.currentCount()
        let currentLoaded = try CodexProvider.loadAuth(path: codexAuthURL.path)
        _ = try await CodexProvider.refreshAndPersist(
            currentLoaded,
            path: codexAuthURL.path,
            postToken: { _, _, _ in
                let resp: [String: Any] = [
                    "access_token": jwtSelfRenew,
                    "refresh_token": "rt_self_renew",
                    "expires_in": 7200
                ]
                return (200, try JSONSerialization.data(withJSONObject: resp))
            }
        )
        try await Task.sleep(nanoseconds: 260_000_000)
        let eventsAfterSelfRenew = await codexEvents.currentCount()
        try expect(eventsAfterSelfRenew == eventsBeforeSelfRenew,
                   "N06c self-persisted Codex renewal must trigger 0 watcher callbacks, got \(eventsAfterSelfRenew - eventsBeforeSelfRenew)")

        // Step 2d: External atomic account switch right before an in-flight refresh(.codex) finishes must NOT be swallowed
        let fetchEntered = AsyncSignal()
        let releaseFetch = AsyncSignal()
        actor RaceGate {
            var armed = true
            func consumeArm() -> Bool {
                if armed { armed = false; return true }
                return false
            }
        }
        let raceGate = RaceGate()
        var raceDeps = UsageStoreDependencies.offline
        raceDeps.codexDiscovery = { CodexProvider.discover(homeDirectory: fakeHomePath) }
        raceDeps.codexFetch = { acct, _ in
            if await raceGate.consumeArm() {
                await fetchEntered.signal()
                await releaseFetch.waitForAtLeast(1)
            }
            return ProviderUsage(
                provider: .codex, accountKey: acct.accountId, accountLabel: acct.homeLabel,
                buckets: [UsageBucket(key: "5h", label: "win.5h", usedPercent: 42, resetsAt: nil)],
                plan: "Plus", error: nil, updatedAt: Date()
            )
        }
        let raceStore = UsageStore(skipInitialRefresh: true, dependencies: raceDeps)
        let raceEvents = AsyncSignal()
        codexWatcher.stop()
        let raceWatcher = CodexStoreWatcher(
            homeDirectory: fakeHome.path,
            debounceSeconds: 0.15,
            onAuthChange: {
                Task { @MainActor in
                    await raceStore.refresh(.codex)
                    await raceEvents.signal()
                }
            }
        )
        raceWatcher.start()
        raceStore.attachCodexWatcherForTest(raceWatcher)
        defer {
            raceStore.attachCodexWatcherForTest(nil)
            raceWatcher.stop()
        }

        let inFlightRefresh = Task { @MainActor in
            await raceStore.refresh(.codex)
        }
        await fetchEntered.waitForAtLeast(1)
        // External atomic switch to acct_race_z occurs right before refresh(.codex) completes!
        let jwtRaceZ = try makeCodexJWT(expOffset: 10800, accountId: "acct_race_z")
        let raceZRoot: [String: Any] = [
            "last_refresh": "2026-12-06T03:00:00Z",
            "tokens": [
                "access_token": jwtRaceZ,
                "refresh_token": "rt_race_z",
                "account_id": "acct_race_z"
            ]
        ]
        try JSONSerialization.data(withJSONObject: raceZRoot).write(to: codexAuthURL, options: .atomic)
        await releaseFetch.signal()
        await inFlightRefresh.value
        await raceEvents.waitForAtLeast(1)
        try expect(raceStore.usage(slotID: "codex:acct_race_z")?.buckets.first?.usedPercent == 42,
                   "N06d external account switch right before refresh end must not be swallowed, slots=\(raceStore.results.keys.sorted())")

        // Step 2e: Moving/removing .codex away -> watch count 0; recreating + syncKnownHomes -> watch count 1 & notifies on later update
        let beforeRemoveDotCodex = await raceEvents.currentCount()
        try fm.removeItem(at: dotCodex)
        await raceEvents.waitForAtLeast(beforeRemoveDotCodex + 1)
        try expect(raceWatcher.watchedPathCountForTest == 0,
                   "N06e watch count after removing .codex must be 0, got \(raceWatcher.watchedPathCountForTest)")
        try fm.createDirectory(at: dotCodex, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: raceZRoot).write(to: codexAuthURL, options: .atomic)
        raceWatcher.syncKnownHomes([dotCodex.path])
        try expect(raceWatcher.watchedPathCountForTest == 1,
                   "N06e watch count after recreating .codex + syncKnownHomes must be 1, got \(raceWatcher.watchedPathCountForTest)")

        let beforeRecreatedUpdate = await raceEvents.currentCount()
        let jwtRecreated2 = try makeCodexJWT(expOffset: 12000, accountId: "acct_recreated_2")
        let recreated2Root: [String: Any] = [
            "last_refresh": "2026-12-06T04:00:00Z",
            "tokens": [
                "access_token": jwtRecreated2,
                "refresh_token": "rt_recreated_2",
                "account_id": "acct_recreated_2"
            ]
        ]
        try JSONSerialization.data(withJSONObject: recreated2Root).write(to: codexAuthURL, options: .atomic)
        await raceEvents.waitForAtLeast(beforeRecreatedUpdate + 1)
        try expect(raceStore.usage(slotID: "codex:acct_recreated_2")?.buckets.first?.usedPercent == 42,
                   "N06e recreated .codex must deliver callback on subsequent auth.json update")

        // Step 2f: Switching auth.json from Account A -> Account B while A's OAuth renewal is in flight
        // must NOT write A's renewed tokens over B's auth.json and must NOT suppress B's watcher callback!
        let jwtAcctAExpired = try makeCodexJWT(expOffset: -60, accountId: "acct_renew_A")
        let jwtAcctARenewed = try makeCodexJWT(expOffset: 14400, accountId: "acct_renew_A")
        let jwtAcctBFresh = try makeCodexJWT(expOffset: 10800, accountId: "acct_switch_B")
        let seedAcctARoot: [String: Any] = [
            "last_refresh": "2026-12-06T05:00:00Z",
            "tokens": [
                "access_token": jwtAcctAExpired,
                "refresh_token": "rt_acct_A_old",
                "account_id": "acct_renew_A"
            ]
        ]
        let beforeSeedAcctA = await raceEvents.currentCount()
        try JSONSerialization.data(withJSONObject: seedAcctARoot).write(to: codexAuthURL, options: .atomic)
        await raceEvents.waitForAtLeast(beforeSeedAcctA + 1)
        try await Task.sleep(nanoseconds: 200_000_000)

        let eventsBeforeMidRenewSwitch = await raceEvents.currentCount()
        let loadedAcctA = try CodexProvider.loadAuth(path: codexAuthURL.path)
        _ = try await CodexProvider.refreshAndPersist(
            loadedAcctA,
            path: codexAuthURL.path,
            postToken: { _, _, _ in
                // External user switches auth.json to Account B while A's token renewal HTTP call is in flight!
                let switchToBRoot: [String: Any] = [
                    "last_refresh": "2026-12-06T05:01:00Z",
                    "tokens": [
                        "access_token": jwtAcctBFresh,
                        "refresh_token": "rt_switch_B",
                        "account_id": "acct_switch_B"
                    ]
                ]
                try JSONSerialization.data(withJSONObject: switchToBRoot).write(to: codexAuthURL, options: .atomic)
                let renewAResp: [String: Any] = [
                    "access_token": jwtAcctARenewed,
                    "refresh_token": "rt_acct_A_new",
                    "expires_in": 7200
                ]
                return (200, try JSONSerialization.data(withJSONObject: renewAResp))
            }
        )
        await raceEvents.waitForAtLeast(eventsBeforeMidRenewSwitch + 1)
        try await Task.sleep(nanoseconds: 200_000_000)

        let postSwitchDisk = try CodexProvider.loadAuth(path: codexAuthURL.path)
        try expect(postSwitchDisk.tokens["account_id"] as? String == "acct_switch_B"
                   && postSwitchDisk.tokens["access_token"] as? String == jwtAcctBFresh
                   && postSwitchDisk.tokens["refresh_token"] as? String == "rt_switch_B",
                   "N06f mid-renewal A->B switch corrupted auth.json on disk: \(postSwitchDisk.tokens)")
        let eventsAfterMidRenewSwitch = await raceEvents.currentCount()
        try expect(eventsAfterMidRenewSwitch == eventsBeforeMidRenewSwitch + 1,
                   "N06f mid-renewal A->B switch must fire 1 watcher callback for B, got \(eventsAfterMidRenewSwitch - eventsBeforeMidRenewSwitch)")
        try expect(raceStore.usage(slotID: "codex:acct_switch_B")?.buckets.first?.usedPercent == 42,
                   "N06f UsageStore must reflect switched Account B after mid-renewal switch")

        // Step 2g: Same-account external credential version rotation while our renewal is in flight
        // must NOT overwrite the fresher external credentials on disk
        let jwtBDesktopRotated = try makeCodexJWT(expOffset: 18000, accountId: "acct_switch_B")
        let jwtBOurStaleRenewal = try makeCodexJWT(expOffset: 14400, accountId: "acct_switch_B")
        let loadedAcctB = try CodexProvider.loadAuth(path: codexAuthURL.path)
        let (returnedBTok, _) = try await CodexProvider.refreshAndPersist(
            loadedAcctB,
            path: codexAuthURL.path,
            postToken: { _, _, _ in
                let externalRotateRoot: [String: Any] = [
                    "last_refresh": "2026-12-06T05:02:00Z",
                    "tokens": [
                        "access_token": jwtBDesktopRotated,
                        "refresh_token": "rt_B_desktop_newer",
                        "account_id": "acct_switch_B"
                    ]
                ]
                try JSONSerialization.data(withJSONObject: externalRotateRoot).write(to: codexAuthURL, options: .atomic)
                let ourResp: [String: Any] = [
                    "access_token": jwtBOurStaleRenewal,
                    "refresh_token": "rt_B_our_stale",
                    "expires_in": 7200
                ]
                return (200, try JSONSerialization.data(withJSONObject: ourResp))
            }
        )
        let postRotateDisk = try CodexProvider.loadAuth(path: codexAuthURL.path)
        try expect(postRotateDisk.tokens["access_token"] as? String == jwtBDesktopRotated
                   && postRotateDisk.tokens["refresh_token"] as? String == "rt_B_desktop_newer"
                   && returnedBTok == jwtBDesktopRotated,
                   "N06g same-account external credential rotation must not be overwritten: \(postRotateDisk.tokens)")
        raceWatcher.stop()

        // Step 2h: Codex account identity conflicts, anonymous tokens, and signed-out absent auth.json before renewal
        do {
            let tokClaimA = try makeCodexJWT(expOffset: 3600, accountId: "acct_claim_A")
            let tokClaimB = try makeCodexJWT(expOffset: 3600, accountId: "acct_claim_B")
            let credA: [String: Any] = ["account_id": "acct_same", "access_token": tokClaimA, "refresh_token": "rt_a"]
            let credB: [String: Any] = ["account_id": "acct_same", "access_token": tokClaimB, "refresh_token": "rt_b"]
            let anonCred: [String: Any] = ["access_token": "opaque_without_claims", "refresh_token": "rt_anon"]

            try expect(CodexProvider.isSameAccount(credA, credA),
                       "N06h identical Codex credentials must match")
            try expect(!CodexProvider.isSameAccount(credA, credB),
                       "N06h conflicting access_token chatgpt_account_id must return false even when account_id matches")
            try expect(!CodexProvider.isSameAccount(anonCred, anonCred),
                       "N06h credentials with zero verifiable account claims must return false")

            // Conflicting access_token claim on disk before renewal -> 0 mock renewal calls
            let expiredClaimA = try makeCodexJWT(expOffset: -60, accountId: "acct_claim_A")
            let conflictSeed: [String: Any] = [
                "tokens": ["account_id": "acct_claim_A", "access_token": expiredClaimA, "refresh_token": "rt_old"]
            ]
            try JSONSerialization.data(withJSONObject: conflictSeed).write(to: codexAuthURL, options: .atomic)
            let staleMem = try CodexProvider.loadAuth(path: codexAuthURL.path)

            // Overwrite disk with same explicit account_id but conflicting access_token claim
            let diskConflict: [String: Any] = [
                "tokens": ["account_id": "acct_claim_A", "access_token": tokClaimB, "refresh_token": "rt_conflict"]
            ]
            try JSONSerialization.data(withJSONObject: diskConflict).write(to: codexAuthURL, options: .atomic)
            let conflictRenewCalls = EndpointOverlapProbe()
            var rejectedConflict = false
            do {
                _ = try await CodexProvider.refreshAndPersist(
                    staleMem,
                    path: codexAuthURL.path,
                    postToken: { _, _, _ in
                        _ = await conflictRenewCalls.recordRefresh()
                        return (200, Data())
                    }
                )
            } catch ProviderError.tokenExpired {
                rejectedConflict = true
            }
            let cCalls = await conflictRenewCalls.refreshCalls
            try expect(rejectedConflict && cCalls == 0,
                       "N06h conflicting access_token claim must block renewal with 0 HTTP calls, got calls=\(cCalls)")

            // Removing auth.json before renewal (signed-out) -> throws noCredentials with 0 mock renewal calls
            try fm.removeItem(at: codexAuthURL)
            let absentRenewCalls = EndpointOverlapProbe()
            var rejectedAbsent = false
            do {
                _ = try await CodexProvider.refreshAndPersist(
                    staleMem,
                    path: codexAuthURL.path,
                    postToken: { _, _, _ in
                        _ = await absentRenewCalls.recordRefresh()
                        return (200, Data())
                    }
                )
            } catch ProviderError.noCredentials {
                rejectedAbsent = true
            }
            let aCalls = await absentRenewCalls.refreshCalls
            try expect(rejectedAbsent && aCalls == 0,
                       "N06h absent auth.json before renewal must throw noCredentials with 0 HTTP calls, got calls=\(aCalls)")
        }

        // Step 2i: Cross-process TOCTOU race AFTER version check & backup staging (right before RENAME_SWAP)
        do {
            let jwtPostOrig = try makeCodexJWT(expOffset: -60, accountId: "acct_cas")
            let jwtPostOurs = try makeCodexJWT(expOffset: 10800, accountId: "acct_cas")
            let jwtPostExtNewer = try makeCodexJWT(expOffset: 18000, accountId: "acct_cas")
            let seedCAS: [String: Any] = [
                "tokens": [
                    "account_id": "acct_cas",
                    "access_token": jwtPostOrig,
                    "refresh_token": "rt_cas_orig"
                ]
            ]
            try JSONSerialization.data(withJSONObject: seedCAS).write(to: codexAuthURL, options: .atomic)
            let loadedCAS = try CodexProvider.loadAuth(path: codexAuthURL.path)

            // 1) External credential rotation right before RENAME_SWAP must NOT be overwritten
            let (casTok, _) = try await CodexProvider.refreshAndPersist(
                loadedCAS,
                path: codexAuthURL.path,
                postToken: { _, _, _ in
                    let resp: [String: Any] = [
                        "access_token": jwtPostOurs,
                        "refresh_token": "rt_cas_ours",
                        "expires_in": 7200
                    ]
                    return (200, try JSONSerialization.data(withJSONObject: resp))
                },
                beforeWriteSwapForTest: { attempt in
                    if attempt == 0 {
                        let extRotated: [String: Any] = [
                            "tokens": [
                                "account_id": "acct_cas",
                                "access_token": jwtPostExtNewer,
                                "refresh_token": "rt_cas_ext_newer"
                            ]
                        ]
                        try JSONSerialization.data(withJSONObject: extRotated).write(to: codexAuthURL, options: .atomic)
                    }
                }
            )
            let afterCASDisk = try CodexProvider.loadAuth(path: codexAuthURL.path)
            try expect(afterCASDisk.tokens["access_token"] as? String == jwtPostExtNewer
                       && afterCASDisk.tokens["refresh_token"] as? String == "rt_cas_ext_newer"
                       && casTok == jwtPostExtNewer,
                       "N06i external rotation after version check must win and not be overwritten: \(afterCASDisk.tokens)")

            // 2) External non-credential root edit right before RENAME_SWAP retries once and preserves both!
            try JSONSerialization.data(withJSONObject: seedCAS).write(to: codexAuthURL, options: .atomic)
            let loadedCASMerge = try CodexProvider.loadAuth(path: codexAuthURL.path)
            let (mergedTok, _) = try await CodexProvider.refreshAndPersist(
                loadedCASMerge,
                path: codexAuthURL.path,
                postToken: { _, _, _ in
                    let resp: [String: Any] = [
                        "access_token": jwtPostOurs,
                        "refresh_token": "rt_cas_merged",
                        "expires_in": 7200
                    ]
                    return (200, try JSONSerialization.data(withJSONObject: resp))
                },
                beforeWriteSwapForTest: { attempt in
                    if attempt == 0,
                       let raw = fm.contents(atPath: codexAuthURL.path),
                       var rootObj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] {
                        rootObj["external_meta"] = "kept_across_cas"
                        try JSONSerialization.data(withJSONObject: rootObj).write(to: codexAuthURL, options: .atomic)
                    }
                }
            )
            let mergedDiskData = try Data(contentsOf: codexAuthURL)
            let mergedDiskRoot = try JSONSerialization.jsonObject(with: mergedDiskData) as? [String: Any]
            let mergedDiskTokens = mergedDiskRoot?["tokens"] as? [String: Any]
            try expect(mergedTok == jwtPostOurs
                       && mergedDiskTokens?["access_token"] as? String == jwtPostOurs
                       && mergedDiskRoot?["external_meta"] as? String == "kept_across_cas",
                       "N06i non-credential root edit during writeback should retry CAS and preserve both")

            // 3) External unlink right before RENAME_SWAP must NOT resurrect the deleted file
            try JSONSerialization.data(withJSONObject: seedCAS).write(to: codexAuthURL, options: .atomic)
            let loadedCASUnlink = try CodexProvider.loadAuth(path: codexAuthURL.path)
            _ = try await CodexProvider.refreshAndPersist(
                loadedCASUnlink,
                path: codexAuthURL.path,
                postToken: { _, _, _ in
                    let resp: [String: Any] = [
                        "access_token": jwtPostOurs,
                        "refresh_token": "rt_cas_unlinked",
                        "expires_in": 7200
                    ]
                    return (200, try JSONSerialization.data(withJSONObject: resp))
                },
                beforeWriteSwapForTest: { attempt in
                    if attempt == 0 {
                        try? fm.removeItem(at: codexAuthURL)
                    }
                }
            )
            try expect(!fm.fileExists(atPath: codexAuthURL.path),
                       "N06i external logout (unlink) right before swap must not resurrect auth.json")
            let codexDirEntries = (try? fm.contentsOfDirectory(atPath: dotCodex.path)) ?? []
            try expect(!codexDirEntries.contains(where: { $0.contains(AtomicSecureFile.tempMarker) }),
                       "N06i aborted CAS swaps must leave zero .umtmp. files: \(codexDirEntries)")
        }

        // Step 3: stop() releases all FDs cleanly
        try expect(codexWatcher.watchedPathCountForTest == 0 && raceWatcher.watchedPathCountForTest == 0,
                   "N06 stop() must clear all watched paths")
        let afterFDs = (try? fm.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
        if baselineFDs > 0 && afterFDs > 0 {
            try expect(afterFDs <= baselineFDs + 1,
                       "N06 FD leak after CodexStoreWatcher.stop(): baseline=\(baselineFDs), after=\(afterFDs)")
        }
    }
}
