import Foundation
import Combine

enum PollInterval: String, CaseIterable, Identifiable {
    case tenMin, thirtyMin, manual
    var id: String { rawValue }
    var seconds: TimeInterval? {
        switch self {
        case .tenMin:    return 600
        case .thirtyMin: return 1800
        case .manual:    return nil
        }
    }
    var locKey: String {
        switch self {
        case .tenMin:    return "interval.10m"
        case .thirtyMin: return "interval.30m"
        case .manual:    return "interval.manual"
        }
    }
}

enum GeminiSortOrder: String, CaseIterable, Identifiable {
    case weeklyReset, activeThenName, activeThenLowestUsage
    case geminiRemaining, argonRemaining, partnerRemaining

    var id: String { rawValue }
    var locKey: String {
        switch self {
        case .weeklyReset:           return "gemini.sort.weeklyReset"
        case .activeThenName:        return "gemini.sort.name"
        case .activeThenLowestUsage: return "gemini.sort.lowestUsage"
        case .geminiRemaining:       return "gemini.sort.gemini"
        case .argonRemaining:        return "gemini.sort.argon"
        case .partnerRemaining:      return "gemini.sort.partner"
        }
    }

    static func initial(saved: String?, selectedSinceUpdate: Bool) -> Self {
        guard let saved, let order = Self(rawValue: saved) else { return .weeklyReset }
        // 原本的綜合用量排序改為週重置。此後手動選回的偏好仍然保留。
        return order == .activeThenLowestUsage && !selectedSinceUpdate ? .weeklyReset : order
    }

    var model: String? {
        switch self {
        case .weeklyReset, .geminiRemaining: return "gemini"
        case .argonRemaining: return "argon"
        case .partnerRemaining: return "partner"
        default: return nil
        }
    }
}

enum AppearanceMode: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var locKey: String {
        switch self {
        case .system: return "pref.appearance.system"
        case .light:  return "pref.appearance.light"
        case .dark:   return "pref.appearance.dark"
        }
    }
}

/// 使用者偏好(語言、更新頻率、選單列顯示來源、各家要顯示哪些細項)。
@MainActor
final class Prefs: ObservableObject {
    static let shared = Prefs()
    private let d: UserDefaults
    let pollIntervalDidChange = PassthroughSubject<PollInterval, Never>()
    let resetInputsDidChange = PassthroughSubject<Void, Never>()

