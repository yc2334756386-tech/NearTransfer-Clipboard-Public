import Foundation

/// Monotonic time and a short smoothing window avoid wall-clock jumps and
/// resetting the speed when a verified block replaces in-flight byte counts.
struct TransferRateMeter {
    private var previous: (Int64, TimeInterval)?
    private var smoothed = 0.0
    mutating func sample(bytes: Int64, uptime: TimeInterval) -> Double {
        defer { previous = (bytes, uptime) }
        guard let (old, time) = previous, uptime > time else { smoothed = 0; return 0 }
        let delta = bytes - old
        guard delta > 0 else { smoothed = 0; return 0 }
        let rate = Double(delta) / (uptime - time)
        smoothed = smoothed == 0 ? rate : smoothed * 0.35 + rate * 0.65
        return smoothed
    }
}

/// Scheduling is serialized across async starts/refills and background handoff.
actor TransferGate {
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func acquire() async {
        if !held { held = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        if waiters.isEmpty { held = false }
        else { waiters.removeFirst().resume() }
    }
}

/// Byte progress is volatile; only verified chunks enter the durable journal.
final class TransferProgress: @unchecked Sendable {
    static let shared = TransferProgress()
    private let lock = NSLock()
    private var values: [String: [Int: [Int: Int64]]] = [:]
    func update(_ id: String, generation: Int, index: Int, bytes: Int64) {
        lock.withLock { values[id, default: [:]][generation, default: [:]][index] = max(0, bytes) }
    }
    func bytes(_ id: String, generation: Int, completed: Set<Int>, sizes: (Int) -> Int64) -> Int64 {
        lock.withLock {
            (values[id]?[generation] ?? [:]).reduce(0) { result, item in
                completed.contains(item.key) ? result : result + min(item.value, sizes(item.key))
            }
        }
    }
    func clear(_ id: String) { lock.withLock { _ = values.removeValue(forKey: id) } }
}
