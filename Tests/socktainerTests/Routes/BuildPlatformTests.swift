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

/// moby accepts a lone OS or architecture (`linux`, `amd64`) because containerd's `platforms.Parse` fills in the other
/// half, and answers 400 only for what containerd cannot parse.
@Suite("requestedPlatformOrHost")
struct RequestedPlatformOrHostTests {

    @Test("An empty platform is the host's Linux platform")
    func emptyIsHost() throws {
        let platform = try requestedPlatformOrHost("")
        #expect(platform.os == "linux")
        #expect(platform.architecture == Platform.current.architecture)
        // `docker import` records the variant, where `==` takes a missing arm64 one as `v8`.
        #expect(platform.variant == Platform.current.variant)
    }

    @Test("A valid platform is parsed")
    func validPlatform() throws {
        let platform = try requestedPlatformOrHost("linux/amd64")
        #expect(platform.os == "linux")
        #expect(platform.architecture == "amd64")
    }

    @Test("Case is ignored, as in containerd", arguments: ["Linux/amd64", "linux/AMD64"])
    func caseIsIgnored(value: String) throws {
        #expect(try requestedPlatformOrHost(value) == Platform(arch: "amd64", os: "linux"))
    }

    @Test(
        "A lone architecture is Linux on that architecture, as containerd parses it",
        arguments: [("amd64", "amd64"), ("x86_64", "amd64"), ("AMD64", "amd64"), ("aarch64", "arm64"), ("arm64", "arm64")])
    func loneArchitecture(value: String, architecture: String) throws {
        let platform = try requestedPlatformOrHost(value)
        #expect(platform.os == "linux")
        #expect(platform.architecture == architecture)
    }

    @Test(
        "Lone 32-bit ARM aliases get containerd's variants",
        arguments: [("armel", "v6"), ("armhf", "v7"), ("arm", "v7")])
    func loneArmVariant(value: String, variant: String) throws {
        let platform = try requestedPlatformOrHost(value)
        #expect(platform.os == "linux")
        #expect(platform.architecture == "arm")
        #expect(platform.variant == variant)
    }

    @Test("A lone OS is that OS on the host architecture, as containerd parses it")
    func loneOperatingSystem() throws {
        let platform = try requestedPlatformOrHost("linux")
        #expect(platform.os == "linux")
        #expect(platform.architecture == Platform.current.architecture)
    }

    @Test("A platform that does not parse is a 400", arguments: ["bogus", "bogus/amd64", "linux/"])
    func malformedIsBadRequest(platform: String) {
        let error = #expect(throws: Abort.self) { try requestedPlatformOrHost(platform) }
        #expect(error?.status == .badRequest)
    }
}

/// `POST /build?platform=` used to be parsed with `try!`, so a value `Platform(from:)` rejects crashed the daemon.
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
