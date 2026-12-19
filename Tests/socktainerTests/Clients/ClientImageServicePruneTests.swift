import ContainerAPIClient
import ContainerPersistence
import ContainerResource
import ContainerizationOCI
import Foundation
import Logging
import Testing

@testable import socktainer

@Suite("ClientImageService prune")
struct ClientImageServicePruneTests {
    private static let canonicalDigest = "sha256:" + String(repeating: "a", count: 64)
    private static let legacyDigest = "sha256:" + String(repeating: "b", count: 64)
    private static let replacementDigest = "sha256:" + String(repeating: "c", count: 64)
    private static let logger = Logger(label: "test.prune")
    private static let emptyIndex = Index(manifests: [])

    private static func stored(_ reference: String, digest: String) -> ClientImage {
        ClientImage(
            description: ImageDescription(
                reference: reference,
                descriptor: Descriptor(mediaType: MediaTypes.index, digest: digest, size: 0)
            )
        )
    }

    @Test("prune protects an in-use canonical entry when a legacy short key coexists")
    func protectsInUseCanonicalWhenLegacyCoexists() async throws {
        let canonical = Self.stored("docker.io/library/foo:latest", digest: Self.canonicalDigest)
        let legacy = Self.stored("foo:latest", digest: Self.legacyDigest)
        let store = FakePruneStore(images: [canonical, legacy])

        let (results, _) = try await ClientImageService.prune(
            images: [canonical, legacy],
            imagesInUse: [canonical.reference],
            filters: ["dangling": ["false"]],
            logger: Self.logger,
            imageStore: store,
            readIndex: { _ in Self.emptyIndex }
        )

        #expect(await store.deleteCalls == [legacy.reference])
        #expect(await store.aliveReferences == [canonical.reference])
        #expect(await store.normalizedReferenceCalls == 0)
        #expect(results.map(\.untagged) == [legacy.reference])
        #expect(results.map(\.deletedDigest) == [legacy.digest])
    }

    @Test("prune keeps shared layers when the canonical alias remains in use")
    func keepsSharedLayersWhenCanonicalInUse() async throws {
        let canonical = Self.stored("docker.io/library/foo:latest", digest: Self.canonicalDigest)
        let legacy = Self.stored("foo:latest", digest: Self.canonicalDigest)
        let store = FakePruneStore(images: [canonical, legacy])

        let (results, spaceReclaimed) = try await ClientImageService.prune(
            images: [canonical, legacy],
            imagesInUse: [canonical.reference],
            filters: ["dangling": ["false"]],
            logger: Self.logger,
            imageStore: store,
            readIndex: { _ in Self.emptyIndex }
        )

        #expect(await store.deleteCalls == [legacy.reference])
        #expect(await store.aliveReferences == [canonical.reference])
        #expect(results.map(\.deletedDigest) == [nil])
        #expect(spaceReclaimed == 0)
    }

    @Test("prune refuses to delete when the target digest changed before deletion")
    func refusesChangedTargetKey() async throws {
        let legacy = Self.stored("foo:latest", digest: Self.legacyDigest)
        let replaced = Self.stored("foo:latest", digest: Self.replacementDigest)
        let store = FakePruneStore(images: [legacy])

        let (results, spaceReclaimed) = try await ClientImageService.prune(
            images: [legacy],
            imagesInUse: [],
            filters: ["dangling": ["false"]],
            logger: Self.logger,
            imageStore: store,
            readIndex: { _ in
                await store.replaceAll(with: [replaced])
                return Self.emptyIndex
            }
        )

        #expect(await store.deleteCalls.isEmpty)
        #expect(await store.aliveReferences == [replaced.reference])
        #expect(results.isEmpty)
        #expect(spaceReclaimed == 0)
    }

    @Test("deleteExact does not report freed digest when post-delete verification fails")
    func doesNotOverReportFreedOnPostDeleteListFailure() async throws {
        let legacy = Self.stored("foo:latest", digest: Self.legacyDigest)
        let store = FakePruneStore(images: [legacy], failRefsAfterDelete: true)

        let result = try await ClientImageService.deleteExact(
            reference: legacy.reference,
            expectedDigest: legacy.digest,
            imageStore: store
        )

        #expect(await store.deleteCalls == [legacy.reference])
        #expect(result.untagged == legacy.reference)
        #expect(result.deletedDigest == nil)
    }
}

/// Shared with `ImageIDResolverTests`: an in-memory store whose lookups run the real `ImageIDResolver`.
actor FakePruneStore: ImageDeletionStore {
    private var images: [ClientImage]
    private var failRefsAfterDelete: Bool
    private(set) var deleteCalls: [String] = []
    private(set) var normalizedReferenceCalls = 0

    init(images: [ClientImage], failRefsAfterDelete: Bool = false) {
        self.images = images
        self.failRefsAfterDelete = failRefsAfterDelete
    }

    var aliveReferences: Set<String> { Set(images.map(\.reference)) }

    func replaceAll(with updated: [ClientImage]) { images = updated }

    func normalizedReference(for id: String, config: ContainerSystemConfig) async throws -> (reference: String, digest: String, byID: Bool) {
        normalizedReferenceCalls += 1
        let snapshot = images
        let resolved = try await ImageIDResolver.resolve(id, containerSystemConfig: config) { snapshot }
        return (resolved.image.reference, resolved.image.digest, resolved.byID)
    }

    func refsForDigest(_ digest: String) async throws -> [String] {
        if failRefsAfterDelete, !deleteCalls.isEmpty {
            throw NSError(domain: "ListFailed", code: 1)
        }
        return images.filter { $0.digest == digest }.map(\.reference)
    }

    func delete(reference: String) async throws {
        deleteCalls.append(reference)
        images.removeAll { $0.reference == reference }
    }

    func cleanUpOrphanedBlobs() async throws -> UInt64 { 0 }
}
