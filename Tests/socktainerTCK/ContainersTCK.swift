import Foundation
import Testing

@Suite(.enabled(if: TCK.enabled), .serialized, .timeLimit(.minutes(5)))
struct ContainersTCK {
    @Test func createStartInspectDelete() async throws {
        let name = TCK.name()
        let created = try await TCK.check(
            "CTR-001", .POST, "/containers/create", query: ["name": name],
            json: ["Image": TCK.image, "Cmd": ["sleep", "300"], "Labels": TCK.labels, "Env": ["TCK=1"]], expect: 201
        ) { $0["Id"].string?.count == 64 && $0["Warnings"].raw is [Any] }
        let id = created["Id"].string ?? name

        try await TCK.check("CTR-002", .GET, "/containers/{id}/json", id) {
            $0["Id"].string == id && $0["Name"].string == "/\(name)" && $0["State"]["Status"].string == "created"
                && $0["Config"]["Labels"]["tck"].string == "1" && $0["Config"]["Env"].array.contains { $0.string == "TCK=1" }
        }
        try await TCK.check("CTR-003", .POST, "/containers/{id}/start", id, expect: 204)
        try await TCK.check("CTR-004", .POST, "/containers/{id}/start", id, expect: 304, knownIssue: "#612 starting a running container answers 204")  // already started
        try await TCK.check("CTR-005", .GET, "/containers/{id}/json", name) {
            $0["State"]["Running"].bool == true && $0["State"]["Status"].string == "running"
                && $0["NetworkSettings"]["Networks"].keys.isEmpty == false
        }
        try await TCK.check("CTR-006", .DELETE, "/containers/{id}", id, expect: 409)  // running: needs force
        try await TCK.check("CTR-007", .DELETE, "/containers/{id}", id, query: ["force": "true"], expect: 204)
        try await TCK.check("CTR-008", .GET, "/containers/{id}/json", id, expect: 404) { $0["message"].string != nil }
    }

    @Test func createRejectsAnUnknownImage() async throws {
        try await TCK.check(
            "CTR-009", .POST, "/containers/create", json: ["Image": "tck-none.invalid/none:none", "Labels": TCK.labels], expect: 404
        ) { $0["message"].string != nil }
    }

