import Foundation

/// 一個用量「桶」:可能是 5 小時窗、7 天窗、某個 Claude 子限額,或 Gemini 家族池(Gemini / Opus·GPT)。
struct UsageBucket: Equatable, Identifiable {
    var key: String           // 穩定識別碼(供勾選用),例:"5h"、"design"、"gemini-3-flash"
    var label: String         // 顯示字串(可為 localization key 或字面值)
    var usedPercent: Double    // 0...100
    var resetsAt: Date?
    var defaultOn: Bool = true // 首次預設是否顯示
    /// 此額度窗口的總長度（秒）；未知時為 nil（UI 不畫時間節奏刻度，不猜測）。
    var windowSeconds: TimeInterval? = nil
    var id: String { key }

    /// 此窗口已經過的時間比例（0...1）；無重置時間或未知窗口長度時回傳 nil。
    func elapsedFraction(now: Date = Date()) -> Double? {
        guard let resetsAt, let windowSeconds, windowSeconds > 0 else { return nil }
        let remaining = resetsAt.timeIntervalSince(now)
        let elapsed = 1.0 - (remaining / windowSeconds)
        return min(max(elapsed, 0.0), 1.0)
    }
}

enum ProviderID: String, CaseIterable, Identifiable {
    case claude, codex, gemini, grok, grokBot
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .claude:  return "Claude"
        case .codex:   return "Codex"
        case .gemini:  return "Gemini"
        case .grok:    return "Grok"
        case .grokBot: return "Grok Bot"
        }
    }
}

/// 本機一個獨立的 Codex ChatGPT 帳號席位（依 workspace `account_id` + 個人席位去重）。
struct CodexAccount: Equatable {
    /// 偏好設定與 `UsageStore` slot 的穩定唯一鍵（多人共用 Team/Business workspace 時含席位識別）。
    var accountKey: String
    /// OpenAI workspace / ChatGPT account UUID（API header `ChatGPT-Account-Id` 用）。
    var accountId: String
    /// JWT 內的個人席位識別（`chatgpt_user_id` / `user_id` -> `sub` -> lowercased `email`）。
    var seatIdentity: String?
    var userId: String?
    var email: String?
    var planHint: String?
    var homePath: String
    var homeLabel: String
    /// 當 canonical 為 `~/.codex`（`default`）且同時存在同席位的具名 `~/.codex-<name>` 時，保留該具名標籤供 UI 顯示。
    var aliasLabel: String?
    /// 同席位的其他備援 home 路徑（依 `lastRefresh` 由新到舊排序），僅在主路徑憑證失效時供救援嘗試。
    var alternateHomePaths: [String]
    var isDefault: Bool
    var lastRefresh: Date

    init(
        accountKey: String? = nil,
        accountId: String,
        seatIdentity: String? = nil,
        userId: String? = nil,
        email: String? = nil,
        planHint: String? = nil,
        homePath: String,
        homeLabel: String,
        aliasLabel: String? = nil,
        alternateHomePaths: [String] = [],
        isDefault: Bool,
        lastRefresh: Date
    ) {
        self.accountKey = accountKey ?? Self.makeAccountKey(accountId: accountId, seatIdentity: seatIdentity)
        self.accountId = accountId
        self.seatIdentity = seatIdentity
        self.userId = userId
        self.email = email
        self.planHint = planHint
        self.homePath = homePath
        self.homeLabel = homeLabel
        self.aliasLabel = aliasLabel
        self.alternateHomePaths = alternateHomePaths
        self.isDefault = isDefault
        self.lastRefresh = lastRefresh
    }

    /// UI 顯示用短名：優先採用具名 profile（如 `jimmy`），無具名對應時回退 `homeLabel`（如 `default`）。
    var displayLabel: String {
        if let aliasLabel, !aliasLabel.isEmpty { return aliasLabel }
        return homeLabel
    }

    var authPath: String {
        (homePath as NSString).appendingPathComponent("auth.json")
    }

