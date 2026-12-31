import ContainerAPIClient
import ContainerizationOS
import Foundation
import Logging
import Synchronization
import Testing

@testable import socktainer

@Suite("GuestCommand.drainCapped")
struct GuestCommandTests {

    @Test("stderr with invalid UTF-8 keeps its valid first line")
    func stderrInvalidUTF8() {
        let data = Data("bad option\n".utf8) + Data([0xFF, 0x0A])
        #expect(GuestCommand.decodeStderr(data).split(separator: "\n").first == "bad option")
    }

    @Test("drains blocked on open pipes leave the cooperative pool free", .timeLimit(.minutes(1)))
    func blockedDrainsDoNotHoldThePool() async throws {
        // More blocked drains than the pool has threads: if each held one, nothing else could run.
        let pipes = (0..<(2 * ProcessInfo.processInfo.activeProcessorCount + 2)).map { _ in Pipe() }
        let drains = pipes.map { GuestCommand.drainCapped($0.fileHandleForReading) }
        try await Task.sleep(for: .milliseconds(200))

        let start = ContinuousClock.now
        let probe = await Task.detached { 42 }.value
        #expect(probe == 42)
        #expect(ContinuousClock.now - start < .seconds(20))

        // EOF ends each drain, which closes its read end; the write ends are closed here, once.
        for pipe in pipes { try pipe.fileHandleForWriting.close() }
        for drain in drains { #expect(await drain.value.isEmpty) }
    }

    @Test("a cancelled drain stops while the writer stays open and closes its read end", .timeLimit(.minutes(1)))
    func cancelledDrainStopsAndCloses() async throws {
        let pipe = Pipe()
        let writer = pipe.fileHandleForWriting
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        let drain = GuestCommand.drain(pipe.fileHandleForReading)

        try writer.write(contentsOf: Data("before".utf8))
        try await Task.sleep(for: .milliseconds(300))
        let start = ContinuousClock.now
        drain.cancel()
        #expect(String(decoding: await drain.value, as: UTF8.self) == "before", "data written before the cancel is kept")
        #expect(ContinuousClock.now - start < .seconds(20))

        // The read end is closed: a write now fails with EPIPE instead of filling the pipe.
        #expect(throws: (any Error).self) { try writer.write(contentsOf: Data("after".utf8)) }
        try writer.close()
    }

    @Test("finish returns at EOF without waiting out the grace")
    func finishReturnsAtEOF() async throws {
        let out = Pipe()
        let err = Pipe()
        let stdout = GuestCommand.drain(out.fileHandleForReading)
        let stderr = GuestCommand.drain(err.fileHandleForReading)
        try out.fileHandleForWriting.write(contentsOf: Data("PID\n".utf8))
        try out.fileHandleForWriting.close()
        try err.fileHandleForWriting.close()

        let start = ContinuousClock.now
        let (stdoutData, stderrData) = await GuestCommand.finish(stdout, stderr, grace: .seconds(50))
        #expect(String(decoding: stdoutData, as: UTF8.self) == "PID\n")
        #expect(stderrData.isEmpty)
        #expect(ContinuousClock.now - start < .seconds(20))
    }

    @Test("finish keeps the output when a child holds the pipes open past the grace", .timeLimit(.minutes(1)))
    func finishCancelsAfterGrace() async throws {
        let out = Pipe()
        let err = Pipe()
        for pipe in [out, err] { _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) }
        let stdout = GuestCommand.drain(out.fileHandleForReading)
        let stderr = GuestCommand.drain(err.fileHandleForReading)
        try out.fileHandleForWriting.write(contentsOf: Data("PID\n".utf8))

        let start = ContinuousClock.now
        let (stdoutData, stderrData) = await GuestCommand.finish(stdout, stderr, grace: .milliseconds(300))
        #expect(String(decoding: stdoutData, as: UTF8.self) == "PID\n")
        #expect(stderrData.isEmpty)
        #expect(ContinuousClock.now - start < .seconds(20))

        // Both read ends are closed by their drains; the write ends are closed here, once.
        for pipe in [out, err] {
            #expect(throws: (any Error).self) { try pipe.fileHandleForWriting.write(contentsOf: Data("x".utf8)) }
            try pipe.fileHandleForWriting.close()
        }
    }

