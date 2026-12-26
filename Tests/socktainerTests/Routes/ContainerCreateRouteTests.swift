import ContainerAPIClient
import ContainerPersistence
import ContainerResource
import ContainerizationError
import Foundation
import Logging
import Testing
import Vapor
import VaporTesting

@testable import socktainer

/// Asserts a create request got past input validation to the pre-flight image stage.
///
/// The create handler checks image existence right after validation. The test
/// environment has no Apple Container apiserver, so that check always fails — as
/// `.notFound` (→ 404 "No such image") when the image is simply absent, or as
/// `.internalServerError` when the missing apiserver surfaces as an XPC
/// `ContainerizationError(.interrupted, …)` (which the route now preserves instead
/// of mislabeling as "No such image"). Either outcome proves the input passed
/// validation; a validation failure would be `.badRequest` or `.payloadTooLarge`.
private func expectReachedImageStage(
    _ res: TestingHTTPResponse,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    #expect(
        res.status == .notFound || res.status == .internalServerError,
        "expected to reach the pre-flight image stage (404 or 500), got \(res.status)",
        sourceLocation: sourceLocation
    )
}

/// Regression tests for the >16 KB request-body fix on `POST /containers/create`.
///
/// `Request.body.collect()` defaults to Vapor's `1 << 14` (16 KB) cap, and
/// `defaultMaxBodySize` is consulted *only* by Vapor's registered-route body
/// collection — which socktainer's `RegexRouter` bypasses (every route is served
/// from `RegexRoutingMiddleware`, not Vapor's route responder). So a
/// container-create payload over 16 KB (e.g. the env + config of Supabase's
/// edge-runtime / storage services) used to fail with `413 Payload Too Large`
/// before the handler ever ran. The fix makes the hand-collected body honor the
/// configured `defaultMaxBodySize`, so the cap is a deliberate policy knob, not a
/// silent 16 KB default.
///
/// These run against a LIVE server (`.running`) on an ephemeral port: the
/// in-memory tester delivers an already-`collected` body, for which
/// `collect(max:)` ignores the limit, so only a real streamed body exercises the
/// cap this fix is about.
@Suite("ContainerCreateRoute — request body size")
struct ContainerCreateRouteTests {

    @Test("a >16 KB create body is collected, not rejected with 413")
    func largeBodyIsAccepted() async throws {
        // Valid create JSON, padded well past 16 KB via a large label value.
        let padding = String(repeating: "A", count: 20_000)
        let payload = #"{"Image":"socktainer-nonexistent-test-image:missing","Labels":{"pad":"\#(padding)"}}"#
        #expect(payload.utf8.count > 16_384)

        try await withCreateRouteApp(maxBodySize: "64mb") { app in
            try await app.testing(method: .running(hostname: "127.0.0.1", port: 0)).test(
                .POST, "/v1.51/containers/create?name=body-size-probe",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(string: payload)
            ) { res async in
                // The body streamed in and was collected past 16 KB; the request
                // then fails only at the pre-flight image stage. With the bug the
                // body cap (16 KB) would raise 413 before the handler ran.
                expectReachedImageStage(res)
            }
        }
    }

    @Test("the configured body cap is still enforced (a body over the limit is 413)")
    func bodyOverCapIsRejected() async throws {
        // Cap below the body size — the body must be rejected at collection,
        // before the handler runs. Proves the fix bounds the buffer (DoS-safe),
        // it does not make collection unbounded. A 413 here can only come from
        // honoring the 1 KB cap.
        let payload = String(repeating: "A", count: 4_096)
        try await withCreateRouteApp(maxBodySize: "1kb") { app in
            try await app.testing(method: .running(hostname: "127.0.0.1", port: 0)).test(
                .POST, "/v1.51/containers/create?name=over-cap",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(string: payload)
            ) { res async in
                #expect(res.status == .payloadTooLarge)
            }
        }
    }

