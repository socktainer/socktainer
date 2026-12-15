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
    let Cmd: [String]?
    let Entrypoint: [String]?
    let Volumes: [String: EmptyObject]?
    let WorkingDir: String?
    let Labels: [String: String]?
    let StopSignal: String?
    let Healthcheck: HealthcheckConfig?

    var synthesized: SynthesizedImageConfig {
        var config = SynthesizedImageConfig()
        config.user = User
        config.exposedPorts = Set(ExposedPorts.map { Array($0.keys) } ?? [])
        config.env = Env ?? []
        config.cmd = Cmd
        config.entrypoint = Entrypoint
        config.volumes = Set(Volumes.map { Array($0.keys) } ?? [])
        config.workingDir = WorkingDir
        config.labels = Labels ?? [:]
        config.stopSignal = StopSignal
        config.healthcheck = Healthcheck
        return config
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

        // moby applies the changes to the request config, then fills the gaps from the container.
        var requested = SynthesizedImageConfig()
        // `/commit` is not collected by the regex router; collect the body explicitly.
        if let body = try await req.body.collect(max: req.application.routes.defaultMaxBodySize.value).get(), body.readableBytes > 0,
            let config = try JSONDecoder().decode(RESTCommitConfig?.self, from: Data(buffer: body))
        {
            requested = config.synthesized
        }
        if let signal = requested.stopSignal, !signal.isEmpty, !DockerSignal.isValid(signal) {
            throw Abort(.badRequest, reason: "invalid signal: \(signal)")
        }
        try ImageCreateRoute.applyChanges(query.changes ?? [], to: &requested)
        // Containers created without a record fall back to the source image.
        let needsSource = CommitImageConfig.needsSourceImage(container)
        async let source = needsSource ? sourceImage(container) : nil

        // `pause` is ignored: Apple Container cannot pause, so a running guest is flushed instead.
        let tarPath: URL
        do {
            tarPath = try await archiveClient.exportRootfs(container: container)
        } catch let error as ClientArchiveError {
            if case .rootfsNotFound = error { throw Abort(.notFound, reason: error.localizedDescription) }
            if case .stagedCopiesPending = error { throw Abort(.conflict, reason: error.localizedDescription) }
            throw Abort(.internalServerError, reason: "Error committing container \(reference): \(error.localizedDescription)")
        }
        defer { try? FileManager.default.removeItem(at: tarPath) }
        let sourceImage = await source
        if needsSource && sourceImage == nil {
            req.logger.warning("commit \(reference): source image unreadable; its config is not carried over")
        }
        let config = CommitImageConfig.merge(requested, container: CommitImageConfig.fromContainer(container, image: sourceImage))

        let imageReference: String?
        let digest: String
        do {
            (imageReference, digest) = try await imageClient.importImage(
                tarPath: tarPath,
                repo: repo.isEmpty ? nil : repo,
                tag: tag.isEmpty ? nil : tag,
                message: query.comment,
                author: query.author,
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
                await broadcaster.markEmitted(id: imageReference, action: "pull")
                await broadcaster.broadcast(DockerEvent.make(type: "image", action: "tag", actorID: digest, attributes: ["name": imageReference]))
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
