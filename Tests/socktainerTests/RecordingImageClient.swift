import ContainerAPIClient
import Foundation
import Logging

@testable import socktainer

/// Arguments of one `importImage` call.
struct ImportCall: Sendable {
    let repo: String?
    let tag: String?
    let message: String?
    let author: String?
    let createdBy: String?
    let config: SynthesizedImageConfig
    let tarExisted: Bool
}

/// Image client that records `importImage` calls; every other method is a no-op.
actor RecordingImageClient: ClientImageProtocol {
    /// nil makes `importImage` fail.
    private let digest: String?
    private(set) var lastCall: ImportCall?

    init(digest: String?) {
        self.digest = digest
    }

    func list(includeSystemImages: Bool) async throws -> [ClientImage] { [] }
    func delete(id: String) async throws -> ImageDeletionResult {
        ImageDeletionResult(untagged: id, digest: "sha256:abc", deletedDigest: nil)
    }
    func pull(image: String, tag: String?, platform: Platform, logger: Logger) async throws -> AsyncThrowingStream<PullProgress, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func push(reference: String, platform: Platform?, logger: Logger) async throws -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func prune(filters: [String: [String]], logger: Logger) async throws -> (results: [ImageDeletionResult], spaceReclaimed: Int64) {
        ([], 0)
    }
    func load(tarballPath: URL, platform: Platform, appleContainerAppSupportUrl: URL, logger: Logger) async throws -> [String] { [] }
    func save(references: [String], platform: Platform?, appleContainerAppSupportUrl: URL, logger: Logger) async throws -> URL {
        FileManager.default.temporaryDirectory
    }
    func importImage(
        tarPath: URL, repo: String?, tag: String?, message: String?, author: String?, createdBy: String?, config: SynthesizedImageConfig, trustedLayer: Bool,
        platform: Platform, appleContainerAppSupportUrl: URL, logger: Logger
    ) async throws -> (reference: String?, digest: String) {
        lastCall = ImportCall(
            repo: repo, tag: tag, message: message, author: author, createdBy: createdBy, config: config,
            tarExisted: FileManager.default.fileExists(atPath: tarPath.path))
        guard let digest else { throw ClientImageError.notFound(id: "import") }
        return (repo.map { "docker.io/\($0):\(tag ?? "latest")" }, digest)
    }
}
