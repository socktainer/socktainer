import ContainerAPIClient
import ContainerResource
import Foundation
import Synchronization
import Vapor

struct RESTContainerTop: Content {
    let Titles: [String]
    let Processes: [[String]]
}

/// `GET /containers/{id}/top` runs `ps` in the guest: moby runs it on the host and keeps
/// the container's PIDs, but a container's processes live in its own VM.
struct ContainerTopRoute: RouteCollection {
    /// Runs `script` in the container with the given `ps` arguments.
    typealias Runner = @Sendable (ContainerSnapshot, [String]) async throws -> GuestCommand.Output

    let client: ClientContainerProtocol
    /// The shell runs as the container's user, never root: it runs programs from the
    /// container, which its user may have replaced. Its environment is only Docker's default
    /// `PATH`, so the image's `LD_PRELOAD` or `PS_FORMAT` affect neither it nor `ps`. As
    /// that `ps` may be hostile, its output is capped and it is killed after `timeout`. It
    /// runs without the container's rlimits, which could keep it from starting.
    var run: Runner = {
        try await GuestCommand.run(
            container: $0, script: ContainerTopRoute.script, arguments: $1, environment: environment, asContainerUser: true,
            stdoutLimit: outputLimit, timeout: timeout, exitGrace: GuestCommand.exitGrace)
    }
    static let outputLimit = 16 << 20
    static let timeout = Duration.seconds(30)
    static let environment = ["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"]

    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(.GET, pattern: "/containers/{id}/top", use: handler)
    }

    /// moby splits `ps` output on ASCII whitespace only (`fieldsASCII`), so a command line
    /// with other Unicode spaces keeps them. Arguments are split the same way, which is more
    /// lenient than moby's split on single spaces. Splitting is by Unicode scalar, as a
    /// Character can join a separator with what follows (`\r\n`, a combining mark).
    static func fields(_ line: Substring) -> [String] {
        line.unicodeScalars.split { " \t\r\u{0B}\u{0C}".unicodeScalars.contains($0) }.map { String(Substring($0)) }
    }

    /// `ps_args` split into the arguments of `ps`, `-ef` when there are none. Like moby's
    /// `validatePSArgs`, renaming a column other than `pid` to `PID…` is refused, as it
    /// would hide the real PID column from `parse`.
    static func psArguments(_ psArgs: String) throws -> [String] {
        for match in psArgs.matches(of: #/\s+([^\s]*)=\s*(PID[^\s]*)/#.asciiOnlyCharacterClasses()) where match.1 != "pid" {
            throw Abort(.internalServerError, reason: "specifying \"\(match.1)=\(match.2)\" is not allowed")
        }
        let args = fields(Substring(psArgs))
        return args.isEmpty ? ["-ef"] : args
    }

    /// `sh -c` prints its own PID, then execs `ps`, so the row of the `ps` itself can be
    /// dropped. The arguments are passed as positional parameters, never through the shell.
    /// Images without `ps` (Debian and Ubuntu based ones lack procps) get `PID PPID CMD`
    /// read from `/proc`, where `ps_args` do not apply. Line breaks in a process name or
    /// argument become spaces, so each process stays on one line.
    static let script = """
        echo $$
        command -v ps >/dev/null 2>&1 && exec ps "$@"
        command -v tr >/dev/null 2>&1 || { echo 'top: neither ps nor tr found in container' >&2; exit 127; }
        echo 'PID PPID CMD'
        for d in /proc/[0-9]*; do
          p=${d#/proc/}
          s=$(tr '\\n' ' ' 2>/dev/null < "$d/stat") || continue
          set -- ${s##*) }
          c=$(tr '\\000\\n\\r' '   ' 2>/dev/null < "$d/cmdline")
          n=${s#*(}
          n=${n%) *}
          case $c in *[![:space:]]*) ;; *) c="[$n]" ;; esac
          printf '%s %s %s\\n' "$p" "$2" "$c"
        done
        """

    /// Parses the output of `script` like moby's `parsePSOutput`, but keeps short rows: the
    /// first line is the PID of `ps` itself, whose row is dropped; then titles; the last
    /// column takes the rest of each line.
    static func parse(_ output: String) throws -> RESTContainerTop {
        var lines = output.unicodeScalars.split(separator: "\n").map(Substring.init)
        let selfPID = lines.isEmpty ? nil : fields(lines.removeFirst()).first
        let titles = lines.first.map(fields) ?? []
        guard let pidIndex = titles.firstIndex(of: "PID") else {
            throw Abort(.internalServerError, reason: "Couldn't find PID field in ps output")
        }
        var processes: [[String]] = []
        // A `-` PID is a thread row (`ps m`); like moby, it is kept only when the process
        // row above it was. A short row has no PID, so its thread rows are dropped.
        var lastProcessKept = false
        for line in lines.dropFirst() {
            var row = fields(line)
            guard !row.isEmpty else { continue }
            let pid = pidIndex < row.count ? row[pidIndex] : nil
            if let pid, pid != "-", Int(pid) == nil {
                throw Abort(.internalServerError, reason: "Unexpected pid '\(pid)'")
            }
            if row.count > titles.count {
                let rest = row[(titles.count - 1)...].joined(separator: " ")
                row = Array(row[..<(titles.count - 1)]) + [rest]
            }
            if pid == "-" {
                if lastProcessKept { processes.append(row) }
                continue
            }
            lastProcessKept = pid != nil && pid != selfPID
            if pid != nil && pid == selfPID { continue }
            processes.append(row)
        }
        return RESTContainerTop(Titles: titles, Processes: processes)
    }

    private func notRunning(_ container: ContainerSnapshot) -> Abort {
        Abort(.conflict, reason: "container \(DockerContainerID.hexId(for: container)) is not running")
    }

    /// Whether a failed `ps` lost the race with a stop. A container running at lookup lost
    /// it once it is no longer running (or gone); one already stopping, once it is no longer
    /// stopping. It is looked up by its ID, as the reference may now match another container;
    /// a lookup that fails or takes longer than `stopRaceTimeout` tells nothing, so the
    /// original error stands.
    private func lostStopRace(_ container: ContainerSnapshot) async -> Bool {
        let client = client
        let lookup: Result<RuntimeStatus?, any Error>? = await withCheckedContinuation { continuation in
            let answer = FirstAnswer(continuation)
            // Detached, as the lookup may not answer at all.
            let timer = Task.detached {
                guard (try? await Task.sleep(for: Self.stopRaceTimeout)) != nil else { return }
                answer.resume(nil)
            }
            Task.detached {
                let result: Result<RuntimeStatus?, any Error>
                do {
                    result = .success(try await client.getContainer(id: container.id)?.status)
                } catch {
                    result = .failure(error)
                }
                timer.cancel()
                answer.resume(result)
            }
        }
        guard case .success(let status) = lookup else { return false }
        return status != .running && (container.status == .running || status != .stopping)
    }
    static let stopRaceTimeout = Duration.seconds(2)

    func handler(_ req: Request) async throws -> RESTContainerTop {
        guard let id = req.parameters.get("id") else {
            throw Abort(.badRequest, reason: "Container ID is required")
        }
        let psArgs = try Self.psArguments((req.query["ps_args"] as String?) ?? "")
        let resolved: ContainerSnapshot?
        do {
            resolved = try await client.getContainer(id: id)
        } catch ClientContainerError.ambiguousId(let reference, let matches) {
            throw Abort(.badRequest, reason: "ambiguous container reference \(reference): matches \(matches.joined(separator: ", "))")
        }
        guard let container = resolved else {
            throw Abort(.notFound, reason: "No such container: \(id)")
        }
        // A container in its stop grace period still runs its processes.
        guard container.status == .running || container.status == .stopping else {
            throw notRunning(container)
        }

        let result: GuestCommand.Output
        do {
            result = try await run(container, psArgs)
        } catch let failure as GuestCommand.Failure {
            switch failure {
            case .launch where container.status == .stopping:
                // A stopping VM refuses new execs.
                throw notRunning(container)
            case .launch, .wait, .outputTooLarge, .timedOut:
                if await lostStopRace(container) { throw notRunning(container) }
            case .pipes:
                break
            }
            var reason = "Error running ps: \(failure)"
            if case .launch = failure { reason += " (top needs /bin/sh in the container)" }
            throw Abort(.internalServerError, reason: reason)
        }
        guard result.exitCode == 0 else {
            if await lostStopRace(container) { throw notRunning(container) }
            // moby reports the first line of ps's stderr, or the exit status.
            let firstLine = result.stderr.split(whereSeparator: \.isNewline).first.map(String.init)
            throw Abort(.internalServerError, reason: "ps: \(firstLine ?? "exit status \(result.exitCode)")")
        }
        let top = try Self.parse(String(decoding: result.stdout, as: UTF8.self))
        if let broadcaster = req.application.storage[EventBroadcasterKey.self] {
            await broadcaster.broadcast(DockerEvent.containerEvent("top", container: container))
        }
        return top
    }
}

/// Resumes its continuation with the first value given.
private final class FirstAnswer<Value: Sendable>: Sendable {
    private let continuation: Mutex<CheckedContinuation<Value, Never>?>
    init(_ continuation: CheckedContinuation<Value, Never>) { self.continuation = Mutex(continuation) }
    func resume(_ value: Value) { continuation.withLock { $0.take() }?.resume(returning: value) }
}
