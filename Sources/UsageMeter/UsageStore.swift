import Foundation
import Combine
import AppKit

/// 抓單一 provider 的官方用量(供 store 與 CLI 共用)。
func fetchProvider(_ p: ProviderID) async throws -> ProviderUsage {
    switch p {
    case .claude: return try await ClaudeProvider.fetch()
    case .codex:  return try await CodexProvider.fetch()
    case .gemini: return try await GeminiProvider.fetch()
    case .grok:    return try await GrokProvider.fetch()
    case .grokBot: return try await GrokBotProvider.fetch()
    }
}

@MainActor
final class UsageStore: ObservableObject {
    /// 以 slotID 為鍵（單帳號是 provider rawValue；多帳號是 `codex:<id>` / `gemini:<email>`）。
    @Published var results: [String: ProviderUsage] = [:]
    @Published var isRefreshing = false
    @Published var lastRefresh: Date?
    @Published var lastSuccessfulRefresh: Date?
    @Published var codexDiscovery = CodexDiscovery(accounts: [], skipped: [])
    @Published var geminiDiscovery = GeminiDiscovery(accounts: [], skipped: [])
    @Published var switchingGeminiProfile: String? = nil
    @Published var geminiSwitchError: String? = nil
    @Published private(set) var aiswAvailable = false
    private var credentialPreparation: Task<Void, Never>?
    private var codexDiscoveryTask: Task<CodexDiscovery, Never>?
    private var lastCodexDiscovery: Date?
    private var lastAiswCheck: Date?
    private var lastOpenSync: Date?

    private var timer: Timer?
    private var aiswWatcher: AiswWatcher?
    private var wakeObserver: NSObjectProtocol?
    private var wakeTask: Task<Void, Never>?
    private var backoffUntil: [String: Date] = [:]
    private var backoffStep: [String: TimeInterval] = [:]
    private var inFlightProviders = Set<ProviderID>()
    private var pendingGeminiDiskSync = false
    private var cancellables = Set<AnyCancellable>()

