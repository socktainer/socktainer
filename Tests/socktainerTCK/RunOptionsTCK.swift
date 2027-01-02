import Foundation
import Testing

/// The options of `docker run`, that is the body of `POST /containers/create`: each is set, then
/// observed from inside the container or through inspect. Needs the `docker` CLI in `PATH`.
@Suite(.enabled(if: TCK.enabled && TCK.dockerCLI != nil), .serialized, .timeLimit(.minutes(10)))
struct RunOptionsTCK {
    static let run = CLITCK.runEndpoints
    static let create = ["POST /containers/create", "GET /containers/{id}/json"]
    typealias Row = (id: String, options: [String], command: [String], exit: Int32, expected: String)

    /// `docker run --rm <options> <image> <command>` must exit with `exit` and print `expected`.
    static let inside: [Row] = [
        ("RUN-001", ["--entrypoint", "echo"], ["tck-entrypoint"], 0, "tck-entrypoint\n"),
        ("RUN-002", ["-u", "1000:1000"], ["sh", "-c", "id -u; id -g"], 0, "1000\n1000\n"),
        ("RUN-003", ["--hostname", "tck-host"], ["hostname"], 0, "tck-host\n"),
        ("RUN-004", ["--add-host", "tck.test:10.11.12.13"], ["sh", "-c", "grep -c '10.11.12.13.*tck.test' /etc/hosts"], 0, "1\n"),
        ("RUN-005", ["--tmpfs", "/scratch"], ["sh", "-c", "grep -c ' /scratch tmpfs ' /proc/mounts"], 0, "1\n"),
        ("RUN-006", ["--read-only"], ["sh", "-c", "touch /tck 2>/dev/null; echo $?"], 0, "1\n"),
        ("RUN-007", ["-t"], ["sh", "-c", "test -t 1 && echo tty"], 0, "tty\r\n"),
        ("RUN-008", ["--init"], ["sh", "-c", "test $$ -ne 1 && echo not-pid-1"], 0, "not-pid-1\n"),
        ("RUN-009", ["--platform", "linux/arm64"], ["uname", "-m"], 0, "aarch64\n"),
        ("RUN-010", ["-e", "A=1", "-e", "B=two words"], ["sh", "-c", "echo $A-$B"], 0, "1-two words\n"),
        ("RUN-011", ["--memory", "256m"], ["sh", "-c", "cat /sys/fs/cgroup/memory.max"], 0, "268435456\n"),
        ("RUN-012", ["--dns", "9.9.9.9"], ["sh", "-c", "grep -c 9.9.9.9 /etc/resolv.conf"], 0, "1\n"),
    ]
    /// Socktainer options that do not take effect yet.
    static let knownIssues: [String: String] = [:]

    @Test func optionsSeenFromInside() async throws {
        for row in Self.inside {
            try await TCK.cli(
                row.id, covers: Self.run, ["run", "--rm", "--label", "tck=1"] + row.options + [TCK.image] + row.command, expectExit: row.exit,
                knownIssue: Self.knownIssues[row.id]
            ) { out, _ in out == row.expected }
        }
    }

    @Test func optionsSeenByInspect() async throws {
        let name = TCK.name()
        _ = try await TCK.docker([
            "create", "--name", name, "--label", "tck=1", "--label", "tck-option=set", "--memory", "256m", "--cpus", "2", "--stop-signal", "SIGKILL",
            "--workdir", "/tmp", "--user", "nobody", "--env", "TCK=1", TCK.image, "sleep", "300",
        ])
        let format = "{{.HostConfig.Memory}} {{.HostConfig.NanoCpus}} {{.Config.StopSignal}} {{.Config.WorkingDir}} {{.Config.User}} {{index .Config.Labels \"tck-option\"}}"
        try await TCK.cli(
            "RUN-020", covers: Self.create, ["inspect", "-f", format, name], knownIssue: "#630 inspect has no HostConfig.Memory and NanoCpus"
        ) { out, _ in
            out == "268435456 2000000000 SIGKILL /tmp nobody set\n"
        }
        _ = try await TCK.request(.DELETE, "/containers/\(name)", query: ["force": "true"])
    }

