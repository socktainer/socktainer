import Foundation

/// Polls `condition` until it returns true or `timeoutSeconds` elapses — avoids a fixed
/// sleep in tests that wait on an async background task (e.g. a detached observer).
func pollUntil(timeoutSeconds: Double, _ condition: () async -> Bool) async throws -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while Date() < deadline {
        if await condition() { return true }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    return await condition()
}

private actor Received<Value: Sendable> {
    private(set) var value: Value?
    func set(_ value: Value) { self.value = value }
}

/// The value of `task`, or nil after 30s: awaiting one that never ends would hang the suite.
func boundedValue<Value: Sendable>(_ task: Task<Value, Never>) async throws -> Value? {
    let received = Received<Value>()
    Task { await received.set(task.value) }
    _ = try await pollUntil(timeoutSeconds: 30) { await received.value != nil }
    return await received.value
}
