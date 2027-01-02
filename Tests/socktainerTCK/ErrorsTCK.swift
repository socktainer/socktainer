import Foundation
import Testing
import Vapor

/// The refusals: what an endpoint answers for a resource that does not exist, a bad parameter or
/// a conflict. Clients branch on these codes, and all carry Docker's `{"message": …}` body.
@Suite(.enabled(if: TCK.enabled), .serialized, .timeLimit(.minutes(5)))
struct ErrorsTCK {
    typealias NotFound = (id: String, method: HTTPMethod, pattern: String, query: [String: String], json: [String: Any]?)

    nonisolated(unsafe) static let notFound: [NotFound] = [
        ("ERR-001", .GET, "/containers/{id}/top", [:], nil),
        ("ERR-002", .GET, "/containers/{id}/changes", [:], nil),
        ("ERR-003", .GET, "/containers/{id}/export", [:], nil),
        ("ERR-004", .GET, "/containers/{id}/stats", ["stream": "false"], nil),
        ("ERR-005", .POST, "/containers/{id}/resize", ["h": "24", "w": "80"], nil),
        ("ERR-006", .POST, "/containers/{id}/stop", [:], nil),
        ("ERR-007", .POST, "/containers/{id}/restart", [:], nil),
        ("ERR-008", .POST, "/containers/{id}/kill", [:], nil),
        ("ERR-009", .POST, "/containers/{id}/update", [:], [:]),
        ("ERR-010", .POST, "/containers/{id}/rename", ["name": "tck-renamed"], nil),
        ("ERR-011", .POST, "/containers/{id}/pause", [:], nil),
        ("ERR-012", .POST, "/containers/{id}/unpause", [:], nil),
        ("ERR-013", .POST, "/containers/{id}/wait", [:], nil),
        ("ERR-014", .POST, "/containers/{id}/attach", ["stream": "true", "stdout": "true"], nil),
        ("ERR-015", .GET, "/containers/{id}/attach/ws", ["stream": "true", "stdout": "true"], nil),
        ("ERR-016", .GET, "/containers/{id}/archive", ["path": "/"], nil),
        ("ERR-017", .PUT, "/containers/{id}/archive", ["path": "/"], nil),
        ("ERR-018", .GET, "/images/{name}/history", [:], nil),
        ("ERR-019", .GET, "/images/{name}/get", [:], nil),
        ("ERR-021", .POST, "/images/{name}/tag", ["repo": "tck-retagged", "tag": "v1"], nil),
        ("ERR-022", .DELETE, "/images/{name}", [:], nil),
        ("ERR-023", .POST, "/commit", ["container": "tck-none"], [:]),
        ("ERR-024", .POST, "/exec/{id}/start", [:], ["Detach": true]),
        ("ERR-025", .POST, "/exec/{id}/resize", ["h": "24", "w": "80"], nil),
        ("ERR-026", .DELETE, "/networks/{id}", [:], nil),
        ("ERR-027", .POST, "/networks/{id}/connect", [:], ["Container": "tck-none"]),
        ("ERR-028", .POST, "/networks/{id}/disconnect", [:], ["Container": "tck-none"]),
        ("ERR-029", .DELETE, "/volumes/{name}", [:], nil),
    ]
    /// Socktainer answers that are not a 404 yet.
    static let knownIssues: [String: String] = [
        "ERR-002": "#627 the unsupported-operation stubs answer 500 before looking the container up",
        "ERR-011": "#627 the unsupported-operation stubs answer 500 before looking the container up",
        "ERR-012": "#627 the unsupported-operation stubs answer 500 before looking the container up",
        "ERR-026": "#627 deleting an unknown network answers 500",
    ]

    @Test func unknownResourceIsNotFound() async throws {
        for row in Self.notFound {
            try await TCK.check(
                row.id, row.method, row.pattern, "tck-none", query: row.query, json: row.json, expect: 404, knownIssue: Self.knownIssues[row.id]
            ) { $0["message"].string != nil || row.pattern.hasSuffix("/attach") }  // attach answers in plain text
        }
    }

