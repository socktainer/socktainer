import ContainerAPIClient
import ContainerResource
import ContainerizationOCI
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import socktainer

/// An exec of the container `makeSnapshot(id: containerId)` builds, unless
/// `containerHexId` names another instance of it.
private func execConfig(
    containerId: String,
    containerHexId: String? = nil,
    cmd: [String] = ["sleep", "infinity"]
) -> ExecManager.ExecConfig {
    ExecManager.ExecConfig(
        containerId: containerId,
        cmd: cmd,
        attachStdin: false,
        attachStdout: true,
        attachStderr: true,
        tty: false,
        detach: false,
        env: [],
        user: nil,
        workingDir: nil,
        containerHexId: containerHexId ?? dockerId(containerId)
    )
}

private func makeSnapshot(id: String) -> ContainerSnapshot {
    let processConfig = ProcessConfiguration(
        executable: "/bin/sh",
        arguments: [],
        environment: [],
        workingDirectory: "/",
        terminal: false,
        user: .id(uid: 0, gid: 0)
    )
    let imageDesc = ImageDescription(
        reference: "alpine:latest",
        descriptor: Descriptor(mediaType: "application/vnd.oci.image.index.v1+json", digest: "sha256:abc", size: 0)
    )
    let config = ContainerConfiguration(id: id, image: imageDesc, process: processConfig)
    return ContainerSnapshot(configuration: config, status: .running, networks: [], startedDate: Date(timeIntervalSinceNow: -30))
}

/// Resolves any reference — a name, a Docker id, a prefix — to the one container
/// it holds, the way the real client resolves references to a native id.
private struct SingleContainerClient: ClientContainerProtocol {
    let container: ContainerSnapshot

    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { [container] }
    func getContainer(id: String) async throws -> ContainerSnapshot? { container }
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

/// `ExecIDs` on container inspect lists the container's execs that have not exited,
/// as moby does, so clients can find a container's running exec processes (and read
/// each one with GET /exec/{id}/json) — socktainer used to report `null` always.
@Suite("Container inspect ExecIDs")
struct ExecIDsTests {

    private func withRoutes(
        container: ContainerSnapshot,
        test: @escaping (Application) async throws -> Void
    ) async throws {
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            let client = SingleContainerClient(container: container)
            try app.register(collection: ContainerInspectRoute(client: client))
            try app.register(collection: ExecRoute(client: client))
            try await test(app)
        }
    }

    private func inspectExecIDs(_ app: Application, _ reference: String) async throws -> [String]? {
        var ids: [String]?
        try await app.testing().test(.GET, "/v1.51/containers/\(reference)/json") { res async throws in
            #expect(res.status == .ok)
            ids = try res.content.decode(RESTContainerInspect.self).ExecIDs
        }
        return ids
    }

    @Test("A container with no exec reports no ExecIDs")
    func noExecIsNull() async throws {
        try await withRoutes(container: makeSnapshot(id: "execids-none")) { app in
            try #expect(await inspectExecIDs(app, "execids-none") == nil)
        }
    }

    @Test("ExecIDs lists the container's unexited execs oldest first, not its exited ones nor another container's")
    func listsUnexitedExecsInOrder() async throws {
        let id = "execids-listed"
        let first = await ExecManager.shared.create(config: execConfig(containerId: id))
        let exited = await ExecManager.shared.create(config: execConfig(containerId: id))
        let created = await ExecManager.shared.create(config: execConfig(containerId: id))
        let other = await ExecManager.shared.create(config: execConfig(containerId: "execids-other"))
        _ = await ExecManager.shared.markStarted(id: first)
        _ = await ExecManager.shared.markStarted(id: exited)
        await ExecManager.shared.setExitCode(id: exited, code: 0)

        try await withRoutes(container: makeSnapshot(id: id)) { app in
            try #expect(await inspectExecIDs(app, id) == [first, created])
        }
        // The exited exec is still inspectable on its own, as in Docker.
        #expect(await ExecManager.shared.get(id: exited) != nil)

        for execId in [first, exited, created, other] { await ExecManager.shared.remove(id: execId) }
    }