    @Test func list() async throws {
        try await TCK.withContainer { id in
            try await TCK.check("CTR-010", .GET, "/containers/json") { reply in
                reply.json.array.contains {
                    $0["Id"].string == id && $0["State"].string == "running" && $0["Image"].string != nil && $0["Names"].raw is [Any]
                }
            }
            try await TCK.check("CTR-011", .GET, "/containers/json", query: ["all": "true", "filters": #"{"label":["tck=1"]}"#]) {
                $0.json.array.isEmpty == false && $0.json.array.allSatisfy { $0["Labels"]["tck"].string == "1" }
            }
            try await TCK.check("CTR-012", .GET, "/containers/json", query: ["filters": #"{"label":["tck=none"]}"#]) {
                $0.json.array.isEmpty
            }
        }
    }

    @Test func logs() async throws {
        try await TCK.withContainer(cmd: ["sh", "-c", "echo tck-out; echo tck-err >&2; sleep 300"]) { id in
            _ = try await TCK.eventually {
                try await TCK.request(.GET, "/containers/\(id)/logs", query: ["stdout": "true"]).text.contains("tck-out")
            }
            try await TCK.check("CTR-013", .GET, "/containers/{id}/logs", id, query: ["stdout": "true", "stderr": "true"]) {
                $0.text.contains("tck-out") && $0.text.contains("tck-err")
            }
            try await TCK.check(
                "CTR-014", .GET, "/containers/{id}/logs", id, query: ["stdout": "true"], knownIssue: "logs carry stderr as stdout"
            ) {
                $0.text.contains("tck-out") && !$0.text.contains("tck-err")
            }
        }
    }

    @Test func topAndStats() async throws {
        try await TCK.withContainer { id in
            try await TCK.check("CTR-015", .GET, "/containers/{id}/top", id) {
                $0["Titles"].array.contains { $0.string == "PID" } && $0["Processes"].array.isEmpty == false
            }
            try await TCK.check("CTR-016", .GET, "/containers/{id}/stats", id, query: ["stream": "false"]) {
                $0["memory_stats"].exists && $0["cpu_stats"].exists && $0["read"].string != nil
            }
        }
    }

    @Test func renameUpdateResize() async throws {
        try await TCK.withContainer(start: false) { id in
            let renamed = TCK.name()
            try await TCK.check("CTR-017", .POST, "/containers/{id}/rename", id, query: ["name": renamed], expect: 204)
            try await TCK.check("CTR-018", .GET, "/containers/{id}/json", renamed) { $0["Id"].string == id && $0["Name"].string == "/\(renamed)" }
        }
        try await TCK.withContainer { id in
            try await TCK.check(
                "CTR-045", .POST, "/containers/{id}/rename", id, query: ["name": TCK.name()], expect: 204,
                knownIssue: "a container that was started cannot be renamed")
            try await TCK.check("CTR-019", .POST, "/containers/{id}/update", id, json: ["RestartPolicy": ["Name": "no"]])
            try await TCK.check("CTR-020", .POST, "/containers/{id}/resize", id, query: ["h": "40", "w": "120"])
        }
    }

    @Test func pauseAndUnpause() async throws {
        try await TCK.withContainer { id in
            try await TCK.check(
                "CTR-021", .POST, "/containers/{id}/pause", id, expect: 204, knownIssue: "pause is not supported by Apple container")
            try await TCK.check(
                "CTR-022", .POST, "/containers/{id}/unpause", id, expect: 204, knownIssue: "unpause is not supported by Apple container")
        }
    }

    @Test func changes() async throws {
        try await TCK.withContainer { id in
            _ = try await TCK.request(.POST, "/containers/\(id)/exec", json: ["Cmd": ["touch", "/tck-changed"]])
            try await TCK.check("CTR-023", .GET, "/containers/{id}/changes", id, knownIssue: "changes is not implemented")
        }
    }

    @Test func archive() async throws {
        try await TCK.withContainer { id in
            try await TCK.check("CTR-024", .HEAD, "/containers/{id}/archive", id, query: ["path": "/etc/hostname"]) {
                $0.headers["x-docker-container-path-stat"] != nil
            }
            let tar = try await TCK.check("CTR-025", .GET, "/containers/{id}/archive", id, query: ["path": "/etc/hostname"]) {
                $0.data.count >= 512  // a tar is made of 512-byte blocks
            }
            try await TCK.check(
                "CTR-026", .PUT, "/containers/{id}/archive", id, query: ["path": "/tmp"], body: tar.data, contentType: "application/x-tar")
            try await TCK.check("CTR-027", .HEAD, "/containers/{id}/archive", id, query: ["path": "/tmp/hostname"])
            try await TCK.check("CTR-028", .HEAD, "/containers/{id}/archive", id, query: ["path": "/tck-none"], expect: 404)
        }
    }

    @Test func export() async throws {
        try await TCK.withContainer(start: false) { id in
            try await TCK.check("CTR-029", .GET, "/containers/{id}/export", id) { $0.data.count >= 512 }
        }
    }

    @Test func killAndWait() async throws {
        try await TCK.withContainer { id in
            try await TCK.check("CTR-030", .POST, "/containers/{id}/kill", id, query: ["signal": "SIGKILL"], expect: 204)
            try await TCK.check("CTR-031", .POST, "/containers/{id}/wait", id) { $0["StatusCode"].int == 137 }
            try await TCK.check("CTR-032", .GET, "/containers/{id}/json", id) {
                $0["State"]["Running"].bool == false && $0["State"]["ExitCode"].int == 137
            }
            try await TCK.check("CTR-033", .POST, "/containers/{id}/kill", id, expect: 409)  // not running
        }
    }

    @Test func waitReportsTheExitCode() async throws {
        try await TCK.withContainer(cmd: ["sh", "-c", "exit 7"]) { id in
            try await TCK.check("CTR-034", .POST, "/containers/{id}/wait", id) { $0["StatusCode"].int == 7 }
        }
    }

    @Test func stopAndRestart() async throws {
        try await TCK.withContainer { id in
            try await TCK.check("CTR-035", .POST, "/containers/{id}/restart", id, query: ["t": "1"], expect: 204)
            try await TCK.check("CTR-036", .GET, "/containers/{id}/json", id) { $0["State"]["Running"].bool == true }
            try await TCK.check("CTR-037", .POST, "/containers/{id}/stop", id, query: ["t": "1"], expect: 204)
            try await TCK.check("CTR-038", .POST, "/containers/{id}/stop", id, expect: 304)  // already stopped
            try await TCK.check("CTR-039", .GET, "/containers/{id}/json", id) { $0["State"]["Status"].string == "exited" }
        }
    }

    @Test func prune() async throws {
        // Scoped to a label of its own: an unfiltered prune would remove the user's containers, and
        // one on tck=1 those of the suites running beside this one.
        let scope = TCK.name()
        try await TCK.withContainer(start: false, config: ["Labels": ["tck": "1", "tck-prune": scope]]) { id in
            try await TCK.check(
                "CTR-040", .POST, "/containers/prune", query: ["filters": TCK.filters(["label": ["tck-prune=\(scope)"]])],
                knownIssue: "#615 prune reports container names instead of ids"
            ) { $0["ContainersDeleted"].array.contains { $0.string == id } && $0["SpaceReclaimed"].int != nil }
            try await TCK.check("CTR-041", .GET, "/containers/{id}/json", id, expect: 404)
        }
    }

    @Test func unknownContainerIsNotFound() async throws {
        try await TCK.check("CTR-042", .POST, "/containers/{id}/start", "tck-none", expect: 404) { $0["message"].string != nil }
        try await TCK.check("CTR-043", .DELETE, "/containers/{id}", "tck-none", expect: 404) { $0["message"].string != nil }
        try await TCK.check("CTR-044", .GET, "/containers/{id}/logs", "tck-none", query: ["stdout": "true"], expect: 404)
    }
}
