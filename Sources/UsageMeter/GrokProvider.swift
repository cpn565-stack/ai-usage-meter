import Foundation

/// Grok (SuperGrok):讀 Grok Build CLI 的 `~/.grok/auth.json`,呼叫
/// `cli-chat-proxy.grok.com/v1/billing?format=credits` 取得每週額度。
///
/// 回傳結構對應 grok.com「使用情況」面板:
/// - 總週用量 `creditUsagePercent`
/// - 產品拆分 `productUsage`: GrokChat / GrokBuild / GrokImagine / Other / GrokPlugins (Office Plugins)
///
/// access token 將過期時用 refresh token 續期並寫回 auth.json。
enum GrokProvider {
    static let authPath = NSString(string: "~/.grok/auth.json").expandingTildeInPath
    static let tokenURL = "https://auth.x.ai/oauth2/token"
    static let billingURL = "https://cli-chat-proxy.grok.com/v1/billing?format=credits"
    static let oidcPrefix = "https://auth.x.ai::"
    static let userAgent = "ai-usage-meter/0.2"

    /// 產品 id → (bucket key, 顯示 label key 或字面值)
    private static let productMap: [String: (key: String, label: String, defaultOn: Bool)] = [
        "GrokChat":    ("chat",    "grok.chat",    true),
        "GrokBuild":   ("build",   "grok.build",   true),
        "GrokImagine": ("imagine", "grok.imagine", true),
        "GrokPlugins": ("plugins", "grok.plugins", false),
        "Other":       ("other",   "grok.other",   false),
        "GrokOther":   ("other",   "grok.other",   false),
    ]

    struct Store: @unchecked Sendable {
        var root: [String: Any]
        var scopeKey: String
        var entry: [String: Any]
        var accessToken: String
        var refreshToken: String?
        var clientID: String
        var expiresAt: Date?
        var email: String?
    }

    // MARK: - Auth

    typealias FormRequester = (_ url: String, _ form: [String: String]) async throws -> (Int, Data)

    static func loadStore(filePath: String = authPath) throws -> Store {
        guard let data = FileManager.default.contents(atPath: filePath),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderError.noCredentials("~/.grok/auth.json（請先執行 grok login）")
        }

