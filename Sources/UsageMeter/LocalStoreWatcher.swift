import Foundation
import Darwin

/// 通用輕量目錄監聽器（複用 `AiswWatcher` 已驗證的 `O_EVTONLY` + `(st_dev, st_ino)` + `fdGroup` 機制）。
/// 安全紅線：嚴禁對 `$HOME` 根目錄、`/` 或系統暫存根目錄開啟監聽，避免高頻 I/O 喚醒與 TCC 權限彈窗。
final class DirectoryWatcher: @unchecked Sendable {
    struct DesiredWatchSet: Sendable {
        var watched: [String]
        var structural: Set<String> = []
    }

    private struct WatchEntry {
        var path: String
        var dev: dev_t
        var ino: ino_t
        var source: DispatchSourceFileSystemObject
    }

    private let homeDirectory: String
    private let debounceSeconds: TimeInterval
    private let desiredProvider: @Sendable () -> DesiredWatchSet
    private let onChange: @Sendable () -> Void

    private let queue: DispatchQueue
    private let callbackQueue: DispatchQueue
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let fdGroup = DispatchGroup()

    private var isRunning = false
    private var watches: [String: WatchEntry] = [:]
    private var debounceWork: DispatchWorkItem?

    init(
        label: String,
        homeDirectory: String = NSHomeDirectory(),
        debounceSeconds: TimeInterval,
        desiredProvider: @escaping @Sendable () -> DesiredWatchSet,
        onChange: @escaping @Sendable () -> Void
    ) {
        self.homeDirectory = homeDirectory
        self.debounceSeconds = max(0, debounceSeconds)
        self.desiredProvider = desiredProvider
        self.onChange = onChange
        self.queue = DispatchQueue(label: label, qos: .utility)
        self.callbackQueue = DispatchQueue(label: "\(label).cb", qos: .utility)
        self.queue.setSpecific(key: queueKey, value: 1)
    }

    deinit {
        stop()
    }

