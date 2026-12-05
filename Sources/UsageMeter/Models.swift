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

/// 本機一個獨立的 Codex ChatGPT 帳號（已依 account_id 去重）。
struct CodexAccount: Equatable {
    var accountId: String
    var email: String?
    var planHint: String?
    var homePath: String
    var homeLabel: String
    var isDefault: Bool
    var lastRefresh: Date

    var authPath: String {
        (homePath as NSString).appendingPathComponent("auth.json")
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
    var updatedAt: Date?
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

    var maintenanceHint: String? {
        switch self {
        case .apiChanged(let s):
            return s
        case .http(let c) where [404, 410, 422].contains(c):
            return "endpoint 回傳 HTTP \(c)。"
        default:
            return nil
        }
    }
}
