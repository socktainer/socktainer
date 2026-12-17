import ContainerAPIClient
import ContainerResource
import Foundation

/// Runs a `/bin/sh` script with positional arguments as root in a running container and
/// collects its exit code, stdout, and stderr (capped by `drainCapped`).
enum GuestCommand {
    typealias Output = (exitCode: Int32, stdout: Data, stderr: String)

    enum Failure: Error, CustomStringConvertible {
        /// No pipes for the exec's output (file descriptors exhausted).
        case pipes
        /// The exec could not be created or started.
        case launch(String)
        /// Waiting for the exec's exit failed.
        case wait(any Error)

        var description: String {
            switch self {
            case .pipes: "Failed to create stdio pipes"
            case .launch(let message): message
            case .wait(let error): "Failed waiting for exec in running container: \(error.localizedDescription)"
            }
        }
    }

    /// `environment` (`KEY=value` entries) replaces the container's own when given.
    static func run(
        container: ContainerSnapshot, script: String, arguments: [String] = [], environment: [String]? = nil
    ) async throws -> Output {
        var processConfig = container.configuration.initProcess
        processConfig.executable = "/bin/sh"
        processConfig.arguments = ["-c", script, "sh"] + arguments
        processConfig.terminal = false
        processConfig.workingDirectory = "/"
        processConfig.user = .id(uid: 0, gid: 0)
        if let environment { processConfig.environment = environment }

        guard let pipes = StdioPipes.make([.stdout, .stderr]) else {
            throw Failure.pipes
        }

        let process: ClientProcess
        do {
            process = try await ContainerClient().createProcess(
                containerId: container.id,
                processId: UUID().uuidString.lowercased(),
                configuration: processConfig,
                stdio: pipes.stdioArray
            )
        } catch {
            pipes.closeAll()
            throw Failure.launch("Failed to exec into running container: \(error.localizedDescription)")
        }
        do {
            try await process.start()
        } catch {
            pipes.closeAfterHandoff()
            throw Failure.launch("Failed to exec into running container: \(error.localizedDescription)")
        }

        let stdoutTask = drainCapped(pipes.stdout!.read, limit: .max, chunkSize: 1 << 16)
        let stderrTask = drainCapped(pipes.stderr!.read)

        let exitCode: Int32
        do {
            exitCode = try await process.wait()
        } catch {
            throw Failure.wait(error)
        }
        let stdout = await stdoutTask.value
        let stderr =
            String(data: await stderrTask.value, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (exitCode, stdout, stderr)
    }

    /// Read `reader` to EOF on a detached task, keeping at most about `limit`
    /// bytes, and close it when done. Draining to the end keeps a chatty guest
    /// process from blocking on a full stderr pipe; the cap keeps its output
    /// from growing daemon memory without bound.
    static func drainCapped(_ reader: FileHandle, limit: Int = 16 * 1024, chunkSize: Int = 4096) -> Task<Data, Never> {
        Task.detached {
            defer { try? reader.close() }
            var collected = Data()
            while let chunk = try? reader.read(upToCount: chunkSize), !chunk.isEmpty {
                if collected.count < limit {
                    collected.append(chunk)
                }
            }
            return collected
        }
    }
}