    /// 驗證目錄是否安全可監聽（絕不監聽 `$HOME` 根路徑、系統根路徑或暫存根路徑）。
    static func isSafeWatchPath(_ path: String, homeDirectory: String = NSHomeDirectory()) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.hasPrefix("/") else { return false }
        let stdPath = URL(fileURLWithPath: trimmed).standardizedFileURL.path
        let stdHome = URL(fileURLWithPath: (homeDirectory as NSString).expandingTildeInPath).standardizedFileURL.path
        let stdRealHome = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        let stdTmp = URL(fileURLWithPath: NSTemporaryDirectory()).standardizedFileURL.path
        let forbidden: Set<String> = [
            "/", "/Users", "/var", "/private", "/private/var", "/tmp", "/private/tmp",
            stdHome, stdRealHome, stdTmp,
        ]
        if forbidden.contains(stdPath) { return false }
        // 至少要有兩層深度（例如 /Users/foo/.codex），避免監聽頂層目錄
        let components = stdPath.split(separator: "/")
        return components.count >= 2
    }

    func start() {
        onQueueSync {
            guard !self.isRunning else { return }
            self.isRunning = true
            self.reconcileWatchesOnQueue()
        }
    }

    func reconcile() {
        onQueueSync {
            guard self.isRunning else { return }
            self.reconcileWatchesOnQueue()
        }
    }

    func stop() {
        let alreadyOnQueue = DispatchQueue.getSpecific(key: queueKey) != nil
        if alreadyOnQueue {
            stopOnQueue()
            return
        }
        queue.sync {
            self.stopOnQueue()
        }
        _ = fdGroup.wait(timeout: .now() + 1.0)
    }

    var watchedPathCountForTest: Int {
        var count = 0
        onQueueSync { count = self.watches.count }
        return count
    }

    var watchedPathsForTest: Set<String> {
        var paths = Set<String>()
        onQueueSync { paths = Set(self.watches.keys) }
        return paths
    }

    private func onQueueSync(_ block: () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            block()
        } else {
            queue.sync(execute: block)
        }
    }

    private func stopOnQueue() {
        isRunning = false
        debounceWork?.cancel()
        debounceWork = nil
        let existing = watches.values
        watches.removeAll()
        for entry in existing {
            entry.source.cancel()
        }
    }

    private func reconcileWatchesOnQueue() {
        guard isRunning else { return }
        let fm = FileManager.default
        let rawDesired = desiredProvider()
        var validPaths: [String] = []
        var seen = Set<String>()
        for raw in rawDesired.watched {
            let std = URL(fileURLWithPath: raw).standardizedFileURL.path
            guard Self.isSafeWatchPath(std, homeDirectory: homeDirectory) else { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: std, isDirectory: &isDir), isDir.boolValue else { continue }
            if seen.insert(std).inserted {
                validPaths.append(std)
            }
        }
        let structuralStd = Set(rawDesired.structural.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        let desiredSet = Set(validPaths)

        for (path, entry) in Array(watches) {
            if !desiredSet.contains(path) || !inodeMatches(path: path, dev: entry.dev, ino: entry.ino) {
                watches.removeValue(forKey: path)
                entry.source.cancel()
            }
        }

        for path in validPaths where watches[path] == nil {
            armWatchOnQueue(path: path, isStructural: structuralStd.contains(path))
        }
    }

    private func inodeMatches(path: String, dev: dev_t, ino: ino_t) -> Bool {
        var st = stat()
        guard stat(path, &st) == 0 else { return false }
        return st.st_dev == dev && st.st_ino == ino
    }

    private func armWatchOnQueue(path: String, isStructural: Bool) {
        let fd = Darwin.open(path, O_EVTONLY)
        guard fd >= 0 else { return }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            Darwin.close(fd)
            return
        }

        let mask: DispatchSource.FileSystemEvent = [.write, .rename, .delete, .extend, .attrib, .link]
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: mask,
            queue: queue
        )

        let watchedPath = path
        source.setEventHandler { [weak self] in
            guard let self, self.isRunning else { return }
            let flags = self.watches[watchedPath]?.source.data ?? []
            if isStructural || flags.contains(.delete) || flags.contains(.rename) {
                self.reconcileWatchesOnQueue()
            }
            self.scheduleDebouncedNotifyOnQueue()
        }

        let group = self.fdGroup
        group.enter()
        source.setCancelHandler {
            Darwin.close(fd)
            group.leave()
        }

        watches[watchedPath] = WatchEntry(path: watchedPath, dev: st.st_dev, ino: st.st_ino, source: source)
        source.resume()
    }

    private func scheduleDebouncedNotifyOnQueue() {
        guard isRunning else { return }
        debounceWork?.cancel()
        let callback = self.onChange
        let cbQueue = self.callbackQueue
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isRunning else { return }
            self.debounceWork = nil
            cbQueue.async {
                callback()
            }
        }
        debounceWork = work
        queue.asyncAfter(deadline: .now() + debounceSeconds, execute: work)
    }
}

/// 監聽 Grok Bot 本機快取目錄（`~/Library/Application Support/Grok Bot/sand-client-persistence`）。
/// 若目標子目錄尚不存在但父目錄 `Grok Bot` 存在，先監聽父目錄，待子目錄建立時自動切換掛載。
final class GrokBotStoreWatcher: @unchecked Sendable {
    private let persistencePath: String
    private let parentPath: String
    private let homeDirectory: String
    private var watcher: DirectoryWatcher!

