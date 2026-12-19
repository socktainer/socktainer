import ContainerAPIClient
import ContainerResource
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import socktainer

@Suite("Container removal — exec cleanup")
struct ContainerDeleteExecCleanupTests {
    private struct DeleteFailed: Error {}

    private static func makeConfig(_ containerId: String, hexId: String?) -> ExecManager.ExecConfig {
        ExecManager.ExecConfig(
            containerId: containerId, cmd: ["true"], attachStdin: false, attachStdout: true,
            attachStderr: true, tty: false, detach: false, env: [], user: nil, workingDir: nil,
            containerHexId: hexId)
    }

    @Test("Exec inspect returns the Docker instance ID or the native ID when it was not recorded", arguments: [true, false])
    func inspectContainerID(hasHexId: Bool) async throws {
        struct Inspection: Decodable {
            let ContainerID: String
        }
        let nativeId = "inspect-\(UUID().uuidString.lowercased())"
        let hexId = DockerContainerID.hexId(nativeId: nativeId, createdAt: Date(timeIntervalSince1970: 100))
        try await withApp(configure: { _ in }) { app in
            let router = app.regexRouter(with: app.logger)
            app.setRegexRouter(router)
            router.installMiddleware(on: app)
            try app.register(collection: ExecRoute(client: VanishedContainerMock()))
            let exec = await ExecManager.shared.create(config: Self.makeConfig(nativeId, hexId: hasHexId ? hexId : nil))
            do {
                try await app.testing().test(.GET, "/v1.51/exec/\(exec)/json") { res async throws in
                    #expect(res.status == .ok)
                    let inspection = try JSONDecoder().decode(Inspection.self, from: Data(res.body.readableBytesView))
                    #expect(inspection.ContainerID == (hasHexId ? hexId : nativeId))
                }
            } catch {
                await ExecManager.shared.remove(id: exec)
                throw error
            }
            await ExecManager.shared.remove(id: exec)
        }
    }

    @Test("Removing an instance, as delete and prune do, drops its execs only after a successful delete")
    func removeInstancePurgesExecs() async throws {
        let suffix = UUID().uuidString.lowercased()
        let nativeId = "delete-exec-c1-\(suffix)"
        let otherId = "delete-exec-c2-\(suffix)"
        let hexId = DockerContainerID.hexId(nativeId: nativeId, createdAt: Date(timeIntervalSince1970: 100))
        let store = RestartPolicyOverrideStore()

        let doomed = await ExecManager.shared.create(config: Self.makeConfig(nativeId, hexId: hexId))
        let kept = await ExecManager.shared.create(
            config: Self.makeConfig(otherId, hexId: DockerContainerID.hexId(nativeId: otherId, createdAt: nil)))
        // A new container that reused the name while the delete was still removing volumes.
        let replacement = await ExecManager.shared.create(
            config: Self.makeConfig(
                nativeId, hexId: DockerContainerID.hexId(nativeId: nativeId, createdAt: Date(timeIntervalSince1970: 1))))

        await #expect(throws: DeleteFailed.self) {
            try await ClientContainerService.removeInstance(hexId: hexId, nativeId: nativeId, store: store) {
                throw DeleteFailed()
            }
        }
        #expect(await ExecManager.shared.get(id: doomed) != nil, "a failed delete must keep the container's execs")

        try await ClientContainerService.removeInstance(hexId: hexId, nativeId: nativeId, store: store) {}

