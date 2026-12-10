import Foundation
import Testing

@testable import socktainer

@Suite("Container removal — exec cleanup")
struct ContainerDeleteExecCleanupTests {
    private struct DeleteFailed: Error {}

    private static func makeConfig(_ containerId: String, hexId: String) -> ExecManager.ExecConfig {
        ExecManager.ExecConfig(
            containerId: containerId, cmd: ["true"], attachStdin: false, attachStdout: true,
            attachStderr: true, tty: false, detach: false, env: [], user: nil, workingDir: nil,
            containerHexId: hexId)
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
}
