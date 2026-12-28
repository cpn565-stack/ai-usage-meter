import Foundation
import AppKit

// `--refresh-claude`:一次性測試 Claude 續期+寫回(驗證 Swift 加密寫回正確)。
if CommandLine.arguments.contains("--refresh-claude") {
    let sem = DispatchSemaphore(value: 0)
    Task {
        AtomicSecureFile.convergeUserCredentialPermissions()
        do {
            let store = try ClaudeProvider.loadStore()
            let (token, _) = try await ClaudeProvider.refreshAndPersist(store)
            let reloaded = try ClaudeProvider.loadStore()
            guard reloaded.entry["token"] as? String == token, !token.isEmpty else {
                throw ProviderError.tokenExpired
            }
            let exp = (reloaded.entry["expiresAt"] as? Double ?? 0) / 1000
            print("✓ 續期與重讀確認成功，剩餘 \(Int((exp - Date().timeIntervalSince1970) / 60)) 分鐘")
        } catch { print("✗ 失敗:", error) }
        sem.signal()
    }
    sem.wait()
    exit(0)
}

// `--diagnose`:只讀檢查本機憑證狀態,不打 API、不刷新、不寫回。
if CommandLine.arguments.contains("--diagnose") || CommandLine.arguments.contains("--check") {
    let (isolateCliSlot, keyring) = MainActor.assumeIsolated {
        (Prefs.shared.isolateGeminiCliSwitch, Prefs.shared.readAiswKeyringProfiles)
    }
    for line in Diagnostics.runReadOnly(isolateGeminiCliSlot: isolateCliSlot, includeGeminiKeyring: keyring) {
        print(line)
    }
    exit(0)
}

// `--self-test-parsers`:用固定 JSON 測 parser,不碰憑證、不連網。
// `--self-test-layout`:AppKit 面板布局回歸(高度縮放 / 不裁切)。
// `--self-test`:全部 self-test(發版前請跑這個)。
if CommandLine.arguments.contains("--self-test")
    || CommandLine.arguments.contains("--self-test-parsers")
    || CommandLine.arguments.contains("--self-test-layout")
    || CommandLine.arguments.contains("--self-test-accounts")
    || CommandLine.arguments.contains("--self-test-performance") {
    let runParsers = CommandLine.arguments.contains("--self-test")
        || CommandLine.arguments.contains("--self-test-parsers")
    let runLayout = CommandLine.arguments.contains("--self-test")
        || CommandLine.arguments.contains("--self-test-layout")
    let runPerformance = CommandLine.arguments.contains("--self-test") ||
        CommandLine.arguments.contains("--self-test-performance")
    var failed = false
    if runParsers {
        do {
            for line in try ParserSelfTests.run() { print(line) }
        } catch {
            print("✗ Parser self-test failed:", error.localizedDescription)
            failed = true
        }
    }
    if runLayout {
        // Layout 必須在主執行緒跑 AppKit。
        let sem = DispatchSemaphore(value: 0)
        var layoutError: Error?
        var layoutLines: [String] = []
        DispatchQueue.main.async {
            do {
                layoutLines = try PanelLayoutSelfTests.run()
            } catch {
                layoutError = error
            }
            sem.signal()
        }
        // 驅動 main runloop 直到測完(否則 async block 不會執行)。
        while sem.wait(timeout: .now() + 0.05) == .timedOut {
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }
        if let layoutError {
            print("✗ Layout self-test failed:", layoutError.localizedDescription)
            failed = true
        } else {
            for line in layoutLines { print(line) }
        }
    }
    let runAccounts = CommandLine.arguments.contains("--self-test") ||
        CommandLine.arguments.contains("--self-test-accounts")
    if runAccounts || runPerformance {
        let sem = DispatchSemaphore(value: 0)
        var testError: Error?
        var testLines: [String] = []
        Task { @MainActor in
            do {
                if runAccounts { testLines += try await AccountSelfTests.run() }
                if runPerformance { testLines += try await PerformanceSelfTests.run() }
            }
            catch { testError = error }
            sem.signal()
        }
        while sem.wait(timeout: .now() + 0.02) == .timedOut {
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
        }
        if let testError {
            print("✗ Asynchronous self-test failed:", testError.localizedDescription)
            failed = true
        } else {
            for line in testLines { print(line) }
        }
    }
    exit(failed ? 1 : 0)
}

// `--render-preview <dir>`:離線渲染明/暗外觀的面板與偏好設定 PNG 預覽圖（不碰憑證、不連網）。
if let idx = CommandLine.arguments.firstIndex(of: "--render-preview"),
   idx + 1 < CommandLine.arguments.count {
    let dirURL = URL(fileURLWithPath: CommandLine.arguments[idx + 1], isDirectory: true)
    let sem = DispatchSemaphore(value: 0)
    var renderErr: Error?
    var renderedPaths: [String] = []
    DispatchQueue.main.async {
        do {
            renderedPaths = try PanelLayoutSelfTests.renderPreviews(to: dirURL)
        } catch {
            renderErr = error
        }
        sem.signal()
    }
    while sem.wait(timeout: .now() + 0.05) == .timedOut {
        RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
    }
    if let renderErr {
        print("✗ Render preview failed:", renderErr.localizedDescription)
        exit(1)
    }
    for p in renderedPaths { print("✓ Rendered:", p) }
    exit(0)
}

