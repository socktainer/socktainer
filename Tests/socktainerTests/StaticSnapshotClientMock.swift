import ContainerAPIClient
import ContainerResource

@testable import socktainer

/// A `ClientContainerProtocol` mock that returns the same snapshot (nil: no such container), until
/// a test `set`s another, for `list`/`getContainer` and no-ops every mutating call except:
/// - `getContainer`, which runs `onGet` first, which may throw, and reports `.stopping` for
///   the first `stoppingGets` calls;
/// - `start`, which runs `onStart`, throws `startError` (dropping the snapshot first if
///   `goneAfterFailedStart`), or clears any stale exit code so a test's own
///   `ContainerExitCodeStore.shared.set(...)` starts fresh;
/// - `startRun`, which returns `startOutcome`, without starting, if set;
/// - `restart`, which throws `restartError`;
/// - `delete`, which throws `deleteError`, or `notFound` for another container's id, or records the native id;
/// - `wait`, which throws `waitError`.
actor StaticSnapshotClientMock: ClientContainerProtocol {
    private var snapshot: ContainerSnapshot?
    private let startError: (any Error)?
    private let restartError: (any Error)?
    private let deleteError: (any Error)?
    private let waitError: (any Error)?
    private let onGet: (@Sendable () async throws -> Void)?
    private var stoppingGets: Int
    private let goneAfterFailedStart: Bool
    private let startOutcome: ContainerStartOutcome?
    private let onStart: (@Sendable (String) async -> Void)?
    private(set) var deleted: [String] = []

    init(
        snapshot: ContainerSnapshot?, startError: (any Error)? = nil, restartError: (any Error)? = nil,
        deleteError: (any Error)? = nil, waitError: (any Error)? = nil,
        onGet: (@Sendable () async throws -> Void)? = nil, stoppingGets: Int = 0,
        goneAfterFailedStart: Bool = false, startOutcome: ContainerStartOutcome? = nil,
        onStart: (@Sendable (String) async -> Void)? = nil
    ) {
        self.snapshot = snapshot
        self.startError = startError
        self.restartError = restartError
        self.deleteError = deleteError
        self.waitError = waitError
        self.onGet = onGet
        self.stoppingGets = stoppingGets
        self.goneAfterFailedStart = goneAfterFailedStart
        self.startOutcome = startOutcome
        self.onStart = onStart
    }

    func set(_ snapshot: ContainerSnapshot?) { self.snapshot = snapshot }

    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { snapshot.map { [$0] } ?? [] }
    func getContainer(id: String) async throws -> ContainerSnapshot? {
        try await onGet?()
        guard stoppingGets > 0 else { return snapshot }
        stoppingGets -= 1
        var stopping = snapshot
        stopping?.status = .stopping
        return stopping
    }
    nonisolated func enforceContainerRunning(container: ContainerSnapshot) throws {}
    func start(id: String, detachKeys: String?) async throws {
        await onStart?(id)
        if let startError {
            if goneAfterFailedStart { snapshot = nil }
            throw startError
        }
        await ContainerExitCodeStore.shared.remove(id: id)
    }
    func startRun(id: String, hexId: String, reason: ContainerStartReason) async throws -> ContainerStartOutcome {
        if let startOutcome { return startOutcome }
        // It tries nothing.
        if let startError, startError is StartStateUnknownError { throw startError }
        return try await launchingStart(id: id, hexId: hexId, reason: reason)
    }
    func stop(id: String, signal: String?, timeout: Int?) async throws {}
    func restart(id: String, signal: String?, timeout: Int?) async throws {
        if let restartError { throw restartError }
    }
    func kill(id: String, signal: String?) async throws {}
    func delete(id: String) async throws {
        if let deleteError { throw deleteError }
        guard let snapshot, id == snapshot.id || id == DockerContainerID.hexId(for: snapshot) else { throw ClientContainerError.notFound(id: id) }
        deleted.append(snapshot.id)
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

    // `start` and `restart` of a mock launch a run each time.
    func startRun(id: String, hexId: String, reason: ContainerStartReason) async throws -> ContainerStartOutcome {
        try await launchingStart(id: id, hexId: hexId, reason: reason)
    }

    /// `start` with the bookkeeping of `ClientContainerService.launch`, in `store` when given.
    func launchingStart(
        id: String, hexId: String, reason: ContainerStartReason, store: RestartPolicyOverrideStore? = nil
    ) async throws -> ContainerStartOutcome {
        guard let attempts = await ContainerRestartState.shared.beginLaunch(id: id, reason: reason) else { return .superseded }
        let codeGeneration = await ContainerExitCodeStore.shared.beginLaunch(id: id, hexId: hexId)
        try await store?.recordStartIntent(id: hexId)
        do {
            try await start(id: id, detachKeys: nil)
        } catch {
            await ClientContainerService.recordFailedLaunch(id: id, hexId: hexId, error: error, codeGeneration: codeGeneration)
            throw ClientContainerError.startFailed(underlying: error, stopped: false, codeGeneration: codeGeneration)
        }
        try await store?.recordStarted(id: hexId, attempts: attempts)
        return .started(generation: await ContainerRestartState.shared.newRun(id: id))
    }

    func restartRun(id: String, hexId: String, signal: String?, timeout: Int?) async throws -> Int {
        do {
            try await restart(id: id, signal: signal, timeout: timeout)
        } catch ClientContainerError.startFailed(let error, let stopped, _) {
            let codeGeneration = await ContainerExitCodeStore.shared.beginLaunch(id: id, hexId: hexId)
            await ClientContainerService.recordFailedLaunch(id: id, hexId: hexId, error: error, codeGeneration: codeGeneration)
            throw ClientContainerError.startFailed(underlying: error, stopped: stopped, codeGeneration: codeGeneration)
        }
        await ContainerRestartState.shared.reset(id: id)
        return await ContainerRestartState.shared.newRun(id: id)
    }
}
