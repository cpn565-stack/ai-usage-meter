import Foundation

/// Claude(訂閱):解密 Claude.app 的 oauth tokenCache,呼叫 /api/oauth/usage。
/// token 過期時主動用 refresh token 續期,並把新 token(含輪替後的 refresh token)寫回 config.json,
/// 讓 Claude.app 與本工具保持同步(refresh token 每次續期都會輪替,故必須寫回)。
enum ClaudeProvider {
    static let configPath = NSString(string: "~/Library/Application Support/Claude/config.json").expandingTildeInPath
    static let defaultClaudeJsonPath = NSString(string: "~/.claude.json").expandingTildeInPath
    static let keychainService = "Claude Safe Storage"
    static let keychainAccount = "Claude Key"
    static let usageURL = "https://api.anthropic.com/api/oauth/usage"
    // OAuth token 端點 2026-06 從 console.anthropic.com 搬到 platform.claude.com(舊 host 回 404)。
    static let tokenURL = "https://platform.claude.com/v1/oauth/token"
    static let userAgent = "claude-cli/2.0.0 (external, cli)"
    // Claude.app 升級後改用 oauth:tokenCacheV2(舊版 oauth:tokenCache 的 token 會停止維護而過期)。優先 V2,退回 V1。
    static let cacheKeysPreferred = ["oauth:tokenCacheV2", "oauth:tokenCache"]

    // safeStorage 金鑰不會輪替：記憶體 → Application Support 檔案 → Keychain（僅首次 / 失效時）。
    // 避免每次 refresh 或重裝後的 ad-hoc 簽章變更就彈 Keychain 密碼框。
    typealias TokenRequester = (_ url: String, _ headers: [String: String], _ body: [String: Any]) async throws -> (Int, Data)

    private static let keyLock = NSLock()
    private static var cachedKey: Data?
    private static let keyFileName = "claude-safe-storage.key"

    private static func getCachedKey() -> Data? {
        keyLock.lock(); defer { keyLock.unlock() }
        return cachedKey
    }

    private static func setCachedKey(_ key: Data?) {
        keyLock.lock(); defer { keyLock.unlock() }
        cachedKey = key
    }

    struct ParsedCacheKey: Equatable, Sendable {
        let rawKey: String
        let accountUuid: String?
        let clientId: String
        let scopes: Set<String>
        let hasExplicitUserScopes: Bool
    }

    static func parseCacheKey(_ key: String) -> ParsedCacheKey {
        let accountUuid: String?
        let remainder: String
        if key.hasPrefix("acct:") {
            let afterPrefix = key.dropFirst("acct:".count)
            if let barIdx = afterPrefix.firstIndex(of: "|") {
                let acctPart = afterPrefix[..<barIdx].trimmingCharacters(in: .whitespacesAndNewlines)
                accountUuid = acctPart.isEmpty ? nil : acctPart
                remainder = String(afterPrefix[afterPrefix.index(after: barIdx)...])
            } else {
                accountUuid = nil
                remainder = key
            }
        } else {
            accountUuid = nil
            remainder = key
        }

        let clientId = remainder.split(separator: ":").first.map(String.init) ?? ""

        var scopes = Set<String>()
        let schemeRange = remainder.range(of: ":https://") ?? remainder.range(of: ":http://")
        if let schemeRange {
            let afterScheme = remainder[schemeRange.upperBound...]
            if let scopeColon = afterScheme.firstIndex(of: ":") {
                let scopeStr = afterScheme[afterScheme.index(after: scopeColon)...]
                for token in scopeStr.split(whereSeparator: \.isWhitespace) {
                    scopes.insert(String(token))
                }
            }
        }
        let hasExplicitUserScopes = !scopes.isEmpty || remainder.contains("user:")
        return ParsedCacheKey(
            rawKey: key,
            accountUuid: accountUuid,
            clientId: clientId,
            scopes: scopes,
            hasExplicitUserScopes: hasExplicitUserScopes
        )
    }

    static func extractClientId(from ccKey: String) -> String {
        parseCacheKey(ccKey).clientId
    }

