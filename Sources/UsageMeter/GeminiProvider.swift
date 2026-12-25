import Foundation
import Security
import Darwin

/// Gemini / Antigravity:讀 Antigravity 的 Google OAuth token（支援 go-keyring-base64 / go-keyring-encoded / 原始 JSON）。
/// 探索並集包含：
/// 1) aisw file profiles（`$AISW_HOME` 或 `~/.aisw` 下的 `profiles/antigravity/<name>/keyring-secret.json`）
/// 2) 當前生效 session 對應的 standalone / CLI fallback OAuth token（純讀檔：legacy 為 `antigravity-oauth-token` / `jetski-standalone-oauth-token`，unified 為 `-unified` 後綴）
/// 3) aisw `system_keyring` profiles（僅在使用者啟用 Keychain 讀取選項時，讀 `service="aisw", account="profile:agy:<name>"`）
/// 4) 共用 Keychain `gemini/antigravity` 或 `gemini/antigravity-unified`（依 `~/.gemini/antigravity-unified-session` 與 `AGY_UNIFIED_LOGIN` 嚴格擇一；僅在使用者啟用 Keychain 讀取選項時納入並集／救援，附拒絕存取防連環彈窗守衛）
/// 依小寫 email 去重，續期只寫 UsageMeter 自己的 0600 檔案快取，絕不寫回 aisw 檔、jetski 檔或共用 Keychain。
/// 優先 `v1internal:retrieveUserQuotaSummary`（官方 Model Quota：Gemini Models、Gemini 4 Argon、
/// Claude and GPT models）；失敗再退回 `fetchAvailableModels` 依 modelProvider 歸池推斷。
enum GeminiProvider {
    // Antigravity 的公開 OAuth client(包含舊版桌面 client 與 agy 1.5.30+ Unified Session client)。
    // 實際值放在不進版控的 Secrets.swift(見 Secrets.example.swift)。
    static let clientID = Secrets.geminiClientID
    static let clientSecret = Secrets.geminiClientSecret
    static let unifiedClientID = Secrets.geminiUnifiedClientID
    static let unifiedClientSecret = Secrets.geminiUnifiedClientSecret

    struct OAuthClient: Equatable, Sendable {
        var clientID: String
        var clientSecret: String
        var isUnified: Bool

        var isConfigured: Bool {
            let cid = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
            let sec = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
            return !cid.isEmpty && !sec.isEmpty && !cid.contains("YOUR_") && !sec.contains("YOUR_")
        }
    }

    struct OAuthRefreshOutcome: Equatable, Sendable {
        var accessToken: String
        var expiry: Date?
        var usedUnifiedClient: Bool
    }

    static var legacyOAuthClient: OAuthClient {
        OAuthClient(clientID: clientID, clientSecret: clientSecret, isUnified: false)
    }

    static var unifiedOAuthClient: OAuthClient {
        OAuthClient(clientID: unifiedClientID, clientSecret: unifiedClientSecret, isUnified: true)
    }
    // Antigravity 官方 UI 與 agy CLI 走 daily channel；stable host 的 Gemini 池會與官方不符
    //（3p 池兩邊一致，只有 Gemini 池不同），故跟官方用同一個 host。
    static let base = "https://daily-cloudcode-pa.googleapis.com"
    static let aicodeBase = "https://aicode.googleapis.com"
    static let defaultAccountTrack = "consumer"
    // 2026-10-17 起，daily 的 retrieveUserQuotaSummary 依 User-Agent 的 subclient 過濾群組；
    // 2026-12 起，CCPA 路由至 AICode 的帳號還必須附帶 `X-Aicode-Account-Track`（如 `consumer`），
    // 否則 `retrieveUserQuotaSummary` 只會回傳無時間窗的 `All Models` 佔位清單（remainingFraction 全為 1）。
    static let userAgent = "antigravity/cli/1.6.1 (aidev_client; os_type=darwin; arch=arm64; auth_method=consumer)"
    static let keychainService = "gemini"
    static let keychainAccount = "antigravity"
    static let unifiedKeychainAccount = "antigravity-unified"
    static let unifiedSessionMarkerName = "antigravity-unified-session"
    static let aiswKeyringService = "aisw"
    /// 舊版曾把 token 放 Keychain（每次 refresh 易彈密碼）；改存 Application Support 檔案。
    static let cacheKeychainService = "com.mike.usagemeter.gemini"
    static let cacheKeychainAccount = "antigravity"
    private static let credsFileName = "gemini-creds.json"

    struct Creds {
        var accessToken: String
        var refreshToken: String?
        var expiry: Date?
        var email: String? = nil
        var authMethod: String? = nil
        var isUnified: Bool? = nil
    }

    struct AntigravityPayload {
        var creds: Creds
        var email: String?
    }

    private struct CachedCreds: Codable {
        var accessToken: String
        var refreshToken: String?
        var expiry: String?
        var email: String? = nil
        var authMethod: String? = nil
        var isUnified: Bool? = nil
    }

    private struct AiswProfileConfig {
        var name: String
        var authMethod: String?
        var credentialBackend: String?
        var label: String?
        var addedAt: Date?
    }

    private struct AiswConfig {
        var activeProfile: String?
        var profiles: [String: AiswProfileConfig]
    }

    enum AiswSwitchError: LocalizedError {
        case invalidProfileName(String)
        case binaryNotFound
        case timeout(String)
        case launchFailed(String)
        case commandFailed(profile: String, status: Int32, detail: String)

        var errorDescription: String? {
            switch self {
            case .invalidProfileName(let name):
                return "無效的 aisw profile 名稱：\(name)"
            case .binaryNotFound:
                return "找不到 aisw 執行檔"
            case .timeout(let name):
                return "切換 \(name) 逾時（10 秒）"
            case .launchFailed(let msg):
                return "無法啟動 aisw：\(msg)"
            case .commandFailed(let profile, let status, let detail):
                if detail.isEmpty { return "切換 \(profile) 失敗（exit \(status)）" }
                return "切換 \(profile) 失敗：\(detail)"
            }
        }
    }

    private struct KeychainCacheEntry {
        var mdat: Date
        var data: Data
    }

    private static var cachedCreds: Creds?     // 單帳號 Keychain 路徑的記憶體快取
    private static let memLock = NSLock()
    /// 各帳號的 access token 快取。鍵是 accountKey。不寫回 aisw / jetski / Keychain。
    private static var accountCreds: [String: Creds] = [:]
    private static var projectIDs: [String: String] = [:]
    private static let liveProjectKey = "__live__"
    /// Session 內 Keychain 拒絕存取守衛與 mdat 內容快取，避免使用者點「允許（單次）」或拒絕後每輪重整反覆彈窗。
    private static var liveKeychainDeniedAccounts = Set<String>()
    private static var liveKeychainSessionCanceled = false
    private static var liveKeychainCache: [String: KeychainCacheEntry] = [:]
    private static var aiswKeyringDeniedAccounts = Set<String>()
    private static var aiswKeyringSessionCanceled = false
    private static var aiswKeyringCache: [String: KeychainCacheEntry] = [:]

    static func aiswKeyringAccount(for profileName: String) -> String {
        "profile:agy:\(profileName)"
    }

    static func resolveAiswHome(
        homeDirectory: String = NSHomeDirectory(),
        aiswHomeOverride: String? = nil
    ) -> URL {
        if let override = aiswHomeOverride?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        if homeDirectory == NSHomeDirectory(),
           let env = ProcessInfo.processInfo.environment["AISW_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath, isDirectory: true)
        }
        return URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent(".aisw", isDirectory: true)
    }

