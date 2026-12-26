import ContainerAPIClient
import ContainerResource
import ContainerizationError
import ContainerizationOCI
import Foundation
import Logging
import Testing

@testable import socktainer

private struct ListingImageClient: ClientImageProtocol {
    var images: [ClientImage] = []
    var listError: ContainerizationError?

    func list(includeSystemImages: Bool) async throws -> [ClientImage] {
        if let listError { throw listError }
        // The caller's image may be a system image, so the check must include them.
        return includeSystemImages ? images : []
    }
    func delete(id: String) async throws -> ImageDeletionResult { fatalError("not exercised by this test") }
    func pull(image: String, tag: String?, platform: Platform, logger: Logger) async throws -> AsyncThrowingStream<PullProgress, Error> {
        fatalError("not exercised by this test")
    }
    func push(reference: String, platform: Platform?, logger: Logger) async throws -> AsyncThrowingStream<String, Error> {
        fatalError("not exercised by this test")
    }
    func prune(filters: [String: [String]], logger: Logger) async throws -> (results: [ImageDeletionResult], spaceReclaimed: Int64) {
        fatalError("not exercised by this test")
    }
    func load(tarballPath: URL, platform: Platform, appleContainerAppSupportUrl: URL, logger: Logger) async throws -> [String] {
        fatalError("not exercised by this test")
    }
    func save(references: [String], platform: Platform?, appleContainerAppSupportUrl: URL, logger: Logger) async throws -> URL {
        fatalError("not exercised by this test")
    }
    func importImage(
        tarPath: URL, repo: String?, tag: String?, message: String?, author: String?, createdBy: String?,
        config: SynthesizedImageConfig, trustedLayer: Bool, platform: Platform, appleContainerAppSupportUrl: URL, logger: Logger
    ) async throws -> (reference: String?, digest: String) { fatalError("not exercised by this test") }
}

@Suite("Reading the index of a listed image")
struct ClientImageIndexUnlessDeletedTests {
    private let missing = ContainerizationError(.notFound, message: "content with digest")
    private let logger = Logger(label: "test")

    private func image(_ reference: String = "docker.io/library/app:latest", digit: String = "a") -> ClientImage {
        ClientImage(
            description: ImageDescription(
                reference: reference,
                descriptor: Descriptor(
                    mediaType: MediaTypes.index,
                    digest: "sha256:" + String(repeating: digit, count: 64),
                    size: 0
                )
            ))
    }

    @Test("A readable index is returned")
    func readable() async throws {
        let index = try await ListingImageClient().indexUnlessDeleted(image(), logger: logger) { _ in Index(manifests: []) }
        #expect(index != nil)
    }

    @Test("An image deleted since the listing gives nil")
    func deleted() async throws {
        let client = ListingImageClient(images: [image("docker.io/library/other:latest")])
        #expect(try await client.indexUnlessDeleted(image(), logger: logger) { _ in throw missing } == nil)
    }

    @Test("An image whose tag moved since the listing gives nil")
    func tagMoved() async throws {
        let client = ListingImageClient(images: [image(digit: "b")])
        #expect(try await client.indexUnlessDeleted(image(), logger: logger) { _ in throw missing } == nil)
    }

    @Test("An image that is still listed but has no index gets an empty one")
    func stillListed() async throws {
        let index = try await ListingImageClient(images: [image()]).indexUnlessDeleted(image(), logger: logger) { _ in throw missing }
        #expect(index?.manifests.isEmpty == true)
    }

    @Test("Other read errors are not hidden")
    func otherError() async throws {
        let failure = ContainerizationError(.internalError, message: "store unreadable")
        let error = await #expect(throws: ContainerizationError.self) {
            _ = try await ListingImageClient().indexUnlessDeleted(image(), logger: logger) { _ in throw failure }
        }
        #expect(error?.code == .internalError)
    }

    @Test("A failed second listing is an error")
    func listingFails() async throws {
        let failure = ContainerizationError(.interrupted, message: "store unreadable")
        let error = await #expect(throws: ContainerizationError.self) {
            _ = try await ListingImageClient(listError: failure).indexUnlessDeleted(image(), logger: logger) { _ in throw missing }
        }
        #expect(error?.code == .interrupted)
    }
}
