import Foundation

import Darwin

enum ParserSelfTests {
    struct Failure: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    static func run() throws -> [String] {
        try testClaudeUsageParsing()
        try testClaudeLimitsListParsing()
        try testCodexUsageParsing()
        try testCodexAccountDiscovery()
        try testGeminiAccountDiscovery()
        try testGeminiAiswAdvancedDiscoveryAndFormats()
        try testGeminiUnifiedSessionSelectionAndDiscovery()
        try testGeminiUnifiedOAuthClientRefresh()
        try testAiswSwitchValidationAndRunner()
        try testAiswWatcherDebounceAndCleanup()
        try testGeminiModelsParsing()
        try testGrokBillingParsing()
        try testGrokBotCacheParsing()
        try testUnexpectedShapeIsApiChanged()
        try testAtomicSecureFileAndSymlinkSafety()
        try testStartupPermissionConvergenceAndBackups()
        try testClaudeRefreshTOCTOUAndMerge()
        try testClaudeAcctPrefixAndEntrySelection()
        try testCodexConcurrentRefreshDedupAndRescue()
        try testConcurrentISO8601Formatting()
        return [
            "✓ Claude parser fixture",
            "✓ Claude limits list fixture",
            "✓ Codex parser fixture",
            "✓ Codex multi-account discovery",
            "✓ Gemini aisw profile discovery",
            "✓ Gemini aisw config/hex/jetski/live union & dedupe",
            "✓ Gemini unified vs legacy session selection & isolation",
            "✓ Gemini unified OAuth client selection & unauthorized_client fallback",
            "✓ Gemini aisw switch validation & process runner",
            "✓ AiswWatcher debounce, re-arm & FD cleanup",
            "✓ Gemini parser fixture",
            "✓ Grok billing fixture",
            "✓ Grok Bot weekly cache fixture",
            "✓ Unexpected shape reports API change",
            "✓ AtomicSecureFile permissions & symlink safety",
            "✓ Startup permission convergence & secure backups",
            "✓ Claude refresh TOCTOU & root JSON merge",
            "✓ Claude acct-prefixed key client_id & user:profile selection",
            "✓ Codex concurrent refresh dedup & 400 rescue",
            "✓ N11: Thread-safe ISO8601DateFormatter cache (500 concurrent calls)",
        ]
    }

    private static func testClaudeUsageParsing() throws {
        let data = Data("""
        {
          "five_hour": {"utilization": 42.4, "resets_at": "2026-06-30T12:00:00Z"},
          "seven_day": {"utilization": 12.0, "resets_at": "2026-07-01T12:00:00Z"}
        }
        """.utf8)
        let usage = try ClaudeProvider.parseUsageResponse(data, tokenCache: [
            "client:claude_code": ["rateLimitTier": "max_5x"]
        ])

        try expect(usage.provider == .claude, "Claude provider mismatch")
        try expect(usage.plan == "Max 5x", "Claude plan mismatch")
        try expect(usage.buckets.count == 2, "Claude bucket count mismatch")
        try expect(usage.buckets.first?.key == "5h", "Claude first bucket mismatch")
        try expect(Int(usage.buckets.first?.usedPercent ?? 0) == 42, "Claude percent mismatch")
        try expect(usage.buckets[0].windowSeconds == 5 * 3600, "Claude 5h windowSeconds mismatch")
        try expect(usage.buckets[1].windowSeconds == 7 * 86_400, "Claude week windowSeconds mismatch")
    }

    private static func testClaudeLimitsListParsing() throws {
        let data = Data("""
        {
          "limits": [
            {
              "kind": "session",
              "group": "session",
              "percent": 16,
              "resets_at": "2026-07-02T04:30:00.262392+00:00",
              "scope": null
            },
            {
              "kind": "weekly_all",
              "group": "weekly",
              "percent": 2,
              "resets_at": "2026-07-03T10:00:00.262416+00:00",
              "scope": null
            },
            {
              "kind": "weekly_scoped",
              "group": "weekly",
              "percent": 3,
              "resets_at": "2026-07-03T10:00:00.262741+00:00",
              "scope": {
                "model": {"display_name": "Fable", "id": null},
                "surface": null
              }
            }
          ],
          "five_hour": {"utilization": 99, "resets_at": "2026-07-02T04:30:00Z"},
          "seven_day": {"utilization": 88, "resets_at": "2026-07-03T10:00:00Z"}
        }
        """.utf8)
        let usage = try ClaudeProvider.parseUsageResponse(data, tokenCache: [:])

        try expect(usage.buckets.map(\.key) == ["5h", "week", "weekly.fable"], "Claude limits keys mismatch")
        try expect(usage.buckets.map(\.label) == ["win.5h", "win.week", "Fable"], "Claude limits labels mismatch")
        try expect(Int(usage.buckets[2].usedPercent) == 3, "Claude Fable percent mismatch")
        try expect(usage.buckets[2].defaultOn, "Claude Fable should default on")
        try expect(usage.buckets[0].windowSeconds == 5 * 3600, "Claude session windowSeconds mismatch")
        try expect(usage.buckets[1].windowSeconds == 7 * 86_400, "Claude weekly_all windowSeconds mismatch")
        try expect(usage.buckets[2].windowSeconds == 7 * 86_400, "Claude weekly_scoped windowSeconds mismatch")
    }

    private static func testCodexUsageParsing() throws {
        // 經典：5h + week（無 limit_window_seconds 時依 role 回退）
        let classic = Data("""
        {
          "plan_type": "plus",
          "rate_limit": {
            "primary_window": {"used_percent": 55.2, "reset_at": 1780000000},
            "secondary_window": {"used_percent": 8.0, "reset_at": 1780500000}
          }
        }
        """.utf8)
        let usage = try CodexProvider.parseUsageResponse(classic)

        try expect(usage.provider == .codex, "Codex provider mismatch")
        try expect(usage.plan == "Plus", "Codex plus plan display")
        try expect(usage.buckets.map(\.key) == ["5h", "week"], "Codex classic keys mismatch")
        try expect(usage.buckets.map(\.label) == ["win.5h", "win.week"], "Codex classic labels mismatch")
        try expect(Int(usage.buckets[0].usedPercent) == 55, "Codex percent mismatch")

        // 2026-07 現況：primary 變成週限（604800s）、secondary 為 null、used_percent 為整數、team→Business
        let weeklyOnly = Data("""
        {
          "plan_type": "team",
          "rate_limit": {
            "allowed": true,
            "primary_window": {
              "used_percent": 68,
              "limit_window_seconds": 604800,
              "reset_after_seconds": 600112,
              "reset_at": 1784526349
            },
            "secondary_window": null
          },
          "code_review_rate_limit": null,
          "additional_rate_limits": null,
          "rate_limit_reset_credits": { "available_count": 2 }
        }
        """.utf8)
        let weekly = try CodexProvider.parseUsageResponse(weeklyOnly)
        try expect(weekly.buckets.count == 1, "Codex weekly-only should skip null secondary")
        try expect(weekly.buckets[0].key == "week", "Codex weekly primary key should be week not 5h")
        try expect(weekly.buckets[0].label == "win.week", "Codex weekly primary label")
        try expect(Int(weekly.buckets[0].usedPercent) == 68, "Codex int used_percent")
        try expect(weekly.plan == "Business", "Codex team plan displays as Business")
        try expect(weekly.planAccessory != nil, "Codex reset count accessory from usage")
        try expect(weekly.planAccessory?.contains("2") == true, "Codex reset accessory has count 2")

        let creditsJSON = Data("""
        {
          "available_count": 2,
          "credits": [
            {
              "status": "available",
              "expires_at": "2026-07-26T23:42:57.315815Z"
            },
            {
              "status": "available",
              "expires_at": "2026-07-31T19:53:38.459744Z"
            },
            {
              "status": "redeemed",
              "expires_at": "2026-07-01T00:00:00Z"
            }
          ]
        }
        """.utf8)
        let info = CodexProvider.parseResetCredits(creditsJSON)
        try expect(info.count == 2, "reset credits count")
        try expect(info.earliest != nil, "earliest expiry present")
        let badge = CodexProvider.formatResetAccessory(count: info.count, earliest: info.earliest, lang: .en)
        try expect(badge?.contains("2") == true, "badge has count")
        // 本地時區顯示（UTC 7/26 23:42 在 +8 為 7/27）
        try expect(badge?.contains("/") == true, "badge has date M/d")
        try expect(info.earliest! < Date(timeIntervalSince1970: 1_785_500_000), "earliest is first available credit")

        // 窗口長度推導
        let id5h = CodexProvider.windowIdentity(seconds: 18_000, role: "primary")
        try expect(id5h.key == "5h" && id5h.label == "win.5h", "5h window identity")
        let idWeek = CodexProvider.windowIdentity(seconds: 604_800, role: "primary")
        try expect(idWeek.key == "week" && idWeek.label == "win.week", "week window identity")
        let idDay = CodexProvider.windowIdentity(seconds: 86_400, role: "primary")
        try expect(idDay.key == "day" && idDay.label == "win.day", "day window identity")
        try expect(CodexProvider.displayPlan("team") == "Business", "team→Business")
    }

