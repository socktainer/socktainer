import ContainerAPIClient
import ContainerBuild
import ContainerPersistence
import ContainerResource
import ContainerizationOS
import Foundation
import Logging
import Testing
import Vapor
import VaporTesting

@testable import socktainer

/// `POST /build?platform=` used to be parsed with `try!`, so a value `Platform(from:)` rejects (an unknown OS such as
/// `amd64` or `bogus`, or a missing architecture such as `linux`) crashed the daemon. moby answers 400.
@Suite("BuildRoute.requestedPlatform")
struct BuildRequestedPlatformTests {

    @Test("An empty platform is the host's Linux platform")
    func emptyIsHost() throws {
        let platform = try BuildRoute.requestedPlatform("")
        #expect(platform.os == "linux")
        #expect(platform.architecture == Platform.current.architecture)
    }

    @Test("A valid platform is parsed")
    func validPlatform() throws {
        let platform = try BuildRoute.requestedPlatform("linux/amd64")
        #expect(platform.os == "linux")
        #expect(platform.architecture == "amd64")
    }

    @Test("A platform that does not parse is a 400", arguments: ["bogus", "amd64", "linux"])
    func malformedIsBadRequest(platform: String) {
        let error = #expect(throws: Abort.self) { try BuildRoute.requestedPlatform(platform) }
        #expect(error?.status == .badRequest)
    }
}

@Suite("BuildRoute — platform query on POST /build")
struct BuildRoutePlatformQueryTests {

    private func withRoute(test: @escaping (Application) async throws -> Void) async throws {
        try await withApp(configure: { app in
            app.middleware.use(ErrorMiddleware.default(environment: app.environment))
        }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            try app.register(
                collection: BuildRoute(
                    client: NoopContainerClient(),
                    builderClient: UnreachableBuilderClient(),
                    systemConfig: ContainerSystemConfig()
                ))
            try await test(app)
        }
    }

    @Test("A malformed platform is rejected with 400 instead of crashing the daemon")
    func malformedPlatformIs400() async throws {
        try await withRoute { app in
            try await app.testing().test(.POST, "/v1.51/build?platform=bogus") { res async in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("A valid platform still reaches the builder check")
    func validPlatformReachesBuilder() async throws {
        try await withRoute { app in
            try await app.testing().test(.POST, "/v1.51/build?platform=linux/amd64") { res async in
                #expect(res.status == .serviceUnavailable)
            }
        }
    }
}

/// The builder is never reachable, so a request that passes validation stops at the reachability check with a 503.
private struct UnreachableBuilderClient: ClientBuilderProtocol {
    struct Unreachable: Error {}

    func ensureReachable(timeout: Duration, retryInterval: Duration, logger: Logger) async throws {
        throw Unreachable()
    }
    func connect(timeout: Duration, retryInterval: Duration, logger: Logger) async throws -> Builder {
        fatalError("not exercised: the reachability check fails first")
    }
    func prune(_ request: BuilderPruneRequest, logger: Logger) async throws -> BuilderPruneResult {
        fatalError("not exercised by this test")
    }
    func diskUsage(logger: Logger) async throws -> [BuilderCacheRecord] {
        fatalError("not exercised by this test")
    }
}

/// The build route never reaches the container backend in these tests.
private struct NoopContainerClient: ClientContainerProtocol {
    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { [] }
    func getContainer(id: String) async throws -> ContainerSnapshot? { nil }
    func enforceContainerRunning(container: ContainerSnapshot) throws {}
    func start(id: String, detachKeys: String?) async throws {}
    func stop(id: String, signal: String?, timeout: Int?) async throws {}
    func restart(id: String, signal: String?, timeout: Int?) async throws {}
    func kill(id: String, signal: String?) async throws {}
    func delete(id: String) async throws {}
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait {
        RESTContainerWait(statusCode: 0)
    }
    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64) {
        ([], 0)
    }
}
