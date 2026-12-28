import Foundation
import Combine
import AppKit

/// 抓單一 provider 的官方用量(供 store 與 CLI 共用)。
func fetchProvider(_ p: ProviderID) async throws -> ProviderUsage {
    switch p {
    case .claude: return try await ClaudeProvider.fetch()
    case .codex:
        let includeReset = await MainActor.run { Prefs.shared.showCodexResetCredits }
        return try await CodexProvider.fetch(includeResetCredits: includeReset)
    case .gemini:
        let (keyring, isolated) = await MainActor.run {
            (Prefs.shared.readAiswKeyringProfiles, Prefs.shared.isolateGeminiCliSwitch)
        }
        return try await GeminiProvider.fetch(includeSystemKeyring: keyring, isolateCliSlot: isolated)
    case .grok:    return try await GrokProvider.fetch()
    case .grokBot: return try await GrokBotProvider.fetch()
    }
}

@MainActor
final class UsageStore: ObservableObject {
    static let activeGeminiMenuID = "gemini:__active__"

    let isFixture: Bool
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
    private let dependencies: UsageStoreDependencies
    private var credentialPreparation: Task<Void, Never>?
    private var codexDiscoveryTask: Task<CodexDiscovery, Never>?
    private var lastCodexDiscovery: Date?
    private var cachedCodexDiscovery: CodexDiscovery?
    private var lastAiswCheck: Date?
    private var lastOpenSync: Date?

    private var timer: Timer?
    private var scheduledTimerInterval: PollInterval?
    private var scheduledTimerNextFireAt: Date?
    private var aiswWatcher: AiswWatcher?
    private var grokBotWatcher: GrokBotStoreWatcher?
    private var codexWatcher: CodexStoreWatcher?
    private var wakeObserver: NSObjectProtocol?
    private var wakeTask: Task<Void, Never>?
    private var resetRefreshTask: Task<Void, Never>?
    private var scheduledResetID: UUID?
    private var inFlightResetCounts: [ProviderID: Int] = [:]
    private var activeResetExecutionTasks: [UUID: Task<Void, Never>] = [:]
    private var scheduledResetTarget: (provider: ProviderID, fireDate: Date)?
    private var scheduledResetProviders: Set<ProviderID> = []
    private var armedResetDeadlines: [ProviderID: Set<Date>] = [:]
    private var lastResetTriggeredAt: [ProviderID: Date] = [:]
    private var settingsRefreshTasks: [ProviderID: Task<Void, Never>] = [:]
    var allowResetWakeupInFixtureForTest = false {
        didSet {
            if !allowResetWakeupInFixtureForTest && isFixture {
                armedResetDeadlines.removeAll()
                cancelResetWakeup()
                for task in activeResetExecutionTasks.values { task.cancel() }
                activeResetExecutionTasks.removeAll()
                inFlightResetCounts.removeAll()
            }
        }
    }
    private var backoffUntil: [String: Date] = [:]
    private var backoffStep: [String: TimeInterval] = [:]
    private var inFlightProviders = Set<ProviderID>()
    private var providerEpoch: [ProviderID: Int] = [:]
    private var pendingProviderRefresh = Set<ProviderID>()
    private var syncingOnly = Set<ProviderID>()
    private var providerWaiters: [ProviderID: [CheckedContinuation<Void, Never>]] = [:]
    private var roundWaiters: [CheckedContinuation<Void, Never>] = []
    private var roundNumber = 0
    private struct AttemptTally {
        var total = 0
        var transportFailures = 0
    }
    private var roundAttempts: [ProviderID: AttemptTally] = [:]
    private var lastRoundAllTransportFailures = false
    private let globalFetchGate = FetchGate(limit: 6)
    private let codexFetchGate = FetchGate(limit: 3)
    private let geminiFetchGate = FetchGate(limit: 3)
    private var credentialPathsBySlot: [String: String] = [:]
    private var missingObservations: [String: Int] = [:]
    private var pendingGeminiDiskSync = false
    private var cancellables = Set<AnyCancellable>()

    /// - Parameter skipInitialRefresh: self-test / 布局探測用,不連網。
    init(skipInitialRefresh: Bool = false, dependencies: UsageStoreDependencies? = nil) {
        self.isFixture = skipInitialRefresh
        self.dependencies = dependencies ?? (skipInitialRefresh ? .offline : .live)
        for p in ProviderID.allCases { results[p.rawValue] = .empty(p) }
        if !skipInitialRefresh {
            credentialPreparation = Task.detached(priority: .utility) {
                await BlockingDiscovery.run { AtomicSecureFile.convergeUserCredentialPermissions() }
            }
            let watcher = AiswWatcher { [weak self] in
                Task { @MainActor in await self?.syncGeminiFromDisk() }
            }
            aiswWatcher = watcher
            let grokWatcher = GrokBotStoreWatcher { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, Prefs.shared.isProviderEnabled(.grokBot) else { return }
                    await self.refresh(.grokBot)
                }
            }
            grokBotWatcher = grokWatcher
            let cdxWatcher = CodexStoreWatcher { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, Prefs.shared.isProviderEnabled(.codex) else { return }
                    await self.refresh(.codex)
                }
            }
            codexWatcher = cdxWatcher
            Task { [weak self] in
                guard let self else { return }
                await self.credentialPreparation?.value
                await Task.detached(priority: .utility) {
                    watcher.start()
                    grokWatcher.start()
                    cdxWatcher.start()
                }.value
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
        // A fixture never schedules real background work unless explicitly opted in for reset-wakeup tests.
        if !skipInitialRefresh {
            reschedule(Prefs.shared.pollInterval)
        }
        Prefs.shared.pollIntervalDidChange
            .sink { [weak self] iv in
                guard let self else { return }
                if !self.isFixture {
                    self.reschedule(iv)
                } else if self.allowResetWakeupInFixtureForTest {
                    self.scheduledTimerInterval = iv.seconds != nil ? iv : nil
                    self.scheduledTimerNextFireAt = iv.seconds.map { self.dependencies.now().addingTimeInterval($0) }
                    self.scheduleNextResetWakeupIfNeeded(pollIntervalOverride: iv)
                }
            }
            .store(in: &cancellables)
        Prefs.shared.resetInputsDidChange
            .sink { [weak self] in
                guard let self, !self.isFixture || self.allowResetWakeupInFixtureForTest else { return }
                self.scheduleNextResetWakeupIfNeeded()
            }
            .store(in: &cancellables)
    }