    static func makeAccountKey(accountId: String, seatIdentity: String?) -> String {
        guard let rawSeat = seatIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawSeat.isEmpty else {
            return accountId
        }
        // 避免與 SettingsView identifier 分隔符 `|` 衝突（例如 OAuth sub `google-oauth2|...`）。
        let safeSeat = rawSeat.replacingOccurrences(of: "|", with: "_")
        if accountId.isEmpty { return safeSeat }
        return "\(accountId):\(safeSeat)"
    }
}

struct CodexSkippedHome: Equatable {
    var homePath: String
    var homeLabel: String
    var duplicateOfLabel: String
}

struct CodexDiscovery: Equatable {
    var accounts: [CodexAccount]
    var skipped: [CodexSkippedHome]
}

enum GeminiAccountSource: String, Equatable {
    case aiswFile
    case aiswKeyring
    case jetskiStandalone
    case liveKeychain
}

enum GeminiSkippedReason: Equatable {
    case duplicate(of: String)
    case apiKey
    case systemKeyringDisabled
}

/// 本機一個 Antigravity / Gemini 帳號（aisw file、aisw system_keyring、jetski standalone 或共用 Keychain）。
struct GeminiAccount: Equatable {
    /// 穩定鍵：email（小寫）；沒有 email 時用 profile 名稱或 `"__live__"`。
    var accountKey: String
    var email: String?
    /// aisw profile 目錄名（或 `"standalone"` / `"live"`）。
    var profileName: String
    /// 顯示名稱（aisw config.json 的 `label`，否則回退 `profileName`）。
    var displayLabel: String
    /// 對應的 aisw profile 名（非 aisw 來源為 `nil`）。
    var aiswProfileName: String?
    var source: GeminiAccountSource
    var secretPath: String
    /// `~/.aisw/config.json` 的 `active.antigravity`。
    var isActive: Bool
    /// 是否與目前 live Keychain (`gemini/antigravity`) 登入帳號一致。
    var isLiveActive: Bool
    var secretModified: Date

    var syncFingerprint: String {
        let mtimeMs = Int64((secretModified.timeIntervalSince1970 * 1000).rounded())
        return [
            accountKey,
            email ?? "",
            profileName,
            displayLabel,
            aiswProfileName ?? "",
            source.rawValue,
            secretPath,
            isActive ? "1" : "0",
            isLiveActive ? "1" : "0",
            "\(mtimeMs)",
        ].joined(separator: "\u{1F}")
    }
}

struct GeminiSkippedProfile: Equatable {
    var profileName: String
    var reason: GeminiSkippedReason

    var duplicateOf: String? {
        if case .duplicate(let other) = reason { return other }
        return nil
    }
}

struct GeminiDiscovery: Equatable {
    var accounts: [GeminiAccount]
    var skipped: [GeminiSkippedProfile]
    var aiswActiveProfile: String? = nil
    var liveEmail: String? = nil
    var liveMismatch: Bool = false
    var hasKeyringProfiles: Bool = false

    func selected(_ target: GeminiAccount) -> Bool {
        guard let profile = target.aiswProfileName, aiswActiveProfile == profile else { return false }
        return accounts.contains { $0.isActive && $0.aiswProfileName == profile
            && $0.accountKey == target.accountKey && $0.email?.lowercased() == target.email?.lowercased() }
    }
}

/// 單一 provider 的最新用量結果(成功或失敗)。
struct ProviderUsage: Equatable {
    var provider: ProviderID
    /// Codex / Gemini 多帳號穩定鍵。其他家為空。
    var accountKey: String = ""
    /// CODEX_HOME 短名或 Gemini 顯示名稱。
    var accountLabel: String? = nil
    var accountEmail: String? = nil
    var buckets: [UsageBucket]
    var plan: String?
    /// 方案旁的補充資訊（例如 Codex 手動重置「×2 · 7/26」）。
    var planAccessory: String? = nil
    var error: String?
    /// 最後一次成功取得額度的時間。失敗時僅更新 lastAttemptAt。
    var updatedAt: Date?
    var lastAttemptAt: Date? = nil
    var needsLogin: Bool = false
    var aiswProfileName: String? = nil
    var isActiveAccount: Bool = false
    var isLiveAccount: Bool = false
    var geminiSource: GeminiAccountSource? = nil

