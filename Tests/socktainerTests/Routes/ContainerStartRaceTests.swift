import ContainerAPIClient
import ContainerResource
import ContainerizationError
import ContainerizationOS
import Foundation
import Logging
import Synchronization
import Testing
import Vapor
import VaporTesting

@testable import socktainer

@Suite("ContainerStartRoute — a lost start race vs a failed start")
struct ContainerStartAlreadyRunningTests {
    @Test(
        "only a refusal naming a booted or running state means already started",
        arguments: [
            ("container expected to be in created state, got: booted", true),
            ("container expected to be in created state, got: running", true),
            ("container expected to be in booted state, got: running", true),
            ("container expected to be in booted state, got: stopped", false),
            ("container expected to be in created state, got: shuttingDown", false),
            ("no runtime client exists: container is stopped", false),
            ("cannot configure IPv6 port forwarding for container with unknown IPv6 address", false),
        ])
    func predicate(message: String, started: Bool) {
        #expect(isBenignStartRace(ContainerizationError(.invalidState, message: message)) == started)
    }

    private func start(
        _ client: StaticSnapshotClientMock, _ id: String, expect status: HTTPStatus, broadcaster: EventBroadcaster = EventBroadcaster()
    ) async throws {
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = broadcaster
            try app.register(collection: ContainerStartRoute(client: client))
            try await app.testing().test(.POST, "/v1.51/containers/\(id)/start") { res async in
                #expect(res.status == status)
            }
        }
    }

    private func snapshot(_ id: String, status: RuntimeStatus = .stopped) throws -> ContainerSnapshot {
        try makeContainerSnapshot(nativeId: id, ip: "192.168.65.91", network: "default", labels: [:], status: status)
    }

    /// Ends the observer a successful start armed.
    private func cleanUp(_ id: String) async {
        await ContainerRestartState.shared.reset(id: id)
        await ContainerExitCodeStore.shared.set(id: id, code: ContainerExitCodeStore.waitFailureSentinel)
    }

    @Test(
        "a refusal in any other state fails the start; it used to be reported as started",
        arguments: [
            "container expected to be in booted state, got: stopped",
            "container expected to be in created state, got: shuttingDown",
        ])
    func otherStateFails(message: String) async throws {
        let error = ContainerizationError(.invalidState, message: message)
        try await start(
            StaticSnapshotClientMock(snapshot: snapshot("other-state"), startError: error), "other-state", expect: .internalServerError)
    }

    @Test("a failed start is an error even if another start has the container running by then")
    func failsDespiteLaterRun() async throws {
        let id = "failed-running-since"
        let client = StaticSnapshotClientMock(
            snapshot: try snapshot(id, status: .running), startError: ContainerizationError(.internalError, message: "no"))
        let broadcaster = EventBroadcaster()
        try await start(client, id, expect: .internalServerError, broadcaster: broadcaster)
        #expect(try await !broadcaster.emittedRecently(id: DockerContainerID.hexId(for: snapshot(id)), action: "start", within: 60))
    }

    @Test("a start of a running container succeeds and reports no run")
    func alreadyRunning() async throws {
        let id = "already-running-start"
        let generation = await ContainerRestartState.shared.currentGeneration(id: id)
        let broadcaster = EventBroadcaster()
        let client = StaticSnapshotClientMock(snapshot: try snapshot(id, status: .running), startOutcome: .alreadyRunning)
        try await start(client, id, expect: .noContent, broadcaster: broadcaster)
        #expect(try await !broadcaster.emittedRecently(id: DockerContainerID.hexId(for: snapshot(id)), action: "start", within: 60))
        #expect(await ContainerRestartState.shared.isCurrent(id: id, generation: generation), "its restart policy still applies")
    }

    @Test("a manual start during a restart backoff supersedes the restart")
    func manualStartDuringBackoff() async throws {
        let id = "manual-start-during-backoff"
        await ContainerRestartState.shared.markPendingRestart(id: id)
        let generation = await ContainerRestartState.shared.currentGeneration(id: id)
        try await start(StaticSnapshotClientMock(snapshot: snapshot(id)), id, expect: .noContent)
        #expect(await !ContainerRestartState.shared.isPendingRestart(id: id))
        #expect(await !ContainerRestartState.shared.isCurrent(id: id, generation: generation))
        await cleanUp(id)
    }

    @Test("a start that could not look the container up records a code only if it could remove it, never started and --rm", arguments: [true, false])
    func stateUnknown(neverStarted: Bool) async throws {
        let id = "start-state-unknown-\(neverStarted)"
        var container = try snapshot(id)
        container.startedDate = neverStarted ? nil : Date()
        await ContainerInfoCache.shared.markAutoRemove(hexId: DockerContainerID.hexId(for: container), nativeId: id)
        await ContainerExitCodeStore.shared.set(id: id, code: 0)
        let client = StaticSnapshotClientMock(
            snapshot: container, startError: StartStateUnknownError(underlying: ContainerizationError(.interrupted, message: "")))
        try await start(client, id, expect: .internalServerError)
        #expect(await ContainerExitCodeStore.shared.get(id: id) == (neverStarted ? 128 : 0), "for a wait on its removal")
        #expect(await client.deleted == (neverStarted ? [id] : []), "or `docker run --rm` waits for its removal forever")
        _ = await ContainerInfoCache.shared.consumeAutoRemove(id: id)
        await ContainerExitCodeStore.shared.remove(id: id)
    }

    @Test("a start by the hex id starts the native id, under which an attach parks")
    func startsByNativeId() async throws {
        let id = "start-by-native-id"
        let started = Recorded<String>()
        let client = StaticSnapshotClientMock(snapshot: try snapshot(id), onStart: { await started.add($0) })
        try await start(client, DockerContainerID.hexId(for: snapshot(id)), expect: .noContent)
        #expect(await started.values == [id])
        await cleanUp(id)
    }

    private static func bootstrapFailed(_ cause: any Error) -> any Error {
        ContainerizationError(.internalError, message: "failed to bootstrap container", cause: cause)
    }

    /// A not-found, even one wrapped by a failed bootstrap, is 404 only once the container is
    /// gone; something else missing, such as its network, stays 500.
    @Test(
        "a not-found start is 404 only if the container is gone",
        arguments: [
            ("removed-client", ClientContainerError.notFound(id: "removed-client") as any Error, true, HTTPStatus.notFound),
            ("removed", ContainerizationError(.notFound, message: "container removed not found"), true, .notFound),
            ("removed-wrapped", bootstrapFailed(ContainerizationError(.notFound, message: "container not found")), true, .notFound),
            ("no-network", ContainerizationError(.notFound, message: "network default not found"), false, .internalServerError),
            ("no-network-wrapped", bootstrapFailed(ContainerizationError(.notFound, message: "network default not found")), false, .internalServerError),
        ])
    func notFound(id: String, error: any Error, gone: Bool, status: HTTPStatus) async throws {
        let client = StaticSnapshotClientMock(snapshot: try snapshot(id), startError: error, goneAfterFailedStart: gone)
        try await start(client, id, expect: status)
    }
}