    @Test("an empty POST body returns 400, not a crash")
    func emptyBodyIsBadRequest() async throws {
        try await withCreateRouteApp(maxBodySize: "64mb") { app in
            try await app.testing().test(.POST, "/v1.51/containers/create?name=empty") { res async in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("a malformed JSON body returns 400, not 500")
    func malformedBodyIsBadRequest() async throws {
        try await withCreateRouteApp(maxBodySize: "64mb") { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/create?name=bad",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(string: "{ this is not valid json")
            ) { res async in
                #expect(res.status == .badRequest)
            }
        }
    }
}

// MARK: - Env-var rewrite helpers

@Suite("ContainerCreateRoute — 127.0.0.1 gateway rewrite")
struct LoopbackGatewayRewriteTests {

    @Test("URL @-form connection string is rewritten")
    func atFormIsRewritten() {
        let env = ["DB=postgresql://user:pass@127.0.0.1:5432/postgres"]
        let result = ContainerCreateRoute.rewriteLoopbackToGateway(env, gatewayIP: "192.168.67.1")
        #expect(result == ["DB=postgresql://user:pass@192.168.67.1:5432/postgres"])
    }

    @Test("URL ://-form without credentials is rewritten")
    func schemeFormIsRewritten() {
        let env = ["REDIS_URL=redis://127.0.0.1:6379"]
        let result = ContainerCreateRoute.rewriteLoopbackToGateway(env, gatewayIP: "10.0.0.1")
        #expect(result == ["REDIS_URL=redis://10.0.0.1:6379"])
    }

    @Test("Bind-address var is left unchanged")
    func bindAddressUnchanged() {
        let env = ["LISTEN=127.0.0.1:8080"]
        let result = ContainerCreateRoute.rewriteLoopbackToGateway(env, gatewayIP: "192.168.67.1")
        #expect(result == env)
    }

    @Test("Multiple env vars — only URL-form rewritten")
    func multipleVarsMixed() {
        let env = [
            "DB=postgresql://user@127.0.0.1:5432/db",
            "BIND=127.0.0.1:80",
            "CACHE=redis://127.0.0.1:6379",
        ]
        let result = ContainerCreateRoute.rewriteLoopbackToGateway(env, gatewayIP: "10.1.2.3")
        #expect(result[0] == "DB=postgresql://user@10.1.2.3:5432/db")
        #expect(result[1] == "BIND=127.0.0.1:80")  // unchanged
        #expect(result[2] == "CACHE=redis://10.1.2.3:6379")
    }

    @Test("Rewrite is off by default so explicit public URLs are preserved (#416)")
    func rewriteIsOptIn() {
        #expect(!ContainerCreateRoute.shouldRewriteLoopback(labels: nil))
        #expect(!ContainerCreateRoute.shouldRewriteLoopback(labels: ["app": "web"]))
        #expect(!ContainerCreateRoute.shouldRewriteLoopback(labels: ["socktainer.rewrite-loopback": "false"]))
        #expect(ContainerCreateRoute.shouldRewriteLoopback(labels: ["socktainer.rewrite-loopback": "true"]))
    }
}

@Suite("ContainerCreateRoute — peer hostname rewrite")
struct PeerHostnameRewriteTests {

    @Test("Rewrite is off by default so URLs naming another container's alias are preserved (#479)")
    func rewriteIsOptIn() {
        #expect(!ContainerCreateRoute.shouldRewritePeerHostnames(labels: nil))
        #expect(!ContainerCreateRoute.shouldRewritePeerHostnames(labels: ["app": "web"]))
        #expect(!ContainerCreateRoute.shouldRewritePeerHostnames(labels: ["socktainer.rewrite-peer-hostnames": "false"]))
        #expect(!ContainerCreateRoute.shouldRewritePeerHostnames(labels: ["socktainer.rewrite-loopback": "true"]))
        #expect(ContainerCreateRoute.shouldRewritePeerHostnames(labels: ["socktainer.rewrite-peer-hostnames": "true"]))
    }

    @Test("A matching URL is preserved without the label and rewritten with it (#479)")
    func labelGatesRewrite() {
        let env = ["DATABASE_URL=postgresql://user@db:5432/x", "PUBLIC_URL=https://supabase_db_supabase:8443"]
        #expect(ContainerCreateRoute.peerRewrittenEnv(env, labels: nil, peers: peers) == env)
        #expect(ContainerCreateRoute.peerRewrittenEnv(env, labels: ["app": "web"], peers: peers) == env)
        #expect(
            ContainerCreateRoute.peerRewrittenEnv(
                env, labels: ["socktainer.rewrite-peer-hostnames": "true"], peers: peers)
                == ["DATABASE_URL=postgresql://user@192.168.67.3:5432/x", "PUBLIC_URL=https://192.168.67.3:8443"])
    }

    private let peers = ["supabase_db_supabase": "192.168.67.3", "db": "192.168.67.3"]

    @Test("@hostname:port form is rewritten")
    func atFormIsRewritten() {
        let env = ["URL=postgresql://user@supabase_db_supabase:5432/postgres"]
        let result = ContainerCreateRoute.rewritePeerHostnames(env, peers: peers)
        #expect(result == ["URL=postgresql://user@192.168.67.3:5432/postgres"])
    }

    @Test("host=hostname key-value form is rewritten")
    func hostKeyValueIsRewritten() {
        let env = ["GOTRUE_DB_DSN=host=supabase_db_supabase user=admin dbname=postgres"]
        let result = ContainerCreateRoute.rewritePeerHostnames(env, peers: peers)
        #expect(result == ["GOTRUE_DB_DSN=host=192.168.67.3 user=admin dbname=postgres"])
    }

    @Test("Unknown hostname is left unchanged")
    func unknownHostnameUnchanged() {
        let env = ["URL=postgresql://user@other_service:5432/db"]
        let result = ContainerCreateRoute.rewritePeerHostnames(env, peers: peers)
        #expect(result == env)
    }

    @Test("Short alias is also rewritten")
    func shortAliasRewritten() {
        let env = ["DB_HOST=host=db port=5432"]
        let result = ContainerCreateRoute.rewritePeerHostnames(env, peers: peers)
        #expect(result == ["DB_HOST=host=192.168.67.3 port=5432"])
    }

    @Test("Empty peers list leaves env unchanged")
    func emptyPeersNoChange() {
        let env = ["URL=postgresql://user@supabase_db_supabase:5432/db"]
        let result = ContainerCreateRoute.rewritePeerHostnames(env, peers: [:])
        #expect(result == env)
    }
}

// MARK: - Helpers

private func withCreateRouteApp(
    maxBodySize: ByteCount,
    test: @escaping (Application) async throws -> Void
) async throws {
    try await withApp(configure: { app in
        // Map a thrown Abort (404 / 413) to its HTTP status so the tests can
        // observe it; without it an uncaught error has no defined HTTP mapping.
        app.middleware.use(ErrorMiddleware.default(environment: app.environment))
        // The body-size policy knob the hand-collected route now honors.
        app.routes.defaultMaxBodySize = maxBodySize
    }) { app in
        let regexRouter = app.regexRouter(with: app.logger)
        app.setRegexRouter(regexRouter)
        regexRouter.installMiddleware(on: app)
        try app.register(collection: ContainerCreateRoute(client: NoopContainerClient(), systemConfig: ContainerSystemConfig()))
        try await test(app)
    }
}

/// Minimal client — the create route returns 404 at the image-existence check
/// before it ever reaches the container backend, so every method is a no-op stub.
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

@Suite("DockerSignal.isValid")
struct DockerSignalTests {

    @Test("Accepts signal names — SIG-prefixed, bare, and case-insensitive")
    func acceptsNames() {
        for signal in ["SIGTERM", "TERM", "sigterm", "SIGKILL", "KILL", "SIGSEGV", "SEGV", "SIGWINCH", "SIGPWR", "STKFLT"] {
            #expect(DockerSignal.isValid(signal), "\(signal) should be valid")
        }
    }

    @Test("Accepts real-time signals and non-zero integers")
    func acceptsRealtimeAndNumbers() {
        #expect(DockerSignal.isValid("SIGRTMIN+3"))
        #expect(DockerSignal.isValid("RTMAX-1"))
        #expect(DockerSignal.isValid("9"))
        #expect(DockerSignal.isValid("-1"))
    }

    @Test("Rejects unknown names, signal 0, and malformed input")
    func rejectsInvalid() {
        for signal in ["", "0", "FOO", "SIG", "SIGFOO", "9x", "; rm", "SIGTERM ", "RTMIN+99"] {
            #expect(!DockerSignal.isValid(signal), "\(signal) should be invalid")
        }
    }
}

@Suite("ContainerCreateRoute — StopSignal validation")
struct StopSignalValidationTests {

    @Test("An invalid StopSignal is rejected with 400 before any image work")
    func invalidStopSignalReturns400() async throws {
        try await withCreateRouteApp(maxBodySize: "64mb") { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/create?name=bad-signal",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(string: #"{"Image":"whatever:latest","StopSignal":"BOGUS"}"#)
            ) { res async in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("A valid StopSignal passes validation, failing later only at the image check")
    func validStopSignalPassesValidation() async throws {
        try await withCreateRouteApp(maxBodySize: "64mb") { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/create?name=good-signal",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(string: #"{"Image":"socktainer-nonexistent-test-image:missing","StopSignal":"SIGWINCH"}"#)
            ) { res async in
                expectReachedImageStage(res)
            }
        }
    }
}

@Suite("ContainerCreateRoute — platform query")
struct ContainerCreatePlatformQueryTests {

    @Test("A malformed platform is a 400, not a 500")
    func malformedPlatformReturns400() async throws {
        try await withCreateRouteApp(maxBodySize: "64mb") { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/create?platform=bogus",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(string: #"{"Image":"whatever:latest"}"#)
            ) { res async in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains("invalid platform"))
            }
        }
    }

    @Test("A lone architecture is accepted, failing later only at the image check")
    func loneArchitectureIsAccepted() async throws {
        try await withCreateRouteApp(maxBodySize: "64mb") { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/create?platform=amd64",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(string: #"{"Image":"socktainer-nonexistent-test-image:missing"}"#)
            ) { res async in
                expectReachedImageStage(res)
                #expect(!res.body.string.contains("unknown OS"))
            }
        }
    }
}

@Suite("ContainerCreateRoute.shmSizeBytes")
struct ShmSizeBytesTests {

    @Test("A positive byte count is used verbatim")
    func positiveVerbatim() {
        #expect(ContainerCreateRoute.shmSizeBytes(67_108_864) == 67_108_864)
        #expect(ContainerCreateRoute.shmSizeBytes(1) == 1)
    }

    @Test("nil or zero falls back to Docker's 64 MiB default, matching moby")
    func defaultsToDockerDefault() {
        #expect(ContainerCreateRoute.defaultShmSize == 64 * 1024 * 1024)
        #expect(ContainerCreateRoute.shmSizeBytes(nil) == ContainerCreateRoute.defaultShmSize)
        #expect(ContainerCreateRoute.shmSizeBytes(0) == ContainerCreateRoute.defaultShmSize)
    }
}

/// Compose's `tmpfs:` key arrives as `HostConfig.Tmpfs`, not as a `Mounts` entry.
/// Dropping it puts data a service expects in memory (a throwaway test database)
/// on the container's disk instead.
@Suite("ContainerCreateRoute.tmpfsMounts")
struct TmpfsMountsTests {

    private func filesystems(_ tmpfs: [String: String]) throws -> [Filesystem] {
        try ContainerCreateRoute.tmpfsMounts(tmpfs).map {
            guard case .filesystem(let fs) = $0 else { throw Abort(.internalServerError) }
            return fs
        }
    }

    @Test("Each HostConfig.Tmpfs path becomes a tmpfs mount with its Docker options")
    func pathsBecomeTmpfsMounts() throws {
        let mounts = try filesystems(["/var/lib/postgresql/data": "", "/run": "size=64m,mode=1777"])
        #expect(mounts.map(\.destination) == ["/run", "/var/lib/postgresql/data"])
        #expect(mounts.map(\.isTmpfs) == [true, true])
        #expect(mounts[0].options == ["size=64m", "mode=1777"])
        #expect(mounts[1].options.isEmpty)
    }

    @Test("No HostConfig.Tmpfs adds no mounts")
    func emptyAddsNothing() throws {
        #expect(try filesystems([:]).isEmpty)
    }

    /// Parser's error is not an `Abort`, so without the mapping the client gets a 500.
    @Test("A relative path is rejected with 400")
    func relativePathRejected() {
        let error = #expect(throws: Abort.self) { try filesystems(["data": ""]) }
        #expect(error?.status == .badRequest)
    }
}

/// Docker distinguishes an absent list (runtime defaults) from an empty one (no
/// paths). Collapsing `[]` to nil re-applies the default /proc masks, which makes
/// a nested `bwrap --proc /proc` fail with EPERM inside the container.
@Suite("ContainerCreateRoute.requestedPathOverrides")
struct RequestedPathOverridesTests {

    private func overrides(_ json: String?) throws -> (masked: [String]?, readonly: [String]?) {
        let hostConfig = try json.map { try JSONDecoder().decode(HostConfig.self, from: Data($0.utf8)) }
        return ContainerCreateRoute.requestedPathOverrides(hostConfig: hostConfig)
    }

    @Test("No HostConfig or absent lists stay nil so the runtime defaults apply")
    func absentKeepsDefaults() throws {
        for json in [nil, #"{}"#] {
            let paths = try overrides(json)
            #expect(paths.masked == nil)
            #expect(paths.readonly == nil)
        }
    }

