import ContainerAPIClient
import ContainerPersistence
import ContainerResource
import ContainerizationError
import Testing
import Vapor
import VaporTesting

@testable import socktainer

/// Refusals answer the status Docker uses, not a 500 (issue #627): clients treat a 500 as a
/// broken daemon and a 4xx as something to act on.
struct RefusalStatusCodeTests {
    private func withRoutes(
        snapshot: ContainerSnapshot?, _ test: @escaping (Application) async throws -> Void
    ) async throws {
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            let client = StaticSnapshotClientMock(snapshot: snapshot)
            try app.register(collection: ContainerPauseRoute(client: client))
            try app.register(collection: ContainerUnpauseRoute(client: client))
            try app.register(collection: ContainerChangesRoute(client: client))
            try app.register(collection: ContainerKillRoute(client: client))
            try await test(app)
        }
    }

    // MARK: - Unsupported operations still tell an unknown container apart

    @Test(arguments: [(HTTPMethod.POST, "pause"), (.POST, "unpause"), (.GET, "changes")])
    func unsupportedOperationOnUnknownContainerIsNotFound(method: HTTPMethod, operation: String) async throws {
        try await withRoutes(snapshot: nil) { app in
            try await app.testing().test(method, "/v1.51/containers/ghost/\(operation)") { res async in
                #expect(res.status == .notFound)
                #expect(res.body.string.contains("No such container: ghost"))
            }
        }
    }

    @Test(arguments: [(HTTPMethod.POST, "pause"), (.POST, "unpause"), (.GET, "changes")])
    func unsupportedOperationOnKnownContainerSaysSo(method: HTTPMethod, operation: String) async throws {
        let snapshot = try makeContainerSnapshot(nativeId: "web", networks: [], labels: [:], status: .running)
        try await withRoutes(snapshot: snapshot) { app in
            try await app.testing().test(method, "/v1.51/containers/web/\(operation)") { res async in
                #expect(res.status == .internalServerError)
                #expect(res.body.string.contains("message"))
            }
        }
    }

    // MARK: - Kill: an invalid signal

    @Test func killWithAnInvalidSignalIsABadRequest() async throws {
        let snapshot = try makeContainerSnapshot(nativeId: "web", networks: [], labels: [:], status: .running)
        try await withRoutes(snapshot: snapshot) { app in
            try await app.testing().test(.POST, "/v1.51/containers/web/kill?signal=TCKBOGUS") { res async in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains("invalid signal: TCKBOGUS"))
            }
            try await app.testing().test(.POST, "/v1.51/containers/web/kill?signal=SIGTERM") { res async in
                #expect(res.status == .noContent)
            }
        }
    }

    @Test(arguments: ["KILL", "SIGKILL", "sigterm", "9", "64", "WINCH", "SIGPIPE", "RTMIN", "SIGRTMIN+3", "RTMAX-1"])
    func validSignals(signal: String) {
        #expect(isValidSignal(signal))
    }

    @Test(arguments: ["TCKBOGUS", "", "0", "65", "-9", "SIG", "RTMIN+", "KILL9"])
    func invalidSignals(signal: String) {
        #expect(!isValidSignal(signal))
    }

    // MARK: - Network delete

    @Test func deletingAnUnknownNetworkIsNotFound() {
        let abort = NetworkDeleteRoute.abort(for: ContainerizationError(.notFound, message: "no network for id ghost"), network: "ghost")
        #expect(abort.status == .notFound)
        #expect(abort.reason == "network ghost not found")
    }

    @Test func deletingANetworkContainersReferToIsForbidden() {
        let error = ContainerizationError(.invalidState, message: "cannot delete subnet busy with referring containers: web")
        let abort = NetworkDeleteRoute.abort(for: error, network: "busy")
        #expect(abort.status == .forbidden)
        #expect(abort.reason.contains("has active endpoints"))
    }

    @Test func otherDeletionFailuresStayServerErrors() {
        #expect(NetworkDeleteRoute.abort(for: ContainerizationError(.internalError, message: "boom"), network: "n").status == .internalServerError)
        // Another invalid state is not an "in use" refusal.
        #expect(NetworkDeleteRoute.abort(for: ContainerizationError(.invalidState, message: "busy elsewhere"), network: "n").status == .internalServerError)
    }

    // MARK: - Tag

    @Test func taggingWithAnInvalidRepositoryNameIsABadRequest() {
        #expect(throws: Abort.self) {
            try ImageTagRoute.targetReference(repo: "INVALID..NAME", tag: "v1", systemConfig: ContainerSystemConfig())
        }
        do {
            _ = try ImageTagRoute.targetReference(repo: "INVALID..NAME", tag: "v1", systemConfig: ContainerSystemConfig())
        } catch let abort as Abort {
            #expect(abort.status == .badRequest)
            #expect(abort.reason == "invalid reference format: INVALID..NAME:v1")
        } catch {
            Issue.record("expected an Abort, got \(error)")
        }
    }

    @Test func taggingWithAValidNameGivesTheStoreReference() throws {
        #expect(try ImageTagRoute.targetReference(repo: "myrepo", tag: "v1", systemConfig: ContainerSystemConfig()).hasSuffix("myrepo:v1"))
        #expect(try ImageTagRoute.targetReference(repo: "myrepo", tag: nil, systemConfig: ContainerSystemConfig()).contains("myrepo"))
    }

    // MARK: - Upload into a read-only root filesystem

    @Test func uploadTargetOnAReadOnlyRootfs() throws {
        var snapshot = try makeContainerSnapshot(nativeId: "web", networks: [], labels: [:])
        #expect(!ContainerArchiveRoute.isOnReadOnlyRootfs("/tmp", in: snapshot), "a writable root filesystem takes uploads")

        snapshot.configuration.readOnly = true
        snapshot.configuration.mounts = [Filesystem.virtiofs(source: "/host/data", destination: "/data", options: [])]
        #expect(ContainerArchiveRoute.isOnReadOnlyRootfs("/tmp", in: snapshot))
        #expect(ContainerArchiveRoute.isOnReadOnlyRootfs("/database", in: snapshot), "a sibling of the mount is still the rootfs")
        #expect(!ContainerArchiveRoute.isOnReadOnlyRootfs("/data", in: snapshot), "a mount stays writable")
        #expect(!ContainerArchiveRoute.isOnReadOnlyRootfs("/data/sub/dir", in: snapshot))
    }
}
