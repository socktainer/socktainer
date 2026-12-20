import ContainerAPIClient
import ContainerResource
import Foundation
import Logging
import Testing
import Vapor
import VaporTesting

@testable import socktainer

@Suite("CommitRoute")
struct CommitRouteTests {
    private static let digest = "sha256:" + String(repeating: "c", count: 64)

    @Test("commits the rootfs as an image with the container's config and returns its ID")
    func commitsContainer() async throws {
        let archive = ExportArchiveClient(exportResult: .success(Data("rootfs".utf8)))
        let images = RecordingImageClient(digest: Self.digest)
        var snapshot = makeProcessSnapshot(executable: "/entry", arguments: ["serve"])
        snapshot.configuration.initProcess.environment = ["A=1"]

        try await withCommitApp(snapshot: snapshot, archive: archive, images: images, imageEntrypoint: ["/entry"]) { app in
            try await app.testing().test(
                .POST, "/v1.51/commit?container=web&repo=example/web&tag=v1&comment=snap&author=me&changes=ENV%20B%3D2"
            ) { res async throws in
                #expect(res.status == .created)
                #expect(try res.content.decode(RESTCommitResponse.self).Id == Self.digest)
            }
        }

        let call = try #require(await images.lastCall)
        #expect(call.repo == "example/web")
        #expect(call.tag == "v1")
        #expect(call.message == "snap")
        #expect(call.author == "me")
        #expect(call.createdBy == "serve")
        #expect(call.config.entrypoint == ["/entry"])
        #expect(call.config.cmd == ["serve"])
        #expect(call.config.env == ["A=1", "B=2"])
        #expect(call.tarExisted)
        let exported = try #require(await archive.lastExportedFile())
        #expect(!FileManager.default.fileExists(atPath: exported.path), "the rootfs tar must be deleted")
    }

