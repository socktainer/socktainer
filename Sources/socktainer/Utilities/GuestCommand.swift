import ContainerAPIClient
import ContainerResource
import Foundation
import Logging
import Synchronization

/// Runs a `/bin/sh` script with positional arguments as root in a running container and
/// collects its exit code, stdout, and stderr (capped by `drainCapped`).
enum GuestCommand {
    typealias Output = (exitCode: Int32, stdout: Data, stderr: String)

    enum Failure: Error, CustomStringConvertible {
        /// No pipes for the exec's output (file descriptors exhausted).
        case pipes
        /// The exec could not be created or started.
        case launch(any Error)
        /// Waiting for the exec's exit failed.
        case wait(any Error)
        /// The exec wrote more than the given number of bytes to stdout.
        case outputTooLarge(Int)
        /// The exec did not finish within the given time and was killed.
        case timedOut(Duration)

        var description: String {
            switch self {
            case .pipes: "Failed to create stdio pipes"
            case .launch(let error): "Failed to exec into running container: \(error.localizedDescription)"
            case .wait(let error): "Failed waiting for exec in running container: \(error.localizedDescription)"
            case .outputTooLarge(let limit): "Exec output exceeded \(limit) bytes"
            case .timedOut(let timeout): "Exec did not finish within \(timeout)"
            }
        }
    }

    /// The exec's process: `/bin/sh -c script` with `arguments`, as root unless `asContainerUser`.
    /// `environment` (`KEY=value` entries) replaces the container's own when given.
    static func processConfiguration(
        container: ContainerSnapshot, script: String, arguments: [String] = [], environment: [String]? = nil,
        asContainerUser: Bool = false
    ) -> ProcessConfiguration {
        var processConfig = ClientArchiveService.helperProcessConfiguration(from: container)
        processConfig.executable = "/bin/sh"
        processConfig.arguments = ["-c", script, "sh"] + arguments
        processConfig.terminal = false
        processConfig.workingDirectory = "/"
        if !asContainerUser { processConfig.user = .id(uid: 0, gid: 0) }
        if let environment { processConfig.environment = environment }
        return processConfig
    }

    /// Fails with `.outputTooLarge`, after killing the exec, once stdout exceeds `stdoutLimit`
    /// bytes, and with `.timedOut` when launching, running, and reading the exec do not end
    /// within `timeout`. With `exitGrace`, the output is read for at most that long once the
    /// exec has exited; otherwise to EOF. Cancelling the caller kills the exec and fails
    /// with `CancellationError`. An exec launched after that is started before it is killed,
    /// so `script` must be safe to run unattended.
    static func run(
        container: ContainerSnapshot, script: String, arguments: [String] = [], environment: [String]? = nil,
        asContainerUser: Bool = false, stdoutLimit: Int = .max, timeout: Duration? = nil, exitGrace: Duration? = nil
    ) async throws -> Output {
        let processConfig = processConfiguration(
            container: container, script: script, arguments: arguments, environment: environment, asContainerUser: asContainerUser)
        return try await run(stdoutLimit: stdoutLimit, timeout: timeout, exitGrace: exitGrace) { stdio in
            try await ContainerClient().createProcess(
                containerId: container.id,
                processId: UUID().uuidString.lowercased(),
                configuration: processConfig,
                stdio: stdio
            )
        }
    }

    /// Creates an exec with the given stdio, as `ContainerClient.createProcess` does.
    typealias Launch = @Sendable ([FileHandle?]) async throws -> any ClientProcess

    static func run(
        stdoutLimit: Int = .max, timeout: Duration? = nil, exitGrace: Duration? = nil, logger: Logger = GuestCommand.logger,
        launch: @escaping Launch
    ) async throws -> Output {
        guard let pipes = StdioPipes.make([.stdout, .stderr]) else {
            throw Failure.pipes
        }
        let outcome = Outcome()
        // Detached, as `createProcess`, `start`, and `wait` may not answer at all.
        Task.detached {
            do {
                outcome.finish(.success(try await execute(pipes, outcome, stdoutLimit: stdoutLimit, exitGrace: exitGrace, logger: logger, launch: launch)))
            } catch {
                outcome.finish(.failure(error))
            }
        }
        let timer = timeout.map { timeout in
            Task.detached {
                guard (try? await Task.sleep(for: timeout)) != nil else { return }
                outcome.abort(Failure.timedOut(timeout))
            }
        }
        defer { timer?.cancel() }
        // `onCancel` runs at once for a caller cancelled already.
        return try await withTaskCancellationHandler {
            try await outcome.value.get()
        } onCancel: {
            outcome.abort(CancellationError())
        }
    }

