import ContainerAPIClient
import ContainerResource
import ContainerizationOCI
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import socktainer

/// POST /containers/{id}/exec must reject an empty Cmd at create time, as
/// Docker does. Without the guard the empty command is stored and the later
/// exec start force-unwraps `cmd.first!`, crashing the whole daemon.
@Suite("ExecRoute — create Cmd validation")
struct ExecCreateRouteTests {

    @Test(
        "Empty or missing Cmd returns 400 with Docker's message",
        arguments: [#"{"Cmd":[]}"#, "{}"])
    func emptyCmdReturns400(payload: String) async throws {
        try await withRunningContainerApp { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/running-ctr/exec",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(string: payload)
            ) { res async in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains("No exec command specified"))
            }
        }
    }

    @Test("Non-empty Cmd still creates the exec instance")
    func nonEmptyCmdCreates() async throws {
        try await withRunningContainerApp { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/running-ctr/exec",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(string: #"{"Cmd":["echo","hi"]}"#)
            ) { res async throws in
                #expect(res.status == .created)
                let created = try JSONDecoder().decode(CreateExecResponse.self, from: Data(buffer: res.body))
                #expect(!created.Id.isEmpty)
                // The stored config carries the command through to exec start.
                let stored = await ExecManager.shared.get(id: created.Id)
                #expect(stored?.cmd == ["echo", "hi"])
                await ExecManager.shared.remove(id: created.Id)
            }
        }
    }
}

/// Regression tests for the >16 KB request-body fix on `POST /containers/{id}/exec`,
/// mirroring `ContainerCreateRouteTests`' — see that file for the full explanation of
/// why `Request.body.collect()` silently caps at 16 KB under socktainer's `RegexRouter`.
/// An exec-create payload carries the caller's full environment (`Env`), which routinely
/// exceeds 16 KB for real dev tooling — VS Code Dev Containers' bundled Docker client
/// hits this on a fraction of the exec calls it makes during startup (issue #192),
/// surfacing as `422 Unprocessable Entity` from the truncated/malformed JSON.
///
/// As with `ContainerCreateRouteTests`, these run against a LIVE server (`.running`) on
/// an ephemeral port — the in-memory tester delivers an already-collected body, for which
/// `collect(max:)` ignores the limit, so only a real streamed body exercises the cap.
@Suite("ExecRoute — request body size")
struct ExecCreateRouteBodySizeTests {

