import Foundation
import Darwin

fileprivate func fnv1a64Hash(_ data: Data) -> UInt64 {
    var fnv: UInt64 = 1_469_598_103_934_665_603
    for b in data {
        fnv ^= UInt64(b)
        fnv = fnv &* 1_099_511_628_211
    }
    return fnv
}

/// 通用輕量目錄監聽器（複用 `AiswWatcher` 已驗證的 `O_EVTONLY` + `(st_dev, st_ino)` + `fdGroup` 機制）。
/// 安全紅線：嚴禁對 `$HOME` 根目錄、`/` 或系統暫存根目錄開啟監聽，避免高頻 I/O 喚醒與 TCC 權限彈窗。
final class DirectoryWatcher: @unchecked Sendable {
    struct FileIdentity: Hashable, Sendable {
        var dev: dev_t
        var ino: ino_t
    }

    struct DesiredWatchSet: Sendable {
        var watched: [String]
        var structural: Set<String> = []
        var trackedFiles: [String] = []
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
    private var fileWatches: [String: WatchEntry] = [:]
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

    private static func resolvedCanonicalPaths(for rawPath: String) -> (lexical: String, resolved: String)? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return nil }
        let lexical = URL(fileURLWithPath: expanded).standardizedFileURL.path
        guard let target = try? AtomicSecureFile.resolveTargetPath(expanded) else {
            return nil // ELOOP 或非法路徑直接拒絕
        }
        let resolved = URL(fileURLWithPath: target).resolvingSymlinksInPath().standardizedFileURL.path
        return (lexical, resolved)
    }

    private static let baseSystemForbidden: (paths: Set<String>, realHome: String, identities: Set<FileIdentity>) = {
        let realHome = NSHomeDirectory()
        let rawCandidates = [
            "/", "/Users", "/System", "/Library", "/Volumes",
            "/var", "/private", "/private/var", "/tmp", "/private/tmp",
            realHome, NSTemporaryDirectory(),
        ]
        var paths = Set<String>()
        for raw in rawCandidates where !raw.isEmpty {
            let url = URL(fileURLWithPath: raw)
            paths.insert(url.standardizedFileURL.path)
            paths.insert(url.resolvingSymlinksInPath().standardizedFileURL.path)
            if let resolved = try? AtomicSecureFile.resolveTargetPath(raw) {
                paths.insert(URL(fileURLWithPath: resolved).resolvingSymlinksInPath().standardizedFileURL.path)
            }
        }
        let resolvedRealHome = URL(fileURLWithPath: realHome).resolvingSymlinksInPath().standardizedFileURL.path
        var ids = Set<FileIdentity>()
        for p in paths {
            var st = stat()
            if stat(p, &st) == 0 {
                ids.insert(FileIdentity(dev: st.st_dev, ino: st.st_ino))
            }
        }
        var cursor = (resolvedRealHome as NSString).deletingLastPathComponent
        while !cursor.isEmpty {
            var st = stat()
            if stat(cursor, &st) == 0 {
                ids.insert(FileIdentity(dev: st.st_dev, ino: st.st_ino))
            }
            if cursor == "/" { break }
            let next = (cursor as NSString).deletingLastPathComponent
            if next == cursor { break }
            cursor = next
        }
        return (paths, resolvedRealHome, ids)
    }()

    private static func forbiddenPathStrings(homeDirectory: String) -> (paths: Set<String>, resolvedHomes: [String]) {
        let expandedHome = (homeDirectory as NSString).expandingTildeInPath
        var out = baseSystemForbidden.paths
        var homes = [baseSystemForbidden.realHome]
        if !expandedHome.isEmpty {
            let url = URL(fileURLWithPath: expandedHome)
            let std = url.standardizedFileURL.path
            let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
            out.insert(std)
            out.insert(resolved)
            if let target = try? AtomicSecureFile.resolveTargetPath(expandedHome) {
                out.insert(URL(fileURLWithPath: target).resolvingSymlinksInPath().standardizedFileURL.path)
            }
            if !homes.contains(resolved) {
                homes.append(resolved)
            }
        }
        return (out, homes)
    }

    private static func forbiddenDirectoryIdentities(homeDirectory: String) -> Set<FileIdentity> {
        var ids = baseSystemForbidden.identities
        let expandedHome = (homeDirectory as NSString).expandingTildeInPath
        guard !expandedHome.isEmpty else { return ids }
        let resolvedHome = URL(fileURLWithPath: expandedHome).resolvingSymlinksInPath().standardizedFileURL.path
        if resolvedHome == baseSystemForbidden.realHome {
            return ids
        }
        var homeStat = stat()
        if stat(resolvedHome, &homeStat) == 0 {
            ids.insert(FileIdentity(dev: homeStat.st_dev, ino: homeStat.st_ino))
        }
        var cursor = (resolvedHome as NSString).deletingLastPathComponent
        while !cursor.isEmpty {
            var st = stat()
            if stat(cursor, &st) == 0 {
                ids.insert(FileIdentity(dev: st.st_dev, ino: st.st_ino))
            }
            if cursor == "/" { break }
            let next = (cursor as NSString).deletingLastPathComponent
            if next == cursor { break }
            cursor = next
        }
        return ids
    }

    /// 驗證目錄是否安全可監聽（同時檢查字面路徑、解析符號連結後之實質路徑，以及磁碟實際 `(st_dev, st_ino)` 身分）。
    static func isSafeWatchPath(_ path: String, homeDirectory: String = NSHomeDirectory()) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.hasPrefix("/"),
              let (stdPath, realPath) = resolvedCanonicalPaths(for: trimmed) else {
            return false
        }
        let (forbidden, resolvedHomes) = forbiddenPathStrings(homeDirectory: homeDirectory)
        if forbidden.contains(stdPath) || forbidden.contains(realPath) { return false }
        for h in resolvedHomes where h != "/" && h.hasPrefix(realPath + "/") {
            return false
        }
        if stdPath.split(separator: "/").count < 2 || realPath.split(separator: "/").count < 2 {
            return false
        }
        var st = stat()
        if stat(trimmed, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFDIR else { return false }
            let forbiddenIDs = forbiddenDirectoryIdentities(homeDirectory: homeDirectory)
            if forbiddenIDs.contains(FileIdentity(dev: st.st_dev, ino: st.st_ino)) {
                return false
            }
        }
        return true
    }

    static func kernelPath(forFD fd: Int32) -> String? {
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let rc = pathBuf.withUnsafeMutableBufferPointer { ptr -> Int32 in
            guard let base = ptr.baseAddress else { return -1 }
            return Darwin.fcntl(fd, F_GETPATH, base)
        }
        guard rc != -1, pathBuf[0] != 0 else { return nil }
        return String(cString: pathBuf)
    }

    /// 對已開啟之 `O_EVTONLY` 目錄 FD 做最終實體身分與核心路徑複驗（`F_GETPATH` 取不到路徑時採 fail-closed 拒絕），
    /// 防止檢查與 `open()` 之間的符號連結競態（TOCTOU）。
    static func isSafeOpenedDirectory(
        fd: Int32,
        stat st: stat,
        homeDirectory: String = NSHomeDirectory(),
        kernelPathResolver: (Int32) -> String? = kernelPath(forFD:)
    ) -> Bool {
        guard (st.st_mode & S_IFMT) == S_IFDIR else { return false }
        let forbiddenIDs = forbiddenDirectoryIdentities(homeDirectory: homeDirectory)
        if forbiddenIDs.contains(FileIdentity(dev: st.st_dev, ino: st.st_ino)) {
            return false
        }
        guard let kPath = kernelPathResolver(fd), !kPath.isEmpty else {
            return false
        }
        let realPath = URL(fileURLWithPath: kPath).standardizedFileURL.path
        let (forbidden, resolvedHomes) = forbiddenPathStrings(homeDirectory: homeDirectory)
        if forbidden.contains(realPath) || realPath.split(separator: "/").count < 2 {
            return false
        }
        for h in resolvedHomes where h != "/" && h.hasPrefix(realPath + "/") {
            return false
        }
        return true
    }

    /// 對已開啟之 `O_EVTONLY` 一般檔 FD 強制驗證核心路徑與實體父目錄（`F_GETPATH` 失敗或實體父目錄不安全時一律 fail-closed 拒絕掛載）。
    static func isSafeOpenedFile(
        fd: Int32,
        stat st: stat,
        homeDirectory: String = NSHomeDirectory(),
        kernelPathResolver: (Int32) -> String? = kernelPath(forFD:)
    ) -> Bool {
        guard (st.st_mode & S_IFMT) == S_IFREG else { return false }
        guard let kPath = kernelPathResolver(fd), !kPath.isEmpty else {
            return false
        }
        let realFile = URL(fileURLWithPath: kPath).standardizedFileURL.path
        let realParent = URL(fileURLWithPath: (realFile as NSString).deletingLastPathComponent).standardizedFileURL.path
        guard isSafeWatchPath(realParent, homeDirectory: homeDirectory) else {
            return false
        }
        var parentStat = stat()
        guard stat(realParent, &parentStat) == 0,
              (parentStat.st_mode & S_IFMT) == S_IFDIR else {
            return false
        }
        let forbiddenIDs = forbiddenDirectoryIdentities(homeDirectory: homeDirectory)
        if forbiddenIDs.contains(FileIdentity(dev: parentStat.st_dev, ino: parentStat.st_ino)) {
            return false
        }
        return true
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

    var watchedFilePathsForTest: Set<String> {
        var paths = Set<String>()
        onQueueSync { paths = Set(self.fileWatches.keys) }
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
        let existingFiles = fileWatches.values
        watches.removeAll()
        fileWatches.removeAll()
        for entry in existing {
            entry.source.cancel()
        }
        for entry in existingFiles {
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

        var armedAnyDirectory = false
        for path in validPaths where watches[path] == nil {
            armWatchOnQueue(path: path, isStructural: structuralStd.contains(path))
            if watches[path] != nil {
                armedAnyDirectory = true
            }
        }

        // 若剛剛新掛載了目錄（例如父目錄切換到剛建立的子目錄），於目錄 FD 已開啟後重掃一次 trackedFiles，
        // 消除「掃描為空 -> 外部寫入首個檔案 -> 才完成目錄 FD 掛載」的競態空窗。
        let trackedCandidates = armedAnyDirectory ? desiredProvider().trackedFiles : rawDesired.trackedFiles
        var validFiles: [String] = []
        var seenFiles = Set<String>()
        for raw in trackedCandidates {
            let std = URL(fileURLWithPath: raw).standardizedFileURL.path
            let parent = URL(fileURLWithPath: (std as NSString).deletingLastPathComponent).standardizedFileURL.path
            guard Self.isSafeWatchPath(parent, homeDirectory: homeDirectory) else { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: std, isDirectory: &isDir), !isDir.boolValue else { continue }
            if seenFiles.insert(std).inserted {
                validFiles.append(std)
            }
        }
        let desiredFileSet = Set(validFiles)

        for (path, entry) in Array(fileWatches) {
            if !desiredFileSet.contains(path) || !inodeMatches(path: path, dev: entry.dev, ino: entry.ino) {
                fileWatches.removeValue(forKey: path)
                entry.source.cancel()
            }
        }

        for path in validFiles where fileWatches[path] == nil {
            armFileWatchOnQueue(path: path)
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
        guard Darwin.fstat(fd, &st) == 0,
              Self.isSafeOpenedDirectory(fd: fd, stat: st, homeDirectory: homeDirectory) else {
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
        _ = isStructural
        source.setEventHandler { [weak self] in
            guard let self, self.isRunning else { return }
            self.reconcileWatchesOnQueue()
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

    private func armFileWatchOnQueue(path: String) {
        let fd = Darwin.open(path, O_EVTONLY)
        guard fd >= 0 else { return }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              Self.isSafeOpenedFile(fd: fd, stat: st, homeDirectory: homeDirectory) else {
            Darwin.close(fd)
            return
        }

        let mask: DispatchSource.FileSystemEvent = [.write, .extend, .attrib, .delete, .rename, .link, .revoke]
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: mask,
            queue: queue
        )

        let watchedFile = path
        let initialDev = st.st_dev
        let initialIno = st.st_ino
        source.setEventHandler { [weak self] in
            guard let self, self.isRunning else { return }
            let flags = self.fileWatches[watchedFile]?.source.data ?? []
            if flags.contains(.delete) || flags.contains(.rename) || flags.contains(.revoke)
                || !self.inodeMatches(path: watchedFile, dev: initialDev, ino: initialIno) {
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

        fileWatches[watchedFile] = WatchEntry(path: watchedFile, dev: st.st_dev, ino: st.st_ino, source: source)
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
            self.reconcileWatchesOnQueue()
            cbQueue.async {
                callback()
            }
        }
        debounceWork = work
        queue.asyncAfter(deadline: .now() + debounceSeconds, execute: work)
    }
}

/// 監聽 Grok Bot 本機快取目錄（`~/Library/Application Support/Grok Bot/sand-client-persistence`）。
/// 若目標子目錄尚不存在但父目錄 `Grok Bot` 存在，先監聽父目錄，待子目錄建立時自動切換掛載；
/// 檔案層僅追蹤與週用量相關之 `account-slot` 及 `*.weekly-usage.cache` `.blob`，忽略其餘無關設定 `.blob`。
final class GrokBotStoreWatcher: @unchecked Sendable {
    private struct BlobFingerprint: Equatable, Sendable {
        var modifiedTimeInterval: TimeInterval?
        var fileSize: UInt64
        var contentHash: UInt64
    }

    private let persistencePath: String
    private let parentPath: String
    private let homeDirectory: String
    private let onRelevantChange: @Sendable () -> Void
    private let stateLock = NSLock()
    private var lastFingerprints: [String: BlobFingerprint] = [:]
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
        self.onRelevantChange = onChange
        self.lastFingerprints = Self.captureRelevantFingerprints(at: stdTarget)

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
                    var blobs: [String] = []
                    if let urls = try? fm.contentsOfDirectory(
                        at: URL(fileURLWithPath: target, isDirectory: true),
                        includingPropertiesForKeys: nil,
                        options: [.skipsHiddenFiles]
                    ) {
                        for url in urls where GrokBotProvider.isUsageRelevantBlobURL(url) {
                            blobs.append(url.path)
                        }
                    }
                    blobs.sort()
                    return DirectoryWatcher.DesiredWatchSet(watched: [target], structural: [], trackedFiles: blobs)
                }
                if DirectoryWatcher.isSafeWatchPath(parent, homeDirectory: home),
                   fm.fileExists(atPath: parent, isDirectory: &isDir), isDir.boolValue {
                    return DirectoryWatcher.DesiredWatchSet(watched: [parent], structural: [parent], trackedFiles: [])
                }
                return DirectoryWatcher.DesiredWatchSet(watched: [], structural: [], trackedFiles: [])
            },
            onChange: { [weak self] in
                self?.handleDebouncedEvent()
            }
        )
    }

    func start() {
        stateLock.lock()
        lastFingerprints = Self.captureRelevantFingerprints(at: persistencePath)
        stateLock.unlock()
        watcher.start()
    }

    func reconcile() { watcher.reconcile() }
    func stop() { watcher.stop() }
    var watchedPathCountForTest: Int { watcher.watchedPathCountForTest }
    var watchedPathsForTest: Set<String> { watcher.watchedPathsForTest }
    var watchedFilePathsForTest: Set<String> { watcher.watchedFilePathsForTest }
    var totalWatchedFDCountForTest: Int { watcher.watchedPathsForTest.count + watcher.watchedFilePathsForTest.count }

    private func handleDebouncedEvent() {
        let current = Self.captureRelevantFingerprints(at: persistencePath)
        var changed = false
        stateLock.lock()
        if current != lastFingerprints {
            lastFingerprints = current
            changed = true
        }
        stateLock.unlock()
        if changed {
            onRelevantChange()
        }
    }

    private static func captureRelevantFingerprints(
        at directoryPath: String,
        fileManager: FileManager = .default
    ) -> [String: BlobFingerprint] {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: directoryPath, isDirectory: &isDir), isDir.boolValue,
              let urls = try? fileManager.contentsOfDirectory(
                  at: URL(fileURLWithPath: directoryPath, isDirectory: true),
                  includingPropertiesForKeys: nil,
                  options: [.skipsHiddenFiles]
              ) else {
            return [:]
        }
        var out: [String: BlobFingerprint] = [:]
        for url in urls where GrokBotProvider.isUsageRelevantBlobURL(url) {
            let filePath = url.standardizedFileURL.path
            guard let data = fileManager.contents(atPath: filePath) else { continue }
            let attrs = try? fileManager.attributesOfItem(atPath: filePath)
            let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970
            let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? UInt64(data.count)
            out[filePath] = BlobFingerprint(
                modifiedTimeInterval: mtime,
                fileSize: size,
                contentHash: fnv1a64Hash(data)
            )
        }
        return out
    }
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

    private final class WeakInstance {
        weak var value: CodexStoreWatcher?
        init(_ value: CodexStoreWatcher) { self.value = value }
    }

    private static let instancesLock = NSLock()
    private static var activeInstances: [WeakInstance] = []

    private let homeDirectory: String
    private let onAuthChange: @Sendable () -> Void
    private let stateLock = NSLock()
    private var registeredHomes: Set<String> = []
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

        var reg = Set<String>()
        for raw in initialHomes {
            let std = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath).standardizedFileURL.path
            if DirectoryWatcher.isSafeWatchPath(std, homeDirectory: stdHome) {
                reg.insert(std)
            }
        }
        self.registeredHomes = reg

        let discovered = Self.discoverExistingHomeDirectories(homeDirectory: stdHome, extraHomes: Array(reg))
        self.knownHomes = Set(discovered)
        self.lastFingerprints = Self.captureFingerprints(for: self.knownHomes)

        self.watcher = DirectoryWatcher(
            label: "com.mike.usagemeter.codex-watcher",
            homeDirectory: stdHome,
            debounceSeconds: debounceSeconds,
            desiredProvider: { [weak self] in
                guard let self else { return DirectoryWatcher.DesiredWatchSet(watched: []) }
                let homes = self.currentHomesSnapshot()
                let authFiles = homes.map { ($0 as NSString).appendingPathComponent("auth.json") }
                return DirectoryWatcher.DesiredWatchSet(watched: homes, structural: [], trackedFiles: authFiles)
            },
            onChange: { [weak self] in
                self?.handleDebouncedDirectoryEvent()
            }
        )
        Self.registerInstance(self)
    }

    deinit {
        Self.unregisterAllCleaned()
    }

    func start() {
        refreshBaselineBeforeStart()
        watcher.start()
    }

    func stop() {
        watcher.stop()
    }

    /// 當 `CodexProvider.refreshAndPersist` 由本程式寫回新 token 時，僅在磁碟檔案內容與寫入位元組完全一致時更新基準，
    /// 避免把併發外部帳號切換（如 `codex login`）誤認成自寫而吞掉通知。
    static func noteSelfPersistedAuth(atPath authPath: String, resolvedPath: String? = nil, writtenData: Data) {
        let writtenHash = fnv1a64(writtenData)
        var candidateHomes = Set<String>()
        for raw in [authPath, resolvedPath].compactMap({ $0 }) {
            let dir = URL(fileURLWithPath: (raw as NSString).deletingLastPathComponent).standardizedFileURL.path
            candidateHomes.insert(dir)
        }
        let watchers = liveInstancesSnapshot()
        for instance in watchers {
            instance.recordSelfWriteIfMatching(candidateHomes: candidateHomes, writtenHash: writtenHash)
        }
    }

    private func recordSelfWriteIfMatching(candidateHomes: Set<String>, writtenHash: UInt64) {
        stateLock.lock()
        let matching = knownHomes.intersection(candidateHomes)
        stateLock.unlock()
        guard !matching.isEmpty else { return }
        for home in matching {
            let fp = Self.readFingerprint(forHome: home)
            guard fp.exists, fp.contentHash == writtenHash else { continue }
            stateLock.lock()
            if knownHomes.contains(home) {
                lastFingerprints[home] = fp
            }
            stateLock.unlock()
        }
    }

    /// 動態同步 `discoverCodex` 發現的 `~/.codex*` 目錄集合；
    /// 一律觸發底層 `watcher.reconcile()`，確保曾被移除後重建於同路徑的目錄與 `auth.json` 立即重新掛載。
    func syncKnownHomes(_ paths: [String], recordCurrentAsBaseline: Bool = false) {
        stateLock.lock()
        for raw in paths {
            let std = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath).standardizedFileURL.path
            if DirectoryWatcher.isSafeWatchPath(std, homeDirectory: homeDirectory) {
                registeredHomes.insert(std)
            }
        }
        let extra = Array(registeredHomes)
        stateLock.unlock()

        let discovered = Set(Self.discoverExistingHomeDirectories(homeDirectory: homeDirectory, extraHomes: extra))
        stateLock.lock()
        knownHomes = discovered
        for staleHome in Array(lastFingerprints.keys) where !discovered.contains(staleHome) {
            lastFingerprints.removeValue(forKey: staleHome)
        }
        if recordCurrentAsBaseline {
            lastFingerprints = Self.captureFingerprints(for: knownHomes)
        } else {
            // 為新增或重建後重新納入監聽的目錄補齊初始指紋（避免掛載本身誤觸發）
            for h in knownHomes where lastFingerprints[h] == nil {
                lastFingerprints[h] = Self.readFingerprint(forHome: h)
            }
        }
        stateLock.unlock()
        watcher.reconcile()
    }

    var watchedPathCountForTest: Int { watcher.watchedPathCountForTest }
    var watchedPathsForTest: Set<String> { watcher.watchedPathsForTest }
    var watchedFilePathsForTest: Set<String> { watcher.watchedFilePathsForTest }

    private func refreshBaselineBeforeStart() {
        stateLock.lock()
        let extra = Array(registeredHomes)
        stateLock.unlock()
        let discovered = Self.discoverExistingHomeDirectories(homeDirectory: homeDirectory, extraHomes: extra)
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
        let fm = FileManager.default
        let current = Self.captureFingerprints(for: Set(homes), fileManager: fm)
        var changed = false
        stateLock.lock()
        if current != lastFingerprints {
            lastFingerprints = current
            changed = true
        }
        for h in homes {
            var isDir: ObjCBool = false
            if !fm.fileExists(atPath: h, isDirectory: &isDir) || !isDir.boolValue {
                knownHomes.remove(h)
                lastFingerprints.removeValue(forKey: h)
            }
        }
        stateLock.unlock()
        if changed {
            onAuthChange()
        }
    }

    private static func registerInstance(_ watcher: CodexStoreWatcher) {
        instancesLock.lock()
        activeInstances.removeAll { $0.value == nil }
        activeInstances.append(WeakInstance(watcher))
        instancesLock.unlock()
    }

    private static func unregisterAllCleaned() {
        instancesLock.lock()
        activeInstances.removeAll { $0.value == nil }
        instancesLock.unlock()
    }

    private static func liveInstancesSnapshot() -> [CodexStoreWatcher] {
        instancesLock.lock()
        activeInstances.removeAll { $0.value == nil }
        let live = activeInstances.compactMap(\.value)
        instancesLock.unlock()
        return live
    }

    private static func fnv1a64(_ data: Data) -> UInt64 {
        fnv1a64Hash(data)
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
        let fnv = fnv1a64(data)
        var accountId: String? = nil
        if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let tokens = root["tokens"] as? [String: Any] {
            let rawId = (tokens["account_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            accountId = (rawId?.isEmpty == false ? rawId : nil)
                ?? CodexProvider.chatgptClaims(idToken: tokens["id_token"] as? String).accountId
                ?? CodexProvider.chatgptClaims(idToken: tokens["access_token"] as? String).accountId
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