    @Published var language: AppLanguage {
        didSet { d.set(language.rawValue, forKey: "language") }
    }
    @Published var pollInterval: PollInterval {
        didSet {
            d.set(pollInterval.rawValue, forKey: "pollInterval")
            if pollInterval != oldValue {
                pollIntervalDidChange.send(pollInterval)
            }
        }
    }
    /// 選單列顯示哪一家:"all"(全部取最高)或 ProviderID 的 rawValue。
    @Published var menuProvider: String {
        didSet {
            d.set(menuProvider, forKey: "menuProvider")
            if menuProvider != oldValue {
                resetInputsDidChange.send()
            }
        }
    }
    /// 選單列顯示該家哪個 bucket 的 key;""=該家最高。
    @Published var menuBucketKey: String {
        didSet {
            d.set(menuBucketKey, forKey: "menuBucketKey")
            if menuBucketKey != oldValue {
                resetInputsDidChange.send()
            }
        }
    }
    /// 暫停讀取的 provider rawValue 清單。
    @Published private var disabledProviders: [String] {
        didSet {
            d.set(disabledProviders, forKey: "disabledProviders")
            if disabledProviders != oldValue {
                resetInputsDidChange.send()
            }
        }
    }
    /// 各家要顯示的 bucket key 清單(nil/未設 = 用各 bucket 的 defaultOn)。
    @Published private var enabled: [String: [String]] {
        didSet {
            if let data = try? JSONSerialization.data(withJSONObject: enabled) {
                d.set(data, forKey: "enabledBuckets")
            }
            if enabled != oldValue {
                resetInputsDidChange.send()
            }
        }
    }
    /// 各家曾經看過的 bucket key。用來分辨「API 新增的桶」vs「使用者親手關掉的桶」：
    /// 沒看過的新桶走 defaultOn（自動顯示），看過但不在 enabled 的維持關閉。
    /// 0.2.8 前沒有這個欄位，升級上來是空的 → 目前桶一律視為新桶顯示一次。
    @Published private var seenBuckets: [String: [String]] {
        didSet {
            if let data = try? JSONSerialization.data(withJSONObject: seenBuckets) {
                d.set(data, forKey: "seenBucketKeys")
            }
        }
    }
    /// Codex 方案旁的「重置 ×N · M/d」徽章；預設顯示。
    @Published var showCodexResetCredits: Bool {
        didSet { d.set(showCodexResetCredits, forKey: "showCodexResetCredits") }
    }
    /// 停用的 Codex accountKey（含多人 workspace 席位鍵）。空 = 發現到的帳號都讀。
    @Published private var disabledCodexAccounts: [String] {
        didSet {
            d.set(disabledCodexAccounts, forKey: "disabledCodexAccounts")
            if disabledCodexAccounts != oldValue {
                resetInputsDidChange.send()
            }
        }
    }
    /// 停用的 Gemini accountKey（email 或 aisw profile 名）。空 = 掃到的都讀。
    @Published private var disabledGeminiAccounts: [String] {
        didSet {
            d.set(disabledGeminiAccounts, forKey: "disabledGeminiAccounts")
            if disabledGeminiAccounts != oldValue {
                resetInputsDidChange.send()
            }
        }
    }
    /// 多帳號 Gemini（Antigravity）排序方式。
    @Published var geminiSortOrder: GeminiSortOrder {
        didSet {
            d.set(geminiSortOrder.rawValue, forKey: "geminiSortOrder")
            d.set(true, forKey: "didChooseGeminiOrderV2")
        }
    }
    /// 是否允許讀取 aisw 存在 macOS Keychain (`system_keyring`) 的 Antigravity profile。預設關閉，避免無故彈授權視窗。
    @Published var readAiswKeyringProfiles: Bool {
        didSet { d.set(readAiswKeyringProfiles, forKey: "readAiswKeyringProfiles") }
    }
    /// 切換／偵測 Antigravity 帳號時是否強制帶入 `AGY_UNIFIED_LOGIN=0`（只操作舊槽位 `gemini/antigravity` 供 `agy` CLI 使用，不動桌面版 `antigravity-unified`）。
    @Published var isolateGeminiCliSwitch: Bool {
        didSet { d.set(isolateGeminiCliSwitch, forKey: "isolateGeminiCliSwitch") }
    }
    /// 面板與偏好設定外觀：預設跟隨系統，可手動固定淺色或深色。
    @Published var appearanceMode: AppearanceMode {
        didSet { d.set(appearanceMode.rawValue, forKey: "appearanceMode") }
    }
    /// 多帳號 Gemini 時是否將非使用中且無錯誤的備用帳號精簡收折為單行微卡片（預設關閉）。
    @Published var compactIdleGeminiCards: Bool {
        didSet { d.set(compactIdleGeminiCards, forKey: "compactIdleGeminiCards") }
    }

