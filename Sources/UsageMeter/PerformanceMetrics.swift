import Foundation
import os.log

/// No credential data, account labels or paths. Intervals are visible in Instruments.
/// Counters are opt-in (USAGEMETER_PERF=1) or enabled by offline self-tests.
enum PerfMetrics {
    private static let log = OSLog(subsystem: "com.mike.usagemeter", category: .pointsOfInterest)
    private static let lock = NSLock()
    private static var counts: [String: Int] = [:]
    private static var enabled = ProcessInfo.processInfo.environment["USAGEMETER_PERF"] == "1"

    static func begin(_ name: StaticString) -> OSSignpostID {
        let id = OSSignpostID(log: log)
        os_signpost(.begin, log: log, name: name, signpostID: id)
        return id
    }
    static func end(_ name: StaticString, _ id: OSSignpostID) {
        os_signpost(.end, log: log, name: name, signpostID: id)
    }
    static func event(_ name: StaticString) {
        os_signpost(.event, log: log, name: name)
    }
    static func count(_ name: String) {
        lock.lock(); defer { lock.unlock() }
        if enabled { counts[name, default: 0] += 1 }
    }
    static func resetForTest() {
        lock.lock(); defer { lock.unlock() }
        enabled = true
        counts = [:]
    }
    static func snapshot() -> [String: Int] {
        lock.lock(); defer { lock.unlock() }
        return counts
    }
}