// `--once`:無頭模式,抓一次用量印出後結束(方便終端機驗證)。
if CommandLine.arguments.contains("--once") {
    let sem = DispatchSemaphore(value: 0)
    Task {
        AtomicSecureFile.convergeUserCredentialPermissions()
        func line(_ b: UsageBucket) -> String {
            let label = Loc.tr(b.label, .zhHant)
            var s = "\(label): \(Int(b.usedPercent.rounded()))%"
            if !formatReset(b.resetsAt, lang: .zhHant).isEmpty {
                s += " (\(formatReset(b.resetsAt, lang: .zhHant)))"
            }
            return s
        }
        func printUsage(_ u: ProviderUsage, multiCodex: Bool, multiGemini: Bool = false) async {
            var planBits: [String] = []
            if let p = u.plan { planBits.append(p) }
            let showCodexReset = await MainActor.run { Prefs.shared.showCodexResetCredits }
            if let a = u.planAccessory,
               (u.provider != .codex || showCodexReset) {
                planBits.append(a)
            }
            let plan = planBits.isEmpty ? "" : " [\(planBits.joined(separator: " · "))]"
            let cols = u.buckets.map(line).joined(separator: "  ")
            let name = u.rowTitle(multiCodex: multiCodex, multiGemini: multiGemini, lang: .zhHant)
            if let err = u.error, u.buckets.isEmpty {
                print("\(name)  ✗ \(err)")
            } else {
                print("\(name)\(plan)  \(cols)")
            }
        }
        let includeDisabled = CommandLine.arguments.contains("--all")
        for p in ProviderID.allCases {
            if !includeDisabled {
                let enabled = await MainActor.run { Prefs.shared.isProviderEnabled(p) }
                if !enabled { continue }
            }
            if p == .codex {
                let showCodexReset = await MainActor.run { Prefs.shared.showCodexResetCredits }
                let allAccounts = CodexProvider.discoverAccounts()
                let accounts: [CodexAccount]
                if includeDisabled {
                    accounts = allAccounts
                } else {
                    accounts = await MainActor.run {
                        allAccounts.filter { Prefs.shared.isCodexAccountEnabled($0.accountKey) }
                    }
                }
                if !allAccounts.isEmpty && accounts.isEmpty { continue }
                let usages = await CodexProvider.fetchAll(accounts: accounts, includeResetCredits: showCodexReset)
                let multi = usages.filter { !$0.accountKey.isEmpty }.count > 1
                for u in usages { await printUsage(u, multiCodex: multi) }
            } else if p == .gemini {
                let (readKeyring, isolateCliSlot) = await MainActor.run {
                    (Prefs.shared.readAiswKeyringProfiles, Prefs.shared.isolateGeminiCliSwitch)
                }
                let usages = await GeminiProvider.fetchAll(includeSystemKeyring: readKeyring, isolateCliSlot: isolateCliSlot)
                let visible: [ProviderUsage]
                if includeDisabled {
                    visible = usages
                } else {
                    visible = await MainActor.run {
                        usages.filter { $0.accountKey.isEmpty || Prefs.shared.isGeminiAccountEnabled($0.accountKey) }
                    }
                }
                let multi = visible.filter { !$0.accountKey.isEmpty }.count > 1
                for u in visible { await printUsage(u, multiCodex: false, multiGemini: multi) }
            } else {
                do {
                    await printUsage(try await fetchProvider(p), multiCodex: false)
                } catch {
                    print("\(p.displayName)  ✗ \(error.localizedDescription)")
                }
            }
        }
        sem.signal()
    }
    while sem.wait(timeout: .now() + 0.02) == .timedOut {
        RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
    }
} else {
    let instance: UsageInstanceLock
    do {
        guard let lock = try UsageInstanceLock(directory: AppSupportCache.directory) else { exit(0) }
        instance = lock
    } catch {
        fputs("UsageMeter could not acquire the instance lock.\n", stderr)
        exit(1)
    }
    // 首次升級時，舊版還沒有 instance.lock。保留正在執行的選單列程序。
    if let identifier = Bundle.main.bundleIdentifier,
       NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains(where: {
           !$0.isTerminated && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
               && $0.launchDate.map { $0 < (NSRunningApplication.current.launchDate ?? .distantPast) } == true
       }) { exit(0) }
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate          // NSApplication.delegate 是 weak,delegate 由本檔頂層 let 持有
    withExtendedLifetime(instance) { app.run() }
}
