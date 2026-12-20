import ContainerAPIClient
import ContainerResource

@testable import socktainer

/// A `ClientContainerProtocol` mock that always returns the same fixed snapshot (nil: no such
/// container) for `list`/`getContainer` and no-ops every mutating call except:
/// - `getContainer`, which runs `onGet` first, which may throw, and reports `.stopping` for
///   the first `stoppingGets` calls;
/// - `start`, which throws `startError`, or clears any stale exit code so a test's own
///   `ContainerExitCodeStore.shared.set(...)` starts fresh;
/// - `restart`, which throws `restartError`;
/// - `delete`, which throws `deleteError` or records the id;
/// - `wait`, which throws `waitError`.
actor StaticSnapshotClientMock: ClientContainerProtocol {
    private let snapshot: ContainerSnapshot?
    private let startError: (any Error)?
    private let restartError: (any Error)?
    private let deleteError: (any Error)?
    private let waitError: (any Error)?
    private let onGet: (@Sendable () async throws -> Void)?
    private var stoppingGets: Int
    private(set) var deleted: [String] = []

    init(
        snapshot: ContainerSnapshot?, startError: (any Error)? = nil, restartError: (any Error)? = nil,
        deleteError: (any Error)? = nil, waitError: (any Error)? = nil,
        onGet: (@Sendable () async throws -> Void)? = nil, stoppingGets: Int = 0
    ) {
        self.snapshot = snapshot
        self.startError = startError
        self.restartError = restartError
        self.deleteError = deleteError
        self.waitError = waitError
        self.onGet = onGet
        self.stoppingGets = stoppingGets
    }

    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { snapshot.map { [$0] } ?? [] }
    func getContainer(id: String) async throws -> ContainerSnapshot? {
        try await onGet?()
        guard stoppingGets > 0, var stopping = snapshot else { return snapshot }
        stoppingGets -= 1
        stopping.status = .stopping
        return stopping
    }
    nonisolated func enforceContainerRunning(container: ContainerSnapshot) throws {}
    func start(id: String, detachKeys: String?) async throws {
        if let startError { throw startError }
        await ContainerExitCodeStore.shared.remove(id: id)
    }
    func stop(id: String, signal: String?, timeout: Int?) async throws {}
    func restart(id: String, signal: String?, timeout: Int?) async throws {
        if let restartError { throw restartError }
    }
    func kill(id: String, signal: String?) async throws {}
    func delete(id: String) async throws {
        if let deleteError { throw deleteError }
        deleted.append(id)
    }
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait {
        if let waitError { throw waitError }
        return RESTContainerWait(statusCode: 0)
    }
    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64) {
        ([], 0)
    }
}

// Test-only clients have no Apple Container staged-file store. Production
// conformers must implement this requirement explicitly; no mock falls back
// to a real ClientContainerService and touches native container state.
extension ClientContainerProtocol {
    func prepareForStart(container: ContainerSnapshot) async throws {}
    func rename(id: String, newName: String) async throws {}
}
