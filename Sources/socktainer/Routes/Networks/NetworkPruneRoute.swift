import Vapor

struct NetworkPruneRoute: RouteCollection {
    let client: ClientNetworkProtocol
    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(.POST, pattern: "/networks/prune", use: NetworkPruneRoute.handler)
    }

    static func handler(_ req: Request) async throws -> Response {
        let networkClient = ClientNetworkService()
        let query = try req.query.decode(RESTNetworksListQuery.self)
        let filtersParam = query.filters

        let (parsedFilters, until) = try Self.pruneFilters(filtersParam, logger: req.logger)

        let filtersJSON = try JSONEncoder().encode(parsedFilters)
        let filtersJSONString = String(data: filtersJSON, encoding: .utf8)

        var deletedNetworks: [String] = []
        var errors: [String: String] = [:]
        do {
            let networks = try await networkClient.list(filters: filtersJSONString, logger: req.logger)
                .filter { network in until.map { Self.wasCreated(network.Created, before: $0) } ?? true }
            for network in networks {
                if network.Name == "default" {
                    req.logger.info("Skipping deletion of default network: \(network.Id)")
                    continue
                }
                do {
                    // Clean up DNS forwarder sidecar before deleting the network
                    if let dnsManager = req.application.storage[NetworkDNSManagerKey.self] {
                        await dnsManager.cleanupDNSContainer(networkId: network.Id)
                    }
                    try await networkClient.delete(id: network.Id, logger: req.logger)
                    deletedNetworks.append(network.Id)
                    // moby fires a `destroy` per removed network before the aggregate prune.
                    if let broadcaster = req.application.storage[EventBroadcasterKey.self] {
                        await broadcaster.broadcast(
                            DockerEvent.make(
                                type: "network", action: "destroy", actorID: network.Id,
                                attributes: ["name": network.Name, "type": network.Driver]))
                    }
                } catch {
                    errors[network.Id] = String(describing: error)
                    req.logger.error("Failed to delete network \(network.Id): \(error)")
                }
            }
            let responseBody: [String: Any] = [
                "NetworksDeleted": deletedNetworks,
                "Errors": errors,
            ]
            let responseData = try JSONSerialization.data(withJSONObject: responseBody, options: [])
            if let broadcaster = req.application.storage[EventBroadcasterKey.self] {
                // Docker prune events carry an empty Actor.ID and only a reclaimed attribute;
                // moby always reports reclaimed="0" for networks.
                await broadcaster.broadcast(
                    DockerEvent.make(
                        type: "network", action: "prune", actorID: "",
                        attributes: ["reclaimed": "0"]))
            }
            return Response(status: .ok, body: .init(data: responseData))
        } catch {
            return Response(status: .internalServerError, body: .init(string: "Failed to prune networks: \(error)"))
        }
    }
}

extension NetworkPruneRoute {
    /// The filters of a network prune: the list filters that select the candidates, and the
    /// `until` cutoff, which is not a list filter. A prune only ever removes unused networks,
    /// so `dangling` is always on, whatever else is asked for. An invalid `until` is a 400.
    static func pruneFilters(_ filtersParam: String?, logger: Logger) throws -> (list: [String: [String]], until: Date?) {
        var filters = try DockerFilterParser.parse(
            filtersParam, allowedKeys: ["dangling", "driver", "id", "label", "name", "scope", "type", "until"])
        var until: Date?
        if let values = filters.removeValue(forKey: "until"), let value = values.first {
            guard values.count == 1, let date = DockerBuildFilterUtility.parseUntilFilter(value) else {
                throw Abort(.badRequest, reason: "invalid filter 'until=\(values.joined(separator: " "))'")
            }
            until = date
        }
        filters["dangling"] = ["true"]
        logger.debug("Decoded network prune filters: \(filters), until: \(String(describing: until))")
        return (filters, until)
    }

    /// Whether a network created at `timestamp` (its `Created` field) is known to be older than `cutoff`. One whose creation date is unknown
    /// or cannot be read is not: a prune must not remove what it cannot date.
    static func wasCreated(_ timestamp: String, before cutoff: Date) -> Bool {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let created = withFraction.date(from: timestamp) ?? ISO8601DateFormatter().date(from: timestamp) else {
            return false
        }
        // The epoch is what a network without a known creation date is given: not a real date.
        return created.timeIntervalSince1970 > 0 && created < cutoff
    }
}
