import Foundation
import Darwin

/// 依字串鍵序列化非同步續期區段，具備同步 `unlock(key:)` 以支援 `defer` 零競態釋放，
/// 且不要求閉包捕獲 `[String: Any]` 跨越 `@Sendable` 邊界（完全相容 Swift 5.9+）。
final class KeyedAsyncMutex: @unchecked Sendable {
    static let shared = KeyedAsyncMutex()

    private let stateLock = NSLock()
    private var activeKeys: Set<String> = []
    private var waitQueues: [String: [CheckedContinuation<Void, Never>]] = [:]

    func lock(key: String) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            stateLock.lock()
            if !activeKeys.contains(key) {
                activeKeys.insert(key)
                stateLock.unlock()
                continuation.resume()
            } else {
                waitQueues[key, default: []].append(continuation)
                stateLock.unlock()
            }
        }
    }

    func unlock(key: String) {
        stateLock.lock()
        let next: CheckedContinuation<Void, Never>?
        if var queue = waitQueues[key], !queue.isEmpty {
            next = queue.removeFirst()
            if queue.isEmpty {
                waitQueues.removeValue(forKey: key)
            } else {
                waitQueues[key] = queue
            }
        } else {
            activeKeys.remove(key)
            next = nil
        }
        stateLock.unlock()
        next?.resume()
    }
}

enum AtomicSecureFile {
    static let tempMarker = ".umtmp."
    private static let maxSymlinkDepth = 32

    /// 解析目標路徑：若目標檔本身是 symlink，解析至最終實質路徑（保留使用者 dotfile symlink 不被 rename 切斷）；
    /// 若目標檔尚未存在，則解析其父目錄 symlink。超過 32 層迴圈拋出 ELOOP。
    static func resolveTargetPath(_ rawPath: String, fileManager: FileManager = .default) throws -> String {
        var current = (rawPath as NSString).expandingTildeInPath
        if !current.hasPrefix("/") {
            current = URL(fileURLWithPath: fileManager.currentDirectoryPath)
                .appendingPathComponent(current).path
        }

        for _ in 0..<maxSymlinkDepth {
            var st = stat()
            if lstat(current, &st) == 0 {
                if (st.st_mode & S_IFMT) == S_IFLNK {
                    let dest = try fileManager.destinationOfSymbolicLink(atPath: current)
                    if dest.hasPrefix("/") {
                        current = URL(fileURLWithPath: dest).standardizedFileURL.path
                    } else {
                        let resolvedParent = URL(fileURLWithPath: (current as NSString).deletingLastPathComponent)
                            .resolvingSymlinksInPath()
                        current = resolvedParent.appendingPathComponent(dest).standardizedFileURL.path
                    }
                    continue
                }
                if current == "/" { return "/" }
                let resolvedParent = URL(fileURLWithPath: (current as NSString).deletingLastPathComponent)
                    .resolvingSymlinksInPath()
                return resolvedParent.appendingPathComponent((current as NSString).lastPathComponent).path
            } else {
                let err = errno
                if err == ENOENT {
                    let parent = URL(fileURLWithPath: (current as NSString).deletingLastPathComponent)
                        .resolvingSymlinksInPath()
                    let name = (current as NSString).lastPathComponent
                    return parent.appendingPathComponent(name).path
                }
                throw posixError(err, path: current)
            }
        }
        throw posixError(ELOOP, path: rawPath)
    }

