import Foundation

/// Codex(ChatGPT 訂閱):讀各 CODEX_HOME 的 auth.json,呼叫 backend-api/codex/usage。
/// 預設掃 `~/.codex` 與 `~/.codex-*`（例如 `codex-work` 用的 home），依 account_id 去重。
/// access token 將過期時主動續期,並把新 token 只寫回該帳號的 canonical home。
/// 只在「真的快過期」時才續期(Codex token 約 10 天),避免與 Codex.app 互相輪替打架。
enum CodexProvider {
    static let defaultHomePath = NSString(string: "~/.codex").expandingTildeInPath
    static let authPath = (defaultHomePath as NSString).appendingPathComponent("auth.json")
    static let tokenURL = "https://auth.openai.com/oauth/token"
    static let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"
    static let usageURL = "https://chatgpt.com/backend-api/codex/usage"
    /// 手動重置額度明細（次數 + 到期日）；與 /codex/usage 同源帳號。
    static let resetCreditsURL = "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits"

    struct Auth: @unchecked Sendable { var root: [String: Any]; var tokens: [String: Any] }

    static func loadAuth(path: String = authPath) throws -> Auth {
        guard let data = FileManager.default.contents(atPath: path),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = root["tokens"] as? [String: Any],
              tokens["access_token"] is String else {
            throw ProviderError.noCredentials(path)
        }
        return Auth(root: root, tokens: tokens)
    }

    static func jwtPayload(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let d = Data(base64Encoded: b64) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }

    typealias TokenRequester = @Sendable (_ url: String, _ headers: [String: String], _ body: [String: Any]) async throws -> (Int, Data)
    typealias EndpointCaller = @Sendable (_ token: String, _ accountId: String) async throws -> (Int, Data)

