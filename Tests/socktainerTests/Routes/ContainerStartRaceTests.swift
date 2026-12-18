import ContainerAPIClient
import ContainerResource
import ContainerizationError
import ContainerizationOS
import Testing
import Vapor
import VaporTesting

@testable import socktainer

/// A client whose `start` throws a fixed error, and whose container may be missing, or
/// removed by the failed start (`goneAfterStart`).
private actor ThrowingStartClient: ClientContainerProtocol {
    var snapshot: ContainerSnapshot?
    let error: any Error
    let goneAfterStart: Bool

    init(snapshot: ContainerSnapshot?, error: any Error, goneAfterStart: Bool = false) {
        self.snapshot = snapshot
        self.error = error
        self.goneAfterStart = goneAfterStart
    }

    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { snapshot.map { [$0] } ?? [] }
    func getContainer(id: String) async throws -> ContainerSnapshot? { snapshot }
    nonisolated func enforceContainerRunning(container: ContainerSnapshot) throws {}
    func start(id: String, detachKeys: String?) async throws {
        if goneAfterStart { snapshot = nil }
        throw error
    }
    func stop(id: String, signal: String?, timeout: Int?) async throws {}
    func restart(id: String, signal: String?, timeout: Int?) async throws {}
    func kill(id: String, signal: String?) async throws {}
    func delete(id: String) async throws { snapshot = nil }
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait { RESTContainerWait(statusCode: 0) }
    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64) { ([], 0) }
}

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

    private func start(_ client: ThrowingStartClient, _ id: String, expect status: HTTPStatus) async throws {
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerStartRoute(client: client))
            try await app.testing().test(.POST, "/v1.51/containers/\(id)/start") { res async in
                #expect(res.status == status)
            }
        }
    }

    @Test(
        "a refusal in any other state fails the start; it used to be reported as started",
        arguments: [
            "container expected to be in booted state, got: stopped",
            "container expected to be in created state, got: shuttingDown",
        ])
    func otherStateFails(message: String) async throws {
        let snapshot = try makeContainerSnapshot(nativeId: "other-state", ip: "192.168.65.91", network: "default", labels: [:])
        let error = ContainerizationError(.invalidState, message: message)
        try await start(ThrowingStartClient(snapshot: snapshot, error: error), "other-state", expect: .internalServerError)
    }

    @Test("a missing container is 404, not 500")
    func missing() async throws {
        // The lookup finds nothing, so `start` (and its error) is never reached.
        let client = ThrowingStartClient(snapshot: nil, error: ContainerizationError(.internalError, message: "unreachable"))
        try await start(client, "missing-start", expect: .notFound)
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
        let snapshot = try makeContainerSnapshot(nativeId: id, ip: "192.168.65.93", network: "default", labels: [:])
        try await start(ThrowingStartClient(snapshot: snapshot, error: error, goneAfterStart: gone), id, expect: status)
    }

    @Test("an --rm container removed after its network was missing stays 500")
    func autoRemovedNoNetwork() async throws {
        let id = "no-network-rm"
        let snapshot = try makeContainerSnapshot(nativeId: id, ip: "192.168.65.97", network: "default", labels: [:])
        await ContainerInfoCache.shared.markAutoRemove(hexId: DockerContainerID.hexId(for: snapshot), nativeId: id)
        let client = ThrowingStartClient(snapshot: snapshot, error: ContainerizationError(.notFound, message: "network default not found"))
        try await start(client, id, expect: .internalServerError)
        #expect(await client.snapshot == nil, "the failed start removed the --rm container")
    }
}

/// An init process whose `start` runs `onStart`, then throws `startError`, and whose `wait`
/// returns `code`.
private struct RacingProcess: ClientProcess {
    let id = "init"
    let startError: (any Error)?
    let code: Int32
    var onStart: @Sendable () async -> Void = {}
    func start() async throws {
        await onStart()
        if let startError { throw startError }
    }
    func resize(_ size: ContainerizationOS.Terminal.Size) async throws {}
    func kill(_ signal: Int32) async throws {}
    func wait() async throws -> Int32 { code }
}

private actor ReadsDuringStart {
    var codes: [Int32?] = []
    func record(_ code: Int32?) { codes.append(code) }
}

@Suite("ClientContainerService.launchBooted — a lost race to launch the init process")
struct LaunchBootedRaceTests {
    static let lostRace = ContainerizationError(.invalidState, message: "container expected to be in booted state, got: running")
    static let refused = ContainerizationError(.invalidState, message: "container expected to be in booted state, got: stopped")