    @Test("a >16 KB exec-create body (large Env) is collected, not rejected with 422/413")
    func largeBodyIsAccepted() async throws {
        let env = (0..<300).map { #""SOME_LONG_ENV_VAR_NAME_\#($0)=some_reasonably_long_value_\#($0)""# }
        let payload = #"{"Cmd":["echo","hi"],"Env":[\#(env.joined(separator: ","))]}"#
        #expect(payload.utf8.count > 16_384)

        try await withRunningContainerApp(maxBodySize: "64mb") { app in
            try await app.testing(method: .running(hostname: "127.0.0.1", port: 0)).test(
                .POST, "/v1.51/containers/running-ctr/exec",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(string: payload)
            ) { res async throws in
                #expect(res.status == .created, "large body must be collected and decoded, not 422/413")
                let created = try JSONDecoder().decode(CreateExecResponse.self, from: Data(buffer: res.body))
                await ExecManager.shared.remove(id: created.Id)
            }
        }
    }

    @Test("the configured body cap is still enforced (a body over the limit is 413)")
    func bodyOverCapIsRejected() async throws {
        let payload = #"{"Cmd":["echo","\#(String(repeating: "A", count: 4_096))"]}"#
        try await withRunningContainerApp(maxBodySize: "1kb") { app in
            try await app.testing(method: .running(hostname: "127.0.0.1", port: 0)).test(
                .POST, "/v1.51/containers/running-ctr/exec",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(string: payload)
            ) { res async in
                #expect(res.status == .payloadTooLarge)
            }
        }
    }

    @Test("an empty POST body returns 400, not a crash")
    func emptyBodyIsBadRequest() async throws {
        try await withRunningContainerApp(maxBodySize: "64mb") { app in
            try await app.testing().test(.POST, "/v1.51/containers/running-ctr/exec") { res async in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("a malformed JSON body returns 400, not 500")
    func malformedBodyIsBadRequest() async throws {
        try await withRunningContainerApp(maxBodySize: "64mb") { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/running-ctr/exec",
                headers: ["Content-Type": "application/json"],
                body: ByteBuffer(string: "{ this is not valid json")
            ) { res async in
                #expect(res.status == .badRequest)
            }
        }
    }
}

/// A removal can run to completion, exec purge included, after `createExec` resolved the container but before it
/// stored the exec, leaving a record no later purge reaches. `createExec` therefore looks the instance up again once
/// the exec is stored and requires the same one, still running. These answer that second lookup through the real
/// handler and the real `ExecManager`.
@Suite("ExecRoute — create confirms the container instance after storing the exec")
struct ExecCreateRouteInstanceConfirmationTests {
    private static let createAction = "exec_create: true"

    private static func snapshot(_ nativeId: String, createdAt: String, status: RuntimeStatus) throws -> ContainerSnapshot {
        try makeContainerSnapshot(
            nativeId: nativeId, networks: [],
            labels: [AppleContainerTimestampResolver.legacyCreationTimestampLabel: createdAt], status: status)
    }

    private static func postCreate(
        _ app: Application, reference: String, afterResponse: (TestingHTTPResponse) async throws -> Void
    ) async throws {
        try await app.testing().test(
            .POST, "/v1.51/containers/\(reference)/exec",
            headers: ["Content-Type": "application/json"],
            body: ByteBuffer(string: #"{"Cmd":["true"]}"#),
            afterResponse: afterResponse)
    }

    enum SecondLookup: CaseIterable {
        case vanished
        case replaced
        case stopped
        case threw
    }
    private struct LookupFailed: Error {}

    @Test(
        "an exec is dropped, not returned, when its container is gone, replaced, stopped or unverifiable once it is stored",
        arguments: SecondLookup.allCases)
    func dropsExecWithoutConfirmedInstance(secondLookup: SecondLookup) async throws {
        let nativeId = "exec-create-\(UUID().uuidString.lowercased())"
        let container = try Self.snapshot(nativeId, createdAt: "100", status: .running)
        let hexId = DockerContainerID.hexId(for: container)
        // The same instance after it exited: the Docker ID is unchanged, only the state differs.
        let stopped = try Self.snapshot(nativeId, createdAt: "100", status: .stopped)
        // A new container that reused the name and has not started: the same native ID and a later creation date, so a
        // different Docker ID. It is a missing container whatever its state.
        let replacement = try Self.snapshot(nativeId, createdAt: "200", status: .stopped)
        let replacementHexId = DockerContainerID.hexId(for: replacement)
        // The client's reference is a truncated Docker ID, which a 404 must echo back rather than the native ID.
        let reference = String(hexId.prefix(12))
        // An exec the instance already had. Only the exec this request stored may be dropped: purging the rest is the
        // removal's job, and a lookup that threw says nothing about whether the instance is gone.
        let earlier = await ExecManager.shared.create(
            config: ExecManager.ExecConfig(
                containerId: nativeId, cmd: ["true"], attachStdin: false, attachStdout: true, attachStderr: true, tty: false,
                detach: false, env: [], user: nil, workingDir: nil, containerHexId: hexId))
        defer { Task { await ExecManager.shared.removeAll(forContainerHexId: hexId) } }
        // The instance is running until this request's exec is stored. Only a lookup made after that learns what
        // became of it, so a handler that confirmed the instance before storing the exec would still return it.
        let client = RunningContainerMock { _ in
            guard await ExecManager.shared.ids(forContainerHexId: hexId) != [earlier] else { return container }
            switch secondLookup {
            case .vanished: return nil
            case .replaced: return replacement
            case .stopped: return stopped
            case .threw: throw LookupFailed()
            }
        }
        let expected: (status: HTTPStatus, message: String) =
            switch secondLookup {
            case .vanished, .replaced: (.notFound, "No such container: \(reference)")
            case .stopped: (.conflict, "Container is not running")
            // Neither a match nor a missing container: the lookup's own error.
            case .threw: (.internalServerError, "LookupFailed")
            }

        try await withRunningContainerApp(client: client) { app in
            try await Self.postCreate(app, reference: reference) { res async in
                #expect(res.status == expected.status)
                #expect(res.body.string.contains(expected.message))
            }
            let broadcaster = app.storage[EventBroadcasterKey.self]
            for id in [hexId, replacementHexId] {
                #expect(await broadcaster?.emittedRecently(id: id, action: Self.createAction, within: 60) == false)
            }
        }
        #expect(await ExecManager.shared.ids(forContainerHexId: hexId) == [earlier])
        #expect(await ExecManager.shared.ids(forContainerHexId: replacementHexId).isEmpty)
    }

    @Test(
        "an exec is returned and announced when the same instance is still running once it is stored",
        arguments: ["name", "id", "prefix"])
    func createsExecForConfirmedInstance(referenceForm: String) async throws {
        let nativeId = "exec-create-\(UUID().uuidString.lowercased())"
        let container = try Self.snapshot(nativeId, createdAt: "100", status: .running)
        let hexId = DockerContainerID.hexId(for: container)
        let reference =
            switch referenceForm {
            case "id": hexId
            case "prefix": String(hexId.prefix(12))
            default: nativeId
            }
        defer { Task { await ExecManager.shared.removeAll(forContainerHexId: hexId) } }
        // The client's reference resolves the container until the exec is stored. After that only the native ID does,
        // as exec start looks it up, so a truncated Docker ID resolved a second time would find nothing.
        let client = RunningContainerMock { lookedUp in
            let stored = await !ExecManager.shared.ids(forContainerHexId: hexId).isEmpty
            return lookedUp == (stored ? nativeId : reference) ? container : nil
        }

        try await withRunningContainerApp(client: client) { app in
            try await Self.postCreate(app, reference: reference) { res async throws in
                #expect(res.status == .created)
                let created = try JSONDecoder().decode(CreateExecResponse.self, from: Data(buffer: res.body))
                #expect(await ExecManager.shared.ids(forContainerHexId: hexId) == [created.Id])
                #expect(await ExecManager.shared.get(id: created.Id)?.containerId == nativeId)
            }
            let broadcaster = app.storage[EventBroadcasterKey.self]
            #expect(await broadcaster?.emittedRecently(id: hexId, action: Self.createAction, within: 60) == true)
        }
    }
}

// MARK: - Helpers

private func withRunningContainerApp(
    client: RunningContainerMock = RunningContainerMock(),
    test: @escaping (Application) async throws -> Void
) async throws {
    try await withApp(configure: { _ in }) { app in
        let regexRouter = app.regexRouter(with: app.logger)
        app.setRegexRouter(regexRouter)
        regexRouter.installMiddleware(on: app)
        app.storage[EventBroadcasterKey.self] = EventBroadcaster()
        try app.register(collection: ExecRoute(client: client))
        try await test(app)
    }
}

private func withRunningContainerApp(
    maxBodySize: ByteCount,
    test: @escaping (Application) async throws -> Void
) async throws {
    try await withApp(configure: { app in
        app.middleware.use(ErrorMiddleware.default(environment: app.environment))
        app.routes.defaultMaxBodySize = maxBodySize
    }) { app in
        let regexRouter = app.regexRouter(with: app.logger)
        app.setRegexRouter(regexRouter)
        regexRouter.installMiddleware(on: app)
        app.storage[EventBroadcasterKey.self] = EventBroadcaster()
        try app.register(collection: ExecRoute(client: RunningContainerMock()))
        try await test(app)
    }
}

/// Mock whose getContainer returns a running snapshot, or whatever an injected `lookup` answers, so createExec
/// reaches the request-body validation. It enforces the running state as `ClientContainerService` does.
private struct RunningContainerMock: ClientContainerProtocol {
    var lookup: (@Sendable (String) async throws -> ContainerSnapshot?)?
    private var snapshot: ContainerSnapshot {
        let proc = ProcessConfiguration(
            executable: "/bin/sh", arguments: [], environment: [],
            workingDirectory: "/", terminal: false, user: .id(uid: 0, gid: 0)
        )
        let img = ImageDescription(
            reference: "alpine:latest",
            descriptor: Descriptor(
                mediaType: "application/vnd.oci.image.index.v1+json",
                digest: "sha256:abc", size: 0
            )
        )
        let config = ContainerConfiguration(id: "running-ctr", image: img, process: proc)
        return ContainerSnapshot(configuration: config, status: .running, networks: [])
    }
    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { [snapshot] }
    func getContainer(id: String) async throws -> ContainerSnapshot? {
        guard let lookup else { return snapshot }
        return try await lookup(id)
    }
    func enforceContainerRunning(container: ContainerSnapshot) throws {
        guard container.status == .running else { throw ClientContainerError.notRunning(id: container.id) }
    }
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
