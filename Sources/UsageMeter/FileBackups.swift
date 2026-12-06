import Foundation

enum FileBackups {
    static func backupBeforeWrite(path: String, tag: String, keep: Int = 3) throws {
        let fm = FileManager.default
        let resolvedPath = (try? AtomicSecureFile.resolveTargetPath(path, fileManager: fm)) ?? path
        let source = URL(fileURLWithPath: resolvedPath)
        guard fm.fileExists(atPath: source.path) else { return }
        let sourceData = try Data(contentsOf: source)
        _ = try stageBackupData(sourceData, forResolvedPath: resolvedPath, tag: tag, fileManager: fm)
        finalizeBackup(forResolvedPath: resolvedPath, tag: tag, keep: keep, fileManager: fm)
    }

    /// 於寫回前先將已核驗快照位元組寫入 `.UsageMeterBackups`（避免在最終 CAS 交換前重讀磁碟或混入慢速 `fsync`）；
    /// 若後續 CAS 因外部行程搶先輪替而放棄提交，呼叫端可直接移除回傳之暫存備份檔。
    static func stageBackupData(
        _ sourceData: Data,
        forResolvedPath resolvedPath: String,
        tag: String,
        fileManager: FileManager = .default
    ) throws -> URL {
        let source = URL(fileURLWithPath: resolvedPath)
        let dir = source.deletingLastPathComponent().appendingPathComponent(".UsageMeterBackups", isDirectory: true)
        try AtomicSecureFile.ensurePrivateDirectory(at: dir, fileManager: fileManager)

        let stamp = backupStamp()
        let prefix = "\(source.lastPathComponent).\(tag)."
        var backup = dir.appendingPathComponent("\(prefix)\(stamp).bak")
        if fileManager.fileExists(atPath: backup.path) {
            backup = dir.appendingPathComponent("\(prefix)\(stamp)-\(UUID().uuidString.prefix(6)).bak")
        }
        try AtomicSecureFile.writePrivateData(sourceData, to: backup.path, fileManager: fileManager)
        return backup
    }

    static func finalizeBackup(
        forResolvedPath resolvedPath: String,
        tag: String,
        keep: Int = 3,
        fileManager: FileManager = .default
    ) {
        let source = URL(fileURLWithPath: resolvedPath)
        let dir = source.deletingLastPathComponent().appendingPathComponent(".UsageMeterBackups", isDirectory: true)
        let prefix = "\(source.lastPathComponent).\(tag)."
        pruneBackups(in: dir, prefix: prefix, keep: keep, fileManager: fileManager)
    }

    private static func backupStamp() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return f.string(from: Date())
    }

    private static func pruneBackups(in dir: URL, prefix: String, keep: Int, fileManager: FileManager = .default) {
        let keys: Set<URLResourceKey> = [.creationDateKey, .contentModificationDateKey]
        guard let urls = try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys)) else { return }
        let matches = urls.filter { $0.lastPathComponent.hasPrefix(prefix) && $0.lastPathComponent.hasSuffix(".bak") }
        guard matches.count > keep else { return }

        let sorted = matches.sorted {
            let l = ((try? $0.resourceValues(forKeys: keys).creationDate)
                     ?? (try? $0.resourceValues(forKeys: keys).contentModificationDate)) ?? .distantPast
            let r = ((try? $1.resourceValues(forKeys: keys).creationDate)
                     ?? (try? $1.resourceValues(forKeys: keys).contentModificationDate)) ?? .distantPast
            return l > r
        }
        for old in sorted.dropFirst(keep) {
            try? fileManager.removeItem(at: old)
        }
    }
}