    @Test func mounts() async throws {
        // Under the repository, not the temporary directory: a VM-based engine shares the home only.
        let shared = TCK.outDir.appendingPathComponent(TCK.name())
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: shared) }
        try Data("tck-bind\n".utf8).write(to: shared.appendingPathComponent("in.txt"))
        let base = ["run", "--rm", "--label", "tck=1"]

        try await TCK.cli("RUN-030", covers: Self.run, base + ["-v", "\(shared.path):/shared", TCK.image, "cat", "/shared/in.txt"]) { out, _ in
            out == "tck-bind\n"
        }
        try await TCK.cli(
            "RUN-031", covers: Self.run, base + ["-v", "\(shared.path):/shared", TCK.image, "sh", "-c", "echo tck-written > /shared/out.txt"])
        let written = try? String(contentsOf: shared.appendingPathComponent("out.txt"), encoding: .utf8)
        try await TCK.cli("RUN-032", covers: Self.run, base + ["-v", "\(shared.path):/shared:ro", TCK.image, "sh", "-c", "touch /shared/x 2>/dev/null; echo $?"]) {
            out, _ in out == "1\n" && written == "tck-written\n"
        }

        // A named volume keeps its content from one container to the next.
        let volume = TCK.name()
        _ = try await TCK.request(.POST, "/volumes/create", json: ["Name": volume, "Labels": TCK.labels])
        try await TCK.cli("RUN-033", covers: Self.run, base + ["-v", "\(volume):/data", TCK.image, "sh", "-c", "echo tck-kept > /data/file"])
        try await TCK.cli("RUN-034", covers: Self.run, base + ["-v", "\(volume):/data", TCK.image, "cat", "/data/file"]) { out, _ in
            out == "tck-kept\n"
        }
        _ = try await TCK.request(.DELETE, "/volumes/\(volume)")
    }

    /// A one-line HTTP server from the test image's own tools. It reads the whole request before
    /// it answers: closing a socket with unread data resets the connection under the client.
    static let httpServer = httpServer(serving: "tck-served")
    static func httpServer(serving body: String) -> [String] {
        [
            "nc", "-lk", "-p", "8080", "-e", "sh", "-c",
            #"while read -r line && [ "$line" != "$(printf '\r')" ]; do :; done; "#
                + "printf 'HTTP/1.0 200 OK\\r\\nContent-Type: text/plain\\r\\nContent-Length: \(body.utf8.count)\\r\\n\\r\\n\(body)'",
        ]
    }

    @Test func publishedPortIsReachableFromTheHost() async throws {
        let name = TCK.name()
        let port = Int.random(in: 40000..<50000)
        try await TCK.cli(
            "RUN-040", covers: Self.create + ["POST /containers/{id}/start"],
            ["run", "-d", "--name", name, "--label", "tck=1", "-p", "\(port):8080", TCK.image] + Self.httpServer)
        let reachable = try await TCK.eventually(seconds: 15) {
            try await TCK.run("/usr/bin/curl", ["-s", "--max-time", "2", "http://127.0.0.1:\(port)"]).out == "tck-served"
        }
        try await TCK.cli("RUN-041", covers: Self.create, ["port", name]) { out, _ in
            out.contains("8080/tcp") && out.contains(":\(port)") && reachable
        }
        _ = try await TCK.request(.DELETE, "/containers/\(name)", query: ["force": "true"])
    }

    @Test func healthcheck() async throws {
        let name = TCK.name()
        _ = try await TCK.docker([
            "run", "-d", "--name", name, "--label", "tck=1", "--health-cmd", "true", "--health-interval", "1s", TCK.image, "sleep", "300",
        ])
        let healthy = try await TCK.eventually(seconds: 20) {
            try await TCK.request(.GET, "/containers/\(name)/json")["State"]["Health"]["Status"].string == "healthy"
        }
        try await TCK.cli("RUN-050", covers: Self.create, ["inspect", "-f", "{{.State.Health.Status}}", name]) {
            out, _ in out == "healthy\n" && healthy
        }
        _ = try await TCK.request(.DELETE, "/containers/\(name)", query: ["force": "true"])
    }
}
