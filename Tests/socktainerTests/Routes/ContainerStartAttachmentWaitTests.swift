import ContainerResource
import Logging
import Testing

@testable import socktainer

@Suite("ContainerStartRoute — waiting for network addresses after start")
struct ContainerStartAttachmentWaitTests {
    private static func snapshot(_ status: RuntimeStatus, configured: Bool = true, live: Bool = false) throws -> ContainerSnapshot {
        var snapshot = try makeContainerSnapshot(nativeId: "c", ip: "192.168.64.9", network: "default", labels: [:], status: status)
        snapshot.configuration.networks =
            configured ? [AttachmentConfiguration(network: "default", options: AttachmentOptions(hostname: "c"))] : []
        if !live { snapshot.networks = [] }
        return snapshot
    }

    /// The snapshot after start, and how many lookups it took.
    private func setUp(_ lookups: [Result<ContainerSnapshot?, any Error>]) async throws -> (snapshot: ContainerSnapshot?, lookups: Int) {
        let client = LookupSequenceClient(lookups)
        let hexId = DockerContainerID.hexId(for: try Self.snapshot(.running))
        let snapshot = await ContainerStartRoute.performPostStartSetup(
            nativeId: "c", hexId: hexId, client: client, dnsServer: nil, healthManager: nil, logger: Logger(label: "test"))
        return (snapshot, await client.lookups)
    }

    @Test("a container that exited or has no networks is looked up once")
    func doesNotWait() async throws {
        #expect(try await setUp([.success(try Self.snapshot(.stopped))]).lookups == 1)
        #expect(try await setUp([.success(try Self.snapshot(.running, configured: false))]).lookups == 1)
        #expect(try await setUp([.success(try Self.snapshot(.running, live: true))]).lookups == 1)
    }

    @Test("the wait ends when the container exits, or is removed as `docker run --rm alpine true` is")
    func stopsWaiting() async throws {
        let starting = try Self.snapshot(.running)
        let exited = try await setUp([.success(starting), .success(try Self.snapshot(.stopped))])
        #expect(exited.lookups == 2)
        let removed = try await setUp([.success(starting), .success(nil)])
        #expect(removed.lookups == 2)
        #expect(removed.snapshot?.id == "c")
    }

    @Test("a running container is waited for, past a failed lookup")
    func waitsForAddress() async throws {
        let result = try await setUp([
            .success(try Self.snapshot(.running)), .failure(LookupError()), .success(try Self.snapshot(.running, live: true)),
        ])
        #expect(result.lookups == 3)
        #expect(result.snapshot?.networks.isEmpty == false)
    }
}

private struct LookupError: Error {}

/// Answers `getContainer` with each result in turn, then with the last one.
private actor LookupSequenceClient: ClientContainerProtocol {
    private let results: [Result<ContainerSnapshot?, any Error>]
    private(set) var lookups = 0

    init(_ results: [Result<ContainerSnapshot?, any Error>]) { self.results = results }

    func getContainer(id: String) async throws -> ContainerSnapshot? {
        lookups += 1
        return try results[min(lookups, results.count) - 1].get()
    }
    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { [] }
    nonisolated func enforceContainerRunning(container: ContainerSnapshot) throws {}
    func start(id: String, detachKeys: String?) async throws {}
    func stop(id: String, signal: String?, timeout: Int?) async throws {}
    func restart(id: String, signal: String?, timeout: Int?) async throws {}
    func kill(id: String, signal: String?) async throws {}
    func delete(id: String) async throws {}
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait { RESTContainerWait(statusCode: 0) }
    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64) { ([], 0) }
}
