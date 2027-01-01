import ContainerAPIClient
import ContainerResource
import Foundation
import Synchronization
import Testing
import Vapor
import VaporTesting

@testable import socktainer

@Suite("ContainerArchiveRoute")
struct ContainerArchiveRouteTests {

    @Test("GET returns the tar body with the path-stat header")
    func getReturnsTarAndStatHeader() async throws {
        let archive = FakeArchiveClient(
            getResult: .success(
                (
                    Data("fake-tar".utf8),
                    PathStat(name: "passwd", size: 19, mode: 0o644, mtime: "2026-01-01T00:00:00Z", linkTarget: "")
                )))
        let snapshot = try makeContainerSnapshot(nativeId: "web", ip: "192.168.65.2", network: "bridge", labels: [:], status: .stopped)

        try await withArchiveApp(snapshot: snapshot, archive: archive) { app in
            try await app.testing().test(.GET, "/v1.51/containers/web/archive?path=/etc/passwd") { res async in
                #expect(res.status == .ok)
                #expect(res.headers.contentType == HTTPMediaType(type: "application", subType: "x-tar"))
                #expect(res.headers.first(name: "X-Docker-Container-Path-Stat") != nil)
                #expect(Data(buffer: res.body) == Data("fake-tar".utf8))
            }
        }
    }

    @Test("HEAD returns only the path-stat header with an empty body")
    func headReturnsStatHeaderOnly() async throws {
        let archive = FakeArchiveClient(
            getResult: .success(
                (
                    Data("fake-tar".utf8),
                    PathStat(name: "passwd", size: 19, mode: 0o644, mtime: "2026-01-01T00:00:00Z", linkTarget: "")
                )))
        let snapshot = try makeContainerSnapshot(nativeId: "web", ip: "192.168.65.2", network: "bridge", labels: [:], status: .stopped)

        try await withArchiveApp(snapshot: snapshot, archive: archive) { app in
            try await app.testing().test(.HEAD, "/v1.51/containers/web/archive?path=/etc/passwd") { res async in
                #expect(res.status == .ok)
                #expect(res.headers.first(name: "X-Docker-Container-Path-Stat") != nil)
                #expect(res.body.readableBytes == 0)
            }
        }
    }

    @Test("GET on an unknown container returns 404")
    func unknownContainer() async throws {
        let archive = FakeArchiveClient(
            getResult: .success(
                (
                    Data("fake-tar".utf8),
                    PathStat(name: "passwd", size: 19, mode: 0o644, mtime: "2026-01-01T00:00:00Z", linkTarget: "")
                )))

        try await withArchiveApp(snapshot: nil, archive: archive) { app in
            try await app.testing().test(.GET, "/v1.51/containers/ghost/archive?path=/etc/passwd") { res async in
                #expect(res.status == .notFound)
            }
        }
    }

    @Test("a missing path in the container maps to 404")
    func missingPath() async throws {
        let archive = FakeArchiveClient(getResult: .failure(.pathNotFound(path: "/nonexistent")))
        let snapshot = try makeContainerSnapshot(nativeId: "web", ip: "192.168.65.2", network: "bridge", labels: [:], status: .stopped)

        try await withArchiveApp(snapshot: snapshot, archive: archive) { app in
            try await app.testing().test(.GET, "/v1.51/containers/web/archive?path=/nonexistent") { res async in
                #expect(res.status == .notFound)
            }
        }
    }

    @Test("a missing rootfs maps to 404")
    func missingRootfs() async throws {
        let archive = FakeArchiveClient(getResult: .failure(.rootfsNotFound(id: "web")))
        let snapshot = try makeContainerSnapshot(nativeId: "web", ip: "192.168.65.2", network: "bridge", labels: [:], status: .stopped)

        try await withArchiveApp(snapshot: snapshot, archive: archive) { app in
            try await app.testing().test(.GET, "/v1.51/containers/web/archive?path=/etc/passwd") { res async in
                #expect(res.status == .notFound)
            }
        }
    }

    @Test("an unexpected archive failure maps to 500")
    func unexpectedFailure() async throws {
        let archive = FakeArchiveClient(getResult: .failure(.operationFailed(message: "corrupted filesystem")))
        let snapshot = try makeContainerSnapshot(nativeId: "web", ip: "192.168.65.2", network: "bridge", labels: [:], status: .stopped)

        try await withArchiveApp(snapshot: snapshot, archive: archive) { app in
            try await app.testing().test(.GET, "/v1.51/containers/web/archive?path=/etc/passwd") { res async in
                #expect(res.status == .internalServerError)
            }
        }
    }

