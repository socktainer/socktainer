import ContainerAPIClient
import ContainerResource
import Foundation
import Logging
import Testing
import Vapor
import VaporTesting

@testable import socktainer

/// `docker run --rm` waits for `condition=removed` after a failed start, because Docker
/// removes an `AutoRemove` container whose start failed.
@Suite("ContainerStartRoute — --rm container removed after a failed start")
struct ContainerStartFailureAutoRemoveTests {
    struct StartFailed: Error {}
    static let restartStartFailed = ClientContainerError.startFailed(underlying: StartFailed(), stopped: false)

    private func snapshot(_ nativeId: String) throws -> ContainerSnapshot {
        try makeContainerSnapshot(nativeId: nativeId, ip: "192.168.65.81", network: "default", labels: [:])
    }

    /// Runs a failing `/start`, or a `/restart` when `restart` or `restartError` is given.
    private func startFailing(
        _ snapshot: ContainerSnapshot, deleteError: (any Error)? = nil, restartError: (any Error)? = nil,
        onGet: (@Sendable () async throws -> Void)? = nil, expectedStatus: HTTPStatus = .internalServerError,
        restart: Bool = false
    ) async throws -> (StaticSnapshotClientMock, EventBroadcaster) {
        let nativeId = snapshot.id
        let mock = StaticSnapshotClientMock(
            snapshot: snapshot, startError: StartFailed(), restartError: restartError, deleteError: deleteError, onGet: onGet)
        let broadcaster = EventBroadcaster()
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = broadcaster
            let action: String
            if restart || restartError != nil {
                action = "restart"
                try app.register(collection: ContainerRestartRoute(client: mock))
            } else {
                action = "start"
                try app.register(collection: ContainerStartRoute(client: mock))
            }

            try await app.testing().test(.POST, "/v1.51/containers/\(nativeId)/\(action)") { res async in
                #expect(res.status == expectedStatus)
            }
        }
        return (mock, broadcaster)
    }

    @Test("a --rm container whose start failed is deleted and reported destroyed")
    func removesAutoRemoveContainer() async throws {
        let container = try snapshot("rm-start-fails")
        let nativeId = container.id
        let hexId = DockerContainerID.hexId(for: container)
        await ContainerInfoCache.shared.markAutoRemove(hexId: hexId, nativeId: nativeId)

        let (mock, broadcaster) = try await startFailing(container)

        #expect(await mock.deleted == [nativeId])
        #expect(await broadcaster.emittedRecently(id: hexId, action: "destroy", within: 60))
        #expect(await ContainerInfoCache.shared.consumeAutoRemove(id: nativeId) == false)
        #expect(await ContainerExitCodeStore.shared.get(id: nativeId) == 128)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    @Test("a --rm container recorded only in the persisted create options is removed")
    func removesRecordedAutoRemoveContainer() async throws {
        let container = try snapshot("rm-recorded-start-fails")
        try await PreStartInjectionStore.shared.rememberCreateOptions(containerId: container.id, autoRemove: true)

        let (mock, broadcaster) = try await startFailing(container)

        #expect(await mock.deleted == [container.id])
        #expect(await broadcaster.emittedRecently(id: DockerContainerID.hexId(for: container), action: "destroy", within: 60))
        #expect(await ContainerExitCodeStore.shared.get(id: container.id) == 128)
        await ContainerExitCodeStore.shared.remove(id: container.id)
        try await PreStartInjectionStore.shared.clear(containerId: container.id)
    }

    @Test("a persisted --rm container is removed by one failed start only")
    func recordedAutoRemoveClaimedOnce() async throws {
        let container = try snapshot("rm-recorded-claimed-once")
        try await PreStartInjectionStore.shared.rememberCreateOptions(containerId: container.id, autoRemove: true)
        // The mock's delete keeps the persisted options, as a delete still in flight does.
        let mock = StaticSnapshotClientMock(snapshot: container)
        for _ in 0..<2 {
            await ContainerStartRoute.handleFailedStart(
                container: container, error: StartFailed(), client: mock, logger: Logger(label: "test"), dnsServer: nil,
                broadcaster: nil)
        }

        #expect(await mock.deleted == [container.id])
        await ContainerExitCodeStore.shared.remove(id: container.id)
        try await PreStartInjectionStore.shared.clear(containerId: container.id)
    }

    @Test("a failed start superseded by a newer start leaves its aliases and --rm mark alone")
    func staleGenerationLeavesNewerRun() async throws {
        let container = try snapshot("rm-stale-start-fails")
        let hexId = DockerContainerID.hexId(for: container)
        let ip = "192.168.65.83"
        await ContainerInfoCache.shared.set(hexId: hexId, nativeId: container.id, image: "alpine", labels: [:], ip: ip)
        await ContainerInfoCache.shared.markAutoRemove(hexId: hexId, nativeId: container.id)
        let dnsServer = SocktainerDNSServer()
        dnsServer.register(hostname: container.id, ip: ip)
        // A concurrent start opens a new generation while this one checks the container.
        let mock = StaticSnapshotClientMock(snapshot: container, onGet: { await ContainerExitCodeStore.shared.remove(id: container.id) })

        let handled = await ContainerStartRoute.handleFailedStart(
            container: container, error: StartFailed(), client: mock, stoppedRun: true, logger: Logger(label: "test"),
            dnsServer: dnsServer, broadcaster: nil)

        #expect(!handled)
        #expect(await mock.deleted.isEmpty)
        #expect(dnsServer.listEntries()[container.id] == ip)
        #expect(await ContainerExitCodeStore.shared.get(id: container.id) == nil)
        #expect(await ContainerInfoCache.shared.consumeAutoRemove(id: container.id))
        await ContainerInfoCache.shared.remove(id: container.id)
    }

    @Test("a removed wait whose container a failed start deleted returns the recorded code")
    func removedWaitAfterDelete() async throws {
        let container = try snapshot("rm-wait-removed-start-fails")
        let mock = StaticSnapshotClientMock(snapshot: container, waitError: ClientContainerError.notFound(id: "hex-ref"))
        await #expect(throws: ClientContainerError.self) {
            try await ContainerWaitRoute.waitRemoved(containerId: "hex-ref", nativeId: container.id, client: mock)
        }
        await ContainerExitCodeStore.shared.set(id: container.id, code: 127)
        let result = try await ContainerWaitRoute.waitRemoved(containerId: "hex-ref", nativeId: container.id, client: mock)
        #expect(result.StatusCode == 127)
        await ContainerExitCodeStore.shared.remove(id: container.id)
    }

    @Test("a persisted --rm container an exit observer already cleaned up is not cleaned up again")
    func recordedAutoRemoveAfterObserver() async throws {
        let container = try snapshot("rm-recorded-observer-done")
        let hexId = DockerContainerID.hexId(for: container)
        try await PreStartInjectionStore.shared.rememberCreateOptions(containerId: container.id, autoRemove: true)
        // The run's observer took the --rm mark and removed the reaped container.
        await ContainerAutoRemoveCleanup.perform(
            hexId: hexId, nativeId: container.id, fallbackImage: "alpine", fallbackLabels: [:], dnsServer: nil,
            broadcaster: nil, removeVolumes: { _ in })
        let broadcaster = EventBroadcaster()
        let mock = StaticSnapshotClientMock(snapshot: container, deleteError: ClientContainerError.notFound(id: container.id))

        await ContainerStartRoute.handleFailedStart(
            container: container, error: StartFailed(), client: mock, logger: Logger(label: "test"), dnsServer: nil,
            broadcaster: broadcaster)

        #expect(await broadcaster.emittedRecently(id: hexId, action: "destroy", within: 60) == false)
        await ContainerExitCodeStore.shared.remove(id: container.id)
    }

    @Test("a failed restart keeps the stopped run's code that arrives after the failure")
    func restartKeepsLateStoppedRunCode() async throws {
        let container = try snapshot("restart-late-code")
        // The stopped run's waiter records under its own generation.
        let generation = await ContainerExitCodeStore.shared.currentGeneration(id: container.id)
        let recorder = Task {
            try await Task.sleep(nanoseconds: 300_000_000)
            _ = await ContainerExitCodeStore.shared.set(id: container.id, code: 143, generation: generation)
        }
        await ContainerStartRoute.handleFailedStart(
            container: container, error: StartFailed(), client: StaticSnapshotClientMock(snapshot: container),
            stoppedRun: true, logger: Logger(label: "test"), dnsServer: nil, broadcaster: nil)
        try await recorder.value

        #expect(await ContainerExitCodeStore.shared.get(id: container.id) == 143)
        await ContainerExitCodeStore.shared.remove(id: container.id)
    }

    @Test("a restart whose container lookup fails is a 500")
    func restartLookupFails() async throws {
        let container = try snapshot("restart-lookup-fails")
        _ = try await startFailing(
            container, onGet: { throw StartFailed() }, restart: true)
    }

    @Test("a failed start leaves a --rm container another failed start has claimed")
    func autoRemoveClaimedElsewhere() async throws {
        let container = try snapshot("rm-claimed-elsewhere")
        let hexId = DockerContainerID.hexId(for: container)
        await ContainerInfoCache.shared.markAutoRemove(hexId: hexId, nativeId: container.id)
        try await PreStartInjectionStore.shared.rememberCreateOptions(containerId: container.id, autoRemove: true)
        #expect(await PreStartInjectionStore.shared.claimAutoRemove(containerId: container.id) == .claimed)

        let (mock, broadcaster) = try await startFailing(container)

        #expect(await mock.deleted.isEmpty)
        #expect(await broadcaster.emittedRecently(id: hexId, action: "destroy", within: 60) == false)
        await ContainerInfoCache.shared.remove(id: container.id)
        await ContainerExitCodeStore.shared.remove(id: container.id)
        try await PreStartInjectionStore.shared.clear(containerId: container.id)
    }

    @Test("a stopping container's run keeps its code when a start fails")
    func stoppingLeftAlone() async throws {
        let container = try makeContainerSnapshot(
            nativeId: "stopping-start-fails", ip: "192.168.65.84", network: "default", labels: [:], status: .stopping)
        let handled = await ContainerStartRoute.handleFailedStart(
            container: container, error: StartFailed(), client: StaticSnapshotClientMock(snapshot: container),
            logger: Logger(label: "test"), dnsServer: nil, broadcaster: nil)
        #expect(!handled)
        #expect(await ContainerExitCodeStore.shared.get(id: container.id) == nil)
    }

    @Test("only a generic failure after a stopped run waits for that run's code")
    func waitsForStoppedRunCode() {
        #expect(ContainerStartRoute.waitsForStoppedRunCode(code: ContainerStartRoute.unknownExitCode, stoppedRun: true))
        #expect(!ContainerStartRoute.waitsForStoppedRunCode(code: 127, stoppedRun: true))
        #expect(!ContainerStartRoute.waitsForStoppedRunCode(code: 126, stoppedRun: true))
        #expect(!ContainerStartRoute.waitsForStoppedRunCode(code: ContainerStartRoute.unknownExitCode, stoppedRun: false))
    }

    @Test("a --rm container already gone is still cleaned up")
    func alreadyGone() async throws {
        let container = try snapshot("rm-gone-start-fails")
        let hexId = DockerContainerID.hexId(for: container)
        await ContainerInfoCache.shared.markAutoRemove(hexId: hexId, nativeId: container.id)

        let (_, broadcaster) = try await startFailing(container, deleteError: ClientContainerError.notFound(id: container.id))

        #expect(await broadcaster.emittedRecently(id: hexId, action: "destroy", within: 60))
        #expect(await ContainerExitCodeStore.shared.get(id: container.id) == 128)
        await ContainerExitCodeStore.shared.remove(id: container.id)
    }

    @Test("a container that could not be deleted is not reported destroyed")
    func deleteFails() async throws {
        let container = try snapshot("rm-undeletable-start-fails")
        let hexId = DockerContainerID.hexId(for: container)
        await ContainerInfoCache.shared.markAutoRemove(hexId: hexId, nativeId: container.id)

        // The mock still lists the container after the failed delete.
        let (_, broadcaster) = try await startFailing(container, deleteError: StartFailed())

        #expect(await broadcaster.emittedRecently(id: hexId, action: "destroy", within: 60) == false)
        #expect(await ContainerExitCodeStore.shared.get(id: container.id) == 128, "it stays, like any container whose start failed")
        #expect(await ContainerInfoCache.shared.consumeAutoRemove(id: container.id), "the exit observers still own the --rm mark")
        await ContainerExitCodeStore.shared.remove(id: container.id)
    }

    @Test("a container that runs despite the start error is left alone")
    func stillRunning() async throws {
        let container = try makeContainerSnapshot(
            nativeId: "rm-running-start-fails", ip: "192.168.65.82", network: "default", labels: [:], status: .running)
        let hexId = DockerContainerID.hexId(for: container)
        await ContainerInfoCache.shared.markAutoRemove(hexId: hexId, nativeId: container.id)
        let mock = StaticSnapshotClientMock(snapshot: container)
        try await withApp(configure: { _ in }) { app in
            let req = Request(application: app, on: app.eventLoopGroup.next())
            await ContainerStartRoute.handleFailedStart(container: container, error: StartFailed(), client: mock, req: req)
        }

        #expect(await mock.deleted.isEmpty)
        #expect(await ContainerExitCodeStore.shared.get(id: container.id) == nil)
        #expect(await ContainerInfoCache.shared.consumeAutoRemove(id: container.id))
    }

    @Test(
        "start failure exit codes follow moby",
        arguments: [
            ("internalError: \"failed to find target executable nope\"", Int32(127)),
            ("exec: \"nope\": executable file not found in $PATH", Int32(127)),
            ("open /entry: permission denied", Int32(126)),
            ("mount /etc/hosts to /usr: not a directory", Int32(127)),
            ("Exec format error", Int32(128)),
            ("container web not found", Int32(128)),
            ("vm failed to boot", Int32(128)),
        ])
    func exitCodes(message: String, code: Int32) {
        struct Failure: Error, CustomStringConvertible { let description: String }
        #expect(ContainerStartRoute.startFailureExitCode(Failure(description: message)) == code)
    }

    @Test(
        "a missing executable gets wording the docker CLI maps to exit 127",
        arguments: [
            (
                "vmexec error: \"failed to find target executable /nope\"",
                "Failed to start container: vmexec error: \"failed to find target executable /nope\": executable file not found"
            ),
            ("exec: \"nope\": executable file not found in $PATH", "Failed to start container: exec: \"nope\": executable file not found in $PATH"),
            ("stat /nope: no such file or directory", "Failed to start container: stat /nope: no such file or directory"),
            ("Exec format error", "Failed to start container: Exec format error"),
            (
                "mount /etc/hosts to /usr: not a directory",
                "Failed to start container: mount /etc/hosts to /usr: not a directory: Are you trying to mount a directory onto a file (or vice-versa)? Check if the specified host path exists and is the expected type"
            ),
        ])
    func reasons(message: String, reason: String) {
        struct Failure: Error, CustomStringConvertible { let description: String }
        #expect(ContainerStartRoute.startFailureReason(Failure(description: message)) == reason)
    }

    @Test("a container without --rm is kept after a failed start, with moby's exit code")
    func keepsOtherContainers() async throws {
        let container = try snapshot("keep-start-fails")
        let (mock, broadcaster) = try await startFailing(container)

        #expect(await mock.deleted.isEmpty)
        #expect(await broadcaster.emittedRecently(id: DockerContainerID.hexId(for: container), action: "destroy", within: 60) == false)
        #expect(await ContainerExitCodeStore.shared.get(id: container.id) == 128)
        await ContainerExitCodeStore.shared.remove(id: container.id)
    }

    @Test("a --rm container whose restart failed to start is removed")
    func restartRemovesAutoRemoveContainer() async throws {
        let container = try snapshot("rm-restart-fails")
        let hexId = DockerContainerID.hexId(for: container)
        await ContainerInfoCache.shared.markAutoRemove(hexId: hexId, nativeId: container.id)

        let (mock, broadcaster) = try await startFailing(container, restartError: Self.restartStartFailed)

        #expect(await mock.deleted == [container.id])
        #expect(await broadcaster.emittedRecently(id: hexId, action: "destroy", within: 60))
        await ContainerExitCodeStore.shared.remove(id: container.id)
    }

    @Test("a container whose restart failed to start keeps moby's exit code")
    func restartRecordsExitCode() async throws {
        let container = try snapshot("keep-restart-fails")
        let (mock, _) = try await startFailing(container, restartError: Self.restartStartFailed)

        #expect(await mock.deleted.isEmpty)
        #expect(await ContainerExitCodeStore.shared.get(id: container.id) == 128)
        await ContainerExitCodeStore.shared.remove(id: container.id)
    }

    @Test("a --rm container whose restart failed to stop is left alone")
    func restartStopFailure() async throws {
        let container = try snapshot("rm-restart-stop-fails")
        let hexId = DockerContainerID.hexId(for: container)
        await ContainerInfoCache.shared.markAutoRemove(hexId: hexId, nativeId: container.id)

        let (mock, _) = try await startFailing(container, restartError: StartFailed())

        #expect(await mock.deleted.isEmpty)
        #expect(await ContainerExitCodeStore.shared.get(id: container.id) == nil)
        #expect(await ContainerInfoCache.shared.consumeAutoRemove(id: container.id), "the mark stays with the running container")
    }

    @Test("a generic failure keeps an earlier non-zero exit code, as moby does")
    func keepsEarlierCode() async throws {
        let container = try snapshot("earlier-code-start-fails")
        await ContainerExitCodeStore.shared.set(id: container.id, code: 3)
        _ = try await startFailing(container)
        #expect(await ContainerExitCodeStore.shared.get(id: container.id) == 3)
        await ContainerExitCodeStore.shared.remove(id: container.id)
    }

    @Test("a container removed while restarting is 404")
    func restartNotFound() async throws {
        let container = try snapshot("gone-restart")
        _ = try await startFailing(
            container,
            restartError: ClientContainerError.startFailed(underlying: ClientContainerError.notFound(id: container.id), stopped: false),
            expectedStatus: .notFound)
        await ContainerExitCodeStore.shared.remove(id: container.id)
    }

    @Test("a start that threw but left the container running is not handled as failed")
    func threwButRuns() async throws {
        let container = try makeContainerSnapshot(
            nativeId: "threw-but-runs", ip: "192.168.65.82", network: "default", labels: [:], status: .running)
        let handled = await ContainerStartRoute.handleFailedStart(
            container: container, error: StartFailed(), client: StaticSnapshotClientMock(snapshot: container), stoppedRun: true,
            logger: Logger(label: "test"), dnsServer: nil, broadcaster: nil)
        #expect(!handled)
        #expect(await ContainerExitCodeStore.shared.get(id: container.id) == nil)
    }
}