    /// - Parameter skipInitialRefresh: self-test / 布局探測用,不連網。
    init(skipInitialRefresh: Bool = false) {
        for p in ProviderID.allCases { results[p.rawValue] = .empty(p) }
        if !skipInitialRefresh {
            credentialPreparation = Task.detached(priority: .utility) {
                AtomicSecureFile.convergeUserCredentialPermissions()
            }
            let watcher = AiswWatcher { [weak self] in
                Task { @MainActor in await self?.syncGeminiFromDisk() }
            }
            aiswWatcher = watcher
            Task { [weak self] in
                guard let self else { return }
                await self.credentialPreparation?.value
                await Task.detached(priority: .utility) { watcher.start() }.value
                await self.refreshAll()
            }

            // 電腦喚醒時去抖 3 秒再重抓（等網路與 agy/aisw 就緒；睡眠期間 token 可能過期）。
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleWakeRefresh()
                }
            }
        }
        // A fixture never schedules real background work.
        if !skipInitialRefresh {
            Prefs.shared.$pollInterval
                .sink { [weak self] iv in self?.reschedule(iv) }
                .store(in: &cancellables)
        }
    }

    deinit {
        timer?.invalidate()
        wakeTask?.cancel()
        credentialPreparation?.cancel()
        codexDiscoveryTask?.cancel()
        aiswWatcher?.stop()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }

    private func scheduleWakeRefresh() {
        wakeTask?.cancel()
        wakeTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 3_000_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.refreshAll()
        }
    }

    /// 測試用:寫入固定用量結果,不觸發網路。
    func replaceResultsForTest(_ map: [ProviderID: ProviderUsage]) {
        var next: [String: ProviderUsage] = [:]
        for (_, usage) in map { next[usage.slotID] = usage }
        commitResults(next)
        lastRefresh = Date()
        lastSuccessfulRefresh = Date()
        isRefreshing = false
    }

    func replaceResultsForTest(_ items: [ProviderUsage]) {
        var next: [String: ProviderUsage] = [:]
        for usage in items { next[usage.slotID] = usage }
        commitResults(next)
        lastRefresh = Date()
        lastSuccessfulRefresh = Date()
        isRefreshing = false
    }

    /// 資料過舊才重抓(用於打開選單時)。
    func refreshIfStale(_ minInterval: TimeInterval) async {
        if isRefreshing { return }
        let stale = lastRefresh.map { Date().timeIntervalSince($0) >= minInterval } ?? true
        if stale {
            await refreshAll()
            return
        }
        // Keep freshness independent of filesystem discovery cost.
        let now = Date()
        guard lastOpenSync.map({ now.timeIntervalSince($0) >= 30 }) ?? true else { return }
        lastOpenSync = now
        await updateAiswAvailability(force: false)
        if Prefs.shared.isProviderEnabled(.gemini) { await syncGeminiFromDisk() }
        if Prefs.shared.isProviderEnabled(.codex) {
            let previous = codexDiscovery
            let discovery = await discoverCodex(force: false)
            if discovery != previous { await refresh(.codex) }
        }
    }

    private func discoverCodex(force: Bool) async -> CodexDiscovery {
        await credentialPreparation?.value
        if let task = codexDiscoveryTask { return await task.value }
        if !force, let last = lastCodexDiscovery, Date().timeIntervalSince(last) < 30 {
            return codexDiscovery
        }
        let task = Task.detached(priority: .utility) {
            let id = PerfMetrics.begin("Discovery")
            defer { PerfMetrics.end("Discovery", id) }
            PerfMetrics.count("codexDiscovery")
            return CodexProvider.discover()
        }
        codexDiscoveryTask = task
        let discovery = await task.value
        codexDiscoveryTask = nil
        lastCodexDiscovery = Date()
        if Prefs.shared.isProviderEnabled(.codex), codexDiscovery != discovery { codexDiscovery = discovery }
        return discovery
    }

    private func updateAiswAvailability(force: Bool) async {
        if !force, let last = lastAiswCheck, Date().timeIntervalSince(last) < 60 { return }
        lastAiswCheck = Date()
        let available = await Task.detached(priority: .utility) { GeminiProvider.isAiswInstalled() }.value
        if aiswAvailable != available { aiswAvailable = available }
    }

    private func reschedule(_ iv: PollInterval) {
        timer?.invalidate()
        timer = nil
        guard let secs = iv.seconds else { return }   // 手動:不排程
        timer = Timer.scheduledTimer(withTimeInterval: secs, repeats: true) { [weak self] _ in
            Task { await self?.refreshAll() }
        }
    }

    func refreshAll() async {
        if isRefreshing { return }
        let perfID = PerfMetrics.begin("RefreshRound")
        defer { PerfMetrics.end("RefreshRound", perfID) }
        isRefreshing = true
        geminiSwitchError = nil
        await credentialPreparation?.value
        await updateAiswAvailability(force: true)
        for p in ProviderID.allCases {
            if Prefs.shared.isProviderEnabled(p) {
                await refresh(p)
            } else {
                disableProvider(p)
            }
        }
        isRefreshing = false
        lastRefresh = Date()
    }

    func refresh(_ p: ProviderID) async {
        guard Prefs.shared.isProviderEnabled(p) else { return }
        if inFlightProviders.contains(p) { return }
        inFlightProviders.insert(p)
        defer { inFlightProviders.remove(p) }
        let perfID = PerfMetrics.begin("ProviderRefresh")
        defer { PerfMetrics.end("ProviderRefresh", perfID) }
        await credentialPreparation?.value
        guard Prefs.shared.isProviderEnabled(p), !Task.isCancelled else { return }

        if p == .codex {
            await refreshCodex()
            return
        }
        if p == .gemini {
            await refreshGemini()
            while pendingGeminiDiskSync && Prefs.shared.isProviderEnabled(.gemini) {
                pendingGeminiDiskSync = false
                await performSyncGeminiFromDisk()
            }
            return
        }
        await refreshSingleSlot(p)
    }

    /// 透過 `aisw use antigravity <profile>` 一鍵切換 Antigravity 帳號，成功後立即做磁碟增量同步。
    func switchGeminiProfile(_ profileName: String) async {
        guard switchingGeminiProfile == nil else { return }
        await credentialPreparation?.value
        guard switchingGeminiProfile == nil else { return }
        switchingGeminiProfile = profileName
        geminiSwitchError = nil
        defer { switchingGeminiProfile = nil }
        do {
            try await GeminiProvider.switchAiswProfile(profileName)
            await syncGeminiFromDisk()
        } catch {
            geminiSwitchError = error.localizedDescription
        }
    }

    /// 磁碟增量同步（由 `AiswWatcher`、`refreshIfStale` 或切換帳號觸發）：
    /// 僅 metadata 變動（isActive / isLiveActive / displayLabel / aiswProfileName）時就地更新、零網路呼叫；
    /// 新增帳號或憑證有異動時才清除其 backoff 並單獨抓取。
    func syncGeminiFromDisk() async {
        guard Prefs.shared.isProviderEnabled(.gemini) else { return }
        await credentialPreparation?.value
        guard Prefs.shared.isProviderEnabled(.gemini) else { return }
        if inFlightProviders.contains(.gemini) {
            pendingGeminiDiskSync = true
            return
        }
        inFlightProviders.insert(.gemini)
        defer { inFlightProviders.remove(.gemini) }
        repeat {
            pendingGeminiDiskSync = false
            await performSyncGeminiFromDisk()
        } while pendingGeminiDiskSync && Prefs.shared.isProviderEnabled(.gemini)
    }

    private func refreshSingleSlot(_ p: ProviderID) async {
        let slot = p.rawValue
        if let until = backoffUntil[slot], Date() < until { return }
        do {
            commitResult(try await fetchProvider(p), slot: slot)
            lastSuccessfulRefresh = Date()
            backoffStep[slot] = nil
            backoffUntil[slot] = nil
        } catch let e as ProviderError {
            applyFailure(slot: slot, provider: p, existing: results[slot] ?? .empty(p), error: e)
        } catch {
            var cur = results[slot] ?? .empty(p)
            cur.error = error.localizedDescription
            cur.updatedAt = Date()
            commitResult(cur, slot: slot)
        }
    }

    private func refreshCodex() async {
        let discovery = await discoverCodex(force: true)
        guard Prefs.shared.isProviderEnabled(.codex), !Task.isCancelled else { return }
        let wanted = discovery.accounts.filter { Prefs.shared.isCodexAccountEnabled($0.accountId) }
        let wantedIDs = Set(wanted.map(\.accountId))

        for key in Array(results.keys) {
            guard results[key]?.provider == .codex else { continue }
            let accountKey = results[key]?.accountKey ?? ""
            if accountKey.isEmpty || !wantedIDs.contains(accountKey) {
                commitResult(nil, slot: key)
            }
        }

        if wanted.isEmpty {
            if discovery.accounts.isEmpty {
                var empty = ProviderUsage.empty(.codex)
                empty.error = ProviderError.noCredentials("~/.codex/auth.json").errorDescription
                empty.updatedAt = Date()
                commitResult(empty, slot: ProviderID.codex.rawValue)
            }
            return
        }

        for account in wanted {
            let usage = CodexProvider.placeholder(account)
            if results[usage.slotID] == nil {
                commitResult(usage, slot: usage.slotID)
            }
        }

        await withTaskGroup(of: (String, ProviderUsage, Result<ProviderUsage, Error>).self) { group in
            for account in wanted {
                let slot = CodexProvider.placeholder(account).slotID
                if let until = backoffUntil[slot], Date() < until { continue }
                group.addTask {
                    do {
                        return (slot, CodexProvider.placeholder(account), .success(try await CodexProvider.fetch(account: account)))
                    } catch {
                        return (slot, CodexProvider.placeholder(account), .failure(error))
                    }
                }
            }
            for await (slot, fallback, outcome) in group {
                guard !Task.isCancelled, Prefs.shared.isProviderEnabled(.codex),
                      Prefs.shared.isCodexAccountEnabled(fallback.accountKey) else { continue }
                switch outcome {
                case .success(let usage):
                    commitResult(usage, slot: slot)
                    lastSuccessfulRefresh = Date()
                    backoffStep[slot] = nil
                    backoffUntil[slot] = nil
                case .failure(let error):
                    if error is CancellationError { continue }
                    let previous = results[slot] ?? fallback
                    if let typed = error as? ProviderError {
                        applyFailure(slot: slot, provider: .codex, existing: previous, error: typed)
                    } else {
                        var failed = previous
                        failed.error = error.localizedDescription
                        failed.updatedAt = Date()
                        commitResult(failed, slot: slot)
                    }
                }
            }
        }
    }

    private enum GeminiFetchOutcome {
        case success(ProviderUsage)
        case providerError(ProviderError)
        case otherError(String)
    }

    private func refreshGemini() async {
        let includeKeyring = Prefs.shared.readAiswKeyringProfiles
        let discovery = await Task.detached(priority: .utility) {
            GeminiProvider.discoverForApp(includeSystemKeyring: includeKeyring)
        }.value
        if geminiDiscovery != discovery { geminiDiscovery = discovery }
        let wanted = discovery.accounts.filter { Prefs.shared.isGeminiAccountEnabled($0.accountKey) }
        let wantedIDs = Set(wanted.map(\.accountKey))

        if discovery.accounts.isEmpty {
            for key in Array(results.keys) where key.hasPrefix("gemini:") {
                commitResult(nil, slot: key)
                backoffUntil[key] = nil
                backoffStep[key] = nil
            }
            await refreshSingleSlot(.gemini)
            return
        }

        commitResult(nil, slot: ProviderID.gemini.rawValue)
        backoffUntil[ProviderID.gemini.rawValue] = nil
        backoffStep[ProviderID.gemini.rawValue] = nil
        for key in Array(results.keys) {
            guard results[key]?.provider == .gemini else { continue }
            let accountKey = results[key]?.accountKey ?? ""
            if accountKey.isEmpty || !wantedIDs.contains(accountKey) {
                commitResult(nil, slot: key)
                backoffUntil[key] = nil
                backoffStep[key] = nil
            }
        }

        if wanted.isEmpty { return }

        for account in wanted {
            let placeholder = GeminiProvider.placeholder(account)
            if var existing = results[placeholder.slotID] {
                applyAccountMetadata(account, to: &existing)
                commitResult(existing, slot: placeholder.slotID)
            } else {
                commitResult(placeholder, slot: placeholder.slotID)
            }
        }

        await fetchGeminiAccounts(wanted, respectBackoff: true)
    }

    private func performSyncGeminiFromDisk() async {
        let includeKeyring = Prefs.shared.readAiswKeyringProfiles
        let discovery = await Task.detached(priority: .utility) {
            GeminiProvider.discoverForApp(includeSystemKeyring: includeKeyring)
        }.value

        let previous = geminiDiscovery
        let prevByKey = Dictionary(uniqueKeysWithValues: previous.accounts.map { ($0.accountKey, $0) })

        if discovery.accounts.isEmpty {
            let hadAccounts = !previous.accounts.isEmpty || results.keys.contains(where: { $0.hasPrefix("gemini:") })
            for key in Array(results.keys) where key.hasPrefix("gemini:") {
                commitResult(nil, slot: key)
                backoffUntil[key] = nil
                backoffStep[key] = nil
            }
            if geminiDiscovery != discovery { geminiDiscovery = discovery }
            if hadAccounts {
                await refreshSingleSlot(.gemini)
            }
            return
        }

        let wanted = discovery.accounts.filter { Prefs.shared.isGeminiAccountEnabled($0.accountKey) }
        let wantedIDs = Set(wanted.map(\.accountKey))

        commitResult(nil, slot: ProviderID.gemini.rawValue)
        backoffUntil[ProviderID.gemini.rawValue] = nil
        backoffStep[ProviderID.gemini.rawValue] = nil
        for key in Array(results.keys) {
            guard results[key]?.provider == .gemini else { continue }
            let accountKey = results[key]?.accountKey ?? ""
            if accountKey.isEmpty || !wantedIDs.contains(accountKey) {
                commitResult(nil, slot: key)
                backoffUntil[key] = nil
                backoffStep[key] = nil
            }
        }
        for key in Array(backoffUntil.keys) where key.hasPrefix("gemini:") {
            let acctKey = String(key.dropFirst("gemini:".count))
            if !wantedIDs.contains(acctKey) {
                backoffUntil[key] = nil
                backoffStep[key] = nil
            }
        }

        var toFetch: [GeminiAccount] = []
        for account in wanted {
            let placeholder = GeminiProvider.placeholder(account)
            let slot = placeholder.slotID
            let prev = prevByKey[account.accountKey]
            let credsChanged: Bool
            if let prev {
                credsChanged = prev.secretModified != account.secretModified
                    || prev.source != account.source
                    || prev.secretPath != account.secretPath
            } else {
                credsChanged = true
            }
            let missingResult = (results[slot] == nil)

            if credsChanged || missingResult {
                backoffUntil[slot] = nil
                backoffStep[slot] = nil
                if var existing = results[slot] {
                    applyAccountMetadata(account, to: &existing)
                    commitResult(existing, slot: slot)
                } else {
                    commitResult(placeholder, slot: slot)
                }
                toFetch.append(account)
            } else if var existing = results[slot] {
                let before = existing
                applyAccountMetadata(account, to: &existing)
                if existing != before {
                    commitResult(existing, slot: slot)
                }
            }
        }

        if geminiDiscovery != discovery { geminiDiscovery = discovery }
        if !toFetch.isEmpty {
            await fetchGeminiAccounts(toFetch, respectBackoff: false)
        }
    }

    private func fetchGeminiAccounts(_ accounts: [GeminiAccount], respectBackoff: Bool = true) async {
        guard !accounts.isEmpty else { return }
        let includeKeyring = Prefs.shared.readAiswKeyringProfiles
        let now = Date()
        let eligible: [(GeminiAccount, String)] = accounts.compactMap { account in
            let slot = GeminiProvider.placeholder(account).slotID
            if respectBackoff, let until = backoffUntil[slot], now < until { return nil }
            return (account, slot)
        }
        guard !eligible.isEmpty else { return }

        await withTaskGroup(of: (GeminiAccount, String, GeminiFetchOutcome).self) { group in
            for (account, slot) in eligible {
                group.addTask {
                    do {
                        return (account, slot, .success(try await GeminiProvider.fetch(
                            account: account,
                            allowLiveKeychainRescue: includeKeyring
                        )))
                    } catch let error as ProviderError {
                        return (account, slot, .providerError(error))
                    } catch {
                        return (account, slot, .otherError(error.localizedDescription))
                    }
                }
            }
            for await (account, slot, outcome) in group {
                switch outcome {
                case .success(var usage):
                    applyAccountMetadata(account, to: &usage)
                    commitResult(usage, slot: slot)
                    lastSuccessfulRefresh = Date()
                    backoffStep[slot] = nil
                    backoffUntil[slot] = nil
                case .providerError(let error):
                    applyGeminiFailure(account: account, slot: slot, providerError: error)
                case .otherError(let message):
                    applyGeminiOtherFailure(account: account, slot: slot, message: message)
                }
            }
        }
    }

    /// 套用 Gemini 單帳號失敗（保留既有 buckets 與 plan，只更新 metadata、error 與 updatedAt）。
    func applyGeminiFailureForAccount(_ account: GeminiAccount, error: Error) {
        let slot = GeminiProvider.placeholder(account).slotID
        if let pe = error as? ProviderError {
            applyGeminiFailure(account: account, slot: slot, providerError: pe)
        } else {
            applyGeminiOtherFailure(account: account, slot: slot, message: error.localizedDescription)
        }
    }

    private func applyGeminiFailure(account: GeminiAccount, slot: String, providerError: ProviderError) {
        var existing = results[slot] ?? GeminiProvider.placeholder(account)
        applyAccountMetadata(account, to: &existing)
        applyFailure(slot: slot, provider: .gemini, existing: existing, error: providerError)
    }

    private func applyGeminiOtherFailure(account: GeminiAccount, slot: String, message: String) {
        var existing = results[slot] ?? GeminiProvider.placeholder(account)
        applyAccountMetadata(account, to: &existing)
        existing.error = message
        existing.updatedAt = Date()
        commitResult(existing, slot: slot)
    }

    private func applyAccountMetadata(_ account: GeminiAccount, to usage: inout ProviderUsage) {
        usage.accountKey = account.accountKey
        usage.accountLabel = account.displayLabel
        usage.accountEmail = account.email
        usage.aiswProfileName = account.aiswProfileName
        usage.isActiveAccount = account.isActive
        usage.isLiveAccount = account.isLiveActive
        usage.geminiSource = account.source
    }

    private func disableProvider(_ p: ProviderID) {
        for key in Array(results.keys) where results[key]?.provider == p {
            commitResult(nil, slot: key)
        }
        commitResult(.empty(p), slot: p.rawValue)
        if p == .codex || p == .gemini {
            let prefix = p.rawValue
            for key in Array(backoffUntil.keys) where key == prefix || key.hasPrefix("\(prefix):") {
                backoffUntil[key] = nil
                backoffStep[key] = nil
            }
        } else {
            backoffUntil[p.rawValue] = nil
            backoffStep[p.rawValue] = nil
        }
    }

    private func applyFailure(slot: String, provider: ProviderID, existing: ProviderUsage, error: ProviderError) {
        if case .rateLimited = error {
            let step = min((backoffStep[slot] ?? 300) * 2, 3600)
            backoffStep[slot] = step
            backoffUntil[slot] = Date().addingTimeInterval(step)
        }
        MaintenanceNotifier.notifyIfNeeded(provider: provider, error: error)
        var cur = existing
        cur.error = error.errorDescription
        cur.updatedAt = Date()
        commitResult(cur, slot: slot)
    }

    /// Only accepted data reconciles preferences; reads/rendering are pure.
    private func commitResults(_ next: [String: ProviderUsage]) {
        guard next != results else { return }
        for (slot, usage) in next where results[slot]?.buckets != usage.buckets && usage.error == nil {
            Prefs.shared.reconcileBuckets(slotID: slot, buckets: usage.buckets)
        }
        results = next
        PerfMetrics.count("resultsCommit")
    }

    private func commitResult(_ usage: ProviderUsage?, slot: String) {
        guard results[slot] != usage else { return }
        var next = results
        next[slot] = usage
        commitResults(next)
    }

    func orderedUsages() -> [ProviderUsage] {
        var out: [ProviderUsage] = []
        for p in ProviderID.allCases {
            let items = results.values.filter { $0.provider == p }
            if p == .codex {
                out.append(contentsOf: items.sorted(by: Self.codexDisplayOrder))
            } else if p == .gemini, items.contains(where: { !$0.accountKey.isEmpty }) {
                let scores = Dictionary(uniqueKeysWithValues: items.map { ($0.slotID, geminiUsageScore($0)) })
                out.append(contentsOf: items.sorted { geminiDisplayOrder($0, $1, scores: scores) })
            } else if let usage = items.first {
                out.append(usage)
            }
        }
        return out
    }

    private func geminiDisplayOrder(_ a: ProviderUsage, _ b: ProviderUsage, scores: [String: Double?]) -> Bool {
        let active = geminiDiscovery.accounts.first(where: \.isActive)?.accountKey
        let aActive = a.isActiveAccount || (!a.accountKey.isEmpty && a.accountKey == active)
        let bActive = b.isActiveAccount || (!b.accountKey.isEmpty && b.accountKey == active)
        if aActive != bActive { return aActive }

        if geminiDiscovery.liveMismatch {
            if a.isLiveAccount != b.isLiveAccount { return a.isLiveAccount }
        }

        if Prefs.shared.geminiSortOrder == .activeThenLowestUsage {
            let sa = scores[a.slotID] ?? nil
            let sb = scores[b.slotID] ?? nil
            switch (sa, sb) {
            case let (x?, y?) where x != y:
                return x < y
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                break
            }
        }

        let la = a.accountLabel ?? ""
        let lb = b.accountLabel ?? ""
        return la.localizedStandardCompare(lb) == .orderedAscending
    }

    private func geminiUsageScore(_ usage: ProviderUsage) -> Double? {
        enabledBuckets(for: usage).map(\.usedPercent).max() ?? usage.worstPercent
    }

    var visibleCodexCount: Int {
        orderedUsages().filter { usage in
            usage.provider == .codex
                && Prefs.shared.isProviderEnabled(.codex)
                && (usage.accountKey.isEmpty || Prefs.shared.isCodexAccountEnabled(usage.accountKey))
        }.count
    }

    var visibleGeminiCount: Int {
        orderedUsages().filter { usage in
            usage.provider == .gemini
                && Prefs.shared.isProviderEnabled(.gemini)
                && (usage.accountKey.isEmpty || Prefs.shared.isGeminiAccountEnabled(usage.accountKey))
        }.count
    }

    private static func codexDisplayOrder(_ a: ProviderUsage, _ b: ProviderUsage) -> Bool {
        func rank(_ usage: ProviderUsage) -> (Int, String) {
            if usage.accountLabel == "default" || usage.accountKey.isEmpty { return (0, "") }
            return (1, usage.accountLabel ?? usage.accountKey)
        }
        let ra = rank(a), rb = rank(b)
        if ra.0 != rb.0 { return ra.0 < rb.0 }
        return ra.1.localizedStandardCompare(rb.1) == .orderedAscending
    }

    /// 該家目前啟用(勾選)的 bucket。多帳號 Codex 會合併各 slot（選單列「窗口」在 provider 層級時用）。
    func enabledBuckets(_ p: ProviderID) -> [UsageBucket] {
        usages(for: p).flatMap { enabledBuckets(for: $0) }
    }

    func enabledBuckets(for usage: ProviderUsage) -> [UsageBucket] {
        guard Prefs.shared.isProviderEnabled(usage.provider) else { return [] }
        if usage.provider == .codex, !usage.accountKey.isEmpty,
           !Prefs.shared.isCodexAccountEnabled(usage.accountKey) {
            return []
        }
        if usage.provider == .gemini, !usage.accountKey.isEmpty,
           !Prefs.shared.isGeminiAccountEnabled(usage.accountKey) {
            return []
        }
        let on = Prefs.shared.effectiveEnabled(usage.slotID, buckets: usage.buckets)
        return usage.buckets.filter { on.contains($0.key) }
    }

    func usages(for provider: ProviderID) -> [ProviderUsage] {
        orderedUsages().filter { $0.provider == provider }
    }

    func usage(slotID: String) -> ProviderUsage? {
        results[slotID]
    }

    struct MenuSource {
        var id: String
        var title: String
    }

    func menuSources(lang: AppLanguage) -> [MenuSource] {
        var out: [MenuSource] = [MenuSource(id: "all", title: Loc.tr("menu.all", lang))]
        for p in ProviderID.allCases where Prefs.shared.isProviderEnabled(p) {
            if p == .codex || p == .gemini {
                let slots = usages(for: p).filter { usage in
                    if usage.accountKey.isEmpty { return true }
                    if p == .codex { return Prefs.shared.isCodexAccountEnabled(usage.accountKey) }
                    return Prefs.shared.isGeminiAccountEnabled(usage.accountKey)
                }
                if slots.count <= 1 {
                    out.append(MenuSource(id: p.rawValue, title: p.displayName))
                } else {
                    let maxKey = p == .codex ? "menu.codex.max" : "menu.gemini.max"
                    out.append(MenuSource(id: p.rawValue, title: Loc.tr(maxKey, lang)))
                    for usage in slots {
                        out.append(MenuSource(
                            id: usage.slotID,
                            title: usage.rowTitle(multiCodex: p == .codex, multiGemini: p == .gemini, lang: lang)
                        ))
                    }
                }
            } else {
                out.append(MenuSource(id: p.rawValue, title: p.displayName))
            }
        }
        return out
    }

    /// menu bar 對應的百分比（nil 表示尚無資料）。
    var menuBarPercent: Double? {
        let prefs = Prefs.shared
        if prefs.menuProvider == "all" {
            return orderedUsages()
                .filter { Prefs.shared.isProviderEnabled($0.provider) }
                .flatMap { enabledBuckets(for: $0) }
                .map(\.usedPercent)
                .max()
        } else if prefs.menuProvider.hasPrefix("codex:") || prefs.menuProvider.hasPrefix("gemini:"),
                  let usage = results[prefs.menuProvider] {
            if !prefs.menuBucketKey.isEmpty,
               let bucket = enabledBuckets(for: usage).first(where: { $0.key == prefs.menuBucketKey }) {
                return bucket.usedPercent
            } else {
                return enabledBuckets(for: usage).map(\.usedPercent).max()
            }
        } else if let p = ProviderID(rawValue: prefs.menuProvider) {
            let buckets = enabledBuckets(p)
            let multi = (p == .codex && visibleCodexCount > 1) || (p == .gemini && visibleGeminiCount > 1)
            if !multi,
               !prefs.menuBucketKey.isEmpty,
               let bucket = buckets.first(where: { $0.key == prefs.menuBucketKey }) {
                return bucket.usedPercent
            } else {
                return buckets.map(\.usedPercent).max()
            }
        }
        return nil
    }

    /// menu bar 標題:依偏好顯示「全部最高」或指定家/指定細項。
    var menuBarText: String {
        if let pct = menuBarPercent { return "\(Int(pct.rounded()))%" }
        return "—"
    }

    var nextRefresh: Date? {
        guard let secs = Prefs.shared.pollInterval.seconds, let last = lastRefresh else { return nil }
        return last.addingTimeInterval(secs)
    }

    func activeErrorUsages() -> [ProviderUsage] {
        orderedUsages()
            .filter { Prefs.shared.isProviderEnabled($0.provider) }
            .filter { usage in
                if usage.provider == .codex, !usage.accountKey.isEmpty,
                   !Prefs.shared.isCodexAccountEnabled(usage.accountKey) {
                    return false
                }
                if usage.provider == .gemini, !usage.accountKey.isEmpty,
                   !Prefs.shared.isGeminiAccountEnabled(usage.accountKey) {
                    return false
                }
                return usage.error != nil
            }
    }

    var activeErrorCount: Int {
        activeErrorUsages().count
    }
}