    /// 確保目錄存在，並強制收緊為 POSIX `0o700`（對既有 `0o755` 目錄亦主動收斂）。
    static func ensurePrivateDirectory(at url: URL, fileManager: FileManager = .default) throws {
        let resolvedDir = url.resolvingSymlinksInPath().path
        var isDir: ObjCBool = false
        if !fileManager.fileExists(atPath: resolvedDir, isDirectory: &isDir) {
            try fileManager.createDirectory(
                atPath: resolvedDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
        } else if !isDir.boolValue {
            throw posixError(ENOTDIR, path: resolvedDir)
        }

        var st = stat()
        guard stat(resolvedDir, &st) == 0 else {
            let err = errno
            throw posixError(err, path: resolvedDir)
        }
        if st.st_uid == geteuid() && (st.st_mode & 0o777) != 0o700 {
            guard Darwin.chmod(resolvedDir, mode_t(0o700)) == 0 else {
                let err = errno
                throw posixError(err, path: resolvedDir)
            }
        }
    }

    /// 在目標實質檔案相同父目錄下，以 `O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW` 與 `0o600` 建立專用暫存檔，
    /// 完整寫入並 `fsync` 後以 `rename` 原子替換目標檔，全程零 `0o644` 權限空窗。
    static func writePrivateData(
        _ data: Data,
        to filePath: String,
        permissions: mode_t = 0o600,
        fileManager: FileManager = .default
    ) throws {
        let resolvedPath = try resolveTargetPath(filePath, fileManager: fileManager)
        var targetStat = stat()
        if stat(resolvedPath, &targetStat) == 0 && (targetStat.st_mode & S_IFMT) == S_IFDIR {
            throw posixError(EISDIR, path: resolvedPath)
        }

        let parentPath = (resolvedPath as NSString).deletingLastPathComponent
        let baseName = (resolvedPath as NSString).lastPathComponent
        var isDir: ObjCBool = false
        if !fileManager.fileExists(atPath: parentPath, isDirectory: &isDir) {
            try fileManager.createDirectory(
                atPath: parentPath,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
        } else if !isDir.boolValue {
            throw posixError(ENOTDIR, path: parentPath)
        }

        let pid = ProcessInfo.processInfo.processIdentifier
        var fd: Int32 = -1
        var tmpPath = ""
        for _ in 0..<3 {
            let candidate = (parentPath as NSString).appendingPathComponent(
                ".\(baseName)\(tempMarker)\(pid).\(UUID().uuidString)"
            )
            fd = Darwin.open(candidate, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, permissions)
            if fd >= 0 {
                tmpPath = candidate
                break
            }
            let err = errno
            if err != EEXIST {
                throw posixError(err, path: candidate)
            }
        }
        guard fd >= 0 else {
            throw posixError(EEXIST, path: resolvedPath)
        }

        var shouldUnlinkTmp = true
        var fdOpen = true
        defer {
            if fdOpen { _ = Darwin.close(fd) }
            if shouldUnlinkTmp && !tmpPath.isEmpty { _ = Darwin.unlink(tmpPath) }
        }

        // 防止嚴格 umask 剝除 owner 讀寫位元，強制精確對齊 permissions（預設 0o600）
        if Darwin.fchmod(fd, permissions) != 0 {
            let err = errno
            throw posixError(err, path: tmpPath)
        }

        if !data.isEmpty {
            try data.withUnsafeBytes { rawBuffer in
                guard let basePtr = rawBuffer.baseAddress else { return }
                var offset = 0
                while offset < rawBuffer.count {
                    let written = Darwin.write(fd, basePtr.advanced(by: offset), rawBuffer.count - offset)
                    if written > 0 {
                        offset += written
                    } else {
                        let err = errno
                        if written < 0 && err == EINTR {
                            continue
                        }
                        throw posixError(err == 0 ? EIO : err, path: tmpPath)
                    }
                }
            }
        }

        if Darwin.fsync(fd) != 0 {
            let err = errno
            throw posixError(err, path: tmpPath)
        }
        fdOpen = false
        if Darwin.close(fd) != 0 {
            let err = errno
            throw posixError(err, path: tmpPath)
        }

        if Darwin.rename(tmpPath, resolvedPath) != 0 {
            let err = errno
            throw posixError(err, path: resolvedPath)
        }
        shouldUnlinkTmp = false

        // Best-effort 同步父目錄 entry
        let dirFD = Darwin.open(parentPath, O_RDONLY | O_DIRECTORY)
        if dirFD >= 0 {
            _ = Darwin.fsync(dirFD)
            _ = Darwin.close(dirFD)
        }
    }

    /// 若既有一般檔屬於當前使用者且含有 group/other 權限位元（如舊版遺留 `0o644`），無損內容收緊為 `0o600`。
    static func tightenFilePermissionsIfNeeded(atPath rawPath: String, fileManager: FileManager = .default) {
        guard let resolved = try? resolveTargetPath(rawPath, fileManager: fileManager) else { return }
        var st = stat()
        guard stat(resolved, &st) == 0 else { return }
        guard (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == geteuid() else { return }
        if (st.st_mode & 0o077) != 0 {
            _ = Darwin.chmod(resolved, mode_t(0o600))
        }
    }

    /// 啟動期一次性收斂既有快取目錄、備份目錄與曾被舊版寫成 `0o644` 的憑證檔（支援傳入隔離目錄供 `--self-test` 驗證）。
    static func convergeUserCredentialPermissions(
        homeDirectory: String = NSHomeDirectory(),
        appSupportDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) {
        let homeURL = URL(fileURLWithPath: homeDirectory, isDirectory: true)
        let supportBase = appSupportDirectory ?? (
            fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? homeURL.appendingPathComponent("Library/Application Support", isDirectory: true)
        )

        // 1. UsageMeter 自家快取目錄（0o700）與內部檔案（0o600 + 清除殘留 .umtmp.）
        let cacheDir = supportBase.appendingPathComponent("UsageMeter", isDirectory: true)
        if fileManager.fileExists(atPath: cacheDir.path) {
            try? ensurePrivateDirectory(at: cacheDir, fileManager: fileManager)
            tightenDirectoryEntries(in: cacheDir, removeStaleTemps: true, fileManager: fileManager)
        }

        // 2. Claude / Grok 憑證與對應 .UsageMeterBackups
        let claudeDir = supportBase.appendingPathComponent("Claude", isDirectory: true)
        let grokDir = homeURL.appendingPathComponent(".grok", isDirectory: true)
        var candidateCredFiles: [URL] = [
            claudeDir.appendingPathComponent("config.json"),
            grokDir.appendingPathComponent("auth.json"),
        ]
        var candidateBackupDirs: [URL] = [
            claudeDir.appendingPathComponent(".UsageMeterBackups", isDirectory: true),
            grokDir.appendingPathComponent(".UsageMeterBackups", isDirectory: true),
        ]

        // 3. ~/.codex 與所有 ~/.codex-* 帳號目錄
        let defaultCodex = homeURL.appendingPathComponent(".codex", isDirectory: true)
        var codexHomes: [URL] = [defaultCodex]
        if let rootItems = try? fileManager.contentsOfDirectory(
            at: homeURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) {
            for item in rootItems where item.lastPathComponent.hasPrefix(".codex-") {
                var isDir: ObjCBool = false
                if fileManager.fileExists(atPath: item.path, isDirectory: &isDir), isDir.boolValue {
                    codexHomes.append(item)
                }
            }
        }
        for home in codexHomes {
            candidateCredFiles.append(home.appendingPathComponent("auth.json"))
            candidateBackupDirs.append(home.appendingPathComponent(".UsageMeterBackups", isDirectory: true))
            removeStaleTempFiles(in: home, fileManager: fileManager)
        }
        removeStaleTempFiles(in: claudeDir, fileManager: fileManager)
        removeStaleTempFiles(in: grokDir, fileManager: fileManager)

        for credURL in candidateCredFiles {
            tightenFilePermissionsIfNeeded(atPath: credURL.path, fileManager: fileManager)
        }
        for backupDir in candidateBackupDirs where fileManager.fileExists(atPath: backupDir.path) {
            try? ensurePrivateDirectory(at: backupDir, fileManager: fileManager)
            tightenDirectoryEntries(in: backupDir, removeStaleTemps: true, fileManager: fileManager)
        }
    }

    private static func tightenDirectoryEntries(
        in dir: URL,
        removeStaleTemps: Bool,
        fileManager: FileManager
    ) {
        guard let items = try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for item in items {
            if item.lastPathComponent.contains(tempMarker) {
                if removeStaleTemps {
                    unlinkStaleTempFileIfSafe(item)
                }
                continue
            }
            tightenFilePermissionsIfNeeded(atPath: item.path, fileManager: fileManager)
        }
    }

    private static func removeStaleTempFiles(in dir: URL, fileManager: FileManager) {
        guard let items = try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for item in items where item.lastPathComponent.contains(tempMarker) {
            unlinkStaleTempFileIfSafe(item)
        }
    }

    private static func unlinkStaleTempFileIfSafe(_ item: URL) {
        let path = item.path
        var st = stat()
        guard lstat(path, &st) == 0 else { return }
        guard (st.st_mode & S_IFMT) != S_IFDIR, st.st_uid == geteuid() else { return }

        let name = item.lastPathComponent
        if let range = name.range(of: tempMarker) {
            let suffix = name[range.upperBound...]
            let parts = suffix.split(separator: ".", maxSplits: 1)
            if parts.count == 2,
               let pid = pid_t(parts[0]),
               pid > 0,
               UUID(uuidString: String(parts[1])) != nil {
                let age = Date().timeIntervalSince1970 - Double(st.st_mtimespec.tv_sec)
                if age < 30 && (pid == getpid() || Darwin.kill(pid, 0) == 0) {
                    return
                }
            }
        }
        _ = Darwin.unlink(path)
    }

    private static func posixError(_ code: Int32, path: String) -> NSError {
        NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(code),
            userInfo: [
                NSFilePathErrorKey: path,
                NSLocalizedDescriptionKey: "\(String(cString: strerror(code))) (\(path))"
            ]
        )
    }
}