    static func isEligibleUsageEntry(parsedKey: ParsedCacheKey, entry: [String: Any]) -> Bool {
        let hasToken = (entry["token"] as? String)?.isEmpty == false
        let hasRefresh = (entry["refreshToken"] as? String)?.isEmpty == false
        guard hasToken || hasRefresh else { return false }

        if parsedKey.scopes.contains("user:profile") { return true }
        if parsedKey.rawKey.contains("claude_code") { return true }
        if parsedKey.hasExplicitUserScopes { return false }

        return (entry["subscriptionType"] as? String)?.isEmpty == false
            || (entry["rateLimitTier"] as? String)?.isEmpty == false
            || (entry["identityChecked"] as? Bool) == true
    }

    struct Store: @unchecked Sendable {
        var cfg: [String: Any]
        var tokenCache: [String: Any]
        var allTokenCaches: [[String: Any]] = []
        var ccKey: String
        var entry: [String: Any]
        var decKey: Data
        var cacheKey: String      // 這個 store 是從哪個 config 鍵讀出來的(寫回時用同一個)
        var accountUuid: String? = nil
    }

    private struct Candidate {
        let cacheKey: String
        let cacheRank: Int
        let tokenCache: [String: Any]
        let parsedKey: ParsedCacheKey
        let entry: [String: Any]
        let isUnexpired: Bool
        let hasRefresh: Bool
        let expSec: Double
        let hasProfileScope: Bool
    }

    static func isSameAccount(_ lhs: Store, _ rhs: Store) -> Bool {
        if lhs.accountUuid != nil || rhs.accountUuid != nil {
            return lhs.accountUuid == rhs.accountUuid
        }
        let lc = extractClientId(from: lhs.ccKey)
        let rc = extractClientId(from: rhs.ccKey)
        return !lc.isEmpty && lc == rc
    }

    static func safeStorageKey(readOnly: Bool = false) throws -> Data {
        if let k = getCachedKey() { return k }
        if let disk = AppSupportCache.readData(keyFileName, readOnly: readOnly), !disk.isEmpty {
            setCachedKey(disk)
            return disk
        }
        guard let k = Keychain.genericPassword(service: keychainService, account: keychainAccount) else {
            throw ProviderError.noCredentials("Keychain『\(keychainService)』(需允許存取)")
        }
        setCachedKey(k)
        if !readOnly {
            AppSupportCache.writeData(k, name: keyFileName)
        }
        return k
    }

