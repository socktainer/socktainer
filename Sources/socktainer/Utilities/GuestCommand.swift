import ContainerAPIClient
import ContainerResource
import Foundation

/// Runs `/bin/sh` with arguments as root in a running container and collects its exit
/// code, stdout, and stderr (capped by `drainCapped`).
enum GuestCommand {
    /// No pipes for the exec's output (file descriptors exhausted).
    struct PipeFailure: Error {}

    /// The exec could not be created or started.
    struct LaunchFailure: Error {
        let message: String
    }

    /// Waiting for the exec's exit failed.
    struct WaitFailure: Error {
        let underlying: any Error
    }

    static func run(
        container: ContainerSnapshot,
        shellArguments: [String]
    ) async throws -> (exitCode: Int32, stdout: Data, stderr: String) {
        var processConfig = container.configuration.initProcess
        processConfig.executable = "/bin/sh"
        processConfig.arguments = shellArguments
        processConfig.terminal = false
        processConfig.workingDirectory = "/"
        processConfig.user = .id(uid: 0, gid: 0)

        guard let pipes = StdioPipes.make([.stdout, .stderr]) else {
            throw PipeFailure()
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
            throw LaunchFailure(message: "Failed to exec into running container: \(error.localizedDescription)")
        }
        do {
            try await process.start()
        } catch {
            pipes.closeAfterHandoff()
            throw LaunchFailure(message: "Failed to exec into running container: \(error.localizedDescription)")
        }

        let stdoutReader = pipes.stdout!.read
        let stdoutTask = Task.detached { () -> Data in
            defer { try? stdoutReader.close() }
            var collected = Data()
            while let chunk = try? stdoutReader.read(upToCount: 1 << 16), !chunk.isEmpty {
                collected.append(chunk)
            }
            return collected
        }
        let stderrTask = drainCapped(pipes.stderr!.read)

        let exitCode: Int32
        do {
            exitCode = try await process.wait()
        } catch {
            throw WaitFailure(underlying: error)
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
    static func drainCapped(_ reader: FileHandle, limit: Int = 16 * 1024) -> Task<Data, Never> {
        Task.detached {
            defer { try? reader.close() }
            var collected = Data()
            while let chunk = try? reader.read(upToCount: 4096), !chunk.isEmpty {
                if collected.count < limit {
                    collected.append(chunk)
                }
            }
            return collected
        }
    }
}