/// Apple Container 1.8.0's `ContainersService` for one container: `bootstrap` of a booted
/// container and `startProcess` of a running init process return success, doing nothing.
private actor FakeAppleContainer {
    private var snapshot: ContainerSnapshot
    /// The number of the current run; one running from the beginning is 0.
    private(set) var launches = 0
    /// The last run that exited.
    private var exitedRun = -1
    private var exits: [(run: Int, continuation: CheckedContinuation<Void, Never>)] = []
    /// Its own slots, not the shared ones: a start that hangs must not hold up other tests.
    nonisolated let admission = VMLifecycleAdmission(limit: VMLifecycleAdmission.defaultLimit)

    init(_ id: String, status: RuntimeStatus = .stopped) throws {
        snapshot = try makeContainerSnapshot(nativeId: id, ip: "192.168.65.120", network: "default", labels: [:], status: status)
        snapshot.startedDate = status == .running ? Date() : nil
    }

    func get() -> ContainerSnapshot { snapshot }

    /// The run its process will be.
    func bootstrap() async -> Int {
        // Lets concurrent starts interleave.
        await Task.yield()
        return snapshot.status == .running ? launches : launches + 1
    }

    func start() {
        guard snapshot.status != .running else { return }
        snapshot.status = .running
        snapshot.startedDate = Date()
        launches += 1
    }

    /// Apple stops what a failed start booted.
    func beginStopping() { snapshot.status = .stopping }

    /// The init process exits; Apple reports the container running until `stop`.
    func exit() {
        exitedRun = launches
        for exit in exits where exit.run <= launches { exit.continuation.resume() }
        exits.removeAll { $0.run <= launches }
    }

    func stop() {
        exit()
        snapshot.status = .stopped
    }

    /// Of `run`, even once another launched; nil: the current one.
    func waitForExit(run: Int? = nil) async {
        let run = run ?? launches
        if run > exitedRun { await withCheckedContinuation { exits.append((run, $0)) } }
    }

    /// The steps of a start of it, whose init process exits with `code`.
    nonisolated func steps(
        code: Int32 = 5, startError: (any Error)? = nil, onStart: @escaping @Sendable () async -> Void = {},
        onExit: @escaping @Sendable () async -> Void = {}
    ) -> ContainerStartSteps {
        ContainerStartSteps(
            lookup: { await self.get() },
            prepare: { _ in },
            bootstrap: { _ in
                let run = await self.bootstrap()
                return FakeInitProcess(container: self, run: run, code: code, startError: startError, onStart: onStart, onExit: onExit)
            },
            beforeStart: { _ in },
            waitForExit: { _ in
                await self.waitForExit()
                return code
            },
            retryDelayNs: 0,
            admission: admission)
    }
}

private struct FakeInitProcess: ClientProcess {
    let id = "init"
    let container: FakeAppleContainer
    let run: Int
    let code: Int32
    let startError: (any Error)?
    let onStart: @Sendable () async -> Void
    /// Runs before `wait` returns.
    let onExit: @Sendable () async -> Void
    func start() async throws {
        await onStart()
        if let startError { throw startError }
        await container.start()
    }
    func resize(_ size: ContainerizationOS.Terminal.Size) async throws {}
    func kill(_ signal: Int32) async throws {}
    func wait() async throws -> Int32 {
        await container.waitForExit(run: run)
        await onExit()
        return code
    }
}

private actor Recorded<Value: Sendable> {
    var values: [Value] = []
    func add(_ value: Value) { values.append(value) }
}

/// Holds whoever waits until opened. Open it in a `defer`, so a test that gives up holds nothing.
private final class Latch: Sendable {
    private let state = Mutex<(opened: Bool, reached: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, false, []))

    var reached: Bool { state.withLock { $0.reached } }

    func wait() async {
        await withCheckedContinuation { continuation in
            let opened = state.withLock {
                $0.reached = true
                if !$0.opened { $0.waiters.append(continuation) }
                return $0.opened
            }
            if opened { continuation.resume() }
        }
    }

    func open() {
        let waiters = state.withLock { state in
            state.opened = true
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
    }
}

private struct Refused: Error {}

@Suite("ContainerLifecycleGate — starts, stops and restarts of one container")
struct ContainerLifecycleTests {
    private let codes = ContainerExitCodeStore.shared
    private let restarts = ContainerRestartState.shared

    @discardableResult
    private func start(
        _ id: String, _ steps: ContainerStartSteps, reason: ContainerStartReason = .user, attach: UUID? = nil
    ) async throws -> ContainerStartOutcome {
        try await ClientContainerService.startSerialized(id: id, hexId: "\(id)-hex", reason: reason, attach: attach, steps: steps)
    }

