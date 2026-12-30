import Foundation

/// Containers whose volumes or root filesystem are being filled on the host. That replaces
/// the image file, so nothing may start or rebuild such a container until it is done, and
/// nothing may be filled while the container starts.
final class PendingCopyUps: @unchecked Sendable {
    static let shared = PendingCopyUps()

    private let lock = NSLock()
    private var creates: [String: Int] = [:]
    private var starts: [String: Int] = [:]
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var startWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    /// Waits for a start under the same name, which may be of a container removed since.
    func begin(containerId: String) async {
        while !beginUnlessStarting(containerId: containerId) {
            await waitUntilStarted(containerId: containerId)
        }
    }

    /// False when the container is starting: its guest may already have the old image open.
    func beginUnlessStarting(containerId: String) -> Bool {
        lock.withLock {
            guard starts[containerId] == nil else { return false }
            creates[containerId, default: 0] += 1
            return true
        }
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

    func duringStart<Started>(containerId: String, _ start: () async throws -> Started) async rethrows -> Started {
        while !beginStartUnlessPending(containerId: containerId) {
            await waitUntilFinished(containerId: containerId)
        }
        defer { finishStart(containerId: containerId) }
        return try await start()
    }

    private func beginStartUnlessPending(containerId: String) -> Bool {
        lock.withLock {
            guard creates[containerId] == nil else { return false }
            starts[containerId, default: 0] += 1
            return true
        }
    }

    private func finishStart(containerId: String) {
        let released = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard let remaining = starts[containerId], remaining > 1 else {
                starts[containerId] = nil
                return startWaiters.removeValue(forKey: containerId) ?? []
            }
            starts[containerId] = remaining - 1
            return []
        }
        released.forEach { $0.resume() }
    }

    func hasWaiters(containerId: String) -> Bool {
        lock.withLock { waiters[containerId] != nil || startWaiters[containerId] != nil }
    }

    private func waitUntilStarted(containerId: String) async {
        await withCheckedContinuation { continuation in
            let isStarting = lock.withLock {
                guard starts[containerId] != nil else { return false }
                startWaiters[containerId, default: []].append(continuation)
                return true
            }
            if !isStarting { continuation.resume() }
        }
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