    @Test("Empty lists stay empty so no path is masked or read-only")
    func emptyClearsDefaults() throws {
        let paths = try overrides(#"{"MaskedPaths":[],"ReadonlyPaths":[]}"#)
        #expect(paths.masked == [])
        #expect(paths.readonly == [])
    }

    @Test("Custom lists are kept verbatim")
    func customListsKept() throws {
        let paths = try overrides(#"{"MaskedPaths":["/proc/kcore"],"ReadonlyPaths":["/proc/sys"]}"#)
        #expect(paths.masked == ["/proc/kcore"])
        #expect(paths.readonly == ["/proc/sys"])
    }

    @Test("Privileged with no lists clears both, as moby does, so /proc/sys is writable")
    func privilegedClearsDefaults() throws {
        let paths = try overrides(#"{"Privileged":true}"#)
        #expect(paths.masked == [])
        #expect(paths.readonly == [])
    }

    @Test("Privileged keeps an explicit list, which moby applies after clearing")
    func privilegedKeepsExplicitLists() throws {
        let paths = try overrides(#"{"Privileged":true,"MaskedPaths":["/proc/kcore"]}"#)
        #expect(paths.masked == ["/proc/kcore"])
        #expect(paths.readonly == [])
    }

    @Test("Privileged false keeps the runtime defaults")
    func nonPrivilegedKeepsDefaults() throws {
        let paths = try overrides(#"{"Privileged":false}"#)
        #expect(paths.masked == nil)
        #expect(paths.readonly == nil)
    }
}

@Suite("ContainerCreateRoute.resolveUser")
struct ResolveUserTests {

    @Test("An empty request User falls back to the image default, not root")
    func emptyRequestUserFallsBackToImageDefault() {
        let user = ContainerCreateRoute.resolveUser(requestUser: "", imageUser: "curl_user")
        #expect(user == .raw(userString: "curl_user"))
    }

    @Test("A nil request User falls back to the image default")
    func nilRequestUserFallsBackToImageDefault() {
        let user = ContainerCreateRoute.resolveUser(requestUser: nil, imageUser: "curl_user")
        #expect(user == .raw(userString: "curl_user"))
    }

    @Test("An explicit request User overrides the image default")
    func explicitRequestUserOverridesImageDefault() {
        let user = ContainerCreateRoute.resolveUser(requestUser: "1000:1000", imageUser: "curl_user")
        #expect(user == .raw(userString: "1000:1000"))
    }

    @Test("No request User and no image default resolves to root")
    func noUserAnywhereResolvesToRoot() {
        let user = ContainerCreateRoute.resolveUser(requestUser: nil, imageUser: nil)
        #expect(user == .id(uid: 0, gid: 0))
    }

    @Test("An empty image User is treated the same as no image default")
    func emptyImageUserResolvesToRoot() {
        let user = ContainerCreateRoute.resolveUser(requestUser: nil, imageUser: "")
        #expect(user == .id(uid: 0, gid: 0))
    }
}

@Suite("ContainerCreateRoute.resolveCommandLine")
struct ResolveCommandLineTests {
    private let imageEntrypoint = ["/docker-entrypoint.sh"]
    private let imageCmd = ["/bin/bash"]

    private func resolve(entrypoint: [String]?, cmd: [String]?) -> [String] {
        ContainerCreateRoute.resolveCommandLine(
            requestEntrypoint: entrypoint,
            requestCmd: cmd,
            imageEntrypoint: imageEntrypoint,
            imageCmd: imageCmd
        )
    }

    @Test("No request Entrypoint or Cmd runs the image's Entrypoint and Cmd")
    func imageDefaults() {
        #expect(resolve(entrypoint: nil, cmd: nil) == ["/docker-entrypoint.sh", "/bin/bash"])
    }

    @Test("An empty request Cmd without Entrypoint falls back to the image Cmd")
    func emptyCmdWithoutEntrypointUsesImageCmd() {
        #expect(resolve(entrypoint: nil, cmd: []) == ["/docker-entrypoint.sh", "/bin/bash"])
    }

    @Test("A request Cmd replaces the image Cmd and keeps the image Entrypoint")
    func requestCmdKeepsImageEntrypoint() {
        #expect(resolve(entrypoint: nil, cmd: ["echo", "hi"]) == ["/docker-entrypoint.sh", "echo", "hi"])
    }

    @Test("A request Entrypoint with an empty Cmd does not run the image Cmd (Compose command: [])")
    func entrypointWithEmptyCmdIgnoresImageCmd() {
        #expect(resolve(entrypoint: ["/bin/sh", "-c", "exec \"$@\"", "-"], cmd: []) == ["/bin/sh", "-c", "exec \"$@\"", "-"])
    }

    @Test("A request Entrypoint without Cmd does not run the image Cmd")
    func entrypointWithoutCmdIgnoresImageCmd() {
        #expect(resolve(entrypoint: ["/bin/sh"], cmd: nil) == ["/bin/sh"])
    }

    @Test("An empty request Entrypoint drops the image Entrypoint but keeps the image Cmd")
    func emptyEntrypointKeepsImageCmd() {
        #expect(resolve(entrypoint: [], cmd: nil) == ["/bin/bash"])
    }

    @Test("Entrypoint [\"\"] clears the entrypoint and does not run the image Cmd")
    func blankEntrypointClears() {
        #expect(resolve(entrypoint: [""], cmd: ["echo", "hi"]) == ["echo", "hi"])
        #expect(resolve(entrypoint: [""], cmd: nil) == [])
    }
}

@Suite("ContainerCreateRoute.resolveGroupAdd")
struct ResolveGroupAddTests {

    @Test("Numeric GroupAdd entries become supplementary groups, in order")
    func numericEntriesBecomeSupplementaryGroups() {
        let result = ContainerCreateRoute.resolveGroupAdd(["0", "33"])
        #expect(result.gids == [0, 33])
        #expect(result.unresolved.isEmpty)
    }

    @Test("A missing or empty GroupAdd adds no groups")
    func missingGroupAddAddsNothing() {
        #expect(ContainerCreateRoute.resolveGroupAdd(nil).gids.isEmpty)
        #expect(ContainerCreateRoute.resolveGroupAdd([]).gids.isEmpty)
    }

    @Test("Duplicate and blank entries are dropped")
    func duplicatesAndBlanksAreDropped() {
        let result = ContainerCreateRoute.resolveGroupAdd(["0", " 0 ", "", "20"])
        #expect(result.gids == [0, 20])
        #expect(result.unresolved.isEmpty)
    }

    @Test("Group names and out-of-range values are reported as unresolved, not added")
    func namesAreReportedAsUnresolved() {
        let result = ContainerCreateRoute.resolveGroupAdd(["0", "www-data", "-1", "4294967296"])
        #expect(result.gids == [0])
        #expect(result.unresolved == ["www-data", "-1", "4294967296"])
    }
}

@Suite("ContainerCreateRoute — ShmSize validation")
struct ShmSizeValidationTests {

    @Test("A negative ShmSize is rejected with 400 before any image work")
    func negativeShmSizeReturns400() async throws {
        try await withCreateRouteApp(maxBodySize: "64mb") { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/create?name=bad-shm",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(string: #"{"Image":"whatever:latest","HostConfig":{"ShmSize":-1}}"#)
            ) { res async in
                #expect(res.status == .badRequest)
            }
        }
    }
}

@Suite("ContainerCreateRoute — capability validation")
struct CapabilityValidationTests {

    @Test("An unknown capability is rejected with 400 before any image work")
    func unknownCapReturns400() async throws {
        try await withCreateRouteApp(maxBodySize: "64mb") { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/create?name=bad-cap",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(string: #"{"Image":"whatever:latest","HostConfig":{"CapAdd":["NOTACAP"]}}"#)
            ) { res async in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("Known capabilities pass validation, failing later only at the image check")
    func knownCapsPassValidation() async throws {
        try await withCreateRouteApp(maxBodySize: "64mb") { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/create?name=good-cap",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(
                    string: #"{"Image":"socktainer-nonexistent-test-image:missing","HostConfig":{"CapAdd":["NET_ADMIN"],"CapDrop":["MKNOD"]}}"#)
            ) { res async in
                expectReachedImageStage(res)
            }
        }
    }

    @Test("The special ALL capability is accepted, matching moby's --cap-add=ALL")
    func allCapabilityPassesValidation() async throws {
        try await withCreateRouteApp(maxBodySize: "64mb") { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/create?name=all-cap",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(string: #"{"Image":"socktainer-nonexistent-test-image:missing","HostConfig":{"CapAdd":["ALL"]}}"#)
            ) { res async in
                expectReachedImageStage(res)
            }
        }
    }
}

/// Regression tests for issue #361: `HostConfig.Privileged` was decoded but never
/// consulted, so `docker run --privileged` (and buildx's docker-container driver,
/// which creates its buildkit container with `Privileged: true` rather than
/// `CapAdd`) silently ran without the capabilities buildkitd needs to rbind-mount
/// its build context.
@Suite("ContainerCreateRoute.requestedCapAdd")
struct PrivilegedCapAddTests {

    private func decodeHostConfig(_ json: String) -> HostConfig {
        try! JSONDecoder().decode(HostConfig.self, from: Data(json.utf8))
    }

    @Test("Privileged with no CapAdd grants ALL, matching ClientBuilderService's own builder container")
    func privilegedGrantsAll() {
        let hostConfig = decodeHostConfig(#"{"Privileged":true}"#)
        #expect(ContainerCreateRoute.requestedCapAdd(hostConfig: hostConfig) == ["ALL"])
    }

    @Test("Privileged alongside an explicit CapAdd list still grants ALL")
    func privilegedWithExplicitCapAddStillGrantsAll() {
        let hostConfig = decodeHostConfig(#"{"Privileged":true,"CapAdd":["NET_ADMIN"]}"#)
        #expect(ContainerCreateRoute.requestedCapAdd(hostConfig: hostConfig) == ["NET_ADMIN", "ALL"])
    }

    @Test("Privileged with CapAdd already containing ALL does not duplicate it")
    func privilegedWithAllAlreadyPresentIsNotDuplicated() {
        let hostConfig = decodeHostConfig(#"{"Privileged":true,"CapAdd":["ALL"]}"#)
        #expect(ContainerCreateRoute.requestedCapAdd(hostConfig: hostConfig) == ["ALL"])
    }

    @Test("Privileged false leaves CapAdd untouched")
    func nonPrivilegedLeavesCapAddUntouched() {
        let hostConfig = decodeHostConfig(#"{"Privileged":false,"CapAdd":["NET_ADMIN"]}"#)
        #expect(ContainerCreateRoute.requestedCapAdd(hostConfig: hostConfig) == ["NET_ADMIN"])
    }

    @Test("No HostConfig yields no capabilities")
    func nilHostConfigYieldsEmpty() {
        #expect(ContainerCreateRoute.requestedCapAdd(hostConfig: nil) == [])
    }

    @Test("A privileged create request reaches the image stage instead of being rejected")
    func privilegedCreateRequestReachesImageStage() async throws {
        try await withCreateRouteApp(maxBodySize: "64mb") { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/create?name=privileged",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(string: #"{"Image":"socktainer-nonexistent-test-image:missing","HostConfig":{"Privileged":true}}"#)
            ) { res async in
                expectReachedImageStage(res)
            }
        }
    }
}

/// `HostConfig.Ulimits` used to be decoded and never consulted, so `docker run --ulimit` and Compose `ulimits:`
/// were silently dropped and the container ran with the guest's inherited limits.
@Suite("ContainerCreateRoute.requestedRlimits")
struct RequestedRlimitsTests {

    private func decodeHostConfig(_ json: String) -> HostConfig {
        try! JSONDecoder().decode(HostConfig.self, from: Data(json.utf8))
    }

    @Test("A Docker ulimit becomes the matching RLIMIT_* with its soft and hard values")
    func mapsNameAndValues() throws {
        let hostConfig = decodeHostConfig(#"{"Ulimits":[{"Name":"nofile","Soft":1024,"Hard":64000}]}"#)
        let rlimits = try ContainerCreateRoute.requestedRlimits(hostConfig: hostConfig)
        #expect(rlimits.map(\.limit) == ["RLIMIT_NOFILE"])
        #expect(rlimits.map(\.soft) == [1024])
        #expect(rlimits.map(\.hard) == [64000])
    }

    @Test("Docker's -1 means unlimited")
    func minusOneIsUnlimited() throws {
        let hostConfig = decodeHostConfig(#"{"Ulimits":[{"Name":"memlock","Soft":-1,"Hard":-1}]}"#)
        let rlimits = try ContainerCreateRoute.requestedRlimits(hostConfig: hostConfig)
        #expect(rlimits.map(\.limit) == ["RLIMIT_MEMLOCK"])
        #expect(rlimits.map(\.soft) == [UInt64.max])
        #expect(rlimits.map(\.hard) == [UInt64.max])
    }

    @Test("Every requested ulimit is kept, in request order")
    func keepsEveryUlimit() throws {
        let hostConfig = decodeHostConfig(
            #"{"Ulimits":[{"Name":"nofile","Soft":64000,"Hard":64000},{"Name":"nproc","Soft":512,"Hard":1024}]}"#)
        let rlimits = try ContainerCreateRoute.requestedRlimits(hostConfig: hostConfig)
        #expect(rlimits.map(\.limit) == ["RLIMIT_NOFILE", "RLIMIT_NPROC"])
    }

    @Test("No HostConfig, or one without Ulimits, yields no rlimits")
    func absentUlimitsYieldEmpty() throws {
        #expect(try ContainerCreateRoute.requestedRlimits(hostConfig: nil).isEmpty)
        #expect(try ContainerCreateRoute.requestedRlimits(hostConfig: decodeHostConfig("{}")).isEmpty)
    }

    @Test("An unknown ulimit name is rejected")
    func unknownNameThrows() {
        let hostConfig = decodeHostConfig(#"{"Ulimits":[{"Name":"notalimit","Soft":1,"Hard":1}]}"#)
        #expect(throws: (any Error).self) { try ContainerCreateRoute.requestedRlimits(hostConfig: hostConfig) }
    }

    @Test("A soft limit above the hard limit is rejected")
    func softAboveHardThrows() {
        let hostConfig = decodeHostConfig(#"{"Ulimits":[{"Name":"nofile","Soft":2048,"Hard":1024}]}"#)
        #expect(throws: (any Error).self) { try ContainerCreateRoute.requestedRlimits(hostConfig: hostConfig) }
    }

    @Test("The same ulimit given twice is rejected")
    func duplicateNameThrows() {
        let hostConfig = decodeHostConfig(
            #"{"Ulimits":[{"Name":"nofile","Soft":1024,"Hard":1024},{"Name":"nofile","Soft":2048,"Hard":2048}]}"#)
        #expect(throws: (any Error).self) { try ContainerCreateRoute.requestedRlimits(hostConfig: hostConfig) }
    }

    @Test("An invalid ulimit is rejected with 400 before any image work")
    func invalidUlimitReturns400() async throws {
        try await withCreateRouteApp(maxBodySize: "64mb") { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/create?name=bad-ulimit",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(
                    string: #"{"Image":"whatever:latest","HostConfig":{"Ulimits":[{"Name":"nofile","Soft":2048,"Hard":1024}]}}"#)
            ) { res async in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("A valid ulimit passes validation, failing later only at the image check")
    func validUlimitReachesImageStage() async throws {
        try await withCreateRouteApp(maxBodySize: "64mb") { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/create?name=good-ulimit",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(
                    string:
                        #"{"Image":"socktainer-nonexistent-test-image:missing","HostConfig":{"Ulimits":[{"Name":"nofile","Soft":64000,"Hard":64000}]}}"#
                )
            ) { res async in
                expectReachedImageStage(res)
            }
        }
    }
}

@Suite("ContainerCreateRoute.vCpus")
struct VCpusConversionTests {

    @Test("A whole-core NanoCpus value converts verbatim")
    func wholeCoreVerbatim() {
        #expect(ContainerCreateRoute.vCpus(fromNanoCpus: 4_000_000_000) == 4)
        #expect(ContainerCreateRoute.vCpus(fromNanoCpus: 1_000_000_000) == 1)
    }

    @Test("A fractional NanoCpus value floors, never rounding up past the requested cap")
    func fractionalFloors() {
        #expect(ContainerCreateRoute.vCpus(fromNanoCpus: 1_500_000_000) == 1)
        #expect(ContainerCreateRoute.vCpus(fromNanoCpus: 2_900_000_000) == 2)
    }

    @Test("Sub-1-core values floor to the minimum of 1 vCPU")
    func subOneFloorsToMinimumOne() {
        #expect(ContainerCreateRoute.vCpus(fromNanoCpus: 500_000_000) == 1)
        #expect(ContainerCreateRoute.vCpus(fromNanoCpus: 10_000_000) == 1)
    }
}

@Suite("ContainerCreateRoute.validateCpuLimits")
struct CpuLimitsValidationTests {

    private func decodeHostConfig(_ json: String) -> HostConfig {
        try! JSONDecoder().decode(HostConfig.self, from: Data(json.utf8))
    }

    @Test("NanoCpus and CpuPeriod together are rejected, matching moby")
    func conflictingNanoCpusAndPeriod() {
        let hostConfig = decodeHostConfig(#"{"NanoCpus":1000000000,"CpuPeriod":100000}"#)
        #expect(ContainerCreateRoute.validateCpuLimits(hostConfig: hostConfig) == "Conflicting options: Nano CPUs and CPU Period cannot both be set")
    }

    @Test("NanoCpus and CpuQuota together are rejected, matching moby")
    func conflictingNanoCpusAndQuota() {
        let hostConfig = decodeHostConfig(#"{"NanoCpus":1000000000,"CpuQuota":50000}"#)
        #expect(ContainerCreateRoute.validateCpuLimits(hostConfig: hostConfig) == "Conflicting options: Nano CPUs and CPU Quota cannot both be set")
    }

    @Test("A negative NanoCpus is rejected as out of range")
    func negativeNanoCpusRejected() {
        let hostConfig = decodeHostConfig(#"{"NanoCpus":-1}"#)
        #expect(ContainerCreateRoute.validateCpuLimits(hostConfig: hostConfig) != nil)
    }

    @Test("A NanoCpus value beyond the host's core count is rejected as out of range")
    func excessiveNanoCpusRejected() {
        let hostCores = ProcessInfo.processInfo.activeProcessorCount
        let hostConfig = decodeHostConfig(#"{"NanoCpus":\#((hostCores + 1) * 1_000_000_000)}"#)
        #expect(ContainerCreateRoute.validateCpuLimits(hostConfig: hostConfig) == "range of CPUs is from 0.01 to \(hostCores).00, as there are only \(hostCores) CPUs available")
    }

    @Test("A NanoCpus value within the host's core count is accepted")
    func validNanoCpusAccepted() {
        let hostConfig = decodeHostConfig(#"{"NanoCpus":1000000000}"#)
        #expect(ContainerCreateRoute.validateCpuLimits(hostConfig: hostConfig) == nil)
    }

    @Test("A negative CpuShares is rejected, matching moby")
    func negativeCpuSharesRejected() {
        let hostConfig = decodeHostConfig(#"{"CpuShares":-5}"#)
        #expect(ContainerCreateRoute.validateCpuLimits(hostConfig: hostConfig) == "invalid CPU shares (-5): value must be a positive integer")
    }

    @Test("No HostConfig is valid")
    func nilHostConfigIsValid() {
        #expect(ContainerCreateRoute.validateCpuLimits(hostConfig: nil) == nil)
    }
}

@Suite("ContainerCreateRoute — CPU limit validation")
struct CpuLimitRouteValidationTests {

    @Test("Conflicting NanoCpus and CpuPeriod are rejected with 400 before any image work")
    func conflictingCpuOptionsReturn400() async throws {
        try await withCreateRouteApp(maxBodySize: "64mb") { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/create?name=bad-cpu",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(string: #"{"Image":"whatever:latest","HostConfig":{"NanoCpus":1000000000,"CpuPeriod":100000}}"#)
            ) { res async in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("A negative CpuShares is rejected with 400 before any image work")
    func negativeCpuSharesReturns400() async throws {
        try await withCreateRouteApp(maxBodySize: "64mb") { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/create?name=bad-shares",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(string: #"{"Image":"whatever:latest","HostConfig":{"CpuShares":-1}}"#)
            ) { res async in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("A valid NanoCpus passes validation, failing later only at the image check")
    func validNanoCpusPassesValidation() async throws {
        try await withCreateRouteApp(maxBodySize: "64mb") { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/create?name=good-cpu",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(string: #"{"Image":"socktainer-nonexistent-test-image:missing","HostConfig":{"NanoCpus":1500000000}}"#)
            ) { res async in
                expectReachedImageStage(res)
            }
        }
    }
}

@Suite("ContainerCreateRoute — docker.sock relay")
struct DockerSocketRelayRouteTests {

    @Test("A docker.sock bind via Binds doesn't break request handling, failing later only at the image check")
    func dockerSockBindViaBindsPassesThrough() async throws {
        try await withCreateRouteApp(maxBodySize: "64mb") { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/create?name=vector",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(
                    string: #"{"Image":"socktainer-nonexistent-test-image:missing","HostConfig":{"Binds":["/var/run/docker.sock:/var/run/docker.sock:ro"]}}"#
                )
            ) { res async in
                expectReachedImageStage(res)
            }
        }
    }

    @Test("A docker.sock bind via Mounts doesn't break request handling, failing later only at the image check")
    func dockerSockBindViaMountsPassesThrough() async throws {
        try await withCreateRouteApp(maxBodySize: "64mb") { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/create?name=vector-mounts",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(
                    string:
                        #"{"Image":"socktainer-nonexistent-test-image:missing","HostConfig":{"Mounts":[{"Type":"bind","Source":"/var/run/docker.sock","Target":"/var/run/docker.sock","ReadOnly":true}]}}"#
                )
            ) { res async in
                expectReachedImageStage(res)
            }
        }
    }

    @Test("A docker-context-aware client's bind (arbitrary source, canonical destination) doesn't break request handling")
    func dockerContextAwareBindPassesThrough() async throws {
        // Mirrors supabase-cli's actual bind (internal/start/start.go): active context's socket as source.
        try await withCreateRouteApp(maxBodySize: "64mb") { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/create?name=vector-context-aware",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(
                    string:
                        #"{"Image":"socktainer-nonexistent-test-image:missing","HostConfig":{"Binds":["/Users/test/.socktainer/container.sock:/var/run/docker.sock:ro"]}}"#
                )
            ) { res async in
                expectReachedImageStage(res)
            }
        }
    }
}

@Suite("ContainerCreateRoute.portBindingsLabelValue")
struct PortBindingsLabelTests {
    private let logger = Logger(label: "test")

    @Test("A request without PortBindings is not persisted, an empty one is")
    func emptyBindingsPersisted() {
        #expect(ContainerCreateRoute.portBindingsLabelValue(for: nil, logger: logger) == nil)
        #expect(ContainerCreateRoute.portBindingsLabelValue(for: [:], logger: logger) == "{}")
    }

    @Test("Requested bindings round-trip as JSON, unset HostIp and HostPort included")
    func bindingsRoundTrip() throws {
        let request = ["80/tcp": [PortBinding(HostIp: "", HostPort: "")], "81/tcp": [PortBinding(HostIp: "127.0.0.1", HostPort: "18081")]]
        let label = try #require(ContainerCreateRoute.portBindingsLabelValue(for: request, logger: logger))
        let decoded = try JSONDecoder().decode([String: [PortBinding]].self, from: Data(label.utf8))
        #expect(decoded["80/tcp"]?.first?.HostIp == "")
        #expect(decoded["80/tcp"]?.first?.HostPort == "")
        #expect(decoded["81/tcp"]?.first?.HostIp == "127.0.0.1")
        #expect(decoded["81/tcp"]?.first?.HostPort == "18081")
    }
}

@Suite("ContainerCreateRoute.restartPolicyLabel")
struct RestartPolicyLabelTests {
    private let logger = Logger(label: "test")

    @Test("nil policy is not persisted")
    func nilPolicyNotPersisted() {
        #expect(ContainerCreateRoute.restartPolicyLabel(for: nil, logger: logger) == nil)
    }

    @Test("Empty or 'no' policy names are not persisted, matching moby's default")
    func defaultPolicyNamesNotPersisted() {
        #expect(ContainerCreateRoute.restartPolicyLabel(for: RestartPolicy(Name: "", MaximumRetryCount: nil), logger: logger) == nil)
        #expect(ContainerCreateRoute.restartPolicyLabel(for: RestartPolicy(Name: "no", MaximumRetryCount: nil), logger: logger) == nil)
    }

    @Test("A non-default policy round-trips as JSON")
    func nonDefaultPolicyRoundTrips() throws {
        let label = try #require(ContainerCreateRoute.restartPolicyLabel(for: RestartPolicy(Name: "on-failure", MaximumRetryCount: 3), logger: logger))
        let decoded = try JSONDecoder().decode(RestartPolicy.self, from: Data(label.utf8))
        #expect(decoded.Name == "on-failure")
        #expect(decoded.MaximumRetryCount == 3)
    }
}

@Suite("ContainerCreateRoute — RestartPolicy validation")
struct RestartPolicyValidationTests {

    @Test("An unknown restart policy name is rejected with 400 before any image work")
    func unknownPolicyNameReturns400() async throws {
        try await withCreateRouteApp(maxBodySize: "64mb") { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/create?name=bad-restart",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(string: #"{"Image":"whatever:latest","HostConfig":{"RestartPolicy":{"Name":"bogus"}}}"#)
            ) { res async in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("Combining AutoRemove with a restart policy is rejected with 400, matching moby")
    func autoRemoveWithRestartPolicyReturns400() async throws {
        try await withCreateRouteApp(maxBodySize: "64mb") { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/create?name=bad-rm-restart",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(string: #"{"Image":"whatever:latest","HostConfig":{"AutoRemove":true,"RestartPolicy":{"Name":"always"}}}"#)
            ) { res async in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("A valid restart policy passes validation, failing later only at the image check")
    func validPolicyPassesValidation() async throws {
        try await withCreateRouteApp(maxBodySize: "64mb") { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/create?name=good-restart",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(string: #"{"Image":"socktainer-nonexistent-test-image:missing","HostConfig":{"RestartPolicy":{"Name":"on-failure","MaximumRetryCount":3}}}"#)
            ) { res async in
                expectReachedImageStage(res)
            }
        }
    }
}

@Suite("ContainerCreateRoute — port binding conversion")
struct ConvertPortBindingsTests {
    @Test("an explicit HostPort is published verbatim")
    func explicitHostPortIsKept() throws {
        let ports = try convertPortBindings(from: ["5432/tcp": [PortBinding(HostIp: nil, HostPort: "15432")]])
        #expect(ports.count == 1)
        #expect(ports[0].hostPort == 15432)
        #expect(ports[0].containerPort == 5432)
    }

    @Test(#"HostPort "0" auto-allocates an ephemeral port like Docker, never publishes literal port 0"#)
    func hostPortZeroAutoAllocates() throws {
        let ports = try convertPortBindings(from: ["5432/tcp": [PortBinding(HostIp: nil, HostPort: "0")]])
        #expect(ports.count == 1)
        #expect(ports[0].hostPort != 0)
    }

    @Test("an empty HostPort auto-allocates an ephemeral port")
    func emptyHostPortAutoAllocates() throws {
        let ports = try convertPortBindings(from: ["5432/tcp": [PortBinding(HostIp: nil, HostPort: "")]])
        #expect(ports.count == 1)
        #expect(ports[0].hostPort != 0)
    }
    @Test("PublishAllPorts allocates a host port for an exposed port with no binding (#434)")
    func publishAllAllocatesExposedPort() throws {
        let bindings = publishAllPortBindings(bindings: [:], exposed: ["5000/tcp"])
        let ports = try convertPortBindings(from: bindings)
        #expect(ports.count == 1)
        #expect(ports[0].containerPort == 5000)
        #expect(ports[0].hostPort != 0)
    }

    @Test("PublishAllPorts keeps an explicit binding for an exposed port")
    func publishAllKeepsExplicitBinding() throws {
        let bindings = publishAllPortBindings(
            bindings: ["5000/tcp": [PortBinding(HostIp: nil, HostPort: "15000")]], exposed: ["5000/tcp"])
        let ports = try convertPortBindings(from: bindings)
        #expect(ports.count == 1)
        #expect(ports[0].hostPort == 15000)
    }

    @Test("PublishAllPorts treats a bare port as tcp and dedupes image and request ports")
    func publishAllNormalizesAndDedupes() {
        let bindings = publishAllPortBindings(bindings: [:], exposed: ["8080", "8080/tcp", "53/udp"])
        #expect(Set(bindings.keys) == ["8080/tcp", "53/udp"])
    }
}

@Suite("ContainerCreateRoute — image existence error mapping")
struct ImageExistenceErrorTests {
    @Test("a genuine not-found is reported with Docker's load-bearing 'No such image: <ref>' text")
    func notFoundMapsToNoSuchImage() {
        let mapped = ContainerCreateRoute.imageExistenceError(
            ContainerizationError(.notFound, message: "image with reference redis:latest"),
            image: "redis:latest"
        )
        let abort = mapped as? AbortError
        #expect(abort?.status == .notFound)
        #expect(abort?.reason == "No such image: redis:latest")
    }

    @Test("a non-not-found error (e.g. XPC interruption, issue #130) is preserved, not mislabeled as a missing image")
    func transientErrorIsPreserved() {
        let xpc = ContainerizationError(.interrupted, message: "XPC connection error: Connection interrupted")
        let mapped = ContainerCreateRoute.imageExistenceError(xpc, image: "redis:latest")
        // Must NOT be collapsed into a 404 "No such image" — the real cause has to reach the client.
        #expect((mapped as? AbortError)?.status != .notFound)
        #expect((mapped as? ContainerizationError)?.code == .interrupted)
    }
}

@Suite("ContainerCreateRoute — anonymous volume mounts")
struct ContainerCreateAnonymousMountTests {

    @Test("a volume mount without Source (compose `- /data`) decodes with an empty source")
    func mountWithoutSourceDecodes() throws {
        let json = #"{"Image":"alpine","HostConfig":{"Mounts":[{"Type":"volume","Target":"/data","VolumeOptions":{}}]}}"#
        let body = try JSONDecoder().decode(CreateContainerRequest.self, from: Data(json.utf8))
        let mount = try #require(body.HostConfig?.Mounts?.first)
        #expect(mount.Source.isEmpty)
        #expect(mount.Target == "/data")
        #expect(mount.MountType == "volume")
    }

    private func mount(target: String, readOnly: Bool?) throws -> Mount {
        let ro = readOnly.map { ",\"ReadOnly\":\($0)" } ?? ""
        let json = #"{"Type":"volume","Target":"\#(target)"\#(ro)}"#
        return try JSONDecoder().decode(Mount.self, from: Data(json.utf8))
    }

    @Test("an anonymous mount becomes an anonymous volume, read-write by default")
    func anonymousVolumeDefaults() throws {
        let v = try ContainerCreateRoute.anonymousVolume(for: mount(target: "/data", readOnly: nil))
        #expect(v.destination == "/data")
        #expect(v.isAnonymous)
        #expect(v.options.isEmpty)
    }

    @Test("ReadOnly is preserved on an anonymous mount")
    func anonymousVolumeReadOnly() throws {
        let v = try ContainerCreateRoute.anonymousVolume(for: mount(target: "/data", readOnly: true))
        #expect(v.options == ["ro"])
    }

    @Test("NoCopy of a volume mount becomes the nocopy option", arguments: [true, false])
    func volumeOptionsNoCopy(noCopy: Bool) throws {
        let json = #"{"Type":"volume","Target":"/data","ReadOnly":true,"VolumeOptions":{"NoCopy":\#(noCopy)}}"#
        let mount = try JSONDecoder().decode(Mount.self, from: Data(json.utf8))
        let expected = noCopy ? ["ro", "nocopy"] : ["ro"]
        #expect(ContainerCreateRoute.volumeOptions(for: mount) == expected)
        #expect(try ContainerCreateRoute.anonymousVolume(for: mount).options == expected)

        let hostPath = json.replacingOccurrences(of: #""Target""#, with: #""Source":"/src","Target""#)
        #expect(try ContainerCreateRoute.volumeOptions(for: JSONDecoder().decode(Mount.self, from: Data(hostPath.utf8))) == ["ro"])
    }

    @Test("nocopy is refused on a host path, as in moby")
    func noCopyBind() {
        #expect(
            ContainerCreateRoute.noCopyBindError("/src:/data:ro,nocopy")
                == "invalid volume specification: '/src:/data:ro,nocopy': invalid mount config for type \"bind\": field VolumeOptions must not be specified")
        for valid in ["/src:/data", "/src:/data:ro", "/nocopy:/nocopy", "data:/data:nocopy"] {
            #expect(ContainerCreateRoute.noCopyBindError(valid) == nil)
        }
    }

    @Test("nocopy is refused on a relayed docker.sock bind too")
    func noCopySocketBind() async throws {
        try await withCreateRouteApp(maxBodySize: "64mb") { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/create?name=nocopy-sock",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(
                    string: #"{"Image":"whatever:latest","HostConfig":{"Binds":["/var/run/docker.sock:/var/run/docker.sock:nocopy"]}}"#)
            ) { res async in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("a relative anonymous mount target is rejected")
    func anonymousVolumeRelativeTarget() throws {
        #expect(throws: (any Error).self) {
            try ContainerCreateRoute.anonymousVolume(for: mount(target: "data", readOnly: nil))
        }
    }
}

@Suite("ContainerCreateRoute — duplicate name")
struct ContainerCreateRouteNameConflictTests {
    struct RuntimeError: Error, CustomStringConvertible {
        let description: String
    }

    @Test("a ContainerizationError with code .exists is a name conflict")
    func typedExistsIsConflict() {
        #expect(ContainerCreateRoute.isNameConflict(ContainerizationError(.exists, message: "container already exists: pg")))
        #expect(!ContainerCreateRoute.isNameConflict(ContainerizationError(.notFound, message: "image not found")))
        #expect(!ContainerCreateRoute.isNameConflict(ContainerizationError(.internalError, message: "volume already exists")))
    }

    @Test("a taken hostname or alias is not a name conflict")
    func hostnameExistsIsNotConflict() {
        #expect(
            !ContainerCreateRoute.isNameConflict(
                ContainerizationError(.exists, message: "hostname(s) already exist: [\"probe-host\"]")))
        #expect(
            !ContainerCreateRoute.isNameConflict(ContainerizationError(.exists, message: "alias(es) already exist: [\"db\"]")))
        #expect(
            !ContainerCreateRoute.isNameConflict(
                RuntimeError(description: "exists: \"hostname(s) already exist: [\\\"probe-host\\\"]\"")))
    }

    @Test("an untyped 'exists:' error is classified as a name conflict")
    func existsIsConflict() {
        #expect(ContainerCreateRoute.isNameConflict(RuntimeError(description: "exists: \"container already exists: pg\"")))
    }

    @Test("the conflict reason matches the pattern Testcontainers uses to switch to reuse")
    func reasonMatchesTestcontainers() throws {
        let reason = ContainerCreateRoute.nameConflictReason(name: "pg", existingId: "abc123")
        #expect(reason.range(of: "[Tt]he container name .* is already in use by .*", options: .regularExpression) != nil)
    }

    @Test("other create-time runtime errors are not classified as a name conflict")
    func otherErrorsAreNot() {
        #expect(!ContainerCreateRoute.isNameConflict(RuntimeError(description: "interrupted: XPC connection error")))
        #expect(!ContainerCreateRoute.isNameConflict(RuntimeError(description: "internalError: failed to bootstrap container")))
    }

    @Test("the conflict reason is Docker's wording only, without the runtime error text")
    func reasonHasNoRuntimeText() {
        let reason = ContainerCreateRoute.nameConflictReason(name: "pg", existingId: "abc123")
        #expect(reason.hasPrefix("Conflict. The container name \"/pg\" is already in use by container \"abc123\"."))
        #expect(!reason.contains("exists:"))
    }
}

@Suite("ContainerCreateRoute — bind sources that are Unix sockets (#495)")
struct ContainerCreateBindSourceTests {
    /// Binds a real Unix socket named `name` so `stat` reports S_IFSOCK. The directory
    /// name stays short: sun_path is limited to 104 bytes on Darwin.
    private func makeUnixSocket(named name: String) throws -> (dir: String, path: String, cleanup: () -> Void) {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("sk-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let path = (dir as NSString).appendingPathComponent(name)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(fd >= 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            path.utf8CString.withUnsafeBytes { src in
                raw.copyMemory(from: UnsafeRawBufferPointer(rebasing: src.prefix(raw.count - 1)))
            }
        }
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bindResult == 0)
        return (
            dir, path,
            {
                close(fd)
                try? FileManager.default.removeItem(atPath: dir)
            }
        )
    }

    private func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    @Test("an existing socket named *.sock passes through instead of being dropped by name")
    func socketNamedSockPassesThrough() throws {
        let (_, path, cleanup) = try makeUnixSocket(named: "agent.sock")
        defer { cleanup() }
        #expect(ContainerCreateRoute.bindSource(for: path) == .socket(resolvedPath: realPath(path)))
    }

    @Test("an existing socket without a socket-like name passes through")
    func socketWithPlainNamePassesThrough() throws {
        let (_, path, cleanup) = try makeUnixSocket(named: "echo")
        defer { cleanup() }
        #expect(ContainerCreateRoute.bindSource(for: path) == .socket(resolvedPath: realPath(path)))
    }

    @Test("a symlink to a socket is mounted by its resolved target, never as the symlink")
    func symlinkToSocketIsResolved() throws {
        let (dir, path, cleanup) = try makeUnixSocket(named: "agent.sock")
        defer { cleanup() }
        let link = (dir as NSString).appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: path)
        #expect(ContainerCreateRoute.bindSource(for: link) == .socket(resolvedPath: realPath(path)))
    }

    private func virtiofs(_ mount: VolumeOrFilesystem?) -> Filesystem? {
        guard case .filesystem(let fs) = mount else { return nil }
        return fs
    }

    @Test("a socket in HostConfig.Mounts becomes a read-only virtiofs bind, kept away from Parser.mounts")
    func socketInMountsIsAccepted() throws {
        let (_, path, cleanup) = try makeUnixSocket(named: "agent.sock")
        defer { cleanup() }
        #expect(throws: (any Error).self) { try Parser.mounts(["type=bind,source=\(path),destination=/ssh-agent"]) }
        let json =
            #"[{"Type":"bind","Source":"\#(path)","Target":"/ssh-agent","ReadOnly":true},"#
            + #"{"Type":"tmpfs","Source":"","Target":"/scratch"}]"#
        let mounts = try JSONDecoder().decode([Mount].self, from: Data(json.utf8))
        let (other, sockets) = try ContainerCreateRoute.splitMounts(mounts, skipped: { _ in })
        #expect(other.map(\.Target) == ["/scratch"])
        #expect(sockets.count == 1)
        let fs = try #require(virtiofs(sockets.first))
        #expect(fs.source == realPath(path))
        #expect(fs.destination == "/ssh-agent")
        #expect(fs.options == ["ro"])
    }

    @Test("a socket bind keeps a resolved path containing ':' intact")
    func socketBindWithColonInResolvedPath() throws {
        let (dir, path, cleanup) = try makeUnixSocket(named: "a:b")
        defer { cleanup() }
        let link = (dir as NSString).appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: path)
        guard case .socket(let resolved) = ContainerCreateRoute.bindSource(for: link) else {
            Issue.record("expected \(link) to classify as a socket")
            return
        }
        let fs = try #require(virtiofs(try ContainerCreateRoute.socketBind("\(link):/ssh-agent:ro", resolvedSource: resolved)))
        #expect(fs.source == realPath(path))
        #expect(fs.destination == "/ssh-agent")
        #expect(fs.options == ["ro"])
    }

    @Test("a socket mount without a target is rejected")
    func socketMountWithoutTargetIsRejected() {
        #expect(throws: (any Error).self) {
            try ContainerCreateRoute.socketBindMount(source: "/tmp/agent.sock", target: "", options: ["ro"])
        }
    }

    @Test("a missing *.sock or *.socket source is skipped, so it is never created as a directory")
    func missingSocketPathIsSkipped() {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("sk-\(UUID().uuidString)")
        #expect(ContainerCreateRoute.bindSource(for: "\(dir)/agent.sock") == .missingSocket)
        #expect(ContainerCreateRoute.bindSource(for: "\(dir)/Agent.SOCKET") == .missingSocket)
    }

    @Test("an existing directory named *.sock is an ordinary bind source")
    func existingDirectoryNamedSockIsOrdinary() throws {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("sk-\(UUID().uuidString.prefix(8)).sock")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        #expect(ContainerCreateRoute.bindSource(for: dir) == .other)
    }

    @Test("a missing relative bind source in Mounts is left for the parser, not created")
    func relativeMountSourceIsNotCreated() throws {
        let name = "sk-rel-\(UUID().uuidString.prefix(8))"
        let json = #"[{"Type":"bind","Source":"\#(name)","Target":"/data"}]"#
        let mounts = try JSONDecoder().decode([Mount].self, from: Data(json.utf8))
        let (other, sockets) = try ContainerCreateRoute.splitMounts(mounts, skipped: { _ in })
        #expect(other.map(\.Source) == [name])
        #expect(sockets.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: name))
    }

    @Test("ordinary sources, existing or missing, and named volumes are unaffected")
    func ordinarySourcesAreUnaffected() {
        #expect(ContainerCreateRoute.bindSource(for: NSTemporaryDirectory()) == .other)
        #expect(ContainerCreateRoute.bindSource(for: "/nonexistent-\(UUID().uuidString)/data") == .other)
        #expect(ContainerCreateRoute.bindSource(for: "myvolume") == .other)
    }
}

@Suite("ContainerCreateRoute — apple-dns attachment options")
struct ContainerCreateNetworkAliasAttachmentOptionsTests {

    /// Collects `warn` messages without capturing a `var` in the closure.
    private final class WarningLog {
        var messages: [String] = []

        deinit {}
    }

    private func options(
        dnsMode: DNSMode,
        dnsDomain: String?,
        id: String = "abc123",
        hostname: String = "web",
        requestedHostname: String? = nil,
        network: String,
        aliases: [String] = [],
        labels: [String: String] = [:],
        warnings: WarningLog? = nil
    ) -> AttachmentOptions {
        ContainerCreateRoute.attachmentOptions(
            dnsMode: dnsMode,
            dnsDomain: dnsDomain,
            id: id,
            hostname: hostname,
            requestedHostname: requestedHostname,
            network: network,
            aliases: aliases,
            labels: labels,
            warn: { warnings?.messages.append($0) }
        )
    }

    private func composeLabels(number: String?) -> [String: String] {
        var labels = [
            "com.docker.compose.project": "myapp",
            "com.docker.compose.service": "web",
        ]
        if let number {
            labels["com.docker.compose.container-number"] = number
        }
        return labels
    }

    @Test("socktainer-dns mode keeps the plain hostname and registers no aliases")
    func socktainerDNSModeKeepsPlainHostname() {
        let result = options(
            dnsMode: .socktainerDNS,
            dnsDomain: "test",
            network: "myapp_default",
            aliases: ["web"]
        )
        #expect(result.hostname == "web")
        #expect(result.aliases.isEmpty)
    }

    @Test("apple-dns mode uses the FQDN attachment hostname and zone-qualifies aliases")
    func networkAliasQualifiesAliases() {
        let result = options(
            dnsMode: .appleDNS,
            dnsDomain: "test",
            network: "myapp",
            aliases: ["web"]
        )
        #expect(result.hostname == "abc123.myapp.test")
        #expect(result.aliases == ["web.myapp.test"])
    }

    @Test("the explicitly requested hostname preferred, the id stays reachable as an alias")
    func requestedHostnamePreferred() {
        let result = options(
            dnsMode: .appleDNS,
            dnsDomain: "test",
            requestedHostname: "web",
            network: "myapp",
            aliases: ["db"]
        )
        #expect(result.hostname == "web.myapp.test")
        #expect(result.aliases == ["abc123.myapp.test", "db.myapp.test"])
    }

    @Test("a non-primary compose replica gets the container-name hostname and no shared aliases")
    func nonPrimaryComposeReplicaDropsSharedNames() {
        // Compose sends every replica the same shared aliases.
        let result = options(
            dnsMode: .appleDNS,
            dnsDomain: "test",
            requestedHostname: "web",
            network: "myapp",
            aliases: ["web", "abc123"],
            labels: composeLabels(number: "2")
        )
        #expect(result.hostname == "abc123.myapp.test")
        #expect(result.aliases.isEmpty)
    }

    @Test("the shared-name drop rule needs both compose identity labels and number != 1")
    func sharedNameDropRule() {
        #expect(!ContainerCreateRoute.dropsSharedComposeNames(labels: [:]))
        #expect(!ContainerCreateRoute.dropsSharedComposeNames(labels: composeLabels(number: "1")))
        #expect(ContainerCreateRoute.dropsSharedComposeNames(labels: composeLabels(number: "2")))
        #expect(ContainerCreateRoute.dropsSharedComposeNames(labels: composeLabels(number: nil)))
        #expect(
            !ContainerCreateRoute.dropsSharedComposeNames(
                labels: ["com.docker.compose.container-number": "2"]))
    }

    @Test("the compose drop rule does not leak past the mode and network guards")
    func dropRuleDoesNotLeakPastGuards() {
        let inSocktainerDNS = options(
            dnsMode: .socktainerDNS,
            dnsDomain: "test",
            network: "myapp",
            aliases: ["web"],
            labels: composeLabels(number: "2")
        )
        #expect(inSocktainerDNS.hostname == "web")
        #expect(inSocktainerDNS.aliases.isEmpty)
        let onReservedNetwork = options(
            dnsMode: .appleDNS,
            dnsDomain: "test",
            network: "default",
            aliases: ["web"],
            labels: composeLabels(number: "2")
        )
        #expect(onReservedNetwork.hostname == "web")
        #expect(onReservedNetwork.aliases.isEmpty)
    }

    @Test("an alias equal to the attachment hostname is excluded — the hostname serves the name")
    func aliasEqualToHostnameIsExcluded() {
        // "abc123" is the fixture container id/name — sent as an alias, as Compose does.
        let result = options(
            dnsMode: .appleDNS,
            dnsDomain: "test",
            network: "myapp",
            aliases: ["web", "abc123"]
        )
        #expect(result.hostname == "abc123.myapp.test")
        #expect(result.aliases == ["web.myapp.test"])
    }

    @Test("an alias the guest resolver may not expand warns")
    func unexpandedAliasWarns() {
        let warnings = WarningLog()
        _ = options(
            dnsMode: .appleDNS,
            dnsDomain: "test",
            network: "myapp",
            aliases: ["db.example.com"],
            warnings: warnings
        )
        #expect(warnings.messages.count == 1)
        #expect(warnings.messages.first?.contains("db.example.com.myapp.test") == true)
    }

    @Test("a hostname longer than 63 chars is truncated, keeping it a valid DNS label")
    func longHostnameIsTruncated() {
        let result = options(
            dnsMode: .appleDNS,
            dnsDomain: "test",
            requestedHostname: String(repeating: "w", count: 65),
            network: "myapp"
        )
        #expect(
            result.hostname
                == "wwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwww-1e3258f8a1ed.myapp.test"
        )
    }

    @Test("a reserved network keeps the plain hostname and registers no aliases")
    func reservedNetworkKeepsPlainHostname() {
        let result = options(
            dnsMode: .appleDNS,
            dnsDomain: "test",
            network: "default",
            aliases: ["web"]
        )
        #expect(result.hostname == "web")
        #expect(result.aliases.isEmpty)
    }

    @Test("a missing DNS domain keeps the plain hostname and registers no aliases")
    func missingDNSDomainKeepsPlainHostname() {
        let result = options(
            dnsMode: .appleDNS,
            dnsDomain: nil,
            network: "myapp_default",
            aliases: ["web"]
        )
        #expect(result.hostname == "web")
        #expect(result.aliases.isEmpty)
    }
}

@Suite("ContainerCreateRoute — apple-dns resolv.conf injection")
struct ContainerCreateNetworkAliasDNSTests {

    @Test("the nameserver is left to apple")
    func nameserverIsLeftToApple() throws {
        let dns = try #require(
            ContainerCreateRoute.networkAliasDNS(
                existing: ContainerConfiguration.DNSConfiguration(
                    nameservers: ["1.1.1.1"],
                    domain: nil,
                    searchDomains: [],
                    options: []
                ),
                networks: ["net1"],
                dnsDomain: "test"
            )
        )
        #expect(dns.nameservers.isEmpty)
    }

    @Test("per-network and bare search domains are merged, and ndots defaults to 2")
    func mergesSearchDomainsAndNDots() throws {
        let dns = try #require(
            ContainerCreateRoute.networkAliasDNS(
                existing: ContainerConfiguration.DNSConfiguration(
                    nameservers: [],
                    domain: "example.test",
                    searchDomains: ["corp.example.test"],
                    options: []
                ),
                networks: ["net1"],
                dnsDomain: "test"
            )
        )
        #expect(dns.nameservers.isEmpty)
        #expect(dns.searchDomains == ["corp.example.test", "net1.test", "test"])
        #expect(dns.options == ["ndots:2"])
    }

    @Test("the user's ndots entry is replaced by the computed one, other options are kept")
    func replacesUserNDots() throws {
        let dns = try #require(
            ContainerCreateRoute.networkAliasDNS(
                existing: ContainerConfiguration.DNSConfiguration(
                    nameservers: [],
                    domain: "example.test",
                    searchDomains: [],
                    options: ["timeout:1", "ndots:1"]
                ),
                networks: ["net1"],
                dnsDomain: "test"
            )
        )
        #expect(dns.options == ["timeout:1", "ndots:2"])
    }

    @Test("no named network means nothing to inject")
    func noNetworksDisablesInjection() {
        let dns = ContainerCreateRoute.networkAliasDNS(
            existing: ContainerConfiguration.DNSConfiguration(
                nameservers: [],
                domain: "example.test",
                searchDomains: ["corp.example.test"],
                options: []
            ),
            networks: [],
            dnsDomain: "test"
        )
        #expect(dns == nil)
    }

    @Test("no DNS domain means nothing to inject")
    func noDNSDomainDisablesInjection() {
        let dns = ContainerCreateRoute.networkAliasDNS(
            existing: ContainerConfiguration.DNSConfiguration(
                nameservers: [],
                domain: "example.test",
                searchDomains: ["corp.example.test"],
                options: []
            ),
            networks: ["net1"],
            dnsDomain: nil
        )
        #expect(dns == nil)
    }
}

@Suite("ContainerCreateRoute — apple-dns alias search networks")
struct ContainerCreateAliasSearchNetworksTests {

    private func attachments(_ networks: [String]) -> [AttachmentConfiguration] {
        networks.map { AttachmentConfiguration(network: $0, options: AttachmentOptions(hostname: "x")) }
    }

    @Test("named networks are sorted; reserved ones are excluded")
    func sortsNamedNetworksAndDropsReserved() {
        let networks = ContainerCreateRoute.aliasSearchNetworks(
            attachments(["zeta", "myapp_default", "alpha", "bridge", "host", "none"])
        )
        #expect(networks == ["alpha", "myapp_default", "zeta"])
    }

    @Test("only reserved networks means nothing to inject")
    func onlyReservedNetworksYieldsEmptyList() {
        let networks = ContainerCreateRoute.aliasSearchNetworks(
            attachments(["bridge", "none"])
        )
        #expect(networks.isEmpty)
    }
}