    @Test("without a grace the output is read to EOF, past the exec's exit", .timeLimit(.minutes(1)))
    func runReadsToEOF() async throws {
        let process = FakeProcess { process in
            process.write("row1\nro")
            process.exit(0)
            try? await Task.sleep(for: .milliseconds(1500))
            process.write("w2\n")
            process.closeOutput()
        }
        let output = try await GuestCommand.run { stdio in process.connect(stdio) }
        #expect(output.exitCode == 0)
        #expect(String(decoding: output.stdout, as: UTF8.self) == "row1\nrow2\n")
    }

    @Test("output cut short by the grace drops its incomplete last line", .timeLimit(.minutes(1)))
    func runGraceDropsCutLine() async throws {
        let process = FakeProcess { process in
            process.write("PID\n1\n12")
            process.exit(0)
            try? await Task.sleep(for: .seconds(30))
            process.closeOutput()
        }
        let start = ContinuousClock.now
        let output = try await GuestCommand.run(exitGrace: .milliseconds(300)) { stdio in process.connect(stdio) }
        #expect(String(decoding: output.stdout, as: UTF8.self) == "PID\n1\n")
        #expect(ContinuousClock.now - start < .seconds(15))
    }

    @Test("the timeout covers a launch that does not answer, and the late exec is started and killed", .timeLimit(.minutes(1)))
    func runTimesOutDuringLaunch() async throws {
        let process = FakeProcess { _ in }
        let start = ContinuousClock.now
        await #expect(throws: GuestCommand.Failure.self) {
            try await GuestCommand.run(timeout: .milliseconds(200)) { stdio in
                try await Task.sleep(for: .seconds(6))
                return process.connect(stdio)
            }
        }
        #expect(ContinuousClock.now - start < .seconds(5))
        let deadline = ContinuousClock.now + .seconds(20)
        while !process.killed && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(process.killed, "an exec not started cannot be killed")
        // Its script closes nothing: the write ends it was given are closed here.
        process.closeOutput()
    }

    @Test("the timeout covers a launch that never returns: the reads stop", .timeLimit(.minutes(1)))
    func runTimesOutDuringHungLaunch() async throws {
        let process = FakeProcess { _ in }
        let start = ContinuousClock.now
        do {
            _ = try await GuestCommand.run(timeout: .milliseconds(200)) { stdio in
                _ = process.connect(stdio)
                try await Task.sleep(for: .seconds(3600))
                return process
            }
            Issue.record("expected timedOut")
        } catch GuestCommand.Failure.timedOut {}
        #expect(ContinuousClock.now - start < .seconds(15))
        #expect(await process.readersClose(), "both read ends are closed")
        process.closeOutput()
    }

    @Test("the timeout covers a start that does not answer: reads stop and the exec is killed", .timeLimit(.minutes(1)))
    func runTimesOutDuringStart() async throws {
        let process = FakeProcess(onStart: { try await Task.sleep(for: .seconds(3600)) }) { _ in }
        let start = ContinuousClock.now
        do {
            _ = try await GuestCommand.run(timeout: .milliseconds(200)) { stdio in process.connect(stdio) }
            Issue.record("expected timedOut")
        } catch GuestCommand.Failure.timedOut {}
        #expect(ContinuousClock.now - start < .seconds(15))
        #expect(await process.readersClose(), "both read ends are closed")
        let deadline = ContinuousClock.now + .seconds(10)
        while !process.killed && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(process.killed)
        process.closeOutput()
    }

    @Test("a start that fails closes both read ends and no other fd", .timeLimit(.minutes(1)))
    func runStartFailureClosesReadEnds() async throws {
        struct StartFailed: Error {}
        let process = FakeProcess(onStart: {
            // Let the reads reach their poll first.
            try await Task.sleep(for: .milliseconds(300))
            throw StartFailed()
        }) { _ in }
        do {
            _ = try await GuestCommand.run { stdio in process.connect(stdio) }
            Issue.record("expected launch failure")
        } catch GuestCommand.Failure.launch {}

        // Fresh pipes take any fd numbers freed so far; a close or a read of a reused
        // number would close them or take their byte.
        let probes = (0..<8).map { _ in Pipe() }
        for probe in probes { try probe.fileHandleForWriting.write(contentsOf: Data("p".utf8)) }
        #expect(await process.readersClose(), "both read ends are closed")
        try await Task.sleep(for: .milliseconds(300))
        for probe in probes {
            let fd = probe.fileHandleForReading.fileDescriptor
            #expect(fcntl(fd, F_GETFD) != -1)
            var byte: UInt8 = 0
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            #expect(Darwin.read(fd, &byte, 1) == 1 && byte == UInt8(ascii: "p"))
            try probe.fileHandleForWriting.close()
            try probe.fileHandleForReading.close()
        }
        process.closeOutput()
    }

    @Test("a start that fails kills the exec", .timeLimit(.minutes(1)))
    func runStartFailureKills() async throws {
        struct StartFailed: Error {}
        let process = FakeProcess(onStart: { throw StartFailed() }) { _ in }
        do {
            _ = try await GuestCommand.run { stdio in process.connect(stdio) }
            Issue.record("expected launch failure")
        } catch GuestCommand.Failure.launch {}
        let deadline = ContinuousClock.now + .seconds(10)
        while !process.killed && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(process.killed)
        process.closeOutput()
    }

    @Test("a wait that fails kills the exec", .timeLimit(.minutes(1)))
    func runWaitFailureKills() async throws {
        struct WaitFailed: Error {}
        let process = FakeProcess(onWait: { throw WaitFailed() }) { process in
            while !process.killed { try? await Task.sleep(for: .milliseconds(10)) }
            process.closeOutput()
        }
        do {
            _ = try await GuestCommand.run { stdio in process.connect(stdio) }
            Issue.record("expected wait failure")
        } catch GuestCommand.Failure.wait {}
        let deadline = ContinuousClock.now + .seconds(10)
        while !process.killed && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(process.killed)
        process.closeOutput()
    }

    @Test("stdout past the limit kills the exec without waiting for its exit", .timeLimit(.minutes(1)))
    func runStopsAtLimit() async throws {
        let process = FakeProcess { process in
            while !process.killed && process.write(String(repeating: "x", count: 4096)) {}
            process.closeOutput()
        }
        let start = ContinuousClock.now
        do {
            _ = try await GuestCommand.run(stdoutLimit: 10_000) { stdio in process.connect(stdio) }
            Issue.record("expected outputTooLarge")
        } catch GuestCommand.Failure.outputTooLarge(let limit) {
            #expect(limit == 10_000)
        }
        #expect(ContinuousClock.now - start < .seconds(20))
        let deadline = ContinuousClock.now + .seconds(10)
        while !process.killed && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(process.killed)
    }

    /// An exec that runs until killed, or exits on its own after 10 seconds.
    private static func untilKilled(_ started: Flag) -> FakeProcess {
        FakeProcess { process in
            started.set()
            let deadline = ContinuousClock.now + .seconds(10)
            while !process.killed && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
            process.exit(0)
            process.closeOutput()
        }
    }

    @Test("cancelling the caller kills the exec", .timeLimit(.minutes(1)))
    func runCancelledKills() async throws {
        let started = Flag()
        let process = Self.untilKilled(started)
        let task = Task { try await GuestCommand.run { stdio in process.connect(stdio) } }
        let deadline = ContinuousClock.now + .seconds(20)
        while !started.isSet && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let start = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ContinuousClock.now - start < .seconds(5))
        let killDeadline = ContinuousClock.now + .seconds(10)
        while !process.killed && ContinuousClock.now < killDeadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(process.killed)
    }

    @Test("a caller cancelled before the run fails at once", .timeLimit(.minutes(1)))
    func runCancelledBeforeStart() async throws {
        let process = Self.untilKilled(Flag())
        let start = ContinuousClock.now
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await GuestCommand.run { stdio in process.connect(stdio) }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ContinuousClock.now - start < .seconds(5))
        // A launch that got through is killed unstarted, so its script never closes its fds.
        try await Task.sleep(for: .milliseconds(500))
        process.closeOutput()
    }

    @Test("stderr held open past the grace is logged; complete stdout keeps its last line", .timeLimit(.minutes(1)))
    func runGraceLogsCutStderr() async throws {
        let process = FakeProcess { process in
            process.write("PID\n1")
            process.closeStdout()
            process.exit(0)
            try? await Task.sleep(for: .seconds(30))
            process.closeOutput()
        }
        let messages = LogMessages()
        let logger = Logger(label: "test") { _ in messages }
        let output = try await GuestCommand.run(exitGrace: .milliseconds(300), logger: logger) { stdio in process.connect(stdio) }
        #expect(String(decoding: output.stdout, as: UTF8.self) == "PID\n1")
        #expect(messages.warnings.contains { $0.contains("still open after exit") })
    }

    @Test("completeLines keeps whole lines only")
    func completeLines() {
        #expect(GuestCommand.completeLines(Data("a\nb".utf8)) == Data("a\n".utf8))
        #expect(GuestCommand.completeLines(Data("a\n".utf8)) == Data("a\n".utf8))
        #expect(GuestCommand.completeLines(Data("ab".utf8)).isEmpty)
    }
}

