import ContainerAPIClient
import ContainerizationError
import Vapor

struct NetworkDeleteRoute: RouteCollection {
    let client: ClientNetworkProtocol

    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(.DELETE, pattern: "/networks/{id}", use: self.handler)
    }

    func handler(_ req: Request) async throws -> Response {
        let logger = req.logger
        guard let id = req.parameters.get("id") else {
            logger.warning("Missing network id parameter")
            throw Abort(.badRequest, reason: "Missing network id parameter")
        }
        do {
            // Resolve the network before deletion: getNetwork matches an exact Id or Name and
            // returns the canonical Id, Name and Driver, so the request maps to the real network
            // for DNS cleanup and the destroy event (moby network events include {name, type}).
            let summary = try? await client.getNetwork(id: id, logger: logger)
            let resolvedId = summary?.Id ?? id

            // A network with containers on it is refused before anything is torn down: removing
            // its DNS forwarder first would leave those containers without name resolution.
            if let summary, summary.Containers?.isEmpty == false {
                throw Self.activeEndpoints(name: summary.Name, id: resolvedId)
            }

            // Remove the DNS forwarder sidecar BEFORE deleting the network —
            // the network can't be deleted while the DNS container is still attached.
            if let dnsManager = req.application.storage[NetworkDNSManagerKey.self] {
                await dnsManager.cleanupDNSContainer(networkId: resolvedId)
            }
            try await client.delete(id: resolvedId, logger: logger)
            if let broadcaster = req.application.storage[EventBroadcasterKey.self] {
                await broadcaster.broadcast(
                    DockerEvent.make(
                        type: "network", action: "destroy", actorID: resolvedId,
                        attributes: ["name": summary?.Name ?? id, "type": summary?.Driver ?? "nat"]))
            }
            return Response(status: .noContent)
        } catch {
            throw Self.abort(for: error, network: id)
        }
    }

    /// moby's wording for a network that still has containers (403, not a daemon failure).
    static func activeEndpoints(name: String, id: String) -> Abort {
        Abort(.forbidden, reason: "error while removing network: network \(name) id \(id) has active endpoints")
    }

    /// The Docker status for a failed deletion: 404 for a network that does not exist, 403 for
    /// one containers still refer to, 500 for anything else.
    static func abort(for error: any Error, network id: String) -> Abort {
        if let abort = error as? Abort { return abort }
        if let error = error as? ContainerizationError {
            if error.code == .notFound {
                return Abort(.notFound, reason: "network \(id) not found")
            }
            // Apple container: `cannot delete subnet … with referring containers: …`
            if error.code == .invalidState, error.message.contains("referring containers") {
                return activeEndpoints(name: id, id: id)
            }
        }
        if error.localizedDescription.contains("not found") {
            return Abort(.notFound, reason: "network \(id) not found")
        }
        return Abort(.internalServerError, reason: "Network deletion failed: \(error)")
    }
}