        #expect(await ExecManager.shared.get(id: doomed) == nil, "exec must not outlive its container")
        #expect(await ExecManager.shared.get(id: kept) != nil, "other containers' execs must survive")
        #expect(await ExecManager.shared.get(id: replacement) != nil, "a same-name replacement's execs must survive")
        // The purged exec's observer may still report its exit after the purge.
        await ExecManager.shared.setExitCode(id: doomed, code: 0)
        #expect(await ExecManager.shared.exitCode(id: doomed) == nil, "a late exit code must not re-create state")
        await ExecManager.shared.remove(id: kept)
        await ExecManager.shared.remove(id: replacement)
    }

    @Test("Deleting a container that is already gone natively still drops the cached instance's execs")
    func deleteOfVanishedContainerPurgesExecs() async throws {
        let suffix = UUID().uuidString.lowercased()
        let nativeId = "delete-exec-gone-\(suffix)"
        let hexId = DockerContainerID.hexId(nativeId: nativeId, createdAt: Date(timeIntervalSince1970: 200))
        await ContainerInfoCache.shared.set(hexId: hexId, nativeId: nativeId, image: "alpine:latest", labels: [:])
        let exec = await ExecManager.shared.create(config: Self.makeConfig(nativeId, hexId: hexId))

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerDeleteRoute(client: VanishedContainerMock()))
            try await app.testing().test(.DELETE, "/v1.51/containers/\(nativeId)") { res async in
                #expect(res.status == .notFound)
            }
        }

        #expect(await ExecManager.shared.get(id: exec) == nil, "exec must not outlive a container removed elsewhere")
    }

    @Test(
        "startExec rejects a replacement container with 404 and checks matching/nil IDs",
        arguments: ["replacement", "same", "nil"]
    )
    func startExecChecksContainerIdentity(scenario: String) async throws {
        let nativeId = "start-exec-\(scenario)-\(UUID().uuidString.lowercased())"
        let snapshot = try makeContainerSnapshot(
            nativeId: nativeId, networks: [],
            labels: [AppleContainerTimestampResolver.legacyCreationTimestampLabel: "100"], status: .stopped)
        let recordedHexId: String? =
            switch scenario {
            case "replacement": DockerContainerID.hexId(nativeId: nativeId, createdAt: Date(timeIntervalSince1970: 200))
            case "same": DockerContainerID.hexId(for: snapshot)
            default: nil
            }
        let isReplacement = scenario == "replacement"
        try await withApp(configure: { _ in }) { app in
            let router = app.regexRouter(with: app.logger)
            app.setRegexRouter(router)
            router.installMiddleware(on: app)
            try app.register(collection: ExecRoute(client: StoppedContainerMock(snapshot: snapshot)))
            let exec = await ExecManager.shared.create(config: Self.makeConfig(nativeId, hexId: recordedHexId))
            do {
                try await app.testing().test(
                    .POST, "/v1.51/exec/\(exec)/start",
                    headers: ["Content-Type": "application/json"],
                    body: ByteBuffer(string: #"{"Detach":true}"#)
                ) { res async in
                    #expect(res.status == (isReplacement ? .notFound : .conflict))
                    if isReplacement, let recordedHexId {
                        #expect(res.body.string.contains("No such container: \(recordedHexId)"))
                    }
                }
                #expect(await ExecManager.shared.isRunning(id: exec) == false)
                #expect(await ExecManager.shared.markStarted(id: exec) == true)
            } catch {
                await ExecManager.shared.remove(id: exec)
                throw error
            }
            await ExecManager.shared.remove(id: exec)
        }
    }
}

/// Returns a fixed stopped snapshot whose `enforceContainerRunning` throws 409.
private struct StoppedContainerMock: ClientContainerProtocol {
    let snapshot: ContainerSnapshot
    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { [snapshot] }
    func getContainer(id: String) async throws -> ContainerSnapshot? { snapshot }
    func enforceContainerRunning(container: ContainerSnapshot) throws { throw Abort(.conflict, reason: "Container is not running") }
    func start(id: String, detachKeys: String?) async throws {}
    func stop(id: String, signal: String?, timeout: Int?) async throws {}
    func restart(id: String, signal: String?, timeout: Int?) async throws {}
    func kill(id: String, signal: String?) async throws {}
    func delete(id: String) async throws {}
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait { RESTContainerWait(statusCode: 0) }
    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64) { ([], 0) }
}

/// A container removed outside socktainer: lookups find nothing and the delete reports it missing.
private struct VanishedContainerMock: ClientContainerProtocol {
    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { [] }
    func getContainer(id: String) async throws -> ContainerSnapshot? { nil }
    func enforceContainerRunning(container: ContainerSnapshot) throws {}
    func start(id: String, detachKeys: String?) async throws {}
    func stop(id: String, signal: String?, timeout: Int?) async throws {}
    func restart(id: String, signal: String?, timeout: Int?) async throws {}
    func kill(id: String, signal: String?) async throws {}
    func delete(id: String) async throws { throw ClientContainerError.notFound(id: id) }
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait {
        RESTContainerWait(statusCode: 0)
    }
    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64) {
        ([], 0)
    }
}
