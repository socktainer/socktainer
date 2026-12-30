import ContainerResource
import Foundation
import Testing
import os

@testable import socktainer

@Suite("ClientContainerService — a queued start only launches the container it was asked for", .timeLimit(.minutes(1)))
struct ClientContainerServiceStartTurnTests {
    @Test("a container created again under the same name while the start was queued is not started")
    func replacedWhileQueued() async throws {
        let requested = try orders(createdAt: "1766500000.25")
        let replacement = try orders(createdAt: "1766500042.75")

        await #expect(throws: ClientContainerError.self) {
            _ = try await startedAfterQueuing(requested, thenFinding: replacement)
        }
    }

    @Test("a container removed while the start was queued is not started")
    func removedWhileQueued() async throws {
        let requested = try orders(createdAt: "1766500000.25")

        await #expect(throws: ClientContainerError.self) {
            _ = try await startedAfterQueuing(requested, thenFinding: nil)
        }
    }

    @Test("the attach waiting for a container that was replaced ends, and its replacement's attach stays")
    func replacedWhileQueuedEndsItsAttach() async throws {
        let requested = try orders(createdAt: "1766500000.25")
        let replacement = try orders(createdAt: "1766500042.75")
        let attaches = PendingAttachStart()
        let pipes = try #require(StdioPipes.make(.all))
        let token = try #require(await attaches.park(containerId: "orders", pipes: pipes))
        #expect(await attaches.adopt(containerId: "orders", token: token))
        let attach = Task { try await attaches.waitForStart(containerId: "orders", token: token) }

        await #expect(throws: ClientContainerError.self) {
            _ = try await startedAfterQueuing(requested, thenFinding: replacement, attaches: attaches)
        }

        guard await attaches.parkedToken(containerId: "orders") == nil else {
            Issue.record("the attach is still waiting")
            #expect(await attaches.cancel(containerId: "orders", token: token))
            pipes.closeAll()
            return
        }
        await #expect(throws: PendingAttachStart.WaitError.self) { try await attach.value }
        let replacementPipes = try #require(StdioPipes.make(.all))
        defer { replacementPipes.closeAll() }
        let replacementToken = try #require(await attaches.park(containerId: "orders", pipes: replacementPipes))
        await attaches.release(containerId: "orders", token: token)
        #expect(await attaches.parkedToken(containerId: "orders") == replacementToken)
    }

    @Test("a container rebuilt with its uploads while the start was queued starts with its new mounts")
    func rebuiltWhileQueued() async throws {
        let requested = try orders(createdAt: "1766500000.25")
        var rebuilt = requested.configuration
        rebuilt.mounts = [.virtiofs(source: "/staging/server.crt", destination: "/etc/ssl/server.crt", options: ["ro"])]

        let started = try await startedAfterQueuing(
            requested, thenFinding: ContainerSnapshot(configuration: rebuilt, status: .stopped, networks: []))

        #expect(started?.configuration.mounts.map(\.destination) == ["/etc/ssl/server.crt"])
    }

    @Test("a rebuild keeps the Docker ID of a container created outside socktainer")
    func rebuildKeepsDockerId() throws {
        let native = try makeContainerSnapshot(nativeId: "orders", networks: [], labels: [:])
        let created = Date(timeIntervalSince1970: 1_766_500_000.25)

        let rebuilt = ContainerSnapshot(
            configuration: ClientContainerService.pinningCreation(native, creationDate: { _ in created }), status: .stopped, networks: [])

        #expect(DockerContainerID.hexId(for: rebuilt) == DockerContainerID.hexId(nativeId: "orders", createdAt: created))
    }

    @Test("an upload is refused once its container was replaced or started")
    func uploadTargetMustBeUnchanged() throws {
        let target = try orders(createdAt: "1766500000.25")
        let hexId = DockerContainerID.hexId(for: target)
        let replacement = try orders(createdAt: "1766500042.75")
        let started = ContainerSnapshot(configuration: target.configuration, status: .running, networks: [])

        #expect(throws: Never.self) {
            try ClientContainerService.requireStillStopped(
                ContainerSnapshot(configuration: target.configuration, status: .stopped, networks: []), hexId: hexId)
        }
        #expect(throws: ClientArchiveError.self) { try ClientContainerService.requireStillStopped(replacement, hexId: hexId) }
        #expect(throws: ClientArchiveError.self) { try ClientContainerService.requireStillStopped(started, hexId: hexId) }
    }

    @Test("a create whose reply was lost counts as done, so no second container gets the same rootfs")
    func lostCreateReplyCountsAsCreated() async throws {
        let created = try orders(createdAt: "1766500000.25")

        try await ClientContainerService.create(hexId: DockerContainerID.hexId(for: created)) {
            throw ReplyLost()
        } lookup: {
            created
        }
    }

    @Test("a create that left no container, or found another one under its name, still fails")
    func failedCreateIsReported() async throws {
        let hexId = DockerContainerID.hexId(for: try orders(createdAt: "1766500000.25"))
        let other = try orders(createdAt: "1766500042.75")

        for lookup in [{ nil }, { other }, { throw ClientContainerError.notFound(id: "orders") }] as [@Sendable () async throws -> ContainerSnapshot?] {
            await #expect(throws: ReplyLost.self) {
                try await ClientContainerService.create(hexId: hexId, by: { throw ReplyLost() }, lookup: lookup)
            }
        }
    }

    private struct ReplyLost: Error {}

    private func startedAfterQueuing(
        _ requested: ContainerSnapshot, thenFinding found: ContainerSnapshot?, attaches: PendingAttachStart = PendingAttachStart()
    ) async throws -> ContainerSnapshot? {
        let admission = VMLifecycleAdmission(limit: 1)
        let present = OSAllocatedUnfairLock<ContainerSnapshot?>(initialState: requested)
        let started = OSAllocatedUnfairLock<ContainerSnapshot?>(initialState: nil)

        let queued = try await admission.withSlot {
            let queued = Task {
                try await ClientContainerService.whenItsTurnToStart(
                    requested, copyUps: PendingCopyUps(), admission: admission, attaches: attaches,
                    lookup: { _ in present.withLock { $0 } }
                ) { current in
                    started.withLock { $0 = current }
                }
            }
            try await Task.sleep(for: .milliseconds(50))
            #expect(started.withLock { $0 } == nil)
            present.withLock { $0 = found }
            return queued
        }
        let result = await queued.result
        if case .failure = result { #expect(started.withLock { $0 } == nil) }
        try result.get()
        return started.withLock { $0 }
    }

    private func orders(createdAt: String) throws -> ContainerSnapshot {
        try makeContainerSnapshot(
            nativeId: "orders", networks: [], labels: [AppleContainerTimestampResolver.legacyCreationTimestampLabel: createdAt])
    }
}
