import ContainerAPIClient
import ContainerPersistence
import Vapor

struct ImageTagRoute: RouteCollection {
    let systemConfig: ContainerSystemConfig

    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(.POST, pattern: "/images/{name:.*}/tag") { [systemConfig] req in
            try await ImageTagRoute.handler(req, systemConfig: systemConfig)
        }
    }
}

struct RESTImageTagQuery: Vapor.Content {
    let repo: String?
    let tag: String?
}

extension ImageTagRoute {
    /// The store reference for `repo[:tag]`. A name that is not a valid reference is the
    /// client's mistake: 400 with moby's wording, not a 500.
    static func targetReference(repo: String, tag: String?, systemConfig: ContainerSystemConfig) throws -> String {
        let name = (tag?.isEmpty == false) ? "\(repo):\(tag!)" : repo
        do {
            return try ClientImage.normalizeReference(name, containerSystemConfig: systemConfig)
        } catch {
            throw Abort(.badRequest, reason: "invalid reference format: \(name)")
        }
    }

    static func handler(_ req: Request, systemConfig: ContainerSystemConfig) async throws -> Response {
        guard let sourceImageName = req.parameters.get("name") else {
            throw Abort(.badRequest, reason: "Missing image name parameter")
        }

        let query = try req.query.decode(RESTImageTagQuery.self)

        guard let repo = query.repo, !repo.isEmpty else {
            throw Abort(.badRequest, reason: "repo parameter is required")
        }

        let targetReference = try Self.targetReference(repo: repo, tag: query.tag, systemConfig: systemConfig)

        let sourceImage: ClientImage
        do {
            sourceImage = try await ImageIDResolver.get(sourceImageName, containerSystemConfig: systemConfig)
        } catch {
            throw Abort(.notFound, reason: "No such image: \(sourceImageName)")
        }

        do {
            _ = try await sourceImage.tag(new: targetReference)
            if let broadcaster = req.application.storage[EventBroadcasterKey.self] {
                // moby's tag event uses the image digest as Actor.ID and the new
                // reference as the `name` attribute (no `image`/`from` for image events).
                await broadcaster.broadcast(
                    DockerEvent.make(
                        type: "image", action: "tag", actorID: sourceImage.digest,
                        attributes: ["name": targetReference]))
            }
            return Response(status: .created)
        } catch {
            req.logger.error("Failed to tag image: \(error)")
            throw Abort(.internalServerError, reason: "Failed to tag image: \(error.localizedDescription)")
        }
    }
}
