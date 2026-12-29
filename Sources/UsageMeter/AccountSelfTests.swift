import Foundation
import Darwin

/// No AppKit initialization, subprocess login, vendor requests, or real profile files.
enum AccountSelfTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private static func check(_ condition: Bool, _ message: String) throws {
        guard condition else { throw ParserSelfTests.Failure(message: message) }
    }

    private static func bucket(_ key: String, _ used: Double, _ after: TimeInterval) -> UsageBucket {
        UsageBucket(key: key, label: key, usedPercent: used, resetsAt: now.addingTimeInterval(after))
    }

    private static func profile(_ name: String, active: Bool = false) -> GeminiAccount {
        GeminiAccount(accountKey: name, email: name + "@example.invalid", profileName: name,
                      displayLabel: name, aiswProfileName: name, source: .aiswFile,
                      secretPath: "/fixture/\(name)", isActive: active, isLiveActive: false, secretModified: now)
    }

    private static func quota(_ name: String, _ reset: TimeInterval, _ used: Double = 65) -> ProviderUsage {
        var value = GeminiProvider.placeholder(profile(name))
        value.updatedAt = now
        value.buckets = [bucket("gemini.5h", 10, 1_000), bucket("gemini.week", used, reset)]
        return value
    }

    @MainActor
    static func run() async throws -> [String] {
        let prefs = Prefs.shared
        let saved = prefs.snapshotForTest()
        defer { prefs.restoreForTest(saved) }
        try ordering()
        try eligibility()
        try sourceIsolation()
        try codexSeats()
        try protections()
        try fileRollback()
        try await switchTests()
        return [
            "✓ Gemini weekly reset descending with active first, ties and unknown dates",
            "✓ Model availability, expired limits and backup recommendations",
            "✓ Source, profile and CLI cache isolation",
            "✓ Codex shared workspace seat validation",
            "✓ Instance lock, private network session and same-origin redirects",
            "✓ Concurrent credential replacement and failed rollback preservation",
            "✓ Manual CLI switch, mismatch, unconfirmed login, failed quota and recovery"
        ]
    }

    private static func ordering() throws {
        let legacyOrder = GeminiSortOrder.activeThenLowestUsage.rawValue
        try check(GeminiSortOrder.initial(saved: legacyOrder, selectedSinceUpdate: false) == .weeklyReset,
                  "old default did not move to weekly reset")
        try check(GeminiSortOrder.initial(saved: legacyOrder, selectedSinceUpdate: true) == .activeThenLowestUsage,
                  "user choice after upgrade was lost")
        let selected = quota("current", 10)
        var last = quota("soon", 150, 100)
        last.buckets += [bucket("partner.week", 1, 800_000), bucket("argon.week", 1, 900_000)]
        var next = quota("next", 3_600, 5)
        next.buckets[0] = bucket("gemini.5h", 98, 30)
        var unknown = quota("unknown", 7_000)
        unknown.buckets[1].resetsAt = nil
        var noWeekly = quota("missing", 0)
        noWeekly.buckets.removeLast()
        var later = quota("later2", 86_400)
        later.isLiveAccount = true
        var policy = GeminiQuotaPolicy(order: .weeklyReset, now: now, interval: .thirtyMin,
                                       selectedKey: "current", mismatch: true)
        let items = [last, quota("later10", 86_400), selected, unknown, next, noWeekly, later]
        let expected = ["current", "missing", "unknown", "later2", "later10", "next", "soon"]
        for list in [items, items.reversed().map { $0 }] {
            let ranked = policy.ordered(list) { _ in [] }
            try check(ranked.map(\.accountKey) == expected, "wrong reset order \(ranked.map(\.accountKey))")
        }
        try check(policy.suggestedSlot(in: items) == nil, "advice while active login differs")
        policy = GeminiQuotaPolicy(order: .weeklyReset, now: now, interval: .thirtyMin,
                                   selectedKey: nil, mismatch: false)
        try check(policy.ordered([last, next]) { $0.buckets }.last?.accountKey == "soon",
                  "soonest must remain last without an active profile")
    }

    private static func eligibility() throws {
        var a = quota("a", 200, 20)
        var b = quota("b", 600, 70)
        a.buckets += [bucket("partner.5h", 2, 100), bucket("partner.week", 99, 200), bucket("argon.week", 51, 400)]
        b.buckets += [bucket("partner.5h", 21, 100), bucket("partner.week", 30, 200), bucket("argon.week", 9, 200)]
        let current = quota("current", 100, 0)
        func policy(_ order: GeminiSortOrder) -> GeminiQuotaPolicy {
            .init(order: order, now: now, interval: .thirtyMin, selectedKey: "current", mismatch: false)
        }
        for (order, best) in [(GeminiSortOrder.geminiRemaining, a), (.partnerRemaining, b), (.argonRemaining, b)] {
            let ranked = policy(order).ordered([b, current, a]) { $0.buckets }
            try check(ranked[0] == current && ranked[1] == best, "model sort \(order)")
            try check(policy(order).suggestedSlot(in: ranked) == best.slotID, "model suggestion \(order)")
        }
        var capped = quota("capped", 30, 0)
        capped.buckets[0].usedPercent = 100
        var failed = quota("failed", 1_000, 0)
        failed.error = "offline"
        var stale = quota("old", 30, 0)
        stale.updatedAt = now.addingTimeInterval(-3_500)
        var partial = quota("partial", 20, 0)
        partial.buckets.removeFirst()
        var staleReset = quota("expired", 0, 0)
        staleReset.buckets[1].resetsAt = now
        var unselectable = quota("standalone", 500, 0)
        unselectable.aiswProfileName = nil
        let invalid = [capped, failed, stale, partial, staleReset, current, unselectable, quota("full", 600, 100)]
        try check(policy(.weeklyReset).suggestedSlot(in: invalid) == nil, "recommended ineligible profile")
        try check(policy(.weeklyReset).suggestedSlot(in: invalid + [b, a]) == a.slotID, "wrong Gemini recommendation")
        try weeklyRecommendation(policy(.weeklyReset))
    }

    private static func weeklyRecommendation(_ policy: GeminiQuotaPolicy) throws {
        func account(_ name: String, weekHours: Double, weekUsed: Double, shortUsed: Double = 0,
                     partnerWeekUsed: Double? = nil) -> ProviderUsage {
            var value = GeminiProvider.placeholder(profile(name))
            value.updatedAt = now
            value.buckets = [
                bucket("gemini.5h", shortUsed, 5 * 3_600),
                bucket("gemini.week", weekUsed, weekHours * 3_600),
            ]
            if let partnerWeekUsed {
                value.buckets.append(bucket("partner.week", partnerWeekUsed, 4 * 86_400))
            }
            return value
        }

        // 1) Multiple 0%-used backups: card order remains latest->soonest, ★ picks soonest (ignoring Claude 100% & missing-5h).
        var missing5h = account("missing5h", weekHours: 6 * 24 + 23, weekUsed: 0)
        missing5h.buckets.removeFirst()
        let fresh6d = account("fresh6d", weekHours: 6 * 24 + 6, weekUsed: 0, partnerWeekUsed: 20)
        let fresh5d = account("fresh5d", weekHours: 5 * 24 + 23, weekUsed: 0, partnerWeekUsed: 50)
        let fresh1d9h = account("fresh1d9h", weekHours: 33, weekUsed: 0, partnerWeekUsed: 36)
        let fresh1d5h = account("fresh1d5h", weekHours: 29, weekUsed: 0)
        let soon14h = account("soon14h", weekHours: 14.0 + 26.0 / 60.0, weekUsed: 0, partnerWeekUsed: 100)
        let ranked = policy.ordered([soon14h, fresh1d9h, fresh6d, missing5h, fresh1d5h, fresh5d]) { $0.buckets }
        try check(ranked.map(\.accountKey) == ["missing5h", "fresh6d", "fresh5d", "fresh1d9h", "fresh1d5h", "soon14h"],
                  "weekly reset order regressed: \(ranked.map(\.accountKey))")
        try check(policy.suggestedSlot(in: ranked) == soon14h.slotID,
                  "expected soonest unused backup to win ★")

        // 2) Critical (≥90%) rejection & counterexample: 94% tonight vs 0% in 48h -> 48h wins; only ≥90% -> nil.
        let nearEmptyTonight = account("tonight94", weekHours: 12, weekUsed: 94)
        let fresh48h = account("fresh48h", weekHours: 48, weekUsed: 0)
        let criticalWeek90 = account("week90", weekHours: 12, weekUsed: 90)
        let critical5h = account("short98", weekHours: 6 * 24 + 4, weekUsed: 25, shortUsed: 98)
        try check(policy.suggestedSlot(in: [nearEmptyTonight, fresh48h]) == fresh48h.slotID,
                  "94% tonight must lose to 0% in 48h")
        try check(policy.suggestedSlot(in: [nearEmptyTonight, criticalWeek90, critical5h]) == nil,
                  "critical ≥90% accounts must not be recommended")

        // 3) Urgency vs remaining crossover with 24h buffer.
        let tonight65Left = account("tonight35", weekHours: 12, weekUsed: 35)
        let tonight25Left = account("tonight75", weekHours: 12, weekUsed: 75)
        try check(policy.suggestedSlot(in: [fresh48h, tonight65Left]) == tonight65Left.slotID,
                  "65% left tonight should beat 100% left in 48h")
        try check(policy.suggestedSlot(in: [fresh48h, tonight25Left]) == fresh48h.slotID,
                  "25% left tonight should lose to 100% left in 48h")
        try check(policy.suggestedSlot(in: [fresh6d, tonight25Left]) == tonight25Left.slotID,
                  "25% left tonight should beat 100% left in 6d6h")

        // 4) Weekly-first 5h handling: ≤70% unpenalized, 70%..<90% throttled.
        let shortNormal = account("short40", weekHours: 18, weekUsed: 10, shortUsed: 40)
        let shortWarning = account("short85", weekHours: 18, weekUsed: 10, shortUsed: 85)
        try check(policy.suggestedSlot(in: [fresh1d9h, shortNormal]) == shortNormal.slotID,
                  "normal 5h (40%) must not penalize weekly recommendation")
        try check(policy.suggestedSlot(in: [fresh1d9h, shortWarning]) == fresh1d9h.slotID,
                  "warning 5h (85%) should throttle below fresh 1d9h backup")
    }

    private static func sourceIsolation() throws {
        let a = profile("same.name")
        var b = a
        b.accountKey = "same_name"
        var moved = a
        moved.secretPath += "/other"
        let keys = [a, b, moved].map { GeminiProvider.cacheKey($0, isolateCliSlot: true) }
        try check(Set(keys + [GeminiProvider.cacheKey(a, isolateCliSlot: false)]).count == 4,
                  "unsafe duplicate cache scope")
        let creds = GeminiProvider.Creds(accessToken: "sample", refreshToken: "one", expiry: now, email: a.email, isUnified: true)
        var changed = creds
        changed.refreshToken = "two"
        try check(!GeminiProvider.matchesSource(creds, changed), "old refresh cached")
        changed = creds
        changed.email = "other@example.invalid"
        try check(!GeminiProvider.matchesSource(creds, changed), "mixed identities")
        try check(GeminiProvider.matchesSource(creds, creds), "unified client unusable in isolated CLI")
    }

    private static func codexSeats() throws {
        let seat = CodexAccount(accountId: "workspace", seatIdentity: "person", userId: "person",
                                email: "person@example.invalid", homePath: "/fixture", homeLabel: "demo",
                                isDefault: false, lastRefresh: now)
        func claims(_ payload: [String: Any]) throws -> [String: Any] {
            let data = try JSONSerialization.data(withJSONObject: ["https://api.openai.com/auth": payload, "sub": payload["sub"] ?? "sample"])
            return ["account_id": "workspace", "id_token": "fixture.\(data.base64EncodedString()).test"]
        }
        let valid = try claims(["chatgpt_user_id": "person"])
        try check(CodexProvider.matchesAccountSeat(seat, tokens: valid), "valid seat rejected")
        try check(!CodexProvider.isSameAccount(valid, ["account_id": "workspace"]),
                  "workspace alone accepted when recovering a known seat")
        for data in [try claims([:]), try claims(["sub": "other"]), try claims(["chatgpt_user_id": "other"])] {
            try check(!CodexProvider.matchesAccountSeat(seat, tokens: data), "missing or conflicting seat accepted")
        }
    }

    private static func protections() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var lock = try UsageInstanceLock(directory: root)
        try check(lock != nil, "could not acquire instance lock")
        try check(try UsageInstanceLock(directory: root) == nil, "second instance acquired lock")
        lock = nil
        try check(try UsageInstanceLock(directory: root) != nil, "stale lock after exit")

        let config = Net.privateConfiguration()
        try check(config.httpCookieStorage == nil && config.urlCache == nil && !config.httpShouldSetCookies
                  && config.urlCredentialStorage == nil, "network credentials or cookies can persist")
        let source = URL(string: "https://example.invalid/test")!
        try check(Net.allowsRedirect(from: source, to: source.appendingPathComponent("again")), "same origin")
        for target in ["http://example.invalid/", "https://example.invalid:8080/", "https://other.invalid/"] {
            try check(!Net.allowsRedirect(from: source, to: URL(string: target)!), "cross-origin redirect")
        }
    }

    private static func fileRollback() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        for fail in [false, true] {
            let path = dir.appendingPathComponent(fail ? "failed" : "restored")
            try Data("initial".utf8).write(to: path)
            let snap = try AtomicSecureFile.readSnapshot(at: path.path)
            let external = dir.appendingPathComponent("concurrent")
            let fresh = Data("external".utf8)
            try fresh.write(to: external)
            var swaps = 0
            var tempPath = ""
            do {
                let result = try AtomicSecureFile.replacePrivateDataIfUnchanged(
                    Data("attempt".utf8), expecting: snap, to: path.path,
                    swap: { from, to in
                        swaps += 1
                        tempPath = from
                        if swaps == 1 {
                            guard Darwin.rename(external.path, to) == 0 else { return -1 }
                        } else if fail {
                            errno = EACCES
                            return -1
                        }
                        return Darwin.renamex_np(from, to, UInt32(RENAME_SWAP))
                    })
                try check(!result && !fail, "conflicting write committed")
            } catch let error as NSError where fail && error.code == Int(EACCES) {
                // The newest data must still exist even if rollback itself failed.
            }
            try check(swaps == 2, "unexpected swap count")
            let preserved = fail ? URL(fileURLWithPath: tempPath) : path
            try check(try Data(contentsOf: preserved) == fresh, "external edit was lost")
            try check(!fail || !tempPath.contains(AtomicSecureFile.tempMarker), "recovery path subject to cleanup")
        }
    }

    private final class FakeCLI: @unchecked Sendable {
        private let lock = NSLock()
        struct State {
            var selected = "a"
            var fetched: [String] = []
            var loginMismatch = false
            var skipSwitch = false
            var fail = false
            var time = now
            var invalidPolicy = false
        }
        private var state = State()
        func read() -> State { lock.withLock { state } }
        func update(_ body: (inout State) -> Void) { lock.withLock { body(&state) } }

        func dependencies() -> UsageStoreDependencies {
            var deps = UsageStoreDependencies.offline
            deps.now = { self.read().time }
            deps.geminiDiscovery = { keyring, isolated in
                if keyring || !isolated { self.update { $0.invalidPolicy = true } }
                let s = self.read()
                let accounts = ["a", "b"].map { profile($0, active: s.selected == $0) }
                return GeminiDiscovery(accounts: accounts, skipped: [], aiswActiveProfile: s.selected,
                                       liveEmail: s.loginMismatch ? "different@example.invalid" : nil,
                                       liveMismatch: s.loginMismatch)
            }
            deps.geminiSwitch = { name, isolated in
                self.update {
                    if !isolated { $0.invalidPolicy = true }
                    if !$0.skipSwitch { $0.selected = name }
                }
            }
            deps.geminiFetch = { account, keyring, isolated in
                self.update {
                    if keyring || !isolated { $0.invalidPolicy = true }
                    $0.fetched.append(account.accountKey)
                }
                let state = self.read()
                if state.fail { throw ProviderError.tokenExpired }
                var value = quota(account.accountKey, 7_200, account.accountKey == "a" ? 80 : 30)
                value.updatedAt = state.time
                return value
            }
            return deps
        }
    }

    @MainActor
    private static func switchTests() async throws {
        let prefs = Prefs.shared
        prefs.applyTestDisplay(enabledProviders: [.gemini], buckets: [.gemini: ["gemini.5h", "gemini.week"]],
                               geminiSortOrder: .weeklyReset, isolateGeminiCliSwitch: true)
        prefs.menuProvider = UsageStore.activeGeminiMenuID
        prefs.menuBucketKey = ""
        let cli = FakeCLI()
        let store = UsageStore(skipInitialRefresh: true, dependencies: cli.dependencies())
        await store.refresh(.gemini)
        try check(store.menuBarPercent == 80 && cli.read().fetched.count == 2, "initial discovery")
        cli.update { $0.fetched = [] }
        await store.switchGeminiProfile("b")
        try check(cli.read().fetched == ["b"] && store.menuBarPercent == 30, "switched without targeted refresh")
        try check(store.activeGeminiUsage()?.isLiveAccount == false, "unverified login shown as verified")
        prefs.menuProvider = "all"
        try check(store.menuBarPercent == 30, "backup was counted in menu maximum")
        prefs.menuProvider = UsageStore.activeGeminiMenuID
        cli.update { $0.skipSwitch = true; $0.fetched = [] }
        await store.switchGeminiProfile("a")
        try check(store.geminiSwitchError != nil && cli.read().fetched.isEmpty, "false success on wrong profile")
        cli.update { $0.skipSwitch = false; $0.loginMismatch = true }
        await store.switchGeminiProfile("a")
        try check(store.geminiSwitchError != nil && store.menuBarPercent == nil, "mismatched login accepted")
        prefs.menuProvider = "all"
        try check(store.menuBarPercent == nil, "mismatched account counted in menu maximum")
        prefs.menuProvider = UsageStore.activeGeminiMenuID
        cli.update { $0.loginMismatch = false; $0.fail = true; $0.time = now.addingTimeInterval(180) }
        await store.switchGeminiProfile("b")
        let stale = store.activeGeminiUsage()
        try check(store.menuBarPercent == nil, "expired account displayed as up to date")
        prefs.menuProvider = "all"
        try check(store.menuBarPercent == nil, "expired account counted in menu maximum")
        prefs.menuProvider = UsageStore.activeGeminiMenuID
        try check(stale?.needsLogin == true && stale?.buckets.count == 2, "expired login or retained quota")
        try check(stale?.updatedAt == now && stale?.lastAttemptAt == cli.read().time, "failure changed success time")
        cli.update { $0.fail = false }
        await store.refresh(.gemini)
        try check(store.activeGeminiUsage()?.needsLogin == false && store.activeGeminiUsage()?.error == nil,
                  "successful refresh did not clear warning")
        try check(!cli.read().invalidPolicy, "isolation preference ignored")
        store.geminiLoginPolicyChanged()
        try check(store.menuBarPercent == nil && store.geminiDiscovery.accounts.isEmpty, "previous login leaked")
        await store.awaitSettingsRefreshForTest(.gemini)
        try check(store.menuBarPercent == 30, "fresh profile not restored after policy update")
    }
}
