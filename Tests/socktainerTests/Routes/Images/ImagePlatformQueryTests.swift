import ContainerAPIClient
import ContainerPersistence
import Foundation
import Logging
import Testing
import Vapor
import VaporTesting

@testable import socktainer

@Suite("Image routes — platform query")
struct ImagePlatformQueryTests {

    private func withImageRoutes(_ test: @escaping (Application, PlatformRecordingImageClient) async throws -> Void) async throws {
        let client = PlatformRecordingImageClient()
        try await withApp(configure: { app in
            app.middleware.use(DockerErrorMiddleware(), at: .beginning)
        }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[AppleContainerAppSupportUrlKey.self] = FileManager.default.temporaryDirectory
            try app.register(collection: ImageCreateRoute(client: client))
            try app.register(collection: ImagesGetRoute(client: client))
            try app.register(collection: ImageInspectRoute(systemConfig: ContainerSystemConfig()))
            try app.register(collection: ImageHistoryRoute(systemConfig: ContainerSystemConfig()))
            try await test(app, client)
        }
    }

    @Test(
        "A malformed platform is a 400, not a 500",
        arguments: [
            (HTTPMethod.POST, "/v1.51/images/create?fromImage=alpine&platform=bogus"),
            (.POST, "/v1.51/images/create?fromSrc=-&platform=bogus"),
            (.GET, "/v1.51/images/get?names=alpine&platform=bogus"),
            (.GET, "/v1.51/images/alpine/get?platform=bogus"),
            (.GET, "/v1.51/images/alpine/json?platform=bogus"),
            (.GET, "/v1.51/images/alpine/history?platform=bogus"),
        ])
    func malformedPlatformIs400(method: HTTPMethod, path: String) async throws {
        try await withImageRoutes { app, _ in
            try await app.testing().test(method, path) { res async in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains("invalid platform"))
            }
        }
    }

    @Test(
        "Pull and import accept a lone architecture",
        arguments: ["fromImage=alpine", "fromSrc=-"])
    func loneArchitecture(source: String) async throws {
        try await withImageRoutes { app, client in
            try await app.testing().test(.POST, "/v1.51/images/create?\(source)&platform=amd64") { res async in
                #expect(res.status == .ok)
            }
            #expect(await client.platforms == [Platform(arch: "amd64", os: "linux")])
        }
    }

    @Test("An empty platform on save means no platform")
    func emptyPlatformOnSave() async throws {
        try await withImageRoutes { app, client in
            try await app.testing().test(.GET, "/v1.51/images/alpine/get?platform=") { _ async in }
            #expect(await client.platforms == [nil])
        }
    }
}

/// Records the platform each call receives.
private actor PlatformRecordingImageClient: ClientImageProtocol {
    struct SaveStopped: Error {}

    private(set) var platforms: [Platform?] = []

    func list(includeSystemImages: Bool) async throws -> [ClientImage] { [] }
    func delete(id: String) async throws -> ImageDeletionResult {
        ImageDeletionResult(untagged: id, digest: "sha256:abc", deletedDigest: nil)
    }
    func pull(image: String, tag: String?, platform: Platform, logger: Logger) async throws -> AsyncThrowingStream<PullProgress, Error> {
        platforms.append(platform)
        return AsyncThrowingStream { $0.finish() }
    }
    func push(reference: String, platform: Platform?, logger: Logger) async throws -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func prune(filters: [String: [String]], logger: Logger) async throws -> (results: [ImageDeletionResult], spaceReclaimed: Int64) {
        ([], 0)
    }
    func load(tarballPath: URL, platform: Platform, appleContainerAppSupportUrl: URL, logger: Logger) async throws -> [String] { [] }
    func save(references: [String], platform: Platform?, appleContainerAppSupportUrl: URL, logger: Logger) async throws -> URL {
        platforms.append(platform)
        throw SaveStopped()
    }
    func importImage(
        tarPath: URL, repo: String?, tag: String?, message: String?, author: String?, createdBy: String?,
        config: SynthesizedImageConfig, trustedLayer: Bool, platform: Platform, appleContainerAppSupportUrl: URL, logger: Logger
    ) async throws -> (reference: String?, digest: String) {
        platforms.append(platform)
        return (repo, "sha256:" + String(repeating: "b", count: 64))
    }
}