    private static func execute(
        _ pipes: StdioPipes, _ outcome: Outcome, stdoutLimit: Int, exitGrace: Duration?, logger: Logger, launch: Launch
    ) async throws -> Output {
        // The read ends are ours from the start: read them before launching, so that a
        // timeout during a launch or start that does not answer still stops the reads.
        // One byte past the limit tells a full output from one that overflowed.
        let limited = stdoutLimit < .max
        var onLimit: (@Sendable () -> Void)?
        if limited { onLimit = { @Sendable in outcome.abort(Failure.outputTooLarge(stdoutLimit)) } }
        let stdoutDrain = drain(pipes.stdout!.read, limit: limited ? stdoutLimit + 1 : .max, chunkSize: 1 << 16, onLimit: onLimit)
        let stderrDrain = drain(pipes.stderr!.read)
        guard outcome.attach([stdoutDrain, stderrDrain]) else {
            stdoutDrain.cancel()
            stderrDrain.cancel()
            closeWriteEnds(pipes)
            throw CancellationError()
        }

        // The write ends are the launch's once it succeeds, and stay with one that never
        // returns: nothing here closes them while it may use them.
        let process: any ClientProcess
        do {
            process = try await launch(pipes.stdioArray)
        } catch {
            stdoutDrain.cancel()
            stderrDrain.cancel()
            closeWriteEnds(pipes)
            throw Failure.launch(error)
        }
        guard outcome.attach(process) else {
            // Aborted while launching, which cancelled the drains: the caller is gone. The
            // runtime refuses to kill an exec not started and keeps its stdio until the
            // container stops, so it is started to be killed.
            try? await process.start()
            try? await process.kill(SIGKILL)
            throw CancellationError()
        }
        do {
            try await process.start()
        } catch {
            // The drains close the read ends; there is no stdin write end.
            stdoutDrain.cancel()
            stderrDrain.cancel()
            // The exec may have started with its reply lost. Not awaited, as in `abort`.
            Task.detached { try? await process.kill(SIGKILL) }
            throw Failure.launch(error)
        }
        if outcome.isSettled {
            // Aborted while starting: its kill may have come before the exec ran.
            try? await process.kill(SIGKILL)
            throw CancellationError()
        }

        let exitCode: Int32
        do {
            exitCode = try await process.wait()
        } catch {
            stdoutDrain.cancel()
            stderrDrain.cancel()
            // The exec may still run after a lost wait reply. Not awaited, as in `abort`.
            Task.detached { try? await process.kill(SIGKILL) }
            throw Failure.wait(error)
        }
        let stdoutData: Data
        let stderrData: Data
        if let exitGrace {
            (stdoutData, stderrData) = await finish(stdoutDrain, stderrDrain, grace: exitGrace)
        } else {
            (stdoutData, stderrData) = (await stdoutDrain.value, await stderrDrain.value)
        }
        var stdout = try checkLimit(stdoutData, stdoutLimit)
        if stdoutDrain.cutShort || stderrDrain.cutShort {
            // A child holding a pipe open, or a slow relay: what was read so far is kept.
            logger.warning("guest command output still open after exit; returning what was read")
        }
        if stdoutDrain.cutShort { stdout = completeLines(stdout) }
        return (exitCode, stdout, decodeStderr(stderrData))
    }

    static let logger = Logger(label: "socktainer.guest-command")