    @Test("a corrupt uploaded archive maps to 400")
    func corruptUpload() async throws {
        let archive = FakeArchiveClient(
            getResult: .failure(.operationFailed(message: "not under test")),
            putError: .invalidArchive(reason: "truncated gzip input"))
        let snapshot = try makeContainerSnapshot(nativeId: "web", ip: "192.168.65.2", network: "bridge", labels: [:], status: .running)

        try await withArchiveApp(snapshot: snapshot, archive: archive) { app in
            try await app.testing().test(
                .PUT, "/v1.51/containers/web/archive?path=/tmp",
                beforeRequest: { req in req.body = ByteBuffer(bytes: [0x1f, 0x8b, 0x08, 0x00]) }
            ) { res async in
                #expect(res.status == .badRequest)
            }
        }
    }
}

@Suite("PUT archive — one change of a stopped container's filesystem at a time")
struct ContainerArchiveExclusionTests {
    private func put(_ id: String, _ client: StaticSnapshotClientMock, _ recorder: CopyRecorder) -> Task<HTTPStatus?, any Error> {
        let archive = FakeArchiveClient(getResult: .failure(.operationFailed(message: "not under test")), onPut: recorder.record)
        return Task {
            var status: HTTPStatus?
            try await withArchiveApp(client: client, archive: archive) { app in
                try await app.testing().test(
                    .PUT, "/v1.51/containers/\(id)/archive?path=/tmp", beforeRequest: { $0.body = ByteBuffer(string: "tar") }
                ) { res async in status = res.status }
            }
            return status
        }
    }

    /// A copy that came while a start was under way, which left the container as `after`.
    private func putDuringStart(
        _ id: String, _ client: StaticSnapshotClientMock, _ recorder: CopyRecorder, after: ContainerSnapshot?
    ) async -> Task<HTTPStatus?, any Error> {
        await ContainerLifecycleGate.shared.serialized(id: id) {
            let copy = put(id, client, recorder)
            _ = try? await pollUntil(timeoutSeconds: 30) { await ContainerLifecycleGate.shared.waiting(id: id) > 0 }
            await client.set(after)
            return copy
        }
    }

    private func snapshot(_ id: String, _ status: RuntimeStatus = .stopped) throws -> ContainerSnapshot {
        try makeContainerSnapshot(nativeId: id, networks: [], labels: [:], status: status)
    }

    @Test("a copy waits for a start under way, and then goes through the running container")
    func waitsForStart() async throws {
        let id = "cp-start-\(UUID().uuidString.lowercased())"
        let client = StaticSnapshotClientMock(snapshot: try snapshot(id))
        let recorder = CopyRecorder()

        let copy = await putDuringStart(id, client, recorder, after: try snapshot(id, .running))

        #expect(try await copy.value == .ok)
        #expect(recorder.copies == [.running])
    }

    @Test("a copy into a container deleted, or replaced under its name, while it waited is a 404", arguments: [true, false])
    func deletedMeanwhile(replaced: Bool) async throws {
        let id = "cp-gone-\(UUID().uuidString.lowercased())"
        let client = StaticSnapshotClientMock(snapshot: try snapshot(id))
        let recorder = CopyRecorder()

        let copy = await putDuringStart(id, client, recorder, after: replaced ? try snapshot("\(id)-other") : nil)

        #expect(try await copy.value == .notFound)
        #expect(recorder.copies.isEmpty)
    }

    @Test("a start, a delete and a second copy wait for a copy under way")
    func othersWaitForCopy() async throws {
        let id = "cp-busy-\(UUID().uuidString.lowercased())"
        let client = StaticSnapshotClientMock(snapshot: try snapshot(id))
        let recorder = CopyRecorder(blocking: true)
        defer { recorder.release() }

        let first = put(id, client, recorder)
        try #require(try await pollUntil(timeoutSeconds: 30) { recorder.copies.count == 1 })
        let start = Task { await ContainerLifecycleGate.shared.serialized(id: id) { recorder.finished } }
        let finishedAtDelete = Mutex(0)
        let delete = Task {
            try await ClientContainerService.deleteNative(nativeId: id) { finishedAtDelete.withLock { $0 = recorder.finished } }
        }
        let second = put(id, client, recorder)
        #expect(
            try await pollUntil(timeoutSeconds: 30) {
                let waiting = await ContainerLifecycleGate.shared.waiting(id: id)
                let deleting = await ContainerLifecycleGate.files.waiting(id: id)
                return waiting == 2 && deleting == 1
            })
        #expect(recorder.copies.count == 1)