    private init() {
        // Self-test processes must not write the installed app's preference domain.
        if CommandLine.arguments.contains(where: { $0.hasPrefix("--self-test") || $0 == "--render-preview" }) {
            d = UserDefaults(suiteName: "com.mike.usagemeter.tests." + UUID().uuidString)!
        } else if Bundle.main.bundleIdentifier == nil,
                  let appDefaults = UserDefaults(suiteName: "com.mike.usagemeter") {
            d = appDefaults
        } else {
            d = .standard
        }
        language = AppLanguage(rawValue: d.string(forKey: "language") ?? "") ?? .system
        pollInterval = PollInterval(rawValue: d.string(forKey: "pollInterval") ?? "") ?? .tenMin
        menuProvider = d.string(forKey: "menuProvider") ?? "all"
        menuBucketKey = d.string(forKey: "menuBucketKey") ?? ""
        disabledProviders = d.stringArray(forKey: "disabledProviders") ?? []
        if let data = d.data(forKey: "enabledBuckets"),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: [String]] {
            enabled = obj
        } else {
            enabled = [:]
        }
        if let data = d.data(forKey: "seenBucketKeys"),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: [String]] {
            seenBuckets = obj
        } else {
            seenBuckets = [:]
        }
        // 未寫過 key 時預設 true（維持 0.2.6 起的行為）
        if d.object(forKey: "showCodexResetCredits") == nil {
            showCodexResetCredits = true
        } else {
            showCodexResetCredits = d.bool(forKey: "showCodexResetCredits")
        }
        disabledCodexAccounts = d.stringArray(forKey: "disabledCodexAccounts") ?? []
        disabledGeminiAccounts = d.stringArray(forKey: "disabledGeminiAccounts") ?? []
        geminiSortOrder = .initial(saved: d.string(forKey: "geminiSortOrder"),
                                   selectedSinceUpdate: d.bool(forKey: "didChooseGeminiOrderV2"))
        readAiswKeyringProfiles = d.bool(forKey: "readAiswKeyringProfiles")
        isolateGeminiCliSwitch = d.bool(forKey: "isolateGeminiCliSwitch")
        appearanceMode = AppearanceMode(rawValue: d.string(forKey: "appearanceMode") ?? "") ?? .system
        compactIdleGeminiCards = d.bool(forKey: "compactIdleGeminiCards")
    }

    func isProviderEnabled(_ provider: ProviderID) -> Bool {
        !disabledProviders.contains(provider.rawValue)
    }

    func setProvider(_ provider: ProviderID, enabled isEnabled: Bool) {
        var set = Set(disabledProviders)
        if isEnabled { set.remove(provider.rawValue) } else { set.insert(provider.rawValue) }
        disabledProviders = Array(set).sorted()
        if !isEnabled, menuProvider == provider.rawValue
            || (provider == .codex && menuProvider.hasPrefix("codex:"))
            || (provider == .gemini && menuProvider.hasPrefix("gemini:")) {
            menuProvider = "all"
            menuBucketKey = ""
        }
    }

    func isCodexAccountEnabled(_ accountKey: String) -> Bool {
        guard !accountKey.isEmpty else { return true }
        return !disabledCodexAccounts.contains(accountKey)
    }

    func setCodexAccount(_ accountKey: String, enabled isEnabled: Bool) {
        guard !accountKey.isEmpty else { return }
        var set = Set(disabledCodexAccounts)
        if isEnabled { set.remove(accountKey) } else { set.insert(accountKey) }
        disabledCodexAccounts = Array(set).sorted()
        if !isEnabled, menuProvider == "codex:\(accountKey)" {
            menuProvider = "all"
            menuBucketKey = ""
        }
    }

    func isGeminiAccountEnabled(_ accountKey: String) -> Bool {
        guard !accountKey.isEmpty else { return true }
        return !disabledGeminiAccounts.contains(accountKey)
    }

    func setGeminiAccount(_ accountKey: String, enabled isEnabled: Bool) {
        guard !accountKey.isEmpty else { return }
        var set = Set(disabledGeminiAccounts)
        if isEnabled { set.remove(accountKey) } else { set.insert(accountKey) }
        disabledGeminiAccounts = Array(set).sorted()
        if !isEnabled, menuProvider != UsageStore.activeGeminiMenuID, menuProvider == "gemini:\(accountKey)" {
            menuProvider = "all"
            menuBucketKey = ""
        }
    }

    /// `codex:<accountId>:<seat>` 沒存過時依序回退 `codex:<accountId>` 與 `codex` 細項選擇。
    private func fallbackPrefsKeys(_ slotID: String) -> [String] {
        guard let firstColon = slotID.firstIndex(of: ":") else { return [] }
        let base = String(slotID[..<firstColon])
        let rest = slotID[slotID.index(after: firstColon)...]
        if base == ProviderID.codex.rawValue, let secondColon = rest.firstIndex(of: ":") {
            let workspaceSlot = "\(base):\(rest[..<secondColon])"
            return [workspaceSlot, base]
        }
        return [base]
    }

    private func firstSavedValue(in map: [String: [String]], for slotID: String) -> [String]? {
        if let direct = map[slotID] { return direct }
        for key in fallbackPrefsKeys(slotID) {
            if let fallback = map[key] { return fallback }
        }
        return nil
    }

    /// 該家目前實際啟用的 bucket key 集合(沒存過就用 defaultOn)。
    /// 未證實完整 schema 的回應保留歷史選擇；不因暫時缺桶重置偏好。
    /// 部分重疊時沿用舊選擇，但「沒看過的新桶」走 defaultOn（例如 0.2.8 新增的 Gemini 週額度），
    /// 避免 fallback 時代存下的舊子集把新桶永久隱藏；使用者親手關掉的（看過但不在存檔）維持關閉。
    func effectiveEnabled(_ provider: String, buckets: [UsageBucket]) -> Set<String> {
        guard !buckets.isEmpty else { return [] }
        let available = Set(buckets.map(\.key))
        let seen = Set(firstSavedValue(in: seenBuckets, for: provider) ?? [])
        let defaults = Set(buckets.filter { $0.defaultOn }.map(\.key))
        guard let saved = firstSavedValue(in: enabled, for: provider) else { return defaults }
        guard !saved.isEmpty else { return [] }
        return Set(saved).intersection(available).union(available.subtracting(seen).intersection(defaults))
    }

    /// Unknown/partial schemas must never discard historical choices. Only a caller
    /// with affirmative full-schema evidence may request destructive migration.
    func reconcileBuckets(slotID: String, buckets: [UsageBucket], authoritativeSchemaChange: Bool = false) {
        guard !buckets.isEmpty else { return }
        let hasFallbacks = !fallbackPrefsKeys(slotID).isEmpty
        let available = Set(buckets.map(\.key))
        let seen = Set(firstSavedValue(in: seenBuckets, for: slotID) ?? [])
        let defaults = Set(buckets.filter { $0.defaultOn }.map(\.key))
        if let prior = firstSavedValue(in: enabled, for: slotID), !prior.isEmpty {
            let saved = Set(prior)
            let next: Set<String>
            if authoritativeSchemaChange && saved.isDisjoint(with: available) && !defaults.isEmpty {
                next = defaults
            } else {
                next = saved.union(available.subtracting(seen).intersection(defaults))
            }
            // Do not turn a temporary response into an explicit "all off".
            if !next.isEmpty && (next != saved || (enabled[slotID] == nil && hasFallbacks)) {
                enabled[slotID] = next.sorted()
                PerfMetrics.count("prefsWrite")
            }
        }
        let nextSeen = seen.union(available)
        if nextSeen != seen || seenBuckets[slotID] == nil {
            seenBuckets[slotID] = nextSeen.sorted()
            PerfMetrics.count("prefsWrite")
        }
    }

    func isOn(_ provider: String, _ key: String, buckets: [UsageBucket]) -> Bool {
        effectiveEnabled(provider, buckets: buckets).contains(key)
    }

    func toggle(_ provider: String, _ key: String, on: Bool, buckets: [UsageBucket]) {
        guard !buckets.isEmpty else { return }
        reconcileBuckets(slotID: provider, buckets: buckets)
        var set = Set(firstSavedValue(in: enabled, for: provider) ?? [])
            .union(effectiveEnabled(provider, buckets: buckets))
        if on { set.insert(key) } else { set.remove(key) }
        let next = set.sorted()
        if enabled[provider] != next {
            enabled[provider] = next
            PerfMetrics.count("prefsWrite")
        }
    }

    /// 測試用快照(避免 self-test 弄髒使用者偏好)。
    struct Snapshot {
        var language: AppLanguage
        var pollInterval: PollInterval
        var menuProvider: String
        var menuBucketKey: String
        var disabledProviders: [String]
        var enabled: [String: [String]]
        var seenBuckets: [String: [String]]
        var showCodexResetCredits: Bool
        var disabledCodexAccounts: [String]
        var disabledGeminiAccounts: [String]
        var geminiSortOrder: GeminiSortOrder
        var readAiswKeyringProfiles: Bool
        var isolateGeminiCliSwitch: Bool
        var appearanceMode: AppearanceMode
        var compactIdleGeminiCards: Bool
    }

    func snapshotForTest() -> Snapshot {
        Snapshot(language: language, pollInterval: pollInterval,
                 menuProvider: menuProvider, menuBucketKey: menuBucketKey,
                 disabledProviders: disabledProviders, enabled: enabled,
                 seenBuckets: seenBuckets,
                 showCodexResetCredits: showCodexResetCredits,
                 disabledCodexAccounts: disabledCodexAccounts,
                 disabledGeminiAccounts: disabledGeminiAccounts,
                 geminiSortOrder: geminiSortOrder,
                 readAiswKeyringProfiles: readAiswKeyringProfiles,
                 isolateGeminiCliSwitch: isolateGeminiCliSwitch,
                 appearanceMode: appearanceMode,
                 compactIdleGeminiCards: compactIdleGeminiCards)
    }

    func restoreForTest(_ s: Snapshot) {
        language = s.language
        pollInterval = s.pollInterval
        menuProvider = s.menuProvider
        menuBucketKey = s.menuBucketKey
        disabledProviders = s.disabledProviders
        enabled = s.enabled
        seenBuckets = s.seenBuckets
        showCodexResetCredits = s.showCodexResetCredits
        disabledCodexAccounts = s.disabledCodexAccounts
        disabledGeminiAccounts = s.disabledGeminiAccounts
        geminiSortOrder = s.geminiSortOrder
        readAiswKeyringProfiles = s.readAiswKeyringProfiles
        isolateGeminiCliSwitch = s.isolateGeminiCliSwitch
        appearanceMode = s.appearanceMode
        compactIdleGeminiCards = s.compactIdleGeminiCards
    }

    /// 測試用:啟用全部 provider,並覆寫各家顯示的 bucket keys。
    /// seen 預設等於顯示的 keys（「只看過這些」）；要模擬「看過全部再關掉幾個」時請傳完整集合。
    func applyTestDisplay(enabledProviders: [ProviderID], buckets: [ProviderID: [String]],
                          seen: [ProviderID: [String]]? = nil,
                          geminiSortOrder: GeminiSortOrder = .activeThenName,
                          readAiswKeyringProfiles: Bool = false,
                          isolateGeminiCliSwitch: Bool = false,
                          compactIdleGeminiCards: Bool = false) {
        disabledCodexAccounts = []
        disabledGeminiAccounts = []
        self.geminiSortOrder = geminiSortOrder
        self.readAiswKeyringProfiles = readAiswKeyringProfiles
        self.isolateGeminiCliSwitch = isolateGeminiCliSwitch
        self.compactIdleGeminiCards = compactIdleGeminiCards
        disabledProviders = ProviderID.allCases
            .filter { !enabledProviders.contains($0) }
            .map(\.rawValue)
        var next: [String: [String]] = [:]
        for (p, keys) in buckets { next[p.rawValue] = keys }
        enabled = next
        var nextSeen: [String: [String]] = [:]
        for (p, keys) in (seen ?? buckets) { nextSeen[p.rawValue] = keys }
        seenBuckets = nextSeen
    }
}