    @Test("An exec created through any reference to the container is listed under its native id")
    func execCreatedByReferenceIsListed() async throws {
        let id = "execids-by-reference"
        try await withRoutes(container: makeSnapshot(id: id)) { app in
            var execId = ""
            try await app.testing().test(
                .POST, "/v1.51/containers/0123456789ab/exec",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(string: #"{"Cmd":["code-server","--bind-addr","0.0.0.0:8080"]}"#)
            ) { res async throws in
                #expect(res.status == .created)
                execId = try JSONDecoder().decode(CreateExecResponse.self, from: Data(buffer: res.body)).Id
            }
            #expect(await ExecManager.shared.get(id: execId)?.containerId == id)
            try #expect(await inspectExecIDs(app, id) == [execId])

            // Exec inspect reports the container's Docker id, as moby does, not
            // the native name nor the reference the exec was created with.
            try await app.testing().test(.GET, "/v1.51/exec/\(execId)/json") { res async throws in
                #expect(res.status == .ok)
                let body = try JSONSerialization.jsonObject(with: Data(buffer: res.body)) as? [String: Any]
                #expect(body?["ContainerID"] as? String == DockerContainerID.hexId(for: makeSnapshot(id: id)))
            }
            await ExecManager.shared.remove(id: execId)
        }
    }

    @Test("A failed native delete keeps the container's execs; a successful one forgets them")
    func deleteForgetsExecs() async throws {
        struct DeleteFailed: Error {}
        let id = "execids-deleted"
        let execId = await ExecManager.shared.create(config: execConfig(containerId: id))
        let other = await ExecManager.shared.create(config: execConfig(containerId: "execids-kept"))

        await #expect(throws: DeleteFailed.self) {
            try await ClientContainerService.removeInstance(hexId: dockerId(id), nativeId: id, store: RestartPolicyOverrideStore()) { throw DeleteFailed() }
        }
        #expect(await ExecManager.shared.unexitedIds(forContainerHexId: dockerId(id)) == [execId])

        try await ClientContainerService.removeInstance(hexId: dockerId(id), nativeId: id, store: RestartPolicyOverrideStore()) {}
        #expect(await ExecManager.shared.unexitedIds(forContainerHexId: dockerId(id)).isEmpty)
        #expect(await ExecManager.shared.get(id: execId) == nil)
        #expect(await ExecManager.shared.unexitedIds(forContainerHexId: dockerId("execids-kept")) == [other])

        await ExecManager.shared.remove(id: other)
    }

    @Test("Deleting a container forgets all its execs, started, exited or not")
    func deleteForgetsManyExecs() async throws {
        let id = "execids-deleted-many"
        var execIds: [String] = []
        for index in 0..<50 {
            let execId = await ExecManager.shared.create(config: execConfig(containerId: id))
            if index.isMultiple(of: 2) { _ = await ExecManager.shared.markStarted(id: execId) }
            if index.isMultiple(of: 3) { await ExecManager.shared.setExitCode(id: execId, code: 0) }
            execIds.append(execId)
        }
        let other = await ExecManager.shared.create(config: execConfig(containerId: "execids-kept-many"))

        try await ClientContainerService.removeInstance(hexId: dockerId(id), nativeId: id, store: RestartPolicyOverrideStore()) {}
        for execId in execIds { #expect(await ExecManager.shared.get(id: execId) == nil) }
        #expect(await ExecManager.shared.unexitedIds(forContainerHexId: dockerId(id)).isEmpty)
        #expect(await ExecManager.shared.unexitedIds(forContainerHexId: dockerId("execids-kept-many")) == [other])

        await ExecManager.shared.remove(id: other)
    }

    @Test("An exec whose exit only stalled stays listed until its real exit is recorded")
    func stalledExecStaysListed() async throws {
        let id = "execids-stalled"
        let execId = await ExecManager.shared.create(config: execConfig(containerId: id))
        _ = await ExecManager.shared.markStarted(id: execId)

        // The provisional -1 is what GET /exec/{id}/json reads meanwhile.
        await ExecManager.shared.setStalled(id: execId)
        #expect(await ExecManager.shared.exitCode(id: execId) == -1)
        #expect(await ExecManager.shared.unexitedIds(forContainerHexId: dockerId(id)) == [execId])

        await ExecManager.shared.setExitCode(id: execId, code: 0)
        #expect(await ExecManager.shared.unexitedIds(forContainerHexId: dockerId(id)).isEmpty)

        await ExecManager.shared.remove(id: execId)
    }

    @Test("An exec of an earlier container under the same name is neither listed nor started in the replacement")
    func execOfReplacedContainer() async throws {
        let id = "execids-replaced"
        let execId = await ExecManager.shared.create(
            config: execConfig(containerId: id, containerHexId: String(repeating: "0", count: 64)))

        try await withRoutes(container: makeSnapshot(id: id)) { app in
            #expect(try await inspectExecIDs(app, id) == nil)
            try await app.testing().test(
                .POST, "/v1.51/exec/\(execId)/start",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(string: #"{"Detach":true}"#)
            ) { res async throws in
                #expect(res.status == .notFound)
            }
        }
        // Not marked started: the start was refused before anything ran.
        #expect(await ExecManager.shared.markStarted(id: execId))

        await ExecManager.shared.remove(id: execId)
    }
}

private func dockerId(_ nativeId: String) -> String {
    DockerContainerID.hexId(for: makeSnapshot(id: nativeId))
}