    /// 解 JWT 的 exp(秒)，相容整數與浮點型別。
    static func jwtExpiry(_ token: String) -> Date? {
        guard let exp = number(jwtPayload(token)?["exp"]) else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    static func chatgptClaims(idToken: String?) -> (accountId: String?, plan: String?, email: String?) {
        guard let idToken, let payload = jwtPayload(idToken) else { return (nil, nil, nil) }
        let auth = payload["https://api.openai.com/auth"] as? [String: Any]
        return (
            auth?["chatgpt_account_id"] as? String,
            auth?["chatgpt_plan_type"] as? String,
            payload["email"] as? String
        )
    }

    /// 用 refresh token 續期並以 0o600 原子寫回指定 canonical auth.json。
    static func refreshAndPersist(
        _ auth: Auth,
        path: String = authPath,
        postToken: TokenRequester = { url, headers, body in try await Net.postJSON(url, headers: headers, body: body) }
    ) async throws -> (String, Auth) {
        let resolved = (try? AtomicSecureFile.resolveTargetPath(path)) ?? path
        let gateKey = "codex:\(resolved)"
        await KeyedAsyncMutex.shared.lock(key: gateKey)
        defer { KeyedAsyncMutex.shared.unlock(key: gateKey) }

        let origAT = auth.tokens["access_token"] as? String ?? ""
        var working = auth

        // Step 1: 續期前重讀磁碟，避免與 codex CLI / Desktop 搶輪替單次有效 refresh_token
        if let diskAuth = try? loadAuth(path: path) {
            let diskAT = diskAuth.tokens["access_token"] as? String ?? ""
            if !diskAT.isEmpty,
               diskAT != origAT,
               let exp = jwtExpiry(diskAT),
               exp > Date().addingTimeInterval(300) {
                AtomicSecureFile.tightenFilePermissionsIfNeeded(atPath: path)
                return (diskAT, diskAuth)
            }
            working = diskAuth
        }

        let workingAT = working.tokens["access_token"] as? String ?? ""
        guard let rt = working.tokens["refresh_token"] as? String, !rt.isEmpty else {
            throw ProviderError.tokenExpired
        }
        let (code, body) = try await postToken(
            tokenURL,
            ["User-Agent": "ai-usage-meter/0.1", "Accept": "application/json"],
            [
                "client_id": clientID,
                "grant_type": "refresh_token",
                "refresh_token": rt,
                "scope": "openid profile email"
            ]
        )
        guard code == 200,
              let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let at = obj["access_token"] as? String, !at.isEmpty else {
            if code == 400 || code == 401 {
                if let rescued = try? loadAuth(path: path) {
                    let diskAT = rescued.tokens["access_token"] as? String ?? ""
                    if !diskAT.isEmpty,
                       diskAT != workingAT,
                       let exp = jwtExpiry(diskAT),
                       exp > Date().addingTimeInterval(60) {
                        AtomicSecureFile.tightenFilePermissionsIfNeeded(atPath: path)
                        return (diskAT, rescued)
                    }
                }
                throw ProviderError.tokenExpired
            }
            throw ProviderError.http(code)
        }

        // Step 3: 寫回前重讀最新根 JSON 合併，保留外部非 token 鍵與 tokens.account_id
        var mergedRoot = working.root
        var mergedTokens = working.tokens
        if let latestData = FileManager.default.contents(atPath: path),
           let latestRoot = try? JSONSerialization.jsonObject(with: latestData) as? [String: Any] {
            mergedRoot = latestRoot
            if let latestTokens = latestRoot["tokens"] as? [String: Any] {
                mergedTokens = latestTokens
            }
        }
        mergedTokens["access_token"] = at
        if let nrt = obj["refresh_token"] as? String, !nrt.isEmpty { mergedTokens["refresh_token"] = nrt }
        if let idt = obj["id_token"] as? String, !idt.isEmpty { mergedTokens["id_token"] = idt }
        mergedRoot["tokens"] = mergedTokens
        mergedRoot["last_refresh"] = Date.toISOString(Date())

        let data = try JSONSerialization.data(withJSONObject: mergedRoot, options: [.prettyPrinted, .sortedKeys])
        try FileBackups.backupBeforeWrite(path: path, tag: "codex")
        try AtomicSecureFile.writePrivateData(data, to: path)
        CodexStoreWatcher.noteSelfPersistedAuth(atPath: path, resolvedPath: resolved, writtenData: data)
        return (at, Auth(root: mergedRoot, tokens: mergedTokens))
    }

    // MARK: - Multi-account discovery

    static func discover(homeDirectory: String = NSHomeDirectory(),
                         fileManager: FileManager = .default) -> CodexDiscovery {
        let root = URL(fileURLWithPath: homeDirectory, isDirectory: true)
        let defaultHome = root.appendingPathComponent(".codex", isDirectory: true)
        var groups: [String: [CodexAccount]] = [:]

        for home in candidateHomes(root: root, defaultHome: defaultHome, fileManager: fileManager) {
            guard let account = readAccount(fromHome: home, defaultHome: defaultHome, fileManager: fileManager) else {
                continue
            }
            groups[account.accountId, default: []].append(account)
        }

        var accounts: [CodexAccount] = []
        var skipped: [CodexSkippedHome] = []
        for (_, group) in groups {
            let canonical = pickCanonical(group)
            accounts.append(canonical)
            for extra in group where extra.homePath != canonical.homePath {
                skipped.append(CodexSkippedHome(
                    homePath: extra.homePath,
                    homeLabel: extra.homeLabel,
                    duplicateOfLabel: canonical.homeLabel
                ))
            }
        }
        accounts.sort { a, b in
            if a.isDefault != b.isDefault { return a.isDefault }
            return a.homeLabel.localizedStandardCompare(b.homeLabel) == .orderedAscending
        }
        skipped.sort { $0.homeLabel.localizedStandardCompare($1.homeLabel) == .orderedAscending }
        return CodexDiscovery(accounts: accounts, skipped: skipped)
    }

    static func discoverAccounts(homeDirectory: String = NSHomeDirectory(),
                                 fileManager: FileManager = .default) -> [CodexAccount] {
        discover(homeDirectory: homeDirectory, fileManager: fileManager).accounts
    }

    static func homeLabel(for home: URL, isDefault: Bool) -> String {
        if isDefault { return "default" }
        let name = home.lastPathComponent
        if name.hasPrefix(".codex-") {
            let suffix = String(name.dropFirst(".codex-".count))
            if !suffix.isEmpty { return suffix }
        }
        return name
    }

    static func placeholder(_ account: CodexAccount) -> ProviderUsage {
        ProviderUsage(
            provider: .codex,
            accountKey: account.accountId,
            accountLabel: account.homeLabel,
            accountEmail: account.email,
            buckets: [],
            plan: displayPlan(account.planHint),
            planAccessory: nil,
            error: nil,
            updatedAt: nil
        )
    }

    static func failed(account: CodexAccount, message: String) -> ProviderUsage {
        var usage = placeholder(account)
        usage.error = message
        usage.updatedAt = Date()
        return usage
    }

    private static func candidateHomes(root: URL, defaultHome: URL, fileManager: FileManager) -> [URL] {
        var homes: [URL] = [defaultHome]
        let items = (try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        )) ?? []
        for url in items {
            let name = url.lastPathComponent
            guard name.hasPrefix(".codex-") else { continue }
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { continue }
            homes.append(url)
        }
        var seen = Set<String>()
        var unique: [URL] = []
        for home in homes {
            let key = home.standardizedFileURL.path
            if seen.insert(key).inserted { unique.append(home) }
        }
        return unique
    }

