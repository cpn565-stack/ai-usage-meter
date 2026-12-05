import Foundation

/// Test fixtures use an entirely offline dependency set; no real home directories,
/// Keychain, executable discovery or network access are required.
struct UsageStoreDependencies {
    var codexDiscovery: @Sendable () -> CodexDiscovery
    var geminiDiscovery: @Sendable (Bool) -> GeminiDiscovery
    var aiswAvailable: @Sendable () -> Bool
    var singleFetch: @Sendable (ProviderID) async throws -> ProviderUsage
    var codexFetch: @Sendable (CodexAccount) async throws -> ProviderUsage
    var geminiFetch: @Sendable (GeminiAccount, Bool) async throws -> ProviderUsage

    static var live: Self {
        Self(codexDiscovery: { CodexProvider.discover() },
             geminiDiscovery: { GeminiProvider.discoverForApp(includeSystemKeyring: $0) },
             aiswAvailable: { GeminiProvider.isAiswInstalled() },
             singleFetch: { try await fetchProvider($0) },
             codexFetch: { try await CodexProvider.fetch(account: $0) },
             geminiFetch: { try await GeminiProvider.fetch(account: $0, allowLiveKeychainRescue: $1) })
    }

    static var offline: Self {
        Self(codexDiscovery: { CodexDiscovery(accounts: [], skipped: []) },
             geminiDiscovery: { _ in GeminiDiscovery(accounts: [], skipped: []) },
             aiswAvailable: { false },
             singleFetch: { _ in throw URLError(.notConnectedToInternet) },
             codexFetch: { _ in throw URLError(.notConnectedToInternet) },
             geminiFetch: { _, _ in throw URLError(.notConnectedToInternet) })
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
}