/// A log handler that keeps the warnings logged through it.
private final class LogMessages: LogHandler, @unchecked Sendable {
    private let store = Mutex<[String]>([])
    var warnings: [String] { store.withLock { $0 } }
    var metadata: Logger.Metadata = [:]
    var logLevel: Logger.Level = .trace
    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }
    func log(
        level: Logger.Level, message: Logger.Message, metadata: Logger.Metadata?, source: String, file: String,
        function: String, line: UInt
    ) {
        if level == .warning { store.withLock { $0.append(message.description) } }
    }
}

/// A flag set once, read from any task.
private final class Flag: Sendable {
    private let value = Atomic<Bool>(false)
    var isSet: Bool { value.load(ordering: .relaxed) }
    func set() { value.store(true, ordering: .relaxed) }
}

/// An exec whose `script` writes to the stdout pipe it is given and closes it, as the
/// runtime would; `wait()` answers once the script calls `exit` or the exec is killed.
private final class FakeProcess: ClientProcess, @unchecked Sendable {
    let id = "fake"
    private let onStart: @Sendable () async throws -> Void
    private let onWait: @Sendable () async throws -> Void
    private let script: @Sendable (FakeProcess) async -> Void
    private let exitLatch = ExitLatch()
    private let startFlag = Atomic<Bool>(false)
    private let killFlag = Atomic<Bool>(false)
    private let stdoutClosed = Atomic<Bool>(false)
    private let stderrClosed = Atomic<Bool>(false)
    private var stdout: Int32 = -1
    private var stderr: Int32 = -1

