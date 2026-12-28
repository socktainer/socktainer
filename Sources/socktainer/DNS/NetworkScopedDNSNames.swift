import Foundation

/// Network-scoped DNS names for the `socktainer-dns` mode (#579).
///
/// Docker resolves an endpoint alias only on the network it was given for: Compose sends the
/// service name as an alias on each network unless `use_service_name_alias: false` is set
/// there, so two projects sharing a network don't see each other's `db`. Create stores each
/// endpoint's aliases per network in `label`; start registers each alias, and the Compose
/// service name, only on the networks that carry it. The container name is registered on all
/// of the container's networks, as Docker does.
///
/// Containers created before this label existed carry only the merged `socktainer.dns.names`
/// label, and keep the old behaviour of registering every name on every network.
enum NetworkScopedDNSNames {
    /// JSON object: network name → that endpoint's aliases.
    static let label = "socktainer.dns.network-names"
    /// The network whose DNS forwarder sidecar the container uses as its nameserver.
    static let sidecarNetworkLabel = "socktainer.dns.sidecar-network"

    private static let reservedNetworks: Set<String> = ["default", "bridge", "host", "none"]

    /// The `label` value for a create request's endpoints, or nil when it names no network.
    /// A network with no aliases is kept with an empty list: the label's presence is what
    /// marks the container as network-scoped, so a service whose endpoints all omit the
    /// service name must not fall back to registering it everywhere.
    static func labelValue(endpointsConfig: [String: ContainerEndpointSettings]?) -> String? {
        guard let endpointsConfig else { return nil }
        var byNetwork: [String: [String]] = [:]
        for (network, settings) in endpointsConfig where !network.isEmpty {
            byNetwork[network] = (settings.Aliases ?? []).filter { !$0.isEmpty }
        }
        guard !byNetwork.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(byNetwork) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func decode(_ value: String?) -> [String: [String]]? {
        guard let value, let data = value.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([String: [String]].self, from: data)
    }

    /// Networks in the order the DNS sidecar should be picked from: networks whose endpoint
    /// carries the Compose service name first, then the rest, each group sorted by name.
    ///
    /// A container queries one sidecar, and names on that sidecar's network take precedence.
    /// Picking the network that carries the service name puts the sidecar on the project's
    /// own network rather than on a network shared with other projects, where every
    /// project's service names would compete. Sorting makes the choice independent of the
    /// request dictionary's iteration order.
    static func sidecarCandidates(
        endpointsConfig: [String: ContainerEndpointSettings]?,
        serviceName: String?
    ) -> [String] {
        let networks = Array((endpointsConfig ?? [:]).keys).sorted()
        guard let serviceName, !serviceName.isEmpty else { return networks }
        let carriesService = { (network: String) -> Bool in
            endpointsConfig?[network]?.Aliases?.contains(serviceName) ?? false
        }
        return networks.filter(carriesService) + networks.filter { !carriesService($0) }
    }

    /// The names to register for a started container, each with the attachment CIDRs it
    /// resolves on, in first-registered order. `attachments` are the container's
    /// non-reserved networks with their "address/prefix", in `dnsAttachmentCIDRs` order.
    static func registrations(
        containerName: String,
        labels: [String: String],
        attachments: [(network: String, cidr: String)]
    ) -> [(hostname: String, cidrs: [String])] {
        let allCIDRs = attachments.map(\.cidr)
        guard !allCIDRs.isEmpty else { return [] }

        var order: [String] = []
        var cidrsByName: [String: [String]] = [:]
        func add(_ name: String, _ cidrs: [String]) {
            guard !name.isEmpty, !cidrs.isEmpty else { return }
            if cidrsByName[name] == nil { order.append(name) }
            var existing = cidrsByName[name] ?? []
            for cidr in cidrs where !existing.contains(cidr) { existing.append(cidr) }
            cidrsByName[name] = existing
        }

        add(containerName, allCIDRs)

        let serviceName = labels["com.docker.compose.service"] ?? ""
        let projectName = labels["com.docker.compose.project"] ?? ""

        if let perNetwork = decode(labels[label]) {
            let attached = Set(attachments.map(\.network))
            var serviceCIDRs: [String] = []
            // Walk the attachments, not the label, so names keep attachment order.
            for attachment in attachments {
                guard let aliases = perNetwork[attachment.network] else { continue }
                for alias in aliases { add(alias, [attachment.cidr]) }
                if !serviceName.isEmpty, aliases.contains(serviceName) {
                    serviceCIDRs.append(attachment.cidr)
                }
            }
            // An endpoint key that matches no attachment (e.g. a network ID rather than a
            // name) can't be placed, so its aliases resolve on every network as before.
            for (network, aliases) in perNetwork.sorted(by: { $0.key < $1.key }) where !attached.contains(network) {
                for alias in aliases { add(alias, allCIDRs) }
            }
            add(serviceName, serviceCIDRs)
        } else {
            if let namesLabel = labels["socktainer.dns.names"] {
                for name in namesLabel.split(separator: ",").map(String.init) { add(name, allCIDRs) }
            }
            add(serviceName, allCIDRs)
        }

        // `service.project` is socktainer's own unambiguous name; Docker has no equivalent,
        // so it keeps resolving on every network of the container.
        if !serviceName.isEmpty, !projectName.isEmpty {
            add("\(serviceName).\(projectName)", allCIDRs)
        }

        return order.map { (hostname: $0, cidrs: cidrsByName[$0] ?? []) }
    }

    static func isReserved(_ network: String) -> Bool {
        network.isEmpty || reservedNetworks.contains(network)
    }
}