    private static func readAccount(fromHome home: URL, defaultHome: URL, fileManager: FileManager) -> CodexAccount? {
        let path = home.appendingPathComponent("auth.json").path
        guard let data = fileManager.contents(atPath: path),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let tokens = root["tokens"] as? [String: Any] ?? [:]
        guard tokens["access_token"] is String || tokens["refresh_token"] is String else { return nil }
        let claims = chatgptClaims(idToken: tokens["id_token"] as? String)
        let rawId = tokens["account_id"] as? String
        let accountId = (rawId?.isEmpty == false ? rawId : nil) ?? claims.accountId
        guard let accountId, !accountId.isEmpty else { return nil }

        let isDefault = home.standardizedFileURL.path == defaultHome.standardizedFileURL.path
        return CodexAccount(
            accountId: accountId,
            email: claims.email,
            planHint: claims.plan,
            homePath: home.path,
            homeLabel: homeLabel(for: home, isDefault: isDefault),
            isDefault: isDefault,
            lastRefresh: Date.fromISO(root["last_refresh"] as? String) ?? .distantPast
        )
    }

    private static func pickCanonical(_ group: [CodexAccount]) -> CodexAccount {
        if let defaultHome = group.first(where: \.isDefault) { return defaultHome }
        return group.max(by: { $0.lastRefresh < $1.lastRefresh }) ?? group[0]
    }

    private static func apiHeaders(_ token: String, _ accountId: String) -> [String: String] {
        var h: [String: String] = [
            "Authorization": "Bearer \(token)",
            "Accept": "application/json",
            "User-Agent": "ai-usage-meter/0.1",
            "OpenAI-Beta": "codex-1",
            "originator": "Codex Desktop",
        ]
        if !accountId.isEmpty {
            h["ChatGPT-Account-Id"] = accountId
            h["ChatGPT-Account-ID"] = accountId
        }
        return h
    }

    static func callUsage(_ token: String, _ accountId: String) async throws -> (Int, Data) {
        try await Net.get(usageURL, headers: apiHeaders(token, accountId))
    }

    static func callResetCredits(_ token: String, _ accountId: String) async throws -> (Int, Data) {
        try await Net.get(resetCreditsURL, headers: apiHeaders(token, accountId))
    }

