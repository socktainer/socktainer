import ContainerAPIClient
import ContainerResource
import ContainerizationOCI
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import socktainer

/// Regression test: nothing ever removed ExecManager entries, so every `docker exec` leaked
/// its config for the life of the process, even after the container was deleted.
@Suite("ContainerDeleteRoute — exec cleanup")
struct ContainerDeleteExecCleanupTests {

    @Test(
        "Deleting a container purges its execs and leaves other containers' and a same-name replacement's execs",
        arguments: ["name", "Docker ID"])
    func deletePurgesExecs(reference form: String) async throws {
        let suffix = UUID().uuidString.lowercased()
        let nativeId = "delete-exec-c1-\(suffix)"
        let otherId = "delete-exec-c2-\(suffix)"
        let proc = ProcessConfiguration(
            executable: "/bin/sh", arguments: [], environment: [],
            workingDirectory: "/", terminal: false, user: .id(uid: 0, gid: 0)
        )
        let img = ImageDescription(
            reference: "alpine:latest",
            descriptor: Descriptor(
                mediaType: "application/vnd.oci.image.index.v1+json",
                digest: "sha256:abc", size: 0
            )
        )
        let snapshot = ContainerSnapshot(
            configuration: ContainerConfiguration(id: nativeId, image: img, process: proc),
            status: .stopped, networks: [])

        func makeConfig(_ containerId: String, hexId: String) -> ExecManager.ExecConfig {
            ExecManager.ExecConfig(
                containerId: containerId, cmd: ["true"], attachStdin: false, attachStdout: true,
                attachStderr: true, tty: false, detach: false, env: [], user: nil, workingDir: nil,
                containerHexId: hexId)
        }
        let doomed = await ExecManager.shared.create(
            config: makeConfig(nativeId, hexId: DockerContainerID.hexId(for: snapshot)))
        let kept = await ExecManager.shared.create(
            config: makeConfig(otherId, hexId: DockerContainerID.hexId(nativeId: otherId, createdAt: nil)))
        // A new container that reused the name while the delete was still removing volumes.
        let replacement = await ExecManager.shared.create(
            config: makeConfig(
                nativeId, hexId: DockerContainerID.hexId(nativeId: nativeId, createdAt: Date(timeIntervalSince1970: 1))))

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerDeleteRoute(client: ExecCleanupMock(snapshot: snapshot)))

            let reference = form == "name" ? nativeId : DockerContainerID.hexId(for: snapshot)
            try await app.testing().test(.DELETE, "/v1.51/containers/\(reference)") { res async in
                #expect(res.status == .noContent)
            }
        }

        #expect(await ExecManager.shared.get(id: doomed) == nil, "exec must not outlive its container")
        #expect(await ExecManager.shared.get(id: kept) != nil, "other containers' execs must survive")
        #expect(await ExecManager.shared.get(id: replacement) != nil, "a same-name replacement's execs must survive")
        // The purged exec's observer may still report its exit after the purge.
        await ExecManager.shared.setExitCode(id: doomed, code: 0)
        #expect(await ExecManager.shared.exitCode(id: doomed) == nil, "a late exit code must not re-create state")
        await ExecManager.shared.remove(id: kept)
        await ExecManager.shared.remove(id: replacement)
    }
}

private struct ExecCleanupMock: ClientContainerProtocol {
    let snapshot: ContainerSnapshot
    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { [snapshot] }
    func getContainer(id: String) async throws -> ContainerSnapshot? { snapshot }
    func enforceContainerRunning(container: ContainerSnapshot) throws {}
    func start(id: String, detachKeys: String?) async throws {}
    func stop(id: String, signal: String?, timeout: Int?) async throws {}
    func restart(id: String, signal: String?, timeout: Int?) async throws {}
    func kill(id: String, signal: String?) async throws {}
    func delete(id: String) async throws {}
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait {
        RESTContainerWait(statusCode: 0)
    }
    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64) {
        ([], 0)
    }
}
