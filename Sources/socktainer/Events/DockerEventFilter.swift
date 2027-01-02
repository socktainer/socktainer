/// The `filters` of GET /events, as moby's `daemon/events/filter.go` applies them: values of one
/// key are ORed (labels ANDed), keys are ANDed, and a key without values filters nothing.
struct DockerEventFilter: Sendable {
    /// Matched as a prefix of the actor's id or name.
    private static let actorKeys = ["container", "volume", "network", "plugin", "daemon", "service", "node", "secret", "config"]
    /// Actions logged with details (`exec_start: sh`, `health_status: healthy`).
    private static let detailedActions: Set<String> = ["exec_create", "exec_start", "health_status"]

    private let filters: [String: [String]]
    /// Without the values sent as `false`: in moby these never match exactly, but do as a prefix.
    private let exact: [String: [String]]

    init(_ param: String?) throws {
        let keys = Set(Self.actorKeys + ["event", "type", "scope", "image", "label"])
        filters = try DockerFilterParser.parse(param, allowedKeys: keys, includeFalse: true).filter { !$0.value.isEmpty }
        exact = try DockerFilterParser.parse(param, allowedKeys: keys)
    }

    func includes(_ event: DockerEvent) -> Bool {
        filters.allSatisfy { key, values in
            let exact = exact[key] ?? []
            return switch key {
            case "event":
                // One of these without its details makes moby match all values as prefixes.
                Self.detailedActions.isDisjoint(with: values) ? exact.contains(event.Action) : values.contains { event.Action.hasPrefix($0) }
            case "type": exact.contains(event.Type)
            case "scope": exact.contains(event.scope)
            case "image": !Self.imageNames(event).isDisjoint(with: exact)
            case "container":
                // A long name is stored shortened.
                Self.isActor(of: event, in: values + values.map(ContainerNameUtility.sanitize))
            case "label": values.allSatisfy { Self.hasLabel($0, in: event.Actor.Attributes) }
            default: Self.isActor(of: event, in: values)
            }
        }
    }

    private static func isActor(of event: DockerEvent, in prefixes: [String]) -> Bool {
        prefixes.contains { event.Actor.ID.hasPrefix($0) || (event.Actor.Attributes["name"] ?? "").hasPrefix($0) }
    }

    /// The image of an image or container event. Our events carry the full reference, where moby's
    /// have it as the user gave it: hence also the short form with the tag.
    private static func imageNames(_ event: DockerEvent) -> Set<String> {
        let name = event.Actor.Attributes[event.Type == "image" ? "name" : "image"] ?? ""
        return Set([event.Actor.ID, name].flatMap { [$0] + ImageListFilter.familiarForms($0) })
    }

    private static func hasLabel(_ filter: String, in attributes: [String: String]) -> Bool {
        let parts = filter.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard let value = attributes[String(parts[0])] else { return false }
        return parts.count == 1 || value == parts[1]
    }
}