    private func generation(_ outcome: ContainerStartOutcome) throws -> Int {
        guard case .started(let generation) = outcome else { throw Refused() }
        return generation
    }

    private func reachable(_ latch: Latch) async throws {
        try #require(try await pollUntil(timeoutSeconds: 30) { latch.reached })
    }

    /// A `docker wait` that has registered: a later one would wait for the next run.
    private func awaitCode(_ id: String) async throws -> Task<Int32, Never> {
        let waiter = Task { await codes.waitForCode(id: id) }
        try #require(try await pollUntil(timeoutSeconds: 30) { await codes.isAwaited(id: id) })
        return waiter
    }

    @Test("of two concurrent starts, only one launches and observes the run")
    func oneLaunches() async throws {
        let id = "gate-race"
        let container = try FakeAppleContainer(id)
        async let first = start(id, container.steps())
        async let second = start(id, container.steps())
        let outcomes = try await [first, second]
        #expect(outcomes.filter { $0 == .alreadyRunning }.count == 1)
        #expect(outcomes.contains(.started(generation: await restarts.currentGeneration(id: id))))
        #expect(await container.launches == 1)
        await container.stop()
        #expect(await codes.waitForCode(id: id) == 5)
    }

    @Test("each run is observed at its own generation, a restart-policy restart's too")
    func ownGenerations() async throws {
        let id = "gate-generations"
        let container = try FakeAppleContainer(id)
        let first = try generation(try await start(id, container.steps()))
        await container.stop()
        let second = try generation(try await start(id, container.steps(), reason: .restartPolicy(after: first)))
        #expect(second != first)
        #expect(await restarts.count(id: id) == 1)
        #expect(await RestartPolicyOverrideStore.shared.lifecycle(id: "\(id)-hex")?.restartAttempts == 1, "the budget survives this daemon")
        await container.stop()
        // The first run's observer acting again.
        #expect(try await start(id, container.steps(), reason: .restartPolicy(after: first)) == .superseded)
        #expect(await container.launches == 2)
        #expect(await restarts.count(id: id) == 1)
    }

    @Test("a start of a container being stopped launches nothing and keeps the explicit stop")
    func startDuringStop() async throws {
        let id = "gate-start-during-stop"
        let container = try FakeAppleContainer(id)
        try await start(id, container.steps())
        await restarts.markExplicitlyStopped(id: id)
        #expect(try await start(id, container.steps()) == .alreadyRunning)
        #expect(await restarts.consumeExplicitlyStopped(id: id), "or the restart policy restarts it")
        await container.stop()
    }

    @Test("a start waits for a stop in progress of the stopped container, then launches")
    func startAfterStop() async throws {
        let id = "gate-start-after-stop"
        let container = try FakeAppleContainer(id)
        let stop = Latch()
        defer { stop.open() }
        let stopping = Task { await ContainerLifecycleGate.shared.stopping(id: id) { await stop.wait() } }
        try await reachable(stop)
        let starting = Task { try await start(id, container.steps()) }
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(await container.launches == 0)
        stop.open()
        await stopping.value
        _ = try generation(try await starting.value)
        await container.stop()
    }

    @Test("a start or restart waits for the container's volume copy-up without a VM slot, then launches", arguments: [true, false])
    func waitsForCopyUp(restart: Bool) async throws {
        let id = "gate-copy-up-\(restart)"
        let container = try FakeAppleContainer(id)
        var steps = container.steps()
        steps.admission = VMLifecycleAdmission(limit: 1)
        let limited = steps
        PendingCopyUps.shared.begin(containerId: id)
        let starting = Task {
            if restart {
                _ = try await ClientContainerService.restartSerialized(id: id, hexId: "\(id)-hex", steps: limited) { _ in }
            } else {
                try await start(id, limited)
            }
        }
        #expect(try await pollUntil(timeoutSeconds: 30) { PendingCopyUps.shared.hasWaiters(containerId: id) })
        #expect(await container.launches == 0)
        let slot = Task { (try? await limited.admission.withSlot { true }) == true }
        #expect(try await boundedValue(slot) == true, "it takes no VM slot meanwhile")
        PendingCopyUps.shared.finish(containerId: id)
        try await starting.value
        #expect(await container.launches == 1)
        await container.stop()
    }

    @Test("a start or restart waits for the rebuild of its volume without a VM slot, then launches", arguments: [true, false])
    func waitsForVolumeRebuild(restart: Bool) async throws {
        let id = "gate-volume-rebuild-\(restart)"
        let image = "/volumes/\(id)/volume.img"
        let container = try FakeAppleContainer(id)
        var steps = container.steps()
        steps.lookup = {
            var snapshot = await container.get()
            snapshot.configuration.mounts = [.volume(name: id, format: "ext4", source: image, destination: "/data", options: [])]
            return snapshot
        }
        steps.admission = VMLifecycleAdmission(limit: 1)
        let limited = steps
        let copied = Latch()
        defer { copied.open() }
        let rebuilding = Task {
            await VolumeImageGate.shared.rebuild(image, logger: Logger(label: "test"), listContainers: { [] }) { await copied.wait() }
        }
        try await reachable(copied)
        let starting = Task {
            if restart {
                _ = try await ClientContainerService.restartSerialized(id: id, hexId: "\(id)-hex", steps: limited) { _ in }
            } else {
                try await start(id, limited)
            }
        }
        try #require(try await pollUntil(timeoutSeconds: 30) { await VolumeImageGate.shared.waiting(for: image) == 1 })
        #expect(await container.launches == 0)
        let slot = Task { (try? await limited.admission.withSlot { true }) == true }
        #expect(try await boundedValue(slot) == true, "it takes no VM slot meanwhile")
        copied.open()
        await rebuilding.value
        try await starting.value
        #expect(await container.launches == 1)
        await container.stop()
    }