    @Test func badRequests() async throws {
        try await TCK.cleaningUp { trash in
            let id = try await TCK.create(trash, ["Cmd": ["sleep", "300"]])
            _ = try await TCK.request(.POST, "/containers/\(id)/start")
            let message = { (reply: TCK.Reply) in reply["message"].string != nil }
            try await TCK.check(
                "ERR-040", .POST, "/containers/{id}/kill", id, query: ["signal": "TCKBOGUS"], expect: 400, knownIssue: "#627 an invalid signal answers 500", verify: message)
            try await TCK.check(
                "ERR-041", .POST, "/containers/{id}/wait", id, query: ["condition": "tck-bogus"], streamSeconds: 5, expect: 400,
                knownIssue: "#628 an invalid wait condition is not refused: the call waits", verify: message)
            try await TCK.check("ERR-042", .GET, "/containers/{id}/archive", id, expect: 400, verify: message)  // no path
            try await TCK.check("ERR-043", .POST, "/containers/{id}/resize", id, query: ["h": "tall", "w": "wide"], expect: 400, verify: message)
            try await TCK.check("ERR-044", .POST, "/containers/create", body: Data("{not json".utf8), expect: 400, verify: message)
            try await TCK.check("ERR-045", .GET, "/version", apiVersion: "9.99", expect: 400, knownIssue: "#628 an API version above the maximum is served", verify: message)
        }
    }

    /// The remaining documented refusals, and the three answers of a raw attach.
    @Test func moreBadRequests() async throws {
        try await TCK.cleaningUp { trash in
            let message = { (reply: TCK.Reply) in reply["message"].string != nil }
            let id = try await TCK.create(trash, ["Cmd": ["sleep", "300"]])
            _ = try await TCK.request(.POST, "/containers/\(id)/start")
            let file = try await TCK.tar(["tck.txt": "tck"])

            try await TCK.check("ERR-060", .HEAD, "/containers/{id}/archive", id, expect: 400)  // no path
            try await TCK.check(
                "ERR-061", .PUT, "/containers/{id}/archive", id, body: file, contentType: "application/x-tar", expect: 400, verify: message)
            let readOnly = try await TCK.create(trash, ["Cmd": ["sleep", "300"], "HostConfig": ["ReadonlyRootfs": true]])
            _ = try await TCK.request(.POST, "/containers/\(readOnly)/start")
            try await TCK.check(
                "ERR-062", .PUT, "/containers/{id}/archive", readOnly, query: ["path": "/tmp"], body: file, contentType: "application/x-tar",
                expect: 400, knownIssue: "#627 an upload into a read-only container answers 500", verify: message)

            try await TCK.check(
                "ERR-063", .POST, "/build", query: ["buildargs": "{not json"], body: file, contentType: "application/x-tar", expect: 400,
                knownIssue: "#628 malformed buildargs are not refused", verify: message)
            try await TCK.check(
                "ERR-064", .GET, "/events", query: ["since": "not-a-time"], streamSeconds: 4, expect: 400,
                knownIssue: "#622 an invalid since on /events is not refused", verify: message)
            try await TCK.check(
                "ERR-065", .POST, "/images/{name}/tag", TCK.image, query: ["repo": "INVALID..NAME", "tag": "v1"], expect: 400,
                knownIssue: "#627 an invalid repository name on tag answers 500", verify: message)
            try await TCK.check(
                "ERR-066", .POST, "/networks/create",
                json: ["Name": TCK.name(), "Labels": TCK.labels, "IPAM": ["Config": [["Subnet": "not-a-subnet"]]]], expect: 400, verify: message)
            let network = TCK.name()
            _ = try await TCK.request(.POST, "/networks/create", json: ["Name": network, "Labels": TCK.labels])
            trash("/networks/\(network)")
            try await TCK.check("ERR-067", .POST, "/networks/{id}/connect", network, json: [:], expect: 400, verify: message)  // no container

            let exec = try await TCK.request(.POST, "/containers/\(id)/exec", json: ["Cmd": ["sleep", "30"], "Tty": true])["Id"].string ?? "tck-none"
            _ = try await TCK.request(.POST, "/exec/\(exec)/start", json: ["Detach": true, "Tty": true])
            try await TCK.check("ERR-068", .POST, "/exec/{id}/resize", exec, query: ["h": "tall", "w": "wide"], expect: 400, verify: message)

            try await TCK.check("ERR-069", .GET, "/distribution/{name}/json", "quay.io/podman/tck-none", expect: 401, verify: message)

            // Attach: a plain request streams (200), one asking to upgrade is hijacked (101),
            // and invalid detach keys are refused, on the WebSocket variant too.
            let attach = ["stream": "true", "stdout": "true"]
            try await TCK.check("ERR-070", .POST, "/containers/{id}/attach", id, query: attach, streamSeconds: 2)
            try await TCK.check(
                "ERR-071", .POST, "/containers/{id}/attach", id, query: attach, headers: ["Connection": "Upgrade", "Upgrade": "tcp"],
                streamSeconds: 2, expect: 101)
            let badKeys = attach.merging(["detachKeys": "ctrl-,,"]) { a, _ in a }
            try await TCK.check(
                "ERR-072", .POST, "/containers/{id}/attach", id, query: badKeys, streamSeconds: 2, expect: 400,
                knownIssue: "#628 invalid detach keys are not refused")
            try await TCK.check(
                "ERR-073", .GET, "/containers/{id}/attach/ws", id, query: badKeys,
                headers: ["Connection": "Upgrade", "Upgrade": "websocket", "Sec-WebSocket-Version": "13", "Sec-WebSocket-Key": "dGhlIHNhbXBsZSBub25jZQ=="],
                streamSeconds: 2, expect: 400, knownIssue: "#628 invalid detach keys are not refused")
        }
    }

