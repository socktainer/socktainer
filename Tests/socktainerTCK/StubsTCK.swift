import Testing
import Vapor

/// Endpoints socktainer cannot implement (no Swarm, no plugins) must still answer a Docker-shaped
/// error rather than a 404 a client would take for a broken daemon.
@Suite(.enabled(if: TCK.enabled), .timeLimit(.minutes(2)))
struct StubsTCK {
    static let stubs: [(String, HTTPMethod, String)] = [
        ("STB-001", .GET, "/configs"),
        ("STB-002", .POST, "/configs/create"),
        ("STB-003", .GET, "/configs/{id}"),
        ("STB-004", .POST, "/configs/{id}/update"),
        ("STB-005", .GET, "/nodes"),
        ("STB-006", .GET, "/nodes/{id}"),
        ("STB-007", .POST, "/nodes/{id}/update"),
        ("STB-008", .GET, "/plugins"),
        ("STB-009", .POST, "/plugins/create"),
        ("STB-010", .GET, "/plugins/privileges"),
        ("STB-011", .POST, "/plugins/pull"),
        ("STB-012", .GET, "/plugins/{name}"),
        ("STB-013", .POST, "/plugins/{name}/disable"),
        ("STB-014", .POST, "/plugins/{name}/enable"),
        ("STB-015", .GET, "/plugins/{name}/json"),
        ("STB-016", .POST, "/plugins/{name}/push"),
        ("STB-017", .POST, "/plugins/{name}/set"),
        ("STB-018", .POST, "/plugins/{name}/upgrade"),
        ("STB-019", .GET, "/secrets"),
        ("STB-020", .POST, "/secrets/create"),
        ("STB-021", .GET, "/secrets/{id}"),
        ("STB-022", .POST, "/secrets/{id}/update"),
        ("STB-023", .GET, "/services"),
        ("STB-024", .POST, "/services/create"),
        ("STB-025", .GET, "/services/{id}"),
        ("STB-026", .GET, "/services/{id}/logs"),
        ("STB-027", .POST, "/services/{id}/update"),
        ("STB-028", .GET, "/swarm"),
        ("STB-029", .POST, "/swarm/init"),
        ("STB-030", .POST, "/swarm/join"),
        ("STB-031", .POST, "/swarm/leave"),
        ("STB-032", .POST, "/swarm/unlock"),
        ("STB-033", .GET, "/swarm/unlockkey"),
        ("STB-034", .POST, "/swarm/update"),
        ("STB-035", .GET, "/tasks"),
        ("STB-036", .GET, "/tasks/{id}"),
        ("STB-037", .GET, "/tasks/{id}/logs"),
        ("STB-038", .GET, "/session"),
    ]

    @Test func unsupportedEndpointsAnswerAnError() async throws {
        for (id, method, pattern) in Self.stubs {
            try await TCK.check(id, method, pattern, "tck-none", expect: 500, socktainerOnly: true) { $0["message"].string != nil }
        }
    }
}