    init(
        persistenceDirectory: String = GrokBotProvider.persistenceDirectory,
        homeDirectory: String = NSHomeDirectory(),
        debounceSeconds: TimeInterval = 0.6,
        onChange: @escaping @Sendable () -> Void
    ) {
        let expanded = (persistenceDirectory as NSString).expandingTildeInPath
        let stdTarget = URL(fileURLWithPath: expanded).standardizedFileURL.path
        let stdParent = URL(fileURLWithPath: (stdTarget as NSString).deletingLastPathComponent).standardizedFileURL.path
        self.persistencePath = stdTarget
        self.parentPath = stdParent
        self.homeDirectory = homeDirectory

        let target = stdTarget
        let parent = stdParent
        let home = homeDirectory
        self.watcher = DirectoryWatcher(
            label: "com.mike.usagemeter.grokbot-watcher",
            homeDirectory: homeDirectory,
            debounceSeconds: debounceSeconds,
            desiredProvider: {
                let fm = FileManager.default
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: target, isDirectory: &isDir), isDir.boolValue {
                    return DirectoryWatcher.DesiredWatchSet(watched: [target], structural: [])
                }
                if DirectoryWatcher.isSafeWatchPath(parent, homeDirectory: home),
                   fm.fileExists(atPath: parent, isDirectory: &isDir), isDir.boolValue {
                    return DirectoryWatcher.DesiredWatchSet(watched: [parent], structural: [parent])
                }
                return DirectoryWatcher.DesiredWatchSet(watched: [], structural: [])
            },
            onChange: onChange
        )
    }

    func start() { watcher.start() }
    func reconcile() { watcher.reconcile() }
    func stop() { watcher.stop() }
    var watchedPathCountForTest: Int { watcher.watchedPathCountForTest }
    var watchedPathsForTest: Set<String> { watcher.watchedPathsForTest }
}

/// 監聽已知存在的 `~/.codex` 與 `~/.codex-*` 憑證目錄（絕不監聽 `$HOME`），
/// 並以 `auth.json` 指紋過濾無關寫入（如 `history.jsonl`、log、session 暫存檔）。
final class CodexStoreWatcher: @unchecked Sendable {
    struct AuthFingerprint: Equatable, Sendable {
        var exists: Bool
        var modifiedTimeInterval: TimeInterval?
        var fileSize: UInt64?
        var accountId: String?
        var contentHash: UInt64?
    }

    private let homeDirectory: String
    private let onAuthChange: @Sendable () -> Void
    private let stateLock = NSLock()
    private var knownHomes: Set<String> = []
    private var lastFingerprints: [String: AuthFingerprint] = [:]
    private var watcher: DirectoryWatcher!

    init(
        homeDirectory: String = NSHomeDirectory(),
        initialHomes: [String] = [],
        debounceSeconds: TimeInterval = 1.0,
        onAuthChange: @escaping @Sendable () -> Void
    ) {
        let stdHome = URL(fileURLWithPath: (homeDirectory as NSString).expandingTildeInPath).standardizedFileURL.path
        self.homeDirectory = stdHome
        self.onAuthChange = onAuthChange

        let discovered = Self.discoverExistingHomeDirectories(homeDirectory: stdHome, extraHomes: initialHomes)
        self.knownHomes = Set(discovered)
        self.lastFingerprints = Self.captureFingerprints(for: self.knownHomes)

        self.watcher = DirectoryWatcher(
            label: "com.mike.usagemeter.codex-watcher",
            homeDirectory: stdHome,
            debounceSeconds: debounceSeconds,
            desiredProvider: { [weak self] in
                guard let self else { return DirectoryWatcher.DesiredWatchSet(watched: []) }
                let homes = self.currentHomesSnapshot()
                return DirectoryWatcher.DesiredWatchSet(watched: homes, structural: [])
            },
            onChange: { [weak self] in
                self?.handleDebouncedDirectoryEvent()
            }
        )
    }

    func start() {
        refreshBaselineBeforeStart()
        watcher.start()
    }

    func stop() {
        watcher.stop()
    }

    /// 動態同步 `discoverCodex` 發現的 `~/.codex*` 目錄集合；
    /// 當 `recordCurrentAsBaseline == true` 時（例如剛完成一次 Codex 續期或刷新），同步更新指紋基準避免自我寫回重觸發。
    func syncKnownHomes(_ paths: [String], recordCurrentAsBaseline: Bool = false) {
        let discovered = Self.discoverExistingHomeDirectories(homeDirectory: homeDirectory, extraHomes: paths)
        var shouldReconcile = false
        stateLock.lock()
        let nextSet = knownHomes.union(discovered).filter {
            DirectoryWatcher.isSafeWatchPath($0, homeDirectory: homeDirectory)
        }
        if nextSet != knownHomes {
            knownHomes = nextSet
            shouldReconcile = true
        }
        if recordCurrentAsBaseline {
            lastFingerprints = Self.captureFingerprints(for: knownHomes)
        } else {
            // 為新增監聽的目錄補齊初始指紋（避免掛載本身誤觸發）
            for h in knownHomes where lastFingerprints[h] == nil {
                lastFingerprints[h] = Self.readFingerprint(forHome: h)
            }
        }
        stateLock.unlock()
        if shouldReconcile {
            watcher.reconcile()
        }
    }