    @Test func conflicts() async throws {
        try await TCK.cleaningUp { trash in
            let taken = TCK.name()
            let built = "\(TCK.name()):v1"
            let message = { (reply: TCK.Reply) in reply["message"].string != nil }
            let first = try await TCK.create(trash, name: taken, ["Cmd": ["sleep", "300"]])
            try await TCK.check(
                "ERR-050", .POST, "/containers/create", query: ["name": taken], json: ["Image": TCK.image, "Labels": TCK.labels], expect: 409,
                verify: message)
            let second = try await TCK.create(trash, ["Cmd": ["sleep", "300"]])
            try await TCK.check("ERR-051", .POST, "/containers/{id}/rename", second, query: ["name": taken], expect: 409, verify: message)

            // An image a running container uses cannot be removed.
            let context = try await TCK.tar(["Dockerfile": "FROM \(TCK.image)\nRUN echo \(taken) > /tck\n"])
            _ = try await TCK.request(.POST, "/build", query: ["t": built], body: context, contentType: "application/x-tar")
            trash("/images/\(built)", query: ["force": "true"])
            let user = try await TCK.create(trash, ["Image": built, "Cmd": ["sleep", "300"]])
            _ = try await TCK.request(.POST, "/containers/\(user)/start")
            try await TCK.check(
                "ERR-052", .DELETE, "/images/{name}", built, expect: 409, knownIssue: "#621 an image a running container uses can be deleted",
                verify: message)

            // An exec runs once.
            _ = try await TCK.request(.POST, "/containers/\(first)/start")
            let exec = try await TCK.request(.POST, "/containers/\(first)/exec", json: ["Cmd": ["true"]])["Id"].string ?? "tck-none"
            _ = try await TCK.request(.POST, "/exec/\(exec)/start", json: ["Detach": true])
            _ = try await TCK.eventually { try await TCK.request(.GET, "/exec/\(exec)/json")["Running"].bool == false }
            try await TCK.check("ERR-053", .POST, "/exec/{id}/start", exec, json: ["Detach": true], expect: 409, verify: message)

            // A network with a running container on it cannot be removed.
            let network = TCK.name()
            _ = try await TCK.request(.POST, "/networks/create", json: ["Name": network, "Labels": TCK.labels])
            trash("/networks/\(network)")
            let member = try await TCK.create(trash, ["Cmd": ["sleep", "300"], "HostConfig": ["NetworkMode": network]])
            _ = try await TCK.request(.POST, "/containers/\(member)/start")
            try await TCK.check(
                "ERR-054", .DELETE, "/networks/{id}", network, expect: 403, knownIssue: "#627 deleting a network in use answers 500", verify: message)
        }
    }
}
