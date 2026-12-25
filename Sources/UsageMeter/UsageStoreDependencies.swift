import Foundation

/// Test fixtures use an entirely offline dependency set; no real home directories,
/// Keychain, executable discovery or network access are required.
struct UsageStoreDependencies {
    var codexDiscovery: @Sendable () -> CodexDiscovery
    var geminiDiscovery: @Sendable (Bool, Bool) -> GeminiDiscovery
    var aiswAvailable: @Sendable () -> Bool
    var credentialAbsent: @Sendable (String) -> Bool
    var singleFetch: @Sendable (ProviderID) async throws -> ProviderUsage
    var codexFetch: @Sendable (CodexAccount, Bool) async throws -> ProviderUsage
    var geminiFetch: @Sendable (GeminiAccount, Bool, Bool) async throws -> ProviderUsage
    var geminiSwitch: @Sendable (String, Bool) async throws -> Void = { _, _ in }
    var now: @Sendable () -> Date = { Date() }
    var sleepUntil: @Sendable (Date) async throws -> Void = { fireDate in
        let delay = fireDate.timeIntervalSinceNow
        if delay > 0 {
            try await Task.sleep(nanoseconds: UInt64((delay * 1_000_000_000).rounded()))
        }
    }

    static var live: Self {
        Self(codexDiscovery: { CodexProvider.discover() },
             geminiDiscovery: { GeminiProvider.discoverForApp(includeSystemKeyring: $0, isolateCliSlot: $1) },
             aiswAvailable: { GeminiProvider.isAiswInstalled() },
             credentialAbsent: { path in
                 guard path.hasPrefix("/") else { return false }
                 do {
                     _ = try FileManager.default.attributesOfItem(atPath: path)
                     return false
                 } catch {
                     let e = error as NSError
                     // Permission, transient I/O and Keychain denial are NOT deletion.
                     return e.domain == NSCocoaErrorDomain &&
                         (e.code == NSFileNoSuchFileError || e.code == NSFileReadNoSuchFileError)
                 }
             },
             singleFetch: { try await fetchProvider($0) },
             codexFetch: { try await CodexProvider.fetch(account: $0, includeResetCredits: $1) },
             geminiFetch: { try await GeminiProvider.fetch(account: $0, allowLiveKeychainRescue: $1, isolateCliSlot: $2) },
             geminiSwitch: { try await GeminiProvider.switchAiswProfile($0, isolateCliSlot: $1) })
    }

    static var offline: Self {
        Self(codexDiscovery: { CodexDiscovery(accounts: [], skipped: []) },
             geminiDiscovery: { _, _ in GeminiDiscovery(accounts: [], skipped: []) },
             aiswAvailable: { false },
             credentialAbsent: { _ in false },
             singleFetch: { _ in throw URLError(.notConnectedToInternet) },
             codexFetch: { _, _ in throw URLError(.notConnectedToInternet) },
             geminiFetch: { _, _, _ in throw URLError(.notConnectedToInternet) },
             geminiSwitch: { _, _ in })
    }
}

/// Dispatch-backed workers for synchronous filesystem/Keychain work. Do not occupy
/// the cooperative Swift executor while waiting on potentially blocking I/O.
enum BlockingDiscovery {
    static func run<T>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: work())
            }
        }
    }

    static func runThrowing<T>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
