import Foundation

/// Application Support 檔案快取 — 避免每次 refresh 都碰 Keychain 彈密碼。
/// 僅存本機專用資料（UsageMeter 自己的 token 快取、Claude Safe Storage 金鑰副本）。
enum AppSupportCache {
    static var directory: URL {
        directory(baseDirectory: nil)
    }

    static func directory(baseDirectory: URL? = nil, fileManager: FileManager = .default, readOnly: Bool = false) -> URL {
        let base = baseDirectory
            ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = base.appendingPathComponent("UsageMeter", isDirectory: true)
        if !readOnly {
            try? AtomicSecureFile.ensurePrivateDirectory(at: dir, fileManager: fileManager)
        }
        return dir
    }

    static func fileURL(_ name: String, baseDirectory: URL? = nil, fileManager: FileManager = .default, readOnly: Bool = false) -> URL {
        directory(baseDirectory: baseDirectory, fileManager: fileManager, readOnly: readOnly).appendingPathComponent(name)
    }

    static func readData(_ name: String, baseDirectory: URL? = nil, fileManager: FileManager = .default, readOnly: Bool = false) -> Data? {
        let url = fileURL(name, baseDirectory: baseDirectory, fileManager: fileManager, readOnly: readOnly)
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        if !readOnly {
            AtomicSecureFile.tightenFilePermissionsIfNeeded(atPath: url.path, fileManager: fileManager)
        }
        return try? Data(contentsOf: url)
    }

    static func writeData(_ data: Data, name: String, baseDirectory: URL? = nil, fileManager: FileManager = .default) {
        let url = fileURL(name, baseDirectory: baseDirectory, fileManager: fileManager)
        try? AtomicSecureFile.writePrivateData(data, to: url.path, fileManager: fileManager)
    }

    static func remove(_ name: String, baseDirectory: URL? = nil, fileManager: FileManager = .default) {
        let url = fileURL(name, baseDirectory: baseDirectory, fileManager: fileManager)
        try? fileManager.removeItem(at: url)
    }
}