/// 重置倒數的共用格式:>1 天用「6d22h」、>1 小時用「3h03m」、否則「45m」。
func formatReset(_ date: Date?, lang: AppLanguage, glyph: Bool = true, now: Date = Date()) -> String {
    guard let date else { return "" }
    let prefix = glyph ? "↻" : ""
    let secs = Int(date.timeIntervalSince(now))
    if secs <= 0 { return prefix + Loc.tr("reset.now", lang) }
    let dys = secs / 86400
    let h = (secs % 86400) / 3600
    let m = (secs % 3600) / 60
    if dys >= 1 { return "\(prefix)\(dys)d\(h)h" }
    if h >= 1 { return "\(prefix)\(h)h\(String(format: "%02d", m))m" }
    return "\(prefix)\(m)m"
}

/// 絕對重置時刻（tooltip 用）：今天 →「今天 23:29」、明天 →「明天 09:00」、其他 →「12/08（一）14:30」。
func formatAbsoluteReset(_ date: Date?, lang: AppLanguage, now: Date = Date(),
                         calendar: Calendar = .current) -> String {
    guard let date else { return "" }
    let resolved = Loc.resolve(lang)
    let timeFmt = DateFormatter()
    timeFmt.calendar = calendar
    timeFmt.dateFormat = "HH:mm"
    let hm = timeFmt.string(from: date)

    if calendar.isDate(date, inSameDayAs: now) {
        return "\(Loc.tr("date.today", lang)) \(hm)"
    }
    if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
       calendar.isDate(date, inSameDayAs: tomorrow) {
        return "\(Loc.tr("date.tomorrow", lang)) \(hm)"
    }

    let dayFmt = DateFormatter()
    dayFmt.calendar = calendar
    switch resolved {
    case .zhHant:
        dayFmt.locale = Locale(identifier: "zh_Hant_TW")
        dayFmt.dateFormat = "MM/dd（EEEEE）HH:mm"
    case .ja:
        dayFmt.locale = Locale(identifier: "ja_JP")
        dayFmt.dateFormat = "MM/dd(E) HH:mm"
    case .en, .system:
        dayFmt.locale = Locale(identifier: "en_US_POSIX")
        dayFmt.dateFormat = "MMM d (EEE) HH:mm"
    }
    return dayFmt.string(from: date)
}
