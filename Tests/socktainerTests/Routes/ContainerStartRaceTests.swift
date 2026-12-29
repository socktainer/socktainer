import ContainerAPIClient
import ContainerResource
import ContainerizationError
import Testing
import Vapor
import VaporTesting

@testable import socktainer

/// A client whose `start` throws a fixed error, leaving the container running when
/// `runningAfterStart` is set.
private actor ThrowingStartClient: ClientContainerProtocol {
    var snapshot: ContainerSnapshot
    let error: any Error
    let runningAfterStart: Bool

    init(snapshot: ContainerSnapshot, error: any Error, runningAfterStart: Bool = false) {
        self.snapshot = snapshot
        self.error = error
        self.runningAfterStart = runningAfterStart
    }

    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { [snapshot] }
    func getContainer(id: String) async throws -> ContainerSnapshot? { snapshot }
    nonisolated func enforceContainerRunning(container: ContainerSnapshot) throws {}
    func start(id: String, detachKeys: String?) async throws {
        if runningAfterStart {
            snapshot = try makeContainerSnapshot(
                nativeId: snapshot.id, ip: "192.168.65.92", network: "default", labels: [:], status: .running)
        }
        throw error
    }
    func stop(id: String, signal: String?, timeout: Int?) async throws {}
    func restart(id: String, signal: String?, timeout: Int?) async throws {}
    func kill(id: String, signal: String?) async throws {}
    func delete(id: String) async throws {}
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

    @Test("a start that lost the race succeeds")
    func lostRace() async throws {
        let snapshot = try makeContainerSnapshot(nativeId: "lost-race", ip: "192.168.65.92", network: "default", labels: [:])
        let error = ContainerizationError(.invalidState, message: "container expected to be in created state, got: booted")
        try await start(ThrowingStartClient(snapshot: snapshot, error: error), "lost-race", expect: .noContent)
    }

    @Test("an error that left the container running succeeds")
    func runningDespiteError() async throws {
        let snapshot = try makeContainerSnapshot(nativeId: "running-anyway", ip: "192.168.65.92", network: "default", labels: [:])
        let error = ContainerizationError(.internalError, message: "already running")
        let client = ThrowingStartClient(snapshot: snapshot, error: error, runningAfterStart: true)
        try await start(client, "running-anyway", expect: .noContent)
    }
}
