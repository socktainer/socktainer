import Foundation
import Testing

/// What a real project does: several containers that find each other by name.
@Suite(.enabled(if: TCK.enabled && TCK.dockerCLI != nil), .serialized, .timeLimit(.minutes(10)))
struct ScenariosTCK {
    static let networked = CLITCK.runEndpoints + ["POST /networks/create", "DELETE /networks/{id}"]
    static let hasCompose: Bool = {
        guard let docker = TCK.dockerCLI else { return false }
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: docker)
        probe.arguments = ["compose", "version"]
        probe.standardOutput = FileHandle.nullDevice
        probe.standardError = FileHandle.nullDevice
        return (try? probe.run()) != nil
            && {
                probe.waitUntilExit()
                return probe.terminationStatus == 0
            }()
    }()

    /// On a user-defined network, a container reaches another one by its name and by an alias.
    @Test func containersResolveEachOtherByName() async throws {
        let network = TCK.name()
        let server = TCK.name()
        try await TCK.cli("SCN-001", covers: Self.networked, ["network", "create", "--label", "tck=1", network])
        try await TCK.cli(
            "SCN-002", covers: Self.networked,
            ["run", "-d", "--name", server, "--label", "tck=1", "--network", network, "--network-alias", "tck-alias", TCK.image] + RunOptionsTCK.httpServer)
        let client = ["run", "--rm", "--label", "tck=1", "--network", network, TCK.image, "wget", "-q", "-T", "5", "-O", "-"]
        _ = try await TCK.eventually(seconds: 15) { try await TCK.docker(client + ["http://\(server):8080"]).out == "tck-served" }
        try await TCK.cli("SCN-003", covers: Self.networked, client + ["http://\(server):8080"]) { out, _ in out == "tck-served" }
        try await TCK.cli("SCN-004", covers: Self.networked, client + ["http://tck-alias:8080"]) { out, _ in out == "tck-served" }
        _ = try await TCK.request(.DELETE, "/containers/\(server)", query: ["force": "true"])
        try await TCK.cli("SCN-005", covers: Self.networked, ["network", "rm", network])
    }

    /// The same through Compose: `up`, one service calling the other by its service name, `down`.
    @Test(.enabled(if: ScenariosTCK.hasCompose)) func composeProject() async throws {
        let project = TCK.name()
        let directory = TCK.outDir.appendingPathComponent(project)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = String(decoding: try JSONSerialization.data(withJSONObject: RunOptionsTCK.httpServer), as: UTF8.self)
        let compose = """
            services:
              web:
                image: \(TCK.image)
                labels: { tck: "1" }
                command: \(server)
              client:
                image: \(TCK.image)
                labels: { tck: "1" }
                command: ["sleep", "300"]
                depends_on: [web]
            networks:
              default:
                labels: { tck: "1" }
            """
        try Data(compose.utf8).write(to: directory.appendingPathComponent("compose.yaml"))
        let base = ["compose", "-p", project, "-f", directory.appendingPathComponent("compose.yaml").path]
        let covers = Self.networked + CLITCK.execEndpoints

        try await TCK.cli("SCN-010", covers: covers, base + ["up", "-d"])
        let call = base + ["exec", "-T", "client", "wget", "-q", "-T", "5", "-O", "-", "http://web:8080"]
        _ = try await TCK.eventually(seconds: 15) { try await TCK.docker(call).out == "tck-served" }
        try await TCK.cli("SCN-011", covers: covers, call) { out, _ in out == "tck-served" }
        try await TCK.cli("SCN-012", covers: covers, base + ["ps", "--format", "{{.Service}}"]) { out, _ in
            out.contains("web") && out.contains("client")
        }
        try await TCK.cli("SCN-013", covers: covers, base + ["down", "-v", "-t", "1"])
    }
}