    /// 依設定組出給 Antigravity / aisw 使用的環境變數。
    /// 啟用 `isolateCliSlot` 時會強制設 `AGY_UNIFIED_LOGIN=0`，使 `aisw` 與即時槽位偵測僅作用於舊槽位 `gemini/antigravity`，不碰桌面版的 `antigravity-unified`。
    static func effectiveEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment,
        isolateCliSlot: Bool = false
    ) -> [String: String] {
        guard isolateCliSlot else { return base }
        var env = base
        env["AGY_UNIFIED_LOGIN"] = "0"
        return env
    }

    /// 依據 `~/.gemini/antigravity-unified-session` 一般檔案標記與 `AGY_UNIFIED_LOGIN` 判斷 `agy` 目前選用的 OAuth session。
    /// 為避免跨帳號誤讀／污染，統一與舊版 session 嚴格擇一，絕不把未選用槽位當作 fallback。
    static func isUnifiedSessionActive(
        homeDirectory: String = NSHomeDirectory(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> Bool {
        let markerPath = URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent(unifiedSessionMarkerName)
            .path
        guard (try? fileManager.attributesOfItem(atPath: markerPath)[.type] as? FileAttributeType) == .typeRegular else {
            return false
        }
        let rawFlag = environment["AGY_UNIFIED_LOGIN"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        switch rawFlag {
        case "", "true", "1", "on":
            return true
        default:
            return false
        }
    }

    static func activeLiveKeychainAccount(
        homeDirectory: String = NSHomeDirectory(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> String {
        isUnifiedSessionActive(
            homeDirectory: homeDirectory,
            environment: environment,
            fileManager: fileManager
        ) ? unifiedKeychainAccount : keychainAccount
    }

    static func activeStandaloneTokenFileURLs(
        homeDirectory: String = NSHomeDirectory(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> [URL] {
        let unified = isUnifiedSessionActive(
            homeDirectory: homeDirectory,
            environment: environment,
            fileManager: fileManager
        )
        let geminiDir = URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent(".gemini", isDirectory: true)
        let agyCliDir = geminiDir.appendingPathComponent("antigravity-cli", isDirectory: true)
        if unified {
            return [
                agyCliDir.appendingPathComponent("antigravity-oauth-token-unified"),
                geminiDir.appendingPathComponent("jetski-standalone-oauth-token-unified"),
            ]
        }
        return [
            agyCliDir.appendingPathComponent("antigravity-oauth-token"),
            geminiDir.appendingPathComponent("jetski-standalone-oauth-token"),
        ]
    }

    private static func liveKeychainAccount(fromSecretPath secretPath: String) -> String? {
        let prefix = "keychain://\(keychainService)/"
        guard secretPath.hasPrefix(prefix) else { return nil }
        let acct = String(secretPath.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        return acct.isEmpty ? nil : acct
    }

    private static func isKeychainDenial(_ status: OSStatus) -> Bool {
        status == errSecUserCanceled
            || status == errSecAuthFailed
            || status == errSecInteractionNotAllowed
            || status == errSecNoAccessForItem
    }

    private static func readLiveKeychainData(account: String? = nil) -> (data: Data?, status: OSStatus, account: String) {
        let resolvedAccount = account ?? activeLiveKeychainAccount()
        let (mdat, attrStatus) = Keychain.genericPasswordModificationDate(service: keychainService, account: resolvedAccount)
        if attrStatus == errSecItemNotFound {
            memLock.lock()
            liveKeychainCache[resolvedAccount] = nil
            memLock.unlock()
            return (nil, errSecItemNotFound, resolvedAccount)
        }

        memLock.lock()
        if let mdat, let cached = liveKeychainCache[resolvedAccount], cached.mdat == mdat {
            let data = cached.data
            memLock.unlock()
            return (data, errSecSuccess, resolvedAccount)
        }
        let denied = liveKeychainSessionCanceled || liveKeychainDeniedAccounts.contains(resolvedAccount)
        memLock.unlock()
        if denied { return (nil, errSecAuthFailed, resolvedAccount) }

        let (data, status) = Keychain.genericPasswordWithStatus(service: keychainService, account: resolvedAccount)
        if status == errSecSuccess, let data {
            if let mdat {
                memLock.lock()
                liveKeychainCache[resolvedAccount] = KeychainCacheEntry(mdat: mdat, data: data)
                memLock.unlock()
            }
        } else if isKeychainDenial(status) {
            memLock.lock()
            liveKeychainDeniedAccounts.insert(resolvedAccount)
            if status == errSecUserCanceled || status == errSecInteractionNotAllowed {
                liveKeychainSessionCanceled = true
            }
            memLock.unlock()
        }
        return (data, status, resolvedAccount)
    }

    private static func readAiswKeyringData(profileName: String) -> (Data?, OSStatus) {
        let account = aiswKeyringAccount(for: profileName)
        let (mdat, attrStatus) = Keychain.genericPasswordModificationDate(service: aiswKeyringService, account: account)
        if attrStatus == errSecItemNotFound {
            memLock.lock()
            aiswKeyringCache[account] = nil
            memLock.unlock()
            return (nil, errSecItemNotFound)
        }

        memLock.lock()
        if let mdat, let cached = aiswKeyringCache[account], cached.mdat == mdat {
            let data = cached.data
            memLock.unlock()
            return (data, errSecSuccess)
        }
        let blocked = aiswKeyringSessionCanceled || aiswKeyringDeniedAccounts.contains(account)
        memLock.unlock()
        if blocked { return (nil, errSecAuthFailed) }

        let (data, status) = Keychain.genericPasswordWithStatus(service: aiswKeyringService, account: account)
        if status == errSecSuccess, let data {
            if let mdat {
                memLock.lock()
                aiswKeyringCache[account] = KeychainCacheEntry(mdat: mdat, data: data)
                memLock.unlock()
            }
        } else if isKeychainDenial(status) {
            memLock.lock()
            aiswKeyringDeniedAccounts.insert(account)
            if status == errSecUserCanceled || status == errSecInteractionNotAllowed {
                aiswKeyringSessionCanceled = true
            }
            memLock.unlock()
        }
        return (data, status)
    }

    static func resetLiveKeychainDenialGuard() {
        memLock.lock()
        liveKeychainDeniedAccounts.removeAll()
        liveKeychainSessionCanceled = false
        liveKeychainCache.removeAll()
        memLock.unlock()
    }

    static func secretPathImpliesUnified(_ secretPath: String) -> Bool {
        if secretPath == "keychain://\(keychainService)/\(unifiedKeychainAccount)" {
            return true
        }
        return (secretPath as NSString).lastPathComponent.hasSuffix("-unified")
    }

    /// 讀 Antigravity 的 keychain（依 unified/legacy session 自動選取槽位，附 session 拒絕守衛）。診斷或無快取時用；一般流程請走 loadCreds()。
    static func loadCredsFromKeychain(account: String? = nil) throws -> Creds {
        let (data, _, resolvedAccount) = readLiveKeychainData(account: account)
        guard let data else {
            throw ProviderError.noCredentials("Keychain『\(keychainService)/\(resolvedAccount)』(需允許存取)")
        }
        var creds = try decodeAntigravityCreds(data)
        if creds.isUnified == nil && resolvedAccount == unifiedKeychainAccount {
            creds.isUnified = true
        }
        return creds
    }

    /// 僅讀本機檔案快取（不碰 Keychain），供 `--diagnose` 使用。
    static func cachedLiveSummary(baseDirectory: URL? = nil, fileManager: FileManager = .default) -> (email: String?, hasRefresh: Bool, expiry: Date?)? {
        guard let data = AppSupportCache.readData(credsFileName, baseDirectory: baseDirectory, fileManager: fileManager, readOnly: true),
              let creds = decodeCachedCreds(data) else {
            return nil
        }
        let hasRefresh = creds.refreshToken?.isEmpty == false
        return (creds.email, hasRefresh, creds.expiry)
    }

    private static func loadCreds(isolateCliSlot: Bool = false) throws -> Creds {
        if let creds = loadCredsFromCache() { return creds }
        let env = effectiveEnvironment(isolateCliSlot: isolateCliSlot)
        let creds = try loadCredsFromKeychain(account: activeLiveKeychainAccount(environment: env))
        saveCredsToCache(creds)
        return creds
    }

    private static func loadCredsFromCache() -> Creds? {
        // 1) 檔案快取（不碰 Keychain）
        if let data = AppSupportCache.readData(credsFileName) {
            if let creds = decodeCachedCreds(data) { return creds }
            AppSupportCache.remove(credsFileName)
        }
        // 2) 遷移舊 Keychain 快取 → 檔案後刪除 keychain 項
        if let data = Keychain.genericPassword(service: cacheKeychainService, account: cacheKeychainAccount) {
            if let creds = decodeCachedCreds(data) {
                saveCredsToCache(creds)
                Keychain.deleteGenericPassword(service: cacheKeychainService, account: cacheKeychainAccount)
                return creds
            }
            Keychain.deleteGenericPassword(service: cacheKeychainService, account: cacheKeychainAccount)
        }
        return nil
    }

    private static func decodeCachedCreds(_ data: Data) -> Creds? {
        guard let cached = try? JSONDecoder().decode(CachedCreds.self, from: data),
              !cached.accessToken.isEmpty else { return nil }
        let trimmedEmail = cached.email?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAuthMethod = cached.authMethod?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Creds(accessToken: cached.accessToken,
                     refreshToken: cached.refreshToken,
                     expiry: Date.fromISO(cached.expiry),
                     email: (trimmedEmail?.isEmpty == false) ? trimmedEmail : nil,
                     authMethod: (trimmedAuthMethod?.isEmpty == false) ? trimmedAuthMethod : nil,
                     isUnified: cached.isUnified)
    }

    private static func saveCredsToCache(_ creds: Creds) {
        let cached = CachedCreds(accessToken: creds.accessToken,
                                 refreshToken: creds.refreshToken,
                                 expiry: creds.expiry.map { Date.toISOString($0) },
                                 email: creds.email,
                                 authMethod: creds.authMethod,
                                 isUnified: creds.isUnified)
        guard let data = try? JSONEncoder().encode(cached) else { return }
        AppSupportCache.writeData(data, name: credsFileName)
        // 清掉舊 keychain 快取，避免之後再被讀到而彈窗
        Keychain.deleteGenericPassword(service: cacheKeychainService, account: cacheKeychainAccount)
    }

    private static func invalidateCredsCache() {
        setLiveMemoryCreds(nil)
        AppSupportCache.remove(credsFileName)
        Keychain.deleteGenericPassword(service: cacheKeychainService, account: cacheKeychainAccount)
    }

    private static func decodeHex(_ s: String) -> Data? {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let bytes = Array(trimmed.utf8)
        guard !bytes.isEmpty, bytes.count % 2 == 0 else { return nil }
        var out = Data(capacity: bytes.count / 2)
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48           // 0-9
            case 65...70: return c - 65 + 10      // A-F
            case 97...102: return c - 97 + 10     // a-f
            default: return nil
            }
        }
        var i = 0
        while i < bytes.count {
            guard let hi = nibble(bytes[i]), let lo = nibble(bytes[i + 1]) else { return nil }
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }

    private static func extractAntigravityJSONData(_ data: Data) throws -> Data {
        guard let rawStr = String(data: data, encoding: .utf8) else {
            throw ProviderError.parse("Antigravity 憑證不是 UTF-8")
        }
        let trimmed = rawStr.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") {
            return Data(trimmed.utf8)
        }
        let b64Prefix = "go-keyring-base64:"
        if trimmed.hasPrefix(b64Prefix) {
            let body = String(trimmed.dropFirst(b64Prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let decoded = Data(base64Encoded: body, options: [.ignoreUnknownCharacters]), !decoded.isEmpty else {
                throw ProviderError.parse("Antigravity 憑證格式非預期")
            }
            return decoded
        }
        let encPrefix = "go-keyring-encoded:"
        if trimmed.hasPrefix(encPrefix) {
            let body = String(trimmed.dropFirst(encPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let decoded = decodeHex(body), !decoded.isEmpty else {
                throw ProviderError.parse("Antigravity 憑證格式非預期")
            }
            if let inner = String(data: decoded, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               inner.hasPrefix(b64Prefix) {
                let innerBody = String(inner.dropFirst(b64Prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if let innerDecoded = Data(base64Encoded: innerBody, options: [.ignoreUnknownCharacters]), !innerDecoded.isEmpty {
                    return innerDecoded
                }
            }
            return decoded
        }
        // 舊相容：無前綴純 base64
        if let decoded = Data(base64Encoded: trimmed, options: [.ignoreUnknownCharacters]), !decoded.isEmpty {
            return decoded
        }
        throw ProviderError.parse("Antigravity 憑證格式非預期")
    }

    private static func decodeAntigravityCreds(_ data: Data) throws -> Creds {
        try decodeAntigravityPayload(data).creds
    }

    private static func parseJSONBool(_ raw: Any?) -> Bool? {
        if let num = raw as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() {
            return num.boolValue
        }
        if let s = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            switch s {
            case "true": return true
            case "false": return false
            default: return nil
            }
        }
        return nil
    }

    static func decodeAntigravityPayload(_ data: Data) throws -> AntigravityPayload {
        let jsonData = try extractAntigravityJSONData(data)
        guard let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let tok = obj["token"] as? [String: Any] else {
            throw ProviderError.parse("Antigravity 憑證格式非預期")
        }
        let access = (tok["access_token"] as? String) ?? ""
        let refresh = tok["refresh_token"] as? String
        guard !access.isEmpty || (refresh?.isEmpty == false) else {
            throw ProviderError.parse("Antigravity 憑證格式非預期")
        }
        let rawEmail = (obj["id_token_email"] as? String) ?? (obj["email"] as? String)
        let email = rawEmail?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedEmail = (email?.isEmpty == false) ? email : nil
        let rawAuthMethod = (obj["auth_method"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedAuthMethod = (rawAuthMethod?.isEmpty == false) ? rawAuthMethod : nil
        let isUnified = parseJSONBool(obj["unified"])
        return AntigravityPayload(
            creds: Creds(accessToken: access,
                         refreshToken: refresh,
                         expiry: Date.fromISO(tok["expiry"] as? String),
                         email: normalizedEmail,
                         authMethod: normalizedAuthMethod,
                         isUnified: isUnified),
            email: normalizedEmail
        )
    }

    // MARK: - aisw & multi-source discovery

    /// 掃描本機 Antigravity 帳號並集（aisw file / aisw system_keyring / jetski standalone / live Keychain），
    /// 依小寫 email 去重，並比對 aisw 作用中帳號與 live Keychain 是否一致。
    static func discover(
        homeDirectory: String = NSHomeDirectory(),
        aiswHomeOverride: String? = nil,
        includeLiveKeychain: Bool = false,
        includeSystemKeyring: Bool = false,
        livePayloadOverride: (email: String?, expiry: Date?, hasRefresh: Bool)? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> GeminiDiscovery {
        let aiswHome = resolveAiswHome(homeDirectory: homeDirectory, aiswHomeOverride: aiswHomeOverride)
        let profilesRoot = aiswHome
            .appendingPathComponent("profiles", isDirectory: true)
            .appendingPathComponent("antigravity", isDirectory: true)

        let config = readAiswConfig(aiswHome: aiswHome, fileManager: fileManager)
        let activeName = config.activeProfile

        var groups: [String: [GeminiAccount]] = [:]
        var skipped: [GeminiSkippedProfile] = []
        var hasKeyringProfiles = false
        var handledAiswNames = Set<String>()

        func addCandidate(_ account: GeminiAccount) {
            groups[account.accountKey, default: []].append(account)
        }

        // (a1) & (b) 依 config.json 處理已註冊的 antigravity profiles
        for name in config.profiles.keys.sorted() {
            guard let cfg = config.profiles[name] else { continue }
            handledAiswNames.insert(name)
            let displayLabel = cfg.label ?? name
            let authMethod = cfg.authMethod?.lowercased()
            if authMethod == "api_key" {
                skipped.append(GeminiSkippedProfile(profileName: name, reason: .apiKey))
                continue
            }

            let backend = cfg.credentialBackend?.lowercased() ?? "file"
            if backend == "system_keyring" || backend == "macos_keychain" {
                hasKeyringProfiles = true
                guard includeSystemKeyring else {
                    skipped.append(GeminiSkippedProfile(profileName: name, reason: .systemKeyringDisabled))
                    continue
                }
                let (data, _) = readAiswKeyringData(profileName: name)
                if let data,
                   let payload = try? decodeAntigravityPayload(data) {
                    let hasRefresh = payload.creds.refreshToken?.isEmpty == false
                    if hasRefresh || !payload.creds.accessToken.isEmpty {
                        let email = payload.email
                        let key = email?.lowercased() ?? name
                        if !key.isEmpty {
                            addCandidate(GeminiAccount(
                                accountKey: key,
                                email: email,
                                profileName: name,
                                displayLabel: displayLabel,
                                aiswProfileName: name,
                                source: .aiswKeyring,
                                secretPath: "keychain://\(aiswKeyringService)/\(aiswKeyringAccount(for: name))",
                                isActive: name == activeName,
                                isLiveActive: false,
                                secretModified: cfg.addedAt ?? .distantPast
                            ))
                        }
                    }
                }
                continue
            }

            let profileDir = profilesRoot.appendingPathComponent(name, isDirectory: true)
            if let account = readAiswFileAccount(
                profileDir: profileDir,
                displayLabel: displayLabel,
                activeName: activeName,
                fileManager: fileManager
            ) {
                addCandidate(account)
            }
        }

        // (a2) 目錄掃描：補收尚未寫入 config.json 的 file profile
        let items = (try? fileManager.contentsOfDirectory(
            at: profilesRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        for url in items {
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let name = url.lastPathComponent
            guard !handledAiswNames.contains(name) else { continue }
            if let account = readAiswFileAccount(
                profileDir: url,
                displayLabel: name,
                activeName: activeName,
                fileManager: fileManager
            ) {
                addCandidate(account)
            }
        }

        // (c) 依當前生效的 unified / legacy session 掃描對應的 standalone / CLI fallback OAuth token（純讀檔，不讀未選用槽位）
        for standaloneURL in activeStandaloneTokenFileURLs(
            homeDirectory: homeDirectory,
            environment: environment,
            fileManager: fileManager
        ) {
            guard (try? fileManager.attributesOfItem(atPath: standaloneURL.path)[.type] as? FileAttributeType) == .typeRegular,
                  let standaloneData = fileManager.contents(atPath: standaloneURL.path),
                  let payload = try? decodeAntigravityPayload(standaloneData) else {
                continue
            }
            let hasRefresh = payload.creds.refreshToken?.isEmpty == false
            if hasRefresh || !payload.creds.accessToken.isEmpty {
                let email = payload.email
                let key = email?.lowercased() ?? "standalone"
                let modified = (try? fileManager.attributesOfItem(atPath: standaloneURL.path)[.modificationDate] as? Date) ?? .distantPast
                addCandidate(GeminiAccount(
                    accountKey: key,
                    email: email,
                    profileName: "standalone",
                    displayLabel: "standalone",
                    aiswProfileName: nil,
                    source: .jetskiStandalone,
                    secretPath: standaloneURL.path,
                    isActive: false,
                    isLiveActive: false,
                    secretModified: modified
                ))
            }
        }

        // (d) Live Keychain `gemini/antigravity` 或 `gemini/antigravity-unified`（或測試注入 livePayloadOverride）
        let activeLiveAccount = activeLiveKeychainAccount(
            homeDirectory: homeDirectory,
            environment: environment,
            fileManager: fileManager
        )
        var liveEmail: String? = nil
        var hasLiveCandidate = false
        if let override = livePayloadOverride {
            let trimmed = override.email?.trimmingCharacters(in: .whitespacesAndNewlines)
            liveEmail = (trimmed?.isEmpty == false) ? trimmed : nil
            hasLiveCandidate = true
        } else if includeLiveKeychain {
            let (data, _, _) = readLiveKeychainData(account: activeLiveAccount)
            if let data, let payload = try? decodeAntigravityPayload(data) {
                let hasRefresh = payload.creds.refreshToken?.isEmpty == false
                if hasRefresh || !payload.creds.accessToken.isEmpty {
                    liveEmail = payload.email
                    hasLiveCandidate = true
                }
            }
        }

        if hasLiveCandidate {
            let key = liveEmail?.lowercased() ?? liveProjectKey
            addCandidate(GeminiAccount(
                accountKey: key,
                email: liveEmail,
                profileName: "live",
                displayLabel: "live",
                aiswProfileName: nil,
                source: .liveKeychain,
                secretPath: "keychain://\(keychainService)/\(activeLiveAccount)",
                isActive: false,
                isLiveActive: true,
                secretModified: .distantPast
            ))
        }

        // 去重與挑選 canonical
        var accounts: [GeminiAccount] = []
        for (_, group) in groups {
            let canonical = pickCanonical(group)
            accounts.append(canonical)
            for extra in group {
                let isSameEntry = (extra.source == canonical.source
                    && extra.profileName == canonical.profileName
                    && extra.secretPath == canonical.secretPath)
                if isSameEntry { continue }
                if (extra.source == .aiswFile || extra.source == .aiswKeyring),
                   extra.profileName != canonical.profileName {
                    skipped.append(GeminiSkippedProfile(
                        profileName: extra.profileName,
                        reason: .duplicate(of: canonical.profileName)
                    ))
                }
            }
        }

        // 標記 isLiveActive
        if let liveLower = liveEmail?.lowercased(), !liveLower.isEmpty {
            for i in accounts.indices {
                if accounts[i].email?.lowercased() == liveLower || accounts[i].source == .liveKeychain {
                    accounts[i].isLiveActive = true
                }
            }
        }

        let activeAccount = accounts.first(where: \.isActive)
        let activeIsDisabledKeyring = activeName.map { name in
            skipped.contains { $0.profileName == name && $0.reason == .systemKeyringDisabled }
        } ?? false
        let liveMismatch: Bool
        if let activeName, !activeName.isEmpty,
           let liveLower = liveEmail?.lowercased(), !liveLower.isEmpty,
           !activeIsDisabledKeyring {
            liveMismatch = activeAccount?.email?.lowercased() != liveLower
        } else {
            liveMismatch = false
        }

        accounts.sort { a, b in
            if a.isActive != b.isActive { return a.isActive }
            if a.isLiveActive != b.isLiveActive { return a.isLiveActive }
            let cmp = a.displayLabel.localizedStandardCompare(b.displayLabel)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return a.profileName.localizedStandardCompare(b.profileName) == .orderedAscending
        }
        skipped.sort { $0.profileName.localizedStandardCompare($1.profileName) == .orderedAscending }

        return GeminiDiscovery(
            accounts: accounts,
            skipped: skipped,
            aiswActiveProfile: activeName,
            liveEmail: liveEmail,
            liveMismatch: liveMismatch,
            hasKeyringProfiles: hasKeyringProfiles
        )
    }

    static func discoverForApp(includeSystemKeyring: Bool, isolateCliSlot: Bool = false) -> GeminiDiscovery {
        discover(
            aiswHomeOverride: ProcessInfo.processInfo.environment["AISW_HOME"],
            includeLiveKeychain: includeSystemKeyring,
            includeSystemKeyring: includeSystemKeyring,
            environment: effectiveEnvironment(isolateCliSlot: isolateCliSlot)
        )
    }

    static func discoverAccounts(
        homeDirectory: String = NSHomeDirectory(),
        aiswHomeOverride: String? = nil,
        includeLiveKeychain: Bool = false,
        includeSystemKeyring: Bool = false,
        fileManager: FileManager = .default
    ) -> [GeminiAccount] {
        discover(
            homeDirectory: homeDirectory,
            aiswHomeOverride: aiswHomeOverride,
            includeLiveKeychain: includeLiveKeychain,
            includeSystemKeyring: includeSystemKeyring,
            fileManager: fileManager
        ).accounts
    }

    static func placeholder(_ account: GeminiAccount) -> ProviderUsage {
        ProviderUsage(
            provider: .gemini,
            accountKey: account.accountKey,
            accountLabel: account.displayLabel,
            accountEmail: account.email,
            buckets: [],
            plan: "Antigravity",
            planAccessory: nil,
            error: nil,
            updatedAt: nil,
            aiswProfileName: account.aiswProfileName,
            isActiveAccount: account.isActive,
            isLiveAccount: account.isLiveActive,
            geminiSource: account.source
        )
    }

    static func failed(account: GeminiAccount, message: String) -> ProviderUsage {
        var usage = placeholder(account)
        usage.error = message
        usage.updatedAt = Date()
        return usage
    }

    /// 診斷用：只回 email / 是否有 refresh / access 到期，不回 token。
    static func credentialSummary(_ account: GeminiAccount, fileManager: FileManager = .default) -> (email: String?, hasRefresh: Bool, expiry: Date?)? {
        switch account.source {
        case .aiswFile, .jetskiStandalone:
            guard let data = fileManager.contents(atPath: account.secretPath),
                  let payload = try? decodeAntigravityPayload(data) else { return nil }
            let hasRefresh = payload.creds.refreshToken?.isEmpty == false
            return (payload.email ?? account.email, hasRefresh, payload.creds.expiry)
        case .aiswKeyring:
            let name = account.aiswProfileName ?? account.profileName
            let (data, _) = readAiswKeyringData(profileName: name)
            guard let data, let payload = try? decodeAntigravityPayload(data) else { return nil }
            let hasRefresh = payload.creds.refreshToken?.isEmpty == false
            return (payload.email ?? account.email, hasRefresh, payload.creds.expiry)
        case .liveKeychain:
            if let cached = cachedLiveSummary(fileManager: fileManager),
               account.email == nil || cached.email?.lowercased() == account.email?.lowercased() {
                return (cached.email ?? account.email, cached.hasRefresh, cached.expiry)
            }
            let targetAccount = liveKeychainAccount(fromSecretPath: account.secretPath)
            let (data, _, _) = readLiveKeychainData(account: targetAccount)
            guard let data, let payload = try? decodeAntigravityPayload(data) else { return nil }
            let hasRefresh = payload.creds.refreshToken?.isEmpty == false
            return (payload.email ?? account.email, hasRefresh, payload.creds.expiry)
        }
    }

    private static func readAiswConfig(aiswHome: URL, fileManager: FileManager) -> AiswConfig {
        let path = aiswHome.appendingPathComponent("config.json").path
        guard let data = fileManager.contents(atPath: path),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return AiswConfig(activeProfile: nil, profiles: [:])
        }

        let activeRaw = (obj["active"] as? [String: Any])?["antigravity"] as? String
        let activeTrimmed = activeRaw?.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeProfile = (activeTrimmed?.isEmpty == false) ? activeTrimmed : nil

        var profiles: [String: AiswProfileConfig] = [:]
        if let allProfiles = obj["profiles"] as? [String: Any],
           let agyProfiles = allProfiles["antigravity"] as? [String: Any] {
            for (name, raw) in agyProfiles {
                guard !name.isEmpty else { continue }
                let dict = raw as? [String: Any] ?? [:]
                let authMethod = (dict["auth_method"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let backend = (dict["credential_backend"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let rawLabel = (dict["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let label = (rawLabel?.isEmpty == false) ? rawLabel : nil
                let addedAt = Date.fromISO(dict["added_at"] as? String)
                profiles[name] = AiswProfileConfig(
                    name: name,
                    authMethod: authMethod,
                    credentialBackend: backend,
                    label: label,
                    addedAt: addedAt
                )
            }
        }
        return AiswConfig(activeProfile: activeProfile, profiles: profiles)
    }

    private static func readAiswFileAccount(
        profileDir: URL,
        displayLabel: String,
        activeName: String?,
        fileManager: FileManager
    ) -> GeminiAccount? {
        let secret = profileDir.appendingPathComponent("keyring-secret.json")
        guard let data = fileManager.contents(atPath: secret.path),
              let payload = try? decodeAntigravityPayload(data) else { return nil }
        let hasRefresh = payload.creds.refreshToken?.isEmpty == false
        guard hasRefresh || !payload.creds.accessToken.isEmpty else { return nil }
        let name = profileDir.lastPathComponent
        let email = payload.email
        let key = email?.lowercased() ?? name
        guard !key.isEmpty else { return nil }
        let modified = (try? fileManager.attributesOfItem(atPath: secret.path)[.modificationDate] as? Date) ?? .distantPast
        return GeminiAccount(
            accountKey: key,
            email: email,
            profileName: name,
            displayLabel: displayLabel.isEmpty ? name : displayLabel,
            aiswProfileName: name,
            source: .aiswFile,
            secretPath: secret.path,
            isActive: name == activeName,
            isLiveActive: false,
            secretModified: modified
        )
    }

    private static func canonicalRank(_ account: GeminiAccount) -> Int {
        switch account.source {
        case .aiswFile, .aiswKeyring:
            return account.isActive ? 0 : 1
        case .liveKeychain:
            return 2
        case .jetskiStandalone:
            return 3
        }
    }

    private static func pickCanonical(_ group: [GeminiAccount]) -> GeminiAccount {
        let sorted = group.sorted { a, b in
            let ra = canonicalRank(a)
            let rb = canonicalRank(b)
            if ra != rb { return ra < rb }
            if a.secretModified != b.secretModified { return a.secretModified > b.secretModified }
            if a.source != b.source {
                if a.source == .aiswFile { return true }
                if b.source == .aiswFile { return false }
            }
            return a.profileName.localizedStandardCompare(b.profileName) == .orderedAscending
        }
        return sorted[0]
    }

    // MARK: - aisw CLI switching (Item C)

    static func aiswBinaryPath(
        homeDirectory: String = NSHomeDirectory(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> String? {
        var candidates: [String] = [
            (homeDirectory as NSString).appendingPathComponent(".local/bin/aisw"),
            "/opt/homebrew/bin/aisw",
            "/usr/local/bin/aisw",
        ]
        if let pathEnv = environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let d = String(dir).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !d.isEmpty else { continue }
                candidates.append((d as NSString).appendingPathComponent("aisw"))
            }
        }
        var seen = Set<String>()
        for candidate in candidates {
            guard seen.insert(candidate).inserted else { continue }
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: candidate, isDirectory: &isDir),
               !isDir.boolValue,
               fileManager.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    static func isAiswInstalled() -> Bool {
        aiswBinaryPath() != nil
    }

    static func isValidAiswProfileName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 64, !name.hasPrefix("-") else { return false }
        return name.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57)      // 0-9
            || (scalar.value >= 65 && scalar.value <= 90)   // A-Z
            || (scalar.value >= 97 && scalar.value <= 122)  // a-z
            || scalar.value == 95                           // _
            || scalar.value == 45                           // -
        }
    }

    static func switchAiswProfile(
        _ profileName: String,
        aiswHomeOverride: String? = nil,
        isolateCliSlot: Bool = false
    ) async throws {
        try await runAiswSwitch(
            profileName: profileName,
            aiswHomeOverride: aiswHomeOverride,
            isolateCliSlot: isolateCliSlot,
            binaryPath: nil,
            timeoutSeconds: 10
        )
    }

    static func runAiswSwitch(
        profileName: String,
        aiswHomeOverride: String? = nil,
        isolateCliSlot: Bool = false,
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        binaryPath: String? = nil,
        timeoutSeconds: TimeInterval = 10
    ) async throws {
        guard isValidAiswProfileName(profileName) else {
            throw AiswSwitchError.invalidProfileName(profileName)
        }
        guard let bin = binaryPath ?? aiswBinaryPath() else {
            throw AiswSwitchError.binaryNotFound
        }

        let (status, timedOut, stdoutData, stderrData) = try await executeProcess(
            executablePath: bin,
            arguments: ["use", "antigravity", profileName, "--non-interactive", "--json"],
            aiswHomeOverride: aiswHomeOverride,
            environment: effectiveEnvironment(base: baseEnvironment, isolateCliSlot: isolateCliSlot),
            timeoutSeconds: timeoutSeconds
        )

        if timedOut {
            throw AiswSwitchError.timeout(profileName)
        }
        guard status == 0 else {
            let detail = extractAiswErrorDetail(stdout: stdoutData, stderr: stderrData)
            throw AiswSwitchError.commandFailed(profile: profileName, status: status, detail: detail)
        }

        // 切換成功後清除 live Keychain 拒絕守衛與舊 live 記憶體快取，讓下一輪重新驗證 live 狀態。
        resetLiveKeychainDenialGuard()
        setLiveMemoryCreds(nil)
    }

    private static func extractAiswErrorDetail(stdout: Data, stderr: Data) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: stdout) as? [String: Any] {
            for key in ["error", "message", "detail"] {
                if let s = obj[key] as? String {
                    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
        }
        if let errStr = String(data: stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !errStr.isEmpty {
            return String(errStr.prefix(240))
        }
        if let outStr = String(data: stdout, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !outStr.isEmpty {
            return String(outStr.prefix(240))
        }
        return ""
    }

    private final class ProcessResultState: @unchecked Sendable {
        let lock = NSLock()
        var timedOut = false
        var resumed = false
        var stdout = Data()
        var stderr = Data()
    }

    private static func executeProcess(
        executablePath: String,
        arguments: [String],
        aiswHomeOverride: String?,
        environment: [String: String],
        timeoutSeconds: TimeInterval
    ) async throws -> (status: Int32, timedOut: Bool, stdout: Data, stderr: Data) {
        try await withCheckedThrowingContinuation { continuation in
            let runnerQueue = DispatchQueue(label: "com.mike.usagemeter.aisw-switch", qos: .userInitiated)
            runnerQueue.async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executablePath)
                process.arguments = arguments
                process.standardInput = FileHandle.nullDevice

                var env = environment
                if let override = aiswHomeOverride?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !override.isEmpty {
                    env["AISW_HOME"] = (override as NSString).expandingTildeInPath
                }
                process.environment = env

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let state = ProcessResultState()
                let ioGroup = DispatchGroup()

                func resumeOnce(_ result: Result<(status: Int32, timedOut: Bool, stdout: Data, stderr: Data), Error>) {
                    state.lock.lock()
                    guard !state.resumed else {
                        state.lock.unlock()
                        return
                    }
                    state.resumed = true
                    state.lock.unlock()
                    continuation.resume(with: result)
                }

                let timeoutWork = DispatchWorkItem {
                    state.lock.lock()
                    state.timedOut = true
                    state.lock.unlock()
                    if process.isRunning {
                        process.terminate()
                        let pid = process.processIdentifier
                        runnerQueue.asyncAfter(deadline: .now() + 0.5) {
                            if process.isRunning && pid > 0 {
                                Darwin.kill(pid, SIGKILL)
                            }
                        }
                    }
                    // 即使子程序的 grandchild 仍握住 stdout/stderr pipe，最晚 +0.6s 後強制結束等候。
                    runnerQueue.asyncAfter(deadline: .now() + 0.6) {
                        resumeOnce(.success((status: -1, timedOut: true, stdout: Data(), stderr: Data())))
                    }
                }

                process.terminationHandler = { proc in
                    timeoutWork.cancel()
                    ioGroup.notify(queue: runnerQueue) {
                        state.lock.lock()
                        let timedOut = state.timedOut
                        let out = state.stdout
                        let err = state.stderr
                        state.lock.unlock()
                        resumeOnce(.success((status: proc.terminationStatus, timedOut: timedOut, stdout: out, stderr: err)))
                    }
                }

                do {
                    try process.run()
                } catch {
                    timeoutWork.cancel()
                    try? stdoutPipe.fileHandleForReading.close()
                    try? stderrPipe.fileHandleForReading.close()
                    resumeOnce(.failure(AiswSwitchError.launchFailed(error.localizedDescription)))
                    return
                }

                ioGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    state.lock.lock()
                    state.stdout = data
                    state.lock.unlock()
                    ioGroup.leave()
                }

                ioGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    state.lock.lock()
                    state.stderr = data
                    state.lock.unlock()
                    ioGroup.leave()
                }

                runnerQueue.asyncAfter(deadline: .now() + max(0.1, timeoutSeconds), execute: timeoutWork)
            }
        }
    }

    // MARK: - Per-account credential cache & refresh

    private static func accountCacheFile(_ accountKey: String) -> String {
        let slug = String(accountKey.lowercased().unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : "_"
        }.prefix(64))
        return "gemini-acct-\(slug).json"
    }

    private static func liveMemoryCreds() -> Creds? {
        memLock.lock(); defer { memLock.unlock() }
        return cachedCreds
    }

    private static func setLiveMemoryCreds(_ creds: Creds?) {
        memLock.lock(); defer { memLock.unlock() }
        cachedCreds = creds
    }

    private static func memoryCreds(_ key: String) -> Creds? {
        memLock.lock(); defer { memLock.unlock() }
        return accountCreds[key]
    }

    private static func storeMemory(_ key: String, _ creds: Creds) {
        memLock.lock(); defer { memLock.unlock() }
        accountCreds[key] = creds
    }

    private static func clearMemory(_ key: String) {
        memLock.lock(); defer { memLock.unlock() }
        accountCreds[key] = nil
        projectIDs[key] = nil
    }

    private static func projectID(for key: String) -> String {
        memLock.lock(); defer { memLock.unlock() }
        return projectIDs[key] ?? ""
    }

    private static func setProjectID(_ id: String, for key: String) {
        guard !id.isEmpty else { return }
        memLock.lock(); defer { memLock.unlock() }
        projectIDs[key] = id
    }

    private static func readAccountCache(_ accountKey: String) -> Creds? {
        guard let data = AppSupportCache.readData(accountCacheFile(accountKey)) else { return nil }
        return decodeCachedCreds(data)
    }

    private static func saveAccountCache(_ creds: Creds, _ accountKey: String, emailFallback: String? = nil) {
        let cached = CachedCreds(accessToken: creds.accessToken,
                                 refreshToken: creds.refreshToken,
                                 expiry: creds.expiry.map { Date.toISOString($0) },
                                 email: creds.email ?? emailFallback,
                                 authMethod: creds.authMethod,
                                 isUnified: creds.isUnified)
        guard let data = try? JSONEncoder().encode(cached) else { return }
        AppSupportCache.writeData(data, name: accountCacheFile(accountKey))
    }

    private static func loadSnapshot(_ account: GeminiAccount) throws -> Creds {
        var creds: Creds
        switch account.source {
        case .aiswFile, .jetskiStandalone:
            guard let data = FileManager.default.contents(atPath: account.secretPath) else {
                throw ProviderError.noCredentials(account.secretPath)
            }
            creds = try decodeAntigravityCreds(data)
        case .aiswKeyring:
            let name = account.aiswProfileName ?? account.profileName
            let (data, _) = readAiswKeyringData(profileName: name)
            guard let data else {
                throw ProviderError.noCredentials("Keychain『\(aiswKeyringService)/\(aiswKeyringAccount(for: name))』(需允許存取)")
            }
            creds = try decodeAntigravityCreds(data)
        case .liveKeychain:
            creds = try loadCredsFromKeychain(account: liveKeychainAccount(fromSecretPath: account.secretPath))
        }
        if creds.isUnified == nil && secretPathImpliesUnified(account.secretPath) {
            creds.isUnified = true
        }
        return creds
    }

    /// 檔案來源（aiswFile / jetskiStandalone）：比對檔案 refresh token 與自家快取，避免錯過外部更新。
    /// Keychain 來源（aiswKeyring / liveKeychain）：優先讀自家 0600 檔案快取，避免每輪重整反覆碰 Keychain。
    private static func loadAccountCreds(_ account: GeminiAccount) throws -> Creds {
        switch account.source {
        case .aiswFile, .jetskiStandalone:
            var snapshot = try loadSnapshot(account)
            if var cached = readAccountCache(account.accountKey),
               cached.refreshToken == snapshot.refreshToken {
                if snapshot.isUnified == nil {
                    snapshot.isUnified = cached.isUnified
                }
                if let cachedExp = cached.expiry, cachedExp > Date().addingTimeInterval(60) {
                    if let snapExp = snapshot.expiry, snapExp > cachedExp {
                        return snapshot
                    }
                    if cached.authMethod == nil {
                        cached.authMethod = snapshot.authMethod
                    }
                    if cached.isUnified == nil {
                        cached.isUnified = snapshot.isUnified
                    }
                    return cached
                }
            }
            return snapshot
        case .aiswKeyring:
            if var cached = readAccountCache(account.accountKey) {
                if cached.isUnified == nil && secretPathImpliesUnified(account.secretPath) {
                    cached.isUnified = true
                }
                let validAccess = cached.expiry.map { $0 > Date().addingTimeInterval(60) } ?? false
                let hasRefresh = cached.refreshToken?.isEmpty == false
                if validAccess || hasRefresh { return cached }
            }
            return try loadSnapshot(account)
        case .liveKeychain:
            if var cached = readAccountCache(account.accountKey) {
                if cached.isUnified == nil && secretPathImpliesUnified(account.secretPath) {
                    cached.isUnified = true
                }
                let validAccess = cached.expiry.map { $0 > Date().addingTimeInterval(60) } ?? false
                let hasRefresh = cached.refreshToken?.isEmpty == false
                if validAccess || hasRefresh { return cached }
            }
            if var cached = loadCredsFromCache(),
               account.email == nil || cached.email?.lowercased() == account.email?.lowercased() {
                if cached.isUnified == nil && secretPathImpliesUnified(account.secretPath) {
                    cached.isUnified = true
                }
                return cached
            }
            return try loadSnapshot(account)
        }
    }

    /// 取得並續期單一帳號的憑證（支援全部 4 種來源）。
    /// 400/401 失敗時重讀原來源；若仍失敗且 `allowLiveKeychainRescue == true` 且 email 與 live Keychain 相符（不限 isActive），再試 live Keychain 救援。
    /// 新 access 只進 UsageMeter 自己的 0600 快取（`gemini-acct-<slug>.json`），絕不寫回 aisw / jetski / Keychain。
    static func ensureAccountCreds(
        _ account: GeminiAccount,
        forceRefresh: Bool = false,
        allowLiveKeychainRescue: Bool = false,
        isolateCliSlot: Bool = false
    ) async throws -> Creds {
        let preLockToken = memoryCreds(account.accountKey)?.accessToken
        let gateKey = "gemini:acct:\(account.accountKey)"
        await KeyedAsyncMutex.shared.lock(key: gateKey)
        defer { KeyedAsyncMutex.shared.unlock(key: gateKey) }

        if let cached = memoryCreds(account.accountKey),
           let exp = cached.expiry, exp > Date().addingTimeInterval(60),
           (!forceRefresh || (preLockToken != nil && cached.accessToken != preLockToken)) {
            return cached
        }
        var creds = try loadAccountCreds(account)
        let needRefresh = forceRefresh || (creds.expiry.map { $0 <= Date().addingTimeInterval(60) } ?? true)
        guard needRefresh else {
            storeMemory(account.accountKey, creds)
            return creds
        }
        guard let rt = creds.refreshToken, !rt.isEmpty else {
            if !forceRefresh, !creds.accessToken.isEmpty,
               let exp = creds.expiry, exp > Date() {
                storeMemory(account.accountKey, creds)
                return creds
            }
            throw ProviderError.noCredentials(account.displayLabel)
        }
        let prefersUnified = creds.isUnified ?? secretPathImpliesUnified(account.secretPath)
        do {
            let outcome = try await refreshToken(rt, prefersUnified: prefersUnified)
            creds.accessToken = outcome.accessToken
            creds.expiry = outcome.expiry
            creds.isUnified = outcome.usedUnifiedClient
            creds.email = creds.email ?? account.email
            storeMemory(account.accountKey, creds)
            saveAccountCache(creds, account.accountKey, emailFallback: account.email)
            return creds
        } catch ProviderError.http(let code) where code == 400 || code == 401 {
            clearMemory(account.accountKey)
            AppSupportCache.remove(accountCacheFile(account.accountKey))
            if account.source == .liveKeychain {
                invalidateCredsCache()
            }

            if let reread = try? loadSnapshot(account) {
                if !forceRefresh, let exp = reread.expiry, exp > Date().addingTimeInterval(60) {
                    storeMemory(account.accountKey, reread)
                    saveAccountCache(reread, account.accountKey, emailFallback: account.email)
                    return reread
                }
                if let rt2 = reread.refreshToken, !rt2.isEmpty, rt2 != rt {
                    let rereadPrefersUnified = reread.isUnified ?? secretPathImpliesUnified(account.secretPath)
                    do {
                        let outcome = try await refreshToken(rt2, prefersUnified: rereadPrefersUnified)
                        var updated = reread
                        updated.accessToken = outcome.accessToken
                        updated.expiry = outcome.expiry
                        updated.isUnified = outcome.usedUnifiedClient
                        updated.email = updated.email ?? account.email
                        storeMemory(account.accountKey, updated)
                        saveAccountCache(updated, account.accountKey, emailFallback: account.email)
                        return updated
                    } catch ProviderError.http(let code) where code == 400 || code == 401 {
                        // 原來源重讀後的 refresh token 也失效，繼續嘗試 live Keychain 救援。
                    }
                }
            }

            if allowLiveKeychainRescue,
               account.source != .liveKeychain,
               let rescued = try? await rescueFromLiveKeychain(matching: account, isolateCliSlot: isolateCliSlot) {
                return rescued
            }
            throw ProviderError.tokenExpired
        }
    }

    /// agy 可能已把某個帳號的新 token 輪替進共用 Keychain（即使目前不是 aisw active profile）。
    /// 只要 email 嚴格相符且未被 session 拒絕存取，就從 live Keychain 救援（只寫自家快取）。
    private static func rescueFromLiveKeychain(matching account: GeminiAccount, isolateCliSlot: Bool = false) async throws -> Creds {
        let env = effectiveEnvironment(isolateCliSlot: isolateCliSlot)
        let targetLiveAccount = activeLiveKeychainAccount(environment: env)
        let (data, _, liveAccount) = readLiveKeychainData(account: targetLiveAccount)
        guard let data else {
            throw ProviderError.noCredentials("Keychain『\(keychainService)/\(liveAccount)』(需允許存取)")
        }
        let payload = try decodeAntigravityPayload(data)
        guard let want = account.email?.lowercased(), !want.isEmpty,
              let got = payload.email?.lowercased(), !got.isEmpty,
              want == got else {
            throw ProviderError.tokenExpired
        }
        var creds = payload.creds
        if creds.isUnified == nil && liveAccount == unifiedKeychainAccount {
            creds.isUnified = true
        }
        if let exp = creds.expiry, exp > Date().addingTimeInterval(60) {
            storeMemory(account.accountKey, creds)
            saveAccountCache(creds, account.accountKey, emailFallback: account.email)
            return creds
        }
        guard let rt = creds.refreshToken, !rt.isEmpty else { throw ProviderError.tokenExpired }
        let outcome = try await refreshToken(rt, prefersUnified: creds.isUnified ?? (liveAccount == unifiedKeychainAccount))
        creds.accessToken = outcome.accessToken
        creds.expiry = outcome.expiry
        creds.isUnified = outcome.usedUnifiedClient
        creds.email = creds.email ?? account.email
        storeMemory(account.accountKey, creds)
        saveAccountCache(creds, account.accountKey, emailFallback: account.email)
        return creds
    }

    static func oauthClientsForRefresh(
        prefersUnified: Bool,
        legacyClient: OAuthClient = legacyOAuthClient,
        unifiedClient: OAuthClient = unifiedOAuthClient
    ) -> [OAuthClient] {
        let primary = prefersUnified ? unifiedClient : legacyClient
        let alternate = prefersUnified ? legacyClient : unifiedClient
        if !primary.isConfigured, alternate.isConfigured {
            return [alternate]
        }
        if alternate.isConfigured, alternate.clientID != primary.clientID {
            return [primary, alternate]
        }
        return [primary]
    }

    static func isUnauthorizedOAuthClientResponse(statusCode: Int, body: Data) -> Bool {
        guard statusCode == 400 || statusCode == 401,
              let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let err = (obj["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return false
        }
        return err == "unauthorized_client"
    }

    /// 用 refresh token 換新 access token（支援舊版與 Unified OAuth client，遇 `unauthorized_client` 自動切換一次，不碰 keychain）。
    static func refreshToken(
        _ refreshToken: String,
        prefersUnified: Bool,
        legacyClient: OAuthClient = legacyOAuthClient,
        unifiedClient: OAuthClient = unifiedOAuthClient,
        postForm: (_ urlString: String, _ form: [String: String]) async throws -> (Int, Data) = Net.postForm
    ) async throws -> OAuthRefreshOutcome {
        let candidates = oauthClientsForRefresh(
            prefersUnified: prefersUnified,
            legacyClient: legacyClient,
            unifiedClient: unifiedClient
        )
        var lastStatus = 401
        for (index, client) in candidates.enumerated() {
            let (code, body) = try await postForm("https://oauth2.googleapis.com/token", [
                "grant_type": "refresh_token",
                "refresh_token": refreshToken,
                "client_id": client.clientID,
                "client_secret": client.clientSecret,
            ])
            if code == 200,
               let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let at = obj["access_token"] as? String,
               !at.isEmpty {
                let expiresIn = number(obj["expires_in"]) ?? 3000
                return OAuthRefreshOutcome(
                    accessToken: at,
                    expiry: Date().addingTimeInterval(expiresIn - 60),
                    usedUnifiedClient: client.isUnified
                )
            }
            lastStatus = code
            let hasFallback = index + 1 < candidates.count
            if hasFallback && isUnauthorizedOAuthClientResponse(statusCode: code, body: body) {
                continue
            }
            throw ProviderError.http(code)
        }
        throw ProviderError.http(lastStatus)
    }

    /// 相容包裝：回傳 `(accessToken, expiry)`。
    static func refresh(_ refreshToken: String, prefersUnified: Bool = false) async throws -> (String, Date?) {
        let outcome = try await Self.refreshToken(refreshToken, prefersUnified: prefersUnified)
        return (outcome.accessToken, outcome.expiry)
    }

    /// 取得可用 token:優先用記憶體快取;過期才用 refresh token 換新。
    /// Keychain 只在「沒有任何快取(首次)」或「refresh 失敗需重讀 Antigravity」時才讀,
    /// 暫時性錯誤(如剛睡醒網路未就緒)一律不碰 keychain,以免重複跳權限詢問。
    ///
    /// 若 refresh 失敗但 Antigravity keychain 內 access token 仍未過期,直接沿用,
    /// 避免 Secrets 暫錯或 Google 短暫拒絕時整段 Gemini 失敗。
    static func ensureCreds(forceRefresh: Bool = false, isolateCliSlot: Bool = false) async throws -> Creds {
        let preLockToken = liveMemoryCreds()?.accessToken
        let gateKey = "gemini:__live__"
        await KeyedAsyncMutex.shared.lock(key: gateKey)
        defer { KeyedAsyncMutex.shared.unlock(key: gateKey) }

        let env = effectiveEnvironment(isolateCliSlot: isolateCliSlot)
        var creds: Creds
        if let existing = liveMemoryCreds() {
            if let exp = existing.expiry, exp > Date().addingTimeInterval(60),
               (!forceRefresh || (preLockToken != nil && existing.accessToken != preLockToken)) {
                return existing
            }
            creds = existing
        } else {
            let loaded = try loadCreds(isolateCliSlot: isolateCliSlot)
            setLiveMemoryCreds(loaded)
            creds = loaded
        }
        let needRefresh = forceRefresh || (creds.expiry.map { $0 <= Date().addingTimeInterval(60) } ?? true)
        guard needRefresh, let rt = creds.refreshToken else { return creds }
        let prefersUnified = creds.isUnified ?? isUnifiedSessionActive(environment: env)
        do {
            let outcome = try await refreshToken(rt, prefersUnified: prefersUnified)
            creds.accessToken = outcome.accessToken
            creds.expiry = outcome.expiry
            creds.isUnified = outcome.usedUnifiedClient
            setLiveMemoryCreds(creds)
            saveCredsToCache(creds)
            return creds
        } catch ProviderError.http(let code) where code == 400 || code == 401 {
            // refresh 失敗 → 丟掉自家快取,重讀 Antigravity 最新 token
            invalidateCredsCache()
            let fresh = try loadCredsFromKeychain(account: activeLiveKeychainAccount(environment: env))
            // Antigravity 剛登入時 access 可能仍有效,先用它
            if !forceRefresh, let exp = fresh.expiry, exp > Date().addingTimeInterval(60) {
                setLiveMemoryCreds(fresh)
                saveCredsToCache(fresh)
                return fresh
            }
            if let rt2 = fresh.refreshToken {
                let freshPrefersUnified = fresh.isUnified ?? isUnifiedSessionActive(environment: env)
                do {
                    let outcome = try await refreshToken(rt2, prefersUnified: freshPrefersUnified)
                    var updated = fresh
                    updated.accessToken = outcome.accessToken
                    updated.expiry = outcome.expiry
                    updated.isUnified = outcome.usedUnifiedClient
                    setLiveMemoryCreds(updated)
                    saveCredsToCache(updated)
                    return updated
                } catch {
                    // refresh 仍失敗:若 access 尚未過期就硬用,否則丟錯
                    if let exp = fresh.expiry, exp > Date() {
                        setLiveMemoryCreds(fresh)
                        saveCredsToCache(fresh)
                        return fresh
                    }
                    throw error
                }
            }
            setLiveMemoryCreds(fresh)
            return fresh
        }
        // 其他(網路/逾時/5xx)往外丟 → 本輪視為暫時失敗,下輪重試,不碰 keychain
    }

    static func normalizedAccountTrack(_ authMethod: String?) -> String {
        let trimmed = authMethod?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lower = trimmed.lowercased()
        if trimmed.isEmpty || lower == "o_auth" || lower == "oauth" {
            return defaultAccountTrack
        }
        return trimmed
    }

    static func userAgent(for track: String) -> String {
        "antigravity/cli/1.6.1 (aidev_client; os_type=darwin; arch=arm64; auth_method=\(track))"
    }

    static func authHeaders(_ token: String, authMethod: String? = nil) -> [String: String] {
        let track = normalizedAccountTrack(authMethod)
        return [
            "Authorization": "Bearer \(token)",
            "User-Agent": userAgent(for: track),
            "X-Aicode-Account-Track": track,
        ]
    }

    static func loadProjectID(_ token: String, authMethod: String? = nil) async throws -> String {
        let (code, body) = try await Net.postJSON("\(base)/v1internal:loadCodeAssist",
                                                  headers: authHeaders(token, authMethod: authMethod),
                                                  body: ["metadata": ["ideType": "ANTIGRAVITY"]])
        guard code == 200, let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return ""
        }
        if let p = obj["cloudaicompanionProject"] as? String { return p }
        if let p = obj["cloudaicompanionProject"] as? [String: Any], let id = p["id"] as? String { return id }
        return ""
    }

    static func fetch() async throws -> ProviderUsage {
        let found = discoverForApp(includeSystemKeyring: false).accounts
        if let account = found.first(where: \.isActive) ?? found.first(where: \.isLiveActive) ?? found.first {
            return try await fetch(account: account)
        }
        return try await fetchLive()
    }

    static func fetchAll(accounts: [GeminiAccount]? = nil,
                         includeSystemKeyring: Bool = false,
                         isolateCliSlot: Bool = false) async -> [ProviderUsage] {
        let list = accounts ?? discoverForApp(includeSystemKeyring: includeSystemKeyring, isolateCliSlot: isolateCliSlot).accounts
        if list.isEmpty {
            do {
                return [try await fetchLive(isolateCliSlot: isolateCliSlot)]
            } catch let error as ProviderError {
                var empty = ProviderUsage.empty(.gemini)
                empty.error = error.errorDescription
                empty.updatedAt = Date()
                return [empty]
            } catch {
                var empty = ProviderUsage.empty(.gemini)
                empty.error = error.localizedDescription
                empty.updatedAt = Date()
                return [empty]
            }
        }
        return await withTaskGroup(of: (Int, ProviderUsage).self) { group in
            for (index, account) in list.enumerated() {
                group.addTask {
                    do {
                        return (index, try await fetch(account: account, allowLiveKeychainRescue: includeSystemKeyring, isolateCliSlot: isolateCliSlot))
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
        account: GeminiAccount,
        allowLiveKeychainRescue: Bool = false,
        isolateCliSlot: Bool = false
    ) async throws -> ProviderUsage {
        let usage = try await performFetch(
            load: { force in
                try await ensureAccountCreds(
                    account,
                    forceRefresh: force,
                    allowLiveKeychainRescue: allowLiveKeychainRescue,
                    isolateCliSlot: isolateCliSlot
                )
            },
            projectKey: account.accountKey
        )
        var tagged = usage
        tagged.accountKey = account.accountKey
        tagged.accountLabel = account.displayLabel
        tagged.accountEmail = account.email
        tagged.aiswProfileName = account.aiswProfileName
        tagged.isActiveAccount = account.isActive
        tagged.isLiveAccount = account.isLiveActive
        tagged.geminiSource = account.source
        return tagged
    }

    private static func fetchLive(isolateCliSlot: Bool = false) async throws -> ProviderUsage {
        try await performFetch(
            load: { force in try await ensureCreds(forceRefresh: force, isolateCliSlot: isolateCliSlot) },
            projectKey: liveProjectKey
        )
    }

    private static func performFetch(load: (_ force: Bool) async throws -> Creds,
                                     projectKey: String) async throws -> ProviderUsage {
        var creds = try await load(false)

        func callSummary() async throws -> (Int, Data) {
            // 空 body + X-Aicode-Account-Track 即可；與官方 Model Quota 同源
            try await Net.postJSON("\(base)/v1internal:retrieveUserQuotaSummary",
                                   headers: authHeaders(creds.accessToken, authMethod: creds.authMethod),
                                   body: [:])
        }

        func callAICodeQuotaStatus() async throws -> (Int, Data) {
            try await Net.get("\(aicodeBase)/v1alpha:fetchQuotaStatus",
                              headers: authHeaders(creds.accessToken, authMethod: creds.authMethod))
        }

        func callModels() async throws -> (Int, Data) {
            var pid = projectID(for: projectKey)
            if pid.isEmpty { pid = (try? await loadProjectID(creds.accessToken, authMethod: creds.authMethod)) ?? "" }
            setProjectID(pid, for: projectKey)
            return try await Net.postJSON("\(base)/v1internal:fetchAvailableModels",
                                          headers: authHeaders(creds.accessToken, authMethod: creds.authMethod),
                                          body: pid.isEmpty ? [:] : ["project": pid])
        }

        // 1) 優先完整四窗 summary（CCPA retrieveUserQuotaSummary）
        var (code, body) = try await callSummary()
        if code == 401 {
            creds = try await load(true)
            (code, body) = try await callSummary()
        }
        if code == 429 { throw ProviderError.rateLimited }
        if code == 200, let usage = try? parseQuotaSummaryResponse(body), !usage.buckets.isEmpty {
            return usage
        }

        // 2) 次選 AICode 原生 fetchQuotaStatus（回傳包裝於 quotaSummary.groups，含 refreshWindowLabel）
        if let (aiCode, aiBody) = try? await callAICodeQuotaStatus() {
            if aiCode == 429 { throw ProviderError.rateLimited }
            if aiCode == 200, let usage = try? parseQuotaSummaryResponse(aiBody), !usage.buckets.isEmpty {
                return usage
            }
        }

        // 3) 退回 models（通常只有 5h 池，無週）
        (code, body) = try await callModels()
        if code == 401 {
            creds = try await load(true)
            (code, body) = try await callModels()
        }
        if code == 429 { throw ProviderError.rateLimited }
        guard code == 200 else { throw ProviderError.http(code) }
        return try parseModelsResponse(body)
    }

    /// 官方 `retrieveUserQuotaSummary`（頂層 `groups`）或 AICode `fetchQuotaStatus`（包裝於 `quotaSummary.groups`）：
    /// groups = Gemini Models / Claude and GPT models，各含 weekly + 5h bucket（remainingFraction 為「剩餘」比例）。
    static func parseQuotaSummaryResponse(_ data: Data) throws -> ProviderUsage {
        guard let rootObj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderError.apiChanged("Gemini retrieveUserQuotaSummary 不是有效 JSON。")
        }
        let summaryObj = (rootObj["quotaSummary"] as? [String: Any]) ?? rootObj
        guard let groups = summaryObj["groups"] as? [[String: Any]], !groups.isEmpty else {
            throw ProviderError.apiChanged("Gemini retrieveUserQuotaSummary 缺少 groups。")
        }

        var samples: [String: (used: Double, reset: Date?)] = [:]
        for group in groups {
            guard let family = familyFromGroup(group),
                  let groupBuckets = group["buckets"] as? [[String: Any]] else { continue }
            for raw in groupBuckets {
                guard let windowKey = windowKeyFromBucket(raw) else { continue }
                let remaining = number(raw["remainingFraction"]) ?? 1.0
                let used = max(0, min(100, (1 - remaining) * 100))
                let reset = Date.fromISO(raw["resetTime"] as? String)
                let key = "\(family.rawValue).\(windowKey)"
                if let existing = samples[key] {
                    samples[key] = (max(existing.used, used), earlierDate(existing.reset, reset))
                } else {
                    samples[key] = (used, reset)
                }
            }
        }
        if samples.isEmpty {
            throw ProviderError.apiChanged("Gemini quota summary 沒有可辨識的額度桶。")
        }
        return makeUsage(from: samples)
    }

    /// 舊路徑：`fetchAvailableModels` 依 modelProvider 歸兩池，再用 resetTime 推 5h/週。
    /// 多數帳號此路徑只看得到 5h（週在 summary 才完整）。
    static func parseModelsResponse(_ data: Data) throws -> ProviderUsage {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = obj["models"] as? [String: Any] else {
            throw ProviderError.apiChanged("Gemini fetchAvailableModels 回應缺少 models。")
        }
        var samples: [String: (used: Double, reset: Date?)] = [:]

        for (modelId, raw) in models {
            guard let info = raw as? [String: Any],
                  let q = info["quotaInfo"] as? [String: Any],
                  let family = familyForModel(id: modelId, info: info) else { continue }

            let remaining = number(q["remainingFraction"]) ?? 1.0
            let used = max(0, min(100, (1 - remaining) * 100))
            let reset = Date.fromISO(q["resetTime"] as? String)

            // 無 reset 且完全未用 → 通常是 tab/chat 等無限額內部模型，跳過
            if reset == nil, remaining >= 0.999 { continue }

            let window = windowIdentity(resetAt: reset)
            let key = "\(family.rawValue).\(window.key)"

            if let existing = samples[key] {
                samples[key] = (max(existing.used, used), earlierDate(existing.reset, reset))
            } else {
                samples[key] = (used, reset)
            }
        }

        if samples.isEmpty {
            throw ProviderError.apiChanged("Gemini 模型清單沒有可辨識的 Gemini / Claude·GPT 額度。")
        }
        return makeUsage(from: samples)
    }

    /// 與 Codex/Claude 卡片一致：每組先 Five Hour 再 Weekly；Gemini、Argon、Claude/GPT。
    private static func makeUsage(from samples: [String: (used: Double, reset: Date?)]) -> ProviderUsage {
        let preferredOrder = [
            "gemini.5h", "gemini.week",
            "argon.5h", "argon.week",
            "partner.5h", "partner.week",
        ]
        var buckets: [UsageBucket] = []
        var emitted = Set<String>()
        for key in preferredOrder {
            guard let s = samples[key] else { continue }
            buckets.append(makeBucket(key: key, usedPercent: s.used, resetsAt: s.reset))
            emitted.insert(key)
        }
        for key in samples.keys.sorted() where !emitted.contains(key) {
            let s = samples[key]!
            buckets.append(makeBucket(key: key, usedPercent: s.used, resetsAt: s.reset))
        }
        return ProviderUsage(provider: .gemini, buckets: buckets, plan: "Antigravity",
                             error: nil, updatedAt: Date())
    }

    private static func earlierDate(_ a: Date?, _ b: Date?) -> Date? {
        switch (a, b) {
        case let (x?, y?): return min(x, y)
        case let (x?, nil): return x
        case let (nil, y?): return y
        case (nil, nil): return nil
        }
    }

    /// 從 summary group 的 displayName / bucketId 推家族。
    /// Argon 的顯示名是「Gemini 4 Argon」，必須先於一般 Gemini 判斷，否則週額度會被 max 併進 Gemini 池。
    private static func familyFromGroup(_ group: [String: Any]) -> QuotaFamily? {
        let name = ((group["displayName"] as? String) ?? "").lowercased()
        if name.contains("argon") { return .argon }
        if name.contains("claude") || name.contains("gpt") || name.contains("3p") {
            return .partner
        }
        if name.contains("gemini") {
            return .gemini
        }
        // 看第一個 bucketId
        if let buckets = group["buckets"] as? [[String: Any]],
           let id = (buckets.first?["bucketId"] as? String)?.lowercased() {
            if id.contains("argon") { return .argon }
            if id.hasPrefix("3p") || id.contains("claude") || id.contains("gpt") { return .partner }
            if id.hasPrefix("gemini") { return .gemini }
        }
        return nil
    }

    /// summary bucket → window key（5h / week）。支援 CCPA `window` 與 AICode `refreshWindowLabel`。
    private static func windowKeyFromBucket(_ raw: [String: Any]) -> String? {
        if let w = ((raw["window"] as? String) ?? (raw["refreshWindowLabel"] as? String))?.lowercased() {
            if w == "5h" || w.contains("hour") || w.contains("5") { return "5h" }
            if w.contains("week") { return "week" }
        }
        let id = ((raw["bucketId"] as? String) ?? "").lowercased()
        let display = ((raw["displayName"] as? String) ?? "").lowercased()
        if id.contains("5h") || id.contains("five") || display.contains("five hour") || display.contains("5-hour") || display.contains("5 hour") {
            return "5h"
        }
        if id.contains("week") || display.contains("week") {
            return "week"
        }
        // 最後靠 resetTime
        if let reset = Date.fromISO(raw["resetTime"] as? String) {
            return windowIdentity(resetAt: reset).key
        }
        return nil
    }

    // MARK: - Family / window helpers

    /// 額度家族：Gemini Models、Gemini 4 Argon（獨立週額度）、Claude and GPT models（官方 3p / partner 池）。
    enum QuotaFamily: String {
        case gemini
        case argon
        case partner   // Claude + GPT 共用池（API bucketId 前綴 3p-）
    }

    /// 依 modelProvider / apiProvider / model id 歸類；內部 tab/chat 模型回傳 nil。
    static func familyForModel(id modelId: String, info: [String: Any]) -> QuotaFamily? {
        let lower = modelId.lowercased()
        if lower.hasPrefix("chat_") || lower.hasPrefix("tab_") { return nil }
        if lower.hasPrefix("rev19") { return nil }

        let provider = ((info["modelProvider"] as? String) ?? "").uppercased()
        let api = ((info["apiProvider"] as? String) ?? "").uppercased()
        let display = ((info["displayName"] as? String) ?? "").lowercased()

        if lower.contains("argon") || display.contains("argon") { return .argon }

        let isPartner =
            provider.contains("ANTHROPIC") || provider.contains("OPENAI")
            || api.contains("ANTHROPIC") || api.contains("OPENAI")
            || lower.contains("claude") || lower.contains("opus")
            || lower.hasPrefix("gpt") || lower.contains("gpt-")
            || display.contains("claude") || display.contains("opus")
            || display.contains("gpt")
        if isPartner { return .partner }

        let isGemini =
            provider.contains("GOOGLE")
            || api.contains("GEMINI") || api.contains("GOOGLE")
            || lower.contains("gemini")
            || display.contains("gemini")
        if isGemini { return .gemini }

        return nil
    }

    /// 依距重置時間推窗口（API 不給 limit_window_seconds，只能看 resetTime）。
    /// 5h 窗最多約 5 小時；週窗通常 1–7 天。18h 切開，避免 5h 被誤標成週。
    static func windowIdentity(resetAt: Date?) -> (key: String, label: String) {
        guard let resetAt else {
            // 沒有 resetTime：當 session/5h 類（舊行為）
            return ("5h", "win.5h")
        }
        let secs = resetAt.timeIntervalSinceNow
        // 已過期也當 5h 顯示（formatReset 會標「重置中」）
        if secs <= 18 * 3600 {
            return ("5h", "win.5h")
        }
        if secs <= 10 * 86_400 {
            return ("week", "win.week")
        }
        // 更長 baseline 仍歸週（Antigravity 長窗常見 4–7 天）
        return ("week", "win.week")
    }

    private static func makeBucket(key: String, usedPercent: Double, resetsAt: Date?) -> UsageBucket {
        let labelKey: String
        switch key {
        case "gemini.5h":    labelKey = "gemini.bucket.gemini.5h"
        case "gemini.week":  labelKey = "gemini.bucket.gemini.week"
        case "argon.5h":     labelKey = "gemini.bucket.argon.5h"
        case "argon.week":   labelKey = "gemini.bucket.argon.week"
        case "partner.5h":   labelKey = "gemini.bucket.partner.5h"
        case "partner.week": labelKey = "gemini.bucket.partner.week"
        default:             labelKey = key
        }
        let windowSeconds: TimeInterval?
        if key.hasSuffix(".5h") {
            windowSeconds = 5 * 3600
        } else if key.hasSuffix(".week") {
            windowSeconds = 7 * 86_400
        } else {
            windowSeconds = nil
        }
        // 預設全開：兩池 × 兩窗都是使用者會在意的
        return UsageBucket(key: key, label: labelKey, usedPercent: usedPercent,
                           resetsAt: resetsAt, defaultOn: true, windowSeconds: windowSeconds)
    }

    private static func number(_ value: Any?) -> Double? {
        if let n = value as? Double { return n }
        if let n = value as? Int { return Double(n) }
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s) }
        return nil
    }
}