@Suite("ContainerExitCodeStore — failed start")
struct ContainerExitCodeStoreFailedStartTests {
    @Test("a generic failure keeps the code an earlier run left, even after the start cleared it")
    func keepsClearedCode() async {
        let store = ContainerExitCodeStore()
        await store.set(id: "c", code: 3)
        await store.remove(id: "c")  // the failed start got past bootstrap
        let generation = await store.currentGeneration(id: "c")
        #expect(await store.recordFailedStart(id: "c", code: 128, generation: generation) == 3)
    }

    @Test("a missing executable replaces an earlier code; 0 is replaced by 128")
    func replacesCode() async {
        let store = ContainerExitCodeStore()
        await store.set(id: "c", code: 3)
        #expect(await store.recordFailedStart(id: "c", code: 127, generation: await store.currentGeneration(id: "c")) == 127)
        await store.set(id: "d", code: 0)
        #expect(await store.recordFailedStart(id: "d", code: 128, generation: await store.currentGeneration(id: "d")) == 128)
    }

    @Test("the wait-failure sentinel is not kept: it stands for an unknown code")
    func sentinelNotKept() async {
        let store = ContainerExitCodeStore()
        await store.set(id: "c", code: ContainerExitCodeStore.waitFailureSentinel)
        #expect(await store.recordFailedStart(id: "c", code: 128, generation: await store.currentGeneration(id: "c")) == 128)
    }