    /// 讀 config.json + 解密 tokenCache(V2/V1),依目前帳號與有效狀態排序回傳可用候選清單。
    static func loadStores(
        configFilePath: String = configPath,
        keyOverride: Data? = nil,
        readOnly: Bool = false,
        now: Date = Date()
    ) throws -> [Store] {
        guard let cfgData = FileManager.default.contents(atPath: configFilePath),
              let cfg = try? JSONSerialization.jsonObject(with: cfgData) as? [String: Any] else {
            throw ProviderError.noCredentials("Claude config.json")
        }
        let preferredAcctRaw = (cfg["lastKnownAccountUuid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let preferredAcct = (preferredAcctRaw?.isEmpty == false) ? preferredAcctRaw : nil
        let key = try keyOverride ?? safeStorageKey(readOnly: readOnly)

        var lastErr: Error?
        var decryptedCaches: [(cacheKey: String, cacheRank: Int, tc: [String: Any])] = []
        for (cacheRank, cacheKey) in cacheKeysPreferred.enumerated() {
            guard let enc = cfg[cacheKey] as? String else { continue }
            let plain: Data
            do {
                plain = try Crypto.decryptElectronV10(base64Value: enc, keychainPassword: key)
            } catch {
                // 金鑰可能失效 → 清記憶體與檔案快取，下次才再問 Keychain
                if keyOverride == nil {
                    setCachedKey(nil)
                    if !readOnly {
                        AppSupportCache.remove(keyFileName)
                    }
                }
                lastErr = error
                continue
            }
            guard let tc = try? JSONSerialization.jsonObject(with: plain) as? [String: Any] else {
                lastErr = ProviderError.decrypt("\(cacheKey) 解出非 JSON"); continue
            }
            decryptedCaches.append((cacheKey: cacheKey, cacheRank: cacheRank, tc: tc))
        }

        let nowSec = now.timeIntervalSince1970
        var candidates: [Candidate] = []
        for cache in decryptedCaches {
            for (k, v) in cache.tc {
                guard let entry = v as? [String: Any] else { continue }
                let parsed = parseCacheKey(k)
                guard isEligibleUsageEntry(parsedKey: parsed, entry: entry) else { continue }
                let token = (entry["token"] as? String) ?? ""
                let rt = (entry["refreshToken"] as? String) ?? ""
                let expSec = (number(entry["expiresAt"]) ?? 0) / 1000.0
                let isUnexpired = !token.isEmpty && expSec > nowSec + 120
                candidates.append(Candidate(
                    cacheKey: cache.cacheKey,
                    cacheRank: cache.cacheRank,
                    tokenCache: cache.tc,
                    parsedKey: parsed,
                    entry: entry,
                    isUnexpired: isUnexpired,
                    hasRefresh: !rt.isEmpty,
                    expSec: expSec,
                    hasProfileScope: parsed.scopes.contains("user:profile")
                ))
            }
        }

        if candidates.isEmpty {
            if let firstCache = decryptedCaches.first {
                throw ProviderError.parse("\(firstCache.cacheKey) 內找不到可用 OAuth entry")
            }
            throw lastErr ?? ProviderError.noCredentials("Claude oauth:tokenCache(V2/V1 皆無)")
        }

        let targetAccountUuid: String?
        if let preferredAcct {
            targetAccountUuid = preferredAcct
        } else {
            let withAccount = candidates.filter { $0.parsedKey.accountUuid != nil }
            if let best = withAccount.min(by: { a, b in
                if a.cacheRank != b.cacheRank { return a.cacheRank < b.cacheRank }
                if a.expSec != b.expSec { return a.expSec > b.expSec }
                return a.parsedKey.rawKey < b.parsedKey.rawKey
            }) {
                targetAccountUuid = best.parsedKey.accountUuid
            } else {
                targetAccountUuid = nil
            }
        }

        let scoped: [Candidate]
        if let targetAccountUuid {
            scoped = candidates.filter { $0.parsedKey.accountUuid == targetAccountUuid || $0.parsedKey.accountUuid == nil }
        } else {
            scoped = candidates
        }
        guard !scoped.isEmpty else {
            throw ProviderError.noCredentials("Claude oauth:tokenCache(目前帳號無可用憑證)")
        }

        let sorted = scoped.sorted { a, b in
            if a.isUnexpired != b.isUnexpired { return a.isUnexpired && !b.isUnexpired }
            if a.cacheRank != b.cacheRank { return a.cacheRank < b.cacheRank }
            if a.hasRefresh != b.hasRefresh { return a.hasRefresh && !b.hasRefresh }
            if a.expSec != b.expSec { return a.expSec > b.expSec }
            if a.hasProfileScope != b.hasProfileScope { return a.hasProfileScope && !b.hasProfileScope }
            return a.parsedKey.rawKey < b.parsedKey.rawKey
        }

        let allCaches = decryptedCaches.map(\.tc)
        return sorted.map { cand in
            Store(
                cfg: cfg,
                tokenCache: cand.tokenCache,
                allTokenCaches: allCaches,
                ccKey: cand.parsedKey.rawKey,
                entry: cand.entry,
                decKey: key,
                cacheKey: cand.cacheKey,
                accountUuid: cand.parsedKey.accountUuid ?? targetAccountUuid
            )
        }
    }

    /// 讀 config.json + 解密 tokenCache,取出最優先可用 entry。
    /// 優先讀 oauth:tokenCacheV2(Claude.app 現用),退回舊的 oauth:tokenCache。
    static func loadStore(
        configFilePath: String = configPath,
        keyOverride: Data? = nil,
        readOnly: Bool = false,
        now: Date = Date()
    ) throws -> Store {
        try loadStores(configFilePath: configFilePath, keyOverride: keyOverride, readOnly: readOnly, now: now)[0]
    }

    private static func findRescuedToken(
        in stores: [Store],
        matching working: Store,
        workingToken: String,
        minValidSeconds: TimeInterval
    ) -> (String, Store)? {
        guard let best = stores.first, isSameAccount(working, best) else { return nil }
        let candidates: [Store] = [best] + stores.filter { $0.cacheKey == working.cacheKey && $0.ccKey == working.ccKey }
        for cand in candidates {
            let diskToken = cand.entry["token"] as? String ?? ""
            let diskExpMs = number(cand.entry["expiresAt"]) ?? 0
            if !diskToken.isEmpty,
               (cand.ccKey != working.ccKey || cand.cacheKey != working.cacheKey || diskToken != workingToken),
               Date(timeIntervalSince1970: diskExpMs / 1000) > Date().addingTimeInterval(minValidSeconds) {
                return (diskToken, cand)
            }
        }
        return nil
    }

    /// 用 refresh token 續期,更新 entry,re-encrypt 後原子寫回 config.json(0o600)。
    static func refreshAndPersist(
        _ store: Store,
        configFilePath: String = configPath,
        keyOverride: Data? = nil,
        postToken: TokenRequester = { url, headers, body in try await Net.postJSON(url, headers: headers, body: body) },
        beforeWriteSwapForTest: ((Int) throws -> Void)? = nil
    ) async throws -> (String, Store) {
        let resolved = (try? AtomicSecureFile.resolveTargetPath(configFilePath)) ?? configFilePath
        let gateKey = "claude:\(resolved)"
        await KeyedAsyncMutex.shared.lock(key: gateKey)
        defer { KeyedAsyncMutex.shared.unlock(key: gateKey) }

        let origToken = store.entry["token"] as? String ?? ""

        // Step 1: 續期前強制重讀磁碟（若已登出刪檔或切換為不同 client/帳號，絕不拿記憶體舊憑證打續期 API）
        let freshStores = try loadStores(configFilePath: configFilePath, keyOverride: keyOverride ?? store.decKey, readOnly: true)
        let freshBest = freshStores[0]
        guard isSameAccount(store, freshBest) else {
            throw ProviderError.tokenExpired
        }
        let bestToken = freshBest.entry["token"] as? String ?? ""
        let bestExpMs = number(freshBest.entry["expiresAt"]) ?? 0
        if !bestToken.isEmpty,
           (freshBest.ccKey != store.ccKey || freshBest.cacheKey != store.cacheKey || bestToken != origToken),
           Date(timeIntervalSince1970: bestExpMs / 1000) > Date().addingTimeInterval(120) {
            AtomicSecureFile.tightenFilePermissionsIfNeeded(atPath: configFilePath)
            return (bestToken, freshBest)
        }
        guard let freshTarget = freshStores.first(where: { $0.cacheKey == store.cacheKey && $0.ccKey == store.ccKey }) else {
            throw ProviderError.tokenExpired
        }
        let freshToken = freshTarget.entry["token"] as? String ?? ""
        let freshExpMs = number(freshTarget.entry["expiresAt"]) ?? 0
        if !freshToken.isEmpty,
           freshToken != origToken,
           Date(timeIntervalSince1970: freshExpMs / 1000) > Date().addingTimeInterval(120) {
            AtomicSecureFile.tightenFilePermissionsIfNeeded(atPath: configFilePath)
            return (freshToken, freshTarget)
        }
        var working = freshTarget

        let workingToken = working.entry["token"] as? String ?? ""
        guard let rt = working.entry["refreshToken"] as? String, !rt.isEmpty else {
            throw ProviderError.tokenExpired
        }
        let clientId = extractClientId(from: working.ccKey)
        guard !clientId.isEmpty else {
            throw ProviderError.tokenExpired
        }
        let (code, body) = try await postToken(
            tokenURL,
            ["User-Agent": userAgent, "Accept": "application/json"],
            ["grant_type": "refresh_token", "refresh_token": rt, "client_id": clientId]
        )

        guard code == 200,
              let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let at = obj["access_token"] as? String, !at.isEmpty else {
            // Step 2b: 飛行期間若 Claude.app 搶先完成輪替導致本次舊 refreshToken 回 400/401，二次重讀救援
            if code == 400 || code == 401 {
                if let rescuedStores = try? loadStores(configFilePath: configFilePath, keyOverride: keyOverride ?? working.decKey, readOnly: true),
                   let rescued = findRescuedToken(in: rescuedStores, matching: working, workingToken: workingToken, minValidSeconds: 60) {
                    AtomicSecureFile.tightenFilePermissionsIfNeeded(atPath: configFilePath)
                    return rescued
                }
                throw ProviderError.tokenExpired
            }
            throw ProviderError.http(code)
        }

        // Step 3: CAS 兩輪寫回（快照核驗 -> 重新加密與預寫備份 -> RENAME_SWAP 核對舊檔快照），防止序列化與寫回期間覆蓋外部新輪替憑證
        for attempt in 0..<2 {
            guard let currentResolved = try? AtomicSecureFile.resolveTargetPath(configFilePath),
                  currentResolved == resolved,
                  let snapshot = try? AtomicSecureFile.readSnapshot(at: resolved),
                  let latestCfg = try? JSONSerialization.jsonObject(with: snapshot.data) as? [String: Any],
                  let latestEnc = latestCfg[working.cacheKey] as? String,
                  let latestPlain = try? Crypto.decryptElectronV10(base64Value: latestEnc, keychainPassword: working.decKey),
                  let latestTC = try? JSONSerialization.jsonObject(with: latestPlain) as? [String: Any],
                  let latestEntry = latestTC[working.ccKey] as? [String: Any],
                  (latestEntry["token"] as? String ?? "") == workingToken,
                  (latestEntry["refreshToken"] as? String ?? "") == rt else {
                break
            }

            var mergedCfg = latestCfg
            var mergedTC = latestTC
            var baseEntry = latestEntry

            baseEntry["token"] = at
            if let nrt = obj["refresh_token"] as? String, !nrt.isEmpty {
                baseEntry["refreshToken"] = nrt
            } else {
                baseEntry["refreshToken"] = rt
            }
            let expiresIn = number(obj["expires_in"]) ?? 28800
            baseEntry["expiresAt"] = (Date().timeIntervalSince1970 + expiresIn) * 1000
            mergedTC[working.ccKey] = baseEntry

            let plain = try JSONSerialization.data(withJSONObject: mergedTC, options: [])
            guard let encB64 = Crypto.encryptElectronV10(plaintext: plain, keychainPassword: working.decKey) else {
                throw ProviderError.decrypt("tokenCache 重新加密失敗")
            }
            mergedCfg[working.cacheKey] = encB64
            let cfgData = try JSONSerialization.data(withJSONObject: mergedCfg, options: [])
            let stagedBackup = try FileBackups.stageBackupData(snapshot.data, forResolvedPath: resolved, tag: "claude")
            let committed = try AtomicSecureFile.replacePrivateDataIfUnchanged(
                cfgData,
                expecting: snapshot,
                to: configFilePath,
                beforeSwapHookForTest: beforeWriteSwapForTest.map { hook in { try hook(attempt) } }
            )
            if committed {
                FileBackups.finalizeBackup(forResolvedPath: resolved, tag: "claude")
                working.cfg = mergedCfg
                working.tokenCache = mergedTC
                working.entry = baseEntry
                return (at, working)
            }
            try? FileManager.default.removeItem(at: stagedBackup)
        }

        if let currentResolved = try? AtomicSecureFile.resolveTargetPath(configFilePath),
           currentResolved == resolved,
           let latestStores = try? loadStores(configFilePath: resolved, keyOverride: keyOverride ?? working.decKey, readOnly: true),
           let rescued = findRescuedToken(in: latestStores, matching: working, workingToken: workingToken, minValidSeconds: 60) {
            return rescued
        }

        var ephemeral = working
        var epEntry = working.entry
        epEntry["token"] = at
        if let nrt = obj["refresh_token"] as? String, !nrt.isEmpty {
            epEntry["refreshToken"] = nrt
        } else {
            epEntry["refreshToken"] = rt
        }
        let expiresIn = number(obj["expires_in"]) ?? 28800
        epEntry["expiresAt"] = (Date().timeIntervalSince1970 + expiresIn) * 1000
        ephemeral.entry = epEntry
        return (at, ephemeral)
    }

    static func callUsage(_ token: String) async throws -> (Int, Data) {
        try await Net.get(usageURL, headers: [
            "Authorization": "Bearer \(token)",
            "anthropic-beta": "oauth-2025-04-20",
            "anthropic-version": "2023-06-01",
            "Accept": "application/json",
            "User-Agent": "ai-usage-meter/0.1",
        ])
    }

    static func fetch() async throws -> ProviderUsage {
        let stores = try await BlockingDiscovery.runThrowing { try loadStores() }
        var triedCredentials = Set<String>()
        var lastAuthError: Error?

        for (idx, candidate) in stores.enumerated() {
            var store = candidate
            var token = store.entry["token"] as? String ?? ""
            let rt = store.entry["refreshToken"] as? String ?? ""
            let credSig = "\(token)|\(rt)"
            let inserted = triedCredentials.insert(credSig).inserted
            if idx > 0 && !inserted { continue }

            let expMs = number(store.entry["expiresAt"]) ?? 0
            let expired = token.isEmpty || Date(timeIntervalSince1970: expMs / 1000) <= Date().addingTimeInterval(120)
            if expired {   // 過期/將過期 → 主動續期(Claude.app 沒幫忙時)
                do {
                    (token, store) = try await refreshAndPersist(store)
                } catch ProviderError.tokenExpired {
                    lastAuthError = ProviderError.tokenExpired
                    continue
                }
            }

            var (code, data) = try await callUsage(token)
            if code == 401 {   // token 意外失效 → 續期一次重試
                do {
                    (token, store) = try await refreshAndPersist(store)
                } catch ProviderError.tokenExpired {
                    lastAuthError = ProviderError.tokenExpired
                    continue
                }
                (code, data) = try await callUsage(token)
            }
            if code == 429 { throw ProviderError.rateLimited }
            if code == 401 || code == 403 {
                lastAuthError = ProviderError.tokenExpired
                continue
            }
            guard code == 200 else { throw ProviderError.http(code) }
            return try parseUsageResponse(data, tokenCache: store.tokenCache, fallbackPlan: resolvePlan(for: store))
        }

        throw lastAuthError ?? ProviderError.tokenExpired
    }

    static func parseUsageResponse(_ data: Data, tokenCache: [String: Any], fallbackPlan: String? = nil) throws -> ProviderUsage {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderError.apiChanged("Claude /api/oauth/usage 回應不是 JSON。")
        }
        var buckets = parseLimitBuckets(obj)

        let legacyBuckets = parseLegacyBuckets(obj)
        if buckets.isEmpty {
            buckets = legacyBuckets
        } else {
            var seenKeys = Set(buckets.map(\.key))
            var seenLabels = Set(buckets.map { $0.label.lowercased() })
            for bucket in legacyBuckets where !seenKeys.contains(bucket.key) && !seenLabels.contains(bucket.label.lowercased()) {
                buckets.append(bucket)
                seenKeys.insert(bucket.key)
                seenLabels.insert(bucket.label.lowercased())
            }
        }

        guard !buckets.isEmpty else {
            throw ProviderError.apiChanged("Claude usage 回應缺少已知 quota 欄位。")
        }
        return ProviderUsage(provider: .claude, buckets: buckets, plan: parsePlan(tokenCache: tokenCache) ?? fallbackPlan, error: nil, updatedAt: Date())
    }

    private static func parseLegacyBuckets(_ obj: [String: Any]) -> [UsageBucket] {
        // (jsonKey, bucketKey, label, defaultOn, windowSeconds)
        let cats: [(String, String, String, Bool, TimeInterval)] = [
            ("five_hour",          "5h",     "win.5h",   true,  5 * 3600),
            ("seven_day",          "week",   "win.week", true,  7 * 86_400),
            ("seven_day_omelette", "design", "Design",   true,  7 * 86_400),   // Claude Design
            ("seven_day_sonnet",   "sonnet", "Sonnet",   false, 7 * 86_400),
            ("seven_day_opus",     "opus",   "Opus",     false, 7 * 86_400),
            ("seven_day_cowork",   "cowork", "Cowork",   false, 7 * 86_400),
        ]
        var buckets: [UsageBucket] = []
        for (jk, key, label, on, winSecs) in cats {
            guard let w = obj[jk] as? [String: Any], let u = w["utilization"] as? Double else { continue }
            buckets.append(UsageBucket(key: key, label: label, usedPercent: u,
                                       resetsAt: Date.fromISO(w["resets_at"] as? String),
                                       defaultOn: on, windowSeconds: winSecs))
        }
        return buckets
    }

    private static func parseLimitBuckets(_ obj: [String: Any]) -> [UsageBucket] {
        guard let limits = obj["limits"] as? [[String: Any]] else { return [] }
        return limits.compactMap(limitBucket)
    }

    private static func limitBucket(_ limit: [String: Any]) -> UsageBucket? {
        guard let percent = number(limit["percent"]) else { return nil }
        let kind = limit["kind"] as? String ?? limit["group"] as? String ?? "limit"
        let reset = Date.fromISO(limit["resets_at"] as? String)

        switch kind {
        case "session":
            return UsageBucket(key: "5h", label: "win.5h", usedPercent: percent, resetsAt: reset,
                               windowSeconds: 5 * 3600)
        case "weekly_all":
            return UsageBucket(key: "week", label: "win.week", usedPercent: percent, resetsAt: reset,
                               windowSeconds: 7 * 86_400)
        case "weekly_scoped":
            let scoped = scopedLimitIdentity(limit["scope"])
            return UsageBucket(key: "weekly.\(scoped.key)", label: scoped.label,
                               usedPercent: percent, resetsAt: reset, defaultOn: true,
                               windowSeconds: 7 * 86_400)
        default:
            let label = titleFromIdentifier(kind)
            return UsageBucket(key: stableKeyPart(kind), label: label,
                               usedPercent: percent, resetsAt: reset, defaultOn: false,
                               windowSeconds: nil)
        }
    }

    private static func scopedLimitIdentity(_ scopeValue: Any?) -> (key: String, label: String) {
        guard let scope = scopeValue as? [String: Any] else { return ("scoped", "Scoped") }
        for scopeKey in ["model", "surface"] {
            guard let item = scope[scopeKey] as? [String: Any] else { continue }
            let id = (item["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (item["display_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = [name, id].compactMap { $0 }.first { !$0.isEmpty }
            if let label {
                return (stableKeyPart(id?.isEmpty == false ? id! : label), label)
            }
        }
        return ("scoped", "Scoped")
    }

    static func number(_ value: Any?) -> Double? {
        if let n = value as? Double { return n }
        if let n = value as? Int { return Double(n) }
        if let n = value as? NSNumber { return n.doubleValue }
        return nil
    }

    private static func stableKeyPart(_ value: String) -> String {
        var out = ""
        for scalar in value.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                out.append(Character(scalar))
            } else if !out.hasSuffix("-") {
                out.append("-")
            }
        }
        let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? "unknown" : trimmed
    }

    private static func titleFromIdentifier(_ value: String) -> String {
        value.split(separator: "_")
            .map { part in part.prefix(1).uppercased() + part.dropFirst() }
            .joined(separator: " ")
    }

    /// 掃描所有 token 組,取最高方案名(claude_code 那組可能是較低的 claude_ai/pro,但帳號其實是 Max)。
    static func parsePlan(tokenCache tc: [String: Any], accountUuid: String? = nil) -> String? {
        var tiers: [String] = [], subs: [String] = []
        for (k, v) in tc {
            guard let d = v as? [String: Any] else { continue }
            if let accountUuid {
                let parsed = parseCacheKey(k)
                if let entryAcct = parsed.accountUuid, entryAcct != accountUuid { continue }
            }
            if let t = d["rateLimitTier"] as? String { tiers.append(t.lowercased()) }
            if let s = d["subscriptionType"] as? String { subs.append(s.lowercased()) }
        }
        if tiers.contains(where: { $0.contains("max_20x") }) { return "Max 20x" }
        if tiers.contains(where: { $0.contains("max_5x") })  { return "Max 5x" }
        if subs.contains("max") || tiers.contains(where: { $0.contains("claude_max") }) { return "Max" }
        if subs.contains("pro") { return "Pro" }
        if subs.contains("team") { return "Team" }
        if subs.contains("enterprise") { return "Enterprise" }
        return nil
    }

    /// 依序從目前 tokenCache、config.json 其他 tokenCache、最後 ~/.claude.json 的 oauthAccount 解析方案名（全程只讀本機檔案，不碰 Keychain）。
    static func resolvePlan(for store: Store, claudeJsonPath: String = defaultClaudeJsonPath) -> String? {
        if let p = parsePlan(tokenCache: store.tokenCache, accountUuid: store.accountUuid) { return p }
        for tc in store.allTokenCaches {
            if let p = parsePlan(tokenCache: tc, accountUuid: store.accountUuid) { return p }
        }
        guard let data = FileManager.default.contents(atPath: claudeJsonPath),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oa = root["oauthAccount"] as? [String: Any] else {
            return nil
        }
        if let want = store.accountUuid,
           let got = oa["accountUuid"] as? String, !got.isEmpty,
           want != got {
            return nil
        }
        let tiers = [oa["organizationRateLimitTier"] as? String, oa["userRateLimitTier"] as? String]
            .compactMap { $0?.lowercased() }
        if tiers.contains(where: { $0.contains("max_20x") }) { return "Max 20x" }
        if tiers.contains(where: { $0.contains("max_5x") })  { return "Max 5x" }
        switch (oa["organizationType"] as? String)?.lowercased() {
        case "claude_max":        return "Max"
        case "claude_pro":        return "Pro"
        case "claude_team":       return "Team"
        case "claude_enterprise": return "Enterprise"
        default:                  return nil
        }
    }
}
