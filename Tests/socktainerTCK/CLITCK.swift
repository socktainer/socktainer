import Foundation
import Testing

/// What only a real client shows: the hijacked attach/exec streams, exit codes, stdin. Needs the
/// `docker` CLI in `PATH`.
@Suite(.enabled(if: TCK.enabled && TCK.dockerCLI != nil), .serialized, .timeLimit(.minutes(10)))
struct CLITCK {
    static let runEndpoints = [
        "POST /containers/create", "POST /containers/{id}/attach", "POST /containers/{id}/start", "POST /containers/{id}/wait",
        "DELETE /containers/{id}",
    ]
    static let execEndpoints = ["POST /containers/{id}/exec", "POST /exec/{id}/start", "GET /exec/{id}/json"]

    @Test func run() async throws {
        let base = ["run", "--rm", "--label", "tck=1"]
        try await TCK.cli("CLI-001", covers: Self.runEndpoints, base + [TCK.image, "echo", "tck-hello"]) { out, _ in out == "tck-hello\n" }
        try await TCK.cli("CLI-002", covers: Self.runEndpoints, base + [TCK.image, "sh", "-c", "exit 7"], expectExit: 7)
        try await TCK.cli("CLI-003", covers: Self.runEndpoints, base + [TCK.image, "sh", "-c", "echo out; echo err >&2"]) { out, err in
            out == "out\n" && err == "err\n"
        }
        try await TCK.cli("CLI-004", covers: Self.runEndpoints, uses: ["stream", "stdin", "stdout", "stderr"], base + ["-i", TCK.image, "cat"], stdin: Data("tck-stdin\n".utf8)) {
            out, _ in
            out == "tck-stdin\n"
        }
        try await TCK.cli("CLI-005", covers: Self.runEndpoints, base + ["-e", "TCK=env", "-w", "/tmp", TCK.image, "sh", "-c", "echo $TCK $(pwd)"]) {
            out, _ in out == "env /tmp\n"
        }
    }

    @Test func exec() async throws {
        try await TCK.withContainer { id in
            try await TCK.cli("CLI-006", covers: Self.execEndpoints, ["exec", id, "echo", "tck-hello"]) { out, _ in out == "tck-hello\n" }
            try await TCK.cli("CLI-007", covers: Self.execEndpoints, ["exec", id, "sh", "-c", "exit 7"], expectExit: 7)
            try await TCK.cli("CLI-008", covers: Self.execEndpoints, ["exec", id, "sh", "-c", "echo out; echo err >&2"]) { out, err in
                out == "out\n" && err == "err\n"
            }
            try await TCK.cli("CLI-009", covers: Self.execEndpoints, ["exec", "-i", id, "cat"], stdin: Data("tck-stdin\n".utf8)) { out, _ in
                out == "tck-stdin\n"
            }
            try await TCK.cli(
                "CLI-010", covers: Self.execEndpoints, ["exec", "-e", "TCK=env", "-w", "/tmp", "-u", "nobody", id, "sh", "-c", "echo $TCK $(pwd) $(id -un)"]
            ) { out, _ in out == "env /tmp nobody\n" }
            try await TCK.cli("CLI-011", covers: Self.execEndpoints, ["exec", id, "tck-none"], expectExit: 127)
        }
    }

    @Test func logs() async throws {
        try await TCK.withContainer(cmd: ["sh", "-c", "echo tck-out; echo tck-err >&2; sleep 300"]) { id in
            _ = try await TCK.eventually { try await TCK.docker(["logs", id]).out.contains("tck-out") }
            try await TCK.cli("CLI-012", covers: ["GET /containers/{id}/logs"], ["logs", id]) { out, err in
                (out + err).contains("tck-out") && (out + err).contains("tck-err")
            }
            try await TCK.cli("CLI-018", covers: ["GET /containers/{id}/logs"], ["logs", id], knownIssue: "logs carry stderr as stdout") {
                out, err in out == "tck-out\n" && err == "tck-err\n"
            }
        }
    }

    @Test func copy() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(TCK.name())
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try Data("tck-copied\n".utf8).write(to: scratch.appendingPathComponent("in.txt"))

        try await TCK.withContainer { id in
            try await TCK.cli(
                "CLI-013", covers: ["PUT /containers/{id}/archive", "HEAD /containers/{id}/archive"],
                ["cp", scratch.appendingPathComponent("in.txt").path, "\(id):/tmp/copied.txt"])
            try await TCK.cli("CLI-014", covers: Self.execEndpoints, ["exec", id, "cat", "/tmp/copied.txt"]) { out, _ in out == "tck-copied\n" }
            try await TCK.cli(
                "CLI-015", covers: ["GET /containers/{id}/archive", "HEAD /containers/{id}/archive"],
                ["cp", "\(id):/tmp/copied.txt", scratch.appendingPathComponent("out.txt").path])
        }
        #expect((try? String(contentsOf: scratch.appendingPathComponent("out.txt"), encoding: .utf8)) == "tck-copied\n")
    }

    @Test func build() async throws {
        let repo = TCK.name()
        let context = FileManager.default.temporaryDirectory.appendingPathComponent(repo)
        try FileManager.default.createDirectory(at: context, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: context) }
        try Data("FROM \(TCK.image)\nRUN echo tck-built > /tck\nCMD [\"cat\", \"/tck\"]\n".utf8).write(to: context.appendingPathComponent("Dockerfile"))

        // --load: a buildx builder with its own driver would otherwise leave the image in its cache.
        try await TCK.cli("CLI-016", covers: ["POST /build"], ["build", "--load", "-t", "\(repo):v1", context.path])
        try await TCK.cli("CLI-017", covers: Self.runEndpoints, ["run", "--rm", "--label", "tck=1", "\(repo):v1"]) { out, _ in
            out == "tck-built\n"
        }
        _ = try await TCK.request(.DELETE, "/images/\(repo):v1")
    }
}