    @Test("a container reusing a deleted one's name keeps none of its codes")
    func forgetDropsCodes() async {
        let store = ContainerExitCodeStore()
        await store.set(id: "c", code: 1)
        await store.remove(id: "c")  // a start of the deleted container
        await store.forget(id: "c")  // created again under the same name
        #expect(await store.recordFailedStart(id: "c", code: 128, generation: await store.currentGeneration(id: "c")) == 128)
    }

    @Test("a failed start need not wait once an earlier code is kept or a newer start began")
    func hasEarlierCode() async {
        let store = ContainerExitCodeStore()
        #expect(await !store.hasEarlierCode(id: "c", generation: await store.currentGeneration(id: "c")))
        await store.set(id: "c", code: 3)
        await store.remove(id: "c")  // the start cleared it
        #expect(await store.hasEarlierCode(id: "c", generation: await store.currentGeneration(id: "c")))
        let generation = await store.currentGeneration(id: "d")
        await store.remove(id: "d")
        #expect(await store.hasEarlierCode(id: "d", generation: generation))
    }

    @Test("a failed start after a successful one keeps that run's code, not the one before")
    func startedDropsCleared() async {
        let store = ContainerExitCodeStore()
        await store.set(id: "c", code: 3)
        await store.remove(id: "c")  // a start that succeeded
        await store.started(id: "c")
        let generation = await store.currentGeneration(id: "c")
        #expect(await !store.hasEarlierCode(id: "c", generation: generation))
        #expect(await store.recordFailedStart(id: "c", code: 128, generation: generation) == 128)
    }