    /// Guest stderr as text; invalid UTF-8 becomes U+FFFD so the valid lines around it stay.
    static func decodeStderr(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The write ends of a launch that failed; the drains close the read ends.
    private static func closeWriteEnds(_ pipes: StdioPipes) {
        try? pipes.stdout?.write.close()
        try? pipes.stderr?.write.close()
    }

    /// The outcome of one `run`: its result, or the first of its timeout, its output
    /// overflow, and its caller's cancellation, which kill the exec and stop its reads.
    private final class Outcome: Sendable {
        private struct State {
            var result: Result<Output, any Error>?
            var waiter: CheckedContinuation<Result<Output, any Error>, Never>?
            var process: (any ClientProcess)?
            var drains: [Drain] = []
        }
        private let state = Mutex(State())

        var value: Result<Output, any Error> {
            get async {
                await withCheckedContinuation { continuation in
                    let result = state.withLock { state in
                        if state.result == nil { state.waiter = continuation }
                        return state.result
                    }
                    if let result { continuation.resume(returning: result) }
                }
            }
        }

        /// Records the reads for `abort`; false once aborted.
        func attach(_ drains: [Drain]) -> Bool {
            state.withLock { state in
                guard state.result == nil else { return false }
                state.drains = drains
                return true
            }
        }

        /// Records the exec for `abort`; false once aborted.
        func attach(_ process: any ClientProcess) -> Bool {
            state.withLock { state in
                guard state.result == nil else { return false }
                state.process = process
                return true
            }
        }

        /// Whether `run` has its result.
        var isSettled: Bool { state.withLock { $0.result != nil } }

        func finish(_ result: Result<Output, any Error>) {
            settle(result)
        }

        func abort(_ error: any Error) {
            guard let (process, drains) = settle(.failure(error)) else { return }
            for drain in drains { drain.cancel() }
            // Not awaited: the kill goes to the same runtime whose `wait()` may not answer.
            if let process { Task.detached { try? await process.kill(SIGKILL) } }
        }

        /// The exec and its drains, if `result` is the first.
        @discardableResult
        private func settle(_ result: Result<Output, any Error>) -> ((any ClientProcess)?, [Drain])? {
            let settled = state.withLock { state -> (CheckedContinuation<Result<Output, any Error>, Never>?, (any ClientProcess)?, [Drain])? in
                guard state.result == nil else { return nil }
                state.result = result
                defer { state.waiter = nil }
                return (state.waiter, state.process, state.drains)
            }
            guard let (waiter, process, drains) = settled else { return nil }
            waiter?.resume(returning: result)
            return (process, drains)
        }
    }

    /// The exec's output without its incomplete last line: output cut short may end mid-row.
    static func completeLines(_ output: Data) -> Data {
        guard let last = output.lastIndex(of: UInt8(ascii: "\n")) else { return Data() }
        return output[...last]
    }

    /// How long the drains may take to reach EOF once the exec has exited, for callers
    /// that pass it as `exitGrace`. Its output is written before it exits; a child that
    /// inherited the pipes (`sleep infinity &`) keeps them open past that, and must not
    /// hold up the result.
    static let exitGrace: Duration = .seconds(1)

    /// The output of both drains, cancelling whichever has not reached EOF after `grace`.
    static func finish(_ stdout: Drain, _ stderr: Drain, grace: Duration) async -> (Data, Data) {
        let timer = Task.detached {
            guard (try? await Task.sleep(for: grace)) != nil else { return }
            stdout.cancel()
            stderr.cancel()
        }
        defer { timer.cancel() }
        return (await stdout.value, await stderr.value)
    }

    /// `output`, unless it is longer than `limit` bytes.
    static func checkLimit(_ output: Data, _ limit: Int) throws -> Data {
        guard output.count <= limit else { throw Failure.outputTooLarge(limit) }
        return output
    }

    /// Read `reader` to EOF, keeping at most about `limit` bytes, and close it
    /// when done. Draining to the end keeps a chatty guest process from blocking
    /// on a full stderr pipe; the cap keeps its output from growing daemon memory
    /// without bound.
    static func drainCapped(_ reader: FileHandle, limit: Int = 16 * 1024, chunkSize: Int = 4096) -> Task<Data, Never> {
        drain(reader, limit: limit, chunkSize: chunkSize).task
    }

    /// `drainCapped` that can also be stopped before EOF. With `onLimit`, the read stops
    /// once `limit` bytes are read and calls it.
    static func drain(
        _ reader: FileHandle, limit: Int = 16 * 1024, chunkSize: Int = 4096, onLimit: (@Sendable () -> Void)? = nil
    ) -> Drain {
        let stop = Drain.Stop()
        let task = Task.detached {
            await withCheckedContinuation { continuation in
                Thread.detachNewThread {
                    let data = Drain.read(reader, limit: limit, chunkSize: chunkSize, stop: stop, stopAtLimit: onLimit != nil)
                    if data.count >= limit { onLimit?() }
                    continuation.resume(returning: data)
                }
            }
        }
        return Drain(task: task, stop: stop)
    }

    /// A read of a pipe to EOF or until cancelled, whichever comes first.
    ///
    /// The reads run on a thread of their own, not the cooperative pool, and wait in
    /// `poll` with a short timeout so that `cancel()` is seen even while whatever holds
    /// the write end stays silent. That thread alone closes the read end, once, when it
    /// stops: nothing closes the fd under a blocked call.
    struct Drain: Sendable {
        static let pollInterval: Int32 = 100  // milliseconds

        final class Stop: Sendable {
            let requested = Atomic<Bool>(false)
            let cutShort = Atomic<Bool>(false)
        }

        let task: Task<Data, Never>
        fileprivate let stop: Stop

        /// Stops the read at its next poll; `value` then has what was read so far.
        func cancel() { stop.requested.store(true, ordering: .relaxed) }

        var value: Data { get async { await task.value } }

        /// Whether a `cancel()` stopped the read before EOF; known once `value` is.
        var cutShort: Bool { stop.cutShort.load(ordering: .relaxed) }

        fileprivate static func read(_ reader: FileHandle, limit: Int, chunkSize: Int, stop: Stop, stopAtLimit: Bool) -> Data {
            // Safe before EOF: the runtime helper ignores SIGPIPE and its relay logs EPIPE and keeps reading the guest.
            defer { try? reader.close() }
            let fd = reader.fileDescriptor
            var collected = Data()
            var buffer = [UInt8](repeating: 0, count: chunkSize)
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            while true {
                if stop.requested.load(ordering: .relaxed) {
                    stop.cutShort.store(true, ordering: .relaxed)
                    break
                }
                let ready = poll(&pfd, 1, pollInterval)
                if ready == 0 || (ready < 0 && errno == EINTR) { continue }
                guard ready > 0 else { break }
                let count = buffer.withUnsafeMutableBytes { Foundation.read(fd, $0.baseAddress, chunkSize) }
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                if collected.count < limit {
                    collected.append(contentsOf: buffer[..<count])
                }
                if stopAtLimit && collected.count >= limit { break }
            }
            return collected
        }
    }
}