    @Test("a request body config overrides the container's config")
    func bodyOverrides() async throws {
        let images = RecordingImageClient(digest: Self.digest)
        let snapshot = makeProcessSnapshot(executable: "/entry", arguments: ["serve"])

        try await withCommitApp(snapshot: snapshot, archive: ExportArchiveClient(exportResult: .success(Data("rootfs".utf8))), images: images, imageEntrypoint: ["/entry"]) { app in
            try await app.testing().test(
                .POST, "/v1.51/commit?container=web",
                beforeRequest: { req in
                    req.headers.contentType = .json
                    req.body = ByteBuffer(string: #"{"Cmd":["debug"],"Labels":{"k":"v"}}"#)
                }
            ) { res async in
                #expect(res.status == .created)
            }
        }

        let call = try #require(await images.lastCall)
        #expect(call.repo == nil)
        #expect(call.config.entrypoint == ["/entry"])
        #expect(call.config.cmd == ["debug"])
        #expect(call.config.labels == ["k": "v"])
    }

    @Test("a string Cmd or Entrypoint in the body is one argument, like moby's StrSlice")
    func stringCmd() async throws {
        let images = RecordingImageClient(digest: Self.digest)
        let snapshot = makeProcessSnapshot(executable: "/bin/sh", arguments: [])

        try await withCommitApp(snapshot: snapshot, archive: ExportArchiveClient(exportResult: .success(Data("rootfs".utf8))), images: images) { app in
            try await app.testing().test(
                .POST, "/v1.51/commit?container=web",
                beforeRequest: { req in
                    req.headers.contentType = .json
                    req.body = ByteBuffer(string: #"{"Entrypoint":"/entry","Cmd":"echo hi"}"#)
                }
            ) { res async in
                #expect(res.status == .created)
            }
        }
        let call = try #require(await images.lastCall)
        #expect(call.config.entrypoint == ["/entry"])
        #expect(call.config.cmd == ["echo hi"])
    }

    @Test("without a body, changes act on the container's config: relative WORKDIR, ENTRYPOINT dropping Cmd")
    func changesActOnContainerConfig() async throws {
        let images = RecordingImageClient(digest: Self.digest)
        var snapshot = makeProcessSnapshot(executable: "/bin/sh", arguments: ["-c", "serve"])
        snapshot.configuration.initProcess.workingDirectory = "/app"

        try await withCommitApp(snapshot: snapshot, archive: ExportArchiveClient(exportResult: .success(Data("rootfs".utf8))), images: images) { app in
            try await app.testing().test(
                .POST, "/v1.51/commit?container=web&changes=WORKDIR%20sub&changes=ENTRYPOINT%20%5B%22%2Fentry%22%5D"
            ) { res async in
                #expect(res.status == .created)
            }
        }
        let call = try #require(await images.lastCall)
        #expect(call.config.workingDir == "/app/sub")
        #expect(call.config.entrypoint == ["/entry"])
        #expect(call.config.cmd == nil)
    }

    @Test("a JSON null body is treated as no config")
    func nullBody() async throws {
        let images = RecordingImageClient(digest: Self.digest)
        let snapshot = makeProcessSnapshot(executable: "/bin/sh", arguments: [])

        try await withCommitApp(snapshot: snapshot, archive: ExportArchiveClient(exportResult: .success(Data("rootfs".utf8))), images: images) { app in
            try await app.testing().test(
                .POST, "/v1.51/commit?container=web",
                beforeRequest: { req in
                    req.headers.contentType = .json
                    req.body = ByteBuffer(string: "null")
                }
            ) { res async in
                #expect(res.status == .created)
            }
        }
        #expect(await images.lastCall?.config.cmd == ["/bin/sh"])
    }

    @Test(
        "a body that sets no Config field leaves the container's config to the changes, like moby",
        arguments: ["{}", #"{"HostConfig":{"Memory":0}}"#])
    func bodyWithoutConfigFields(body: String) async throws {
        let images = RecordingImageClient(digest: Self.digest)
        var snapshot = makeProcessSnapshot(executable: "/bin/sh", arguments: [])
        snapshot.configuration.initProcess.environment = ["A=1"]

        try await withCommitApp(snapshot: snapshot, archive: ExportArchiveClient(exportResult: .success(Data("rootfs".utf8))), images: images) { app in
            try await app.testing().test(
                .POST, "/v1.51/commit?container=web&changes=ENV%20B%3D%24A",
                beforeRequest: { req in
                    req.headers.contentType = .json
                    req.body = ByteBuffer(string: body)
                }
            ) { res async in
                #expect(res.status == .created)
            }
        }
        #expect(await images.lastCall?.config.env == ["A=1", "B=1"])
    }

    @Test(
        "body field names match case-insensitively, in Healthcheck too, like Go's decoder",
        arguments: [
            #"{"cmd":["/bin/echo","hi"]}"#, #"{"env":["X=1"]}"#, #"{"HEALTHCHECK":{"test":["CMD","true"],"retries":3}}"#,
        ])
    func caseInsensitiveBody(body: String) async throws {
        let images = RecordingImageClient(digest: Self.digest)
        let snapshot = makeProcessSnapshot(executable: "/bin/sh", arguments: [])

        try await withCommitApp(snapshot: snapshot, archive: ExportArchiveClient(exportResult: .success(Data("rootfs".utf8))), images: images) { app in
            try await app.testing().test(
                .POST, "/v1.51/commit?container=web",
                beforeRequest: { req in
                    req.headers.contentType = .json
                    req.body = ByteBuffer(string: body)
                }
            ) { res async in
                #expect(res.status == .created)
            }
        }
        let config = try #require(await images.lastCall?.config)
        if body.contains("cmd") {
            #expect(config.cmd == ["/bin/echo", "hi"])
        } else if body.contains("env") {
            #expect(config.env.contains("X=1"))
        } else {
            #expect(config.healthcheck?.Test == ["CMD", "true"])
            #expect(config.healthcheck?.Retries == 3)
        }
    }

    @Test("a commit broadcasts a container 'commit' event and an image 'tag' event like moby")
    func emitsEvent() async throws {
        let snapshot = makeProcessSnapshot(executable: "/bin/sh", arguments: [])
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

        try await withCommitApp(
            snapshot: snapshot, archive: ExportArchiveClient(exportResult: .success(Data("rootfs".utf8))), images: RecordingImageClient(digest: Self.digest),
            broadcaster: broadcaster
        ) { app in
            try await app.testing().test(.POST, "/v1.51/commit?container=web&repo=example/web&comment=snap") { res async in
                #expect(res.status == .created)
            }
        }

        let timeout = Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            captureTask.cancel()
        }
        let events = await captureTask.value
        timeout.cancel()

        let event = events.first { $0.Type == "container" && $0.Action == "commit" }
        let tag = events.first { $0.Type == "image" && $0.Action == "tag" }
        #expect(tag?.Actor.ID == Self.digest)
        #expect(tag?.Actor.Attributes["name"] == "docker.io/example/web:latest")
        #expect(events.first?.Action == "tag", "moby tags before logging the commit")
        #expect(await broadcaster.emittedRecently(id: "docker.io/example/web:latest", action: "pull", within: 60), "the new reference is not a pull")
        #expect(event?.Actor.ID == DockerContainerID.hexId(for: snapshot))
        #expect(event?.Actor.Attributes["imageID"] == Self.digest)
        #expect(event?.Actor.Attributes["imageRef"] == "example/web:latest")
        #expect(event?.Actor.Attributes["comment"] == "snap")
    }

    @Test("a missing container parameter is rejected with 400")
    func missingContainer() async throws {
        let archive = ExportArchiveClient(exportResult: .success(Data("rootfs".utf8)))
        try await withCommitApp(snapshot: nil, archive: archive, images: RecordingImageClient(digest: Self.digest)) { app in
            try await app.testing().test(.POST, "/v1.51/commit") { res async in
                #expect(res.status == .badRequest)
            }
        }
        #expect(await archive.lastExportedFile() == nil)
    }

    @Test("an unknown container returns 404")
    func unknownContainer() async throws {
        try await withCommitApp(snapshot: nil, archive: ExportArchiveClient(exportResult: .success(Data("rootfs".utf8))), images: RecordingImageClient(digest: Self.digest)) {
            app in
            try await app.testing().test(.POST, "/v1.51/commit?container=ghost") { res async in
                #expect(res.status == .notFound)
                #expect(res.body.string.contains("No such container: ghost"))
            }
        }
    }

    @Test("a digest reference in repo is rejected before exporting")
    func digestRepo() async throws {
        let archive = ExportArchiveClient(exportResult: .success(Data("rootfs".utf8)))
        let snapshot = makeProcessSnapshot(executable: "/bin/sh", arguments: [])
        try await withCommitApp(snapshot: snapshot, archive: archive, images: RecordingImageClient(digest: Self.digest)) { app in
            try await app.testing().test(.POST, "/v1.51/commit?container=web&repo=foo@sha256:\(String(repeating: "a", count: 64))") { res async in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains("cannot reference"))
            }
        }
        #expect(await archive.lastExportedFile() == nil)
    }

    @Test("a digest in tag is rejected before exporting")
    func digestTag() async throws {
        let archive = ExportArchiveClient(exportResult: .success(Data("rootfs".utf8)))
        let snapshot = makeProcessSnapshot(executable: "/bin/sh", arguments: [])
        try await withCommitApp(snapshot: snapshot, archive: archive, images: RecordingImageClient(digest: Self.digest)) { app in
            try await app.testing().test(
                .POST, "/v1.51/commit?container=web&repo=example/web&tag=v2@sha256:\(String(repeating: "a", count: 64))"
            ) { res async in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains("cannot reference"))
            }
        }
        #expect(await archive.lastExportedFile() == nil)
    }

    @Test("an unsupported change is rejected before exporting")
    func invalidChange() async throws {
        let archive = ExportArchiveClient(exportResult: .success(Data("rootfs".utf8)))
        let snapshot = makeProcessSnapshot(executable: "/bin/sh", arguments: [])
        try await withCommitApp(snapshot: snapshot, archive: archive, images: RecordingImageClient(digest: Self.digest)) { app in
            try await app.testing().test(.POST, "/v1.51/commit?container=web&changes=HEALTHCHECK%20NONE") { res async in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains("HEALTHCHECK"))
            }
        }
        #expect(await archive.lastExportedFile() == nil)
    }

