import Foundation
import Darwin

/// 監聽 aisw（`$AISW_HOME` 或 `~/.aisw`）與 `~/.gemini` 目錄變動，
/// 讓 Antigravity profile 新增、刪除、切換或 token 更新能即時反映（去抖動）。
final class AiswWatcher: @unchecked Sendable {
    private struct WatchEntry {
        var path: String
        var dev: dev_t
        var ino: ino_t
        var source: DispatchSourceFileSystemObject
    }

    private let aiswHome: String
    private let geminiHome: String
    private let debounceSeconds: TimeInterval
    private let onChange: @Sendable () -> Void

    private let queue = DispatchQueue(label: "com.mike.usagemeter.aisw-watcher", qos: .utility)
    private let callbackQueue = DispatchQueue(label: "com.mike.usagemeter.aisw-watcher.cb", qos: .utility)
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let fdGroup = DispatchGroup()

    private var isRunning = false
    private var watches: [String: WatchEntry] = [:]
    private var debounceWork: DispatchWorkItem?

    init(
        aiswHome: String? = nil,
        geminiHome: String? = nil,
        debounceSeconds: TimeInterval = 0.5,
        onChange: @escaping @Sendable () -> Void
    ) {
        let trimmedAisw = aiswHome?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedAisw, !trimmedAisw.isEmpty {
            self.aiswHome = (trimmedAisw as NSString).expandingTildeInPath
        } else {
            self.aiswHome = GeminiProvider.resolveAiswHome().path
        }

        let trimmedGemini = geminiHome?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedGemini, !trimmedGemini.isEmpty {
            self.geminiHome = (trimmedGemini as NSString).expandingTildeInPath
        } else {
            self.geminiHome = (NSHomeDirectory() as NSString).appendingPathComponent(".gemini")
        }

        self.debounceSeconds = max(0, debounceSeconds)
        self.onChange = onChange
        self.queue.setSpecific(key: queueKey, value: 1)
    }

    deinit {
        stop()
    }

    func start() {
        onQueueSync {
            guard !self.isRunning else { return }
            self.isRunning = true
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
        // 等所有 cancelHandler 執行完畢，確保所有 O_EVTONLY FD 都已關閉。
        _ = fdGroup.wait(timeout: .now() + 1.0)
    }

    /// 供單元測試檢查目前監聽中的目錄數。
    var watchedPathCountForTest: Int {
        var count = 0
        onQueueSync {
            count = self.watches.count
        }
        return count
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

    private var profilesRootPath: String {
        (aiswHome as NSString).appendingPathComponent("profiles")
    }

    private var antigravityRootPath: String {
        (profilesRootPath as NSString).appendingPathComponent("antigravity")
    }

    private func desiredWatchPaths() -> [String] {
        let fm = FileManager.default
        var paths: [String] = []
        var seen = Set<String>()

        func appendIfDirectory(_ path: String) {
            guard DirectoryWatcher.isSafeWatchPath(path) else { return }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return }
            if seen.insert(path).inserted {
                paths.append(path)
            }
        }

        // 原地寫入不一定改動父目錄。只額外監看與登入來源有關的具名一般檔。
        func appendFile(_ parent: String, _ name: String) {
            guard seen.contains(parent) else { return }
            let path = (parent as NSString).appendingPathComponent(name)
            var st = stat()
            if Darwin.lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFREG, seen.insert(path).inserted {
                paths.append(path)
            }
        }

        appendIfDirectory(aiswHome)
        appendFile(aiswHome, "config.json")
        appendIfDirectory(profilesRootPath)
        appendIfDirectory(antigravityRootPath)

        let agyURL = URL(fileURLWithPath: antigravityRootPath, isDirectory: true)
        if let items = try? fm.contentsOfDirectory(
            at: agyURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for item in items {
                appendIfDirectory(item.path)
                appendFile(item.path, "keyring-secret.json")
            }
        }

        appendIfDirectory(geminiHome)
        let cli = (geminiHome as NSString).appendingPathComponent("antigravity-cli")
        appendIfDirectory(cli)
        for suffix in ["", "-unified"] {
            appendFile(cli, "antigravity-oauth-token" + suffix)
            appendFile(geminiHome, "jetski-standalone-oauth-token" + suffix)
        }
        return paths
    }

    private func reconcileWatchesOnQueue() {
        guard isRunning else { return }
        let desired = desiredWatchPaths()
        let desiredSet = Set(desired)

        // 移除不存在或 inode 已改變的舊監聽器
        for (path, entry) in Array(watches) {
            if !desiredSet.contains(path) || !inodeMatches(path: path, dev: entry.dev, ino: entry.ino) {
                watches.removeValue(forKey: path)
                entry.source.cancel()
            }
        }

        // 掛載新增的目錄監聽器
        for path in desired where watches[path] == nil {
            armWatchOnQueue(path: path)
        }
    }

    private func inodeMatches(path: String, dev: dev_t, ino: ino_t) -> Bool {
        var st = stat()
        guard stat(path, &st) == 0 else { return false }
        return st.st_dev == dev && st.st_ino == ino
    }

    private func armWatchOnQueue(path: String) {
        let fd = Darwin.open(path, O_EVTONLY)
        guard fd >= 0 else { return }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (DirectoryWatcher.isSafeOpenedDirectory(fd: fd, stat: st)
                || DirectoryWatcher.isSafeOpenedFile(fd: fd, stat: st)) else {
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
        let isStructural = st.st_mode & S_IFMT == S_IFDIR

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