    init(
        onStart: @escaping @Sendable () async throws -> Void = {}, onWait: @escaping @Sendable () async throws -> Void = {},
        script: @escaping @Sendable (FakeProcess) async -> Void
    ) {
        self.onStart = onStart
        self.onWait = onWait
        self.script = script
    }

    var killed: Bool { killFlag.load(ordering: .relaxed) }

    func connect(_ stdio: [FileHandle?]) -> FakeProcess {
        stdout = stdio[1]!.fileDescriptor
        stderr = stdio[2]!.fileDescriptor
        for fd in [stdout, stderr] { _ = fcntl(fd, F_SETNOSIGPIPE, 1) }
        return self
    }

    @discardableResult
    func write(_ text: String) -> Bool {
        Data(text.utf8).withUnsafeBytes { Darwin.write(stdout, $0.baseAddress, $0.count) } > 0
    }

    /// Whether writes to both pipes fail with EPIPE within a few seconds: their read ends are closed.
    func readersClose() async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            let failed = [stdout, stderr].allSatisfy { fd in
                var byte: UInt8 = 0
                return Darwin.write(fd, &byte, 1) < 0 && errno == EPIPE
            }
            if failed { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    func exit(_ code: Int32) { exitLatch.resolve(code) }

    func closeStdout() {
        if !stdoutClosed.exchange(true, ordering: .relaxed) { close(stdout) }
    }

    func closeOutput() {
        closeStdout()
        if !stderrClosed.exchange(true, ordering: .relaxed) { close(stderr) }
    }

    /// Started as the runtime sees it; `onStart` stands for its reply, which may fail or not come.
    func start() async throws {
        startFlag.store(true, ordering: .relaxed)
        try await onStart()
        Task.detached { await self.script(self) }
    }
    func resize(_ size: Terminal.Size) async throws {}
    /// Like the runtime, refuses an exec not started.
    func kill(_ signal: Int32) async throws {
        struct NotStarted: Error {}
        guard startFlag.load(ordering: .relaxed) else { throw NotStarted() }
        killFlag.store(true, ordering: .relaxed)
        exitLatch.resolve(137)
    }
    func wait() async throws -> Int32 {
        try await onWait()
        if case .resolved(let code) = await exitLatch.value(timeoutNanoseconds: nil) { return code ?? -1 }
        return -1
    }
}