    @Test("an invalid StopSignal in the body is rejected before exporting")
    func invalidBodyStopSignal() async throws {
        let archive = ExportArchiveClient(exportResult: .success(Data("rootfs".utf8)))
        let snapshot = makeProcessSnapshot(executable: "/bin/sh", arguments: [])
        try await withCommitApp(snapshot: snapshot, archive: archive, images: RecordingImageClient(digest: Self.digest)) { app in
            try await app.testing().test(
                .POST, "/v1.51/commit?container=web",
                beforeRequest: { req in
                    req.headers.contentType = .json
                    req.body = ByteBuffer(string: #"{"StopSignal":"BOGUS"}"#)
                }
            ) { res async in
                #expect(res.status == .badRequest)
            }
        }
        #expect(await archive.lastExportedFile() == nil)
    }

    @Test(
        "a malformed body is rejected with 400 before exporting, like moby's invalid JSON",
        arguments: [#"{"Env":"#, #"{"Env":"A=1"}"#, "{} {}", "[]", "nope"])
    func malformedBody(body: String) async throws {
        let archive = ExportArchiveClient(exportResult: .success(Data("rootfs".utf8)))
        let snapshot = makeProcessSnapshot(executable: "/bin/sh", arguments: [])
        try await withCommitApp(snapshot: snapshot, archive: archive, images: RecordingImageClient(digest: Self.digest)) { app in
            try await app.testing().test(
                .POST, "/v1.51/commit?container=web",
                beforeRequest: { req in
                    req.headers.contentType = .json
                    req.body = ByteBuffer(string: body)
                }
            ) { res async in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains("invalid JSON"))
            }
        }
        #expect(await archive.lastExportedFile() == nil)
    }

    @Test("a malformed body is rejected before the container is looked up, like moby")
    func malformedBodyBeforeLookup() async throws {
        try await withCommitApp(snapshot: nil, archive: ExportArchiveClient(exportResult: .success(Data("rootfs".utf8))), images: RecordingImageClient(digest: Self.digest)) {
            app in
            try await app.testing().test(
                .POST, "/v1.51/commit?container=ghost",
                beforeRequest: { req in
                    req.headers.contentType = .json
                    req.body = ByteBuffer(string: "{")
                }
            ) { res async in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("a blank body is no config: Go's decoder reports EOF, which moby ignores")
    func blankBody() async throws {
        let images = RecordingImageClient(digest: Self.digest)
        let snapshot = makeProcessSnapshot(executable: "/bin/sh", arguments: [])
        try await withCommitApp(snapshot: snapshot, archive: ExportArchiveClient(exportResult: .success(Data("rootfs".utf8))), images: images) { app in
            try await app.testing().test(
                .POST, "/v1.51/commit?container=web",
                beforeRequest: { req in
                    req.headers.contentType = .json
                    req.body = ByteBuffer(string: " \r\n\t")
                }
            ) { res async in
                #expect(res.status == .created)
            }
        }
        #expect(await images.lastCall?.config.cmd == ["/bin/sh"])
    }

    @Test("an export failure returns 500 with the cause")
    func exportFailure() async throws {
        let archive = ExportArchiveClient(exportResult: .failure(.operationFailed(message: "corrupted superblock")))
        let snapshot = makeProcessSnapshot(executable: "/bin/sh", arguments: [])
        try await withCommitApp(snapshot: snapshot, archive: archive, images: RecordingImageClient(digest: Self.digest)) { app in
            try await app.testing().test(.POST, "/v1.51/commit?container=web") { res async in
                #expect(res.status == .internalServerError)
                #expect(res.body.string.contains("corrupted superblock"))
            }
        }
    }

    @Test("an image store failure returns 500 and still deletes the rootfs tar")
    func importFailure() async throws {
        let archive = ExportArchiveClient(exportResult: .success(Data("rootfs".utf8)))
        let snapshot = makeProcessSnapshot(executable: "/bin/sh", arguments: [])
        try await withCommitApp(snapshot: snapshot, archive: archive, images: RecordingImageClient(digest: nil)) { app in
            try await app.testing().test(.POST, "/v1.51/commit?container=web") { res async in
                #expect(res.status == .internalServerError)
                #expect(res.body.string.contains("Error committing container web"))
            }
        }
        let exported = try #require(await archive.lastExportedFile())
        #expect(!FileManager.default.fileExists(atPath: exported.path))
    }
}

// MARK: - Helpers

private func withCommitApp(
    snapshot: ContainerSnapshot?,
    archive: ExportArchiveClient,
    images: RecordingImageClient,
    imageEntrypoint: [String]? = nil,
    broadcaster: EventBroadcaster? = nil,
    test: @escaping (Application) async throws -> Void
) async throws {
    try await withApp(configure: { _ in }) { app in
        let regexRouter = app.regexRouter(with: app.logger)
        app.setRegexRouter(regexRouter)
        regexRouter.installMiddleware(on: app)
        app.storage[AppleContainerAppSupportUrlKey.self] = FileManager.default.temporaryDirectory
        if let broadcaster {
            app.storage[EventBroadcasterKey.self] = broadcaster
        }
        try app.register(
            collection: CommitRoute(
                containerClient: StaticSnapshotClientMock(snapshot: snapshot),
                archiveClient: archive,
                imageClient: images,
                sourceImage: { _, _ in .init(entrypoint: imageEntrypoint) }
            ))
        try await test(app)
    }
}
