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
        let profile = payload["https://api.openai.com/profile"] as? [String: Any]
        return (
            (auth?["chatgpt_account_id"] as? String) ?? (payload["chatgpt_account_id"] as? String),
            auth?["chatgpt_plan_type"] as? String,
            (payload["email"] as? String) ?? (profile?["email"] as? String)
        )
    }

    private static func nonEmptyTrimmed(_ value: Any?) -> String? {
        guard let raw = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        return raw
    }

    private struct AccountClaims {
        var explicitAccountId: String?
        var idAccountId: String?
        var accessAccountId: String?
        var idUserId: String?
        var accessUserId: String?
        var idSub: String?
        var accessSub: String?
        var idEmail: String?
        var accessEmail: String?

        var effectiveAccountId: String? { explicitAccountId ?? idAccountId ?? accessAccountId }
        var effectiveUserId: String? { idUserId ?? accessUserId }
        var effectiveSub: String? { idSub ?? accessSub }
        var effectiveEmail: String? { idEmail ?? accessEmail }
        var effectiveSeatIdentity: String? { effectiveUserId ?? effectiveSub ?? effectiveEmail }
    }

    private static func extractAccountClaims(_ tokens: [String: Any]) -> AccountClaims {
        let explicit = nonEmptyTrimmed(tokens["account_id"])

        let idPayload = (tokens["id_token"] as? String).flatMap { jwtPayload($0) }
        let idAuth = idPayload?["https://api.openai.com/auth"] as? [String: Any]
        let idProfile = idPayload?["https://api.openai.com/profile"] as? [String: Any]
        let idAcct = nonEmptyTrimmed(idAuth?["chatgpt_account_id"]) ?? nonEmptyTrimmed(idPayload?["chatgpt_account_id"])
        let idUser = nonEmptyTrimmed(idAuth?["chatgpt_user_id"] ?? idAuth?["user_id"])
        let idSub = nonEmptyTrimmed(idPayload?["sub"])
        let idEmail = (nonEmptyTrimmed(idPayload?["email"]) ?? nonEmptyTrimmed(idProfile?["email"]))?.lowercased()

        let atPayload = (tokens["access_token"] as? String).flatMap { jwtPayload($0) }
        let atAuth = atPayload?["https://api.openai.com/auth"] as? [String: Any]
        let atProfile = atPayload?["https://api.openai.com/profile"] as? [String: Any]
        let atAcct = nonEmptyTrimmed(atAuth?["chatgpt_account_id"]) ?? nonEmptyTrimmed(atPayload?["chatgpt_account_id"])
        let atUser = nonEmptyTrimmed(atAuth?["chatgpt_user_id"] ?? atAuth?["user_id"])
        let atSub = nonEmptyTrimmed(atPayload?["sub"])
        let atEmail = (nonEmptyTrimmed(atPayload?["email"]) ?? nonEmptyTrimmed(atProfile?["email"]))?.lowercased()

        return AccountClaims(
            explicitAccountId: explicit,
            idAccountId: idAcct,
            accessAccountId: atAcct,
            idUserId: idUser,
            accessUserId: atUser,
            idSub: idSub,
            accessSub: atSub,
            idEmail: idEmail,
            accessEmail: atEmail
        )
    }

    /// 比對兩份 `tokens` 是否屬於同一個可確認之 Codex 帳號身分。
    /// 若任一方 `id_token`／`access_token` 內部衝突、任一對應欄位（`account_id`、JWT `chatgpt_account_id`、`user_id`、`sub`、`email`）不一致、
    /// 或雙方皆缺乏任何可驗證身分（無法確認帳號），一律回傳 `false`。
    static func isSameAccount(_ lhs: [String: Any], _ rhs: [String: Any]) -> Bool {
        let l = extractAccountClaims(lhs)
        let r = extractAccountClaims(rhs)
        for claims in [l, r] {
            let ids = [claims.explicitAccountId, claims.idAccountId, claims.accessAccountId].compactMap { $0 }
            guard Set(ids).count <= 1 else { return false }
            if let u = claims.idUserId, let other = claims.accessUserId, u != other { return false }
            if let e = claims.idEmail, let other = claims.accessEmail, e != other { return false }
        }

        // 單份憑證內部之 id_token 與 access_token 若同時帶有 chatgpt_account_id，不得互相衝突
        if let lia = l.idAccountId, let laa = l.accessAccountId, lia != laa { return false }
        if let ria = r.idAccountId, let raa = r.accessAccountId, ria != raa { return false }

        // 雙方對應帳號欄位若同時存在，必須完全一致（含 access_token 內之 chatgpt_account_id）
        if let la = l.explicitAccountId, let ra = r.explicitAccountId, la != ra { return false }
        if let la = l.idAccountId, let ra = r.idAccountId, la != ra { return false }
        if let la = l.accessAccountId, let ra = r.accessAccountId, la != ra { return false }

        // 若僅單方帶有 JWT chatgpt_account_id，亦不得與對方已知帳號識別衝突
        if l.accessAccountId == nil, let ra = r.accessAccountId,
           let lKnown = l.idAccountId ?? l.explicitAccountId, ra != lKnown {
            return false
        }
        if r.accessAccountId == nil, let la = l.accessAccountId,
           let rKnown = r.idAccountId ?? r.explicitAccountId, la != rKnown {
            return false
        }
        if l.idAccountId == nil, let ra = r.idAccountId,
           let lKnown = l.accessAccountId ?? l.explicitAccountId, ra != lKnown {
            return false
        }
        if r.idAccountId == nil, let la = l.idAccountId,
           let rKnown = r.accessAccountId ?? r.explicitAccountId, la != rKnown {
            return false
        }

        if let lu = l.idUserId, let ru = r.idUserId, lu != ru { return false }
        if let lu = l.accessUserId, let ru = r.accessUserId, lu != ru { return false }
        if let lu = l.effectiveUserId, let ru = r.effectiveUserId, lu != ru { return false }

        if let ls = l.idSub, let rs = r.idSub, ls != rs { return false }
        if let ls = l.accessSub, let rs = r.accessSub, ls != rs { return false }
        if let ls = l.effectiveSub, let rs = r.effectiveSub, ls != rs { return false }

        if let le = l.idEmail, let re = r.idEmail, le != re { return false }
        if let le = l.accessEmail, let re = r.accessEmail, le != re { return false }
        if let le = l.effectiveEmail, let re = r.effectiveEmail, le != re { return false }

        switch (l.effectiveAccountId, r.effectiveAccountId) {
        case let (la?, ra?):
            guard la == ra else { return false }
            if l.effectiveSeatIdentity == nil && r.effectiveSeatIdentity == nil { return true }
            // 即使 workspace 一致，兩份憑證也至少要有一項可交叉核對的個人識別。
            return (l.effectiveUserId != nil && l.effectiveUserId == r.effectiveUserId)
                || (l.effectiveSub != nil && l.effectiveSub == r.effectiveSub)
                || (l.effectiveEmail != nil && l.effectiveEmail == r.effectiveEmail)
        case (nil, nil):
            let lFallback = l.effectiveSub ?? l.effectiveUserId ?? l.effectiveEmail
            let rFallback = r.effectiveSub ?? r.effectiveUserId ?? r.effectiveEmail
            guard let lf = lFallback, let rf = rFallback else { return false }
            return lf == rf
        default:
            return false
        }
    }

    /// 比對磁碟當前 `tokens` 是否仍為發起續期時的同一帳號與同一憑證版本（`access_token`、`refresh_token`、`id_token` 均未遭外部替換）。
    static func isSameAccountAndCredentialVersion(_ origin: [String: Any], _ current: [String: Any]) -> Bool {
        guard isSameAccount(origin, current) else { return false }
        let origAT = origin["access_token"] as? String ?? ""
        let curAT = current["access_token"] as? String ?? ""
        guard origAT == curAT else { return false }

        let origRT = origin["refresh_token"] as? String ?? ""
        let curRT = current["refresh_token"] as? String ?? ""
        guard origRT == curRT else { return false }

        let origIDT = origin["id_token"] as? String
        let curIDT = current["id_token"] as? String
        return origIDT == curIDT
    }

    /// 用 refresh token 續期並以 0o600 原子寫回指定 canonical auth.json。
    static func refreshAndPersist(
        _ auth: Auth,
        path: String = authPath,
        postToken: TokenRequester = { url, headers, body in try await Net.postJSON(url, headers: headers, body: body) },
        beforeWriteSwapForTest: ((Int) throws -> Void)? = nil
    ) async throws -> (String, Auth) {
        let resolved = (try? AtomicSecureFile.resolveTargetPath(path)) ?? path
        let gateKey = "codex:\(resolved)"
        await KeyedAsyncMutex.shared.lock(key: gateKey)
        defer { KeyedAsyncMutex.shared.unlock(key: gateKey) }

        let origAT = auth.tokens["access_token"] as? String ?? ""

        // Step 1: 續期前強制重讀並核驗磁碟 auth.json：
        // 若檔案已被移除（登出）、損毀、切換為其他帳號，或無法確認屬於同一帳號，一律拒絕送出續期請求（0 次網路呼叫）。
        let diskAuth = try loadAuth(path: path)
        guard isSameAccount(auth.tokens, diskAuth.tokens) else {
            throw ProviderError.tokenExpired
        }
        let diskAT = diskAuth.tokens["access_token"] as? String ?? ""
        if !diskAT.isEmpty,
           diskAT != origAT,
           let exp = jwtExpiry(diskAT),
           exp > Date().addingTimeInterval(300) {
            AtomicSecureFile.tightenFilePermissionsIfNeeded(atPath: path)
            return (diskAT, diskAuth)
        }
        let working = diskAuth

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
                if let rescued = try? loadAuth(path: path),
                   isSameAccount(working.tokens, rescued.tokens) {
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

        var renewed = working.tokens
        renewed["access_token"] = at
        if let id = obj["id_token"] as? String, !id.isEmpty { renewed["id_token"] = id }
        guard isSameAccount(working.tokens, renewed) else { throw ProviderError.tokenExpired }

        // Step 3: 寫回採 CAS 兩輪迴圈（讀取一致性快照 -> 驗證帳號與憑證版本 -> 預寫備份與 0o600 暫存檔 -> RENAME_SWAP 核對舊檔快照）；
        // 若序列化／備份／交換期間外部行程完成輪替、切帳或刪除檔案，立即放棄覆寫並保留外部檔案完整。
        for attempt in 0..<2 {
            guard let currentResolved = try? AtomicSecureFile.resolveTargetPath(path),
                  currentResolved == resolved,
                  let snapshot = try? AtomicSecureFile.readSnapshot(at: resolved),
                  let latestRoot = try? JSONSerialization.jsonObject(with: snapshot.data) as? [String: Any],
                  let latestTokens = latestRoot["tokens"] as? [String: Any],
                  isSameAccountAndCredentialVersion(working.tokens, latestTokens) else {
                break
            }

            var mergedRoot = latestRoot
            var mergedTokens = latestTokens
            mergedTokens["access_token"] = at
            if let nrt = obj["refresh_token"] as? String, !nrt.isEmpty { mergedTokens["refresh_token"] = nrt }
            if let idt = obj["id_token"] as? String, !idt.isEmpty { mergedTokens["id_token"] = idt }
            mergedRoot["tokens"] = mergedTokens
            mergedRoot["last_refresh"] = Date.toISOString(Date())

            let data = try JSONSerialization.data(withJSONObject: mergedRoot, options: [.prettyPrinted, .sortedKeys])
            let stagedBackup = try FileBackups.stageBackupData(snapshot.data, forResolvedPath: resolved, tag: "codex")
            let committed = try AtomicSecureFile.replacePrivateDataIfUnchanged(
                data,
                expecting: snapshot,
                to: path,
                beforeSwapHookForTest: beforeWriteSwapForTest.map { hook in { try hook(attempt) } }
            )
            if committed {
                FileBackups.finalizeBackup(forResolvedPath: resolved, tag: "codex")
                CodexStoreWatcher.noteSelfPersistedAuth(atPath: path, resolvedPath: resolved, writtenData: data)
                return (at, Auth(root: mergedRoot, tokens: mergedTokens))
            }
            try? FileManager.default.removeItem(at: stagedBackup)
        }

        if let currentResolved = try? AtomicSecureFile.resolveTargetPath(path),
           currentResolved == resolved,
           let latestAuth = try? loadAuth(path: resolved),
           isSameAccount(working.tokens, latestAuth.tokens) {
            let latestAT = latestAuth.tokens["access_token"] as? String ?? ""
            if !latestAT.isEmpty,
               latestAT != workingAT,
               let exp = jwtExpiry(latestAT),
               exp > Date().addingTimeInterval(60) {
                return (latestAT, latestAuth)
            }
        }
        var ephemeralRoot = working.root
        var ephemeralTokens = working.tokens
        ephemeralTokens["access_token"] = at
        if let nrt = obj["refresh_token"] as? String, !nrt.isEmpty { ephemeralTokens["refresh_token"] = nrt }
        if let idt = obj["id_token"] as? String, !idt.isEmpty { ephemeralTokens["id_token"] = idt }
        ephemeralRoot["tokens"] = ephemeralTokens
        return (at, Auth(root: ephemeralRoot, tokens: ephemeralTokens))
    }

    // MARK: - Multi-account discovery

    private struct DiscoveredHome {
        var account: CodexAccount
        var tokens: [String: Any]
        var claims: AccountClaims
    }

    private static func canMergeDiscoveredHomes(_ lhs: DiscoveredHome, _ rhs: DiscoveredHome) -> Bool {
        let lhsHasSeat = lhs.claims.effectiveSeatIdentity != nil
        let rhsHasSeat = rhs.claims.effectiveSeatIdentity != nil
        guard lhsHasSeat == rhsHasSeat else { return false }
        return isSameAccount(lhs.tokens, rhs.tokens)
    }

    static func discover(homeDirectory: String = NSHomeDirectory(),
                         fileManager: FileManager = .default) -> CodexDiscovery {
        let root = URL(fileURLWithPath: homeDirectory, isDirectory: true)
        let defaultHome = root.appendingPathComponent(".codex", isDirectory: true)
        var groups: [[DiscoveredHome]] = []

        for home in candidateHomes(root: root, defaultHome: defaultHome, fileManager: fileManager) {
            guard let discovered = readDiscoveredHome(fromHome: home, defaultHome: defaultHome, fileManager: fileManager) else {
                continue
            }
            if let idx = groups.firstIndex(where: { group in
                group.contains { canMergeDiscoveredHomes($0, discovered) }
            }) {
                groups[idx].append(discovered)
            } else {
                groups.append([discovered])
            }
        }

        var accounts: [CodexAccount] = []
        var skipped: [CodexSkippedHome] = []
        for group in groups {
            let groupAccounts = group.map(\.account)
            var canonical = pickCanonical(groupAccounts)
            if canonical.userId == nil {
                canonical.userId = group.compactMap(\.claims.effectiveUserId).first
            }
            if canonical.email == nil {
                canonical.email = groupAccounts.compactMap(\.email).first
            }
            if canonical.planHint == nil {
                canonical.planHint = groupAccounts.compactMap(\.planHint).first
            }
            if canonical.seatIdentity == nil || canonical.userId != nil {
                canonical.seatIdentity = canonical.userId
                    ?? group.compactMap(\.claims.effectiveSub).first
                    ?? canonical.email?.lowercased()
                    ?? group.compactMap(\.claims.effectiveSeatIdentity).first
            }
            canonical.accountKey = CodexAccount.makeAccountKey(
                accountId: canonical.accountId,
                seatIdentity: canonical.seatIdentity
            )

            let duplicates = groupAccounts
                .filter { $0.homePath != canonical.homePath }
                .sorted { a, b in
                    if a.lastRefresh != b.lastRefresh { return a.lastRefresh > b.lastRefresh }
                    return a.homeLabel.localizedStandardCompare(b.homeLabel) == .orderedAscending
                }
            canonical.alternateHomePaths = duplicates.map(\.homePath)
            if canonical.isDefault,
               let namedAlias = duplicates.first(where: { !$0.isDefault && $0.homeLabel != "default" })?.homeLabel {
                canonical.aliasLabel = namedAlias
            }

            accounts.append(canonical)
            for extra in groupAccounts where extra.homePath != canonical.homePath {
                skipped.append(CodexSkippedHome(
                    homePath: extra.homePath,
                    homeLabel: extra.homeLabel,
                    duplicateOfLabel: canonical.homeLabel
                ))
            }
        }

        var keyCounts: [String: Int] = [:]
        for a in accounts { keyCounts[a.accountKey, default: 0] += 1 }
        for i in accounts.indices where (keyCounts[accounts[i].accountKey] ?? 0) > 1 {
            accounts[i].accountKey = "\(accounts[i].accountKey):home-\(accounts[i].homeLabel)"
        }

        accounts.sort { a, b in
            if a.isDefault != b.isDefault { return a.isDefault }
            let cmp = a.displayLabel.localizedStandardCompare(b.displayLabel)
            if cmp != .orderedSame { return cmp == .orderedAscending }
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
            accountKey: account.accountKey,
            accountLabel: account.displayLabel,
            accountEmail: account.email,
            buckets: [],
            plan: displayPlan(account.planHint),
            planAccessory: nil,
            error: nil,
            updatedAt: nil,
            isActiveAccount: account.isDefault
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

    private static func readDiscoveredHome(fromHome home: URL, defaultHome: URL, fileManager: FileManager) -> DiscoveredHome? {
        let path = home.appendingPathComponent("auth.json").path
        guard let data = fileManager.contents(atPath: path),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let tokens = root["tokens"] as? [String: Any] ?? [:]
        guard tokens["access_token"] is String || tokens["refresh_token"] is String else { return nil }
        let extracted = extractAccountClaims(tokens)
        if let lia = extracted.idAccountId, let laa = extracted.accessAccountId, lia != laa {
            return nil
        }
        let claims = chatgptClaims(idToken: tokens["id_token"] as? String)
        let accessClaims = chatgptClaims(idToken: tokens["access_token"] as? String)
        guard let accountId = extracted.effectiveAccountId else { return nil }

        let isDefault = home.standardizedFileURL.path == defaultHome.standardizedFileURL.path
        let rawEmail = nonEmptyTrimmed(claims.email) ?? nonEmptyTrimmed(accessClaims.email)
        let seatIdentity = extracted.effectiveSeatIdentity
        let account = CodexAccount(
            accountId: accountId,
            seatIdentity: seatIdentity,
            userId: extracted.effectiveUserId,
            email: rawEmail,
            planHint: nonEmptyTrimmed(claims.plan) ?? nonEmptyTrimmed(accessClaims.plan),
            homePath: home.path,
            homeLabel: homeLabel(for: home, isDefault: isDefault),
            isDefault: isDefault,
            lastRefresh: Date.fromISO(root["last_refresh"] as? String) ?? .distantPast
        )
        return DiscoveredHome(account: account, tokens: tokens, claims: extracted)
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

    static func matchesAccountSeat(_ account: CodexAccount, tokens: [String: Any]) -> Bool {
        let claims = extractAccountClaims(tokens)
        guard account.accountId.isEmpty || claims.effectiveAccountId == account.accountId else { return false }
        if let user = claims.idUserId, let accessUser = claims.accessUserId, user != accessUser { return false }
        if let email = claims.idEmail, let other = claims.accessEmail,
           email.lowercased() != other.lowercased() { return false }
        if let email = account.email, let other = claims.effectiveEmail,
           email.lowercased() != other.lowercased() { return false }
        // 共享 workspace ID 無法證明是同一個席位。已知的識別不得降級成僅比對 workspace。
        if let user = account.userId { return claims.effectiveUserId == user }
        if let seat = account.seatIdentity { return claims.effectiveSeatIdentity == seat }
        if let email = account.email { return claims.effectiveEmail?.lowercased() == email.lowercased() }
        return claims.effectiveSeatIdentity == nil && !account.accountId.isEmpty
    }

    static func fetch(
        account: CodexAccount,
        includeResetCredits: Bool = true,
        usageCaller: @escaping EndpointCaller = { token, accountId in try await callUsage(token, accountId) },
        resetCreditsCaller: @escaping EndpointCaller = { token, accountId in try await callResetCredits(token, accountId) },
        postToken: @escaping TokenRequester = { url, headers, body in try await Net.postJSON(url, headers: headers, body: body) }
    ) async throws -> ProviderUsage {
        do {
            return try await fetchFromAuthPath(
                account: account,
                authPath: account.authPath,
                includeResetCredits: includeResetCredits,
                usageCaller: usageCaller,
                resetCreditsCaller: resetCreditsCaller,
                postToken: postToken
            )
        } catch let primaryError as ProviderError {
            let canRescue: Bool
            switch primaryError {
            case .tokenExpired, .noCredentials:
                canRescue = !account.alternateHomePaths.isEmpty
            default:
                canRescue = false
            }
            guard canRescue else { throw primaryError }
            for altHome in account.alternateHomePaths {
                let altAuthPath = (altHome as NSString).appendingPathComponent("auth.json")
                if let rescued = try? await fetchFromAuthPath(
                    account: account,
                    authPath: altAuthPath,
                    includeResetCredits: includeResetCredits,
                    usageCaller: usageCaller,
                    resetCreditsCaller: resetCreditsCaller,
                    postToken: postToken
                ) {
                    return rescued
                }
            }
            throw primaryError
        }
    }

    private static func fetchFromAuthPath(
        account: CodexAccount,
        authPath path: String,
        includeResetCredits: Bool,
        usageCaller: @escaping EndpointCaller,
        resetCreditsCaller: @escaping EndpointCaller,
        postToken: @escaping TokenRequester
    ) async throws -> ProviderUsage {
        var auth = try await BlockingDiscovery.runThrowing { try loadAuth(path: path) }
        guard matchesAccountSeat(account, tokens: auth.tokens),
              isSameAccount(auth.tokens, auth.tokens) else {
            throw ProviderError.tokenExpired
        }
        var token = (auth.tokens["access_token"] as? String) ?? ""
        let accountId = account.accountId.isEmpty ? (extractAccountClaims(auth.tokens).effectiveAccountId ?? "") : account.accountId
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
        usage.accountKey = account.accountKey
        usage.accountLabel = account.displayLabel
        usage.accountEmail = account.email ?? usage.accountEmail
        usage.isActiveAccount = account.isDefault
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
            accountEmail: nonEmptyTrimmed(obj["email"]),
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
