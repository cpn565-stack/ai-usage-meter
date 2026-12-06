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

    struct FileSnapshot: Sendable {
        let resolvedPath: String
        let dev: dev_t
        let ino: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let data: Data
    }

    /// 讀取目標檔案的一致性快照（拒絕符號連結葉節點本身、確認一般檔身分，並驗證讀取前後 `stat` 與內容長度一致）。
    static func readSnapshot(at rawPath: String, fileManager: FileManager = .default) throws -> FileSnapshot {
        let resolvedPath = try resolveTargetPath(rawPath, fileManager: fileManager)
        let fd = Darwin.open(resolvedPath, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            let err = errno
            throw posixError(err, path: resolvedPath)
        }
        defer { _ = Darwin.close(fd) }

        var st1 = stat()
        guard Darwin.fstat(fd, &st1) == 0 else {
            let err = errno
            throw posixError(err, path: resolvedPath)
        }
        guard (st1.st_mode & S_IFMT) == S_IFREG else {
            throw posixError(EPERM, path: resolvedPath)
        }

        let content = try readAllBytes(fromFD: fd, expectedSize: Int(max(0, st1.st_size)), path: resolvedPath)

        var st2 = stat()
        guard Darwin.fstat(fd, &st2) == 0 else {
            let err = errno
            throw posixError(err, path: resolvedPath)
        }
        guard st1.st_dev == st2.st_dev,
              st1.st_ino == st2.st_ino,
              st1.st_size == st2.st_size,
              st1.st_mtimespec.tv_sec == st2.st_mtimespec.tv_sec,
              st1.st_mtimespec.tv_nsec == st2.st_mtimespec.tv_nsec,
              Int64(content.count) == Int64(st2.st_size) else {
            throw posixError(EAGAIN, path: resolvedPath)
        }

        return FileSnapshot(
            resolvedPath: resolvedPath,
            dev: st2.st_dev,
            ino: st2.st_ino,
            size: st2.st_size,
            mtimeSec: st2.st_mtimespec.tv_sec,
            mtimeNsec: st2.st_mtimespec.tv_nsec,
            data: content
        )
    }

    private static func readAllBytes(fromFD fd: Int32, expectedSize: Int, path: String) throws -> Data {
        var out = Data()
        if expectedSize > 0 {
            out.reserveCapacity(expectedSize)
        }
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = chunk.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.read(fd, base, rawBuf.count)
            }
            if n > 0 {
                out.append(chunk, count: n)
            } else if n == 0 {
                break
            } else {
                let err = errno
                if err == EINTR { continue }
                throw posixError(err == 0 ? EIO : err, path: path)
            }
        }
        return out
    }

    private static func matchesSnapshot(_ expected: FileSnapshot, atExactPath path: String) -> Bool {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }

        var st1 = stat()
        guard Darwin.fstat(fd, &st1) == 0,
              (st1.st_mode & S_IFMT) == S_IFREG,
              st1.st_dev == expected.dev,
              st1.st_ino == expected.ino,
              st1.st_size == expected.size,
              st1.st_mtimespec.tv_sec == expected.mtimeSec,
              st1.st_mtimespec.tv_nsec == expected.mtimeNsec else {
            return false
        }
        guard let bytes = try? readAllBytes(fromFD: fd, expectedSize: Int(max(0, st1.st_size)), path: path),
              bytes == expected.data else {
            return false
        }
        var st2 = stat()
        guard Darwin.fstat(fd, &st2) == 0,
              st2.st_dev == expected.dev,
              st2.st_ino == expected.ino,
              st2.st_size == expected.size,
              st2.st_mtimespec.tv_sec == expected.mtimeSec,
              st2.st_mtimespec.tv_nsec == expected.mtimeNsec else {
            return false
        }
        return true
    }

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

    /// 先完成 `0o600` 暫存檔寫入與 `fsync`，再以 `renamex_np(..., RENAME_SWAP)` 原子交換目標檔並立即核對被置換出的舊檔快照；
    /// 若序列化／備份／`fsync`／交換瞬間已有外部行程輪替、覆寫、刪除或改指符號連結，立即無損回滾外部檔案並回傳 `false`。
    static func replacePrivateDataIfUnchanged(
        _ data: Data,
        expecting expected: FileSnapshot,
        to filePath: String,
        permissions: mode_t = 0o600,
        fileManager: FileManager = .default,
        beforeSwapHookForTest: (() throws -> Void)? = nil
    ) throws -> Bool {
        guard let initialResolved = try? resolveTargetPath(filePath, fileManager: fileManager),
              initialResolved == expected.resolvedPath else {
            return false
        }
        let resolvedPath = expected.resolvedPath
        let parentPath = (resolvedPath as NSString).deletingLastPathComponent
        let baseName = (resolvedPath as NSString).lastPathComponent
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: parentPath, isDirectory: &isDir), isDir.boolValue else {
            return false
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
        var tmpStat = stat()
        guard Darwin.fstat(fd, &tmpStat) == 0 else {
            let err = errno
            throw posixError(err, path: tmpPath)
        }
        let stagedDev = tmpStat.st_dev
        let stagedIno = tmpStat.st_ino

        fdOpen = false
        if Darwin.close(fd) != 0 {
            let err = errno
            throw posixError(err, path: tmpPath)
        }

        if let beforeSwapHookForTest {
            try beforeSwapHookForTest()
        }

        // 交換前快速預檢：若外部在序列化／備份／fsync 期間已改動、刪除或改指符號連結，完全不觸碰目標檔。
        guard (try? resolveTargetPath(filePath, fileManager: fileManager)) == resolvedPath,
              matchesSnapshot(expected, atExactPath: resolvedPath) else {
            return false
        }

        if Darwin.renamex_np(tmpPath, resolvedPath, UInt32(RENAME_SWAP)) == 0 {
            // 交換後核對 tmpPath 上被換出的實體檔案是否確為 expected 快照。
            if matchesSnapshot(expected, atExactPath: tmpPath) {
                _ = Darwin.unlink(tmpPath)
                shouldUnlinkTmp = false
                let dirFD = Darwin.open(parentPath, O_RDONLY | O_DIRECTORY)
                if dirFD >= 0 {
                    _ = Darwin.fsync(dirFD)
                    _ = Darwin.close(dirFD)
                }
                return true
            }

            // 微秒級跨行程競態：tmpPath 現持有外部剛寫入的新檔，若目標仍為本行程暫存檔則立即原位換回外部新檔。
            for _ in 0..<3 {
                var curTarget = stat()
                guard Darwin.lstat(resolvedPath, &curTarget) == 0 else { break }
                if curTarget.st_dev == stagedDev && curTarget.st_ino == stagedIno {
                    _ = Darwin.renamex_np(tmpPath, resolvedPath, UInt32(RENAME_SWAP))
                } else {
                    var curTmp = stat()
                    if Darwin.lstat(tmpPath, &curTmp) == 0,
                       curTmp.st_ino != stagedIno,
                       (curTmp.st_mtimespec.tv_sec > curTarget.st_mtimespec.tv_sec ||
                        (curTmp.st_mtimespec.tv_sec == curTarget.st_mtimespec.tv_sec &&
                         curTmp.st_mtimespec.tv_nsec > curTarget.st_mtimespec.tv_nsec)) {
                        _ = Darwin.renamex_np(tmpPath, resolvedPath, UInt32(RENAME_SWAP))
                    }
                    break
                }
            }
            return false
        } else {
            let err = errno
            if err == ENOENT {
                return false
            }
            if err == ENOTSUP || err == EINVAL {
                guard (try? resolveTargetPath(filePath, fileManager: fileManager)) == resolvedPath,
                      matchesSnapshot(expected, atExactPath: resolvedPath) else {
                    return false
                }
                if Darwin.rename(tmpPath, resolvedPath) != 0 {
                    let renErr = errno
                    throw posixError(renErr, path: resolvedPath)
                }
                shouldUnlinkTmp = false
                let dirFD = Darwin.open(parentPath, O_RDONLY | O_DIRECTORY)
                if dirFD >= 0 {
                    _ = Darwin.fsync(dirFD)
                    _ = Darwin.close(dirFD)
                }
                return true
            }
            throw posixError(err, path: resolvedPath)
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