    @Test("a stop that begins while a start waits for a VM slot keeps its explicit stop")
    func stopDuringSlotWait() async throws {
        let id = "gate-stop-during-slot-wait"
        let container = try FakeAppleContainer(id)
        var steps = container.steps()
        steps.admission = VMLifecycleAdmission(limit: 1)
        let queued = steps
        let slot = Latch()
        defer { slot.open() }
        let holding = Task { try await queued.admission.withSlot { await slot.wait() } }
        try await reachable(slot)
        let starting = Task { try await start(id, queued) }
        try #require(try await pollUntil(timeoutSeconds: 30) { await queued.admission.queued == 1 })
        let stop = Latch()
        defer { stop.open() }
        let stopping = Task {
            await ContainerLifecycleGate.shared.stopping(id: id) {
                await restarts.markExplicitlyStopped(id: id)
                await stop.wait()
            }
        }
        try await reachable(stop)
        slot.open()
        // Without waiting for the stop, which may need the slot.
        _ = try generation(try await starting.value)
        #expect(await restarts.consumeExplicitlyStopped(id: id), "or the restart policy restarts it")
        stop.open()
        await stopping.value
        try await holding.value
        await container.stop()
    }

    /// The code of an earlier run: there was none, or it is recorded before or after the start looks again.
    enum EarlierCode: CaseIterable { case none, before, after }