        recorder.release()
        #expect(await start.value > 0)
        try await delete.value
        #expect(finishedAtDelete.withLock { $0 } > 0)
        #expect(try await first.value == .ok)
        #expect(try await second.value == .ok)
    }

    @Test("a copy into a container that is stopping waits until it has stopped")
    func waitsForStop() async throws {
        let id = "cp-stopping-\(UUID().uuidString.lowercased())"
        // The route looks it up once before the first try, and again in each.
        let client = StaticSnapshotClientMock(snapshot: try snapshot(id), stoppingGets: 3)
        let recorder = CopyRecorder()

        #expect(try await put(id, client, recorder).value == .ok)
        #expect(recorder.copies == [.stopped])
    }

    @Test("a delete that waited is refused if the container is gone by then, or another one has its name")
    func deleteAfterWait() async throws {
        let container = try snapshot("web")
        let hexId = DockerContainerID.hexId(for: container)
        func check(hexId: String, _ lookup: () throws -> ContainerSnapshot?) async -> Bool {
            do {
                try await ClientContainerService.requireStillThere(nativeId: "web", hexId: hexId) { try lookup() }
                return true
            } catch {
                // Not `notFound`, for which the route reports the container destroyed.
                guard case ClientContainerError.removedMeanwhile = error else {
                    Issue.record(error)
                    return false
                }
                return false
            }
        }

        #expect(await check(hexId: hexId) { container })
        #expect(await !check(hexId: hexId) { nil })
        #expect(await !check(hexId: hexId) { throw ClientContainerError.ambiguousId(reference: "web", matches: []) })
        #expect(await !check(hexId: "an earlier one's") { container })
    }
}

// MARK: - Helpers

/// Records the state each copy found the container in, and holds copies until `release` if `blocking`.
private final class CopyRecorder: Sendable {
    private let state: Mutex<(copies: [RuntimeStatus], finished: Int, blocked: Bool)>

    init(blocking: Bool = false) { state = Mutex(([], 0, blocking)) }

    var copies: [RuntimeStatus] { state.withLock { $0.copies } }
    var finished: Int { state.withLock { $0.finished } }

    func release() { state.withLock { $0.blocked = false } }

    @Sendable func record(_ container: ContainerSnapshot) async throws {
        state.withLock { $0.copies.append(container.status) }
        _ = try await pollUntil(timeoutSeconds: 60) { !state.withLock { $0.blocked } }
        state.withLock { $0.finished += 1 }
    }
}

private func withArchiveApp(
    snapshot: ContainerSnapshot?,
    archive: FakeArchiveClient,
    test: @escaping (Application) async throws -> Void
) async throws {
    try await withArchiveApp(client: StaticSnapshotClientMock(snapshot: snapshot), archive: archive, test: test)
}

private func withArchiveApp(
    client: any ClientContainerProtocol,
    archive: FakeArchiveClient,
    test: @escaping (Application) async throws -> Void
) async throws {
    try await withApp(configure: { _ in }) { app in
        let regexRouter = app.regexRouter(with: app.logger)
        app.setRegexRouter(regexRouter)
        regexRouter.installMiddleware(on: app)
        app.storage[EventBroadcasterKey.self] = EventBroadcaster()
        try app.register(collection: ContainerArchiveRoute(containerClient: client, archiveClient: archive))
        try await test(app)
    }
}

private struct FakeArchiveClient: ClientArchiveProtocol {
    var getResult: Result<(tarData: Data, stat: PathStat), ClientArchiveError>
    var putError: ClientArchiveError? = nil
    var onPut: @Sendable (ContainerSnapshot) async throws -> Void = { _ in }

    func getRootfsPath(containerId: String) -> URL {
        URL(fileURLWithPath: "/nonexistent/rootfs.ext4")
    }

    func getArchive(container: ContainerSnapshot, path: String) async throws -> (tarData: Data, stat: PathStat) {
        if case .failure(let error) = getResult { throw error }
        if case .success(let value) = getResult { return value }
        throw ClientArchiveError.operationFailed(message: "unreachable")
    }

    func statPath(container: ContainerSnapshot, path: String) async throws -> PathStat {
        if case .failure(let error) = getResult { throw error }
        if case .success(let value) = getResult { return value.stat }
        throw ClientArchiveError.operationFailed(message: "unreachable")
    }

    func putArchive(container: ContainerSnapshot, path: String, tarPath: URL, noOverwriteDirNonDir: Bool) async throws {
        if let putError { throw putError }
        try await onPut(container)
    }

    func exportRootfs(container: ContainerSnapshot) async throws -> URL {
        throw ClientArchiveError.operationFailed(message: "not under test")
    }
}