    var watchedPathCountForTest: Int { watcher.watchedPathCountForTest }
    var watchedPathsForTest: Set<String> { watcher.watchedPathsForTest }

    private func refreshBaselineBeforeStart() {
        let discovered = Self.discoverExistingHomeDirectories(homeDirectory: homeDirectory, extraHomes: Array(currentHomesSnapshot()))
        stateLock.lock()
        knownHomes = Set(discovered)
        lastFingerprints = Self.captureFingerprints(for: knownHomes)
        stateLock.unlock()
    }

    private func currentHomesSnapshot() -> [String] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return knownHomes.sorted()
    }

    private func handleDebouncedDirectoryEvent() {
        let homes = currentHomesSnapshot()
        let current = Self.captureFingerprints(for: Set(homes))
        var changed = false
        stateLock.lock()
        if current != lastFingerprints {
            lastFingerprints = current
            changed = true
        }
        stateLock.unlock()
        if changed {
            onAuthChange()
        }
    }

    static func discoverExistingHomeDirectories(
        homeDirectory: String,
        extraHomes: [String] = [],
        fileManager: FileManager = .default
    ) -> [String] {
        let rootURL = URL(fileURLWithPath: homeDirectory, isDirectory: true)
        var candidates: [String] = [rootURL.appendingPathComponent(".codex", isDirectory: true).path]
        candidates.append(contentsOf: extraHomes)
        if let items = try? fileManager.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) {
            for item in items where item.lastPathComponent.hasPrefix(".codex-") {
                candidates.append(item.path)
            }
        }
        var out: [String] = []
        var seen = Set<String>()
        for raw in candidates {
            let std = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath).standardizedFileURL.path
            guard DirectoryWatcher.isSafeWatchPath(std, homeDirectory: homeDirectory) else { continue }
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: std, isDirectory: &isDir), isDir.boolValue else { continue }
            if seen.insert(std).inserted {
                out.append(std)
            }
        }
        return out.sorted()
    }

    static func captureFingerprints(for homes: Set<String>, fileManager: FileManager = .default) -> [String: AuthFingerprint] {
        var map: [String: AuthFingerprint] = [:]
        for home in homes {
            map[home] = readFingerprint(forHome: home, fileManager: fileManager)
        }
        return map
    }

    static func readFingerprint(forHome homePath: String, fileManager: FileManager = .default) -> AuthFingerprint {
        let authPath = (homePath as NSString).appendingPathComponent("auth.json")
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: authPath, isDirectory: &isDir), !isDir.boolValue else {
            return AuthFingerprint(exists: false, modifiedTimeInterval: nil, fileSize: nil, accountId: nil, contentHash: nil)
        }
        let attrs = try? fileManager.attributesOfItem(atPath: authPath)
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970
        let size = (attrs?[.size] as? NSNumber)?.uint64Value

        guard let data = fileManager.contents(atPath: authPath) else {
            return AuthFingerprint(exists: true, modifiedTimeInterval: mtime, fileSize: size, accountId: nil, contentHash: nil)
        }
        var fnv: UInt64 = 1_469_598_103_934_665_603
        for b in data {
            fnv ^= UInt64(b)
            fnv = fnv &* 1_099_511_628_211
        }
        var accountId: String? = nil
        if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let tokens = root["tokens"] as? [String: Any] {
            let rawId = tokens["account_id"] as? String
            accountId = (rawId?.isEmpty == false ? rawId : nil)
                ?? CodexProvider.chatgptClaims(idToken: tokens["id_token"] as? String).accountId
        }
        return AuthFingerprint(
            exists: true,
            modifiedTimeInterval: mtime,
            fileSize: size ?? UInt64(data.count),
            accountId: accountId,
            contentHash: fnv
        )
    }
}
