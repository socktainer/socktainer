import Vapor

struct ContainerChangesRoute: RouteCollection {
    let client: ClientContainerProtocol
    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(.GET, pattern: "/containers/{id}/changes", use: ContainerChangesRoute.handler(client: client))
    }

    /// Not supported, but an unknown container is still a 404, as for every container endpoint.
    static func handler(client: ClientContainerProtocol) -> @Sendable (Request) async throws -> Response {
        { req in
            let id = req.parameters.get("id") ?? ""
            guard try await client.getContainer(id: id) != nil else {
                throw Abort(.notFound, reason: "No such container: \(id)")
            }
            return NotImplemented.respond("/containers/{id}/changes", req.method.rawValue)
        }
    }
}
