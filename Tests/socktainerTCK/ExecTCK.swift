import Foundation
import Testing

@Suite(.enabled(if: TCK.enabled), .serialized, .timeLimit(.minutes(5)))
struct ExecTCK {
    @Test func detachedExecReportsItsExitCode() async throws {
        try await TCK.withContainer { id in
            let created = try await TCK.check(
                "EXE-001", .POST, "/containers/{id}/exec", id, json: ["Cmd": ["sh", "-c", "exit 3"]], expect: 201
            ) { $0["Id"].string != nil }
            let exec = created["Id"].string ?? "tck-none"

            try await TCK.check("EXE-002", .GET, "/exec/{id}/json", exec) {
                $0["ID"].string == exec && $0["ContainerID"].string == id && $0["Running"].bool == false
            }
            try await TCK.check("EXE-003", .POST, "/exec/{id}/start", exec, json: ["Detach": true])
            _ = try await TCK.eventually {
                let state = try await TCK.request(.GET, "/exec/\(exec)/json")
                return state["Running"].bool == false && state["ExitCode"].int == 3
            }
            try await TCK.check("EXE-004", .GET, "/exec/{id}/json", exec) { $0["Running"].bool == false && $0["ExitCode"].int == 3 }
        }
    }

    @Test func resize() async throws {
        try await TCK.withContainer { id in
            let created = try await TCK.request(
                .POST, "/containers/\(id)/exec", json: ["Cmd": ["sleep", "30"], "Tty": true, "AttachStdout": true])
            let exec = created["Id"].string ?? "tck-none"
            _ = try await TCK.request(.POST, "/exec/\(exec)/start", json: ["Detach": true, "Tty": true])
            _ = try await TCK.eventually { try await TCK.request(.GET, "/exec/\(exec)/json")["Running"].bool == true }
            try await TCK.check("EXE-005", .POST, "/exec/{id}/resize", exec, query: ["h": "40", "w": "120"])
        }
    }

    @Test func errors() async throws {
        try await TCK.check("EXE-006", .GET, "/exec/{id}/json", "tck-none", expect: 404) { $0["message"].string != nil }
        try await TCK.check("EXE-007", .POST, "/containers/{id}/exec", "tck-none", json: ["Cmd": ["true"]], expect: 404)
        try await TCK.withContainer(start: false) { id in
            try await TCK.check("EXE-008", .POST, "/containers/{id}/exec", id, json: ["Cmd": ["true"]], expect: 409)  // not running
        }
    }
}
