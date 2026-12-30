import ContainerAPIClient
import ContainerResource
import ContainerizationOS
import Foundation
import NIOCore
import Vapor

// Singleton ExecManager to track exec configs
actor ExecManager {
    static let shared = ExecManager()

    struct ExecConfig {
        /// The container's native ID, resolved at create time whatever reference the client used.
        let containerId: String
        let cmd: [String]
        let attachStdin: Bool
        let attachStdout: Bool
        let attachStderr: Bool
        let tty: Bool
        let detach: Bool
        let env: [String]
        let user: String?
        let workingDir: String?
        /// The Docker ID of the container instance, which changes when a new container reuses the name, so a removed
        /// container's cleanup can't reach its replacement's execs.
        var containerHexId: String? = nil
    }

    enum ExitCodeWaitOutcome: Sendable, Equatable {
        case exited(Int32)
        case purged
        case timedOut
        case cancelled
    }

    private struct ExitCodeWaiter {
        let token: UUID
        let continuation: CheckedContinuation<ExitCodeWaitOutcome, Never>
        let timer: Task<Void, Never>
    }

    private var storage: [String: ExecConfig] = [:]
    private var exitCodes: [String: Int32] = [:]
    private var startedIds: Set<String> = []
    private var exitCodeWaiters: [String: [ExitCodeWaiter]] = [:]
    // Execs whose exit code is only `recordStall`'s provisional -1: their process
    // has not been seen to exit, so they stay in their container's `ExecIDs`.
    private var stalledIds: Set<String> = []
    // Creation order, so a container's exec IDs are listed oldest first.
    private var order: [String] = []

    func create(config: ExecConfig) -> String {
        let id = UUID().uuidString
        storage[id] = config
        order.append(id)
        return id
    }

    func get(id: String) -> ExecConfig? {
        storage[id]
    }

    func remove(id: String) {
        storage.removeValue(forKey: id)
        order.removeAll { $0 == id }
        exitCodes.removeValue(forKey: id)
        startedIds.remove(id)
        stalledIds.remove(id)
        resumeWaiters(for: id, outcome: .purged)
    }

    // The execs recorded for one container instance, oldest first.
    func ids(forContainerHexId hexId: String) -> [String] {
        order.filter { storage[$0]?.containerHexId == hexId }
    }

    // The instance's execs that have not exited — created or running — oldest
    // first: what Docker reports as a container's `ExecIDs` on inspect, moby
    // dropping an exec from its container's list as soon as it exits (the exec
    // itself stays inspectable through GET /exec/{id}/json).
    func unexitedIds(forContainerHexId hexId: String) -> [String] {
        ids(forContainerHexId: hexId).filter { exitCodes[$0] == nil || stalledIds.contains($0) }
    }

    // Drop every exec belonging to the removed instance, waking any concurrent waiter immediately.
    func removeAll(forContainerHexId hexId: String) {
        let removed = Set(ids(forContainerHexId: hexId))
        guard !removed.isEmpty else { return }
        for id in removed {
            storage.removeValue(forKey: id)
            exitCodes.removeValue(forKey: id)
            startedIds.remove(id)
            stalledIds.remove(id)
            resumeWaiters(for: id, outcome: .purged)
        }
        order.removeAll { removed.contains($0) }
    }

    // Marks an exec as started. Returns false if it doesn't exist or was already
    // started — Docker rejects starting an exec instance more than once.
    func markStarted(id: String) -> Bool {
        guard storage[id] != nil, !startedIds.contains(id) else { return false }
        startedIds.insert(id)
        return true
    }

    // An exec is "running" only once it has been started and has not yet
    // recorded an exit code — distinct from created-but-not-started.
    func isRunning(id: String) -> Bool {
        startedIds.contains(id) && exitCodes[id] == nil
    }

    // The Docker client calls `GET /exec/{id}/json` after the start stream
    // closes to read the exit code, so the exec entry must outlive the stream.
    // A purged exec's observer can still report its exit; dropping that write keeps it from re-creating state.
    func setExitCode(id: String, code: Int32) {
        guard storage[id] != nil else { return }
        exitCodes[id] = code
        stalledIds.remove(id)
        resumeWaiters(for: id, outcome: .exited(code))
    }

    // The process's exit has not been observed in time: GET /exec/{id}/json
    // reads a provisional -1, but the exec stays in its container's `ExecIDs`
    // until `setExitCode` records the real exit. Ignored once purged, like
    // `setExitCode`.
    func setStalled(id: String) {
        guard storage[id] != nil else { return }
        exitCodes[id] = -1
        stalledIds.insert(id)
        resumeWaiters(for: id, outcome: .exited(-1))
    }

    func exitCode(id: String) -> Int32? {
        exitCodes[id]
    }

    // The Docker client reads the exit code with a single GET /exec/{id}/json
    // right after the start stream closes. Wait for a code, a purge, or the
    // deadline. After a purge, setExitCode ignores all late writes.
    func waitForExitCode(id: String, timeoutNanoseconds: UInt64 = 12_000_000_000) async -> Int32? {
        if case .exited(let code) = await waitForExitCodeOutcome(id: id, timeoutNanoseconds: timeoutNanoseconds) {
            return code
        }
        return nil
    }

    func waitForExitCodeOutcome(
        id: String,
        timeoutNanoseconds: UInt64 = 12_000_000_000,
        onWaiterRegistered: (@Sendable () -> Void)? = nil
    ) async -> ExitCodeWaitOutcome {
        guard storage[id] != nil else { return .purged }
        if let code = exitCodes[id] { return .exited(code) }
        if Task.isCancelled { return .cancelled }
        guard timeoutNanoseconds > 0 else { return .timedOut }

        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<ExitCodeWaitOutcome, Never>) in
                guard storage[id] != nil else {
                    continuation.resume(returning: .purged)
                    return
                }
                if let code = exitCodes[id] {
                    continuation.resume(returning: .exited(code))
                    return
                }
                if Task.isCancelled {
                    continuation.resume(returning: .cancelled)
                    return
                }
                let timer = Task.detached { [weak self] in
                    try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                    guard !Task.isCancelled else { return }
                    await self?.resolveWaiter(id: id, token: token, outcome: .timedOut)
                }
                exitCodeWaiters[id, default: []].append(ExitCodeWaiter(token: token, continuation: continuation, timer: timer))
                onWaiterRegistered?()
            }
        } onCancel: {
            Task { await self.resolveWaiter(id: id, token: token, outcome: .cancelled) }
        }
    }

    private func resumeWaiters(for id: String, outcome: ExitCodeWaitOutcome) {
        guard let waiters = exitCodeWaiters.removeValue(forKey: id) else { return }
        for waiter in waiters {
            waiter.timer.cancel()
            waiter.continuation.resume(returning: outcome)
        }
    }

    private func resolveWaiter(id: String, token: UUID, outcome: ExitCodeWaitOutcome) {
        guard var waiters = exitCodeWaiters[id], let index = waiters.firstIndex(where: { $0.token == token }) else { return }
        let waiter = waiters.remove(at: index)
        if waiters.isEmpty {
            exitCodeWaiters.removeValue(forKey: id)
        } else {
            exitCodeWaiters[id] = waiters
        }
        waiter.timer.cancel()
        waiter.continuation.resume(returning: outcome)
    }
}

