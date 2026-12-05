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
        return [
            "✓ Performance: pure preferences, empty/partial fallback and explicit schema migration",
            "✓ Performance: screen geometry, fixed attention budget and adaptive height",
            "✓ Performance: hidden render gate, coalescing, stable card/bar/layer identity and value updates",
            "✓ Performance: offline parallel fetches, bounded permits, Codex errors and disabled-generation rejection"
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
        deps.codexFetch = { account in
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
        failureDeps.codexFetch = { _ in throw URLError(.timedOut) }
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
}
