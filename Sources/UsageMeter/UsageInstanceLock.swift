import Foundation
import Darwin

/// 只鎖選單列常駐程序。持有開啟的檔案直到退出，異常結束也會自動釋放。
final class UsageInstanceLock {
    private let fd: Int32

    init?(directory: URL) throws {
        try AtomicSecureFile.ensurePrivateDirectory(at: directory)
        let path = directory.appendingPathComponent("instance.lock").path
        let file = Darwin.open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG else {
            Darwin.close(file)
            throw POSIXError(.EACCES)
        }
        guard flock(file, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            Darwin.close(file)
            if code == EWOULDBLOCK { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        fd = file
    }

    deinit { Darwin.close(fd) }
}