    /// Begins the launch as `startInternal` does before bootstrap, then launches.
    private func launch(
        _ process: RacingProcess, _ id: String, attached: StdioPipes? = nil,
        beforeStart: (String) async throws -> Void = { _ in }
    ) async throws {
        await ContainerExitCodeStore.shared.beginLaunch(id: id)
        try await ClientContainerService.launchBooted(process, containerId: id, hexId: id, attached: attached, beforeStart: beforeStart)
    }

    @Test("leaves the winner's run alone: its exit code and its waiter's generation")
    func leavesWinnerAlone() async throws {
        let id = "launch-race-wait"
        let generation = await ContainerExitCodeStore.shared.currentGeneration(id: id)
        try await launch(RacingProcess(startError: Self.lostRace, code: 7), id)
        #expect(await ContainerExitCodeStore.shared.set(id: id, code: 3, generation: generation))
        await ContainerExitCodeStore.shared.remove(id: id)
    }

    @Test(
        "hides the previous run's code while a launch is in flight",
        arguments: [nil, lostRace] as [(any Error)?])
    func hidesPreviousCode(startError: (any Error)?) async throws {
        // Cases run in parallel: one container each.
        let id = startError == nil ? "launch-hides-code" : "launch-hides-code-lost"
        await ContainerExitCodeStore.shared.set(id: id, code: 9)
        let seen = ReadsDuringStart()
        var process = RacingProcess(startError: startError, code: 7)
        process.onStart = {
            await seen.record(await ContainerExitCodeStore.shared.get(id: id, after: nil))
            await seen.record(await ContainerExitCodeStore.shared.get(id: id))
        }
        try await launch(process, id)
        #expect(await seen.codes == [nil, 9])
        // Lost with no socktainer launch clearing the code: the previous one holds.
        #expect(await ContainerExitCodeStore.shared.waitForCode(id: id) == (startError == nil ? 7 : 9))
        await ContainerExitCodeStore.shared.remove(id: id)
    }

    @Test("a start that fails leaves the previous run's code", arguments: [true, false])
    func failureKeepsCode(beforeStartFails: Bool) async throws {
        let id = beforeStartFails ? "launch-fails-early" : "launch-fails-start"
        await ContainerExitCodeStore.shared.set(id: id, code: 9)
        let error = Self.refused
        let process = RacingProcess(startError: beforeStartFails ? nil : error, code: 7)
        await #expect(throws: ContainerizationError.self) {
            try await launch(process, id) { _ in if beforeStartFails { throw error } }
        }
        #expect(await ContainerExitCodeStore.shared.get(id: id) == 9)
        await ContainerExitCodeStore.shared.remove(id: id)
    }

    /// Parks stdio for `id` as an attach would and claims it as `startInternal` does.
    private func parkedAttach(_ id: String) async throws -> (pipes: StdioPipes, token: UUID, claimed: StdioPipes) {
        let pipes = try #require(StdioPipes.make(.all))
        let token = try #require(await PendingAttachStart.shared.park(containerId: id, pipes: pipes))
        #expect(await PendingAttachStart.shared.adopt(containerId: id, token: token))
        let claimed = try #require(await PendingAttachStart.shared.claim(containerId: id))
        return (pipes, token, claimed)
    }

    @Test("hands the process to a parked attach instead of failing it")
    func keepsAttach() async throws {
        let id = "launch-race-attach"
        let (pipes, token, claimed) = try await parkedAttach(id)
        try await launch(RacingProcess(startError: Self.lostRace, code: 0), id, attached: claimed)
        let started = try await PendingAttachStart.shared.waitForStart(containerId: id, token: token)
        #expect(started.id == "init")
        pipes.closeAll()
    }

    @Test("any other error fails the attach and the start")
    func otherErrorFails() async throws {
        let id = "launch-other-error"
        let (pipes, token, claimed) = try await parkedAttach(id)
        let process = RacingProcess(startError: Self.refused, code: 0)
        await #expect(throws: ContainerizationError.self) {
            try await launch(process, id, attached: claimed)
        }
        await #expect(throws: ContainerizationError.self) {
            _ = try await PendingAttachStart.shared.waitForStart(containerId: id, token: token)
        }
        // `launchBooted` closed only the ends a real bootstrap would have kept.
        pipes.closeAll()
    }
}
