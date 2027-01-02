import Vapor

struct ContainerUnpauseRoute: RouteCollection {
    let client: ClientContainerProtocol
    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(.POST, pattern: "/containers/{id}/unpause", use: ContainerUnpauseRoute.handler(client: client))
    }

    /// Not supported, but an unknown container is still a 404, as for every container endpoint.
    static func handler(client: ClientContainerProtocol) -> @Sendable (Request) async throws -> Response {
        { req in
            let id = req.parameters.get("id") ?? ""
            guard try await client.getContainer(id: id) != nil else {
                throw Abort(.notFound, reason: "No such container: \(id)")
            }
            return NotImplemented.respond("/containers/{id}/unpause", req.method.rawValue)
        }
    }
}
