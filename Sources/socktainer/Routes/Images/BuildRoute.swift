import ContainerAPIClient
import ContainerBuild
import ContainerImagesServiceClient
import ContainerPersistence
import Containerization
import ContainerizationError
import ContainerizationOCI
import ContainerizationOS
import DataCompression
import Foundation
import NIO
import TerminalProgress
import Vapor

struct BuildRoute: RouteCollection {

    let client: ClientContainerProtocol
    let builderClient: ClientBuilderProtocol
    let systemConfig: ContainerSystemConfig

    init(client: ClientContainerProtocol, builderClient: ClientBuilderProtocol, systemConfig: ContainerSystemConfig) {
        self.client = client
        self.builderClient = builderClient
        self.systemConfig = systemConfig
    }

    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(.POST, pattern: "/build", use: BuildRoute.handler(client: client, builderClient: builderClient, systemConfig: systemConfig))

    }

}

struct RESTBuildQuery: Vapor.Content {
    var dockerfile: String?
    var t: String?  // tag
    var extrahosts: String?  // path to extra hosts file
    var remote: String?  // remote URL to build context
    var q: Bool?  // quiet
    var nocache: Bool?  // no cache
    var cachefrom: String?  // cache from
    var pull: String?
    var rm: Bool?  // remove intermediate containers
    var forcerm: Bool?  // always remove intermediate containers
    var memory: Int?  // memory limit in bytes
    var memswap: Int?  // total memory (memory + swap); -1 to disable swap
    var cpushares: Int?  // CPU shares (relative weight)
    var cpusetcpus: String?  // CPUs in which to allow execution
    var cpuperiod: Int?  // limit CPU CFS period
    var cpuquota: Int?  // limit CPU CFS quota
    var buildargs: String?  // build arguments
    var shmsize: Int?  // size of /dev/shm in bytes
    var squash: Bool?  // squash the resulting image
    var labels: String?  // labels to set on the image
    var networkmode: String?  // networking mode for the RUN instructions during build
    var platform: String?  // target platform for build
    var target: String?  // target stage to build
    var outputs: String?  // output destination
    var version: String?  // API version

    init() {
        self.dockerfile = "Dockerfile"
        self.q = false
        self.nocache = false
        self.rm = true
        self.forcerm = false
        self.platform = "linux/arm64"
        self.target = ""
        self.outputs = ""
        self.version = "1"
    }
}