    static func empty(_ p: ProviderID) -> ProviderUsage {
        ProviderUsage(provider: p, buckets: [], plan: nil, planAccessory: nil, error: nil, updatedAt: nil)
    }

    /// 偏好設定 / 結果表的穩定鍵。單帳號仍是 `codex` / `gemini`。
    var slotID: String {
        if provider == .codex, !accountKey.isEmpty { return "codex:\(accountKey)" }
        if provider == .gemini, !accountKey.isEmpty { return "gemini:\(accountKey)" }
        return provider.rawValue
    }

    /// 給 menu bar 用的「最緊繃」百分比。
    var worstPercent: Double? { buckets.map { $0.usedPercent }.max() }

    func rowTitle(multiCodex: Bool, multiGemini: Bool = false, lang: AppLanguage) -> String {
        let showAccount: Bool
        switch provider {
        case .codex: showAccount = multiCodex
        case .gemini: showAccount = multiGemini
        default: showAccount = false
        }
        guard showAccount else { return provider.displayName }
        let label = localizedAccountLabel(lang)
        if label.isEmpty { return provider.displayName }
        return "\(provider.displayName) · \(label)"
    }

    func localizedAccountLabel(_ lang: AppLanguage) -> String {
        if provider == .gemini {
            if geminiSource == .liveKeychain && (accountLabel == "live" || accountLabel == nil) {
                return Loc.tr("gemini.profile.live", lang)
            }
            if geminiSource == .jetskiStandalone && accountLabel == "standalone" {
                return Loc.tr("gemini.profile.standalone", lang)
            }
        }
        guard let accountLabel, !accountLabel.isEmpty else { return "" }
        if provider == .codex, accountLabel == "default" { return Loc.tr("codex.home.default", lang) }
        return accountLabel
    }
}

enum ProviderError: LocalizedError {
    case noCredentials(String)
    case rateLimited            // 429
    case tokenExpired           // 401
    case http(Int)
    case decrypt(String)
    case parse(String)
    case apiChanged(String)
    case notImplemented

    var errorDescription: String? {
        switch self {
        case .noCredentials(let s): return "找不到憑證或尚未授權:\(s)"
        case .rateLimited:          return "被限流 (429)"
        case .tokenExpired:         return "Token 過期"
        case .http(let c):          return "HTTP \(c)"
        case .decrypt(let s):       return "解密失敗:\(s)"
        case .parse(let s):         return "解析失敗:\(s)"
        case .apiChanged(let s):    return "API 格式可能已改變:\(s)"
        case .notImplemented:       return "尚未接入"
        }
    }

    var maintenanceDedupeKey: String? {
        switch self {
        case .apiChanged(let s):
            return "apiChanged:\(s)"
        case .http(let c) where [404, 410, 422].contains(c):
            return "http:\(c)"
        default:
            return nil
        }
    }

    var maintenanceHint: String? {
        maintenanceHint(lang: .zhHant)
    }

    func maintenanceHint(lang: AppLanguage) -> String? {
        switch self {
        case .apiChanged(let s):
            return Self.localizedApiChangedDetail(s, lang: lang)
        case .http(let c) where [404, 410, 422].contains(c):
            return String(format: Loc.tr("notify.maintenance.http", lang), c)
        default:
            return nil
        }
    }