    private static func testCodexAccountDiscovery() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("um-codex-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let plusId = "acct-plus"
        let workId = "acct-work"
        try writeFakeCodexAuth(home: root.appendingPathComponent(".codex"),
                               accountId: plusId, lastRefresh: "2026-09-01T00:00:00Z", email: "plus@example.com", plan: "plus")
        try writeFakeCodexAuth(home: root.appendingPathComponent(".codex-work"),
                               accountId: workId, lastRefresh: "2026-09-09T00:00:00Z", email: "work@example.com", plan: "team")
        try writeFakeCodexAuth(home: root.appendingPathComponent(".codex-personal"),
                               accountId: plusId, lastRefresh: "2026-09-10T00:00:00Z", email: "plus@example.com", plan: "plus")
        // nested copy inside default home must be ignored
        try writeFakeCodexAuth(home: root.appendingPathComponent(".codex").appendingPathComponent("nested"),
                               accountId: "acct-nested", lastRefresh: "2026-09-11T00:00:00Z")
        // API key only — skip
        let apiHome = root.appendingPathComponent(".codex-apikey")
        try fm.createDirectory(at: apiHome, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["OPENAI_API_KEY": "sk-test"])
            .write(to: apiHome.appendingPathComponent("auth.json"))
        try fm.createDirectory(at: root.appendingPathComponent(".codex-empty"), withIntermediateDirectories: true)

        let discovery = CodexProvider.discover(homeDirectory: root.path, fileManager: fm)
        try expect(discovery.accounts.map(\.accountId).sorted() == [plusId, workId].sorted(),
                   "should keep two unique accounts, got \(discovery.accounts.map(\.accountId))")
        let plus = discovery.accounts.first { $0.accountId == plusId }
        let work = discovery.accounts.first { $0.accountId == workId }
        try expect(plus?.isDefault == true, "Plus canonical should be ~/.codex even if personal is newer")
        try expect(plus?.homeLabel == "default", "default home label")
        try expect(plus?.aliasLabel == "personal" && plus?.displayLabel == "personal",
                   "named duplicate home should supply displayLabel alias for default home")
        try expect(plus?.homePath == root.appendingPathComponent(".codex").path, "canonical Plus path")
        try expect(work?.homeLabel == "work", "work home label")
        try expect(work?.email == "work@example.com", "work email from id_token")
        try expect(CodexProvider.displayPlan(work?.planHint) == "Business", "work plan hint")
        try expect(discovery.skipped.contains(where: { $0.homeLabel == "personal" && $0.duplicateOfLabel == "default" }),
                   "personal should be skipped as duplicate of default")
        try expect(!discovery.accounts.contains(where: { $0.accountId == "acct-nested" }),
                   "nested auth.json inside ~/.codex must not be discovered")
        try expect(!discovery.accounts.contains(where: { $0.homeLabel == "apikey" || $0.homeLabel == "empty" }),
                   "API-key and empty homes should be skipped")
        try expect(discovery.accounts.first?.isDefault == true, "default account sorts first")

        // Multi-seat shared ChatGPT Business/Team workspace + same user across Plus & Business + alternate-home rescue
        let multiRoot = fm.temporaryDirectory.appendingPathComponent("um-codex-multiseat-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: multiRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: multiRoot) }

        let sharedTeamId = "6fb443ea-shared-team"
        let personalPlusId = "6c7052b2-personal-plus"
        let otherTeamId = "d0b87716-other-team"

        try writeFakeCodexAuth(
            home: multiRoot.appendingPathComponent(".codex"),
            accountId: sharedTeamId,
            lastRefresh: "2026-12-12T03:00:00Z",
            email: "jimmy@example.com",
            plan: "team",
            userId: "user-jimmy",
            sub: "google-oauth2|111111"
        )
        try writeFakeCodexAuth(
            home: multiRoot.appendingPathComponent(".codex-jimmy"),
            accountId: sharedTeamId,
            lastRefresh: "2026-12-11T09:00:00Z",
            email: "jimmy@example.com",
            plan: "team",
            userId: "user-jimmy",
            sub: "google-oauth2|111111"
        )
        try writeFakeCodexAuth(
            home: multiRoot.appendingPathComponent(".codex-mikehuang333"),
            accountId: sharedTeamId,
            lastRefresh: "2026-12-12T05:30:00Z",
            email: "mike@example.com",
            plan: "team",
            userId: "user-mike",
            sub: "auth0|222222"
        )
        try writeFakeCodexAuth(
            home: multiRoot.appendingPathComponent(".codex-doris"),
            accountId: sharedTeamId,
            lastRefresh: "2026-12-12T05:45:00Z",
            email: "doris@example.com",
            plan: "team",
            userId: "user-doris",
            sub: "auth0|333333"
        )
        try writeFakeCodexAuth(
            home: multiRoot.appendingPathComponent(".codex-personal"),
            accountId: personalPlusId,
            lastRefresh: "2026-12-12T00:15:00Z",
            email: "mike@example.com",
            plan: "plus",
            userId: "user-mike",
            sub: "auth0|222222"
        )
        try writeFakeCodexAuth(
            home: multiRoot.appendingPathComponent(".codex-work"),
            accountId: otherTeamId,
            lastRefresh: "2026-12-03T09:00:00Z",
            email: "work@example.com",
            plan: "team",
            userId: "user-work",
            sub: "apple|444444"
        )

        let multi = CodexProvider.discover(homeDirectory: multiRoot.path, fileManager: fm)
        try expect(multi.accounts.count == 5,
                   "expected all 5 seats (jimmy, doris, mikehuang333, personal, work), got \(multi.accounts.map(\.displayLabel))")
        try expect(multi.accounts.map(\.displayLabel) == ["jimmy", "doris", "mikehuang333", "personal", "work"],
                   "unexpected multi-seat displayLabel order: \(multi.accounts.map(\.displayLabel))")
        let uniqueKeys = Set(multi.accounts.map(\.accountKey))
        try expect(uniqueKeys.count == 5 && uniqueKeys.allSatisfy({ !$0.contains("|") }),
                   "all 5 Codex seats must have distinct pipe-free accountKeys: \(multi.accounts.map(\.accountKey))")
        try expect(multi.skipped.count == 1 && multi.skipped.first?.homeLabel == "jimmy",
                   "only duplicate .codex-jimmy home should be skipped, got \(multi.skipped)")

        // Rescue test: if canonical ~/.codex token is revoked (401 + refresh 400) while ~/.codex-jimmy has a valid JWT, fetch rescues from ~/.codex-jimmy
        let validJimmyJWT = fakeJWT(email: "jimmy@example.com", accountId: sharedTeamId, plan: "team", userId: "user-jimmy", sub: "google-oauth2|111111")
        try writeFakeCodexAuth(
            home: multiRoot.appendingPathComponent(".codex"),
            accountId: sharedTeamId,
            lastRefresh: "2026-12-12T03:00:00Z",
            email: "jimmy@example.com",
            plan: "team",
            userId: "user-jimmy",
            sub: "google-oauth2|111111",
            accessTokenOverride: "revoked_default_at"
        )
        try writeFakeCodexAuth(
            home: multiRoot.appendingPathComponent(".codex-jimmy"),
            accountId: sharedTeamId,
            lastRefresh: "2026-12-12T06:00:00Z",
            email: "jimmy@example.com",
            plan: "team",
            userId: "user-jimmy",
            sub: "google-oauth2|111111",
            accessTokenOverride: validJimmyJWT
        )
        let rescueAccount = CodexProvider.discover(homeDirectory: multiRoot.path, fileManager: fm)
            .accounts
            .first { $0.displayLabel == "jimmy" }
        guard let rescueAccount else {
            throw Failure(message: "missing jimmy account for rescue test")
        }
        let rescuedUsage = try runAsync {
            try await CodexProvider.fetch(
                account: rescueAccount,
                includeResetCredits: false,
                usageCaller: { tok, acctId in
                    try expect(acctId == sharedTeamId, "ChatGPT-Account-Id must remain raw workspace UUID, got \(acctId)")
                    if tok == validJimmyJWT {
                        let ok = Data("""
                        {"plan_type":"team","rate_limit":{"primary_window":{"used_percent":41,"limit_window_seconds":18000}}}
                        """.utf8)
                        return (200, ok)
                    }
                    return (401, Data())
                },
                postToken: { _, _, _ in
                    (400, Data(#"{"error":"invalid_grant"}"#.utf8))
                }
            )
        }
        try expect(rescuedUsage.accountLabel == "jimmy"
                   && rescuedUsage.accountKey == rescueAccount.accountKey
                   && Int(rescuedUsage.buckets.first?.usedPercent ?? -1) == 41,
                   "alternate home rescue should recover jimmy usage: \(rescuedUsage)")
    }

    private static func writeFakeCodexAuth(home: URL, accountId: String, lastRefresh: String?,
                                           email: String? = nil, plan: String? = nil,
                                           userId: String? = nil, sub: String? = nil,
                                           accessTokenOverride: String? = nil) throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let jwt = email.map {
            fakeJWT(email: $0, accountId: accountId, plan: plan ?? "plus", userId: userId, sub: sub)
        }
        var tokens: [String: Any] = [
            "access_token": accessTokenOverride ?? jwt ?? "at-\(accountId)",
            "refresh_token": "rt-\(accountId)",
            "account_id": accountId,
        ]
        if let jwt {
            tokens["id_token"] = jwt
        }
        var root: [String: Any] = ["auth_mode": "chatgpt", "tokens": tokens]
        if let lastRefresh { root["last_refresh"] = lastRefresh }
        try JSONSerialization.data(withJSONObject: root).write(to: home.appendingPathComponent("auth.json"))
        try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                              ofItemAtPath: home.appendingPathComponent("auth.json").path)
    }

    private static func fakeJWT(email: String, accountId: String, plan: String,
                                userId: String? = nil, sub: String? = nil) -> String {
        func b64(_ obj: Any) -> String {
            let data = try! JSONSerialization.data(withJSONObject: obj)
            return data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let header = ["alg": "none", "typ": "JWT"]
        var authBlock: [String: Any] = [
            "chatgpt_account_id": accountId,
            "chatgpt_plan_type": plan,
        ]
        if let userId { authBlock["chatgpt_user_id"] = userId }
        var payload: [String: Any] = [
            "email": email,
            "exp": Date().addingTimeInterval(86_400).timeIntervalSince1970,
            "https://api.openai.com/auth": authBlock,
        ]
        if let sub { payload["sub"] = sub }
        return "\(b64(header)).\(b64(payload)).x"
    }

    private static func testGeminiAccountDiscovery() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("um-agy-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        try writeFakeAgyProfile(home: root, name: "account1", email: "One@Example.com",
                                modified: Date(timeIntervalSince1970: 1_700_000_000))
        try writeFakeAgyProfile(home: root, name: "account1-copy", email: "one@example.com",
                                modified: Date(timeIntervalSince1970: 1_800_000_000))
        try writeFakeAgyProfile(home: root, name: "account2", email: "two@example.com",
                                modified: Date(timeIntervalSince1970: 1_600_000_000))
        try writeFakeAgyProfile(home: root, name: "no-email", email: nil,
                                modified: Date(timeIntervalSince1970: 1_500_000_000))
        let junk = root.appendingPathComponent(".aisw/profiles/antigravity/broken", isDirectory: true)
        try fm.createDirectory(at: junk, withIntermediateDirectories: true)
        try "not-a-token".write(to: junk.appendingPathComponent("keyring-secret.json"), atomically: true, encoding: .utf8)
        try writeAiswActive(home: root, name: "account1")

        let first = GeminiProvider.discover(homeDirectory: root.path, fileManager: fm)
        try expect(first.accounts.map(\.profileName) == ["account1", "account2", "no-email"],
                   "active first, then name; got \(first.accounts.map(\.profileName))")
        let one = first.accounts.first { $0.profileName == "account1" }
        try expect(one?.isActive == true, "account1 is the aisw active profile")
        try expect(one?.accountKey == "one@example.com", "account key is lowercased email")
        try expect(one?.email == "One@Example.com", "display email keeps the file value")
        try expect(first.skipped.contains { $0.profileName == "account1-copy" && $0.duplicateOf == "account1" },
                   "older active profile wins over a newer duplicate")
        try expect(first.accounts.first { $0.profileName == "no-email" }?.accountKey == "no-email",
                   "missing email falls back to the profile name")
        let activeRow = GeminiProvider.placeholder(first.accounts[0])
        try expect(activeRow.slotID == "gemini:one@example.com", "slot id uses the email key")
        try expect(activeRow.rowTitle(multiCodex: false, multiGemini: true, lang: .zhHant) == "Gemini · account1",
                   "multi-account row title uses the aisw profile name")

        // 之後在 aisw 新增的 profile，下一輪掃描要自己出現。
        try writeFakeAgyProfile(home: root, name: "account3", email: "three@example.com",
                                modified: Date(timeIntervalSince1970: 1_900_000_000))
        let second = GeminiProvider.discover(homeDirectory: root.path, fileManager: fm)
        try expect(second.accounts.map(\.profileName) == ["account1", "account2", "account3", "no-email"],
                   "a newly added aisw profile shows up on the next scan, got \(second.accounts.map(\.profileName))")

        let empty = GeminiProvider.discover(homeDirectory: root.appendingPathComponent("missing").path, fileManager: fm)
        try expect(empty.accounts.isEmpty, "no aisw dir means no extra accounts")
    }

    private static func hexEncode(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private static func testGeminiAiswAdvancedDiscoveryAndFormats() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("um-agy-adv-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let customAisw = root.appendingPathComponent("custom-aisw", isDirectory: true)
        let agyProfiles = customAisw.appendingPathComponent("profiles/antigravity", isDirectory: true)
        try fm.createDirectory(at: agyProfiles, withIntermediateDirectories: true)

        func makePayloadJSON(name: String, email: String?) throws -> Data {
            var obj: [String: Any] = [
                "token": [
                    "access_token": "at-\(name)",
                    "token_type": "Bearer",
                    "refresh_token": "rt-\(name)",
                    "expiry": "2030-01-01T00:00:00Z",
                ],
                "auth_method": "consumer",
            ]
            if let email { obj["id_token_email"] = email }
            return try JSONSerialization.data(withJSONObject: obj)
        }

        func writeProfileSecret(name: String, content: String, modified: Date) throws {
            let dir = agyProfiles.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let secret = dir.appendingPathComponent("keyring-secret.json")
            try content.write(to: secret, atomically: true, encoding: .utf8)
            try fm.setAttributes([.modificationDate: modified, .posixPermissions: 0o600], ofItemAtPath: secret.path)
        }

        // 1) go-keyring-base64 with custom label
        let b64JSON = try makePayloadJSON(name: "acct-b64", email: "Primary@Example.com")
        try writeProfileSecret(
            name: "acct-b64",
            content: "go-keyring-base64:" + b64JSON.base64EncodedString(),
            modified: Date(timeIntervalSince1970: 1_700_000_100)
        )

        // 2) go-keyring-encoded:<hex> direct JSON
        let hexJSON = try makePayloadJSON(name: "acct-hex", email: "hex@example.com")
        try writeProfileSecret(
            name: "acct-hex",
            content: "go-keyring-encoded:" + hexEncode(hexJSON),
            modified: Date(timeIntervalSince1970: 1_700_000_200)
        )

        // 3) go-keyring-encoded:<hex of go-keyring-base64:...>
        let nestedJSON = try makePayloadJSON(name: "acct-nested", email: "nested@example.com")
        let nestedInner = Data(("go-keyring-base64:" + nestedJSON.base64EncodedString()).utf8)
        try writeProfileSecret(
            name: "acct-nested",
            content: "go-keyring-encoded:" + hexEncode(nestedInner),
            modified: Date(timeIntervalSince1970: 1_700_000_300)
        )

        // 4) api_key profile (even with a file on disk, config auth_method == "api_key" must skip it)
        let apiJSON = try makePayloadJSON(name: "acct-apikey", email: "apikey@example.com")
        try writeProfileSecret(
            name: "acct-apikey",
            content: "go-keyring-base64:" + apiJSON.base64EncodedString(),
            modified: Date(timeIntervalSince1970: 1_700_000_400)
        )

        // config.json in custom AISW_HOME
        let configObj: [String: Any] = [
            "version": 2,
            "active": ["antigravity": "acct-b64"],
            "profiles": [
                "antigravity": [
                    "acct-b64": [
                        "auth_method": "o_auth",
                        "credential_backend": "file",
                        "label": "  Primary Work  ",
                    ],
                    "acct-hex": [
                        "auth_method": "o_auth",
                        "credential_backend": "file",
                        "label": "   ",
                    ],
                    "acct-nested": [
                        "auth_method": "o_auth",
                        "credential_backend": "file",
                        "label": NSNull(),
                    ],
                    "acct-apikey": [
                        "auth_method": "api_key",
                        "credential_backend": "file",
                    ],
                    "acct-keyring": [
                        "auth_method": "o_auth",
                        "credential_backend": "system_keyring",
                        "label": "Keyring Acct",
                    ],
                    "acct-macos-kc": [
                        "auth_method": "o_auth",
                        "credential_backend": "macos_keychain",
                    ],
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: configObj)
            .write(to: customAisw.appendingPathComponent("config.json"))

        // 5) ~/.gemini/jetski-standalone-oauth-token (raw JSON, unique email)
        let geminiDir = root.appendingPathComponent(".gemini", isDirectory: true)
        try fm.createDirectory(at: geminiDir, withIntermediateDirectories: true)
        let jetskiFile = geminiDir.appendingPathComponent("jetski-standalone-oauth-token")
        let standaloneJSON = try makePayloadJSON(name: "standalone", email: "standalone@example.com")
        try standaloneJSON.write(to: jetskiFile)

        // Discovery 0: default file-only mode (includeLiveKeychain: false, includeSystemKeyring: false, no live override)
        // Discovers aisw file profiles + jetski standalone cleanly with zero Keychain calls.
        let d0 = GeminiProvider.discover(
            homeDirectory: root.path,
            aiswHomeOverride: customAisw.path,
            includeLiveKeychain: false,
            includeSystemKeyring: false,
            fileManager: fm
        )
        try expect(d0.accounts.map(\.profileName) == ["acct-b64", "acct-hex", "acct-nested", "standalone"],
                   "file-only discovery should include aisw file + jetski profiles only: \(d0.accounts.map(\.profileName))")
        try expect(d0.accounts.allSatisfy { $0.source == .aiswFile || $0.source == .jetskiStandalone },
                   "file-only discovery must never include Keychain sources")
        try expect(d0.liveEmail == nil && !d0.liveMismatch,
                   "file-only discovery without live Keychain must have nil liveEmail and liveMismatch == false")
        try expect(d0.hasKeyringProfiles, "hasKeyringProfiles should still be detected from config.json")
        try expect(d0.skipped.contains { $0.profileName == "acct-keyring" && $0.reason == .systemKeyringDisabled },
                   "system_keyring profile must be skipped in file-only mode")

        // Discovery A: AISW_HOME override + config labels + api_key/system_keyring skipped + jetski union + live-only account
        let d1 = GeminiProvider.discover(
            homeDirectory: root.path,
            aiswHomeOverride: customAisw.path,
            includeLiveKeychain: false,
            includeSystemKeyring: false,
            livePayloadOverride: (email: "LiveOnly@Example.com", expiry: Date(timeIntervalSince1970: 2_000_000_000), hasRefresh: true),
            fileManager: fm
        )
        try expect(d1.aiswActiveProfile == "acct-b64", "aiswActiveProfile mismatch")
        try expect(d1.hasKeyringProfiles, "hasKeyringProfiles should be true")
        try expect(d1.liveEmail == "LiveOnly@Example.com", "liveEmail mismatch")
        try expect(d1.liveMismatch, "liveMismatch should be true when live email differs from active aisw profile")
        try expect(d1.skipped.contains { $0.profileName == "acct-apikey" && $0.reason == .apiKey },
                   "api_key profile must be skipped with .apiKey")
        try expect(d1.skipped.contains { $0.profileName == "acct-keyring" && $0.reason == .systemKeyringDisabled },
                   "system_keyring profile must be skipped when includeSystemKeyring == false")
        try expect(d1.skipped.contains { $0.profileName == "acct-macos-kc" && $0.reason == .systemKeyringDisabled },
                   "macos_keychain profile must be skipped when includeSystemKeyring == false")
        try expect(d1.skipped.first { $0.profileName == "acct-apikey" }?.duplicateOf == nil,
                   "non-duplicate skipped reason must have duplicateOf == nil")

        // Order: active first (acct-b64), then liveActive (live), then displayLabel ascending
        try expect(d1.accounts.map(\.profileName) == ["acct-b64", "live", "acct-hex", "acct-nested", "standalone"],
                   "unexpected order/union: \(d1.accounts.map(\.profileName))")
        let primary = d1.accounts[0]
        try expect(primary.displayLabel == "Primary Work", "trimmed config label should become displayLabel")
        try expect(primary.aiswProfileName == "acct-b64", "aiswProfileName should be set for aisw profile")
        try expect(primary.source == .aiswFile, "primary source should be .aiswFile")
        try expect(primary.isActive && !primary.isLiveActive, "primary active/live flags mismatch")

        let liveOnly = d1.accounts[1]
        try expect(liveOnly.source == .liveKeychain && liveOnly.isLiveActive && !liveOnly.isActive, "liveOnly flags mismatch")
        try expect(liveOnly.aiswProfileName == nil, "liveOnly must not have aiswProfileName")
        try expect(liveOnly.accountKey == "liveonly@example.com", "liveOnly accountKey mismatch")
        let liveUsage = GeminiProvider.placeholder(liveOnly)
        try expect(liveUsage.geminiSource == .liveKeychain && liveUsage.isLiveAccount, "live placeholder metadata mismatch")
        try expect(liveUsage.localizedAccountLabel(.en) == Loc.tr("gemini.profile.live", .en), "live label localization mismatch")

        let hexAcct = d1.accounts[2]
        try expect(hexAcct.displayLabel == "acct-hex", "whitespace label should fall back to profileName")
        try expect(hexAcct.accountKey == "hex@example.com", "hex envelope email mismatch")

        let nestedAcct = d1.accounts[3]
        try expect(nestedAcct.accountKey == "nested@example.com", "nested hex->b64 email mismatch")

        let standaloneAcct = d1.accounts[4]
        try expect(standaloneAcct.source == .jetskiStandalone && standaloneAcct.aiswProfileName == nil, "standalone metadata mismatch")
        let standaloneUsage = GeminiProvider.placeholder(standaloneAcct)
        try expect(standaloneUsage.localizedAccountLabel(.en) == Loc.tr("gemini.profile.standalone", .en), "standalone label localization mismatch")

        // syncFingerprint reflects metadata changes
        var mutatedPrimary = primary
        mutatedPrimary.displayLabel = "Renamed"
        try expect(mutatedPrimary.syncFingerprint != primary.syncFingerprint, "syncFingerprint must change when displayLabel changes")

        // Discovery B: livePayloadOverride matches existing non-active aisw profile -> marks isLiveActive + liveMismatch
        let d2 = GeminiProvider.discover(
            homeDirectory: root.path,
            aiswHomeOverride: customAisw.path,
            includeLiveKeychain: false,
            includeSystemKeyring: false,
            livePayloadOverride: (email: "HEX@example.com", expiry: nil, hasRefresh: false),
            fileManager: fm
        )
        try expect(d2.liveMismatch, "live email matching non-active aisw profile should set liveMismatch")
        try expect(d2.accounts.map(\.profileName) == ["acct-b64", "acct-hex", "acct-nested", "standalone"],
                   "matching live email should dedupe into acct-hex and sort right after active: \(d2.accounts.map(\.profileName))")
        try expect(d2.accounts[1].isLiveActive && d2.accounts[1].source == .aiswFile,
                   "aisw profile must win canonical over liveKeychain and gain isLiveActive")

        // Discovery C: livePayloadOverride matches active aisw profile -> liveMismatch == false
        let d3 = GeminiProvider.discover(
            homeDirectory: root.path,
            aiswHomeOverride: customAisw.path,
            includeLiveKeychain: false,
            includeSystemKeyring: false,
            livePayloadOverride: (email: "primary@example.com", expiry: nil, hasRefresh: true),
            fileManager: fm
        )
        try expect(!d3.liveMismatch, "matching active & live emails must have liveMismatch == false")
        try expect(d3.accounts[0].isActive && d3.accounts[0].isLiveActive, "active profile should also be isLiveActive")

        // Discovery D: liveKeychain beats jetskiStandalone when they share the same non-aisw email
        let d4 = GeminiProvider.discover(
            homeDirectory: root.path,
            aiswHomeOverride: customAisw.path,
            includeLiveKeychain: false,
            includeSystemKeyring: false,
            livePayloadOverride: (email: "standalone@example.com", expiry: nil, hasRefresh: true),
            fileManager: fm
        )
        let shared = d4.accounts.first { $0.accountKey == "standalone@example.com" }
        try expect(shared?.source == .liveKeychain, "liveKeychain should outrank jetskiStandalone on email tie")

        // Discovery E: jetskiStandalone sharing email with aisw profile dedupes under aisw profile
        try hexJSON.write(to: jetskiFile)
        let d5 = GeminiProvider.discover(
            homeDirectory: root.path,
            aiswHomeOverride: customAisw.path,
            includeLiveKeychain: false,
            includeSystemKeyring: false,
            fileManager: fm
        )
        try expect(d5.accounts.filter { $0.accountKey == "hex@example.com" }.count == 1, "jetski duplicate email must dedupe")
        try expect(d5.accounts.first { $0.accountKey == "hex@example.com" }?.source == .aiswFile,
                   "aiswFile must win canonical over jetskiStandalone")
    }

    private static func testGeminiUnifiedSessionSelectionAndDiscovery() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("um-agy-unified-\(UUID().uuidString)", isDirectory: true)
        let geminiDir = root.appendingPathComponent(".gemini", isDirectory: true)
        let agyCliDir = geminiDir.appendingPathComponent("antigravity-cli", isDirectory: true)
        try fm.createDirectory(at: agyCliDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        func makeTokenData(email: String, tag: String) throws -> Data {
            let obj: [String: Any] = [
                "id_token_email": email,
                "token": [
                    "access_token": "at-\(tag)",
                    "refresh_token": "rt-\(tag)",
                    "expiry": "2099-01-01T00:00:00Z",
                ],
            ]
            return try JSONSerialization.data(withJSONObject: obj)
        }

        let legacyCliFile = agyCliDir.appendingPathComponent("antigravity-oauth-token")
        let unifiedCliFile = agyCliDir.appendingPathComponent("antigravity-oauth-token-unified")
        let legacyJetskiFile = geminiDir.appendingPathComponent("jetski-standalone-oauth-token")
        let unifiedJetskiFile = geminiDir.appendingPathComponent("jetski-standalone-oauth-token-unified")
        let markerURL = geminiDir.appendingPathComponent(GeminiProvider.unifiedSessionMarkerName)

        try makeTokenData(email: "legacy-cli@example.com", tag: "lcli").write(to: legacyCliFile)
        try makeTokenData(email: "unified-cli@example.com", tag: "ucli").write(to: unifiedCliFile)

        // 1) Without marker file: always legacy, even if AGY_UNIFIED_LOGIN=true
        try expect(!GeminiProvider.isUnifiedSessionActive(homeDirectory: root.path, environment: [:], fileManager: fm),
                   "missing marker must select legacy session")
        try expect(!GeminiProvider.isUnifiedSessionActive(homeDirectory: root.path, environment: ["AGY_UNIFIED_LOGIN": "true"], fileManager: fm),
                   "AGY_UNIFIED_LOGIN=true without marker must still select legacy session")
        try expect(GeminiProvider.activeLiveKeychainAccount(homeDirectory: root.path, environment: [:], fileManager: fm) == "antigravity",
                   "legacy keychain account must be 'antigravity'")

        let legacyDiscovery = GeminiProvider.discover(
            homeDirectory: root.path,
            includeLiveKeychain: false,
            includeSystemKeyring: false,
            livePayloadOverride: (email: "live-legacy@example.com", expiry: nil, hasRefresh: true),
            environment: [:],
            fileManager: fm
        )
        try expect(legacyDiscovery.accounts.map(\.accountKey) == ["live-legacy@example.com", "legacy-cli@example.com"],
                   "legacy session must ignore unified token files: \(legacyDiscovery.accounts.map(\.accountKey))")
        let legacyLive = legacyDiscovery.accounts.first { $0.source == .liveKeychain }
        try expect(legacyLive?.secretPath == "keychain://gemini/antigravity",
                   "legacy live secretPath mismatch: \(legacyLive?.secretPath ?? "nil")")

        // 2) Directory or symlink at marker path must be rejected (fail-closed to legacy)
        try fm.createDirectory(at: markerURL, withIntermediateDirectories: true)
        try expect(!GeminiProvider.isUnifiedSessionActive(homeDirectory: root.path, environment: [:], fileManager: fm),
                   "directory marker must be rejected")
        try fm.removeItem(at: markerURL)

        let outsideTarget = root.appendingPathComponent("fake-marker")
        try Data().write(to: outsideTarget)
        try fm.createSymbolicLink(at: markerURL, withDestinationURL: outsideTarget)
        try expect(!GeminiProvider.isUnifiedSessionActive(homeDirectory: root.path, environment: [:], fileManager: fm),
                   "symlink marker must be rejected")
        try fm.removeItem(at: markerURL)

        // 3) Regular 0-byte marker file activates unified session by default and for truthy flags
        try Data().write(to: markerURL)
        for flag in ["", "true", "1", "on", "  TRUE  "] {
            let env = flag.isEmpty ? [String: String]() : ["AGY_UNIFIED_LOGIN": flag]
            try expect(GeminiProvider.isUnifiedSessionActive(homeDirectory: root.path, environment: env, fileManager: fm),
                       "marker with flag '\(flag)' must select unified session")
            try expect(GeminiProvider.activeLiveKeychainAccount(homeDirectory: root.path, environment: env, fileManager: fm) == "antigravity-unified",
                       "unified keychain account must be 'antigravity-unified'")
        }
        for disabledFlag in ["false", "0", "off"] {
            let env = ["AGY_UNIFIED_LOGIN": disabledFlag]
            try expect(!GeminiProvider.isUnifiedSessionActive(homeDirectory: root.path, environment: env, fileManager: fm),
                       "explicit AGY_UNIFIED_LOGIN='\(disabledFlag)' must select legacy session")
            try expect(GeminiProvider.activeLiveKeychainAccount(homeDirectory: root.path, environment: env, fileManager: fm) == "antigravity",
                       "disabled unified flag must revert to 'antigravity'")
        }

        // effectiveEnvironment(isolateCliSlot: true) must force AGY_UNIFIED_LOGIN=0 and legacy slot even when caller sets 1
        let isolatedEnv = GeminiProvider.effectiveEnvironment(base: ["AGY_UNIFIED_LOGIN": "1"], isolateCliSlot: true)
        try expect(isolatedEnv["AGY_UNIFIED_LOGIN"] == "0", "isolateCliSlot=true must force AGY_UNIFIED_LOGIN=0")
        try expect(!GeminiProvider.isUnifiedSessionActive(homeDirectory: root.path, environment: isolatedEnv, fileManager: fm),
                   "isolateCliSlot=true must select legacy session even with unified marker")
        try expect(GeminiProvider.activeLiveKeychainAccount(homeDirectory: root.path, environment: isolatedEnv, fileManager: fm) == "antigravity",
                   "isolateCliSlot=true must target legacy keychain slot 'antigravity'")
        let preservedEnv = GeminiProvider.effectiveEnvironment(base: ["AGY_UNIFIED_LOGIN": "1"], isolateCliSlot: false)
        try expect(preservedEnv["AGY_UNIFIED_LOGIN"] == "1", "isolateCliSlot=false must preserve caller AGY_UNIFIED_LOGIN")

        // 4) Unified discovery reads only unified token files and never falls back to stale legacy files
        try makeTokenData(email: "legacy-jetski@example.com", tag: "ljetski").write(to: legacyJetskiFile)
        let unifiedDiscovery = GeminiProvider.discover(
            homeDirectory: root.path,
            includeLiveKeychain: false,
            includeSystemKeyring: false,
            livePayloadOverride: (email: "live-unified@example.com", expiry: nil, hasRefresh: true),
            environment: [:],
            fileManager: fm
        )
        try expect(unifiedDiscovery.accounts.map(\.accountKey) == ["live-unified@example.com", "unified-cli@example.com"],
                   "unified session must isolate from legacy token files: \(unifiedDiscovery.accounts.map(\.accountKey))")
        let unifiedLive = unifiedDiscovery.accounts.first { $0.source == .liveKeychain }
        try expect(unifiedLive?.secretPath == "keychain://gemini/antigravity-unified",
                   "unified live secretPath mismatch: \(unifiedLive?.secretPath ?? "nil")")

        // 5) Explicit AGY_UNIFIED_LOGIN=false with marker present switches back to legacy files & keychain slot
        let forcedLegacy = GeminiProvider.discover(
            homeDirectory: root.path,
            includeLiveKeychain: false,
            includeSystemKeyring: false,
            livePayloadOverride: (email: "live-forced@example.com", expiry: nil, hasRefresh: true),
            environment: ["AGY_UNIFIED_LOGIN": "false"],
            fileManager: fm
        )
        try expect(forcedLegacy.accounts.contains { $0.accountKey == "legacy-cli@example.com" },
                   "forced legacy must read legacy CLI token file")
        try expect(!forcedLegacy.accounts.contains { $0.accountKey == "unified-cli@example.com" },
                   "forced legacy must ignore unified CLI token file")
        try expect(forcedLegacy.accounts.first { $0.source == .liveKeychain }?.secretPath == "keychain://gemini/antigravity",
                   "forced legacy must use 'keychain://gemini/antigravity'")

        // 6) Symlinked unified token file must be rejected
        try fm.removeItem(at: unifiedCliFile)
        try fm.createSymbolicLink(at: unifiedCliFile, withDestinationURL: legacyCliFile)
        try makeTokenData(email: "unified-jetski@example.com", tag: "ujetski").write(to: unifiedJetskiFile)
        let symlinkSafeDiscovery = GeminiProvider.discover(
            homeDirectory: root.path,
            includeLiveKeychain: false,
            includeSystemKeyring: false,
            environment: [:],
            fileManager: fm
        )
        try expect(symlinkSafeDiscovery.accounts.map(\.accountKey) == ["unified-jetski@example.com"],
                   "symlinked token file must be rejected while valid unified jetski file is accepted: \(symlinkSafeDiscovery.accounts.map(\.accountKey))")
    }

    private static func testGeminiUnifiedOAuthClientRefresh() throws {
        // 1) decodeAntigravityPayload extracts strict JSON boolean `unified`
        let unifiedTrue = try GeminiProvider.decodeAntigravityPayload(Data("""
        {"auth_method":"consumer","id_token_email":"u@example.com","unified":true,"token":{"access_token":"at","refresh_token":"rt"}}
        """.utf8))
        try expect(unifiedTrue.creds.isUnified == true, "unified:true must decode to isUnified == true")

        let unifiedFalse = try GeminiProvider.decodeAntigravityPayload(Data("""
        {"id_token_email":"l@example.com","unified":false,"token":{"access_token":"at","refresh_token":"rt"}}
        """.utf8))
        try expect(unifiedFalse.creds.isUnified == false, "unified:false must decode to isUnified == false")

        let unifiedOmitted = try GeminiProvider.decodeAntigravityPayload(Data("""
        {"id_token_email":"o@example.com","token":{"access_token":"at","refresh_token":"rt"}}
        """.utf8))
        try expect(unifiedOmitted.creds.isUnified == nil, "omitted unified must decode to nil")

        let unifiedNonBoolNumber = try GeminiProvider.decodeAntigravityPayload(Data("""
        {"id_token_email":"n@example.com","unified":42,"token":{"access_token":"at","refresh_token":"rt"}}
        """.utf8))
        try expect(unifiedNonBoolNumber.creds.isUnified == nil, "numeric unified field must be rejected as nil")

        // 2) secretPathImpliesUnified recognizes unified keychain slot and `-unified` token files only
        try expect(GeminiProvider.secretPathImpliesUnified("keychain://gemini/antigravity-unified"),
                   "unified keychain path must imply unified")
        try expect(!GeminiProvider.secretPathImpliesUnified("keychain://gemini/antigravity"),
                   "legacy keychain path must not imply unified")
        try expect(GeminiProvider.secretPathImpliesUnified("/tmp/.gemini/antigravity-cli/antigravity-oauth-token-unified"),
                   "CLI unified token path must imply unified")
        try expect(GeminiProvider.secretPathImpliesUnified("/tmp/.gemini/jetski-standalone-oauth-token-unified"),
                   "jetski unified token path must imply unified")
        try expect(!GeminiProvider.secretPathImpliesUnified("/tmp/.gemini/jetski-standalone-oauth-token"),
                   "legacy jetski token path must not imply unified")
        try expect(!GeminiProvider.secretPathImpliesUnified("/tmp/.aisw/profiles/antigravity/cpn565/keyring-secret.json"),
                   "generic aisw keyring-secret.json path must rely on JSON unified flag")

        // 3) oauthClientsForRefresh ordering & placeholder filtering
        let mockLegacy = GeminiProvider.OAuthClient(clientID: "mock-legacy-cid", clientSecret: "mock-legacy-sec", isUnified: false)
        let mockUnified = GeminiProvider.OAuthClient(clientID: "mock-unified-cid", clientSecret: "mock-unified-sec", isUnified: true)
        let placeholderUnified = GeminiProvider.OAuthClient(
            clientID: "YOUR_ANTIGRAVITY_UNIFIED_OAUTH_CLIENT_ID.apps.googleusercontent.com",
            clientSecret: "YOUR_ANTIGRAVITY_UNIFIED_OAUTH_CLIENT_SECRET",
            isUnified: true
        )
        let placeholderLegacy = GeminiProvider.OAuthClient(
            clientID: "YOUR_ANTIGRAVITY_OAUTH_CLIENT_ID.apps.googleusercontent.com",
            clientSecret: "YOUR_ANTIGRAVITY_OAUTH_CLIENT_SECRET",
            isUnified: false
        )

        try expect(GeminiProvider.oauthClientsForRefresh(prefersUnified: true, legacyClient: mockLegacy, unifiedClient: mockUnified) == [mockUnified, mockLegacy],
                   "prefersUnified:true must order unified before legacy")
        try expect(GeminiProvider.oauthClientsForRefresh(prefersUnified: false, legacyClient: mockLegacy, unifiedClient: mockUnified) == [mockLegacy, mockUnified],
                   "prefersUnified:false must order legacy before unified")
        try expect(GeminiProvider.oauthClientsForRefresh(prefersUnified: true, legacyClient: mockLegacy, unifiedClient: placeholderUnified) == [mockLegacy],
                   "unconfigured unified placeholder must skip directly to configured legacy client")
        try expect(GeminiProvider.oauthClientsForRefresh(prefersUnified: false, legacyClient: placeholderLegacy, unifiedClient: placeholderUnified) == [placeholderLegacy],
                   "double-placeholder CI build must emit single primary candidate without duplicate retry")

        // 4) Direct unified refresh succeeds in 1 POST
        let unifiedCalls = LockedCounter()
        let directUnified = try runAsync {
            try await GeminiProvider.refreshToken(
                "rt-unified",
                prefersUnified: true,
                legacyClient: mockLegacy,
                unifiedClient: mockUnified,
                postForm: { _, form in
                    unifiedCalls.increment()
                    guard form["client_id"] == "mock-unified-cid",
                          form["client_secret"] == "mock-unified-sec" else {
                        return (401, Data(#"{"error":"unauthorized_client"}"#.utf8))
                    }
                    return (200, Data(#"{"access_token":"at-new-unified","expires_in":3600}"#.utf8))
                }
            )
        }
        try expect(unifiedCalls.value == 1 && directUnified.accessToken == "at-new-unified" && directUnified.usedUnifiedClient,
                   "direct unified refresh must succeed on 1st call and report usedUnifiedClient=true")

        // 5) Fallback on HTTP 401 unauthorized_client (e.g. untagged unified token tried against legacy first)
        let fallbackCalls = LockedCounter()
        let rescuedUnified = try runAsync {
            try await GeminiProvider.refreshToken(
                "rt-untagged-unified",
                prefersUnified: false,
                legacyClient: mockLegacy,
                unifiedClient: mockUnified,
                postForm: { _, form in
                    let step = fallbackCalls.increment()
                    if step == 1 {
                        guard form["client_id"] == "mock-legacy-cid" else {
                            return (500, Data("wrong primary client".utf8))
                        }
                        return (401, Data(#"{"error":"unauthorized_client","error_description":"Unauthorized"}"#.utf8))
                    }
                    guard form["client_id"] == "mock-unified-cid" else {
                        return (500, Data("wrong fallback client".utf8))
                    }
                    return (200, Data(#"{"access_token":"at-rescued-unified","expires_in":3599}"#.utf8))
                }
            )
        }
        try expect(fallbackCalls.value == 2 && rescuedUnified.accessToken == "at-rescued-unified" && rescuedUnified.usedUnifiedClient,
                   "unauthorized_client on legacy must fall back once to unified and report usedUnifiedClient=true")

        // 6) Revoked token (HTTP 400 invalid_grant) must NOT retry alternate client
        let invalidGrantCalls = LockedCounter()
        var got400 = false
        do {
            _ = try runAsync {
                try await GeminiProvider.refreshToken(
                    "rt-revoked",
                    prefersUnified: true,
                    legacyClient: mockLegacy,
                    unifiedClient: mockUnified,
                    postForm: { _, _ in
                        invalidGrantCalls.increment()
                        return (400, Data(#"{"error":"invalid_grant","error_description":"Token has been expired or revoked."}"#.utf8))
                    }
                )
            }
        } catch ProviderError.http(400) {
            got400 = true
        }
        try expect(got400 && invalidGrantCalls.value == 1,
                   "invalid_grant must throw http(400) immediately without retrying alternate OAuth client")
    }

    private static func testAiswSwitchValidationAndRunner() throws {
        try expect(GeminiProvider.isValidAiswProfileName("profile12345"), "alphanumeric profile name valid")
        try expect(GeminiProvider.isValidAiswProfileName("work_1-test"), "underscore/hyphen profile name valid")
        try expect(!GeminiProvider.isValidAiswProfileName(""), "empty profile name invalid")
        try expect(!GeminiProvider.isValidAiswProfileName("-flag"), "leading dash profile name invalid")
        try expect(!GeminiProvider.isValidAiswProfileName("../etc"), "path traversal invalid")
        try expect(!GeminiProvider.isValidAiswProfileName("a b"), "space in profile name invalid")
        try expect(!GeminiProvider.isValidAiswProfileName(String(repeating: "a", count: 65)), ">64 char profile name invalid")
        try expect(GeminiProvider.isValidAiswProfileName(String(repeating: "a", count: 64)), "64 char profile name valid")

        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("um-aisw-bin-\(UUID().uuidString)", isDirectory: true)
        let localBin = root.appendingPathComponent(".local/bin", isDirectory: true)
        try fm.createDirectory(at: localBin, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let mockAisw = localBin.appendingPathComponent("aisw")
        let logFile = root.appendingPathComponent("switch.log")
        let script = """
        #!/bin/sh
        if [ "$3" = "fail_profile" ]; then
            echo '{"error":"profile not found"}'
            exit 2
        fi
        if [ "$3" = "slow_profile" ]; then
            exec sleep 5
        fi
        printf '%s|%s|%s' "$AISW_HOME" "${AGY_UNIFIED_LOGIN:-<unset>}" "$*" > "\(logFile.path)"
        echo '{"ok":true}'
        exit 0
        """
        try script.write(to: mockAisw, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockAisw.path)

        let foundBin = GeminiProvider.aiswBinaryPath(homeDirectory: root.path, environment: ["PATH": ""], fileManager: fm)
        try expect(foundBin == mockAisw.path, "aiswBinaryPath should locate ~/.local/bin/aisw, got \(foundBin ?? "nil")")

        // Validation error
        var sawInvalid = false
        do {
            try runAsync {
                try await GeminiProvider.runAiswSwitch(profileName: "../bad", binaryPath: mockAisw.path, timeoutSeconds: 2)
            }
        } catch GeminiProvider.AiswSwitchError.invalidProfileName {
            sawInvalid = true
        }
        try expect(sawInvalid, "invalid profile name must throw invalidProfileName")

        // Non-zero exit extracts JSON error message
        var sawFailDetail = false
        do {
            try runAsync {
                try await GeminiProvider.runAiswSwitch(profileName: "fail_profile", binaryPath: mockAisw.path, timeoutSeconds: 2)
            }
        } catch let err as GeminiProvider.AiswSwitchError {
            if case .commandFailed(_, let status, let detail) = err, status == 2, detail.contains("profile not found") {
                sawFailDetail = true
            }
        }
        try expect(sawFailDetail, "non-zero exit should throw commandFailed with JSON detail")

        // Timeout kills hung child promptly
        let timeoutStart = Date()
        var sawTimeout = false
        do {
            try runAsync {
                try await GeminiProvider.runAiswSwitch(profileName: "slow_profile", binaryPath: mockAisw.path, timeoutSeconds: 0.25)
            }
        } catch GeminiProvider.AiswSwitchError.timeout {
            sawTimeout = true
        }
        let timeoutElapsed = Date().timeIntervalSince(timeoutStart)
        try expect(sawTimeout, "hung aisw process should time out cleanly")
        try expect(timeoutElapsed < 2.0, "timeout should return promptly (<2s), took \(String(format: "%.2f", timeoutElapsed))s")

        // Success forwards args and AISW_HOME (preserving caller AGY_UNIFIED_LOGIN when isolateCliSlot=false)
        let fakeAiswHome = root.appendingPathComponent("env-aisw").path
        try runAsync {
            try await GeminiProvider.runAiswSwitch(
                profileName: "good_acct",
                aiswHomeOverride: fakeAiswHome,
                isolateCliSlot: false,
                baseEnvironment: ["PATH": "/usr/bin:/bin"],
                binaryPath: mockAisw.path,
                timeoutSeconds: 2
            )
        }
        let logged = try String(contentsOf: logFile, encoding: .utf8)
        try expect(logged == "\(fakeAiswHome)|<unset>|use antigravity good_acct --non-interactive --json",
                   "unexpected aisw invocation log: \(logged)")

        // isolateCliSlot=true injects AGY_UNIFIED_LOGIN=0 even if caller environment had AGY_UNIFIED_LOGIN=1
        try runAsync {
            try await GeminiProvider.runAiswSwitch(
                profileName: "good_acct",
                aiswHomeOverride: fakeAiswHome,
                isolateCliSlot: true,
                baseEnvironment: ["PATH": "/usr/bin:/bin", "AGY_UNIFIED_LOGIN": "1"],
                binaryPath: mockAisw.path,
                timeoutSeconds: 2
            )
        }
        let isolatedLogged = try String(contentsOf: logFile, encoding: .utf8)
        try expect(isolatedLogged == "\(fakeAiswHome)|0|use antigravity good_acct --non-interactive --json",
                   "unexpected isolated aisw invocation log: \(isolatedLogged)")
    }

    private static func openFDCount() -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
    }

    private static func testAiswWatcherDebounceAndCleanup() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("um-watcher-\(UUID().uuidString)", isDirectory: true)
        let aiswHome = root.appendingPathComponent(".aisw", isDirectory: true)
        let agyRoot = aiswHome.appendingPathComponent("profiles/antigravity", isDirectory: true)
        let acct1 = agyRoot.appendingPathComponent("acct1", isDirectory: true)
        let geminiHome = root.appendingPathComponent(".gemini", isDirectory: true)
        try fm.createDirectory(at: acct1, withIntermediateDirectories: true)
        try fm.createDirectory(at: geminiHome, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let cli = geminiHome.appendingPathComponent("antigravity-cli", isDirectory: true)
        try fm.createDirectory(at: cli, withIntermediateDirectories: true)
        let cliToken = cli.appendingPathComponent("antigravity-oauth-token")
        try Data("v0".utf8).write(to: cliToken)
        try Data("v0".utf8).write(to: acct1.appendingPathComponent("keyring-secret.json"))
        try Data("{}".utf8).write(to: aiswHome.appendingPathComponent("config.json"))
        let baselineFDs = openFDCount()
        let hits = LockedCounter()
        let eventSem = DispatchSemaphore(value: 0)

        let watcher = AiswWatcher(
            aiswHome: aiswHome.path,
            geminiHome: geminiHome.path,
            debounceSeconds: 0.15,
            onChange: {
                hits.increment()
                eventSem.signal()
            }
        )
        watcher.start()
        defer { watcher.stop() }

        let initialWatched = watcher.watchedPathCountForTest
        try expect(initialWatched >= 5, "expected >=5 watched dirs (aisw, profiles, antigravity, acct1, gemini), got \(initialWatched)")

        // Burst: atomic rename onto config.json + write inside acct1 -> debounced to a single callback
        let tmpCfg = aiswHome.appendingPathComponent("config.json.tmp")
        let cfg = aiswHome.appendingPathComponent("config.json")
        try Data(#"{"version":2,"active":{"antigravity":"acct1"}}"#.utf8).write(to: tmpCfg)
        try expect(Darwin.rename(tmpCfg.path, cfg.path) == 0, "atomic rename config.json failed")
        try Data("v1".utf8).write(to: acct1.appendingPathComponent("keyring-secret.json"))
        try Data("v2".utf8).write(to: acct1.appendingPathComponent("keyring-secret.json"))

        try expect(eventSem.wait(timeout: .now() + 2.0) == .success, "AiswWatcher did not fire after config.json atomic rename")
        // Brief settle window to confirm burst was coalesced into 1 callback
        Thread.sleep(forTimeInterval: 0.25)
        try expect(hits.value == 1, "burst should debounce into 1 callback, got \(hits.value)")

        // Only the file changes. Its parent directory remains untouched.
        for file in [cliToken, cfg, acct1.appendingPathComponent("keyring-secret.json")] {
            let stream = try FileHandle(forWritingTo: file)
            try stream.write(contentsOf: Data("v3".utf8))
            try stream.close()
            try expect(eventSem.wait(timeout: .now() + 2) == .success, "missed in-place edit of \(file.lastPathComponent)")
        }

        // Add new profile subdir -> watcher must re-arm and fire
        let acct2 = agyRoot.appendingPathComponent("acct2", isDirectory: true)
        try fm.createDirectory(at: acct2, withIntermediateDirectories: true)
        try expect(eventSem.wait(timeout: .now() + 2.0) == .success, "AiswWatcher did not fire for new profile subdir")
        try expect(watcher.watchedPathCountForTest == initialWatched + 1,
                   "AiswWatcher should re-arm new profile subdir: expected \(initialWatched + 1), got \(watcher.watchedPathCountForTest)")

        // Writing inside newly armed acct2 should also trigger callback
        try Data("new-secret".utf8).write(to: acct2.appendingPathComponent("keyring-secret.json"))
        try expect(eventSem.wait(timeout: .now() + 2.0) == .success, "AiswWatcher did not fire for write inside newly armed subdir")

        watcher.stop()
        try expect(watcher.watchedPathCountForTest == 0, "watcher.stop() must clear all watched paths")
        let afterFDs = openFDCount()
        if baselineFDs > 0 && afterFDs > 0 {
            try expect(afterFDs <= baselineFDs + 1, "FD leak after AiswWatcher.stop(): baseline=\(baselineFDs), after=\(afterFDs)")
        }
    }

    private static func writeAiswActive(home: URL, name: String) throws {
        let dir = home.appendingPathComponent(".aisw", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let obj: [String: Any] = ["version": 2, "active": ["antigravity": name]]
        let data = try JSONSerialization.data(withJSONObject: obj)
        try data.write(to: dir.appendingPathComponent("config.json"))
    }

    private static func writeFakeAgyProfile(home: URL, name: String, email: String?, modified: Date) throws {
        let dir = home.appendingPathComponent(".aisw/profiles/antigravity/\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let token: [String: Any] = [
            "access_token": "at-\(name)",
            "token_type": "Bearer",
            "refresh_token": "rt-\(name)",
            "expiry": "2020-01-01T00:00:00Z",
        ]
        var obj: [String: Any] = ["token": token, "auth_method": "consumer"]
        if let email { obj["id_token_email"] = email }
        let json = try JSONSerialization.data(withJSONObject: obj)
        let text = "go-keyring-base64:" + json.base64EncodedString()
        let secret = dir.appendingPathComponent("keyring-secret.json")
        try text.write(to: secret, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: modified, .posixPermissions: 0o600],
            ofItemAtPath: secret.path
        )
    }

    private static func testGeminiModelsParsing() throws {
        // 官方 retrieveUserQuotaSummary 形狀（與 Antigravity Model Quota UI 一致）
        let summary = Data("""
        {
          "groups": [
            {
              "displayName": "Gemini Models",
              "description": "Models within this group: Gemini Flash, Gemini Pro",
              "buckets": [
                {
                  "bucketId": "gemini-weekly",
                  "displayName": "Weekly Limit",
                  "window": "weekly",
                  "resetTime": "2026-07-29T02:58:22Z",
                  "remainingFraction": 0.8560178
                },
                {
                  "bucketId": "gemini-5h",
                  "displayName": "Five Hour Limit",
                  "window": "5h",
                  "resetTime": "2026-07-25T11:29:45Z",
                  "remainingFraction": 0.203997
                }
              ]
            },
            {
              "displayName": "Claude and GPT models",
              "description": "Models within this group: Claude Opus, Claude Sonnet, GPT-OSS",
              "buckets": [
                {
                  "bucketId": "3p-weekly",
                  "displayName": "Weekly Limit",
                  "window": "weekly",
                  "resetTime": "2026-08-01T06:16:39Z",
                  "remainingFraction": 0.76366746
                },
                {
                  "bucketId": "3p-5h",
                  "displayName": "Five Hour Limit",
                  "window": "5h",
                  "resetTime": "2026-07-25T11:16:39Z",
                  "remainingFraction": 0.3064544
                }
              ]
            },
            {
              "displayName": "Gemini 4 Argon",
              "description": "Separate weekly Argon quota",
              "buckets": [
                {
                  "bucketId": "gemini-argon-wtu-weekly",
                  "displayName": "Gemini 4 Argon Weekly Limit",
                  "window": "weekly",
                  "resetTime": "2026-10-24T01:22:20Z",
                  "remainingFraction": 0.8049512
                }
              ]
            }
          ]
        }
        """.utf8)
        let usage = try GeminiProvider.parseQuotaSummaryResponse(summary)
        try expect(usage.provider == .gemini, "Gemini provider mismatch")
        try expect(usage.plan == "Antigravity", "Gemini plan mismatch")
        // 與 Codex/Claude 一致：每組先 5h 再週
        try expect(usage.buckets.map(\.key) == [
            "gemini.5h", "gemini.week", "argon.week", "partner.5h", "partner.week",
        ], "Gemini summary keys mismatch: \(usage.buckets.map(\.key))")
        try expect(usage.buckets.map(\.label) == [
            "gemini.bucket.gemini.5h", "gemini.bucket.gemini.week",
            "gemini.bucket.argon.week",
            "gemini.bucket.partner.5h", "gemini.bucket.partner.week",
        ], "Gemini summary labels mismatch")
        try expect(Int(usage.buckets[0].usedPercent.rounded()) == 80, "Gemini 5h used% (1-0.204)")
        try expect(Int(usage.buckets[1].usedPercent.rounded()) == 14, "Gemini week used% (1-0.856)")
        try expect(Int(usage.buckets[2].usedPercent.rounded()) == 20, "Argon week used% (1-0.805); must not merge into Gemini")
        try expect(Int(usage.buckets[3].usedPercent.rounded()) == 69, "Partner 5h used%")
        try expect(Int(usage.buckets[4].usedPercent.rounded()) == 24, "Partner week used%")
        try expect(usage.buckets.allSatisfy(\.defaultOn), "Gemini buckets should default on")

        // 退回路徑：fetchAvailableModels 歸兩池
        let fiveHourReset = Date.toISOString(Date().addingTimeInterval(3 * 3600), fractional: false)
        let modelsData = Data("""
        {
          "models": {
            "gemini-3-flash": {
              "displayName": "Gemini 3 Flash",
              "modelProvider": "MODEL_PROVIDER_GOOGLE",
              "apiProvider": "API_PROVIDER_GOOGLE_GEMINI",
              "quotaInfo": {"remainingFraction": 0.25, "resetTime": "\(fiveHourReset)"}
            },
            "claude-opus-4-6-thinking": {
              "displayName": "Claude Opus 4.6",
              "modelProvider": "MODEL_PROVIDER_ANTHROPIC",
              "apiProvider": "API_PROVIDER_ANTHROPIC_VERTEX",
              "quotaInfo": {"remainingFraction": 0.40, "resetTime": "\(fiveHourReset)"}
            },
            "tab_flash_lite_preview": {
              "displayName": "Tab",
              "modelProvider": "MODEL_PROVIDER_GOOGLE",
              "quotaInfo": {"remainingFraction": 1.0}
            }
          }
        }
        """.utf8)
        let fallback = try GeminiProvider.parseModelsResponse(modelsData)
        try expect(fallback.buckets.map(\.key) == ["gemini.5h", "partner.5h"],
                   "Gemini models fallback keys: \(fallback.buckets.map(\.key))")
        try expect(Int(fallback.buckets[0].usedPercent.rounded()) == 75, "fallback gemini %")
        try expect(Int(fallback.buckets[1].usedPercent.rounded()) == 60, "fallback partner %")

        // AICode routing: X-Aicode-Account-Track header & fetchQuotaStatus quotaSummary/refreshWindowLabel schema
        let defaultHdrs = GeminiProvider.authHeaders("tok-1")
        try expect(defaultHdrs["X-Aicode-Account-Track"] == "consumer",
                   "default X-Aicode-Account-Track must be 'consumer'")
        try expect(defaultHdrs["User-Agent"]?.contains("auth_method=consumer") == true,
                   "default User-Agent must include auth_method=consumer")
        let oauthFallbackHdrs = GeminiProvider.authHeaders("tok-2", authMethod: "o_auth")
        try expect(oauthFallbackHdrs["X-Aicode-Account-Track"] == "consumer",
                   "aisw 'o_auth' authMethod must normalize to 'consumer'")
        let bizHdrs = GeminiProvider.authHeaders("tok-3", authMethod: "business")
        try expect(bizHdrs["X-Aicode-Account-Track"] == "business",
                   "explicit business track must be preserved")
        try expect(bizHdrs["User-Agent"]?.contains("auth_method=business") == true,
                   "business User-Agent must include auth_method=business")

        let credData = Data("""
        {"auth_method":"consumer","id_token_email":"u@example.com","token":{"access_token":"at","refresh_token":"rt"}}
        """.utf8)
        let decodedPayload = try GeminiProvider.decodeAntigravityPayload(credData)
        try expect(decodedPayload.creds.authMethod == "consumer", "decodeAntigravityPayload must capture auth_method")

        let aicodeQuotaStatus = Data("""
        {
          "quotaSummary": {
            "groups": [
              {
                "displayName": "Gemini Models",
                "buckets": [
                  {"bucketId": "gemini-weekly", "refreshWindowLabel": "weekly", "remainingFraction": 0.82, "resetTime": "2026-12-27T01:08:43Z"},
                  {"bucketId": "gemini-5h", "refreshWindowLabel": "5h", "remainingFraction": 0.36, "resetTime": "2026-12-20T15:10:15Z"}
                ]
              },
              {
                "displayName": "Claude and GPT models",
                "buckets": [
                  {"bucketId": "3p-weekly", "refreshWindowLabel": "weekly", "remainingFraction": 0.14, "resetTime": "2026-12-20T13:37:44Z"},
                  {"bucketId": "3p-5h", "refreshWindowLabel": "5h", "remainingFraction": 1.0}
                ]
              }
            ]
          }
        }
        """.utf8)
        let aicodeUsage = try GeminiProvider.parseQuotaSummaryResponse(aicodeQuotaStatus)
        try expect(aicodeUsage.buckets.map(\.key) == ["gemini.5h", "gemini.week", "partner.5h", "partner.week"],
                   "AICode fetchQuotaStatus keys mismatch: \(aicodeUsage.buckets.map(\.key))")
        try expect(Int(aicodeUsage.buckets[0].usedPercent.rounded()) == 64, "AICode Gemini 5h used%")
        try expect(Int(aicodeUsage.buckets[1].usedPercent.rounded()) == 18, "AICode Gemini week used%")
        try expect(Int(aicodeUsage.buckets[2].usedPercent.rounded()) == 0, "AICode Partner 5h used%")
        try expect(Int(aicodeUsage.buckets[3].usedPercent.rounded()) == 86, "AICode Partner week used%")
    }

    private static func testGrokBillingParsing() throws {
        let data = Data("""
        {
          "config": {
            "currentPeriod": {
              "type": "USAGE_PERIOD_TYPE_WEEKLY",
              "start": "2026-07-07T09:45:40.978386+00:00",
              "end": "2026-07-14T09:45:40.978386+00:00"
            },
            "creditUsagePercent": 23.0,
            "productUsage": [
              {"product": "GrokChat", "usagePercent": 12.0},
              {"product": "GrokBuild", "usagePercent": 7.0},
              {"product": "GrokImagine", "usagePercent": 4.0},
              {"product": "Other", "usagePercent": 2.0},
              {"product": "GrokPlugins"}
            ],
            "isUnifiedBillingUser": true
          }
        }
        """.utf8)
        let usage = try GrokProvider.parseBillingResponse(data)

        try expect(usage.provider == .grok, "Grok provider mismatch")
        try expect(usage.plan == "SuperGrok", "Grok plan mismatch")
        // GrokPlugins 省略 usagePercent → 0%，仍入 bucket（defaultOff）
        try expect(usage.buckets.map(\.key) == ["week", "chat", "build", "imagine", "other", "plugins"],
                   "Grok buckets mismatch")
        try expect(Int(usage.buckets[0].usedPercent) == 23, "Grok total percent mismatch")
        try expect(Int(usage.buckets[1].usedPercent) == 12, "Grok chat percent mismatch")
        try expect(Int(usage.buckets[2].usedPercent) == 7, "Grok build percent mismatch")
        try expect(Int(usage.buckets[3].usedPercent) == 4, "Grok imagine percent mismatch")
        try expect(Int(usage.buckets[4].usedPercent) == 2, "Grok other percent mismatch")
        try expect(usage.buckets[4].label == "grok.other", "Grok other label key mismatch")
        try expect(usage.buckets[4].defaultOn == false, "Grok other should default off")
        try expect(usage.buckets[0].windowSeconds == 7 * 86_400, "Grok week windowSeconds mismatch")
        try expect(usage.buckets[1].windowSeconds == 7 * 86_400, "Grok sub-bucket matching week reset should inherit 7d window")
        try expect(usage.buckets[5].usedPercent == 0, "Grok plugins missing % → 0")
        try expect(usage.buckets[0].resetsAt != nil, "Grok reset date missing")

        // 別名相容:API 若回 GrokOther 也應對到 other
        let alias = Data("""
        {
          "config": {
            "creditUsagePercent": 10.0,
            "productUsage": [
              {"product": "GrokOther", "usagePercent": 3.0}
            ]
          }
        }
        """.utf8)
        let aliased = try GrokProvider.parseBillingResponse(alias)
        try expect(aliased.buckets.map(\.key) == ["week", "other"], "GrokOther alias keys mismatch")
        try expect(Int(aliased.buckets[1].usedPercent) == 3, "GrokOther alias percent mismatch")

        // 產品省略 usagePercent；嵌套 config
        let sparse = Data("""
        {
          "config": {
            "creditUsagePercent": 1.0,
            "currentPeriod": {
              "type": "USAGE_PERIOD_TYPE_WEEKLY",
              "end": "2026-07-21T09:45:40.978386+00:00"
            },
            "productUsage": [
              {"product": "GrokBuild", "usagePercent": 1.0},
              {"product": "GrokChat"}
            ],
            "isUnifiedBillingUser": true
          }
        }
        """.utf8)
        let sparseUsage = try GrokProvider.parseBillingResponse(sparse)
        try expect(sparseUsage.buckets.contains(where: { $0.key == "chat" && $0.usedPercent == 0 }),
                   "GrokChat missing usagePercent → 0")
        try expect(Int(sparseUsage.buckets.first(where: { $0.key == "week" })?.usedPercent ?? -1) == 1,
                   "nested config total percent")

        // API 空殼 null：仍顯示週 0%，不當 API 錯誤
        let nullShell = Data("""
        {
          "creditUsagePercent": null,
          "productUsage": null,
          "currentPeriod": {
            "type": "USAGE_PERIOD_TYPE_WEEKLY",
            "end": "2026-07-21T09:45:40.978386+00:00"
          },
          "isUnifiedBillingUser": true
        }
        """.utf8)
        let nullUsage = try GrokProvider.parseBillingResponse(nullShell)
        try expect(nullUsage.buckets.count == 1 && nullUsage.buckets[0].key == "week",
                   "null credits with period → week bucket")
        try expect(nullUsage.buckets[0].usedPercent == 0, "null credits → 0%")
        try expect(nullUsage.plan == "SuperGrok", "null shell still SuperGrok")
    }

    private static func testGrokBotCacheParsing() throws {
        try expect(GrokBotProvider.encodePersistenceKey("foobar") == "mzxw6ytboi",
                   "base32 encode mismatch")
        try expect(GrokBotProvider.decodePersistenceKey("MZXW6YTBOI======") == "foobar",
                   "base32 decode mismatch")
        let round = "sand.client.slice.account.grok%7Cuser_test.weekly-usage.cache"
        try expect(GrokBotProvider.decodePersistenceKey(GrokBotProvider.encodePersistenceKey(round)) == round,
                   "base32 round-trip mismatch")

        let data = Data("""
        {
          "schemaVersion": 2,
          "value": {
            "kind": "present",
            "selectedTeamId": null,
            "reading": {
              "usage": {
                "percentUsed": 10.855592,
                "nextResetMs": 1793805181986,
                "isSandTrial": false,
                "grokPlanLabel": "SuperGrok"
              },
              "readAtMs": 1793717618728
            },
            "expiresAtMs": 1
          }
        }
        """.utf8)
        let snap = try GrokBotProvider.parseWeeklyCache(data)
        try expect(snap.usage.provider == .grokBot, "Grok Bot provider mismatch")
        try expect(snap.usage.plan == "SuperGrok", "Grok Bot plan mismatch")
        try expect(snap.usage.buckets.map(\.key) == ["week"], "Grok Bot buckets mismatch")
        try expect(snap.usage.buckets[0].label == "win.week", "Grok Bot label mismatch")
        try expect(abs(snap.usage.buckets[0].usedPercent - 10.855592) < 0.0001, "Grok Bot percent mismatch")
        let reset = snap.usage.buckets[0].resetsAt?.timeIntervalSince1970 ?? -1
        try expect(abs(reset - 1793805181.986) < 0.01, "Grok Bot reset mismatch")
        try expect(snap.usage.error == nil, "stale cache must not be an error")
        try expect(snap.readAtMs == 1793717618728, "Grok Bot readAt mismatch")

        let over = Data("""
        {"value":{"kind":"present","reading":{"usage":{"percentUsed":150},"readAtMs":2}}}
        """.utf8)
        let clamped = try GrokBotProvider.parseWeeklyCache(over)
        try expect(clamped.usage.buckets[0].usedPercent == 100, "Grok Bot percent should clamp at 100")

        do {
            _ = try GrokBotProvider.parseWeeklyCache(Data(#"{"value":{"kind":"absent"}}"#.utf8))
            throw Failure(message: "absent Grok Bot cache should fail")
        } catch let error as ProviderError {
            if case .noCredentials = error {} else {
                throw Failure(message: "absent cache should be noCredentials, got \(error.localizedDescription)")
            }
        }

        do {
            _ = try GrokBotProvider.parseWeeklyCache(Data(#"{"value":{"kind":"present"}}"#.utf8))
            throw Failure(message: "present cache without usage should fail")
        } catch let error as ProviderError {
            if case .apiChanged = error {} else {
                throw Failure(message: "broken cache should be apiChanged, got \(error.localizedDescription)")
            }
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("usagemeter-grokbot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func blob(_ key: String, _ json: String) throws {
            let name = GrokBotProvider.encodePersistenceKey(key) + ".blob"
            try Data(json.utf8).write(to: dir.appendingPathComponent(name))
        }
        func cacheJSON(percent: Double, readAt: Double) -> String {
            """
            {"schemaVersion":2,"value":{"kind":"present","reading":{"usage":{"percentUsed":\(percent),"nextResetMs":1793805181986,"grokPlanLabel":"SuperGrok"},"readAtMs":\(readAt)}}}
            """
        }
        let slotKey = "sand.client.slice.client-meta.account-slot"
        let activeKey = "sand.client.slice.account.grok%7Caaa.weekly-usage.cache"
        let otherKey = "sand.client.slice.account.grok%7Cbbb.weekly-usage.cache"
        try blob(slotKey, #"{"schemaVersion":1,"value":"grok|aaa"}"#)
        try blob(activeKey, cacheJSON(percent: 10, readAt: 100))
        try blob(otherKey, cacheJSON(percent: 40, readAt: 900))

        let picked = try GrokBotProvider.load(directory: dir.path)
        try expect(picked.buckets[0].usedPercent == 10, "should follow the active account slot, got \(picked.buckets[0].usedPercent)")

        let slotURL = dir.appendingPathComponent(GrokBotProvider.encodePersistenceKey(slotKey) + ".blob")
        try FileManager.default.removeItem(at: slotURL)
        let newest = try GrokBotProvider.load(directory: dir.path)
        try expect(newest.buckets[0].usedPercent == 40, "without a slot, newest readAtMs wins, got \(newest.buckets[0].usedPercent)")
    }

    private static func testUnexpectedShapeIsApiChanged() throws {
        do {
            _ = try CodexProvider.parseUsageResponse(Data("{}".utf8))
        } catch ProviderError.apiChanged {
            return
        } catch {
            throw Failure(message: "Unexpected error type: \(error.localizedDescription)")
        }
        throw Failure(message: "Expected API changed error")
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message: message) }
    }

    private final class AsyncBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Result<T, Error>?

        func set(_ result: Result<T, Error>) {
            lock.lock(); defer { lock.unlock() }
            value = result
        }

        func get() -> Result<T, Error>? {
            lock.lock(); defer { lock.unlock() }
            return value
        }
    }

    private final class LockedCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        @discardableResult
        func increment() -> Int {
            lock.lock(); defer { lock.unlock() }
            count += 1
            return count
        }

        var value: Int {
            lock.lock(); defer { lock.unlock() }
            return count
        }
    }

    private static func runAsync<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) throws -> T {
        let sem = DispatchSemaphore(value: 0)
        let box = AsyncBox<T>()
        Task.detached {
            do {
                let res = try await operation()
                box.set(.success(res))
            } catch {
                box.set(.failure(error))
            }
            sem.signal()
        }
        sem.wait()
        guard let result = box.get() else {
            throw Failure(message: "Async test completed without setting result")
        }
        switch result {
        case .success(let val): return val
        case .failure(let err): throw err
        }
    }

    private static func posixStat(_ path: String, followSymlinks: Bool = true) throws -> stat {
        var st = stat()
        let rc = followSymlinks ? stat(path, &st) : lstat(path, &st)
        guard rc == 0 else {
            throw Failure(message: "stat failed for \(path): errno=\(errno)")
        }
        return st
    }

    private static func makeJWT(expOffset: TimeInterval, accountId: String = "acct_test") throws -> String {
        func b64url(_ data: Data) -> String {
            data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let header = try JSONSerialization.data(withJSONObject: ["alg": "RS256", "typ": "JWT"])
        let payloadObj: [String: Any] = [
            "exp": Int(Date().addingTimeInterval(expOffset).timeIntervalSince1970),
            "https://api.openai.com/auth": ["chatgpt_account_id": accountId]
        ]
        let payload = try JSONSerialization.data(withJSONObject: payloadObj)
        return "\(b64url(header)).\(b64url(payload)).sig"
    }

    private static func testAtomicSecureFileAndSymlinkSafety() throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory
            .appendingPathComponent("usagemeter-sec-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        // 1. ensurePrivateDirectory creates 0o700 and tightens 0o755 -> 0o700
        let newDir = tmpRoot.appendingPathComponent("new-private", isDirectory: true)
        try AtomicSecureFile.ensurePrivateDirectory(at: newDir, fileManager: fm)
        try expect((try posixStat(newDir.path).st_mode & 0o777) == 0o700, "new dir should be 0o700")

        let looseDir = tmpRoot.appendingPathComponent("loose-dir", isDirectory: true)
        try fm.createDirectory(at: looseDir, withIntermediateDirectories: true)
        try expect(Darwin.chmod(looseDir.path, mode_t(0o755)) == 0, "chmod 0o755 failed")
        try AtomicSecureFile.ensurePrivateDirectory(at: looseDir, fileManager: fm)
        try expect((try posixStat(looseDir.path).st_mode & 0o777) == 0o700, "loose dir should tighten to 0o700")

        // 2. writePrivateData creates 0o600, tightens 0o644 -> 0o600, and leaves zero .umtmp. files
        let newFile = newDir.appendingPathComponent("cred.json")
        try AtomicSecureFile.writePrivateData(Data("secret1".utf8), to: newFile.path, fileManager: fm)
        try expect((try posixStat(newFile.path).st_mode & 0o777) == 0o600, "new file should be 0o600")
        try expect(String(data: try Data(contentsOf: newFile), encoding: .utf8) == "secret1", "new file content mismatch")

        let looseFile = newDir.appendingPathComponent("loose.json")
        try Data("old".utf8).write(to: looseFile)
        try expect(Darwin.chmod(looseFile.path, mode_t(0o644)) == 0, "chmod 0o644 failed")
        try AtomicSecureFile.writePrivateData(Data("new".utf8), to: looseFile.path, fileManager: fm)
        try expect((try posixStat(looseFile.path).st_mode & 0o777) == 0o600, "overwritten file should be 0o600")
        try expect(String(data: try Data(contentsOf: looseFile), encoding: .utf8) == "new", "overwritten file content mismatch")

        let dirEntries = try fm.contentsOfDirectory(atPath: newDir.path)
        try expect(!dirEntries.contains { $0.contains(AtomicSecureFile.tempMarker) }, "leftover .umtmp. file found")

        // 3. Symlink preservation: link stays S_IFLNK while target is updated & tightened to 0o600
        let realDir = tmpRoot.appendingPathComponent("real", isDirectory: true)
        let linkDir = tmpRoot.appendingPathComponent("link", isDirectory: true)
        try AtomicSecureFile.ensurePrivateDirectory(at: realDir, fileManager: fm)
        try AtomicSecureFile.ensurePrivateDirectory(at: linkDir, fileManager: fm)

        let realAuth = realDir.appendingPathComponent("auth.json")
        try Data("v1".utf8).write(to: realAuth)
        try expect(Darwin.chmod(realAuth.path, mode_t(0o644)) == 0, "chmod real auth failed")
        let linkAuth = linkDir.appendingPathComponent("auth.json")
        try fm.createSymbolicLink(atPath: linkAuth.path, withDestinationPath: "../real/auth.json")

        try AtomicSecureFile.writePrivateData(Data("v2".utf8), to: linkAuth.path, fileManager: fm)
        let linkStat = try posixStat(linkAuth.path, followSymlinks: false)
        try expect((linkStat.st_mode & S_IFMT) == S_IFLNK, "symlink should remain S_IFLNK")
        try expect((try posixStat(realAuth.path).st_mode & 0o777) == 0o600, "symlink target should be 0o600")
        try expect(String(data: try Data(contentsOf: realAuth), encoding: .utf8) == "v2", "symlink target content mismatch")

        // 3b. Symlinked parent directory + relative leaf symlink + symlink loop ELOOP
        let nestedParent = tmpRoot.appendingPathComponent("nested/sub", isDirectory: true)
        try AtomicSecureFile.ensurePrivateDirectory(at: nestedParent, fileManager: fm)
        let nestedRealTarget = tmpRoot.appendingPathComponent("nested/real-target.json")
        try Data("old-nested".utf8).write(to: nestedRealTarget)
        try expect(Darwin.chmod(nestedRealTarget.path, mode_t(0o644)) == 0, "chmod nestedRealTarget failed")
        let leafRelLink = nestedParent.appendingPathComponent("auth.json")
        try fm.createSymbolicLink(atPath: leafRelLink.path, withDestinationPath: "../real-target.json")
        let dirAlias = tmpRoot.appendingPathComponent("dir-alias")
        try fm.createSymbolicLink(atPath: dirAlias.path, withDestinationPath: "nested/sub")
        let viaAlias = dirAlias.appendingPathComponent("auth.json")
        try AtomicSecureFile.writePrivateData(Data("via-alias".utf8), to: viaAlias.path, fileManager: fm)
        try expect(String(data: try Data(contentsOf: nestedRealTarget), encoding: .utf8) == "via-alias", "symlinked parent + relative leaf target mismatch")
        try expect((try posixStat(nestedRealTarget.path).st_mode & 0o777) == 0o600, "nestedRealTarget should tighten to 0o600")

        let loopA = tmpRoot.appendingPathComponent("loopA")
        let loopB = tmpRoot.appendingPathComponent("loopB")
        try fm.createSymbolicLink(atPath: loopA.path, withDestinationPath: "loopB")
        try fm.createSymbolicLink(atPath: loopB.path, withDestinationPath: "loopA")
        var caughtLoop = false
        do {
            _ = try AtomicSecureFile.resolveTargetPath(loopA.path, fileManager: fm)
        } catch let err as NSError where err.domain == NSPOSIXErrorDomain && err.code == Int(ELOOP) {
            caughtLoop = true
        }
        try expect(caughtLoop, "resolveTargetPath must throw ELOOP on symlink cycle")

        // 4. AppSupportCache baseDirectory isolation & readOnly invariance
        let missingReadOnlyBase = tmpRoot.appendingPathComponent("MissingReadOnlyBase", isDirectory: true)
        try expect(
            AppSupportCache.readData("missing.json", baseDirectory: missingReadOnlyBase, fileManager: fm, readOnly: true) == nil,
            "readOnly readData on missing dir should return nil"
        )
        try expect(
            !fm.fileExists(atPath: missingReadOnlyBase.appendingPathComponent("UsageMeter").path),
            "readOnly readData should not create missing UsageMeter directory"
        )

        let looseReadOnlyBase = tmpRoot.appendingPathComponent("LooseReadOnlyBase", isDirectory: true)
        let looseCacheDir = looseReadOnlyBase.appendingPathComponent("UsageMeter", isDirectory: true)
        try fm.createDirectory(at: looseCacheDir, withIntermediateDirectories: true)
        try expect(Darwin.chmod(looseCacheDir.path, mode_t(0o755)) == 0, "chmod looseCacheDir 0o755 failed")
        let looseCacheFile = looseCacheDir.appendingPathComponent("ro-key.dat")
        try Data("ro-secret".utf8).write(to: looseCacheFile)
        try expect(Darwin.chmod(looseCacheFile.path, mode_t(0o644)) == 0, "chmod looseCacheFile 0o644 failed")
        try expect(
            AppSupportCache.readData("ro-key.dat", baseDirectory: looseReadOnlyBase, fileManager: fm, readOnly: true) == Data("ro-secret".utf8),
            "readOnly readData should still return existing file contents"
        )
        try expect((try posixStat(looseCacheDir.path).st_mode & 0o777) == 0o755, "readOnly readData must not alter 0o755 dir mode")
        try expect((try posixStat(looseCacheFile.path).st_mode & 0o777) == 0o644, "readOnly readData must not alter 0o644 file mode")

        let supportBase = tmpRoot.appendingPathComponent("SupportBase", isDirectory: true)
        AppSupportCache.writeData(Data("cached".utf8), name: "test-cache.json", baseDirectory: supportBase, fileManager: fm)
        let cacheDir = AppSupportCache.directory(baseDirectory: supportBase, fileManager: fm)
        let cacheFile = AppSupportCache.fileURL("test-cache.json", baseDirectory: supportBase, fileManager: fm)
        try expect((try posixStat(cacheDir.path).st_mode & 0o777) == 0o700, "AppSupportCache dir should be 0o700")
        try expect((try posixStat(cacheFile.path).st_mode & 0o777) == 0o600, "AppSupportCache file should be 0o600")
        try expect(AppSupportCache.readData("test-cache.json", baseDirectory: supportBase, fileManager: fm) == Data("cached".utf8), "AppSupportCache read mismatch")
    }

    private static func testStartupPermissionConvergenceAndBackups() throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory
            .appendingPathComponent("usagemeter-conv-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        let fakeHome = tmpRoot.appendingPathComponent("home", isDirectory: true)
        let fakeSupport = fakeHome.appendingPathComponent("Library/Application Support", isDirectory: true)
        let usageMeterDir = fakeSupport.appendingPathComponent("UsageMeter", isDirectory: true)
        let codexDir = fakeHome.appendingPathComponent(".codex", isDirectory: true)
        let codexWorkDir = fakeHome.appendingPathComponent(".codex-work", isDirectory: true)
        let claudeDir = fakeSupport.appendingPathComponent("Claude", isDirectory: true)
        let claudeBackups = claudeDir.appendingPathComponent(".UsageMeterBackups", isDirectory: true)

        for d in [usageMeterDir, codexDir, codexWorkDir, claudeDir, claudeBackups] {
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
            _ = Darwin.chmod(d.path, mode_t(0o755))
        }

        let geminiCreds = usageMeterDir.appendingPathComponent("gemini-creds.json")
        let staleTmp = usageMeterDir.appendingPathComponent(".gemini-creds.json.umtmp.999.dead")
        let liveTmp = usageMeterDir.appendingPathComponent(".gemini-creds.json.umtmp.\(getpid()).\(UUID().uuidString)")
        let codexAuth = codexDir.appendingPathComponent("auth.json")
        let codexWorkAuth = codexWorkDir.appendingPathComponent("auth.json")
        let claudeConfig = claudeDir.appendingPathComponent("config.json")

        for f in [geminiCreds, staleTmp, liveTmp, codexAuth, codexWorkAuth, claudeConfig] {
            try Data("{}".utf8).write(to: f)
            try expect(Darwin.chmod(f.path, mode_t(0o644)) == 0, "chmod seed file failed")
        }

        AtomicSecureFile.convergeUserCredentialPermissions(
            homeDirectory: fakeHome.path,
            appSupportDirectory: fakeSupport,
            fileManager: fm
        )
        try FileBackups.backupBeforeWrite(path: claudeConfig.path, tag: "claude")

        try expect((try posixStat(usageMeterDir.path).st_mode & 0o777) == 0o700, "UsageMeter dir should converge to 0o700")
        try expect((try posixStat(claudeBackups.path).st_mode & 0o777) == 0o700, "backup dir should converge to 0o700")
        try expect(!fm.fileExists(atPath: staleTmp.path), "stale .umtmp. file should be removed")
        try expect(fm.fileExists(atPath: liveTmp.path), "active in-flight .umtmp. for live PID must not be unlinked")
        _ = Darwin.unlink(liveTmp.path)

        for f in [geminiCreds, codexAuth, codexWorkAuth, claudeConfig] {
            try expect((try posixStat(f.path).st_mode & 0o777) == 0o600, "cred file \(f.lastPathComponent) should converge to 0o600")
        }

        let backupItems = try fm.contentsOfDirectory(at: claudeBackups, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".bak") }
        try expect(backupItems.count == 1, "expected 1 backup file, got \(backupItems.count)")
        try expect((try posixStat(backupItems[0].path).st_mode & 0o777) == 0o600, "backup file should be 0o600")
    }

    private static func testClaudeRefreshTOCTOUAndMerge() throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory
            .appendingPathComponent("usagemeter-claude-toctou-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        let configURL = tmpRoot.appendingPathComponent("config.json")
        let testKey = Data((0..<16).map { UInt8($0 + 1) })

        @Sendable func writeClaudeConfig(
            token: String,
            refreshToken: String,
            expiresAtMs: Double,
            extraCfg: [String: Any] = ["darkMode": "dark"],
            mode: mode_t = 0o644
        ) throws {
            let tc: [String: Any] = [
                "client1:claude_code": [
                    "token": token,
                    "refreshToken": refreshToken,
                    "expiresAt": expiresAtMs,
                    "subscriptionType": "max"
                ]
            ]
            let plain = try JSONSerialization.data(withJSONObject: tc, options: [])
            guard let enc = Crypto.encryptElectronV10(plaintext: plain, keychainPassword: testKey) else {
                throw Failure(message: "Failed to encrypt test Claude tokenCache")
            }
            var cfg = extraCfg
            cfg["oauth:tokenCacheV2"] = enc
            let data = try JSONSerialization.data(withJSONObject: cfg, options: [])
            try data.write(to: configURL)
            try expect(Darwin.chmod(configURL.path, mode) == 0, "chmod test config failed")
        }

        let now = Date().timeIntervalSince1970
        // Subtest 1: external process already rotated token on disk -> skip network call
        try writeClaudeConfig(token: "tok_old", refreshToken: "rt_old", expiresAtMs: (now - 60) * 1000)
        let store1 = try ClaudeProvider.loadStore(configFilePath: configURL.path, keyOverride: testKey)
        try writeClaudeConfig(token: "tok_external", refreshToken: "rt_external", expiresAtMs: (now + 3600) * 1000)

        let calls1 = LockedCounter()
        let configPath1 = configURL.path
        let tok1 = try runAsync {
            let (tok, _) = try await ClaudeProvider.refreshAndPersist(
                store1,
                configFilePath: configPath1,
                keyOverride: testKey,
                postToken: { _, _, _ in
                    calls1.increment()
                    return (200, Data())
                }
            )
            return tok
        }
        try expect(calls1.value == 0, "Claude pre-refresh disk check should skip network, got \(calls1.value) calls")
        try expect(tok1 == "tok_external", "Expected external token, got \(tok1)")

        // Subtest 2: in-flight external non-token config mutation preserved via root JSON merge & 0o600
        try writeClaudeConfig(token: "tok_exp", refreshToken: "rt_exp", expiresAtMs: (now - 60) * 1000, mode: 0o644)
        let store2 = try ClaudeProvider.loadStore(configFilePath: configURL.path, keyOverride: testKey)
        let calls2 = LockedCounter()
        let tok2 = try runAsync {
            let (tok, _) = try await ClaudeProvider.refreshAndPersist(
                store2,
                configFilePath: configPath1,
                keyOverride: testKey,
                postToken: { _, _, _ in
                    calls2.increment()
                    if let curData = FileManager.default.contents(atPath: configPath1),
                       var curCfg = try? JSONSerialization.jsonObject(with: curData) as? [String: Any] {
                        curCfg["mcpServers"] = ["fs"]
                        let updated = try JSONSerialization.data(withJSONObject: curCfg, options: [])
                        try updated.write(to: URL(fileURLWithPath: configPath1))
                    }
                    let resp: [String: Any] = [
                        "access_token": "tok_new",
                        "refresh_token": "rt_new",
                        "expires_in": 3600
                    ]
                    return (200, try JSONSerialization.data(withJSONObject: resp))
                }
            )
            return tok
        }
        try expect(calls2.value == 1, "Expected 1 Claude network call, got \(calls2.value)")
        try expect(tok2 == "tok_new", "Expected tok_new, got \(tok2)")
        try expect((try posixStat(configURL.path).st_mode & 0o777) == 0o600, "Claude config.json must be 0o600 after refresh")

        let mergedData = try Data(contentsOf: configURL)
        let mergedCfg = try JSONSerialization.jsonObject(with: mergedData) as? [String: Any]
        try expect(mergedCfg?["darkMode"] as? String == "dark", "darkMode should be preserved")
        try expect(mergedCfg?["mcpServers"] as? [String] == ["fs"], "in-flight mcpServers edit should be preserved")

        let reloaded = try ClaudeProvider.loadStore(configFilePath: configURL.path, keyOverride: testKey)
        try expect(reloaded.entry["token"] as? String == "tok_new", "reloaded token mismatch")
        try expect(reloaded.entry["refreshToken"] as? String == "rt_new", "reloaded refreshToken mismatch")

        // Subtest 3: Claude post-version-check external rotation (before RENAME_SWAP) must NOT overwrite fresher token on disk
        try writeClaudeConfig(token: "tok_cas_old", refreshToken: "rt_cas_old", expiresAtMs: (now - 60) * 1000, mode: 0o600)
        let store3 = try ClaudeProvider.loadStore(configFilePath: configURL.path, keyOverride: testKey)
        let tok3 = try runAsync {
            let (tok, _) = try await ClaudeProvider.refreshAndPersist(
                store3,
                configFilePath: configPath1,
                keyOverride: testKey,
                postToken: { _, _, _ in
                    let resp: [String: Any] = [
                        "access_token": "tok_cas_stale_ours",
                        "refresh_token": "rt_cas_stale_ours",
                        "expires_in": 3600
                    ]
                    return (200, try JSONSerialization.data(withJSONObject: resp))
                },
                beforeWriteSwapForTest: { attempt in
                    if attempt == 0 {
                        try writeClaudeConfig(token: "tok_cas_ext_winner", refreshToken: "rt_cas_ext_winner", expiresAtMs: (now + 7200) * 1000, mode: 0o600)
                    }
                }
            )
            return tok
        }
        let reloaded3 = try ClaudeProvider.loadStore(configFilePath: configURL.path, keyOverride: testKey)
        try expect(tok3 == "tok_cas_ext_winner"
                   && reloaded3.entry["token"] as? String == "tok_cas_ext_winner"
                   && reloaded3.entry["refreshToken"] as? String == "rt_cas_ext_winner",
                   "Claude CAS writeback must preserve external rotation during serialization/backup")
    }

    private static func testCodexConcurrentRefreshDedupAndRescue() throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory
            .appendingPathComponent("usagemeter-codex-dedup-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        let authURL = tmpRoot.appendingPathComponent("auth.json")
        let authPath = authURL.path
        let expiredJWT = try makeJWT(expOffset: -120)
        let freshJWT = try makeJWT(expOffset: 7200)

        func writeCodexAuth(accessToken: String, refreshToken: String, extraFlag: Bool = true, mode: mode_t = 0o644) throws {
            let root: [String: Any] = [
                "custom_flag": extraFlag,
                "tokens": [
                    "access_token": accessToken,
                    "refresh_token": refreshToken,
                    "account_id": "acct_test"
                ]
            ]
            let data = try JSONSerialization.data(withJSONObject: root, options: [])
            try data.write(to: authURL)
            try expect(Darwin.chmod(authPath, mode) == 0, "chmod test codex auth failed")
        }

        // Subtest 1: 10 concurrent refresh tasks -> single network call & 0o600 & custom_flag preserved
        try writeCodexAuth(accessToken: expiredJWT, refreshToken: "rt_0")
        let calls = LockedCounter()
        let results = try runAsync {
            try await withThrowingTaskGroup(of: String.self) { group in
                for _ in 0..<10 {
                    group.addTask {
                        let taskAuth = try CodexProvider.loadAuth(path: authPath)
                        let (tok, _) = try await CodexProvider.refreshAndPersist(
                            taskAuth,
                            path: authPath,
                            postToken: { _, _, _ in
                                calls.increment()
                                try await Task.sleep(nanoseconds: 30_000_000)
                                let resp: [String: Any] = [
                                    "access_token": freshJWT,
                                    "refresh_token": "rt_new",
                                    "expires_in": 7200
                                ]
                                return (200, try JSONSerialization.data(withJSONObject: resp))
                            }
                        )
                        return tok
                    }
                }
                var collected: [String] = []
                for try await tok in group {
                    collected.append(tok)
                }
                return collected
            }
        }
        try expect(calls.value == 1, "10 concurrent Codex refreshes should make 1 network call, got \(calls.value)")
        try expect(results.count == 10, "expected 10 Codex task results, got \(results.count)")
        try expect(results.allSatisfy { $0 == freshJWT }, "all 10 Codex tasks should receive freshJWT")
        try expect((try posixStat(authPath).st_mode & 0o777) == 0o600, "Codex auth.json must be 0o600")

        let diskData = try Data(contentsOf: authURL)
        let diskJSON = try JSONSerialization.jsonObject(with: diskData) as? [String: Any]
        try expect(diskJSON?["custom_flag"] as? Bool == true, "Codex custom_flag should be preserved")
        let diskTokens = diskJSON?["tokens"] as? [String: Any]
        try expect(diskTokens?["account_id"] as? String == "acct_test", "Codex account_id should be preserved")

        // Subtest 2: in-flight 400 cross-process rescue
        try writeCodexAuth(accessToken: expiredJWT, refreshToken: "rt_0")
        let winnerJWT = try makeJWT(expOffset: 7200)
        let auth2 = try CodexProvider.loadAuth(path: authPath)
        let rescuedToken = try runAsync {
            let (tok, _) = try await CodexProvider.refreshAndPersist(
                auth2,
                path: authPath,
                postToken: { _, _, _ in
                    let winnerRoot: [String: Any] = [
                        "custom_flag": true,
                        "tokens": [
                            "access_token": winnerJWT,
                            "refresh_token": "rt_winner",
                            "account_id": "acct_test"
                        ]
                    ]
                    let data = try JSONSerialization.data(withJSONObject: winnerRoot, options: [])
                    try data.write(to: URL(fileURLWithPath: authPath))
                    return (400, Data(#"{"error":"invalid_grant"}"#.utf8))
                }
            )
            return tok
        }
        try expect(rescuedToken == winnerJWT, "Expected 400 rescue to return winnerJWT")

        // Subtest 3: HTTP 401 when auth.json was removed mid-flight still throws tokenExpired (not http(401))
        let auth3 = try CodexProvider.loadAuth(path: authPath)
        var gotTokenExpired = false
        do {
            _ = try runAsync {
                try await CodexProvider.refreshAndPersist(
                    auth3,
                    path: authPath,
                    postToken: { _, _, _ in
                        _ = Darwin.unlink(authPath)
                        return (401, Data(#"{"error":"invalid_grant"}"#.utf8))
                    }
                )
            }
        } catch ProviderError.tokenExpired {
            gotTokenExpired = true
        }
        try expect(gotTokenExpired, "Expected ProviderError.tokenExpired on unrescued 401")

        // Subtest 4: Grok refreshAndPersist root JSON merge & 0o600 enforcement
        let grokURL = tmpRoot.appendingPathComponent("grok-auth.json")
        let grokPath = grokURL.path
        let grokSeed: [String: Any] = [
            "https://auth.x.ai::cli_client": [
                "key": expiredJWT,
                "refresh_token": "grok_rt_old",
                "oidc_client_id": "cli_client",
                "email": "user@example.com"
            ],
            "theme": "midnight"
        ]
        try JSONSerialization.data(withJSONObject: grokSeed).write(to: grokURL)
        try expect(Darwin.chmod(grokPath, mode_t(0o644)) == 0, "chmod grok seed failed")
        let grokStore = try GrokProvider.loadStore(filePath: grokPath)
        let grokRefreshedAT = try runAsync {
            let updated = try await GrokProvider.refreshAndPersist(
                grokStore,
                filePath: grokPath,
                postForm: { _, _ in
                    if let cur = FileManager.default.contents(atPath: grokPath),
                       var obj = try? JSONSerialization.jsonObject(with: cur) as? [String: Any] {
                        obj["cli_extra"] = "kept"
                        try JSONSerialization.data(withJSONObject: obj).write(to: grokURL)
                    }
                    let resp: [String: Any] = [
                        "access_token": freshJWT,
                        "refresh_token": "grok_rt_new",
                        "expires_in": 3600
                    ]
                    return (200, try JSONSerialization.data(withJSONObject: resp))
                }
            )
            return updated.accessToken
        }
        try expect(grokRefreshedAT == freshJWT, "Grok refreshed token mismatch")
        try expect((try posixStat(grokPath).st_mode & 0o777) == 0o600, "Grok auth.json must be 0o600")
        let grokMerged = try JSONSerialization.jsonObject(with: try Data(contentsOf: grokURL)) as? [String: Any]
        try expect(grokMerged?["theme"] as? String == "midnight", "Grok theme should be preserved")
        try expect(grokMerged?["cli_extra"] as? String == "kept", "Grok in-flight cli_extra should be preserved")

        // Subtest 5: Grok post-version-check external rotation (before RENAME_SWAP) must NOT overwrite fresher token on disk
        let grokWinnerJWT = try makeJWT(expOffset: 10800)
        try JSONSerialization.data(withJSONObject: grokSeed).write(to: grokURL, options: .atomic)
        try expect(Darwin.chmod(grokPath, mode_t(0o600)) == 0, "chmod grok CAS seed failed")
        let grokStoreCAS = try GrokProvider.loadStore(filePath: grokPath)
        let grokCASResultAT = try runAsync {
            let updated = try await GrokProvider.refreshAndPersist(
                grokStoreCAS,
                filePath: grokPath,
                postForm: { _, _ in
                    let resp: [String: Any] = [
                        "access_token": freshJWT,
                        "refresh_token": "grok_rt_stale_ours",
                        "expires_in": 3600
                    ]
                    return (200, try JSONSerialization.data(withJSONObject: resp))
                },
                beforeWriteSwapForTest: { attempt in
                    if attempt == 0 {
                        let extSeed: [String: Any] = [
                            "https://auth.x.ai::cli_client": [
                                "key": grokWinnerJWT,
                                "refresh_token": "grok_rt_ext_winner",
                                "oidc_client_id": "cli_client",
                                "email": "user@example.com",
                                "expires_at": Date.toISOString(Date().addingTimeInterval(10800))
                            ]
                        ]
                        try JSONSerialization.data(withJSONObject: extSeed).write(to: grokURL, options: .atomic)
                    }
                }
            )
            return updated.accessToken
        }
        let grokAfterCAS = try GrokProvider.loadStore(filePath: grokPath)
        try expect(grokCASResultAT == grokWinnerJWT
                   && grokAfterCAS.accessToken == grokWinnerJWT
                   && grokAfterCAS.refreshToken == "grok_rt_ext_winner",
                   "Grok CAS writeback must preserve external rotation during serialization/backup")
    }

    private static func testConcurrentISO8601Formatting() throws {
        let fracStr = "2026-07-02T04:30:00.262Z"
        let stdStr = "2026-06-30T12:00:00Z"
        let offsetStr = "2026-07-14T09:45:40.978+00:00"
        let refDate = Date(timeIntervalSince1970: 1_782_966_600.25)

        let legacyFrac = ISO8601DateFormatter()
        legacyFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let legacyStd = ISO8601DateFormatter()
        legacyStd.formatOptions = [.withInternetDateTime]

        let expectedFrac = legacyFrac.date(from: fracStr)
        let expectedStd = legacyStd.date(from: stdStr)
        let expectedOffset = legacyFrac.date(from: offsetStr)
        let expectedOutFrac = legacyFrac.string(from: refDate)
        let expectedOutStd = legacyStd.string(from: Date(timeIntervalSince1970: 1_782_966_600))

        try expect(expectedFrac != nil && expectedStd != nil && expectedOffset != nil, "legacy ISO baseline failed")

        let failures = LockedCounter()
        DispatchQueue.concurrentPerform(iterations: 500) { i in
            switch i % 5 {
            case 0:
                if Date.fromISO(fracStr) != expectedFrac { failures.increment() }
            case 1:
                if Date.fromISO(stdStr) != expectedStd { failures.increment() }
            case 2:
                if Date.fromISO(offsetStr) != expectedOffset { failures.increment() }
            case 3:
                if Date.fromISO("not-an-iso-date") != nil || Date.fromISO("") != nil || Date.fromISO(nil) != nil {
                    failures.increment()
                }
            default:
                let outFrac = Date.toISOString(refDate, fractional: true)
                let outStd = Date.toISOString(Date(timeIntervalSince1970: 1_782_966_600), fractional: false)
                if outFrac != expectedOutFrac || outStd != expectedOutStd {
                    failures.increment()
                }
                if Date.fromISO(outFrac) == nil || Date.fromISO(outStd) == nil {
                    failures.increment()
                }
            }
        }
        try expect(failures.value == 0, "Concurrent ISO8601 formatting/parsing had \(failures.value) mismatches")
    }

    private static func testClaudeAcctPrefixAndEntrySelection() throws {
        let acctId = "6423c118-2cfa-4cb9-a040-06cf4fa20f80"
        let clientId = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
        let orgId = "f7ec62a8-cd73-4887-85a0-7ba40d2a2ec2"

        // 1) extractClientId on acct-prefixed, legacy URL-scoped, and short test keys
        let acctProfileKey = "acct:\(acctId)|\(clientId):\(orgId):https://api.anthropic.com:user:inference user:file_upload user:profile"
        let acctClaudeCodeKey = "acct:\(acctId)|\(clientId):\(orgId):https://api.anthropic.com:user:inference user:file_upload user:profile user:sessions:claude_code"
        let acctOfficeKey = "acct:\(acctId)|89355bc3-cbfd-4382-905b-976645cad410:\(orgId):https://api.anthropic.com:user:inference user:office"
        let otherAcctKey = "acct:other-acct-uuid|\(clientId):\(orgId):https://api.anthropic.com:user:inference user:file_upload user:profile"

        try expect(ClaudeProvider.extractClientId(from: acctProfileKey) == clientId,
                   "acct-prefixed key clientId mismatch: \(ClaudeProvider.extractClientId(from: acctProfileKey))")
        try expect(ClaudeProvider.extractClientId(from: "\(clientId):org:https://api.anthropic.com:user:profile") == clientId,
                   "legacy key clientId mismatch")
        try expect(ClaudeProvider.extractClientId(from: "client1:claude_code") == "client1",
                   "short test key clientId mismatch")

        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory
            .appendingPathComponent("usagemeter-claude-acct-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        let configURL = tmpRoot.appendingPathComponent("config.json")
        let claudeJsonURL = tmpRoot.appendingPathComponent("claude.json")
        let testKey = Data((0..<16).map { UInt8($0 + 7) })

        func writeConfig(lastKnownAccountUuid: String?, tokenCacheV2: [String: Any], mode: mode_t = 0o644) throws {
            let plain = try JSONSerialization.data(withJSONObject: tokenCacheV2, options: [])
            guard let enc = Crypto.encryptElectronV10(plaintext: plain, keychainPassword: testKey) else {
                throw Failure(message: "Failed to encrypt Claude acct fixture")
            }
            var cfg: [String: Any] = ["oauth:tokenCacheV2": enc]
            if let lastKnownAccountUuid {
                cfg["lastKnownAccountUuid"] = lastKnownAccountUuid
            }
            try JSONSerialization.data(withJSONObject: cfg, options: []).write(to: configURL)
            try expect(Darwin.chmod(configURL.path, mode) == 0, "chmod fixture config failed")
        }

        let now = Date().timeIntervalSince1970

        // 2) Unexpired user:profile beats expired claude_code, ignores user:office and other account
        try writeConfig(lastKnownAccountUuid: acctId, tokenCacheV2: [
            acctClaudeCodeKey: [
                "token": "tok_stale_cc",
                "refreshToken": "rt_stale_cc",
                "expiresAt": (now - 86400) * 1000,
                "subscriptionType": "pro",
                "rateLimitTier": "default_claude_ai"
            ],
            acctProfileKey: [
                "token": "tok_fresh_profile",
                "refreshToken": "rt_fresh_profile",
                "expiresAt": (now + 86400) * 1000,
                "subscriptionType": NSNull(),
                "rateLimitTier": "default_claude_ai",
                "identityChecked": true
            ],
            acctOfficeKey: [
                "token": "tok_office",
                "expiresAt": (now + 172800) * 1000
            ],
            otherAcctKey: [
                "token": "tok_other_acct",
                "refreshToken": "rt_other_acct",
                "expiresAt": (now + 259200) * 1000,
                "subscriptionType": "max"
            ]
        ])

        let store = try ClaudeProvider.loadStore(configFilePath: configURL.path, keyOverride: testKey, readOnly: true)
        try expect(store.entry["token"] as? String == "tok_fresh_profile",
                   "Expected tok_fresh_profile, got \(store.entry["token"] as? String ?? "nil")")
        try expect(store.ccKey == acctProfileKey, "Expected acctProfileKey selection")
        try expect(store.accountUuid == acctId, "Expected accountUuid=\(acctId)")
        try expect(ClaudeProvider.resolvePlan(for: store, claudeJsonPath: claudeJsonURL.path) == "Pro",
                   "Expected Pro from same-account tokenCacheV2 entry (must not read other account's max)")

        // 3) resolvePlan falls back to ~/.claude.json when tokenCacheV2 has subscriptionType: null only
        try writeConfig(lastKnownAccountUuid: acctId, tokenCacheV2: [
            acctProfileKey: [
                "token": "tok_fresh_profile",
                "refreshToken": "rt_fresh_profile",
                "expiresAt": (now + 86400) * 1000,
                "subscriptionType": NSNull(),
                "rateLimitTier": "default_claude_ai",
                "identityChecked": true
            ]
        ])
        let claudeJsonObj: [String: Any] = [
            "oauthAccount": [
                "accountUuid": acctId,
                "organizationType": "claude_pro",
                "organizationRateLimitTier": "default_claude_ai"
            ]
        ]
        try JSONSerialization.data(withJSONObject: claudeJsonObj, options: []).write(to: claudeJsonURL)
        let storeNoSub = try ClaudeProvider.loadStore(configFilePath: configURL.path, keyOverride: testKey, readOnly: true)
        try expect(ClaudeProvider.parsePlan(tokenCache: storeNoSub.tokenCache, accountUuid: storeNoSub.accountUuid) == nil,
                   "tokenCacheV2 without subscriptionType should yield nil from parsePlan")
        try expect(ClaudeProvider.resolvePlan(for: storeNoSub, claudeJsonPath: claudeJsonURL.path) == "Pro",
                   "resolvePlan should fall back to ~/.claude.json oauthAccount")

        // 4) refreshAndPersist sends parsed client_id (not "acct"), writes 0o600, and aborts on account switch
        try writeConfig(lastKnownAccountUuid: acctId, tokenCacheV2: [
            acctClaudeCodeKey: [
                "token": "tok_older_exp",
                "refreshToken": "rt_older_exp",
                "expiresAt": (now - 86400) * 1000,
                "subscriptionType": "pro"
            ],
            acctProfileKey: [
                "token": "tok_newer_exp",
                "refreshToken": "rt_newer_exp",
                "expiresAt": (now - 300) * 1000,
                "subscriptionType": NSNull(),
                "rateLimitTier": "default_claude_ai"
            ]
        ], mode: 0o644)

        let expiredStore = try ClaudeProvider.loadStore(configFilePath: configURL.path, keyOverride: testKey, readOnly: true)
        try expect(expiredStore.ccKey == acctProfileKey, "More recently expired profile entry should be selected first")

        final class CapturedClientId: @unchecked Sendable {
            private let lock = NSLock()
            private var _value: String?
            var value: String? {
                get { lock.lock(); defer { lock.unlock() }; return _value }
                set { lock.lock(); defer { lock.unlock() }; _value = newValue }
            }
        }
        let sentClientId = CapturedClientId()
        let configPath = configURL.path
        let refreshedTok = try runAsync {
            let (tok, _) = try await ClaudeProvider.refreshAndPersist(
                expiredStore,
                configFilePath: configPath,
                keyOverride: testKey,
                postToken: { _, _, body in
                    sentClientId.value = body["client_id"] as? String
                    let resp: [String: Any] = [
                        "access_token": "tok_refreshed",
                        "refresh_token": "rt_refreshed",
                        "expires_in": 7200
                    ]
                    return (200, try JSONSerialization.data(withJSONObject: resp))
                }
            )
            return tok
        }
        try expect(sentClientId.value == clientId,
                   "refreshAndPersist must send parsed client_id \(clientId), got \(sentClientId.value ?? "nil")")
        try expect(refreshedTok == "tok_refreshed", "Expected tok_refreshed, got \(refreshedTok)")
        try expect((try posixStat(configURL.path).st_mode & 0o777) == 0o600,
                   "Claude config.json must be 0o600 after acct-prefixed refresh")
        let afterRefresh = try ClaudeProvider.loadStore(configFilePath: configURL.path, keyOverride: testKey, readOnly: true)
        try expect(afterRefresh.entry["token"] as? String == "tok_refreshed", "Persisted refreshed token mismatch")

        // Account switch on disk before refresh -> must throw tokenExpired with 0 HTTP calls
        let switchedKey = "acct:acct-different|\(clientId):\(orgId):https://api.anthropic.com:user:inference user:file_upload user:profile"
        try writeConfig(lastKnownAccountUuid: "acct-different", tokenCacheV2: [
            switchedKey: [
                "token": "tok_diff_acct",
                "refreshToken": "rt_diff_acct",
                "expiresAt": (now + 7200) * 1000
            ]
        ], mode: 0o600)
        let switchCalls = LockedCounter()
        var rejectedSwitch = false
        do {
            _ = try runAsync {
                let (tok, _) = try await ClaudeProvider.refreshAndPersist(
                    expiredStore,
                    configFilePath: configPath,
                    keyOverride: testKey,
                    postToken: { _, _, _ in
                        switchCalls.increment()
                        return (200, Data())
                    }
                )
                return tok
            }
        } catch ProviderError.tokenExpired {
            rejectedSwitch = true
        }
        try expect(rejectedSwitch && switchCalls.value == 0,
                   "Account switch before refresh must throw tokenExpired with 0 HTTP calls (got calls=\(switchCalls.value))")
    }
}
