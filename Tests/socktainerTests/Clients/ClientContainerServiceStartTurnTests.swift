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

    private func startedAfterQueuing(
        _ requested: ContainerSnapshot, thenFinding found: ContainerSnapshot?
    ) async throws -> ContainerSnapshot? {
        let admission = VMLifecycleAdmission(limit: 1)
        let present = OSAllocatedUnfairLock<ContainerSnapshot?>(initialState: requested)
        let started = OSAllocatedUnfairLock<ContainerSnapshot?>(initialState: nil)

        let queued = try await admission.withSlot {
            let queued = Task {
                try await ClientContainerService.whenItsTurnToStart(
                    requested, copyUps: PendingCopyUps(), admission: admission,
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