    @Test("a start that began since the generation was read wins")
    func newerStartWins() async {
        let store = ContainerExitCodeStore()
        let generation = await store.currentGeneration(id: "c")
        await store.remove(id: "c")
        #expect(await store.recordFailedStart(id: "c", code: 128, generation: generation) == nil)
        #expect(await store.get(id: "c") == nil)
    }

    @Test("a next-exit wait that began before the start sees the failure; an earlier run's waiter cannot overwrite it")
    func opensGeneration() async {
        let store = ContainerExitCodeStore()
        await store.set(id: "c", code: 0)
        let runGeneration = await store.currentGeneration(id: "c")
        let baseline = await store.nextExitBaseline(id: "c")
        _ = await store.recordFailedStart(id: "c", code: 128, generation: runGeneration)
        #expect(await store.get(id: "c", after: baseline) == 128)
        #expect(await store.set(id: "c", code: 0, generation: runGeneration) == false)
        #expect(await store.get(id: "c") == 128)
    }
}

@Suite("ContainerExitCodeStore — next-exit")
struct ContainerExitCodeStoreNextExitTests {
    @Test("next-exit skips an earlier run's code until a new run records one")
    func skipsEarlierCode() async {
        let store = ContainerExitCodeStore()
        #expect(await store.nextExitBaseline(id: "c") == nil)
        await store.set(id: "c", code: 255)
        let baseline = await store.nextExitBaseline(id: "c")
        #expect(baseline != nil)
        #expect(await store.get(id: "c", after: baseline) == nil)
        await store.remove(id: "c")  // the next start
        #expect(await store.get(id: "c", after: baseline) == nil)
        await store.set(id: "c", code: 0)
        #expect(await store.get(id: "c", after: baseline) == 0)
        #expect(await store.get(id: "c", after: nil) == 0)
    }
}
