import ContainerAPIClient
import ContainerResource
import Foundation
import Vapor

struct CommitRoute: RouteCollection {
    let containerClient: ClientContainerProtocol
    let archiveClient: ClientArchiveProtocol
    let imageClient: ClientImageProtocol
    /// Reads the image the container was created from; nil when it cannot be read.
    var sourceImage: @Sendable (ContainerSnapshot) async -> CommitImageConfig.SourceImage? = CommitRoute.readSourceImage

    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(.POST, pattern: "/commit", use: handler)
    }

    static func readSourceImage(_ container: ContainerSnapshot) async -> CommitImageConfig.SourceImage? {
        let image = ClientImage(description: container.configuration.image)
        let platform = container.configuration.platform
        guard let config = try? await image.config(for: platform).config else { return nil }
        let raw = try? await ImageVolumeConfiguration.read(image: image, platform: platform)
        return CommitImageConfig.SourceImage(
            entrypoint: config.entrypoint,
            exposedPorts: Array((raw?.ExposedPorts ?? [:]).keys),
            volumes: Array((raw?.Volumes ?? [:]).keys),
            labels: config.labels ?? [:],
            stopSignal: config.stopSignal
        )
    }
}

struct RESTCommitQuery: Content {
    let container: String?
    let repo: String?
    let tag: String?
    let comment: String?
    let author: String?
    let changes: [String]?
}

/// The subset of `ContainerConfig` that ends up in the image config.
struct RESTCommitConfig: Content {
    let User: String?
    let ExposedPorts: [String: EmptyObject]?
    let Env: [String]?
    let Cmd: StrSlice?
    let Entrypoint: StrSlice?
    let Volumes: [String: EmptyObject]?
    let WorkingDir: String?
    let Labels: [String: String]?
    let StopSignal: String?
    let Healthcheck: HealthcheckConfig?

    var synthesized: SynthesizedImageConfig {
        var config = SynthesizedImageConfig()
        config.user = User
        config.exposedPorts = ExposedPorts.map { Set($0.keys) } ?? []
        config.env = Env ?? []
        config.cmd = Cmd?.values
        config.entrypoint = Entrypoint?.values
        config.volumes = Volumes.map { Set($0.keys) } ?? []
        config.workingDir = WorkingDir
        config.labels = Labels ?? [:]
        config.stopSignal = StopSignal
        config.healthcheck = Healthcheck
        return config
    }
}

/// moby's `strslice.StrSlice`: a JSON string or an array of strings.
struct StrSlice: Codable, Sendable {
    let values: [String]

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let single = try? container.decode(String.self) {
            values = [single]
        } else {
            values = try container.decode([String].self)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(values)
    }
}

struct RESTCommitResponse: Content {
    let Id: String
}

extension CommitRoute {
    func handler(_ req: Request) async throws -> Response {
        let query = try req.query.decode(RESTCommitQuery.self, using: ImageCreateRoute.queryDecoder)
        guard let reference = query.container, !reference.isEmpty else {
            throw Abort(.badRequest, reason: "Missing container")
        }
        let repo = query.repo ?? ""
        let tag = query.tag ?? ""
        try ImageCreateRoute.validateReference(repo: repo, tag: tag)

        let resolved: ContainerSnapshot?
        do {
            resolved = try await containerClient.getContainer(id: reference)
        } catch ClientContainerError.ambiguousId(let reference, let matches) {
            throw Abort(.badRequest, reason: "ambiguous container reference \(reference): matches \(matches.joined(separator: ", "))")
        }
        guard let container = resolved else {
            throw Abort(.notFound, reason: "No such container: \(reference)")
        }
        guard let appSupportUrl = req.application.storage[AppleContainerAppSupportUrlKey.self] else {
            throw Abort(.internalServerError, reason: "AppleContainerAppSupportUrl not configured")
        }

        // moby applies the changes to the request config (the container's without one),
        // then fills the gaps from the container.
        var bodyConfig: SynthesizedImageConfig?
        // `/commit` is not collected by the regex router; collect the body explicitly.
        if let body = try await req.body.collect(max: req.application.routes.defaultMaxBodySize.value).get(), body.readableBytes > 0,
            let config = try JSONDecoder().decode(RESTCommitConfig?.self, from: Data(buffer: body))
        {
            bodyConfig = config.synthesized
        }
        if let signal = bodyConfig?.stopSignal, !signal.isEmpty, !DockerSignal.isValid(signal) {
            throw Abort(.badRequest, reason: "invalid signal: \(signal)")
        }
        let changes = query.changes ?? []
        // Rejects an invalid change before the export.
        var validated = bodyConfig ?? SynthesizedImageConfig()
        try ImageCreateRoute.applyChanges(changes, to: &validated)
        // Containers created without a record fall back to the source image.
        let needsSource = CommitImageConfig.needsSourceImage(container)
        async let source = needsSource ? sourceImage(container) : nil

        // `pause` is ignored: Apple Container cannot pause, so a running guest is flushed instead.
        let tarPath: URL
        do {
            tarPath = try await archiveClient.exportRootfs(container: container)
        } catch let error as ClientArchiveError {
            throw error.exportAbort(action: "committing", container: reference)
        }
        defer { try? FileManager.default.removeItem(at: tarPath) }
        let sourceImage = await source
        if needsSource && sourceImage == nil {
            req.logger.warning("commit \(reference): source image unreadable; its config is not carried over")
        }
        let containerConfig = CommitImageConfig.fromContainer(container, image: sourceImage)
        var requested = bodyConfig ?? containerConfig
        try ImageCreateRoute.applyChanges(changes, to: &requested)
        let config = CommitImageConfig.merge(requested, container: containerConfig)

        let imageReference: String?
        let digest: String
        do {
            (imageReference, digest) = try await imageClient.importImage(
                tarPath: tarPath,
                repo: repo.isEmpty ? nil : repo,
                tag: tag.isEmpty ? nil : tag,
                message: query.comment,
                author: query.author,
                // moby: the container's Cmd, before the request is merged in.
                createdBy: containerConfig.cmd?.joined(separator: " "),
                config: config,
                trustedLayer: true,
                platform: container.configuration.platform,
                appleContainerAppSupportUrl: appSupportUrl,
                logger: req.logger
            )
        } catch {
            throw Abort(.internalServerError, reason: "Error committing container \(reference): \(error)")
        }

        if let broadcaster = req.application.storage[EventBroadcasterKey.self] {
            // moby tags the new image first (an image tag event), then logs the commit.
            if let imageReference {
                await broadcaster.broadcastCreatedTag(reference: imageReference, digest: digest)
            }
            await broadcaster.broadcast(
                DockerEvent.containerEvent(
                    "commit",
                    container: container,
                    extraAttributes: [
                        "comment": query.comment ?? "",
                        "imageID": digest,
                        "imageRef": imageReference.flatMap { ImageListFilter.familiarForms($0).first } ?? "",
                    ]
                ))
        }

        let response = Response(status: .created)
        try response.content.encode(RESTCommitResponse(Id: digest))
        return response
    }
}
