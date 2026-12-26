import ContainerAPIClient
import Foundation
import Logging
import Testing
import Vapor
import VaporTesting

@testable import socktainer

/// moby validates `repo`/`tag` (`httputils.RepoTagReference`) before the layer reader
/// is even constructed (api/server/router/image/image_routes.go's `postImagesCreate`),
/// so a digest reference is rejected without reading the request body at all.
@Suite("ImageCreateRoute — docker import fail-fast")
struct ImageCreateImportRouteTests {

    @Test("a digest reference in repo is rejected without the body ever being read")
    func digestReferenceRejectedBeforeBodyIsRead() async throws {
        let client = RecordingImageClient(digest: "sha256:" + String(repeating: "b", count: 64))

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[AppleContainerAppSupportUrlKey.self] = FileManager.default.temporaryDirectory
            try app.register(collection: ImageCreateRoute(client: client))

            let hugeGarbageBody = ByteBuffer(repeating: 0xFF, count: 10_000_000)
            try await app.testing().test(
                .POST, "/v1.51/images/create?fromSrc=-&repo=foo@sha256:\(String(repeating: "a", count: 64))",
                body: hugeGarbageBody
            ) { res async in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains("cannot reference"))
            }
        }

        #expect(await client.lastCall == nil, "importImage must not run when repo is a digest reference")
    }

    @Test("a digest in tag is rejected without the body ever being read")
    func digestTagRejectedBeforeBodyIsRead() async throws {
        let client = RecordingImageClient(digest: "sha256:" + String(repeating: "b", count: 64))

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[AppleContainerAppSupportUrlKey.self] = FileManager.default.temporaryDirectory
            try app.register(collection: ImageCreateRoute(client: client))

            let hugeGarbageBody = ByteBuffer(repeating: 0xFF, count: 10_000_000)
            try await app.testing().test(
                .POST, "/v1.51/images/create?fromSrc=-&repo=foo&tag=v2@sha256:\(String(repeating: "a", count: 64))",
                body: hugeGarbageBody
            ) { res async in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains("cannot reference"))
            }
        }

        #expect(await client.lastCall == nil, "importImage must not run when tag carries a digest")
    }

    @Test("a malformed (non-digest) reference in repo is also rejected without the body ever being read")
    func malformedReferenceRejectedBeforeBodyIsRead() async throws {
        let client = RecordingImageClient(digest: "sha256:" + String(repeating: "b", count: 64))

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[AppleContainerAppSupportUrlKey.self] = FileManager.default.temporaryDirectory
            try app.register(collection: ImageCreateRoute(client: client))

            // "UPPERCASE" fails Reference.parse's path grammar (lowercase alnum
            // only) — a malformed reference the old digest-only check would not
            // have caught before reading the body.
            let hugeGarbageBody = ByteBuffer(repeating: 0xFF, count: 10_000_000)
            try await app.testing().test(
                .POST, "/v1.51/images/create?fromSrc=-&repo=UPPERCASE",
                body: hugeGarbageBody
            ) { res async in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains("invalid reference format"))
            }
        }

        #expect(await client.lastCall == nil, "importImage must not run when repo is malformed")
    }

    @Test("an unsupported change is rejected without the body ever being read")
    func invalidChangeRejectedBeforeBodyIsRead() async throws {
        let client = RecordingImageClient(digest: "sha256:" + String(repeating: "b", count: 64))

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[AppleContainerAppSupportUrlKey.self] = FileManager.default.temporaryDirectory
            try app.register(collection: ImageCreateRoute(client: client))

            try await app.testing().test(
                .POST, "/v1.51/images/create?fromSrc=-&repo=foo&changes=HEALTHCHECK%20NONE",
                body: ByteBuffer(repeating: 0xFF, count: 10_000_000)
            ) { res async in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains("HEALTHCHECK"))
            }
        }

        #expect(await client.lastCall == nil, "importImage must not run when a change is invalid")
    }

    @Test("an import with a repo emits image tag then import, and marks the reference as not pulled")
    func importWithRepoEmitsTagThenImport() async throws {
        let digest = "sha256:" + String(repeating: "b", count: 64)
        let client = RecordingImageClient(digest: digest)
        let broadcaster = EventBroadcaster()
        let stream = await broadcaster.stream()
        let captureTask = Task<[DockerEvent], Never> {
            var events: [DockerEvent] = []
            for await event in stream {
                events.append(event)
                if events.count == 2 { break }
            }
            return events
        }

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[AppleContainerAppSupportUrlKey.self] = FileManager.default.temporaryDirectory
            app.storage[EventBroadcasterKey.self] = broadcaster
            try app.register(collection: ImageCreateRoute(client: client))

            try await app.testing().test(.POST, "/v1.51/images/create?fromSrc=-&repo=example/x&tag=1", body: ByteBuffer(string: "tar")) { res async in
                #expect(res.status == .ok)
            }
        }

        let timeout = Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            captureTask.cancel()
        }
        let events = await captureTask.value
        timeout.cancel()

        #expect(events.map(\.Action) == ["tag", "import"])
        #expect(events.first?.Actor.Attributes["name"] == "docker.io/example/x:1")
        #expect(await broadcaster.emittedRecently(id: "docker.io/example/x:1", action: "pull", within: 60))
    }
}
