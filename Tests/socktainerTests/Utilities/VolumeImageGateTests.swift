import ContainerResource
import Foundation
import Logging
import Testing

@testable import socktainer

@Suite("VolumeImageGate — a volume's image is not rebuilt while a VM may have it attached", .timeLimit(.minutes(1)))
struct VolumeImageGateTests {
    private let image = "/volumes/data/volume.img"
    private let logger = Logger(label: "test")

    @Test("a volume of a container that is not stopped is left alone", arguments: RuntimeStatus.allCases.filter { $0 != .stopped })
    func leavesAttachedVolume(status: RuntimeStatus) async throws {
        let containers = [try container("user", status: status)]
        #expect(await rebuilds(containers) == false)
    }

    @Test("a volume only stopped containers use, or none, is rebuilt")
    func rebuildsDetachedVolume() async throws {
        #expect(await rebuilds([]))
        #expect(await rebuilds([try container("user", status: .stopped)]))
        #expect(await rebuilds([try container("other", status: .running, image: "/volumes/other/volume.img")]))
    }

    @Test("the volume is left alone when the containers cannot be listed")
    func leavesVolumeWhenListingFails() async {
        let log = EventLog()
        await VolumeImageGate().rebuild(image, logger: logger, listContainers: { throw CancellationError() }) {
            await log.add("rebuilt")
        }
        #expect(await log.events.isEmpty)
    }

    @Test("a rebuild waits for a start in progress, then sees the container running")
    func rebuildWaitsForStart() async throws {
        let gate = VolumeImageGate()
        let log = EventLog()
        let stopped = try container("user", status: .stopped)
        let running = try container("user", status: .running)
        let (attached, attach) = AsyncStream.makeStream(of: Void.self)

        async let start: Void = gate.whileStarting(stopped) {
            attach.finish()
            await expectWaiter(gate)
            await log.add("started")
        }
        for await _ in attached {}
        await gate.rebuild(
            image, logger: logger,
            listContainers: {
                let started = await log.events.contains("started")
                return [started ? running : stopped]
            }
        ) {
            await log.add("rebuilt")
        }
        await start
        #expect(await log.events == ["started"])
    }

    @Test("a start waits for a rebuild in progress, a start without the volume does not")
    func startWaitsForRebuild() async throws {
        let gate = VolumeImageGate()
        let log = EventLog()
        let user = try container("user", status: .stopped)
        let other = try container("other", status: .stopped, image: "/volumes/other/volume.img")
        let (listed, list) = AsyncStream.makeStream(of: Void.self)
        let (released, release) = AsyncStream.makeStream(of: Void.self)

        async let rebuild: Void = gate.rebuild(
            image, logger: logger,
            listContainers: {
                list.finish()
                return []
            }
        ) {
            for await _ in released {}
            await expectWaiter(gate)
            await log.add("rebuilt")
        }
        for await _ in listed {}
        await gate.whileStarting(other) { await log.add("other started") }
        release.finish()
        await gate.whileStarting(user) { await log.add("started") }
        await rebuild
        #expect(await log.events == ["other started", "rebuilt", "started"])
    }

    @Test("a start waiting for a rebuild holds no VM slot")
    func waitingStartHoldsNoSlot() async throws {
        let gate = VolumeImageGate()
        let admission = VMLifecycleAdmission(limit: 1)
        let log = EventLog()
        let user = try container("user", status: .stopped)
        let (rebuilding, begin) = AsyncStream.makeStream(of: Void.self)
        let (released, release) = AsyncStream.makeStream(of: Void.self)

        async let rebuild: Void = gate.rebuild(image, logger: logger, listContainers: { [] }) {
            begin.finish()
            for await _ in released {}
            await log.add("rebuilt")
        }
        for await _ in rebuilding {}
        async let start: Void = ClientContainerService.withStartSlot(user, gate: gate, admission: admission) {
            await log.add("started")
        }
        await expectWaiter(gate)
        try await admission.withSlot { await log.add("other") }
        release.finish()
        _ = try await (rebuild, start)
        #expect(await log.events == ["other", "rebuilt", "started"])
    }

    @Test("rebuilds of one volume run one at a time")
    func rebuildsAreSerialized() async {
        let gate = VolumeImageGate()
        let log = EventLog()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    await gate.rebuild(image, logger: logger, listContainers: { [] }) {
                        await log.add("begin")
                        try? await Task.sleep(for: .milliseconds(10))
                        await log.add("end")
                    }
                }
            }
        }
        #expect(await log.events == Array(repeating: ["begin", "end"], count: 4).flatMap { $0 })
    }

    @Test("a failed start releases the volume")
    func failedStartReleasesVolume() async throws {
        let gate = VolumeImageGate()
        let log = EventLog()
        let user = try container("user", status: .stopped)
        await #expect(throws: CancellationError.self) {
            try await gate.whileStarting(user) { throw CancellationError() }
        }
        await gate.rebuild(image, logger: logger, listContainers: { [user] }) { await log.add("rebuilt") }
        #expect(await log.events == ["rebuilt"])
    }

    @Test("a volume of a VM left up by a failed start is left alone until the container is launched")
    func leavesVolumeOfLeftBootedVM() async throws {
        let gate = VolumeImageGate()
        let log = EventLog()
        let user = try container("user", status: .stopped)
        await #expect(throws: CancellationError.self) {
            try await gate.whileStarting(user) {
                await gate.bootedWithoutProcess(hexId: DockerContainerID.hexId(for: user))
                throw CancellationError()
            }
        }
        await gate.rebuild(image, logger: logger, listContainers: { [user] }) { await log.add("too early") }
        // Another container created under the name since.
        let recreated = try container("user", status: .stopped, creation: "2")
        await gate.rebuild(image, logger: logger, listContainers: { [recreated] }) { await log.add("recreated") }
        // A second start that fails before it gets to the VM.
        await #expect(throws: CancellationError.self) {
            try await gate.whileStarting(user) { throw CancellationError() }
        }
        await gate.rebuild(image, logger: logger, listContainers: { [user] }) { await log.add("too early") }
        await gate.whileStarting(user) { await gate.launching(hexId: DockerContainerID.hexId(for: user)) }
        await gate.rebuild(image, logger: logger, listContainers: { [user] }) { await log.add("rebuilt") }
        #expect(await log.events == ["recreated", "rebuilt"])
    }

    /// Waits until a start or rebuild waits for the image.
    private func expectWaiter(_ gate: VolumeImageGate) async {
        #expect((try? await pollUntil(timeoutSeconds: 10) { await gate.waiting(for: image) == 1 }) == true)
    }

    private func rebuilds(_ containers: [ContainerSnapshot]) async -> Bool {
        let log = EventLog()
        await VolumeImageGate().rebuild(image, logger: logger, listContainers: { containers }) {
            await log.add("rebuilt")
        }
        return await !log.events.isEmpty
    }

    private func container(_ name: String, status: RuntimeStatus, image: String? = nil, creation: String = "1") throws -> ContainerSnapshot {
        var snapshot = try makeContainerSnapshot(nativeId: name, networks: [], labels: [AppleContainerTimestampResolver.legacyCreationTimestampLabel: creation], status: status)
        snapshot.configuration.mounts = [
            .volume(name: "data", format: "ext4", source: image ?? self.image, destination: "/data", options: [])
        ]
        return snapshot
    }
}

private actor EventLog {
    private(set) var events: [String] = []

    func add(_ event: String) { events.append(event) }
}