    static func fetch(includeResetCredits: Bool = true) async throws -> ProviderUsage {
        let accounts = await BlockingDiscovery.run { discoverAccounts() }
        if let account = accounts.first(where: \.isDefault) ?? accounts.first {
            return try await fetch(account: account, includeResetCredits: includeResetCredits)
        }
        return try await fetch(account: CodexAccount(
            accountId: "",
            email: nil,
            planHint: nil,
            homePath: defaultHomePath,
            homeLabel: "default",
            isDefault: true,
            lastRefresh: .distantPast
        ), includeResetCredits: includeResetCredits)
    }

    static func fetchAll(accounts: [CodexAccount]? = nil, includeResetCredits: Bool = true) async -> [ProviderUsage] {
        let list = accounts ?? discoverAccounts()
        if list.isEmpty {
            var empty = ProviderUsage.empty(.codex)
            empty.error = ProviderError.noCredentials("~/.codex/auth.json").errorDescription
            empty.updatedAt = Date()
            return [empty]
        }
        return await withTaskGroup(of: (Int, ProviderUsage).self) { group in
            for (index, account) in list.enumerated() {
                group.addTask {
                    do {
                        return (index, try await fetch(account: account, includeResetCredits: includeResetCredits))
                    } catch let error as ProviderError {
                        return (index, failed(account: account, message: error.errorDescription ?? "\(error)"))
                    } catch {
                        return (index, failed(account: account, message: error.localizedDescription))
                    }
                }
            }
            var gathered: [(Int, ProviderUsage)] = []
            for await item in group { gathered.append(item) }
            return gathered.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    static func fetch(
        account: CodexAccount,
        includeResetCredits: Bool = true,
        usageCaller: @escaping EndpointCaller = { token, accountId in try await callUsage(token, accountId) },
        resetCreditsCaller: @escaping EndpointCaller = { token, accountId in try await callResetCredits(token, accountId) },
        postToken: @escaping TokenRequester = { url, headers, body in try await Net.postJSON(url, headers: headers, body: body) }
    ) async throws -> ProviderUsage {
        let path = account.authPath
        var auth = try await BlockingDiscovery.runThrowing { try loadAuth(path: path) }
        var token = (auth.tokens["access_token"] as? String) ?? ""
        let accountId = (auth.tokens["account_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? account.accountId
        let expired = token.isEmpty || (jwtExpiry(token).map { $0 <= Date().addingTimeInterval(300) } ?? true)
        if expired {   // 快過期 → 主動續期(Codex.app 沒幫忙時)
            (token, auth) = try await refreshAndPersist(auth, path: path, postToken: postToken)
        }

        let code: Int
        let body: Data
        var resetResponse: (Int, Data)? = nil

        if includeResetCredits {
            let initialToken = token
            let initialAccountId = accountId
            let firstResetTask = Task<(Int, Data)?, Never> {
                try? await resetCreditsCaller(initialToken, initialAccountId)
            }
            defer { firstResetTask.cancel() }
            let firstUsage = try await usageCaller(initialToken, initialAccountId)
            if firstUsage.0 == 401 {   // token 意外失效 → 立即取消舊副請求、不等其結束即續期重試
                firstResetTask.cancel()
                (token, auth) = try await refreshAndPersist(auth, path: path, postToken: postToken)
                let refreshedToken = token
                let retryResetTask = Task<(Int, Data)?, Never> {
                    try? await resetCreditsCaller(refreshedToken, initialAccountId)
                }
                defer { retryResetTask.cancel() }
                (code, body) = try await usageCaller(refreshedToken, initialAccountId)
                if code == 200 {
                    resetResponse = await retryResetTask.value
                } else {
                    retryResetTask.cancel()
                }
            } else {
                (code, body) = firstUsage
                if code == 200 {
                    resetResponse = await firstResetTask.value
                } else {
                    firstResetTask.cancel()
                }
            }
        } else {
            var singleUsage = try await usageCaller(token, accountId)
            if singleUsage.0 == 401 {
                (token, auth) = try await refreshAndPersist(auth, path: path, postToken: postToken)
                singleUsage = try await usageCaller(token, accountId)
            }
            (code, body) = singleUsage
        }

        if code == 429 { throw ProviderError.rateLimited }
        if code == 401 { throw ProviderError.tokenExpired }
        guard code == 200 else { throw ProviderError.http(code) }

        var usage = try parseUsageResponse(body)
        usage.accountKey = account.accountId
        usage.accountLabel = account.homeLabel
        usage.accountEmail = account.email
        if usage.plan == nil {
            usage.plan = displayPlan(account.planHint)
        }

        if includeResetCredits {
            // 手動重置：獨立端點有到期日；失敗或非 200 時仍保留 usage 內的 available_count（若有）
            if let (rc, rbody) = resetResponse, rc == 200 {
                let info = parseResetCredits(rbody)
                usage.planAccessory = formatResetAccessory(count: info.count, earliest: info.earliest)
            }
        } else {
            usage.planAccessory = nil
        }

        return usage
    }

    static func parseUsageResponse(_ data: Data) throws -> ProviderUsage {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rl = obj["rate_limit"] as? [String: Any] else {
            throw ProviderError.apiChanged("Codex usage 回應缺少 rate_limit。")
        }

        // 不要硬編碼 primary=5h / secondary=week：OpenAI 會改窗口長度
        // （例如暫時取消 5 小時、只剩週限）。標籤一律由 limit_window_seconds 推導。
        var buckets: [UsageBucket] = []
        var seenKeys = Set<String>()

        func appendWindow(_ value: Any?, role: String, preferredLabel: String? = nil) {
            guard let bucket = parseWindow(value, role: role, preferredLabel: preferredLabel) else { return }
            var b = bucket
            if seenKeys.contains(b.key) {
                b.key = "\(role).\(b.key)"
            }
            seenKeys.insert(b.key)
            buckets.append(b)
        }

        appendWindow(rl["primary_window"], role: "primary")
        appendWindow(rl["secondary_window"], role: "secondary")

        // 未來可能出現的額外窗口（陣列或單一物件）
        if let extras = rl["additional_windows"] as? [[String: Any]]
            ?? obj["additional_rate_limits"] as? [[String: Any]] {
            for (i, w) in extras.enumerated() {
                appendWindow(w, role: "extra.\(i)")
            }
        } else if let extra = obj["additional_rate_limits"] as? [String: Any] {
            appendWindow(extra, role: "extra")
        }

        if rl["code_review_rate_limit"] != nil || obj["code_review_rate_limit"] != nil {
            appendWindow(rl["code_review_rate_limit"] ?? obj["code_review_rate_limit"],
                         role: "code_review",
                         preferredLabel: "Code review")
        }

        guard !buckets.isEmpty else {
            throw ProviderError.apiChanged("Codex usage 回應沒有任何可用的 rate limit 窗口。")
        }

        // usage 內常只有 available_count，無到期明細
        var accessory: String? = nil
        if let block = obj["rate_limit_reset_credits"] as? [String: Any],
           let n = number(block["available_count"]), n > 0 {
            accessory = formatResetAccessory(count: Int(n), earliest: nil)
        }

        return ProviderUsage(
            provider: .codex,
            buckets: buckets,
            plan: displayPlan(obj["plan_type"] as? String),
            planAccessory: accessory,
            error: nil,
            updatedAt: Date()
        )
    }

    /// API plan_type → 顯示名（team 已更名 Business）。
    static func displayPlan(_ planType: String?) -> String? {
        guard let raw = planType?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        switch raw.lowercased() {
        case "team", "business": return "Business"
        case "plus": return "Plus"
        case "pro": return "Pro"
        case "free": return "Free"
        case "enterprise": return "Enterprise"
        default: return raw
        }
    }

    struct ResetCreditsInfo: Equatable {
        var count: Int
        var earliest: Date?
    }

    static func parseResetCredits(_ data: Data) -> ResetCreditsInfo {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ResetCreditsInfo(count: 0, earliest: nil)
        }
        let count = Int(number(obj["available_count"]) ?? 0)
        var earliest: Date?
        if let credits = obj["credits"] as? [[String: Any]] {
            for c in credits {
                let status = (c["status"] as? String)?.lowercased() ?? ""
                // available / active 都算可用
                guard status == "available" || status == "active" else { continue }
                guard let exp = Date.fromISO(c["expires_at"] as? String) else { continue }
                if let cur = earliest {
                    if exp < cur { earliest = exp }
                } else {
                    earliest = exp
                }
            }
        }
        return ResetCreditsInfo(count: count, earliest: earliest)
    }

    /// 方案旁文案：「重置 ×2 · 7/26」；無數則 nil。
    static func formatResetAccessory(count: Int, earliest: Date?, lang: AppLanguage = .system) -> String? {
        guard count > 0 else { return nil }
        if let earliest {
            let f = DateFormatter()
            f.dateFormat = "M/d"
            let day = f.string(from: earliest)
            return String(format: Loc.tr("codex.reset.badge", lang), count, day)
        }
        return String(format: Loc.tr("codex.reset.count", lang), count)
    }

    /// 解析單一窗口。`value` 可為 null（略過）。
    private static func parseWindow(_ value: Any?, role: String, preferredLabel: String? = nil) -> UsageBucket? {
        guard let w = value as? [String: Any],
              let percent = number(w["used_percent"]) else { return nil }

        let windowSeconds = number(w["limit_window_seconds"])
        let identity = windowIdentity(seconds: windowSeconds, role: role)

        let reset: Date?
        if let t = number(w["reset_at"]) {
            reset = Date(timeIntervalSince1970: t)
        } else if let after = number(w["reset_after_seconds"]) {
            reset = Date().addingTimeInterval(after)
        } else {
            reset = nil
        }

        let resolvedWindowSeconds: TimeInterval?
        if let s = windowSeconds, s > 0 {
            resolvedWindowSeconds = s
        } else if identity.key == "5h" {
            resolvedWindowSeconds = 5 * 3600
        } else if identity.key == "week" {
            resolvedWindowSeconds = 7 * 86_400
        } else {
            resolvedWindowSeconds = nil
        }

        return UsageBucket(
            key: identity.key,
            label: preferredLabel ?? identity.label,
            usedPercent: percent,
            resetsAt: reset,
            defaultOn: true,
            windowSeconds: resolvedWindowSeconds
        )
    }

    /// 依窗口長度推導穩定 key + localization label（或字面標籤）。
    /// 容忍秒數誤差（API 可能給 17999 / 604801 等近似值）。
    static func windowIdentity(seconds: Double?, role: String) -> (key: String, label: String) {
        guard let s = seconds, s > 0 else {
            // 舊回應沒有 limit_window_seconds：維持歷史假設 primary≈5h、secondary≈week
            switch role {
            case "primary": return ("5h", "win.5h")
            case "secondary": return ("week", "win.week")
            default: return (role, role)
            }
        }

        let hour: Double = 3600
        let day: Double = 86_400

        if s <= 6 * hour {
            // ~1–6 小時：session / 5h 類
            return ("5h", "win.5h")
        }
        if s <= 1.5 * day {
            return ("day", "win.day")
        }
        if s <= 10 * day {
            return ("week", "win.week")
        }
        if s <= 40 * day {
            return ("month", "win.month")
        }

        // 未知長窗口：顯示實際天數，避免再誤標成「5 小時」
        let days = max(1, Int((s / day).rounded()))
        return ("win-\(days)d", "\(days)d")
    }

    private static func number(_ value: Any?) -> Double? {
        if let n = value as? Double { return n }
        if let n = value as? Int { return Double(n) }
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s) }
        return nil
    }
}
