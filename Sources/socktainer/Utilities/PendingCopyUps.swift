import Foundation

/// Containers whose create is still filling their volumes. Copy-up replaces the
/// volume's image file, so nothing may start or rebuild such a container until it is done.
final class PendingCopyUps: @unchecked Sendable {
    static let shared = PendingCopyUps()

    private let lock = NSLock()
    private var creates: [String: Int] = [:]
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    func begin(containerId: String) {
        lock.withLock { creates[containerId, default: 0] += 1 }
    }

    func finish(containerId: String) {
        let released = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard let remaining = creates[containerId], remaining > 1 else {
                creates[containerId] = nil
                return waiters.removeValue(forKey: containerId) ?? []
            }
            creates[containerId] = remaining - 1
            return []
        }
        released.forEach { $0.resume() }
    }

    func hasWaiters(containerId: String) -> Bool {
        lock.withLock { waiters[containerId] != nil }
    }

    func waitUntilFinished(containerId: String) async {
        await withCheckedContinuation { continuation in
            let isPending = lock.withLock {
                guard creates[containerId] != nil else { return false }
                waiters[containerId, default: []].append(continuation)
                return true
            }
            if !isPending { continuation.resume() }
        }
    }
}