    @Test("a start adopts a run started outside socktainer while it waited for a VM slot, and fails its attach", arguments: EarlierCode.allCases)
    func outsideStartDuringSlotWait(earlier: EarlierCode) async throws {
        let id = "gate-outside-start-during-slot-wait-\(earlier)"
        let container = try FakeAppleContainer(id)
        let late = Latch()
        defer { late.open() }
        if earlier != .none {
            try await start(id, container.steps(onExit: { await late.wait() }))
            await container.stop()
            try await reachable(late)
        }
        let (_, token) = try await park(id)
        let bootstraps = Recorded<Bool>()
        let lookups = Recorded<Bool>()
        var steps = container.steps(code: 4)
        steps.lookup = {
            await lookups.add(true)
            return await container.get()
        }
        let bootstrap = steps.bootstrap
        steps.bootstrap = {
            await bootstraps.add(true)
            return try await bootstrap($0)
        }
        steps.admission = VMLifecycleAdmission(limit: 1)
        let queued = steps
        let slot = Latch()
        defer { slot.open() }
        let holding = Task { try await queued.admission.withSlot { await slot.wait() } }
        try await reachable(slot)
        let starting = Task { try await start(id, queued, attach: token) }
        try #require(try await pollUntil(timeoutSeconds: 30) { await queued.admission.queued == 1 })
        // `container start`.
        await container.start()
        if earlier == .before {
            late.open()
            #expect(await codes.waitForCode(id: id) == 5)
        }
        slot.open()
        try await holding.value
        let adopted = try generation(try await starting.value)
        #expect(await lookups.values.count == 4, "or it took the run for the earlier one, exiting")
        #expect(await restarts.isCurrent(id: id, generation: adopted))
        #expect(await bootstraps.values.isEmpty)
        await #expect(throws: StartRaceLostError.self) {
            _ = try await PendingAttachStart.shared.waitForStart(containerId: id, token: token)
        }
        late.open()
        await container.stop()
        #expect(await codes.waitForCode(id: id) == 4)
    }

    @Test("a stop that waited for a restart's slot stops the new run explicitly")
    func stopAfterRestart() async throws {
        let id = "gate-stop-after-restart"
        let container = try FakeAppleContainer(id)
        let hang = Latch()
        defer { hang.open() }
        var steps = container.steps(onStart: { await hang.wait() })
        steps.admission = VMLifecycleAdmission(limit: 1)
        let limited = steps
        let restarting = Task {
            try await ClientContainerService.restartSerialized(id: id, hexId: "\(id)-hex", steps: limited) { _ in }
        }
        try await reachable(hang)
        // What the restart forgets if the stop came before its launch.
        let stopping = Task {
            try await ClientContainerService.withStopSlot(id: id, admission: limited.admission) { await container.stop() }
        }
        try #require(try await pollUntil(timeoutSeconds: 30) { await limited.admission.queued == 1 })
        #expect(await !restarts.consumeExplicitlyStopped(id: id))
        hang.open()
        _ = try await restarting.value
        try await stopping.value
        #expect(await restarts.consumeExplicitlyStopped(id: id), "or the restart policy restarts it")
        #expect(await container.get().status == .stopped)
    }

    @Test("a restart during a stop leaves the container running", arguments: [RuntimeStatus.running, .stopping])
    func restartDuringStop(status: RuntimeStatus) async throws {
        let id = "gate-restart-during-stop-\(status)"
        let container = try FakeAppleContainer(id, status: status)
        let stop = Latch()
        defer { stop.open() }
        let stopping = Task {
            await ContainerLifecycleGate.shared.stopping(id: id) {
                await stop.wait()
                await container.stop()
            }
        }
        try await reachable(stop)
        let restarting = Task {
            try await ClientContainerService.restartSerialized(id: id, hexId: "\(id)-hex", steps: container.steps()) { _ in
                await container.stop()
            }
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        stop.open()
        await stopping.value
        #expect(try await restarting.value == restarts.currentGeneration(id: id))
        #expect(await container.get().status == .running)
        #expect(await container.launches == 1)
        await container.stop()
    }

    @Test("a restart delivers the stopped run's code to its waiters, then launches and forgets its own stop")
    func restartStopsAndLaunches() async throws {
        let id = "gate-restart"
        let container = try FakeAppleContainer(id)
        let first = try generation(try await start(id, container.steps(code: 143)))
        let waiter = try await awaitCode(id)
        let second = try await ClientContainerService.restartSerialized(id: id, hexId: "\(id)-hex", steps: container.steps()) { _ in
            await container.stop()
        }
        #expect(second != first)
        #expect(try await boundedValue(waiter) == 143)
        #expect(await codes.get(id: id) == nil)
        #expect(await !restarts.consumeExplicitlyStopped(id: id))
        #expect(await container.launches == 2)
        await container.stop()
    }

    /// `pending`: the run ended and its restart policy is about to restart it.
    @Test("a failed restart tells whether a run's DNS names are left to clean up", arguments: [(true, false), (false, true), (false, false)])
    func failedRestart(running: Bool, pending: Bool) async throws {
        let id = "gate-restart-fails-\(running)-\(pending)"
        let container = try FakeAppleContainer(id, status: running ? .running : .stopped)
        if pending { await restarts.markPendingRestart(id: id) }
        do {
            _ = try await ClientContainerService.restartSerialized(
                id: id, hexId: "\(id)-hex", steps: container.steps(startError: Refused())
            ) { _ in await container.stop() }
            Issue.record("started")
        } catch ClientContainerError.startFailed(let error, let stopped, let codeGeneration) {
            #expect(error is Refused)
            #expect(stopped == (running || pending))
            #expect(codeGeneration == (await codes.currentGeneration(id: id)))
        }
    }

    @Test("a stop, and a start of another container, go through while starts hang")
    func hungStart() async throws {
        let id = "gate-hung"
        let container = try FakeAppleContainer(id)
        let hang = Latch()
        defer { hang.open() }
        let hung = Task { try await start(id, container.steps(onStart: { await hang.wait() })) }
        try await reachable(hang)
        // More starts than there are slots wait for the gate.
        let queued = (0..<VMLifecycleAdmission.defaultLimit).map { _ in Task { try await start(id, container.steps()) } }
        try await Task.sleep(nanoseconds: 100_000_000)

        let passed = Recorded<String>()
        let others = Task {
            await ContainerLifecycleGate.shared.stopping(id: id) { await passed.add("stop") }
            let other = try FakeAppleContainer("gate-hung-other")
            var steps = other.steps()
            steps.admission = container.admission
            try await start("gate-hung-other", steps)
            await passed.add("start")
            await other.stop()
        }
        #expect(try await pollUntil(timeoutSeconds: 30) { await passed.values == ["stop", "start"] })
        hang.open()
        _ = try await hung.value
        for task in queued { #expect(try await task.value == .alreadyRunning) }
        try await others.value
        await container.stop()
    }

    @Test("a docker wait during a restart returns the stopped run's code, however late, not the new run's")
    func waitDuringRestart() async throws {
        let id = "gate-wait-during-restart"
        let container = try FakeAppleContainer(id)
        let late = Latch()
        defer { late.open() }
        try await start(id, container.steps(code: 143, onExit: { await late.wait() }))
        let snapshot = await container.get()
        let baseline = await codes.waitBaseline(id: id, nextExit: false)
        let waiting = Task {
            await ContainerWaitRoute.resolveNotRunning(
                containerId: id, client: StaticSnapshotClientMock(snapshot: snapshot, waitError: Refused()),
                baselines: [id: baseline])
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        _ = try await ClientContainerService.restartSerialized(id: id, hexId: "\(id)-hex", steps: container.steps(code: 7)) { _ in
            await container.stop()
        }
        // Later than the restart waits for it (2s).
        late.open()
        #expect(await waiting.value.StatusCode == 143)
        await container.stop()
        #expect(await codes.waitForCode(id: id) == 7)
    }

    @Test("the stopped run's late code reaches its waiter before the next run's, and stays if the next start fails", arguments: [true, false])
    func lateCodeBeforeNextRun(fails: Bool) async throws {
        let id = "gate-late-code-\(fails)"
        let container = try FakeAppleContainer(id)
        let late = Latch()
        defer { late.open() }
        try await start(id, container.steps(code: 143, onExit: { await late.wait() }))
        let waiter = try await awaitCode(id)
        let restarting = Task {
            // The new run exits at once.
            try await ClientContainerService.restartSerialized(
                id: id, hexId: "\(id)-hex", steps: container.steps(code: 7, startError: fails ? Refused() : nil)
            ) { _ in await container.stop() }
        }
        try await reachable(late)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(await container.launches == 1)
        late.open()
        if fails {
            await #expect(throws: ClientContainerError.self) { try await restarting.value }
        } else {
            _ = try await restarting.value
            await container.stop()
        }
        #expect(try await boundedValue(waiter) == 143)
        #expect(await codes.waitForCode(id: id) == (fails ? 143 : 7))
    }

    @Test("a start looks the container up again once it has its slot, before it launches")
    func removedDuringWait() async throws {
        let id = "gate-removed-during-wait"
        let container = try FakeAppleContainer(id)
        let removed = Latch()
        let slot = Latch()
        defer { slot.open() }
        var steps = container.steps()
        steps.lookup = { removed.reached ? nil : await container.get() }
        steps.admission = VMLifecycleAdmission(limit: 1)
        let limited = steps
        let holding = Task { try await limited.admission.withSlot { await slot.wait() } }
        try await reachable(slot)
        let starting = Task { try await start(id, limited) }
        try #require(try await pollUntil(timeoutSeconds: 30) { await limited.admission.queued == 1 })
        // `docker rm`, while the start waits.
        removed.open()
        await removed.wait()
        slot.open()
        try await holding.value
        await #expect(throws: ClientContainerError.self) { try await starting.value }
        #expect(await container.launches == 0)
    }

    @Test("copied files are not put into a container that took the name while the start waited", arguments: [true, false])
    func replacedDuringRebuildWait(replaced: Bool) async throws {
        func created(_ time: String) throws -> ContainerSnapshot {
            try makeContainerSnapshot(
                nativeId: "web", networks: [], labels: [AppleContainerTimestampResolver.legacyCreationTimestampLabel: time])
        }
        let original = try created("1")
        let other = try created("2")
        let replacement = Latch()
        let slot = Latch()
        defer { slot.open() }
        let rebuilt = Recorded<String>()
        let admission = VMLifecycleAdmission(limit: 1)
        let holding = Task { try await admission.withSlot { await slot.wait() } }
        try await reachable(slot)
        let rebuilding = Task {
            try await ClientContainerService.withStoppedContainer(
                id: "web", hexId: DockerContainerID.hexId(for: original), admission: admission,
                lookup: { replacement.reached ? other : original }
            ) { await rebuilt.add(DockerContainerID.hexId(for: $0)) }
        }
        try #require(try await pollUntil(timeoutSeconds: 30) { await admission.queued == 1 })
        if replaced {
            replacement.open()
            await replacement.wait()
        }
        slot.open()
        try await holding.value
        if replaced {
            await #expect(throws: ClientContainerError.self) { try await rebuilding.value }
        } else {
            try await rebuilding.value
        }
        #expect(await rebuilt.values == (replaced ? [] : [DockerContainerID.hexId(for: original)]))
    }

    @Test("a restart launches nothing if the container was removed while it was being stopped")
    func removedDuringRestartStop() async throws {
        let id = "gate-removed-during-restart-stop"
        let container = try FakeAppleContainer(id, status: .running)
        let removed = Latch()
        removed.open()
        var steps = container.steps()
        steps.lookup = { removed.reached ? nil : await container.get() }
        let looking = steps
        let error = await #expect(throws: ClientContainerError.self) {
            try await ClientContainerService.restartSerialized(id: id, hexId: "\(id)-hex", steps: looking) { _ in
                await container.stop()
                await removed.wait()
            }
        }
        guard case .startFailed(ClientContainerError.notFound, stopped: true, _) = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(await container.launches == 0)
    }

    @Test("a restart looks the container up once it has its slot, before it stops anything")
    func removedDuringRestartWait() async throws {
        let id = "gate-removed-during-restart-wait"
        let container = try FakeAppleContainer(id, status: .running)
        let removed = Latch()
        let slot = Latch()
        defer { slot.open() }
        var steps = container.steps()
        steps.lookup = { removed.reached ? nil : await container.get() }
        steps.admission = VMLifecycleAdmission(limit: 1)
        let limited = steps
        let holding = Task { try await limited.admission.withSlot { await slot.wait() } }
        try await reachable(slot)
        let restarting = Task {
            try await ClientContainerService.restartSerialized(id: id, hexId: "\(id)-hex", steps: limited) { _ in await container.stop() }
        }
        try #require(try await pollUntil(timeoutSeconds: 30) { await limited.admission.queued == 1 })
        // `docker rm`, while the restart waits.
        removed.open()
        await removed.wait()
        slot.open()
        try await holding.value
        await #expect(throws: ClientContainerError.self) { try await restarting.value }
        #expect(await container.get().status == .running, "or it stopped the container that took the name")
        #expect(await container.launches == 0)
    }

    @Test("a failed launch records its code, waiting out the stop of what it booted, before another start looks")
    func failedLaunchRecordsUnderGate() async throws {
        let id = "gate-failed-launch"
        let container = try FakeAppleContainer(id)
        let failing = container.steps(
            startError: ContainerizationError(.internalError, message: "failed to find target executable nope"),
            onStart: { await container.beginStopping() })
        let hang = Latch()
        defer { hang.open() }
        var hanging = failing
        hanging.beforeStart = { _ in await hang.wait() }
        let failed = Task { try await start(id, hanging) }
        try await reachable(hang)
        let next = Task { try await start(id, container.steps()) }
        hang.open()
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(await codes.get(id: id) == nil, "still stopping")
        let waiter = try await awaitCode(id)
        await container.stop()
        await #expect(throws: ClientContainerError.self) { try await failed.value }
        #expect(try await boundedValue(waiter) == 127)
        _ = try generation(try await next.value)
        #expect(await container.launches == 1, "it launched a run, rather than adopting the dying boot")
        await container.stop()
    }

    @Test("a start right after an exit waits for Apple to report the container stopped")
    func startWhileExiting() async throws {
        let id = "gate-exiting"
        let container = try FakeAppleContainer(id)
        try await start(id, container.steps())
        await container.exit()
        #expect(await codes.waitForCode(id: id) == 5)
        #expect(await container.get().status == .running)
        var steps = container.steps()
        steps.retryDelayNs = 100_000_000
        let polling = steps
        let next = Task { try await start(id, polling) }
        try await Task.sleep(nanoseconds: 300_000_000)
        await container.stop()
        _ = try generation(try await next.value)
        #expect(await container.launches == 2)
        await container.stop()
    }

    @Test("a start of a container started outside socktainer adopts the run once and records its exit")
    func adoptsOutsideRun() async throws {
        let id = "gate-outside-run"
        // `container start`.
        let container = try FakeAppleContainer(id, status: .running)
        let adopted = try generation(try await start(id, container.steps(code: 4)))
        #expect(await restarts.isCurrent(id: id, generation: adopted))
        #expect(try await start(id, container.steps()) == .alreadyRunning)
        #expect(await container.launches == 0)
        try await Task.sleep(nanoseconds: 100_000_000)
        await container.stop()
        #expect(await codes.waitForCode(id: id) == 4)
    }

    @Test("a user's start of an outside run forgets an earlier stop; during a stop it changes nothing", arguments: [true, false])
    func adoptionBeginsLifecycle(stopping: Bool) async throws {
        let id = "gate-adopt-lifecycle-\(stopping)"
        let store = RestartPolicyOverrideStore.shared
        // `docker stop` of a run nothing observed, then `container start`.
        try await store.recordStopIntent(id: "\(id)-hex", hasStarted: true)
        try await store.recordStopped(id: "\(id)-hex")
        await restarts.markExplicitlyStopped(id: id)
        await restarts.restoreAttempts(id: id, count: 3)
        let container = try FakeAppleContainer(id, status: .running)
        let stop = Latch()
        defer { stop.open() }
        let stopTask = Task {
            if stopping { await ContainerLifecycleGate.shared.stopping(id: id) { await stop.wait() } }
        }
        if stopping { try await reachable(stop) }

        // Without waiting for the stop, which would hold the gate.
        let outcome = try await start(id, container.steps())
        #expect((outcome == .alreadyRunning) == stopping)
        #expect(await restarts.consumeExplicitlyStopped(id: id) == stopping)
        #expect(await store.lifecycle(id: "\(id)-hex")?.manuallyStopped == stopping)
        #expect(await restarts.count(id: id) == (stopping ? 3 : 0))
        #expect(await container.launches == 0)
        stop.open()
        await stopTask.value
        await container.stop()
        await store.remove(id: "\(id)-hex")
    }

    @Test("recovery does not adopt a run that exited but that Apple still reports running")
    func recoveryLeavesExitingRun() async throws {
        let id = "gate-adopt-exiting"
        let container = try FakeAppleContainer(id)
        try await start(id, container.steps())
        await container.exit()
        #expect(await codes.waitForCode(id: id) == 5)
        let adopted = try await ClientContainerService.adoptIfRunning(
            id: id, hexId: "\(id)-hex", waitForExit: { _ in -1 }, lookup: { await container.get() })
        #expect(adopted == nil)
        #expect(await codes.get(id: id) == 5)
        await container.stop()
    }

    @Test("a run still reported running long after the last exit was recorded is adopted", arguments: [true, false])
    func neverReportedStopped(user: Bool) async throws {
        let id = "gate-exiting-forever-\(user)"
        let container = try FakeAppleContainer(id)
        let run = try generation(try await start(id, container.steps()))
        // E.g. `container start` after the exit, but before its code was recorded.
        await container.exit()
        #expect(await codes.waitForCode(id: id) == 5)
        let adopted = try generation(try await start(id, container.steps(), reason: user ? .user : .restartPolicy(after: run)))
        #expect(await restarts.isCurrent(id: id, generation: adopted))
        #expect(await container.launches == 1)
        #expect(await codes.waitForCode(id: id) == 5)
        await container.stop()
    }

    @Test("a restart-policy restart that adopts a run spends an attempt, and an explicit stop supersedes it")
    func adoptionSpendsAttempt() async throws {
        let id = "gate-adopt-attempt"
        let container = try FakeAppleContainer(id)
        var run = try generation(try await start(id, container.steps()))
        await container.exit()
        #expect(await codes.waitForCode(id: id) == 5)
        // Apple keeps reporting it running: each restart adopts it again.
        for attempt in 1...2 {
            run = try generation(try await start(id, container.steps(), reason: .restartPolicy(after: run)))
            #expect(await restarts.count(id: id) == attempt)
            #expect(await RestartPolicyOverrideStore.shared.lifecycle(id: "\(id)-hex")?.restartAttempts == attempt)
            #expect(await codes.waitForCode(id: id) == 5)
        }
        await restarts.markExplicitlyStopped(id: id)
        #expect(try await start(id, container.steps(), reason: .restartPolicy(after: run)) == .superseded)
        #expect(await restarts.count(id: id) == 2)
        #expect(await container.launches == 1)
        await container.stop()
        await RestartPolicyOverrideStore.shared.remove(id: "\(id)-hex")
    }

    @Test("a restart whose stop fails leaves the run to its observer")
    func restartStopFails() async throws {
        let id = "gate-restart-stop-fails"
        let container = try FakeAppleContainer(id)
        let run = try generation(try await start(id, container.steps()))
        await #expect(throws: Refused.self) {
            try await ClientContainerService.restartSerialized(id: id, hexId: "\(id)-hex", steps: container.steps()) { _ in
                #expect(await !ContainerRestartState.shared.isCurrent(id: id, generation: run), "while it stops")
                throw Refused()
            }
        }
        #expect(await restarts.isCurrent(id: id, generation: run))
        #expect(try await start(id, container.steps()) == .alreadyRunning)
        await container.stop()
    }

    @Test("a run that exits while a restart fails to stop it still gets its die event")
    func exitDuringFailedStop() async throws {
        let id = "gate-exit-during-failed-stop"
        let container = try FakeAppleContainer(id)
        let run = try generation(try await start(id, container.steps()))
        let stopped = try makeContainerSnapshot(nativeId: id, ip: "192.168.65.120", network: "default", labels: [:], status: .stopped)
        let broadcaster = EventBroadcaster()
        await ContainerStartRoute.armRestartObserver(
            nativeId: id, eventId: "\(id)-hex", image: "image", name: id, labels: [:], ip: nil, refreshCache: false, restartPolicy: nil,
            generation: run, runEpoch: await DieEventOwnership.shared.beginRun(id: id), broadcaster: broadcaster, dnsServer: nil,
            healthManager: nil, client: StaticSnapshotClientMock(snapshot: stopped), logger: Logger(label: "test"))
        try #require(try await pollUntil(timeoutSeconds: 30) { await codes.isAwaited(id: id) })
        await #expect(throws: Refused.self) {
            try await ClientContainerService.restartSerialized(id: id, hexId: "\(id)-hex", steps: container.steps()) { _ in
                await container.stop()
                // The observer wakes and finds its run suspended.
                try #require(try await pollUntil(timeoutSeconds: 30) { await restarts.isSuspendedRunAwaited(id: id) })
                #expect(await !broadcaster.emittedRecently(id: "\(id)-hex", action: "die", within: 60))
                throw Refused()
            }
        }
        #expect(try await pollUntil(timeoutSeconds: 30) { await broadcaster.emittedRecently(id: "\(id)-hex", action: "die", within: 60) })
    }

    @Test("a launch whose reply was lost succeeds if a retried lookup finds it running, else failed", arguments: [2, 100])
    func lostReplyFailingLookups(failures: Int) async throws {
        let id = "gate-lost-reply-lookups-\(failures)"
        let container = try FakeAppleContainer(id)
        let failed = Recorded<Int>()
        var steps = container.steps(startError: Refused(), onStart: { await container.start() })
        steps.lookup = {
            let snapshot = await container.get()
            if snapshot.status == .running, await failed.values.count < failures {
                await failed.add(1)
                throw Refused()
            }
            return snapshot
        }
        if failures < 3 {
            _ = try generation(try await start(id, steps))
        } else {
            let failing = steps
            await #expect(throws: ClientContainerError.self) { try await start(id, failing) }
            #expect(await codes.get(id: id) == 128)
            // The next start finds it running after all, and adopts it.
            _ = try generation(try await start(id, container.steps()))
        }
        #expect(await container.launches == 1)
        try await Task.sleep(nanoseconds: 100_000_000)
        await container.stop()
        #expect(await codes.waitForCode(id: id) == 5)
    }

    @Test("a start that lost to one outside socktainer adopts its run and leaves no start intent")
    func lostRaceClearsIntent() async throws {
        let id = "gate-lost-race"
        let container = try FakeAppleContainer(id)
        var steps = container.steps()
        steps.bootstrap = { _ in
            await container.start()
            throw ContainerizationError(.invalidState, message: "container expected to be in created state, got: booted")
        }
        _ = try generation(try await start(id, steps))
        let record = try #require(await RestartPolicyOverrideStore.shared.lifecycle(id: "\(id)-hex"))
        #expect(record.pendingAction == nil)
        #expect(record.hasStarted)
        await RestartPolicyOverrideStore.shared.remove(id: "\(id)-hex")
    }

    @Test("a start whose reply was lost, but which runs, launched the run; any other failure is one")
    func failedStart() async throws {
        let id = "gate-lost-reply"
        let container = try FakeAppleContainer(id)
        let steps = container.steps(startError: Refused(), onStart: { await container.start() })
        _ = try generation(try await start(id, steps))
        await container.stop()
        #expect(await codes.waitForCode(id: id) == 5)

        let failing = container.steps(startError: Refused())
        await #expect(throws: ClientContainerError.self) { try await start(id, failing) }
        #expect(await codes.get(id: id) == 5, "a generic failure keeps the last run's code")
    }

    @Test("a lookup is retried; one that keeps failing starts nothing")
    func failedLookup() async throws {
        let id = "gate-lookup-fails"
        let container = try FakeAppleContainer(id)
        let lookups = Recorded<Int>()
        var steps = container.steps()
        steps.lookup = {
            await lookups.add(1)
            throw Refused()
        }
        await #expect(throws: StartStateUnknownError.self) { try await start(id, steps) }
        #expect(await lookups.values.count == 3)
        #expect(await container.launches == 0)
        // A missing container is an answer.
        steps.lookup = {
            await lookups.add(1)
            return nil
        }
        await #expect(throws: ClientContainerError.self) { try await start(id, steps) }
        #expect(await lookups.values.count == 4)
    }

    /// Parks stdio for `id` as an attach would.
    private func park(_ id: String) async throws -> (pipes: StdioPipes, token: UUID) {
        let pipes = try #require(StdioPipes.make(.all))
        let token = try #require(await PendingAttachStart.shared.park(containerId: id, pipes: pipes))
        #expect(await PendingAttachStart.shared.adopt(containerId: id, token: token))
        return (pipes, token)
    }

    @Test("a launch hands its process to the attach parked for it")
    func attached() async throws {
        let id = "gate-attach"
        let container = try FakeAppleContainer(id)
        let (pipes, token) = try await park(id)
        try await start(id, container.steps(), attach: token)
        let started = try await PendingAttachStart.shared.waitForStart(containerId: id, token: token)
        #expect(started.codeGeneration == (await codes.currentGeneration(id: id)))
        pipes.closeAll()
    }

    @Test("a start that finds the container running fails only the attach parked for it", arguments: [true, false])
    func runningFailsAttach(parkedBefore: Bool) async throws {
        let id = "gate-running-attach-\(parkedBefore)"
        let container = try FakeAppleContainer(id)
        try await start(id, container.steps())
        // The token of what was parked when the start came.
        let earlier = UUID()
        let (pipes, token) = try await park(id)
        let owned = parkedBefore ? token : earlier
        #expect(try await start(id, container.steps(), attach: owned) == .alreadyRunning)
        // An internal start owns no attach.
        #expect(try await start(id, container.steps()) == .alreadyRunning)
        if parkedBefore {
            await #expect(throws: StartRaceLostError.self) {
                _ = try await PendingAttachStart.shared.waitForStart(containerId: id, token: token)
            }
        } else {
            #expect(await PendingAttachStart.shared.cancel(containerId: id, token: token), "still parked for its own start")
            pipes.closeAll()
        }
        await container.stop()
    }

    @Test("a start that fails before bootstrap closes all of the attach's stdio")
    func failedPrepareClosesStdio() async throws {
        let id = "gate-prepare-fails"
        let container = try FakeAppleContainer(id)
        let (pipes, token) = try await park(id)
        let output = dup(try #require(pipes.stdout).read.fileDescriptor)
        defer { close(output) }
        var steps = container.steps()
        steps.prepare = { _ in throw Refused() }
        await #expect(throws: ClientContainerError.self) { try await start(id, steps) }
        await #expect(throws: Refused.self) { _ = try await PendingAttachStart.shared.waitForStart(containerId: id, token: token) }
        // End of file: Apple, which would close the write end, never got it.
        _ = fcntl(output, F_SETFL, O_NONBLOCK)
        var byte: UInt8 = 0
        #expect(read(output, &byte, 1) == 0)
    }
}
