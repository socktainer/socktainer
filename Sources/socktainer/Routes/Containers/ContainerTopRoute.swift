import ContainerAPIClient
import ContainerResource
import Foundation
import Vapor

struct ContainerTopQuery: Content {
    let ps_args: String?
}

struct RESTContainerTop: Content {
    let Titles: [String]
    let Processes: [[String]]
}

/// `GET /containers/{id}/top` runs `ps` in the guest: moby runs it on the host and keeps
/// the container's PIDs, but a container's processes live in its own VM.
struct ContainerTopRoute: RouteCollection {
    typealias Runner = @Sendable (ContainerSnapshot, [String]) async throws -> (exitCode: Int32, stdout: Data, stderr: String)

    let client: ClientContainerProtocol
    var run: Runner = { try await GuestCommand.run(container: $0, shellArguments: $1) }

    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(.GET, pattern: "/containers/{id}/top", use: handler)
    }

    struct PSOutputError: Error, CustomStringConvertible {
        let description: String
    }

    /// moby splits `ps` output on ASCII whitespace only (`fieldsASCII`), so a command line
    /// with other Unicode spaces keeps them. Arguments are split the same way, which is more
    /// lenient than moby's split on single spaces.
    static func fields(_ line: Substring) -> [String] {
        line.split { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\u{0B}" || $0 == "\u{0C}" }.map(String.init)
    }

    /// `sh -c` prints its own PID, then execs `ps`, so the row of the `ps` itself can be
    /// dropped. The arguments are passed as positional parameters, never through the shell.
    /// Images without `ps` (Debian and Ubuntu based ones lack procps) get `PID PPID CMD`
    /// read from `/proc`, where `ps_args` do not apply. Line breaks in a process name or
    /// argument become spaces, so each process stays on one line.
    static func shellArguments(psArgs: String) -> [String] {
        ["-c", script, "sh"] + fields(Substring(psArgs))
    }

    static let script = """
        echo $$
        command -v ps >/dev/null 2>&1 && exec ps "$@"
        command -v tr >/dev/null 2>&1 || { echo 'top: neither ps nor tr found in container' >&2; exit 127; }
        echo 'PID PPID CMD'
        for d in /proc/[0-9]*; do
          p=${d#/proc/}
          [ "$p" = "$$" ] && continue
          s=$(tr '\\n' ' ' 2>/dev/null < "$d/stat") || continue
          set -- ${s##*) }
          c=$(tr '\\000\\n' '  ' 2>/dev/null < "$d/cmdline")
          if [ -z "$c" ]; then
            c=$(tr '\\n' ' ' 2>/dev/null < "$d/comm")
            c="[${c% }]"
          fi
          printf '%s %s %s\\n' "$p" "$2" "$c"
        done
        """

    /// Parses the output of `shellArguments` like moby's `parsePSOutput` (more leniently: a
    /// non-numeric PID or a short row is kept): the first
    /// line is the PID of `ps` itself, whose row is dropped; then titles, and the last
    /// column takes the rest of each line.
    static func parse(_ output: String) throws -> RESTContainerTop {
        var lines = output.split(separator: "\n", omittingEmptySubsequences: true)
        let selfPID = lines.isEmpty ? nil : String(lines.removeFirst()).trimmingCharacters(in: .whitespaces)
        let titles = lines.first.map(fields) ?? []
        guard let pidIndex = titles.firstIndex(of: "PID") else {
            throw PSOutputError(description: "Couldn't find PID field in ps output")
        }
        var processes: [[String]] = []
        // A `-` PID is a thread row (`ps m`); it belongs to the process row above it.
        var droppingThreads = false
        for line in lines.dropFirst() {
            var row = fields(line)
            guard !row.isEmpty else { continue }
            if row.count > titles.count {
                let rest = row[(titles.count - 1)...].joined(separator: " ")
                row = Array(row[..<(titles.count - 1)]) + [rest]
            }
            let pid = pidIndex < row.count ? row[pidIndex] : nil
            if pid == "-" {
                if droppingThreads { continue }
            } else {
                droppingThreads = pid == selfPID
                if droppingThreads { continue }
            }
            processes.append(row)
        }
        return RESTContainerTop(Titles: titles, Processes: processes)
    }

    func handler(_ req: Request) async throws -> RESTContainerTop {
        guard let id = req.parameters.get("id") else {
            throw Abort(.badRequest, reason: "Container ID is required")
        }
        let query = try req.query.decode(ContainerTopQuery.self)

        let container: ContainerSnapshot
        do {
            guard let found = try await client.getContainer(id: id) else {
                throw Abort(.notFound, reason: "No such container: \(id)")
            }
            container = found
        } catch ClientContainerError.ambiguousId(let reference, let matches) {
            throw Abort(.badRequest, reason: "ambiguous container reference \(reference): matches \(matches.joined(separator: ", "))")
        }
        // A container in its stop grace period still runs its processes.
        guard container.status == .running || container.status == .stopping else {
            throw Abort(.conflict, reason: "container \(DockerContainerID.hexId(for: container)) is not running")
        }

        let trimmed = query.ps_args?.trimmingCharacters(in: .whitespaces) ?? ""
        let result: (exitCode: Int32, stdout: Data, stderr: String)
        do {
            result = try await run(container, Self.shellArguments(psArgs: trimmed.isEmpty ? "-ef" : trimmed))
        } catch is GuestCommand.PipeFailure {
            throw Abort(.internalServerError, reason: "Error running ps: failed to create stdio pipes")
        } catch let failure as GuestCommand.LaunchFailure {
            throw Abort(.internalServerError, reason: "Error running ps: \(failure.message)")
        } catch let failure as GuestCommand.WaitFailure {
            throw Abort(.internalServerError, reason: "Error running ps: \(failure.underlying.localizedDescription)")
        }
        guard result.exitCode == 0 else {
            // moby reports the first line of ps's stderr, or the exit status.
            let firstLine = result.stderr.split(separator: "\n").first.map(String.init)
            throw Abort(.internalServerError, reason: firstLine ?? "ps: exit status \(result.exitCode)")
        }
        let top: RESTContainerTop
        do {
            top = try Self.parse(String(decoding: result.stdout, as: UTF8.self))
        } catch let error as PSOutputError {
            throw Abort(.internalServerError, reason: error.description)
        }
        if let broadcaster = req.application.storage[EventBroadcasterKey.self] {
            await broadcaster.broadcast(DockerEvent.containerEvent("top", container: container))
        }
        return top
    }
}