// Request & Response DTOs
struct CreateExecRequest: Content {
    // Optional so that a missing/null Cmd yields Docker's "No exec command
    // specified" 400 rather than a generic decoding error.
    let Cmd: [String]?
    let AttachStdin: Bool?
    let AttachStdout: Bool?
    let AttachStderr: Bool?
    let Tty: Bool?
    let Env: [String]?
    let User: String?
    let WorkingDir: String?
}

struct CreateExecResponse: Content {
    let Id: String
}

struct ExecRoute: RouteCollection {
    let client: ClientContainerProtocol

    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(.POST, pattern: "/containers/{id}/exec", use: ExecRoute.createExec(client: client))
        try routes.registerVersionedRoute(.GET, pattern: "/exec/{id}/json", use: ExecRoute.inspectExec(client: client))
        try routes.registerVersionedRoute(.POST, pattern: "/exec/{id}/start", use: ExecRoute.startExec(client: client))
        try routes.registerVersionedRoute(.POST, pattern: "/exec/{id}/resize", use: ExecRoute.resizeExec)
    }

    static func inspectExec(client: ClientContainerProtocol) -> @Sendable (Request) async throws -> Response {
        { req in

            guard let execId = req.parameters.get("id") else {
                throw Abort(.badRequest, reason: "Missing exec ID")
            }

            guard let config = await ExecManager.shared.get(id: execId) else {
                throw Abort(.notFound, reason: "Exec process not found")
            }

            struct ExecInspectResponse: Content {
                let ID: String
                let Running: Bool
                let ExitCode: Int?
                let ProcessConfig: ProcessConfigInfo
                let OpenStdin: Bool
                let OpenStderr: Bool
                let OpenStdout: Bool
                let CanRemove: Bool
                let ContainerID: String
                let DetachKeys: String
                let Pid: Int?

                struct ProcessConfigInfo: Content {
                    let privileged: Bool
                    let user: String
                    let tty: Bool
                    let entrypoint: String
                    let arguments: [String]
                    let workingDir: String
                    let env: [String]
                }
            }

            // Running is true only once started and before an exit code is
            // recorded — a created-but-not-yet-started exec is not running.
            let recordedExitCode = await ExecManager.shared.exitCode(id: execId)
            let response = ExecInspectResponse(
                ID: execId,
                Running: await ExecManager.shared.isRunning(id: execId),
                ExitCode: recordedExitCode.map { Int($0) },
                ProcessConfig: ExecInspectResponse.ProcessConfigInfo(
                    privileged: false,
                    user: config.user ?? "",
                    tty: config.tty,
                    entrypoint: config.cmd.first ?? "",
                    arguments: Array(config.cmd.dropFirst()),
                    workingDir: config.workingDir ?? "",
                    env: config.env
                ),
                OpenStdin: config.attachStdin,
                OpenStderr: config.attachStderr,
                OpenStdout: config.attachStdout,
                CanRemove: true,
                ContainerID: config.containerHexId ?? config.containerId,
                DetachKeys: "",
                Pid: nil
            )

            return Response(status: .ok, body: .init(data: try JSONEncoder().encode(response)))
        }
    }

    static func createExec(client: ClientContainerProtocol) -> @Sendable (Request) async throws -> Response {
        { req in

            guard let containerId = req.parameters.get("id") else {
                throw Abort(.badRequest, reason: "Missing container ID")
            }

            // `req.content.decode` collects the body with no explicit max, which silently
            // caps at Vapor's 1<<14 (16 KB) default — `defaultMaxBodySize` is only consulted
            // by Vapor's registered-route collection, which the RegexRouter bypasses. An
            // exec-create payload carries the full caller environment (Env), which routinely
            // exceeds 16 KB for real dev tooling (VS Code Dev Containers' bundled Docker
            // client hits this on every few exec calls it makes during startup — issue #192).
            // Honor the configured cap explicitly, matching ContainerCreateRoute.
            guard let bodyData = try await req.body.collect(max: req.application.routes.defaultMaxBodySize.value).get(),
                let data = bodyData.getData(at: 0, length: bodyData.readableBytes), !data.isEmpty
            else {
                throw Abort(.badRequest, reason: "Request body is required")
            }
            let body: CreateExecRequest
            do {
                body = try JSONDecoder().decode(CreateExecRequest.self, from: data)
            } catch {
                throw Abort(.badRequest, reason: "Invalid JSON request body")
            }

            // Docker rejects an exec with no command at create time, before even
            // resolving the container. Without this guard the empty Cmd is stored
            // and startExec's config.cmd.first! traps, taking down the whole daemon.
            guard let cmd = body.Cmd, !cmd.isEmpty else {
                throw Abort(.badRequest, reason: "No exec command specified")
            }

            guard let container = try await client.getContainer(id: containerId) else {
                // Docker phrasing ("No such container: <id>") is load-bearing — see the
                // matching comment in ContainerInspectRoute.
                throw Abort(.notFound, reason: "No such container: \(containerId)")
            }

            try ExecRoute.requireRunning(container, client: client)

            // there is an error if we provides attachStderr with terminal true
            var attachStderr = body.AttachStderr ?? true
            if body.Tty ?? false {
                attachStderr = false
            }

            let containerHexId = DockerContainerID.hexId(for: container)
            let config = ExecManager.ExecConfig(
                containerId: container.id,
                cmd: cmd,
                attachStdin: body.AttachStdin ?? false,
                attachStdout: body.AttachStdout ?? true,
                attachStderr: attachStderr,
                tty: body.Tty ?? false,
                detach: false,
                env: body.Env ?? [],
                user: body.User,
                workingDir: body.WorkingDir,
                containerHexId: containerHexId
            )

            let id = await ExecManager.shared.create(config: config)
            // Removal may have already purged this instance between lookup and registration. Recheck the stored
            // name before announcing the exec. An exited `--rm` container can still be visible as stopped.
            do {
                guard let current = try await client.getContainer(id: container.id),
                    DockerContainerID.hexId(for: current) == containerHexId
                else {
                    throw Abort(.notFound, reason: "No such container: \(containerId)")
                }
                try ExecRoute.requireRunning(current, client: client)
            } catch {
                await ExecManager.shared.remove(id: id)
                throw error
            }
            if let broadcaster = req.application.storage[EventBroadcasterKey.self] {
                var attrs = LabelNormalization.restore(container.configuration.labels)
                attrs["execID"] = id
                // Docker formats the action as "exec_create: <command>" (action + ": " + cmd).
                let event = DockerEvent.simpleEvent(
                    id: containerHexId,
                    type: "container",
                    status: "exec_create: \(config.cmd.joined(separator: " "))",
                    image: container.configuration.image.reference,
                    name: container.id,
                    labels: attrs
                )
                await broadcaster.broadcast(event)
            }
            return Response(status: .created, body: .init(data: try JSONEncoder().encode(CreateExecResponse(Id: id))))
        }
    }

    /// Docker's 409 for creating an exec on a container that is not running.
    private static func requireRunning(_ container: ContainerSnapshot, client: ClientContainerProtocol) throws {
        do {
            try client.enforceContainerRunning(container: container)
        } catch {
            throw Abort(.conflict, reason: "Container is not running")
        }
    }

    // Applies the exec request's Env, User and WorkingDir on top of the
    // container's init process configuration, mirroring how container create
    // handles the same fields. Without this the Docker API fields are ignored
    // and execs always run with the container's defaults.
    static func applyProcessOverrides(_ processConfig: inout ProcessConfiguration, config: ExecManager.ExecConfig) throws {
        if !config.env.isEmpty {
            processConfig.environment = try Parser.allEnv(imageEnvs: processConfig.environment, envFiles: [], envs: config.env)
        }
        if let workingDir = config.workingDir, !workingDir.isEmpty {
            processConfig.workingDirectory = workingDir
        }
        if let user = config.user, !user.isEmpty {
            processConfig.user = .raw(userString: user)
        }
    }

    static func startExec(client: ClientContainerProtocol) -> @Sendable (Request) async throws -> Response {
        { req in
            guard let execId = req.parameters.get("id") else {
                throw Abort(.badRequest, reason: "Missing exec ID")
            }

            guard let config = await ExecManager.shared.get(id: execId) else {
                throw Abort(.notFound, reason: "Exec process not found")
            }

            guard let container = try await client.getContainer(id: config.containerId) else {
                // Docker phrasing ("No such container: <id>") is load-bearing — see the
                // matching comment in ContainerInspectRoute.
                throw Abort(.notFound, reason: "No such container: \(config.containerId)")
            }

            // A replacement container can reuse the stored name; reject it before enforcing running or marking started.
            if let expectedHexId = config.containerHexId,
                DockerContainerID.hexId(for: container) != expectedHexId
            {
                throw Abort(.notFound, reason: "No such container: \(expectedHexId)")
            }

            try client.enforceContainerRunning(container: container)

            // Apply the request's Env/User/WorkingDir before marking the exec
            // started: applying them can throw, and doing so after markStarted
            // would leave the exec reported as running forever.
            let baseProcessConfig: ProcessConfiguration = try {
                var processConfig = container.configuration.initProcess
                try ExecRoute.applyProcessOverrides(&processConfig, config: config)
                return processConfig
            }()

            // Reject starting an exec instance more than once (Docker semantics).
            guard await ExecManager.shared.markStarted(id: execId) else {
                throw Abort(.conflict, reason: "Exec instance \(execId) has already been started")
            }

            struct StartExecRequest: Content {
                let Detach: Bool?
                let Tty: Bool?
                let ConsoleSize: [Int]?
            }

            let startRequest = try req.content.decode(StartExecRequest.self)

            // Capture values for exec_start / exec_die events — must happen before any
            // streaming closure so they're available deep inside task groups without
            // capturing `req`. exec_start fires only once the process actually starts
            // (after process.start() succeeds), so a failed exec emits no started event.
            let execBroadcaster = req.application.storage[EventBroadcasterKey.self]
            let execEventHexId = DockerContainerID.hexId(for: container)
            let execEventImage = container.configuration.image.reference
            let execEventName = container.id
            let execEventLabels = LabelNormalization.restore(container.configuration.labels)
            // Docker formats the action as "exec_start: <command>" (action + ": " + cmd).
            let execStartAction = "exec_start: \(config.cmd.joined(separator: " "))"

            @Sendable func broadcastExecEvent(_ status: String, exitCode: Int32? = nil) async {
                guard let broadcaster = execBroadcaster else { return }
                var attrs = execEventLabels
                attrs["execID"] = execId
                if let exitCode { attrs["exitCode"] = String(exitCode) }
                let event = DockerEvent.simpleEvent(
                    id: execEventHexId, type: "container", status: status,
                    image: execEventImage, name: execEventName, labels: attrs)
                await broadcaster.broadcast(event)
            }

            let detach = startRequest.Detach ?? false
            let tty = startRequest.Tty ?? config.tty
            // Docker sends ConsoleSize as [height, width] for interactive (-it) exec.
            // Apply it as the initial PTY winsize right after start so `stty size` and TUIs
            // (vim/htop/less) work, rather than relying solely on the async /exec/{id}/resize
            // call, which can race the process registration and be dropped.
            let initialTerminalSize = ExecRoute.initialTerminalSize(tty: tty, consoleSize: startRequest.ConsoleSize)

            // Detached mode
            if detach {
                let executable = config.cmd.first!
                let arguments = Array(config.cmd.dropFirst())
                var processConfig = baseProcessConfig
                processConfig.executable = executable
                processConfig.arguments = arguments
                processConfig.terminal = tty

                let process: ClientProcess
                do {
                    process = try await ContainerClient().createProcess(
                        containerId: container.id,
                        processId: UUID().uuidString.lowercased(),
                        configuration: processConfig,
                        stdio: [nil, nil, nil]
                    )
                    try await process.start()
                } catch {
                    // The exec was marked started; if creating/starting the
                    // process fails we must record an exit code, otherwise the
                    // exec is stuck reporting Running forever.
                    await ExecManager.shared.setExitCode(id: execId, code: ExecRoute.execStartFailureExitCode(error))
                    throw error
                }
                await broadcastExecEvent(execStartAction)
                // Observe the detached process so docker exec -d still reports completion
                // (exit code + exec_die), mirroring the container.die observer. Keep the
                // ExecManager entry afterwards — the recorded exit code must remain readable
                // via GET /exec/{id}/json (matching the attached HTTP/TCP paths).
                Task.detached {
                    // moby emits `exec_die` only when the process is observed to actually
                    // exit. Race the real exit against a 60-second XPC-stall fallback (no
                    // client is blocked on the detach result): on an observed exit, record
                    // the code and broadcast exec_die; if the wait stalls or errors without
                    // an observed exit, record a sentinel so GET /exec/{id}/json stops
                    // reporting Running: true, but broadcast no exec_die.
                    enum ExecExit {
                        case observed(Int32)
                        case unresolved
                    }
                    let outcome: ExecExit = await withTaskGroup(of: ExecExit.self) { g in
                        g.addTask {
                            if let code = try? await process.wait() { return .observed(code) }
                            return .unresolved
                        }
                        g.addTask {
                            try? await Task.sleep(nanoseconds: 60_000_000_000)
                            return .unresolved
                        }
                        let result = await g.next() ?? .unresolved
                        g.cancelAll()
                        return result
                    }
                    switch outcome {
                    case .observed(let code):
                        await ExecManager.shared.setExitCode(id: execId, code: code)
                        await broadcastExecEvent("exec_die", exitCode: code)
                    case .unresolved:
                        await ExecManager.shared.setExitCode(id: execId, code: -1)
                    }
                }
                return Response(status: .ok)
            }

            // Hijack whenever the client asks for `Upgrade: tcp`, with or without stdin
            // (like dockerd). The HTTP streaming fallback answers 101 with an unframed
            // body it cannot end, has no handle on the channel to close it, and drops
            // output when the client half-closes. A client that never half-closes
            // (e.g. nektos/act) therefore never sees EOF. The TCP path tolerates the
            // half-close and closes the connection itself once output is drained.
            let shouldUpgrade = ExecRoute.shouldHijackStart(
                connection: req.headers.first(name: "Connection"),
                upgrade: req.headers.first(name: "Upgrade"),
                attachStdin: config.attachStdin
            )

            guard shouldUpgrade else {
                // Fallback to HTTP streaming mode
                return ConnectionHijackingMiddleware.createDockerStreamingResponse(
                    request: req,
                    ttyEnabled: tty
                ) { streamContinuation in

                    guard
                        let pipes = StdioPipes.make(
                            stdin: config.attachStdin,
                            stdout: config.attachStdout,
                            stderr: config.attachStderr && !tty
                        )
                    else {
                        await ExecManager.shared.setExitCode(id: execId, code: -1)
                        throw Abort(.internalServerError, reason: "Failed to create I/O pipes")
                    }

                    let executable = config.cmd.first!
                    let arguments = Array(config.cmd.dropFirst())
                    var processConfig = baseProcessConfig
                    processConfig.executable = executable
                    processConfig.arguments = arguments
                    processConfig.terminal = tty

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
                        await ExecManager.shared.setExitCode(id: execId, code: -1)
                        throw error
                    }

                    do {
                        try await process.start()
                    } catch {
                        pipes.closeAfterHandoff()
                        await ExecManager.shared.setExitCode(id: execId, code: ExecRoute.execStartFailureExitCode(error))
                        throw error
                    }
                    await broadcastExecEvent(execStartAction)

                    await ProcessRegistry.shared.set(id: execId, process: process)
                    if let initialTerminalSize { try? await process.resize(initialTerminalSize) }

                    // Decouple exit-code recording from stream lifecycle.
                    // Apple Container's XPC sometimes does not acknowledge exec
                    // process exit, leaving process.wait() hanging. Tying the HTTP
                    // stream to process.wait() therefore blocks the caller forever.
                    //
                    // Correct design: the stream closes when I/O is exhausted (pipe
                    // EOF = process exited). process.wait() runs independently to
                    // obtain the numeric exit code; if it hangs we fall back to -1
                    // after 10 s. The stream is never blocked by exit-code retrieval.
                    Task.detached {
                        // moby emits `exec_die` only on an observed real exit. Race the exit
                        // against a 10s XPC-stall fallback: on an observed exit, record the code
                        // and broadcast exec_die; if it stalls/errors with no observed exit,
                        // record a sentinel so GET /exec/{id}/json leaves Running, but emit no
                        // exec_die (no death was observed).
                        enum ExecExit {
                            case observed(Int32)
                            case unresolved
                        }
                        let outcome: ExecExit = await withTaskGroup(of: ExecExit.self) { g in
                            g.addTask {
                                if let code = try? await process.wait() { return .observed(code) }
                                return .unresolved
                            }
                            g.addTask {
                                try? await Task.sleep(nanoseconds: 10_000_000_000)
                                return .unresolved
                            }
                            let result = await g.next() ?? .unresolved
                            g.cancelAll()
                            return result
                        }
                        await ProcessRegistry.shared.remove(id: execId)
                        switch outcome {
                        case .observed(let code):
                            await ExecManager.shared.setExitCode(id: execId, code: code)
                            await broadcastExecEvent("exec_die", exitCode: code)
                        case .unresolved:
                            await ExecManager.shared.setExitCode(id: execId, code: -1)
                        }
                    }

                    // Task group: only I/O tasks. Stdout and stderr complete at pipe
                    // EOF (Apple Container closes the container-side write ends when
                    // the exec process exits). Stdin is cancelled by cancelAll() once
                    // both output pipes are drained. The group finishes promptly and
                    // streamContinuation.finish() is called without waiting for XPC.
                    await withTaskGroup(of: Bool.self) { group in
                        var outputTaskCount = 0

                        // stdout handler — completion returns true
                        if let stdoutRead = pipes.stdout?.read {
                            outputTaskCount += 1
                            group.addTask {
                                defer { try? stdoutRead.close() }
                                while true {
                                    do {
                                        guard let data = try stdoutRead.read(upToCount: 8192), !data.isEmpty else {
                                            break
                                        }
                                        let bufferSize = min(data.count + (tty ? 0 : 8), 65536)
                                        var buffer = sharedAllocator.buffer(capacity: bufferSize)
                                        buffer.writeDockerFrame(streamType: .stdout, data: data, ttyMode: tty)
                                        streamContinuation.yield(buffer)
                                    } catch { break }
                                }
                                return true  // output pipe drained
                            }
                        }

                        // stderr handler — completion returns true
                        if let stderrRead = pipes.stderr?.read {
                            outputTaskCount += 1
                            group.addTask {
                                defer { try? stderrRead.close() }
                                while true {
                                    do {
                                        guard let data = try stderrRead.read(upToCount: 8192), !data.isEmpty else {
                                            break
                                        }
                                        let bufferSize = min(data.count + 8, 65536)
                                        var buffer = sharedAllocator.buffer(capacity: bufferSize)
                                        buffer.writeDockerFrame(streamType: .stderr, data: data, ttyMode: tty)
                                        streamContinuation.yield(buffer)
                                    } catch { break }
                                }
                                return true  // output pipe drained
                            }
                        }

                        // stdin handler — runs until cancelled, returns false
                        if let stdinWrite = pipes.stdin?.write {
                            group.addTask {
                                defer { try? stdinWrite.close() }
                                do {
                                    for try await var buf in req.body {
                                        if let data = buf.readData(length: buf.readableBytes) {
                                            try stdinWrite.write(contentsOf: data)
                                        }
                                    }
                                } catch {}
                                return false  // stdin closed (by client or cancellation)
                            }
                        }

                        // Drive the group: cancel everything once both output pipes
                        // are drained. Stdin is cancelled by cancelAll so it does not
                        // block the group after the process has exited.
                        var drained = 0
                        for await isOutput in group {
                            if isOutput {
                                drained += 1
                                if drained >= outputTaskCount {
                                    group.cancelAll()
                                    break
                                }
                            }
                        }

                    }

                    // Keep the exec entry so the client's follow-up
                    // `GET /exec/{id}/json` can read the recorded exit code.
                    // Pipe EOF can precede the wait() task recording the exit
                    // code; closing the stream first makes the client's inspect
                    // read ExitCode nil and report 0 for a failing command.
                    _ = await ExecManager.shared.waitForExitCode(id: execId)
                    streamContinuation.finish()
                }
            }
            // Use Docker TCP upgrader for true connection hijacking

            return Response.dockerTCPUpgrade(
                execId: execId,
                ttyEnabled: tty
            ) { channel, tcpHandler in

                guard
                    let pipes = StdioPipes.make(
                        stdin: config.attachStdin,
                        stdout: config.attachStdout,
                        stderr: config.attachStderr && !tty
                    )
                else {
                    await ExecManager.shared.setExitCode(id: execId, code: -1)
                    throw Abort(.internalServerError, reason: "Failed to create I/O pipes")
                }

                let executable = config.cmd.first!
                let arguments = Array(config.cmd.dropFirst())

                var processConfig = baseProcessConfig
                processConfig.executable = executable
                processConfig.arguments = arguments
                processConfig.terminal = tty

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
                    await ExecManager.shared.setExitCode(id: execId, code: -1)
                    throw error
                }
                do {
                    try await process.start()
                } catch {
                    pipes.closeAfterHandoff()
                    await ExecManager.shared.setExitCode(id: execId, code: ExecRoute.execStartFailureExitCode(error))
                    throw error
                }
                await broadcastExecEvent(execStartAction)
                // Wire stdin only after start() succeeds so closeAfterHandoff()
                // remains the sole owner on any failure path before this point.
                if let stdinWrite = pipes.stdin?.write {
                    tcpHandler.setStdinWriter(stdinWrite)
                }

                await ProcessRegistry.shared.set(id: execId, process: process)
                if let initialTerminalSize { try? await process.resize(initialTerminalSize) }

                // Output readers: container stdout/stderr -> channel. Each returns true
                // only when its pipe reached EOF (Apple closes the write ends when the
                // process exits), false when it stopped because the client went away.
                var outputReaders: [@Sendable () async -> Bool] = []
                if let stdoutHandle = pipes.stdout?.read {
                    outputReaders.append {
                        await ExecRoute.pumpHijackedOutput(stdoutHandle, to: channel, streamType: .stdout, tty: tty, highWater: 4096)
                    }
                }
                if let stderrHandle = pipes.stderr?.read {
                    outputReaders.append {
                        await ExecRoute.pumpHijackedOutput(stderrHandle, to: channel, streamType: .stderr, tty: tty, highWater: 1024)
                    }
                }
                let readers = outputReaders

                await withTaskGroup(of: Void.self) { group in
                    // Connection monitor to handle client disconnection
                    group.addTask {
                        // Monitor channel for closure - simplified approach
                        while channel.isActive {
                            try? await Task.sleep(nanoseconds: 100_000_000)  // 100ms
                        }

                        // A process exit records its code before the channel is closed,
                        // so this only reports a detach when the client went away first.
                        await ExecRoute.broadcastExecDetach(
                            execRunning: await ExecManager.shared.isRunning(id: execId),
                            execId: execId,
                            container: container,
                            broadcaster: execBroadcaster
                        )
                    }

                    // Close only once all output is drained and flushed and the exit code
                    // is recorded, so neither the tail of the output nor the client's
                    // follow-up GET /exec/{id}/json loses the race against the close.
                    //
                    // DockerTCPHandler owns stdinPipe?.write after setStdinWriter(); it closes
                    // it via writeQueue on channelInactive / inputClosed. Closing it here too
                    // would be a double-close that can kill a reused fd.
                    // stdout/stderr write ends are Apple-owned — also do not close them.
                    group.addTask {
                        await ExecHijackCompletion.run(
                            waitForExit: { try? await process.wait() },
                            awaitOutputEnd: {
                                let results = await withTaskGroup(of: Bool.self) { readerGroup in
                                    for reader in readers { readerGroup.addTask { await reader() } }
                                    var results: [Bool] = []
                                    for await reachedEOF in readerGroup { results.append(reachedEOF) }
                                    return results
                                }
                                return ExecHijackCompletion.outputEnd(readersReachedEOF: results)
                            },
                            recordExit: { observedCode in
                                // moby emits `exec_die` only on an observed real exit. When wait()
                                // fails, record a sentinel so the exec leaves the Running state
                                // (GET /exec/{id}/json), but broadcast no exec_die. A late code
                                // after a stall overwrites the stall sentinel here.
                                await ExecManager.shared.setExitCode(id: execId, code: observedCode ?? -1)
                                await ProcessRegistry.shared.remove(id: execId)
                                if let observedCode {
                                    await broadcastExecEvent("exec_die", exitCode: observedCode)
                                }
                            },
                            recordStall: {
                                // wait() has not answered within the bound after output EOF: give
                                // the client's GET /exec/{id}/json a provisional -1, but keep the
                                // process registered (resize/kill) and emit no exec_die until the
                                // exit is observed and recordExit runs.
                                await ExecManager.shared.setStalled(id: execId)
                            },
                            flush: { await ExecRoute.flushHijackedOutput(channel) },
                            close: { try? await channel.close() }
                        )
                    }

                    for await _ in group {}
                }

                // Keep the exec entry so the client's follow-up
                // `GET /exec/{id}/json` can read the recorded exit code.
            }
        }
    }

    /// The client's channel died while the exec still runs (no exit code recorded):
    /// the client detached — moby emits a plain "exec_detach" carrying the execID
    /// (daemon/exec.go). A process exit records its code before the channel is
    /// closed, so `execRunning` is false there and nothing is emitted.
    static func broadcastExecDetach(execRunning: Bool, execId: String, container: ContainerSnapshot, broadcaster: EventBroadcaster?) async {
        guard execRunning, let broadcaster else { return }
        await broadcaster.broadcast(DockerEvent.containerEvent("exec_detach", container: container, extraAttributes: ["execID": execId]))
    }

    /// Whether `POST /exec/{id}/start` takes the hijacked-connection path.
    ///
    /// `attachStdin` is accepted but deliberately ignored: Docker hijacks on the
    /// upgrade headers alone, and the HTTP streaming fallback cannot end a 101
    /// response, so a stdin-less exec must not be routed there.
    static func shouldHijackStart(connection: String?, upgrade: String?, attachStdin _: Bool) -> Bool {
        connection?.lowercased().contains("upgrade") == true
            && upgrade?.lowercased() == "tcp"
    }

    /// Copies one container output pipe to the hijacked channel until EOF.
    ///
    /// Returns `true` when the pipe reached EOF (or failed), `false` when reading
    /// stopped early because the client connection went away. Every chunk's write is
    /// queued on the channel's event loop before the next chunk (and the EOF) is
    /// processed, so a flush barrier submitted after this returns runs after them.
    /// The write end is Apple-owned; the read end is closed by DispatchIO's cleanup.
    static func pumpHijackedOutput(
        _ handle: FileHandle,
        to channel: Channel,
        streamType: DockerStreamFrame.StreamType,
        tty: Bool,
        highWater: Int
    ) async -> Bool {
        let dispatchIO = DispatchIO(
            type: .stream,
            fileDescriptor: handle.fileDescriptor,
            queue: DispatchQueue.global(qos: .userInteractive)
        ) { _ in
            // DispatchIO relinquishes the fd in its cleanup handler.
            // Close here to avoid closing a potentially recycled fd.
            try? handle.close()
        }
        defer { dispatchIO.close() }

        dispatchIO.setLimit(lowWater: 1)
        dispatchIO.setLimit(highWater: highWater)

        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            var hasCompleted = false
            let completionLock = NSLock()

            func safeComplete(reachedEOF: Bool) {
                completionLock.lock()
                defer { completionLock.unlock() }
                guard !hasCompleted else { return }
                hasCompleted = true
                continuation.resume(returning: reachedEOF)
            }

            dispatchIO.read(
                offset: 0,
                length: Int.max,  // Read all available data
                queue: DispatchQueue.global(qos: .userInteractive)
            ) { done, data, error in
                completionLock.lock()
                let shouldProcess = !hasCompleted && channel.isActive
                completionLock.unlock()

                if shouldProcess, let data = data, !data.isEmpty {
                    channel.eventLoop.execute {
                        let bufferSize = min(data.count + (tty ? 0 : 8), 65536)
                        var outputBuffer = channel.allocator.buffer(capacity: bufferSize)
                        outputBuffer.writeDockerFrame(streamType: streamType, data: Data(data), ttyMode: tty)
                        _ = channel.writeAndFlush(outputBuffer)
                    }
                }

                if done || error != 0 {
                    safeComplete(reachedEOF: true)
                } else if !channel.isActive {
                    safeComplete(reachedEOF: false)
                }
            }
        }
    }

    /// Flush barrier: completes once every write queued on the channel so far has been
    /// written to the socket (or has failed). Writes complete in order, so an empty
    /// write submitted after the output readers finished completes after their data.
    /// Closing before this would fail the still-pending writes and drop output.
    static func flushHijackedOutput(_ channel: Channel) async {
        let barrier = channel.eventLoop.flatSubmit {
            channel.writeAndFlush(channel.allocator.buffer(capacity: 0))
        }
        try? await barrier.get()
    }

    /// Docker/runc report a missing executable as exit code 127 (the POSIX
    /// "command not found" convention) rather than a generic failure.
    /// Containerization's vmexec throws the same generic .internalError for
    /// every startup failure — see vmexec.swift's Errno/Failure constructors —
    /// so the message text is the only signal available to distinguish this
    /// specific case (matches the exact string vmexec.swift uses).
    static func execStartFailureExitCode(_ error: Error) -> Int32 {
        if String(describing: error).contains("failed to find target executable") {
            return 127
        }
        return -1
    }

    /// Maps Docker's exec-start `ConsoleSize` to an initial terminal size.
    ///
    /// Docker encodes `ConsoleSize` as `[height, width]` and only sends it for
    /// interactive (`-it`) exec. Returns `nil` when there is no TTY or the value
    /// is absent/malformed, so callers skip the initial resize.
    static func initialTerminalSize(tty: Bool, consoleSize: [Int]?) -> ContainerizationOS.Terminal.Size? {
        guard tty, let cs = consoleSize, cs.count == 2, cs[0] > 0, cs[1] > 0 else { return nil }
        return ContainerizationOS.Terminal.Size(
            width: UInt16(min(cs[1], Int(UInt16.max))),
            height: UInt16(min(cs[0], Int(UInt16.max)))
        )
    }

    static let resizeExec: @Sendable (Request) async throws -> Response = { req in
        guard let execId = req.parameters.get("id") else {
            throw Abort(.badRequest, reason: "Missing exec ID")
        }

        guard let h = try? req.query.get(Int.self, at: "h"), h > 0 else {
            throw Abort(.badRequest, reason: "Missing or invalid height parameter")
        }

        guard let w = try? req.query.get(Int.self, at: "w"), w > 0 else {
            throw Abort(.badRequest, reason: "Missing or invalid width parameter")
        }

        // 404 if exec instance never existed; 200 (no-op) if it ran and already exited.
        guard await ExecManager.shared.get(id: execId) != nil else {
            throw Abort(.notFound, reason: "No such exec instance: \(execId)")
        }

        if let process = await ProcessRegistry.shared.get(id: execId) {
            let size = Terminal.Size(width: UInt16(min(w, Int(UInt16.max))), height: UInt16(min(h, Int(UInt16.max))))
            try? await process.resize(size)
        }

        return Response(status: .ok)
    }
}
