import ContainerAPIClient
import ContainerResource
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import socktainer

/// `docker run --rm` waits for `condition=removed` after a failed start, because Docker
/// removes an `AutoRemove` container whose start failed.
@Suite("ContainerStartRoute — --rm container removed after a failed start")
struct ContainerStartFailureAutoRemoveTests {
    struct StartFailed: Error {}

    private func snapshot(_ nativeId: String) throws -> ContainerSnapshot {
        try makeContainerSnapshot(nativeId: nativeId, ip: "192.168.65.81", network: "default", labels: [:])
    }

    private func startFailing(
        _ snapshot: ContainerSnapshot, deleteError: (any Error)? = nil
    ) async throws -> (StaticSnapshotClientMock, EventBroadcaster) {
        let nativeId = snapshot.id
        let mock = StaticSnapshotClientMock(snapshot: snapshot, startError: StartFailed(), deleteError: deleteError)
        let broadcaster = EventBroadcaster()
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = broadcaster
            try app.register(collection: ContainerStartRoute(client: mock))

            try await app.testing().test(.POST, "/v1.51/containers/\(nativeId)/start") { res async in
                #expect(res.status == .internalServerError)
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
        #expect(await ContainerExitCodeStore.shared.get(id: nativeId) == 255)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    @Test("a --rm container recorded only in the persisted create options is removed")
    func removesRecordedAutoRemoveContainer() async throws {
        let container = try snapshot("rm-recorded-start-fails")
        try await PreStartInjectionStore.shared.rememberCreateOptions(containerId: container.id, autoRemove: true)

        let (mock, broadcaster) = try await startFailing(container)

        #expect(await mock.deleted == [container.id])
        #expect(await broadcaster.emittedRecently(id: DockerContainerID.hexId(for: container), action: "destroy", within: 60))
        #expect(await ContainerExitCodeStore.shared.get(id: container.id) == 255)
        await ContainerExitCodeStore.shared.remove(id: container.id)
        try await PreStartInjectionStore.shared.clear(containerId: container.id)
    }

    @Test("a --rm container already gone is still cleaned up")
    func alreadyGone() async throws {
        let container = try snapshot("rm-gone-start-fails")
        let hexId = DockerContainerID.hexId(for: container)
        await ContainerInfoCache.shared.markAutoRemove(hexId: hexId, nativeId: container.id)

        let (_, broadcaster) = try await startFailing(container, deleteError: ClientContainerError.notFound(id: container.id))

        #expect(await broadcaster.emittedRecently(id: hexId, action: "destroy", within: 60))
        #expect(await ContainerExitCodeStore.shared.get(id: container.id) == 255)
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
        #expect(await ContainerExitCodeStore.shared.get(id: container.id) == nil)
        #expect(await ContainerInfoCache.shared.consumeAutoRemove(id: container.id), "the exit observers still own the --rm mark")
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
            await ContainerStartRoute.removeAfterFailedStart(container: container, error: StartFailed(), client: mock, req: req)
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
            ("Exec format error", Int32(255)),
            ("container web not found", Int32(255)),
            ("vm failed to boot", Int32(255)),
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
        ])
    func reasons(message: String, reason: String) {
        struct Failure: Error, CustomStringConvertible { let description: String }
        #expect(ContainerStartRoute.startFailureReason(Failure(description: message)) == reason)
    }

    @Test("a container without --rm is kept after a failed start")
    func keepsOtherContainers() async throws {
        let container = try snapshot("keep-start-fails")
        let (mock, broadcaster) = try await startFailing(container)

        #expect(await mock.deleted.isEmpty)
        #expect(await broadcaster.emittedRecently(id: DockerContainerID.hexId(for: container), action: "destroy", within: 60) == false)
    }
}