    private static let apiChangedTranslations: [String: (ja: String, en: String)] = [
        "Claude /api/oauth/usage 回應不是 JSON。": (
            ja: "Claude /api/oauth/usage の応答が JSON ではありません。",
            en: "Claude /api/oauth/usage response is not valid JSON."
        ),
        "Claude usage 回應缺少已知 quota 欄位。": (
            ja: "Claude usage の応答に既知のクォータ項目がありません。",
            en: "Claude usage response is missing expected quota fields."
        ),
        "Codex usage 回應缺少 rate_limit。": (
            ja: "Codex usage の応答に rate_limit がありません。",
            en: "Codex usage response is missing rate_limit."
        ),
        "Codex usage 回應沒有任何可用的 rate limit 窗口。": (
            ja: "Codex usage の応答に利用可能なレート制限ウィンドウがありません。",
            en: "Codex usage response contains no usable rate-limit windows."
        ),
        "Gemini retrieveUserQuotaSummary 缺少 groups。": (
            ja: "Gemini retrieveUserQuotaSummary の応答に groups がありません。",
            en: "Gemini retrieveUserQuotaSummary response is missing groups."
        ),
        "Gemini quota summary 沒有可辨識的額度桶。": (
            ja: "Gemini クォータ概要に認識可能なクォータ項目がありません。",
            en: "Gemini quota summary contains no recognizable quota buckets."
        ),
        "Gemini fetchAvailableModels 回應缺少 models。": (
            ja: "Gemini fetchAvailableModels の応答に models がありません。",
            en: "Gemini fetchAvailableModels response is missing models."
        ),
        "Gemini 模型清單沒有可辨識的 Gemini / Claude·GPT 額度。": (
            ja: "Gemini モデル一覧に認識可能な Gemini / Claude·GPT クォータがありません。",
            en: "Gemini model list contains no recognizable Gemini / Claude·GPT quotas."
        ),
        "Grok Bot 週用量快取不是 JSON。": (
            ja: "Grok Bot の週間使用量キャッシュが JSON ではありません。",
            en: "Grok Bot weekly usage cache is not valid JSON."
        ),
        "Grok Bot 週用量快取缺少 value。": (
            ja: "Grok Bot の週間使用量キャッシュに value がありません。",
            en: "Grok Bot weekly usage cache is missing value."
        ),
        "Grok Bot 週用量快取缺少 kind。": (
            ja: "Grok Bot の週間使用量キャッシュに kind がありません。",
            en: "Grok Bot weekly usage cache is missing kind."
        ),
        "Grok Bot 週用量快取缺少 reading.usage。": (
            ja: "Grok Bot の週間使用量キャッシュに reading.usage がありません。",
            en: "Grok Bot weekly usage cache is missing reading.usage."
        ),
        "Grok Bot 週用量快取缺少 percentUsed。": (
            ja: "Grok Bot の週間使用量キャッシュに percentUsed がありません。",
            en: "Grok Bot weekly usage cache is missing percentUsed."
        ),
        "Grok billing 回應不是 JSON。": (
            ja: "Grok billing の応答が JSON ではありません。",
            en: "Grok billing response is not valid JSON."
        ),
        "Grok billing 回應缺少 creditUsagePercent / productUsage。": (
            ja: "Grok billing の応答に creditUsagePercent / productUsage がありません。",
            en: "Grok billing response is missing creditUsagePercent / productUsage."
        ),
    ]

    private static func localizedApiChangedDetail(_ raw: String, lang: AppLanguage) -> String {
        let resolved = Loc.resolve(lang)
        switch resolved {
        case .zhHant:
            return raw
        case .ja:
            if let mapped = apiChangedTranslations[raw]?.ja { return mapped }
            if raw.unicodeScalars.allSatisfy({ $0.isASCII }) { return raw }
            return Loc.tr("notify.maintenance.schema", .ja)
        case .en, .system:
            if let mapped = apiChangedTranslations[raw]?.en { return mapped }
            if raw.unicodeScalars.allSatisfy({ $0.isASCII }) { return raw }
            return Loc.tr("notify.maintenance.schema", .en)
        }
    }
}
