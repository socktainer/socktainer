import Foundation
import Testing

@Suite(.enabled(if: TCK.enabled), .timeLimit(.minutes(2)))
struct SystemTCK {
    @Test func ping() async throws {
        try await TCK.check("SYS-001", .GET, "/_ping") { $0.text == "OK" }
        try await TCK.check("SYS-002", .HEAD, "/_ping")
    }

    @Test func version() async throws {
        try await TCK.check("SYS-003", .GET, "/version") {
            $0["ApiVersion"].string != nil && $0["MinAPIVersion"].string != nil && $0["Os"].string != nil && $0["Arch"].string != nil
        }
        // Clients prefix every path with the API version they negotiated.
        try await TCK.check("SYS-004", .GET, "/version", apiVersion: "1.41") { $0["Version"].string != nil }
    }

    /// Clients read the API version to negotiate from the headers of `_ping`.
    @Test func headers() async throws {
        try await TCK.check("SYS-012", .GET, "/_ping") { $0.headers["api-version"] != nil }
        try await TCK.check("SYS-019", .GET, "/_ping", knownIssue: "#629 /_ping has no Ostype header") { $0.headers["ostype"] == "linux" }
        try await TCK.check("SYS-013", .HEAD, "/_ping") { $0.headers["api-version"] != nil }
        try await TCK.check("SYS-020", .GET, "/containers/json", knownIssue: "#629 only /_ping and /version carry the Api-Version header") {
            $0.headers["api-version"] != nil
        }
        try await TCK.check("SYS-014", .GET, "/version") { $0.headers["content-type"]?.hasPrefix("application/json") == true }
    }

    /// Every version between the minimum and the maximum the engine announces is served.
    @Test func apiVersionRange() async throws {
        let version = try await TCK.request(.GET, "/version")
        let minimum = version["MinAPIVersion"].string ?? "1.32"
        let maximum = version["ApiVersion"].string ?? "1.51"
        try await TCK.check("SYS-015", .GET, "/version", apiVersion: minimum) { $0["ApiVersion"].string == maximum }
        try await TCK.check("SYS-016", .GET, "/containers/json", apiVersion: minimum) { $0.json.raw is [Any] }
        try await TCK.check("SYS-017", .GET, "/containers/json", apiVersion: maximum) { $0.json.raw is [Any] }
        try await TCK.check("SYS-018", .GET, "/images/json", apiVersion: minimum) { $0.json.raw is [Any] }
    }

    @Test func info() async throws {
        try await TCK.check("SYS-005", .GET, "/info") {
            $0["Containers"].int != nil && $0["Images"].int != nil && $0["NCPU"].int != nil
                && $0["MemTotal"].int != nil && $0["OSType"].string == "linux" && $0["ServerVersion"].string != nil
        }
        try await TCK.check("SYS-010", .GET, "/info", knownIssue: "#618 /info has no daemon ID") { $0["ID"].string != nil }
    }

    @Test func diskUsage() async throws {
        try await TCK.check("SYS-006", .GET, "/system/df") {
            $0["Images"].raw is [Any] && $0["Containers"].raw is [Any] && $0["Volumes"].raw is [Any]
        }
    }

    @Test func events() async throws {
        // The stream is endless: listen a few seconds while a container is created.
        async let listening = TCK.check(
            "SYS-007", .GET, "/events", query: ["filters": #"{"type":["container"]}"#], streamSeconds: 6
        ) { $0.text.contains(#""Type":"container""#) && $0.text.contains(#""Action":"create""#) }
        try await Task.sleep(for: .seconds(2))
        try await TCK.withContainer(start: false) { _ in }
        _ = try await listening

        // A time window that is over ends the stream by itself.
        let now = Int(Date().timeIntervalSince1970)
        try await TCK.check(
            "SYS-011", .GET, "/events", query: ["since": "\(now - 2)", "until": "\(now)"], streamSeconds: 5,
            knownIssue: "#616 /events ignores until: the stream never ends"
        ) { $0.ended }
    }

    @Test func authRejectsMissingCredentials() async throws {
        // Empty credentials only: a successful login would store them on this machine.
        try await TCK.check("SYS-008", .POST, "/auth", json: ["serveraddress": "quay.io"], expect: 401, socktainerOnly: true) {
            $0["message"].string != nil
        }
    }

    @Test func distribution() async throws {
        try await TCK.check("SYS-009", .GET, "/distribution/{name}/json", "quay.io/podman/hello") {
            $0["Descriptor"]["digest"].string?.hasPrefix("sha256:") == true && $0["Platforms"].raw is [Any]
        }
    }
}