extension BuildRoute {
    /// Parses a Docker API build query parameter (`buildargs` or `labels`).
    ///
    /// The Docker Engine API sends these as a JSON-encoded `{"KEY":"VALUE"}` map.
    /// Returns `["KEY=VALUE", ...]` strings suitable for passing to BuildKit.
    static func parseBuildQueryParam(_ value: String?) -> [String] {
        guard let value,
            let data = value.data(using: .utf8),
            let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String]
        else { return [] }
        return dict.map { "\($0.key)=\($0.value)" }
    }

    /// `parseBuildQueryParam`, refusing a value that is not a JSON object with 400 and moby's
    /// wording (`what`: "build args", "labels"), so a mistyped parameter does not start a build
    /// without its arguments. A null value, which Docker allows for a build argument taken from
    /// the environment, is left out.
    static func validatedBuildQueryParam(_ value: String?, what: String) throws -> [String] {
        guard let value, !value.isEmpty else { return [] }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: Data(value.utf8))
        } catch {
            throw Abort(.badRequest, reason: "error reading \(what): \(error.localizedDescription)")
        }
        guard let dict = object as? [String: Any], dict.values.allSatisfy({ $0 is String || $0 is NSNull }) else {
            throw Abort(.badRequest, reason: "error reading \(what): expected a JSON object of strings")
        }
        return dict.compactMap { key, value in (value as? String).map { "\(key)=\($0)" } }
    }

    /// Appends a zero-filled end-of-archive terminator to a received build
    /// context tar so libarchive accepts contexts that omit the trailing
    /// block padding (notably `docker compose build` with the classic builder).
    /// For a gzip-compressed context a second gzip member of zeros is appended
    /// (gzip streams concatenate, so the inflated output gains the missing
    /// padding); for a plain tar, raw zero bytes are appended.
    static func appendTarTerminator(to tarPath: URL) throws {
        let handle = try FileHandle(forReadingFrom: tarPath)
        let magic = try handle.read(upToCount: 2)
        try handle.close()

        let zeros = Data(count: 4096)
        // `gzip()` of a fixed in-memory buffer is infallible.
        let isGzip = magic == Data([0x1f, 0x8b])
        let terminator = isGzip ? zeros.gzip()! : zeros

        let writeHandle = try FileHandle(forWritingTo: tarPath)
        defer { try? writeHandle.close() }
        try writeHandle.seekToEnd()
        try writeHandle.write(contentsOf: terminator)
    }

    /// Writes the request body (the build context tar) to `tarPath` and returns
    /// the number of bytes written; 0 means no context was supplied.
    ///
    /// The body is read unconditionally rather than gated on
    /// `Transfer-Encoding: chunked`: routes registered through `RegexRouter`
    /// receive a streamed body over a real socket, so a plain `Content-Length`
    /// upload (Docker Python SDK) also has `req.body.data == nil` (issue #415).
    static func receiveBuildContext(_ req: Request, into tarPath: URL) async throws -> Int {
        var fileHandle: FileHandle?
        var totalBytesWritten = 0

        do {
            FileManager.default.createFile(atPath: tarPath.path, contents: nil)
            fileHandle = try FileHandle(forWritingTo: tarPath)

            // Stream the body directly to the tar file without loading into memory
            if let bodyData = req.body.data {
                let data = Data(buffer: bodyData)
                try fileHandle?.write(contentsOf: data)
                totalBytesWritten = data.count
            } else {
                for try await var chunk in req.body {
                    guard let data = chunk.readData(length: chunk.readableBytes) else {
                        continue
                    }
                    try fileHandle?.write(contentsOf: data)
                    totalBytesWritten += data.count
                }
            }

            try fileHandle?.synchronize()
            try fileHandle?.close()
            fileHandle = nil
        } catch {
            // Clean up file handle and partial tar file on error
            try? fileHandle?.close()
            try? FileManager.default.removeItem(at: tarPath)
            req.logger.error("Failed to stream body to tar file: \(error)")
            throw Abort(.badRequest, reason: "Failed to process request body: \(error.localizedDescription)")
        }
        return totalBytesWritten
    }

    /// Receives the build context into `tempContextDir` and extracts it, returning
    /// the directory to build from, or `"."` when no context was supplied. In that
    /// case, and on error, `tempContextDir` is removed before returning.
    static func prepareBuildContext(_ req: Request, in tempContextDir: URL) async throws -> String {
        do {
            // Create temporary directory for build context
            try FileManager.default.createDirectory(at: tempContextDir, withIntermediateDirectories: true, attributes: nil)

            // Write the body data to a temporary tar file using streaming
            let tarPath = tempContextDir.appendingPathComponent("context.tar")
            let totalBytesWritten = try await Self.receiveBuildContext(req, into: tarPath)

            guard totalBytesWritten > 0 else {
                req.logger.warning("No data received in request body")
                // "." skips the response-side cleanup, so drop the empty tar now.
                try? FileManager.default.removeItem(at: tempContextDir)
                return "."
            }
            guard FileManager.default.fileExists(atPath: tarPath.path),
                let fileAttributes = try? FileManager.default.attributesOfItem(atPath: tarPath.path),
                let fileSize = fileAttributes[.size] as? Int64,
                fileSize > 0
            else {
                req.logger.error("Tar file is missing or empty after writing \(totalBytesWritten) bytes")
                throw Abort(.badRequest, reason: "Failed to write tar archive to disk")
            }

            // `docker compose build` (classic builder) streams a build
            // context whose final tar entry is not padded out to a 512-byte
            // block and which omits the end-of-archive marker. The Docker
            // daemon's Go tar reader tolerates this, but libarchive treats
            // the short final block as a truncated archive and aborts
            // extraction. Append a terminator of zero bytes so the last
            // entry's block is completed and a valid end-of-archive marker
            // is present. Trailing zeros after a well-formed archive are
            // ignored, so this is safe for already-terminated contexts too.
            try Self.appendTarTerminator(to: tarPath)

            // Extract the tar archive
            let extractDir = tempContextDir.appendingPathComponent("context")
            try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true, attributes: nil)

            do {
                try ArchiveUtility.extract(tarPath: tarPath, to: extractDir)
            } catch {
                req.logger.error("Tar extraction failed: \(error)")

                throw Abort(.badRequest, reason: "Failed to extract tar archive: \(error.localizedDescription)")
            }
            return extractDir.path
        } catch {
            // Clean up on error
            try? FileManager.default.removeItem(at: tempContextDir)
            throw error
        }
    }

    /// `Error.localizedDescription` only produces a useful message for types that
    /// bridge to `NSError` or explicitly conform to `LocalizedError` — most
    /// Swift-native errors this route can throw don't. Notably, a failed BuildKit
    /// step surfaces as `GRPCCore.RPCError`, which carries the real failure reason in
    /// `.message`/`.code` and has its own `description`, but `.localizedDescription`
    /// on it ignores that and falls back to a generic, useless
    /// "The operation couldn't be completed. (GRPCCore.RPCError error 1.)" — so a
    /// real `RUN` step failure reached the client as that instead of the actual
    /// command and exit code (issue #386).
    ///
    /// Note `error is CustomStringConvertible` is **not** a usable way to detect
    /// "this type has a real custom description" here: on Darwin, any concrete
    /// `Error` bridges to `NSError`, which satisfies that check regardless of the
    /// concrete type — the compiler will flag it as an always-true test. So the
    /// three known shapes are handled explicitly instead of by a generic runtime
    /// probe:
    ///
    /// - `ContainerizationError` conforms to both `CustomStringConvertible` and
    ///   `LocalizedError`, and its two descriptions differ: `.description` includes
    ///   its `.code`, `.errorDescription` doesn't. Special-cased first so its
    ///   existing (richer) message format doesn't regress.
    /// - A plain `LocalizedError` — `RPCError` isn't one, but nothing guarantees
    ///   every error this route can throw won't be — is checked next, since
    ///   `errorDescription` is the type's own explicit, semantic "here is my
    ///   message" API and should win over an accidental Mirror-based default.
    /// - Everything else, including `RPCError`, falls through to plain string
    ///   interpolation, which calls a type's own `description` when it explicitly
    ///   conforms to `CustomStringConvertible` (`RPCError` does) — fixing the
    ///   original #386 gap without depending on the unreliable runtime check above.
    /// The closing events of a successful build, shaped like moby's classic builder.
    /// docker-py's `images.build()` takes the image ID from `Successfully built <id>`
    /// (or a `sha256:<id>` stream) and the Docker CLI from `aux.ID`; without a hex ID
    /// docker-py raises `BuildError` even though the build succeeded (#414).
    ///
    /// A quiet build (`q`) closes with nothing but the full image ID, as moby does: the
    /// Docker CLI prints the stream as it comes, so `docker build -q` outputs just the ID.
    static func completionEvents(imageID: String?, tag: String?, quiet: Bool = false) -> [[String: Any]] {
        if quiet {
            return imageID.map { [["stream": "\($0)\n"]] } ?? []
        }
        let tagged: [[String: Any]] = tag.map { [["stream": "Successfully tagged \($0)\n"]] } ?? []
        guard let imageID else { return tagged }
        let shortID = String(imageID.dropFirst("sha256:".count).prefix(12))
        return [["aux": ["ID": imageID]], ["stream": "Successfully built \(shortID)\n"]] + tagged
    }

    /// The name the builder tags the image with, and so the store key it loads under: the canonical
    /// form of the requested tag, or a throwaway name for an untagged build. The builder shim also
    /// copies it into the `com.apple.containerization.image.name` annotation that `ClientImage.get`
    /// matches first, so a short name here would shadow later builds of the same tag.
    static func buildImageName(targetImageName: String?, buildID: String, systemConfig: ContainerSystemConfig) throws -> String {
        try ImageReferenceCanonicalizer.canonical(
            targetImageName ?? "socktainer-untagged-build:\(buildID.lowercased())", containerSystemConfig: systemConfig)
    }

    /// The builder's configuration for a build. It is never quiet, whatever the request's
    /// `q`: in quiet mode apple/container's `BuildStdio` drops the builder's output without
    /// answering it, and the builder waits for that answer, so any build that produces
    /// output (a `RUN` step) hangs (apple/container#2387). The builder writes its output to
    /// `terminal`, or to the daemon's stderr without one.
    static func buildConfig(
        buildID: String,
        buildArgs: [String],
        contextDir: String,
        dockerfile: Data,
        labels: [String],
        noCache: Bool,
        platforms: [Platform],
        terminal: ContainerizationOS.Terminal? = nil,
        tag: String,
        target: String,
        exports: [Builder.BuildExport],
        pull: Bool,
        systemConfig: ContainerSystemConfig
    ) -> ContainerBuild.Builder.BuildConfig {
        ContainerBuild.Builder.BuildConfig(
            buildID: buildID,
            contentStore: RemoteContentStoreClient(),
            buildArgs: buildArgs,
            // TODO: Implement secrets once integration with buildkit materializes
            secrets: [:],
            // Same as secrets: the Docker API's SSH forwarding for builds is not
            // wired through yet, so nothing is offered to the builder.
            ssh: "",
            contextDir: contextDir,
            dockerfile: dockerfile,
            dockerignore: nil,
            labels: labels,
            noCache: noCache,
            platforms: platforms,
            terminal: terminal,
            tags: [tag],
            target: target,
            quiet: false,
            exports: exports,
            cacheIn: [],
            cacheOut: [],
            pull: pull,
            containerSystemConfig: systemConfig
        )
    }

    /// A build step failure reported by BuildKit, surfaced verbatim to the client.
    struct BuildFailure: LocalizedError {
        let errorDescription: String?
    }

    static func errorMessage(for error: Error) -> String {
        if error is ContainerizationError {
            return "\(error)"
        }
        if let localizedError = error as? LocalizedError, let description = localizedError.errorDescription {
            return description
        }
        return "\(error)"
    }

    static func handler(client: ClientContainerProtocol, builderClient: ClientBuilderProtocol, systemConfig: ContainerSystemConfig) -> @Sendable (Request) async throws -> Response
    {
        { req in
            var query = try req.query.decode(RESTBuildQuery.self)

            // Apply Docker API defaults if not provided
            if query.dockerfile == nil { query.dockerfile = "Dockerfile" }
            if query.q == nil { query.q = false }
            if query.nocache == nil { query.nocache = false }
            if query.rm == nil { query.rm = true }
            if query.forcerm == nil { query.forcerm = false }
            if query.target == nil { query.target = "" }
            if query.outputs == nil { query.outputs = "" }
            if query.version == nil { query.version = "1" }

            // Extract values with Docker-compliant defaults
            let dockerfile = query.dockerfile!
            // nil for an untagged build, which performBuild stores as dangling.
            let targetImageName = query.t
            let quiet = query.q!
            let noCache = query.nocache!
            let pull = query.pull.map { ["1", "true", "yes", "on"].contains($0.lowercased()) } ?? false
            let target = query.target!
            let platform = try requestedPlatformOrHost(query.platform)
            let memory = query.memory ?? 2_048_000_000  // 2GB default

            do {
                try await builderClient.ensureReachable(
                    timeout: .seconds(3),
                    retryInterval: .milliseconds(250),
                    logger: req.logger
                )
            } catch {
                throw Abort(.serviceUnavailable, reason: "BuildKit builder is not running or reachable: \(error.localizedDescription)")
            }

            // Extract tar archive from request body and unpack to temporary directory
            let buildUUID = UUID().uuidString
            // Before the context is read: a malformed parameter is refused without a build.
            let buildArgs = try BuildRoute.validatedBuildQueryParam(query.buildargs, what: "build args")
            let labels = try BuildRoute.validatedBuildQueryParam(query.labels, what: "labels")

            let appSupportDir = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
                .appendingPathComponent("com.apple.container/builder")
            let tempContextDir = appSupportDir.appendingPathComponent(buildUUID)

            let contextDir = try await Self.prepareBuildContext(req, in: tempContextDir)

            // Create streaming response for build output
            let body = Response.Body { writer in
                Task.detached {
                    do {
                        try await BuildRoute.performBuild(
                            dockerfile: dockerfile,
                            contextDir: contextDir,
                            targetImageName: targetImageName,
                            buildArgs: buildArgs,
                            labels: labels,
                            noCache: noCache,
                            pull: pull,
                            target: target,
                            platform: platform,
                            memory: memory,
                            quiet: quiet,
                            builderClient: builderClient,
                            systemConfig: systemConfig,
                            writer: writer,
                            logger: req.logger
                        )

                        // Clean up temporary context directory if it was created
                        if contextDir != "." {
                            try? FileManager.default.removeItem(at: tempContextDir)
                        }
                    } catch {
                        req.logger.error("Build failed: \(error)")

                        let errorMessage = BuildRoute.errorMessage(for: error)

                        // Docker API compliant error response
                        let errorDetail: [String: Any] = [
                            "message": errorMessage
                        ]

                        let errorResponse: [String: Any] = [
                            "errorDetail": errorDetail,
                            "error": errorMessage,
                        ]

                        if let jsonData = try? JSONSerialization.data(withJSONObject: errorResponse),
                            let jsonString = String(data: jsonData, encoding: .utf8)
                        {
                            _ = writer.write(.buffer(ByteBuffer(string: jsonString + "\n")))
                        } else {
                            let fallbackError = """
                                {"errorDetail":{"message":"Build failed"},"error":"Build failed"}

                                """
                            _ = writer.write(.buffer(ByteBuffer(string: fallbackError)))
                        }

                        // Clean up temporary context directory on error
                        if contextDir != "." {
                            try? FileManager.default.removeItem(at: tempContextDir)
                        }
                        _ = writer.write(.end)
                    }
                }
            }

            return Response(
                status: .ok,
                headers: [
                    "Content-Type": "application/json",
                    "Transfer-Encoding": "chunked",
                ],
                body: body
            )
        }
    }

    private static func performBuild(
        dockerfile: String,
        contextDir: String,
        targetImageName: String?,
        buildArgs: [String],
        labels: [String],
        noCache: Bool,
        pull: Bool,
        target: String,
        platform: Platform,
        memory: Int,
        quiet: Bool,
        builderClient: ClientBuilderProtocol,
        systemConfig: ContainerSystemConfig,
        writer: BodyStreamWriter,
        logger: Logger
    ) async throws {

        // Helper function to send Docker API compliant streaming messages
        @Sendable func sendStreamMessage(_ message: String) {
            // A quiet build sends no progress, only the image ID at the end.
            guard !quiet else { return }
            // Preserve the original message with its formatting
            sendEvent(["stream": message + "\n"])
        }

        @Sendable func sendEvent(_ event: [String: Any]) {
            if let jsonData = try? JSONSerialization.data(withJSONObject: event),
                let jsonString = String(data: jsonData, encoding: .utf8)
            {
                let result = writer.write(.buffer(ByteBuffer(string: jsonString + "\n")))

                // Log write failures for debugging but don't crash
                result.whenFailure { error in
                    logger.debug("BuildRoute: Write failed - \(error)")
                }
            }
        }

        func sendProgressMessage(id: String, status: String, progressDetail: [String: Any]? = nil) {
            var response: [String: Any] = [
                "id": id,
                "status": status,
            ]
            if let detail = progressDetail {
                response["progressDetail"] = detail
            }

            if let jsonData = try? JSONSerialization.data(withJSONObject: response),
                let jsonString = String(data: jsonData, encoding: .utf8)
            {
                let result = writer.write(.buffer(ByteBuffer(string: jsonString + "\n")))
                result.whenFailure { error in
                    logger.debug("BuildRoute: Progress message write failed - \(error)")
                }
            }
        }

        // Send initial build started message
        sendStreamMessage("Step 1/1 : Starting build for \(targetImageName ?? "<none>")")

        let timeout: Duration = .seconds(300)

        sendStreamMessage(" ---> Connecting to build daemon")

        let builder = try await builderClient.connect(
            timeout: timeout,
            retryInterval: .seconds(1),
            logger: logger
        )
        sendStreamMessage(" ---> Successfully connected to builder")

        // resolve the full path to the Dockerfile
        sendStreamMessage(" ---> Reading Dockerfile")
        let dockerfilePath = URL(fileURLWithPath: contextDir).appendingPathComponent(dockerfile).path
        logger.info("Reading Dockerfile at path: \(dockerfilePath)")

        guard let dockerfileData = try? Data(contentsOf: URL(filePath: dockerfilePath)) else {
            throw ContainerizationError(.invalidArgument, message: "Dockerfile does not exist at path: \(dockerfilePath)")
        }

        sendStreamMessage(" ---> Setting up build environment")

        // Setup temp directory - must use the builder export path that's mounted in buildkit container
        let builderExportPath = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
            .appendingPathComponent("com.apple.container/builder")
        let buildID = UUID().uuidString
        let tempURL = builderExportPath.appendingPathComponent(buildID)
        try FileManager.default.createDirectory(at: tempURL, withIntermediateDirectories: true, attributes: nil)

        // The builder rejects a build without a tag ("ref missing in build context"), so an
        // untagged build is exported under a throwaway name and renamed once loaded.
        let buildName = try buildImageName(targetImageName: targetImageName, buildID: buildID, systemConfig: systemConfig)
        let imageName = targetImageName == nil ? nil : buildName

        // Setup exports - use BuildCommand approach
        let exports: [Builder.BuildExport] = try ["type=oci"].map { output in
            var exp = try Builder.BuildExport(from: output)
            if exp.destination == nil {
                exp.destination = tempURL.appendingPathComponent("out.tar")
            }
            return exp
        }

        // BuildKit output is only redirectable through a Terminal; wrap a pipe so
        // the progress and failure reason reach the client instead of our stderr.
        // A quiet build is wired the same way: `sendStreamMessage` drops its lines.
        guard let outputPipe = ProcessPipe.make() else {
            throw ContainerizationError(.internalError, message: "Failed to create build output pipe")
        }
        let terminal: ContainerizationOS.Terminal
        do {
            terminal = try Terminal(descriptor: outputPipe.write.fileDescriptor, setInitState: false)
        } catch {
            try? outputPipe.write.close()
            try? outputPipe.read.close()
            throw error
        }
        let outputReader = Task.detached {
            var collector = BuildOutputCollector()
            while case let data = outputPipe.read.availableData, !data.isEmpty {
                collector.ingest(data).forEach(sendStreamMessage)
            }
            collector.finish().forEach(sendStreamMessage)
            return collector
        }

        let config = buildConfig(
            buildID: buildID,
            buildArgs: buildArgs,
            contextDir: contextDir,
            dockerfile: dockerfileData,
            labels: labels,
            noCache: noCache,
            platforms: [platform],
            terminal: terminal,
            tag: buildName,
            target: target,
            exports: exports,
            pull: pull,
            systemConfig: systemConfig
        )

        sendStreamMessage(" ---> Starting build process")

        var buildError: Error?
        do {
            try await builder.build(config)
        } catch {
            buildError = error
        }
        try? outputPipe.write.close()
        let collector = await outputReader.value
        try? outputPipe.read.close()
        if let buildError {
            if let reason = collector.failureReason {
                logger.debug("BuildRoute: builder error \(buildError)")
                throw BuildFailure(errorDescription: reason)
            }
            throw buildError
        }

        sendStreamMessage(" ---> Build process completed")

        sendStreamMessage(" ---> Build completed, processing image")

        // Load and unpack the built image
        let destPath = tempURL.appendingPathComponent("out.tar")
        guard FileManager.default.fileExists(atPath: destPath.path) else {
            // List directory contents to help debug
            logger.error("Output image not found at expected path: \(destPath.path)")
            do {
                let parentDir = tempURL.path
                let contents = try FileManager.default.contentsOfDirectory(atPath: parentDir)
                logger.error("Contents of export directory \(parentDir): \(contents)")
            } catch {
                logger.error("Could not list contents of export directory: \(error)")
            }
            throw ContainerizationError(.unknown, message: "Build completed but no output image found at \(destPath.path)")
        }
        sendStreamMessage(" ---> Loading built image")

        var loadedImages = try await ClientImage.load(from: destPath.absolutePath()).images

        // Docker leaves an untagged build as <none>:<none>. Apple Container cannot store a
        // nameless image, so rename it to the "untagged@<digest>" name the store itself gives
        // name-less loads, which Docker-facing routes report as dangling.
        if imageName == nil, let index = loadedImages.firstIndex(where: { $0.reference == buildName }) {
            let image = loadedImages[index]
            loadedImages[index] = try await image.tag(new: "untagged@\(image.digest)")
            try await ClientImage.delete(reference: image.reference, garbageCollect: false)
        }

        for image in loadedImages {
            sendStreamMessage(" ---> Unpacking image layers")
            try await image.unpack(platform: nil, progressUpdate: { _ in })
        }

        // The image ID is the built platform's config digest, the same `Id` image inspect reports.
        let builtImage = loadedImages.first { $0.reference == imageName } ?? loadedImages.first
        var imageID: String?
        if let builtImage {
            imageID = try? await builtImage.manifest(for: platform).config.digest
        }
        if imageID == nil {
            logger.warning("BuildRoute: could not determine the image ID of \(imageName ?? "untagged build")")
        }
        for event in completionEvents(imageID: imageID, tag: imageName, quiet: quiet) {
            sendEvent(event)
        }

        _ = writer.write(.end)
    }
}
