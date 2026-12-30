import ContainerResource
import Foundation
import Testing
import os

@testable import socktainer

@Suite("PendingCopyUps — a container starts only once its volumes are filled", .timeLimit(.minutes(1)))
struct PendingCopyUpsTests {
    @Test("rebuilding a container with its staged files waits for its copy-up")
    func rebuildWaitsForCopyUp() async throws {
        let container = try makeUniqueContainer()
        let stagedFile = Filesystem.virtiofs(source: "/staging/server.crt", destination: "/etc/ssl/server.crt", options: ["ro"])

        let isHeldBack = try await isHeldBack(containerId: container.id, by: .shared) {
            try? await ClientContainerService().rebuild(container: container, staged: [stagedFile])
        }

        #expect(isHeldBack)
    }

    @Test("rebuilding a container on the rootfs of a directory upload waits for its copy-up")
    func adoptingOwnedRootfsWaitsForCopyUp() async throws {
        let fixture = OwnedRootfsFixture(adoptOwnedRootfs: { _, _, _ in })
        defer { fixture.cleanUp() }
        let container = try fixture.makeContainerWithoutRootfs()
        let upload = try fixture.makeTar(directories: ["seed"], files: ["seed/orders.sql": "select 1;\n"], links: [:])

        let isHeldBack = try await isHeldBack(containerId: container.id, by: .shared) {
            try? await fixture.service.putArchive(container: container, path: "/srv", tarPath: upload, noOverwriteDirNonDir: true)
        }

        #expect(isHeldBack)
    }

    @Test("an attach is not held back, so its streams are ready before the start boots the container")
    func attachPreparationDoesNotWait() async throws {
        let container = try makeUniqueContainer()

        let isHeldBack = try await isHeldBack(containerId: container.id, by: .shared) {
            try? await ClientContainerService().prepareForStart(container: container)
        }

        #expect(!isHeldBack)
    }

    @Test("a copy-up holds back only its own container")
    func otherContainersStartFreely() async throws {
        let copyUps = PendingCopyUps()
        await copyUps.begin(containerId: "postgres")
        await copyUps.begin(containerId: "redis")
        copyUps.finish(containerId: "redis")

        let isFinished = OSAllocatedUnfairLock(initialState: false)
        async let start: Void = {
            await copyUps.waitUntilFinished(containerId: "redis")
            isFinished.withLock { $0 = true }
        }()
        defer { copyUps.finish(containerId: "redis") }
        while !copyUps.hasWaiters(containerId: "redis"), !isFinished.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(5))
        }

        #expect(!copyUps.hasWaiters(containerId: "redis"))
    }

    @Test("a second create on the same name does not end the wait for the first")
    func waitsForEveryCreateOnTheSameName() async throws {
        let copyUps = PendingCopyUps()
        await copyUps.begin(containerId: "postgres")
        await copyUps.begin(containerId: "postgres")

        async let start: Void = copyUps.waitUntilFinished(containerId: "postgres")
        while !copyUps.hasWaiters(containerId: "postgres") { await Task.yield() }

        copyUps.finish(containerId: "postgres")
        #expect(copyUps.hasWaiters(containerId: "postgres"))
        copyUps.finish(containerId: "postgres")
        await start
    }

    @Test("a start waits for the copy-up, then keeps new ones away until it is done")
    func startExcludesCopyUps() async throws {
        let copyUps = PendingCopyUps()

        let isHeldBack = try await isHeldBack(containerId: "postgres", by: copyUps) {
            await copyUps.duringStart(containerId: "postgres") {}
        }
        #expect(isHeldBack)

        await copyUps.duringStart(containerId: "redis") {
            #expect(!copyUps.beginUnlessStarting(containerId: "redis"))
            #expect(copyUps.beginUnlessStarting(containerId: "postgres"))
        }
        #expect(copyUps.beginUnlessStarting(containerId: "redis"))
    }

    @Test("a create waits for a start under the same name before filling its volumes")
    func createWaitsForStartOnTheSameName() async throws {
        let copyUps = PendingCopyUps()
        let isRegistered = OSAllocatedUnfairLock(initialState: false)

        let create = await copyUps.duringStart(containerId: "postgres") {
            let create = Task {
                await copyUps.begin(containerId: "postgres")
                isRegistered.withLock { $0 = true }
            }
            while !copyUps.hasWaiters(containerId: "postgres"), !isRegistered.withLock({ $0 }) { await Task.yield() }
            #expect(!isRegistered.withLock { $0 })
            return create
        }

        await create.value
        #expect(isRegistered.withLock { $0 })
    }

    private func isHeldBack(
        containerId: String, by copyUps: PendingCopyUps, _ action: @escaping @Sendable () async -> Void
    ) async throws -> Bool {
        let isDone = OSAllocatedUnfairLock(initialState: false)
        await copyUps.begin(containerId: containerId)
        async let running: Void = {
            await action()
            isDone.withLock { $0 = true }
        }()
        defer { copyUps.finish(containerId: containerId) }
        while !copyUps.hasWaiters(containerId: containerId), !isDone.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        return copyUps.hasWaiters(containerId: containerId)
    }

    private func makeUniqueContainer() throws -> ContainerSnapshot {
        try makeContainerSnapshot(nativeId: "postgres-\(UUID().uuidString)", networks: [], labels: [:])
    }
}
