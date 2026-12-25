import Foundation

enum Diagnostics {
    static func runReadOnly(isolateGeminiCliSlot: Bool = false) -> [String] {
        ProviderID.allCases.flatMap { diagnose($0, isolateGeminiCliSlot: isolateGeminiCliSlot) }
    }

    private static func diagnose(_ provider: ProviderID, isolateGeminiCliSlot: Bool) -> [String] {
        do {
            switch provider {
            case .claude:
                let store = try ClaudeProvider.loadStore(readOnly: true)
                let expMs = ClaudeProvider.number(store.entry["expiresAt"])
                let plan = ClaudeProvider.resolvePlan(for: store) ?? "unknown plan"
                return [ok(provider.displayName, "\(plan), access token \(expiryText(expMs.map { Date(timeIntervalSince1970: $0 / 1000) }))")]

            case .codex:
                return diagnoseCodex()

            case .gemini:
                return diagnoseGemini(isolateCliSlot: isolateGeminiCliSlot)

            case .grok:
                let store = try GrokProvider.loadStore()
                let hasRefresh = store.refreshToken?.isEmpty == false ? "refresh token present" : "no refresh token"
                let email = store.email.map { "\($0), " } ?? ""
                return [ok(provider.displayName, "\(email)\(hasRefresh), access token \(expiryText(store.expiresAt))")]

            case .grokBot:
                let usage = try GrokBotProvider.load(directory: GrokBotProvider.persistenceDirectory)
                let pct = Int((usage.buckets.first?.usedPercent ?? 0).rounded())
                let plan = usage.plan ?? "unknown plan"
                let reset = usage.buckets.first?.resetsAt
                return [ok(provider.displayName, "\(plan), local weekly cache \(pct)%, reset \(expiryText(reset))")]
            }
        } catch {
            return [fail(provider.displayName, error.localizedDescription)]
        }
    }

    private static func diagnoseGemini(isolateCliSlot: Bool) -> [String] {
        let env = GeminiProvider.effectiveEnvironment(isolateCliSlot: isolateCliSlot)
        let discovery = GeminiProvider.discover(
            aiswHomeOverride: ProcessInfo.processInfo.environment["AISW_HOME"],
            includeLiveKeychain: false,
            includeSystemKeyring: false,
            environment: env
        )
        var lines: [String] = []
        if discovery.accounts.isEmpty {
            if let cached = GeminiProvider.cachedLiveSummary() {
                let email = cached.email.map { "\($0), " } ?? ""
                let refresh = cached.hasRefresh ? "refresh token present" : "no refresh token"
                lines.append(ok("Gemini", "\(email)\(refresh), access token \(expiryText(cached.expiry)), cached live session"))
            } else if discovery.skipped.isEmpty {
                do {
                    let creds = try GeminiProvider.loadCredsFromKeychain(
                        account: GeminiProvider.activeLiveKeychainAccount(environment: env)
                    )
                    let email = creds.email.map { "\($0), " } ?? ""
                    let hasRefresh = creds.refreshToken?.isEmpty == false ? "refresh token present" : "no refresh token"
                    lines.append(ok("Gemini", "\(email)\(hasRefresh), access token \(expiryText(creds.expiry))"))
                } catch {
                    lines.append(fail("Gemini", error.localizedDescription))
                }
            }
        } else {
            for account in discovery.accounts {
                let label = "Gemini · \(account.displayLabel)"
                if let summary = GeminiProvider.credentialSummary(account) {
                    var parts: [String] = []
                    if let email = summary.email { parts.append(email) }
                    parts.append(summary.hasRefresh ? "refresh token present" : "no refresh token")
                    parts.append("access token \(expiryText(summary.expiry))")
                    switch account.source {
                    case .aiswFile:
                        if account.isActive { parts.append("active in aisw") }
                    case .aiswKeyring:
                        parts.append("aisw system_keyring")
                        if account.isActive { parts.append("active in aisw") }
                    case .jetskiStandalone:
                        parts.append("jetski-standalone")
                    case .liveKeychain:
                        parts.append("live keychain")
                    }
                    lines.append(ok(label, parts.joined(separator: ", ")))
                } else {
                    lines.append(fail(label, "unreadable Antigravity profile"))
                }
            }
            if let active = discovery.aiswActiveProfile,
               let cached = GeminiProvider.cachedLiveSummary(),
               let cachedEmail = cached.email?.lowercased(),
               let activeEmail = discovery.accounts.first(where: \.isActive)?.email?.lowercased(),
               cachedEmail != activeEmail {
                lines.append("· Gemini: cached live session (\(cached.email ?? cachedEmail)) differs from aisw active profile (\(active))")
            }
        }
        for skipped in discovery.skipped {
            switch skipped.reason {
            case .duplicate(let other):
                lines.append("· Gemini: skipped duplicate profile \(skipped.profileName) (same account as \(other))")
            case .apiKey:
                lines.append("· Gemini: skipped profile \(skipped.profileName) (auth_method=api_key, no quota API)")
            case .systemKeyringDisabled:
                lines.append("· Gemini: skipped profile \(skipped.profileName) (credential_backend=system_keyring; enable Keychain reading in Preferences to include)")
            }
        }
        if lines.isEmpty {
            lines.append(fail("Gemini", "no readable Antigravity credentials"))
        }
        return lines
    }

    private static func diagnoseCodex() -> [String] {
        let discovery = CodexProvider.discover()
        if discovery.accounts.isEmpty {
            return [fail("Codex", ProviderError.noCredentials("~/.codex/auth.json").errorDescription ?? "no credentials")]
        }
        var lines: [String] = []
        for account in discovery.accounts {
            do {
                let auth = try CodexProvider.loadAuth(path: account.authPath)
                let token = auth.tokens["access_token"] as? String ?? ""
                let baseLabel = account.displayLabel == "default" ? "Codex · default" : "Codex · \(account.displayLabel)"
                let label = (account.isDefault && account.aliasLabel != nil) ? "\(baseLabel) (~/.codex)" : baseLabel
                let email = account.email.map { "\($0), " } ?? ""
                let accountBit = account.accountId.isEmpty ? "no account id" : "account id present"
                lines.append(ok(label, "\(email)\(accountBit), access token \(expiryText(CodexProvider.jwtExpiry(token)))"))
            } catch {
                lines.append(fail("Codex · \(account.displayLabel)", error.localizedDescription))
            }
        }
        for skipped in discovery.skipped {
            lines.append("· Codex: skipped duplicate home \(skipped.homeLabel) (same account as \(skipped.duplicateOfLabel))")
        }
        return lines
    }

    private static func ok(_ name: String, _ detail: String) -> String {
        "✓ \(name): \(detail)"
    }

    private static func fail(_ name: String, _ detail: String) -> String {
        "✗ \(name): \(detail)"
    }

    private static func expiryText(_ date: Date?) -> String {
        guard let date else { return "expiry unknown" }
        let mins = Int(date.timeIntervalSinceNow / 60)
        if mins < 0 { return "expired \(abs(mins)) min ago" }
        if mins < 120 { return "expires in \(mins) min" }
        return "expires in \(mins / 60) h"
    }
}