        // 優先 OIDC 條目,再退回任一含 key 的 entry。
        var candidates: [(String, [String: Any])] = []
        for (k, v) in root {
            guard let entry = v as? [String: Any],
                  let token = entry["key"] as? String, !token.isEmpty else { continue }
            candidates.append((k, entry))
        }
        guard !candidates.isEmpty else {
            throw ProviderError.noCredentials("~/.grok/auth.json 無有效 token")
        }
        let picked = candidates.first(where: { $0.0.hasPrefix(oidcPrefix) }) ?? candidates[0]
        let entry = picked.1
        let token = entry["key"] as! String
        let clientID = (entry["oidc_client_id"] as? String)
            ?? picked.0.replacingOccurrences(of: oidcPrefix, with: "")
        return Store(
            root: root,
            scopeKey: picked.0,
            entry: entry,
            accessToken: token,
            refreshToken: entry["refresh_token"] as? String,
            clientID: clientID,
            expiresAt: Date.fromISO(entry["expires_at"] as? String) ?? jwtExpiry(token),
            email: entry["email"] as? String
        )
    }

    /// 解 JWT exp(秒）。
    static func jwtExpiry(_ token: String) -> Date? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let d = Data(base64Encoded: b64),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        if let exp = o["exp"] as? Double { return Date(timeIntervalSince1970: exp) }
        if let exp = o["exp"] as? Int { return Date(timeIntervalSince1970: Double(exp)) }
        return nil
    }

    private static func isSameGrokAccount(_ lhs: Store, _ rhs: Store) -> Bool {
        guard lhs.scopeKey == rhs.scopeKey else { return false }
        if let le = lhs.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !le.isEmpty,
           let re = rhs.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !re.isEmpty,
           le != re {
            return false
        }
        return true
    }

    /// 用 refresh token 續期並以 0o600 原子寫回 auth.json。
    static func refreshAndPersist(
        _ store: Store,
        filePath: String = authPath,
        postForm: FormRequester = { url, form in try await Net.postForm(url, form: form) },
        beforeWriteSwapForTest: ((Int) throws -> Void)? = nil
    ) async throws -> Store {
        let resolved = (try? AtomicSecureFile.resolveTargetPath(filePath)) ?? filePath
        let gateKey = "grok:\(resolved)"
        await KeyedAsyncMutex.shared.lock(key: gateKey)
        defer { KeyedAsyncMutex.shared.unlock(key: gateKey) }

        // Step 1: 續期前強制重讀磁碟（若已登出刪檔或切換為不同帳號，絕不以記憶體舊憑證打續期 API）
        let diskStore = try loadStore(filePath: filePath)
        guard isSameGrokAccount(store, diskStore) else {
            throw ProviderError.tokenExpired
        }
        if !diskStore.accessToken.isEmpty,
           diskStore.accessToken != store.accessToken,
           let exp = diskStore.expiresAt,
           exp > Date().addingTimeInterval(120) {
            AtomicSecureFile.tightenFilePermissionsIfNeeded(atPath: filePath)
            return diskStore
        }
        var working = diskStore

        guard let rt = working.refreshToken, !rt.isEmpty else { throw ProviderError.tokenExpired }
        let (code, body) = try await postForm(tokenURL, [
            "grant_type": "refresh_token",
            "refresh_token": rt,
            "client_id": working.clientID,
        ])
        guard code == 200,
              let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let at = obj["access_token"] as? String, !at.isEmpty else {
            if code == 400 || code == 401 {
                if let rescued = try? loadStore(filePath: filePath),
                   isSameGrokAccount(working, rescued),
                   !rescued.accessToken.isEmpty,
                   rescued.accessToken != working.accessToken,
                   let exp = rescued.expiresAt,
                   exp > Date().addingTimeInterval(60) {
                    AtomicSecureFile.tightenFilePermissionsIfNeeded(atPath: filePath)
                    return rescued
                }
                throw ProviderError.tokenExpired
            }
            throw ProviderError.http(code)
        }

        let workingAT = working.accessToken
        for attempt in 0..<2 {
            guard let currentResolved = try? AtomicSecureFile.resolveTargetPath(filePath),
                  currentResolved == resolved,
                  let snapshot = try? AtomicSecureFile.readSnapshot(at: resolved),
                  let latestRoot = try? JSONSerialization.jsonObject(with: snapshot.data) as? [String: Any],
                  let latestEntry = latestRoot[working.scopeKey] as? [String: Any],
                  (latestEntry["key"] as? String ?? "") == workingAT,
                  (latestEntry["refresh_token"] as? String ?? "") == rt else {
                break
            }

            var mergedRoot = latestRoot
            var mergedEntry = latestEntry

            mergedEntry["key"] = at
            var nextRefreshToken = working.refreshToken
            if let nrt = obj["refresh_token"] as? String, !nrt.isEmpty {
                mergedEntry["refresh_token"] = nrt
                nextRefreshToken = nrt
            }
            let expiresIn = number(obj["expires_in"]) ?? 21600
            let exp = Date().addingTimeInterval(expiresIn)
            mergedEntry["expires_at"] = Date.toISOString(exp)
            mergedRoot[working.scopeKey] = mergedEntry

            let data = try JSONSerialization.data(withJSONObject: mergedRoot, options: [.prettyPrinted, .sortedKeys])
            let stagedBackup = try FileBackups.stageBackupData(snapshot.data, forResolvedPath: resolved, tag: "grok")
            let committed = try AtomicSecureFile.replacePrivateDataIfUnchanged(
                data,
                expecting: snapshot,
                to: filePath,
                beforeSwapHookForTest: beforeWriteSwapForTest.map { hook in { try hook(attempt) } }
            )
            if committed {
                FileBackups.finalizeBackup(forResolvedPath: resolved, tag: "grok")
                working.root = mergedRoot
                working.entry = mergedEntry
                working.accessToken = at
                working.refreshToken = nextRefreshToken
                working.expiresAt = exp
                return working
            }
            try? FileManager.default.removeItem(at: stagedBackup)
        }

        if let currentResolved = try? AtomicSecureFile.resolveTargetPath(filePath),
           currentResolved == resolved,
           let latestStore = try? loadStore(filePath: resolved),
           isSameGrokAccount(working, latestStore),
           !latestStore.accessToken.isEmpty,
           latestStore.accessToken != workingAT,
           let exp = latestStore.expiresAt,
           exp > Date().addingTimeInterval(60) {
            return latestStore
        }

        var ephemeral = working
        var nextRT = working.refreshToken
        if let nrt = obj["refresh_token"] as? String, !nrt.isEmpty { nextRT = nrt }
        let expiresIn = number(obj["expires_in"]) ?? 21600
        ephemeral.accessToken = at
        ephemeral.refreshToken = nextRT
        ephemeral.expiresAt = Date().addingTimeInterval(expiresIn)
        return ephemeral
    }

    // MARK: - Fetch

    private static let billingMoneyURL = "https://cli-chat-proxy.grok.com/v1/billing"

    private static func billingHeaders(_ token: String) -> [String: String] {
        [
            "Authorization": "Bearer \(token)",
            "Accept": "application/json",
            "User-Agent": userAgent,
            "Origin": "https://grok.com",
            "Referer": "https://grok.com/",
        ]
    }

    static func callBilling(_ token: String, url: String = billingURL) async throws -> (Int, Data) {
        try await Net.get(url, headers: billingHeaders(token))
    }

    static func fetch() async throws -> ProviderUsage {
        var store = try await BlockingDiscovery.runThrowing { try loadStore() }
        let expired = store.accessToken.isEmpty
            || (store.expiresAt.map { $0 <= Date().addingTimeInterval(120) } ?? true)
        if expired {
            store = try await refreshAndPersist(store)
        }

        var (code, data) = try await callBilling(store.accessToken)
        if code == 401 {
            store = try await refreshAndPersist(store)
            (code, data) = try await callBilling(store.accessToken)
        }
        if code == 429 { throw ProviderError.rateLimited }
        if code == 401 { throw ProviderError.tokenExpired }
        guard code == 200 else { throw ProviderError.http(code) }

        // credits 端點有時回 creditUsagePercent/productUsage = null（空殼）
        // → 重試一次；仍空則改打 money 格式 billing。
        if let usage = try? parseBillingResponse(data), !usage.buckets.isEmpty {
            return usage
        }
        try await Task.sleep(nanoseconds: 600_000_000)
        (code, data) = try await callBilling(store.accessToken)
        if code == 429 { throw ProviderError.rateLimited }
        if code == 200, let usage = try? parseBillingResponse(data), !usage.buckets.isEmpty {
            return usage
        }
        let (code2, data2) = try await callBilling(store.accessToken, url: billingMoneyURL)
        if code2 == 200, let usage = try? parseBillingResponse(data2), !usage.buckets.isEmpty {
            return usage
        }
        // 最後仍失敗：保留明確錯誤（若有任一成功 parse 會在上面 return）
        return try parseBillingResponse(data)
    }

    // MARK: - Parse

    /// 解析 billing 回傳（`?format=credits` 週額度 + 產品拆分，或 money 式 monthlyLimit/used）。
    /// 容忍：外層 `config` 包一層、欄位為 null、產品省略 `usagePercent`（當 0）。
    static func parseBillingResponse(_ data: Data) throws -> ProviderUsage {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderError.apiChanged("Grok billing 回應不是 JSON。")
        }
        let config = (root["config"] as? [String: Any]) ?? root

        let period = config["currentPeriod"] as? [String: Any]
        let periodStart = Date.fromISO(period?["start"] as? String)
        let resetsAt = Date.fromISO(period?["end"] as? String)
            ?? Date.fromISO(config["billingPeriodEnd"] as? String)
        let periodDuration: TimeInterval? = {
            if let s = periodStart, let e = resetsAt, e > s { return e.timeIntervalSince(s) }
            return nil
        }()
        let weekWindowSeconds: TimeInterval = periodDuration ?? (7 * 86_400)

        var buckets: [UsageBucket] = []
        var weekResetsAt: Date? = nil

        // 總週用量(對應 UI「23% 已使用」)。null 時略過。
        if let total = number(config["creditUsagePercent"]) {
            weekResetsAt = resetsAt
            buckets.append(UsageBucket(
                key: "week",
                label: "win.week",
                usedPercent: clampPercent(total),
                resetsAt: resetsAt,
                defaultOn: true,
                windowSeconds: weekWindowSeconds
            ))
        }

        // 產品拆分:對話 / Build / Imagine / Other 等
        // 2026-07 起部分產品只回 product 名、省略 usagePercent → 視為 0，仍顯示列。
        if let products = arrayOfDicts(config["productUsage"]) {
            for item in products {
                guard let product = item["product"] as? String, !product.isEmpty else { continue }
                let pct = number(item["usagePercent"]) ?? 0
                let meta = productMap[product]
                    ?? (stableKey(product), product, false)
                // 避免重複 key（GrokOther / Other）
                if buckets.contains(where: { $0.key == meta.key }) { continue }
                // 子限額僅在與同家 week 重置時間相同時視為週窗，否則不猜
                let subWindow: TimeInterval? = (weekResetsAt != nil && resetsAt == weekResetsAt) ? weekWindowSeconds : nil
                buckets.append(UsageBucket(
                    key: meta.key,
                    label: meta.label,
                    usedPercent: clampPercent(pct),
                    resetsAt: resetsAt,
                    defaultOn: meta.defaultOn,
                    windowSeconds: subWindow
                ))
            }
        }

        // 若 format=credits 沒給百分比,退回金額式 monthlyLimit/used。
        if buckets.isEmpty {
            let used = money(config["used"]) ?? money((config["usage"] as? [String: Any])?["totalUsed"])
            let limit = money(config["monthlyLimit"])
            if let used, let limit, limit > 0 {
                buckets.append(UsageBucket(
                    key: "week",
                    label: "win.week",
                    usedPercent: clampPercent(used / limit * 100),
                    resetsAt: resetsAt,
                    defaultOn: true,
                    windowSeconds: periodDuration
                ))
            }
        }

        // 有週期資訊但用量全 null：顯示 0% 週額度，避免整段 Grok 變紅字錯誤。
        if buckets.isEmpty, resetsAt != nil || period != nil {
            buckets.append(UsageBucket(
                key: "week",
                label: "win.week",
                usedPercent: 0,
                resetsAt: resetsAt,
                defaultOn: true,
                windowSeconds: weekWindowSeconds
            ))
        }

        guard !buckets.isEmpty else {
            throw ProviderError.apiChanged("Grok billing 回應缺少 creditUsagePercent / productUsage。")
        }

        return ProviderUsage(
            provider: .grok,
            buckets: buckets,
            plan: planLabel(from: config),
            error: nil,
            updatedAt: Date()
        )
    }

    /// JSON 陣列或 null → `[[String: Any]]?`（null / 錯誤型別回 nil）。
    private static func arrayOfDicts(_ value: Any?) -> [[String: Any]]? {
        if value == nil || value is NSNull { return nil }
        return value as? [[String: Any]]
    }

    private static func planLabel(from config: [String: Any]) -> String {
        if let period = config["currentPeriod"] as? [String: Any],
           let type = period["type"] as? String,
           type.contains("WEEKLY") {
            return "SuperGrok"
        }
        if config["isUnifiedBillingUser"] as? Bool == true {
            return "SuperGrok"
        }
        return "Grok"
    }

    private static func number(_ value: Any?) -> Double? {
        if let n = value as? Double { return n }
        if let n = value as? Int { return Double(n) }
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String, let n = Double(s) { return n }
        // protobuf money-style { "val": 12.0 }
        if let obj = value as? [String: Any] {
            return number(obj["val"])
        }
        return nil
    }

    private static func money(_ value: Any?) -> Double? { number(value) }

    private static func clampPercent(_ p: Double) -> Double {
        max(0, min(100, p))
    }

    private static func stableKey(_ value: String) -> String {
        var out = ""
        for scalar in value.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                out.append(Character(scalar))
            } else if !out.hasSuffix("-") {
                out.append("-")
            }
        }
        let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? "product" : trimmed
    }
}
