import Foundation

/// FIFO permits. Per-provider gates are acquired before the global gate, never
/// vice versa, and no parent task owns a permit while waiting for children.
actor FetchGate {
    private let limit: Int
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var peak = 0

    init(limit: Int) { self.limit = max(1, limit) }

    private func acquire() async {
        if running < limit {
            running += 1
            peak = max(peak, running)
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty {
            running -= 1
        } else {
            // Transfer the permit directly; a new caller cannot jump the queue.
            waiters.removeFirst().resume()
        }
    }

    func run<T>(_ operation: @Sendable () async throws -> T) async throws -> T {
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        return try await operation()
    }
}