    deinit {
        timer?.invalidate()
        wakeTask?.cancel()
        resetRefreshTask?.cancel()
        for task in activeResetExecutionTasks.values { task.cancel() }
        for task in settingsRefreshTasks.values { task.cancel() }
        credentialPreparation?.cancel()
        codexDiscoveryTask?.cancel()
        aiswWatcher?.stop()
        grokBotWatcher?.stop()
        codexWatcher?.stop()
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
            guard !Task.isCancelled, let self else { return }
            let initiated = !self.isRefreshing
            await self.refreshAll()
            guard initiated, self.lastRoundAllTransportFailures, !Task.isCancelled else { return }
            let round = self.roundNumber
            do { try await Task.sleep(nanoseconds: 10_000_000_000) } catch { return }
            guard !Task.isCancelled, self.roundNumber == round, !self.isRefreshing else { return }
            await self.refreshAll()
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
            return cachedCodexDiscovery ?? codexDiscovery
        }
        let discover = dependencies.codexDiscovery
        let task = Task.detached(priority: .utility) {
            await BlockingDiscovery.run {
                let id = PerfMetrics.begin("Discovery")
                defer { PerfMetrics.end("Discovery", id) }
                PerfMetrics.count("codexDiscovery")
                return discover()
            }
        }
        codexDiscoveryTask = task
        let discovery = await task.value
        codexDiscoveryTask = nil
        lastCodexDiscovery = Date()
        cachedCodexDiscovery = discovery
        return discovery
    }

    private func updateAiswAvailability(force: Bool) async {
        if !force, let last = lastAiswCheck, Date().timeIntervalSince(last) < 60 { return }
        lastAiswCheck = Date()
        let check = dependencies.aiswAvailable
        let available = await BlockingDiscovery.run { check() }
        if aiswAvailable != available { aiswAvailable = available }
    }

    static func timerTolerance(for seconds: TimeInterval) -> TimeInterval {
        min(max(seconds * 0.1, 15), 180)
    }

    var timerToleranceForTest: TimeInterval? { timer?.tolerance }

    func applyPollIntervalForTest(_ iv: PollInterval) {
        reschedule(iv)
    }

    private func reschedule(_ iv: PollInterval) {
        timer?.invalidate()
        timer = nil
        scheduledTimerInterval = nil
        scheduledTimerNextFireAt = nil
        defer { scheduleNextResetWakeupIfNeeded(pollIntervalOverride: iv) }
        guard let secs = iv.seconds else { return }   // 手動:不排程
        scheduledTimerInterval = iv
        scheduledTimerNextFireAt = dependencies.now().addingTimeInterval(secs)
        let t = Timer.scheduledTimer(withTimeInterval: secs, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let s = self.scheduledTimerInterval?.seconds {
                    self.scheduledTimerNextFireAt = self.dependencies.now().addingTimeInterval(s)
                }
                await self.refreshAll()
            }
        }
        t.tolerance = Self.timerTolerance(for: secs)
        timer = t
    }

    func refreshAll() async {
        if isRefreshing {
            await withCheckedContinuation { roundWaiters.append($0) }
            return
        }
        let perfID = PerfMetrics.begin("RefreshRound")
        roundNumber += 1
        roundAttempts = [:]
        isRefreshing = true
        geminiSwitchError = nil
        defer {
            lastRoundAllTransportFailures = !roundAttempts.isEmpty &&
                roundAttempts.values.allSatisfy { $0.total > 0 && $0.total == $0.transportFailures }
            lastRefresh = dependencies.now()
            isRefreshing = false
            scheduleNextResetWakeupIfNeeded()
            let waiters = roundWaiters
            roundWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
            PerfMetrics.end("RefreshRound", perfID)
        }
        await credentialPreparation?.value
        guard !Task.isCancelled else { return }
        let enabled = ProviderID.allCases.filter { Prefs.shared.isProviderEnabled($0) }
        for p in ProviderID.allCases where !enabled.contains(p) { disableProvider(p) }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.updateAiswAvailability(force: true) }
            for p in enabled {
                group.addTask { await self.refresh(p, followUpIfBusy: false) }
            }
        }
    }

    /// 隔離或鑰匙圈政策更動時，不保留前一個登入環境的顯示結果與續期狀態。
    func geminiLoginPolicyChanged() {
        GeminiProvider.resetAccountCacheInMemory()
        GeminiProvider.resetLiveKeychainDenialGuard()
        geminiDiscovery = GeminiDiscovery(accounts: [], skipped: [])
        geminiSwitchError = nil
        pendingGeminiDiskSync = false
        disableProvider(.gemini)
        providerSettingsChanged(.gemini)
    }

    /// Called by settings immediately after a source/account/keychain policy change.
    func providerSettingsChanged(_ p: ProviderID) {
        providerEpoch[p, default: 0] += 1
        if !Prefs.shared.isProviderEnabled(p) {
            pendingProviderRefresh.remove(p)
            settingsRefreshTasks[p]?.cancel()
            settingsRefreshTasks[p] = nil
            disableProvider(p)
        } else {
            scheduleNextResetWakeupIfNeeded()
            settingsRefreshTasks[p] = Task { [weak self] in
                await self?.refresh(p)
            }
        }
    }

    func awaitSettingsRefreshForTest(_ p: ProviderID) async {
        let task = settingsRefreshTasks[p]
        await task?.value
    }

    private func epoch(for p: ProviderID) -> Int { providerEpoch[p, default: 0] }

    private func accepts(_ p: ProviderID, epoch: Int) -> Bool {
        !Task.isCancelled && Prefs.shared.isProviderEnabled(p) && self.epoch(for: p) == epoch
    }

    private func finishProvider(_ p: ProviderID) {
        inFlightProviders.remove(p)
        syncingOnly.remove(p)
        pendingProviderRefresh.remove(p)
        for waiter in providerWaiters.removeValue(forKey: p) ?? [] { waiter.resume() }
    }

    func refresh(_ p: ProviderID, followUpIfBusy: Bool = true) async {
        guard Prefs.shared.isProviderEnabled(p), !Task.isCancelled else { return }
        if inFlightProviders.contains(p) {
            if followUpIfBusy || syncingOnly.contains(p) { pendingProviderRefresh.insert(p) }
            await withCheckedContinuation { providerWaiters[p, default: []].append($0) }
            return
        }
        inFlightProviders.insert(p)
        defer { finishProvider(p) }
        let perfID = PerfMetrics.begin("ProviderRefresh")
        defer { PerfMetrics.end("ProviderRefresh", perfID) }
        repeat {
            pendingProviderRefresh.remove(p)
            let current = epoch(for: p)
            await credentialPreparation?.value
            guard accepts(p, epoch: current) else { continue }
            await performRefresh(p, epoch: current)
        } while pendingProviderRefresh.contains(p) && Prefs.shared.isProviderEnabled(p) && !Task.isCancelled
    }

    private func performRefresh(_ p: ProviderID, epoch: Int) async {
        if p == .codex {
            await refreshCodex(epoch: epoch)
        } else if p == .gemini {
            await refreshGemini(epoch: epoch)
            while pendingGeminiDiskSync && accepts(.gemini, epoch: epoch) {
                pendingGeminiDiskSync = false
                await performSyncGeminiFromDisk(epoch: epoch)
            }
        } else {
            await refreshSingleSlot(p, epoch: epoch)
        }
    }

    private func recordAttempt(_ p: ProviderID, error: Error?) {
        guard isRefreshing, p != .grokBot else { return }
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
        var tally = roundAttempts[p, default: AttemptTally()]
        tally.total += 1
        if let code = (error as? URLError)?.code,
           [.timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
            .dnsLookupFailed, .notConnectedToInternet, .internationalRoamingOff,
            .dataNotAllowed].contains(code) {
            tally.transportFailures += 1
        }
        roundAttempts[p] = tally
    }

    /// 舊查詢不得在手動切換後把前一個帳號的狀態寫回。磁碟監看事件會合併處理。
    func switchGeminiProfile(_ profileName: String) async {
        guard switchingGeminiProfile == nil, Prefs.shared.isProviderEnabled(.gemini),
              let target = geminiDiscovery.accounts.first(where: { $0.aiswProfileName == profileName }),
              Prefs.shared.isGeminiAccountEnabled(target.accountKey) else { return }
        switchingGeminiProfile = profileName
        geminiSwitchError = nil
        defer {
            switchingGeminiProfile = nil
            scheduleNextResetWakeupIfNeeded()
            if pendingGeminiDiskSync && !inFlightProviders.contains(.gemini) {
                Task { [weak self] in await self?.syncGeminiFromDisk() }
            }
        }
        let isolated = Prefs.shared.isolateGeminiCliSwitch
        let initial = epoch(for: .gemini)
        await credentialPreparation?.value
        guard accepts(.gemini, epoch: initial) else { return }
        do {
            try await dependencies.geminiSwitch(profileName, isolated)
        } catch {
            guard accepts(.gemini, epoch: initial) else { return }
            geminiSwitchError = error.localizedDescription
            // 命令失敗或逾時前，aisw 仍可能已更新磁碟。
            pendingGeminiDiskSync = true
            return
        }
        guard accepts(.gemini, epoch: initial), isolated == Prefs.shared.isolateGeminiCliSwitch else { return }
        providerEpoch[.gemini, default: 0] += 1
        let current = epoch(for: .gemini)
        while inFlightProviders.contains(.gemini) {
            await withCheckedContinuation { providerWaiters[.gemini, default: []].append($0) }
            guard accepts(.gemini, epoch: current) else { return }
        }
        await syncGeminiFromDisk(confirming: target)
        guard accepts(.gemini, epoch: current) else { return }
        if !geminiDiscovery.selected(target) {
            geminiSwitchError = Loc.tr("gemini.cli.notSelected", Prefs.shared.language)
        } else if geminiDiscovery.liveMismatch {
            geminiSwitchError = Loc.tr("gemini.cli.different", Prefs.shared.language)
        }
    }

    /// 磁碟增量同步（由 `AiswWatcher`、`refreshIfStale` 或切換帳號觸發）：
    /// 僅 metadata 變動（isActive / isLiveActive / displayLabel / aiswProfileName）時就地更新、零網路呼叫；
    /// 新增帳號或憑證有異動時才清除其 backoff 並單獨抓取。
    func syncGeminiFromDisk() async {
        await syncGeminiFromDisk(confirming: nil)
    }

    private func syncGeminiFromDisk(confirming target: GeminiAccount?) async {
        guard Prefs.shared.isProviderEnabled(.gemini) else { return }
        if target == nil { await credentialPreparation?.value }
        guard Prefs.shared.isProviderEnabled(.gemini) else { return }
        if inFlightProviders.contains(.gemini) || (switchingGeminiProfile != nil && target == nil) {
            pendingGeminiDiskSync = true
            return
        }
        inFlightProviders.insert(.gemini)
        syncingOnly.insert(.gemini)
        defer { finishProvider(.gemini) }
        var confirmation = target
        repeat {
            pendingGeminiDiskSync = false
            let current = epoch(for: .gemini)
            await performSyncGeminiFromDisk(epoch: current, confirming: confirmation)
            confirmation = nil
        } while pendingGeminiDiskSync && Prefs.shared.isProviderEnabled(.gemini) && !Task.isCancelled
        syncingOnly.remove(.gemini)
        while pendingProviderRefresh.contains(.gemini) && Prefs.shared.isProviderEnabled(.gemini) && !Task.isCancelled {
            pendingProviderRefresh.remove(.gemini)
            await performRefresh(.gemini, epoch: epoch(for: .gemini))
        }
    }

    private func refreshSingleSlot(_ p: ProviderID, epoch: Int) async {
        let slot = p.rawValue
        if p == .grokBot, let gw = grokBotWatcher {
            Task.detached(priority: .utility) { gw.reconcile() }
        }
        if let until = backoffUntil[slot], dependencies.now() < until { return }
        do {
            let fetch = dependencies.singleFetch
            let usage = try await globalFetchGate.run {
                guard await self.accepts(p, epoch: epoch) else { throw CancellationError() }
                return try await fetch(p)
            }
            guard accepts(p, epoch: epoch) else { return }
            recordAttempt(p, error: nil)
            commitResult(usage, slot: slot)
            lastSuccessfulRefresh = dependencies.now()
            backoffStep[slot] = nil
            backoffUntil[slot] = nil
        } catch {
            guard accepts(p, epoch: epoch), !(error is CancellationError),
                  (error as? URLError)?.code != .cancelled else { return }
            recordAttempt(p, error: error)
            if let typed = error as? ProviderError {
                applyFailure(slot: slot, provider: p, existing: results[slot] ?? .empty(p), error: typed)
            } else {
                var cur = results[slot] ?? .empty(p)
                cur.error = error.localizedDescription
                cur.needsLogin = false
                cur.lastAttemptAt = dependencies.now()
                commitResult(cur, slot: slot)
            }
        }
    }

    /// Return stale slots to retain, without fetching them. A missing entry in a
    /// best-effort discovery is not proof of logout. Remove only explicit policy
    /// exclusions, replaced credentials or two verified absent-file observations.
    private func retainMissingAccounts(_ p: ProviderID, discovered: [String: String],
                                       policyExcluded: Set<String> = [], epoch: Int) async -> Set<String>? {
        for (slot, path) in discovered {
            credentialPathsBySlot[slot] = path
            missingObservations[slot] = nil
        }
        let candidates = results.values.filter { usage in
            usage.provider == p && !usage.accountKey.isEmpty && discovered[usage.slotID] == nil &&
            !policyExcluded.contains(usage.slotID) &&
            (p == .codex ? Prefs.shared.isCodexAccountEnabled(usage.accountKey) :
                Prefs.shared.isGeminiAccountEnabled(usage.accountKey))
        }
        let currentPaths = Set(discovered.values)
        let absent = dependencies.credentialAbsent
        let paths = candidates.compactMap { usage -> (String, String)? in
            guard let path = credentialPathsBySlot[usage.slotID], !currentPaths.contains(path) else { return nil }
            return (usage.slotID, path)
        }
        let confirmed = await BlockingDiscovery.run {
            Set(paths.filter { absent($0.1) }.map { $0.0 })
        }
        guard accepts(p, epoch: epoch) else { return nil }
        var retained = Set<String>()
        var next = results
        for var usage in candidates {
            let slot = usage.slotID
            if let path = credentialPathsBySlot[slot], currentPaths.contains(path) {
                credentialPathsBySlot[slot] = nil
                missingObservations[slot] = nil
                continue
            }
            if confirmed.contains(slot) {
                missingObservations[slot, default: 0] += 1
                if missingObservations[slot, default: 0] >= 2 {
                    credentialPathsBySlot[slot] = nil
                    missingObservations[slot] = nil
                    continue
                }
            } else {
                missingObservations[slot] = nil
            }
            retained.insert(slot)
            let message = ProviderError.noCredentials(p.displayName).errorDescription
            if usage.error != message || usage.isActiveAccount || usage.isLiveAccount {
                usage.error = message
                usage.lastAttemptAt = dependencies.now()
                usage.isActiveAccount = false
                usage.isLiveAccount = false
                next[slot] = usage
            }
        }
        commitResults(next)
        return retained
    }

    private func geminiPolicyExcluded(_ discovery: GeminiDiscovery, includeKeyring: Bool) -> Set<String> {
        let skipped = Set(discovery.skipped.map(\.profileName))
        return Set(results.values.filter { usage in
            guard usage.provider == .gemini else { return false }
            let keyringExcluded = !includeKeyring &&
                (usage.geminiSource == .aiswKeyring || usage.geminiSource == .liveKeychain)
            let profileExcluded = usage.aiswProfileName.map { skipped.contains($0) } ?? false
            return keyringExcluded || profileExcluded
        }.map(\.slotID))
    }

    private func refreshCodex(epoch: Int) async {
        let discovery = await discoverCodex(force: true)
        guard accepts(.codex, epoch: epoch) else { return }
        let discoveredHomes = discovery.accounts.map(\.homePath) + discovery.skipped.map(\.homePath)
        if let cw = codexWatcher {
            await BlockingDiscovery.run { cw.syncKnownHomes(discoveredHomes, recordCurrentAsBaseline: false) }
        }
        let paths = Dictionary(
            discovery.accounts.map { (CodexProvider.placeholder($0).slotID, $0.authPath) },
            uniquingKeysWith: { first, _ in first }
        )
        guard let stale = await retainMissingAccounts(.codex, discovered: paths, epoch: epoch) else { return }
        if !stale.isEmpty { recordAttempt(.codex, error: ProviderError.noCredentials("Codex")) }
        if codexDiscovery != discovery { codexDiscovery = discovery }
        let wanted = discovery.accounts.filter { Prefs.shared.isCodexAccountEnabled($0.accountKey) }
        let wantedIDs = Set(wanted.map(\.accountKey))

        var next = results
        for key in Array(next.keys) {
            guard next[key]?.provider == .codex else { continue }
            let accountKey = next[key]?.accountKey ?? ""
            if (accountKey.isEmpty || !wantedIDs.contains(accountKey)) && !stale.contains(key) {
                next[key] = nil
                backoffUntil[key] = nil
                backoffStep[key] = nil
            }
        }

        if wanted.isEmpty {
            if discovery.accounts.isEmpty && stale.isEmpty {
                recordAttempt(.codex, error: ProviderError.noCredentials("Codex"))
                var empty = ProviderUsage.empty(.codex)
                empty.error = ProviderError.noCredentials("~/.codex/auth.json").errorDescription
                empty.lastAttemptAt = dependencies.now()
                next[ProviderID.codex.rawValue] = empty
            }
            commitResults(next)
            return
        }

        for account in wanted {
            let placeholder = CodexProvider.placeholder(account)
            if var existing = next[placeholder.slotID] {
                applyCodexAccountMetadata(account, to: &existing)
                next[placeholder.slotID] = existing
            } else {
                next[placeholder.slotID] = placeholder
            }
        }
        commitResults(next)

        let includeReset = Prefs.shared.showCodexResetCredits
        await withTaskGroup(of: (CodexAccount, String, ProviderUsage, Result<ProviderUsage, Error>).self) { group in
            for account in wanted {
                let placeholder = CodexProvider.placeholder(account)
                let slot = placeholder.slotID
                if let until = backoffUntil[slot], dependencies.now() < until { continue }
                let providerGate = codexFetchGate, globalGate = globalFetchGate
                let fetch = dependencies.codexFetch
                group.addTask {
                    do {
                        let usage = try await providerGate.run {
                            try await globalGate.run {
                                guard await self.accepts(.codex, epoch: epoch) else { throw CancellationError() }
                                return try await fetch(account, includeReset)
                            }
                        }
                        return (account, slot, placeholder, .success(usage))
                    } catch {
                        return (account, slot, placeholder, .failure(error))
                    }
                }
            }
            for await (account, slot, fallback, outcome) in group {
                guard accepts(.codex, epoch: epoch),
                      Prefs.shared.isCodexAccountEnabled(fallback.accountKey) else { continue }
                switch outcome {
                case .success(var usage):
                    recordAttempt(.codex, error: nil)
                    applyCodexAccountMetadata(account, to: &usage)
                    commitResult(usage, slot: slot)
                    lastSuccessfulRefresh = dependencies.now()
                    backoffStep[slot] = nil
                    backoffUntil[slot] = nil
                case .failure(let error):
                    if error is CancellationError || (error as? URLError)?.code == .cancelled { continue }
                    recordAttempt(.codex, error: error)
                    var previous = results[slot] ?? fallback
                    applyCodexAccountMetadata(account, to: &previous)
                    if let typed = error as? ProviderError {
                        applyFailure(slot: slot, provider: .codex, existing: previous, error: typed)
                    } else {
                        var failed = previous
                        failed.error = error.localizedDescription
                        failed.needsLogin = false
                        failed.lastAttemptAt = dependencies.now()
                        commitResult(failed, slot: slot)
                    }
                }
            }
        }
    }

    private enum GeminiFetchOutcome {
        case success(ProviderUsage)
        case providerError(ProviderError)
        case otherError(Error)
    }

    private func refreshGemini(epoch: Int) async {
        let includeKeyring = Prefs.shared.readAiswKeyringProfiles
        let isolateCliSlot = Prefs.shared.isolateGeminiCliSwitch
        let discover = dependencies.geminiDiscovery
        let discovery = await BlockingDiscovery.run {
            let id = PerfMetrics.begin("Discovery")
            defer { PerfMetrics.end("Discovery", id) }
            PerfMetrics.count("geminiDiscovery")
            return discover(includeKeyring, isolateCliSlot)
        }
        guard accepts(.gemini, epoch: epoch),
              Prefs.shared.readAiswKeyringProfiles == includeKeyring,
              Prefs.shared.isolateGeminiCliSwitch == isolateCliSlot else { return }
        let paths = Dictionary(uniqueKeysWithValues: discovery.accounts.map {
            (GeminiProvider.placeholder($0).slotID, $0.secretPath)
        })
        let excluded = geminiPolicyExcluded(discovery, includeKeyring: includeKeyring)
        guard let stale = await retainMissingAccounts(.gemini, discovered: paths, policyExcluded: excluded, epoch: epoch) else { return }
        if !stale.isEmpty { recordAttempt(.gemini, error: ProviderError.noCredentials("Gemini")) }
        if geminiDiscovery != discovery { geminiDiscovery = discovery }
        let wanted = discovery.accounts.filter { Prefs.shared.isGeminiAccountEnabled($0.accountKey) }
        let wantedIDs = Set(wanted.map(\.accountKey))

        if discovery.accounts.isEmpty {
            for key in Array(results.keys) where key.hasPrefix("gemini:") && !stale.contains(key) {
                commitResult(nil, slot: key)
                backoffUntil[key] = nil
                backoffStep[key] = nil
            }
            if stale.isEmpty { await refreshSingleSlot(.gemini, epoch: epoch) }
            return
        }

        commitResult(nil, slot: ProviderID.gemini.rawValue)
        backoffUntil[ProviderID.gemini.rawValue] = nil
        backoffStep[ProviderID.gemini.rawValue] = nil
        for key in Array(results.keys) {
            guard results[key]?.provider == .gemini else { continue }
            let accountKey = results[key]?.accountKey ?? ""
            if (accountKey.isEmpty || !wantedIDs.contains(accountKey)) && !stale.contains(key) {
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

        await fetchGeminiAccounts(wanted, respectBackoff: true, epoch: epoch)
    }

    private func performSyncGeminiFromDisk(epoch: Int, confirming target: GeminiAccount? = nil) async {
        let includeKeyring = Prefs.shared.readAiswKeyringProfiles
        let isolateCliSlot = Prefs.shared.isolateGeminiCliSwitch
        let discover = dependencies.geminiDiscovery
        let discovery = await BlockingDiscovery.run {
            let id = PerfMetrics.begin("Discovery")
            defer { PerfMetrics.end("Discovery", id) }
            PerfMetrics.count("geminiDiscovery")
            return discover(includeKeyring, isolateCliSlot)
        }
        guard accepts(.gemini, epoch: epoch),
              Prefs.shared.readAiswKeyringProfiles == includeKeyring,
              Prefs.shared.isolateGeminiCliSwitch == isolateCliSlot else { return }
        let paths = Dictionary(uniqueKeysWithValues: discovery.accounts.map {
            (GeminiProvider.placeholder($0).slotID, $0.secretPath)
        })
        let excluded = geminiPolicyExcluded(discovery, includeKeyring: includeKeyring)
        guard let stale = await retainMissingAccounts(.gemini, discovered: paths, policyExcluded: excluded, epoch: epoch) else { return }
        if !stale.isEmpty { recordAttempt(.gemini, error: ProviderError.noCredentials("Gemini")) }

        let previous = geminiDiscovery
        let prevByKey = Dictionary(uniqueKeysWithValues: previous.accounts.map { ($0.accountKey, $0) })

        if discovery.accounts.isEmpty {
            let hadAccounts = !previous.accounts.isEmpty || results.keys.contains(where: { $0.hasPrefix("gemini:") })
            for key in Array(results.keys) where key.hasPrefix("gemini:") && !stale.contains(key) {
                commitResult(nil, slot: key)
                backoffUntil[key] = nil
                backoffStep[key] = nil
            }
            if geminiDiscovery != discovery { geminiDiscovery = discovery }
            if target == nil && hadAccounts && stale.isEmpty {
                await refreshSingleSlot(.gemini, epoch: epoch)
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
            if (accountKey.isEmpty || !wantedIDs.contains(accountKey)) && !stale.contains(key) {
                commitResult(nil, slot: key)
                backoffUntil[key] = nil
                backoffStep[key] = nil
            }
        }
        for key in Array(backoffUntil.keys) where key.hasPrefix("gemini:") {
            let acctKey = String(key.dropFirst("gemini:".count))
            if !wantedIDs.contains(acctKey) && !stale.contains(key) {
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

            let verify = target.map { discovery.selected($0) && !discovery.liveMismatch
                && $0.accountKey == account.accountKey && account.isActive } ?? false
            if verify || credsChanged || missingResult {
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
        if let target, !discovery.selected(target) || discovery.liveMismatch { return }
        if !toFetch.isEmpty {
            await fetchGeminiAccounts(toFetch, respectBackoff: false, epoch: epoch)
        }
    }

    private func fetchGeminiAccounts(_ accounts: [GeminiAccount], respectBackoff: Bool = true, epoch: Int) async {
        guard !accounts.isEmpty else { return }
        let includeKeyring = Prefs.shared.readAiswKeyringProfiles
        let isolateCliSlot = Prefs.shared.isolateGeminiCliSwitch
        let now = dependencies.now()
        let eligible: [(GeminiAccount, String)] = accounts.compactMap { account in
            let slot = GeminiProvider.placeholder(account).slotID
            if respectBackoff, let until = backoffUntil[slot], now < until { return nil }
            return (account, slot)
        }
        guard !eligible.isEmpty else { return }

        await withTaskGroup(of: (GeminiAccount, String, GeminiFetchOutcome).self) { group in
            for (account, slot) in eligible {
                let providerGate = geminiFetchGate, globalGate = globalFetchGate
                let fetch = dependencies.geminiFetch
                group.addTask {
                    do {
                        let usage = try await providerGate.run {
                            try await globalGate.run {
                                guard await self.accepts(.gemini, epoch: epoch) else { throw CancellationError() }
                                return try await fetch(account, includeKeyring, isolateCliSlot)
                            }
                        }
                        return (account, slot, .success(usage))
                    } catch let error as ProviderError {
                        return (account, slot, .providerError(error))
                    } catch {
                        return (account, slot, .otherError(error))
                    }
                }
            }
            for await (account, slot, outcome) in group {
                guard accepts(.gemini, epoch: epoch), Prefs.shared.isGeminiAccountEnabled(account.accountKey),
                      Prefs.shared.readAiswKeyringProfiles == includeKeyring,
                      Prefs.shared.isolateGeminiCliSwitch == isolateCliSlot else { continue }
                switch outcome {
                case .success(var usage):
                    guard (usage.accountKey.isEmpty || usage.accountKey == account.accountKey),
                          usage.accountEmail == nil || account.email == nil ||
                            usage.accountEmail?.lowercased() == account.email?.lowercased() else {
                        applyGeminiOtherFailure(account: account, slot: slot,
                            message: Loc.tr("gemini.cli.different", Prefs.shared.language))
                        continue
                    }
                    recordAttempt(.gemini, error: nil)
                    applyAccountMetadata(account, to: &usage)
                    commitResult(usage, slot: slot)
                    lastSuccessfulRefresh = dependencies.now()
                    backoffStep[slot] = nil
                    backoffUntil[slot] = nil
                case .providerError(let error):
                    recordAttempt(.gemini, error: error)
                    applyGeminiFailure(account: account, slot: slot, providerError: error)
                case .otherError(let error):
                    if error is CancellationError || (error as? URLError)?.code == .cancelled { continue }
                    recordAttempt(.gemini, error: error)
                    applyGeminiOtherFailure(account: account, slot: slot, message: error.localizedDescription)
                }
            }
        }
    }

    /// 套用 Gemini 單帳號失敗（保留既有 buckets 與 plan，只更新 metadata、error 與 lastAttemptAt）。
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
        existing.needsLogin = false
        existing.lastAttemptAt = dependencies.now()
        commitResult(existing, slot: slot)
    }

    private func applyCodexAccountMetadata(_ account: CodexAccount, to usage: inout ProviderUsage) {
        usage.accountKey = account.accountKey
        usage.accountLabel = account.displayLabel
        if let email = account.email, !email.isEmpty {
            usage.accountEmail = email
        }
        usage.isActiveAccount = account.isDefault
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
        var next = results.filter { $0.value.provider != p }
        next[p.rawValue] = .empty(p)
        commitResults(next)
        let prefix = p.rawValue + ":"
        credentialPathsBySlot = credentialPathsBySlot.filter { !$0.key.hasPrefix(prefix) }
        missingObservations = missingObservations.filter { !$0.key.hasPrefix(prefix) }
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
        armedResetDeadlines[p] = nil
        if scheduledResetProviders.contains(p) || scheduledResetTarget?.provider == p {
            cancelResetWakeup()
        }
        scheduleNextResetWakeupIfNeeded()
    }

    private func applyFailure(slot: String, provider: ProviderID, existing: ProviderUsage, error: ProviderError) {
        let now = dependencies.now()
        if case .rateLimited = error {
            let step = min((backoffStep[slot] ?? 300) * 2, 3600)
            backoffStep[slot] = step
            backoffUntil[slot] = now.addingTimeInterval(step)
        }
        if !isFixture { MaintenanceNotifier.notifyIfNeeded(provider: provider, error: error) }
        var cur = existing
        cur.error = error.errorDescription
        cur.lastAttemptAt = now
        switch error {
        case .tokenExpired, .http(401): cur.needsLogin = true
        default: cur.needsLogin = false
        }
        commitResult(cur, slot: slot)
    }

    /// Only accepted data reconciles preferences; reads/rendering are pure.
    private func commitResults(_ next: [String: ProviderUsage]) {
        guard next != results else { return }
        for (slot, usage) in next where usage.error == nil {
            let previous = results[slot]
            let keys = usage.buckets.map { ($0.key, $0.defaultOn) }
            let oldKeys = previous?.buckets.map { ($0.key, $0.defaultOn) } ?? []
            if previous == nil || previous?.error != nil || !keys.elementsEqual(oldKeys, by: { $0.0 == $1.0 && $0.1 == $1.1 }) {
                Prefs.shared.reconcileBuckets(slotID: slot, buckets: usage.buckets)
            }
        }
        results = next
        PerfMetrics.count("resultsCommit")
        scheduleNextResetWakeupIfNeeded()
    }

    private func commitResult(_ incoming: ProviderUsage?, slot: String) {
        var usage = incoming
        if usage?.error == nil, let updated = usage?.updatedAt {
            usage?.lastAttemptAt = updated
            usage?.needsLogin = false
        }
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
                out.append(contentsOf: quotaPolicy(at: dependencies.now()).ordered(items, visible: enabledBuckets(for:)))
            } else if let usage = items.first {
                out.append(usage)
            }
        }
        return out
    }

    func quotaPolicy(at now: Date) -> GeminiQuotaPolicy {
        GeminiQuotaPolicy(order: Prefs.shared.geminiSortOrder, now: now,
                          interval: Prefs.shared.pollInterval,
                          selectedKey: geminiDiscovery.accounts.first(where: \.isActive)?.accountKey,
                          mismatch: geminiDiscovery.liveMismatch)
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
            if usage.isActiveAccount || usage.accountLabel == "default" || usage.accountKey.isEmpty { return (0, "") }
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

    var activeWatcherFDCountForTest: Int {
        (aiswWatcher?.watchedPathCountForTest ?? 0)
            + (grokBotWatcher?.watchedPathCountForTest ?? 0)
            + (codexWatcher?.watchedPathCountForTest ?? 0)
    }

    func attachCodexWatcherForTest(_ watcher: CodexStoreWatcher?) {
        codexWatcher = watcher
    }

    /// 解析目前「使用中」的已啟用 Gemini 帳號：
    /// 1) `isActiveAccount`（或符合 `geminiDiscovery` 之 active accountKey）
    /// 2) `isLiveAccount`
    /// 3) `orderedUsages()` 第一筆已啟用 Gemini 項目
    func activeGeminiUsage() -> ProviderUsage? {
        guard Prefs.shared.isProviderEnabled(.gemini) else { return nil }
        let slots = usages(for: .gemini).filter { usage in
            usage.accountKey.isEmpty || Prefs.shared.isGeminiAccountEnabled(usage.accountKey)
        }
        guard !slots.isEmpty else { return nil }
        let discoveryActiveKey = geminiDiscovery.accounts.first(where: \.isActive)?.accountKey
        if let active = slots.first(where: {
            $0.isActiveAccount || (!$0.accountKey.isEmpty && $0.accountKey == discoveryActiveKey)
        }) {
            return active
        }
        if let live = slots.first(where: \.isLiveAccount) {
            return live
        }
        return slots[0]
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
                    if p == .gemini && Prefs.shared.menuProvider == Self.activeGeminiMenuID {
                        out.append(MenuSource(id: Self.activeGeminiMenuID, title: Loc.tr("menu.gemini.active", lang)))
                    }
                    out.append(MenuSource(id: p.rawValue, title: p.displayName))
                } else {
                    if p == .gemini {
                        out.append(MenuSource(id: Self.activeGeminiMenuID, title: Loc.tr("menu.gemini.active", lang)))
                    }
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
            let included = geminiSlotsForMenuAll()
            return results.values
                .filter { $0.provider != .gemini || included.contains($0.slotID) }
                .flatMap { enabledBuckets(for: $0) }
                .map(\.usedPercent)
                .max()
        } else if prefs.menuProvider.hasPrefix("codex:") || prefs.menuProvider.hasPrefix("gemini:"),
                  let usage = menuTargetUsage(for: prefs.menuProvider) {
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
        guard let secs = Prefs.shared.pollInterval.seconds else { return nil }
        if let timerFire = scheduledTimerNextFireAt, scheduledTimerInterval == Prefs.shared.pollInterval {
            return timerFire
        }
        guard let last = lastRefresh else { return nil }
        return last.addingTimeInterval(secs)
    }

    // MARK: - Reset-Boundary Wakeup (OPT-04)

    func setBackoffForTest(slot: String, until: Date?) {
        backoffUntil[slot] = until
    }

    func recordResetTriggerForTest(provider: ProviderID, at date: Date) {
        lastResetTriggeredAt[provider] = date
    }

    var currentSleepingResetTaskForTest: Task<Void, Never>? {
        resetRefreshTask
    }

    func awaitActiveResetExecutionsForTest() async {
        let runningTasks = Array(activeResetExecutionTasks.values)
        for task in runningTasks {
            await task.value
        }
    }

    func awaitResetRefreshTaskForTest() async {
        let sleepingTask = resetRefreshTask
        let runningTasks = Array(activeResetExecutionTasks.values)
        await sleepingTask?.value
        for task in runningTasks {
            await task.value
        }
    }

    private func cancelResetWakeup() {
        resetRefreshTask?.cancel()
        resetRefreshTask = nil
        scheduledResetID = nil
        scheduledResetTarget = nil
        scheduledResetProviders.removeAll()
    }

    /// 「全部最高」與重置排程共用同一份名單。已有選擇時不把備用帳號當成主力。
    private func geminiSlotsForMenuAll() -> Set<String> {
        let prefs = Prefs.shared
        guard prefs.isProviderEnabled(.gemini), switchingGeminiProfile == nil,
              !geminiDiscovery.liveMismatch else { return [] }
        let slots = results.values.filter {
            $0.provider == .gemini && ($0.accountKey.isEmpty || prefs.isGeminiAccountEnabled($0.accountKey))
        }
        let activeKey = geminiDiscovery.accounts.first(where: \.isActive)?.accountKey
        let selected = geminiDiscovery.aiswActiveProfile
        let primary = slots.filter { slot in
            if let selected, !selected.isEmpty { return slot.aiswProfileName == selected }
            if let activeKey { return slot.accountKey == activeKey }
            return slot.isActiveAccount || slot.isLiveAccount
        }
        let fallback = selected?.isEmpty != false && activeKey == nil && primary.isEmpty
        return Set((fallback ? slots : primary).filter { $0.error == nil }.map(\.slotID))
    }

    private func menuTargetUsage(for mp: String) -> ProviderUsage? {
        guard mp == Self.activeGeminiMenuID else { return results[mp] }
        guard let usage = activeGeminiUsage(), geminiSlotsForMenuAll().contains(usage.slotID) else { return nil }
        return usage
    }

    private struct MenuBarDriverSnapshot {
        enum Mode {
            case none
            case all(includedGeminiSlots: Set<String>, maxPercent: Double)
            case singleSlot(slotID: String, requiredBucketKey: String?, maxPercent: Double)
            case provider(provider: ProviderID, requiredBucketKey: String?, maxPercent: Double)
        }
        let mode: Mode

        func drives(_ bucket: UsageBucket, usage: ProviderUsage) -> Bool {
            guard bucket.usedPercent > 0 else { return false }
            switch mode {
            case .none:
                return false
            case .all(let includedGeminiSlots, let maxPercent):
                if usage.provider == .gemini, !includedGeminiSlots.contains(usage.slotID) {
                    return false
                }
                return bucket.usedPercent == maxPercent
            case .singleSlot(let slotID, let requiredKey, let maxPercent):
                guard usage.slotID == slotID else { return false }
                if let requiredKey { return bucket.key == requiredKey }
                return bucket.usedPercent == maxPercent
            case .provider(let p, let requiredKey, let maxPercent):
                guard usage.provider == p else { return false }
                if let requiredKey { return bucket.key == requiredKey }
                return bucket.usedPercent == maxPercent
            }
        }
    }

    private func makeMenuBarDriverSnapshot() -> MenuBarDriverSnapshot {
        let prefs = Prefs.shared
        let mp = prefs.menuProvider
        if mp == "all" {
            let restrictedGeminiSlots = geminiSlotsForMenuAll()
            var maxPct: Double? = nil
            for usage in results.values {
                guard prefs.isProviderEnabled(usage.provider) else { continue }
                if usage.provider == .codex, !usage.accountKey.isEmpty, !prefs.isCodexAccountEnabled(usage.accountKey) { continue }
                if usage.provider == .gemini {
                    if !usage.accountKey.isEmpty, !prefs.isGeminiAccountEnabled(usage.accountKey) { continue }
                    if !restrictedGeminiSlots.contains(usage.slotID) { continue }
                }
                for b in enabledBuckets(for: usage) {
                    if maxPct == nil || b.usedPercent > maxPct! {
                        maxPct = b.usedPercent
                    }
                }
            }
            guard let maxPct, maxPct > 0 else { return MenuBarDriverSnapshot(mode: .none) }
            return MenuBarDriverSnapshot(mode: .all(includedGeminiSlots: restrictedGeminiSlots, maxPercent: maxPct))
        } else if mp.hasPrefix("codex:") || mp.hasPrefix("gemini:") {
            guard let target = menuTargetUsage(for: mp) else { return MenuBarDriverSnapshot(mode: .none) }
            let enabled = enabledBuckets(for: target)
            guard !enabled.isEmpty else { return MenuBarDriverSnapshot(mode: .none) }
            if !prefs.menuBucketKey.isEmpty, enabled.contains(where: { $0.key == prefs.menuBucketKey }) {
                return MenuBarDriverSnapshot(mode: .singleSlot(slotID: target.slotID, requiredBucketKey: prefs.menuBucketKey, maxPercent: 0))
            }
            guard let maxPct = enabled.map(\.usedPercent).max(), maxPct > 0 else { return MenuBarDriverSnapshot(mode: .none) }
            return MenuBarDriverSnapshot(mode: .singleSlot(slotID: target.slotID, requiredBucketKey: nil, maxPercent: maxPct))
        } else if let p = ProviderID(rawValue: mp) {
            guard prefs.isProviderEnabled(p) else { return MenuBarDriverSnapshot(mode: .none) }
            var slots: [ProviderUsage] = []
            for usage in results.values where usage.provider == p {
                if p == .codex, !usage.accountKey.isEmpty, !prefs.isCodexAccountEnabled(usage.accountKey) { continue }
                if p == .gemini, !usage.accountKey.isEmpty, !prefs.isGeminiAccountEnabled(usage.accountKey) { continue }
                slots.append(usage)
            }
            let allBuckets = slots.flatMap { enabledBuckets(for: $0) }
            guard !allBuckets.isEmpty else { return MenuBarDriverSnapshot(mode: .none) }
            let multi = (p == .codex || p == .gemini) && slots.count > 1
            if !multi, !prefs.menuBucketKey.isEmpty, allBuckets.contains(where: { $0.key == prefs.menuBucketKey }) {
                return MenuBarDriverSnapshot(mode: .provider(provider: p, requiredBucketKey: prefs.menuBucketKey, maxPercent: 0))
            }
            guard let maxPct = allBuckets.map(\.usedPercent).max(), maxPct > 0 else { return MenuBarDriverSnapshot(mode: .none) }
            return MenuBarDriverSnapshot(mode: .provider(provider: p, requiredBucketKey: nil, maxPercent: maxPct))
        }
        return MenuBarDriverSnapshot(mode: .none)
    }

    private func routineNextRefreshDate(now currentNow: Date, interval: PollInterval) -> Date? {
        guard let secs = interval.seconds else { return nil }
        if let timerFire = scheduledTimerNextFireAt,
           scheduledTimerInterval == interval {
            return timerFire
        }
        if timer == nil, scheduledTimerInterval == nil, let last = lastRefresh {
            return last.addingTimeInterval(secs)
        }
        return nil
    }

    private func eligibleResetFireDatesByProvider(
        now currentNow: Date,
        interval: PollInterval,
        includeArmedOverdue: Bool
    ) -> (fireDates: [ProviderID: Date], armedDeadlines: [ProviderID: Set<Date>]) {
        guard interval != .manual else { return ([:], [:]) }
        let routineNext = routineNextRefreshDate(now: currentNow, interval: interval)
        var lazyDriverSnapshot: MenuBarDriverSnapshot? = nil

        var earliestFireByProvider: [ProviderID: Date] = [:]
        var deadlinesByProvider: [ProviderID: Set<Date>] = [:]

        for (slot, usage) in results {
            let p = usage.provider
            guard p != .grokBot, Prefs.shared.isProviderEnabled(p) else { continue }
            if (inFlightResetCounts[p] ?? 0) > 0 { continue }
            if p == .codex, !usage.accountKey.isEmpty, !Prefs.shared.isCodexAccountEnabled(usage.accountKey) { continue }
            if p == .gemini, !usage.accountKey.isEmpty, !Prefs.shared.isGeminiAccountEnabled(usage.accountKey) { continue }
            if let until = backoffUntil[slot], until > currentNow { continue }

            let buckets = enabledBuckets(for: usage)
            for b in buckets {
                guard let resetsAt = b.resetsAt else { continue }
                let isFutureReset = resetsAt > currentNow
                let isArmedOverdue: Bool = {
                    guard includeArmedOverdue, !isFutureReset,
                          let armedSet = armedResetDeadlines[p],
                          armedSet.contains(where: { abs(resetsAt.timeIntervalSince($0)) < 0.001 }) else { return false }
                    if let lastTrig = lastResetTriggeredAt[p], lastTrig >= resetsAt {
                        return false
                    }
                    return true
                }()
                guard isFutureReset || isArmedOverdue else { continue }

                let qualifies: Bool
                if b.usedPercent >= 50 {
                    qualifies = true
                } else if b.usedPercent > 0 {
                    if lazyDriverSnapshot == nil {
                        lazyDriverSnapshot = makeMenuBarDriverSnapshot()
                    }
                    qualifies = lazyDriverSnapshot!.drives(b, usage: usage)
                } else {
                    qualifies = false
                }
                guard qualifies else { continue }

                var fireDate = resetsAt.addingTimeInterval(5.0)
                if isArmedOverdue && fireDate < currentNow {
                    fireDate = currentNow
                }
                if let lastTriggered = lastResetTriggeredAt[p], currentNow.timeIntervalSince(lastTriggered) < 60 {
                    fireDate = max(fireDate, lastTriggered.addingTimeInterval(60.0))
                }
                if let routineNext, routineNext > currentNow && fireDate >= routineNext {
                    continue
                }

                deadlinesByProvider[p, default: []].insert(resetsAt)
                if let cur = earliestFireByProvider[p] {
                    if fireDate < cur {
                        earliestFireByProvider[p] = fireDate
                    }
                } else {
                    earliestFireByProvider[p] = fireDate
                }
            }
        }
        return (earliestFireByProvider, deadlinesByProvider)
    }

    func nextResetWakeupCandidate(now: Date? = nil, pollIntervalOverride: PollInterval? = nil) -> (provider: ProviderID, fireDate: Date)? {
        let currentNow = now ?? dependencies.now()
        let interval = pollIntervalOverride ?? Prefs.shared.pollInterval
        let includeArmed = (!isFixture || allowResetWakeupInFixtureForTest) && !armedResetDeadlines.isEmpty
        let (earliestByProvider, _) = eligibleResetFireDatesByProvider(
            now: currentNow,
            interval: interval,
            includeArmedOverdue: includeArmed
        )
        guard let best = earliestByProvider.min(by: { a, b in
            if a.value != b.value { return a.value < b.value }
            return a.key.rawValue < b.key.rawValue
        }) else {
            return nil
        }
        return (provider: best.key, fireDate: best.value)
    }

    func scheduleNextResetWakeupIfNeeded(now: Date? = nil, pollIntervalOverride: PollInterval? = nil) {
        let interval = pollIntervalOverride ?? Prefs.shared.pollInterval
        if (isFixture && !allowResetWakeupInFixtureForTest) || interval == .manual {
            armedResetDeadlines.removeAll()
            cancelResetWakeup()
            return
        }
        let currentNow = now ?? dependencies.now()
        let (fireDates, resetDeadlines) = eligibleResetFireDatesByProvider(
            now: currentNow,
            interval: interval,
            includeArmedOverdue: true
        )
        // 同步維護已武裝的待重置期限集合：即使部分供應商正在執行補抓，也保留其尚未觸發之次一窗口與其他供應商的新啟用窗口。
        var nextArmed: [ProviderID: Set<Date>] = [:]
        for (p, rDates) in resetDeadlines where !rDates.isEmpty {
            nextArmed[p] = rDates
        }
        for (p, count) in inFlightResetCounts where count > 0 {
            if let remaining = armedResetDeadlines[p], !remaining.isEmpty {
                nextArmed[p] = remaining
            }
        }
        armedResetDeadlines = nextArmed

        guard let best = fireDates.min(by: { a, b in
            if a.value != b.value { return a.value < b.value }
            return a.key.rawValue < b.key.rawValue
        }) else {
            cancelResetWakeup()
            return
        }

        let dueBatch = Set(fireDates.compactMap { (p, fDate) -> ProviderID? in
            abs(fDate.timeIntervalSince(best.value)) < 1.0 ? p : nil
        })

        if let existing = scheduledResetTarget,
           resetRefreshTask != nil,
           existing.provider == best.key,
           scheduledResetProviders == dueBatch,
           abs(existing.fireDate.timeIntervalSince(best.value)) < 1.0 {
            return
        }
        cancelResetWakeup()
        let candidate = (provider: best.key, fireDate: best.value)
        let wakeupID = UUID()
        scheduledResetID = wakeupID
        scheduledResetTarget = candidate
        scheduledResetProviders = dueBatch
        let sleepOp = dependencies.sleepUntil
        let nowOp = dependencies.now
        resetRefreshTask = Task { @MainActor [weak self] in
            do {
                try await sleepOp(candidate.fireDate)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.scheduledResetID == wakeupID else { return }
            let runningSelfTask = self.resetRefreshTask
            self.scheduledResetID = nil
            self.scheduledResetTarget = nil
            self.scheduledResetProviders.removeAll()
            self.resetRefreshTask = nil
            guard (!self.isFixture || self.allowResetWakeupInFixtureForTest),
                  Prefs.shared.pollInterval != .manual else {
                self.armedResetDeadlines.removeAll()
                return
            }

            let wakeNow = nowOp()
            let (liveFireDates, _) = self.eligibleResetFireDatesByProvider(
                now: wakeNow,
                interval: Prefs.shared.pollInterval,
                includeArmedOverdue: true
            )
            let cutoff = max(wakeNow, candidate.fireDate).addingTimeInterval(1.0)
            let readyProviders = liveFireDates
                .filter { $0.value <= cutoff && Prefs.shared.isProviderEnabled($0.key) }
                .map(\.key)
                .sorted { $0.rawValue < $1.rawValue }

            guard !readyProviders.isEmpty else {
                self.scheduleNextResetWakeupIfNeeded()
                return
            }

            let triggerStamp = wakeNow
            for p in readyProviders {
                if let existingSet = self.armedResetDeadlines[p] {
                    let remaining = existingSet.filter { $0.addingTimeInterval(5.0) > cutoff }
                    self.armedResetDeadlines[p] = remaining.isEmpty ? nil : remaining
                }
                self.lastResetTriggeredAt[p] = triggerStamp
                self.inFlightResetCounts[p, default: 0] += 1
            }
            if let runningSelfTask {
                self.activeResetExecutionTasks[wakeupID] = runningSelfTask
            }
            var cleanedUpInFlight = false
            defer {
                if !cleanedUpInFlight {
                    self.clearResetInFlight(providers: readyProviders, wakeupID: wakeupID)
                }
            }

            // 立即為其他已啟用且待到期的供應商建立下一筆喚醒任務，避免被當前較慢的補抓請求拖延。
            self.scheduleNextResetWakeupIfNeeded(now: wakeNow)

            if readyProviders.count == 1 {
                await self.refresh(readyProviders[0])
            } else {
                await withTaskGroup(of: Void.self) { group in
                    for p in readyProviders {
                        group.addTask { await self.refresh(p) }
                    }
                }
            }
            // 必須先解除 inFlight 標記再重算排程，確保同一供應商餘下的次一窗口（如 5h 補抓完後的週窗口）能立即排入喚醒。
            cleanedUpInFlight = true
            self.clearResetInFlight(providers: readyProviders, wakeupID: wakeupID)
            guard !Task.isCancelled else { return }
            self.scheduleNextResetWakeupIfNeeded()
        }
    }

    private func clearResetInFlight(providers: [ProviderID], wakeupID: UUID) {
        for p in providers {
            if let c = inFlightResetCounts[p], c > 1 {
                inFlightResetCounts[p] = c - 1
            } else {
                inFlightResetCounts.removeValue(forKey: p)
            }
        }
        activeResetExecutionTasks[wakeupID] = nil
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
